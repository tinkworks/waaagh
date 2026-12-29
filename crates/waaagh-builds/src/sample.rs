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
    /// The CPU time of each process and of the ended children it waited for, as last read: macOS gives none for
    /// a zombie, whose time its parent has only once it waits. What was shown of a zombie's own children goes to its
    /// `reaped` when they are gone: its parent gets that too, however late it waits.
    cpu: BTreeMap<Name, Duration>,
    reaped: BTreeMap<Name, Duration>,
    pgids: BTreeSet<u32>,
    /// The process groups of the grants when the table was read.
    held: BTreeSet<u32>,
    table: Vec<Process>,
}

/// What a sample says of one process group and its descendants.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct GroupReading {
    /// Processes whose pgid is the group's.
    pub members: usize,
    /// Cores the processes in the table use, averaged over up to [`LIVE_WINDOW`]; 0 until two samples exist.
    pub live: f64,
    /// Cores used beside `live` by processes of theirs that ended in that window, such as one too short to
    /// be in any table (waaagh#1014). One whose parent didn't wait for it is missing.
    pub ended: f64,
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
    /// Cores in use over the sampler's window, by them and by the children they waited for.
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
    /// [`ended`] between the oldest table and the newest.
    ended: BTreeMap<Name, Duration>,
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

fn name(p: &Process) -> Name {
    (p.pid, p.start_time)
}

/// `p` of the table `by_pid`, or its nearest parent there, that is among `is`, the processes of a later table: who has
/// the CPU time of `p` then, if each parent waited.
fn heir(by_pid: &BTreeMap<u32, &Process>, is: &BTreeSet<Name>, p: &Process) -> Option<Name> {
    // The table is read at no single instant, so its parents can make a loop.
    let mut seen = BTreeSet::from([p.pid]);
    let mut at = p;
    while !is.contains(&name(at)) {
        at = by_pid.get(&at.ppid).filter(|up| seen.insert(up.pid))?;
    }
    Some(name(at))
}

/// What `was` showed of each process that is gone from `table`, own CPU time and its ended children's, summed for
/// the nearest parent still there: its time went up through the parents that ended too. `None`: a time wasn't
/// known.
fn handed_up(was: &Snap, table: &[Process]) -> BTreeMap<Name, Option<Duration>> {
    let by_pid: BTreeMap<u32, &Process> = was.table.iter().map(|p| (p.pid, p)).collect();
    let is: BTreeSet<Name> = table.iter().map(name).collect();
    let mut shown: BTreeMap<Name, Option<Duration>> = BTreeMap::new();
    for gone in was.table.iter().filter(|p| !is.contains(&name(p))) {
        if let Some(heir) = heir(&by_pid, &is, gone) {
            let used = was.cpu.get(&name(gone)).zip(was.reaped.get(&name(gone))).map(|(own, reaped)| own.saturating_add(*reaped));
            let sum = shown.entry(heir).or_insert(Some(Duration::ZERO));
            *sum = sum.zip(used).map(|(a, b)| a.saturating_add(b));
        }
    }
    shown
}

/// The CPU time each process of `last` got since `first` from children it waited for, less what `first` already
/// showed of them: a child that ran for an hour before it ended adds an hour to its parent at once, and all
/// but its last seconds were counted as its own. Nothing for a parent when a child of it was in `first` with
/// a CPU time that couldn't be read (another user's), since how much of it is new isn't known. A zombie has
/// what it was shown to use itself since `first`: the table gives no time for it, so `live` is without it.
fn ended(first: &Snap, last: &Snap) -> BTreeMap<Name, Duration> {
    let was: BTreeSet<Name> = first.table.iter().map(name).collect();
    let shown = handed_up(first, &last.table);
    let mut out = BTreeMap::new();
    for (n, now) in &last.reaped {
        // One born since counts from zero, and so does one macOS started again at 0, as it does at each
        // `exec`; one there before whose time wasn't read, not at all.
        let then = match first.reaped.get(n) {
            Some(then) if then <= now => *then,
            Some(_) => Duration::ZERO,
            None if !was.contains(n) => Duration::ZERO,
            None => continue,
        };
        if let Some(shown) = shown.get(n).copied().unwrap_or(Some(Duration::ZERO)) {
            let new = now.saturating_sub(then).saturating_sub(shown);
            if !new.is_zero() {
                out.insert(*n, new);
            }
        }
    }
    for n in last.table.iter().filter(|p| p.cpu_time.is_none()).map(name) {
        let then = first.cpu.get(&n).copied().or_else(|| (!was.contains(&n)).then_some(Duration::ZERO));
        if let Some(new) = last.cpu.get(&n).zip(then).map(|(now, then)| now.saturating_sub(then)).filter(|new| !new.is_zero()) {
            let sum = out.entry(n).or_insert(Duration::ZERO);
            *sum = sum.saturating_add(new);
        }
    }
    out
}

