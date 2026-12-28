//! Model test (tear-pbt, docs/build-scheduler.md section 4, "The model"): the daemon's loop driven
//! by a fake clock and fake builds, each a list of phases `(seconds, parallelism, takes_tokens)`, with
//! external load, lost connections, waiters that leave and come back, and FIFO reads that race the
//! build, adopts (repeated, and over held ids and groups), reads that take more than asked, and samples
//! whose busy cores could not be read. After every step it checks:
//!
//! 1. At every grant, alone grants included, `⌊E⌋ + Σ claim ≤ B`: outside load counts in whole cores,
//!    so an alone grant, which takes `B`, waits for `E < 1` (the owner's decision of 2026-12-21).
//!    Every other grant also keeps `E + Σ claim ≤ B`, since `free` rounds `B − E` down, except one
//!    core for a build with no other grant. The one grant that may pass `⌊E⌋ + Σ claim ≤ B` is an
//!    overdue build's, with no other grant and one core. On hosts of 1, 2, 4 and 16 cores, with a
//!    budget `B` of 1, 1.2 (the daemon's own) and 2 tokens a core.
//! 3. No two grants share a serial key or a resource; nothing runs beside an alone grant.
//! 4. Every waiter has one of three priorities. No waiter passes one of its own priority that came
//!    before it and has waited `Config::overdue`, or one of a higher priority that could have had its
//!    cores or that it started short before, but for what holds that one alone back: its serial key, a
//!    resource, memory, or an alone run. And none takes a key or a resource that an overdue one before
//!    it needs while another grant holds its key or a resource.
//!    With a stream of short builds that never ends, a long one starts within `overdue` and the time
//!    what runs then takes to end (`a_long_build_starts_within_a_bound_whatever_stream_and_load_it_meets`).
//! 5. A grant is freed in the tick after its connection is closed and its group is empty, not before,
//!    also when that tick's busy sample failed.
//! 9. The tokens held (FIFO bytes, implicit tokens, tokens in use) and the pool sum to `B`, and to one
//!    more for each build adopted with the pool empty, until as many came back (`over`). Each
//!    grant physically holds what the ledger says it does, adopts included: the same adopt again
//!    takes nothing, and a refused one changes nothing.
//!    A grant that gives idle cores back keeps one at least; without a FIFO only the count moves.
//! 10. Every loan is repaid to a live lender by the end of the borrower's grant.
//! 11. No grant lends within 10 s of being repaid.
//! 12. Memory (waaagh#852): the host has [`MEM`] MB, of which other programs take some and each
//!     build its resident set (half its peak in its first phase, then all of it). The first that came
//!     of the waiters memory holds, which the end of every running grant would make room for, is
//!     passed by at most `mem_pass_max` grants to waiters not themselves past that bound; by more only
//!     in a pause between its drains, or by one that it could start beside, with all made since the
//!     drain began (waaagh#871). As in the daemon, each `end`
//!     is followed by an admit before the next sample, and the room is the host's as of that sample
//!     ([`MEM`] less other programs and the floor), not the scheduler's sum.
//!     With a stream of builds that never ends, one that needs most of the memory starts all the same
//!     (`a_build_that_needs_most_of_the_memory_starts_whatever_stream_it_meets`).
//! 13. Liveness, after the actions: with outside load and memory gone, every waiter that could fit
//!     on the host runs, the held ones included, and the only ones left waiting need more than
//!     [`MEM`] less the floor; nothing waits behind them.
//!
//! 2, 6, 7 and 8 are about the host and the queue over time; 6 is the unit test
//! `a_disconnected_waiter_keeps_its_place_for_120_s` and 7 (the sampler runs whenever the daemon is
//! up) `after_an_idle_spell_external_load_reads_from_a_full_window`; the others wait for the daemon
//! (milestone 1's rest) and the baseline (milestone 2). Replay a failure with the
//! `PBT_REPLAY=tpbt2_...` it prints.

use std::collections::BTreeMap;
use std::time::Duration;

use tear_pbt::prelude::*;
use tear_pbt::property;
use waaagh_core::clock::{Clock, Fake};

use crate::history::Estimate;
use crate::protocol::{Adopt, GrantId, Kind, Priority};
use crate::sched::{Config, Grant, GrantObservation, Held, Holder, Observation, Spec, State, TokenMove, Waiter, Why, admit, rebalance};

#[derive(Clone, Debug)]
struct Phase {
    secs: u32,
    par: u32,
    tokens: bool,
}

#[derive(Clone, Debug)]
struct BuildSpec {
    test: bool,
    jobserver: bool,
    history: bool,
    alone: bool,
    cores_min: u32,
    cores_max: u32,
    lane: u32,
    /// Needs the one port, whatever its lane.
    port: bool,
    priority: Priority,
    peak_mb: u64,
    phases: Vec<Phase>,
}

#[derive(Clone, Debug)]
enum Act {
    Arrive(BuildSpec),
    /// Seconds pass: builds progress, the daemon samples and ticks once a second.
    Run(u32),
    /// The wrapper of the n-th running grant is killed: its group lives on for a few seconds.
    Kill(u32, u32),
    /// The n-th waiter's connection closes; it comes back after so many seconds (or never, past 120).
    Leave(u32, u32),
    /// External load changes.
    External(u32),
    /// Other programs now hold this many MB.
    ExternalMem(u32),
    /// The next FIFO reads lose this many bytes to a racing build.
    Race(u32),
    /// The next reads for a new grant take this many bytes more than asked.
    OverRead(u32),
    /// The host's busy cores can't be read in the next samples, this many.
    NoBusy(u32),
    /// A build of an earlier daemon is adopted with this many cores.
    Adopt(BuildSpec, u32),
    /// The n-th adopt from the last is sent again, as a wrapper retrying on a dropped connection does.
    AdoptAgain(u32),
    /// An adopt over the n-th grant: its id with another group, or another id with its group.
    AdoptOver(u32, bool),
}

fn phase() -> Gen<Phase> {
    gens::tuple((gens::u32_range(1..=20), gens::u32_range(1..=16), gens::bool())).map(|(secs, par, tokens)| Phase { secs, par, tokens })
}

fn build() -> Gen<BuildSpec> {
    gens::tuple((
        gens::frequency([(4, gens::constant(false)), (1, gens::constant(true))]),
        gens::frequency([(4, gens::constant(true)), (1, gens::constant(false))]),
        gens::frequency([(3, gens::constant(true)), (1, gens::constant(false))]),
        gens::frequency([(12, gens::constant(false)), (1, gens::constant(true))]),
        gens::u32_range(1..=4),
        gens::u32_range(1..=16),
        gens::tuple((
            gens::u32_range(0..=5),
            gens::frequency([(3, gens::constant(false)), (1, gens::constant(true))]),
            gens::frequency([
                (4, gens::constant(Priority::Normal)),
                (1, gens::constant(Priority::RedMain)),
                (1, gens::constant(Priority::Speculative)),
            ]),
            // Most fit beside others, some only alone, a few never: `MEM` less the floor is 31,808.
            gens::frequency([
                (8, gens::u32_range(200..=4_000)),
                (3, gens::u32_range(6_000..=24_000)),
                (1, gens::u32_range(30_000..=60_000)),
            ]),
        )),
        gens::vec(phase(), 1..=4),
    ))
    .map(|(test, jobserver, history, alone, cores_min, extra, (lane, port, priority, peak), phases)| BuildSpec {
        test,
        jobserver,
        history,
        alone,
        cores_min,
        cores_max: cores_min.saturating_add(extra).min(16),
        lane,
        port,
        priority,
        peak_mb: u64::from(peak),
        phases,
    })
}

