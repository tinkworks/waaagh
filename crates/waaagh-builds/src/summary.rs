//! What a daemon's `events.jsonl` says of the builds it scheduled (waaagh#856): how many were granted,
//! how long they waited and for what, how busy the cores were, and how many ran without a grant.
#![deny(clippy::arithmetic_side_effects)]

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

use serde::Serialize;
use serde_json::Value;

/// A wait under this many seconds is a build's turn coming, not a wait.
const WAITED_S: f64 = 1.0;

/// The summary of the events in a stretch of time. A number that no event gives is `None`.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct Summary {
    /// The first and the last event's time, in Unix seconds.
    pub from: Option<f64>,
    pub to: Option<f64>,
    pub grants: usize,
    /// Seconds from asking to the grant, of the builds that were granted.
    pub wait_p50_s: Option<f64>,
    pub wait_p95_s: Option<f64>,
    pub wait_max_s: Option<f64>,
    /// Grants that waited over 1 s.
    pub waited: usize,
    /// Seconds waited in all, by cause (`sched::Cause::name`).
    pub waited_for_s: BTreeMap<String, f64>,
    /// Builds that gave up: not granted within their `--wait`.
    pub expired: usize,
    pub ended: usize,
    /// Of those, the ones that ended with another exit status than 0.
    pub failed: usize,
    /// Of those, the ones whose exit status nobody saw: their wrapper was killed, or they never started.
    pub exit_unknown: usize,
    /// Grants without an end: they run, or the daemon stopped before they ended.
    pub not_ended: usize,
    /// Builds the scripts ran on their own slots with the daemon's flag on, and why.
    pub ungranted: usize,
    pub ungranted_why: BTreeMap<String, usize>,
    /// Their share of the builds that ran, in percent.
    pub ungranted_pct: Option<f64>,
    /// The host's cores.
    pub cores: Option<f64>,
    /// Means over the time builds ran or waited, in cores: all that was busy, what the builds used, what they
    /// were granted, and what other programs used.
    pub busy: Option<f64>,
    pub busy_pct: Option<f64>,
    pub used: Option<f64>,
    pub granted: Option<f64>,
    pub outside: Option<f64>,
}

/// The nearest-rank `pct`th percentile of sorted `xs`.
fn percentile(xs: &[f64], pct: usize) -> Option<f64> {
    let rank = xs.len().saturating_mul(pct).div_ceil(100).max(1);
    xs.get(rank.saturating_sub(1)).copied()
}

fn mean(xs: &[f64]) -> Option<f64> {
    (!xs.is_empty()).then(|| xs.iter().sum::<f64>() / xs.len() as f64)
}

