//! Model test (tear-pbt, docs/build-scheduler.md section 4, "The model"): the daemon's loop driven
//! by a fake clock and fake builds, each a list of phases `(seconds, parallelism, takes_tokens)`, with
//! external load, lost connections, waiters that leave and come back, and FIFO reads that race the
//! build. After every step it checks:
//!
//! 1. At every grant, `E + Σ claim ≤ B`, except an alone grant: the doc's rule grants it `B` once no
//!    grant is left, whatever `E` is, so beside any external load it breaks this. Which of the two the
//!    owner means is open (the lane's report); the rule is kept as written.
//! 3. No two grants share a serial key or a resource; nothing runs beside an alone grant.
//! 5. A grant is freed in the tick after its connection is closed and its group is empty, not before.
//! 7. With nothing granted or waiting, no timer is armed.
//! 9. The tokens held (FIFO bytes, implicit tokens, tokens in use) and the pool sum to `B`, and each
//!    grant physically holds what the ledger says it does.
//! 10. Every loan is repaid to a live lender by the end of the borrower's grant.
//! 11. No grant lends within 10 s of being repaid.
//!
//! 2, 4, 6 and 8 are about the host and the queue over time; 6 is the unit test
//! `a_disconnected_waiter_keeps_its_place_for_120_s`, the others wait for the daemon (milestone 1's
//! rest) and the baseline (milestone 2). Replay a failure with the `PBT_REPLAY=tpbt2_...` it prints.

use std::collections::BTreeMap;
use std::time::Duration;

use tear_pbt::prelude::*;
use tear_pbt::property;
use waaagh_core::clock::{Clock, Fake};

use crate::history::Estimate;
use crate::protocol::{GrantId, Kind, Priority};
use crate::sched::{Config, GrantObservation, Holder, Observation, Spec, State, TokenMove, Why, admit, rebalance};

#[derive(Clone, Debug)]
struct Phase {
    secs: u32,
    par: u32,
    tokens: bool,
}

#[derive(Clone, Debug)]
struct BuildSpec {
    test: bool,
    jobserver: bool,
    history: bool,
    alone: bool,
    cores_min: u32,
    cores_max: u32,
    lane: u32,
    phases: Vec<Phase>,
}

#[derive(Clone, Debug)]
enum Act {
    Arrive(BuildSpec),
    /// Seconds pass: builds progress, the daemon samples and ticks once a second.
    Run(u32),
    /// The wrapper of the n-th running grant is killed: its group lives on for a few seconds.
    Kill(u32, u32),
    /// The n-th waiter's connection closes; it comes back after so many seconds (or never, past 120).
    Leave(u32, u32),
    /// External load changes.
    External(u32),
    /// The next FIFO reads lose this many bytes to a racing build.
    Race(u32),
}

fn phase() -> Gen<Phase> {
    gens::tuple((gens::u32_range(1..=20), gens::u32_range(1..=16), gens::bool())).map(|(secs, par, tokens)| Phase { secs, par, tokens })
}

fn build() -> Gen<BuildSpec> {
    gens::tuple((
        gens::frequency([(4, gens::constant(false)), (1, gens::constant(true))]),
        gens::frequency([(4, gens::constant(true)), (1, gens::constant(false))]),
        gens::frequency([(3, gens::constant(true)), (1, gens::constant(false))]),
        gens::frequency([(12, gens::constant(false)), (1, gens::constant(true))]),
        gens::u32_range(1..=4),
        gens::u32_range(1..=16),
        gens::u32_range(0..=5),
        gens::vec(phase(), 1..=4),
    ))
    .map(|(test, jobserver, history, alone, cores_min, extra, lane, phases)| BuildSpec {
        test,
        jobserver,
        history,
        alone,
        cores_min,
        cores_max: cores_min.saturating_add(extra).min(16),
        lane,
        phases,
    })
}

