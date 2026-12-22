//! Real cargo builds under each policy in turn, beside what the simulation says of them.
//!
//! Every lane is a small workspace of its own: `wide` libraries that don't depend on each other and
//! a program that uses them, one codegen unit each, so a lane never compiles on more than `wide`
//! threads. A lane builds it cold, then `edits` times changes one library and builds again. Policies
//! take turns and each round starts with another one. Nothing here touches the owner's daemon, slots
//! or state: the daemon and the slots it starts live under `--dir`.
//!
//! The scripts' fixed slots are gone, so this file takes their place: 3 builds at once, half the
//! cores each, waiters looking again every 2 s. The recommended slots are the same with other numbers.

#![expect(clippy::disallowed_methods, reason = "it measures real processes in real time, from a tool nothing ships")]

use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};

use waaagh_builds::history::{Key, Run};
use waaagh_builds::protocol::{Kind, Tool};

use crate::sim::{Bound, Build, Lane, Machine, Phase, Policy, Tuning, run};
use crate::{Summary, quantile, quarter_slots, recommended};

type Error = Box<dyn std::error::Error + Send + Sync>;

/// Variables of a grant or slot this may itself run in: none reaches the builds.
const INHERITED: &[&str] = &[
    "CARGO_BUILD_JOBS",
    "CARGO_MAKEFLAGS",
    "CARGO_TARGET_DIR",
    "GATE_SLOT_KIND",
    "MAKEFLAGS",
    "ORCHESTRATE_BUILD_DAEMON",
    "ORCHESTRATE_SLOT_HELD",
    "ORCHESTRATE_SLOT_HOLDER",
    "RUSTFLAGS",
    "WAAAGH_BUILD_CORES",
    "WAAAGH_BUILD_GRANT",
];

struct Options {
    waaagh: PathBuf,
    scripts: PathBuf,
    dir: PathBuf,
    cores: u32,
    lanes: u32,
    wide: u32,
    edits: u32,
    rounds: u32,
    /// Functions in a library: about how long it compiles.
    heft: u32,
    /// The daemon takes the host for otherwise idle, so its external load is 0.
    ignore_outside: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Arm {
    NoLimit,
    FixedSlots,
    CoreBudget,
    Daemon,
    QuarterSlots,
    Recommended,
}

impl Arm {
    const ALL: &'static [(Arm, &'static str)] = &[
        (Arm::NoLimit, "no limit"),
        (Arm::FixedSlots, "fixed slots"),
        (Arm::CoreBudget, "core budget"),
        (Arm::Daemon, "daemon as shipped"),
        (Arm::QuarterSlots, "quarter slots"),
        (Arm::Recommended, "daemon as recommended"),
    ];

    fn policy(self, cores: u32) -> Policy {
        match self {
            Arm::NoLimit => Policy::NoLimit,
            Arm::FixedSlots => Policy::FixedSlots,
            Arm::CoreBudget => Policy::CoreBudget,
            Arm::Daemon => Policy::Daemon(Tuning::SHIPPED),
            Arm::QuarterSlots => quarter_slots(cores),
            // The bound on being passed is not in the daemon, and no build here waits that long.
            Arm::Recommended => Policy::Daemon(recommended(cores, 1.0)),
        }
    }
}

pub(crate) const USAGE: &str = "replay real --waaagh BIN --scripts DIR --dir EMPTY_DIR [--cores 8] [--lanes 4] [--wide 2] [--edits 2] [--rounds 2] [--heft 200] [--ignore-outside]
  BIN: target/release/waaagh; DIR: skills/orchestrate/scripts; EMPTY_DIR: a short path, made if missing";

