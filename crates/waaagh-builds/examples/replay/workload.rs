//! What the simulation runs: builds recorded by the live daemon, and generated lanes whose shapes are
//! drawn around the recorded ones.

use waaagh_builds::history::Key;
use waaagh_builds::protocol::{Kind, Tool};

use crate::sim::{Bound, Build, Lane, Phase};

/// Every build the owner's daemon ran on 2026-12-21 from 15:54 to 23:30 UTC, numbers only: when it
/// was asked for (the latest time its place in the daemon's numbering allows) and granted, its
/// history key as a number, and its line of `history.jsonl`.
pub(crate) const RECORDED: &str = include_str!("builds-2026-12-21.csv");

/// The 1,652 builds after those, to the evening of 2026-12-21, in the same columns but without the
/// two times. Many are scripts that hold two cores for minutes and use almost none.
pub(crate) const LATER: &str = include_str!("builds-2026-12-22.csv");

/// One row of [`RECORDED`].
#[derive(Clone, Debug)]
pub(crate) struct Row {
    pub(crate) asked_s: f64,
    pub(crate) granted_s: f64,
    pub(crate) wall_s: f64,
    pub(crate) cpu_s: f64,
    pub(crate) peak_cores: f64,
    pub(crate) peak_mb: u64,
    pub(crate) cores: u32,
    pub(crate) key: Key,
}

/// Splitmix64: a few seeded numbers, the same on every host.
pub(crate) struct Rng(pub(crate) u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn range(&mut self, lo: f64, hi: f64) -> f64 {
        lo + (hi - lo) * (self.next() >> 11) as f64 / (1u64 << 53) as f64
    }

    fn pick<'a, T>(&mut self, xs: &'a [T]) -> Option<&'a T> {
        usize::try_from(self.next() % xs.len().max(1) as u64).ok().and_then(|i| xs.get(i))
    }
}

fn named<T: serde::de::DeserializeOwned>(s: &str) -> Option<T> {
    serde_json::from_value(serde_json::Value::String(s.to_owned())).ok()
}

fn row(line: &str) -> Option<Row> {
    let f: Vec<&str> = line.split(',').collect();
    let [asked, granted, key, tool, kind, cold, wall, cpu, peak, mb, cores] = f.as_slice() else { return None };
    Some(Row {
        asked_s: asked.parse().ok()?,
        granted_s: granted.parse().ok()?,
        wall_s: wall.parse().ok()?,
        cpu_s: cpu.parse().ok()?,
        peak_cores: peak.parse().ok()?,
        peak_mb: mb.parse().ok()?,
        cores: cores.parse().ok()?,
        key: Key { repo: String::new(), tool: named(tool)?, kind: named(kind)?, argv: vec![(*key).to_owned()], cold: *cold == "1" },
    })
}

/// The rows of a recording; `None` when a line doesn't parse.
pub(crate) fn rows(csv: &str) -> Option<Vec<Row>> {
    csv.lines().skip(1).map(row).collect()
}

/// A recorded run as phases with the same wall time, CPU time and peak: half of a narrow stretch, a
/// wide one at the peak, the other half. `seen` is the share of its CPU time the daemon's sample
/// caught. A test's wide stretch is half compiler jobs, half test threads.
pub(crate) fn shape(r: &Row, seen: f64) -> Build {
    let wall = r.wall_s.max(0.05);
    let cpu = (r.cpu_s / seen).max(0.02 * wall);
    let mean = cpu / wall;
    let peak = (r.peak_cores / seen).max(mean);
    let narrow = if mean > 1.0 { 1.0 } else { mean / 2.0 };
    let wide_s = if peak - narrow > 1e-9 { (cpu - narrow * wall) / (peak - narrow) } else { wall };
    let calm = Phase { work: (wall - wide_s).max(0.0) * narrow / 2.0, par: narrow, bound: Bound::Jobs };
    let wide = Phase { work: wide_s * peak, par: peak, bound: Bound::Jobs };
    let phases = if r.key.kind == Kind::Test {
        let half = Phase { work: wide.work / 2.0, ..wide };
        vec![calm, half, Phase { bound: Bound::TestThreads, ..half }, calm]
    } else {
        vec![calm, wide, calm]
    };
    let jobserver = match r.key.tool {
        Tool::Cargo => r.key.kind != Kind::Other,
        Tool::Nextest | Tool::Make => true,
        Tool::Generic | Tool::Gradle | Tool::Xcodebuild => false,
    };
    Build { key: r.key.clone(), phases: phases.into_iter().filter(|p| p.work > 0.0).collect(), peak_mb: r.peak_mb, jobserver }
}

