//! The scheduler's state and rules (docs/build-scheduler.md, sections 2, 4 and 5): waiters, grants,
//! the claim rule, [`admit`], [`rebalance`] and the lending ledger.
//!
//! The daemon owns one [`State`] and, once a second for as long as it is up, idle or not (the owner's
//! decision of 2026-12-21): [`State::observe`] (what it sampled), [`State::tick`] (frees and withdraws), [`rebalance`] then
//! [`State::apply_move`] with the bytes it actually moved, [`admit`] then [`State::apply_grant`] with
//! the bytes it actually read. Every call takes `now` from the daemon's `Clock`.
//!
//! Tokens: the budget `B` is held by the pool and the grants, and nothing else. A grant holds `allot`
//! of them, one implicit and `allot − 1` as bytes in its jobserver FIFO or in the hands of its
//! processes. The ledger moves only counts the daemon reports it read, so nothing is minted.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::time::{Duration, Instant};

use crate::history::{Estimate, default_time_s};
use crate::protocol::{Adopt, Entry, GrantId, Kind, Priority};
use crate::sample::MemHolder;

/// The rules' settings. [`Config::new`] gives the doc's values for a host of `cpus` cores.
#[derive(Debug, Clone, PartialEq)]
pub struct Config {
    /// `C`, the logical CPU count: what an alone run gets, and what outside load is measured against.
    pub cpus: u32,
    /// `B`, the cores the daemon may promise in all, each a token: 1.2 × `C` (the owner's decision of
    /// 2026-12-22) to the nearest whole one, since most builds use fewer cores than they hold.
    pub tokens: u32,
    /// Memory kept free beside the grants (host-load's 8 GB; [`Config::host_memory`] lowers it on a
    /// small host).
    pub floor_mem_mb: u64,
    /// The host's memory, which no end of builds can give more than; `None` when it could not be read.
    pub total_mem_mb: Option<u64>,
    /// Disk kept free on a build's volume: the larger of this and [`Config::disk_floor_share`].
    pub disk_floor_bytes: u64,
    /// The share of the volume kept free, in percent.
    pub disk_floor_share: u64,
    /// A grant borrows only when its estimated time at its allot is at most this.
    pub borrow_max_s: f64,
    /// A disconnected waiter keeps its place this long.
    pub grace: Duration,
    /// A grant not started within this is withdrawn.
    pub unstarted: Duration,
    /// At most one start this often while grants exist.
    pub start_gap: Duration,
    /// The head of the queue reserves freed cores once it has waited this long.
    pub head_reserve: Duration,
    /// A waiter this old goes before every younger one of its priority, whatever their times, and
    /// reserves what it lacks: freed cores, its serial key, its resources. Without it a stream of
    /// short builds passes a long one for ever. Where outside load leaves less than its `cores_min`
    /// it starts with less, and with no grant left on one core whatever runs outside. It never goes
    /// before a higher priority.
    pub overdue: Duration,
    /// A lender repaid lends nothing for this long.
    pub repay_quiet: Duration,
    /// A grant younger than this claims its whole allot.
    pub young: Duration,
    /// External load is averaged over this window; after a start nothing is admitted before a full one.
    pub e_window: Duration,
    /// The host is crowded from outside ([`State::crowded`]) while its 1-minute load is over this
    /// many threads a core, until it is under four fifths of that.
    pub crowded_load: f64,
    /// It is too once, for this long, a build waited while the grants used under a quarter of the
    /// busy cores.
    pub crowded_after: Duration,
    /// A grant is over its cores ([`State::over_grants`]) once it has used more than this many times what
    /// its command was told of, and two cores more at least, on average over the last [`Config::over_after`].
    pub over_factor: f64,
    pub over_after: Duration,
    /// Whether nothing starts and no loan is made while the load is over [`Config::crowded_load`]. Off:
    /// it saves few threads and costs much waiting (docs/build-scheduler.md, "Milestone 0 as measured").
    pub halt: bool,
    /// While builds wait, a grant that has used fewer cores than it holds for this long gives the rest
    /// back; `None`: never. It gets them again when it needs them ([`rebalance`]).
    pub idle_after: Option<Duration>,
    /// An alone grant waits until external load is under this many cores.
    pub alone_max_external: f64,
    /// A waiter memory holds is passed by at most this many grants, whatever their order, an admit
    /// on an `end` before the next sample included; then the host drains for it: while the end of the
    /// running grants would make room for it, only builds start that it can start beside, and once it
    /// fits it is tried first (waaagh#830, waaagh#852, waaagh#871). One that no end could make room for
    /// holds nothing up.
    pub mem_pass_max: u32,
    /// The host drains for one waiter this long, then not for as long, then twice as long, and so on:
    /// a build that runs for hours can't stop every other for hours, and a waiter whose room comes
    /// only with the end of every running grant still gets it in the end.
    pub mem_drain: Duration,
}

impl Config {
    /// The doc's settings for a host of `cpus` logical CPUs.
    pub fn new(cpus: u32) -> Self {
        let cpus = cpus.max(1);
        Config {
            cpus,
            tokens: cpus.saturating_mul(6).saturating_add(2) / 5,
            floor_mem_mb: 8192,
            total_mem_mb: None,
            disk_floor_bytes: 100_000_000_000,
            disk_floor_share: 5,
            borrow_max_s: 120.0,
            grace: Duration::from_secs(120),
            unstarted: Duration::from_secs(30),
            start_gap: Duration::from_millis(500),
            head_reserve: Duration::from_secs(60),
            overdue: Duration::from_mins(5),
            repay_quiet: Duration::from_secs(10),
            young: Duration::from_secs(3),
            e_window: Duration::from_secs(10),
            crowded_load: 2.5,
            crowded_after: Duration::from_secs(60),
            over_factor: 2.0,
            over_after: Duration::from_secs(60),
            halt: false,
            idle_after: Some(Duration::from_secs(30)),
            alone_max_external: 1.0,
            mem_pass_max: 3,
            mem_drain: Duration::from_mins(5),
        }
    }

    /// The host has `total_mb`: no waiter is taken to get more, and the memory floor is at most a
    /// quarter of it, since 8 GB of 16 leaves too little for a build beside the system.
    pub fn host_memory(&mut self, total_mb: u64) {
        self.total_mem_mb = Some(total_mb);
        self.floor_mem_mb = self.floor_mem_mb.min(total_mb / 4);
    }

    /// The budget `B` in promised cores.
    pub fn budget(&self) -> u32 {
        self.tokens
    }

    /// Sets the budget, at least `C` and at most `2 × C`.
    pub fn promise(&mut self, tokens: u32) {
        self.tokens = tokens.clamp(self.cpus, self.cpus.saturating_mul(2));
    }
}

/// What a request becomes once its adapter and history filled it in.
#[derive(Debug, Clone, PartialEq)]
pub struct Spec {
    pub lane: String,
    /// The history key's name: with `lane`, what a reconnecting waiter is found by.
    pub key: String,
    pub kind: Kind,
    pub priority: Priority,
    pub cores_min: u32,
    pub cores_max: u32,
    pub peak_mb: u64,
    /// `peak_mb` is what earlier runs used, not what the request said or a default.
    pub learned_peak: bool,
    pub alone: bool,
    pub resources: Vec<String>,
    pub serial_key: Option<String>,
    /// The volume `serial_key` is on, for the disk floor.
    pub volume: Option<String>,
    pub jobserver: bool,
    /// From history; `None` without it (such a build doesn't borrow).
    pub est: Option<Estimate>,
}

impl Spec {
    /// Whether the two need the same serial key or a common resource.
    fn shares(&self, other: &Spec) -> bool {
        (self.serial_key.is_some() && self.serial_key == other.serial_key) || self.resources.iter().any(|r| other.resources.contains(r))
    }

    fn est_time(&self, n: u32) -> f64 {
        self.est.map_or_else(|| default_time_s(self.kind), |e| e.at(n))
    }

    /// Only jobserver grants that are not tests lend or borrow: tests take no tokens.
    fn lends(&self) -> bool {
        self.jobserver && self.kind != Kind::Test && !self.alone
    }
}

/// What holds a waiter, whatever the numbers and names in its [`Reason`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Cause {
    /// Too few cores are free, or a build before it reserves them.
    Cores,
    /// Too little memory is free, or a build that memory holds goes first.
    Memory,
    /// The disk is under its floor.
    Disk,
    /// A build with its serial key (the same target dir) runs or goes first.
    Serial,
    /// One of its exclusive resources is held or reserved.
    Resource,
    /// An alone run holds the host, drains it or came first.
    Alone,
    /// An alone run waits for other programs to stop using the host.
    OutsideLoad,
    /// Starts are halted by the 1-minute load ([`Config::halt`]).
    Halted,
    /// Two starts are a moment apart ([`Config::start_gap`]).
    StartGap,
    /// The daemon has just started and measures outside load.
    Measuring,
    /// Its connection is closed; it keeps its place for the grace.
    Disconnected,
    /// The rules let it start and the daemon couldn't give it its cores: no FIFO, or too few tokens read.
    Retry,
}

impl Cause {
    /// Its name in `events.jsonl`.
    pub fn name(self) -> &'static str {
        match self {
            Cause::Cores => "cores",
            Cause::Memory => "memory",
            Cause::Disk => "disk",
            Cause::Serial => "serial",
            Cause::Resource => "resource",
            Cause::Alone => "alone",
            Cause::OutsideLoad => "outside-load",
            Cause::Halted => "halted",
            Cause::StartGap => "start-gap",
            Cause::Measuring => "measuring",
            Cause::Disconnected => "disconnected",
            Cause::Retry => "retry",
        }
    }
}

/// Why a waiter waits: the cause, and one line with its numbers and names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reason {
    pub cause: Cause,
    pub text: String,
}

/// A request waiting for cores.
#[derive(Debug, Clone, PartialEq)]
pub struct Waiter {
    pub id: GrantId,
    pub spec: Spec,
    pub arrival: Instant,
    /// `Some(when)` while its connection is closed: it keeps its place for the grace, but is never
    /// granted, never the reserving head and never starts an alone drain.
    pub left_at: Option<Instant>,
    /// How many grants started while memory held it, but for those to waiters past the bound.
    pub mem_passed: u32,
    /// Since when it is past the bound ([`Config::mem_pass_max`]).
    pub past_since: Option<Instant>,
}

impl Waiter {
    /// When the drain for it that is on now began: `None` before the bound, and in the pauses between
    /// drains ([`Config::mem_drain`]).
    fn drain_since(&self, now: Instant, cfg: &Config) -> Option<Instant> {
        let mut into = now.saturating_duration_since(self.past_since?);
        let mut turn = cfg.mem_drain.max(Duration::from_millis(1));
        while into >= turn {
            into = into.saturating_sub(turn);
            if into < turn {
                return None;
            }
            into = into.saturating_sub(turn);
            turn = turn.saturating_mul(2);
        }
        now.checked_sub(into)
    }
}

/// A granted request: its tokens, its process group and what was last sampled of it.
#[derive(Debug, Clone, PartialEq)]
pub struct Held {
    pub id: GrantId,
    pub spec: Spec,
    pub granted_at: Instant,
    /// Its own tokens, from the pool.
    pub cores: u32,
    /// Outstanding loans to each borrower.
    pub lent: BTreeMap<GrantId, u32>,
    /// Outstanding loans from each lender. A lender that ended leaves its loan here until this ends.
    pub borrowed: BTreeMap<GrantId, u32>,
    /// Set by `start`.
    pub pgid: Option<u32>,
    pub connected: bool,
    /// Re-registered after a daemon restart: claims its full `cores`, neither lends nor borrows.
    pub adopted: bool,
    /// Bytes last seen in its FIFO.
    pub fifo_bytes: u32,
    /// Cores in use, last sample, by processes that still ran.
    pub live: f64,
    /// Cores used beside `live` by processes that had ended (`GroupReading::ended`). No rule reads it: only what is
    /// reported of the grant does.
    pub ended: f64,
    pub rss_mb: u64,
    /// Whether the last sample found a process in its group.
    pub group_alive: bool,
    pub last_repaid: Option<Instant>,
    /// Started with fewer cores than its `cores_min`, or on the last core outside load left: it
    /// grows from the pool ([`rebalance`]).
    pub short: bool,
    /// When it last grew: its new tokens count as in use at once, as a new grant's do.
    pub grew: Option<Instant>,
    /// Tokens it gave back to the pool because it didn't use them, and has not got again.
    pub given_back: u32,
    /// Since when it has needed fewer cores than it holds, and the most it needed since.
    idle: Option<(Instant, u32)>,
    /// [`Held::used`] and [`Held::told`] at each sample of the last [`Config::over_after`], the first at least that old once
    /// there is one: a job that is far over its cores dips under for a second on a busy host.
    recent: VecDeque<(Instant, f64, f64)>,
}

impl Held {
    /// `allot = cores − lent + borrowed`: the tokens it holds.
    pub fn allot(&self) -> u32 {
        let lent: u32 = self.lent.values().sum();
        let borrowed: u32 = self.borrowed.values().sum();
        self.cores.saturating_sub(lent).saturating_add(borrowed)
    }

    /// The cores its command is told of: its tokens, but for an alone run, which holds every token so
    /// that nothing starts beside it and gets the host's real cores.
    pub fn jobs(&self, cfg: &Config) -> u32 {
        if self.spec.alone { self.allot().min(cfg.cpus) } else { self.allot() }
    }

    /// Every core it used at the last sample, by processes that had ended too.
    pub fn used(&self) -> f64 {
        self.live + self.ended
    }

    /// Adds the sample of `now` to `recent`.
    fn remember(&mut self, now: Instant, cfg: &Config) {
        self.recent.push_back((now, self.used(), self.told(cfg)));
        while self.recent.get(1).is_some_and(|(t, ..)| now.saturating_duration_since(*t) >= cfg.over_after) {
            self.recent.pop_front();
        }
    }

    /// The cores its command was told of. Those it gave back count: it runs with the threads of its start.
    fn told(&self, cfg: &Config) -> f64 {
        f64::from(self.jobs(cfg).saturating_add(self.given_back))
    }

    /// The cores it used and those it was told of, on average over the last [`Config::over_after`], where the
    /// first is far more. Each sample has the cores of its time: a loan or its return changes them at once.
    pub fn over(&self, now: Instant, cfg: &Config) -> Option<(f64, f64)> {
        self.recent.front().filter(|(t, ..)| now.saturating_duration_since(*t) >= cfg.over_after)?;
        let mean = |of: fn(&(Instant, f64, f64)) -> f64| self.recent.iter().map(of).sum::<f64>() / self.recent.len() as f64;
        let (used, told) = (mean(|s| s.1), mean(|s| s.2));
        (used > (told * cfg.over_factor).max(told + 2.0)).then_some((used, told))
    }

    fn borrowing(&self) -> bool {
        self.borrowed.values().any(|&n| n > 0)
    }

    fn lending(&self) -> bool {
        self.lent.values().any(|&n| n > 0)
    }

    /// The cores it was seen to need at the last sample: its tokens in use or its live CPU, and one at
    /// least. A build with a FIFO keeps one spare byte, so that an empty FIFO still says it wants more.
    fn need(&self) -> u32 {
        #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a small non-negative core count")]
        let live = self.live.max(0.0).ceil() as u32;
        if self.spec.jobserver {
            let in_use = self.allot().saturating_sub(self.fifo_bytes);
            in_use.max(live).max(1).saturating_add(1)
        } else {
            live.max(1)
        }
    }

    /// Whether it needs cores it gave back: an empty FIFO (a test's too: its compile takes tokens), or,
    /// for a script or a test, whose threads take none, more live CPU than it holds.
    fn needs_back(&self) -> bool {
        let over = !self.spec.lends() && self.pgid.is_some() && self.live.ceil() > f64::from(self.allot());
        self.given_back > 0 && (self.wants() || over)
    }

    /// Whether it may give cores back: started, not alone, not adopted, and in no loan.
    fn gives(&self) -> bool {
        self.pgid.is_some() && !self.spec.alone && !self.adopted && !self.lending() && !self.borrowing()
    }

    /// An empty FIFO: the build wants tokens, so it claims its allot, lends nothing and is repaid first.
    fn wants(&self) -> bool {
        self.spec.jobserver && self.pgid.is_some() && self.fifo_bytes == 0
    }

    /// The claim rule:
    ///
    /// ```text
    /// claim(g) = g.allot                                if a test, alone, younger than 3 s, not a jobserver grant, adopted, or its FIFO is empty
    ///          = max(g.tokens_in_use, ceil(g.live) + 1) otherwise
    /// ```
    pub fn claim(&self, now: Instant, cfg: &Config) -> u32 {
        let allot = self.allot();
        let since = self.grew.map_or(self.granted_at, |t| t.max(self.granted_at));
        let young = now.saturating_duration_since(since) < cfg.young;
        if !self.spec.jobserver || self.spec.kind == Kind::Test || self.spec.alone || young || self.adopted || self.wants() {
            return allot;
        }
        let in_use = allot.saturating_sub(1).saturating_sub(self.fifo_bytes);
        // Live CPU is a few cores at most: the cast can't truncate.
        #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a small non-negative core count")]
        let live = self.live.max(0.0).ceil() as u32;
        in_use.max(live.saturating_add(1))
    }

    /// Bytes it can lend now: all but one spare byte of its FIFO, if it may lend at all.
    fn lendable(&self, now: Instant, cfg: &Config) -> u32 {
        let quiet = self.last_repaid.is_none_or(|t| now.saturating_duration_since(t) >= cfg.repay_quiet);
        let old = now.saturating_duration_since(self.granted_at) >= cfg.young;
        if self.spec.lends() && !self.adopted && self.pgid.is_some() && !self.borrowing() && quiet && old {
            self.fifo_bytes.saturating_sub(1)
        } else {
            0
        }
    }

    /// Whether it may borrow with `allot` tokens: a lending kind, history, and an estimated time at
    /// that allot within the setting, so that a lender's wait for its tokens is bounded.
    fn may_borrow(&self, allot: u32, cfg: &Config) -> bool {
        may_borrow(&self.spec, allot, cfg) && !self.adopted && !self.lending()
    }
}

fn may_borrow(spec: &Spec, allot: u32, cfg: &Config) -> bool {
    spec.lends() && spec.est.is_some_and(|e| e.at(allot) <= cfg.borrow_max_s)
}

/// Who holds tokens: the pool or a grant.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub enum Holder {
    Pool,
    Grant(GrantId),
}

/// Why tokens move.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Why {
    Lend,
    Repay,
    End,
    /// From the pool to a grant that started short, or that needs what it gave back: the daemon
    /// writes the bytes.
    Grow,
    /// From a grant that doesn't use them to the pool: the daemon takes the bytes out of its FIFO. A
    /// grant without one keeps its threads, which it was told of at its start; only the count moves.
    GiveBack,
}

/// A proposed move of `n` tokens. The daemon reads up to `n` bytes from `from`'s FIFO without
/// blocking, writes what it read into `to`'s, and reports the count to [`State::apply_move`]. An
/// `End` move is already applied: the group is empty, so the ledger credits its own count.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TokenMove {
    pub from: Holder,
    pub to: Holder,
    pub n: u32,
    pub why: Why,
}

/// A proposed grant: `from_pool` of the pool's tokens and `loans` read from lenders' FIFOs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Grant {
    pub waiter: GrantId,
    pub from_pool: u32,
    pub loans: Vec<(GrantId, u32)>,
    /// The fewest tokens it starts with: the waiter's `cores_min`, less for an overdue one that
    /// starts with what there is.
    pub cores_min: u32,
    /// [`Held::short`].
    pub short: bool,
}

