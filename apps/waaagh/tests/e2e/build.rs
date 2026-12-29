//! `waaagh build`: a real daemon on a socket in a scratch directory, real wrappers and commands
//! (docs/build-scheduler.md). Waits are on events (a file written, the queue's answer), with wall
//! time only as the cap (docs/timing-tests.md). The daemon's timings are shortened by its hidden
//! flags, and its host load is read from a file, so the tests control external load.
//!
//! Every daemon runs on its own state directory and socket, under a 2 GB RSS watchdog on its pid,
//! and reads its host's disk and available memory from files. Every process group a test starts is killed when the test
//! ends; a test the runner kills runs no `Drop`, so the daemon also exits when its stdin, a pipe
//! only the test holds, reaches end of file (`--lifeline-stdin`), and the tests' commands give up
//! after a minute. Waits are capped at [`CAP`], under nextest's 30 s, so a stuck wait panics and
//! its cleanup runs before the runner kills the test.

use std::path::{Path, PathBuf};
use std::process::{ChildStdin, Command, Output, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use serde_json::Value;
use waaagh_core::clock::System;
use waaagh_core::wait::{Budget, until_blocking};
use waaagh_testkit::{GroupChild, Scratch, spawn_group};

/// The binary, made absolute before any command starts in another directory: under Bazel
/// `CARGO_BIN_EXE_waaagh` is relative to the test's working directory, which the test never changes.
static BIN: LazyLock<PathBuf> =
    LazyLock::new(|| std::path::absolute(env!("CARGO_BIN_EXE_waaagh")).expect("the waaagh binary's absolute path"));
/// The watchdog's limit on a daemon's resident size.
const RSS_LIMIT: u64 = 2 << 30;
/// The cap on every wait: under nextest's 30 s (`.config/nextest.toml`), so a stuck wait panics and
/// the test's `Drop`s stop what it started before the runner kills the process.
const CAP: Budget = Budget { cap: Duration::from_secs(20), ..Budget::TEST };
/// What the daemon reads as its builds' disk, free and total bytes: far over the 100 GB floor.
const DISK: &str = "1000000000000 2000000000000";

/// `waaagh`, which never installs or removes this user's launchd agent, whatever environment the
/// tests run in: the flag that lets `run` install it is off, and the agent's directory and
/// launchctl (test-only overrides) point at nothing. A test of the agent sets its own.
fn waaagh() -> Command {
    let mut c = Command::new(&*BIN);
    c.env_remove("ORCHESTRATE_BUILD_DAEMON").env_remove("ORCHESTRATE_BUILD_AGENT").env_remove("WAAAGH_LAUNCHD_LABEL");
    // The tests may themselves run in a build daemon's grant, where a `run` would nest and never ask.
    c.env_remove("WAAAGH_BUILD_GRANT").env_remove("WAAAGH_BUILD_WRAPPER").env_remove("WAAAGH_BUILD_NESTED");
    c.env("WAAAGH_LAUNCH_AGENTS_DIR", "/nonexistent/LaunchAgents").env("WAAAGH_LAUNCHCTL", "/nonexistent/launchctl");
    c
}

fn wait<T>(what: &str, check: impl FnMut() -> Option<T>) -> T {
    until_blocking(&System, std::thread::sleep, what, CAP, check).unwrap_or_else(|e| panic!("{e}"))
}

/// Kills a daemon whose resident size passes [`RSS_LIMIT`]; stops when told or when the pid is gone.
struct Watchdog(Arc<AtomicBool>);

impl Watchdog {
    fn on(pid: u32) -> Watchdog {
        let stop = Arc::new(AtomicBool::new(false));
        let s = stop.clone();
        std::thread::spawn(move || {
            while !s.load(Ordering::Relaxed) {
                match kae_spectra_proc::process(pid) {
                    Ok(Some(p)) if p.rss_bytes.is_some_and(|b| b > RSS_LIMIT) => {
                        kill_group(pid);
                        panic!("daemon {pid} passed 2 GB resident");
                    }
                    Ok(Some(_)) => {}
                    _ => break,
                }
                std::thread::sleep(Duration::from_millis(200));
            }
        });
        Watchdog(stop)
    }
}

impl Drop for Watchdog {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

fn kill_group(pgid: u32) {
    if let Some(p) = i32::try_from(pgid).ok().and_then(rustix::process::Pid::from_raw) {
        let _ = rustix::process::kill_process_group(p, rustix::process::Signal::KILL);
    }
}

/// A daemon, its watchdog and its lifeline: the write end of its stdin, closed when the test ends.
type Daemon = (GroupChild, Watchdog, ChildStdin);

/// A scratch state directory with a daemon on it.
struct Host {
    dir: Scratch,
    daemon: Option<Daemon>,
    cores: &'static [&'static str],
}

impl Host {
    /// A daemon of 8 cores that promises 8, for examples that fill it.
    fn new(tag: &str) -> Host {
        Host::with(tag, &["--cores", "8", "--tokens", "8"])
    }

    fn with(tag: &str, cores: &'static [&'static str]) -> Host {
        let dir = Scratch::short(tag);
        std::fs::write(dir.join("busy"), "0").expect("busy file");
        std::fs::write(dir.join("disk"), DISK).expect("disk file");
        std::fs::write(dir.join("memory"), "unknown").expect("memory file");
        let mut h = Host { dir, daemon: None, cores };
        h.start_daemon();
        h
    }

    fn start_daemon(&mut self) {
        let mut cmd = waaagh();
        cmd.args(["build", "--state-dir"]).arg(self.dir.path()).arg("serve").args(self.cores).args(["--lifeline-stdin", "--busy-from"]);
        cmd.arg(self.dir.join("busy")).arg("--disk-from").arg(self.dir.join("disk")).arg("--memory-from").arg(self.dir.join("memory"));
        cmd.args(["--tick-ms", "50", "--window-ms", "200", "--start-gap-ms", "50", "--young-ms", "200"]);
        cmd.stdin(Stdio::piped()).stdout(Stdio::null()).stderr(self.log("daemon")).env("RUST_LOG", "info");
        let mut child = spawn_group(&mut cmd).expect("spawn the daemon");
        let lifeline = child.child().stdin.take().expect("the daemon's stdin");
        let dog = Watchdog::on(child.id());
        self.daemon = Some((child, dog, lifeline));
        wait("the daemon to answer queue", || self.try_queue());
    }

    fn stop_daemon(&mut self) {
        if let Some((child, _dog, _lifeline)) = self.daemon.take() {
            child.kill().expect("kill the daemon");
        }
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }

    fn log(&self, name: &str) -> Stdio {
        Stdio::from(std::fs::OpenOptions::new().create(true).append(true).open(self.path(&format!("{name}.log"))).expect("log file"))
    }

    fn read(&self, name: &str) -> Option<String> {
        std::fs::read_to_string(self.path(name)).ok()
    }

    fn build(&self, args: &[&str]) -> Output {
        waaagh().args(["build", "--state-dir"]).arg(self.dir.path()).args(args).output().expect("waaagh build")
    }

    fn try_queue(&self) -> Option<Value> {
        let out = self.build(&["queue", "--json"]);
        out.status.success().then(|| serde_json::from_slice(&out.stdout).expect("queue json"))
    }

    fn queue(&self) -> Value {
        self.try_queue().expect("the daemon answers queue")
    }

    /// Waits until the queue's entries satisfy `f`, and returns the queue.
    fn queue_until(&self, what: &str, mut f: impl FnMut(&Value) -> bool) -> Value {
        wait(what, || self.try_queue().filter(|q| f(q)))
    }

    /// Starts `waaagh build run --lane NAME OPTS -- sh -c SCRIPT` in the scratch directory, its
    /// stderr in NAME.log. It waits a minute for a grant unless OPTS say otherwise.
    fn run(&self, name: &str, opts: &[&str], script: &str) -> GroupChild {
        let mut cmd = waaagh();
        cmd.args(["build", "--state-dir"]).arg(self.dir.path()).args(["run", "--lane", name]).args(opts);
        if !opts.contains(&"--wait") {
            cmd.args(["--wait", "60s"]);
        }
        cmd.args(["--", "sh", "-c", script]).current_dir(self.dir.path()).env("ORCHESTRATE_STATE_DIR", self.dir.path());
        cmd.env("WAAAGH", &*BIN).env_remove("WAAAGH_BUILD_GRANT").env_remove("WAAAGH_BUILD_WRAPPER");
        cmd.stdout(Stdio::null()).stderr(self.log(name));
        spawn_group(&mut cmd).expect("spawn waaagh build run")
    }

    /// The environment NAME's command wrote (`env` output), once it is there.
    fn env_of(&self, name: &str) -> std::collections::BTreeMap<String, String> {
        let text = wait(&format!("{name}'s command to start"), || self.read(&format!("{name}.env")));
        text.lines().filter_map(|l| l.split_once('=')).map(|(k, v)| (k.to_owned(), v.to_owned())).collect()
    }

    fn stop(&self, name: &str) {
        std::fs::write(self.path(&format!("{name}.stop")), "").expect("stop file");
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        // The builds' own groups: the wrappers put each command in a group of its own.
        for e in std::fs::read_dir(self.dir.path()).into_iter().flatten().flatten() {
            if e.path().extension().is_some_and(|x| x == "pid")
                && let Some(pid) = std::fs::read_to_string(e.path()).ok().and_then(|s| s.trim().parse::<u32>().ok())
            {
                kill_group(pid);
            }
        }
        self.stop_daemon();
    }
}

/// A command that records its pid and environment, then waits for NAME.stop, giving up after a
/// minute (3000 polls) so a test the runner killed leaves nothing running.
fn child(name: &str) -> String {
    format!(
        "echo $$ > {name}.pid; env > {name}.env.tmp && mv {name}.env.tmp {name}.env; i=0; while [ ! -e {name}.stop ] && [ $i -lt 3000 ]; do i=$((i + 1)); sleep 0.02; done"
    )
}

