//! Compares the build scheduler with what came before it (docs/build-scheduler.md, "Milestone 0 as
//! measured"): the same builds on a modeled machine under each policy.
//!
//! ```text
//! cargo run --release -p waaagh-builds --example replay                 # the policies
//! cargo run --release -p waaagh-builds --example replay -- tune         # the scheduler's settings
//! cargo run --release -p waaagh-builds --example replay -- crowd        # many agents at once
//! cargo run --release -p waaagh-builds --example replay -- rank         # if overload costs, if CPU reads low
//! cargo run --release -p waaagh-builds --example replay -- sweep        # the best of many, on new seeds too
//! cargo run --release -p waaagh-builds --example replay -- options      # what each choice costs, on two machines
//! cargo run --release -p waaagh-builds --example replay -- giveback     # 1 to 1.5 tokens a core, idle ones given back
//! cargo run --release -p waaagh-builds --example replay -- live EVENTS  # a daemon's events, in the same numbers
//! cargo run --release -p waaagh-builds --example replay -- memory HISTORY FROM TO MB BUSY  # one day's runs, their memory records kept
//! cargo run --release -p waaagh-builds --example replay -- real ...     # real builds: real.rs
//! cargo run --release -p waaagh-builds --example replay -- compare 0.5  # its sample sees half the CPU
//! ```

mod memory;
mod real;
mod sim;
#[cfg(test)]
mod tests;
mod workload;

use sim::{Lane, Limit, Machine, Outcome, Policy, Tuning, run};
use workload::Row;

const SEEDS: u64 = 5;
/// Builds that take at most this long alone are short.
const SHORT_S: f64 = 10.0;

const BIG: Machine = Machine { cpus: 16, mem_mb: 100_000, external: 0.0, penalty: 0.0 };
const SMALL: Machine = Machine { cpus: 4, mem_mb: 28_000, external: 0.0, penalty: 0.0 };

/// What the document reports of one run.
#[derive(Clone, Copy, Debug)]
struct Summary {
    all_s: f64,
    p50_s: f64,
    p95_s: f64,
    mean_s: f64,
    short_wait_mean_s: f64,
    short_wait_p95_s: f64,
    load_p95: f64,
    load_max: f64,
    /// Share of the time a build ran with more runnable threads than 1.25 × the cores.
    over_pct: f64,
    idle_core_s: f64,
    peak_mb: f64,
    stuck: f64,
    wait_mean_s: f64,
    wait_p50_s: f64,
    wait_p95_s: f64,
    wait_max_s: f64,
    /// Builds waiting and running on average, while one runs.
    waiting: f64,
    running: f64,
    /// Percent of the test runs whose threads got under half a core each at some moment.
    slow_tests_pct: f64,
}

fn quantile(xs: &mut [f64], q: f64) -> f64 {
    xs.sort_by(f64::total_cmp);
    #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "an index of a list in memory")]
    let i = (q * xs.len() as f64) as usize;
    xs.get(i.min(xs.len().saturating_sub(1))).copied().unwrap_or(0.0)
}

fn mean(xs: &[f64]) -> f64 {
    xs.iter().sum::<f64>() / xs.len().max(1) as f64
}

fn summary(o: &Outcome) -> Summary {
    let first = o.done.iter().map(|d| d.asked).fold(f64::INFINITY, f64::min);
    let last = o.done.iter().map(|d| d.ended).fold(0.0, f64::max);
    let mut took: Vec<f64> = o.done.iter().map(|d| d.ended - d.asked).collect();
    let mut short: Vec<f64> = o.done.iter().filter(|d| d.alone <= SHORT_S).map(|d| d.started - d.asked).collect();
    let mut waits: Vec<f64> = o.done.iter().map(|d| d.started - d.asked).collect();
    let mut load = o.load.clone();
    Summary {
        all_s: if o.done.is_empty() { 0.0 } else { last - first },
        p50_s: quantile(&mut took, 0.5),
        p95_s: quantile(&mut took, 0.95),
        mean_s: mean(&took),
        short_wait_mean_s: mean(&short),
        short_wait_p95_s: quantile(&mut short, 0.95),
        over_pct: 100.0 * load.iter().filter(|l| **l > 1.25).count() as f64 / load.len().max(1) as f64,
        load_p95: quantile(&mut load, 0.95),
        load_max: quantile(&mut load, 1.0),
        idle_core_s: o.idle_core_s,
        peak_mb: o.peak_mem_mb as f64,
        stuck: o.stuck as f64,
        wait_mean_s: mean(&waits),
        wait_p50_s: quantile(&mut waits, 0.5),
        wait_p95_s: quantile(&mut waits, 0.95),
        wait_max_s: quantile(&mut waits, 1.0),
        waiting: o.waiting / o.load.len().max(1) as f64,
        running: o.running / o.load.len().max(1) as f64,
        slow_tests_pct: 100.0 * o.done.iter().filter(|d| d.test && d.slowest < 0.5).count() as f64
            / o.done.iter().filter(|d| d.test).count().max(1) as f64,
    }
}

