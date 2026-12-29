//! The modeled machine and the four policies that decide when a build starts and how wide it runs.
//!
//! The machine shares its cores equally among runnable threads: with `R` runnable threads on `C`
//! cores each runs at `min(1, C / R)`, times `1 / (1 + penalty × (R / C − 1))` while `R > C`. A build
//! is a list of phases, each an amount of CPU work and the most threads that can do it at once.
//! Memory is counted, not made to slow anything. The daemon policy runs the crate's own
//! [`waaagh_builds::sched`] and [`waaagh_builds::history`], sampled once a second as the daemon does.

use std::collections::{BTreeMap, VecDeque};
use std::time::{Duration, Instant};

use waaagh_builds::adapter;
use waaagh_builds::history::{Estimate, History, Key, Run, default_time_s};
use waaagh_builds::protocol::{GrantId, Kind, Priority};
use waaagh_builds::sched::{Config, GrantObservation, Holder, Observation, Spec, State, TokenMove, admit, rebalance};
use waaagh_core::clock::{Clock, Fake};

/// One step of the machine, in seconds.
const DT: f64 = 0.1;
/// Steps a second: the daemon ticks on every tenth.
const STEPS: u64 = 10;
/// The scripts' waiters look again this often (`SLOT_POLL`), in steps.
const POLL: u64 = 2 * STEPS;
/// A simulation that isn't done by then is reported with what is left.
const LONGEST_S: f64 = 200_000.0;

/// What bounds a phase's threads.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Bound {
    /// Compiler jobs: `CARGO_BUILD_JOBS`, or the jobserver's tokens under the daemon.
    Jobs,
    /// Test threads, which take no tokens.
    TestThreads,
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct Phase {
    /// CPU seconds.
    pub(crate) work: f64,
    /// Threads that can do it at once; under 1 for a phase that mostly waits.
    pub(crate) par: f64,
    pub(crate) bound: Bound,
}

#[derive(Clone, Debug)]
pub(crate) struct Build {
    pub(crate) key: Key,
    pub(crate) phases: Vec<Phase>,
    pub(crate) peak_mb: u64,
    /// The adapter's: cargo builds and tests take tokens and at least 4 cores, the rest 1.
    pub(crate) jobserver: bool,
}

impl Build {
    /// Its time alone on a machine of `cpus` cores.
    pub(crate) fn alone_s(&self, cpus: u32) -> f64 {
        self.phases.iter().map(|p| p.work / p.par.min(f64::from(cpus))).sum()
    }

    /// Whether the scripts route it to the cargo pool; the rest take one of the four gate slots.
    fn cargo_pool(&self) -> bool {
        matches!(self.key.kind, Kind::Build | Kind::Check | Kind::Doc | Kind::Lint | Kind::Test)
    }
}

/// Builds asked for one after another: each `.0` seconds after the one before it ended.
#[derive(Clone, Debug)]
pub(crate) struct Lane {
    pub(crate) start: f64,
    pub(crate) builds: Vec<(f64, Build)>,
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct Machine {
    pub(crate) cpus: u32,
    /// Memory available before any build, in MB.
    pub(crate) mem_mb: u64,
    /// Cores other programs keep busy.
    pub(crate) external: f64,
    /// Throughput lost per unit of overload; assumed, not measured.
    pub(crate) penalty: f64,
}

/// The daemon's settings a run may change; [`Tuning::default`] is what ships.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Tuning {
    pub(crate) start_gap_s: f64,
    /// The least cores of a cargo build; never over the machine's.
    pub(crate) cores_min: u32,
    pub(crate) young_s: f64,
    pub(crate) lend: bool,
    /// Off: every build is estimated alike, so the queue is in arrival order. Lending reads the same
    /// estimate, so any build may then borrow.
    pub(crate) short_first: bool,
    /// Ask for at most 1.5 times the cores the key ever used, plus one, once it has history.
    pub(crate) fit: bool,
    /// The most cores a build asks for; `None` is every core.
    pub(crate) cores_max: Option<u32>,
    /// What the lanes' wrapper asks for since 2026-12-22, 00:06 UTC: at most 6 cores for a cargo
    /// build or test, 4 for check and clippy, 2 for anything else.
    pub(crate) wrapper: bool,
    /// Whether the head of the queue, once it waited 60 s, keeps freed cores from the builds behind it.
    pub(crate) reserve: bool,
    /// Seconds a build without history is taken to need, instead of its kind's 60 to 600; it may then
    /// borrow too.
    pub(crate) unknown_s: Option<f64>,
    /// A build that so many later ones passed, or that waited so many seconds ([`Config::overdue`]),
    /// goes before the others, the first asked for first. `None`: never.
    pub(crate) bound: Option<Limit>,
    /// The budget in tokens, over the machine's cores.
    pub(crate) budget: f64,
    /// Memory kept free beside the builds, in MB; `None` is the daemon's 8 GB.
    pub(crate) floor_mb: Option<u64>,
    /// The daemon's halt ([`Config::halt`]) on, at this load a core.
    pub(crate) halt_load: Option<f64>,
    /// Seconds a grant uses less than it holds before it gives cores back; `None`: never.
    pub(crate) idle_after_s: Option<f64>,
    /// The share of a build's CPU time the daemon's sample attributes to it; the rest reads as
    /// external load.
    pub(crate) seen: f64,
}

