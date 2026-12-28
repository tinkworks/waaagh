//! `waaagh build serve`: the daemon (docs/build-scheduler.md, sections 1, 2, 4 and 5).
//!
//! One instance per state directory: it holds `flock(LOCK_EX|LOCK_NB)` on `build-daemon/lock` for its whole
//! life, and only the holder removes a stale socket and binds. Started by launchd (macOS, socket
//! activation), it takes launchd's listening socket instead and leaves that socket in place. Its state is in memory; only history
//! and events are written (`build-daemon/history.jsonl`, `events.jsonl`). Once a tick (1 s), idle or not, it samples the process table
//! and the host's busy cores, frees what ended, moves idle jobserver tokens and admits waiters.
//! Connections are read by their own tasks; every decision is made on this task, one event at a time.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::OpenOptions;
use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::json;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::mpsc;
use waaagh_builds::adapter::{self, Context};
use waaagh_builds::history::{self, History, Key, Peak, Run};
use waaagh_builds::protocol::{self, Adopt, ClientMsg, GrantId, Kind, LineBuf, Request, ServerMsg, Target, Tool};
use waaagh_builds::sample::{self, GroupSampler};
use waaagh_builds::sched::{self, Cancelled, Cause, Config, GrantObservation, Holder, Observation, Reason, Spec, State, TokenMove, Why};
use waaagh_builds::waits::Waits;
use waaagh_core::clock::{Clock, SharedClock};

use super::Paths;
use super::fifo::Fifo;
use super::sys;

/// A request without `wait_s` waits this long, the CLI's default (section 2).
pub(super) const DEFAULT_WAIT: Duration = Duration::from_mins(9);

/// `events.jsonl` past this many bytes becomes `events.1.jsonl`, in place of the one before.
const EVENTS_CAP: u64 = 10_000_000;
/// While builds run or wait, the events get a `load` line this often.
const LOAD_LINE: Duration = Duration::from_secs(30);

/// The `Sockets` entry of the daemon's launchd job whose listening socket it takes (section 1).
pub(super) const LAUNCHD_SOCKET: &str = "Listeners";

#[derive(clap::Args, Debug)]
pub(crate) struct Args {
    /// The host's cores (default: those online): what an alone run gets, and what a build's default
    /// share is a part of.
    #[arg(long)]
    cores: Option<u32>,
    /// The cores to promise to builds in all (default: 1.2 times the host's, to the nearest; at
    /// least the host's, at most twice them).
    #[arg(long)]
    tokens: Option<u32>,
    /// How long a grant uses less than it holds before it gives cores back to waiting builds, in ms
    /// (default 30 s; 0: never).
    #[arg(long, hide = true)]
    idle_after_ms: Option<u64>,
    /// While the 1-minute load is over 2.5 threads a core, start nothing beside a running build. Off,
    /// the daemon only warns.
    #[arg(long)]
    halt_when_crowded: bool,
    /// Read the host's busy cores from this file (one number) instead of the host: for tests.
    #[arg(long, hide = true)]
    busy_from: Option<PathBuf>,
    /// Read every build's disk, free and total bytes (`FREE TOTAL`), from this file instead of the
    /// volume: for tests, which read nothing from the host.
    #[arg(long, hide = true)]
    disk_from: Option<PathBuf>,
    /// Read available memory in MB from this file instead of the host (`unknown` or anything that
    /// isn't a number: memory unknown): for tests.
    #[arg(long, hide = true)]
    memory_from: Option<PathBuf>,
    /// Exit when stdin reaches end of file: for tests, which hold its other end, so a test the
    /// runner kills takes its daemon with it.
    #[arg(long, hide = true)]
    lifeline_stdin: bool,
    /// The sampling tick in ms (the doc's 1 Hz).
    #[arg(long, hide = true, default_value_t = 1000)]
    tick_ms: u64,
    /// The external-load window in ms (default 10 s).
    #[arg(long, hide = true)]
    window_ms: Option<u64>,
    /// The least time between two starts in ms (default 0.5 s).
    #[arg(long, hide = true)]
    start_gap_ms: Option<u64>,
    /// How long a new grant claims its whole allot, in ms (default 3 s).
    #[arg(long, hide = true)]
    young_ms: Option<u64>,
}

impl Args {
    fn cpus(&self) -> u32 {
        let host = || kae_spectra_host::cores().ok().and_then(|n| u32::try_from(n).ok());
        self.cores.or_else(host).unwrap_or(1)
    }

    fn config(&self, cpus: u32) -> Config {
        let mut c = Config::new(cpus);
        let ms = Duration::from_millis;
        if let Some(v) = self.window_ms {
            c.e_window = ms(v);
        }
        if let Some(v) = self.start_gap_ms {
            c.start_gap = ms(v);
        }
        if let Some(v) = self.young_ms {
            c.young = ms(v);
        }
        if let Some(n) = self.tokens {
            c.promise(n);
        }
        c.halt = self.halt_when_crowded;
        if let Some(v) = self.idle_after_ms {
            c.idle_after = (v > 0).then(|| ms(v));
        }
        c
    }
}

/// Where the host's busy cores come from.
enum Busy {
    Host(Option<kae_spectra_host::CpuTimes>),
    File(PathBuf),
}

impl Busy {
    /// Busy cores since the last reading, or `None` when there is no sample: the first reading, or
    /// `kae-spectra-host` compared no core (owner's decision of 2026-12-21). Cores it left out count
    /// as busy, since the reading undercounts by them.
    fn sample(&mut self) -> Option<f64> {
        match self {
            Busy::File(p) => std::fs::read_to_string(p).ok()?.trim().parse::<f64>().ok().filter(|b| b.is_finite() && *b >= 0.0),
            Busy::Host(last) => {
                let now = kae_spectra_host::cpu_times().ok()?;
                let b = last.as_ref().map(|prev| now.busy_since(prev));
                *last = Some(now);
                let b = b?;
                if b.cores == 0 {
                    return None;
                }
                if b.left_out > 0 {
                    tracing::debug!(left_out = b.left_out, "build.sample.undercount");
                }
                Some(b.busy + b.left_out as f64)
            }
        }
    }
}

/// Where available memory comes from.
enum Memory {
    Host,
    File(PathBuf),
}

impl Memory {
    /// Available memory in MB, `None` when unknown: `kae-spectra-host` couldn't read a count it is
    /// made of (owner's decision of 2026-12-21), and admission then goes on CPU alone.
    fn available_mb(&self) -> Option<u64> {
        match self {
            Memory::File(p) => std::fs::read_to_string(p).ok()?.trim().parse::<u64>().ok(),
            Memory::Host => kae_spectra_host::memory().ok()?.available.map(|b| b >> 20),
        }
    }

    /// The host's memory in MB, when known.
    fn total_mb(&self) -> Option<u64> {
        match self {
            Memory::File(_) => None,
            Memory::Host => kae_spectra_host::memory().ok().map(|m| m.total >> 20),
        }
    }
}

/// One connection's sender and what it asked for.
struct Peer {
    tx: mpsc::UnboundedSender<ServerMsg>,
    ids: BTreeSet<GrantId>,
}

/// What history knows a waiter or a grant by.
struct Asked {
    key: Key,
    /// The peak it is taken for without history; `None` when the request named its own.
    default_mb: Option<u64>,
}

