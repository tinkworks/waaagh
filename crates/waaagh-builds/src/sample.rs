//! A grant's processes, live CPU and resident size from process tables (docs/build-scheduler.md,
//! sections 4 and 5), read by the daemon with `kae_spectra_proc::snapshot()` once a second for as
//! long as it is up. Pure: the tables come in, numbers go out.
//!
//! A process is named by `(pid, start_time)`, so a reused pid is told apart, as `_slots.sh` does.
//! A group is empty when no process of the table has its pgid.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::time::{Duration, Instant};

use kae_spectra_proc::Process;

/// Live CPU is the CPU time used over this much wall time.
pub const LIVE_WINDOW: Duration = Duration::from_secs(3);

type Name = (u32, Duration);

#[derive(Debug, Clone)]
struct Snap {
    at: Instant,
    cpu: BTreeMap<Name, Duration>,
    pgids: BTreeSet<u32>,
    table: Vec<Process>,
}

/// What a sample says of one process group and its descendants.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct GroupReading {
    /// Processes whose pgid is the group's.
    pub members: usize,
    /// Cores in use, averaged over up to [`LIVE_WINDOW`]; 0 until two samples exist.
    pub live: f64,
    /// Resident size of the group and its descendants, in bytes; processes the system won't read count 0.
    pub rss_bytes: u64,
}

/// The last few process tables, enough for live CPU over [`LIVE_WINDOW`].
#[derive(Debug, Clone, Default)]
pub struct GroupSampler {
    snaps: VecDeque<Snap>,
}

fn tree(table: &[Process], pgid: u32) -> Vec<&Process> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for p in kae_spectra_proc::group(table, pgid) {
        for q in std::iter::once(p).chain(kae_spectra_proc::descendants(table, p.pid)) {
            if seen.insert((q.pid, q.start_time)) {
                out.push(q);
            }
        }
    }
    out
}

impl GroupSampler {
    /// Records the table read at `now`.
    pub fn observe(&mut self, now: Instant, table: Vec<Process>) {
        let cpu = table.iter().filter_map(|p| p.cpu_time.map(|c| ((p.pid, p.start_time), c))).collect();
        let pgids = table.iter().map(|p| p.pgid).collect();
        self.snaps.push_back(Snap { at: now, cpu, pgids, table });
        // Keep the newest snapshot at least LIVE_WINDOW old, and every one after it.
        while self.snaps.len() > 2 && self.snaps.get(1).is_some_and(|s| now.saturating_duration_since(s.at) >= LIVE_WINDOW) {
            self.snaps.pop_front();
        }
    }

    /// Forgets every table, as before the first: the daemon reads none while it holds no grant.
    pub fn clear(&mut self) {
        self.snaps.clear();
    }

    /// Whether any process of the newest table has `pgid`; `None` before the first table.
    pub fn group_alive(&self, pgid: u32) -> Option<bool> {
        self.snaps.back().map(|s| s.pgids.contains(&pgid))
    }