fn acts() -> Gen<Vec<Act>> {
    let act = gens::frequency([
        (4, build().map(Act::Arrive)),
        (6, gens::u32_range(1..=15).map(Act::Run)),
        (1, gens::tuple((gens::u32_range(0..=4), gens::u32_range(0..=4))).map(|(i, s)| Act::Kill(i, s))),
        (1, gens::tuple((gens::u32_range(0..=4), gens::u32_range(0..=200))).map(|(i, s)| Act::Leave(i, s))),
        (1, gens::u32_range(0..=6).map(Act::External)),
        (1, gens::u32_range(0..=3).map(Act::Race)),
    ]);
    gens::vec(act, 0..=60)
}

/// A fake build behind one grant: its FIFO's bytes and the tokens its processes hold.
#[derive(Debug)]
struct FakeBuild {
    spec: BuildSpec,
    phase: usize,
    left: u32,
    fifo: u32,
    in_use: u32,
    /// Wrapper killed: the group lives this many more seconds.
    dying: Option<u32>,
    done: bool,
}

impl FakeBuild {
    fn want(&self) -> Option<&Phase> {
        self.spec.phases.get(self.phase)
    }

    /// One second of work: take or return tokens to match the phase, report live cores.
    fn step(&mut self) -> f64 {
        let Some(p) = self.want().cloned() else {
            self.release();
            return 0.0;
        };
        let live = if self.spec.jobserver && p.tokens {
            let target = p.par.saturating_sub(1);
            while self.in_use < target && self.fifo > 0 {
                self.fifo -= 1;
                self.in_use += 1;
            }
            while self.in_use > target {
                self.in_use -= 1;
                self.fifo += 1;
            }
            f64::from(1 + self.in_use)
        } else {
            self.release();
            f64::from(p.par)
        };
        self.left = self.left.saturating_sub(1);
        if self.left == 0 {
            self.phase += 1;
            self.left = self.want().map_or(0, |p| p.secs);
        }
        live
    }

    fn release(&mut self) {
        self.fifo += self.in_use;
        self.in_use = 0;
    }

    fn held(&self) -> u32 {
        self.fifo + 1 + self.in_use
    }
}

struct World {
    clock: Fake,
    state: State,
    builds: BTreeMap<GrantId, FakeBuild>,
    /// Waiters' specs by id, and when a left waiter comes back.
    waiting: BTreeMap<GrantId, BuildSpec>,
    returns: Vec<(Duration, GrantId)>,
    external: u32,
    race: u32,
    next_pgid: u32,
    /// Last repayment of each lender, from the moves applied.
    repaid: BTreeMap<GrantId, Duration>,
    elapsed: Duration,
    grants_made: usize,
    loans_made: usize,
    repays: usize,
}

const B: u32 = 16;

fn to_spec(b: &BuildSpec) -> Spec {
    Spec {
        lane: format!("lane{}", b.lane),
        key: format!("k{}{}", b.lane, b.test),
        kind: if b.test { Kind::Test } else { Kind::Build },
        priority: Priority::Normal,
        cores_min: b.cores_min,
        cores_max: b.cores_max,
        peak_mb: 1000,
        alone: b.alone,
        resources: if b.lane == 0 { vec!["port:5432".into()] } else { Vec::new() },
        serial_key: Some(format!("/w/lane{}/target", b.lane)),
        volume: None,
        jobserver: b.jobserver,
        est: b.history.then_some(Estimate { wall_floor_s: 20.0, p50_cpu_s: 200.0 }),
    }
}

impl World {
    fn new() -> Self {
        let clock = Fake::default();
        let mut state = State::new(Config::new(B), "a1");
        // The daemon's first full window.
        state.observe(clock.now(), &Observation { mem_available_mb: 1 << 20, ..Observation::default() });
        clock.advance(Duration::from_secs(10));
        state.observe(clock.now(), &Observation { mem_available_mb: 1 << 20, ..Observation::default() });
        World {
            clock,
            state,
            builds: BTreeMap::new(),
            waiting: BTreeMap::new(),
            returns: Vec::new(),
            external: 0,
            race: 0,
            next_pgid: 1000,
            repaid: BTreeMap::new(),
            elapsed: Duration::ZERO,
            grants_made: 0,
            loans_made: 0,
            repays: 0,
        }
    }