/// The median over the seeds of each number.
fn median(all: &[Summary]) -> Summary {
    let m = |f: fn(&Summary) -> f64| quantile(&mut all.iter().map(f).collect::<Vec<_>>(), 0.5);
    Summary {
        all_s: m(|s| s.all_s),
        p50_s: m(|s| s.p50_s),
        p95_s: m(|s| s.p95_s),
        mean_s: m(|s| s.mean_s),
        short_wait_mean_s: m(|s| s.short_wait_mean_s),
        short_wait_p95_s: m(|s| s.short_wait_p95_s),
        load_p95: m(|s| s.load_p95),
        load_max: m(|s| s.load_max),
        over_pct: m(|s| s.over_pct),
        idle_core_s: m(|s| s.idle_core_s),
        peak_mb: m(|s| s.peak_mb),
        stuck: m(|s| s.stuck),
        wait_mean_s: m(|s| s.wait_mean_s),
        wait_p50_s: m(|s| s.wait_p50_s),
        wait_p95_s: m(|s| s.wait_p95_s),
        wait_max_s: m(|s| s.wait_max_s),
        waiting: m(|s| s.waiting),
        running: m(|s| s.running),
        slow_tests_pct: m(|s| s.slow_tests_pct),
    }
}

/// A machine and a workload for it, one list of lanes a seed.
struct Scene {
    name: &'static str,
    machine: Machine,
    seeds: Vec<Vec<Lane>>,
}

fn scenes(rows: &[Row], seen: f64) -> Vec<Scene> {
    let rec = |folds| (0..SEEDS).map(|s| workload::recorded(rows, folds, s, seen)).collect();
    let heavy = |lanes| (1..=SEEDS).map(|s| workload::heavy(lanes, s)).collect();
    vec![
        Scene { name: "16 cores, the recorded day", machine: BIG, seeds: rec(1) },
        Scene { name: "16 cores, the recorded day 8 times as dense", machine: BIG, seeds: rec(8) },
        Scene { name: "16 cores, ten heavy lanes", machine: BIG, seeds: heavy(10) },
        Scene { name: "4 cores, the recorded day", machine: SMALL, seeds: rec(1) },
        Scene { name: "4 cores, the recorded day twice as dense", machine: SMALL, seeds: rec(2) },
        Scene { name: "4 cores, four heavy lanes", machine: SMALL, seeds: heavy(4) },
    ]
}

/// Every seed of a scene under one policy, as many side by side as the grant this runs in has cores.
fn each_seed(scene: &Scene, machine: Machine, policy: Policy) -> Vec<Summary> {
    let side_by_side = std::env::var("WAAAGH_BUILD_CORES").ok().and_then(|n| n.parse().ok()).unwrap_or(scene.seeds.len()).max(1);
    let mut out = Vec::new();
    for some in scene.seeds.chunks(side_by_side) {
        out.extend(std::thread::scope(|s| {
            let hs: Vec<_> = some.iter().map(|lanes| s.spawn(move || summary(&run(lanes, machine, policy)))).collect();
            hs.into_iter().filter_map(|h| h.join().ok()).collect::<Vec<_>>()
        }));
    }
    out
}

/// The daemon as it ships, its sample seeing `seen` of a build's CPU time.
fn ships(cpus: u32, seen: f64) -> Tuning {
    Tuning { seen, ..Tuning::ships(cpus) }
}

/// The daemon before with waaagh#865's rules: at least a quarter of the cores and 4 at most, first in
/// line after 5 minutes.
fn with_865(cpus: u32, seen: f64) -> Tuning {
    Tuning { cores_min: (cpus / 4).clamp(1, 4), bound: Some(Limit::Seconds(300.0)), seen, ..Tuning::BEFORE }
}

/// Plain slots: builds of a quarter of the cores, twice the cores in all.
fn quarter_slots(cpus: u32) -> Policy {
    let cores = (cpus / 4).max(2);
    #[expect(clippy::integer_division, reason = "whole slots")]
    let slots = (2 * cpus / cores) as usize;
    Policy::BoundedSlots { slots, cores }
}

fn never_ran(s: &Summary) -> String {
    if s.stuck > 0.0 { format!(" {} never ran", s.stuck) } else { String::new() }
}

fn compare(rows: &[Row], seen: f64) {
    let policies = [
        ("no limit", Policy::NoLimit),
        ("fixed slots", Policy::FixedSlots),
        ("core budget", Policy::CoreBudget),
        ("daemon before", Policy::Daemon(Tuning { seen, ..Tuning::BEFORE })),
    ];
    for scene in scenes(rows, seen) {
        let c = scene.machine.cpus;
        let new = [("quarter slots", quarter_slots(c)), ("daemon as it ships", Policy::Daemon(ships(c, seen)))];
        println!("\n{}\n", scene.name);
        println!(
            "| Policy | All done, s | the same if overload costs 30% | Ask to done, median / p95, s | Short builds' wait, mean / p95, s | Threads over cores, p95 / max | Time over 1.25 | Idle core-s while one waits | Peak MB |"
        );
        println!("|---|---|---|---|---|---|---|---|---|");
        for (name, policy) in policies.into_iter().chain(new) {
            let m = median(&each_seed(&scene, scene.machine, policy));
            let costly = median(&each_seed(&scene, Machine { penalty: 0.3, ..scene.machine }, policy));
            println!(
                "| {name} | {:.0} | {:.0} | {:.1} / {:.1} | {:.1} / {:.1} | {:.2} / {:.2} | {:.0}% | {:.0} | {:.0} |{}",
                m.all_s,
                costly.all_s,
                m.p50_s,
                m.p95_s,
                m.short_wait_mean_s,
                m.short_wait_p95_s,
                m.load_p95,
                m.load_max,
                m.over_pct,
                m.idle_core_s,
                m.peak_mb,
                never_ran(&m)
            );
        }
    }
}