/// Whether `p` runs and its memory couldn't be read. A zombie has none.
fn unread(p: &Process) -> bool {
    p.rss_bytes.is_none() && p.reading != Reading::Zombie
}

impl GroupSampler {
    /// Records the table read at `now`, when the grants had the process groups `held`.
    pub fn observe(&mut self, now: Instant, table: Vec<Process>, held: BTreeSet<u32>) {
        let before = self.snaps.back();
        let read = |p: &Process, now: Option<Duration>, then: fn(&Snap) -> &BTreeMap<Name, Duration>| {
            // Nothing was shown yet of a zombie born since the last table; its parent gets all of it.
            let born = || p.reading == Reading::Zombie && before.is_some_and(|s| s.table.iter().all(|q| name(q) != name(p)));
            Some((name(p), now.or_else(|| then(before?).get(&name(p)).copied()).or_else(|| born().then_some(Duration::ZERO))?))
        };
        let cpu = table.iter().filter_map(|p| read(p, p.cpu_time, |s| &s.cpu)).collect();
        let mut reaped: BTreeMap<_, _> = table.iter().filter_map(|p| read(p, p.reaped_cpu_time, |s| &s.reaped)).collect();
        let kept = |s: &&Snap| table.iter().any(|p| p.reaped_cpu_time.is_none() && s.reaped.contains_key(&name(p)));
        let up = before.filter(kept).map_or_default(|s| handed_up(s, &table));
        for n in table.iter().filter(|p| p.reaped_cpu_time.is_none()).map(name) {
            match (up.get(&n), reaped.get_mut(&n)) {
                (Some(Some(more)), Some(sum)) => *sum = sum.saturating_add(*more),
                (Some(None), _) => drop(reaped.remove(&n)),
                _ => {}
            }
        }
        let pgids = table.iter().map(|p| p.pgid).collect();
        self.snaps.push_back(Snap { at: now, cpu, reaped, pgids, held, table });
        // Keep the newest snapshot at least LIVE_WINDOW old, and every one after it.
        while self.snaps.len() > 2 && self.snaps.get(1).is_some_and(|s| now.saturating_duration_since(s.at) >= LIVE_WINDOW) {
            self.snaps.pop_front();
        }
        self.ended = match (self.snaps.front(), self.snaps.back()) {
            (Some(first), Some(last)) if self.snaps.len() > 1 => ended(first, last),
            _ => BTreeMap::new(),
        };
    }

    /// Forgets every table, as before the first: the daemon reads none while it has nothing to watch.
    pub fn clear(&mut self) {
        self.snaps.clear();
        self.ended.clear();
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
        let (live, ended) = match self.snaps.front() {
            Some(first) if self.snaps.len() > 1 => {
                let wall = last.at.saturating_duration_since(first.at).as_secs_f64();
                let used: f64 = procs
                    .iter()
                    .filter_map(|p| {
                        let now = p.cpu_time?;
                        // A process born inside the window counts from zero.
                        let then = first.cpu.get(&name(p)).copied().unwrap_or_default();
                        Some(now.saturating_sub(then).as_secs_f64())
                    })
                    .sum();
                let ended: f64 = procs.iter().filter_map(|p| self.ended.get(&name(p))).map(Duration::as_secs_f64).sum();
                if wall > 0.0 { (used / wall, ended / wall) } else { (0.0, 0.0) }
            }
            _ => (0.0, 0.0),
        };
        GroupReading { members, live, ended, rss_bytes, unread }
    }