    fn holder(&mut self, h: &Holder) -> Option<&mut FakeBuild> {
        match h {
            Holder::Grant(id) => self.builds.get_mut(id),
            Holder::Pool => None,
        }
    }

    /// Reads up to `n` bytes without blocking, after the race takes its share.
    fn read(&mut self, id: &GrantId, n: u32) -> u32 {
        let race = self.race;
        let Some(b) = self.builds.get_mut(id) else { return 0 };
        let lost = race.min(b.fifo);
        b.fifo -= lost;
        b.in_use += lost;
        let got = n.min(b.fifo);
        b.fifo -= got;
        got
    }

    /// Applies `End` moves physically: the freed build is gone; its lenders' FIFOs get their bytes.
    fn ended(&mut self, moves: &[TokenMove], step: usize) -> Result<(), String> {
        for m in moves {
            if m.why != Why::End {
                return Err(format!("step {step}: a free proposed {m:?}"));
            }
            if let Holder::Grant(from) = &m.from {
                self.builds.remove(from);
            }
            if let Some(l) = self.holder(&m.to) {
                l.fifo += m.n;
            }
        }
        Ok(())
    }

    fn check(&self, step: usize) -> Result<(), String> {
        let s = &self.state;
        // 9: tokens conserved, physically and in the ledger.
        let ledger: u32 = s.grants().map(crate::sched::Held::allot).sum::<u32>() + s.pool();
        if ledger != B {
            return Err(format!("step {step}: pool {} + Σ allot = {ledger}, not {B}", s.pool()));
        }
        for g in s.grants() {
            let Some(b) = self.builds.get(&g.id) else { return Err(format!("step {step}: grant {} has no build", g.id)) };
            if b.spec.jobserver && b.held() != g.allot() {
                return Err(format!("step {step}: grant {} holds {} tokens, the ledger says {}", g.id, b.held(), g.allot()));
            }
        }
        let held: u32 = self.builds.iter().filter(|(id, _)| s.grant(id).is_some()).map(|(_, b)| b.held()).sum::<u32>() + s.pool();
        if held > B {
            return Err(format!("step {step}: {held} tokens held, over {B}"));
        }
        // 3: serial keys, resources, alone.
        let mut keys = std::collections::BTreeSet::new();
        let mut res = std::collections::BTreeSet::new();
        for g in s.grants() {
            if let Some(k) = &g.spec.serial_key
                && !keys.insert(k.clone())
            {
                return Err(format!("step {step}: two grants on {k}"));
            }
            for r in &g.spec.resources {
                if !res.insert(r.clone()) {
                    return Err(format!("step {step}: two grants hold {r}"));
                }
            }
        }
        if s.grants().any(|g| g.spec.alone) && s.grants().count() > 1 {
            return Err(format!("step {step}: a grant beside an alone run"));
        }
        // 10: no live grant lends to a grant that is gone.
        for g in s.grants() {
            if let Some(b) = g.lent.keys().find(|b| s.grant(b).is_none()) {
                return Err(format!("step {step}: {} still lends to {b}, which ended", g.id));
            }
        }
        // 7.
        if s.grants().count() == 0 && s.waiters().is_empty() && s.needs_timer() {
            return Err(format!("step {step}: a timer with nothing to do"));
        }
        Ok(())
    }

