//! A grant's processes, live CPU and resident size from process tables (docs/build-scheduler.md,
//! sections 4 and 5), read by the daemon with `kae_spectra_proc::snapshot()` once a second for as
//! long as it is up. Pure: the tables come in, numbers go out.
//!
//! A process is named by `(pid, start_time)`, so a reused pid is told apart, as `_slots.sh` does.
//! A group is empty when no process of the table has its pgid.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::time::{Duration, Instant};

use kae_spectra_proc::{Process, Reading};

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
#[derive(Debug, Clone, PartialEq, Default)]
pub struct GroupReading {
    /// Processes whose pgid is the group's.
    pub members: usize,
    /// Cores in use, averaged over up to [`LIVE_WINDOW`]; 0 until two samples exist.
    pub live: f64,
    /// Resident size of the group and its descendants, in bytes, of those the system reads; `None` when
    /// it reads none of them, or none is in the table.
    pub rss_bytes: Option<u64>,
    /// A program of theirs that runs and whose memory neither of the last two tables could read, such as
    /// one under `sudo`: `rss_bytes` is too low by what it uses. One missed in a single table is not named: it
    /// is as if it ran between two tables, and on macOS each `ps`, setuid root, would be one.
    pub unread: Option<String>,
}

/// The programs of one name that run outside the grants.
#[derive(Debug, Clone, PartialEq)]
pub struct Outside {
    pub command: String,
    pub processes: usize,
    /// Cores in use over the sampler's window; it misses processes that ended within it.
    pub cores: f64,
    /// The process group most of them are in.
    pub pgid: u32,
}

/// A process and the memory it holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemHolder {
    pub pid: u32,
    /// Resident size, in MB.
    pub rss_mb: u64,
    /// The program's name, without its arguments.
    pub command: String,
}

/// How many processes a memory reason names.
const HOLDERS: usize = 3;