fn acts() -> Gen<Vec<Act>> {
    let act = gens::frequency([
        (8, build().map(Act::Arrive)),
        (12, gens::u32_range(1..=15).map(Act::Run)),
        // Long enough for a waiter to be overdue.
        (1, gens::u32_range(60..=320).map(Act::Run)),
        (2, gens::tuple((gens::u32_range(0..=4), gens::u32_range(0..=4))).map(|(i, s)| Act::Kill(i, s))),
        (2, gens::tuple((gens::u32_range(0..=4), gens::u32_range(0..=200))).map(|(i, s)| Act::Leave(i, s))),
        (2, gens::u32_range(0..=6).map(Act::External)),
        (1, gens::u32_range(7..=20).map(Act::External)),
        (2, gens::u32_range(0..=16_000).map(Act::ExternalMem)),
        (2, gens::u32_range(0..=3).map(Act::Race)),
        (1, gens::u32_range(0..=2).map(Act::OverRead)),
        (2, gens::u32_range(1..=20).map(Act::NoBusy)),
        (1, gens::tuple((build(), gens::u32_range(1..=16))).map(|(b, c)| Act::Adopt(b, c))),
        (1, gens::u32_range(0..=4).map(Act::AdoptAgain)),
        (1, gens::tuple((gens::u32_range(0..=4), gens::bool())).map(|(i, id)| Act::AdoptOver(i, id))),
    ]);
    gens::vec(act, 0..=60)
}

/// Builds on a host short of memory: small ones that keep coming, large ones, some that never fit,
/// other programs that take a share, and adopted builds that may hold more than the host has.
/// [`acts`] seldom has two waiters past the bound at once (waaagh#880).
fn memory_acts() -> Gen<Vec<Act>> {
    let sized = |peak: Gen<u32>| {
        gens::tuple((build(), gens::u32_range(0..=11), peak)).map(|(b, lane, peak)| BuildSpec {
            alone: false,
            port: false,
            cores_max: b.cores_max.min(b.cores_min.saturating_add(1)),
            lane,
            peak_mb: u64::from(peak),
            ..b
        })
    };
    let act = gens::frequency([
        (8, sized(gens::u32_range(200..=4_000)).map(Act::Arrive)),
        (3, sized(gens::u32_range(12_000..=31_808)).map(Act::Arrive)),
        (1, sized(gens::u32_range(31_809..=50_000)).map(Act::Arrive)),
        (10, gens::u32_range(1..=30).map(Act::Run)),
        (1, gens::u32_range(0..=16_000).map(Act::ExternalMem)),
        (1, gens::u32_range(1..=30).map(Act::NoBusy)),
        (1, gens::tuple((sized(gens::u32_range(10_000..=60_000)), gens::u32_range(1..=4))).map(|(b, c)| Act::Adopt(b, c))),
    ]);
    gens::vec(act, 0..=60)
}

/// A fake build behind one grant: its FIFO's bytes and the tokens its processes hold.
#[derive(Debug)]
struct FakeBuild {
    spec: BuildSpec,
    phase: usize,
    left: u32,
    fifo: u32,
    in_use: u32,
    /// Wrapper killed: the group lives this many more seconds.
    dying: Option<u32>,
    done: bool,
}

impl FakeBuild {
    fn want(&self) -> Option<&Phase> {
        self.spec.phases.get(self.phase)
    }

    /// One second of work: take or return tokens to match the phase, report live cores.
    fn step(&mut self) -> f64 {
        let Some(p) = self.want().cloned() else {
            self.release();
            return 0.0;
        };
        let live = if self.spec.jobserver && p.tokens {
            let target = p.par.saturating_sub(1);
            while self.in_use < target && self.fifo > 0 {
                self.fifo -= 1;
                self.in_use += 1;
            }
            while self.in_use > target {
                self.in_use -= 1;
                self.fifo += 1;
            }
            f64::from(1 + self.in_use)
        } else {
            self.release();
            f64::from(p.par)
        };
        self.left = self.left.saturating_sub(1);
        if self.left == 0 {
            self.phase += 1;
            self.left = self.want().map_or(0, |p| p.secs);
        }
        live
    }

    fn release(&mut self) {
        self.fifo += self.in_use;
        self.in_use = 0;
    }

    fn held(&self) -> u32 {
        self.fifo + 1 + self.in_use
    }

    /// Resident memory while its group lives: half its peak in the first phase, then all of it.
    fn rss_mb(&self) -> u64 {
        if self.phase == 0 { self.spec.peak_mb / 2 } else { self.spec.peak_mb }
    }
}

struct World {
    clock: Fake,
    state: State,
    builds: BTreeMap<GrantId, FakeBuild>,
    /// Waiters' specs by id, and when a left waiter comes back.
    waiting: BTreeMap<GrantId, BuildSpec>,
    returns: Vec<(Duration, GrantId)>,
    external: u32,
    /// MB other programs hold.
    external_mem: u64,
    /// `external_mem` as of the daemon's last sample.
    sampled_external_mem: u64,
    /// At that sample more was resident than the host has, so it read 0 MB available: what other
    /// programs hold can't be told from it.
    overfull: bool,
    /// For each waiter, the grants that passed it while memory held it and draining could make room.
    passed: BTreeMap<GrantId, u32>,
    race: u32,
    over_read: u32,
    /// Samples to come whose busy cores can't be read.
    no_busy: u32,
    next_pgid: u32,
    /// Every adopt that was recorded, to send again.
    adopts: Vec<(Adopt, BuildSpec)>,
    next_old: u64,
    /// Last repayment of each lender, from the moves applied.
    repaid: BTreeMap<GrantId, Duration>,
    elapsed: Duration,
    grants_made: usize,
    loans_made: usize,
    repays: usize,
    alone_granted: usize,
    adopted_again: usize,
    /// A build was adopted with the pool empty.
    went_over: bool,
    adopts_refused: usize,
    held_past_bound: usize,
    two_past_bound: bool,
    was_overfull: bool,
    never_fit: usize,
    overdue_granted: usize,
    /// Builds over [`MEM`] less the floor that ran, once the state knew the host's memory.
    grew: usize,
    gave_back: usize,
    /// Closed grants freed in a tick whose busy sample failed.
    freed_no_busy: usize,
    /// Such a tick had a waiter past the memory bound.
    past_bound_no_busy: bool,
}

/// The hosts' cores, 16 most of the time.
const CORES: &[u32] = &[1, 2, 4, 16, 16, 16, 16, 16];
/// The host's memory, in MB.
const MEM: u64 = 40_000;

/// One grant's id, allot, cores and group.
type Ledger = (GrantId, u32, u32, Option<u32>);