fn options(args: &[String]) -> Result<Options, Error> {
    let mut o = Options {
        waaagh: PathBuf::new(),
        scripts: PathBuf::new(),
        dir: PathBuf::new(),
        cores: 8,
        lanes: 4,
        wide: 2,
        edits: 2,
        rounds: 2,
        heft: 200,
        ignore_outside: false,
    };
    let mut it = args.iter();
    while let Some(a) = it.next() {
        if a == "--ignore-outside" {
            o.ignore_outside = true;
            continue;
        }
        let v = it.next().ok_or_else(|| format!("{a} needs a value"))?;
        match a.as_str() {
            "--waaagh" => o.waaagh = std::fs::canonicalize(v)?,
            "--scripts" => o.scripts = std::fs::canonicalize(v)?,
            "--dir" => {
                std::fs::create_dir_all(v)?;
                o.dir = std::fs::canonicalize(v)?;
            }
            "--cores" => o.cores = v.parse()?,
            "--lanes" => o.lanes = v.parse()?,
            "--wide" => o.wide = v.parse()?,
            "--edits" => o.edits = v.parse()?,
            "--rounds" => o.rounds = v.parse()?,
            "--heft" => o.heft = v.parse()?,
            _ => return Err(format!("unknown argument {a}").into()),
        }
    }
    if o.waaagh.as_os_str().is_empty() || o.scripts.as_os_str().is_empty() || o.dir.as_os_str().is_empty() {
        return Err("--waaagh, --scripts and --dir are needed".into());
    }
    if std::fs::read_dir(&o.dir)?.next().is_some() {
        return Err(format!("{} is not empty", o.dir.display()).into());
    }
    Ok(o)
}

/// A library of `heft` functions, each with a sort of its own to compile; `edit` changes one.
fn library(heft: u32, edit: u32) -> String {
    let mut s = String::new();
    for i in 0..heft {
        let k = if i == 0 { edit + 1 } else { i };
        s += &format!(
            "pub fn f{i}(x: &mut Vec<u64>) -> u64 {{ x.sort_by_key(|v| v.rotate_left({}) ^ {k}); x.iter().fold({k}, |a, b| a.wrapping_mul(31) ^ b) }}\n",
            i % 63 + 1
        );
    }
    s
}

fn write_lane(o: &Options, dir: &Path) -> Result<(), Error> {
    let libs: Vec<String> = (0..o.wide).map(|w| format!("lib{w}")).collect();
    let deps: String = libs.iter().map(|l| format!("{l} = {{ path = \"{l}\" }}\n")).collect();
    std::fs::create_dir_all(dir.join("src"))?;
    std::fs::write(
        dir.join("Cargo.toml"),
        format!(
            "[workspace]\nmembers = [{}]\n[package]\nname = \"lane\"\nversion = \"0.0.0\"\nedition = \"2024\"\n[dependencies]\n{deps}[profile.dev]\nopt-level = 3\ndebug = false\nincremental = false\ncodegen-units = 1\n",
            libs.iter().map(|l| format!("\"{l}\"")).collect::<Vec<_>>().join(", ")
        ),
    )?;
    let uses: String = libs.iter().map(|l| format!("    println!(\"{{}}\", {l}::f0(&mut vec![3, 1, 2]));\n")).collect();
    std::fs::write(dir.join("src/main.rs"), format!("fn main() {{\n{uses}}}\n"))?;
    for l in &libs {
        std::fs::create_dir_all(dir.join(l).join("src"))?;
        std::fs::write(dir.join(l).join("Cargo.toml"), format!("[package]\nname = \"{l}\"\nversion = \"0.0.0\"\nedition = \"2024\"\n"))?;
        std::fs::write(dir.join(l).join("src/lib.rs"), library(o.heft, 0))?;
    }
    Ok(())
}

fn clean_env(c: &mut Command) -> &mut Command {
    for v in INHERITED {
        c.env_remove(v);
    }
    c.stdin(Stdio::null()).stdout(Stdio::null())
}