impl Summary {
    /// Of `events.jsonl`'s lines, in the order they were written, those at or after `since` (Unix
    /// seconds). A line that doesn't parse, or without a time, is skipped.
    pub fn of<'a>(lines: impl IntoIterator<Item = &'a str>, since: Option<f64>) -> Summary {
        let mut s = Summary::default();
        let mut waits: Vec<f64> = Vec::new();
        let mut open: BTreeSet<String> = BTreeSet::new();
        let mut load: BTreeMap<&str, Vec<f64>> = BTreeMap::new();
        for line in lines {
            let Ok(v) = serde_json::from_str::<Value>(line) else { continue };
            let (Some(at), Some(event)) = (v["at"].as_f64(), v["event"].as_str()) else { continue };
            // A daemon that started before the stretch says how many cores there are in it.
            if let ("started" | "load", Some(n)) = (event, v["cores"].as_f64()) {
                s.cores = Some(n);
            }
            if since.is_some_and(|t| at < t) {
                continue;
            }
            s.from = Some(s.from.map_or(at, |t| t.min(at)));
            s.to = Some(s.to.map_or(at, |t| t.max(at)));
            let id = || v["id"].as_str().map(str::to_owned);
            match event {
                "granted" => {
                    s.grants = s.grants.saturating_add(1);
                    waits.extend(v["waited_s"].as_f64());
                    open.extend(id());
                    for (cause, held) in v["waited_for_s"].as_object().into_iter().flatten() {
                        *s.waited_for_s.entry(cause.clone()).or_default() += held.as_f64().unwrap_or(0.0);
                    }
                }
                "ended" => {
                    s.ended = s.ended.saturating_add(1);
                    match v["exit_code"].as_i64() {
                        Some(0) => {}
                        Some(_) => s.failed = s.failed.saturating_add(1),
                        None => s.exit_unknown = s.exit_unknown.saturating_add(1),
                    }
                    if let Some(id) = id() {
                        open.remove(&id);
                    }
                }
                "expired" => s.expired = s.expired.saturating_add(1),
                "ungranted" => {
                    s.ungranted = s.ungranted.saturating_add(1);
                    let n = s.ungranted_why.entry(v["why"].as_str().unwrap_or("unknown").to_owned()).or_default();
                    *n = n.saturating_add(1);
                }
                "load" => {
                    for field in ["busy", "used", "granted", "outside"] {
                        if let Some(n) = v[field].as_f64() {
                            load.entry(field).or_default().push(n);
                        }
                    }
                    if let (Some(busy), Some(cores)) = (v["busy"].as_f64(), s.cores.filter(|c| *c > 0.0)) {
                        load.entry("busy_pct").or_default().push(100.0 * busy / cores);
                    }
                }
                _ => {}
            }
        }
        waits.sort_by(f64::total_cmp);
        s.wait_p50_s = percentile(&waits, 50);
        s.wait_p95_s = percentile(&waits, 95);
        s.wait_max_s = waits.last().copied();
        s.waited = waits.iter().filter(|w| **w > WAITED_S).count();
        s.not_ended = open.len();
        let ran = s.grants.saturating_add(s.ungranted);
        s.ungranted_pct = (ran > 0).then_some(100.0 * s.ungranted as f64 / ran as f64);
        let of = |field: &str| load.get(field).and_then(|xs| mean(xs));
        (s.busy, s.busy_pct, s.used, s.granted, s.outside) = (of("busy"), of("busy_pct"), of("used"), of("granted"), of("outside"));
        s
    }
}

/// `n`, or `unknown`.
fn or_unknown(n: Option<f64>) -> String {
    n.map_or_else(|| "unknown".into(), |n| format!("{n:.1}"))
}

impl fmt::Display for Summary {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let (Some(from), Some(to)) = (self.from, self.to) else { return writeln!(f, "no builds recorded") };
        writeln!(f, "{} grants in {:.1} h; {} gave up waiting", self.grants, (to - from) / 3600.0, self.expired)?;
        let secs = |n: Option<f64>| n.map_or_else(|| "unknown".into(), |n| format!("{n:.1} s"));
        writeln!(
            f,
            "wait: median {}, 95th percentile {}, longest {}; {} waited over 1 s",
            secs(self.wait_p50_s),
            secs(self.wait_p95_s),
            secs(self.wait_max_s),
            self.waited
        )?;
        let all: f64 = self.waited_for_s.values().sum();
        if all > 0.0 {
            let mut by: Vec<(&String, &f64)> = self.waited_for_s.iter().collect();
            by.sort_by(|a, b| b.1.total_cmp(a.1));
            let by: Vec<String> = by.iter().map(|(cause, s)| format!("{cause} {s:.0} s ({:.0}%)", 100.0 * *s / all)).collect();
            writeln!(f, "waited for: {}", by.join(", "))?;
        }
        writeln!(
            f,
            "ended: {}, {} of them with an error and {} with no exit status seen; {} grants without an end",
            self.ended, self.failed, self.exit_unknown, self.not_ended
        )?;
        match (self.busy, self.busy_pct) {
            (Some(busy), Some(pct)) => writeln!(
                f,
                "cores, while builds ran or waited: {busy:.1} of {:.0} busy ({pct:.0}%); builds used {} of the {} granted, other programs {}",
                self.cores.unwrap_or(0.0),
                or_unknown(self.used),
                or_unknown(self.granted),
                or_unknown(self.outside)
            )?,
            _ => writeln!(f, "cores: not sampled")?,
        }
        let why: Vec<String> = self.ungranted_why.iter().map(|(why, n)| format!("{why} {n}")).collect();
        let why = if why.is_empty() { String::new() } else { format!(": {}", why.join(", ")) };
        writeln!(f, "ran without a grant: {} ({:.1}%){why}", self.ungranted, self.ungranted_pct.unwrap_or(0.0))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LOG: &str = r#"{"at":1000.0,"event":"started","boot":"a","cores":16,"promised":19}
{"at":1001.0,"event":"granted","id":"a-1","cores":4,"waited_s":0.0,"waited_for_s":{}}
{"at":1002.0,"event":"load","busy":8.0,"used":4.0,"granted":8,"outside":2.0}
not json
{"event":"granted","id":"no-time"}
{"at":1010.0,"event":"granted","id":"a-2","cores":4,"waited_s":4.0,"waited_for_s":{"cores":3.0,"start-gap":1.0}}
{"at":1011.0,"event":"ended","id":"a-1","exit_code":0}
{"at":1012.0,"event":"granted","id":"a-3","cores":4,"waited_s":12.0,"waited_for_s":{"memory":12.0}}
{"at":1032.0,"event":"load","busy":12.0,"used":10.0,"granted":12,"outside":1.0}
{"at":1040.0,"event":"ended","id":"a-2","exit_code":101}
{"at":1041.0,"event":"expired","id":"a-4"}
{"at":1050,"event":"ungranted","by":"gate-slot.sh","why":"silent"}
{"at":4600.0,"event":"ended","id":"a-0","exit_code":null}
"#;