fn entries(q: &Value) -> Vec<Value> {
    q["entries"].as_array().cloned().unwrap_or_default()
}

fn entry<'a>(q: &'a Value, lane: &str) -> Option<&'a Value> {
    q["entries"].as_array()?.iter().find(|e| e["lane"] == lane)
}

fn exit_code(child: GroupChild) -> Option<i32> {
    child.wait_with_output().expect("wrapper exits").status.code()
}

#[test]
fn two_builds_share_the_cores_and_a_third_waits_for_them() {
    let h = Host::new("build-share");
    let four = ["--tool", "generic", "--cores-min", "4", "--cores-max", "4"];
    let a = h.run("a", &four, &child("a"));
    let env = h.env_of("a");
    for k in ["CARGO_BUILD_JOBS", "NEXTEST_TEST_THREADS", "RUST_TEST_THREADS", "WAAAGH_BUILD_CORES"] {
        assert_eq!(env.get(k).map(String::as_str), Some("4"), "{k}: every grant exports every cap");
    }
    assert_eq!(env.get("MAKEFLAGS").map(String::as_str), Some("-j4"), "no jobserver for a generic grant");
    let b = h.run("b", &four, &child("b"));
    assert_eq!(h.env_of("b").get("WAAAGH_BUILD_CORES").map(String::as_str), Some("4"));
    let c = h.run("c", &four, &child("c"));
    let q = h
        .queue_until("c to wait for cores", |q| entry(q, "c").and_then(|e| e["reason"].as_str()).is_some_and(|r| r.contains("cores busy")));
    let why = entry(&q, "c").and_then(|e| e["reason"].as_str()).unwrap_or_default().to_owned();
    assert!(why.contains("8 of 8 cores busy, needs 4"), "{why}");
    assert_eq!(q["free"], 0);
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
    assert_eq!(h.env_of("c").get("WAAAGH_BUILD_CORES").map(String::as_str), Some("4"), "c takes a's cores");
    h.stop("b");
    h.stop("c");
    assert_eq!((exit_code(b), exit_code(c)), (Some(0), Some(0)));
    let q = h.queue_until("every grant to end", |q| entries(q).is_empty());
    assert_eq!((q["budget"].as_u64(), q["free"].as_u64()), (Some(8), Some(8)));
}

/// A caller that names no cores gets a quarter of the host's, at least 2, not the host: 31 jobs once,
/// on 16 cores. The daemon's own settings promise 1.2 times the cores: 6 on a host of 5.
#[test]
fn callers_that_name_no_cores_share_1_2_times_the_host() {
    let mut h = Host::with("build-share12", &["--cores", "5"]);
    assert_eq!((h.queue()["budget"].as_u64(), h.queue()["cpus"].as_u64()), (Some(6), Some(5)));
    let names = ["a", "b", "c"];
    let runs = names.map(|n| {
        let w = h.run(n, &["--tool", "make", "--kind", "build", "--serial-key", n], &child(n));
        let env = h.env_of(n);
        for k in ["CARGO_BUILD_JOBS", "NEXTEST_TEST_THREADS", "RUST_TEST_THREADS", "WAAAGH_BUILD_CORES"] {
            assert_eq!(env.get(k).map(String::as_str), Some("2"), "{n}: {k}");
        }
        w
    });
    let q = h.queue();
    assert_eq!((q["granted"].as_u64(), q["used"].as_f64().map(|u| u < 6.0)), (Some(6), Some(true)), "{q}");
    let e = entry(&q, "a").expect("a");
    assert!(e["used"].is_number(), "{q}");
    let said = String::from_utf8(h.build(&["queue"]).stdout).expect("utf-8");
    assert!(said.starts_with("cores: 6 to promise, 6 granted, "), "{said}");
    for n in names {
        h.stop(n);
    }
    assert_eq!(runs.map(exit_code), [Some(0); 3]);
    h.queue_until("every grant to end", |q| entries(q).is_empty());
    // What happened is in the state directory, with times, and the next daemon adds to it.
    h.stop_daemon();
    h.start_daemon();
    let text = h.read("build-daemon/events.jsonl").expect("events");
    let events: Vec<Value> = text.lines().map(|l| serde_json::from_str(l).expect("a JSON line")).collect();
    let count = |name: &str| events.iter().filter(|e| e["event"] == name).count();
    assert_eq!((count("started"), count("granted"), count("ended")), (2, 3, 3), "{text}");
    let load = events.iter().find(|e| e["event"] == "load").expect("a load line");
    assert_eq!(load["promised"], 6);
    assert!(events.iter().all(|e| e["at"].as_f64().is_some_and(|t| t > 1.7e9)), "{text}");
    let history = h.read("build-daemon/history.jsonl").expect("history");
    let run: Value = serde_json::from_str(history.lines().next().expect("a run")).expect("json");
    assert!(run["ended_unix"].is_u64() && run["waited_s"].is_number() && run["held_core_s"].is_number(), "{run}");
}

/// waaagh#856: the log says of each build what it waited for and how it ended, and `summary` adds it up
/// with the scripts' `ungranted` lines, whether or not a daemon runs.
#[test]
fn the_log_says_why_builds_waited_and_how_they_ended_and_summary_adds_it_up() {
    let mut h = Host::new("build-summary");
    let all = ["--tool", "generic", "--cores-min", "8", "--cores-max", "8"];
    let a = h.run("a", &all, &child("a"));
    h.env_of("a");
    let b = h.run("b", &all, &format!("{}; exit 3", child("b")));
    h.queue_until("b to wait for cores", |q| entry(q, "b").and_then(|e| e["reason"].as_str()).is_some_and(|r| r.contains("cores busy")));
    let late = h.run("late", &[&all[..], &["--wait", "1s"]].concat(), "true");
    assert_eq!(exit_code(late), Some(75));
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
    h.env_of("b");
    h.stop("b");
    assert_eq!(exit_code(b), Some(3));
    // c's wrapper is killed: its end is logged once its group is empty, with no exit status.
    let c = h.run("c", &all, &child("c"));
    h.env_of("c");
    h.queue_until("c to run", |q| entry(q, "c").is_some_and(|e| e["state"] == "running"));
    c.kill().expect("kill the wrapper");
    kill_group(h.read("c.pid").and_then(|s| s.trim().parse().ok()).expect("c's pid"));
    // Not an empty queue: `late` keeps its place for the grace.
    h.queue_until("c's grant to end", |q| entry(q, "c").is_none());

    let text = h.read("build-daemon/events.jsonl").expect("events");
    let events: Vec<Value> = text.lines().map(|l| serde_json::from_str(l).expect("a JSON line")).collect();
    let of = |event: &str, lane: &str| {
        events.iter().find(|e| e["event"] == event && e["lane"] == lane).unwrap_or_else(|| panic!("{event} of {lane}: {text}")).clone()
    };
    let (first, second) = (of("granted", "a"), of("granted", "b"));
    assert_ne!(first["cause"], "cores", "a found every core free: {first}");
    assert_eq!(second["cause"], "cores", "{second}");
    assert!(second["reason"].as_str().is_some_and(|r| r.contains("8 of 8 cores busy, needs 8")), "{second}");
    assert!(second["key"].as_str().is_some_and(|k| k.contains("generic")), "{second}");
    let (waited, held) = (second["waited_s"].as_f64().expect("a wait"), second["waited_for_s"].as_object().expect("causes"));
    let sum: f64 = held.values().filter_map(Value::as_f64).sum();
    assert!((sum - waited).abs() < 0.01 && waited > 1.0, "the causes add up to the wait: {second}");
    let expired = of("expired", "late");
    assert!(expired["waited_s"].as_f64().is_some_and(|w| w >= 1.0) && expired["reason"].is_string(), "{expired}");
    let ends = ["a", "b", "c"].map(|l| of("ended", l)["exit_code"].as_i64());
    assert_eq!(ends, [Some(0), Some(3), None], "{text}");

    h.stop_daemon();
    let mut log = std::fs::OpenOptions::new().append(true).open(h.path("build-daemon/events.jsonl")).expect("events");
    std::io::Write::write_all(&mut log, b"{\"at\":1800000000,\"event\":\"ungranted\",\"by\":\"gate-slot.sh\",\"why\":\"unavailable\"}\n")
        .expect("append");
    let out = h.build(&["summary", "--json"]);
    assert!(out.status.success(), "{out:?}");
    let s: Value = serde_json::from_slice(&out.stdout).expect("json");
    let n = |k: &str| s[k].as_u64();
    assert_eq!((n("grants"), n("expired"), n("ungranted"), s["ungranted_pct"].as_f64()), (Some(3), Some(1), Some(1), Some(25.0)), "{s}");
    assert_eq!((n("ended"), n("failed"), n("exit_unknown"), n("not_ended")), (Some(3), Some(1), Some(1), Some(0)), "{s}");
    assert_eq!((s["cores"].as_f64(), s["busy_pct"].as_f64()), (Some(8.0), Some(0.0)), "the busy file says 0: {s}");
    let said = String::from_utf8(h.build(&["summary"]).stdout).expect("utf-8");
    assert!(said.contains("wait: median ") && said.contains("ran without a grant: 1 (25.0%): unavailable 1"), "{said}");
}