/// What one sample found, for [`State::observe`].
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Observation {
    /// Busy cores host-wide.
    pub host_busy: f64,
    /// The 1-minute load average; `None` when it could not be read.
    pub load1: Option<f64>,
    /// Memory that can be handed out without swapping, in MB; `None` when it could not be read:
    /// unknown, not zero, and admission then goes on CPU alone (section 4, Admission).
    pub mem_available_mb: Option<u64>,
    /// Free and total bytes per volume.
    pub disk: BTreeMap<String, (u64, u64)>,
    pub grants: BTreeMap<GrantId, GrantObservation>,
}

/// What one sample found of one grant.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct GrantObservation {
    pub group_alive: bool,
    /// [`Held::live`].
    pub live: f64,
    /// [`Held::ended`].
    pub ended: f64,
    pub rss_mb: u64,
    /// Bytes in its FIFO, read without blocking; `None` for a grant without one.
    pub fifo_bytes: Option<u32>,
}

/// Why a grant could not be made from what was actually read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Shortfall {
    /// Moves that put the bytes read back where they came from.
    pub put_back: Vec<TokenMove>,
}

/// A grant [`State::apply_grant`] made, and the bytes read beyond what it asked, to write back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Made {
    pub id: GrantId,
    /// Bytes read from a lender beyond what the grant asked of it: written back into its FIFO.
    pub put_back: Vec<TokenMove>,
}

/// An `adopt` the state recorded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Adopted {
    pub id: GrantId,
    /// The cores it holds: fewer than asked when the pool had fewer, which the daemon logs, and one
    /// at least.
    pub cores: u32,
    /// The same adopt again (a retry after a dropped connection): nothing changed.
    pub again: bool,
}

/// Why an `adopt` was refused. Nothing changed; the build runs on, and its CPU counts as external load.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AdoptRefused {
    #[error("grant {0} is this daemon's own: only an earlier daemon's grant is adopted")]
    ThisBoot(GrantId),
    #[error("grant {0} is already held, with another process group")]
    IdHeld(GrantId),
    #[error("process group {pgid} is already held by grant {by}")]
    GroupHeld { pgid: u32, by: GrantId },
}

/// The outcome of `cancel` for one grant or waiter.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Cancelled {
    /// A waiter, or a grant not yet started: removed.
    Removed(GrantId),
    /// A grant whose command runs: the daemon never kills.
    Running(GrantId),
}

/// The host's cores at one sample.
#[derive(Debug, Clone, Copy)]
struct HostSample {
    at: Instant,
    /// Busy cores less [`Held::live`] of the grants: what `E` averages.
    external: f64,
    /// Busy cores less [`Held::used`] of the grants.
    outside: f64,
    busy: f64,
}

/// The scheduler's whole state. In memory only (section 5).
#[derive(Debug, Clone)]
pub struct State {
    pub cfg: Config,
    boot: String,
    next_seq: u64,
    pool: u32,
    /// Tokens adopted grants hold beyond the budget. Tokens that come back end these first, so the
    /// pool is empty while there are any.
    over: u32,
    grants: BTreeMap<GrantId, Held>,
    /// In arrival order.
    waiters: Vec<Waiter>,
    /// The host's busy cores, and those beside the grants, at each sample of the window.
    e_samples: VecDeque<HostSample>,
    /// A full window was seen since this daemon started.
    e_ready: bool,
    first_sample: Option<Instant>,
    /// The first sample taken since the last grant ended; `None` while one is held.
    quiet_since: Option<Instant>,
    /// The 1-minute load at the last sample, and whether it is over [`Config::crowded_load`].
    load1: Option<f64>,
    overloaded: bool,
    /// Since when a build has waited while the grants used little of what was busy.
    squeezed_since: Option<Instant>,
    crowded: bool,
    last_start: Option<Instant>,
    mem_available_mb: Option<u64>,
    /// Who holds the most memory, for the reasons alone: no rule reads it.
    mem_holders: Vec<MemHolder>,
    /// RSS of the grants freed since the last sample: it has left the grants but the sample's
    /// `available` doesn't have it back yet, so it still counts in `mem_room` until the next one.
    freed_rss_mb: u64,
    disk: BTreeMap<String, (u64, u64)>,
}

fn sub_f(a: f64, b: f64) -> f64 {
    (a - b).max(0.0)
}

impl State {
    /// A daemon's state at its start. `boot` prefixes every id it gives.
    pub fn new(cfg: Config, boot: impl Into<String>) -> Self {
        let pool = cfg.budget();
        State {
            cfg,
            boot: boot.into(),
            next_seq: 0,
            pool,
            over: 0,
            grants: BTreeMap::new(),
            waiters: Vec::new(),
            e_samples: VecDeque::new(),
            e_ready: false,
            first_sample: None,
            quiet_since: None,
            load1: None,
            overloaded: false,
            squeezed_since: None,
            crowded: false,
            last_start: None,
            mem_available_mb: None,
            mem_holders: Vec::new(),
            freed_rss_mb: 0,
            disk: BTreeMap::new(),
        }
    }

    /// The boot id every id of this state starts with.
    pub fn boot(&self) -> &str {
        &self.boot
    }

    /// Tokens no grant holds.
    pub fn pool(&self) -> u32 {
        self.pool
    }

    /// Tokens held beyond the budget, by builds adopted when none was free: the grants' tokens and the
    /// pool sum to the budget and these.
    pub fn over(&self) -> u32 {
        self.over
    }

    /// `n` tokens come back: those held beyond the budget are gone first, the rest goes to the pool.
    fn put(&mut self, n: u32) {
        let ends = n.min(self.over);
        self.over = self.over.saturating_sub(ends);
        self.pool = self.pool.saturating_add(n.saturating_sub(ends));
    }

    pub fn grants(&self) -> impl Iterator<Item = &Held> {
        self.grants.values()
    }

    pub fn grant(&self, id: &GrantId) -> Option<&Held> {
        self.grants.get(id)
    }

    pub fn waiters(&self) -> &[Waiter] {
        &self.waiters
    }

    /// Whether starts and loans are halted ([`Config::halt`]).
    pub fn halted(&self) -> bool {
        self.cfg.halt && self.overloaded
    }

    /// Whether programs the daemon doesn't schedule crowd the host, for a warning: the 1-minute load
    /// is over [`Config::crowded_load`], or builds waited for [`Config::crowded_after`] while the
    /// grants used under a quarter of the busy cores, those being at least half the host's.
    pub fn crowded(&self) -> bool {
        self.crowded
    }

    /// Cores the grants' commands were told of, all together.
    pub fn granted(&self) -> u32 {
        self.grants.values().map(|g| g.jobs(&self.cfg)).sum()
    }

    /// Cores the grants used at the last sample. It reads low for a build in its last second, and where
    /// a process ended that no one waited for.
    pub fn used(&self) -> f64 {
        self.grants.values().map(Held::used).sum()
    }

    /// The grants that use far more cores than they were told of, with both ([`Held::over`]), for a
    /// warning: nothing is held back or stopped for it.
    pub fn over_grants(&self, now: Instant) -> impl Iterator<Item = (&Held, (f64, f64))> {
        self.grants.values().filter_map(move |g| Some((g, g.over(now, &self.cfg)?)))
    }

    /// The mean of `f` over the window; `None` before any sample.
    fn mean(&self, f: fn(&HostSample) -> f64) -> Option<f64> {
        (!self.e_samples.is_empty()).then(|| self.e_samples.iter().map(f).sum::<f64>() / self.e_samples.len() as f64)
    }

    fn new_id(&mut self) -> GrantId {
        self.next_seq = self.next_seq.saturating_add(1);
        GrantId::new(self.boot.clone(), self.next_seq)
    }

    /// External load `E`, averaged over the window; 0 before any sample. It holds what the grants' ended
    /// processes used too ([`Held::ended`]): `free` takes a grant for the cores it claims, so without them a
    /// grant that uses more than that would leave room that isn't there. [`State::outside`] is without.
    pub fn external(&self) -> f64 {
        self.mean(|s| s.external).unwrap_or(0.0)
    }

    /// Cores other programs keep busy, averaged over the window; 0 before any sample.
    pub fn outside(&self) -> f64 {
        self.mean(|s| s.outside).unwrap_or(0.0)
    }

    /// Host-wide busy cores, averaged over the window; `None` before any sample.
    pub fn host_busy(&self) -> Option<f64> {
        self.mean(|s| s.busy)
    }

    /// Available memory at the last sample, in MB; `None` when unknown or before any sample.
    pub fn mem_available_mb(&self) -> Option<u64> {
        self.mem_available_mb
    }

    /// The processes that hold the most memory, as last set; empty when no process table was read.
    pub fn mem_holders(&self) -> &[MemHolder] {
        &self.mem_holders
    }

    /// Sets who the reasons of waiters that memory holds name (waaagh#885).
    pub fn set_mem_holders(&mut self, holders: Vec<MemHolder>) {
        self.mem_holders = holders;
    }

    /// `; most held by e2e (pid 13, 40000 MB), ...`, or nothing where no one is known.
    fn held_by(&self) -> String {
        let who: Vec<String> = self.mem_holders.iter().map(|h| format!("{} (pid {}, {} MB)", h.command, h.pid, h.rss_mb)).collect();
        if who.is_empty() { String::new() } else { format!("; most held by {}", who.join(", ")) }
    }

    /// A request: a new waiter at the back, or, when a disconnected waiter of the same `(lane, key)`
    /// is within its grace, that waiter again with its place. Returns its id.
    pub fn request(&mut self, spec: Spec, now: Instant) -> GrantId {
        self.expire(now);
        if let Some(w) = self.waiters.iter_mut().find(|w| w.left_at.is_some() && w.spec.lane == spec.lane && w.spec.key == spec.key) {
            w.left_at = None;
            w.spec = spec;
            return w.id.clone();
        }
        let id = self.new_id();
        self.waiters.push(Waiter { id: id.clone(), spec, arrival: now, left_at: None, mem_passed: 0, past_since: None });
        id
    }

    /// A build still running under an earlier daemon's grant, whose group the daemon found alive:
    /// held with its full `cores` (at most the pool's), without loans, until it ends.
    ///
    /// Idempotent: the same adopt again (same id, same group), as a wrapper retrying on a dropped
    /// connection sends, answers the grant already held and takes nothing. An id this daemon gave, an
    /// id held with another group, or a group another grant holds is refused, so no token is taken
    /// twice or lost with an overwritten grant. A build that finds the pool empty holds one token over
    /// the budget: after cores were given back, the builds ask for more than there is, and one not
    /// adopted would have neither its memory nor its FIFO kept.
    pub fn adopt(&mut self, spec: Spec, adopt: &Adopt, now: Instant) -> Result<Adopted, AdoptRefused> {
        if let Some(g) = self.grants.get(&adopt.id) {
            return if g.adopted && g.pgid == Some(adopt.pgid) {
                Ok(Adopted { id: g.id.clone(), cores: g.cores, again: true })
            } else {
                Err(AdoptRefused::IdHeld(adopt.id.clone()))
            };
        }
        if adopt.id.boot == self.boot {
            return Err(AdoptRefused::ThisBoot(adopt.id.clone()));
        }
        if let Some(g) = self.grants.values().find(|g| g.pgid == Some(adopt.pgid)) {
            return Err(AdoptRefused::GroupHeld { pgid: adopt.pgid, by: g.id.clone() });
        }
        let cores = adopt.cores.min(self.pool).max(1);
        self.over = self.over.saturating_add(cores.saturating_sub(self.pool));
        self.pool = self.pool.saturating_sub(cores);
        let held = Held {
            id: adopt.id.clone(),
            spec,
            // Old enough to be judged by its use, though it claims its full cores anyway.
            granted_at: now.checked_sub(self.cfg.young).unwrap_or(now),
            cores,
            lent: BTreeMap::new(),
            borrowed: BTreeMap::new(),
            pgid: Some(adopt.pgid),
            connected: true,
            adopted: true,
            fifo_bytes: 0,
            live: 0.0,
            ended: 0.0,
            rss_mb: 0,
            group_alive: true,
            last_repaid: None,
            short: false,
            grew: None,
            given_back: 0,
            idle: None,
            recent: VecDeque::new(),
        };
        self.grants.insert(adopt.id.clone(), held);
        self.quiet_since = None;
        Ok(Adopted { id: adopt.id.clone(), cores, again: false })
    }

    /// `start {id, pgid}`: the wrapper started the command in its own group.
    pub fn start(&mut self, id: &GrantId, pgid: u32) -> bool {
        match self.grants.get_mut(id) {
            Some(g) => {
                g.pgid = Some(pgid);
                g.group_alive = true;
                true
            }
            None => false,
        }
    }

    /// `end {id}`: frees the grant even if processes remain in its group (the daemon never kills).
    pub fn end(&mut self, id: &GrantId) -> Vec<TokenMove> {
        self.free(id)
    }

    /// A connection closed. A waiter keeps its place for the grace; a started grant is freed once its
    /// group is empty; a grant not started is freed now.
    pub fn disconnect(&mut self, id: &GrantId, now: Instant) -> Vec<TokenMove> {
        if let Some(w) = self.waiters.iter_mut().find(|w| &w.id == id) {
            w.left_at.get_or_insert(now);
            return Vec::new();
        }
        match self.grants.get_mut(id) {
            Some(g) if g.pgid.is_some() => {
                g.connected = false;
                Vec::new()
            }
            Some(_) => self.free(id),
            None => Vec::new(),
        }
    }

    /// Another memory peak for a waiter or a grant, when what it was learned from is forgotten.
    pub fn set_peak(&mut self, id: &GrantId, peak_mb: u64, learned: bool) {
        let grant = self.grants.get_mut(id).map(|g| &mut g.spec);
        if let Some(s) = grant.or_else(|| self.waiters.iter_mut().find(|w| &w.id == id).map(|w| &mut w.spec)) {
            (s.peak_mb, s.learned_peak) = (peak_mb, learned);
        }
    }

    /// `cancel`: waiters and grants not started are removed; a running grant answers `Running`.
    pub fn cancel(&mut self, id: Option<&GrantId>, lane: Option<&str>) -> (Vec<Cancelled>, Vec<TokenMove>) {
        let hit = |gid: &GrantId, l: &str| id.is_some_and(|i| i == gid) || lane.is_some_and(|x| x == l);
        let mut out = Vec::new();
        self.waiters.retain(|w| {
            let h = hit(&w.id, &w.spec.lane);
            if h {
                out.push(Cancelled::Removed(w.id.clone()));
            }
            !h
        });
        let mut moves = Vec::new();
        let ids: Vec<GrantId> = self.grants.values().filter(|g| hit(&g.id, &g.spec.lane)).map(|g| g.id.clone()).collect();
        for gid in ids {
            if self.grants.get(&gid).is_some_and(|g| g.pgid.is_some()) {
                out.push(Cancelled::Running(gid));
            } else {
                moves.extend(self.free(&gid));
                out.push(Cancelled::Removed(gid));
            }
        }
        (out, moves)
    }

    /// Records one sample: external load, whether the host is crowded, memory, disk, and each grant's group, live CPU,
    /// RSS and FIFO bytes.
    pub fn observe(&mut self, now: Instant, obs: &Observation) {
        let first = *self.first_sample.get_or_insert(now);
        if self.grants.is_empty() {
            self.quiet_since.get_or_insert(now);
        }
        self.observe_grants(obs);
        self.observe_idle(now);
        for g in self.grants.values_mut() {
            g.remember(now, &self.cfg);
        }
        let live: f64 = self.grants.values().map(|g| g.live).sum();
        let used = self.used();
        self.e_samples.push_back(HostSample {
            at: now,
            external: sub_f(obs.host_busy, live),
            outside: sub_f(obs.host_busy, used),
            busy: obs.host_busy.max(0.0),
        });
        while self.e_samples.front().is_some_and(|s| now.saturating_duration_since(s.at) >= self.cfg.e_window) {
            self.e_samples.pop_front();
        }
        if now.saturating_duration_since(first) >= self.cfg.e_window {
            self.e_ready = true;
        }
        self.observe_crowd(now, obs, used);
        self.observe_memory(obs);
    }

    fn observe_crowd(&mut self, now: Instant, obs: &Observation, used: f64) {
        self.load1 = obs.load1;
        let c = f64::from(self.cfg.cpus);
        let most = self.cfg.crowded_load * c;
        self.overloaded = obs.load1.is_some_and(|l| l > if self.overloaded { 0.8 * most } else { most });
        let waiting = self.waiters.iter().any(|w| w.left_at.is_none());
        if waiting && obs.host_busy >= c / 2.0 && used < obs.host_busy / 4.0 {
            self.squeezed_since.get_or_insert(now);
        } else {
            self.squeezed_since = None;
        }
        let squeezed = self.squeezed_since.is_some_and(|t| now.saturating_duration_since(t) >= self.cfg.crowded_after);
        self.crowded = self.overloaded || squeezed;
    }

    /// The sample when the host's busy cores could not be read (waaagh#853): memory, disk and each
    /// grant's group, live CPU, RSS and FIFO bytes are recorded, and `freed_rss_mb` reset, as in
    /// `observe`; `E` and the halt take no sample, so they keep their last values.
    pub fn observe_without_busy(&mut self, obs: &Observation) {
        self.observe_grants(obs);
        self.observe_memory(obs);
    }

    /// Tracks since when each grant needs fewer cores than it holds. A young one is still starting.
    fn observe_idle(&mut self, now: Instant) {
        let young = self.cfg.young;
        for g in self.grants.values_mut() {
            let need = g.need();
            g.idle = if need >= g.allot() || now.saturating_duration_since(g.granted_at) < young {
                None
            } else {
                g.idle.map_or(Some((now, need)), |(since, most)| Some((since, most.max(need))))
            };
        }
    }

    fn observe_grants(&mut self, obs: &Observation) {
        for (id, o) in &obs.grants {
            if let Some(g) = self.grants.get_mut(id) {
                g.group_alive = o.group_alive;
                g.live = o.live.max(0.0);
                g.ended = o.ended.max(0.0);
                g.rss_mb = o.rss_mb;
                if let Some(b) = o.fifo_bytes {
                    g.fifo_bytes = b;
                }
            }
        }
    }

    /// The sample's memory and disk replace the last; its RSS of each grant now counts the ended ones.
    fn observe_memory(&mut self, obs: &Observation) {
        self.mem_available_mb = obs.mem_available_mb;
        self.freed_rss_mb = 0;
        self.disk.clone_from(&obs.disk);
    }

    fn expire(&mut self, now: Instant) {
        let grace = self.cfg.grace;
        self.waiters.retain(|w| w.left_at.is_none_or(|t| now.saturating_duration_since(t) < grace));
    }

    /// Frees each grant whose connection is closed and whose group the last sample found empty,
    /// withdraws grants not started within 30 s, and drops waiters past their grace.
    pub fn tick(&mut self, now: Instant) -> Vec<TokenMove> {
        self.expire(now);
        let unstarted = self.cfg.unstarted;
        let done: Vec<GrantId> = self
            .grants
            .values()
            .filter(|g| {
                let gone = g.pgid.is_some() && !g.connected && !g.group_alive;
                let stale = g.pgid.is_none() && now.saturating_duration_since(g.granted_at) >= unstarted;
                gone || stale
            })
            .map(|g| g.id.clone())
            .collect();
        done.iter().flat_map(|id| self.free(id)).collect()
    }