fn to_spec(b: &BuildSpec, cores: u32) -> Spec {
    Spec {
        lane: format!("lane{}", b.lane),
        key: format!("k{}{}", b.lane, b.test),
        kind: if b.test { Kind::Test } else { Kind::Build },
        priority: b.priority,
        // As the daemon clamps a request's.
        cores_min: b.cores_min.min(cores),
        cores_max: b.cores_max.min(cores),
        peak_mb: b.peak_mb,
        learned_peak: false,
        alone: b.alone,
        resources: if b.port { vec!["port:5432".into()] } else { Vec::new() },
        serial_key: Some(format!("/w/lane{}/target", b.lane)),
        volume: None,
        jobserver: b.jobserver,
        est: b.history.then_some(Estimate { wall_floor_s: 20.0, p50_cpu_s: 200.0 }),
    }
}

/// The daemon's own settings half the time; else one token a core with starts 2 s apart and a whole
/// claim for 10 s, or two tokens a core and the halt on.
fn config(cores: u32, promise: u32) -> Config {
    let secs = Duration::from_secs;
    let mut cfg = Config::new(cores);
    cfg.host_memory(MEM);
    match promise {
        0 => Config { tokens: cores, start_gap: secs(2), young: secs(10), ..cfg },
        1 => {
            cfg.promise(u32::MAX);
            Config { halt: true, ..cfg }
        }
        _ => cfg,
    }
}

impl World {
    fn new(cores: u32, promise: u32) -> Self {
        let clock = Fake::default();
        let mut state = State::new(config(cores, promise), "a1");
        // The daemon's first full window.
        state.observe(clock.now(), &Observation { mem_available_mb: Some(MEM), ..Observation::default() });
        clock.advance(Duration::from_secs(10));
        state.observe(clock.now(), &Observation { mem_available_mb: Some(MEM), ..Observation::default() });
        World {
            clock,
            state,
            builds: BTreeMap::new(),
            waiting: BTreeMap::new(),
            returns: Vec::new(),
            external: 0,
            external_mem: 0,
            sampled_external_mem: 0,
            overfull: false,
            passed: BTreeMap::new(),
            race: 0,
            over_read: 0,
            no_busy: 0,
            next_pgid: 1000,
            adopts: Vec::new(),
            next_old: 0,
            repaid: BTreeMap::new(),
            elapsed: Duration::ZERO,
            grants_made: 0,
            loans_made: 0,
            repays: 0,
            alone_granted: 0,
            adopted_again: 0,
            went_over: false,
            adopts_refused: 0,
            held_past_bound: 0,
            two_past_bound: false,
            was_overfull: false,
            never_fit: 0,
            overdue_granted: 0,
            grew: 0,
            gave_back: 0,
            freed_no_busy: 0,
            past_bound_no_busy: false,
        }
    }

    /// The pool and every grant's allot, cores and group, to show a refused or repeated adopt
    /// changed nothing.
    fn ledger(&self) -> (u32, Vec<Ledger>) {
        (self.state.pool(), self.state.grants().map(|g| (g.id.clone(), g.allot(), g.cores, g.pgid)).collect())
    }

    /// An adopt: recorded with a fake build holding its cores: what the pool has, one at least.
    fn adopt(&mut self, b: &BuildSpec, cores: u32, step: usize) -> Result<(), String> {
        // Adopts come right after a restart, before anything is admitted: never beside an alone run.
        if self.state.grants().any(|g| g.spec.alone) {
            return Ok(());
        }
        self.next_old += 1;
        self.next_pgid += 1;
        let msg = Adopt { id: GrantId::new("a0", self.next_old), pgid: self.next_pgid, cores };
        let mut b = b.clone();
        b.alone = false;
        let mut spec = to_spec(&b, self.state.cfg.cpus);
        // The earlier daemon kept its grants apart: an adopted build has a key and resources of its own.
        spec.serial_key = Some(format!("/w/adopted{}/target", self.next_old));
        spec.resources.clear();
        let before = self.ledger();
        match self.state.adopt(spec, &msg, self.clock.now()) {
            Ok(a) if !a.again && a.cores == cores.min(before.0).max(1) => {
                let fifo = a.cores.saturating_sub(1);
                self.builds.insert(
                    a.id,
                    FakeBuild {
                        spec: b.clone(),
                        phase: 0,
                        left: b.phases.first().map_or(0, |p| p.secs),
                        fifo,
                        in_use: 0,
                        dying: None,
                        done: false,
                    },
                );
                self.adopts.push((msg, b));
                self.went_over |= before.0 == 0;
                Ok(())
            }
            other => Err(format!("step {step}: a fresh adopt of {cores} with a pool of {} answered {other:?}", before.0)),
        }
    }

    /// The same adopt again: the grant held is answered and nothing moves.
    fn adopt_again(&mut self, i: u32, step: usize) -> Result<(), String> {
        let Some((msg, b)) = self.adopts.len().checked_sub(1).and_then(|last| self.adopts.get(last - (i as usize).min(last))).cloned()
        else {
            return Ok(());
        };
        // A wrapper adopts only while its build runs.
        if self.state.grant(&msg.id).is_none() {
            return Ok(());
        }
        let before = self.ledger();
        let r = self.state.adopt(to_spec(&b, self.state.cfg.cpus), &msg, self.clock.now());
        if !r.as_ref().is_ok_and(|a| a.again && a.id == msg.id) || self.ledger() != before {
            return Err(format!("step {step}: adopt of {} again answered {r:?}", msg.id));
        }
        self.adopted_again += 1;
        Ok(())
    }

    /// An adopt over a held grant's id (with another group) or group (with another id): refused,
    /// and nothing changes.
    fn adopt_over(&mut self, i: u32, by_id: bool, step: usize) -> Result<(), String> {
        let n = self.state.grants().count().max(1);
        let Some((id, pgid)) = self.state.grants().nth(i as usize % n).map(|g| (g.id.clone(), g.pgid)) else { return Ok(()) };
        self.next_pgid += 1;
        self.next_old += 1;
        let msg = if by_id {
            Adopt { id, pgid: self.next_pgid, cores: 1 }
        } else if let Some(pgid) = pgid {
            Adopt { id: GrantId::new("a0", self.next_old), pgid, cores: 1 }
        } else {
            return Ok(());
        };
        let before = self.ledger();
        let any = BuildSpec {
            test: false,
            jobserver: true,
            history: true,
            alone: false,
            cores_min: 1,
            cores_max: 1,
            lane: 9,
            port: false,
            priority: Priority::Normal,
            peak_mb: 1000,
            phases: Vec::new(),
        };
        let r = self.state.adopt(to_spec(&any, self.state.cfg.cpus), &msg, self.clock.now());
        if r.is_ok() || self.ledger() != before {
            return Err(format!("step {step}: an adopt over a held grant ({msg:?}) answered {r:?}"));
        }
        self.adopts_refused += 1;
        Ok(())
    }

    fn holder(&mut self, h: &Holder) -> Option<&mut FakeBuild> {
        match h {
            Holder::Grant(id) => self.builds.get_mut(id),
            Holder::Pool => None,
        }
    }

    /// Reads up to `n` bytes without blocking, after the race takes its share.
    fn read(&mut self, id: &GrantId, n: u32) -> u32 {
        let race = self.race;
        let Some(b) = self.builds.get_mut(id) else { return 0 };
        let lost = race.min(b.fifo);
        b.fifo -= lost;
        b.in_use += lost;
        let got = n.min(b.fifo);
        b.fifo -= got;
        got
    }