impl Tuning {
    /// The daemon as it ships: what [`Config::new`] and the adapter's defaults say.
    pub(crate) fn ships(cpus: u32) -> Tuning {
        let cfg = Config::new(cpus);
        Tuning {
            start_gap_s: cfg.start_gap.as_secs_f64(),
            cores_min: adapter::default_cores_min(cpus),
            cores_max: Some(adapter::default_cores_max(cpus)),
            young_s: cfg.young.as_secs_f64(),
            bound: Some(Limit::Seconds(cfg.overdue.as_secs_f64())),
            budget: f64::from(cfg.budget()) / f64::from(cpus),
            idle_after_s: cfg.idle_after.map(|d| d.as_secs_f64()),
            ..Tuning::BEFORE
        }
    }

    /// The daemon of 2026-12-21: a token a core, any build up to the whole host.
    pub(crate) const BEFORE: Tuning = Tuning {
        start_gap_s: 2.0,
        cores_min: 4,
        young_s: 10.0,
        lend: true,
        short_first: true,
        fit: false,
        cores_max: None,
        wrapper: false,
        reserve: true,
        unknown_s: None,
        bound: None,
        budget: 1.0,
        floor_mb: None,
        halt_load: None,
        idle_after_s: None,
        seen: 1.0,
    };

    /// The least cores `b` starts with.
    fn least(&self, b: &Build, cpus: u32) -> u32 {
        if b.jobserver { self.cores_min.min(self.most(b, cpus)) } else { 1 }
    }

    /// The most it asks for.
    fn most(&self, b: &Build, cpus: u32) -> u32 {
        let most = match b.key.kind {
            _ if !self.wrapper => self.cores_max.unwrap_or(cpus),
            Kind::Check | Kind::Lint => 4,
            _ if b.jobserver => 6,
            _ => 2,
        };
        most.clamp(1, cpus)
    }
}

#[derive(Clone, Copy, Debug)]
pub(crate) enum Limit {
    Passes(u32),
    Seconds(f64),
}

/// The estimate every build gets where the queue is in arrival order.
const ALIKE: Estimate = Estimate { wall_floor_s: 60.0, p50_cpu_s: 0.0 };

#[derive(Clone, Copy, Debug)]
pub(crate) enum Policy {
    /// Every build starts when asked, as wide as the machine.
    NoLimit,
    /// The scripts before the budget: 3 cargo builds of half the cores, test threads unbounded.
    FixedSlots,
    /// The same with this many slots and cores a build, its test threads bounded too.
    BoundedSlots { slots: usize, cores: u32 },
    /// The scripts' cargo budget: a token a core, half the cores wanted, 4 at least, starts 20 s
    /// apart and under a 1-minute load of 1.25 a core while another runs.
    CoreBudget,
    /// `waaagh_builds::sched`, with these settings.
    Daemon(Tuning),
    /// Not the daemon's code: a sketch of admitting by measured use ([`Measured`]).
    Measured(Tuning),
}

/// One build's times, in seconds.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Done {
    pub(crate) asked: f64,
    pub(crate) started: f64,
    pub(crate) ended: f64,
    /// What it would take alone on the machine.
    pub(crate) alone: f64,
    /// The least share of a core its threads got at any moment, and whether it is a test run.
    pub(crate) slowest: f64,
    pub(crate) test: bool,
}

#[derive(Debug, Default)]
pub(crate) struct Outcome {
    pub(crate) done: Vec<Done>,
    /// Builds never finished: the policy never started them.
    pub(crate) stuck: usize,
    /// Runnable threads over cores at each step with a build running.
    pub(crate) load: Vec<f64>,
    /// Core-seconds idle while a build waited.
    pub(crate) idle_core_s: f64,
    /// Builds waiting and builds running, summed over the steps with a build running.
    pub(crate) waiting: f64,
    pub(crate) running: f64,
    pub(crate) peak_mem_mb: u64,
    /// CPU seconds the builds were charged for.
    pub(crate) cpu_s: f64,
}

