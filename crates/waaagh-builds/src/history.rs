//! History (docs/build-scheduler.md, section 4): per key, the last 20 runs' wall time, CPU seconds,
//! peak tree RSS and cores; from them a build's estimated time at `n` cores and its memory peak.
//!
//! The daemon appends one [`Run`] a line to `build-daemon/history.jsonl` and reads the file at its start and
//! when it forgets a key;
//! this module only holds and summarizes the runs.

use std::collections::{BTreeMap, VecDeque};

use serde::{Deserialize, Serialize};

use crate::protocol::{HistoryEntry, Kind, Tool};
use crate::script;

/// Runs kept per key.
pub const RUNS_KEPT: usize = 20;
/// Lines of `history.jsonl` past which it is compacted.
pub const FILE_CAP: usize = 10_000;
/// Lines a compaction keeps, the newest.
pub const FILE_KEEP: usize = 5_000;
/// The peak used for admission is the largest recent peak times this.
pub const PEAK_MARGIN: f64 = 1.2;
/// A key's largest peak is an outlier when it is over this many times the next largest of its runs...
pub const OUTLIER_TIMES: u64 = 4;
/// ...that one taken for at least this many MB: a jump below 4 GB costs little either way...
pub const OUTLIER_LEAST_MB: u64 = 1024;
/// ...and at least this many runs came after it. Until then it counts in full: the key may really
/// have grown.
pub const OUTLIER_AFTER: usize = 3;
/// An outlier counts for at most this many times the next largest.
pub const OUTLIER_CAP: u64 = 2;
/// A script without runs of its own is judged by the others of its shell once there are this many.
pub const WIDE_RUNS: usize = 5;
/// A key's name is cut to about this many bytes, so that a line of the protocol holds it.
pub const NAME_MAX: usize = 1000;

/// What a run is learned under: `(repo, tool, kind, argv without paths and filters, warm|cold)`.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct Key {
    pub repo: String,
    pub tool: Tool,
    pub kind: Kind,
    pub argv: Vec<String>,
    /// A run is cold when its target dir is missing or its lock file changed since the key's last run.
    pub cold: bool,
}

impl Key {
    /// The key of every command of the same shell or interpreter with the same options, the
    /// lines of an older daemon included; `None` for any other program.
    fn wide(&self) -> Option<Key> {
        Some(Key { argv: script::wide(&self.argv)?, ..self.clone() })
    }

    /// One line naming the key, for `history` and logs. Past [`NAME_MAX`] it is cut and ends in a hash
    /// of the whole.
    pub fn name(&self) -> String {
        let t = serde_json::to_value(self.tool).ok().and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default();
        let k = serde_json::to_value(self.kind).ok().and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default();
        let name = format!("{} {t} {k} [{}] {}", self.repo, self.argv.join(" "), if self.cold { "cold" } else { "warm" });
        if name.len() <= NAME_MAX {
            return name;
        }
        format!("{}… {}", name.get(..name.floor_char_boundary(NAME_MAX)).unwrap_or_default(), script::hash(&name))
    }
}

/// One ended run: a line of `history.jsonl`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Run {
    pub key: Key,
    pub wall_s: f64,
    pub cpu_s: f64,
    /// Its memory peak; without one, and in an older daemon's line with 0 here, no sample saw the run
    /// ([`Run::peak`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peak_rss_mb: Option<u64>,
    /// In place of `peak_rss_mb` where the memory of some of its programs couldn't be read: the peak of the
    /// rest. A daemon that doesn't know the field needs `peak_rss_mb`, so it skips the line.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peak_at_least_mb: Option<u64>,
    pub peak_parallelism: f64,
    pub cores: u32,
    pub exit_code: i32,
    /// Seconds from asking to the grant; `None` in a line of an older daemon.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waited_s: Option<f64>,
    /// When it ended, in Unix seconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_unix: Option<u64>,
    /// The core-seconds it held; less than `wall_s × cores` when it gave cores back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub held_core_s: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lane: Option<String>,
}

/// What a run says of the memory its key needs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunPeak {
    /// All of it was read.
    Read(u64),
    /// Some of its programs couldn't be read: it used this much or more.
    AtLeast(u64),
    /// No sample saw it.
    Unseen,
}

impl RunPeak {
    /// The MB that were read; 0 where none were.
    pub fn mb(self) -> u64 {
        match self {
            RunPeak::Read(mb) | RunPeak::AtLeast(mb) => mb,
            RunPeak::Unseen => 0,
        }
    }
}