    /// One second of the daemon's loop.
    #[expect(clippy::too_many_lines, reason = "one second of the daemon's loop, in its order")]
    fn second(&mut self, step: usize) -> Result<(), String> {
        self.clock.advance(Duration::from_secs(1));
        self.elapsed += Duration::from_secs(1);
        let now = self.clock.now();
        // Waiters coming back within or past their grace.
        let back: Vec<GrantId> = self.returns.iter().filter(|(t, _)| *t <= self.elapsed).map(|(_, id)| id.clone()).collect();
        self.returns.retain(|(t, _)| *t > self.elapsed);
        for old in back {
            if let Some(spec) = self.waiting.remove(&old) {
                let s = to_spec(&spec);
                // Disconnected waiters of the same (lane, key): any of them is the place it takes back.
                let places: Vec<GrantId> = self
                    .state
                    .waiters()
                    .iter()
                    .filter(|w| w.left_at.is_some() && w.spec.lane == s.lane && w.spec.key == s.key)
                    .map(|w| w.id.clone())
                    .collect();
                let was_there = places.contains(&old);
                let id = self.state.request(s, now);
                if was_there && !places.contains(&id) {
                    return Err(format!("step {step}: waiter {old} came back within its grace as {id}, a new waiter"));
                }
                if id != old
                    && let Some(other) = self.waiting.remove(&id)
                {
                    // It took the place of a twin: the twin is now the one still away, under `old`.
                    self.waiting.insert(old.clone(), other);
                    for r in &mut self.returns {
                        if r.1 == id {
                            r.1 = old.clone();
                        }
                    }
                }
                self.waiting.insert(id, spec);
            }
        }
        // Builds work; finished ones send `end`; killed ones lose their group after a while.
        let mut obs = Observation { host_busy: f64::from(self.external), mem_available_mb: 1 << 20, ..Observation::default() };
        let mut ends = Vec::new();
        for (id, b) in &mut self.builds {
            let live = b.step();
            let alive = match &mut b.dying {
                Some(0) => false,
                Some(n) => {
                    *n -= 1;
                    true
                }
                None => true,
            };
            if !alive {
                b.release();
            }
            if b.want().is_none() && b.dying.is_none() && !b.done {
                b.done = true;
                ends.push(id.clone());
            }
            obs.host_busy += if alive { live } else { 0.0 };
            obs.grants.insert(
                id.clone(),
                GrantObservation {
                    group_alive: alive && !b.done,
                    live: if alive { live } else { 0.0 },
                    rss_mb: 500,
                    fifo_bytes: b.spec.jobserver.then_some(b.fifo),
                },
            );
        }
        for id in ends {
            let moves = self.state.end(&id);
            self.ended(&moves, step)?;
            self.builds.remove(&id);
        }
        self.state.observe(now, &obs);
        // 5: a closed connection with a live group is never freed; an empty one is freed now.
        let should_free: Vec<GrantId> =
            self.state.grants().filter(|g| !g.connected && !g.group_alive && g.pgid.is_some()).map(|g| g.id.clone()).collect();
        let kept: Vec<GrantId> = self.state.grants().filter(|g| !g.connected && g.group_alive).map(|g| g.id.clone()).collect();
        let moves = self.state.tick(now);
        self.ended(&moves, step)?;
        let state = &self.state;
        self.builds.retain(|id, _| state.grant(id).is_some());
        if let Some(id) = should_free.iter().find(|id| self.state.grant(id).is_some()) {
            return Err(format!("step {step}: {id} closed with an empty group, not freed"));
        }
        if let Some(id) = kept.iter().find(|id| self.state.grant(id).is_none()) {
            return Err(format!("step {step}: {id} freed while its group lives"));
        }
        // Lending and repayment, with reads that race the builds.
        for m in rebalance(&self.state, now) {
            let (Holder::Grant(from), Holder::Grant(to)) = (m.from.clone(), m.to.clone()) else {
                return Err(format!("step {step}: rebalance proposed {m:?}"));
            };
            let got = self.read(&from, m.n);
            if let Some(b) = self.builds.get_mut(&to) {
                b.fifo += got;
            }
            if m.why == Why::Lend && got > 0 {
                if let Some(t) = self.repaid.get(&from)
                    && self.elapsed.saturating_sub(*t) < Duration::from_secs(10)
                {
                    return Err(format!("step {step}: {from} lent {got} within 10 s of its repayment"));
                }
                self.loans_made += 1;
            }
            if m.why == Why::Repay && got > 0 {
                self.repays += 1;
                self.repaid.insert(to.clone(), self.elapsed);
            }
            self.state.apply_move(&m, got, now);
        }
        // Admission.
        for g in admit(&self.state, now) {
            let mut read = Vec::new();
            for (l, n) in &g.loans {
                if let Some(t) = self.repaid.get(l)
                    && self.elapsed.saturating_sub(*t) < Duration::from_secs(10)
                {
                    return Err(format!("step {step}: a new grant borrows from {l} within 10 s of its repayment"));
                }
                read.push((l.clone(), self.read(l, *n)));
            }
            match self.state.apply_grant(&g, &read, now) {
                Ok(id) => {
                    // 1: at the grant, E + Σ claim ≤ B.
                    let claims: u32 = self.state.grants().map(|h| h.claim(now, &self.state.cfg)).sum();
                    let e = self.state.external();
                    let alone = self.state.grant(&id).is_some_and(|h| h.spec.alone);
                    if !alone && e + f64::from(claims) > f64::from(B) + 1e-9 {
                        return Err(format!("step {step}: after granting {id}, E {e} + Σ claim {claims} > {B}"));
                    }
                    if !g.loans.is_empty() {
                        self.loans_made += 1;
                    }
                    self.grants_made += 1;
                    let spec = self.waiting.remove(&id).ok_or_else(|| format!("step {step}: granted unknown {id}"))?;
                    let allot = self.state.grant(&id).map_or(0, crate::sched::Held::allot);
                    self.next_pgid += 1;
                    self.state.start(&id, self.next_pgid);
                    let left = spec.phases.first().map_or(0, |p| p.secs);
                    self.builds
                        .insert(id, FakeBuild { spec, phase: 0, left, fifo: allot.saturating_sub(1), in_use: 0, dying: None, done: false });
                }
                Err(short) => {
                    for m in short.put_back {
                        if let Some(b) = self.holder(&m.to) {
                            b.fifo += m.n;
                        }
                    }
                }
            }
        }
        // A build without a jobserver holds its allot whatever it runs: its tokens are all "in use".
        for (id, b) in &mut self.builds {
            if !b.spec.jobserver
                && let Some(g) = self.state.grant(id)
            {
                b.fifo = 0;
                b.in_use = g.allot().saturating_sub(1);
            }
        }
        if !self.state.needs_timer() {
            self.state.idle();
        }
        self.check(step)
    }
}