    /// Frees a grant. Its own tokens go to the pool; each loan it holds goes back to its lender if
    /// that lender lives, else to the pool. Its own loans to live borrowers stay with them.
    fn free(&mut self, id: &GrantId) -> Vec<TokenMove> {
        let Some(g) = self.grants.remove(id) else { return Vec::new() };
        self.freed_rss_mb = self.freed_rss_mb.saturating_add(g.rss_mb);
        let from = Holder::Grant(id.clone());
        let lent: u32 = g.lent.values().sum();
        let own = g.cores.saturating_sub(lent);
        let mut moves = Vec::new();
        self.put(own);
        if own > 0 {
            moves.push(TokenMove { from: from.clone(), to: Holder::Pool, n: own, why: Why::End });
        }
        for (lender, n) in g.borrowed.into_iter().filter(|(_, n)| *n > 0) {
            if let Some(l) = self.grants.get_mut(&lender) {
                l.lent.remove(id);
                l.fifo_bytes = l.fifo_bytes.saturating_add(n);
                moves.push(TokenMove { from: from.clone(), to: Holder::Grant(lender), n, why: Why::End });
            } else {
                self.put(n);
                moves.push(TokenMove { from: from.clone(), to: Holder::Pool, n, why: Why::End });
            }
        }
        moves
    }

    /// Records a lend or repay move that moved `actual` bytes (at most the move's `n`).
    pub fn apply_move(&mut self, m: &TokenMove, actual: u32, now: Instant) {
        let n = actual.min(m.n);
        if let (Holder::Grant(from), Holder::Pool, Why::GiveBack) = (&m.from, &m.to, m.why) {
            if let Some(g) = self.grants.get_mut(from) {
                let n = n.min(g.cores.saturating_sub(1));
                g.cores = g.cores.saturating_sub(n);
                g.fifo_bytes = g.fifo_bytes.saturating_sub(n);
                g.given_back = g.given_back.saturating_add(n);
                g.idle = None;
                self.put(n);
            }
            return;
        }
        if let (Holder::Pool, Holder::Grant(to), Why::Grow) = (&m.from, &m.to, m.why) {
            let n = n.min(self.pool);
            if let Some(g) = self.grants.get_mut(to).filter(|_| n > 0) {
                self.pool = self.pool.saturating_sub(n);
                g.cores = g.cores.saturating_add(n);
                g.fifo_bytes = g.fifo_bytes.saturating_add(n);
                g.grew = Some(now);
                g.given_back = g.given_back.saturating_sub(n);
                g.idle = None;
            }
            return;
        }
        let (Holder::Grant(from), Holder::Grant(to)) = (&m.from, &m.to) else { return };
        if n == 0 || !self.grants.contains_key(from) || !self.grants.contains_key(to) {
            return;
        }
        match m.why {
            Why::Lend => {
                if let Some(l) = self.grants.get_mut(from) {
                    *l.lent.entry(to.clone()).or_default() += n;
                    l.fifo_bytes = l.fifo_bytes.saturating_sub(n);
                }
                if let Some(b) = self.grants.get_mut(to) {
                    *b.borrowed.entry(from.clone()).or_default() += n;
                    b.fifo_bytes = b.fifo_bytes.saturating_add(n);
                }
            }
            Why::Repay => {
                if let Some(b) = self.grants.get_mut(from) {
                    let owed = b.borrowed.entry(to.clone()).or_default();
                    *owed = owed.saturating_sub(n);
                    if *owed == 0 {
                        b.borrowed.remove(to);
                    }
                    b.fifo_bytes = b.fifo_bytes.saturating_sub(n);
                }
                if let Some(l) = self.grants.get_mut(to) {
                    let out = l.lent.entry(from.clone()).or_default();
                    *out = out.saturating_sub(n);
                    if *out == 0 {
                        l.lent.remove(from);
                    }
                    l.fifo_bytes = l.fifo_bytes.saturating_add(n);
                    l.last_repaid = Some(now);
                }
            }
            Why::End | Why::Grow | Why::GiveBack => {}
        }
    }

    /// Makes `g` a grant with the pool's tokens and the bytes actually read from each lender (`read`).
    /// Bytes read beyond what `g.loans` asked of a lender are not lent: [`Made::put_back`] writes them
    /// back. Fewer than `g.cores_min` in all: nothing is granted, and the moves that write
    /// the read bytes back are returned.
    pub fn apply_grant(&mut self, g: &Grant, read: &[(GrantId, u32)], now: Instant) -> Result<Made, Shortfall> {
        let Some(pos) = self.waiters.iter().position(|w| w.id == g.waiter) else {
            return Err(Shortfall { put_back: put_back(read) });
        };
        let mut asked: BTreeMap<&GrantId, u32> = BTreeMap::new();
        for (l, n) in &g.loans {
            let a = asked.entry(l).or_default();
            *a = a.saturating_add(*n);
        }
        let mut loans: Vec<(GrantId, u32)> = Vec::new();
        let mut excess: Vec<(GrantId, u32)> = Vec::new();
        for (l, n) in read.iter().filter(|(l, n)| *n > 0 && self.grants.contains_key(l)) {
            let left = asked.get(l).copied().unwrap_or(0);
            let keep = (*n).min(left);
            asked.insert(l, left.saturating_sub(keep));
            if keep > 0 {
                loans.push((l.clone(), keep));
            }
            if *n > keep {
                excess.push((l.clone(), n.saturating_sub(keep)));
            }
        }
        let from_pool = g.from_pool.min(self.pool);
        let total = from_pool.saturating_add(loans.iter().map(|(_, n)| n).sum());
        if total < g.cores_min.max(1) {
            return Err(Shortfall { put_back: put_back(read) });
        }
        let w = self.waiters.remove(pos);
        // Every waiter memory holds has now been passed once more, whatever its place in the order,
        // unless this one was itself past the bound: [`admit`] then let only what it
        // could start beside start.
        if let Some(mem_free) = self.mem_free_mb()
            && w.mem_passed < self.cfg.mem_pass_max
        {
            for o in self.waiters.iter_mut().filter(|o| o.left_at.is_none() && mem_free < i128::from(o.spec.peak_mb)) {
                o.mem_passed = o.mem_passed.saturating_add(1);
                if o.mem_passed >= self.cfg.mem_pass_max {
                    o.past_since.get_or_insert(now);
                }
            }
        }
        self.pool = self.pool.saturating_sub(from_pool);
        let mut borrowed: BTreeMap<GrantId, u32> = BTreeMap::new();
        for (l, n) in loans {
            if let Some(lender) = self.grants.get_mut(&l) {
                *lender.lent.entry(w.id.clone()).or_default() += n;
                lender.fifo_bytes = lender.fifo_bytes.saturating_sub(n);
            }
            *borrowed.entry(l).or_default() += n;
        }
        let held = Held {
            id: w.id.clone(),
            spec: w.spec,
            granted_at: now,
            cores: from_pool,
            lent: BTreeMap::new(),
            borrowed,
            pgid: None,
            connected: true,
            adopted: false,
            fifo_bytes: 0,
            live: 0.0,
            ended: 0.0,
            rss_mb: 0,
            group_alive: false,
            last_repaid: None,
            short: g.short,
            grew: None,
            given_back: 0,
            idle: None,
            recent: VecDeque::new(),
        };
        let bytes = held.jobs(&self.cfg).saturating_sub(1);
        self.grants.insert(w.id.clone(), Held { fifo_bytes: bytes, ..held });
        self.last_start = Some(now);
        self.quiet_since = None;
        Ok(Made { id: w.id, put_back: put_back(&excess) })
    }

    /// `status` and `queue` entries: every grant, then every waiter in queue order.
    pub fn entries(&self, now: Instant) -> Vec<Entry> {
        let (_, reasons) = admit_explained(self, now);
        let mut out: Vec<Entry> = self
            .grants
            .values()
            .map(|g| Entry {
                id: g.id.clone(),
                lane: g.spec.lane.clone(),
                state: if g.pgid.is_some() { "running" } else { "granted" }.to_owned(),
                cores: g.jobs(&self.cfg),
                used: Some(g.used()),
                position: None,
                reason: None,
            })
            .collect();
        for (i, w) in self.order(now).iter().enumerate() {
            out.push(Entry {
                id: w.id.clone(),
                lane: w.spec.lane.clone(),
                state: if w.left_at.is_some() { "disconnected" } else { "waiting" }.to_owned(),
                cores: 0,
                used: None,
                position: u32::try_from(i.saturating_add(1)).ok(),
                reason: reasons.get(&w.id).cloned(),
            });
        }
        out
    }

    /// Whether `w` has waited [`Config::overdue`]. A waiter that comes back within its grace keeps its
    /// arrival, so a wait cut into several counts whole.
    fn overdue(&self, w: &Waiter, now: Instant) -> bool {
        now.saturating_duration_since(w.arrival) >= self.cfg.overdue
    }

    /// The waiters in admission order: by priority; within one, the overdue by arrival, then the rest
    /// by `(est_time ascending, arrival)`.
    fn order(&self, now: Instant) -> Vec<&Waiter> {
        let time = |w: &Waiter| if self.overdue(w, now) { 0.0 } else { w.spec.est_time(w.spec.cores_max.min(self.cfg.cpus)) };
        let mut v: Vec<&Waiter> = self.waiters.iter().collect();
        v.sort_by(|x, y| {
            x.spec
                .priority
                .cmp(&y.spec.priority)
                .then(self.overdue(y, now).cmp(&self.overdue(x, now)))
                .then(time(x).total_cmp(&time(y)))
                .then(x.arrival.cmp(&y.arrival))
                .then(x.id.cmp(&y.id))
        });
        v
    }

    fn disk_ok(&self, spec: &Spec) -> bool {
        let Some((free, total)) = spec.volume.as_ref().and_then(|v| self.disk.get(v)) else { return true };
        let floor = self.cfg.disk_floor_bytes.max(total / 100 * self.cfg.disk_floor_share);
        *free >= floor
    }

    /// `free = B − E − Σ claim(g)`, in whole cores, at least 0.
    pub fn free_cores(&self, now: Instant) -> u32 {
        let claims: u32 = self.grants.values().map(|g| g.claim(now, &self.cfg)).sum();
        let room = sub_f(f64::from(self.cfg.budget()), self.external()).floor();
        #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "0 ≤ room ≤ B, a u32")]
        let room = room as u32;
        room.saturating_sub(claims)
    }

    /// `mem_free = available − Σ max(0, g.peak − g.rss) − floor_mem`; `None` while available
    /// memory is unknown.
    fn mem_free_mb(&self) -> Option<i128> {
        let available = self.mem_available_mb?;
        let held: u64 = self.grants.values().map(|g| g.spec.peak_mb.saturating_sub(g.rss_mb)).sum();
        Some(i128::from(available) - i128::from(held) - i128::from(self.cfg.floor_mem_mb))
    }

    /// Whether every sample of `E`'s window was taken with no grant held, so `E` is outside load
    /// alone. While one runs, the CPU of its processes that the sampler misses reads as outside load.
    fn quiet(&self) -> bool {
        self.quiet_since.is_some_and(|q| self.e_samples.front().is_some_and(|s| s.at > q))
    }

    /// `mem_room = min(available + Σ g.rss + freed, total) − floor_mem`: what `mem_free` would be once every
    /// grant ended, its reservation and its resident memory back. `freed` is the last sampled RSS of
    /// grants freed since that sample (an `end`, a cancel, a withdrawal): the daemon admits at once
    /// on each, and without it the room would shrink until the next sample shows that memory back
    /// (waaagh#852). It can still read high: a page that several processes share is in the RSS of each,
    /// and one of a mapped file is in `available` too. The host's memory caps it (waaagh#880): without
    /// that, a build larger than the host was drained for, and those behind it lost their bound.
    /// `None` while available memory is unknown.
    fn mem_room_mb(&self) -> Option<i128> {
        let available = self.mem_available_mb?;
        let rss: u64 = self.grants.values().map(|g| g.rss_mb).sum::<u64>().saturating_add(self.freed_rss_mb);
        let all = available.saturating_add(rss).min(self.cfg.total_mem_mb.unwrap_or(u64::MAX));
        Some(i128::from(all) - i128::from(self.cfg.floor_mem_mb))
    }

    /// Whether `w` may start while the host drains for `d`: `d` could still start with `w` and every
    /// grant made since the drain began (`since`) running on, at their peaks and at the most cores
    /// they may hold, once the grants from before it have ended. So no build let in keeps `d` out.
    fn beside(&self, d: &Waiter, since: Instant, w: &Waiter) -> bool {
        if d.spec.alone || w.spec.alone || w.spec.shares(&d.spec) {
            return false;
        }
        let most = |s: &Spec| u64::from(s.cores_max.min(self.cfg.cpus));
        let stay = || self.grants.values().filter(|g| g.granted_at >= since);
        let mb: u64 = stay().map(|g| g.spec.peak_mb.max(g.rss_mb)).fold(d.spec.peak_mb.saturating_add(w.spec.peak_mb), u64::saturating_add);
        let cores: u64 = stay().map(|g| most(&g.spec).max(u64::from(g.allot()))).sum();
        let cores = cores.saturating_add(most(&w.spec)).saturating_add(u64::from(d.spec.cores_min));
        self.mem_room_mb().is_some_and(|r| r >= i128::from(mb)) && cores as f64 + self.external() <= f64::from(self.cfg.budget())
    }
}

/// `key` as one word of a shell, or `KEY` where it would make the message long.
fn quoted(key: &str) -> String {
    if key.len() > 200 { "KEY".to_owned() } else { format!("'{}'", key.trim().replace('\'', r"'\''")) }
}

/// The bytes read for a grant that wasn't made, written back to their lenders. The ledger never
/// recorded them, so there is nothing to apply.
fn put_back(read: &[(GrantId, u32)]) -> Vec<TokenMove> {
    read.iter()
        .filter(|(_, n)| *n > 0)
        .map(|(l, n)| TokenMove { from: Holder::Pool, to: Holder::Grant(l.clone()), n: *n, why: Why::Repay })
        .collect()
}

/// Which waiter starts now, with how many tokens from where (section 4, Admission):
///
/// ```text
/// order waiters by (priority, waited ≥ 5 min first by arrival, est_time(w) ascending, arrival)
/// past = waiters passed mem_pass_max (3) times while memory held them
/// d = first by arrival in past with mem_free < d.peak ≤ mem_room   # draining makes room for it
///     (none in the pauses between its drains: 5 min on, 5 off, 10 on, 10 off, …)
/// if no d: move the first by arrival in past with mem_free ≥ peak to the front
/// for w in order, `first` until one before w lacks only cores:
///   if d and w ≠ d and d could not start beside w: skip, reason "behind d"
///   if a grant is alone: stop
///   if w.alone: if any grants: draining = true; stop
///               else if E < 1: grant(w, B)
///               else if a grant ran in E's window: stop
///               else skip, and so every later one but those waiting ≥ 5 min
///   if w.serial_key or any of w.resources is held or reserved: skip
///                                      (and reserve them all if w has waited ≥ 5 min)
///   if not disk_ok(w): skip
///   if mem_free < w.peak: skip         (memory unknown: no memory check)
///   if grants and now − last_start < 0.5 s: stop
///   n = min(w.cores_max, free)         (no grants: free is at least 1 while E < B)
///   if first and w has waited ≥ 5 min:
///     if no grants: grant(w, max(n, 1)), halted or not
///     if B − E < w.cores_min: w.cores_min = 1 if it can grow, else ⌊B − E⌋
///   if n < w.cores_min (or fewer tokens can be had):
///     if w has waited ≥ 5 min, or is the head and has waited ≥ 60 s: stop
///     skip
///   grant(w, n)
/// ```
///
/// At most one grant: the next start is at least 0.5 s later. Disconnected waiters are passed over.
/// Nothing is admitted before a full window of external load since the daemon started, or while
/// starts are halted ([`Config::halt`], off by default).
pub fn admit(state: &State, now: Instant) -> Vec<Grant> {
    admit_explained(state, now).0
}

/// [`admit`], with one line for each waiter it passed over: why it waits.
pub fn admit_explained(state: &State, now: Instant) -> (Vec<Grant>, BTreeMap<GrantId, String>) {
    let (grants, why) = admit_reasoned(state, now);
    (grants, why.into_iter().map(|(id, r)| (id, r.text)).collect())
}