/// A script that holds cores and uses none gives them to a build that waits, in the daemon's count
/// and in the FIFO of one that has it, and keeps one.
#[test]
fn a_grant_that_uses_little_gives_cores_back_to_a_build_that_waits() {
    let h = Host::with("build-giveback", &["--cores", "8", "--tokens", "8", "--idle-after-ms", "300"]);
    let a = h.run("a", &["--tool", "generic", "--cores-max", "4"], &child("a"));
    h.env_of("a");
    let j = h.run("j", &["--tool", "make", "--kind", "build", "--cores-min", "4", "--cores-max", "4", "--serial-key", "/j"], &child("j"));
    let fifo = PathBuf::from(h.env_of("j")["MAKEFLAGS"].split("fifo:").nth(1).expect("fifo").to_owned());
    let q = h.queue();
    assert_eq!((entry(&q, "a").map(|e| e["cores"].clone()), fifo_bytes(&fifo)), (Some(4.into()), 3), "no one waits: {q}");
    let w = h.run("w", &["--tool", "generic", "--cores-min", "5", "--cores-max", "5"], &child("w"));
    assert_eq!(h.env_of("w").get("WAAAGH_BUILD_CORES").map(String::as_str), Some("5"));
    let q = h.queue();
    assert_eq!(entry(&q, "a").map(|e| e["cores"].clone()), Some(1.into()), "{q}");
    assert_eq!((entry(&q, "j").map(|e| e["cores"].clone()), fifo_bytes(&fifo)), (Some(2.into()), 1), "one spare byte: {q}");
    for n in ["a", "j", "w"] {
        h.stop(n);
    }
    assert_eq!([a, j, w].map(exit_code), [Some(0); 3]);
    let q = h.queue_until("every grant to end", |q| entries(q).is_empty());
    assert_eq!(q["free"], 8, "every token is back");
}

/// A timing run on the daemon's own settings: every token, so nothing beside it, and the real cores.
#[test]
fn an_alone_run_gets_the_real_cores_not_the_promised_ones() {
    let h = Host::with("build-alone4", &["--cores", "4"]);
    let t = h.run("t", &["--alone", "--tool", "make", "--kind", "build"], &child("t"));
    let env = h.env_of("t");
    assert_eq!(env.get("RUST_TEST_THREADS").map(String::as_str), Some("4"));
    let fifo = PathBuf::from(env["MAKEFLAGS"].split("fifo:").nth(1).expect("fifo").to_owned());
    assert_eq!(fifo_bytes(&fifo), 3);
    let q = h.queue();
    assert_eq!((q["granted"].as_u64(), q["free"].as_u64()), (Some(4), Some(0)), "{q}");
    h.stop("t");
    assert_eq!(exit_code(t), Some(0));
}

/// waaagh#1014: work done in processes too short for the daemon's tables is the build's own. The daemon reads
/// the real table: two shells do nothing but start others, one after the other, that spin for some 20 ms.
#[test]
fn what_a_builds_short_processes_use_is_counted_as_its_own() {
    let h = Host::with("build-short", &["--cores", "8"]);
    let script = "echo $$ > a.pid; for w in 1 2; do (n=0; while [ ! -e a.stop ] && [ $n -lt 2000 ]; do n=$((n + 1)); \
        sh -c 'i=0; while [ $i -lt 6000 ]; do i=$((i + 1)); done'; done) & done; wait";
    let a = h.run("a", &["--tool", "generic", "--cores-max", "1"], script);
    // Of the two cores they use where they get them, the two shells that stay take a tenth.
    let q = h.queue_until("the short processes to count", |q| entry(q, "a").is_some_and(|e| e["used"].as_f64() > Some(0.5)));
    assert!(q["used"].as_f64() > Some(0.5), "{q}");
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
}

/// Other programs crowd the host: `queue` and the log say so and name them, also with no build to watch
/// (waaagh#876), builds still start, and it is over when the load is. Every core is busy outside, and 10
/// are promised on 8.
#[test]
fn a_crowded_host_is_said_with_who_crowds_it_and_builds_still_start() {
    let h = Host::with("build-crowd", &["--cores", "8"]);
    std::fs::write(h.path("busy.load"), "21").expect("load");
    std::fs::write(h.path("busy"), "8").expect("busy");
    // The first warning comes before the daemon has looked at the processes, and names none yet.
    let q = h.queue_until("the warning to name them", |q| q["warning"].as_str().is_some_and(|w| w.contains(" processes, ")));
    let a = h.run("a", &["--tool", "generic"], &child("a"));
    h.env_of("a");
    let w = q["warning"].as_str().unwrap_or_default().to_owned();
    assert!(w.starts_with("other programs crowd this host: ") && w.contains(" processes, "), "{w}");
    std::fs::write(h.path("busy.load"), "15").expect("load");
    h.queue_until("the warning to end", |q| q["warning"].is_null());
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
    let log = h.read("daemon.log").unwrap_or_default();
    let said = ["build.crowded:", "build.crowded.named:", "build.crowded.over"].map(|m| log.matches(m).count());
    assert_eq!(said, [1, 1, 1], "each said once: {log}");
}

/// The default minimum is an eighth of the cores, 1 of this daemon's 8: with 4, a build waited for as
/// long as anything outside used more than 4.
#[test]
fn a_build_starts_beside_outside_load_that_leaves_a_few_cores() {
    let h = Host::new("build-quarter");
    std::fs::write(h.path("busy"), "5.5").expect("busy file");
    h.queue_until("the window to hold the load", |q| q["host_busy"].as_f64().is_some_and(|b| b > 5.4));
    let a = h.run("a", &["--tool", "make", "--kind", "build"], &child("a"));
    assert_eq!(h.env_of("a").get("CARGO_BUILD_JOBS").map(String::as_str), Some("2"));
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
}

#[test]
fn a_nested_cargo_runs_in_the_outer_grant_without_asking() {
    let h = Host::new("build-nest");
    let bin = h.path("bin");
    std::fs::create_dir(&bin).expect("bin");
    // A stand-in cargo: records its environment and process group, then waits.
    let cargo = bin.join("cargo");
    std::fs::write(&cargo, format!("#!/bin/sh\nps -o pgid= -p $$ | tr -d ' ' > inner.pgid\n{}\n", child("inner"))).expect("cargo");
    std::fs::set_permissions(&cargo, std::os::unix::fs::PermissionsExt::from_mode(0o755)).expect("chmod");
    let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap_or_default());
    let outer = format!("echo $$ > outer.pid; PATH='{path}' \"$WAAAGH\" build run -- cargo build 2> inner.log; echo $? > inner.code");
    let o = h.run("outer", &["--tool", "generic", "--cores-max", "6"], &outer);
    let env = h.env_of("inner");
    let q = h.queue();
    assert_eq!(entries(&q).len(), 1, "one grant, the outer one: {q}");
    let outer_id = entries(&q)[0]["id"].as_str().unwrap_or_default().to_owned();
    assert_eq!(env.get("WAAAGH_BUILD_GRANT"), Some(&outer_id));
    assert_eq!(env.get("CARGO_BUILD_JOBS").map(String::as_str), Some("6"), "the outer grant's caps");
    let pgid = wait("the inner pgid", || h.read("inner.pgid").filter(|s| !s.trim().is_empty()));
    assert_eq!(pgid.trim(), h.read("outer.pid").unwrap_or_default().trim(), "the nested command stays in the outer group");
    h.stop("inner");
    assert_eq!(exit_code(o), Some(0));
    assert_eq!(h.read("inner.code").map(|s| s.trim().to_owned()).as_deref(), Some("0"));
    assert!(!h.read("inner.log").unwrap_or_default().contains("granted"), "the nested run asked nothing");
}

#[test]
fn a_killed_wrappers_grant_is_held_until_its_group_is_empty() {
    let h = Host::new("build-kill");
    let w = h.run("a", &["--tool", "generic", "--cores-max", "3"], &child("a"));
    h.env_of("a");
    w.kill().expect("kill the wrapper");
    // The wrapper is gone and its connection closed; the command's group runs on and keeps the grant.
    let q = h.queue_until("the grant to show its command running", |q| entry(q, "a").is_some_and(|e| e["state"] == "running"));
    assert_eq!(q["free"], 5, "{q}");
    let pgid: u32 = h.read("a.pid").and_then(|s| s.trim().parse().ok()).expect("a's pid");
    kill_group(pgid);
    let q = h.queue_until("the grant to be freed once its group is empty", |q| entries(q).is_empty());
    assert_eq!(q["free"], 8);
}

#[test]
fn a_restarted_daemon_adopts_a_running_build_without_losing_its_tokens() {
    let mut h = Host::new("build-adopt");
    let w = h.run("a", &["--tool", "make", "--kind", "build", "--cores-min", "4", "--cores-max", "4"], &child("a"));
    let env = h.env_of("a");
    let fifo = env.get("MAKEFLAGS").and_then(|m| m.split("fifo:").nth(1)).map(PathBuf::from).expect("a jobserver FIFO");
    let id = env.get("WAAAGH_BUILD_GRANT").cloned().expect("grant id");
    assert_eq!(fifo_bytes(&fifo), 3, "4 tokens: 3 bytes and the implicit one");
    h.stop_daemon();
    h.start_daemon();
    let q = h.queue_until("the new daemon to adopt the build", |q| entry(q, "a").is_some());
    let e = entry(&q, "a").expect("adopted");
    assert_eq!((e["id"].as_str(), e["state"].as_str(), e["cores"].as_u64()), (Some(id.as_str()), Some("running"), Some(4)));
    assert_eq!(q["free"], 4, "the adopted build's cores are not free: {q}");
    assert_eq!(fifo_bytes(&fifo), 3, "the FIFO kept its bytes through the restart");
    assert!(h.read("a.log").unwrap_or_default().contains("adopted by daemon"));
    h.stop("a");
    assert_eq!(exit_code(w), Some(0));
    let q = h.queue_until("the adopted grant to end", |q| entries(q).is_empty());
    assert_eq!(q["free"], 8, "every token is back");
}