struct Running {
    build: Build,
    phase: usize,
    left: f64,
    jobs: u32,
    threads: u32,
    /// Under the daemon: bytes in its FIFO and tokens its jobs hold.
    fifo: u32,
    in_use: u32,
    tokens: bool,
    /// CPU seconds used since the last sample, and in each of the last three.
    used: f64,
    window: VecDeque<f64>,
    seen_cpu: f64,
    peak_live: f64,
    cpu_s: f64,
    slowest: f64,
}

impl Running {
    fn new(build: Build, jobs: u32, threads: u32, tokens: bool) -> Self {
        let left = build.phases.first().map_or(0.0, |p| p.work);
        let fifo = if tokens { jobs.saturating_sub(1) } else { 0 };
        Running {
            build,
            phase: 0,
            left,
            jobs,
            threads,
            fifo,
            in_use: 0,
            tokens,
            used: 0.0,
            window: VecDeque::new(),
            seen_cpu: 0.0,
            peak_live: 0.0,
            cpu_s: 0.0,
            slowest: 1.0,
        }
    }

    /// Threads it can run now, having taken or given back tokens.
    fn runnable(&mut self) -> f64 {
        let Some(p) = self.build.phases.get(self.phase).copied() else { return 0.0 };
        if p.bound == Bound::Jobs && self.tokens {
            let want = threads(p.par).saturating_sub(1);
            let take = want.saturating_sub(self.in_use).min(self.fifo);
            let give = self.in_use.saturating_sub(want);
            self.in_use = self.in_use + take - give;
            self.fifo = self.fifo + give - take;
            return p.par.min(f64::from(1 + self.in_use));
        }
        self.fifo += self.in_use;
        self.in_use = 0;
        p.par.min(f64::from(if p.bound == Bound::Jobs { self.jobs } else { self.threads }))
    }

    fn charge(&mut self, work: f64) {
        self.used += work;
        self.cpu_s += work;
    }

    /// `DT` seconds at `speed`; when it finished within them, the seconds that took.
    fn advance(&mut self, speed: f64) -> Option<f64> {
        let mut at = 0.0;
        self.slowest = self.slowest.min(speed);
        while self.phase < self.build.phases.len() {
            let rate = self.runnable() * speed;
            let need = self.left / rate;
            if at + need > DT {
                let work = (DT - at) * rate;
                self.left -= work;
                self.charge(work);
                return None;
            }
            at += need;
            self.charge(self.left);
            self.phase += 1;
            self.left = self.build.phases.get(self.phase).map_or(0.0, |p| p.work);
        }
        Some(at)
    }

    /// Half its peak in its first phase, then all of it.
    fn rss_mb(&self) -> u64 {
        if self.phase == 0 { self.build.peak_mb / 2 } else { self.build.peak_mb }
    }

    /// Cores in use over the last three seconds.
    fn live(&self) -> f64 {
        self.window.iter().sum::<f64>() / self.window.len().max(1) as f64
    }
}

fn threads(par: f64) -> u32 {
    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a phase's few threads, not negative")]
    let n = par.ceil().max(1.0) as u32;
    n
}

/// Builds numbered in the order they were asked for.
type Id = u64;

struct Budget {
    last_start: f64,
    load1: f64,
}

struct Scripts {
    budget: Option<Budget>,
    slots: usize,
    /// Jobs and test threads of a build in a slot.
    caps: (u32, u32),
    /// Waiting builds, and the step at which each looks again.
    waiting: BTreeMap<Id, (u64, Build)>,
    /// Cores of each running cargo build.
    cargo: BTreeMap<Id, u32>,
    /// Running builds that hold a gate slot.
    gates: Vec<Id>,
}

struct Daemon {
    tuning: Tuning,
    clock: Fake,
    /// The clock's time at step 0.
    zero: Instant,
    state: State,
    history: History,
    /// The most cores each key was seen to use, and whether that was most of what it had.
    peaks: BTreeMap<Key, (f64, bool)>,
    ids: BTreeMap<GrantId, Id>,
    names: BTreeMap<Id, GrantId>,
    waiting: BTreeMap<Id, Build>,
    /// For each waiting build passed fewer times than [`Limit::Passes`] says: its request, its passes.
    aging: BTreeMap<Id, (Spec, u32)>,
    load1: f64,
}