/// Many agents, narrow builds and steady outside load: what each change to the scheduler is worth.
fn crowded(rows: &[Row], seen: f64) {
    let d = Tuning { seen, ..Tuning::BEFORE };
    let bound = Some(Limit::Seconds(300.0));
    let both = Tuning { fit: true, cores_min: 2, start_gap_s: 0.5, bound, ..d };
    let arms = [
        ("no limit", Policy::NoLimit),
        ("fixed slots", Policy::FixedSlots),
        ("core budget", Policy::CoreBudget),
        ("daemon before", Policy::Daemon(d)),
        ("first come, first served", Policy::Daemon(Tuning { short_first: false, ..d })),
        ("passed 3 times at most", Policy::Daemon(Tuning { bound: Some(Limit::Passes(3)), ..d })),
        ("passed 5 times at most", Policy::Daemon(Tuning { bound: Some(Limit::Passes(5)), ..d })),
        ("passed 10 times at most", Policy::Daemon(Tuning { bound: Some(Limit::Passes(10)), ..d })),
        ("first after 2 minutes", Policy::Daemon(Tuning { bound: Some(Limit::Seconds(120.0)), ..d })),
        ("first after 5 minutes", Policy::Daemon(Tuning { bound: Some(Limit::Seconds(300.0)), ..d })),
        ("at least 2 cores", Policy::Daemon(Tuning { cores_min: 2, ..d })),
        ("at least 1 core", Policy::Daemon(Tuning { cores_min: 1, ..d })),
        ("small builds pass the head", Policy::Daemon(Tuning { reserve: false, ..d })),
        ("no lending", Policy::Daemon(Tuning { lend: false, ..d })),
        ("no lending, arrival order", Policy::Daemon(Tuning { lend: false, short_first: false, ..d })),
        ("unknown builds taken for 5 s", Policy::Daemon(Tuning { unknown_s: Some(5.0), ..d })),
        ("whole claim for 3 s, not 10", Policy::Daemon(Tuning { young_s: 3.0, ..d })),
        ("starts 0.5 s apart", Policy::Daemon(Tuning { start_gap_s: 0.5, ..d })),
        ("cores fitted to history", Policy::Daemon(Tuning { fit: true, ..d })),
        ("fitted, at least 2", Policy::Daemon(Tuning { fit: true, cores_min: 2, ..d })),
        ("fitted, at least 2, 0.5 s apart", Policy::Daemon(Tuning { fit: true, cores_min: 2, start_gap_s: 0.5, ..d })),
        ("fitted, at least 1, 0.5 s apart", Policy::Daemon(Tuning { fit: true, cores_min: 1, start_gap_s: 0.5, ..d })),
        ("fitted, at least 2, 0.5 s apart, first after 5 minutes", Policy::Daemon(both)),
        ("the same, at least 1", Policy::Daemon(Tuning { cores_min: 1, ..both })),
        ("the same, at least 2, claim 3 s", Policy::Daemon(Tuning { young_s: 3.0, ..both })),
        ("the same, at least 1, claim 3 s", Policy::Daemon(Tuning { young_s: 3.0, cores_min: 1, ..both })),
        ("measured use (sketch)", Policy::Measured(d)),
        ("measured use, claim 3 s", Policy::Measured(Tuning { young_s: 3.0, ..d })),
        ("measured use, claim 3 s, at least 2", Policy::Measured(Tuning { young_s: 3.0, cores_min: 2, ..d })),
    ];
    let lanes = |n| (1..=SEEDS).map(|s| workload::crowd(rows, n, 30, 20.0, s, seen)).collect();
    for scene in [
        Scene { name: "16 cores, 29 agents, 4 cores of outside load", machine: Machine { external: 4.0, ..BIG }, seeds: lanes(29) },
        Scene { name: "16 cores, 29 agents, 1 core of outside load", machine: Machine { external: 1.0, ..BIG }, seeds: lanes(29) },
        Scene { name: "4 cores, 7 agents, 1 core of outside load", machine: Machine { external: 1.0, ..SMALL }, seeds: lanes(7) },
    ] {
        println!("\n{}\n", scene.name);
        println!(
            "| Policy | All done, s | Seeds faster | Wait, mean / median / p95 / longest, s | Seeds with a shorter p95 | Waiting / running | Threads over cores, p95 | Time over 1.25 |"
        );
        println!("|---|---|---|---|---|---|---|---|");
        let base = each_seed(&scene, scene.machine, Policy::Daemon(d));
        for (name, policy) in arms {
            let got = each_seed(&scene, scene.machine, policy);
            let better = |f: fn(&Summary) -> f64| got.iter().zip(&base).filter(|(g, b)| f(g) < 0.995 * f(b)).count();
            let m = median(&got);
            println!(
                "| {name} | {:.0} | {} | {:.0} / {:.0} / {:.0} / {:.0} | {} | {:.1} / {:.1} | {:.2} | {:.0}% |{}",
                m.all_s,
                better(|s| s.all_s),
                m.wait_mean_s,
                m.wait_p50_s,
                m.wait_p95_s,
                m.wait_max_s,
                better(|s| s.wait_p95_s),
                m.waiting,
                m.running,
                m.load_p95,
                m.over_pct,
                never_ran(&m)
            );
        }
    }
}