impl Run {
    pub fn peak(&self) -> RunPeak {
        match (self.peak_at_least_mb, self.peak_rss_mb) {
            (Some(mb), _) => RunPeak::AtLeast(mb),
            (None, Some(mb)) if mb > 0 => RunPeak::Read(mb),
            _ => RunPeak::Unseen,
        }
    }
}

/// The defaults before a key has history: settings, replaced by the first run.
pub fn default_time_s(kind: Kind) -> f64 {
    match kind {
        Kind::Check | Kind::Lint | Kind::Doc => 60.0,
        Kind::Test | Kind::Bench | Kind::Device => 600.0,
        Kind::Build | Kind::Other => 300.0,
    }
}

fn p50(mut xs: Vec<f64>) -> Option<f64> {
    if xs.is_empty() {
        return None;
    }
    xs.sort_by(f64::total_cmp);
    xs.get(xs.len() / 2).copied()
}

/// What history says about one key, enough to estimate its time at any core count.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Estimate {
    /// The wall time it takes even with every core: the p50 of runs granted all `C` cores, else of
    /// every run (an over-estimate, so that a build without such runs borrows less readily).
    pub wall_floor_s: f64,
    pub p50_cpu_s: f64,
}

impl Estimate {
    /// `est_time(n) = max(p50_wall_at_C, p50_cpu_s / n)`.
    pub fn at(&self, n: u32) -> f64 {
        self.wall_floor_s.max(self.p50_cpu_s / f64::from(n.max(1)))
    }
}

/// The memory peak to admit a build with.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Peak {
    pub mb: u64,
    /// From runs of its key, not a default.
    pub learned: bool,
}

/// `mb` with [`PEAK_MARGIN`].
fn with_margin(mb: u64) -> u64 {
    // A peak is far below 2^52 MB, so the float round trip is exact enough.
    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a positive peak in MB, well within u64")]
    let scaled = (mb as f64 * PEAK_MARGIN).ceil() as u64;
    scaled
}

/// One run's peak among those of its key.
#[derive(Debug, Clone, Copy)]
struct Seen {
    mb: u64,
    /// All of its memory was read; else it is a lower bound.
    read: bool,
    /// It ended with exit code 0.
    ok: bool,
}

/// The peaks of a key's runs, oldest first: the last [`RUNS_KEPT`] that were read, and the lower bounds with
/// fewer than that many read ones after them. A lower bound takes no other peak's place and doesn't count as
/// a run that came after an outlier, so with it the key never needs less than without it.
#[derive(Debug, Clone, Default)]
struct Peaks(VecDeque<Seen>);

impl Peaks {
    fn read(&mut self, mb: u64, ok: bool) {
        self.0.push_back(Seen { mb, read: true, ok });
        while self.0.iter().skip(1).filter(|p| p.read).count() >= RUNS_KEPT {
            self.0.pop_front();
        }
    }

    fn at_least(&mut self, mb: u64) {
        self.0.push_back(Seen { mb, read: false, ok: false });
        // Only the two largest peaks count, and the bounds since the last read peak age together: two of
        // them say all, however many runs there are.
        let since = self.0.iter().rposition(|p| p.read).map_or(0, |i| i.saturating_add(1));
        if self.0.len().saturating_sub(since) > 2
            && let Some((least, _)) = self.0.iter().enumerate().skip(since).min_by_key(|(_, p)| p.mb)
        {
            self.0.remove(least);
        }
    }

    /// What the runs say their key needs: their largest peak, or less where that is an outlier, and then
    /// `true`. A run that failed may have stopped before it needed much: it doesn't count as one that
    /// came after.
    fn needs_mb(&self) -> Option<(u64, bool)> {
        let (at, top) = self.0.iter().map(|p| p.mb).enumerate().max_by_key(|(_, p)| *p)?;
        let next = self.0.iter().enumerate().filter(|(i, _)| *i != at).map(|(_, p)| p.mb).fold(OUTLIER_LEAST_MB, u64::max);
        let after = self.0.iter().skip(at.saturating_add(1)).filter(|p| p.read && p.ok).count();
        let outlier = after >= OUTLIER_AFTER && top > next.saturating_mul(OUTLIER_TIMES);
        Some((if outlier { next.saturating_mul(OUTLIER_CAP) } else { top }, outlier))
    }

    /// Whether any was read in full.
    fn any_read(&self) -> bool {
        self.0.iter().any(|p| p.read)
    }

    fn largest(&self, read: bool) -> Option<u64> {
        self.0.iter().filter(|p| p.read == read).map(|p| p.mb).max()
    }
}