/// What a granted build did, for its history record.
struct RunAcc {
    key: Key,
    /// From asking to the grant; `None` for an adopted build.
    waited: Option<Duration>,
    granted_at: Instant,
    cores: u32,
    cpu_s: f64,
    /// `None` until a sample reads the memory of one of its processes.
    peak_rss_mb: Option<u64>,
    peak_live: f64,
    /// A program of it whose memory couldn't be read (`GroupReading::unread`): the peak is too low.
    unread: Option<String>,
    adopted: bool,
    /// Its command was started: an adopted one's was.
    started: bool,
    lane: String,
    /// Core-seconds held.
    held_core_s: f64,
}

impl RunAcc {
    /// Adds the memory one sample read.
    fn saw_memory(&mut self, rss_bytes: Option<u64>) {
        // 0 in a record stands for no sample, so what was read is 1 MB at least.
        self.peak_rss_mb = self.peak_rss_mb.max(rss_bytes.map(|b| (b >> 20).max(1)));
    }

    /// Its line in the history, as it ended at `now` with `exit_code`.
    fn ended(&self, now: Instant, unix: Duration, exit_code: i32) -> Run {
        let low = self.unread.is_some();
        Run {
            key: self.key.clone(),
            wall_s: now.saturating_duration_since(self.granted_at).as_secs_f64(),
            cpu_s: self.cpu_s,
            peak_rss_mb: self.peak_rss_mb.filter(|_| !low),
            peak_at_least_mb: self.peak_rss_mb.filter(|_| low),
            peak_parallelism: self.peak_live,
            cores: self.cores,
            exit_code,
            waited_s: self.waited.map(|w| w.as_secs_f64()),
            ended_unix: Some(unix.as_secs()),
            held_core_s: Some(self.held_core_s),
            lane: Some(self.lane.clone()),
        }
    }
}

enum Ev {
    Open(u64, mpsc::UnboundedSender<ServerMsg>),
    Line(u64, Result<ClientMsg, protocol::ProtocolError>),
    Close(u64),
}

struct Daemon {
    clock: SharedClock,
    state: State,
    history: History,
    history_file: PathBuf,
    history_lines: usize,
    /// What happened, a JSON line each: in the state directory, so it outlives a restart of the host.
    events: PathBuf,
    js: PathBuf,
    sampler: GroupSampler,
    busy: Busy,
    memory: Memory,
    disk_from: Option<PathBuf>,
    peers: HashMap<u64, Peer>,
    owner: BTreeMap<GrantId, u64>,
    keys: BTreeMap<GrantId, Asked>,
    fifos: BTreeMap<GrantId, Fifo>,
    runs: BTreeMap<GrantId, RunAcc>,
    /// What the waiters wait for.
    waits: Waits,
    deadlines: BTreeMap<GrantId, Instant>,
    /// FIFOs an earlier daemon left, removed once no adopt has claimed them within the grace.
    stale_fifos: Vec<(GrantId, PathBuf)>,
    stale_until: Instant,
    last_tick: Option<Instant>,
    last_load_line: Option<Instant>,
    /// The warning last logged: who crowds the host.
    warning: Option<String>,
    /// The warning names the programs.
    warning_names: bool,
    /// The grants the log has said use far more cores than they were told of.
    said_over: BTreeSet<GrantId>,
    exit_when_idle: bool,
    exit: bool,
}

/// Where `events` goes when it passes [`EVENTS_CAP`].
pub(super) fn events_before(events: &Path) -> PathBuf {
    events.with_extension("1.jsonl")
}

/// Runs the daemon until `shutdown`, SIGTERM or SIGINT. Returns 0 at once when another daemon
/// holds the lock, or when launchd owns the socket and its daemon answers `hello`; 69 when launchd
/// owns it and no daemon answers (waaagh#832).
pub(super) async fn serve(paths: &Paths, args: Args) -> anyhow::Result<i32> {
    make_private_dir(&paths.dir)?;
    let lock = OpenOptions::new().create(true).truncate(false).write(true).open(&paths.lock)?;
    if !sys::try_lock(&lock)? {
        tracing::info!(lock = %paths.lock.display(), "build.serve.already_running");
        return Ok(0);
    }
    make_private_dir(&paths.js)?;
    let (listener, launchd) = match launchd_listener()? {
        Some(l) => (l, true),
        // Something listens on the socket without holding the lock: launchd, for its agent. Taking
        // the socket over would delete launchd's and leave it unreachable until the agent reloads.
        None if listening(&paths.sock) => {
            drop(lock);
            let answered = report_launchd_daemon(&paths.sock).await;
            return Ok(if answered { 0 } else { waaagh_builds::EXIT_UNAVAILABLE });
        }
        None => (bind(&paths.sock)?, false),
    };

    let cpus = args.cpus();
    let clock: SharedClock = Arc::new(waaagh_core::clock::System);
    let now = clock.now();
    let boot = boot_id(&*clock);
    let text = std::fs::read_to_string(&paths.history).unwrap_or_default();
    let history = History::from_lines(text.lines());
    let memory = args.memory_from.clone().map_or(Memory::Host, Memory::File);
    let mut cfg = args.config(cpus);
    if let Some(mb) = memory.total_mb() {
        cfg.host_memory(mb);
    }
    let grace = cfg.grace;
    let promised = cfg.budget();
    let mut d = Daemon {
        clock: clock.clone(),
        state: State::new(cfg, boot.clone()),
        history,
        history_file: paths.history.clone(),
        history_lines: text.lines().count(),
        events: paths.events.clone(),
        js: paths.js.clone(),
        sampler: GroupSampler::default(),
        busy: args.busy_from.clone().map_or(Busy::Host(None), Busy::File),
        memory,
        disk_from: args.disk_from.clone(),
        peers: HashMap::new(),
        owner: BTreeMap::new(),
        keys: BTreeMap::new(),
        fifos: BTreeMap::new(),
        runs: BTreeMap::new(),
        waits: Waits::default(),
        deadlines: BTreeMap::new(),
        stale_fifos: fifos_left(&paths.js),
        stale_until: now + grace,
        last_tick: None,
        last_load_line: None,
        warning: None,
        warning_names: false,
        said_over: BTreeSet::new(),
        exit_when_idle: false,
        exit: false,
    };
    tracing::info!(boot = %boot, cores = cpus, promised, sock = %paths.sock.display(), launchd, "build.serve.started");
    d.note("started", &json!({ "boot": boot, "cores": cpus, "promised": promised }));

    let (ev_tx, mut ev_rx) = mpsc::unbounded_channel::<Ev>();
    let accept = tokio::spawn(accept_loop(listener, ev_tx));
    let mut tick = tokio::time::interval(Duration::from_millis(args.tick_ms.max(10)));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let mut int = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt())?;
    let (life_tx, mut lifeline) = tokio::sync::oneshot::channel::<()>();
    if args.lifeline_stdin {
        std::thread::spawn(move || {
            let _ = std::io::copy(&mut std::io::stdin().lock(), &mut std::io::sink());
            let _ = life_tx.send(());
        });
    }
    while !d.exit {
        tokio::select! {
            ev = ev_rx.recv() => match ev {
                Some(ev) => d.event(ev),
                None => break,
            },
            _ = tick.tick() => d.tick(),
            _ = term.recv() => break,
            _ = int.recv() => break,
            _ = &mut lifeline, if args.lifeline_stdin => {
                tracing::info!("build.serve.lifeline_closed");
                break;
            }
        }
    }
    accept.abort();
    // Let the writers flush what was just answered (the `shutdown` reply among it).
    d.peers.clear();
    tokio::time::sleep(Duration::from_millis(50)).await;
    // The socket goes while the lock is still held, unless launchd made it: launchd keeps it and
    // starts the next daemon on its next connection. The FIFOs stay: wrappers hold them open, and
    // the next daemon adopts their builds (section 5).
    if !launchd {
        let _ = std::fs::remove_file(&paths.sock);
    }
    drop(lock);
    tracing::info!(boot = %boot, "build.serve.stopped");
    Ok(0)
}