#[test]
fn an_alone_run_waits_for_outside_load_under_one_core_and_nothing_passes_it() {
    let h = Host::new("build-alone");
    std::fs::write(h.path("busy"), "3").expect("busy");
    // With the host busy, an alone run that may wait one second is not granted: exit 75.
    let short = h.run("short", &["--alone", "--wait", "1s"], "echo ran > short.ran");
    assert_eq!(exit_code(short), Some(75));
    assert!(h.read("short.ran").is_none(), "not run");
    let said = h.read("short.log").unwrap_or_default();
    assert!(said.contains("not granted within 1s: alone run waiting for outside load"), "the reason, with the 75: {said}");
    let t = h.run("t", &["--alone"], &child("t"));
    let q = h.queue_until("the alone run to wait for quiet", |q| {
        entry(q, "t").and_then(|e| e["reason"].as_str()).is_some_and(|r| r.starts_with("alone run waiting for outside load"))
    });
    assert_eq!(q["free"], 5, "{q}");
    let late = h.run("late", &["--tool", "generic", "--cores-max", "2"], &child("late"));
    h.queue_until("a later build to wait behind the alone run", |q| {
        entry(q, "late").and_then(|e| e["reason"].as_str()).is_some_and(|r| r.contains("alone run"))
    });
    std::fs::write(h.path("busy"), "0.5").expect("busy");
    assert_eq!(h.env_of("t").get("WAAAGH_BUILD_CORES").map(String::as_str), Some("8"), "the whole budget");
    assert!(h.read("late.env").is_none(), "nothing beside an alone run");
    h.stop("t");
    assert_eq!(exit_code(t), Some(0));
    h.env_of("late");
    h.stop("late");
    assert_eq!(exit_code(late), Some(0));
}

#[test]
fn each_jobserver_grant_gets_its_own_fifo_with_its_tokens() {
    let h = Host::new("build-fifo");
    let make = |cores: &'static str, key: &'static str| {
        ["--tool", "make", "--kind", "build", "--cores-min", "2", "--cores-max", cores, "--serial-key", key]
    };
    let a = h.run("a", &make("5", "/a"), &child("a"));
    let fa = PathBuf::from(h.env_of("a")["MAKEFLAGS"].split("fifo:").nth(1).expect("fifo").to_owned());
    let b = h.run("b", &make("3", "/b"), &child("b"));
    let eb = h.env_of("b");
    let fb = PathBuf::from(eb["MAKEFLAGS"].split("fifo:").nth(1).expect("fifo").to_owned());
    assert_ne!(fa, fb);
    assert_eq!(eb["MAKEFLAGS"], format!("-j3 --jobserver-auth=fifo:{}", fb.display()));
    assert_eq!(eb["CARGO_MAKEFLAGS"], eb["MAKEFLAGS"]);
    assert_eq!((fifo_bytes(&fa), fifo_bytes(&fb)), (4, 2), "allot − 1 bytes each");
    // A build takes a token and gives it back, as make and cargo do.
    let (mut r, mut w) = open_fifo(&fb);
    let mut buf = [0u8; 8];
    assert_eq!(std::io::Read::read(&mut r, &mut buf).expect("read"), 2, "no more bytes than tokens");
    assert_eq!(&buf[..2], b"++");
    std::io::Write::write_all(&mut w, &buf[..2]).expect("give back");
    assert_eq!(fifo_bytes(&fb), 2);
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
    wait("a's FIFO to be removed", || (!fa.exists()).then_some(()));
    h.stop("b");
    assert_eq!(exit_code(b), Some(0));
}

/// Section 3's jobserver checks, on the cargo that runs this suite: cargo given a grant's FIFO takes
/// its jobs from it rather than from its own `-j` (here `CARGO_BUILD_JOBS=8` beside a FIFO of 1
/// byte), and gives every token back. Four crates' build scripts record how many of them run at once.
/// Measured on 2026-12-21 with cargo 1.100.1 by the probe this test replaces: 0 bytes ran 1 at a
/// time, 3 bytes 4, and 7 bytes with `CARGO_BUILD_JOBS=2` ran 6, so the FIFO's tokens are the bound.
#[test]
fn cargo_takes_its_jobs_from_the_grants_fifo_and_gives_them_back() {
    let h = Host::new("build-cargo-js");
    let ws = h.path("ws");
    for d in ["running", "seen"] {
        std::fs::create_dir_all(ws.join(d)).expect("mkdir");
    }
    let mut members = Vec::new();
    for i in 1..=4 {
        let c = ws.join(format!("c{i}"));
        std::fs::create_dir_all(c.join("src")).expect("crate dir");
        std::fs::write(c.join("Cargo.toml"), format!("[package]\nname = \"c{i}\"\nversion = \"0.1.0\"\nedition = \"2021\"\n"))
            .expect("manifest");
        std::fs::write(c.join("src/lib.rs"), "").expect("lib");
        std::fs::write(c.join("build.rs"), BUILD_RS).expect("build.rs");
        members.push(format!("\"c{i}\""));
    }
    std::fs::write(ws.join("Cargo.toml"), format!("[workspace]\nmembers = [{}]\nresolver = \"2\"\n", members.join(", ")))
        .expect("workspace");
    let cargo = std::env::var("CARGO").unwrap_or_else(|_| "cargo".into());
    let script = format!(
        "cd ws && echo $$ > c.pid && js=${{MAKEFLAGS##*fifo:}} && printf %s \"$js\" > ../js.path && CARGO_TARGET_DIR=../target CARGO_BUILD_JOBS=8 '{cargo}' build -q --offline; echo $? > ../built; i=0; while [ ! -e ../c.stop ] && [ $i -lt 3000 ]; do i=$((i + 1)); sleep 0.02; done"
    );
    let w = h.run("c", &["--tool", "cargo", "--kind", "build", "--cores-min", "2", "--cores-max", "2"], &script);
    let fifo = PathBuf::from(wait("the FIFO's path", || h.read("js.path").filter(|p| !p.is_empty())));
    let built = wait("cargo to finish", || h.read("built").filter(|s| s.ends_with('\n')));
    assert_eq!(built.trim(), "0", "{}", h.read("c.log").unwrap_or_default());
    assert_eq!(fifo_bytes(&fifo), 1, "cargo gave its token back");
    h.stop("c");
    assert_eq!(exit_code(w), Some(0));
    let most = std::fs::read_dir(ws.join("seen"))
        .expect("seen")
        .flatten()
        .filter_map(|e| std::fs::read_to_string(e.path()).ok()?.trim().parse::<u32>().ok())
        .max()
        .expect("the build scripts ran");
    assert!(most <= 2, "a grant of 2 (1 byte and the implicit token) ran {most} jobs at once");
    wait("the grant to end", || h.try_queue().filter(|q| entries(q).is_empty()));
    assert!(!fifo.exists(), "the FIFO goes with its grant");
}

/// A build script that records how many of the workspace's build scripts run beside it.
const BUILD_RS: &str = r#"use std::{fs, path::Path, time::Duration};
fn main() {
    let root = Path::new(&std::env::var_os("CARGO_MANIFEST_DIR").unwrap()).parent().unwrap().to_owned();
    let me = root.join("running").join(env!("CARGO_PKG_NAME"));
    fs::write(&me, "").unwrap();
    std::thread::sleep(Duration::from_millis(300));
    let n = fs::read_dir(root.join("running")).unwrap().count();
    fs::write(root.join("seen").join(env!("CARGO_PKG_NAME")), n.to_string()).unwrap();
    fs::remove_file(&me).unwrap();
}
"#;

#[test]
fn run_exits_69_without_running_the_command_when_no_daemon_answers() {
    let dir = Scratch::short("build-down");
    let out = waaagh()
        .args(["build", "--state-dir"])
        .arg(dir.path())
        .args(["run", "--lane", "x", "--unavailable-file"])
        .arg(dir.join("down"))
        .args(["--", "sh", "-c", "echo ran > ran"])
        .current_dir(dir.path())
        .output()
        .expect("run");
    assert_eq!(out.status.code(), Some(69), "{}", String::from_utf8_lossy(&out.stderr));
    assert!(!dir.join("ran").exists());
    assert_eq!(std::fs::read_to_string(dir.join("down")).ok().as_deref(), Some("unavailable\n"), "the file says not run");
    let q = waaagh().args(["build", "--state-dir"]).arg(dir.path()).arg("queue").output().expect("queue");
    assert_eq!(q.status.code(), Some(69));
}

/// A command that ran and itself exited 69 is told apart from an unavailable daemon: its 69 comes
/// back and `--unavailable-file` stays unwritten, so the scripts don't run it again.
#[test]
fn a_commands_own_69_comes_back_without_the_unavailable_file() {
    let h = Host::new("build-own69");
    let down = h.path("down");
    let down_s = down.display().to_string();
    let w = h.run("a", &["--tool", "generic", "--unavailable-file", &down_s], "echo ran >> a.ran; exit 69");
    assert_eq!(exit_code(w), Some(69));
    assert_eq!(h.read("a.ran").as_deref(), Some("ran\n"), "run once");
    assert!(!down.exists(), "the daemon answered: nothing says unavailable");
}