enum Decider {
    NoLimit(Vec<(Id, Build)>),
    Scripts(Scripts),
    Daemon(Box<Daemon>),
    Measured(Box<Measured>),
}

struct World {
    m: Machine,
    decider: Decider,
    running: BTreeMap<Id, Running>,
    started: BTreeMap<Id, f64>,
    /// The 1-minute load.
    load1: f64,
}

/// Runs `lanes` on `machine` under `policy` until every build ended.
pub(crate) fn run(lanes: &[Lane], machine: Machine, policy: Policy) -> Outcome {
    run_after(lanes, machine, policy, History::default())
}

/// [`run`], with a daemon that starts with `history`.
pub(crate) fn run_after(lanes: &[Lane], machine: Machine, policy: Policy, history: History) -> Outcome {
    let mut w = World {
        m: machine,
        decider: Decider::new(policy, machine),
        running: BTreeMap::new(),
        started: BTreeMap::new(),
        load1: machine.external,
    };
    if let Decider::Daemon(d) = &mut w.decider {
        d.history = history;
    }
    let mut out = Outcome::default();
    // When each lane asks for its next build, and which that is.
    let mut next: Vec<(f64, usize)> = lanes.iter().map(|l| (l.start + l.builds.first().map_or(f64::INFINITY, |b| b.0), 0)).collect();
    let mut asked: BTreeMap<Id, (f64, usize)> = BTreeMap::new();
    let mut ids: Id = 0;
    let cores = f64::from(machine.cpus);
    let mut step: u64 = 0;
    loop {
        let now = step as f64 * DT;
        for (lane, (at, i)) in next.iter_mut().enumerate() {
            if *at <= now
                && let Some((_, b)) = lanes.get(lane).and_then(|l| l.builds.get(*i))
            {
                ids += 1;
                asked.insert(ids, (*at, lane));
                *at = f64::INFINITY;
                w.request(ids, b.clone(), lane, step);
            }
        }
        w.poll(step);
        let runnable: f64 = machine.external + w.running.values_mut().map(Running::runnable).sum::<f64>();
        let over = (runnable / cores - 1.0).max(0.0);
        let speed = (cores / runnable.max(cores)) / (1.0 + machine.penalty * over);
        if !w.running.is_empty() {
            out.load.push(runnable / cores);
            out.peak_mem_mb = out.peak_mem_mb.max(w.running.values().map(Running::rss_mb).sum());
        }
        if !w.running.is_empty() {
            out.waiting += asked.len().saturating_sub(w.running.len()) as f64;
            out.running += w.running.len() as f64;
        }
        if asked.len() > w.running.len() {
            out.idle_core_s += (cores - runnable).max(0.0) * DT;
        }
        let ended: Vec<(Id, f64)> = w.running.iter_mut().filter_map(|(id, r)| r.advance(speed).map(|at| (*id, now + at))).collect();
        step += 1;
        w.load(runnable);
        for (id, at) in ended {
            let started = w.started.remove(&id).unwrap_or(at);
            let Some(r) = w.end(id, at - started, step) else { continue };
            let Some((ask, lane)) = asked.remove(&id) else { continue };
            out.cpu_s += r.cpu_s;
            out.done.push(Done {
                asked: ask,
                started,
                ended: at,
                alone: r.build.alone_s(machine.cpus),
                slowest: r.slowest,
                test: r.build.key.kind == Kind::Test,
            });
            if let Some(n) = next.get_mut(lane) {
                n.1 += 1;
                n.0 = lanes.get(lane).and_then(|l| l.builds.get(n.1)).map_or(f64::INFINITY, |b| at + b.0);
            }
        }
        if step.is_multiple_of(STEPS) {
            w.tick(step);
        }
        let more = next.iter().any(|(at, _)| at.is_finite());
        if (asked.is_empty() && !more) || now > LONGEST_S {
            out.stuck = asked.len();
            return out;
        }
    }
}

impl Decider {
    fn new(policy: Policy, m: Machine) -> Self {
        let half = (m.cpus / 2).max(2);
        let scripts = |budget, slots, caps| {
            Decider::Scripts(Scripts { budget, slots, caps, waiting: BTreeMap::new(), cargo: BTreeMap::new(), gates: Vec::new() })
        };
        match policy {
            Policy::NoLimit => Decider::NoLimit(Vec::new()),
            Policy::FixedSlots => scripts(None, 3, (half, m.cpus)),
            Policy::BoundedSlots { slots, cores } => scripts(None, slots, (cores, cores)),
            Policy::CoreBudget => scripts(Some(Budget { last_start: f64::NEG_INFINITY, load1: m.external }), 0, (half, half)),
            Policy::Daemon(tuning) => Decider::Daemon(Box::new(Daemon::new(tuning, m))),
            Policy::Measured(tuning) => Decider::Measured(Box::new(Measured::new(tuning, m))),
        }
    }
}