/// The lines of `history.jsonl` left once the runs of the key named `name` are forgotten, those over
/// `over_mb` only where it is given, and how many went. A line that doesn't parse stays: a newer
/// daemon may know it.
pub fn forget<'a>(text: &'a str, name: &str, over_mb: Option<u64>) -> (Vec<&'a str>, usize) {
    let goes = |line: &str| {
        serde_json::from_str::<Run>(line).is_ok_and(|r| over_mb.is_none_or(|mb| r.peak().mb() > mb) && r.key.name().trim() == name.trim())
    };
    let kept: Vec<&str> = text.lines().filter(|l| !goes(l)).collect();
    let gone = text.lines().count().saturating_sub(kept.len());
    (kept, gone)
}

/// What is known of one key.
#[derive(Debug, Clone, Default)]
struct Learned {
    /// The last [`RUNS_KEPT`] runs, for their times. A run with memory that couldn't be read isn't among
    /// them: its CPU time is too low as well.
    runs: VecDeque<Run>,
    peaks: Peaks,
}

impl Learned {
    fn record(&mut self, run: Run) {
        match run.peak() {
            RunPeak::AtLeast(mb) => return self.peaks.at_least(mb),
            RunPeak::Read(mb) => self.peaks.read(mb, run.exit_code == 0),
            RunPeak::Unseen => {}
        }
        self.runs.push_back(run);
        while self.runs.len() > RUNS_KEPT {
            self.runs.pop_front();
        }
    }
}

/// What the runs of every key taught.
#[derive(Debug, Clone, Default)]
pub struct History {
    keys: BTreeMap<Key, Learned>,
    /// The same of each shell's and interpreter's commands together ([`Key::wide`]), without lower bounds:
    /// what one script needs at least says nothing of another.
    wide: BTreeMap<Key, Learned>,
}

impl History {
    /// Records an ended run.
    pub fn record(&mut self, run: Run) {
        if let Some(wide) = run.key.wide().filter(|_| !matches!(run.peak(), RunPeak::AtLeast(_))) {
            self.wide.entry(wide).or_default().record(run.clone());
        }
        self.keys.entry(run.key.clone()).or_default().record(run);
    }

    /// History read from `history.jsonl`'s lines; a line that doesn't parse is skipped.
    pub fn from_lines<'a>(lines: impl IntoIterator<Item = &'a str>) -> Self {
        let mut h = History::default();
        for line in lines {
            if let Ok(run) = serde_json::from_str::<Run>(line) {
                h.record(run);
            }
        }
        h
    }

    /// The estimate of `key` on a host of `cpus` cores, or `None` without history: such a key
    /// doesn't borrow, and its waits use [`default_time_s`]. The wall floor is the median of the runs
    /// granted `cpus` cores, or of all its runs when none was (the owner's decision of 2026-12-21).
    /// A script without runs of its own is taken for the median of its shell's.
    pub fn estimate(&self, key: &Key, cpus: u32) -> Option<Estimate> {
        let own = self.keys.get(key).filter(|l| !l.runs.is_empty());
        let runs = &own.or_else(|| self.wide.get(&key.wide()?))?.runs;
        let at_c: Vec<f64> = runs.iter().filter(|r| r.cores >= cpus).map(|r| r.wall_s).collect();
        let wall_floor_s = p50(at_c).or_else(|| p50(runs.iter().map(|r| r.wall_s).collect()))?;
        let p50_cpu_s = p50(runs.iter().map(|r| r.cpu_s).collect())?;
        Some(Estimate { wall_floor_s, p50_cpu_s })
    }

    /// The memory peak to admit `key` with, its margin included: what its last runs say it needs
    /// ([`OUTLIER_TIMES`] and the rest). Without any it is `default_mb`, or for a script what nine of
    /// ten of its shell's last runs stayed within, if that is more; and so it is for one with nothing but lower
    /// bounds, unless they are over that.
    pub fn peak(&self, key: &Key, default_mb: u64) -> Peak {
        let own = self.keys.get(key).map(|l| &l.peaks);
        let need = own.and_then(Peaks::needs_mb);
        if let Some((mb, outlier)) = need.filter(|_| own.is_some_and(Peaks::any_read)) {
            // One large run is no reason to reserve less than for a key that never ran.
            let least = if outlier { default_mb } else { 0 };
            return Peak { mb: with_margin(mb).max(least), learned: true };
        }
        let others = key.wide().and_then(|k| self.wide.get(&k)).map(|l| &l.peaks.0).filter(|q| q.len() >= WIDE_RUNS).and_then(|q| {
            let mut mb: Vec<u64> = q.iter().map(|p| p.mb).collect();
            mb.sort_unstable();
            mb.get(mb.len().saturating_sub(1).saturating_mul(9) / 10).copied()
        });
        let guess = others.map_or(default_mb, |mb| with_margin(mb).max(default_mb));
        match need.map(|(mb, _)| with_margin(mb)) {
            Some(mb) if mb > guess => Peak { mb, learned: true },
            _ => Peak { mb: guess, learned: false },
        }
    }

    /// The `history` operation's answer, filtered by repository.
    pub fn entries(&self, repo: Option<&str>) -> Vec<HistoryEntry> {
        self.keys
            .iter()
            .filter(|(k, _)| repo.is_none_or(|r| k.repo == r))
            .map(|(k, l)| HistoryEntry {
                key: k.name(),
                runs: u32::try_from(l.runs.len()).unwrap_or(u32::MAX),
                p50_wall_s: p50(l.runs.iter().map(|r| r.wall_s).collect()).unwrap_or(0.0),
                p50_cpu_s: p50(l.runs.iter().map(|r| r.cpu_s).collect()).unwrap_or(0.0),
                peak_rss_mb: l.peaks.largest(true).unwrap_or(0),
                peak_at_least_mb: l.peaks.largest(false),
            })
            .collect()
    }
}