/// Available memory the daemon read holds a build whose peak doesn't fit beside the 8 GB floor;
/// memory it couldn't read is unknown, not zero, and the build goes on CPU alone (section 4,
/// Admission). `queue` reports what it read.
#[test]
fn memory_admission_holds_on_a_known_shortfall_and_admits_on_cpu_alone_when_unknown() {
    let h = Host::new("build-mem");
    std::fs::write(h.path("memory"), "10000").expect("memory");
    h.queue_until("the daemon to read 10000 MB", |q| q["mem_available_mb"] == 10000);
    let a = h.run("a", &["--tool", "generic", "--mem-peak-mb", "4000"], &child("a"));
    let q = h.queue_until("a to wait for memory", |q| {
        entry(q, "a").and_then(|e| e["reason"].as_str()).is_some_and(|r| r.starts_with("memory: 1808 MB free beside the floor, needs 4000"))
    });
    assert_eq!(q["free"], 8, "{q}");
    assert!(h.read("a.env").is_none(), "not started");
    std::fs::write(h.path("memory"), "unknown").expect("memory");
    assert_eq!(h.env_of("a").get("WAAAGH_BUILD_CORES").map(String::as_str), Some("2"), "on CPU alone");
    assert!(h.queue()["mem_available_mb"].is_null());
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
    std::fs::write(h.path("memory"), "20000").expect("memory");
    h.queue_until("the daemon to read 20000 MB", |q| q["mem_available_mb"] == 20000);
    let b = h.run("b", &["--tool", "generic", "--mem-peak-mb", "4000"], &child("b"));
    h.env_of("b");
    h.stop("b");
    assert_eq!(exit_code(b), Some(0));
}

/// waaagh#885: what the client prints when it starts to wait, and when its wait ends, names who holds
/// the memory, though the daemon was idle, reading no process table, until the request.
#[test]
fn a_build_held_for_memory_is_told_which_processes_hold_it() {
    let h = Host::new("build-mem-who");
    let a = h.run("a", &["--tool", "generic"], "true");
    assert_eq!(exit_code(a), Some(0), "granted, so the daemon has measured outside load");
    std::fs::write(h.path("memory"), "10000").expect("memory");
    h.queue_until("an idle tick to read 10000 MB", |q| q["mem_available_mb"] == 10000 && entries(q).is_empty());
    let b = h.run("b", &["--tool", "generic", "--mem-peak-mb", "4000", "--wait", "1s"], "true");
    assert_eq!(exit_code(b), Some(75));
    let said = h.read("b.log").expect("b's log");
    for start in ["waaagh build: waiting as", "waaagh build: not granted within"] {
        let line = said.lines().find(|l| l.starts_with(start)).unwrap_or_else(|| panic!("no {start}: {said}"));
        let (_, holders) = line.split_once("needs 4000; most held by ").unwrap_or_else(|| panic!("no one named: {said}"));
        let first =
            holders.split_once(" MB)").and_then(|(f, _)| f.rsplit_once(" (pid ")).and_then(|(name, n)| Some((name, n.split_once(", ")?)));
        let (name, (pid, mb)) = first.unwrap_or_else(|| panic!("not `program (pid N, N MB)`: {holders}"));
        assert!(!name.is_empty() && pid.parse::<u32>().is_ok() && mb.parse::<u64>().is_ok_and(|n| n > 0), "{holders}");
    }
}

/// waaagh#871: a run recorded with far more memory than the host has keeps its key waiting. `history`
/// prints 4,700 runs (it was one line over the protocol's limit), and `forget` starts the waiting build
/// without a restart, leaving every other line of the file as it was.
#[test]
fn a_wrong_memory_record_is_forgotten_and_the_waiting_build_starts() {
    use std::os::unix::fs::PermissionsExt;
    let mut h = Host::new("build-forget");
    std::fs::write(h.path("memory"), "30000").expect("memory");
    let once = |h: &Host| h.run("a", &["--tool", "generic"], &child("a"));
    let a = once(&h);
    h.env_of("a");
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
    let file = h.path("build-daemon/history.jsonl");
    let line = wait("the run's record", || std::fs::read_to_string(&file).ok().filter(|t| t.ends_with('\n')));
    h.stop_daemon();
    let mut wrong: Value = serde_json::from_str(&line).expect("a record");
    wrong["peak_rss_mb"] = 90_000.into();
    let mut other = wrong.clone();
    let mut kept = String::from("a line of a newer daemon\n");
    for i in 0..4_700 {
        other["key"]["argv"] = serde_json::json!(["make", format!("{}-{}", "target".repeat(20), i % 780)]);
        kept.push_str(&format!("{other}\n"));
    }
    std::fs::write(&file, format!("{kept}{wrong}\n")).expect("history");
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).expect("mode");
    for f in ["a.env", "a.stop"] {
        std::fs::remove_file(h.path(f)).expect("the first run's file");
    }
    h.start_daemon();

    let a = once(&h);
    let q = h.queue_until("a to wait for memory", |q| {
        entry(q, "a").and_then(|e| e["reason"].as_str()).is_some_and(|r| r.contains("as its earlier runs did"))
    });
    let reason = entry(&q, "a").and_then(|e| e["reason"].as_str()).expect("a reason").to_owned();
    let out = h.build(&["history", "--json"]);
    let all: Value = serde_json::from_slice(&out.stdout).expect("history json");
    assert_eq!(all["entries"].as_array().map(Vec::len), Some(781), "{}", String::from_utf8_lossy(&out.stderr));
    let key = all["entries"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|e| e["key"].as_str())
        .find(|k| k.contains("[sh -c #"))
        .expect("a's key");
    assert!(reason.contains(&format!("`waaagh build history forget '{}'`", key.trim())), "{reason}");

    assert_eq!(h.build(&["history", "forget", key.trim(), "--over-mb", "90000"]).status.code(), Some(2), "none is over it");
    assert!(h.read("a.env").is_none(), "still waiting");
    let out = h.build(&["history", "forget", key.trim()]);
    assert_eq!(String::from_utf8_lossy(&out.stdout), "forgot 1 runs\n");
    h.env_of("a");
    assert_eq!(std::fs::read_to_string(&file).expect("history"), kept);
    assert_eq!(std::fs::metadata(&file).expect("history").permissions().mode() & 0o777, 0o600);
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
}

/// waaagh#871: a build's leftovers keep their memory once its grant has ended, so the log names them.
#[test]
fn a_build_that_leaves_processes_behind_is_logged() {
    let h = Host::new("build-left");
    let a = h.run("a", &["--tool", "generic"], "echo $$ > a.pid; sleep 60 & exit 0");
    assert_eq!(exit_code(a), Some(0));
    let events = wait("the event", || h.read("build-daemon/events.jsonl").filter(|t| t.contains("left_running")));
    let pgid = h.read("a.pid").expect("a's pid");
    assert!(events.contains(&format!("\"group\":{}", pgid.trim())), "{events}");
    kill_group(pgid.trim().parse().expect("a pid"));
    assert!(entries(&h.queue()).is_empty(), "its grant is free all the same");
}

/// macOS gives no one but root the memory of a root program, `top` (setuid root) here: a build that runs one
/// for longer than a sample says so and leaves its peak as a lower bound, which a daemon started anew
/// reserves, and one that doesn't is learned whole.
#[cfg(target_os = "macos")]
#[test]
fn a_build_whose_memory_cannot_all_be_read_says_so_and_is_learned_as_a_lower_bound() {
    let mut h = Host::new("build-unread");
    let script = format!("top -l 0 -s 1 > top.out & t=$!; {}; kill $t; wait $t; exit 0", child("a"));
    let a = h.run("a", &["--tool", "generic"], &script);
    let event = |name: &str, lane: &str| {
        let all = h.read("build-daemon/events.jsonl").unwrap_or_default();
        all.lines().filter_map(|l| serde_json::from_str::<Value>(l).ok()).find(|e| e["event"] == name && e["lane"] == lane)
    };
    let said = wait("the daemon to name top", || event("unread", "a"));
    assert_eq!(said["program"], "top");
    h.stop("a");
    assert_eq!(exit_code(a), Some(0));
    assert_eq!(wait("a's end", || event("ended", "a"))["unread"], "top");

    let b = h.run("b", &["--tool", "generic"], &child("b"));
    h.env_of("b");
    // One that ends before a sample has no peak at all.
    wait("a sample of b", || entry(&h.queue(), "b").filter(|e| e["used"].as_f64() > Some(0.0)).map(|_| ()));
    h.stop("b");
    assert_eq!(exit_code(b), Some(0));
    assert_eq!(wait("b's end", || event("ended", "b")).get("unread"), None);
    let text = wait("both records", || h.read("build-daemon/history.jsonl").filter(|t| t.matches('\n').count() == 2));
    let runs: Vec<Value> = text.lines().map(|l| serde_json::from_str(l).expect("a record")).collect();
    let peaks: Vec<_> = runs.iter().map(|r| (r["lane"].as_str(), r["peak_at_least_mb"].is_u64(), r["peak_rss_mb"].is_u64())).collect();
    assert_eq!(peaks, [(Some("a"), true, false), (Some("b"), false, true)], "{text}");
    let known: Value = serde_json::from_slice(&h.build(&["history", "--json"]).stdout).expect("history json");
    let of = |r: &Value| (r["runs"].as_u64(), r["peak_at_least_mb"].is_u64());
    let mut all: Vec<_> = entries(&known).iter().map(of).collect();
    all.sort_unstable();
    assert_eq!(all, [(Some(0), true), (Some(1), false)], "{known}");
    let said = String::from_utf8(h.build(&["history"]).stdout).expect("utf-8");
    assert_eq!(said.matches(" MB where not all could be read").count(), 1, "{said}");

    // As if more had been read: that much is reserved for the command's next run.
    h.stop_daemon();
    let mut least = runs[0].clone();
    least["peak_at_least_mb"] = 90_000.into();
    std::fs::write(h.path("build-daemon/history.jsonl"), format!("{least}\n")).expect("history");
    std::fs::write(h.path("memory"), "30000").expect("memory");
    h.start_daemon();
    let a = h.run("a", &["--tool", "generic"], &script);
    h.queue_until("a to wait for memory", |q| {
        let reason = entry(q, "a").and_then(|e| e["reason"].as_str());
        reason.is_some_and(|r| r.contains("needs 108000 as its earlier runs did"))
    });
    a.kill().expect("stop the waiting run");
}

