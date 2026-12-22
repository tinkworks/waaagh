//! `waaagh build run -- CMD` (docs/build-scheduler.md, section 2): ask, wait, start CMD in its own
//! process group with the grant's environment, forward SIGINT, SIGTERM and SIGHUP to the group, end,
//! and exit with CMD's code.
//!
//! - Nesting: inside a live grant (`WAAAGH_BUILD_GRANT`, its wrapper alive) CMD runs at once in
//!   that grant, in its group, without asking.
//! - A waiter whose connection drops reconnects until its `--wait` and asks again: within 120 s the
//!   daemon gives its place back.
//! - A running build whose daemon went away reconnects for up to `--wait` and re-registers with
//!   `adopt`, so a restarted daemon counts its tokens.

use std::collections::BTreeMap;
use std::os::unix::process::{CommandExt as _, ExitStatusExt as _};
use std::path::{Path, PathBuf};
use std::process::ExitStatus;
use std::time::Duration;

use tokio::signal::unix::{SignalKind, signal};
use tokio::time::Instant;
use waaagh_builds::adapter::{self, Context};
use waaagh_builds::protocol::{Adopt, ClientMsg, GrantId, Kind, Priority, Request, ServerMsg, Tool};
use waaagh_builds::{EXIT_TEMPFAIL, EXIT_UNAVAILABLE, EXIT_USAGE};

use super::Paths;
use super::agent;
use super::client::Conn;
use super::fifo::Fifo;
use super::sys;

/// The grant's id, exported to the command: a `waaagh build run` inside it nests.
pub(super) const GRANT_VAR: &str = "WAAAGH_BUILD_GRANT";
/// The wrapper's pid, exported beside the grant: the grant is live while it runs.
pub(super) const WRAPPER_VAR: &str = "WAAAGH_BUILD_WRAPPER";
/// Set for a launcher run nested in a grant, so it does not take the scripts' slots again.
pub(super) const NESTED_VAR: &str = "WAAAGH_BUILD_NESTED";

fn parse_enum<T: serde::de::DeserializeOwned>(s: &str) -> Result<T, String> {
    serde_json::from_value(serde_json::Value::String(s.to_owned())).map_err(|_| format!("unknown value {s:?}"))
}

#[derive(clap::Args, Debug)]
pub(crate) struct Args {
    /// The lane's id (default: the working directory's name).
    #[arg(long, env = "ORCHESTRATE_LANE")]
    lane: Option<String>,
    /// The repository, `owner/name`, for history.
    #[arg(long)]
    repo: Option<String>,
    /// cargo, nextest, gradle, xcodebuild, make or generic (default: from CMD).
    #[arg(long, value_parser = parse_enum::<Tool>)]
    tool: Option<Tool>,
    /// check, build, test, lint, doc, bench, device or other (default: from CMD).
    #[arg(long, value_parser = parse_enum::<Kind>)]
    kind: Option<Kind>,
    /// red-main, review, normal or speculative.
    #[arg(long, value_parser = parse_enum::<Priority>, default_value = "normal")]
    priority: Priority,
    /// The most cores to take (default: a quarter of the host's, at least 2).
    #[arg(long)]
    cores_max: Option<u32>,
    /// The fewest cores to start with (default: the adapter's, at most an eighth of the host's).
    #[arg(long)]
    cores_min: Option<u32>,
    /// The memory peak in MB (default: history, else the adapter's).
    #[arg(long)]
    mem_peak_mb: Option<u64>,
    /// A timing run: the host alone, with every core, once outside load is under one core.
    #[arg(long)]
    alone: bool,
    /// An exclusive resource (`device:<id>`, `port:5432`, `class:<name>`); repeatable.
    #[arg(long = "resource")]
    resources: Vec<String>,
    /// Two grants with the same serial key never overlap (default: the adapter's, the target dir).
    #[arg(long)]
    serial_key: Option<String>,
    /// Give up after this long without a grant: exit 75.
    #[arg(long, value_parser = crate::cmd::duration, default_value = "9m")]
    wait: Duration,
    /// Run `PROG CMD...` instead of CMD; the request, history and adapters still see CMD (the
    /// orchestrate scripts' slot mirror).
    #[arg(long, value_name = "PROG")]
    launcher: Option<PathBuf>,
    /// On exit 69 having run nothing (the daemon unavailable), write `unavailable` to FILE, so a
    /// caller can tell it from CMD's own 69.
    #[arg(long, value_name = "FILE")]
    unavailable_file: Option<PathBuf>,
    /// The command.
    #[arg(last = true, required = true, num_args = 1..)]
    cmd: Vec<String>,
}