    /// [`mem_holders`] of the newest table; empty before the first.
    pub fn mem_holders(&self) -> Vec<MemHolder> {
        self.snaps.back().map_or_default(|s| mem_holders(&s.table))
    }

    /// The processes of the newest table that may have the CPU time of a grant's processes of an earlier one: a build's
    /// wrapper waits for it from outside its group.
    fn heirs(&self) -> BTreeSet<Name> {
        let Some(last) = self.snaps.back() else { return BTreeSet::new() };
        let is: BTreeSet<Name> = last.table.iter().map(name).collect();
        let mut out = BTreeSet::new();
        for s in self.snaps.iter().rev().skip(1) {
            let by_pid: BTreeMap<u32, &Process> = s.table.iter().map(|p| (p.pid, p)).collect();
            out.extend(s.held.iter().flat_map(|g| tree(&s.table, *g)).filter_map(|p| heir(&by_pid, &is, p)));
        }
        out
    }

    /// Who runs outside the grants' groups and their descendants, by program name: the two that use the
    /// most cores, then the two with the most processes, none twice. The count finds a storm of
    /// processes each too short to be seen using a core, whose parents don't wait for them. Empty before the
    /// second table: one says nothing of cores. Whoever waited for a grant's processes has no ended children
    /// counted while a table shows those: which of that time was the grant's isn't known. A build too short for
    /// any table is still its wrapper's.
    pub fn outside(&self) -> Vec<Outside> {
        let (Some(first), Some(last)) = (self.snaps.front(), self.snaps.back()) else { return Vec::new() };
        if self.snaps.len() < 2 {
            return Vec::new();
        }
        let ours: BTreeSet<u32> = last.held.iter().flat_map(|g| tree(&last.table, *g)).map(|p| p.pid).collect();
        let heirs = self.heirs();
        let wall = last.at.saturating_duration_since(first.at).as_secs_f64();
        // Of each name: processes, CPU seconds, processes by group.
        let mut names: BTreeMap<&str, (usize, f64, BTreeMap<u32, usize>)> = BTreeMap::new();
        for p in last.table.iter().filter(|p| !ours.contains(&p.pid)) {
            let then = first.cpu.get(&name(p)).copied().unwrap_or_default();
            let used = p.cpu_time.map_or(0.0, |c| c.saturating_sub(then).as_secs_f64());
            let used = used + self.ended.get(&name(p)).filter(|_| !heirs.contains(&name(p))).map_or(0.0, Duration::as_secs_f64);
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
            reaped_cpu_time: Some(Duration::ZERO),
            rss_bytes: Some(1 << 20),
            reading: Reading::Full,
            command: "x".into(),
        }
    }

    /// No grant has a process group.
    fn none() -> BTreeSet<u32> {
        BTreeSet::new()
    }

    #[test]
    fn live_cpu_is_cpu_time_over_wall_time_and_a_reused_pid_starts_from_zero() {
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        s.observe(t0, vec![p(10, 1, 10, 100, 0), p(11, 10, 10, 100, 0), p(12, 1, 12, 100, 5000)], none());
        assert!(s.group(10).live.abs() < 1e-9, "one table: no live CPU yet");
        // Two seconds on: 10 used 2 s, 11 used 2 s (2 cores); 12 is another group. Pid 11 now
        // belongs to a new process (another start time) that used 1 s since it started.
        s.observe(t0 + Duration::from_secs(2), vec![p(10, 1, 10, 100, 2000), p(11, 10, 10, 101, 1000), p(12, 1, 12, 100, 9000)], none());
        let g = s.group(10);
        assert_eq!(g.members, 2);
        assert!((g.live - 1.5).abs() < 1e-9, "{g:?}");
        assert_eq!(g.rss_bytes, Some(2 << 20));
    }