impl World {
    fn start(&mut self, id: Id, r: Running, step: u64) {
        self.started.insert(id, step as f64 * DT);
        self.running.insert(id, r);
    }

    fn request(&mut self, id: Id, b: Build, lane: usize, step: u64) {
        match &mut self.decider {
            Decider::NoLimit(asked) => asked.push((id, b)),
            Decider::Scripts(s) => {
                s.waiting.insert(id, (step, b));
            }
            Decider::Daemon(d) => {
                d.clock_to(step);
                d.request(id, b, lane, self.m.cpus);
                self.admit(step);
            }
            Decider::Measured(q) => q.waiting.push((id, step, b)),
        }
    }

    /// Each step: builds without a limit start, and the scripts' waiters whose time has come look.
    fn poll(&mut self, step: u64) {
        let cpus = self.m.cpus;
        let started: Vec<(Id, Running)> = match &mut self.decider {
            Decider::NoLimit(asked) => asked.drain(..).map(|(id, b)| (id, Running::new(b, cpus, cpus, false))).collect(),
            Decider::Scripts(s) => s.poll(step, cpus),
            Decider::Measured(q) => q.poll(step, &self.running),
            Decider::Daemon(_) => return,
        };
        for (id, r) in started {
            self.start(id, r, step);
        }
    }

    fn load(&mut self, runnable: f64) {
        self.load1 += (runnable - self.load1) * (1.0 - (-DT / 60.0).exp());
        match &mut self.decider {
            Decider::Scripts(Scripts { budget: Some(b), .. }) => b.load1 = self.load1,
            Decider::Daemon(d) => d.load1 = self.load1,
            _ => {}
        }
    }

    fn end(&mut self, id: Id, wall_s: f64, step: u64) -> Option<Running> {
        let r = self.running.remove(&id)?;
        match &mut self.decider {
            Decider::NoLimit(_) => {}
            Decider::Scripts(s) => {
                s.cargo.remove(&id);
                s.gates.retain(|g| *g != id);
            }
            Decider::Daemon(d) => {
                d.clock_to(step);
                d.end(id, &r, wall_s, &mut self.running);
                self.admit(step);
            }
            Decider::Measured(q) => q.end(id, &r, wall_s),
        }
        Some(r)
    }

    /// The daemon's second: sample, free, rebalance, admit.
    fn tick(&mut self, step: u64) {
        if matches!(self.decider, Decider::Measured(_)) {
            Measured::sample(&mut self.running);
        }
        let Decider::Daemon(d) = &mut self.decider else { return };
        d.clock_to(step);
        d.sample(self.m, &mut self.running);
        self.admit(step);
    }

    fn admit(&mut self, step: u64) {
        let Decider::Daemon(d) = &mut self.decider else { return };
        for (id, r) in d.admit(&mut self.running) {
            self.start(id, r, step);
        }
    }
}

impl Scripts {
    fn poll(&mut self, step: u64, cpus: u32) -> Vec<(Id, Running)> {
        let now = step as f64 * DT;
        let half = (cpus / 2).max(2);
        let due: Vec<Id> = self.waiting.iter().filter(|(_, (at, _))| *at <= step).map(|(id, _)| *id).collect();
        let mut out = Vec::new();
        for id in due {
            let Some((at, b)) = self.waiting.get_mut(&id) else { continue };
            *at = step + POLL;
            let pool = b.cargo_pool();
            let caps = if !pool {
                (self.gates.len() < 4).then_some((cpus, cpus))
            } else if let Some(budget) = &mut self.budget {
                let free = cpus.saturating_sub(self.cargo.values().sum());
                let calm = now - budget.last_start >= 20.0 && budget.load1 < 1.25 * f64::from(cpus);
                let go = free >= half.min(4) && (self.cargo.is_empty() || calm);
                if go {
                    budget.last_start = now;
                }
                go.then_some((free.min(half), free.min(half)))
            } else {
                (self.cargo.len() < self.slots).then_some(self.caps)
            };
            let Some((jobs, threads)) = caps else { continue };
            let Some((_, b)) = self.waiting.remove(&id) else { continue };
            if pool {
                self.cargo.insert(id, jobs);
            } else {
                self.gates.push(id);
            }
            out.push((id, Running::new(b, jobs, threads, false)));
        }
        out
    }
}