/// The FIFOs an earlier daemon left in `js`, by grant.
fn fifos_left(js: &Path) -> Vec<(GrantId, PathBuf)> {
    let files = std::fs::read_dir(js).into_iter().flatten().flatten();
    files.filter_map(|e| Some((e.file_name().to_str()?.parse::<GrantId>().ok()?, e.path()))).collect()
}

/// The listening socket launchd made for this job, when launchd started the daemon; `None` when it
/// didn't (a shell, a test, Linux), and the daemon binds its own.
fn launchd_listener() -> anyhow::Result<Option<UnixListener>> {
    use kae_spectra_sys::LaunchError;
    match kae_spectra_sys::launch_activate_socket(LAUNCHD_SOCKET) {
        Ok(fds) => {
            let n = fds.len();
            let Some(fd) = fds.into_iter().next() else { anyhow::bail!("launchd gave no socket for {LAUNCHD_SOCKET}") };
            if n > 1 {
                tracing::warn!(sockets = n, "build.serve.launchd_extra_sockets");
            }
            let l = std::os::unix::net::UnixListener::from(fd);
            l.set_nonblocking(true)?;
            Ok(Some(UnixListener::from_std(l)?))
        }
        Err(e) if binds_its_own(LaunchError::of(&e), e.kind()) => Ok(None),
        Err(e) => Err(e.into()),
    }
}

/// Whether launchd's answer means the daemon binds its own socket: it wasn't started by launchd,
/// its job has no `Listeners` socket, or the system has no launchd.
fn binds_its_own(launch: Option<kae_spectra_sys::LaunchError>, kind: std::io::ErrorKind) -> bool {
    use kae_spectra_sys::LaunchError;
    matches!(launch, Some(LaunchError::NotLaunchedByLaunchd | LaunchError::NoSuchSocket)) || kind == std::io::ErrorKind::Unsupported
}

/// Whether a connect to `sock` succeeds: something listens there. A socket file a dead daemon
/// left refuses it.
fn listening(sock: &Path) -> bool {
    std::os::unix::net::UnixStream::connect(sock).is_ok()
}

/// `serve` found the socket served by launchd's agent: says so, with the daemon launchd started
/// for the connect, once it answers. True when a daemon answered `hello`.
async fn report_launchd_daemon(sock: &Path) -> bool {
    let (answered, who) = match super::client::Conn::open(sock).await {
        Ok(c) => (true, format!("its daemon answered, boot {}", c.boot)),
        Err(e) => (false, format!("no daemon answered: {}", e.why)),
    };
    eprintln!(
        "waaagh build serve: {} is launchd's, for the agent {}; not starting another ({who}). `waaagh build uninstall` removes the agent.",
        sock.display(),
        super::agent::LABEL,
    );
    tracing::info!(sock = %sock.display(), answered, "build.serve.launchd_owns_socket");
    answered
}

/// Binds the daemon's own socket at `sock`, this user's only. Only the lock's holder removes one
/// left there: binding is never the lock (section 1).
fn bind(sock: &Path) -> anyhow::Result<UnixListener> {
    match std::fs::remove_file(sock) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    let listener = UnixListener::bind(sock)?;
    std::fs::set_permissions(sock, std::fs::Permissions::from_mode(0o600))?;
    Ok(listener)
}

pub(super) fn make_private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
}

/// A boot id new at each start: the low 48 bits of the start's wall time in microseconds, in hex.
fn boot_id(clock: &dyn Clock) -> String {
    let us = u64::try_from(clock.unix().as_micros()).unwrap_or(u64::MAX);
    format!("{:x}", us & 0xffff_ffff_ffff)
}

async fn accept_loop(listener: UnixListener, ev: mpsc::UnboundedSender<Ev>) {
    let me = sys::uid();
    let mut next = 0u64;
    loop {
        let stream = match listener.accept().await {
            Ok((stream, _)) => stream,
            Err(e) => {
                // Out of file descriptors (EMFILE) fails every accept at once: back off, not spin.
                tracing::warn!(error = %e, "build.serve.accept");
                tokio::time::sleep(Duration::from_millis(100)).await;
                continue;
            }
        };
        // The socket's directory is 0700; the peer's uid is checked too (section 1).
        if stream.peer_cred().map(|c| c.uid()).ok() != Some(me) {
            tracing::warn!("build.serve.peer_refused");
            continue;
        }
        next = next.wrapping_add(1);
        tokio::spawn(connection(next, stream, ev.clone()));
    }
}