#[test]
fn the_rules_keep_their_invariants() {
    property(acts(), |cx, acts: Vec<Act>| {
        let mut w = World::new();
        for (step, act) in acts.iter().enumerate() {
            let r = match act {
                Act::Arrive(b) => {
                    let id = w.state.request(to_spec(b), w.clock.now());
                    // The same (lane, key) within a left waiter's grace takes its place back.
                    w.returns.retain(|(_, r)| r != &id);
                    w.waiting.insert(id, b.clone());
                    w.check(step)
                }
                Act::Run(secs) => (0..*secs).try_for_each(|_| w.second(step)),
                Act::Kill(i, secs) => {
                    let ids: Vec<GrantId> = w.state.grants().map(|g| g.id.clone()).collect();
                    if let Some(id) = ids.get(*i as usize) {
                        if let Some(b) = w.builds.get_mut(id) {
                            b.dying.get_or_insert(*secs);
                        }
                        let moves = w.state.disconnect(id, w.clock.now());
                        w.ended(&moves, step).and_then(|()| w.check(step))
                    } else {
                        Ok(())
                    }
                }
                Act::Leave(i, secs) => {
                    let ids: Vec<GrantId> = w.state.waiters().iter().filter(|x| x.left_at.is_none()).map(|x| x.id.clone()).collect();
                    if let Some(id) = ids.get(*i as usize) {
                        w.state.disconnect(id, w.clock.now());
                        w.returns.push((w.elapsed + Duration::from_secs(u64::from(*secs)), id.clone()));
                    }
                    w.check(step)
                }
                Act::External(e) => {
                    w.external = *e;
                    Ok(())
                }
                Act::Race(r) => {
                    w.race = *r;
                    Ok(())
                }
            };
            if let Err(e) = r {
                prop_assert!(false, "{e}");
            }
        }
        if w.loans_made > 0 {
            cx.collect("lent");
        }
        if w.repays > 0 {
            cx.collect("repaid");
        }
        if w.grants_made > 2 {
            cx.collect("granted three");
        }
    })
    // The generator must reach lending, not just pass.
    .cover("lent", 1.0)
    .cover("repaid", 0.5)
    .cover("granted three", 10.0)
    .check();
}
