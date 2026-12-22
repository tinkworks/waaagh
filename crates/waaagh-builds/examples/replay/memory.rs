//! What a memory record does to the queue: the runs of a daemon's `history.jsonl` that ended between
//! two times, each asked for when it was, through the scheduler as it is now, starting from what
//! the lines before them taught.
//!
//! The recorded asking times already contain the waits of that day: a lane asked for its next build
//! when the one before ended. Both sides of a comparison get the same times.

use waaagh_builds::history::{History, Run};

use crate::sim::{Lane, Machine, Policy, run_after};
use crate::workload::{Row, shape};
use crate::{Summary, ships, summary};

/// What is asked of the simulation besides the file.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Window {
    /// Unix seconds.
    pub(crate) from: f64,
    pub(crate) to: f64,
    /// Each run of a shell or an interpreter is a script never seen before: the recording doesn't
    /// say which script it was, so this is the least the daemon can know of it.
    pub(crate) new_scripts: bool,
    /// The last thing the daemon learned before the window is the file's run with the largest peak.
    pub(crate) wrong_record: bool,
}

/// The programs whose lines in an old recording name no script.
const RUNS_SCRIPTS: &[&str] = &["bash", "node", "perl", "python3", "ruby", "sh", "zsh"];

/// The lanes of the window and the history before it.
pub(crate) fn lanes(text: &str, w: Window, seen: f64) -> (Vec<Lane>, History) {
    let runs = || text.lines().filter_map(|l| serde_json::from_str::<Run>(l).ok());
    let ended = |r: &Run| r.ended_unix.map(|t| t as f64);
    let before: Vec<Run> = runs().filter(|r| ended(r).is_none_or(|t| t < w.from)).collect();
    let mut history = History::default();
    let wrong = runs().filter(|_| w.wrong_record).max_by_key(|r| r.peak().mb());
    // Learned once: twice, it would be how the key is, not an outlier.
    for r in before.into_iter().filter(|r| Some(r) != wrong.as_ref()).chain(wrong.clone()) {
        history.record(r);
    }
    // The wrong record is a question about the queue, not a build of the window.
    let largest = runs().map(|r| r.peak().mb()).max();
    let lanes = runs()
        .filter_map(|r| Some((ended(&r)?, r)))
        .filter(|(t, r)| (w.from..w.to).contains(t) && Some(r.peak().mb()) < largest)
        .enumerate()
        .map(|(i, (t, mut r))| {
            let start = (t - r.wall_s - r.waited_s.unwrap_or(0.0) - w.from).max(0.0);
            if w.new_scripts && r.key.argv.first().is_some_and(|p| RUNS_SCRIPTS.contains(&p.as_str())) {
                r.key.argv.push(format!("#{i:016x}"));
            }
            let row = Row {
                asked_s: 0.0,
                granted_s: 0.0,
                wall_s: r.wall_s,
                cpu_s: r.cpu_s,
                peak_cores: r.peak_parallelism,
                peak_mb: r.peak().mb(),
                cores: r.cores,
                key: r.key,
            };
            Lane { start, builds: vec![(0.0, shape(&row, seen))] }
        })
        .collect();
    (lanes, history)
}

/// One line of numbers for the window on `machine`.
pub(crate) fn line(text: &str, w: Window, machine: Machine, seen: f64) -> String {
    let (lanes, history) = lanes(text, w, seen);
    let o = run_after(&lanes, machine, Policy::Daemon(ships(machine.cpus, seen)), history);
    let s: Summary = summary(&o);
    format!(
        "{} builds, {} never ran; wait, mean / median / p95 / longest, s: {:.0} / {:.0} / {:.0} / {:.0}; ask to done, mean, s: {:.0}; all done, s: {:.0}; core-seconds idle while a build waited: {:.0}; waiting / running: {:.1} / {:.1}; most memory, MB: {:.0}",
        o.done.len(),
        o.stuck,
        s.wait_mean_s,
        s.wait_p50_s,
        s.wait_p95_s,
        s.wait_max_s,
        s.mean_s,
        s.all_s,
        s.idle_core_s,
        s.waiting,
        s.running,
        s.peak_mb
    )
}