impl Daemon {
    fn new(tuning: Tuning, m: Machine) -> Self {
        let mut cfg = Config::new(m.cpus);
        cfg.tokens = threads(f64::from(m.cpus) * tuning.budget);
        cfg.idle_after = tuning.idle_after_s.map(Duration::from_secs_f64);
        cfg.overdue = match tuning.bound {
            Some(Limit::Seconds(s)) => Duration::from_secs_f64(s),
            _ => Duration::from_hours(1000),
        };
        if let Some(l) = tuning.halt_load {
            (cfg.halt, cfg.crowded_load) = (true, l);
        }
        cfg.start_gap = Duration::from_secs_f64(tuning.start_gap_s);
        cfg.young = Duration::from_secs_f64(tuning.young_s);
        if let Some(mb) = tuning.floor_mb {
            cfg.floor_mem_mb = mb;
        }
        if !tuning.reserve {
            cfg.head_reserve = Duration::from_hours(1000);
        }
        if !tuning.lend {
            cfg.borrow_max_s = 0.0;
        }
        let clock = Fake::default();
        let mut state = State::new(cfg, "sim");
        // Up for its first window before anything is asked for.
        let idle = Observation { host_busy: m.external, mem_available_mb: Some(m.mem_mb), ..Observation::default() };
        state.observe(clock.now(), &idle);
        clock.advance(Duration::from_secs(10));
        state.observe(clock.now(), &idle);
        Daemon {
            tuning,
            zero: clock.now(),
            clock,
            state,
            history: History::default(),
            peaks: BTreeMap::new(),
            ids: BTreeMap::new(),
            names: BTreeMap::new(),
            waiting: BTreeMap::new(),
            aging: BTreeMap::new(),
            load1: m.external,
        }
    }

    fn clock_to(&mut self, step: u64) {
        let at = self.zero + Duration::from_millis(step * 1000 / STEPS);
        self.clock.advance(at.saturating_duration_since(self.clock.now()));
    }

    /// The daemon's request, with the adapter's settings for a cargo build or for anything else.
    fn request(&mut self, id: Id, b: Build, lane: usize, cpus: u32) {
        let cores_min = self.tuning.least(&b, cpus);
        let mut cores_max = self.tuning.most(&b, cpus);
        if self.tuning.fit
            && let Some((peak, false)) = self.peaks.get(&b.key)
        {
            cores_max = threads(peak * 1.5).saturating_add(1).min(cores_max).max(cores_min);
        }
        let est = if self.tuning.short_first {
            self.history.estimate(&b.key, cpus).or(self.tuning.unknown_s.map(|s| Estimate { wall_floor_s: s, p50_cpu_s: 0.0 }))
        } else {
            Some(ALIKE)
        };
        let peak = self.history.peak(&b.key, if b.jobserver { 4096 } else { 2048 });
        let spec = Spec {
            lane: format!("lane{lane}"),
            key: b.key.name(),
            kind: b.key.kind,
            priority: Priority::Normal,
            cores_min,
            cores_max,
            peak_mb: peak.mb,
            learned_peak: peak.learned,
            alone: false,
            resources: Vec::new(),
            serial_key: Some(format!("lane{lane}")),
            volume: None,
            jobserver: b.jobserver,
            est,
        };
        if matches!(self.tuning.bound, Some(Limit::Passes(_))) {
            self.aging.insert(id, (spec.clone(), 0));
        }
        let name = self.state.request(spec, self.clock.now());
        self.ids.insert(name.clone(), id);
        self.names.insert(id, name);
        self.waiting.insert(id, b);
    }

    /// Moves each build past the bound ahead of the rest, through the calls a daemon has: its
    /// connection closes and it asks again at a higher priority, which keeps its place.
    fn age(&mut self) {
        let Some(Limit::Passes(most)) = self.tuning.bound else { return };
        let now = self.clock.now();
        let past: Vec<Id> = self.aging.iter().filter(|(_, (_, passes))| *passes >= most).map(|(id, _)| *id).collect();
        for id in past {
            if let Some((mut spec, _)) = self.aging.remove(&id)
                && let Some(name) = self.names.get(&id)
            {
                self.state.disconnect(name, now);
                spec.priority = Priority::Review;
                spec.est = Some(ALIKE);
                let again = self.state.request(spec, now);
                debug_assert!(&again == name, "it takes its own place back");
            }
        }
    }