/// [`admit`], with the reason each waiter it passed over waits.
#[expect(clippy::too_many_lines, reason = "the doc's admission loop in one piece, to read against it")]
pub fn admit_reasoned(state: &State, now: Instant) -> (Vec<Grant>, BTreeMap<GrantId, Reason>) {
    let mut why = BTreeMap::new();
    let order: Vec<&Waiter> = state.order(now).into_iter().filter(|w| w.left_at.is_none()).collect();
    let mut say = |w: &Waiter, cause: Cause, text: String| {
        why.insert(w.id.clone(), Reason { cause, text });
    };
    if !state.e_ready {
        for &w in &order {
            say(w, Cause::Measuring, "the daemon is measuring external load (10 s after its start)".into());
        }
        return (Vec::new(), why);
    }
    let b = state.cfg.budget();
    let e = state.external();
    let free = match state.free_cores(now) {
        // `free` rounds `B − E` down, so on one core any outside load at all would hold every build.
        // A lone build's one core counts `E` in whole cores, as an alone run does (invariant 1).
        0 if state.grants.is_empty() && e < f64::from(b) => 1,
        n => n,
    };
    let mem_free = state.mem_free_mb();
    let alone_held = state.grants.values().any(|g| g.spec.alone);
    let held_keys: BTreeMap<&str, &GrantId> =
        state.grants.values().filter_map(|g| g.spec.serial_key.as_deref().map(|k| (k, &g.id))).collect();
    let held_res: BTreeSet<&str> = state.grants.values().flat_map(|g| g.spec.resources.iter().map(String::as_str)).collect();
    // The bound on memory passes (waaagh#852). `drain`: the first waiter past it that the end of the
    // running grants would make room for; until it fits, only what it can start beside starts, and in
    // the pauses between its drains anything (waaagh#871). One past it that fits already is tried
    // first. One that no end could make room for holds nothing up.
    let past = |w: &Waiter| w.mem_passed >= state.cfg.mem_pass_max;
    let fits = |w: &Waiter| mem_free.is_none_or(|m| m >= i128::from(w.spec.peak_mb));
    let room = state.mem_room_mb();
    let drain = order
        .iter()
        .copied()
        .filter(|w| past(w) && !fits(w) && room.is_some_and(|r| r >= i128::from(w.spec.peak_mb)))
        .min_by_key(|w| (w.arrival, &w.id));
    // Its pause is everyone's: another's drain in it would make one long drain of the two.
    let paused = drain.filter(|d| d.drain_since(now, &state.cfg).is_none()).map(|d| &d.id);
    let drain = drain.and_then(|d| Some((d, d.drain_since(now, &state.cfg)?)));
    let mut order = order;
    let first = order.iter().copied().filter(|w| past(w) && fits(w)).min_by_key(|w| (w.arrival, &w.id)).map(|w| w.id.clone());
    if drain.is_none()
        && let Some(i) = first.and_then(|f| order.iter().position(|w| w.id == f))
    {
        let f = order.remove(i);
        order.insert(0, f);
    }
    let head = order.first().map(|w| w.id.clone());
    // A waiting alone run is not passed by waiters that came after it: a shorter build sorts ahead
    // of it by `est_time`, and a stream of them would hold it off forever. Those already waiting
    // when it came may still go first; they are finitely many.
    let alone_first = order.iter().filter(|w| w.spec.alone).min_by_key(|w| (w.spec.priority, w.arrival)).copied();
    let gap = format!("one start per {} s", state.cfg.start_gap.as_secs_f64());
    let mut stop: Option<(Cause, String)> = None;
    // A waiter before this one lacks only cores, or waits for the halt: this one, overdue or not, may
    // not start on terms that one was refused, or a higher priority would wait for its whole run.
    let mut outranked = false;
    // The alone run that only outside load holds, judged with the host drained and quiet for a whole
    // window: then it doesn't hold an overdue build of its priority or a higher one.
    let mut alone_outside: Option<&Waiter> = None;
    // Serial keys and resources an overdue waiter needs while another of them is held: a build that
    // takes one of two would else keep it waiting for ever, a stream of them taking turns.
    let mut reserved: BTreeMap<(bool, &str), &GrantId> = BTreeMap::new();
    let mut out = Vec::new();
    for &w in &order {
        if let Some((cause, r)) = &stop {
            say(w, *cause, r.clone());
            continue;
        }
        let overdue = state.overdue(w, now);
        // With no grant, waiting for cores is waiting for programs the daemon knows nothing about,
        // which may never stop: an overdue build then starts anyway, one at a time.
        let regardless = overdue && !outranked && state.grants.is_empty();
        if state.halted() && !regardless {
            outranked = true;
            say(w, Cause::Halted, format!("1-minute load over {}: starts halted", state.cfg.crowded_load * f64::from(state.cfg.cpus)));
            continue;
        }
        if let Some((d, since)) = drain
            && d.id != w.id
            && !state.beside(d, since, w)
        {
            say(w, Cause::Memory, format!("behind {}, which memory holds and {} builds passed{}", d.id, d.mem_passed, state.held_by()));
            continue;
        }
        if alone_held {
            let held = "an alone run holds the host";
            stop = Some((Cause::Alone, held.into()));
            say(w, Cause::Alone, held.into());
            continue;
        }
        if w.spec.alone {
            // Every token, so outside load must be under one core: `⌊E⌋ + B ≤ B` (invariant 1).
            if !state.grants.is_empty() || state.pool < b {
                stop = Some((Cause::Alone, "alone run draining".into()));
                say(w, Cause::Alone, format!("alone run draining: {} grants left", state.grants.len()));
            } else if e >= state.cfg.alone_max_external && !state.quiet() {
                stop = Some((Cause::OutsideLoad, "behind an alone run waiting for a quiet host".into()));
                say(
                    w,
                    Cause::OutsideLoad,
                    format!("alone run waiting for outside load to be read with no build running ({e:.1} cores now)"),
                );
            } else if e >= state.cfg.alone_max_external {
                alone_outside = alone_outside.or(Some(w));
                say(
                    w,
                    Cause::OutsideLoad,
                    format!("alone run waiting for outside load under {} core ({e:.1} now)", state.cfg.alone_max_external),
                );
            } else {
                out.push(Grant { waiter: w.id.clone(), from_pool: b, loans: Vec::new(), cores_min: b, short: false });
                stop = Some((Cause::Alone, "behind an alone run".into()));
            }
            continue;
        }
        if let Some(a) = alone_outside
            && !(overdue && w.spec.priority <= a.spec.priority)
        {
            say(w, Cause::OutsideLoad, format!("behind alone run {}, which waits for outside load ({e:.1} cores now)", a.id));
            continue;
        }
        if let Some(a) = alone_first.filter(|_| alone_outside.is_none())
            && a.spec.priority <= w.spec.priority
            && w.arrival > a.arrival
        {
            say(w, Cause::Alone, format!("behind alone run {}, which came first", a.id));
            continue;
        }
        let needs = || {
            let key = w.spec.serial_key.iter().map(|k| (true, k.as_str()));
            key.chain(w.spec.resources.iter().map(|r| (false, r.as_str())))
        };
        let taken = if let Some(k) = w.spec.serial_key.as_deref()
            && let Some(g) = held_keys.get(k)
        {
            Some((Cause::Serial, format!("serial behind grant {g} on the same key")))
        } else if let Some(r) = w.spec.resources.iter().find(|r| held_res.contains(r.as_str())) {
            Some((Cause::Resource, format!("resource {r} held")))
        } else {
            needs().find_map(|n| {
                let cause = if n.0 { Cause::Serial } else { Cause::Resource };
                reserved.get(&n).map(|o| (cause, format!("behind {o}, which waited over 5 min and needs {}", n.1)))
            })
        };
        if let Some((cause, r)) = taken {
            if overdue {
                for n in needs() {
                    reserved.entry(n).or_insert(&w.id);
                }
            }
            say(w, cause, r);
            continue;
        }
        if !state.disk_ok(&w.spec) {
            say(w, Cause::Disk, "disk: below the free-space floor".into());
            continue;
        }
        if let Some(mem_free) = mem_free
            && !fits(w)
        {
            let from = if w.spec.learned_peak { " as its earlier runs did" } else { "" };
            let short = format!("memory: {} MB free beside the floor, needs {}{from}{}", mem_free.max(0), w.spec.peak_mb, state.held_by());
            let room = room.unwrap_or(0).max(0);
            if room < i128::from(w.spec.peak_mb) {
                let what = if w.spec.learned_peak {
                    format!("give --mem-peak-mb, or `waaagh build history forget {}`", quoted(&w.spec.key))
                } else {
                    "give a smaller --mem-peak-mb".to_owned()
                };
                say(
                    w,
                    Cause::Memory,
                    format!("{short}; with every running build ended {room} MB would be, so it holds nothing up; if it needs less: {what}"),
                );
            } else if drain.is_some_and(|(d, _)| d.id == w.id) {
                say(
                    w,
                    Cause::Memory,
                    format!(
                        "{short}; passed {} times, so until running builds free it, only builds start that leave it room",
                        w.mem_passed
                    ),
                );
            } else if paused == Some(&w.id) {
                say(
                    w,
                    Cause::Memory,
                    format!("{short}; passed {} times; what runs didn't end in time, so others start for a while", w.mem_passed),
                );
            } else {
                say(w, Cause::Memory, short);
            }
            continue;
        }
        if !state.grants.is_empty() && state.last_start.is_some_and(|t| now.saturating_duration_since(t) < state.cfg.start_gap) {
            stop = Some((Cause::StartGap, gap.clone()));
            say(w, Cause::StartGap, gap.clone());
            continue;
        }
        // What outside load leaves of the budget, were every grant to end.
        #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "0 ≤ B − E ≤ B, a u32")]
        let left = sub_f(f64::from(b), e).floor() as u32;
        let (free, cores_min) = if regardless {
            let free = free.max(1);
            (free, w.spec.cores_min.min(free))
        } else if overdue && !outranked && left < w.spec.cores_min {
            // Draining every grant wouldn't free its minimum: it starts beside them with what there
            // is and grows, or, unable to grow, with all that outside load leaves.
            (free, if w.spec.lends() { 1 } else { left.max(1) })
        } else {
            (free, w.spec.cores_min)
        };
        let n = w.spec.cores_max.min(state.cfg.cpus).min(free);
        let from_pool = n.min(state.pool);
        let mut loans = Vec::new();
        if from_pool < n && may_borrow(&w.spec, n, &state.cfg) {
            let mut need = n.saturating_sub(from_pool);
            for l in lenders(state, now) {
                if need == 0 {
                    break;
                }
                let k = l.lendable(now, &state.cfg).min(need);
                if k > 0 {
                    loans.push((l.id.clone(), k));
                    need = need.saturating_sub(k);
                }
            }
        }
        let got = from_pool.saturating_add(loans.iter().map(|(_, k)| k).sum());
        if n < cores_min || got < cores_min {
            let busy = b.saturating_sub(free);
            // Not only the head: an overdue one held by its serial key or memory comes first in the
            // order and reserves no cores, and the next one must not be passed meanwhile.
            let heads = head.as_ref() == Some(&w.id) && now.saturating_duration_since(w.arrival) >= state.cfg.head_reserve;
            outranked = true;
            if heads || overdue {
                stop = Some((Cause::Cores, format!("behind {}, which reserves freed cores ({busy} of {b} busy)", w.id)));
                say(w, Cause::Cores, format!("{busy} of {b} cores busy, needs {}; reserving freed cores", w.spec.cores_min));
                continue;
            }
            say(w, Cause::Cores, format!("{busy} of {b} cores busy, needs {}", w.spec.cores_min));
            continue;
        }
        let short = regardless || cores_min < w.spec.cores_min;
        out.push(Grant { waiter: w.id.clone(), from_pool, loans, cores_min, short });
        stop = Some((Cause::StartGap, gap.clone()));
    }
    (out, why)
}

/// Grants that may lend now, most idle bytes first.
fn lenders(state: &State, now: Instant) -> Vec<&Held> {
    let mut v: Vec<&Held> = state.grants.values().filter(|g| g.lendable(now, &state.cfg) > 0).collect();
    v.sort_by(|a, b| b.lendable(now, &state.cfg).cmp(&a.lendable(now, &state.cfg)).then(a.id.cmp(&b.id)));
    v
}

/// This tick's token moves (section 4, Lending): first every lender that wants its tokens (an empty
/// FIFO) is repaid from its borrowers' idle bytes; then, unless halted, each running grant that wants
/// tokens and may borrow takes lenders' idle bytes, all but one spare byte each, up to its `cores_max`.
/// Last, unless halted, a grant that started short ([`Held::short`]) and wants tokens grows from the
/// pool, as far as cores are free: to its `cores_max` while no one waits, else to its `cores_min`
/// unless one of a higher priority waits. One that gave cores back and needs them gets them the same
/// way, unless one of a higher priority could start with them now. And while someone waits, a grant
/// that has not needed all its cores for [`Config::idle_after`] gives back all but the most it needed
/// since.
pub fn rebalance(state: &State, now: Instant) -> Vec<TokenMove> {
    let cfg = &state.cfg;
    let mut moves = Vec::new();
    // Bytes this tick already plans to take from or give to each grant.
    let mut taken: BTreeMap<GrantId, u32> = BTreeMap::new();
    let mut given: BTreeSet<GrantId> = BTreeSet::new();
    for b in state.grants.values() {
        for (lid, &owed) in &b.borrowed {
            let Some(l) = state.grants.get(lid) else { continue };
            if owed == 0 || !l.wants() {
                continue;
            }
            let idle = b.fifo_bytes.saturating_sub(taken.get(&b.id).copied().unwrap_or(0));
            let n = owed.min(idle);
            if n > 0 {
                *taken.entry(b.id.clone()).or_default() += n;
                given.insert(lid.clone());
                moves.push(TokenMove { from: Holder::Grant(b.id.clone()), to: Holder::Grant(lid.clone()), n, why: Why::Repay });
            }
        }
    }
    if state.halted() {
        return moves;
    }
    let mut borrowers: Vec<&Held> = state
        .grants
        .values()
        .filter(|g| g.wants() && !given.contains(&g.id) && g.allot() < g.spec.cores_max && g.may_borrow(g.allot().saturating_add(1), cfg))
        .collect();
    borrowers.sort_by(|a, b| a.spec.priority.cmp(&b.spec.priority).then(a.id.cmp(&b.id)));
    for b in borrowers {
        let mut need = b.spec.cores_max.saturating_sub(b.allot());
        for l in lenders(state, now) {
            if need == 0 {
                break;
            }
            if l.id == b.id || given.contains(&l.id) {
                continue;
            }
            let left = l.lendable(now, cfg).saturating_sub(taken.get(&l.id).copied().unwrap_or(0));
            let n = left.min(need);
            if n > 0 {
                *taken.entry(l.id.clone()).or_default() += n;
                need = need.saturating_sub(n);
                moves.push(TokenMove { from: Holder::Grant(l.id.clone()), to: Holder::Grant(b.id.clone()), n, why: Why::Lend });
            }
        }
    }
    let waiting = state.waiters.iter().filter(|w| w.left_at.is_none()).map(|w| w.spec.priority).min();
    let mut free = state.free_cores(now).min(state.pool);
    // Whether a waiter of a higher priority than `p` could start with the free cores, but for the gap
    // between starts. One held by a key, memory or too few cores keeps none from who gave them back.
    let starts_before = |p: Priority| {
        waiting.is_some_and(|w| w < p)
            && admit(&State { last_start: None, ..state.clone() }, now)
                .iter()
                .any(|n| state.waiters.iter().any(|w| w.id == n.waiter && w.spec.priority < p))
    };
    let grows = |g: &&Held| (g.short && g.spec.lends() && !g.lending() && g.wants()) || (g.needs_back() && !g.lending());
    for g in state.grants.values().filter(grows) {
        if given.contains(&g.id) || moves.iter().any(|m| m.to == Holder::Grant(g.id.clone())) {
            continue;
        }
        let to = match waiting {
            None if g.short && g.spec.lends() => g.spec.cores_max,
            _ if starts_before(g.spec.priority) => continue,
            _ if g.short && waiting.is_none_or(|p| p >= g.spec.priority) => g.spec.cores_min.max(g.allot().saturating_add(g.given_back)),
            _ => g.allot().saturating_add(g.given_back),
        };
        let n = to.saturating_sub(g.allot()).min(free);
        if n > 0 {
            free = free.saturating_sub(n);
            moves.push(TokenMove { from: Holder::Pool, to: Holder::Grant(g.id.clone()), n, why: Why::Grow });
        }
    }
    let Some(after) = cfg.idle_after.filter(|_| waiting.is_some()) else { return moves };
    for g in state.grants.values().filter(|g| g.gives()) {
        let Some((since, most)) = g.idle else { continue };
        let moved = |m: &TokenMove| [&m.from, &m.to].contains(&&Holder::Grant(g.id.clone()));
        let n = g.allot().saturating_sub(most);
        if n > 0 && now.saturating_duration_since(since) >= after && !moves.iter().any(moved) {
            moves.push(TokenMove { from: Holder::Grant(g.id.clone()), to: Holder::Pool, n, why: Why::GiveBack });
        }
    }
    moves
}

#[cfg(test)]
mod tests {
    use super::*;
    use waaagh_core::clock::{Clock, Fake};

    /// One token a core, starts 2 s apart and a whole claim for 10 s: the examples' numbers.
    pub(crate) fn even(cpus: u32) -> Config {
        let secs = Duration::from_secs;
        Config { tokens: cpus, start_gap: secs(2), young: secs(10), ..Config::new(cpus) }
    }

    pub(crate) fn spec(lane: &str, key: &str) -> Spec {
        Spec {
            lane: lane.into(),
            key: key.into(),
            kind: Kind::Build,
            priority: Priority::Normal,
            cores_min: 4,
            cores_max: 16,
            peak_mb: 1000,
            learned_peak: false,
            alone: false,
            resources: Vec::new(),
            serial_key: Some(format!("/w/{lane}/target")),
            volume: None,
            jobserver: true,
            est: Some(Estimate { wall_floor_s: 30.0, p50_cpu_s: 300.0 }),
        }
    }

    fn obs(busy: f64) -> Observation {
        Observation { host_busy: busy, mem_available_mb: Some(64_000), ..Observation::default() }
    }

    /// A daemon past its first 10 s window, on an idle 16-core host.
    fn ready(clock: &Fake) -> State {
        let mut s = State::new(even(16), "b0");
        s.observe(clock.now(), &obs(0.0));
        clock.advance(Duration::from_secs(10));
        s.observe(clock.now(), &obs(0.0));
        s
    }

    fn grant_all(s: &mut State, now: Instant) -> Vec<GrantId> {
        admit(s, now).iter().filter_map(|g| s.apply_grant(&g.clone(), &g.loans, now).ok().map(|m| m.id)).collect()
    }

    #[test]
    fn nothing_is_admitted_before_a_full_window_after_start() {
        let clock = Fake::default();
        let mut s = State::new(even(16), "b0");
        s.request(spec("a", "k"), clock.now());
        s.observe(clock.now(), &obs(0.0));
        assert_eq!(admit(&s, clock.now()), []);
        clock.advance(Duration::from_secs(9));
        s.observe(clock.now(), &obs(0.0));
        assert_eq!(admit(&s, clock.now()), []);
        clock.advance(Duration::from_secs(1));
        s.observe(clock.now(), &obs(0.0));
        assert_eq!(admit(&s, clock.now()).len(), 1);
    }