/// The policies ranked again where overload costs throughput and where the builds use more CPU than
/// the daemon's sample saw.
fn rank(rows: &[Row]) {
    for (name, machine, crowd) in [
        ("16 cores, 29 agents, 1 core of outside load", Machine { external: 1.0, ..BIG }, Some(29)),
        ("16 cores, 29 agents, 4 cores of outside load", Machine { external: 4.0, ..BIG }, Some(29)),
        ("16 cores, 29 agents, a storm outside: 16 threads", Machine { external: 16.0, ..BIG }, Some(29)),
        ("16 cores, ten heavy lanes, 2 cores of outside load", Machine { external: 2.0, ..BIG }, None),
        ("4 cores, 7 agents, 1 core of outside load", Machine { external: 1.0, ..SMALL }, Some(7)),
        ("4 cores, four heavy lanes, half a core of outside load", Machine { external: 0.5, ..SMALL }, None),
    ] {
        let c = machine.cpus;
        println!("\n{name}\n");
        println!(
            "| Policy | CPU factor | All done, s, if overload costs 0 / 30 / 100% | Wait, median / p95 / longest, s | Ask to done, mean, s | Threads over cores, p95 / max | Tests under half a core |"
        );
        println!("|---|---|---|---|---|---|---|");
        for factor in [1.0, 1.5, 2.0] {
            let seen = 1.0 / factor;
            let d = Tuning { seen, ..Tuning::BEFORE };
            let best = Tuning { budget: 1.0, cores_max: None, ..ships(c, seen) };
            let seeds = (1..=SEEDS)
                .map(|s| {
                    crowd.map_or_else(|| workload::heavy(if c > 4 { 10 } else { 4 }, s), |n| workload::crowd(rows, n, 30, 20.0, s, seen))
                })
                .collect();
            let scene = Scene { name, machine, seeds };
            for (policy_name, policy) in [
                ("no limit", Policy::NoLimit),
                ("fixed slots", Policy::FixedSlots),
                ("quarter slots", quarter_slots(c)),
                ("core budget", Policy::CoreBudget),
                ("daemon before", Policy::Daemon(d)),
                ("daemon, the lanes' 2 to 6", Policy::Daemon(Tuning { cores_min: 2, wrapper: true, ..d })),
                ("measured use, settings", Policy::Measured(best)),
                ("daemon as it ships", Policy::Daemon(ships(c, seen))),
            ] {
                let with = |penalty| median(&each_seed(&scene, Machine { penalty, ..machine }, policy));
                let (m, some, much) = (with(0.0), with(0.3), with(1.0));
                println!(
                    "| {policy_name} | {factor} | {:.0} / {:.0} / {:.0} | {:.0} / {:.0} / {:.0} | {:.0} | {:.2} / {:.2} | {:.0}% |{}",
                    m.all_s,
                    some.all_s,
                    much.all_s,
                    m.wait_p50_s,
                    m.wait_p95_s,
                    m.wait_max_s,
                    m.mean_s,
                    m.load_p95,
                    m.load_max,
                    m.slow_tests_pct,
                    never_ran(&m)
                );
            }
        }
    }
}

/// Many policies on four scenes, overload costing 30% and the builds using 1.5 times the CPU the
/// sample saw: each one's mean time from asking to done and time to finish everything, over the best
/// policy's on that scene. The worst scene counts. Seeds 1 to 5 choose; 6 to 10 check. First with
/// little outside load (0.3 to 2 cores), then on a busy host.
fn sweep(rows: &[Row]) {
    let costly = |m: Machine, external| Machine { external, penalty: 0.3, ..m };
    println!("Outside load of 1, 2, 0.3 and 0.3 cores\n");
    sweep_on(rows, &[(costly(BIG, 1.0), Some(29)), (costly(BIG, 2.0), None), (costly(SMALL, 0.3), Some(7)), (costly(SMALL, 0.3), None)]);
    println!("\nA busy host: outside load of 12, 16, 14 and 4 threads\n");
    sweep_on(
        rows,
        &[(costly(BIG, 12.0), Some(29)), (costly(BIG, 16.0), Some(29)), (costly(BIG, 14.0), None), (costly(SMALL, 4.0), Some(7))],
    );
}