/// Of a file of `lines` lines, how many leading lines a compaction drops: none until it passes
/// [`FILE_CAP`], then all but the newest [`FILE_KEEP`].
pub fn compaction_drop(lines: usize) -> usize {
    if lines > FILE_CAP { lines.saturating_sub(FILE_KEEP) } else { 0 }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key() -> Key {
        Key { repo: "o/r".into(), tool: Tool::Cargo, kind: Kind::Build, argv: vec!["cargo".into(), "build".into()], cold: false }
    }

    fn run(wall_s: f64, cpu_s: f64, cores: u32, peak_rss_mb: u64) -> Run {
        Run {
            key: key(),
            wall_s,
            cpu_s,
            peak_rss_mb: Some(peak_rss_mb),
            peak_at_least_mb: None,
            peak_parallelism: 1.0,
            cores,
            exit_code: 0,
            waited_s: None,
            ended_unix: None,
            held_core_s: None,
            lane: None,
        }
    }

    #[test]
    fn no_history_no_estimate() {
        let h = History::default();
        assert_eq!(h.estimate(&key(), 16), None);
        assert_eq!(h.peak(&key(), 4096), Peak { mb: 4096, learned: false });
        assert!((default_time_s(Kind::Check) - 60.0).abs() < f64::EPSILON);
    }

    #[test]
    fn time_is_the_larger_of_the_wall_floor_and_cpu_over_cores() {
        let mut h = History::default();
        h.record(run(40.0, 320.0, 16, 1000));
        h.record(run(100.0, 320.0, 4, 1500));
        let e = h.estimate(&key(), 16).expect("history");
        // The floor is the run at all 16 cores; 320 CPU seconds over 4 cores is 80 s.
        assert!((e.wall_floor_s - 40.0).abs() < 1e-9);
        assert!((e.at(4) - 80.0).abs() < 1e-9);
        assert!((e.at(16) - 40.0).abs() < 1e-9);
        assert_eq!(h.peak(&key(), 1).mb, 1800);
    }

    #[test]
    fn only_the_last_twenty_runs_count() {
        let mut h = History::default();
        h.record(run(1.0, 1.0, 16, 9000));
        for _ in 0..RUNS_KEPT {
            h.record(run(1.0, 1.0, 16, 100));
        }
        assert_eq!(h.peak(&key(), 1).mb, 120);
        assert_eq!(h.entries(Some("o/r")).first().map(|e| e.runs), Some(20));
        assert_eq!(h.entries(Some("x/y")), []);
    }

    fn peaks(mb: &[u64]) -> History {
        let mut h = History::default();
        for mb in mb {
            h.record(run(1.0, 1.0, 2, *mb));
        }
        h
    }

    /// waaagh#871: one run of 55,861 MB among runs of 0 to 4,245 asked for 67,034 MB for 20 runs.
    #[test]
    fn one_peak_far_above_the_others_counts_in_full_for_three_runs_then_for_twice_the_next() {
        let need = |mb: &[u64]| peaks(mb).peak(&key(), 1).mb;
        assert_eq!(need(&[900, 4_245, 55_861]), 67_034);
        assert_eq!(need(&[900, 4_245, 55_861, 1, 800]), 67_034);
        assert_eq!(need(&[900, 4_245, 55_861, 1, 800, 700]), 10_188, "4,245 × 2 × 1.2");
        assert_eq!(need(&[900, 4_245, 55_861, 0, 800, 700]), 67_034, "no sample saw the run of 0 MB (waaagh#877)");
        // It came again: that is how the key is.
        assert_eq!(need(&[900, 55_861, 0, 800, 700, 52_000, 1, 1, 1]), 67_034);
        // Four times the next is no outlier, nor is a small one, nor a key that grew.
        assert_eq!(need(&[4_000, 16_000, 1, 1, 1]), 19_200);
        assert_eq!(need(&[1, 4_096, 1, 1, 1]), 4_916);
        assert_eq!(need(&[500, 60_000, 60_000, 60_000, 60_000]), 72_000);
        assert_eq!(need(&[60_000]), 72_000);
    }

    /// Failed runs say little of what the key needs, and one large run never makes it less than the default.
    #[test]
    fn an_outlier_outlasts_failed_runs_and_never_asks_for_less_than_the_default() {
        let mut h = peaks(&[20_000]);
        for mb in [300, 200, 250] {
            h.record(Run { exit_code: 101, ..run(1.0, 1.0, 2, mb) });
        }
        assert_eq!(h.peak(&key(), 4_096).mb, 24_000);
        assert_eq!(peaks(&[20_000, 300, 200, 250]).peak(&key(), 4_096).mb, 4_096);
        assert_eq!(peaks(&[300, 200, 250]).peak(&key(), 4_096).mb, 360, "without an outlier, what the runs used");
    }

    fn at_least(mb: u64) -> Run {
        Run { peak_rss_mb: None, peak_at_least_mb: Some(mb), ..run(1.0, 1.0, 2, 0) }
    }

    fn unseen() -> Run {
        Run { peak_rss_mb: None, ..run(0.1, 0.0, 2, 0) }
    }

    fn after(runs: &[Run]) -> History {
        let mut h = History::default();
        for r in runs {
            h.record(r.clone());
        }
        h
    }

    /// waaagh#877: 3,000 MB beside a program that couldn't be read reserved the default, 2,048 MB.
    #[test]
    fn a_lower_bound_raises_the_reservation_and_never_lowers_it() {
        let need = |runs: &[Run]| after(runs).peak(&key(), 2_048);
        assert_eq!(need(&[at_least(3_000)]), Peak { mb: 3_600, learned: true });
        assert_eq!(need(&[at_least(300)]), Peak { mb: 2_048, learned: false }, "it may have used the default");
        let real = |mb| run(1.0, 1.0, 2, mb);
        assert_eq!(need(&[real(500), at_least(3_000)]).mb, 3_600);
        assert_eq!(need(&[real(3_000), at_least(500)]).mb, 3_600);
        assert_eq!(need(&[real(3_000), real(500), at_least(9)]).mb, 3_600);
        // Bounds are no runs that came after an outlier, and take no read peak's place.
        let mut many = vec![real(60_000)];
        many.extend(vec![at_least(100); 50]);
        assert_eq!(need(&many).mb, 72_000);
        let mixed = |first: u64, times: usize| {
            let pairs = std::iter::repeat_n([real(100), at_least(100)], times).flatten();
            need(&std::iter::once(real(first)).chain(pairs).collect::<Vec<_>>()).mb
        };
        assert_eq!((mixed(60_000, 2), mixed(60_000, 3)), (72_000, 2_458), "after 3 read runs, not 3 of any sort");
        assert_eq!((mixed(3_000, 19), mixed(3_000, 20)), (3_600, 120), "one of the last 20 that were read");
        // Its time says too little as well.
        assert_eq!(after(&[at_least(3_000)]).estimate(&key(), 16), None);
        assert_eq!(after(&[real(1), at_least(1)]).entries(None).first().map(|e| (e.runs, e.peak_at_least_mb)), Some((1, Some(1))));
    }

    /// A lower bound goes as a read peak does: after 20 read ones, or as an outlier after 3.
    #[test]
    fn a_lower_bound_ages_by_read_peaks_only() {
        let need = |first: u64, then: &[Run]| {
            let runs: Vec<Run> = std::iter::once(at_least(first)).chain(then.iter().cloned()).collect();
            after(&runs).peak(&key(), 2_048).mb
        };
        let small = run(1.0, 1.0, 2, 900);
        assert_eq!(need(3_000, &vec![small.clone(); RUNS_KEPT - 1]), 3_600);
        assert_eq!(need(3_000, &vec![small.clone(); RUNS_KEPT]), 1_080);
        assert_eq!(need(3_000, &vec![unseen(); 99]), 3_600);
        assert_eq!(need(3_000, &vec![at_least(1); 99]), 3_600);
        assert_eq!(need(60_000, &vec![small.clone(); 2]), 72_000);
        assert_eq!(need(60_000, &vec![small.clone(); 3]), 2_458, "twice 1,024 MB");
        // It came twice before a read one: no outlier.
        assert_eq!(need(60_000, &[vec![at_least(50_000), at_least(9)], vec![small; 5]].concat()), 72_000);
    }

    /// waaagh#877: 20 runs too short to be sampled made a key of 9,000 MB ask for 0 MB.
    #[test]
    fn a_run_no_sample_saw_says_nothing_of_memory() {
        let zero = run(0.1, 0.0, 2, 0);
        for short in [unseen(), zero] {
            assert_eq!(short.peak(), RunPeak::Unseen, "an older daemon wrote 0");
            let h = after(&vec![short.clone(); 3]);
            assert_eq!(h.peak(&key(), 4_096), Peak { mb: 4_096, learned: false });
            assert_eq!(h.estimate(&key(), 16).map(|e| e.wall_floor_s), Some(0.1), "its time counts");
            let mut runs = vec![run(1.0, 1.0, 2, 9_000)];
            runs.extend(vec![short; 2 * RUNS_KEPT]);
            assert_eq!(after(&runs).peak(&key(), 4_096), Peak { mb: 10_800, learned: true });
        }
    }

    /// What an older daemon needs of a line: it skips one without `peak_rss_mb`, and keeps it when it
    /// rewrites the file. It would take a lower bound there for a real peak.
    #[test]
    fn an_older_daemon_skips_the_lines_without_a_read_peak() {
        let fields = |r: &Run| serde_json::to_value(r).expect("json").as_object().map(|o| o.keys().cloned().collect::<Vec<_>>());
        let has = |r: &Run, f: &str| fields(r).is_some_and(|k| k.iter().any(|k| k == f));
        for r in [at_least(3_000), unseen()] {
            assert!(!has(&r, "peak_rss_mb"), "{:?}", fields(&r));
            let line = serde_json::to_string(&r).expect("json");
            assert_eq!(serde_json::from_str::<Run>(&line).expect("reads back"), r);
        }
        let whole = run(1.0, 1.0, 2, 5);
        assert!(has(&whole, "peak_rss_mb") && !has(&whole, "peak_at_least_mb"));
        let lines = [at_least(3_000), unseen(), whole].map(|r| serde_json::to_string(&r).expect("json"));
        let text = lines.join("\n");
        assert_eq!(forget(&text, &key().name(), Some(2_999)).1, 1, "a lower bound is over it too");
        assert_eq!(forget(&text, &key().name(), None).1, 3);
    }

    fn script(argv: &[&str], peak_rss_mb: u64) -> Run {
        let argv: Vec<String> = argv.iter().map(|a| (*a).to_owned()).collect();
        let key = Key { tool: Tool::Generic, kind: Kind::Other, argv: crate::adapter::key_argv(&argv), ..key() };
        Run { key, ..run(8.0, 4.0, 2, peak_rss_mb) }
    }

    /// Two scripts share nothing but, for one that never ran, a guess that no single run decides.
    #[test]
    fn a_script_learns_from_its_own_runs_and_a_new_one_from_most_of_the_others() {
        let mut h = History::default();
        let (new, big) = (script(&["bash", "-c", "make all"], 0).key, script(&["bash", "-c", "big"], 55_861));
        h.record(big.clone());
        let default = Peak { mb: 2_048, learned: false };
        assert_eq!(h.peak(&new, 2_048), default, "one run of another script says nothing");
        for i in 0..18 {
            h.record(script(&["bash", "-c", &format!("s{i}")], 100 * i));
        }
        h.record(script(&["bash", "-c", "last"], 3_000));
        // The last 20: 55,861, 3,000, then 1,700 at most.
        assert_eq!(h.peak(&new, 2_048), Peak { mb: 2_048, learned: false }, "1,700 × 1.2 is under the default");
        assert_eq!(h.peak(&new, 1_000).mb, 2_040);
        assert_eq!(h.peak(&big.key, 2_048), Peak { mb: 67_034, learned: true });
        assert_eq!(h.estimate(&new, 16).map(|e| e.wall_floor_s), Some(8.0), "the median of its shell's runs");
        assert_eq!(h.peak(&script(&["python3", "x.py"], 0).key, 2_048), default);
    }

    /// The lines of a daemon before waaagh#871 mostly have `bash -c` alone; one after it writes the hash
    /// where an older daemon reads any other word.
    /// waaagh#871: `timeout 600` was one key for all it ran, so one large run spoke for the others.
    #[test]
    fn a_large_run_under_a_time_limit_says_nothing_of_other_commands_under_it() {
        let mut h = History::default();
        h.record(script(&["timeout", "600", "just", "big"], 55_861));
        let peak = |argv: &[&str]| h.peak(&script(argv, 0).key, 2_048);
        assert_eq!(peak(&["timeout", "600", "just", "small"]), Peak { mb: 2_048, learned: false });
        assert_eq!(peak(&["timeout", "60", "just", "big"]), Peak { mb: 67_034, learned: true });
    }

    #[test]
    fn older_lines_teach_new_scripts_and_newer_lines_read_as_older_ones() {
        let old = r#"{"key":{"repo":"o/r","tool":"generic","kind":"other","argv":["bash","-c"],"cold":false},"wall_s":5.0,"cpu_s":9.0,"peak_rss_mb":4000,"peak_parallelism":2.0,"cores":4,"exit_code":0}"#;
        let h = History::from_lines([old; 5]);
        let new = script(&["bash", "-c", "make all"], 1);
        assert_eq!(h.peak(&new.key, 2_048), Peak { mb: 4_800, learned: false });
        let v: serde_json::Value = serde_json::to_value(&new).expect("json");
        assert_eq!(v["key"]["argv"].as_array().map(Vec::len), Some(3));
        let fields = |v: &serde_json::Value| v.as_object().map(|o| o.keys().cloned().collect::<Vec<_>>());
        let was: serde_json::Value = serde_json::from_str(old).expect("json");
        assert_eq!((fields(&v), fields(&v["key"])), (fields(&was), fields(&was["key"])), "no field an older daemon lacks");
    }

    #[test]
    fn forget_drops_a_keys_lines_and_keeps_what_it_cannot_read() {
        let line = |r: &Run| serde_json::to_string(r).expect("json");
        let (small, big, other) = (line(&run(1.0, 1.0, 2, 10)), line(&run(1.0, 1.0, 2, 9_000)), line(&script(&["bash", "x.sh"], 9_000)));
        let text = [small.as_str(), "a newer daemon's", &big, &other].join("\n");
        let name = key().name();
        assert_eq!(forget(&text, &name, Some(9_000)).1, 0);
        assert_eq!(forget(&text, &name, Some(8_999)), (vec![small.as_str(), "a newer daemon's", &other], 1));
        assert_eq!(forget(&text, &format!(" {name}\n"), None), (vec!["a newer daemon's", other.as_str()], 2));
        assert_eq!(forget(&text, "cargo", None).1, 0, "the whole name, not a part");
    }

    #[test]
    fn a_long_name_is_cut_and_still_its_own() {
        let long = |end: &str| Key { argv: vec!["é".repeat(3_000), end.into()], ..key() }.name();
        assert!(long("a").len() < NAME_MAX + 30, "{}", long("a").len());
        assert_ne!(long("a"), long("b"));
        assert_eq!(key().name(), "o/r cargo build [cargo build] warm");
    }

    /// A daemon reads the lines of the one before it, which had none of the later fields.
    #[test]
    fn a_line_of_an_older_daemon_reads_back() {
        let old = r#"{"key":{"repo":"","tool":"cargo","kind":"build","argv":["cargo","build"],"cold":false},"wall_s":5.0,"cpu_s":9.0,"peak_rss_mb":1,"peak_parallelism":2.0,"cores":4,"exit_code":0}"#;
        let run: Run = serde_json::from_str(old).expect("reads");
        assert_eq!((run.waited_s, run.ended_unix, run.held_core_s, run.lane), (None, None, None, None));
    }

    #[test]
    fn lines_read_back_and_bad_ones_are_skipped() {
        let line = serde_json::to_string(&run(5.0, 10.0, 8, 64)).expect("json");
        let h = History::from_lines([line.as_str(), "not json", ""]);
        assert!(h.estimate(&key(), 16).is_some());
    }

    mod props {
        use super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        /// A run of one of two scripts of the same shell: which, what is known of its peak, MB, failed.
        type Made = (bool, u32, u32, bool);

        fn made((other, sort, mb, failed): &Made) -> Run {
            let r = script(&["bash", "-c", if *other { "a" } else { "b" }], 0);
            let mb = u64::from(*mb);
            let (read, least) = match sort {
                0 => (None, None),
                1 => (None, Some(mb)),
                _ => (Some(mb), None),
            };
            Run { peak_rss_mb: read, peak_at_least_mb: least, exit_code: i32::from(*failed), ..r }
        }

        /// The rule of waaagh#877: whatever came before a lower bound and comes after it, no reservation is
        /// less than without it.
        #[test]
        fn no_reservation_is_less_for_a_lower_bound() {
            let mb = || gens::one_of([gens::u32_range(1..=6_000), gens::u32_range(1..=100_000)]);
            let run = gens::tuple((gens::bool(), gens::u32_range(0..=5), mb(), gens::bool()));
            property((gens::vec(run, 0..=60), mb(), gens::u32_range(0..=60)), |_cx, (runs, bound, at): (Vec<Made>, u32, u32)| {
                let without: Vec<Run> = runs.iter().map(made).collect();
                let mut with = without.clone();
                with.insert(usize::try_from(at).unwrap_or(0).min(runs.len()), made(&(true, 1, bound, false)));
                for name in ["a", "b", "new"] {
                    let key = script(&["bash", "-c", name], 0).key;
                    let (less, more) = (after(&without).peak(&key, 2_048).mb, after(&with).peak(&key, 2_048).mb);
                    prop_assert!(more >= less, "{name}: {more} MB with the bound, {less} without");
                }
                for l in after(&with).keys.values() {
                    prop_assert!(l.peaks.0.len() <= 3 * RUNS_KEPT, "{}", l.peaks.0.len());
                }
            })
            .check();
        }

        /// The rules of docs/build-scheduler.md, section 4, on the whole list of a key's runs: nothing is dropped,
        /// each peak is asked how many read ones came after it.
        fn by_the_rules(runs: &[Run], default_mb: u64) -> u64 {
            let peaks: Vec<(usize, RunPeak, bool)> = runs
                .iter()
                .map(|r| (r.peak(), r.exit_code == 0))
                .filter(|(p, _)| *p != RunPeak::Unseen)
                .enumerate()
                .map(|(i, (p, ok))| (i, p, ok))
                .collect();
            let is_read = |p: &RunPeak| matches!(p, RunPeak::Read(_));
            let reads_after = |i: usize| peaks.iter().filter(|(j, p, _)| *j > i && is_read(p)).count();
            let live: Vec<_> = peaks.iter().filter(|(i, ..)| reads_after(*i) < RUNS_KEPT).collect();
            let Some((at, top, _)) = live.iter().max_by_key(|(i, p, _)| (p.mb(), *i)) else { return default_mb };
            let next = live.iter().filter(|(i, ..)| i != at).map(|(_, p, _)| p.mb()).fold(OUTLIER_LEAST_MB, u64::max);
            let after = live.iter().filter(|(i, p, ok)| i > at && is_read(p) && *ok).count();
            let outlier = after >= OUTLIER_AFTER && top.mb() > next * OUTLIER_TIMES;
            let need = with_margin(if outlier { next * OUTLIER_CAP } else { top.mb() });
            if outlier || !live.iter().any(|(_, p, _)| is_read(p)) { need.max(default_mb) } else { need }
        }

        /// What is dropped changes nothing, and a daemon that starts anew on the file knows what the one
        /// before it knew, whatever lies between the lines.
        #[test]
        fn reservations_follow_the_rules_also_after_a_restart() {
            let mb = || gens::one_of([gens::u32_range(1..=6_000), gens::u32_range(1..=100_000)]);
            let run = gens::tuple((gens::bool(), gens::u32_range(0..=5), mb(), gens::bool()));
            property(gens::vec(run, 0..=90), |_cx, runs: Vec<Made>| {
                // One key: the guess from other scripts has its own tests.
                let mut runs: Vec<Run> = runs.iter().map(made).collect();
                for r in &mut runs {
                    r.key = key();
                }
                let live = after(&runs);
                let text: Vec<String> = runs.iter().map(|r| serde_json::to_string(r).expect("json")).collect();
                let anew = History::from_lines(text.iter().flat_map(|l| [l.as_str(), "a newer daemon's"]));
                for default_mb in [2_048, 4_096] {
                    prop_assert_eq!(live.peak(&key(), default_mb).mb, by_the_rules(&runs, default_mb));
                    prop_assert_eq!(live.peak(&key(), default_mb), anew.peak(&key(), default_mb));
                }
                prop_assert_eq!(live.entries(None), anew.entries(None));
                prop_assert_eq!(live.estimate(&key(), 2), anew.estimate(&key(), 2));
            })
            .check();
        }
    }

    #[test]
    fn the_file_is_compacted_past_ten_thousand_lines() {
        assert_eq!(compaction_drop(FILE_CAP), 0);
        assert_eq!(compaction_drop(FILE_CAP + 1), FILE_CAP + 1 - FILE_KEEP);
    }
}