    #[test]
    fn a_grant_takes_free_cores_and_the_next_waits_two_seconds() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut a = spec("a", "k");
        a.cores_max = 6;
        s.request(a, clock.now());
        // Without history `b` estimates 300 s and sorts after `a` (50 s at its 6 cores).
        let mut b = spec("b", "k");
        b.est = None;
        s.request(b, clock.now());
        let got = grant_all(&mut s, clock.now());
        assert_eq!(got.len(), 1);
        assert_eq!(s.grant(&got[0]).map(Held::allot), Some(6));
        assert_eq!(s.pool(), 10);
        assert_eq!(admit(&s, clock.now()), [], "one start per 2 s");
        clock.advance(Duration::from_secs(2));
        s.observe(clock.now(), &obs(0.0));
        let g = admit(&s, clock.now());
        assert_eq!(g.first().map(|g| g.from_pool), Some(10), "a young grant claims its whole allot");
    }

    #[test]
    fn same_serial_key_waits_and_says_why() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut a = spec("a", "k");
        a.cores_max = 4;
        s.request(a.clone(), clock.now());
        grant_all(&mut s, clock.now());
        clock.advance(Duration::from_secs(3));
        a.key = "k2".into();
        let w = s.request(a, clock.now());
        let (g, why) = admit_explained(&s, clock.now());
        assert_eq!(g, []);
        assert!(why[&w].starts_with("serial behind grant b0-1"), "{}", why[&w]);
    }

    #[test]
    fn an_alone_run_drains_then_takes_the_whole_budget() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut a = spec("a", "k");
        a.cores_max = 4;
        s.request(a, clock.now());
        let g = grant_all(&mut s, clock.now());
        let mut t = spec("t", "timing");
        t.alone = true;
        t.serial_key = None;
        s.request(t, clock.now());
        let mut c = spec("c", "k");
        c.priority = Priority::Speculative;
        s.request(c, clock.now());
        clock.advance(Duration::from_secs(5));
        assert_eq!(admit(&s, clock.now()), [], "draining: nothing starts");
        s.end(&g[0]);
        let got = admit(&s, clock.now());
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].from_pool, 16);
        let id = s.apply_grant(&got[0], &[], clock.now()).expect("granted").id;
        clock.advance(Duration::from_secs(5));
        assert_eq!(admit(&s, clock.now()), [], "nothing beside an alone run");
        assert_eq!(s.grant(&id).map(Held::allot), Some(16));
    }

    #[test]
    fn a_disconnected_waiter_keeps_its_place_for_120_s() {
        let clock = Fake::default();
        let mut s = State::new(even(16), "b0");
        let a = s.request(spec("a", "k"), clock.now());
        s.request(spec("b", "k"), clock.now());
        s.disconnect(&a, clock.now());
        clock.advance(Duration::from_secs(119));
        assert_eq!(s.request(spec("a", "k"), clock.now()), a, "back in its place");
        assert_eq!(s.waiters()[0].id, a);
        s.disconnect(&a, clock.now());
        clock.advance(Duration::from_secs(120));
        let again = s.request(spec("a", "k"), clock.now());
        assert_ne!(again, a, "past the grace: a new waiter at the back");
        assert_eq!(s.waiters().last().map(|w| &w.id), Some(&again));
    }

    #[test]
    fn a_disconnected_waiter_is_never_granted() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let a = s.request(spec("a", "k"), clock.now());
        s.disconnect(&a, clock.now());
        assert_eq!(admit(&s, clock.now()), []);
    }

    #[test]
    fn the_head_reserves_freed_cores_after_60_s() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut big = spec("big", "k");
        big.cores_max = 14;
        big.cores_min = 14;
        s.request(big, clock.now());
        grant_all(&mut s, clock.now());
        clock.advance(Duration::from_secs(3));
        let mut head = spec("head", "k");
        head.cores_min = 8;
        head.est = None;
        s.request(head, clock.now());
        let mut small = spec("small", "k");
        small.cores_min = 1;
        small.cores_max = 2;
        small.est = Some(Estimate { wall_floor_s: 900.0, p50_cpu_s: 900.0 });
        s.request(small, clock.now());
        // `head` (no history: 300 s) sorts before `small` (900 s); 2 cores are free.
        let g = admit(&s, clock.now());
        assert_eq!(g.len(), 1, "before 60 s the small one passes the head");
        clock.advance(Duration::from_secs(60));
        s.observe(clock.now(), &obs(0.0));
        assert_eq!(admit(&s, clock.now()), [], "the head reserves");
    }

    /// A build of one core and 100 MB that takes `secs`.
    fn small(i: usize, secs: f64) -> Spec {
        let mut small = spec(&format!("s{i}"), &format!("k{i}"));
        small.peak_mb = 100;
        small.cores_max = 1;
        small.cores_min = 1;
        small.est = Some(Estimate { wall_floor_s: secs, p50_cpu_s: secs });
        small
    }

    /// waaagh#852, the review's first probe: builds that came later and sort ahead of a waiter memory
    /// holds (shorter, so first by `est_time`) pass it at most `mem_pass_max` times. Then, since the
    /// running grant's end would make room for it, nothing starts that would keep it out (here for
    /// its target folder), and once that grant ends the held one goes first.
    #[test]
    fn a_shorter_build_that_came_later_passes_a_memory_held_waiter_at_most_three_times() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut o = obs(0.0);
        o.mem_available_mb = Some(20_000);
        s.observe(clock.now(), &o);
        let mut a = spec("a", "k-a");
        a.peak_mb = 5_000;
        a.cores_max = 2;
        a.cores_min = 2;
        s.request(a, clock.now());
        let a = grant_all(&mut s, clock.now()).pop().expect("a fits");
        s.start(&a, 4242);
        // 20,000 − 5,000 − 8,192 = 6,808 MB free beside the floor: `big` waits, and `a`'s end would
        // leave 11,808.
        let mut big = spec("big", "k-big");
        big.peak_mb = 10_000;
        big.cores_max = 2;
        big.cores_min = 2;
        let big = s.request(big, clock.now());
        let mut granted = Vec::new();
        for i in 0..10 {
            clock.advance(Duration::from_secs(3));
            let mut w = small(i, 5.0);
            if i >= 3 {
                w.serial_key = Some("/w/big/target".into());
            }
            s.request(w, clock.now());
            granted.extend(grant_all(&mut s, clock.now()));
        }
        assert_eq!(granted.len(), 3, "three builds pass it, no more: {granted:?}");
        assert_eq!(s.waiters().iter().find(|w| w.id == big).map(|w| w.mem_passed), Some(3));
        let (_, why) = admit_explained(&s, clock.now());
        assert!(why[&big].contains("passed 3 times"), "{}", why[&big]);
        let next = s.waiters().iter().find(|w| w.id != big).expect("a small waiter").id.clone();
        assert!(why[&next].contains("which memory holds"), "{}", why[&next]);
        s.end(&a);
        clock.advance(Duration::from_secs(3));
        let g = admit(&s, clock.now());
        assert_eq!(g.first().map(|g| &g.waiter), Some(&big), "a ended: the held one goes first");
    }

    /// waaagh#871: `a` runs with 67,034 MB reserved and 1,000 used on 110,000 MB, and `big` needs as
    /// much, so it waits for `a`'s end. Returns the clock, the state and the two ids, once three small
    /// builds have passed `big`; they and what the caller starts run on.
    fn draining() -> (Fake, State, GrantId, GrantId) {
        let clock = Fake::default();
        let mut s = ready(&clock);
        sample(&mut s, clock.now(), 110_000, &[]);
        let large = |lane: &str| {
            let mut w = spec(lane, &format!("k-{lane}"));
            (w.peak_mb, w.learned_peak, w.cores_min, w.cores_max) = (67_034, true, 2, 2);
            w
        };
        s.request(large("a"), clock.now());
        let a = grant_all(&mut s, clock.now()).pop().expect("a fits");
        s.start(&a, 4242);
        sample(&mut s, clock.now(), 109_000, &[(&a, 1_000)]);
        let big = s.request(large("big"), clock.now());
        for i in 0..3 {
            clock.advance(Duration::from_secs(3));
            s.request(small(i, 5.0), clock.now());
            assert_eq!(grant_all(&mut s, clock.now()).len(), 1, "pass {i}");
        }
        clock.advance(Duration::from_secs(3));
        (clock, s, a, big)
    }

    /// Once a waiter memory holds is past the bound, the host drains for it, but a build it can start
    /// beside starts all the same: before, 15 of 19 cores stood idle for one wrong memory record.
    #[test]
    fn while_the_host_drains_a_build_starts_that_the_held_one_fits_beside() {
        let (clock, mut s, a, big) = draining();
        // 110,000 − 8,192 − 67,034 leaves 34,774 MB beside `big`, 100 of them the third small build's.
        let mid = |i: usize, mb: u64| {
            let mut m = small(i, 5.0);
            m.peak_mb = mb;
            m
        };
        let mut started = Vec::new();
        for i in 10..15 {
            s.request(mid(i, 10_000), clock.now());
            started.extend(grant_all(&mut s, clock.now()));
            clock.advance(Duration::from_secs(3));
        }
        assert_eq!(started.len(), 3, "a fourth would keep `big` out once `a` has ended");
        let (_, why) = admit_explained(&s, clock.now());
        assert!(why[&big].contains("until running builds free it"), "{}", why[&big]);
        // Its serial key is not to be had either, however small the build.
        let mut same = small(20, 1.0);
        same.serial_key = Some("/w/big/target".into());
        let same = s.request(same, clock.now());
        let little = s.request(small(21, 1.0), clock.now());
        let g = admit(&s, clock.now());
        assert_eq!(g.first().map(|g| &g.waiter), Some(&little), "not {same}: `big` needs its key");
        s.end(&a);
        sample(&mut s, clock.now(), 110_000, &[]);
        assert_eq!(admit(&s, clock.now()).first().map(|g| &g.waiter), Some(&big), "`a` ended: it goes first, beside the three");
    }

    /// Cores count as memory does: what starts during the drain leaves the held build its fewest.
    #[test]
    fn while_the_host_drains_the_held_ones_cores_stay_free() {
        let (clock, mut s, _, _) = draining();
        let wide = |lane: &str, cores: u32| {
            let mut w = small(30, 5.0);
            (w.lane, w.serial_key, w.cores_max) = (lane.into(), None, cores);
            w
        };
        // 16 cores, 1 the third small build's and 2 for `big`.
        s.request(wide("w14", 14), clock.now());
        assert_eq!(admit(&s, clock.now()), []);
        let w = s.request(wide("w13", 13), clock.now());
        assert_eq!(admit(&s, clock.now()).first().map(|g| &g.waiter), Some(&w));
    }

    /// A build that doesn't end can't stop the others for as long as it runs: the drain pauses after 5
    /// minutes for as long, then lasts 10. The waiter is still first once it fits.
    #[test]
    fn a_drain_pauses_and_comes_back_for_twice_as_long() {
        let (clock, mut s, a, big) = draining();
        let begun = s.waiters().iter().find_map(|w| w.past_since).expect("`big` is past the bound");
        let mut tight = small(40, 5.0);
        // It would keep `big` out: their key.
        tight.serial_key = Some("/w/big/target".into());
        let tight = s.request(tight, clock.now());
        let mut at = Vec::new();
        while clock.now() < begun + Duration::from_mins(36) {
            sample(&mut s, clock.now(), 109_000, &[(&a, 1_000)]);
            let goes = admit(&s, clock.now()).first().is_some_and(|g| g.waiter == tight);
            if at.last().is_none_or(|(_, g)| *g != goes) {
                let (_, why) = admit_explained(&s, clock.now());
                let said = if goes { "others start for a while" } else { "until running builds free it" };
                assert!(why[&big].contains(said), "{}", why[&big]);
                at.push(((clock.now() - begun).as_secs().div_ceil(60), goes));
            }
            clock.advance(Duration::from_secs(1));
        }
        assert_eq!(at, [(1, false), (5, true), (10, false), (20, true), (30, false)], "minute it changes, whether others start");
        s.end(&a);
        sample(&mut s, clock.now(), 110_000, &[]);
        assert_eq!(admit(&s, clock.now()).first().map(|g| &g.waiter), Some(&big));
    }

    /// What a wrong record is worth is said with the reason, and [`State::set_peak`] ends it.
    #[test]
    fn a_learned_peak_that_cannot_be_had_says_what_to_do_and_can_be_changed() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut w = spec("a", "o/r generic other [bash -c 'x'] warm");
        (w.peak_mb, w.learned_peak) = (60_000, true);
        let id = s.request(w.clone(), clock.now());
        let why = |s: &State| admit_explained(s, clock.now()).1.get(&id).cloned().unwrap_or_default();
        let learned = why(&s);
        assert!(learned.contains("needs 60000 as its earlier runs did; with every running build ended 55808 MB"), "{learned}");
        assert!(learned.ends_with(r"`waaagh build history forget 'o/r generic other [bash -c '\''x'\''] warm'`"), "{learned}");
        s.set_peak(&id, 60_000, false);
        assert!(why(&s).ends_with("if it needs less: give a smaller --mem-peak-mb"), "{}", why(&s));
        s.set_peak(&id, 4_096, false);
        let g = grant_all(&mut s, clock.now());
        assert_eq!(g, std::slice::from_ref(&id));
        s.set_peak(&id, 1_000, true);
        assert_eq!(s.grant(&id).map(|g| g.spec.peak_mb), Some(1_000), "a running build's too");
        assert_eq!(quoted(&"x".repeat(201)), "KEY");
    }

    /// One sample: `available` MB, and each running grant's RSS.
    fn sample(s: &mut State, now: Instant, available: u64, rss: &[(&GrantId, u64)]) {
        let mut o = obs(0.0);
        o.mem_available_mb = Some(available);
        for (id, rss_mb) in rss {
            o.host_busy += 1.0;
            o.grants
                .insert((*id).clone(), GrantObservation { group_alive: true, live: 1.0, ended: 0.0, rss_mb: *rss_mb, fifo_bytes: None });
        }
        s.observe(now, &o);
    }

    /// waaagh#853: a sample whose busy cores could not be read still reads memory, so the RSS of a
    /// build that ended stops counting in `mem_room` (it is in `available` now). Before, the daemon
    /// skipped `observe` and `freed_rss_mb` kept it until a busy sample came.
    #[test]
    fn a_failed_busy_sample_still_records_memory_and_resets_freed_rss() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut a = spec("a", "k-a");
        a.peak_mb = 5_000;
        s.request(a, clock.now());
        let a = grant_all(&mut s, clock.now()).pop().expect("a fits");
        s.start(&a, 4242);
        sample(&mut s, clock.now(), 20_000, &[(&a, 5_000)]);
        let room = s.mem_room_mb();
        s.end(&a);
        assert_eq!(s.mem_room_mb(), room, "the ended build's RSS counts until the next sample");
        clock.advance(Duration::from_secs(1));
        let mut o = obs(0.0);
        o.mem_available_mb = Some(25_000);
        s.observe_without_busy(&o);
        assert_eq!(s.mem_available_mb(), Some(25_000), "memory read");
        assert_eq!(s.mem_room_mb(), Some(25_000 - i128::from(s.cfg.floor_mem_mb)), "freed RSS reset");
    }

    /// waaagh#855: a closed grant is freed once a sample finds its group empty, also when the busy cores
    /// could not be read; not while the group lives. Before waaagh#853's fix that sample was dropped, and
    /// the grant held its cores until a busy one came.
    #[test]
    fn a_failed_busy_sample_still_frees_a_closed_grant_with_an_empty_group() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        s.request(spec("a", "k-a"), clock.now());
        let a = grant_all(&mut s, clock.now()).pop().expect("a starts");
        s.start(&a, 4242);
        sample(&mut s, clock.now(), 100_000, &[(&a, 1_000)]);
        assert_eq!(s.disconnect(&a, clock.now()), [], "its group may live on");
        let mut group = |group_alive: bool| {
            clock.advance(Duration::from_secs(1));
            let mut o = obs(0.0);
            o.grants.insert(a.clone(), GrantObservation { group_alive, ..GrantObservation::default() });
            s.observe_without_busy(&o);
            let moves = s.tick(clock.now());
            (moves.len(), s.grant(&a).is_some(), s.pool() == s.cfg.budget())
        };
        assert_eq!(group(true), (0, true, false), "its group lives: kept");
        assert_eq!(group(false), (1, false, true), "its group is empty: freed, its cores back in the pool");
    }

    /// waaagh#852, the second review's probe: the daemon admits on `end` at once, before it samples
    /// memory again. The ended build's RSS has left the grants but not yet come back in `available`;
    /// it still counts in `mem_room` until the next sample, so a waiter past the bound keeps
    /// draining instead of holding nothing up, and a build that fits the stale sample doesn't take
    /// its room. 20 cycles of 5,000 MB builds, one at a time (one serial key), each resident at its
    /// peak, beside one of 10,000 on 20,000 MB.
    #[test]
    fn an_end_before_the_next_sample_does_not_let_a_build_pass_a_waiter_past_the_bound() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        sample(&mut s, clock.now(), 20_000, &[]);
        let mid = |i: usize| {
            let mut m = small(i, 5.0);
            m.peak_mb = 5_000;
            m.serial_key = Some("/w/m/target".into());
            m
        };
        s.request(mid(0), clock.now());
        let mut running = grant_all(&mut s, clock.now()).pop().expect("the first fits");
        s.start(&running, 100);
        clock.advance(Duration::from_secs(1));
        sample(&mut s, clock.now(), 15_000, &[(&running, 5_000)]);
        // 15,000 − 8,192 = 6,808 MB free beside the floor: `big` waits; the running build's end
        // would leave 11,808.
        let mut big = spec("big", "k-big");
        big.peak_mb = 10_000;
        big.cores_max = 2;
        big.cores_min = 2;
        let big = s.request(big, clock.now());
        let passed = |s: &State| s.waiters().iter().find(|w| w.id == big).map(|w| w.mem_passed);
        let mut after_bound = Vec::new();
        let mut big_ran = false;
        for i in 1..=20 {
            s.request(mid(i), clock.now());
            clock.advance(Duration::from_secs(3));
            assert!(admit(&s, clock.now()).is_empty(), "cycle {i}: a build runs, so nothing else starts");
            let past = passed(&s).is_some_and(|n| n >= s.cfg.mem_pass_max);
            s.end(&running);
            let mut got = grant_all(&mut s, clock.now());
            if got.is_empty() {
                // Nothing started on the stale sample; the next finds the ended build's memory back.
                clock.advance(Duration::from_secs(1));
                sample(&mut s, clock.now(), 20_000, &[]);
                got = grant_all(&mut s, clock.now());
            }
            let g = got.pop().expect("something starts");
            if g == big {
                big_ran = true;
                break;
            }
            if past {
                after_bound.push(g.clone());
            }
            s.start(&g, 100 + u32::try_from(i).expect("small"));
            running = g;
            clock.advance(Duration::from_secs(1));
            sample(&mut s, clock.now(), 20_000, &[(&running, 0)]);
            clock.advance(Duration::from_secs(1));
            sample(&mut s, clock.now(), 15_000, &[(&running, 5_000)]);
        }
        assert_eq!(after_bound, Vec::<GrantId>::new(), "builds passed it after the bound; passed {:?}", passed(&s));
        assert!(big_ran, "the held waiter ran");
    }

    /// waaagh#880, found by the model: a host of 40,000 MB has 9,000 available, and the RSS of the
    /// processes of `a` adds up to 38,000 (they share pages), so its end seemed to leave 38,808 MB. So the
    /// host drained for `huge`, which needs 35,000 and can never start, and builds that keep `big` out
    /// (they take its key) went by the room beside `huge`: `big`, which fits, was passed without a bound.
    /// `big`'s priority was no help. The 40,000 cap the room, so `huge` holds nothing up.
    #[test]
    fn a_build_larger_than_the_host_does_not_take_the_bound_from_one_behind_it() {
        for priority in [Priority::Normal, Priority::RedMain] {
            let clock = Fake::default();
            let mut s = ready(&clock);
            s.cfg.host_memory(40_000);
            sample(&mut s, clock.now(), 40_000, &[]);
            let two = |lane: &str, mb: u64| {
                let mut w = spec(lane, &format!("k-{lane}"));
                (w.peak_mb, w.cores_min, w.cores_max) = (mb, 2, 2);
                w
            };
            s.request(two("a", 30_000), clock.now());
            let a = grant_all(&mut s, clock.now()).pop().expect("a fits");
            s.start(&a, 4242);
            let huge = s.request(two("huge", 35_000), clock.now());
            clock.advance(Duration::from_secs(1));
            let big = s.request(Spec { priority, ..two("big", 20_000) }, clock.now());
            let mut passed = 0;
            // Five minutes, so within the first drain for `big`.
            for i in 0..100 {
                clock.advance(Duration::from_secs(3));
                sample(&mut s, clock.now(), 9_000, &[(&a, 38_000)]);
                let mut w = small(i, 5.0);
                w.serial_key = Some("/w/big/target".into());
                s.request(w, clock.now());
                for id in grant_all(&mut s, clock.now()) {
                    passed += 1;
                    s.end(&id);
                }
            }
            assert_eq!(passed, 3, "builds that passed `big` ({priority:?})");
            let (_, why) = admit_explained(&s, clock.now());
            assert!(why[&big].contains("until running builds free it"), "{}", why[&big]);
            assert!(!s.waiters().iter().any(|w| w.id == huge && w.mem_passed < 3), "`huge` is past the bound too");
            s.end(&a);
            sample(&mut s, clock.now(), 40_000, &[]);
            assert_eq!(admit(&s, clock.now()).first().map(|g| &g.waiter), Some(&big), "`a` ended: it goes first");
        }
    }

    /// waaagh#852, the review's second probe: a waiter that needs more memory than ending every
    /// running grant could give holds nobody up. 20 fake minutes of a build every 30 s on 20,000 MB
    /// available, beside one that needs 1,000,000: every one of them runs, whether it sorts ahead
    /// of the held one or (as here, at 300 s against its 30 s) behind it.
    #[test]
    fn a_waiter_that_can_never_fit_holds_nothing_behind_it() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut o = obs(0.0);
        o.mem_available_mb = Some(20_000);
        s.observe(clock.now(), &o);
        let mut big = spec("big", "k-big");
        big.peak_mb = 1_000_000;
        let big = s.request(big, clock.now());
        let mut granted = 0;
        for i in 0..40 {
            clock.advance(Duration::from_secs(30));
            s.observe(clock.now(), &o);
            s.request(small(i, 300.0), clock.now());
            for id in grant_all(&mut s, clock.now()) {
                granted += 1;
                s.end(&id);
            }
        }
        assert_eq!(granted, 40, "nothing waits behind a waiter that can never fit");
        let (_, why) = admit_explained(&s, clock.now());
        assert!(why[&big].contains("holds nothing up"), "{}", why[&big]);
    }

    #[test]
    fn memory_and_disk_hold_a_waiter_with_the_reason() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut w = spec("a", "k");
        w.peak_mb = 60_000;
        w.volume = Some("/".into());
        let id = s.request(w, clock.now());
        let (_, why) = admit_explained(&s, clock.now());
        assert!(why[&id].starts_with("memory"), "{}", why[&id]);
        let mut o = obs(0.0);
        o.mem_available_mb = Some(100_000);
        o.disk.insert("/".into(), (50_000_000_000, 1_000_000_000_000));
        s.observe(clock.now(), &o);
        let (_, why) = admit_explained(&s, clock.now());
        assert!(why[&id].starts_with("disk"), "{}", why[&id]);
    }

    /// waaagh#885: one orphan held the memory for hours, and no reason said which process it was.
    #[test]
    fn a_reason_for_memory_names_who_holds_it() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut w = spec("a", "k");
        w.peak_mb = 60_000;
        let id = s.request(w, clock.now());
        let why = |s: &State| admit_explained(s, clock.now()).1.get(&id).cloned().unwrap_or_default();
        assert!(!why(&s).contains("held by"), "no process table: {}", why(&s));
        let holder = |pid, rss_mb, command: &str| MemHolder { pid, rss_mb, command: command.into() };
        s.set_mem_holders(vec![holder(4242, 40_000, "e2e"), holder(77, 900, "rustc")]);
        let said = why(&s);
        assert!(said.contains("needs 60000; most held by e2e (pid 4242, 40000 MB), rustc (pid 77, 900 MB); with every"), "{said}");
        assert_eq!(s.entries(clock.now()).first().and_then(|e| e.reason.clone()), Some(said), "`queue` and `status` say it too");
        s.set_mem_holders(Vec::new());
        assert!(!why(&s).contains("held by"), "{}", why(&s));
    }

    /// Memory the host could not read is unknown, not zero: the waiter goes on CPU alone. Known
    /// and short, it holds; known and enough, it goes (the owner's decision of 2026-12-21).
    #[test]
    fn unknown_memory_admits_on_cpu_alone_and_known_memory_holds_or_admits() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut w = spec("a", "k");
        w.peak_mb = 60_000;
        let id = s.request(w, clock.now());
        let (granted, why) = admit_explained(&s, clock.now());
        assert!(granted.is_empty() && why[&id].starts_with("memory"), "{why:?}");
        let mut o = obs(0.0);
        o.mem_available_mb = None;
        s.observe(clock.now(), &o);
        assert_eq!(s.mem_available_mb(), None);
        let (granted, _) = admit_explained(&s, clock.now());
        assert_eq!(granted.iter().map(|g| &g.waiter).collect::<Vec<_>>(), [&id]);
        o.mem_available_mb = Some(60_000 + 8192);
        s.observe(clock.now(), &o);
        assert_eq!(admit_explained(&s, clock.now()).0.len(), 1, "exactly the peak beside the floor");
        o.mem_available_mb = Some(60_000 + 8191);
        s.observe(clock.now(), &o);
        let (granted, why) = admit_explained(&s, clock.now());
        assert!(granted.is_empty() && why[&id].starts_with("memory: 59999 MB"), "{why:?}");
    }

    #[test]
    fn a_load_over_two_and_a_half_threads_a_core_crowds_the_host_and_halts_only_when_asked() {
        for halt in [false, true] {
            let clock = Fake::default();
            let mut s = ready(&clock);
            s.cfg.halt = halt;
            let mut at = |load: f64| {
                clock.advance(Duration::from_secs(1));
                s.observe(clock.now(), &Observation { load1: Some(load), ..obs(16.0) });
                (s.crowded(), s.halted())
            };
            assert_eq!(at(40.0), (false, false), "at 2.5 × 16, not over");
            assert_eq!(at(40.1), (true, halt));
            assert_eq!(at(32.1), (true, halt), "until under four fifths of it");
            assert_eq!(at(32.0), (false, false));
        }
    }

    #[test]
    fn a_build_that_lent_or_repaid_cores_is_not_said_to_be_over_them() {
        let clock = Fake::default();
        let (mut s, l) = lending_setup(&clock);
        s.start(&l, 100);
        // `n` seconds of each grant's cores and FIFO tokens; whom the warning names in any of them.
        let run = |s: &mut State, n: u64, seen: &[(&GrantId, f64, u32)]| {
            let mut said = BTreeSet::new();
            for _ in 0..n {
                clock.advance(Duration::from_secs(1));
                let mut o = obs(seen.iter().map(|x| x.1).sum());
                for (id, live, bytes) in seen {
                    let g = GrantObservation { group_alive: true, live: *live, ended: 0.0, rss_mb: 0, fifo_bytes: Some(*bytes) };
                    o.grants.insert((*id).clone(), g);
                }
                s.observe(clock.now(), &o);
                said.extend(s.over_grants(clock.now()).map(|(g, _)| g.id.clone()));
            }
            said
        };
        // `l` uses 14 of its 16 cores, then links on one, and `b` borrows the rest.
        assert_eq!(run(&mut s, 70, &[(&l, 14.0, 0)]), BTreeSet::new());
        assert_eq!(run(&mut s, 1, &[(&l, 1.0, 14)]), BTreeSet::new());
        s.request(spec("b", "b"), clock.now());
        let g = admit(&s, clock.now());
        let b = s.apply_grant(&g[0], &g[0].loans, clock.now()).expect("granted").id;
        s.start(&b, 200);
        assert!(s.grant(&l).is_some_and(|g| g.allot() < 5), "it lent most of them");
        assert_eq!(run(&mut s, 130, &[(&l, 1.0, 1), (&b, 12.0, 0)]), BTreeSet::new());
        // `l` wants them again, and `b` repays.
        run(&mut s, 1, &[(&l, 1.0, 0), (&b, 2.0, 11)]);
        let had = s.grant(&b).expect("b").allot();
        for m in rebalance(&s, clock.now()) {
            s.apply_move(&m, m.n, clock.now());
        }
        assert!(s.grant(&b).is_some_and(|g| g.allot() < had), "it repaid some");
        assert_eq!(run(&mut s, 70, &[(&l, 9.0, 0), (&b, 1.0, 0)]), BTreeSet::new());
        // One that never kept to its cores is named, with those of the time.
        run(&mut s, 70, &[(&l, 9.0, 0), (&b, 40.0, 0)]);
        assert_eq!(s.over_grants(clock.now()).map(|(g, _)| g.id.clone()).collect::<Vec<_>>(), [b]);
    }

    /// waaagh#1014: a job of 1 core ran 12 workers whose processes were too short to be seen, and its CPU read
    /// as other programs'.
    #[test]
    fn what_ended_processes_used_is_the_grants_and_leaves_no_more_room() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut w = spec("a", "k");
        (w.jobserver, w.cores_min, w.cores_max) = (false, 1, 1);
        let a = s.request(w, clock.now());
        grant_all(&mut s, clock.now());
        s.start(&a, 1);
        // `n` seconds of 1.5 cores seen, `ended` not, and 2 of other programs.
        let run = |s: &mut State, n: u64, ended: f64| {
            for _ in 0..n {
                clock.advance(Duration::from_secs(1));
                let seen = GrantObservation { group_alive: true, live: 1.5, ended, ..GrantObservation::default() };
                s.observe(clock.now(), &Observation { grants: [(a.clone(), seen)].into(), ..obs(3.5 + ended) });
            }
            // To a tenth, so that they compare as written.
            s.over_grants(clock.now()).map(|(g, (used, _))| (g.id.clone(), (used * 10.0).round() / 10.0)).collect::<Vec<_>>()
        };
        assert_eq!(run(&mut s, 100, 1.5), [], "3 cores of 1: over twice, but by no more than two");
        // Of 61 samples in a minute: 11 of 10.5 cores and 50 of 3.
        assert_eq!(run(&mut s, 11, 9.0), [(a.clone(), 4.4)]);
        assert_eq!(run(&mut s, 60, 9.0), [(a.clone(), 10.5)]);
        assert!((s.used() - 10.5).abs() < 1e-9 && (s.outside() - 2.0).abs() < 1e-9, "{} used, {} outside", s.used(), s.outside());
        assert_eq!(s.entries(clock.now()).first().and_then(|e| e.used), Some(10.5));
        // The grant claims its one core, so the nine that nothing claims stay out of `free`.
        assert!((s.external() - 11.0).abs() < 1e-9, "{}", s.external());
        assert_eq!(s.free_cores(clock.now()), s.cfg.budget() - 12);
        assert_eq!(run(&mut s, 5, 0.0), [(a.clone(), 9.8)], "a dip of seconds ends nothing");
        assert_eq!(run(&mut s, 60, 0.0), [], "over it");
        // One told of 12 cores that gave 11 back runs with the threads of its start.
        s.grants.get_mut(&a).expect("a").given_back = 11;
        assert_eq!(run(&mut s, 100, 9.0), []);
    }

    /// The live daemon on 2026-12-21: programs outside kept most cores busy, one build ran for
    /// minutes and a dozen waited, at a load that never reached 2.5 threads a core.
    #[test]
    fn builds_that_wait_a_minute_beside_programs_that_use_the_cores_say_the_host_is_crowded() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let run = |s: &mut State, secs: u64, busy: f64, live: f64| {
            for _ in 0..secs {
                clock.advance(Duration::from_secs(1));
                let ids: Vec<GrantId> = s.grants().map(|g| g.id.clone()).collect();
                let seen = GrantObservation { group_alive: true, live, ended: 0.0, rss_mb: 0, fifo_bytes: Some(0) };
                let grants = ids.into_iter().map(|id| (id, seen)).collect();
                s.observe(clock.now(), &Observation { grants, load1: Some(20.0), ..obs(busy) });
            }
            s.crowded()
        };
        s.request(spec("a", "a"), clock.now());
        let a = grant_all(&mut s, clock.now())[0].clone();
        s.start(&a, 1);
        assert!(!run(&mut s, 100, 15.0, 1.0), "nobody waits");
        s.request(spec("b", "b"), clock.now());
        assert!(!run(&mut s, 60, 15.0, 1.0), "not a minute yet");
        assert!(run(&mut s, 1, 15.0, 1.0));
        assert!(!run(&mut s, 1, 15.0, 8.0), "the grants use the cores");
        assert!(!run(&mut s, 100, 6.0, 1.0), "most cores are idle: not outside load");
    }

    #[test]
    fn the_daemons_own_settings_promise_1_2_times_the_cores() {
        assert_eq!([1, 2, 4, 5, 8, 10, 16].map(|c| Config::new(c).budget()), [1, 2, 5, 6, 10, 12, 19]);
        let mut c = Config::new(4);
        assert_eq!(
            [0, 5, 99].map(|n| {
                c.promise(n);
                c.budget()
            }),
            [4, 5, 8],
            "at least C, at most 2 × C"
        );
        // Tests of 2 to 4 cores each, whole claims: 19 tokens are four of 4 and one of 3, and programs
        // that use all 16 cores leave 3.
        for (outside, builds, cores) in [(0.0, 5, 19), (16.0, 1, 3)] {
            let clock = Fake::default();
            let mut s = State::new(Config::new(16), "b0");
            let quiet = Observation { host_busy: outside, ..obs(0.0) };
            s.observe(clock.now(), &quiet);
            clock.advance(Duration::from_secs(10));
            s.observe(clock.now(), &quiet);
            for i in 0..9 {
                let mut b = spec(&format!("l{i}"), "k");
                (b.kind, b.cores_min, b.cores_max) = (Kind::Test, 2, 4);
                s.request(b, clock.now());
            }
            for _ in 0..9 {
                for id in grant_all(&mut s, clock.now()) {
                    s.start(&id, 1);
                }
                clock.advance(Duration::from_millis(500));
            }
            assert_eq!((s.grants().count(), s.granted()), (builds, cores), "{outside} outside");
        }
    }

    #[test]
    fn an_alone_run_holds_every_token_and_gets_the_real_cores() {
        let clock = Fake::default();
        let mut s = State::new(Config::new(16), "b0");
        s.observe(clock.now(), &obs(0.0));
        clock.advance(Duration::from_secs(10));
        s.observe(clock.now(), &obs(0.0));
        let mut t = spec("t", "timing");
        t.alone = true;
        s.request(t, clock.now());
        let id = grant_all(&mut s, clock.now())[0].clone();
        let g = s.grant(&id).expect("granted").clone();
        assert_eq!((g.allot(), g.jobs(&s.cfg), g.fifo_bytes, s.pool(), s.granted()), (19, 16, 15, 0, 16));
        clock.advance(Duration::from_secs(60));
        s.start(&id, 1);
        assert_eq!(s.free_cores(clock.now()), 0, "it claims every token however little it runs");
        s.end(&id);
        assert_eq!(s.pool(), 19);
    }

    /// One grant of `cores` (a jobserver build or a script), started, with a build waiting for more
    /// than is free; and the sample of `secs` seconds in which it uses `live` cores.
    fn holding(clock: &Fake, jobserver: bool) -> (State, GrantId, GrantId) {
        let mut s = ready(clock);
        let mut a = spec("a", "a");
        (a.jobserver, a.cores_max) = (jobserver, 12);
        s.request(a, clock.now());
        let a = grant_all(&mut s, clock.now()).pop().expect("granted");
        s.start(&a, 1);
        let mut w = spec("w", "w");
        (w.cores_min, w.est) = (8, None);
        let w = s.request(w, clock.now());
        (s, a, w)
    }

    /// `secs` samples; the bytes its FIFO shows, for a build with one. Applies what the daemon would.
    fn live_for(s: &mut State, clock: &Fake, id: &GrantId, secs: u64, live: f64, fifo: Option<u32>) -> Vec<TokenMove> {
        let mut all = Vec::new();
        for _ in 0..secs {
            clock.advance(Duration::from_secs(1));
            let bytes = fifo.map(|f| f.min(s.grant(id).expect("held").allot().saturating_sub(1)));
            let mut o = obs(live);
            o.grants.insert(id.clone(), GrantObservation { group_alive: true, live, ended: 0.0, rss_mb: 0, fifo_bytes: bytes });
            s.observe(clock.now(), &o);
            for m in rebalance(s, clock.now()) {
                s.apply_move(&m, m.n, clock.now());
                all.push(m);
            }
        }
        all
    }

    /// The scripts of 2026-12-21: they held their cores for ten minutes and used almost none.
    #[test]
    fn a_script_that_uses_little_gives_cores_back_and_gets_them_when_it_needs_them() {
        let clock = Fake::default();
        let (mut s, a, w) = holding(&clock, false);
        assert_eq!(live_for(&mut s, &clock, &a, 39, 0.1, None), [], "10 s young, then 30 s of little use");
        assert_eq!(admit(&s, clock.now()), []);
        let m = live_for(&mut s, &clock, &a, 1, 0.1, None);
        assert_eq!(m, [TokenMove { from: Holder::Grant(a.clone()), to: Holder::Pool, n: 11, why: Why::GiveBack }]);
        let g = s.grant(&a).expect("held");
        assert_eq!((g.allot(), g.given_back, s.pool()), (1, 11, 15), "never below 1");
        assert_eq!(live_for(&mut s, &clock, &a, 100, 0.9, None), [], "one core is enough");
        // It needs more: its cores come back before the waiter starts with them.
        let m = live_for(&mut s, &clock, &a, 1, 1.5, None);
        assert_eq!(m, [TokenMove { from: Holder::Pool, to: Holder::Grant(a.clone()), n: 11, why: Why::Grow }]);
        assert_eq!(s.grant(&a).map(|g| (g.allot(), g.given_back)), Some((12, 0)));
        // Idle again, the waiter starts with them, and what is left is all there is to get back.
        live_for(&mut s, &clock, &a, 31, 0.1, None);
        let got = grant_all(&mut s, clock.now());
        assert_eq!(got, [w]);
        assert_eq!(pool_and_allots(&s), 16);
        assert_eq!(live_for(&mut s, &clock, &a, 5, 3.0, None), [], "none free: it waits for them");
        s.end(&got[0]);
        assert_eq!(live_for(&mut s, &clock, &a, 1, 3.0, None).len(), 1);
        assert_eq!(s.grant(&a).map(Held::allot), Some(12));
    }

    #[test]
    fn a_build_with_a_fifo_gives_idle_tokens_back_but_one_spare() {
        let clock = Fake::default();
        let (mut s, a, _) = holding(&clock, true);
        // One link at a time: 11 idle bytes, of which one stays to tell when it wants more.
        let m = live_for(&mut s, &clock, &a, 40, 1.0, Some(11));
        assert_eq!(m.iter().map(|m| (m.why, m.n)).collect::<Vec<_>>(), [(Why::GiveBack, 10)]);
        assert_eq!(s.grant(&a).map(|g| (g.allot(), g.fifo_bytes)), Some((2, 1)));
        let m = live_for(&mut s, &clock, &a, 1, 2.0, Some(0));
        assert_eq!(m.iter().map(|m| (m.why, m.n)).collect::<Vec<_>>(), [(Why::Grow, 10)], "an empty FIFO wants them back");
    }

    /// A `cargo test` that waited for a lock, then compiles: its FIFO keeps it at the cores it holds, so
    /// its live CPU never passes them. Its tests, which take no tokens, do.
    #[test]
    fn a_test_that_gave_cores_back_gets_them_for_its_compile_and_for_its_tests() {
        for (live, fifo) in [(2.0, 0), (2.5, 1)] {
            let clock = Fake::default();
            let (mut s, a, _) = holding(&clock, true);
            s.grants.get_mut(&a).expect("held").spec.kind = Kind::Test;
            live_for(&mut s, &clock, &a, 40, 0.1, Some(11));
            assert_eq!(s.grant(&a).map(|g| (g.allot(), g.given_back)), Some((2, 10)));
            assert_eq!(live_for(&mut s, &clock, &a, 5, 1.5, Some(1)), [], "two are enough");
            let m = live_for(&mut s, &clock, &a, 1, live, Some(fifo));
            assert_eq!(m.iter().map(|m| (m.why, m.n)).collect::<Vec<_>>(), [(Why::Grow, 10)], "{live} live, {fifo} bytes");
        }
    }

    #[test]
    fn only_a_higher_priority_that_could_start_keeps_cores_from_the_build_that_gave_them_back() {
        // (the waiter needs the serial key that the build holds, its least cores, whether they return)
        for (same_key, least, returns) in [(true, 2, true), (false, 16, true), (false, 2, false)] {
            let clock = Fake::default();
            let (mut s, a, _) = holding(&clock, false);
            s.grants.get_mut(&a).expect("held").spec.serial_key = Some("shared".into());
            live_for(&mut s, &clock, &a, 40, 0.1, None);
            let mut red = spec("red", "red");
            (red.priority, red.cores_min, red.est) = (Priority::RedMain, least, None);
            red.serial_key = same_key.then(|| "shared".into());
            s.request(red, clock.now());
            // The gap between starts holds it for a moment only: the cores are still its own.
            s.last_start = Some(clock.now());
            let m = live_for(&mut s, &clock, &a, 1, 1.5, None);
            assert_eq!(!m.is_empty(), returns, "same key {same_key}, at least {least}: {m:?}");
        }
    }

    #[test]
    fn nothing_is_given_back_while_no_one_waits_or_after_a_busy_moment_or_with_the_setting_off() {
        let clock = Fake::default();
        let (mut s, a, w) = holding(&clock, false);
        s.cancel(Some(&w), None);
        assert_eq!(live_for(&mut s, &clock, &a, 100, 0.1, None), [], "no one waits");
        let (mut s, a, _) = holding(&clock, false);
        live_for(&mut s, &clock, &a, 20, 0.1, None);
        live_for(&mut s, &clock, &a, 1, 5.0, None);
        let m = live_for(&mut s, &clock, &a, 30, 0.1, None);
        assert_eq!(m.iter().map(|m| m.n).collect::<Vec<_>>(), [7], "all but the most it used in those 30 s");
        let (mut s, a, _) = holding(&clock, false);
        s.cfg.idle_after = None;
        assert_eq!(live_for(&mut s, &clock, &a, 100, 0.1, None), []);
    }

    #[test]
    fn a_grant_not_started_in_30_s_is_withdrawn_and_one_closed_with_a_live_group_stays() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut a = spec("a", "a");
        a.cores_max = 4;
        let mut b = spec("b", "b");
        b.cores_max = 4;
        s.request(a, clock.now());
        let ga = grant_all(&mut s, clock.now())[0].clone();
        clock.advance(Duration::from_secs(2));
        s.request(b, clock.now());
        let gb = grant_all(&mut s, clock.now())[0].clone();
        s.start(&gb, 4242);
        clock.advance(Duration::from_secs(27));
        assert_eq!(s.tick(clock.now()), []);
        clock.advance(Duration::from_secs(1));
        let moves = s.tick(clock.now());
        assert_eq!(moves, vec![TokenMove { from: Holder::Grant(ga.clone()), to: Holder::Pool, n: 4, why: Why::End }]);
        s.disconnect(&gb, clock.now());
        let mut o = obs(4.0);
        o.grants.insert(gb.clone(), GrantObservation { group_alive: true, live: 4.0, ..GrantObservation::default() });
        s.observe(clock.now(), &o);
        assert_eq!(s.tick(clock.now()), [], "its group is alive");
        o.grants.insert(gb.clone(), GrantObservation::default());
        s.observe(clock.now(), &o);
        assert_eq!(s.tick(clock.now()).len(), 1);
        assert_eq!(s.pool(), 16);
    }

    #[test]
    fn cancel_removes_waiters_and_answers_running_for_a_started_grant() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut a = spec("a", "k");
        a.cores_max = 4;
        s.request(a, clock.now());
        let g = grant_all(&mut s, clock.now())[0].clone();
        s.start(&g, 7);
        let w = s.request(spec("b", "k2"), clock.now());
        assert_eq!(s.cancel(Some(&w), None).0, vec![Cancelled::Removed(w)]);
        assert_eq!(s.cancel(None, Some("a")).0, vec![Cancelled::Running(g)]);
    }

    /// A lender with idle bytes, 12 s old, and a waiter that may borrow.
    fn lending_setup(clock: &Fake) -> (State, GrantId) {
        let mut s = ready(clock);
        s.request(spec("l", "l"), clock.now());
        let l = grant_all(&mut s, clock.now())[0].clone();
        s.start(&l, 100);
        clock.advance(Duration::from_secs(12));
        let mut o = obs(2.0);
        // 16 tokens: one implicit, 15 bytes, 13 of them idle in the FIFO.
        o.grants.insert(l.clone(), GrantObservation { group_alive: true, live: 2.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(13) });
        for _ in 0..10 {
            s.observe(clock.now(), &o);
            clock.advance(Duration::from_secs(1));
        }
        s.observe(clock.now(), &o);
        (s, l)
    }

    #[test]
    fn a_new_grant_borrows_idle_bytes_keeping_one_spare() {
        let clock = Fake::default();
        let (mut s, l) = lending_setup(&clock);
        s.request(spec("b", "b"), clock.now());
        let g = admit(&s, clock.now());
        assert_eq!(g.len(), 1);
        assert_eq!(g[0].from_pool, 0);
        assert_eq!(g[0].loans, vec![(l.clone(), 12)], "13 idle bytes, one kept spare");
        // The build took 3 bytes between the sample and the read: only 9 come.
        let b = s.apply_grant(&g[0], &[(l.clone(), 9)], clock.now()).expect("9 ≥ cores_min").id;
        assert_eq!(s.grant(&b).map(Held::allot), Some(9));
        assert_eq!(s.grant(&l).map(Held::allot), Some(7));
        assert_eq!(s.pool(), 0);
    }

    #[test]
    fn fewer_bytes_than_cores_min_are_put_back() {
        let clock = Fake::default();
        let (mut s, l) = lending_setup(&clock);
        s.request(spec("b", "b"), clock.now());
        let g = admit(&s, clock.now());
        let err = s.apply_grant(&g[0], &[(l.clone(), 3)], clock.now()).expect_err("3 < 4");
        assert_eq!(err.put_back, vec![TokenMove { from: Holder::Pool, to: Holder::Grant(l.clone()), n: 3, why: Why::Repay }]);
        assert_eq!(s.grant(&l).map(Held::allot), Some(16));
        assert_eq!(s.waiters().len(), 1);
    }

    #[test]
    fn a_key_without_history_or_a_test_does_not_borrow() {
        let clock = Fake::default();
        let (mut s, _) = lending_setup(&clock);
        let mut a = spec("b", "b");
        a.est = None;
        s.request(a, clock.now());
        let mut t = spec("t", "t");
        t.kind = Kind::Test;
        s.request(t, clock.now());
        assert_eq!(admit(&s, clock.now()), []);
    }

    #[test]
    fn a_lender_that_wants_is_repaid_first_and_lends_nothing_for_10_s() {
        let clock = Fake::default();
        let (mut s, l) = lending_setup(&clock);
        s.request(spec("b", "b"), clock.now());
        let g = admit(&s, clock.now());
        let b = s.apply_grant(&g[0], &g[0].loans, clock.now()).expect("granted").id;
        s.start(&b, 200);
        clock.advance(Duration::from_secs(1));
        // The lender's FIFO is empty: it wants. The borrower has 5 idle bytes.
        let mut o = obs(8.0);
        o.grants.insert(l.clone(), GrantObservation { group_alive: true, live: 4.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(0) });
        o.grants.insert(b.clone(), GrantObservation { group_alive: true, live: 4.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(5) });
        s.observe(clock.now(), &o);
        let moves = rebalance(&s, clock.now());
        assert_eq!(moves, vec![TokenMove { from: Holder::Grant(b.clone()), to: Holder::Grant(l.clone()), n: 5, why: Why::Repay }]);
        s.apply_move(&moves[0], 5, clock.now());
        assert_eq!(s.grant(&l).map(Held::allot), Some(9));
        assert_eq!(s.grant(&b).map(|g| g.borrowed.values().sum::<u32>()), Some(7));
        // Idle again a few seconds later, but repaid 3 s ago: it lends nothing.
        clock.advance(Duration::from_secs(3));
        o.grants.insert(l.clone(), GrantObservation { group_alive: true, live: 1.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(6) });
        o.grants.insert(b.clone(), GrantObservation { group_alive: true, live: 7.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(0) });
        s.observe(clock.now(), &o);
        assert!(rebalance(&s, clock.now()).iter().all(|m| m.why != Why::Lend), "within 10 s of its repayment");
    }

    #[test]
    fn the_borrowers_end_repays_live_lenders_and_a_dead_lenders_loan_goes_to_the_pool() {
        let clock = Fake::default();
        let (mut s, l) = lending_setup(&clock);
        s.request(spec("b", "b"), clock.now());
        let g = admit(&s, clock.now());
        let b = s.apply_grant(&g[0], &g[0].loans, clock.now()).expect("granted").id;
        let moves = s.end(&b);
        assert_eq!(moves, vec![TokenMove { from: Holder::Grant(b), to: Holder::Grant(l.clone()), n: 12, why: Why::End }]);
        assert_eq!(s.grant(&l).map(Held::allot), Some(16));
        assert!(s.grant(&l).is_some_and(|g| g.lent.is_empty()));

        // Again, with the lender ending first: its loan stays with the borrower until that ends.
        clock.advance(Duration::from_secs(3));
        s.request(spec("c", "c"), clock.now());
        let g = admit(&s, clock.now());
        let c = s.apply_grant(&g[0], &g[0].loans, clock.now()).expect("granted").id;
        let lent = s.grant(&l).map_or(0, |g| g.lent.values().sum::<u32>());
        assert!(lent > 0);
        s.end(&l);
        assert_eq!(s.pool(), 16 - lent);
        assert_eq!(s.grant(&c).map(Held::allot), Some(lent));
        s.end(&c);
        assert_eq!(s.pool(), 16);
    }

    #[test]
    fn a_running_grant_that_wants_borrows_up_to_its_cores_max() {
        let clock = Fake::default();
        let (mut s, l) = lending_setup(&clock);
        // Shrink the lender to 10 own tokens by hand: give 6 back to the pool, then grant a 4..6.
        s.end(&l);
        let mut a = spec("a", "a");
        a.cores_max = 10;
        s.request(a, clock.now());
        let a = grant_all(&mut s, clock.now())[0].clone();
        s.start(&a, 1);
        clock.advance(Duration::from_secs(3));
        let mut b = spec("b", "b");
        b.cores_max = 8;
        s.request(b, clock.now());
        let b = grant_all(&mut s, clock.now())[0].clone();
        s.start(&b, 2);
        assert_eq!(s.grant(&b).map(Held::allot), Some(6));
        clock.advance(Duration::from_secs(11));
        let mut o = obs(4.0);
        o.grants.insert(a.clone(), GrantObservation { group_alive: true, live: 1.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(9) });
        o.grants.insert(b.clone(), GrantObservation { group_alive: true, live: 3.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(0) });
        s.observe(clock.now(), &o);
        let moves = rebalance(&s, clock.now());
        assert_eq!(moves, vec![TokenMove { from: Holder::Grant(a), to: Holder::Grant(b), n: 2, why: Why::Lend }]);
    }

    #[test]
    fn claims_follow_the_rule() {
        let clock = Fake::default();
        let cfg = even(16);
        let mut s = ready(&clock);
        s.request(spec("a", "a"), clock.now());
        let a = grant_all(&mut s, clock.now())[0].clone();
        s.start(&a, 1);
        let g = |s: &State| s.grant(&a).cloned().expect("held");
        assert_eq!(g(&s).claim(clock.now(), &cfg), 16, "young");
        clock.advance(Duration::from_secs(10));
        let mut o = obs(2.5);
        o.grants.insert(a.clone(), GrantObservation { group_alive: true, live: 2.5, ended: 0.0, rss_mb: 0, fifo_bytes: Some(12) });
        s.observe(clock.now(), &o);
        // 15 bytes, 12 idle: 3 in use; ceil(2.5) + 1 = 4.
        assert_eq!(g(&s).claim(clock.now(), &cfg), 4);
        o.grants.insert(a.clone(), GrantObservation { group_alive: true, live: 2.5, ended: 0.0, rss_mb: 0, fifo_bytes: Some(0) });
        s.observe(clock.now(), &o);
        assert_eq!(g(&s).claim(clock.now(), &cfg), 16, "an empty FIFO claims its allot");
    }

    #[test]
    fn an_adopted_grant_claims_its_cores_and_neither_lends_nor_borrows() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let id = GrantId::new("old", 3);
        s.adopt(spec("a", "a"), &Adopt { id: id.clone(), pgid: 9, cores: 10 }, clock.now()).expect("adopted");
        let mut o = obs(1.0);
        o.grants.insert(id.clone(), GrantObservation { group_alive: true, live: 1.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(9) });
        s.observe(clock.now(), &o);
        assert_eq!(s.grant(&id).map(|g| g.claim(clock.now(), &s.cfg)), Some(10));
        assert_eq!(s.pool(), 6);
        s.request(spec("b", "b"), clock.now());
        assert_eq!(admit(&s, clock.now()).first().map(|g| (g.from_pool, g.loans.len())), Some((6, 0)));
    }

    #[test]
    fn grant_ids_carry_the_boot_prefix() {
        let mut s = State::new(even(4), "c0ffee");
        assert_eq!(s.request(spec("a", "k"), Fake::default().now()).to_string(), "c0ffee-1");
    }

    fn pool_and_allots(s: &State) -> u32 {
        s.pool() + s.grants().map(Held::allot).sum::<u32>()
    }

    #[test]
    fn the_same_adopt_twice_answers_the_grant_held_and_takes_nothing() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let adopt = Adopt { id: GrantId::new("a0", 3), pgid: 9, cores: 6 };
        let first = s.adopt(spec("a", "a"), &adopt, clock.now()).expect("adopted");
        assert_eq!(first, Adopted { id: adopt.id.clone(), cores: 6, again: false });
        let again = s.adopt(spec("a", "a"), &adopt, clock.now()).expect("the same adopt");
        assert_eq!(again, Adopted { id: adopt.id.clone(), cores: 6, again: true });
        assert_eq!(s.pool(), 10);
        assert_eq!(pool_and_allots(&s), 16);
    }

    #[test]
    fn an_adopt_over_a_held_id_or_group_is_refused_and_conserves_tokens() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut a = spec("a", "a");
        a.cores_max = 8;
        s.request(a, clock.now());
        let live = grant_all(&mut s, clock.now())[0].clone();
        s.start(&live, 50);
        let own = s.adopt(spec("x", "x"), &Adopt { id: live.clone(), pgid: 51, cores: 4 }, clock.now());
        assert_eq!(own, Err(AdoptRefused::IdHeld(live.clone())), "a live grant of this boot");
        let same = s.adopt(spec("x", "x"), &Adopt { id: live.clone(), pgid: 50, cores: 4 }, clock.now());
        assert_eq!(same, Err(AdoptRefused::IdHeld(live.clone())), "not adopted: never replaced, even with its own group");
        let unknown = GrantId::new("b0", 99);
        let mine = s.adopt(spec("x", "x"), &Adopt { id: unknown.clone(), pgid: 51, cores: 4 }, clock.now());
        assert_eq!(mine, Err(AdoptRefused::ThisBoot(unknown)), "an id this daemon gave and no longer holds");
        let old = Adopt { id: GrantId::new("a0", 1), pgid: 60, cores: 4 };
        s.adopt(spec("o", "o"), &old, clock.now()).expect("adopted");
        let other_group = Adopt { pgid: 61, ..old.clone() };
        assert_eq!(s.adopt(spec("o", "o"), &other_group, clock.now()), Err(AdoptRefused::IdHeld(old.id.clone())));
        let same_group = Adopt { id: GrantId::new("a0", 2), pgid: 50, cores: 4 };
        assert_eq!(s.adopt(spec("y", "y"), &same_group, clock.now()), Err(AdoptRefused::GroupHeld { pgid: 50, by: live.clone() }));
        assert_eq!(s.grant(&live).map(|g| (g.allot(), g.pgid, g.adopted)), Some((8, Some(50), false)));
        assert_eq!(s.pool(), 4);
        let full = Adopt { id: GrantId::new("a0", 4), pgid: 70, cores: 9 };
        assert_eq!(s.adopt(spec("z", "z"), &full, clock.now()).map(|a| a.cores), Ok(4), "clamped to the pool");
        assert_eq!(pool_and_allots(&s), 16);
    }

    /// After cores were given back, the wrappers ask for more than there is. All are adopted, and
    /// nothing starts until what they hold is within the budget again.
    #[test]
    fn a_build_adopted_with_the_pool_empty_holds_one_token_over_the_budget() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let ids: Vec<GrantId> = (1..=6)
            .map(|i| {
                let a = Adopt { id: GrantId::new("a0", u64::from(i)), pgid: i, cores: 6 };
                s.adopt(spec(&format!("l{i}"), "k"), &a, clock.now()).expect("adopted").id
            })
            .collect();
        assert_eq!(s.grants().map(|g| g.cores).collect::<Vec<_>>(), [6, 6, 4, 1, 1, 1]);
        assert_eq!((s.pool(), s.over()), (0, 3));
        let mut w = spec("w", "w");
        w.cores_min = 1;
        s.request(w, clock.now());
        for (i, held) in [(3, (0, 2)), (2, (2, 0)), (4, (3, 0))] {
            assert_eq!(admit(&s, clock.now()).len(), usize::from(s.pool() > 0));
            s.end(&ids[i]);
            assert_eq!((s.pool(), s.over()), held);
        }
    }

    /// The halt on and the load over 2.5 × 16.
    fn halt(s: &mut State, clock: &Fake, o: &mut Observation) {
        s.cfg.halt = true;
        o.load1 = Some(41.0);
        clock.advance(Duration::from_secs(1));
        s.observe(clock.now(), o);
        assert!(s.halted());
    }

    #[test]
    fn while_halted_admit_starts_nothing_until_the_load_is_down() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        // A grant without a jobserver claims its 4 cores; it alone runs 21 cores, so `E` stays 0 and
        // 12 cores are free: only the halt holds the waiter.
        let mut busy = spec("busy", "busy");
        busy.cores_max = 4;
        busy.jobserver = false;
        s.request(busy, clock.now());
        let g = grant_all(&mut s, clock.now())[0].clone();
        s.start(&g, 10);
        let w = s.request(spec("w", "w"), clock.now());
        let mut o = obs(0.0);
        o.grants.insert(g.clone(), GrantObservation { group_alive: true, live: 21.0, ended: 0.0, rss_mb: 1000, fifo_bytes: None });
        halt(&mut s, &clock, &mut o);
        assert!(s.external() < 1e-9);
        assert_eq!(s.free_cores(clock.now()), 12);
        let (got, why) = admit_explained(&s, clock.now());
        assert_eq!(got, [], "halted: nothing starts");
        assert!(why[&w].contains("starts halted"), "{}", why[&w]);
        // Over four fifths of the limit it is still halted; at that it starts again.
        let mut at = |load: f64| {
            o.load1 = Some(load);
            clock.advance(Duration::from_secs(1));
            s.observe(clock.now(), &o);
            admit(&s, clock.now())
        };
        assert_eq!(at(33.0), []);
        assert_eq!(at(32.0).first().map(|g| g.waiter.clone()), Some(w));
    }

    #[test]
    fn while_halted_rebalance_repays_but_makes_no_loan() {
        // A repayment: the lender wants (empty FIFO), its borrower has 5 idle bytes.
        let clock = Fake::default();
        let (mut s, l) = lending_setup(&clock);
        s.request(spec("b", "b"), clock.now());
        let g = admit(&s, clock.now());
        let b = s.apply_grant(&g[0], &g[0].loans, clock.now()).expect("granted").id;
        s.start(&b, 200);
        let mut o = obs(0.0);
        o.grants.insert(l.clone(), GrantObservation { group_alive: true, live: 4.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(0) });
        o.grants.insert(b.clone(), GrantObservation { group_alive: true, live: 4.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(5) });
        halt(&mut s, &clock, &mut o);
        assert_eq!(rebalance(&s, clock.now()), vec![TokenMove { from: Holder::Grant(b), to: Holder::Grant(l), n: 5, why: Why::Repay }]);

        // A loan: `a` has 8 idle bytes, `b` wants and may borrow. Without the halt it borrows 2.
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut a = spec("a", "a");
        a.cores_max = 10;
        s.request(a, clock.now());
        let a = grant_all(&mut s, clock.now())[0].clone();
        s.start(&a, 1);
        clock.advance(Duration::from_secs(3));
        let mut b = spec("b", "b");
        b.cores_max = 8;
        s.request(b, clock.now());
        let b = grant_all(&mut s, clock.now())[0].clone();
        s.start(&b, 2);
        clock.advance(Duration::from_secs(11));
        let mut o = obs(4.0);
        o.grants.insert(a, GrantObservation { group_alive: true, live: 1.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(9) });
        o.grants.insert(b, GrantObservation { group_alive: true, live: 3.0, ended: 0.0, rss_mb: 0, fifo_bytes: Some(0) });
        s.observe(clock.now(), &o);
        assert_eq!(rebalance(&s, clock.now()).iter().map(|m| m.why).collect::<Vec<_>>(), [Why::Lend], "a loan without the halt");
        halt(&mut s, &clock, &mut o);
        assert_eq!(rebalance(&s, clock.now()), [], "no loan while halted");
    }

    #[test]
    fn an_alone_run_waits_until_outside_load_is_under_one_core() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut t = spec("t", "timing");
        t.alone = true;
        let id = s.request(t, clock.now());
        let mut c = spec("c", "c");
        // A waiter that could start on its own: only the alone run's wait holds it.
        c.cores_min = 1;
        c.cores_max = 2;
        s.request(c, clock.now());
        // External load of 1.0 over a full window: not under one core.
        for _ in 0..10 {
            clock.advance(Duration::from_secs(1));
            s.observe(clock.now(), &obs(1.0));
        }
        let (got, why) = admit_explained(&s, clock.now());
        assert_eq!(got, [], "nothing starts, the other waiter included");
        assert!(why[&id].starts_with("alone run waiting for outside load"), "{}", why[&id]);
        for _ in 0..10 {
            clock.advance(Duration::from_secs(1));
            s.observe(clock.now(), &obs(0.9));
        }
        let got = admit(&s, clock.now());
        assert_eq!(got.iter().map(|g| (&g.waiter, g.from_pool)).collect::<Vec<_>>(), [(&id, 16)]);
        s.apply_grant(&got[0], &[], clock.now()).expect("granted");
        let claims: u32 = s.grants().map(|g| g.claim(clock.now(), &s.cfg)).sum();
        assert!(s.external().floor() + f64::from(claims) <= 16.0, "invariant 1 at an alone grant");
    }

    /// Regression (review of #818): shorter builds sorted ahead of an alone waiter by `est_time`
    /// kept starting, so with a new one every 20 s the alone run was never granted.
    #[test]
    fn a_waiting_alone_run_is_not_passed_by_builds_that_came_after_it() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let mut early = spec("e", "early");
        early.cores_max = 4;
        early.est = Some(Estimate { wall_floor_s: 10.0, p50_cpu_s: 10.0 });
        let early = s.request(early, clock.now());
        clock.advance(Duration::from_secs(1));
        let mut t = spec("t", "timing");
        t.alone = true;
        let alone = s.request(t, clock.now());
        clock.advance(Duration::from_secs(1));
        let mut late = spec("l", "late");
        late.cores_max = 4;
        late.est = Some(Estimate { wall_floor_s: 10.0, p50_cpu_s: 10.0 });
        let late = s.request(late, clock.now());
        s.observe(clock.now(), &obs(0.0));
        let got = admit(&s, clock.now());
        assert_eq!(got.iter().map(|g| &g.waiter).collect::<Vec<_>>(), [&early], "the one that came before the alone run goes");
        s.apply_grant(&got[0], &[], clock.now()).expect("granted");
        // The early build runs; the alone run drains and nothing else starts.
        clock.advance(Duration::from_secs(3));
        let (got, why) = admit_explained(&s, clock.now());
        assert_eq!(got, []);
        assert!(why[&alone].starts_with("alone run draining"), "{}", why[&alone]);
        assert!(why[&late].starts_with("behind alone run"), "{}", why[&late]);
    }

    #[test]
    fn after_an_idle_spell_external_load_reads_from_a_full_window() {
        // The sampler runs whenever the daemon is up: a request after an idle minute sees the
        // window's load, not one sample's, and doesn't wait for a new window.
        let clock = Fake::default();
        let mut s = ready(&clock);
        for i in 0..60 {
            clock.advance(Duration::from_secs(1));
            s.observe(clock.now(), &obs(if i < 54 { 0.0 } else { 10.0 }));
        }
        clock.advance(Duration::from_secs(1));
        s.observe(clock.now(), &obs(0.0));
        let mut a = spec("a", "a");
        a.est = None;
        s.request(a, clock.now());
        // The window: six samples at 10 and four at 0, the last of them now. E = 6: 10 cores free.
        assert!((s.external() - 6.0).abs() < 1e-9, "{}", s.external());
        assert_eq!(admit(&s, clock.now()).first().map(|g| g.from_pool), Some(10));
    }

    #[test]
    fn a_grant_estimated_over_120_s_at_its_allot_does_not_borrow() {
        let with = |wall_floor_s: f64| {
            let clock = Fake::default();
            let (mut s, _) = lending_setup(&clock);
            let mut b = spec("b", "b");
            b.est = Some(Estimate { wall_floor_s, p50_cpu_s: 300.0 });
            s.request(b, clock.now());
            admit(&s, clock.now()).len()
        };
        assert_eq!(with(120.0), 1, "120 s at 12 cores: borrows");
        assert_eq!(with(121.0), 0, "121 s: no loan, and the pool is empty");
    }

    #[test]
    fn bytes_read_beyond_a_loan_are_put_back() {
        let clock = Fake::default();
        let (mut s, l) = lending_setup(&clock);
        s.request(spec("b", "b"), clock.now());
        let g = admit(&s, clock.now());
        assert_eq!(g[0].loans, vec![(l.clone(), 12)]);
        let made = s.apply_grant(&g[0], &[(l.clone(), 10), (l.clone(), 4)], clock.now()).expect("granted");
        assert_eq!(made.put_back, vec![TokenMove { from: Holder::Pool, to: Holder::Grant(l.clone()), n: 2, why: Why::Repay }]);
        assert_eq!(s.grant(&made.id).map(Held::allot), Some(12));
        assert_eq!(s.grant(&l).map(|g| g.fifo_bytes), Some(1));
        assert_eq!(pool_and_allots(&s), 16);
    }

    /// An overdue waiter that lacks only cores reserves them, though another overdue one that its
    /// serial key holds comes before it: a younger build that needs less doesn't take them.
    #[test]
    fn an_overdue_waiter_behind_a_held_one_still_reserves_cores() {
        let clock = Fake::default();
        let mut s = ready(&clock);
        let build = |lane: &str, min: u32, max: u32| {
            let mut b = spec(lane, lane);
            (b.cores_min, b.cores_max, b.jobserver, b.est) = (min, max, false, None);
            b
        };
        s.request(build("a", 14, 14), clock.now());
        let running = grant_all(&mut s, clock.now()).pop().expect("granted");
        s.start(&running, 50);
        let mut held = build("held", 1, 1);
        held.serial_key = Some("/w/a/target".into());
        s.request(held, clock.now());
        let next = s.request(build("next", 4, 4), clock.now());
        clock.advance(Duration::from_secs(1));
        let small = s.request(build("small", 1, 1), clock.now());
        clock.advance(Duration::from_secs(200));
        assert_eq!(admit(&s, clock.now()).first().map(|g| &g.waiter), Some(&small), "not overdue yet: the small one fits");
        clock.advance(Duration::from_secs(99));
        let (got, why) = admit_explained(&s, clock.now());
        assert_eq!(got, [], "{why:?}");
        assert!(why[&small].starts_with(&format!("behind {next}, which reserves")), "{}", why[&small]);
    }

    /// Outside load that never ends holds a build for [`Config::overdue`] at most: then it starts
    /// alone with what is left, one core at least, though starts are halted; the next one waits.
    #[test]
    fn an_overdue_build_starts_whatever_runs_outside() {
        for (cpus, busy, cores) in [(16, 13.0, 3), (16, 40.0, 1), (4, 3.5, 1), (2, 2.0, 1), (1, 1.0, 1)] {
            let clock = Fake::default();
            let mut s = State::new(Config { halt: true, ..even(cpus) }, "b0");
            let mut a = spec("a", "a");
            (a.cores_min, a.cores_max) = (4.min(cpus), cpus);
            let id = s.request(a, clock.now());
            let mut later = spec("b", "b");
            (later.cores_min, later.cores_max) = (1, cpus);
            let mut waited = 0;
            let got = loop {
                let load1 = (busy >= f64::from(cpus)).then_some(3.0 * busy);
                s.observe(clock.now(), &Observation { load1, ..obs(busy) });
                let got = admit(&s, clock.now());
                if !got.is_empty() || waited > 300 {
                    break got;
                }
                clock.advance(Duration::from_secs(1));
                waited += 1;
            };
            let at = format!("{cpus} CPUs, {busy} busy: after {waited} s");
            assert_eq!(got.iter().map(|g| (&g.waiter, g.from_pool)).collect::<Vec<_>>(), [(&id, cores)], "{at}");
            assert!(waited == 300 || f64::from(cpus) > busy, "{at}: the bound, unless a core was free");
            s.apply_grant(&got[0], &[], clock.now()).expect("granted with less than its cores_min");
            s.request(later, clock.now());
            clock.advance(Duration::from_secs(400));
            s.observe(clock.now(), &obs(busy.max(f64::from(cpus))));
            assert_eq!(admit(&s, clock.now()), [], "{at}: one at a time");
        }
    }

    /// One core with any outside load at all: `1 − E` rounds down to 0, and no build ever started.
    #[test]
    fn on_one_core_a_little_outside_load_holds_nothing_up() {
        let clock = Fake::default();
        let mut s = State::new(even(1), "b0");
        let mut a = spec("a", "a");
        (a.cores_min, a.cores_max) = (1, 1);
        s.request(a, clock.now());
        for _ in 0..11 {
            s.observe(clock.now(), &obs(0.3));
            clock.advance(Duration::from_secs(1));
        }
        assert_eq!(grant_all(&mut s, clock.now()).len(), 1);
    }

    /// One second of a daemon whose builds each run `secs` and then end: what a stream does.
    struct Stream {
        clock: Fake,
        s: State,
        busy: f64,
        /// The part of each grant's cores the sampler misses.
        missed: f64,
        mem: u64,
        ends: Vec<(u32, GrantId)>,
        t: u32,
    }

    impl Stream {
        fn new(cpus: u32, busy: f64) -> Stream {
            let clock = Fake::default();
            let mut s = State::new(even(cpus), "b0");
            s.observe(clock.now(), &obs(busy));
            clock.advance(Duration::from_secs(10));
            s.observe(clock.now(), &obs(busy));
            Stream { clock, s, busy, missed: 0.0, mem: 64_000, ends: Vec::new(), t: 0 }
        }

        /// A second passes; what starts runs `secs`. Returns what started.
        fn second(&mut self, secs: u32) -> Vec<GrantId> {
            self.clock.advance(Duration::from_secs(1));
            self.t += 1;
            let now = self.clock.now();
            for (_, id) in self.ends.extract_if(.., |(t, _)| *t <= self.t) {
                self.s.end(&id);
            }
            let ours: u32 = self.s.grants().map(Held::allot).sum();
            let busy = self.busy + self.missed * f64::from(ours);
            self.s.observe(now, &Observation { mem_available_mb: Some(self.mem), ..obs(busy) });
            let got = grant_all(&mut self.s, now);
            for id in &got {
                self.s.start(id, self.t);
                self.ends.push((self.t + secs, id.clone()));
            }
            got
        }

        /// Seconds until `id` starts, each second's arrivals made by `arrive`.
        fn until(&mut self, id: &GrantId, secs: u32, cap: u32, mut arrive: impl FnMut(&mut State, u32, Instant)) -> u32 {
            for waited in 1..=cap {
                let (t, now) = (self.t, self.clock.now());
                arrive(&mut self.s, t, now);
                if self.second(secs).contains(id) {
                    return waited;
                }
            }
            panic!("not started after {cap} s: {:?}", admit_explained(&self.s, self.clock.now()).1.get(id));
        }
    }

    /// waaagh#865's review: an overdue speculative build started on the 2 cores outside load left,
    /// seconds before there was room for the red-main fix ahead of it, which waited for all of it.
    #[test]
    fn an_overdue_build_does_not_start_before_a_higher_priority_that_lacks_cores() {
        let mut w = Stream::new(16, 14.0);
        let build = |lane: &str, priority: Priority| {
            let mut b = spec(lane, lane);
            b.priority = priority;
            b
        };
        let low = w.s.request(build("low", Priority::Speculative), w.clock.now());
        let mut high = None;
        for t in 1..=330 {
            w.busy = if t < 310 { 14.0 } else { 11.0 };
            if t == 290 {
                high = Some(w.s.request(build("high", Priority::RedMain), w.clock.now()));
            }
            let got = w.second(900);
            assert!(!got.contains(&low), "the speculative build went first, at {t} s");
            if high.as_ref().is_some_and(|h| got.contains(h)) {
                assert!((310..=320).contains(&t), "red main starts once 4 cores are free: {t} s");
                return;
            }
        }
        panic!("red main never started");
    }

    /// waaagh#865's review: a build that needs a target folder and a resource, beside a stream of
    /// builds that each take one of them in turn, so that both were never free at once.
    #[test]
    fn an_overdue_build_reserves_the_key_and_the_resource_it_needs() {
        let mut w = Stream::new(16, 0.0);
        let build = |lane: &str, key: bool, port: bool| {
            let mut b = spec(lane, lane);
            (b.cores_min, b.cores_max) = (1, 1);
            b.serial_key = key.then(|| "/w/shared/target".to_owned());
            b.resources = if port { vec!["port:5432".to_owned()] } else { Vec::new() };
            b
        };
        let stream = |s: &mut State, t: u32, now: Instant| {
            if t.is_multiple_of(10) {
                s.request(build(&format!("s{t}"), t.is_multiple_of(20), !t.is_multiple_of(20)), now);
            }
        };
        for _ in 0..30 {
            let (t, now) = (w.t, w.clock.now());
            stream(&mut w.s, t, now);
            w.second(16);
        }
        let both = w.s.request(build("both", true, true), w.clock.now());
        let waited = w.until(&both, 16, 7200, stream);
        assert!((300..=330).contains(&waited), "the 5 minutes, then what runs: {waited} s");
    }

    /// waaagh#865's review: on 16 GB with 12,000 MB available a cargo build's 4,096 MB never fit
    /// beside a floor of 8,192.
    #[test]
    fn a_small_host_has_room_for_a_build_beside_the_floor() {
        let mut w = Stream::new(4, 0.0);
        w.s.cfg.host_memory(16_384);
        assert_eq!(w.s.cfg.floor_mem_mb, 4_096);
        let mut a = spec("a", "a");
        (a.cores_min, a.cores_max, a.peak_mb) = (1, 4, 4_096);
        w.s.request(a, w.clock.now());
        w.mem = 12_000;
        assert_eq!(w.second(20).len(), 1, "12,000 less the floor fits 4,096");
        let mut big = even(16);
        big.host_memory(128 << 10);
        assert_eq!(big.floor_mem_mb, 8_192, "unchanged from 32 GB up");
    }

    /// waaagh#865's second review: a build larger than the host started alone, whatever memory was
    /// free, and drained the host for it before a red-main fix. It only waits, holding nothing up.
    #[test]
    fn a_build_larger_than_the_host_waits_and_holds_nothing_up() {
        let mut w = Stream::new(16, 0.0);
        w.s.cfg.host_memory(16_384);
        let build = |lane: &str, priority: Priority, peak_mb: u64| {
            let mut b = spec(lane, lane);
            (b.cores_min, b.cores_max, b.priority, b.peak_mb) = (2, 2, priority, peak_mb);
            b
        };
        w.mem = 500;
        let huge = w.s.request(build("huge", Priority::Speculative, 13_000), w.clock.now());
        assert!((0..20).all(|_| w.second(60).is_empty()), "with 500 MB free");
        w.mem = 14_000;
        for t in 0..80 {
            if u32::is_multiple_of(t, 10) {
                w.s.request(build(&format!("s{t}"), Priority::Normal, 500), w.clock.now());
            }
            assert!(!w.second(60).contains(&huge));
        }
        let red = w.s.request(build("red", Priority::RedMain, 100), w.clock.now());
        assert!(w.until(&red, 60, 10, |_, _, _| {}) <= 10);
    }

    /// waaagh#865's second review: the sampler misses half the CPU of the daemon's own builds, which
    /// reads as outside load. Overdue builds passed the alone run for as long as any of them ran.
    #[test]
    fn an_alone_run_is_not_passed_because_of_cpu_missed_in_our_own_builds() {
        let mut w = Stream::new(16, 0.2);
        w.missed = 0.5;
        let two = |lane: &str| {
            let mut b = spec(lane, lane);
            (b.cores_min, b.cores_max, b.jobserver) = (2, 2, false);
            b
        };
        let stream = |s: &mut State, t: u32, now: Instant| {
            if t.is_multiple_of(20) {
                s.request(two(&format!("s{t}")), now);
            }
        };
        for t in 0..600 {
            let now = w.clock.now();
            stream(&mut w.s, t, now);
            w.second(if t == 580 { 400 } else { 60 });
        }
        let mut t = spec("t", "timing");
        t.alone = true;
        let alone = w.s.request(t, w.clock.now());
        let waited = w.until(&alone, 60, 8000, stream);
        assert!(waited <= 400, "what ran, then a window without builds: {waited} s");
    }

    /// waaagh#865's review: an ordinary build behind an alone run that outside load of 1.5 cores
    /// keeps from starting. Once overdue it goes; before that, and at a lower priority, it waits.
    #[test]
    fn an_alone_run_that_outside_load_holds_does_not_hold_an_overdue_build() {
        for (priority, goes) in [(Priority::Normal, true), (Priority::Speculative, false)] {
            let mut w = Stream::new(16, 1.5);
            let mut t = spec("t", "timing");
            t.alone = true;
            let alone = w.s.request(t, w.clock.now());
            w.clock.advance(Duration::from_secs(1));
            let mut b = spec("b", "b");
            b.priority = priority;
            let b = w.s.request(b, w.clock.now());
            let mut at = None;
            for t in 0..900 {
                let got = w.second(20);
                assert!(!got.contains(&alone), "never beside outside load");
                if got.contains(&b) {
                    at = at.or(Some(t));
                }
            }
            assert_eq!(at.is_some(), goes, "{priority:?}");
            assert!(at.is_none_or(|t| (295..=305).contains(&t)), "{at:?}");
            // The load gone, the alone run starts.
            w.busy = 0.0;
            assert!((0..12).any(|_| w.second(20).contains(&alone)), "{priority:?}");
        }
    }

    /// With 13 of 16 cores used outside, no end of a grant frees the 4 an overdue build asks for. It
    /// starts beside the others on what there is, and grows from the pool as cores free up.
    #[test]
    fn an_overdue_build_starts_short_beside_others_and_grows() {
        let mut w = Stream::new(16, 13.0);
        let mut small = spec("small", "small");
        (small.cores_min, small.cores_max, small.jobserver) = (2, 2, false);
        w.s.request(small, w.clock.now());
        let small = w.second(100_000).pop().expect("two cores are free");
        let long = w.s.request(spec("long", "long"), w.clock.now());
        w.until(&long, 100_000, 310, |_, _, _| {});
        assert!(w.s.grant(&small).is_some(), "the small one still runs");
        assert_eq!(w.s.grant(&long).map(Held::allot), Some(1));
        let fifo = |s: &State, bytes: u32, busy: f64, id: &GrantId| {
            let live = f64::from(s.grant(id).map_or(0, Held::allot) - bytes);
            let g = GrantObservation { group_alive: true, live, ended: 0.0, rss_mb: 0, fifo_bytes: Some(bytes) };
            Observation { grants: [(id.clone(), g)].into(), ..obs(busy + live) }
        };
        let grow = |w: &mut Stream, bytes: u32, busy: f64| {
            for _ in 0..11 {
                w.clock.advance(Duration::from_secs(1));
                let o = fifo(&w.s, bytes, busy, &long);
                w.s.observe(w.clock.now(), &o);
            }
            let now = w.clock.now();
            for m in rebalance(&w.s, now) {
                assert_eq!((&m.from, m.why), (&Holder::Pool, Why::Grow));
                w.s.apply_move(&m, m.n, now);
            }
            assert_eq!(pool_and_allots(&w.s), 16);
            w.s.grant(&long).map(Held::allot)
        };
        w.s.end(&small);
        assert_eq!(grow(&mut w, 0, 13.0), Some(3), "what outside load leaves");
        assert_eq!(grow(&mut w, 1, 0.0), Some(3), "it has a token to spare");
        let mut other = spec("other", "other");
        (other.cores_min, other.cores_max) = (16, 16);
        let mut red = other.clone();
        (red.lane, red.priority) = ("red".into(), Priority::RedMain);
        let red = w.s.request(red, w.clock.now());
        assert_eq!(grow(&mut w, 0, 0.0), Some(3), "a higher priority waits: not at all");
        w.s.cancel(Some(&red), None);
        let other = w.s.request(other, w.clock.now());
        assert_eq!(grow(&mut w, 0, 0.0), Some(4), "someone waits: to its minimum");
        w.s.cancel(Some(&other), None);
        assert_eq!(grow(&mut w, 0, 0.0), Some(16), "no one waits: to its most");
    }
}