fn sweep_on(rows: &[Row], machines: &[(Machine, Option<u32>)]) {
    let seen = 1.0 / 1.5;
    let arms = |c: u32| {
        let d = Tuning { seen, ..Tuning::BEFORE };
        let quarter = (c / 4).max(2);
        let best = Tuning { cores_min: (c / 8).max(1), start_gap_s: 0.5, young_s: 3.0, bound: Some(Limit::Seconds(300.0)), ..d };
        let mut arms = vec![
            ("no limit".to_owned(), Policy::NoLimit),
            ("fixed slots".to_owned(), Policy::FixedSlots),
            ("core budget".to_owned(), Policy::CoreBudget),
            ("daemon before".to_owned(), Policy::Daemon(d)),
            ("daemon, with #865".to_owned(), Policy::Daemon(with_865(c, seen))),
            ("daemon, the lanes' 2 to 6".to_owned(), Policy::Daemon(Tuning { cores_min: 2, wrapper: true, ..d })),
            ("daemon: settings only".to_owned(), Policy::Daemon(best)),
            ("measured use, settings".to_owned(), Policy::Measured(best)),
        ];
        let full = ships(c, seen);
        for (name, t) in [
            ("daemon as it ships", full),
            ("as it ships, no start over a load of 2.5 a core", Tuning { halt_load: Some(2.5), ..full }),
            ("as it ships, no start over a load of 2 a core", Tuning { halt_load: Some(2.0), ..full }),
            ("as it ships, tokens for the cores", Tuning { budget: 1.0, ..full }),
            ("as it ships, tokens for 2 x cores", Tuning { budget: 2.0, ..full }),
            ("as it ships, starts 2 s apart", Tuning { start_gap_s: 2.0, ..full }),
            ("as it ships, starts 1 s apart", Tuning { start_gap_s: 1.0, ..full }),
            ("as it ships, whole claim for 10 s", Tuning { young_s: 10.0, ..full }),
            ("as it ships, no bound on being passed", Tuning { bound: None, ..full }),
            ("as it ships, at least 4 cores or a quarter", Tuning { cores_min: 4, ..full }),
            ("as it ships, no lending", Tuning { lend: false, ..full }),
            ("as it ships, first come, first served", Tuning { short_first: false, bound: None, ..full }),
            ("before, only the budget doubled", Tuning { budget: 2.0, ..d }),
            ("before, only at most a quarter", Tuning { cores_max: Some(quarter), ..d }),
            ("before, budget doubled and at most a quarter", Tuning { budget: 2.0, cores_max: Some(quarter), ..d }),
        ] {
            arms.push((name.to_owned(), Policy::Daemon(t)));
        }
        for budget in [1.25, 1.5, 2.0, 3.0] {
            arms.push((format!("daemon: settings, budget {budget} x cores"), Policy::Daemon(Tuning { budget, ..best })));
            let narrow = Tuning { budget, cores_max: Some(quarter), ..best };
            arms.push((format!("daemon: settings, budget {budget} x cores, at most a quarter"), Policy::Daemon(narrow)));
        }
        for (name, cores) in [("an eighth", c / 8), ("a quarter", c / 4), ("half", c / 2)] {
            let cores = cores.max(2);
            for total in [1.0, 1.5, 2.0, 3.0] {
                #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "a few slots")]
                let slots = (f64::from(c) * total / f64::from(cores)) as usize;
                arms.push((format!("slots of {name} (2 at least), {total} x cores in all"), Policy::BoundedSlots { slots, cores }));
            }
        }
        arms
    };
    // Mean ask to done and time to finish everything, by scene and policy.
    let measure = |first: u64| -> Vec<Vec<(f64, f64)>> {
        machines
            .iter()
            .map(|(machine, crowd)| {
                let seeds = (first..first + SEEDS)
                    .map(|s| {
                        let heavy = || workload::heavy(if machine.cpus > 4 { 10 } else { 4 }, s);
                        crowd.map_or_else(heavy, |n| workload::crowd(rows, n, 30, 20.0, s, seen))
                    })
                    .collect();
                let scene = Scene { name: "", machine: *machine, seeds };
                arms(machine.cpus)
                    .iter()
                    .map(|(_, p)| {
                        let m = median(&each_seed(&scene, *machine, *p));
                        if m.stuck > 0.0 { (f64::INFINITY, f64::INFINITY) } else { (m.mean_s, m.all_s) }
                    })
                    .collect()
            })
            .collect()
    };
    let worst = |scenes: &[Vec<(f64, f64)>], arm: usize, f: fn(&(f64, f64)) -> f64| -> f64 {
        let over = |s: &Vec<(f64, f64)>| {
            let best = s.iter().map(f).fold(f64::INFINITY, f64::min);
            s.get(arm).map_or(f64::INFINITY, f) / best
        };
        scenes.iter().map(over).fold(0.0, f64::max)
    };
    let (choose, check) = (measure(1), measure(1 + SEEDS));
    println!(
        "| Policy | Ask to done, worst over best: seeds 1-5 / 6-10 | All done, worst over best: 1-5 / 6-10 | Ask to done by scene, s (seeds 6-10) |"
    );
    println!("|---|---|---|---|");
    for (i, (name, _)) in arms(BIG.cpus).iter().enumerate() {
        let by_scene: Vec<String> = check.iter().filter_map(|s| s.get(i)).map(|(mean, _)| format!("{mean:.0}")).collect();
        println!(
            "| {name} | {:.2} / {:.2} | {:.2} / {:.2} | {} |",
            worst(&choose, i, |x| x.0),
            worst(&check, i, |x| x.0),
            worst(&choose, i, |x| x.1),
            worst(&check, i, |x| x.1),
            by_scene.join(", ")
        );
    }
}