    /// Records the run as the daemon does, from what its samples saw, and frees its grant.
    fn end(&mut self, id: Id, r: &Running, wall_s: f64, running: &mut BTreeMap<Id, Running>) {
        let Some(name) = self.names.remove(&id) else { return };
        let peak = self.peaks.entry(r.build.key.clone()).or_insert((0.0, false));
        peak.0 = peak.0.max(r.peak_live);
        // It used most of what it had, so it may be able to use more.
        peak.1 |= r.peak_live >= 0.75 * f64::from(r.jobs);
        self.history.record(Run {
            key: r.build.key.clone(),
            wall_s,
            cpu_s: r.seen_cpu,
            peak_rss_mb: Some(r.build.peak_mb),
            peak_at_least_mb: None,
            peak_parallelism: r.peak_live,
            cores: r.jobs,
            exit_code: 0,
            waited_s: None,
            ended_unix: None,
            held_core_s: None,
            lane: None,
        });
        let moves = self.state.end(&name);
        self.ids.remove(&name);
        self.give(&moves, running);
    }

    /// The bytes of `moves` written into their receivers' FIFOs.
    fn give(&self, moves: &[TokenMove], running: &mut BTreeMap<Id, Running>) {
        for m in moves {
            if let Holder::Grant(to) = &m.to
                && let Some(r) = self.ids.get(to).and_then(|id| running.get_mut(id))
            {
                r.fifo += m.n;
            }
        }
    }

    /// Up to `n` bytes out of a grant's FIFO.
    fn read(&self, from: &GrantId, n: u32, running: &mut BTreeMap<Id, Running>) -> u32 {
        let Some(r) = self.ids.get(from).and_then(|id| running.get_mut(id)) else { return 0 };
        let got = n.min(r.fifo);
        r.fifo -= got;
        got
    }

    fn sample(&mut self, m: Machine, running: &mut BTreeMap<Id, Running>) {
        let now = self.clock.now();
        let mut busy = m.external;
        let mut obs = Observation { load1: Some(self.load1), ..Observation::default() };
        let mut resident = 0;
        for (id, r) in running.iter_mut() {
            busy += r.used;
            r.window.push_back(std::mem::take(&mut r.used));
            if r.window.len() > 3 {
                r.window.pop_front();
            }
            let live = r.live() * self.tuning.seen;
            r.seen_cpu += live;
            r.peak_live = r.peak_live.max(live);
            resident += r.rss_mb();
            if let Some(name) = self.names.get(id) {
                let fifo_bytes = r.tokens.then_some(r.fifo);
                obs.grants.insert(name.clone(), GrantObservation { group_alive: true, live, ended: 0.0, rss_mb: r.rss_mb(), fifo_bytes });
            }
        }
        obs.host_busy = busy.min(f64::from(m.cpus));
        obs.mem_available_mb = Some(m.mem_mb.saturating_sub(resident));
        self.state.observe(now, &obs);
        let freed = self.state.tick(now);
        self.give(&freed, running);
        for mv in rebalance(&self.state, now) {
            // A grant without a FIFO keeps its threads: only the count moves.
            let fifo = |h: &Holder| match h {
                Holder::Grant(g) => self.ids.get(g).and_then(|id| running.get(id)).is_some_and(|r| r.tokens),
                Holder::Pool => false,
            };
            if mv.from == Holder::Pool || (mv.to == Holder::Pool && !fifo(&mv.from)) {
                if fifo(&mv.to) {
                    self.give(std::slice::from_ref(&mv), running);
                }
                self.state.apply_move(&mv, mv.n, now);
            } else if let Holder::Grant(from) = &mv.from {
                let n = self.read(from, mv.n, running);
                self.give(&[TokenMove { n, ..mv.clone() }], running);
                self.state.apply_move(&mv, n, now);
            }
        }
    }