    /// `q` with `ms` of CPU from the ended children it waited for.
    fn reaped(ms: u64, q: Process) -> Process {
        Process { reaped_cpu_time: Some(Duration::from_millis(ms)), ..q }
    }

    /// `live` and `ended` of group 10 after each table, one a second.
    fn cores(tables: Vec<Vec<Process>>) -> Vec<(f64, f64)> {
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        let read = |(i, table)| {
            s.observe(t0 + Duration::from_secs(i), table, none());
            let g = s.group(10);
            // To a thousandth, so that they compare as written.
            let round = |x: f64| (x * 1000.0).round() / 1000.0;
            (round(g.live), round(g.ended))
        };
        (0u64..).zip(tables).map(read).collect()
    }

    /// waaagh#1014: a job of processes too short for any table read as 0 cores, and as other programs'.
    #[test]
    fn processes_that_ran_between_two_tables_count_through_the_parent_that_waited() {
        // 11, a worker of the build 10, used 0.1 s itself and 3 s through children no table shows. 20 is another's.
        let table = |s: u64| vec![p(10, 1, 10, 1, 0), reaped(3000 * s, p(11, 10, 10, 1, 100 * s)), reaped(5000 * s, p(20, 1, 20, 1, 0))];
        assert_eq!(cores(vec![table(0), table(1), table(2)]), [(0.0, 0.0), (0.1, 3.0), (0.1, 3.0)]);
        // A worker born since the first table counts from zero.
        assert_eq!(cores(vec![vec![p(10, 1, 10, 1, 0)], table(1)])[1], (0.1, 3.0));
    }

    #[test]
    fn a_child_that_ran_for_long_adds_only_its_last_seconds_when_it_ends() {
        let shell = |ms| reaped(ms, p(10, 1, 10, 1, 0));
        // 12, below 11, used 60 s, one a second. Then both end, and 10 gets it all, with 0.4 s no table showed.
        let run = |s: u64| vec![shell(0), p(11, 10, 10, 1, 0), p(12, 11, 10, 1, 60_000 + 1000 * s)];
        let got = cores(vec![run(0), run(1), vec![shell(61_400)], vec![shell(61_400)], vec![shell(61_400)], vec![shell(61_400)]]);
        // 1.4 s of 2 since the first table, then of 3; and none of it once all tables are from after the end.
        assert_eq!(got, [(0.0, 0.0), (1.0, 0.0), (0.0, 0.7), (0.0, 0.467), (0.0, 0.133), (0.0, 0.0)]);
    }

    #[test]
    fn a_parent_that_waits_late_does_not_count_its_grandchildren_twice() {
        // 11 is `sh -c 'work'` and 12 the work, one core, 60 s so far. 12 ends, 11 waits for it and ends too, all between two
        // tables; 10 waits for 11 only when every table with 12 is out of the window.
        let work = |s: u64| vec![p(10, 1, 10, 1, 0), p(11, 10, 10, 1, 0), p(12, 11, 10, 1, 57_000 + 1000 * s)];
        let zombie = || vec![p(10, 1, 10, 1, 0), Process { ppid: 10, ..unreadable(11, 1, Reading::Zombie) }];
        let waited = || vec![reaped(60_500, p(10, 1, 10, 1, 0))];
        let got =
            cores(vec![work(0), work(1), work(2), work(3), zombie(), zombie(), zombie(), zombie(), waited(), waited(), waited(), waited()]);
        let used: Vec<f64> = got.iter().map(|(live, ended)| ((live + ended) * 1000.0).round() / 1000.0).collect();
        // The half second no table showed comes when 10 waits, over 3 s.
        assert_eq!(used, [0.0, 1.0, 1.0, 1.0, 0.667, 0.333, 0.0, 0.0, 0.167, 0.167, 0.167, 0.0]);
    }