/// The recorded day cut into `folds` equal parts laid over each other, so that many times as many
/// builds are asked for at once. Seed 0 keeps each build at its own time; another seed redraws, from
/// all the builds of the day, which build is asked for at each time.
pub(crate) fn recorded(rows: &[Row], folds: u32, seed: u64, seen: f64) -> Vec<Lane> {
    let mut rng = Rng(seed);
    let span = rows.iter().map(|r| r.asked_s).fold(0.0, f64::max) + 1.0;
    let part = span / f64::from(folds.max(1));
    rows.iter()
        .map(|r| {
            let b = if seed == 0 { r } else { rng.pick(rows).unwrap_or(r) };
            Lane { start: r.asked_s % part, builds: vec![(0.0, shape(b, seen))] }
        })
        .collect()
}

/// The crowd the live daemon had on 2026-12-21 at 23:40 UTC: `lanes` agents, each asking for
/// `builds` builds one after another, drawn from the recorded ones, `think` seconds apart on average.
pub(crate) fn crowd(rows: &[Row], lanes: u32, builds: u32, think: f64, seed: u64, seen: f64) -> Vec<Lane> {
    let mut rng = Rng(seed ^ 0xC0DE);
    (0..lanes)
        .map(|_| Lane {
            start: rng.range(0.0, 2.0 * think),
            builds: (0..builds).filter_map(|_| Some((rng.range(0.0, 2.0 * think), shape(rng.pick(rows)?, seen)))).collect(),
        })
        .collect()
}

fn made(name: &str, kind: Kind, cold: bool, peak_mb: u64, phases: Vec<Phase>) -> Build {
    let tool = if kind == Kind::Test { Tool::Nextest } else { Tool::Cargo };
    Build { key: Key { repo: "sim".into(), tool, kind, argv: vec![name.to_owned()], cold }, phases, peak_mb, jobserver: true }
}

/// The document's throughput workload ("Measuring throughput"): `lanes` lanes, 30 s apart, each a
/// cold build and its tests, then three times an edit, an incremental build and the tests, with 5 to
/// 40 s of thinking between. A cold build is 150 to 300 CPU seconds and a test run 100 to 220, around
/// the widest recorded ones (a cold build of 219 CPU seconds, test runs of 150 to 170).
pub(crate) fn heavy(lanes: u32, seed: u64) -> Vec<Lane> {
    let mut rng = Rng(seed ^ 0xA5A5);
    let jobs = |work, par| Phase { work, par, bound: Bound::Jobs };
    (0..lanes)
        .map(|i| {
            let cold = rng.range(150.0, 300.0);
            let edit = rng.range(5.0, 20.0);
            let link = rng.range(2.0, 8.0);
            let compile = rng.range(10.0, 40.0);
            let run = rng.range(90.0, 160.0);
            let mut test = || {
                let run = Phase { work: run * rng.range(0.9, 1.1), par: 16.0, bound: Bound::TestThreads };
                let build = made("test", Kind::Test, false, 1900, vec![jobs(compile, 6.0), jobs(link, 1.0), run]);
                (rng.range(5.0, 40.0), build)
            };
            let first = made("build", Kind::Build, true, 3000, vec![jobs(3.0, 1.0), jobs(cold, 16.0), jobs(2.0 * link, 1.0)]);
            let mut builds = vec![(0.0, first), test()];
            for _ in 0..3 {
                builds.push((20.0, made("build", Kind::Build, false, 1500, vec![jobs(edit, 4.0), jobs(link, 1.0)])));
                builds.push(test());
            }
            Lane { start: 30.0 * f64::from(i), builds }
        })
        .collect()
}