/// waaagh#853: when the host's busy cores can't be read, the daemon still reads memory. The busy
/// file is taken away (no sample) and the memory file changed: `queue` reports the new reading.
#[test]
fn memory_is_read_when_the_busy_sample_fails() {
    let h = Host::new("build-mem-nobusy");
    std::fs::write(h.path("memory"), "10000").expect("memory");
    h.queue_until("the daemon to read 10000 MB", |q| q["mem_available_mb"] == 10000);
    std::fs::remove_file(h.path("busy")).expect("busy file");
    std::fs::write(h.path("memory"), "20000").expect("memory");
    h.queue_until("the daemon to read 20000 MB without a busy sample", |q| q["mem_available_mb"] == 20000);
}

/// A daemon started with `--lifeline-stdin` exits when its stdin closes, as when the test that
/// holds the other end is killed and runs no `Drop`.
#[test]
fn a_daemon_on_a_lifeline_exits_when_its_stdin_closes() {
    let mut h = Host::new("build-life");
    let (mut child, _dog, lifeline) = h.daemon.take().expect("a daemon");
    drop(lifeline);
    let status = wait("the daemon to exit", || child.child().try_wait().expect("try_wait"));
    assert!(status.success(), "{status:?}");
    assert!(h.try_queue().is_none(), "nothing answers on its socket");
}

#[test]
fn a_second_daemon_on_the_same_state_dir_exits_0_and_leaves_the_first_serving() {
    let h = Host::new("build-one");
    let out = waaagh().args(["build", "--state-dir"]).arg(h.dir.path()).args(["serve", "--cores", "2"]).output().expect("serve");
    assert_eq!(out.status.code(), Some(0));
    assert_eq!(h.queue()["budget"], 8, "the first daemon still answers");
}

/// The FIFO read-only and write-only, as a build opens it; macOS counts bytes only on the first.
fn open_fifo(p: &Path) -> (std::fs::File, std::fs::File) {
    use rustix::fs::{Mode, OFlags};
    let open = |f| std::fs::File::from(rustix::fs::open(p, f | OFlags::NONBLOCK | OFlags::CLOEXEC, Mode::empty()).expect("open fifo"));
    let r = open(OFlags::RDONLY);
    (r, open(OFlags::WRONLY))
}

fn fifo_bytes(p: &Path) -> u64 {
    rustix::io::ioctl_fionread(open_fifo(p).0).expect("FIONREAD")
}

/// A launchd agent with a throwaway label in this user's GUI domain, from a plist in the test's
/// scratch directory: booted out and its plist deleted however the test ends.
#[cfg(target_os = "macos")]
struct Agent {
    target: String,
    plist: PathBuf,
}

#[cfg(target_os = "macos")]
impl Drop for Agent {
    fn drop(&mut self) {
        let _ = Command::new("/bin/launchctl").args(["bootout", &self.target]).output();
        let _ = std::fs::remove_file(&self.plist);
    }
}

/// `path` as XML text.
#[cfg(target_os = "macos")]
fn xml(path: &Path) -> String {
    path.display().to_string().replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

/// The pid launchd started for `label`, if it runs.
#[cfg(target_os = "macos")]
fn launchd_pid(label: &str) -> Option<u32> {
    let out = Command::new("/bin/launchctl").args(["list", label]).output().ok()?;
    let text = String::from_utf8_lossy(&out.stdout).into_owned();
    text.lines().find_map(|l| l.trim().strip_prefix("\"PID\" = ")?.trim_end_matches(';').parse().ok())
}

/// Socket activation (section 1): the first connection to the agent's socket starts the daemon,
/// which takes launchd's listening socket instead of binding its own and leaves it in place when
/// it stops, so the next connection starts a daemon again.
#[cfg(target_os = "macos")]
#[test]
#[ignore = "loads a throwaway launchd agent: WAAAGH_LIVE_LAUNCHD=1 and --run-ignored"]
fn a_launchd_agent_starts_the_daemon_on_its_first_connection() {
    use std::os::unix::fs::DirBuilderExt as _;
    assert!(
        std::env::var_os("WAAAGH_LIVE_LAUNCHD").is_some_and(|v| v == "1"),
        "set WAAAGH_LIVE_LAUNCHD=1 to load a throwaway launchd agent"
    );
    let dir = Scratch::short("build-ld");
    std::fs::write(dir.join("busy"), "0").expect("busy file");
    std::fs::write(dir.join("disk"), DISK).expect("disk file");
    std::fs::write(dir.join("memory"), "unknown").expect("memory file");
    let state = dir.join("build-daemon");
    std::fs::DirBuilder::new().mode(0o700).create(&state).expect("the daemon's directory");
    let sock = state.join("sock");
    let uid = rustix::process::getuid().as_raw();
    let label = format!("com.github.tinkworks.waaagh.test.{}", std::process::id());
    let args: Vec<String> = [
        BIN.display().to_string(),
        "build".into(),
        "--state-dir".into(),
        dir.path().display().to_string(),
        "serve".into(),
        "--cores".into(),
        "8".into(),
        "--busy-from".into(),
        dir.join("busy").display().to_string(),
        "--disk-from".into(),
        dir.join("disk").display().to_string(),
        "--memory-from".into(),
        dir.join("memory").display().to_string(),
        "--tick-ms".into(),
        "50".into(),
        "--window-ms".into(),
        "200".into(),
    ]
    .into_iter()
    .map(|a| format!("<string>{}</string>", xml(Path::new(&a))))
    .collect();
    let plist = dir.join("agent.plist");
    std::fs::write(
        &plist,
        format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>{label}</string>
  <key>ProgramArguments</key><array>{args}</array>
  <key>Sockets</key>
  <dict><key>Listeners</key><dict><key>SockPathName</key><string>{sock}</string><key>SockPathMode</key><integer>384</integer></dict></dict>
  <key>StandardErrorPath</key><string>{err}</string>
  <key>ThrottleInterval</key><integer>1</integer>
</dict>
</plist>
"#,
            args = args.join(""),
            sock = xml(&sock),
            err = xml(&dir.join("daemon.log")),
        ),
    )
    .expect("plist");
    let agent = Agent { target: format!("gui/{uid}/{label}"), plist: plist.clone() };
    let out = Command::new("/bin/launchctl").arg("bootstrap").arg(format!("gui/{uid}")).arg(&plist).output().expect("launchctl");
    assert!(out.status.success(), "launchctl bootstrap: {}", String::from_utf8_lossy(&out.stderr));
    assert!(launchd_pid(&label).is_none(), "nothing runs before the first connection");
    let build = |args: &[&str]| waaagh().args(["build", "--state-dir"]).arg(dir.path()).args(args).output().expect("waaagh build");
    for round in ["first", "second"] {
        let q = wait(&format!("the {round} daemon to answer queue"), || {
            let out = build(&["queue", "--json"]);
            out.status.success().then(|| serde_json::from_slice::<Value>(&out.stdout).expect("queue json"))
        });
        assert_eq!(q["budget"], 8, "{q}");
        let pid = wait("launchd to name the daemon's pid", || launchd_pid(&label));
        let _dog = Watchdog::on(pid);
        assert_eq!(build(&["shutdown"]).status.code(), Some(0));
        let gone = || {
            i32::try_from(pid).ok().and_then(rustix::process::Pid::from_raw).is_none_or(|p| rustix::process::test_kill_process(p).is_err())
        };
        wait("the daemon to exit", || gone().then_some(()));
        assert!(sock.exists(), "launchd's socket stays when the {round} daemon stops");
    }
    let log = std::fs::read_to_string(dir.join("daemon.log")).unwrap_or_default();
    assert_eq!(log.matches("launchd=true").count(), 2, "{log}");
    drop(agent);
}

/// A scratch `LaunchAgents` directory and a launchctl stub that logs its calls and keeps one job's
/// loaded state in a file: `print` succeeds while it is loaded.
struct StubLaunchd {
    dir: Scratch,
}

impl StubLaunchd {
    fn new(tag: &str) -> StubLaunchd {
        StubLaunchd::with_bootstrap(tag, "")
    }

    /// The stub, its `bootstrap` running `before` first.
    fn with_bootstrap(tag: &str, before: &str) -> StubLaunchd {
        use std::os::unix::fs::PermissionsExt as _;
        let dir = Scratch::short(tag);
        let stub = dir.join("launchctl");
        let (log, loaded) = (dir.join("launchctl.log"), dir.join("loaded"));
        std::fs::write(
            &stub,
            format!(
                "#!/bin/sh\necho \"$*\" >> '{log}'\ncase \"$1\" in\n  print) [ -e '{loaded}' ] ;;\n  bootstrap) {before} : > '{loaded}' ;;\n  bootout) rm -f '{loaded}' ;;\nesac\n",
                log = log.display(),
                loaded = loaded.display(),
            ),
        )
        .expect("stub");
        std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).expect("chmod");
        StubLaunchd { dir }
    }

    fn agents(&self) -> PathBuf {
        self.dir.join("LaunchAgents")
    }

    fn plist(&self) -> PathBuf {
        self.agents().join("io.github.tinkworks.waaagh.build.plist")
    }

    fn calls(&self) -> String {
        std::fs::read_to_string(self.dir.join("launchctl.log")).unwrap_or_default()
    }

    /// `waaagh build --state-dir <scratch> ARGS` with the stub and the scratch `LaunchAgents`.
    fn build(&self, flag: bool, args: &[&str]) -> Output {
        self.command(flag, &self.dir.join("state"), args).output().expect("waaagh build")
    }

    fn command(&self, flag: bool, state: &Path, args: &[&str]) -> Command {
        let mut c = waaagh();
        c.env("WAAAGH_LAUNCH_AGENTS_DIR", self.agents()).env("WAAAGH_LAUNCHCTL", self.dir.join("launchctl"));
        if flag {
            c.env("ORCHESTRATE_BUILD_DAEMON", "1");
        }
        c.args(["build", "--state-dir"]).arg(state).args(args).current_dir(self.dir.path());
        c
    }
}