    fn admit(&mut self, running: &mut BTreeMap<Id, Running>) -> Vec<(Id, Running)> {
        self.age();
        let now = self.clock.now();
        let mut out = Vec::new();
        for g in admit(&self.state, now) {
            let read: Vec<(GrantId, u32)> = g.loans.iter().map(|(l, n)| (l.clone(), self.read(l, *n, running))).collect();
            let name = match self.state.apply_grant(&g, &read, now) {
                Ok(made) => {
                    self.give(&made.put_back, running);
                    made.id
                }
                Err(short) => {
                    self.give(&short.put_back, running);
                    continue;
                }
            };
            let cores = self.state.grant(&name).map_or(1, |g| g.jobs(&self.state.cfg));
            if let Some(id) = self.ids.get(&name).copied()
                && let Some(b) = self.waiting.remove(&id)
            {
                self.aging.remove(&id);
                // It passes every build asked for before it.
                for (_, (_, passes)) in self.aging.range_mut(..id) {
                    *passes += 1;
                }
                self.state.start(&name, u32::try_from(id).unwrap_or(u32::MAX));
                let tokens = b.jobserver;
                out.push((id, Running::new(b, cores, cores, tokens)));
            }
        }
        out
    }
}

/// A sketch, in the simulation only, of admitting by measured use: the daemon's order, its 2 s
/// between starts, its least cores and its reserving head, but a build counts for the cores it was
/// last seen using plus one once it is `young_s` old, tests included, and a new build may be promised
/// cores another holds and doesn't use. The cores promised can add up to more than the machine has.
struct Measured {
    tuning: Tuning,
    m: Machine,
    history: History,
    waiting: Vec<(Id, u64, Build)>,
    /// When each running build started, in steps.
    since: BTreeMap<Id, u64>,
    last_start: Option<u64>,
}

impl Measured {
    fn new(tuning: Tuning, m: Machine) -> Self {
        Measured { tuning, m, history: History::default(), waiting: Vec::new(), since: BTreeMap::new(), last_start: None }
    }

    fn sample(running: &mut BTreeMap<Id, Running>) {
        for r in running.values_mut() {
            r.window.push_back(std::mem::take(&mut r.used));
            if r.window.len() > 3 {
                r.window.pop_front();
            }
            r.seen_cpu += r.live();
        }
    }

    fn end(&mut self, id: Id, r: &Running, wall_s: f64) {
        self.since.remove(&id);
        self.history.record(Run {
            key: r.build.key.clone(),
            wall_s,
            cpu_s: r.seen_cpu,
            peak_rss_mb: Some(r.build.peak_mb),
            peak_at_least_mb: None,
            peak_parallelism: 0.0,
            cores: r.jobs,
            exit_code: 0,
            waited_s: None,
            ended_unix: None,
            held_core_s: None,
            lane: None,
        });
    }

    fn poll(&mut self, step: u64, running: &BTreeMap<Id, Running>) -> Vec<(Id, Running)> {
        let age = |s: u64| step.saturating_sub(s) as f64 * DT;
        if self.waiting.is_empty() || (!running.is_empty() && self.last_start.is_some_and(|s| age(s) < self.tuning.start_gap_s)) {
            return Vec::new();
        }
        let claimed: u32 = running
            .iter()
            .map(|(id, r)| {
                let young = self.since.get(id).is_none_or(|s| age(*s) < self.tuning.young_s);
                if young { r.jobs } else { r.jobs.min(threads(r.live()).saturating_add(1)) }
            })
            .sum();
        // Always room for one build's least cores.
        let outside = threads(self.m.external.max(0.01)).min(self.m.cpus.saturating_sub(self.tuning.cores_min));
        let free = self.m.cpus.saturating_sub(outside).saturating_sub(claimed);
        let est = |b: &Build| self.history.estimate(&b.key, self.m.cpus).map_or_else(|| default_time_s(b.key.kind), |e| e.at(self.m.cpus));
        let past = |s: u64| matches!(self.tuning.bound, Some(Limit::Seconds(most)) if age(s) >= most);
        let rank = |(id, s, b): &(Id, u64, Build)| if past(*s) { (0, 0.0, *id) } else { (1, est(b), *id) };
        self.waiting.sort_by(|x, y| {
            let (x, y) = (rank(x), rank(y));
            x.0.cmp(&y.0).then(x.1.total_cmp(&y.1)).then(x.2.cmp(&y.2))
        });
        let least = |b: &Build| self.tuning.least(b, self.m.cpus);
        let head_waits = self.tuning.reserve && self.waiting.first().is_some_and(|(_, s, _)| age(*s) >= 60.0);
        let looks = if head_waits { 1 } else { self.waiting.len() };
        let Some(i) = self.waiting.iter().take(looks).position(|(_, _, b)| free >= least(b)) else { return Vec::new() };
        let (id, _, b) = self.waiting.remove(i);
        self.since.insert(id, step);
        self.last_start = Some(step);
        let cores = free.min(self.tuning.most(&b, self.m.cpus));
        vec![(id, Running::new(b, cores, cores, false))]
    }
}