    /// Applies `End` moves physically: the freed build is gone; its lenders' FIFOs get their bytes.
    fn ended(&mut self, moves: &[TokenMove], step: usize) -> Result<(), String> {
        for m in moves {
            if m.why != Why::End {
                return Err(format!("step {step}: a free proposed {m:?}"));
            }
            if let Holder::Grant(from) = &m.from {
                self.builds.remove(from);
            }
            if let Some(l) = self.holder(&m.to) {
                l.fifo += m.n;
            }
        }
        Ok(())
    }

    fn check(&self, step: usize) -> Result<(), String> {
        let s = &self.state;
        // 9: tokens conserved, physically and in the ledger.
        let ledger: u32 = s.grants().map(Held::allot).sum::<u32>() + s.pool();
        let b = s.cfg.budget() + s.over();
        if ledger != b || (s.over() > 0 && s.pool() > 0) {
            return Err(format!("step {step}: pool {} + Σ allot = {ledger}, not {b}, {} over", s.pool(), s.over()));
        }
        for g in s.grants() {
            let Some(b) = self.builds.get(&g.id) else { return Err(format!("step {step}: grant {} has no build", g.id)) };
            // An alone run holds every token and is given the host's real cores.
            let want = if g.spec.alone { g.allot().min(s.cfg.cpus) } else { g.allot() };
            if b.spec.jobserver && b.held() != want {
                return Err(format!("step {step}: grant {} holds {} tokens, the ledger says {want}", g.id, b.held()));
            }
        }
        let held: u32 = self.builds.iter().filter(|(id, _)| s.grant(id).is_some()).map(|(_, b)| b.held()).sum::<u32>() + s.pool();
        if held > b {
            return Err(format!("step {step}: {held} tokens held, over {b}"));
        }
        // 3: serial keys, resources, alone.
        let mut keys = std::collections::BTreeSet::new();
        let mut res = std::collections::BTreeSet::new();
        for g in s.grants() {
            if let Some(k) = &g.spec.serial_key
                && !keys.insert(k.clone())
            {
                return Err(format!("step {step}: two grants on {k}"));
            }
            for r in &g.spec.resources {
                if !res.insert(r.clone()) {
                    return Err(format!("step {step}: two grants hold {r}"));
                }
            }
        }
        if s.grants().any(|g| g.spec.alone) && s.grants().count() > 1 {
            return Err(format!("step {step}: a grant beside an alone run"));
        }
        // 10: no live grant lends to a grant that is gone.
        for g in s.grants() {
            if let Some(b) = g.lent.keys().find(|b| s.grant(b).is_none()) {
                return Err(format!("step {step}: {} still lends to {b}, which ended", g.id));
            }
        }
        Ok(())
    }

    /// 12: a grant to `to`, if it starts, passes every waiter memory holds. Counted for one that the
    /// end of every running grant would make room for, unless `to` is itself past the bound. Held
    /// is what the daemon saw: its last sample, less the grants' reservations. The room is the
    /// host's, as of that sample: [`MEM`] less what other programs held and the floor, whatever
    /// grants ended since. So an admit between an `end` and the next sample counts too.
    fn passes(&self, to: &GrantId) -> Vec<(GrantId, String)> {
        let past = |w: &Waiter| w.mem_passed >= self.state.cfg.mem_pass_max;
        if self.state.waiters().iter().any(|w| &w.id == to && past(w)) {
            return Vec::new();
        }
        let (held, free, room, seen) = self.held_by_memory();
        // Once one is past the bound the host drains for it, and what may start may pass the others.
        let first = held.iter().copied().filter(|w| past(w)).min_by_key(|w| (w.arrival, &w.id));
        held.into_iter()
            .filter(|w| i128::from(w.spec.peak_mb) <= room)
            .filter(|w| &w.id != to && first.is_none_or(|d| d.id == w.id && !self.may_pass(d, to, seen, false)))
            .map(|w| (w.id.clone(), format!("{free} MB free, {room} once all end, needs {}", w.spec.peak_mb)))
            .collect()
    }

    /// The waiters memory holds that, as far as the daemon can tell, the end of every grant would make
    /// room for; what is free; what would be then; and the most the daemon may take that for, in MB. The
    /// last two differ only when the sample was over full: then nothing says what other programs hold.
    fn held_by_memory(&self) -> (Vec<&Waiter>, i128, i128, i128) {
        let Some(available) = self.state.mem_available_mb() else { return (Vec::new(), 0, 0, 0) };
        let floor = i128::from(self.state.cfg.floor_mem_mb);
        let reserved: u64 = self.state.grants().map(|g| g.spec.peak_mb.saturating_sub(g.rss_mb)).sum();
        let free = i128::from(available) - i128::from(reserved) - floor;
        let room = i128::from(MEM.saturating_sub(self.sampled_external_mem)) - floor;
        let seen = if self.overfull { i128::from(MEM) - floor } else { room };
        let held = |w: &&Waiter| w.left_at.is_none() && (free + 1..=seen).contains(&i128::from(w.spec.peak_mb));
        (self.state.waiters().iter().filter(held).collect(), free, room, seen)
    }

    /// Whether a grant to `to` may pass `w`, though `w` is past the bound: its drain pauses (it is on
    /// for `mem_drain`, off for as long, on for twice that, ...), or `w` could still start once every
    /// grant from before this drain has ended. With `most`, on all the cores that what starts may hold.
    fn may_pass(&self, w: &Waiter, to: &GrantId, room: i128, most: bool) -> bool {
        let Some(past) = w.past_since else { return false };
        let since = self.clock.now().saturating_duration_since(past);
        let turn = |k: u32| self.state.cfg.mem_drain * 2u32.pow(k);
        // The drain of `turn(k)` begins once those before it and their pauses are over.
        let begins = |k: u32| (turn(k) * 2).saturating_sub(turn(0) * 2);
        let k = (0..20).rev().find(|k| begins(*k) <= since).unwrap_or(0);
        if since >= begins(k) + turn(k) {
            return true;
        }
        let Some(to) = self.state.waiters().iter().find(|o| &o.id == to) else { return false };
        let made = self.state.grants().filter(|g| g.granted_at >= past + begins(k)).map(|g| {
            let may = if most { g.spec.cores_max.min(self.state.cfg.cpus) } else { 0 };
            (g.spec.peak_mb.max(g.rss_mb), g.allot().max(may))
        });
        let (mb, cores) = made.fold((0, 0), |(m, c), (mb, n)| (m + mb, c + n));
        let own = if most { to.spec.cores_max.min(self.state.cfg.cpus) } else { 1 };
        let shares = |a: &Spec, b: &Spec| a.serial_key == b.serial_key || a.resources.iter().any(|r| b.resources.contains(r));
        !w.spec.alone
            && !to.spec.alone
            && !shares(&w.spec, &to.spec)
            && i128::from(mb + to.spec.peak_mb + w.spec.peak_mb) <= room
            && f64::from(cores + own + w.spec.cores_min) + self.state.external() <= f64::from(self.state.cfg.budget())
    }

