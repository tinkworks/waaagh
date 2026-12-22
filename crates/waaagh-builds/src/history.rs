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
    pub peak_rss_mb: u64,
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

/// What a key's runs, oldest first, say it needs: their largest peak, or less where that is an outlier,
/// and then `true`. A run that failed may have stopped before it needed much: it doesn't count as one
/// that came after.
fn needs_mb(runs: &VecDeque<Run>) -> Option<(u64, bool)> {
    let (at, top) = runs.iter().map(|r| r.peak_rss_mb).enumerate().max_by_key(|(_, p)| *p)?;
    let next = runs.iter().enumerate().filter(|(i, _)| *i != at).map(|(_, r)| r.peak_rss_mb).fold(OUTLIER_LEAST_MB, u64::max);
    let after = runs.iter().skip(at.saturating_add(1)).filter(|r| r.exit_code == 0).count();
    let outlier = after >= OUTLIER_AFTER && top > next.saturating_mul(OUTLIER_TIMES);
    Some((if outlier { next.saturating_mul(OUTLIER_CAP) } else { top }, outlier))
}

/// The lines of `history.jsonl` left once the runs of the key named `name` are forgotten, those over
/// `over_mb` only where it is given, and how many went. A line that doesn't parse stays: a newer
/// daemon may know it.
pub fn forget<'a>(text: &'a str, name: &str, over_mb: Option<u64>) -> (Vec<&'a str>, usize) {
    let goes = |line: &str| {
        serde_json::from_str::<Run>(line).is_ok_and(|r| over_mb.is_none_or(|mb| r.peak_rss_mb > mb) && r.key.name().trim() == name.trim())
    };
    let kept: Vec<&str> = text.lines().filter(|l| !goes(l)).collect();
    let gone = text.lines().count().saturating_sub(kept.len());
    (kept, gone)
}

/// The runs of every key, the last [`RUNS_KEPT`] each.
#[derive(Debug, Clone, Default)]
pub struct History {
    runs: BTreeMap<Key, VecDeque<Run>>,
    /// The same of each shell's and interpreter's commands together ([`Key::wide`]).
    wide: BTreeMap<Key, VecDeque<Run>>,
}

impl History {
    /// Records an ended run.
    pub fn record(&mut self, run: Run) {
        let keep = |q: &mut VecDeque<Run>, run: Run| {
            q.push_back(run);
            while q.len() > RUNS_KEPT {
                q.pop_front();
            }
        };
        if let Some(wide) = run.key.wide() {
            keep(self.wide.entry(wide).or_default(), run.clone());
        }
        keep(self.runs.entry(run.key.clone()).or_default(), run);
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
        let runs = self.runs.get(key).or_else(|| self.wide.get(&key.wide()?))?;
        let at_c: Vec<f64> = runs.iter().filter(|r| r.cores >= cpus).map(|r| r.wall_s).collect();
        let wall_floor_s = p50(at_c).or_else(|| p50(runs.iter().map(|r| r.wall_s).collect()))?;
        let p50_cpu_s = p50(runs.iter().map(|r| r.cpu_s).collect())?;
        Some(Estimate { wall_floor_s, p50_cpu_s })
    }

    /// The memory peak to admit `key` with, its margin included: what its last runs say it needs
    /// ([`OUTLIER_TIMES`] and the rest). Without any it is `default_mb`, or for a script what nine of
    /// ten of its shell's last runs stayed within, if that is more.
    pub fn peak(&self, key: &Key, default_mb: u64) -> Peak {
        if let Some((mb, outlier)) = self.runs.get(key).and_then(needs_mb) {
            // One large run is no reason to reserve less than for a key that never ran.
            let least = if outlier { default_mb } else { 0 };
            return Peak { mb: with_margin(mb).max(least), learned: true };
        }
        let others = key.wide().and_then(|k| self.wide.get(&k)).filter(|q| q.len() >= WIDE_RUNS).and_then(|q| {
            let mut mb: Vec<u64> = q.iter().map(|r| r.peak_rss_mb).collect();
            mb.sort_unstable();
            mb.get(mb.len().saturating_sub(1).saturating_mul(9) / 10).copied()
        });
        Peak { mb: others.map_or(default_mb, |mb| with_margin(mb).max(default_mb)), learned: false }
    }

    /// The `history` operation's answer, filtered by repository.
    pub fn entries(&self, repo: Option<&str>) -> Vec<HistoryEntry> {
        self.runs
            .iter()
            .filter(|(k, _)| repo.is_none_or(|r| k.repo == r))
            .map(|(k, q)| HistoryEntry {
                key: k.name(),
                runs: u32::try_from(q.len()).unwrap_or(u32::MAX),
                p50_wall_s: p50(q.iter().map(|r| r.wall_s).collect()).unwrap_or(0.0),
                p50_cpu_s: p50(q.iter().map(|r| r.cpu_s).collect()).unwrap_or(0.0),
                peak_rss_mb: q.iter().map(|r| r.peak_rss_mb).max().unwrap_or(0),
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
            peak_rss_mb,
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
        assert_eq!(need(&[900, 4_245, 55_861, 0, 800]), 67_034);
        assert_eq!(need(&[900, 4_245, 55_861, 0, 800, 700]), 10_188, "4,245 × 2 × 1.2");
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

    #[test]
    fn the_file_is_compacted_past_ten_thousand_lines() {
        assert_eq!(compaction_drop(FILE_CAP), 0);
        assert_eq!(compaction_drop(FILE_CAP + 1), FILE_CAP + 1 - FILE_KEEP);
    }
}