/// Runs the command in a grant and returns the exit code.
pub(super) async fn run(paths: &Paths, args: Args) -> i32 {
    if nested() {
        return run_nested(&args);
    }
    let req = request(&args);
    let wait = args.wait;
    let deadline = Instant::now() + wait;
    // Before the connect: an agent another `run` loads after this time is fresh, never reloaded.
    let asked = waaagh_core::clock::Clock::unix(&waaagh_core::clock::System);
    let mut conn = match Conn::open(&paths.sock).await {
        Ok(c) => c,
        Err(e) => {
            // No daemon: on first use (the flag on, macOS) install the launchd agent, or bring it
            // up to date, and connect once more, which starts the daemon.
            let again = if agent::first_use(paths, e.listening, asked) { Conn::open(&paths.sock).await } else { Err(e) };
            match again {
                Ok(c) => c,
                Err(e) => {
                    eprintln!("waaagh build: the daemon is unavailable ({}); not run", e.why);
                    return unavailable(&args);
                }
            }
        }
    };
    let mut said = false;
    let mut why = None;
    // The daemon ends the wait and says why; past this it is taken for stuck.
    let give_up = deadline + Duration::from_secs(2);
    let granted = 'ask: loop {
        if conn.send(&ClientMsg::Request(Box::new(req.clone()))).await.is_err() {
            match reconnect(&paths.sock, deadline).await {
                Some(c) => {
                    conn = c;
                    continue 'ask;
                }
                None => return not_granted(wait, why.as_deref()),
            }
        }
        loop {
            match tokio::time::timeout_at(give_up, conn.recv()).await {
                Err(_) | Ok(Some(ServerMsg::Expired { .. })) => return not_granted(wait, why.as_deref()),
                Ok(Some(ServerMsg::Queued { id, position, reason, .. })) => {
                    if !said {
                        eprintln!("waaagh build: waiting as {id}, position {position}: {reason}");
                        said = true;
                    }
                    why = Some(reason);
                }
                Ok(Some(g @ ServerMsg::Granted { .. })) => break 'ask g,
                Ok(Some(ServerMsg::Cancelled { id })) => {
                    eprintln!("waaagh build: {id} was cancelled; not run");
                    return EXIT_TEMPFAIL;
                }
                Ok(Some(ServerMsg::Error { message })) => {
                    eprintln!("waaagh build: {message}");
                    return EXIT_USAGE;
                }
                Ok(Some(_)) => {}
                Ok(None) => match reconnect(&paths.sock, deadline).await {
                    Some(c) => {
                        conn = c;
                        continue 'ask;
                    }
                    None => return not_granted(wait, why.as_deref()),
                },
            }
        }
    };
    let ServerMsg::Granted { id, cores, env, nice, jobserver } = granted else { return EXIT_USAGE };
    eprintln!("waaagh build: granted {cores} cores as {id}");
    supervise(paths, &args, req, Grant { id, cores, env, nice, jobserver }, conn).await
}

/// Exit 69 without running CMD, saying so in `--unavailable-file`.
fn unavailable(args: &Args) -> i32 {
    if let Some(f) = &args.unavailable_file
        && let Err(e) = std::fs::write(f, "unavailable\n")
    {
        eprintln!("waaagh build: cannot write {}: {e}", f.display());
    }
    EXIT_UNAVAILABLE
}

/// Exit 75, with the last reason the daemon gave.
fn not_granted(wait: Duration, why: Option<&str>) -> i32 {
    let why = why.map_or_else(String::new, |w| format!(": {w}"));
    eprintln!("waaagh build: not granted within {}s{why}", wait.as_secs());
    EXIT_TEMPFAIL
}

struct Grant {
    id: GrantId,
    cores: u32,
    env: BTreeMap<String, String>,
    nice: i32,
    jobserver: Option<String>,
}

/// Connects again, every 250 ms until `deadline`.
async fn reconnect(sock: &Path, deadline: Instant) -> Option<Conn> {
    loop {
        if let Ok(c) = Conn::open(sock).await {
            return Some(c);
        }
        if Instant::now() >= deadline {
            return None;
        }
        tokio::time::sleep_until((Instant::now() + Duration::from_millis(250)).min(deadline)).await;
    }
}