    /// 4: why `g` may not start now, because of a waiter before it.
    fn passes_before(&self, g: &Grant) -> Option<String> {
        let s = &self.state;
        let now = self.clock.now();
        let me = s.waiters().iter().find(|w| w.id == g.waiter)?;
        // Past the memory bound it goes first whatever its place (12).
        if me.mem_passed >= s.cfg.mem_pass_max {
            return None;
        }
        let reserved: u64 = s.grants().map(|g| g.spec.peak_mb.saturating_sub(g.rss_mb)).sum();
        let free = s.mem_available_mb().map(|a| i128::from(a) - i128::from(reserved) - i128::from(s.cfg.floor_mem_mb));
        let shares = |a: &Spec, b: &Spec| {
            (a.serial_key.is_some() && a.serial_key == b.serial_key) || a.resources.iter().any(|r| b.resources.contains(r))
        };
        let late = |w: &Waiter| now.saturating_duration_since(w.arrival) >= s.cfg.overdue;
        let here = || s.waiters().iter().filter(|w| w.left_at.is_none());
        let before = |a: &Waiter, b: &Waiter| {
            a.spec.priority < b.spec.priority || (a.spec.priority == b.spec.priority && late(a) && (a.arrival, &a.id) < (b.arrival, &b.id))
        };
        // An alone run holds the others back, except an overdue one of its priority or a higher one
        // while outside load keeps the alone run itself from starting, with no grant running.
        let passable = s.grants().next().is_none() && s.external() >= s.cfg.alone_max_external;
        let behind_alone = |w: &Waiter| here().any(|a| a.spec.alone && !(passable && late(w) && w.spec.priority <= a.spec.priority));
        for w in here().filter(|w| !w.spec.alone && before(w, me) && !behind_alone(w)) {
            let held = s.grants().any(|h| shares(&h.spec, &w.spec));
            if held && late(w) && shares(&w.spec, &me.spec) {
                return Some(format!("takes what {} needs, which waited over {:?}", w.id, s.cfg.overdue));
            }
            let kept = here().any(|o| late(o) && before(o, w) && shares(&o.spec, &w.spec));
            if held || kept || free.is_some_and(|f| f < i128::from(w.spec.peak_mb)) {
                continue;
            }
            // The host drains for another, which `w` would keep out (12).
            let (by_memory, _, _, seen) = self.held_by_memory();
            let drain = by_memory.into_iter().filter(|d| d.mem_passed >= s.cfg.mem_pass_max).min_by_key(|d| (d.arrival, &d.id));
            if drain.is_some_and(|d| d.id != w.id && !self.may_pass(d, &w.id, seen, true)) {
                continue;
            }
            if late(w) {
                return Some(format!("passes {}, which waited over {:?}", w.id, s.cfg.overdue));
            }
            if g.short || g.from_pool >= w.spec.cores_min {
                return Some(format!("({:?}) starts before {} ({:?})", me.spec.priority, w.id, w.spec.priority));
            }
        }
        None
    }

    /// Runs the actions, and checks after each.
    fn play(&mut self, acts: &[Act]) -> Result<(), String> {
        for (step, act) in acts.iter().enumerate() {
            match act {
                Act::Arrive(b) => {
                    if b.peak_mb > MEM.saturating_sub(self.state.cfg.floor_mem_mb) {
                        self.never_fit += 1;
                    }
                    let id = self.state.request(to_spec(b, self.state.cfg.cpus), self.clock.now());
                    // The same (lane, key) within a left waiter's grace takes its place back.
                    self.returns.retain(|(_, r)| r != &id);
                    self.waiting.insert(id, b.clone());
                    self.check(step)
                }
                Act::Run(secs) => (0..*secs).try_for_each(|_| self.second(step)),
                Act::Kill(i, secs) => {
                    let ids: Vec<GrantId> = self.state.grants().map(|g| g.id.clone()).collect();
                    if let Some(id) = ids.get(*i as usize) {
                        if let Some(b) = self.builds.get_mut(id) {
                            b.dying.get_or_insert(*secs);
                        }
                        let moves = self.state.disconnect(id, self.clock.now());
                        self.ended(&moves, step).and_then(|()| self.check(step))
                    } else {
                        Ok(())
                    }
                }
                Act::Leave(i, secs) => {
                    let ids: Vec<GrantId> = self.state.waiters().iter().filter(|x| x.left_at.is_none()).map(|x| x.id.clone()).collect();
                    if let Some(id) = ids.get(*i as usize) {
                        self.state.disconnect(id, self.clock.now());
                        self.returns.push((self.elapsed + Duration::from_secs(u64::from(*secs)), id.clone()));
                    }
                    self.check(step)
                }
                Act::External(e) => {
                    self.external = *e;
                    Ok(())
                }
                Act::ExternalMem(m) => {
                    self.external_mem = u64::from(*m);
                    Ok(())
                }
                Act::Race(r) => {
                    self.race = *r;
                    Ok(())
                }
                Act::OverRead(n) => {
                    self.over_read = *n;
                    Ok(())
                }
                Act::NoBusy(n) => {
                    self.no_busy = *n;
                    Ok(())
                }
                Act::Adopt(b, cores) => self.adopt(b, *cores, step).and_then(|()| self.check(step)),
                Act::AdoptAgain(i) => self.adopt_again(*i, step).and_then(|()| self.check(step)),
                Act::AdoptOver(i, by_id) => self.adopt_over(*i, *by_id, step).and_then(|()| self.check(step)),
            }?;
        }
        Ok(())
    }

    /// 13: with outside load and memory gone and no more arrivals, every waiter that could fit runs;
    /// what is left needs more than the host less the floor.
    fn settle(&mut self) -> Result<(), String> {
        self.external = 0;
        self.external_mem = 0;
        let fit = MEM.saturating_sub(self.state.cfg.floor_mem_mb);
        for _ in 0..20_000 {
            if self.builds.is_empty() && self.returns.is_empty() && self.state.waiters().iter().all(|w| w.spec.peak_mb > fit) {
                return Ok(());
            }
            self.second(usize::MAX)?;
        }
        let stuck: Vec<String> =
            self.state.waiters().iter().map(|w| format!("{} ({} MB, passed {})", w.id, w.spec.peak_mb, w.mem_passed)).collect();
        Err(format!("after 20,000 quiet seconds {} builds run and {stuck:?} wait", self.builds.len()))
    }