/// The owner's options on this Mac and on a machine of 4 cores and 16 GB, 4 GB of it held by other
/// programs: seeds 6 to 10, overload costing 30%, the builds using 1.5 times the CPU the sample saw.
fn options(rows: &[Row]) {
    let seen = 1.0 / 1.5;
    let laptop = Machine { mem_mb: 12_000, ..SMALL };
    for (name, machine, agents, lanes, quiet, busy) in
        [("16 cores, 128 GB", BIG, 29, 10, 1.0, 12.0), ("4 cores, 16 GB", laptop, 7, 4, 0.3, 3.0)]
    {
        let c = machine.cpus;
        println!("\n{name}\n");
        println!(
            "| Policy | Storm outside, 3 threads a core: ask to done, s; threads over cores, max | Agents: ask to done, s | Agents, busy host | Heavy lanes | Threads over cores, agents / busy / heavy, max | Tests under half a core, agents / busy / heavy | Peak MB, agents / heavy | Seeds never finished, agents / busy / heavy |"
        );
        println!("|---|---|---|---|---|---|---|---|---|");
        let full = ships(c, seen);
        // A quarter of the machine's memory at most: 4 GB of 16.
        let floor_mb = Some(if c > 4 { 8192 } else { 4096 });
        for (policy_name, policy) in [
            ("no limit", Policy::NoLimit),
            ("fixed slots", Policy::FixedSlots),
            ("daemon before", Policy::Daemon(Tuning { seen, ..Tuning::BEFORE })),
            ("daemon, with #865", Policy::Daemon(with_865(c, seen))),
            ("with #865, floor a quarter of memory", Policy::Daemon(Tuning { floor_mb, ..with_865(c, seen) })),
            ("tokens for 1 x cores, the other settings", Policy::Daemon(Tuning { budget: 1.0, floor_mb, ..full })),
            ("tokens for 1.2 x cores, as it ships", Policy::Daemon(Tuning { floor_mb, ..full })),
            ("tokens for 1.5 x cores", Policy::Daemon(Tuning { budget: 1.5, floor_mb, ..full })),
            ("tokens for 2 x cores, floor 8 GB", Policy::Daemon(Tuning { budget: 2.0, ..full })),
            ("tokens for 2 x cores", Policy::Daemon(Tuning { budget: 2.0, floor_mb, ..full })),
            (
                "tokens for 2 x cores, no start over a load of 2.5",
                Policy::Daemon(Tuning { budget: 2.0, floor_mb, halt_load: Some(2.5), ..full }),
            ),
            (
                "tokens for 2 x cores, no start over a load of 2",
                Policy::Daemon(Tuning { budget: 2.0, floor_mb, halt_load: Some(2.0), ..full }),
            ),
            ("quarter slots", quarter_slots(c)),
        ] {
            let on = |crowd: Option<u32>, external: f64| {
                let seeds = (1 + SEEDS..=2 * SEEDS)
                    .map(|s| crowd.map_or_else(|| workload::heavy(lanes, s), |n| workload::crowd(rows, n, 30, 20.0, s, seen)))
                    .collect();
                let machine = Machine { external, penalty: 0.3, ..machine };
                let all = each_seed(&Scene { name, machine, seeds }, machine, policy);
                (median(&all), all.iter().filter(|s| s.stuck > 0.0).count())
            };
            let storm = on(Some(agents), 3.0 * f64::from(c)).0;
            let ((a, sa), (b, sb), (h, sh)) = (on(Some(agents), quiet), on(Some(agents), busy), on(None, quiet));
            println!(
                "| {policy_name} | {:.0}; {:.2} | {:.0} | {:.0} | {:.0} | {:.2} / {:.2} / {:.2} | {:.0}% / {:.0}% / {:.0}% | {:.0} / {:.0} | {sa} / {sb} / {sh} |",
                storm.mean_s,
                storm.load_max,
                a.mean_s,
                b.mean_s,
                h.mean_s,
                a.load_max,
                b.load_max,
                h.load_max,
                a.slow_tests_pct,
                b.slow_tests_pct,
                h.slow_tests_pct,
                a.peak_mb,
                h.peak_mb
            );
        }
    }
}

/// How many cores to promise, with and without idle ones given back: seeds 6 to 10, overload costing
/// 30%, the builds using 1.5 times the CPU the sample saw.
fn giveback(rows: &[Row], later: &[Row]) {
    let seen = 1.0 / 1.5;
    let laptop = Machine { mem_mb: 12_000, ..SMALL };
    let crowd = |of: &[Row], n| (1 + SEEDS..=2 * SEEDS).map(|s| workload::crowd(of, n, 30, 20.0, s, seen)).collect();
    let heavy = |n| (1 + SEEDS..=2 * SEEDS).map(|s| workload::heavy(n, s)).collect();
    let on = |m: Machine, external| Machine { external, penalty: 0.3, ..m };
    for scene in [
        Scene { name: "16 cores, 29 agents, the first recording", machine: on(BIG, 1.0), seeds: crowd(rows, 29) },
        Scene { name: "16 cores, 29 agents, the second recording (idle scripts)", machine: on(BIG, 1.0), seeds: crowd(later, 29) },
        Scene { name: "16 cores, 29 agents, the second recording, 8 cores busy outside", machine: on(BIG, 8.0), seeds: crowd(later, 29) },
        Scene { name: "16 cores, 10 agents, the second recording", machine: on(BIG, 1.0), seeds: crowd(later, 10) },
        Scene { name: "16 cores, ten heavy lanes", machine: on(BIG, 1.0), seeds: heavy(10) },
        Scene { name: "4 cores, 7 agents, the second recording", machine: on(laptop, 0.3), seeds: crowd(later, 7) },
        Scene { name: "4 cores, four heavy lanes", machine: on(laptop, 0.3), seeds: heavy(4) },
    ] {
        let c = scene.machine.cpus;
        println!("\n{}\n", scene.name);
        println!(
            "| Tokens a core | Idle cores | Ask to done, mean, s | Wait, median / p95 / longest, s | All done, s | Waiting / running | Threads over cores, max | Tests under half a core |"
        );
        println!("|---|---|---|---|---|---|---|---|");
        let floor_mb = Some(if c > 4 { 8192 } else { 4096 });
        let d = Tuning { floor_mb, ..ships(c, seen) };
        let back = |s: Option<f64>| Tuning { idle_after_s: s, ..d };
        let mut arms: Vec<(String, String, Tuning)> = Vec::new();
        for budget in [1.0, 1.2, 1.5] {
            // Whole tokens, to the nearest, as the daemon does.
            let tokens_a_core = (budget * f64::from(c)).round() / f64::from(c);
            for (name, s) in [("kept", None), ("back after 30 s", Some(30.0))] {
                arms.push((format!("{budget}"), name.into(), Tuning { budget: tokens_a_core, ..back(s) }));
            }
        }
        for s in [10.0, 60.0] {
            arms.push(("1.2".into(), format!("back after {s} s"), back(Some(s))));
        }
        arms.push(("1.2, starts 1 s apart, claim 5 s".into(), "back after 30 s".into(), Tuning { start_gap_s: 1.0, young_s: 5.0, ..d }));
        arms.push(("1.2, builds without a cap".into(), "back after 30 s".into(), Tuning { cores_max: None, ..d }));
        for (tokens, idle, t) in arms {
            let m = median(&each_seed(&scene, scene.machine, Policy::Daemon(t)));
            println!(
                "| {tokens} | {idle} | {:.0} | {:.0} / {:.0} / {:.0} | {:.0} | {:.1} / {:.1} | {:.2} | {:.0}% |{}",
                m.mean_s,
                m.wait_p50_s,
                m.wait_p95_s,
                m.wait_max_s,
                m.all_s,
                m.waiting,
                m.running,
                m.load_max,
                m.slow_tests_pct,
                never_ran(&m)
            );
        }
    }
}

