# A local build scheduler

Status: proposed, 2026-12-20, for [#815](https://github.com/tinkworks/waaagh/issues/815). Nothing here
is built yet. It replaces the scheduling part of [#813](https://github.com/tinkworks/waaagh/issues/813)
and carries [#812](https://github.com/tinkworks/waaagh/issues/812)'s pruning.

The owner's words: a daemon, a CLI and an MCP tool "that local worklanes can request scheduled builds
on with details", for "cargo, gradle, bazel, xcodebuild, whatever", with heuristics for "whether a
build can start overlapping an already running build", and state "centralized in memory and kept up
to date with real time extremely low resource cost tooling". Builds should use every core, stay
incremental, and not grow the disk without pruning.

## Why

What the file-lock slots of `skills/orchestrate/scripts/` can't do, measured on 2026-12-20 on the
owner's 16-core Mac (#813, #812):

- Six lanes drove the 1-minute load from about 4 to 32 within minutes and a mek test timed out.
  Cargo was limited to 3 builds of 8 jobs, but test threads had no bound and timing runs didn't wait.
- Build folders held 404 GB across about 70 worktrees, 246 GB of it in 61 worktrees whose pull
  request had closed and that no build had touched for 6 hours, with the volume 94% full.

The local copy of `heavy-build-slot.sh` now has a cargo core budget (one token per CPU, at least 4
per build, test threads set to the tokens, starts 20 s apart under a load of 1.25 × CPUs, `nice 5`,
`trial-slot.sh --alone` takes every token; `cargo-cores.bats`). It is not upstream. What tokens
can't do: a build keeps its tokens through its serial phases (the last crates, the link), so cores
sit idle while others wait; the load is read as a 1-minute average that lags; there is no queue,
no priority, no memory or disk admission, and no record of how long anything took.

## 1. Where it lives

**Decision: its own code in this workspace, in the `waaagh` program; spectra is an optional source
for slow signals, not the process source.**

- A new crate `crates/waaagh-builds`: the admission rule, the adapters, history, the operations
  table. No I/O: the clock (`waaagh_core::clock::Clock`), the process table, the jobserver and the
  socket are traits, so the rules run as model tests on a fake clock and a fake process table.
- A boundary crate `crates/waaagh-proc` (docs/unsafe-boundaries.md): the process table through
  `libc`'s `proc_listallpids`/`proc_pidinfo` on macOS (already in `Cargo.lock`; no bindgen), `/proc`
  on Linux (no `unsafe`), `mkfifo`, and `statvfs`. About the size of spectra's `crates/sys/src/darwin.rs`.
- `apps/waaagh/src/cmd/build.rs`: `waaagh build serve` (the daemon) and the client commands.

Why not inside spectra:

- spectra diagnoses and never acts; the scripts already draw the line (`host-load.sh`: "The
  admission rules are waaagh's and stay here"). A scheduler grants, queues and prunes.
- Cadence. spectra's daemon samples every 15 s and, per its research note
  (spectra `docs/research/process-data-push.md`, measured 2026-11-25), spends about 5.5 ms of CPU a
  second while idle, half of it in `ps`. The scheduler needs 1 Hz while busy and nothing while idle;
  adding that mode to spectra changes its cost for every user of spectra.
- Availability. spectra's daemon is optional and `host-load.sh` exits 5 without spectra. The
  scheduler must not depend on another program for correctness.
- It is cheap to read the processes directly: one full sample costs under 1 ms of CPU (below).

What it takes from spectra, when spectra's daemon answers, at most once every 30 s while busy:
thermal state, power source, booted devices, and Gradle/Kotlin daemons on a missing JDK. Without
spectra those factors are 1 and the build runs.

Later, the host agent of docs/hosted-service.md reports the scheduler's `queue` to the service.

### How lanes reach it

- A Unix socket, `${ORCHESTRATE_STATE_DIR:-~/.claude/orchestrate}/build/sock`, in a 0700 directory;
  the daemon also checks the peer's uid. No network port.
- **Started on demand.** A client that can't connect starts `waaagh build serve --detach` (its own
  session, stdio closed) and retries for up to 2 s. Binding the socket is the lock: a second daemon
  that finds a live one exits 0; a socket file nobody answers on is removed and bound again.
- It stays up while idle (blocked in `accept`, no timer; see 5). A client whose version is newer
  than the daemon's sends `shutdown {when_idle: true}` and the next request starts the new one.
- launchd or systemd are not needed; whether to add them is question Q1.

### When it is down

`waaagh build run` exits **69** (unavailable) without running the command when it can neither reach
nor start the daemon, and the scripts then take their own file-lock slots, as today: the cargo
budget, `--slots`, `--alone`. Never no limit. A build granted before the daemon died keeps running
with the flags it was given; its lane's client reconnects and adopts it (see 5), and until then its
CPU counts as external load, so a restarted daemon doesn't overcommit. Builds that a fallback script
or an older copy of the scripts runs are seen the same way, as external load.

## 2. Protocol

Newline-delimited JSON over the socket, one request per line, at most 64 KiB a line (checked; the
parser module denies `arithmetic_side_effects`). Every message carries `"v": 1`. A grant is held by
**the open connection** that asked for it, or by **a PID** given in `start`; a dead lane's socket
closes and its PID leaves the process table, and either frees the grant at once. There is no
heartbeat: a grant with neither connection nor live PID is gone within one tick. A grant that is
not started within 30 s of being given is withdrawn.

### The operations table

One table in `waaagh-builds`, served to the CLI and, from milestone 3, to MCP (stdio, the
template's method table), as mek's CLI and MCP do:

| Op | CLI | MCP tool | In | Out |
|---|---|---|---|---|
| `request` | `waaagh build run -- CMD` (does request, start, end) | `build_request` | the request below | `granted` or `queued` |
| `start` | (by `run`) | `build_start` | `id`, `pid` | `ok` |
| `end` | (by `run`) | `build_end` | `id`, `exit_code` | `ok`, the run's record |
| `cancel` | `waaagh build cancel ID\|--lane L` | `build_cancel` | `id` or `lane` | `ok`; a running grant answers `running` (the daemon never kills) |
| `status` | `waaagh build status ID\|--lane L` | `build_status` | `id` or `lane` | one grant or waiter |
| `queue` | `waaagh build queue [--json]` | `build_queue` | | every grant and waiter, the budget, the daemon's own cost |
| `history` | `waaagh build history [--repo R]` | `build_history` | `repo`, `key` | learned time and peak per key |
| `prune` | `waaagh build prune [--apply]` | `build_prune` | `dry_run`, `closed_branches` | folders and bytes, freed or to free |
| `shutdown` | `waaagh build shutdown [--when-idle]` | (none) | `when_idle` | `ok` |

`request` fields (only `argv`, `cwd` and `lane` are required; the adapter fills the rest):

| Field | Type | Meaning |
|---|---|---|
| `argv` | string list | the command as the lane will run it |
| `cwd`, `worktree`, `repo`, `lane` | string | where, which checkout, `owner/name`, the lane's id |
| `tool` | `cargo\|nextest\|gradle\|bazel\|xcodebuild\|npm\|pnpm\|make\|generic` | else from `argv` |
| `kind` | `check\|build\|test\|lint\|doc\|bench\|device\|other` | else from `argv` |
| `priority` | `red-main\|review\|normal\|speculative` | default `normal` |
| `cores_max`, `cores_min` | int | default: the CPU count, and the adapter's minimum |
| `mem_peak_mb` | int | default: history, else the adapter's setting |
| `alone` | bool | a timing run: the host alone |
| `resources` | string list | exclusive names (`device:<id>`, `port:5432`, `class:<name>`); `gate-slot.sh --class` maps here |
| `serial_key` | string | default: the adapter's (the target dir, the Gradle project, the Bazel output base) |
| `wait_s` | int | give up after this; the CLI exits 75, as the scripts do |
| `holder_pid` | int | the client's PID |
| `adopt_pid` | int | a build already running under an earlier daemon's grant (5) |

`granted`: `id`, `cores`, `env` (map), `args_added` (list, appended by the adapter's rule), `nice`,
`jobserver` (a FIFO path or null). `queued`: `id`, `position`, `reason` (one line: "14 of 16 cores
busy, needs 4", "serial behind grant 7 on the same target dir", "alone run draining"),
`est_wait_s` (null without history). The CLI prints one line when it starts waiting and one when
granted, both to stderr.

`waaagh build run` exits with the command's code, 75 when not granted within `--wait`, 69 when the
daemon is unavailable, 2 on usage.

## 3. Adapters

Each adapter is a table row: how it reads the shape from `argv` and `cwd`, how it sets cores, its
serial key, and whether it joins a jobserver. Cores freed mid-build reach others only through a
jobserver; for the rest, the grant's cores are fixed at start.

| Tool | Kind from | Cores set by | Serial key | Jobserver |
|---|---|---|---|---|
| cargo build/check/clippy/doc | subcommand after `+toolchain`/flags | `CARGO_BUILD_JOBS`, `CARGO_MAKEFLAGS` | target dir: `--target-dir`, `CARGO_TARGET_DIR`, `.cargo/config.toml`, else `<workspace>/target` | yes (cargo and rustc) |
| cargo test | `test` | build: as above; run: `RUST_TEST_THREADS` | target dir | build phase only |
| cargo nextest | `nextest run` | build: as above; run: `NEXTEST_TEST_THREADS` | target dir | build phase only |
| make | any | `MAKEFLAGS=-jN --jobserver-auth=fifo:PATH` | `cwd` | yes |
| ninja ≥ 1.13 | any | `MAKEFLAGS` as make, else `-jN` | build dir | client, to verify (M5) |
| Gradle | tasks: `assemble`, `test`, `check`, `lint`, … | `--max-workers=N`, `-Dorg.gradle.workers.max=N`; `-Dorg.gradle.daemon=false` as today | root project dir (`settings.gradle*`) | no |
| Bazel | `build\|test\|run` | `--jobs=N --local_resources=cpu=N --local_resources=memory=M` | output base (one server per workspace) | no |
| xcodebuild | `build`, `test`, `build-for-testing`, `test-without-building` | `-jobs N`; tests: `-parallel-testing-worker-count N` | `-derivedDataPath` | no |
| npm/pnpm test | `test`, `run test` | jest/vitest `--maxWorkers=N` after `--`; pnpm `--workspace-concurrency=N` | package dir | no |
| generic | `--kind`, else `other` | `--cores-env NAME` (the CLI sets it to N), else none: the grant is a reservation | `--serial-key`, else none | no |

Defaults per adapter (`cores_min`; `mem_peak_mb` before there is history): cargo 4 cores (today's
`ORCHESTRATE_CARGO_MIN_JOBS`); Gradle, Bazel, xcodebuild 4; npm and generic 1. The memory defaults
are settings, not measurements: 4,096 MB for cargo and Bazel, 6,144 for Gradle and xcodebuild, 2,048
for the rest, replaced by each key's measured peak after its first run. Lane-private output
(`_build_dirs.sh`, #213) stays the scripts' job until milestone 4 moves it into the adapters.

### The jobserver

Each jobserver grant gets its own FIFO, `build/js/<id>`, in GNU make's `fifo:` form. A client
holds one implicit token, so a grant of N cores puts N − 1 bytes in its FIFO. Once a second, the
daemon reads back (non-blocking) the tokens a grant left unused, which is exactly the slack of its
serial phase, and writes free tokens into the FIFOs of the hungriest grants first (those with an
empty FIFO, by priority). So a build at its link step frees its cores within a second, and gets
them back within a second when it fans out again. Tests' threads are fixed for the run phase: test
harnesses don't join a jobserver.

To verify in milestone 2, with a test each: that cargo with `CARGO_MAKEFLAGS=--jobserver-auth=fifo:…`
uses the inherited server rather than its own, which bound wins when `-j` is also given, and that
rustc's codegen units take tokens from it.

## 4. Overlap heuristics

### Sampling

Once a second, only while a grant or a waiter exists: one pass over the process table (pid, ppid,
CPU time, resident size), each grant's tree from its PID down, its CPU use as Δ CPU time / Δ wall
time (an average over 3 s), and the tree's resident size. Host-wide: busy cores from
`host_statistics(HOST_CPU_LOAD_INFO)` (macOS) or `/proc/stat` (Linux), available memory, free disk
on each build volume. Not the 1-minute load: it lags (#445).

**Measured** on 2026-12-21 at 01:50 UTC, on the owner's Mac (Apple M3 Max, 16 cores, macOS 26.6.2,
1-minute load about 4), with the probe in the appendix (`cc -O2 -o sample sample.c && ./sample 200`,
three runs of 200 samples): one sample of every process, 739 pids, costs **0.58 ms of CPU**. 444 of
them were read in full; the other 295 are root's and other users', which `proc_pidinfo` refuses in
both flavors, so they never belong to a lane's tree and count only in the host-wide busy cores. A
variant five minutes earlier, at 775 to 788 pids, took 0.81 to 0.87 ms. The same reading through
`ps -A -o pid=,ppid=,%cpu=,rss=` cost **14 ms** a call (10 calls, 0.14 s user + system,
`/usr/bin/time -p`). At 1 Hz the sample is under 0.1% of one core. Linux `/proc` is not measured
yet: milestone 1 measures it on a CI runner.

### Admission

The budget is cores, not tokens: `B = floor(C × thermal × power)` with `C` the logical CPU count,
`thermal` 1, 0.75 (serious) or 0.5 (critical) and `power` 1, or 0.5 on battery (Q4). External load
`E` is what runs beside the grants: the owner's apps, simulators, databases tests start, a
fallback lane.

```
claim(g) = g.cores                       if g.age < 10 s (warming up) or g.live ≥ 0.5 × g.cores
         = ceil(g.live) + 1              otherwise (a serial phase: its slack may be lent)
         = g.cores − g.unused_tokens     for a jobserver grant (exact: the tokens it left)
E        = max(0, host_busy − Σ g.live)  averaged over 10 s
free     = B − E − Σ claim(g)
mem_free = available − Σ max(0, g.peak − g.rss) − floor_mem       (floor_mem: 8 GB, host-load's)
disk_ok(w) = free_disk(volume of w.serial_key) ≥ disk_floor        (section 6)

order waiters by (priority + aging, est_time(w) ascending, arrival)
  aging: one priority step per 10 minutes waited, so no one starves
for w in order:
  if a grant is alone: stop                                  # nothing beside a timing run
  if w.alone: if no grants: grant(w, B) else draining = true; stop
  if draining: stop                                          # an alone run waits: start nothing
  if w.serial_key held, or any of w.resources held: skip
  if not disk_ok(w): skip, reason "disk"
  if mem_free < w.peak: skip, reason "memory"
  if grants and now − last_start < 2 s: stop                 # one start per 2 s: see the effect
  n = min(w.cores_max, free)
  if n < w.cores_min:
    if w is the head and has waited ≥ 60 s: stop             # reserve: freed cores go to the head
    skip
  grant(w, n); free −= n; mem_free −= w.peak; last_start = now
```

A grant made on lent slack is a bet that the lender stays in its serial phase. The bound: when the
sum of live CPU exceeds `1.25 × C` for 5 s (today's `ORCHESTRATE_CARGO_MAX_LOAD`), no new grant
starts until it falls under `C`, and jobserver grants get no new tokens. Nothing is killed or
reniced after the start; grants start at `nice 5`, as today.

### History and phases

Per key `(repo, tool, kind, argv with paths and test filters removed, warm|cold)`: wall time, CPU
seconds, peak tree RSS, peak parallelism, the cores granted, the exit code, the last 20 runs. A run
is cold when its target dir is missing or its lock file changed since the key's last run.
`est_time(n) = max(p50_wall_at_C, p50_cpu_s / n)` with no history uses the adapter's kind default
(check 60 s, build 300 s, test 600 s: settings, replaced by the first run). `w.peak` is the max of
the last 20 peaks × 1.2. Phases are not modeled as names: the live CPU of the tree is the phase,
and `claim` reads it each second.

### Sharing

Two grants with the same serial key don't overlap: cargo blocks on the target dir's lock anyway,
Gradle on its project lock, Bazel on its server, and the blocked one would hold cores doing
nothing. The second waits with reason "serial behind grant N". Builds sharing only a cache (sccache,
Bazel's disk cache, Gradle's build cache) may overlap; whether to prefer them in sequence is
measured before it is a rule (Q5).

### The model

`waaagh-builds` keeps the rule pure: `admit(state, now) -> Vec<Grant>` and
`rebalance(state) -> Vec<TokenMove>`. Its `model` module drives it with a fake clock and a fake
process table, where each build is a list of phases `(seconds, parallelism, rss)` (for a cargo
build: fan-out at C, a serial tail at 1, a link at 1, tests at C), and checks after every step:

1. At every grant, `E + Σ claim ≤ B`.
2. Live CPU stays under `1.25 × C` except while `E` alone exceeds it.
3. No two grants share a serial key or a resource; nothing runs beside an alone grant.
4. Every waiter is granted within a bound given by the work ahead of it (aging).
5. A grant whose holder dies is free after one tick.
6. With nothing granted or waiting, no timer is armed.
7. On generated workloads, the makespan is no worse than today's token rule run on the same model.

A bug the model finds gets a named regression test (docs/development.md).

## 5. State

**In memory only:** the waiters, the grants with their trees and their live CPU and RSS, the token
counts, the last start. A daemon that restarts has none of it, and loses nothing a lane can't
restore: each `waaagh build run` reconnects (it retries for its `--wait`), a waiter asks again and
keeps its place by its original `requested_at`, and a running build is re-registered with
`adopt_pid` and the cores it was given, its FIFO kept by path.

**Persisted: history only**, `${ORCHESTRATE_STATE_DIR:-~/.claude/orchestrate}/build/history.jsonl`,
one JSON line per ended run, appended. It is capped at 10,000 lines: past that, the newest 5,000 are
rewritten to a temporary file and renamed into place. With the fields above a line is a few hundred
bytes, so the file stays a few MB. The daemon reads it once at start into per-key summaries. Folders
it has seen are also kept, `build/folders.jsonl` (folder, lane, repo, branch, last end), for pruning.

**PID watching:** the 1-second sample already lists every PID, so a grant's holder or root is gone
when it is missing from the sample, or when its start time differs (a reused PID, as `_slots.sh`
checks). A connection that closes frees its grant at once, between ticks.

**Idle costs nothing:** the sampler's timer is armed when the first grant or waiter arrives and
dropped when the last ends. An idle daemon waits in `accept` with no timer: no wakeups, no CPU.

**The daemon's own budget:** under 1% of one core while busy (the sample is under 0.1%), zero while
idle, under 30 MB resident. It reads its own `getrusage` each tick and `queue` reports it.
Verified three ways: the model's property 6; an e2e test that runs the daemon on a fake process
table for ten fake idle minutes and counts zero samples; and in the throughput run (7), its CPU time
and RSS from `ps -o time=,rss= -p <pid>` before and after, and again after an idle hour.

## 6. Disk (#812)

The daemon knows each grant's build folder, its lane and its last end, so it prunes. It never calls
GitHub: the orchestrator's tick passes the branches whose pull request merged or closed
(`closed_branches`), as `worktree-gc.sh` reads them today.

- **Admission floor:** no grant below `disk_floor` free on the folder's volume, 100 GB or 5% of it,
  whichever is larger (#812's proposal; Q6), with the reason named. `host-load.sh` gets the same row.
- **Prunable folder:** not an active lane's (`lanes.tsv`), not the orchestrator's checkout, no grant
  on it, no live process with its working directory inside it (read only when pruning), nothing in
  it changed for 6 hours, and its branch's pull request merged or closed, or none.
- **What is deleted:** only the build folder (`target/`, Gradle's `build/` and `.gradle/`, derived
  data), never the worktree or its uncommitted changes, and nothing in a repository another
  orchestrator owns (a configured list).
- **Order:** below the floor plus 50 GB, the oldest idle folders first until back above it; at any
  time, folders whose pull request closed more than 24 hours ago. `prune` is a dry run unless
  `--apply`, and the tick's report names what it freed.
- Inside an active lane's target, removing old artifacts (`cargo sweep`-style) is measured before it
  is a rule (Q7).

## 7. Rollout

Each its own pull request, each with its tests (fake clock, fake process table; the rules as model
tests):

1. `waaagh-builds` (operations table, admission without lending, history), `waaagh-proc`, the
   daemon and the CLI with the generic adapter: fixed cores, connection and PID grants, on-demand
   start, `queue`. Linux's sample cost is measured here.
2. The cargo, nextest and make adapters and the jobserver broker, with lending; the cargo jobserver
   checks of section 3.
3. MCP: the same table over stdio.
4. The scripts call it: `gate-slot.sh`, `heavy-build-slot.sh`, `trial-slot.sh --alone` and
   `boot-slot.sh` use `waaagh build run` when it is on the PATH and fall back to their slots on 69;
   `host-load.sh` and the tick show the queue. The cargo budget moves upstream first, so the
   fallback is the tested one.
5. Gradle, Bazel, xcodebuild and npm/pnpm adapters; spectra's thermal, power and device signals.
6. Pruning and the disk floor.

### Measuring throughput

Before milestone 1 (the scripts with today's limits) and after milestones 4 and 5, on the owner's
16-core Mac, with the host otherwise idle and spectra's daemon running:

- **Workload:** ten lanes, each a worktree of a public repository at a fixed commit (five of this
  workspace, five of mek), each running the same script: a cold `cargo build`, `cargo nextest run`,
  then three times: touch one source file, `cargo build`, `cargo nextest run`. Lanes start 30 s apart.
- **Recorded:** the 1-minute load and busy cores every 5 s; every test that timed out; each lane's
  total time and the makespan of all ten; each build's wait and run time (the scripts' log lines
  before, `history.jsonl` after); peak memory used; the daemon's CPU time and RSS.
- **Runs:** three per arm, alternating arms, each after a `cargo clean` of every lane.
- **Pass:** median 1-minute load ≤ 17.6 (1.1 × 16) and 95th percentile ≤ 20 (1.25 × 16); no test
  timed out from load; median makespan no later than the scripts' arm; the daemon within its budget.
  The results go in this doc, with the date and the commands.

## 8. Questions for the owner

**Q1. How the daemon runs.** (a) Started on demand by the first client, up while idle. (b) A launchd
agent and a systemd user unit, installed by the plugin. (c) On demand, exiting after an idle hour.
*Recommended: (a).* It costs nothing idle, changes no system configuration, and the fallback covers
the gap; (b) can follow if starts ever fail.

**Q2. The `unsafe` boundary.** The process table needs FFI on macOS, and this workspace has no
boundary crate yet. (a) A small `waaagh-proc` boundary crate on `libc`. (b) The `libproc` crate
(bindgen and libclang at build time). (c) The `sysinfo` crate (reads more than needed per refresh).
(d) Ask spectra's daemon for trees. *Recommended: (a)*: no new dependency, the fastest sample, and
the glue gated per platform with the logic shared.

**Q3. Lending cores to a build in a serial phase.** (a) Lend, bounded by `1.25 × C` (section 4).
(b) Never: a grant's cores are its own until it ends, and only the jobserver moves cores. *Recommended:
(a) for jobserver tools from milestone 2, (b) for the others until the throughput run shows
lending helps them.*

**Q4. Battery and heat.** (a) Half the cores on battery, less under thermal pressure (section 4).
(b) Only thermal pressure counts. (c) Neither. *Recommended: (a)*; lanes on a laptop on battery are
rarely urgent, and a red-main fix can pass `--priority red-main`, which ignores the battery factor.

**Q5. Builds that share a cache.** (a) Overlap them like any others. (b) Prefer them in sequence.
(c) Turn on sccache for dependencies across worktrees. *Recommended: (a) now, and measure (c) in the
throughput run* (sccache doesn't cache incremental crates, so it complements per-lane targets).

**Q6. The disk floor.** (a) 100 GB or 5%, whichever is larger. (b) 5% only. (c) A fixed number of
your choice. *Recommended: (a)*, #812's figures from the day the disk was 94% full.

**Q7. Pruning inside an active lane's target.** (a) Never: only whole idle folders. (b) Remove
artifacts untouched for 7 days, `cargo sweep`-style. *Recommended: (a)* until (b) is measured: how
much it frees, and how much it slows the next build.

**Q8. Priorities.** Who may ask for `red-main` and `review`? (a) Anyone; the tick's report shows
who did. (b) Only the orchestrator, by the lane's record. *Recommended: (a)*; lanes are the owner's
own agents, and the report makes misuse visible.

## Appendix: the sample probe

The program behind the measurement in section 4 (macOS; `cc -O2 -o sample sample.c && ./sample 200`):

```c
#include <libproc.h>
#include <sys/resource.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static double cpu(void) { struct rusage r; getrusage(RUSAGE_SELF, &r);
  return r.ru_utime.tv_sec + r.ru_utime.tv_usec / 1e6 + r.ru_stime.tv_sec + r.ru_stime.tv_usec / 1e6; }
int main(int argc, char **argv) {
  int rounds = argc > 1 ? atoi(argv[1]) : 200, n = 0, ok = 0, denied = 0;
  static pid_t pids[8192]; unsigned long long sink = 0;
  double w0 = now(), c0 = cpu();
  for (int r = 0; r < rounds; r++) {
    n = proc_listallpids(pids, sizeof pids); ok = denied = 0;
    for (int i = 0; i < n; i++) {
      if (pids[i] <= 0) continue;
      struct proc_taskallinfo ti; struct proc_bsdinfo bi;
      if (proc_pidinfo(pids[i], PROC_PIDTASKALLINFO, 0, &ti, sizeof ti) == sizeof ti) {
        ok++; sink += ti.ptinfo.pti_total_user + ti.ptinfo.pti_total_system + ti.ptinfo.pti_resident_size + ti.pbsd.pbi_ppid;
      } else if (proc_pidinfo(pids[i], PROC_PIDTBSDINFO, 0, &bi, sizeof bi) == sizeof bi) {
        denied++; sink += bi.pbi_ppid;
      }
    }
  }
  printf("pids=%d full=%d bsd-only=%d cpu_ms_per_sample=%.3f wall_ms_per_sample=%.3f (%llu)\n",
         n, ok, denied, (cpu() - c0) * 1000 / rounds, (now() - w0) * 1000 / rounds, sink % 7);
}
```