    /// The daemon's admission: each grant `admit` proposes, read, applied and started, with
    /// invariants 1 and 12 checked at the grant.
    fn admit(&mut self, step: usize) -> Result<(), String> {
        let now = self.clock.now();
        for g in admit(&self.state, now) {
            let mut read = Vec::new();
            for (l, n) in &g.loans {
                if let Some(t) = self.repaid.get(l)
                    && self.elapsed.saturating_sub(*t) < Duration::from_secs(10)
                {
                    return Err(format!("step {step}: a new grant borrows from {l} within 10 s of its repayment"));
                }
                read.push((l.clone(), self.read(l, n.saturating_add(self.over_read))));
            }
            let passes = self.passes(&g.waiter);
            if let Some(why) = self.passes_before(&g) {
                return Err(format!("step {step}: {} {why}", g.waiter));
            }
            let lone = self.state.grants().next().is_none();
            let late = |w: &Waiter| w.id == g.waiter && now.saturating_duration_since(w.arrival) >= self.state.cfg.overdue;
            let late = self.state.waiters().iter().any(late);
            if late {
                self.overdue_granted += 1;
            }
            match self.state.apply_grant(&g, &read, now) {
                Ok(made) => {
                    for (p, why) in passes {
                        let n = self.passed.entry(p.clone()).or_default();
                        *n += 1;
                        if *n > self.state.cfg.mem_pass_max {
                            return Err(format!("step {step}: {} passes {p}, which memory holds ({why}), a {n}th time", g.waiter));
                        }
                    }
                    for m in &made.put_back {
                        if let Some(b) = self.holder(&m.to) {
                            b.fifo += m.n;
                        }
                    }
                    let id = made.id;
                    // 1: at the grant, ⌊E⌋ + Σ claim ≤ B for every grant, and E + Σ claim ≤ B but for an alone one.
                    let claims: u32 = self.state.grants().map(|h| h.claim(now, &self.state.cfg)).sum();
                    let e = self.state.external();
                    let alone = self.state.grant(&id).is_some_and(|h| h.spec.alone);
                    let b = self.state.cfg.budget();
                    let one = lone && claims == 1;
                    if e.floor() + f64::from(claims) > f64::from(b) && !(one && late) {
                        return Err(format!("step {step}: after granting {id}, ⌊E {e}⌋ + Σ claim {claims} > {b}"));
                    }
                    if !alone && !one && e + f64::from(claims) > f64::from(b) + 1e-9 {
                        return Err(format!("step {step}: after granting {id}, E {e} + Σ claim {claims} > {b}"));
                    }
                    if alone {
                        self.alone_granted += 1;
                    }
                    if !g.loans.is_empty() {
                        self.loans_made += 1;
                    }
                    self.grants_made += 1;
                    let spec = self.waiting.remove(&id).ok_or_else(|| format!("step {step}: granted unknown {id}"))?;
                    let allot = self.state.grant(&id).map_or(0, |g| g.jobs(&self.state.cfg));
                    self.next_pgid += 1;
                    self.state.start(&id, self.next_pgid);
                    let left = spec.phases.first().map_or(0, |p| p.secs);
                    self.builds
                        .insert(id, FakeBuild { spec, phase: 0, left, fifo: allot.saturating_sub(1), in_use: 0, dying: None, done: false });
                }
                Err(short) => {
                    for m in short.put_back {
                        if let Some(b) = self.holder(&m.to) {
                            b.fifo += m.n;
                        }
                    }
                }
            }
        }
        Ok(())
    }

    /// One second of the daemon's loop.
    #[expect(clippy::too_many_lines, reason = "one second of the daemon's loop, in its order")]
    fn second(&mut self, step: usize) -> Result<(), String> {
        self.clock.advance(Duration::from_secs(1));
        self.elapsed += Duration::from_secs(1);
        let now = self.clock.now();
        // Waiters coming back within or past their grace.
        let back: Vec<GrantId> = self.returns.iter().filter(|(t, _)| *t <= self.elapsed).map(|(_, id)| id.clone()).collect();
        self.returns.retain(|(t, _)| *t > self.elapsed);
        for old in back {
            if let Some(spec) = self.waiting.remove(&old) {
                let s = to_spec(&spec, self.state.cfg.cpus);
                // Disconnected waiters of the same (lane, key) within their grace (under 120 s, not at
                // it): any of them is the place it takes back.
                let grace = self.state.cfg.grace;
                let places: Vec<GrantId> = self
                    .state
                    .waiters()
                    .iter()
                    .filter(|w| {
                        w.left_at.is_some_and(|t| now.saturating_duration_since(t) < grace) && w.spec.lane == s.lane && w.spec.key == s.key
                    })
                    .map(|w| w.id.clone())
                    .collect();
                let was_there = places.contains(&old);
                let id = self.state.request(s, now);
                if was_there && !places.contains(&id) {
                    return Err(format!("step {step}: waiter {old} came back within its grace as {id}, a new waiter"));
                }
                if id != old
                    && let Some(other) = self.waiting.remove(&id)
                {
                    // It took the place of a twin: the twin is now the one still away, under `old`.
                    self.waiting.insert(old.clone(), other);
                    for r in &mut self.returns {
                        if r.1 == id {
                            r.1 = old.clone();
                        }
                    }
                }
                self.waiting.insert(id, spec);
            }
        }
        // Builds work; finished ones send `end`; killed ones lose their group after a while.
        let mut obs = Observation { host_busy: f64::from(self.external), ..Observation::default() };
        let mut resident = self.external_mem;
        let mut ends = Vec::new();
        for (id, b) in &mut self.builds {
            let live = b.step();
            let alive = match &mut b.dying {
                Some(0) => false,
                Some(n) => {
                    *n -= 1;
                    true
                }
                None => true,
            };
            if !alive {
                b.release();
            }
            if b.want().is_none() && b.dying.is_none() && !b.done {
                b.done = true;
                ends.push(id.clone());
            }
            obs.host_busy += if alive { live } else { 0.0 };
            if alive && !b.done {
                resident = resident.saturating_add(b.rss_mb());
            }
            obs.grants.insert(
                id.clone(),
                GrantObservation {
                    group_alive: alive && !b.done,
                    live: if alive { live } else { 0.0 },
                    ended: 0.0,
                    rss_mb: if alive && !b.done { b.rss_mb() } else { 0 },
                    fifo_bytes: b.spec.jobserver.then_some(b.fifo),
                },
            );
        }
        obs.mem_available_mb = Some(MEM.saturating_sub(resident));
        obs.load1 = Some(obs.host_busy);
        // The daemon admits on each `end` at once, before it samples again (daemon.rs, `End`).
        for id in ends {
            let moves = self.state.end(&id);
            self.ended(&moves, step)?;
            self.builds.remove(&id);
            self.admit(step)?;
        }
        let no_busy = self.no_busy > 0;
        self.no_busy = self.no_busy.saturating_sub(1);
        if no_busy {
            self.state.observe_without_busy(&obs);
        } else {
            self.state.observe(now, &obs);
        }
        self.sampled_external_mem = self.external_mem;
        self.overfull = resident > MEM;
        self.was_overfull |= self.overfull;
        // 5: a closed connection with a live group is never freed; an empty one is freed now. By what was
        // sampled, not by what the state kept of it; a grant made since then has a live group.
        let alive = |g: &Held| obs.grants.get(&g.id).is_none_or(|o| o.group_alive);
        let closed = || self.state.grants().filter(|g| !g.connected && g.pgid.is_some());
        let should_free: Vec<GrantId> = closed().filter(|g| !alive(g)).map(|g| g.id.clone()).collect();
        let kept: Vec<GrantId> = closed().filter(|g| alive(g)).map(|g| g.id.clone()).collect();
        if no_busy {
            self.freed_no_busy += should_free.len();
        }
        let moves = self.state.tick(now);
        self.ended(&moves, step)?;
        let state = &self.state;
        self.builds.retain(|id, _| state.grant(id).is_some());
        if let Some(id) = should_free.iter().find(|id| self.state.grant(id).is_some()) {
            return Err(format!("step {step}: {id} closed with an empty group, not freed"));
        }
        if let Some(id) = kept.iter().find(|id| self.state.grant(id).is_none()) {
            return Err(format!("step {step}: {id} freed while its group lives"));
        }
        // Lending and repayment, with reads that race the builds.
        for m in rebalance(&self.state, now) {
            if let (Holder::Pool, Holder::Grant(to), Why::Grow) = (&m.from, &m.to, m.why) {
                self.state.apply_move(&m, m.n, now);
                self.builds.get_mut(to).ok_or_else(|| format!("step {step}: {to} grew without a build"))?.fifo += m.n;
                self.grew += 1;
                let claims: u32 = self.state.grants().map(|h| h.claim(now, &self.state.cfg)).sum();
                let (e, b) = (self.state.external(), self.state.cfg.budget());
                if e + f64::from(claims) > f64::from(b) + 1e-9 {
                    return Err(format!("step {step}: after {to} grew by {}, E {e} + Σ claim {claims} > {b}", m.n));
                }
                continue;
            }
            if let (Holder::Grant(from), Holder::Pool, Why::GiveBack) = (m.from.clone(), &m.to, m.why) {
                let fifo = self.builds.get(&from).is_some_and(|b| b.spec.jobserver);
                let got = if fifo { self.read(&from, m.n) } else { m.n };
                self.state.apply_move(&m, got, now);
                if self.state.grant(&from).is_none_or(|g| g.allot() == 0) {
                    return Err(format!("step {step}: {from} gave its last core back"));
                }
                self.gave_back += 1;
                continue;
            }
            let (Holder::Grant(from), Holder::Grant(to)) = (m.from.clone(), m.to.clone()) else {
                return Err(format!("step {step}: rebalance proposed {m:?}"));
            };
            let got = self.read(&from, m.n);
            if let Some(b) = self.builds.get_mut(&to) {
                b.fifo += got;
            }
            if m.why == Why::Lend && got > 0 {
                if let Some(t) = self.repaid.get(&from)
                    && self.elapsed.saturating_sub(*t) < Duration::from_secs(10)
                {
                    return Err(format!("step {step}: {from} lent {got} within 10 s of its repayment"));
                }
                self.loans_made += 1;
            }
            if m.why == Why::Repay && got > 0 {
                self.repays += 1;
                self.repaid.insert(to.clone(), self.elapsed);
            }
            self.state.apply_move(&m, got, now);
        }
        self.admit(step)?;
        let past = self.state.waiters().iter().filter(|w| w.mem_passed >= self.state.cfg.mem_pass_max).count();
        self.held_past_bound += usize::from(past > 0);
        self.two_past_bound |= past > 1;
        self.past_bound_no_busy |= no_busy && past > 0;
        // A build without a jobserver holds its allot whatever it runs: its tokens are all "in use".
        for (id, b) in &mut self.builds {
            if !b.spec.jobserver
                && let Some(g) = self.state.grant(id)
            {
                b.fifo = 0;
                b.in_use = g.allot().saturating_sub(1);
            }
        }
        self.check(step)
    }
}

