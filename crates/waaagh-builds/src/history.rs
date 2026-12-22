//! History (docs/build-scheduler.md, section 4): per key, the last 20 runs' wall time, CPU seconds,
//! peak tree RSS and cores; from them a build's estimated time at `n` cores and its memory peak.
//!
//! The daemon appends one [`Run`] a line to `build-daemon/history.jsonl` and reads the file once at start;
//! this module only holds and summarizes the runs.

use std::collections::{BTreeMap, VecDeque};

use serde::{Deserialize, Serialize};

use crate::protocol::{HistoryEntry, Kind, Tool};

/// Runs kept per key.
pub const RUNS_KEPT: usize = 20;
/// Lines of `history.jsonl` past which it is compacted.
pub const FILE_CAP: usize = 10_000;
/// Lines a compaction keeps, the newest.
pub const FILE_KEEP: usize = 5_000;
/// The peak used for admission is the largest recent peak times this.
pub const PEAK_MARGIN: f64 = 1.2;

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
    /// One line naming the key, for `history` and logs.
    pub fn name(&self) -> String {
        let t = serde_json::to_value(self.tool).ok().and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default();
        let k = serde_json::to_value(self.kind).ok().and_then(|v| v.as_str().map(str::to_owned)).unwrap_or_default();
        format!("{} {t} {k} [{}] {}", self.repo, self.argv.join(" "), if self.cold { "cold" } else { "warm" })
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

/// The runs of every key, the last [`RUNS_KEPT`] each.
#[derive(Debug, Clone, Default)]
pub struct History {
    runs: BTreeMap<Key, VecDeque<Run>>,
}

impl History {
    /// Records an ended run.
    pub fn record(&mut self, run: Run) {
        let q = self.runs.entry(run.key.clone()).or_default();
        q.push_back(run);
        while q.len() > RUNS_KEPT {
            q.pop_front();
        }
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
    pub fn estimate(&self, key: &Key, cpus: u32) -> Option<Estimate> {
        let runs = self.runs.get(key).filter(|q| !q.is_empty())?;
        let at_c: Vec<f64> = runs.iter().filter(|r| r.cores >= cpus).map(|r| r.wall_s).collect();
        let wall_floor_s = p50(at_c).or_else(|| p50(runs.iter().map(|r| r.wall_s).collect()))?;
        let p50_cpu_s = p50(runs.iter().map(|r| r.cpu_s).collect())?;
        Some(Estimate { wall_floor_s, p50_cpu_s })
    }

    /// The memory peak to admit `key` with: the largest of its last runs' peaks × 1.2, or `default_mb`.
    pub fn peak_mb(&self, key: &Key, default_mb: u64) -> u64 {
        self.runs.get(key).and_then(|q| q.iter().map(|r| r.peak_rss_mb).max()).map_or(default_mb, |p| {
            // A peak is far below 2^52 MB, so the float round trip is exact enough.
            #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a positive peak in MB, well within u64")]
            let scaled = (p as f64 * PEAK_MARGIN).ceil() as u64;
            scaled
        })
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
        assert_eq!(h.peak_mb(&key(), 4096), 4096);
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
        assert_eq!(h.peak_mb(&key(), 1), 1800);
    }

    #[test]
    fn only_the_last_twenty_runs_count() {
        let mut h = History::default();
        h.record(run(1.0, 1.0, 16, 9000));
        for _ in 0..RUNS_KEPT {
            h.record(run(1.0, 1.0, 16, 100));
        }
        assert_eq!(h.peak_mb(&key(), 1), 120);
        assert_eq!(h.entries(Some("o/r")).first().map(|e| e.runs), Some(20));
        assert_eq!(h.entries(Some("x/y")), []);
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