/// One build under `arm`: its seconds from asking to done.
fn build(o: &Options, arm: Arm, lane: &Path, slots: &AtomicU32) -> Result<f64, Error> {
    let asked = Instant::now();
    let half = (o.cores / 2).max(2);
    let mut c = match arm {
        Arm::NoLimit | Arm::FixedSlots | Arm::QuarterSlots => Command::new("cargo"),
        Arm::CoreBudget => {
            let mut c = Command::new(o.scripts.join("heavy-build-slot.sh"));
            c.args(["--wait", "600", "--", "cargo"]);
            c
        }
        Arm::Daemon | Arm::Recommended => {
            let mut c = Command::new(&o.waaagh);
            c.args(["build", "run", "--wait", "600s"]);
            if arm == Arm::Recommended {
                let t = recommended(o.cores, 1.0);
                let most = t.cores_max.unwrap_or(o.cores).to_string();
                c.args(["--cores-min", &t.cores_min.to_string(), "--cores-max", &most]);
            }
            c.args(["--", "cargo"]);
            c
        }
    };
    clean_env(&mut c).args(["build", "--offline", "--quiet"]).current_dir(lane);
    c.env("ORCHESTRATE_STATE_DIR", o.dir.join("state")).env("ORCHESTRATE_BUILD_AGENT", "0").env("ORCHESTRATE_BUILD_DIRS", "off");
    match arm {
        Arm::NoLimit => {
            c.env("CARGO_BUILD_JOBS", o.cores.to_string());
        }
        Arm::FixedSlots | Arm::QuarterSlots => {
            let jobs = if arm == Arm::FixedSlots { half } else { (o.cores / 4).max(2) };
            c.env("CARGO_BUILD_JOBS", jobs.to_string());
            while slots.try_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1)).is_err() {
                std::thread::sleep(Duration::from_secs(2));
            }
        }
        Arm::CoreBudget => {
            c.env("ORCHESTRATE_CARGO_CORES", o.cores.to_string()).env("HEAVY_BUILD_CARGO_JOBS", half.to_string());
        }
        Arm::Daemon | Arm::Recommended => {}
    }
    let status = c.stderr(Stdio::null()).status();
    if matches!(arm, Arm::FixedSlots | Arm::QuarterSlots) {
        slots.fetch_add(1, Ordering::SeqCst);
    }
    let status = status?;
    if !status.success() {
        return Err(format!("{arm:?}: a build in {} ended with {status}", lane.display()).into());
    }
    Ok(asked.elapsed().as_secs_f64())
}

/// The daemon of one arm, ended when dropped.
struct Served(Child);

impl Drop for Served {
    fn drop(&mut self) {
        // It ends itself when its stdin closes; `wait` closes it first.
        let _ = self.0.wait();
    }
}

fn serve(o: &Options, arm: Arm) -> Result<Served, Error> {
    let mut c = Command::new(&o.waaagh);
    let tokens = if arm == Arm::Recommended { 2 * o.cores } else { o.cores };
    clean_env(&mut c).args(["build", "serve", "--lifeline-stdin", "--cores", &tokens.to_string()]);
    if arm == Arm::Recommended {
        c.args(["--start-gap-ms", "500", "--young-ms", "3000"]);
    }
    if o.ignore_outside {
        let busy = o.dir.join("busy");
        std::fs::write(&busy, "0")?;
        c.arg("--busy-from").arg(busy);
    }
    c.env("ORCHESTRATE_STATE_DIR", o.dir.join("state")).stdin(Stdio::piped()).stderr(Stdio::null());
    let served = Served(c.spawn()?);
    // Its first full window of outside load.
    std::thread::sleep(Duration::from_secs(12));
    Ok(served)
}

struct Lap {
    all_s: f64,
    took: Vec<f64>,
}

/// Every lane's builds under `arm`, lanes 2 s apart.
fn lap(o: &Options, arm: Arm, lanes: &[PathBuf]) -> Result<Lap, Error> {
    for l in lanes {
        let target = l.join("target");
        if target.exists() {
            std::fs::remove_dir_all(target)?;
        }
    }
    let served = if matches!(arm, Arm::Daemon | Arm::Recommended) { Some(serve(o, arm)?) } else { None };
    let slots = AtomicU32::new(if arm == Arm::QuarterSlots { 2 * o.cores / (o.cores / 4).max(2) } else { 3 });
    let start = Instant::now();
    let took: Result<Vec<Vec<f64>>, Error> = std::thread::scope(|s| {
        let hs: Vec<_> = lanes
            .iter()
            .enumerate()
            .map(|(i, l)| {
                let slots = &slots;
                s.spawn(move || -> Result<Vec<f64>, Error> {
                    std::thread::sleep(Duration::from_secs(2 * i as u64));
                    let mut took = vec![build(o, arm, l, slots)?];
                    for e in 1..=o.edits {
                        std::fs::write(l.join("lib0/src/lib.rs"), library(o.heft, e))?;
                        took.push(build(o, arm, l, slots)?);
                    }
                    std::fs::write(l.join("lib0/src/lib.rs"), library(o.heft, 0))?;
                    Ok(took)
                })
            })
            .collect();
        hs.into_iter().map(|h| h.join().unwrap_or_else(|_| Err("a lane panicked".into()))).collect()
    });
    let all_s = start.elapsed().as_secs_f64();
    drop(served);
    Ok(Lap { all_s, took: took?.into_iter().flatten().collect() })
}

