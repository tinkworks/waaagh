//! `waaagh build`: the local build scheduler (docs/build-scheduler.md). `serve` is the daemon; `run`
//! asks it for cores and runs a command in the grant; `status`, `queue`, `cancel`, `history` and
//! `shutdown` are the operations table's other rows, one subcommand each
//! (`waaagh_builds::ops::OPS`); `uninstall` removes the daemon's launchd agent (`agent.rs`), which
//! `run` installs on first use with `ORCHESTRATE_BUILD_DAEMON=1` on macOS.
//!
//! The daemon's files are under `<state dir>/build-daemon/`, a 0700 directory: `lock` (held for the
//! daemon's life), `sock`, `js/<id>` (jobserver FIFOs), `history.jsonl`, `events.jsonl`, and the launchd agent's
//! `agent.lock`, `agent.loaded`, `agent.sock-too-long` and `agent.foreign`.

mod agent;
mod client;
mod daemon;
mod fifo;
mod sys;
mod wrapper;

use std::path::{Path, PathBuf};
use std::time::Duration;

use waaagh_builds::protocol::{ClientMsg, Entry, GrantId, ServerMsg, Target};
use waaagh_builds::summary::Summary;
use waaagh_builds::{EXIT_UNAVAILABLE, EXIT_USAGE};

use anyhow::Context as _;
use client::Conn;

#[derive(clap::Args, Debug)]
pub(crate) struct Args {
    /// The orchestrate state directory; the daemon's files are under its `build-daemon/`
    /// (default: ~/.claude/orchestrate).
    #[arg(long, env = "ORCHESTRATE_STATE_DIR", global = true)]
    state_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}

#[derive(clap::Subcommand, Debug)]
enum Command {
    /// Run the daemon: one per state directory (a second exits 0).
    Serve(daemon::Args),
    /// Run CMD in a grant: ask, wait, start it in its own process group, end. Exits with CMD's
    /// code, 75 when not granted within --wait, 69 when the daemon is unavailable (CMD not run;
    /// --unavailable-file tells it from CMD's own 69), 2 on usage.
    Run(wrapper::Args),
    /// One grant or waiter, by id, or every one of a lane.
    Status(TargetArgs),
    /// Every grant and waiter; the cores promised, granted and used; the daemon's own cost.
    Queue {
        /// The daemon's answer as JSON.
        #[arg(long)]
        json: bool,
    },
    /// Remove a waiter or a grant not yet started; a running grant is never killed.
    Cancel(TargetArgs),
    /// Learned time and peak per key; `forget` removes a wrong one.
    #[command(args_conflicts_with_subcommands = true)]
    History {
        /// Only this repository's keys (`owner/name`).
        #[arg(long)]
        repo: Option<String>,
        /// Only keys whose name contains this.
        #[arg(long)]
        key: Option<String>,
        /// The daemon's answer as JSON.
        #[arg(long)]
        json: bool,
        #[command(subcommand)]
        edit: Option<HistoryEdit>,
    },
    /// What the daemon's log says: grants, how long they waited and for what, how busy the cores were,
    /// and how many builds ran without a grant. Reads the files, so it needs no daemon.
    Summary {
        /// Only what happened in the last T (`24h`, `30m`); default: all of the log.
        #[arg(long, value_name = "T", value_parser = crate::cmd::duration)]
        since: Option<Duration>,
        /// The numbers as JSON.
        #[arg(long)]
        json: bool,
    },
    /// Stop the daemon.
    Shutdown {
        /// Once no grant or waiter is left.
        #[arg(long)]
        when_idle: bool,
    },
    /// Boot out the daemon's launchd agent and delete its plist; with no agent, say so. Exits 0.
    Uninstall,
}

#[derive(clap::Subcommand, Debug)]
enum HistoryEdit {
    /// Forget what a key's runs taught, at once: builds of it that wait or run are judged anew.
    Forget {
        /// The key's whole name, as `history` prints it before the first tab.
        key: String,
        /// Only its runs with a memory peak over this many MB.
        #[arg(long, value_name = "MB")]
        over_mb: Option<u64>,
        /// The daemon's answer as JSON.
        #[arg(long)]
        json: bool,
    },
}

#[derive(clap::Args, Debug)]
struct TargetArgs {
    /// A grant's or waiter's id (`boot-seq`).
    #[arg(conflicts_with = "lane", required_unless_present = "lane")]
    id: Option<GrantId>,
    /// Every grant and waiter of this lane.
    #[arg(long)]
    lane: Option<String>,
    /// The daemon's answer as JSON.
    #[arg(long)]
    json: bool,
}