    /// The group `pgid` and its descendants in the newest table.
    pub fn group(&self, pgid: u32) -> GroupReading {
        let Some(last) = self.snaps.back() else { return GroupReading::default() };
        let procs = tree(&last.table, pgid);
        let members = procs.iter().filter(|p| p.pgid == pgid).count();
        let rss_bytes = procs.iter().filter_map(|p| p.rss_bytes).fold(0u64, u64::saturating_add);
        let live = match self.snaps.front() {
            Some(first) if self.snaps.len() > 1 => {
                let wall = last.at.saturating_duration_since(first.at).as_secs_f64();
                let used: f64 = procs
                    .iter()
                    .filter_map(|p| {
                        let name = (p.pid, p.start_time);
                        let now = last.cpu.get(&name)?;
                        // A process born inside the window counts from zero.
                        let then = first.cpu.get(&name).copied().unwrap_or_default();
                        Some(now.saturating_sub(then).as_secs_f64())
                    })
                    .sum();
                if wall > 0.0 { used / wall } else { 0.0 }
            }
            _ => 0.0,
        };
        GroupReading { members, live, rss_bytes }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use waaagh_core::clock::{Clock, Fake};

    fn p(pid: u32, ppid: u32, pgid: u32, start: u64, cpu_ms: u64) -> Process {
        Process {
            pid,
            ppid,
            pgid,
            uid: 501,
            start_time: Duration::from_secs(start),
            cpu_time: Some(Duration::from_millis(cpu_ms)),
            rss_bytes: Some(1 << 20),
            command: "x".into(),
        }
    }

    #[test]
    fn live_cpu_is_cpu_time_over_wall_time_and_a_reused_pid_starts_from_zero() {
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        s.observe(t0, vec![p(10, 1, 10, 100, 0), p(11, 10, 10, 100, 0), p(12, 1, 12, 100, 5000)]);
        assert!(s.group(10).live.abs() < 1e-9, "one table: no live CPU yet");
        // Two seconds on: 10 used 2 s, 11 used 2 s (2 cores); 12 is another group. Pid 11 now
        // belongs to a new process (another start time) that used 1 s since it started.
        s.observe(t0 + Duration::from_secs(2), vec![p(10, 1, 10, 100, 2000), p(11, 10, 10, 101, 1000), p(12, 1, 12, 100, 9000)]);
        let g = s.group(10);
        assert_eq!(g.members, 2);
        assert!((g.live - 1.5).abs() < 1e-9, "{g:?}");
        assert_eq!(g.rss_bytes, 2 << 20);
    }

    #[test]
    fn descendants_in_another_group_count_toward_cpu_but_not_membership() {
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        s.observe(t0, vec![p(10, 1, 10, 1, 0), p(20, 10, 20, 1, 0)]);
        s.observe(t0 + Duration::from_secs(1), vec![p(10, 1, 10, 1, 0), p(20, 10, 20, 1, 1000)]);
        let g = s.group(10);
        assert_eq!(g.members, 1);
        assert!((g.live - 1.0).abs() < 1e-9);
    }

    #[test]
    fn a_group_is_empty_when_no_process_has_its_pgid() {
        let mut s = GroupSampler::default();
        assert_eq!(s.group_alive(10), None);
        let t0 = Fake::default().now();
        // The leader exited; a child keeps the group alive after reparenting to pid 1.
        s.observe(t0, vec![p(11, 1, 10, 1, 0)]);
        assert_eq!(s.group_alive(10), Some(true));
        s.observe(t0 + Duration::from_secs(1), vec![p(12, 1, 12, 1, 0)]);
        assert_eq!(s.group_alive(10), Some(false));
    }

    /// waaagh#830: the daemon reads no table while idle and clears the sampler; the first grant
    /// after the gap reads 0 live until a second table, never CPU averaged over the idle spell.
    #[test]
    fn a_cleared_sampler_knows_nothing_until_two_new_tables() {
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        s.observe(t0, vec![p(10, 1, 10, 1, 0)]);
        s.clear();
        assert_eq!(s.group_alive(10), None, "as before the first table");
        s.observe(t0 + Duration::from_secs(600), vec![p(10, 1, 10, 1, 600_000)]);
        assert_eq!(s.group(10).live, 0.0, "one table: no live CPU yet");
        s.observe(t0 + Duration::from_secs(601), vec![p(10, 1, 10, 1, 600_500)]);
        assert!((s.group(10).live - 0.5).abs() < 1e-9, "over the last second, not the idle ten minutes: {}", s.group(10).live);
    }

    #[test]
    fn only_about_three_seconds_of_tables_are_kept() {
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        for i in 0..10u64 {
            s.observe(t0 + Duration::from_secs(i), vec![p(10, 1, 10, 1, i * 1000)]);
        }
        assert!(s.snaps.len() <= 5, "{}", s.snaps.len());
        assert!((s.group(10).live - 1.0).abs() < 1e-9);
    }
}