fn load1() -> String {
    let out = Command::new("uptime").output().map_or_else(|_| String::new(), |o| String::from_utf8_lossy(&o.stdout).into_owned());
    out.rsplit_once(':').map_or_else(String::new, |(_, l)| l.split_whitespace().next().unwrap_or("").trim_end_matches(',').to_owned())
}

/// Wall and CPU seconds of a cold build and of one after an edit, alone on the host.
fn alone(o: &Options, lane: &Path) -> Result<[(f64, f64); 2], Error> {
    let one = || -> Result<(f64, f64), Error> {
        let mut c = Command::new("/usr/bin/time");
        clean_env(&mut c).args(["-p", "cargo", "build", "--offline", "--quiet"]).current_dir(lane);
        let out = c.output()?;
        if !out.status.success() {
            return Err(String::from_utf8_lossy(&out.stderr).into_owned().into());
        }
        let text = String::from_utf8_lossy(&out.stderr).into_owned();
        let field = |name: &str| text.lines().find_map(|l| l.strip_prefix(name)?.trim().parse::<f64>().ok()).unwrap_or(0.0);
        Ok((field("real"), field("user") + field("sys")))
    };
    let cold = one()?;
    std::fs::write(lane.join("lib0/src/lib.rs"), library(o.heft, 1))?;
    let edit = one()?;
    std::fs::write(lane.join("lib0/src/lib.rs"), library(o.heft, 0))?;
    Ok([cold, edit])
}

/// What the simulation says the same lanes would do.
fn predicted(o: &Options, [cold, edit]: [(f64, f64); 2], arm: Arm) -> Summary {
    let shape = |name: &str, (wall, cpu): (f64, f64), cold| Build {
        key: Key { repo: String::new(), tool: Tool::Cargo, kind: Kind::Build, argv: vec![name.to_owned()], cold },
        phases: vec![Phase { work: cpu, par: (cpu / wall.max(0.01)).max(0.1), bound: Bound::Jobs }],
        peak_mb: 500,
        jobserver: true,
    };
    let lanes: Vec<Lane> = (0..o.lanes)
        .map(|i| {
            let mut builds = vec![(0.0, shape("build", cold, true))];
            builds.extend((0..o.edits).map(|_| (0.0, shape("build", edit, false))));
            Lane { start: 2.0 * f64::from(i), builds }
        })
        .collect();
    let m = Machine { cpus: o.cores, mem_mb: 60_000, external: 0.0, penalty: 0.0 };
    crate::summary(&run(&lanes, m, arm.policy(o.cores)))
}

/// How long every round takes, the two daemons' first windows included.
fn expected_s(o: &Options, solo: [(f64, f64); 2]) -> f64 {
    let round: f64 = Arm::ALL.iter().map(|(arm, _)| predicted(o, solo, *arm).all_s).sum();
    f64::from(o.rounds) * (round + 24.0)
}

fn median(xs: &[f64]) -> f64 {
    quantile(&mut xs.to_vec(), 0.5)
}