/// The processes of `table` that hold the most memory, the largest first, whoever started them. One
/// whose memory the system doesn't give, or that holds under 1 MB, isn't among them.
pub fn mem_holders(table: &[Process]) -> Vec<MemHolder> {
    let mut all: Vec<(u64, &Process)> = table.iter().filter_map(|p| Some((p.rss_bytes? >> 20, p))).filter(|(mb, _)| *mb > 0).collect();
    all.sort_by_key(|(mb, p)| (std::cmp::Reverse(*mb), p.pid));
    all.into_iter().take(HOLDERS).map(|(rss_mb, p)| MemHolder { pid: p.pid, rss_mb, command: p.command.clone() }).collect()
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

/// Whether `p` runs and its memory couldn't be read. A zombie has none.
fn unread(p: &Process) -> bool {
    p.rss_bytes.is_none() && p.reading != Reading::Zombie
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

    /// Forgets every table, as before the first: the daemon reads none while it has nothing to watch.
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
        let rss_bytes = procs.iter().filter_map(|p| p.rss_bytes).reduce(u64::saturating_add);
        let before = self.snaps.iter().rev().nth(1);
        let twice = |p: &Process| {
            unread(p) && before.is_some_and(|s| s.table.iter().any(|q| (q.pid, q.start_time) == (p.pid, p.start_time) && unread(q)))
        };
        let unread = procs.iter().find(|p| twice(p)).map(|p| p.command.clone());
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
        GroupReading { members, live, rss_bytes, unread }
    }

    /// [`mem_holders`] of the newest table; empty before the first.
    pub fn mem_holders(&self) -> Vec<MemHolder> {
        self.snaps.back().map_or_default(|s| mem_holders(&s.table))
    }

    /// Who runs outside the groups `held` and their descendants, by program name: the two that use the
    /// most cores, then the two with the most processes, none twice. The count finds a storm of
    /// processes each too short to be seen using a core. Empty before the second table: one says nothing
    /// of cores.
    pub fn outside(&self, held: &BTreeSet<u32>) -> Vec<Outside> {
        let (Some(first), Some(last)) = (self.snaps.front(), self.snaps.back()) else { return Vec::new() };
        if self.snaps.len() < 2 {
            return Vec::new();
        }
        let ours: BTreeSet<u32> = held.iter().flat_map(|g| tree(&last.table, *g)).map(|p| p.pid).collect();
        let wall = last.at.saturating_duration_since(first.at).as_secs_f64();
        // Of each name: processes, CPU seconds, processes by group.
        let mut names: BTreeMap<&str, (usize, f64, BTreeMap<u32, usize>)> = BTreeMap::new();
        for p in last.table.iter().filter(|p| !ours.contains(&p.pid)) {
            let name = (p.pid, p.start_time);
            let then = first.cpu.get(&name).copied().unwrap_or_default();
            let used = last.cpu.get(&name).map_or(0.0, |c| c.saturating_sub(then).as_secs_f64());
            let n = names.entry(p.command.as_str()).or_default();
            n.0 += 1;
            n.1 += used;
            *n.2.entry(p.pgid).or_default() += 1;
        }
        let mut all: Vec<Outside> = names
            .into_iter()
            .map(|(command, (processes, cpu, groups))| Outside {
                command: command.to_owned(),
                processes,
                cores: if wall > 0.0 { cpu / wall } else { 0.0 },
                pgid: groups.into_iter().max_by_key(|(_, n)| *n).map_or(0, |(g, _)| g),
            })
            .collect();
        all.sort_by(|a, b| b.cores.total_cmp(&a.cores).then(b.processes.cmp(&a.processes)));
        let mut most = all.split_off(all.len().min(2));
        most.sort_by_key(|o| std::cmp::Reverse(o.processes));
        most.truncate(2);
        all.extend(most);
        all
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
            reading: Reading::Full,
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
        assert_eq!(g.rss_bytes, Some(2 << 20));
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

    /// waaagh#871: what else the caller of `build run` starts, another command of the same agent, is
    /// no part of the build: only the group and what descends from it are.
    #[test]
    fn a_command_beside_the_wrapper_is_not_counted_and_a_reparented_child_of_the_group_is() {
        let mut s = GroupSampler::default();
        // 5 is the agent, 6 its wrapper, 10 the build, 11 the build's child whose parent died,
        // 12 one in a group of its own, 20 another command of the agent.
        let build = [p(10, 6, 10, 1, 0), p(11, 1, 10, 1, 0), p(12, 10, 12, 1, 0)];
        s.observe(Fake::default().now(), [p(5, 1, 5, 1, 0), p(6, 5, 6, 1, 0), p(20, 5, 20, 1, 0)].into_iter().chain(build).collect());
        assert_eq!(s.group(10).rss_bytes, Some(3 << 20), "10, 11 and 12");
    }

    fn unreadable(pid: u32, start: u64, reading: Reading) -> Process {
        Process { cpu_time: None, rss_bytes: None, reading, command: "sudo".into(), ..p(pid, 10, 10, start, 0) }
    }

    #[test]
    fn a_program_unread_in_two_tables_is_named_and_a_zombie_or_a_short_one_is_not() {
        // The answer after each table of the build 10 and one more process.
        let named = |tables: &[Process]| {
            let mut s = GroupSampler::default();
            let t0 = Fake::default().now();
            let mut out = Vec::new();
            for (i, q) in (0u64..).zip(tables) {
                s.observe(t0 + Duration::from_secs(i), vec![p(10, 1, 10, 1, 0), q.clone()]);
                let g = s.group(10);
                assert_eq!(g.rss_bytes.map(|b| b >> 20), Some(1 + u64::from(q.rss_bytes.is_some())));
                out.push(g.unread.is_some());
            }
            out
        };
        let (refused, zombie) = (|start| unreadable(11, start, Reading::Refused), unreadable(11, 1, Reading::Zombie));
        assert_eq!(named(&[refused(1), refused(1), refused(1)]), [false, true, true]);
        assert_eq!(named(&[unreadable(11, 1, Reading::Unavailable), refused(1)]), [false, true], "whatever the reason");
        assert_eq!(named(&[refused(1), refused(2)]), [false, false], "another process with the same pid");
        assert_eq!(named(&[refused(1), p(11, 10, 10, 1, 0), refused(1)]), [false, false, false], "read in between");
        assert_eq!(named(&[zombie.clone(), zombie.clone()]), [false, false], "it has no memory");
        assert_eq!(named(&[refused(1), zombie]), [false, false]);
        // Another build's, or nobody's.
        let mut s = GroupSampler::default();
        for i in 0..2 {
            s.observe(Fake::default().now() + Duration::from_secs(i), vec![p(20, 1, 20, 1, 0), refused(1)]);
        }
        assert_eq!(s.group(20).unread, None);
        assert_eq!(s.group(10).unread.as_deref(), Some("sudo"));
        assert_eq!((s.group(10).rss_bytes, s.group(30).rss_bytes), (None, None), "none read, and none there");
        // One in a group of its own, as `sudo` starts it on a terminal of its own.
        let mut s = GroupSampler::default();
        for i in 0..2 {
            let own = Process { pgid: 11, ..refused(1) };
            s.observe(Fake::default().now() + Duration::from_secs(i), vec![p(10, 1, 10, 1, 0), own]);
        }
        assert_eq!(s.group(10).unread.as_deref(), Some("sudo"));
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

    /// waaagh#885: an orphan, a child of pid 1 in no grant, is named like any other process.
    #[test]
    fn the_largest_holders_of_memory_are_named_largest_first() {
        let holds =
            |pid: u32, rss_bytes: Option<u64>, command: &str| Process { rss_bytes, command: command.into(), ..p(pid, 1, pid, 1, 0) };
        let mb = |n: u64| Some(n << 20);
        let mut s = GroupSampler::default();
        assert_eq!(s.mem_holders(), [], "no table yet");
        let t0 = Fake::default().now();
        s.observe(t0, vec![holds(9, mb(90_000), "gone")]);
        let table = vec![
            holds(10, mb(5), "sh"),
            holds(11, mb(700), "rustc"),
            holds(12, None, "sudo"),
            holds(13, mb(40_000), "e2e"),
            holds(14, mb(700), "ld"),
        ];
        s.observe(t0 + Duration::from_secs(1), table);
        let got = s.mem_holders();
        let short: Vec<(u32, u64, &str)> = got.iter().map(|h| (h.pid, h.rss_mb, h.command.as_str())).collect();
        assert_eq!(short, [(13, 40_000, "e2e"), (11, 700, "rustc"), (14, 700, "ld")], "of the newest table");
        assert_eq!(mem_holders(&[holds(10, Some(1000), "sh"), holds(12, None, "sudo")]), [], "nothing to name");
    }

    #[test]
    fn who_runs_outside_the_grants_is_named_by_cpu_and_by_count() {
        let named = |pid: u32, pgid: u32, cpu_ms: u64, command: &str| Process { command: command.into(), ..p(pid, 1, pgid, 100, cpu_ms) };
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        assert_eq!(s.outside(&BTreeSet::new()), []);
        let table = |ms: u64| {
            let mut t = vec![named(10, 10, 9 * ms, "rustc"), named(20, 20, 2 * ms, "fuzz"), named(30, 30, ms, "browser")];
            // A storm: many processes, none seen using a core.
            t.extend((100..160).map(|pid| named(pid, 99, 0, "sh")));
            t
        };
        s.observe(t0, table(0));
        assert_eq!(s.outside(&BTreeSet::new()), [], "one table has no cores in use yet");
        s.observe(t0 + Duration::from_secs(2), table(1000));
        let got = s.outside(&BTreeSet::from([10]));
        let short: Vec<(&str, usize, u32)> = got.iter().map(|o| (o.command.as_str(), o.processes, o.pgid)).collect();
        assert_eq!(short, [("fuzz", 1, 20), ("browser", 1, 30), ("sh", 60, 99)], "the grant's rustc is not outside");
        assert!((got[0].cores - 1.0).abs() < 1e-9, "{got:?}");
    }
}