const RUN_TRUE: &[&str] = &["run", "--lane", "x", "--wait", "5s", "--tool", "generic", "--", "true"];

/// Without `ORCHESTRATE_BUILD_DAEMON=1` the wrapper finds no daemon, exits 69 and installs nothing.
#[test]
fn with_the_flag_off_the_wrapper_installs_no_agent() {
    let l = StubLaunchd::new("agent-off");
    let out = l.build(false, RUN_TRUE);
    assert_eq!(out.status.code(), Some(69), "{}", String::from_utf8_lossy(&out.stderr));
    assert!(!l.agents().exists(), "no LaunchAgents written");
    assert_eq!(l.calls(), "", "launchctl not run");
}

/// With the flag on, the first `run` that finds no daemon installs the agent: its plist names this
/// binary, the state directory, launchd's socket and the logs, and launchctl loads it.
#[cfg(target_os = "macos")]
#[test]
fn with_the_flag_on_the_wrapper_installs_the_agent_on_first_use() {
    let l = StubLaunchd::new("agent-on");
    let out = l.build(true, RUN_TRUE);
    let err = String::from_utf8_lossy(&out.stderr);
    // The stub starts no daemon: the second connect fails too, and the scripts fall back.
    assert_eq!(out.status.code(), Some(69), "{err}");
    assert!(err.contains("installed"), "{err}");
    let plist = std::fs::read_to_string(l.plist()).expect("the plist");
    let state = l.dir.join("state");
    for want in [BIN.display().to_string(), state.display().to_string(), state.join("build-daemon/sock").display().to_string()] {
        assert!(plist.contains(&format!("<string>{want}</string>")), "{want} in {plist}");
    }
    assert!(plist.contains("<key>Listeners</key>") && !plist.contains("KeepAlive"), "{plist}");
    let uid = rustix::process::getuid().as_raw();
    assert_eq!(l.calls(), format!("print gui/{uid}/io.github.tinkworks.waaagh.build\nbootstrap gui/{uid} {}\n", l.plist().display()));
    let again = l.build(true, RUN_TRUE);
    assert_eq!(again.status.code(), Some(69));
    assert_eq!(std::fs::read_to_string(l.plist()).expect("the plist"), plist, "the same plist is left as it is");
}

/// Not macOS: no launchd, so the flag installs nothing.
#[cfg(not(target_os = "macos"))]
#[test]
fn off_macos_the_flag_installs_no_agent() {
    let l = StubLaunchd::new("agent-linux");
    assert_eq!(l.build(true, RUN_TRUE).status.code(), Some(69));
    assert!(!l.agents().exists());
    assert_eq!(l.calls(), "");
}

/// `waaagh build uninstall` with no agent says so and exits 0; with one it boots it out and deletes
/// its plist.
#[test]
fn uninstall_removes_the_agent_and_without_one_says_so() {
    let l = StubLaunchd::new("agent-rm");
    let none = l.build(false, &["uninstall"]);
    assert_eq!(none.status.code(), Some(0), "{}", String::from_utf8_lossy(&none.stderr));
    assert!(String::from_utf8_lossy(&none.stdout).contains("nothing to remove"));
    assert!(!l.calls().contains("bootout"));
    std::fs::create_dir_all(l.agents()).expect("LaunchAgents");
    std::fs::write(l.plist(), "<plist><dict><key>Label</key><string>io.github.tinkworks.waaagh.build</string></dict></plist>")
        .expect("plist");
    std::fs::write(l.dir.join("loaded"), "").expect("loaded");
    let out = l.build(false, &["uninstall"]);
    assert_eq!(out.status.code(), Some(0), "{}", String::from_utf8_lossy(&out.stderr));
    assert!(String::from_utf8_lossy(&out.stdout).contains("removed"));
    let uid = rustix::process::getuid().as_raw();
    assert!(l.calls().contains(&format!("bootout gui/{uid}/io.github.tinkworks.waaagh.build")), "{}", l.calls());
    assert!(!l.plist().exists());
}

/// waaagh#832: two `run`s on first use. The second waits for the first's lock, finds the agent the
/// first just loaded and leaves it loaded: one `bootstrap`, no `bootout`. The stub's `bootstrap`
/// takes a second, so the second `run`'s connect fails while the first is loading the agent.
#[cfg(target_os = "macos")]
#[test]
fn two_runs_on_first_use_load_the_agent_once() {
    let l = StubLaunchd::with_bootstrap("agent-two", "sleep 1;");
    let state = l.dir.join("state");
    let spawn = || l.command(true, &state, RUN_TRUE).stdout(Stdio::null()).stderr(Stdio::piped()).spawn().expect("run");
    let (a, b) = (spawn(), spawn());
    for c in [a, b] {
        let out = c.wait_with_output().expect("wait");
        let err = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(69), "{err}");
        assert!(!err.contains("could not install"), "{err}");
    }
    let calls = l.calls();
    assert_eq!(calls.matches("bootstrap").count(), 1, "{calls}");
    assert!(!calls.contains("bootout"), "the fresh agent is not booted out: {calls}");
    assert!(l.dir.join("loaded").exists(), "one agent loaded");
}

/// waaagh#832: `WAAAGH_LAUNCHD_LABEL` takes only a throwaway test label. `../escaped` and another
/// app's label are refused before any file or launchctl call, and a plist at the agent's path with
/// another `Label` is neither replaced nor deleted.
#[test]
fn a_label_override_that_is_not_a_test_label_touches_nothing() {
    let l = StubLaunchd::new("agent-lbl");
    for label in ["../escaped", "com.example.other"] {
        for (flag, args) in [(true, RUN_TRUE), (false, &["uninstall"][..])] {
            let out = l.command(flag, &l.dir.join("state"), args).env("WAAAGH_LAUNCHD_LABEL", label).output().expect("waaagh build");
            let err = String::from_utf8_lossy(&out.stderr);
            if cfg!(target_os = "macos") || !flag {
                assert!(err.contains("not a test label"), "{label} {args:?}: {err}");
            }
            assert_ne!(out.status.code(), Some(0), "{label} {args:?}");
        }
    }
    assert!(!l.dir.join("escaped.plist").exists() && !l.agents().exists(), "nothing written");
    assert_eq!(l.calls(), "", "launchctl not run");
    std::fs::create_dir_all(l.agents()).expect("LaunchAgents");
    let theirs = "<plist><dict><key>Label</key><string>com.example.other</string></dict></plist>";
    std::fs::write(l.plist(), theirs).expect("plist");
    std::fs::write(l.dir.join("loaded"), "").expect("loaded");
    let rm = l.build(false, &["uninstall"]);
    assert_eq!(rm.status.code(), Some(1), "{}", String::from_utf8_lossy(&rm.stderr));
    if cfg!(target_os = "macos") {
        let run = l.build(true, RUN_TRUE);
        assert_eq!(run.status.code(), Some(69));
        assert!(String::from_utf8_lossy(&run.stderr).contains("com.example.other"), "{}", String::from_utf8_lossy(&run.stderr));
    }
    assert_eq!(std::fs::read_to_string(l.plist()).expect("plist"), theirs, "left alone");
    assert!(!l.calls().contains("boot"), "{}", l.calls());
}

/// waaagh#832: a state directory whose socket path is over `sun_path`'s 104 bytes installs no
/// agent, which could never bind its socket; `run` falls back (69) and says why once, not every run.
#[cfg(target_os = "macos")]
#[test]
fn a_socket_path_too_long_for_launchd_installs_nothing_and_says_so_once() {
    let l = StubLaunchd::new("agent-long");
    let state = l.dir.join("s".repeat(110));
    let first = l.command(true, &state, RUN_TRUE).output().expect("run");
    let err = String::from_utf8_lossy(&first.stderr);
    assert_eq!(first.status.code(), Some(69), "{err}");
    assert!(err.contains("no launchd agent") && err.contains("Said once"), "{err}");
    let second = l.command(true, &state, RUN_TRUE).output().expect("run");
    let err = String::from_utf8_lossy(&second.stderr);
    assert_eq!(second.status.code(), Some(69), "{err}");
    assert!(!err.contains("no launchd agent"), "said once: {err}");
    assert!(!l.agents().exists(), "no plist");
    assert_eq!(l.calls(), "", "launchctl not run");
}

/// A listener on `<dir>/build-daemon/sock` that holds no lock, as launchd's for its agent: with
/// `hello`, each connection's first line is answered with a daemon's `hello` and the rest go
/// unanswered, as a stuck daemon's; without, nothing is ever answered. Its thread ends with the test.
fn foreign_listener(dir: &Path, hello: bool) -> PathBuf {
    use std::io::{BufRead as _, Write as _};
    use std::os::unix::fs::DirBuilderExt as _;
    let state = dir.join("build-daemon");
    std::fs::DirBuilder::new().mode(0o700).create(&state).expect("the daemon's directory");
    let sock = state.join("sock");
    let listener = std::os::unix::net::UnixListener::bind(&sock).expect("bind");
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for stream in listener.incoming().flatten() {
            let mut line = String::new();
            let mut r = std::io::BufReader::new(stream.try_clone().expect("clone"));
            if hello && r.read_line(&mut line).is_ok_and(|n| n > 0) {
                let msg = waaagh_builds::protocol::encode(&waaagh_builds::protocol::ServerMsg::Hello { boot: "f00d".into() });
                let _ = (&stream).write_all(&msg);
            }
            held.push((stream, r));
        }
    });
    sock
}