impl TargetArgs {
    fn target(&self) -> Target {
        match (&self.id, &self.lane) {
            (Some(id), _) => Target::Id(id.clone()),
            (None, lane) => Target::Lane(lane.clone().unwrap_or_default()),
        }
    }
}

/// The daemon's files.
pub(super) struct Paths {
    /// The state directory.
    state: PathBuf,
    dir: PathBuf,
    lock: PathBuf,
    sock: PathBuf,
    js: PathBuf,
    history: PathBuf,
    /// What happened, a JSON line each: the daemon appends to it, and the scripts their `ungranted`.
    events: PathBuf,
}

impl Paths {
    fn new(state_dir: Option<PathBuf>) -> Paths {
        let root = state_dir.unwrap_or_else(|| {
            std::env::var_os("HOME").map_or_else(|| PathBuf::from("."), PathBuf::from).join(".claude").join("orchestrate")
        });
        let dir = root.join("build-daemon");
        Paths {
            lock: dir.join("lock"),
            sock: dir.join("sock"),
            js: dir.join("js"),
            history: dir.join("history.jsonl"),
            events: dir.join("events.jsonl"),
            dir,
            state: root,
        }
    }
}

/// Runs `waaagh build ...` and returns its exit code.
pub(crate) async fn run(a: Args) -> anyhow::Result<i32> {
    let paths = Paths::new(a.state_dir);
    match a.command {
        Command::Serve(s) => daemon::serve(&paths, s).await,
        Command::Run(r) => Ok(wrapper::run(&paths, r).await),
        Command::Status(t) => Ok(one(&paths, &ClientMsg::Status { target: t.target() }, t.json).await),
        Command::Queue { json } => Ok(one(&paths, &ClientMsg::Queue, json).await),
        Command::Cancel(t) => Ok(one(&paths, &ClientMsg::Cancel { target: t.target() }, t.json).await),
        Command::History { edit: Some(HistoryEdit::Forget { key, over_mb, json }), .. } => {
            Ok(one(&paths, &ClientMsg::Forget { key, over_mb }, json).await)
        }
        Command::History { repo, key, json, edit: None } => Ok(one(&paths, &ClientMsg::History { repo, key }, json).await),
        Command::Summary { since, json } => {
            print!("{}", summary(&paths.events, since, waaagh_core::clock::Clock::unix(&waaagh_core::clock::System), json)?);
            Ok(0)
        }
        Command::Shutdown { when_idle } => Ok(one(&paths, &ClientMsg::Shutdown { when_idle }, false).await),
        Command::Uninstall => Ok(agent::uninstall()),
    }
}

/// Sends one operation and prints its answer: JSON with `--json`, else a line per entry. 69 when
/// the daemon is down, or gives no answer within [`client::CALL_WAIT`].
async fn one(paths: &Paths, msg: &ClientMsg, json: bool) -> i32 {
    let mut conn = match Conn::open(&paths.sock).await {
        Ok(c) => c,
        Err(e) => {
            eprintln!("waaagh build: the daemon is unavailable ({})", e.why);
            return EXIT_UNAVAILABLE;
        }
    };
    let answer = match tokio::time::timeout(client::CALL_WAIT, conn.call(msg)).await {
        Ok(Some(a)) => a,
        Ok(None) => {
            eprintln!("waaagh build: the daemon closed the connection");
            return EXIT_UNAVAILABLE;
        }
        Err(_) => {
            eprintln!("waaagh build: no answer from the daemon within {}s", client::CALL_WAIT.as_secs());
            return EXIT_UNAVAILABLE;
        }
    };
    if json {
        println!("{}", serde_json::to_string(&answer).unwrap_or_default());
        return if matches!(answer, ServerMsg::Error { .. }) { EXIT_USAGE } else { 0 };
    }
    match answer {
        ServerMsg::Ok => println!("ok"),
        ServerMsg::Running { id } => println!("{id} is running: the daemon never kills"),
        ServerMsg::Status { entries } => entries.iter().for_each(print_entry),
        ServerMsg::Queue {
            entries,
            budget,
            free,
            granted,
            used,
            outside,
            warning,
            over,
            cpus,
            load1,
            host_busy,
            mem_available_mb,
            daemon_cpu_ms,
            daemon_rss_mb,
        } => {
            let or_unknown = |v: Option<String>| v.unwrap_or_else(|| "unknown".into());
            println!(
                "cores: {budget} to promise, {granted} granted, {used:.1} used, {free} free; daemon {daemon_cpu_ms} ms CPU, {daemon_rss_mb} MB resident"
            );
            println!(
                "host {cpus} cores, {} busy, {outside:.1} by other programs (10 s), load {}, {} MB available",
                or_unknown(host_busy.map(|b| format!("{b:.1}"))),
                or_unknown(load1.map(|l| format!("{l:.2}"))),
                or_unknown(mem_available_mb.map(|m| m.to_string())),
            );
            if let Some(w) = warning {
                println!("warning: {w}");
            }
            for o in over {
                println!("warning: {o}");
            }
            entries.iter().for_each(print_entry);
        }
        ServerMsg::Forgot { runs } => println!("forgot {runs} runs"),
        ServerMsg::History { entries, .. } => {
            for e in entries {
                let peak = if e.peak_rss_mb > 0 { format!("{} MB", e.peak_rss_mb) } else { "not seen".to_owned() };
                let least = e.peak_at_least_mb.map_or_default(|mb| format!("\tat least {mb} MB where not all could be read"));
                println!("{}\truns {}\tp50 {:.1}s wall, {:.1}s CPU\tpeak {peak}{least}", e.key, e.runs, e.p50_wall_s, e.p50_cpu_s);
            }
        }
        ServerMsg::Error { message } => {
            eprintln!("waaagh build: {message}");
            return EXIT_USAGE;
        }
        other => println!("{}", serde_json::to_string(&other).unwrap_or_default()),
    }
    0
}