/// What a daemon's `events.jsonl` says, in the numbers the simulation gives: the builds that ended
/// and the `load` lines, from `from` to `to` in Unix seconds.
fn live(events: &str, from: Option<f64>, to: Option<f64>) -> String {
    let lines: Vec<serde_json::Value> = events
        .lines()
        .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
        .filter(|v| v["at"].as_f64().is_some_and(|at| from.is_none_or(|f| at >= f) && to.is_none_or(|t| at < t)))
        .collect();
    let named = |event: &'static str| lines.iter().filter(move |v| v["event"] == event);
    let ended: Vec<(f64, f64)> = named("ended").filter_map(|v| Some((v["waited_s"].as_f64()?, v["wall_s"].as_f64()?))).collect();
    let took: Vec<f64> = ended.iter().map(|(w, r)| w + r).collect();
    let q = |xs: &[f64], at: f64| quantile(&mut xs.to_vec(), at);
    let waits: Vec<f64> = ended.iter().map(|(w, _)| *w).collect();
    let sum = |field: &str| named("ended").filter_map(|v| v[field].as_f64()).sum::<f64>();
    let mut out = format!(
        "{} builds; ask to done, mean / median / p95, s: {:.0} / {:.0} / {:.0}; wait, median / p95 / longest, s: {:.0} / {:.0} / {:.0}\nof each core held, {:.2} was seen in use\n",
        ended.len(),
        mean(&took),
        q(&took, 0.5),
        q(&took, 0.95),
        q(&waits, 0.5),
        q(&waits, 0.95),
        q(&waits, 1.0),
        sum("cpu_s") / sum("held_core_s").max(1e-9)
    );
    for field in ["promised", "granted", "used", "busy", "outside", "load1", "running", "waiting"] {
        let xs: Vec<f64> = named("load").filter_map(|v| v[field].as_f64()).collect();
        out += &format!("{field}: mean {:.1}, p95 {:.1}, most {:.1}\n", mean(&xs), q(&xs, 0.95), q(&xs, 1.0));
    }
    out
}

fn tunings(seen: f64) -> Vec<(&'static str, Tuning)> {
    let d = Tuning { seen, ..Tuning::BEFORE };
    let both = Tuning { fit: true, cores_min: 2, start_gap_s: 0.5, bound: Some(Limit::Seconds(300.0)), ..d };
    vec![
        ("as before", d),
        ("starts 0 s apart", Tuning { start_gap_s: 0.0, ..d }),
        ("starts 0.5 s apart", Tuning { start_gap_s: 0.5, ..d }),
        ("starts 1 s apart", Tuning { start_gap_s: 1.0, ..d }),
        ("starts 5 s apart", Tuning { start_gap_s: 5.0, ..d }),
        ("at least 1 core", Tuning { cores_min: 1, ..d }),
        ("at least 2 cores", Tuning { cores_min: 2, ..d }),
        ("at least 8 cores", Tuning { cores_min: 8, ..d }),
        ("whole claim for 3 s, not 10", Tuning { young_s: 3.0, ..d }),
        ("no lending", Tuning { lend: false, ..d }),
        ("no lending, arrival order", Tuning { lend: false, short_first: false, ..d }),
        ("unknown builds taken for 5 s", Tuning { unknown_s: Some(5.0), ..d }),
        ("small builds pass the head", Tuning { reserve: false, ..d }),
        ("cores fitted to history", Tuning { fit: true, ..d }),
        ("fitted, at least 1 core", Tuning { fit: true, cores_min: 1, ..d }),
        ("fitted, at least 2 cores", Tuning { fit: true, cores_min: 2, ..d }),
        ("fitted, at least 1, 0.5 s apart", Tuning { fit: true, cores_min: 1, start_gap_s: 0.5, ..d }),
        ("fitted, at least 2, 0.5 s apart", Tuning { fit: true, cores_min: 2, start_gap_s: 0.5, ..d }),
        ("first after 5 minutes", Tuning { bound: Some(Limit::Seconds(300.0)), ..d }),
        ("fitted, at least 1, 0.5 s apart, first after 5 minutes", Tuning { cores_min: 1, ..both }),
        ("fitted, at least 2, 0.5 s apart, first after 5 minutes", both),
    ]
}