/// 12, for ever: one build that needs up to all the host has, and a stream that never ends of builds
/// that each last up to 20 minutes, four times the first drain. It starts by the end of the first
/// drain that is longer than they last. Where it fits whenever one of them ends, no pass counts
/// against memory: it goes by the order, once it is overdue and the two older ones have gone.
#[test]
fn a_build_that_needs_most_of_the_memory_starts_whatever_stream_it_meets() {
    let stream = gens::tuple((gens::u32_range(1..=1_200), gens::u32_range(500..=12_000), gens::u32_range(1..=60)));
    property(gens::tuple((stream, gens::u32_range(12_000..=31_808))), |cx, ((secs, mb, every), large): ((u32, u32, u32), u32)| {
        let mut w = World::new(16, 2);
        let build = |lane: u32, peak_mb: u32, secs: u32| BuildSpec {
            test: false,
            jobserver: false,
            history: true,
            alone: false,
            cores_min: 1,
            cores_max: 1,
            lane,
            port: false,
            priority: Priority::Normal,
            peak_mb: u64::from(peak_mb),
            phases: vec![Phase { secs, par: 1, tokens: false }],
        };
        let arrive = |w: &mut World, b: BuildSpec| {
            let id = w.state.request(to_spec(&b, 16), w.clock.now());
            w.waiting.insert(id.clone(), b);
            id
        };
        let drain = u32::try_from(w.state.cfg.mem_drain.as_secs()).unwrap_or(u32::MAX);
        // The drain long enough, all before it with their pauses, and what waits for the bound.
        let mut long = drain;
        while long <= secs + 5 {
            long *= 2;
        }
        let overdue = u32::try_from(w.state.cfg.overdue.as_secs()).unwrap_or(u32::MAX);
        let bound = 2 * (long - drain) + long + 4 * every.max(secs) + 60 + overdue + 2 * secs;
        let mut big = None;
        for t in 0..bound + 60 {
            if t % every == 0 && w.state.waiters().len() < 3 {
                arrive(&mut w, build(100 + t, mb, secs));
            }
            if t == 60 {
                big = Some(arrive(&mut w, build(1, large, 60)));
            }
            if let Err(e) = w.second(t as usize) {
                prop_assert!(false, "{e}");
            }
            if let Some(id) = &big
                && w.state.grant(id).is_some()
            {
                if t > 60 + drain {
                    cx.collect("after a pause");
                }
                if w.held_past_bound > 0 {
                    cx.collect("past the bound");
                }
                return;
            }
        }
        prop_assert!(false, "{large} MB beside a stream of {mb} MB, {secs} s each, every {every} s: not started in {bound} s");
    })
    .cover("past the bound", 10.0)
    .cover("after a pause", 2.0)
    .check();
}

#[test]
fn the_rules_keep_their_invariants() {
    let host = gens::tuple((gens::u32_range(0..=7), gens::u32_range(0..=3)));
    property(gens::tuple((host, acts())), |cx, ((host, promise), acts): ((u32, u32), Vec<Act>)| {
        let mut w = World::new(CORES[host as usize], promise);
        if let Err(e) = w.play(&acts) {
            prop_assert!(false, "{e}");
        }
        if w.held_past_bound > 0 {
            cx.collect("held past the bound");
        }
        if w.never_fit > 0 {
            cx.collect("never fits");
        }
        if let Err(e) = w.settle() {
            prop_assert!(false, "{e}");
        }
        if w.loans_made > 0 {
            cx.collect("lent");
        }
        if w.repays > 0 {
            cx.collect("repaid");
        }
        if w.grants_made > 2 {
            cx.collect("granted three");
        }
        if w.alone_granted > 0 {
            cx.collect("alone granted");
        }
        if w.went_over {
            cx.collect("adopted over the budget");
        }
        if w.adopted_again > 0 {
            cx.collect("adopted again");
        }
        if w.gave_back > 0 {
            cx.collect("gave back");
        }
        if w.freed_no_busy > 0 {
            cx.collect("freed without a busy sample");
        }
        if w.overdue_granted > 0 {
            cx.collect("overdue granted");
        }
        if w.adopts_refused > 0 {
            cx.collect("adopt refused");
        }
    })
    // The generator must reach lending, not just pass.
    .cover("lent", 1.0)
    // Seen in 0.4 % of runs: 0.25 is too near for 10,000 runs to decide.
    .cover("repaid", 0.1)
    .cover("granted three", 10.0)
    .cover("alone granted", 1.0)
    .cover("adopted again", 1.0)
    .cover("adopt refused", 1.0)
    .cover("adopted over the budget", 1.0)
    .cover("held past the bound", 0.5)
    .cover("never fits", 1.0)
    .cover("overdue granted", 0.25)
    .cover("gave back", 1.0)
    .cover("freed without a busy sample", 0.25)
    .check();
}