/// waaagh#830 and #832: `serve` while something else listens on the socket without the lock
/// (launchd, for its agent) leaves that socket alone and says whose it is. It exits 0 when a daemon
/// answers `hello` there, and 69 when none does.
#[test]
fn serve_leaves_a_socket_another_listener_owns() {
    for (hello, code, said) in [(false, 69, "no daemon answered"), (true, 0, "its daemon answered, boot f00d")] {
        let dir = Scratch::short("build-owned");
        let sock = foreign_listener(dir.path(), hello);
        let out = waaagh().args(["build", "--state-dir"]).arg(dir.path()).args(["serve", "--cores", "2"]).output().expect("serve");
        let err = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(code), "hello {hello}: {err}");
        assert!(err.contains("launchd's") && err.contains("not starting another") && err.contains(said), "{err}");
        assert!(std::os::unix::net::UnixStream::connect(&sock).is_ok(), "the socket is still the listener's");
    }
}

/// waaagh#830: `queue --json` (and every one-shot operation) gives up when the daemon answers
/// `hello` but not the operation: 69, so host-load.sh falls back without its own timer.
#[test]
fn queue_gives_up_on_a_daemon_that_answers_hello_and_nothing_else() {
    let dir = Scratch::short("build-mute");
    foreign_listener(dir.path(), true);
    let out = waaagh().args(["build", "--state-dir"]).arg(dir.path()).args(["queue", "--json"]).output().expect("queue");
    let err = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(69), "{err}");
    assert!(err.contains("no answer from the daemon within 2s"), "{err}");
    assert!(out.stdout.is_empty(), "no JSON: {}", String::from_utf8_lossy(&out.stdout));
}

/// The trial by hand: `ORCHESTRATE_BUILD_DAEMON=1` with `ORCHESTRATE_BUILD_AGENT=0` uses a `serve`
/// started by hand and never installs the agent. With no daemon `run` falls back (69); with one it
/// runs in its grant. Neither runs launchctl or writes the agents directory, and stopping the
/// daemon removes its socket.
#[test]
fn with_the_agent_off_run_uses_a_hand_started_daemon_and_never_runs_launchctl() {
    let l = StubLaunchd::new("agent-hand");
    let mut h = Host::new("build-hand");
    let run = |state: &Path| l.command(true, state, RUN_TRUE).env("ORCHESTRATE_BUILD_AGENT", "0").output().expect("run");
    let none = run(&l.dir.join("state"));
    assert_eq!(none.status.code(), Some(69), "no daemon: {}", String::from_utf8_lossy(&none.stderr));
    let served = run(h.dir.path());
    assert_eq!(served.status.code(), Some(0), "the hand-started daemon: {}", String::from_utf8_lossy(&served.stderr));
    assert_eq!(l.calls(), "", "launchctl not run");
    assert!(!l.agents().exists(), "no LaunchAgents written");
    let sock = h.dir.join("build-daemon/sock");
    assert!(sock.exists());
    assert_eq!(h.build(&["shutdown"]).status.code(), Some(0));
    let (child, _dog, _lifeline) = h.daemon.take().expect("the daemon");
    assert!(child.wait_with_output().expect("the daemon exits").status.success());
    assert!(!sock.exists(), "a hand-started daemon removes its socket when it stops");
}

/// waaagh#832: a launchctl that hangs under the agent's lock is stopped after 5 s (its process
/// group, the stub's `sleep` included), and `run` falls back to the slots instead of waiting.
#[cfg(target_os = "macos")]
#[test]
fn a_hung_launchctl_is_stopped_and_run_falls_back() {
    let l = StubLaunchd::with_bootstrap("agent-hang", "echo $$ > hung.pid; exec sleep 60;");
    let out = l.build(true, RUN_TRUE);
    let err = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(69), "{err}");
    assert!(err.contains("did not exit within 5s"), "{err}");
    let pid: u32 = std::fs::read_to_string(l.dir.join("hung.pid")).expect("the stub's pid").trim().parse().expect("pid");
    let gone =
        || i32::try_from(pid).ok().and_then(rustix::process::Pid::from_raw).is_none_or(|p| rustix::process::test_kill_process(p).is_err());
    wait("the hung launchctl to be gone", || gone().then_some(()));
}

/// waaagh#832: an agent serving another state directory is left alone, and `run` says so once,
/// naming `waaagh build uninstall`; the next `run` says nothing.
#[cfg(target_os = "macos")]
#[test]
fn another_state_directory_agent_is_named_once_with_uninstall() {
    let l = StubLaunchd::new("agent-other");
    std::fs::create_dir_all(l.agents()).expect("LaunchAgents");
    let theirs = "<plist><dict><key>Label</key><string>io.github.tinkworks.waaagh.build</string>\n<key>SockPathName</key><string>/elsewhere/build-daemon/sock</string></dict></plist>\n";
    std::fs::write(l.plist(), theirs).expect("plist");
    let first = l.build(true, RUN_TRUE);
    let err = String::from_utf8_lossy(&first.stderr);
    assert_eq!(first.status.code(), Some(69), "{err}");
    assert!(err.contains("another state directory") && err.contains("`waaagh build uninstall`"), "{err}");
    let second = l.build(true, RUN_TRUE);
    let err = String::from_utf8_lossy(&second.stderr);
    assert!(!err.contains("another state directory"), "said once: {err}");
    assert_eq!(std::fs::read_to_string(l.plist()).expect("plist"), theirs, "left alone");
    assert!(!l.calls().contains("boot"), "{}", l.calls());
}

/// The live install (docs/build-scheduler.md, section 1): a throwaway agent with a binary that is
/// gone, as after a plugin update, is found when its socket starts nothing, replaced by this
/// binary's and reloaded; the daemon then answers through launchd, and `uninstall` removes it all.
/// Label `com.github.tinkworks.waaagh.test.install.<pid>`, plist in the scratch directory, booted
/// out and deleted however the test ends.
#[cfg(target_os = "macos")]
#[test]
#[ignore = "loads a throwaway launchd agent: WAAAGH_LIVE_LAUNCHD=1 and --run-ignored"]
fn the_wrapper_replaces_a_stale_launchd_agent_and_uninstall_removes_it() {
    use std::os::unix::fs::DirBuilderExt as _;
    assert!(
        std::env::var_os("WAAAGH_LIVE_LAUNCHD").is_some_and(|v| v == "1"),
        "set WAAAGH_LIVE_LAUNCHD=1 to load a throwaway launchd agent"
    );
    let dir = Scratch::short("build-li");
    let agents = dir.join("la");
    std::fs::create_dir(&agents).expect("LaunchAgents");
    let label = format!("com.github.tinkworks.waaagh.test.install.{}", std::process::id());
    let plist = agents.join(format!("{label}.plist"));
    let state = dir.join("build-daemon");
    std::fs::DirBuilder::new().mode(0o700).create(&state).expect("the daemon's directory");
    let sock = state.join("sock");
    let uid = rustix::process::getuid().as_raw();
    std::fs::write(
        &plist,
        format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>{label}</string>
  <key>ProgramArguments</key><array><string>/nonexistent/old-plugin/waaagh</string><string>build</string><string>serve</string></array>
  <key>Sockets</key>
  <dict><key>Listeners</key><dict><key>SockPathName</key><string>{sock}</string><key>SockPathMode</key><integer>384</integer></dict></dict>
  <key>ThrottleInterval</key><integer>1</integer>
</dict>
</plist>
"#,
            sock = xml(&sock),
        ),
    )
    .expect("stale plist");
    let guard = Agent { target: format!("gui/{uid}/{label}"), plist: plist.clone() };
    let out = Command::new("/bin/launchctl").arg("bootstrap").arg(format!("gui/{uid}")).arg(&plist).output().expect("launchctl");
    assert!(out.status.success(), "launchctl bootstrap: {}", String::from_utf8_lossy(&out.stderr));
    let build = |flag: bool, args: &[&str]| {
        let mut c = Command::new(&*BIN);
        c.env("WAAAGH_LAUNCH_AGENTS_DIR", &agents).env("WAAAGH_LAUNCHD_LABEL", &label).env_remove("WAAAGH_LAUNCHCTL");
        if flag {
            c.env("ORCHESTRATE_BUILD_DAEMON", "1");
        } else {
            c.env_remove("ORCHESTRATE_BUILD_DAEMON");
        }
        c.args(["build", "--state-dir"]).arg(dir.path()).args(args).current_dir(dir.path()).output().expect("waaagh build")
    };
    let out = build(true, &["run", "--lane", "live", "--wait", "5s", "--tool", "generic", "--cores-max", "1", "--", "true"]);
    let err = String::from_utf8_lossy(&out.stderr);
    assert_ne!(out.status.code(), Some(69), "the daemon answered after the replace: {err}");
    assert!(err.contains("replaced"), "{err}");
    let now = std::fs::read_to_string(&plist).expect("the plist");
    assert!(now.contains(&format!("<string>{}</string>", xml(&BIN))), "{now}");
    let pid = wait("launchd to name the daemon's pid", || launchd_pid(&label));
    let _dog = Watchdog::on(pid);
    let q = build(false, &["queue", "--json"]);
    assert!(q.status.success(), "{}", String::from_utf8_lossy(&q.stderr));
    let log = std::fs::read_to_string(state.join("daemon.err.log")).unwrap_or_default();
    assert!(log.contains("launchd=true"), "{log}");
    let rm = build(false, &["uninstall"]);
    assert_eq!(rm.status.code(), Some(0), "{}", String::from_utf8_lossy(&rm.stderr));
    assert!(!plist.exists());
    // bootout returns before launchd has dropped the job: wait for `print` to stop finding it.
    wait("launchd to drop the agent", || {
        let print = Command::new("/bin/launchctl").args(["print", &guard.target]).output().expect("launchctl print");
        (!print.status.success()).then_some(())
    });
    drop(guard);
}
