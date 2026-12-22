//! The simulation against cases worked out by hand, and the recording it reads.

use waaagh_builds::history::Key;
use waaagh_builds::protocol::{Kind, Tool};

use crate::memory::{self, Window};
use crate::sim::{Bound, Build, Lane, Machine, Outcome, Phase, Policy, Tuning, run};
use crate::workload::{RECORDED, crowd, heavy, recorded, rows, shape};
use crate::{BIG, live, summary};

const EVERY: &[Policy] = &[
    Policy::NoLimit,
    Policy::FixedSlots,
    Policy::CoreBudget,
    Policy::BoundedSlots { slots: 4, cores: 8 },
    Policy::Daemon(Tuning::BEFORE),
    Policy::Measured(Tuning::BEFORE),
];

fn one(work: f64, par: f64) -> Build {
    Build {
        key: Key { repo: String::new(), tool: Tool::Cargo, kind: Kind::Build, argv: Vec::new(), cold: false },
        phases: vec![Phase { work, par, bound: Bound::Jobs }],
        peak_mb: 100,
        jobserver: true,
    }
}

fn together(n: usize, b: &Build) -> Vec<Lane> {
    (0..n).map(|_| Lane { start: 0.0, builds: vec![(0.0, b.clone())] }).collect()
}

fn all_s(o: &Outcome) -> f64 {
    summary(o).all_s
}

fn close(a: f64, b: f64) -> bool {
    (a - b).abs() < 0.15
}

#[test]
fn the_recording_parses_and_its_shapes_keep_each_runs_wall_and_cpu_time() {
    let rows = rows(RECORDED).expect("every line parses");
    assert_eq!(rows.len(), 1624);
    for r in &rows {
        assert!(r.granted_s >= r.asked_s, "{r:?}");
        let b = shape(r, 1.0);
        let cpu: f64 = b.phases.iter().map(|p| p.work).sum();
        // The CSV keeps two decimals, and a run with no CPU seen is given 2% of a core.
        assert!((b.alone_s(64) - r.wall_s.max(0.05)).abs() < 0.02, "{r:?}: {b:?}");
        assert!((cpu - r.cpu_s.max(0.02 * r.wall_s.max(0.05))).abs() < 0.02, "{r:?}: {b:?}");
    }
}

#[test]
fn one_build_alone_takes_the_same_time_under_every_policy() {
    for p in EVERY {
        // 40 CPU seconds, 8 at a time: 5 s, within half of 16 cores.
        let o = run(&together(1, &one(40.0, 8.0)), BIG, *p);
        assert!(close(all_s(&o), 5.0), "{p:?}: {o:?}");
    }
}

#[test]
fn without_a_limit_two_wide_builds_share_the_cores_and_overload_costs_what_is_asked() {
    let lanes = together(2, &one(160.0, 16.0));
    let o = run(&lanes, BIG, Policy::NoLimit);
    assert!(close(all_s(&o), 20.0), "{:?}", o.done);
    assert!(close(summary(&o).load_max, 2.0));
    let costly = run(&lanes, Machine { penalty: 0.1, ..BIG }, Policy::NoLimit);
    assert!(close(all_s(&costly), 22.0), "{:?}", costly.done);
}

#[test]
fn the_core_budget_starts_the_second_build_twenty_seconds_after_the_first() {
    // One thread for 60 s each: both would fit at once.
    let o = run(&together(2, &one(60.0, 1.0)), BIG, Policy::CoreBudget);
    let mut starts: Vec<f64> = o.done.iter().map(|d| d.started).collect();
    starts.sort_by(f64::total_cmp);
    assert_eq!(starts, [0.0, 20.0]);
}

#[test]
fn fixed_slots_run_three_builds_of_half_the_cores() {
    let o = run(&together(4, &one(80.0, 16.0)), BIG, Policy::FixedSlots);
    // Three of 8 threads on 16 cores: 15 s; the fourth looks every 2 s, then runs 10 s alone.
    assert!(close(summary(&o).load_max, 1.5));
    assert!(close(all_s(&o), 26.0), "{:?}", o.done);
}

#[test]
fn every_policy_does_all_the_work_and_the_daemon_stays_within_the_cores() {
    let rows = rows(RECORDED).expect("parses");
    for lanes in [heavy(4, 1), crowd(&rows, 8, 4, 10.0, 1, 1.0), recorded(rows.get(..200).expect("200 rows"), 8, 1, 1.0)] {
        let work: f64 = lanes.iter().flat_map(|l| &l.builds).flat_map(|(_, b)| &b.phases).map(|p| p.work).sum();
        let builds: usize = lanes.iter().map(|l| l.builds.len()).sum();
        for p in EVERY {
            let o = run(&lanes, BIG, *p);
            assert_eq!((o.done.len(), o.stuck), (builds, 0), "{p:?}");
            assert!((o.cpu_s - work).abs() < 0.01 * work, "{p:?} did {} of {work} CPU seconds", o.cpu_s);
            if matches!(p, Policy::Daemon(_)) {
                assert!(summary(&o).load_max <= 1.0 + 1e-9, "{:?}", summary(&o));
            }
        }
    }
}

#[test]
fn the_same_seed_gives_the_same_lanes_and_another_seed_others() {
    let total = |seed| -> f64 { heavy(3, seed).iter().flat_map(|l| &l.builds).map(|(_, b)| b.alone_s(16)).sum() };
    assert!((total(1) - total(1)).abs() < 1e-12);
    assert!((total(1) - total(2)).abs() > 1.0);
}