/// 12 and 13 where memory is what builds wait for. With the scheduler's bound one too high, it fails
/// after far fewer cases than [`the_rules_keep_their_invariants`]. Neither found waaagh#880's case in
/// 500,000 fresh ones: [`overfull_end`] is that one.
#[test]
fn a_host_short_of_memory_keeps_the_bound_on_passing() {
    property(gens::tuple((gens::u32_range(0..=3), memory_acts())), |cx, (promise, acts): (u32, Vec<Act>)| {
        let mut w = World::new(16, promise);
        if let Err(e) = w.play(&acts).and_then(|()| w.settle()) {
            prop_assert!(false, "{e}");
        }
        if w.held_past_bound > 0 {
            cx.collect("held past the bound");
        }
        if w.two_past_bound {
            cx.collect("two past the bound");
        }
        if w.was_overfull {
            cx.collect("more resident than the host has");
        }
        if w.past_bound_no_busy {
            cx.collect("past the bound without a busy sample");
        }
    })
    .cover("held past the bound", 10.0)
    .cover("two past the bound", 2.0)
    .cover("more resident than the host has", 2.0)
    .cover("past the bound without a busy sample", 2.0)
    .check();
}

/// 4, for ever: one build of unknown length (300 s by default) and a stream of short ones, estimated
/// at 20 s, that never ends, beside outside load up to twice the host's cores, on 1, 2, 4 and 16
/// cores. Regression: seen on a live daemon on 2026-12-21, where builds were passed until their
/// `--wait` ended; and on 4 cores with any outside load no build that needs 4 ever started.
#[test]
fn a_long_build_starts_within_a_bound_whatever_stream_and_load_it_meets() {
    let short = gens::tuple((gens::u32_range(1..=8), gens::u32_range(1..=16), gens::u32_range(1..=4)));
    let host = gens::tuple((gens::u32_range(0..=7), gens::u32_range(0..=200), gens::u32_range(0..=3)));
    property(
        gens::tuple((short, gens::u32_range(1..=8), host)),
        |cx, ((secs, par, min), every, (host, load, promise)): ((u32, u32, u32), u32, (u32, u32, u32))| {
            let cores = CORES[host as usize];
            let mut w = World::new(cores, promise);
            w.external = cores * load / 100;
            let build = |lane: u32, history: bool, cores_min: u32, secs: u32| BuildSpec {
                test: false,
                jobserver: true,
                history,
                alone: false,
                cores_min,
                cores_max: 16,
                lane,
                port: false,
                priority: Priority::Normal,
                peak_mb: 200,
                phases: vec![Phase { secs, par, tokens: true }],
            };
            let arrive = |w: &mut World, b: BuildSpec| {
                let id = w.state.request(to_spec(&b, cores), w.clock.now());
                w.waiting.insert(id.clone(), b);
                id
            };
            // The stream is under way when the long build comes.
            let mut long = None;
            let (mut waited, mut bound) = (0, 0);
            for t in 0..2000 {
                if t % every == 0 {
                    arrive(&mut w, build(100 + t, true, min, secs));
                }
                if t == 30 {
                    long = Some(arrive(&mut w, build(1, false, 4, 60)));
                    // `overdue`, then the work ahead of it, one build at a time at worst: each its
                    // own time and the start gap, and at the end the window that still holds its load.
                    let ahead = u32::try_from(w.state.waiters().len() + w.builds.len()).unwrap_or(u32::MAX);
                    bound = 300 + ahead * (secs + 3) + 10;
                }
                if let Err(e) = w.second(t as usize) {
                    prop_assert!(false, "{e}");
                }
                if let Some(id) = &long {
                    if w.state.grant(id).is_some() {
                        break;
                    }
                    waited += 1;
                    prop_assert!(waited <= bound, "{cores} cores, {} outside: waits {waited} s, bound {bound}", w.external);
                }
            }
            if w.external >= cores {
                cx.collect("no core left");
            }
            // The rest gone, one that started short grows (1 and 9 are checked as it does).
            w.external = 0;
            let left: Vec<GrantId> = w.state.waiters().iter().map(|x| x.id.clone()).collect();
            for id in left {
                w.state.cancel(Some(&id), None);
            }
            for _ in 0..30 {
                if let Err(e) = w.second(0) {
                    prop_assert!(false, "{e}");
                }
            }
            if w.grew > 0 {
                cx.collect("grew");
            }
            if waited >= 300 {
                cx.collect("until overdue");
            }
        },
    )
    // Many streams do keep it out until then: the bound is what lets it in.
    .cover("until overdue", 20.0)
    .cover("no core left", 20.0)
    .cover("grew", 2.0)
    .check();
}

/// What the model found in waaagh#880, written out. `huge` and then a build of 21,000 MB, which fits, are
/// each passed up to the bound. In the pause after `huge`'s first drain two adopted builds, which hold more
/// than the host has, end between two samples, and an alone run waits.
fn overfull_end(huge: u32, others: u32, secs_a: u32) -> Vec<Act> {
    let b = |lane: u32, peak: u32, secs: u32| BuildSpec {
        test: false,
        jobserver: false,
        history: true,
        alone: false,
        cores_min: 1,
        cores_max: 1,
        lane,
        port: false,
        priority: Priority::Normal,
        peak_mb: u64::from(peak),
        phases: vec![Phase { secs: 1, par: 1, tokens: false }, Phase { secs, par: 1, tokens: false }],
    };
    let mut acts = vec![
        Act::ExternalMem(others),
        Act::Run(12),
        Act::Adopt(b(20, 12_000, secs_a), 1),
        Act::Run(3),
        Act::Arrive(b(1, huge, 5)),
        Act::Run(1),
    ];
    // Three pass `huge`; the rest pass the other too, whose drain so begins later.
    for i in 0..7 {
        if i == 3 {
            acts.extend([Act::Run(150), Act::Arrive(b(2, 21_000, 5)), Act::Run(1)]);
        }
        acts.extend([Act::Arrive(b(3 + i, 200, 2)), Act::Run(8)]);
    }
    acts.extend([Act::Run(130), Act::Arrive(BuildSpec { alone: true, ..b(11, 200, 5) }), Act::Adopt(b(21, 40_000, 20), 1), Act::Run(100)]);
    acts
}

/// Regression: waaagh#880. If the scheduler takes `huge` for the one to drain for, its pause lets the
/// alone run pass the other a 4th time. At 35,000 MB `huge` needs more than the host can give, so that
/// was a fault, and the host's memory now caps the room. At 30,000 with 10,000 held by other programs it
/// doesn't fit either, but a sample of 0 MB available doesn't tell: there the check allows it.
#[test]
fn a_build_no_end_makes_room_for_takes_no_drain_when_the_host_was_overfull() {
    for (huge, others) in [(35_000, 0), (30_000, 10_000)] {
        for promise in 0..4 {
            // The adopted two end in the same second at 361.
            for secs in 355..=365 {
                let mut w = World::new(16, promise);
                let r = w.play(&overfull_end(huge, others, secs)).and_then(|()| w.settle());
                assert_eq!(r, Ok(()), "huge {huge}, others {others}, promise {promise}, {secs} s");
                assert!(w.was_overfull && w.two_past_bound, "the case is set up");
            }
        }
    }
}