async fn connection(id: u64, stream: UnixStream, ev: mpsc::UnboundedSender<Ev>) {
    let (mut read, mut write) = stream.into_split();
    let (tx, mut rx) = mpsc::unbounded_channel::<ServerMsg>();
    if ev.send(Ev::Open(id, tx)).is_err() {
        return;
    }
    let writer = tokio::spawn(async move {
        while let Some(msg) = rx.recv().await {
            if write.write_all(&protocol::encode(&msg)).await.is_err() {
                break;
            }
        }
    });
    let mut lines = LineBuf::default();
    let mut buf = vec![0u8; 8192];
    loop {
        let n = match read.read(&mut buf).await {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        for line in lines.push(&buf[..n]) {
            let msg = line.and_then(|l| protocol::decode_client(&l));
            if ev.send(Ev::Line(id, msg)).is_err() {
                break;
            }
        }
    }
    let _ = ev.send(Ev::Close(id));
    let _ = writer.await;
}

impl Daemon {
    fn now(&self) -> Instant {
        self.clock.now()
    }

    fn send(&self, conn: u64, msg: ServerMsg) {
        if let Some(p) = self.peers.get(&conn) {
            let _ = p.tx.send(msg);
        }
    }

    fn send_to_owner(&self, id: &GrantId, msg: ServerMsg) {
        if let Some(c) = self.owner.get(id) {
            self.send(*c, msg);
        }
    }

    fn event(&mut self, ev: Ev) {
        match ev {
            Ev::Open(c, tx) => {
                self.peers.insert(c, Peer { tx, ids: BTreeSet::new() });
            }
            Ev::Line(c, Err(e)) => self.send(c, ServerMsg::Error { message: e.to_string() }),
            Ev::Line(c, Ok(msg)) => self.message(c, msg),
            Ev::Close(c) => self.close(c),
        }
        self.check_idle_exit();
    }

    fn message(&mut self, c: u64, msg: ClientMsg) {
        let now = self.now();
        match msg {
            ClientMsg::Hello => self.send(c, ServerMsg::Hello { boot: self.boot().to_owned() }),
            ClientMsg::Request(req) => match req.adopt.clone() {
                Some(a) => self.adopt(c, &req, &a, now),
                None => self.request(c, &req, now),
            },
            ClientMsg::Start { id, pgid } => {
                if self.owner.get(&id) == Some(&c) && self.state.start(&id, pgid) {
                    if let Some(r) = self.runs.get_mut(&id) {
                        r.granted_at = now;
                        r.started = true;
                    }
                    self.send(c, ServerMsg::Ok);
                } else {
                    self.send(c, ServerMsg::Error { message: format!("no grant {id} on this connection") });
                }
            }
            ClientMsg::End { id, exit_code } => {
                if self.owner.get(&id) != Some(&c) {
                    self.send(c, ServerMsg::Error { message: format!("no grant {id} on this connection") });
                    return;
                }
                self.record(&id, exit_code, now);
                self.note_left_running(&id);
                let moves = self.state.end(&id);
                self.apply_end_moves(&moves);
                self.reap();
                self.send(c, ServerMsg::Ok);
                self.admit(now);
            }
            ClientMsg::Cancel { target } => {
                let (id, lane) = match &target {
                    Target::Id(i) => (Some(i), None),
                    Target::Lane(l) => (None, Some(l.as_str())),
                };
                let (out, moves) = self.state.cancel(id, lane);
                self.apply_end_moves(&moves);
                let mut running = None;
                for o in &out {
                    match o {
                        Cancelled::Removed(i) => self.send_to_owner(i, ServerMsg::Cancelled { id: i.clone() }),
                        Cancelled::Running(i) => running = running.or(Some(i.clone())),
                    }
                }
                self.reap();
                match running {
                    Some(id) => self.send(c, ServerMsg::Running { id }),
                    None if out.is_empty() => self.send(c, ServerMsg::Error { message: format!("nothing to cancel for {target:?}") }),
                    None => self.send(c, ServerMsg::Ok),
                }
                self.admit(now);
            }
            ClientMsg::Status { target } => {
                let entries = self
                    .state
                    .entries(now)
                    .into_iter()
                    .filter(|e| match &target {
                        Target::Id(i) => &e.id == i,
                        Target::Lane(l) => &e.lane == l,
                    })
                    .collect();
                self.send(c, ServerMsg::Status { entries });
            }
            ClientMsg::Queue => self.send(c, self.queue(now)),
            ClientMsg::History { repo, key } => {
                let entries = self
                    .history
                    .entries(repo.as_deref())
                    .into_iter()
                    .filter(|e| key.as_deref().is_none_or(|k| e.key.contains(k)))
                    .collect();
                for page in protocol::history_pages(entries) {
                    self.send(c, page);
                }
            }
            ClientMsg::Forget { key, over_mb } => {
                let answer = match self.forget(&key, over_mb) {
                    Ok(0) => ServerMsg::Error { message: "no such run in history; `waaagh build history` prints the keys' names".into() },
                    Ok(runs) => ServerMsg::Forgot { runs: runs as u64 },
                    Err(e) => ServerMsg::Error { message: format!("nothing forgotten: {}: {e}", self.history_file.display()) },
                };
                self.send(c, answer);
                self.admit(now);
            }
            ClientMsg::Shutdown { when_idle } => {
                self.send(c, ServerMsg::Ok);
                if when_idle {
                    self.exit_when_idle = true;
                } else {
                    self.exit = true;
                }
            }
        }
    }

    fn boot(&self) -> &str {
        self.state.boot()
    }

    fn queue(&self, now: Instant) -> ServerMsg {
        let (cpu, rss) = own_cost();
        ServerMsg::Queue {
            entries: self.state.entries(now),
            budget: self.state.cfg.budget(),
            free: self.state.free_cores(now),
            granted: self.state.granted(),
            used: self.state.used(),
            outside: self.state.outside(),
            warning: self.warning.clone(),
            over: self.state.over_grants(now).map(|(g, over)| over_line(g, over, &self.state.cfg)).collect(),
            cpus: self.state.cfg.cpus,
            load1: kae_spectra_host::load_average().ok().map(|l| l.one),
            host_busy: self.state.host_busy(),
            mem_available_mb: self.state.mem_available_mb(),
            daemon_cpu_ms: cpu,
            daemon_rss_mb: rss,
        }
    }

    /// The scheduler's view of a request: the adapter's plan, overridden by the request's fields,
    /// with history's estimate and peak.
    fn spec(&self, req: &Request) -> (Spec, Asked) {
        let cx = Context { cwd: &req.cwd, ..Context::default() };
        let plan = adapter::plan(&req.argv, &cx);
        let tool = req.tool.unwrap_or(plan.tool);
        let kind = req.kind.unwrap_or(plan.kind);
        let same = tool == plan.tool && kind == plan.kind;
        let jobserver = match tool {
            Tool::Cargo => kind != Kind::Other,
            Tool::Nextest | Tool::Make => true,
            Tool::Gradle | Tool::Xcodebuild | Tool::Generic => false,
        };
        let builds = jobserver || matches!(tool, Tool::Gradle | Tool::Xcodebuild);
        let cpus = self.state.cfg.cpus;
        let (default_min, default_mem) = if same {
            (plan.cores_min, plan.mem_default_mb)
        } else if builds {
            (adapter::CARGO_CORES_MIN, adapter::CARGO_MEM_MB)
        } else {
            (1, adapter::OTHER_MEM_MB)
        };
        // A caller that names no maximum gets a share, not the host; one that names a larger minimum
        // means it.
        let share = adapter::default_cores_max(cpus).max(req.cores_min.unwrap_or(1));
        let cores_max = if req.alone { cpus } else { req.cores_max.unwrap_or(share).clamp(1, cpus) };
        let cores_min = req.cores_min.unwrap_or(default_min.min(adapter::default_cores_min(cpus))).clamp(1, cores_max);
        let serial_key = req.serial_key.clone().or(if same { plan.serial_key } else { None });
        // Cold when the build folder is missing (section 4, History); a changed lock file is not seen yet.
        let cold = serial_key.as_deref().is_some_and(|k| !Path::new(k).exists());
        let key = Key { repo: req.repo.clone().unwrap_or_default(), tool, kind, argv: adapter::key_argv(&req.argv), cold };
        let peak = req.mem_peak_mb.map_or_else(|| self.history.peak(&key, default_mem), |mb| Peak { mb, learned: false });
        let spec = Spec {
            lane: req.lane.clone(),
            key: key.name(),
            kind,
            priority: req.priority,
            cores_min,
            cores_max,
            peak_mb: peak.mb,
            learned_peak: peak.learned,
            alone: req.alone,
            resources: req.resources.clone(),
            volume: serial_key.clone(),
            serial_key,
            jobserver,
            est: self.history.estimate(&key, cpus),
        };
        (spec, Asked { key, default_mb: req.mem_peak_mb.is_none().then_some(default_mem) })
    }

    /// Takes the runs of the key named `name` (those over `over_mb` MB only, where it is given) out of
    /// the file, then learns from what is left: the builds that wait and run get their peaks anew.
    fn forget(&mut self, name: &str, over_mb: Option<u64>) -> std::io::Result<usize> {
        let text = std::fs::read_to_string(&self.history_file)?;
        let (kept, gone) = history::forget(&text, name, over_mb);
        if gone == 0 {
            return Ok(0);
        }
        write_lines(&self.history_file, &kept)?;
        self.history_lines = kept.len();
        self.history = History::from_lines(kept);
        for (id, a) in &self.keys {
            if let Some(default_mb) = a.default_mb {
                let peak = self.history.peak(&a.key, default_mb);
                self.state.set_peak(id, peak.mb, peak.learned);
            }
        }
        tracing::info!(key = name, runs = gone, "build.history.forgot");
        self.note("forgot", &json!({ "key": name, "over_mb": over_mb, "runs": gone }));
        Ok(gone)
    }

    /// Says so when a build ends and leaves processes in its group: they are its own, but from here on
    /// their memory and CPU count as other programs' (waaagh#871). Nothing is stopped.
    fn note_left_running(&self, id: &GrantId) {
        let Some(g) = self.state.grant(id) else { return };
        if let Some(pgid) = g.pgid.filter(|p| sys::group_alive(*p)) {
            tracing::warn!(id = %id, lane = %g.spec.lane, pgid, "build.end.left_running");
            self.note("left_running", &json!({ "id": id, "lane": g.spec.lane, "group": pgid }));
        }
    }

    fn request(&mut self, c: u64, req: &Request, now: Instant) {
        if req.argv.is_empty() || req.lane.is_empty() {
            self.send(c, ServerMsg::Error { message: "a request needs argv and lane".into() });
            return;
        }
        let (spec, asked) = self.spec(req);
        let id = self.state.request(spec, now);
        self.own(c, &id);
        self.keys.insert(id.clone(), asked);
        let wait = req.wait_s.map_or(DEFAULT_WAIT, Duration::from_secs);
        self.deadlines.insert(id.clone(), now + wait);
        self.admit(now);
        if self.state.waiters().iter().any(|w| w.id == id) {
            // An idle daemon reads no process table, and this answer is the one the client prints: it
            // must name who holds the memory. Not given to the sampler, whose tables are a tick apart.
            if self.state.mem_holders().is_empty()
                && let Ok(table) = kae_spectra_proc::snapshot()
            {
                self.state.set_mem_holders(sample::mem_holders(&table));
            }
            let entries = self.state.entries(now);
            let e = entries.iter().find(|e| e.id == id);
            self.send(
                c,
                ServerMsg::Queued {
                    id: id.clone(),
                    position: e.and_then(|e| e.position).unwrap_or(0),
                    reason: e.and_then(|e| e.reason.clone()).unwrap_or_else(|| "waiting for the next tick".into()),
                    est_wait_s: None,
                },
            );
        }
    }

    fn own(&mut self, c: u64, id: &GrantId) {
        if let Some(old) = self.owner.insert(id.clone(), c)
            && let Some(p) = self.peers.get_mut(&old)
        {
            p.ids.remove(id);
        }
        if let Some(p) = self.peers.get_mut(&c) {
            p.ids.insert(id.clone());
        }
    }

    /// `adopt`: a build still running under an earlier daemon's grant (section 5).
    fn adopt(&mut self, c: u64, req: &Request, a: &Adopt, now: Instant) {
        if !sys::group_alive(a.pgid) {
            self.send(c, ServerMsg::Error { message: format!("process group {} is not running", a.pgid) });
            return;
        }
        let (spec, asked) = self.spec(req);
        let key = asked.key.clone();
        let jobserver = spec.jobserver;
        match self.state.adopt(spec, a, now) {
            Ok(ad) => {
                if ad.cores < a.cores {
                    tracing::warn!(id = %ad.id, asked = a.cores, held = ad.cores, "build.adopt.fewer_cores");
                }
                if jobserver && !self.fifos.contains_key(&ad.id) {
                    let path = self.js.join(ad.id.to_string());
                    match Fifo::open(&path) {
                        Ok(f) => {
                            self.fifos.insert(ad.id.clone(), f);
                        }
                        Err(e) => tracing::warn!(id = %ad.id, error = %e, "build.adopt.no_fifo"),
                    }
                }
                self.stale_fifos.retain(|(i, _)| i != &ad.id);
                self.own(c, &ad.id);
                self.keys.insert(ad.id.clone(), asked);
                self.runs.entry(ad.id.clone()).or_insert(RunAcc {
                    key,
                    waited: None,
                    granted_at: now,
                    cores: ad.cores,
                    cpu_s: 0.0,
                    peak_rss_mb: None,
                    peak_live: 0.0,
                    unread: None,
                    adopted: true,
                    started: true,
                    lane: req.lane.clone(),
                    held_core_s: 0.0,
                });
                tracing::info!(id = %ad.id, pgid = a.pgid, cores = ad.cores, again = ad.again, "build.adopt");
                let path = self.fifos.get(&ad.id).map(|f| f.path().display().to_string());
                self.send(
                    c,
                    ServerMsg::Granted {
                        env: adapter::grant_env(&ad.id, ad.cores, path.as_deref()),
                        id: ad.id,
                        cores: ad.cores,
                        nice: adapter::NICE,
                        jobserver: path,
                    },
                );
            }
            Err(e) => {
                tracing::info!(id = %a.id, reason = %e, "build.adopt.refused");
                self.send(c, ServerMsg::Error { message: format!("adopt refused: {e}") });
            }
        }
    }

    fn close(&mut self, c: u64) {
        let Some(p) = self.peers.remove(&c) else { return };
        let now = self.now();
        for id in p.ids {
            if self.owner.get(&id) == Some(&c) {
                let moves = self.state.disconnect(&id, now);
                self.apply_end_moves(&moves);
            }
        }
        self.reap();
    }

    /// Writes the bytes of `End` moves: a loan credited back to a live lender. Tokens going to the
    /// pool have no bytes: the pool is a count.
    fn apply_end_moves(&mut self, moves: &[TokenMove]) {
        for m in moves {
            if let (Why::End, Holder::Grant(to)) = (m.why, &m.to)
                && let Some(f) = self.fifos.get_mut(to)
            {
                let n = f.give(m.n);
                if n < m.n {
                    tracing::warn!(to = %to, asked = m.n, wrote = n, "build.fifo.short_write");
                }
            }
        }
    }

    /// Drops what the daemon kept for grants and waiters the state no longer has.
    fn reap(&mut self) {
        let live: BTreeSet<GrantId> =
            self.state.grants().map(|g| g.id.clone()).chain(self.state.waiters().iter().map(|w| w.id.clone())).collect();
        let gone: Vec<GrantId> = self.fifos.keys().filter(|i| !live.contains(*i)).cloned().collect();
        for id in gone {
            if let Some(f) = self.fifos.remove(&id) {
                f.remove();
            }
        }
        // Those that ended by `end` are recorded and gone from here: nobody saw how these did.
        let unseen: Vec<GrantId> = self.runs.keys().filter(|i| !live.contains(*i)).cloned().collect();
        for id in unseen {
            if let Some(r) = self.runs.remove(&id) {
                self.note_ended(&id, &r, None);
            }
        }
        self.keys.retain(|i, _| live.contains(i));
        self.deadlines.retain(|i, _| live.contains(i));
        let owner = std::mem::take(&mut self.owner);
        for (id, c) in owner {
            if live.contains(&id) {
                self.owner.insert(id, c);
            } else if let Some(p) = self.peers.get_mut(&c) {
                p.ids.remove(&id);
            }
        }
    }

    fn record(&mut self, id: &GrantId, exit_code: i32, now: Instant) {
        let Some(r) = self.runs.remove(id) else { return };
        self.note_ended(id, &r, Some(exit_code));
        if r.adopted {
            // What it did before the adoption isn't known, so it teaches nothing.
            return;
        }
        let run = r.ended(now, self.clock.unix(), exit_code);
        if r.unread.is_some() && r.peak_rss_mb.is_none() {
            // Nothing of it could be read: it says nothing of memory, and its CPU time is too low.
            return;
        }
        if let Ok(line) = serde_json::to_string(&run) {
            self.append_history(&line);
        }
        self.history.record(run);
    }

    /// Notes a grant's end with its command's exit status, `None` when nobody saw it: its wrapper was
    /// killed, or it was never started. An adopted build's times count from its adoption.
    fn note_ended(&self, id: &GrantId, r: &RunAcc, exit_code: Option<i32>) {
        let mut ended = json!({
            "id": id, "lane": r.lane, "key": r.key.name(), "cores": r.cores,
            "wall_s": self.now().saturating_duration_since(r.granted_at).as_secs_f64(),
            "waited_s": r.waited.map(|w| w.as_secs_f64()), "cpu_s": r.cpu_s, "held_core_s": r.held_core_s,
            "peak_cores": r.peak_live, "peak_rss_mb": r.peak_rss_mb, "exit_code": exit_code,
        });
        if let Some(program) = &r.unread {
            ended["unread"] = program.as_str().into();
        }
        if r.adopted {
            ended["adopted"] = true.into();
        }
        if !r.started {
            ended["started"] = false.into();
        }
        self.note("ended", &ended);
    }

    /// Appends one event to `events.jsonl`: `at` in Unix seconds, `event`, and `fields`.
    fn note(&self, event: &str, fields: &serde_json::Value) {
        let mut line = json!({ "at": self.clock.unix().as_secs_f64(), "event": event });
        if let (Some(l), Some(f)) = (line.as_object_mut(), fields.as_object()) {
            l.extend(f.clone());
        }
        if std::fs::metadata(&self.events).is_ok_and(|m| m.len() > EVENTS_CAP) {
            let _ = std::fs::rename(&self.events, events_before(&self.events));
        }
        let ok = OpenOptions::new().create(true).append(true).open(&self.events).and_then(|mut f| {
            // In one write: the scripts append to the file as well (`ungranted`).
            f.write_all(format!("{line}\n").as_bytes())
        });
        if let Err(e) = ok {
            tracing::warn!(error = %e, "build.events.write");
        }
    }

    fn append_history(&mut self, line: &str) {
        let ok = OpenOptions::new().create(true).append(true).open(&self.history_file).and_then(|mut f| writeln!(f, "{line}"));
        if let Err(e) = ok {
            tracing::warn!(error = %e, "build.history.write");
            return;
        }
        self.history_lines = self.history_lines.saturating_add(1);
        let drop = history::compaction_drop(self.history_lines);
        if drop == 0 {
            return;
        }
        let compacted = std::fs::read_to_string(&self.history_file).and_then(|text| {
            let kept: Vec<&str> = text.lines().skip(drop).collect();
            write_lines(&self.history_file, &kept).map(|()| kept.len())
        });
        match compacted {
            Ok(n) => self.history_lines = n,
            Err(e) => tracing::warn!(error = %e, "build.history.compact"),
        }
    }

    /// One tick: sample, free, rebalance, admit, expire waits.
    fn tick(&mut self) {
        let now = self.now();
        let dt = self.last_tick.map_or(0.0, |t| now.saturating_duration_since(t).as_secs_f64());
        self.last_tick = Some(now);
        // The process table is read only for grants, for waiters, to name who keeps them waiting, and
        // for a warning that names no one yet: with none of them, the tick needs the host's CPU times alone
        // for `E`, and skipping the table is most of the idle cost (section 8). The sampler forgets its
        // tables, so a grant's live CPU is never averaged across the gap.
        let idle = self.state.grants().next().is_none() && self.state.waiters().is_empty();
        let unnamed = self.warning.is_some() && !self.warning_names;
        if idle && !unnamed {
            self.sampler.clear();
        } else {
            match kae_spectra_proc::snapshot() {
                Ok(table) => self.sampler.observe(now, table),
                Err(e) => tracing::debug!(error = %e, "build.sample.process_table"),
            }
        }
        self.state.set_mem_holders(self.sampler.mem_holders());
        let mut obs = Observation { mem_available_mb: self.memory.available_mb(), load1: self.load1(), ..Observation::default() };
        for g in self.state.grants() {
            let fifo_bytes = self.fifos.get(&g.id).map(Fifo::len);
            let Some(pgid) = g.pgid else {
                obs.grants.insert(g.id.clone(), GrantObservation { fifo_bytes, ..GrantObservation::default() });
                continue;
            };
            let r = self.sampler.group(pgid);
            let alive = self.sampler.group_alive(pgid).unwrap_or(true) || sys::group_alive(pgid);
            let rss_mb = r.rss_bytes.unwrap_or(0) >> 20;
            // No more than the host has: a child that ends while the table is read can be in it twice.
            let ended = r.ended.min((f64::from(self.state.cfg.cpus) - r.live).max(0.0));
            obs.grants.insert(g.id.clone(), GrantObservation { group_alive: alive, live: r.live, ended, rss_mb, fifo_bytes });
            if let Some(acc) = self.runs.get_mut(&g.id) {
                let used = r.live + ended;
                acc.cpu_s += used * dt;
                acc.held_core_s += f64::from(g.jobs(&self.state.cfg)) * dt;
                acc.saw_memory(r.rss_bytes);
                acc.peak_live = acc.peak_live.max(used);
                if let Some(program) = r.unread.filter(|_| acc.unread.is_none()) {
                    acc.unread = Some(program.clone());
                    tracing::warn!(id = %g.id, lane = %g.spec.lane, program, "build.sample.unread: its peak reads too low and is learned as a lower bound");
                    self.note("unread", &json!({ "id": g.id, "lane": g.spec.lane, "program": program }));
                }
            }
        }
        for w in self.state.waiters() {
            if let Some(v) = &w.spec.volume
                && !obs.disk.contains_key(v)
                && let Some(d) = self.disk(Path::new(v))
            {
                obs.disk.insert(v.clone(), d);
            }
        }
        if let Some(busy) = self.busy.sample() {
            obs.host_busy = busy;
            self.state.observe(now, &obs);
        } else {
            // No busy sample, but memory and each grant's RSS are read: waaagh#853.
            self.state.observe_without_busy(&obs);
        }
        let moves = self.state.tick(now);
        self.apply_end_moves(&moves);
        self.reap();
        self.rebalance(now);
        self.admit(now);
        self.expire(now);
        self.warn();
        self.warn_over(now);
        if idle {
            self.last_load_line = None;
        } else if self.last_load_line.is_none_or(|t| now.saturating_duration_since(t) >= LOAD_LINE) {
            self.last_load_line = Some(now);
            self.log_load();
        }
        if now >= self.stale_until && !self.stale_fifos.is_empty() {
            for (id, p) in std::mem::take(&mut self.stale_fifos) {
                if !self.fifos.contains_key(&id) {
                    let _ = std::fs::remove_file(p);
                }
            }
        }
        self.check_idle_exit();
    }

    /// The 1-minute load; unknown where the tests give the host's busy cores.
    fn load1(&self) -> Option<f64> {
        match &self.busy {
            Busy::Host(_) => kae_spectra_host::load_average().ok().map(|l| l.one),
            Busy::File(p) => std::fs::read_to_string(p.with_extension("load")).ok()?.trim().parse().ok(),
        }
    }

    /// One line of promised, granted and used cores, to compare with the simulation's.
    fn log_load(&self) {
        self.note(
            "load",
            &json!({
                "cores": self.state.cfg.cpus, "promised": self.state.cfg.budget(), "granted": self.state.granted(), "used": self.state.used(),
                "busy": self.state.host_busy(), "outside": self.state.outside(), "load1": self.load1(),
                "running": self.state.grants().count(), "waiting": self.state.waiters().len(),
            }),
        );
    }

    /// Says once of each grant that it uses far more cores than its command was told of. Nothing is
    /// stopped or held back for it.
    fn warn_over(&mut self, now: Instant) {
        let over: BTreeMap<GrantId, (String, serde_json::Value)> = self
            .state
            .over_grants(now)
            .map(|(g, (used, told))| {
                let said = json!({ "id": g.id, "lane": g.spec.lane, "cores": told, "used": used });
                (g.id.clone(), (over_line(g, (used, told), &self.state.cfg), said))
            })
            .collect();
        for (id, (line, said)) in over {
            if self.said_over.insert(id) {
                tracing::warn!("build.over: {line}");
                self.note("over", &said);
            }
        }
        self.said_over.retain(|id| self.state.grant(id).is_some());
    }

    /// Says once that programs outside the grants crowd the host, and who; once more when it is over.
    /// Where the process table wasn't being read, who it is is said as soon as two tables show it.
    /// Nothing is stopped.
    fn warn(&mut self) {
        match (self.state.crowded(), self.warning.is_some()) {
            (true, said) if !said || !self.warning_names => {
                let held: BTreeSet<u32> = self.state.grants().filter_map(|g| g.pgid).collect();
                let who: Vec<String> = self
                    .sampler
                    .outside(&held)
                    .iter()
                    .map(|o| format!("{} ({} processes, {:.1} cores, group {})", o.command, o.processes, o.cores, o.pgid))
                    .collect();
                if said && who.is_empty() {
                    return;
                }
                self.warning_names = !who.is_empty();
                let who = if who.is_empty() { "programs not seen yet".to_owned() } else { who.join(", ") };
                let w = format!("other programs crowd this host: {who}");
                let (busy, load1, waiting) = (self.state.host_busy(), self.load1(), self.state.waiters().len());
                if said {
                    tracing::warn!("build.crowded.named: {w}");
                    self.note("crowded_named", &json!({ "warning": w }));
                } else {
                    tracing::warn!(busy, load1, waiting, used = self.state.used(), "build.crowded: {w}");
                    self.note("crowded", &json!({ "warning": w, "busy": busy, "load1": load1, "waiting": waiting }));
                }
                self.warning = Some(w);
            }
            (false, true) => {
                tracing::info!("build.crowded.over");
                self.note("crowded_over", &json!({}));
                self.warning = None;
                self.warning_names = false;
            }
            _ => {}
        }
    }

    /// Free and total bytes of `path`'s volume, or of the file `--disk-from` names.
    fn disk(&self, path: &Path) -> Option<(u64, u64)> {
        let Some(f) = &self.disk_from else { return sys::disk(path) };
        let text = std::fs::read_to_string(f).ok()?;
        let mut n = text.split_whitespace().map(str::parse::<u64>);
        match (n.next(), n.next()) {
            (Some(Ok(free)), Some(Ok(total))) => Some((free, total)),
            _ => None,
        }
    }

    fn rebalance(&mut self, now: Instant) {
        for m in sched::rebalance(&self.state, now) {
            if let (Holder::Pool, Holder::Grant(to), Why::Grow) = (&m.from, &m.to, m.why) {
                // The pool is a count: its tokens become bytes only here.
                // A grant without a FIFO kept its threads: only the count comes back.
                let put = self.fifos.get(to).map_or(m.n, |f| f.give(m.n));
                self.state.apply_move(&m, put, now);
                self.note("grew", &json!({ "id": to, "cores": put }));
                continue;
            }
            if let (Holder::Grant(from), Holder::Pool, Why::GiveBack) = (&m.from, &m.to, m.why) {
                let got = self.fifos.get_mut(from).map_or(m.n, |f| f.take(m.n));
                self.state.apply_move(&m, got, now);
                self.note("gave_back", &json!({ "id": from, "cores": got }));
                continue;
            }
            let (Holder::Grant(from), Holder::Grant(to)) = (&m.from, &m.to) else { continue };
            if !self.fifos.contains_key(to) {
                continue;
            }
            let got = self.fifos.get_mut(from).map_or(0, |f| f.take(m.n));
            let put = self.fifos.get_mut(to).map_or(0, |f| f.give(got));
            if put < got
                && let Some(f) = self.fifos.get_mut(from)
            {
                f.give(got - put);
            }
            self.state.apply_move(&m, put, now);
        }
    }

    fn admit(&mut self, now: Instant) {
        let (grants, mut why) = sched::admit_reasoned(&self.state, now);
        let reasons = self.state.waiters().iter().map(|w| {
            let gone = || Reason { cause: Cause::Disconnected, text: "its connection is closed".into() };
            let again = || Reason { cause: Cause::Retry, text: "its cores could not be handed over".into() };
            let reason = why.remove(&w.id).unwrap_or_else(|| if w.left_at.is_some() { gone() } else { again() });
            (w.id.clone(), reason)
        });
        self.waits.look(now, reasons);
        for g in grants {
            let Some(w) = self.state.waiters().iter().find(|w| w.id == g.waiter) else { continue };
            let jobserver = w.spec.jobserver;
            let waited = now.saturating_duration_since(w.arrival);
            let lane = w.spec.lane.clone();
            let mut fifo = None;
            if jobserver {
                match Fifo::create(&self.js.join(g.waiter.to_string())) {
                    Ok(f) => fifo = Some(f),
                    Err(e) => {
                        tracing::warn!(id = %g.waiter, error = %e, "build.fifo.create");
                        continue;
                    }
                }
            }
            let read: Vec<(GrantId, u32)> =
                g.loans.iter().map(|(l, n)| (l.clone(), self.fifos.get_mut(l).map_or(0, |f| f.take(*n)))).collect();
            match self.state.apply_grant(&g, &read, now) {
                Ok(made) => {
                    self.put_back(&made.put_back);
                    let cores = self.state.grant(&made.id).map_or(0, |g| g.jobs(&self.state.cfg));
                    let path = fifo.as_ref().map(|f| f.path().display().to_string());
                    if let Some(f) = fifo {
                        f.give(cores.saturating_sub(1));
                        self.fifos.insert(made.id.clone(), f);
                    }
                    if let Some(Asked { key, .. }) = self.keys.get(&made.id) {
                        self.runs.insert(
                            made.id.clone(),
                            RunAcc {
                                key: key.clone(),
                                waited: Some(waited),
                                granted_at: now,
                                cores,
                                cpu_s: 0.0,
                                peak_rss_mb: None,
                                peak_live: 0.0,
                                unread: None,
                                adopted: false,
                                started: false,
                                lane: lane.clone(),
                                held_core_s: 0.0,
                            },
                        );
                    }
                    self.deadlines.remove(&made.id);
                    tracing::info!(id = %made.id, cores, "build.granted");
                    let held = self.waits.granted(&made.id, now);
                    let (cause, reason) = held.longest().unzip();
                    self.note(
                        "granted",
                        &json!({
                            "id": made.id, "lane": lane, "key": self.keys.get(&made.id).map(|a| a.key.name()), "cores": cores,
                            "waited_s": waited.as_secs_f64(), "waited_for_s": held.seconds(),
                            "cause": cause.map(Cause::name), "reason": reason,
                        }),
                    );
                    self.send_to_owner(
                        &made.id,
                        ServerMsg::Granted {
                            env: adapter::grant_env(&made.id, cores, path.as_deref()),
                            id: made.id.clone(),
                            cores,
                            nice: adapter::NICE,
                            jobserver: path,
                        },
                    );
                }
                Err(short) => {
                    self.put_back(&short.put_back);
                    if let Some(f) = fifo {
                        f.remove();
                    }
                }
            }
        }
    }

    fn put_back(&mut self, moves: &[TokenMove]) {
        for m in moves {
            if let Holder::Grant(to) = &m.to
                && let Some(f) = self.fifos.get_mut(to)
            {
                f.give(m.n);
            }
        }
    }

    /// Waiters past their `wait_s`: told so (the CLI exits 75), and kept in place for the grace.
    fn expire(&mut self, now: Instant) {
        let due: Vec<GrantId> = self.deadlines.iter().filter(|(_, t)| now >= **t).map(|(i, _)| i.clone()).collect();
        for id in due {
            self.deadlines.remove(&id);
            if self.state.waiters().iter().any(|w| w.id == id && w.left_at.is_none()) {
                // Why it waits now, not when it asked: the CLI says it with its exit 75.
                let mut expired = json!({ "id": id });
                if let Some(w) = self.state.waiters().iter().find(|w| w.id == id) {
                    expired["lane"] = w.spec.lane.as_str().into();
                    expired["key"] = w.spec.key.as_str().into();
                    expired["waited_s"] = now.saturating_duration_since(w.arrival).as_secs_f64().into();
                }
                if let Some(e) = self.state.entries(now).into_iter().find(|e| e.id == id) {
                    let (position, reason) = (e.position.unwrap_or(0), e.reason.unwrap_or_default());
                    expired["reason"] = reason.as_str().into();
                    self.send_to_owner(&id, ServerMsg::Queued { id: id.clone(), position, reason, est_wait_s: None });
                }
                self.send_to_owner(&id, ServerMsg::Expired { id: id.clone() });
                self.note("expired", &expired);
                let moves = self.state.disconnect(&id, now);
                self.apply_end_moves(&moves);
            }
        }
    }

    fn check_idle_exit(&mut self) {
        if self.exit_when_idle && self.state.grants().next().is_none() && self.state.waiters().is_empty() {
            self.exit = true;
        }
    }
}

/// Replaces `file` with `lines` in one step: a stop halfway leaves the old one. The daemon is its only
/// writer (it holds the lock), in a directory of this user's alone.
fn write_lines(file: &Path, lines: &[&str]) -> std::io::Result<()> {
    // Where the file is a link, the file it names is replaced, not the link.
    let file = std::fs::canonicalize(file)?;
    let tmp = file.with_extension("jsonl.tmp");
    match std::fs::remove_file(&tmp) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
        _ => {}
    }
    let mut text = lines.join("\n");
    if !text.is_empty() {
        text.push('\n');
    }
    let wrote = OpenOptions::new().write(true).create_new(true).open(&tmp).and_then(|mut f| {
        f.set_permissions(std::fs::metadata(&file)?.permissions())?;
        f.write_all(text.as_bytes())?;
        f.sync_all()
    });
    wrote.and_then(|()| std::fs::rename(&tmp, &file)).inspect_err(|_| {
        let _ = std::fs::remove_file(&tmp);
    })
}