    #[test]
    fn a_log_is_summed_up() {
        let s = Summary::of(LOG.lines(), None);
        assert_eq!((s.grants, s.waited, s.expired), (3, 2, 1));
        assert_eq!((s.wait_p50_s, s.wait_p95_s, s.wait_max_s), (Some(4.0), Some(12.0), Some(12.0)));
        assert_eq!((s.ended, s.failed, s.exit_unknown, s.not_ended), (3, 1, 1, 1));
        assert_eq!((s.ungranted, s.ungranted_pct), (1, Some(25.0)));
        assert_eq!((s.cores, s.busy, s.busy_pct), (Some(16.0), Some(10.0), Some(62.5)));
        assert_eq!(
            s.to_string(),
            "3 grants in 1.0 h; 1 gave up waiting\n\
             wait: median 4.0 s, 95th percentile 12.0 s, longest 12.0 s; 2 waited over 1 s\n\
             waited for: memory 12 s (75%), cores 3 s (19%), start-gap 1 s (6%)\n\
             ended: 3, 1 of them with an error and 1 with no exit status seen; 1 grants without an end\n\
             cores, while builds ran or waited: 10.0 of 16 busy (62%); builds used 7.0 of the 10.0 granted, other programs 1.5\n\
             ran without a grant: 1 (25.0%): silent 1\n"
        );
    }

    /// The host's cores are known from a `started` line before the stretch.
    #[test]
    fn a_stretch_counts_only_its_own_events() {
        let s = Summary::of(LOG.lines(), Some(1012.0));
        assert_eq!((s.grants, s.wait_p50_s, s.busy_pct), (1, Some(12.0), Some(75.0)));
        assert_eq!((s.from, s.to), (Some(1012.0), Some(4600.0)));
    }

    #[test]
    fn a_log_with_no_events_says_so_and_an_older_daemons_lines_count() {
        assert_eq!(Summary::of([], None).to_string(), "no builds recorded\n");
        let old = Summary::of([r#"{"at":1.0,"event":"granted","id":"a-1","cores":2,"waited_s":3.0}"#], None);
        assert_eq!((old.grants, old.wait_p50_s, old.waited_for_s.len()), (1, Some(3.0), 0));
        assert!(old.to_string().contains("cores: not sampled"), "{old}");
    }

    #[test]
    fn percentiles_are_the_nearest_rank() {
        let xs: Vec<f64> = (1..=100).map(f64::from).collect();
        assert_eq!((percentile(&xs, 50), percentile(&xs, 95)), (Some(50.0), Some(95.0)));
        assert_eq!((percentile(&xs[..1], 95), percentile(&[], 50)), (Some(1.0), None));
    }
}