fn command(args: &Args) -> std::process::Command {
    #[expect(clippy::disallowed_methods, reason = "the wrapper's job is to start the lane's command")]
    let mut c = if let Some(l) = &args.launcher {
        let mut c = std::process::Command::new(l);
        c.args(&args.cmd);
        c
    } else {
        let mut c = std::process::Command::new(&args.cmd[0]);
        c.args(&args.cmd[1..]);
        c
    };
    c.env_remove(NESTED_VAR);
    c
}

fn code_of(status: std::io::Result<ExitStatus>) -> i32 {
    match status {
        Ok(s) => s.code().or_else(|| s.signal().map(|n| 128 + n)).unwrap_or(1),
        Err(_) => 1,
    }
}

/// Inside a live grant: run CMD in it, in the grant's process group, without asking.
fn nested() -> bool {
    let grant = std::env::var(GRANT_VAR).ok().and_then(|g| g.parse::<GrantId>().ok());
    let wrapper = std::env::var(WRAPPER_VAR).ok().and_then(|p| p.parse::<u32>().ok());
    grant.is_some() && wrapper.is_some_and(sys::process_alive)
}

fn run_nested(args: &Args) -> i32 {
    let mut c = command(args);
    c.env(NESTED_VAR, "1");
    match c.status() {
        Ok(s) => code_of(Ok(s)),
        Err(e) => {
            eprintln!("waaagh build: {}: {e}", args.cmd[0]);
            127
        }
    }
}

/// The request for CMD: the client reads what the daemon can't (the environment's target dir and
/// the workspace's cargo config) and fills the serial key.
fn request(args: &Args) -> Request {
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/"));
    let cwd_s = cwd.display().to_string();
    let root = workspace_root(&cwd);
    let root_s = root.as_ref().map(|r| r.display().to_string());
    let env_target = std::env::var("CARGO_TARGET_DIR").ok();
    let config_target = root.as_deref().and_then(config_target_dir);
    let cx = Context {
        cwd: &cwd_s,
        workspace: root_s.as_deref(),
        env_target_dir: env_target.as_deref(),
        config_target_dir: config_target.as_deref(),
    };
    let plan = adapter::plan(&args.cmd, &cx);
    let lane = args.lane.clone().unwrap_or_else(|| cwd.file_name().map_or_else(|| "lane".to_owned(), |n| n.to_string_lossy().into_owned()));
    Request {
        argv: args.cmd.clone(),
        cwd: cwd_s.clone(),
        lane,
        worktree: Some(root_s.unwrap_or(cwd_s)),
        repo: args.repo.clone(),
        tool: args.tool,
        kind: args.kind,
        priority: args.priority,
        cores_max: args.cores_max,
        cores_min: args.cores_min,
        mem_peak_mb: args.mem_peak_mb,
        alone: args.alone,
        resources: args.resources.clone(),
        serial_key: args.serial_key.clone().or(if args.tool.is_none_or(|t| t == plan.tool) { plan.serial_key } else { None }),
        wait_s: Some(args.wait.as_secs()),
        adopt: None,
    }
}

/// The nearest directory at or above `cwd` with a `Cargo.lock`, else with a `Cargo.toml`.
fn workspace_root(cwd: &Path) -> Option<PathBuf> {
    cwd.ancestors()
        .find(|d| d.join("Cargo.lock").is_file())
        .or_else(|| cwd.ancestors().find(|d| d.join("Cargo.toml").is_file()))
        .map(Path::to_owned)
}

/// `build.target-dir` from the workspace's `.cargo/config.toml` (or `.cargo/config`), read line by line.
fn config_target_dir(root: &Path) -> Option<String> {
    let text =
        std::fs::read_to_string(root.join(".cargo/config.toml")).or_else(|_| std::fs::read_to_string(root.join(".cargo/config"))).ok()?;
    let mut section = "";
    for line in text.lines().map(str::trim) {
        if line.starts_with('[') {
            section = line;
            continue;
        }
        let Some((k, v)) = line.split_once('=') else { continue };
        let k = k.trim();
        if (section == "[build]" && k == "target-dir") || (section.is_empty() && k == "build.target-dir") {
            return Some(v.trim().trim_matches('"').to_owned());
        }
    }
    None
}