/// Each setting against the shipped ones, seed by seed: the median ratio, and on how many seeds it
/// was better by more than half a percent.
fn tune(rows: &[Row], seen: f64) {
    for scene in scenes(rows, seen) {
        let new = ("as it ships", ships(scene.machine.cpus, seen));
        println!("\n{}\n", scene.name);
        println!(
            "| Setting | All done, ratio (seeds better) | Mean ask to done, ratio | p95 ask to done, ratio | Median / p95, s | Short builds' mean wait, s | Time over 1.25 |"
        );
        println!("|---|---|---|---|---|---|---|");
        let mut base: Vec<Summary> = Vec::new();
        for (name, t) in tunings(seen).into_iter().chain([new]) {
            let got = each_seed(&scene, scene.machine, Policy::Daemon(t));
            if base.is_empty() {
                base.clone_from(&got);
            }
            let ratio = |f: fn(&Summary) -> f64| -> String {
                let mut r: Vec<f64> = got.iter().zip(&base).map(|(g, b)| f(g) / f(b).max(1e-9)).collect();
                let better = r.iter().filter(|x| **x < 0.995).count();
                format!("{:.2} ({better})", quantile(&mut r, 0.5))
            };
            let m = median(&got);
            println!(
                "| {name} | {} | {} | {} | {:.1} / {:.1} | {:.1} | {:.0}% |{}",
                ratio(|s| s.all_s),
                ratio(|s| s.mean_s),
                ratio(|s| s.p95_s),
                m.p50_s,
                m.p95_s,
                m.short_wait_mean_s,
                m.over_pct,
                never_ran(&m)
            );
        }
    }
}

/// What the recording itself says, no model: how long builds waited, and how many cores they held
/// against how many they used.
fn day(rows: &[Row]) {
    let mut waits: Vec<f64> = rows.iter().map(|r| r.granted_s - r.asked_s).collect();
    let over = |s: f64| waits.iter().filter(|w| **w > s).count();
    let (one, ten) = (over(1.0), over(10.0));
    let held: f64 = rows.iter().map(|r| f64::from(r.cores) * r.wall_s).sum();
    let used: f64 = rows.iter().map(|r| r.cpu_s).sum();
    let total: f64 = waits.iter().sum();
    let mut walls: Vec<f64> = rows.iter().map(|r| r.wall_s).collect();
    println!("{} builds, wall time median {:.1} s, p95 {:.1} s", rows.len(), quantile(&mut walls, 0.5), quantile(&mut walls, 0.95));
    println!("waited over 1 s: {one}, over 10 s: {ten}, in all {total:.0} s, longest {:.0} s", quantile(&mut waits, 1.0));
    println!("core-seconds held {held:.0}, seen in use {used:.0} ({:.0}%)", 100.0 * used / held);
}

fn main() -> std::process::ExitCode {
    let Some(rows) = workload::rows(workload::RECORDED) else {
        eprintln!("the recording doesn't parse");
        return std::process::ExitCode::FAILURE;
    };
    let args: Vec<String> = std::env::args().skip(1).collect();
    let seen = args.get(1).and_then(|s| s.parse().ok()).filter(|s| (0.01..=1.0).contains(s)).unwrap_or(1.0);
    match args.first().map(String::as_str) {
        None | Some("compare") => {
            day(&rows);
            compare(&rows, seen);
        }
        Some("tune") => tune(&rows, seen),
        Some("crowd") => crowded(&rows, seen),
        Some("rank") => rank(&rows),
        Some("sweep") => sweep(&rows),
        Some("options") => options(&rows),
        Some("giveback") => {
            let Some(later) = workload::rows(workload::LATER) else { return std::process::ExitCode::FAILURE };
            giveback(&rows, &later);
        }
        Some("live") => {
            let Some(text) = args.get(1).and_then(|f| std::fs::read_to_string(f).ok()) else {
                eprintln!("replay live EVENTS [FROM [TO]]: a daemon's build-daemon/events.jsonl, times in Unix seconds");
                return std::process::ExitCode::from(2);
            };
            let at = |i: usize| args.get(i).and_then(|t| t.parse().ok());
            print!("{}", live(&text, at(2), at(3)));
        }
        Some("memory") => {
            let text = args.get(1).and_then(|f| std::fs::read_to_string(f).ok());
            let n = |i: usize| args.get(i).and_then(|t| t.parse::<f64>().ok());
            let (Some(text), Some(from), Some(to), Some(mb), Some(external)) = (text, n(2), n(3), n(4), n(5)) else {
                eprintln!(
                    "replay memory HISTORY FROM TO MB BUSY: a daemon's build-daemon/history.jsonl, times in Unix seconds, on 16 cores with MB available and BUSY cores used by others"
                );
                return std::process::ExitCode::from(2);
            };
            #[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "megabytes from the command line")]
            let machine = Machine { mem_mb: mb as u64, external, ..BIG };
            for (name, wrong_record, new_scripts) in [
                ("as recorded", false, false),
                ("with the largest record learned last", true, false),
                ("the same, each script new", true, true),
            ] {
                println!("{name}: {}", memory::line(&text, memory::Window { from, to, new_scripts, wrong_record }, machine, 1.0));
            }
        }
        Some("real") => return real::main(args.get(1..).unwrap_or_default()),
        Some(other) => {
            eprintln!(
                "replay [compare|tune|crowd] [SEEN], replay rank, replay sweep, replay options, replay giveback, replay live LOG, replay memory or replay real, not {other}"
            );
            return std::process::ExitCode::from(2);
        }
    }
    std::process::ExitCode::SUCCESS
}
