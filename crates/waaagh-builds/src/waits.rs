//! How long each [`Cause`] held a waiter (waaagh#856). The rules say why a build waits now; a build that
//! waited 3 minutes for memory and then half a second for its turn waited for memory.

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use crate::protocol::GrantId;
use crate::sched::{Cause, Reason};

/// What held one waiter, and for how long each.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Waited {
    /// Each cause's time, and the last line that said it.
    by: BTreeMap<Cause, (Duration, String)>,
}

impl Waited {
    fn add(&mut self, held: Duration, reason: Reason) {
        if held.is_zero() {
            return;
        }
        let e = self.by.entry(reason.cause).or_default();
        *e = (e.0.saturating_add(held), reason.text);
    }

    /// The cause that held it longest and the last line that said so; `None` for one that didn't wait.
    pub fn longest(&self) -> Option<(Cause, &str)> {
        self.by.iter().max_by_key(|(_, (held, _))| *held).map(|(c, (_, text))| (*c, text.as_str()))
    }

    /// Each cause's seconds, by its name.
    pub fn seconds(&self) -> BTreeMap<&'static str, f64> {
        self.by.iter().map(|(c, (held, _))| (c.name(), held.as_secs_f64())).collect()
    }
}

#[derive(Debug)]
struct Wait {
    /// When it was last looked at, and why it waited from then on.
    since: Instant,
    reason: Reason,
    waited: Waited,
}

/// Every waiter's times.
#[derive(Debug, Default)]
pub struct Waits(BTreeMap<GrantId, Wait>);

impl Waits {
    /// Each waiter and why it waits from `now` on. The time since the last look goes to the reason
    /// given then; one not named here has left the queue and is forgotten.
    pub fn look(&mut self, now: Instant, waiters: impl IntoIterator<Item = (GrantId, Reason)>) {
        let mut before = std::mem::take(&mut self.0);
        for (id, reason) in waiters {
            let waited = before.remove(&id).map_or_default(|w| w.until(now));
            self.0.insert(id, Wait { since: now, reason, waited });
        }
    }

    /// What `id` waited for until `now`, when it is granted: it is no longer a waiter.
    pub fn granted(&mut self, id: &GrantId, now: Instant) -> Waited {
        self.0.remove(id).map_or_default(|w| w.until(now))
    }
}

impl Wait {
    fn until(mut self, now: Instant) -> Waited {
        self.waited.add(now.saturating_duration_since(self.since), self.reason);
        self.waited
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tear_pbt::prelude::*;
    use tear_pbt::property;
    use waaagh_core::clock::{Clock as _, Fake};

    const CAUSES: [Cause; 3] = [Cause::Cores, Cause::Memory, Cause::StartGap];

    fn why(cause: Cause, text: &str) -> Reason {
        Reason { cause, text: text.into() }
    }

    #[test]
    fn the_cause_that_held_it_longest_is_named_with_its_last_line() {
        let (t0, id) = (Fake::default().now(), GrantId::new("a", 1));
        let at = |s: u64| t0 + Duration::from_secs(s);
        let mut w = Waits::default();
        w.look(at(0), [(id.clone(), why(Cause::Memory, "needs 9"))]);
        w.look(at(5), [(id.clone(), why(Cause::Cores, "8 of 8"))]);
        w.look(at(9), [(id.clone(), why(Cause::Memory, "needs 7"))]);
        w.look(at(11), [(id.clone(), why(Cause::StartGap, "a moment"))]);
        let got = w.granted(&id, at(12));
        assert_eq!(got.longest(), Some((Cause::Memory, "needs 7")));
        assert_eq!(got.seconds(), BTreeMap::from([("memory", 7.0), ("cores", 4.0), ("start-gap", 1.0)]));
        assert_eq!(w.granted(&id, at(20)), Waited::default(), "granted once");
    }

    #[test]
    fn a_build_granted_at_once_waited_for_nothing() {
        let (now, id) = (Fake::default().now(), GrantId::new("a", 1));
        let mut w = Waits::default();
        w.look(now, [(id.clone(), why(Cause::Retry, "")), (GrantId::new("a", 2), why(Cause::Cores, "x"))]);
        assert_eq!(w.granted(&id, now).longest(), None);
        w.look(now, []);
        assert!(w.0.is_empty(), "one that left the queue is forgotten");
    }

    /// No moment of a wait is lost or counted twice, however its reasons change.
    #[test]
    fn the_causes_times_add_up_to_the_wait() {
        let step = gens::tuple((gens::u32_range(0..=5_000), gens::u32_range(0..=2)));
        property(gens::vec(step, 0..=40), |_cx, steps: Vec<(u32, u32)>| {
            let (t0, id) = (Fake::default().now(), GrantId::new("a", 1));
            let mut w = Waits::default();
            let (mut now, mut each) = (t0, BTreeMap::new());
            for (ms, c) in &steps {
                let cause = CAUSES[usize::try_from(*c).unwrap_or(0)];
                w.look(now, [(id.clone(), why(cause, "x"))]);
                let held = Duration::from_millis(u64::from(*ms));
                *each.entry(cause).or_insert(Duration::ZERO) += held;
                now += held;
            }
            let got = w.granted(&id, now);
            each.retain(|_, d| !d.is_zero());
            let by: BTreeMap<Cause, Duration> = got.by.iter().map(|(c, (d, _))| (*c, *d)).collect();
            prop_assert_eq!(by.values().sum::<Duration>(), now - t0);
            prop_assert_eq!(by, each);
        })
        .check();
    }
}