/// Starts the command in the grant and stays with it to its end.
async fn supervise(paths: &Paths, args: &Args, req: Request, g: Grant, conn: Conn) -> i32 {
    // Holding both ends of the FIFO keeps its bytes through a moment when neither the daemon nor
    // the build has it open. Opened in its directory, checked as the daemon's own (`fifo.rs`).
    let _fifo = g.jobserver.as_deref().and_then(|p| Fifo::open(Path::new(p)).ok());
    sys::raise_nice(g.nice);
    // Before the start, so a signal that comes at once is forwarded, not taken by the wrapper.
    let (Ok(mut int), Ok(mut term), Ok(mut hup)) =
        (signal(SignalKind::interrupt()), signal(SignalKind::terminate()), signal(SignalKind::hangup()))
    else {
        eprintln!("waaagh build: cannot catch signals to forward them; not run");
        // The grant goes with the connection, which drops here unstarted.
        return unavailable(args);
    };
    let mut c = command(args);
    c.envs(&g.env).env(GRANT_VAR, g.id.to_string()).env(WRAPPER_VAR, std::process::id().to_string()).process_group(0);
    let mut conn = Some(conn);
    let mut child = match c.spawn() {
        Ok(ch) => ch,
        Err(e) => {
            eprintln!("waaagh build: {}: {e}", args.cmd[0]);
            if let Some(mut cn) = conn {
                let _ = tokio::time::timeout(Duration::from_secs(2), cn.call(&ClientMsg::End { id: g.id.clone(), exit_code: 127 })).await;
            }
            return 127;
        }
    };
    let pgid = child.id();
    let mut refused = false;
    if let Some(cn) = conn.as_mut() {
        match tokio::time::timeout(Duration::from_secs(2), cn.call(&ClientMsg::Start { id: g.id.clone(), pgid })).await {
            Ok(Some(ServerMsg::Ok)) => {}
            Ok(Some(other)) => {
                eprintln!("waaagh build: the daemon refused the start of {} ({other:?}); it runs on unscheduled", g.id);
                conn = None;
                refused = true;
            }
            _ => conn = None,
        }
    }
    let (tx, mut done) = tokio::sync::oneshot::channel();
    std::thread::spawn(move || {
        let _ = tx.send(child.wait());
    });
    let adopt_req = Request { adopt: Some(Adopt { id: g.id.clone(), pgid, cores: g.cores }), ..req };
    // Reconnect and re-register for up to --wait after the connection drops; then run on unscheduled.
    let mut adopt_until = conn.is_none().then(|| Instant::now() + args.wait);
    let mut adopting = !refused;
    let status = loop {
        let connected = conn.is_some();
        tokio::select! {
            s = &mut done => break s.unwrap_or_else(|_| Err(std::io::Error::other("wait"))),
            _ = int.recv() => sys::signal_group(pgid, 2),
            _ = term.recv() => sys::signal_group(pgid, 15),
            _ = hup.recv() => sys::signal_group(pgid, 1),
            m = async { conn.as_mut().expect("connected").recv().await }, if connected => {
                if m.is_none() {
                    conn = None;
                    adopt_until = Some(Instant::now() + args.wait);
                    eprintln!("waaagh build: lost the daemon; {} runs on and is re-registered when it is back", g.id);
                }
            }
            () = tokio::time::sleep(Duration::from_millis(250)), if !connected && adopting => {
                if adopt_until.is_some_and(|t| Instant::now() >= t) {
                    adopting = false;
                    continue;
                }
                if let Ok(mut cn) = Conn::open(&paths.sock).await {
                    match tokio::time::timeout(Duration::from_secs(2), cn.call(&ClientMsg::Request(Box::new(adopt_req.clone())))).await {
                        Ok(Some(ServerMsg::Granted { .. })) => {
                            eprintln!("waaagh build: {} adopted by daemon {}", g.id, cn.boot);
                            conn = Some(cn);
                        }
                        Ok(Some(ServerMsg::Error { message })) => {
                            eprintln!("waaagh build: {message}; {} runs on unscheduled", g.id);
                            adopting = false;
                        }
                        _ => {}
                    }
                }
            }
        }
    };
    let code = code_of(status);
    if let Some(mut cn) = conn {
        let _ = tokio::time::timeout(Duration::from_secs(2), cn.call(&ClientMsg::End { id: g.id.clone(), exit_code: code })).await;
    }
    code
}