/// What `queue` and the log say of a grant that uses far more cores than its command was told of.
fn over_line(g: &sched::Held, (used, told): (f64, f64), cfg: &Config) -> String {
    let secs = cfg.over_after.as_secs();
    format!("{} ({}) used {used:.1} cores over the last {secs} s and was granted {told:.0}", g.spec.lane, g.id)
}

/// The daemon's own CPU time in ms and resident size in MB.
fn own_cost() -> (u64, u64) {
    match kae_spectra_proc::process(std::process::id()) {
        Ok(Some(p)) => (p.cpu_time.map_or(0, |c| u64::try_from(c.as_millis()).unwrap_or(u64::MAX)), p.rss_bytes.map_or(0, |b| b >> 20)),
        _ => (0, 0),
    }
}

#[cfg(test)]
mod tests {
    use std::io::ErrorKind;

    use kae_spectra_sys::LaunchError;

    use super::*;
    use waaagh_builds::history::RunPeak;

    /// waaagh#877: a run that no sample saw used some memory, not 0 MB, and one with a program that
    /// couldn't be read used at least what was.
    #[test]
    fn a_run_is_recorded_with_the_peak_its_samples_saw() {
        let now = waaagh_core::clock::Fake::default().now();
        let peak = |samples: &[Option<u64>], unread: Option<&str>| {
            let mut r = RunAcc {
                key: Key { repo: String::new(), tool: Tool::Generic, kind: Kind::Other, argv: vec!["x".into()], cold: false },
                waited: None,
                granted_at: now,
                cores: 1,
                cpu_s: 0.0,
                peak_rss_mb: None,
                peak_live: 0.0,
                unread: unread.map(str::to_owned),
                adopted: false,
                started: true,
                lane: "a".into(),
                held_core_s: 0.0,
            };
            for s in samples {
                r.saw_memory(*s);
            }
            r.ended(now, Duration::ZERO, 0).peak()
        };
        assert_eq!(peak(&[], None), RunPeak::Unseen);
        assert_eq!(peak(&[None, None], None), RunPeak::Unseen, "sampled, and nothing to read");
        assert_eq!(peak(&[None, Some(9 << 20), Some(3 << 20), None], None), RunPeak::Read(9));
        assert_eq!(peak(&[Some(4096)], None), RunPeak::Read(1), "a small one was seen");
        assert_eq!(peak(&[Some(9 << 20)], Some("sudo")), RunPeak::AtLeast(9));
        assert_eq!(peak(&[None], Some("sudo")), RunPeak::Unseen);
    }

    /// waaagh#830: a job with no `Listeners` socket binds its own, as one launchd didn't start.
    #[test]
    fn no_such_socket_binds_its_own_like_not_launched_by_launchd() {
        assert!(binds_its_own(Some(LaunchError::NotLaunchedByLaunchd), ErrorKind::NotFound));
        assert!(binds_its_own(Some(LaunchError::NoSuchSocket), ErrorKind::NotFound));
        assert!(binds_its_own(None, ErrorKind::Unsupported), "no launchd: Linux");
        assert!(!binds_its_own(Some(LaunchError::AlreadyActivated), ErrorKind::AlreadyExists));
        assert!(!binds_its_own(None, ErrorKind::PermissionDenied), "another errno is an error");
    }
}