/// What the owner chose on 2026-12-22 is what [`Tuning::ships`] reads from the daemon's defaults.
#[test]
fn the_daemon_ships_with_the_settings_the_owner_chose() {
    for (cpus, tokens, least, most) in [(16, 19, 2, 4), (4, 5, 1, 2)] {
        let t = Tuning::ships(cpus);
        assert!((t.budget * f64::from(cpus) - f64::from(tokens)).abs() < 1e-9 && t.idle_after_s == Some(30.0), "{t:?}");
        assert_eq!((t.cores_min, t.cores_max), (least, Some(most)));
        assert!((t.start_gap_s - 0.5).abs() < 1e-9 && (t.young_s - 3.0).abs() < 1e-9, "{t:?}");
        assert!(t.halt_load.is_none());
    }
    let lanes = heavy(10, 1);
    let o = summary(&run(&lanes, BIG, Policy::Daemon(Tuning::ships(16))));
    assert!(o.load_max > 1.0 && o.load_max <= 1.2, "over the cores, within the promise: {o:?}");
}

#[test]
fn a_daemons_events_read_in_the_simulations_numbers() {
    let events = r#"{"at":100.0,"event":"ended","waited_s":100.0,"wall_s":1.0}
not json
{"at":200.0,"event":"ended","waited_s":2.0,"wall_s":10.0,"cpu_s":5.0,"held_core_s":20.0}
{"at":201.5,"event":"ended","waited_s":4.0,"wall_s":20.0,"cpu_s":10.0,"held_core_s":40.0}
{"at":202.0,"event":"ended","wall_s":9.0}
{"at":203.0,"event":"load","promised":19,"granted":8,"used":3.5}
"#;
    let said = live(events, Some(150.0), None);
    let first = "2 builds; ask to done, mean / median / p95, s: 18 / 24 / 24; wait, median / p95 / longest, s: 4 / 4 / 4\nof each core held, 0.25 was";
    assert!(said.starts_with(first), "{said}");
    assert!(said.contains("granted: mean 8.0") && said.contains("used: mean 3.5"), "{said}");
}

/// A script that holds cores and uses none keeps a build waiting until it ends, or for the 30 s and
/// the 3 s of a start when it gives them back.
#[test]
fn a_script_that_gives_idle_cores_back_lets_a_build_start() {
    let script = Build { jobserver: false, ..one(6.0, 0.01) };
    let lanes = vec![
        Lane { start: 0.0, builds: vec![(0.0, script)] },
        Lane { start: 1.0, builds: vec![(0.0, Build { jobserver: false, ..one(8.0, 4.0) })] },
    ];
    let small = Machine { cpus: 4, ..BIG };
    let wait = |idle_after_s| {
        let t = Tuning { idle_after_s, cores_max: Some(4), budget: 1.0, ..Tuning::ships(4) };
        let o = run(&lanes, small, Policy::Daemon(t));
        o.done.iter().map(|d| d.started - d.asked).fold(0.0, f64::max)
    };
    assert!(wait(None) > 500.0);
    assert!((30.0..40.0).contains(&wait(Some(30.0))), "{}", wait(Some(30.0)));
}

/// `replay memory`: the runs before the window teach, those in it are asked for when they were, and
/// the run with the largest peak is only ever a record.
#[test]
fn a_window_of_a_history_is_asked_for_as_recorded() {
    let run = |ended: u64, argv: &str, mb: u64| {
        format!(
            r#"{{"key":{{"repo":"o/r","tool":"generic","kind":"other","argv":["{argv}"],"cold":false}},"wall_s":10.0,"cpu_s":10.0,"peak_rss_mb":{mb},"peak_parallelism":1.0,"cores":2,"exit_code":0,"ended_unix":{ended},"waited_s":5.0}}"#
        )
    };
    let text =
        [run(90, "bash", 500), run(120, "bash", 700), run(130, "make", 800), run(140, "bash", 60_000), run(200, "make", 1)].join("\n");
    let w = Window { from: 100.0, to: 200.0, new_scripts: false, wrong_record: false };
    let (lanes, history) = memory::lanes(&text, w, 1.0);
    assert_eq!(lanes.iter().map(|l| l.start).collect::<Vec<_>>(), [5.0, 15.0], "ended, less 10 s running and 5 waiting");
    let bash = lanes[0].builds[0].1.key.clone();
    assert_eq!(history.peak(&bash, 1).mb, 600, "500 with the margin");
    let (_, history) = memory::lanes(&text, Window { wrong_record: true, ..w }, 1.0);
    assert_eq!(history.peak(&bash, 1).mb, 72_000);
    // One from before the window is learned once: three runs later it is an outlier.
    let earlier = format!("{}\n{text}", run(80, "bash", 70_000));
    let (_, mut history) = memory::lanes(&earlier, Window { wrong_record: true, ..w }, 1.0);
    assert_eq!(history.peak(&bash, 1).mb, 84_000);
    for _ in 0..3 {
        history.record(serde_json::from_str(&run(90, "bash", 500)).expect("a run"));
    }
    assert_eq!(history.peak(&bash, 1).mb, 2_458, "twice 1,024 MB");
    let (lanes, _) = memory::lanes(&text, Window { new_scripts: true, ..w }, 1.0);
    assert_ne!(lanes[0].builds[0].1.key, bash);
    assert_eq!(lanes[1].builds[0].1.key.argv, ["make"]);
    let said = memory::line(&text, w, Machine { cpus: 4, mem_mb: 20_000, external: 0.0, penalty: 0.0 }, 1.0);
    assert!(said.starts_with("2 builds, 0 never ran"), "{said}");
}