    /// Processes of a random tree below 10, in steps of 10 ms: each works or not, starts children, ends once they are
    /// gone and is waited for at once or late. Returns the CPU seconds they used and those charged to the group.
    fn random_tree(seed: u64, mean_life: u64) -> (f64, f64) {
        struct S {
            row: Process,
            busy: bool,
            life: u64,
            waits: bool,
        }
        let mut x = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
        let mut below = move |n: u64| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x % n
        };
        let step = Duration::from_millis(10);
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        let mut all = vec![S { row: p(10, 1, 10, 1, 0), busy: false, life: u64::MAX, waits: true }];
        s.observe(t0, vec![all[0].row.clone()], none());
        let (mut pid, mut used, mut charged, mut at, mut last) = (11, 0.0, 0.0, 1000, 0);
        for ms in (10..80_000).step_by(10) {
            // It is quiet at the end, for the last windows to pass.
            let quiet = ms > 70_000;
            for i in 0..all.len() {
                if all[i].row.reading == Reading::Zombie {
                    continue;
                }
                if all[i].busy {
                    all[i].row.cpu_time = all[i].row.cpu_time.map(|c| c + step);
                    used += step.as_secs_f64();
                }
                if !quiet && all.len() < 40 && below(60) == 0 {
                    let row = p(pid, all[i].row.pid, 10, ms, 0);
                    all.push(S { row, busy: below(4) > 0, life: 1 + below(mean_life / 5), waits: below(4) > 0 });
                    pid += 1;
                }
                all[i].life = all[i].life.saturating_sub(1);
                let me = all[i].row.pid;
                if (all[i].life == 0 || quiet && me != 10) && all.iter().all(|c| c.row.ppid != me) {
                    all[i].row.reading = Reading::Zombie;
                }
            }
            let mut i = 0;
            while i < all.len() {
                let up = all.iter().position(|q| q.row.pid == all[i].row.ppid && q.row.reading != Reading::Zombie);
                match up.filter(|_| all[i].row.reading == Reading::Zombie) {
                    Some(up) if all[up].waits || quiet || below(500) == 0 => {
                        let gone = all[i].row.clone();
                        let time = [all[up].row.reaped_cpu_time, gone.cpu_time, gone.reaped_cpu_time].into_iter().flatten().sum();
                        all[up].row.reaped_cpu_time = Some(time);
                        all.remove(i);
                    }
                    _ => i += 1,
                }
            }
            if ms >= at {
                // As macOS gives it: a zombie has no times.
                let seen = |q: &S| {
                    if q.row.reading == Reading::Zombie {
                        Process { ppid: q.row.ppid, pgid: 10, ..unreadable(q.row.pid, q.row.start_time.as_secs(), Reading::Zombie) }
                    } else {
                        q.row.clone()
                    }
                };
                s.observe(t0 + Duration::from_millis(ms), all.iter().map(seen).collect(), none());
                let g = s.group(10);
                charged += (g.live + g.ended) * Duration::from_millis(ms - last).as_secs_f64();
                (last, at) = (ms, ms + 900 + below(400));
            }
        }
        (used, charged)
    }

    #[test]
    fn a_group_is_charged_what_its_processes_used_whoever_waits_and_when() {
        for life in [100, 1000, 8000] {
            for seed in 1..=20 {
                let (used, charged) = random_tree(seed, life);
                assert!(
                    (charged - used).abs() <= 0.05 * used + 1.0,
                    "life {life} ms, seed {seed}: used {used:.1} s, charged {charged:.1} s"
                );
            }
        }
    }

    #[test]
    fn a_child_first_seen_as_a_zombie_hides_nothing_of_its_parents() {
        // 12, a child of the worker 11, was born and ended between the first two tables: macOS gives no time for it.
        let zombie = || unreadable(12, 5, Reading::Zombie);
        let worker = |ms| vec![p(10, 1, 10, 1, 0), reaped(ms, p(11, 10, 10, 1, 0))];
        let with = |mut table: Vec<Process>| {
            table.push(Process { ppid: 11, ..zombie() });
            table
        };
        assert_eq!(cores(vec![with(worker(1000)), worker(2000)])[1], (0.0, 0.0), "there from the start: not known what it used");
        let got = cores(vec![worker(0), with(worker(1000)), worker(3000), worker(4000), worker(5000), worker(6000)]);
        assert_eq!(got[1..], [(0.0, 1.0), (0.0, 1.5), (0.0, 1.333), (0.0, 1.333), (0.0, 1.0)]);
    }

    #[test]
    fn a_shell_that_execs_counts_from_zero_again() {
        // 11 waited for 60 s of children, then replaced itself: macOS forgets them and keeps its start time.
        let table = |ms| vec![p(10, 1, 10, 1, 0), reaped(ms, p(11, 10, 10, 1, 0))];
        assert_eq!(cores(vec![table(60_000), table(0), table(2000)]), [(0.0, 0.0), (0.0, 0.0), (0.0, 1.0)]);
    }

    #[test]
    fn a_zombie_keeps_its_last_cpu_time_until_its_parent_waits() {
        // As macOS gives it: no CPU time, so a table with 11 as a zombie would forget its 60 s.
        let zombie = || unreadable(11, 1, Reading::Zombie);
        let (alive, waited) = (|| vec![p(10, 1, 10, 1, 0), p(11, 10, 10, 1, 60_000)], || vec![reaped(60_000, p(10, 1, 10, 1, 0))]);
        let ended = || vec![p(10, 1, 10, 1, 0), zombie()];
        assert_eq!(cores(vec![alive(), ended(), ended(), ended(), ended(), waited(), waited()]), [(0.0, 0.0); 7]);
    }

    #[test]
    fn time_that_cannot_be_told_from_what_was_shown_is_left_out() {
        // 11 is another user's: its time was never read, so the 60 s that 10 gets for it are not taken for new.
        let before = vec![p(10, 1, 10, 1, 0), unreadable(11, 1, Reading::Refused)];
        assert_eq!(cores(vec![before, vec![reaped(60_000, p(10, 1, 10, 1, 0))]]), [(0.0, 0.0); 2]);
        // Its parent's own time wasn't read before.
        let before = vec![Process { reaped_cpu_time: None, ..p(10, 1, 10, 1, 0) }];
        assert_eq!(cores(vec![before, vec![reaped(60_000, p(10, 1, 10, 1, 0))]]), [(0.0, 0.0); 2]);
        // An orphan's time goes to no one, and takes nothing from the group's other children.
        let before = vec![p(10, 1, 10, 1, 0), p(11, 1, 10, 1, 60_000)];
        assert_eq!(cores(vec![before, vec![reaped(2000, p(10, 1, 10, 1, 0))]]), [(0.0, 0.0), (0.0, 2.0)]);
        // Two that are each other's parent, as pids reused while the table was read can say.
        let before = vec![p(10, 1, 10, 1, 0), p(11, 12, 10, 1, 60_000), p(12, 11, 10, 1, 0)];
        assert_eq!(cores(vec![before, vec![p(10, 1, 10, 1, 0)]]), [(0.0, 0.0); 2]);
    }

    #[test]
    fn descendants_in_another_group_count_toward_cpu_but_not_membership() {
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        s.observe(t0, vec![p(10, 1, 10, 1, 0), p(20, 10, 20, 1, 0)], none());
        s.observe(t0 + Duration::from_secs(1), vec![p(10, 1, 10, 1, 0), p(20, 10, 20, 1, 1000)], none());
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
        s.observe(
            Fake::default().now(),
            [p(5, 1, 5, 1, 0), p(6, 5, 6, 1, 0), p(20, 5, 20, 1, 0)].into_iter().chain(build).collect(),
            none(),
        );
        assert_eq!(s.group(10).rss_bytes, Some(3 << 20), "10, 11 and 12");
    }

    fn unreadable(pid: u32, start: u64, reading: Reading) -> Process {
        Process { cpu_time: None, reaped_cpu_time: None, rss_bytes: None, reading, command: "sudo".into(), ..p(pid, 10, 10, start, 0) }
    }

    #[test]
    fn a_program_unread_in_two_tables_is_named_and_a_zombie_or_a_short_one_is_not() {
        // The answer after each table of the build 10 and one more process.
        let named = |tables: &[Process]| {
            let mut s = GroupSampler::default();
            let t0 = Fake::default().now();
            let mut out = Vec::new();
            for (i, q) in (0u64..).zip(tables) {
                s.observe(t0 + Duration::from_secs(i), vec![p(10, 1, 10, 1, 0), q.clone()], none());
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
            s.observe(Fake::default().now() + Duration::from_secs(i), vec![p(20, 1, 20, 1, 0), refused(1)], none());
        }
        assert_eq!(s.group(20).unread, None);
        assert_eq!(s.group(10).unread.as_deref(), Some("sudo"));
        assert_eq!((s.group(10).rss_bytes, s.group(30).rss_bytes), (None, None), "none read, and none there");
        // One in a group of its own, as `sudo` starts it on a terminal of its own.
        let mut s = GroupSampler::default();
        for i in 0..2 {
            let own = Process { pgid: 11, ..refused(1) };
            s.observe(Fake::default().now() + Duration::from_secs(i), vec![p(10, 1, 10, 1, 0), own], none());
        }
        assert_eq!(s.group(10).unread.as_deref(), Some("sudo"));
    }

    #[test]
    fn a_group_is_empty_when_no_process_has_its_pgid() {
        let mut s = GroupSampler::default();
        assert_eq!(s.group_alive(10), None);
        let t0 = Fake::default().now();
        // The leader exited; a child keeps the group alive after reparenting to pid 1.
        s.observe(t0, vec![p(11, 1, 10, 1, 0)], none());
        assert_eq!(s.group_alive(10), Some(true));
        s.observe(t0 + Duration::from_secs(1), vec![p(12, 1, 12, 1, 0)], none());
        assert_eq!(s.group_alive(10), Some(false));
    }

    /// waaagh#830: the daemon reads no table while idle and clears the sampler; the first grant
    /// after the gap reads 0 live until a second table, never CPU averaged over the idle spell.
    #[test]
    fn a_cleared_sampler_knows_nothing_until_two_new_tables() {
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        s.observe(t0, vec![p(10, 1, 10, 1, 0)], none());
        s.clear();
        assert_eq!(s.group_alive(10), None, "as before the first table");
        s.observe(t0 + Duration::from_secs(600), vec![p(10, 1, 10, 1, 600_000)], none());
        assert_eq!(s.group(10).live, 0.0, "one table: no live CPU yet");
        s.observe(t0 + Duration::from_secs(601), vec![p(10, 1, 10, 1, 600_500)], none());
        assert!((s.group(10).live - 0.5).abs() < 1e-9, "over the last second, not the idle ten minutes: {}", s.group(10).live);
    }

    #[test]
    fn only_about_three_seconds_of_tables_are_kept() {
        let t0 = Fake::default().now();
        let mut s = GroupSampler::default();
        for i in 0..10u64 {
            s.observe(t0 + Duration::from_secs(i), vec![p(10, 1, 10, 1, i * 1000)], none());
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
        s.observe(t0, vec![holds(9, mb(90_000), "gone")], none());
        let table = vec![
            holds(10, mb(5), "sh"),
            holds(11, mb(700), "rustc"),
            holds(12, None, "sudo"),
            holds(13, mb(40_000), "e2e"),
            holds(14, mb(700), "ld"),
        ];
        s.observe(t0 + Duration::from_secs(1), table, none());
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
        assert_eq!(s.outside(), []);
        let table = |ms: u64| {
            let mut t = vec![named(10, 10, 9 * ms, "rustc"), named(20, 20, 2 * ms, "fuzz"), named(30, 30, ms, "browser")];
            // A storm: many processes, none seen using a core.
            t.extend((100..160).map(|pid| named(pid, 99, 0, "sh")));
            t
        };
        s.observe(t0, table(0), BTreeSet::from([10]));
        assert_eq!(s.outside(), [], "one table has no cores in use yet");
        s.observe(t0 + Duration::from_secs(2), table(1000), BTreeSet::from([10]));
        let got = s.outside();
        let short: Vec<(&str, usize, u32)> = got.iter().map(|o| (o.command.as_str(), o.processes, o.pgid)).collect();
        assert_eq!(short, [("fuzz", 1, 20), ("browser", 1, 30), ("sh", 60, 99)], "the grant's rustc is not outside");
        assert!((got[0].cores - 1.0).abs() < 1e-9, "{got:?}");
        // The shells' own children, too short for a table, are theirs once they wait for them.
        let storm = table(2000).into_iter().map(|q| if q.pgid == 99 { reaped(500, q) } else { q }).collect();
        s.observe(t0 + Duration::from_secs(4), storm, BTreeSet::from([10]));
        let got = s.outside();
        assert_eq!((got[0].command.as_str(), got[0].pgid), ("sh", 99), "{got:?}");
        assert!((got[0].cores - 7.5).abs() < 1e-9, "30 s in 4: {got:?}");
    }

    /// waaagh#1017: a build's wrapper waits for it from outside its group, and was named for what the build used.
    #[test]
    fn who_waited_for_a_build_is_not_named_for_what_it_used() {
        let t0 = Fake::default().now();
        let named = |command: &str, q: Process| Process { command: command.into(), ..q };
        // The agent's shell 5, the wrapper 6, the build 10 with a child in a group of its own, and another's program.
        let shell = |ms| named("zsh", reaped(ms, p(5, 1, 5, 1, 0)));
        let wrapper = |ms| named("waaagh", reaped(ms, p(6, 5, 6, 1, 0)));
        let build = |ms| vec![named("cargo", p(10, 6, 10, 1, 0)), named("rustc", p(11, 10, 11, 1, ms))];
        let fuzz = |s: u64| named("fuzz", p(20, 1, 20, 1, 1000 * s));
        // The first name and the cores of `zsh` and `waaagh` after each table, one a second.
        let blamed = |tables: Vec<(Vec<Process>, BTreeSet<u32>)>| {
            let mut s = GroupSampler::default();
            let mut out = Vec::new();
            for (i, (mut table, held)) in (0u64..).zip(tables) {
                table.push(fuzz(i));
                s.observe(t0 + Duration::from_secs(i), table, held);
                let got = s.outside();
                let wrong: f64 = got.iter().filter(|o| ["zsh", "waaagh"].contains(&o.command.as_str())).map(|o| o.cores).sum();
                out.push((got.first().map_or(String::new(), |o| o.command.clone()), (wrong * 1000.0).round() / 1000.0));
            }
            out
        };
        let runs = |ms| ([vec![shell(0), wrapper(0)], build(ms)].concat(), BTreeSet::from([10]));
        let fuzz_only = ("fuzz".to_owned(), 0.0);
        // The wrapper waits for the build, then ends too and its shell waits for it.
        let waits = || (vec![shell(0), wrapper(20_000)], none());
        let gone = || (vec![shell(20_000)], none());
        assert_eq!(blamed(vec![runs(0), runs(8000), waits(), gone(), gone(), gone()])[1..], vec![fuzz_only.clone(); 5]);
        // A build that began after the oldest table, and one whose wrapper is a zombie: macOS gives no times for it.
        let before = || (vec![shell(0), wrapper(0)], none());
        assert_eq!(blamed(vec![before(), runs(8000), waits(), gone()])[1..], vec![fuzz_only.clone(); 3]);
        let zombie = || (vec![shell(0), named("waaagh", Process { ppid: 5, pgid: 6, ..unreadable(6, 1, Reading::Zombie) })], none());
        assert_eq!(blamed(vec![runs(0), runs(8000), zombie(), gone()])[1..], vec![fuzz_only; 3]);
        // Once no table shows the build, the shell's other children are its own again.
        let storm = |ms: u64| (vec![shell(20_000 + ms)], none());
        let got = blamed(vec![runs(0), gone(), gone(), gone(), storm(0), storm(9000)]);
        assert_eq!(got[5], ("zsh".to_owned(), 3.0), "{got:?}");
    }
}