/// The summary of `events` and of the file it was before it was last cut, over the last `since` before `now`.
fn summary(events: &Path, since: Option<Duration>, now: Duration, json: bool) -> anyhow::Result<String> {
    let read = |file: &Path| match std::fs::read_to_string(file) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(String::new()),
        got => got.with_context(|| file.display().to_string()),
    };
    let (older, newer) = (read(&daemon::events_before(events))?, read(events)?);
    let s = Summary::of(older.lines().chain(newer.lines()), since.map(|d| now.saturating_sub(d).as_secs_f64()));
    Ok(if json { format!("{}\n", serde_json::to_string(&s)?) } else { s.to_string() })
}

fn print_entry(e: &Entry) {
    let pos = e.position.map_or_else(String::new, |p| format!(" #{p}"));
    let why = e.reason.as_deref().map_or_else(String::new, |r| format!(": {r}"));
    let used = e.used.map_or_else(String::new, |u| format!(", {u:.1} used"));
    println!("{}\t{}\t{}{pos}\t{} cores{used}{why}", e.id, e.lane, e.state, e.cores);
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Subcommand as _;

    /// The CLI's actions match the operations table 1:1 (section 2): every row the CLI sends has its
    /// subcommand, and the only other one is `serve`, the daemon itself.
    #[test]
    fn the_subcommands_are_the_operations_tables_rows() {
        let cmd = Command::augment_subcommands(clap::Command::new("build"));
        let mut have: Vec<String> = cmd.get_subcommands().map(|s| s.get_name().to_owned()).collect();
        have.sort();
        let mut want: Vec<String> = waaagh_builds::ops::OPS
            .iter()
            .filter_map(|op| op.cli.strip_prefix("waaagh build ")?.split_whitespace().next().map(str::to_owned))
            .chain(["serve".to_owned()])
            .collect();
        want.sort();
        want.dedup();
        assert_eq!(have, want);
    }

    #[test]
    fn a_summary_reads_the_cut_log_too_and_needs_none() {
        let dir = waaagh_testkit::Scratch::new("build-summary");
        let events = dir.join("events.jsonl");
        let at = Duration::from_secs(1000);
        let said = |since: Option<u64>, json| summary(&events, since.map(Duration::from_secs), at, json).expect("summary");
        assert_eq!(said(None, false), "no builds recorded\n");
        let grant = |at: u32| format!("{{\"at\":{at},\"event\":\"granted\",\"id\":\"a-{at}\",\"waited_s\":{at}}}\n");
        std::fs::write(dir.join("events.1.jsonl"), grant(100)).expect("write");
        std::fs::write(&events, grant(900)).expect("write");
        assert!(said(None, false).starts_with("2 grants in 0.2 h; 0 gave up waiting\n"), "{}", said(None, false));
        let v: serde_json::Value = serde_json::from_str(&said(Some(200), true)).expect("json");
        assert_eq!((v["grants"].as_u64(), v["wait_p50_s"].as_f64()), (Some(1), Some(900.0)), "{v}");
    }

    #[test]
    fn the_files_are_under_the_state_dirs_build_folder() {
        let p = Paths::new(Some(PathBuf::from("/s")));
        assert_eq!(
            (p.sock.as_path(), p.lock.as_path()),
            (std::path::Path::new("/s/build-daemon/sock"), std::path::Path::new("/s/build-daemon/lock"))
        );
        assert_eq!(
            (p.js.as_path(), p.history.as_path()),
            (std::path::Path::new("/s/build-daemon/js"), std::path::Path::new("/s/build-daemon/history.jsonl"))
        );
    }
}