fn compare(o: &Options) -> Result<(), Error> {
    let lanes: Vec<PathBuf> = (0..o.lanes).map(|i| o.dir.join(format!("lane{i}"))).collect();
    for l in &lanes {
        write_lane(o, l)?;
    }
    let first = lanes.first().ok_or("no lanes")?;
    println!("1-minute load before: {}", load1());
    let solo = alone(o, first)?;
    println!("alone: cold {:.1} s ({:.1} CPU s), after an edit {:.1} s ({:.1} CPU s)", solo[0].0, solo[0].1, solo[1].0, solo[1].1);
    println!("about {:.0} minutes, by the simulation", expected_s(o, solo) / 60.0);
    let mut laps: Vec<(Arm, Lap)> = Vec::new();
    for round in 0..o.rounds as usize {
        for i in 0..Arm::ALL.len() {
            let Some((arm, name)) = Arm::ALL.get((i + round) % Arm::ALL.len()) else { continue };
            let before = load1();
            let l = lap(o, *arm, &lanes)?;
            println!(
                "round {round}, {name}: all done in {:.1} s, a build {:.1} s; load {before} then {}",
                l.all_s,
                median(&l.took),
                load1()
            );
            laps.push((*arm, l));
        }
    }
    println!("\n| Policy | All done, s: each round | simulated | Ask to done, median / longest, s | simulated |\n|---|---|---|---|---|");
    for (arm, name) in Arm::ALL {
        let mine: Vec<&Lap> = laps.iter().filter(|(a, _)| a == arm).map(|(_, l)| l).collect();
        let each: Vec<String> = mine.iter().map(|l| format!("{:.0}", l.all_s)).collect();
        let mut took: Vec<f64> = mine.iter().flat_map(|l| l.took.iter().copied()).collect();
        let p = predicted(o, solo, *arm);
        println!(
            "| {name} | {} | {:.0} | {:.1} / {:.1} | {:.1} / {:.1} |",
            each.join(", "),
            p.all_s,
            quantile(&mut took, 0.5),
            quantile(&mut took, 1.0),
            p.p50_s,
            p.p95_s
        );
    }
    // What the daemon's one-second sample saw of the builds' CPU time.
    let text = std::fs::read_to_string(o.dir.join("state/build-daemon/history.jsonl")).unwrap_or_default();
    let runs: Vec<Run> = text.lines().filter_map(|l| serde_json::from_str(l).ok()).collect();
    for (cold, (_, cpu)) in [(true, solo[0]), (false, solo[1])] {
        let saw: Vec<f64> = runs.iter().filter(|r| r.key.cold == cold).map(|r| r.cpu_s).collect();
        println!(
            "{} builds: the daemon recorded {:.1} CPU s (median of {}), alone they used {cpu:.1}",
            if cold { "cold" } else { "edited" },
            median(&saw),
            saw.len()
        );
    }
    Ok(())
}

pub(crate) fn main(args: &[String]) -> ExitCode {
    let o = match options(args) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("{e}\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    match compare(&o) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn asked(s: &str) -> Vec<String> {
        s.split(' ').map(str::to_owned).collect()
    }

    #[test]
    fn missing_folders_and_unknown_arguments_are_refused() {
        for a in ["--cores 4", "--cores", "--cores x", "--nothing 1"] {
            assert!(options(&asked(a)).is_err(), "{a}");
        }
    }

    #[test]
    fn an_edit_changes_one_function_of_a_library() {
        let (a, b) = (library(5, 0), library(5, 1));
        assert_eq!(a.lines().count(), 5);
        assert_eq!(a.lines().zip(b.lines()).filter(|(x, y)| x != y).count(), 1);
    }

    #[test]
    fn the_expected_time_counts_every_policy_and_round() {
        let o = |rounds| Options {
            waaagh: PathBuf::new(),
            scripts: PathBuf::new(),
            dir: PathBuf::new(),
            cores: 16,
            lanes: 10,
            wide: 16,
            edits: 2,
            rounds,
            heft: 100,
            ignore_outside: false,
        };
        let solo = [(9.0, 136.0), (8.5, 8.5)];
        for (arm, name) in Arm::ALL {
            println!("{name}: {:.0} s", predicted(&o(1), solo, *arm).all_s);
        }
        let once = expected_s(&o(1), solo);
        println!("a round: {once:.0} s");
        assert!(once > 6.0 * 1530.0 / 16.0, "less than the work of six policies on 16 cores: {once}");
        assert!((expected_s(&o(3), solo) - 3.0 * once).abs() < 1e-6);
    }
}
