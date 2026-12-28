# A local build scheduler

Status: agreed, 2026-12-20 (the owner's decisions are in section 8), for [#815](https://github.com/tinkworks/waaagh/issues/815), revised after
its concept review. Built so far, of milestone 1: `crates/waaagh-builds`, the rules, the protocol and
their model tests; the process table comes from `kae-spectra-proc` (section 1, as the owner decided
on 2026-12-21); the daemon, the CLI and the wrapper (`waaagh build`, `apps/waaagh/src/cmd/build/`),
the scripts' flag (`_build_daemon.sh`, `_build_grant.sh`), and the per-user launchd agent the wrapper
installs on first use (`apps/waaagh/src/cmd/build/agent.rs`). Where they differ from this document,
and what is left: "Milestone 1 as built" in section 7. It replaces the scheduling part of
[#813](https://github.com/tinkworks/waaagh/issues/813); [#812](https://github.com/tinkworks/waaagh/issues/812)'s
pruning ships first as scripts (section 6).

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
`trial-slot.sh --alone` takes every token; `cargo-cores.bats`). It is not upstream, and it already
removes the incident's two causes: unbounded test threads and timing runs that didn't wait. What the
daemon adds is a queue, priority, memory admission, tools other than cargo and a record of how long
each build took. In simulation it was slower as shipped than the scripts' old fixed slots. With 1.2 promised
cores a core, as built, it is about even with them on 16 cores, slower on a busy host and on 4 cores, and
doesn't squeeze test runs as they do (section 7, "Milestone 0 as measured").

## 1. Where it lives

**Decision: its own code in this workspace, in the `waaagh` program; spectra is an optional source
for slow signals, not the process source.**

- A new crate `crates/waaagh-builds`: the admission rule, the adapters, history, the operations
  table. No I/O: the clock (`waaagh_core::clock::Clock`), the process table, the FIFOs and the
  socket are traits, so the rules run as model tests on a fake clock and a fake process table.
- No `unsafe` of ours (section 8, 2026-12-21): the process table from `kae-spectra-proc`
  (`sysctl kern.proc`, `proc_pidinfo` and `mach_timebase_info` on macOS), host CPU load from
  `kae-spectra-host`, a new repository, tinkworks/kae-spectra-host, for macOS and Linux, with available
  memory, the jobserver FIFOs and launchd socket activation from `kae-spectra-sys`
  (tinkworks/kae-spectra-sys, its one module of FFI), and `killpg`, `statvfs` and `flock` through `rustix`.
  `waaagh-builds` takes all of them as plain values (a process table, busy cores, free disk), so it
  depends on none but `kae-spectra-proc`'s types.
- `apps/waaagh/src/cmd/build.rs`: `waaagh build serve` (the daemon) and the client commands.

Why not inside spectra: spectra diagnoses and never acts (`host-load.sh`: "The admission rules are
waaagh's and stay here"); its daemon samples every 15 s and spends about 5.5 ms of CPU a second while
idle (spectra `docs/research/process-data-push.md`, measured 2026-11-25), where the scheduler needs
1 Hz for as long as it is up; and spectra is optional (`host-load.sh` exits 5 without it).
From milestone 3 the scheduler asks spectra's daemon, at most once every 30 s while busy, for thermal
state and booted devices; without spectra those factors are 1.

### How the daemon runs

- **Started outside the lanes** (Q1): by a launchd agent or by the orchestrator, never by the first
  client. A daemon a lane starts inherits that lane's sandbox, environment and kill scope, the
  scripts' Gradle-daemon lesson (#318), and a 2 s start misses at a load of 32.
- **One instance:** the daemon takes `flock(LOCK_EX|LOCK_NB)` on `build-daemon/lock` and holds it for its
  lifetime; only the holder unlinks a stale socket and binds. A second daemon that can't take the lock
  exits 0. Binding is never the lock: two clients removing each other's "stale" socket would leave two
  daemons.
- A Unix socket, `${ORCHESTRATE_STATE_DIR:-~/.claude/orchestrate}/build-daemon/sock`, in a 0700 directory;
  the daemon also checks the peer's uid. No network port.
- It stays up while idle, sampling once a second all the while (section 5).

### When it is down

`waaagh build run` exits **69** (unavailable) without running the command, and the scripts take
their own file-lock slots, as today: the cargo budget, `--slots`, `--alone`. Never no limit.

So that a lane on the fallback sees the daemon's builds, **a daemon grant also holds the scripts'
slots**: the wrapper claims as many of the cargo pool's token slots (`_slots.sh`) as the grant has
`cores` (its own, never borrowed ones: section 4, Lending), and a `--alone` grant all of them, with the build's process-group leader as holder. Without
this a fallback lane would find 16 free tokens beside 16 granted cores, behind only the lagging load
gate. Builds of a fallback lane or an older copy of the scripts count as external load.

Slot mirroring is try-only: a grant takes whichever of the scripts' cargo slot files are free and
never waits for one, since two granted wrappers each blocking on a partial set of tokens would
deadlock. `_slots.sh` reclaims a crashed holder's slots by PID and start time.

Under a launchd-owned socket (Q1) a connect succeeds even while the daemon is still starting, so the
client waits for the daemon's answer to its `hello` for 2 s and exits **69** if none comes. After
`hello`, `status`, `queue`, `cancel`, `history`, `forget` and `shutdown` wait 2 s more for their answer, which
the daemon gives from memory, and exit 69 without one (waaagh#830), so `host-load.sh` falls back on
a stuck daemon without a timer of its own.

## 2. Protocol

Newline-delimited JSON over the socket, one request per line, at most 64 KiB a line (checked; the
parser module denies `arithmetic_side_effects`). Every message carries `"v": 1`.

### The wrapper and the grant's lifetime

`waaagh build run -- CMD` asks, waits, and on a grant starts CMD in **its own process group**
(`setpgid`), with the grant's environment, and sends `start {id, pgid}`. It forwards SIGINT, SIGTERM
and SIGHUP to the group and exits with CMD's code.

A grant is freed by `end`, or when **its connection is closed and its process group is empty**. `end` frees the grant even if processes remain in the group: the daemon never kills, it logs
them (`left_running` in `events.jsonl`), and from then on their memory and CPU count as other programs'. Only a lost connection without `end` waits for the group to be empty. A killed
wrapper leaves cargo running, and its children reparent to PID 1, out of any tree walked from the
wrapper; the group keeps them. A process that leaves the group (`setsid`) no longer keeps the grant
held; while it descends from a process of the group its CPU still counts toward the grant (section
4), and once it is out of that tree, as external load. A grant not started within 30 s is withdrawn. There is no heartbeat.

**Nesting** (as #313): the wrapper exports `WAAAGH_BUILD_GRANT=<id>`; a `waaagh build run` started
inside a live grant runs its command in that grant without asking, as `slot_held` does for the
scripts. A nested run doesn't call `setpgid`: its command stays in the outer grant's group.

**Queue place across reconnects:** the Bash tool kills a call at 10 minutes, so an agent's wait is
cut and rerun. A waiter is keyed by `(lane, key)` (key as in History, section 4); when its connection
closes it keeps its place for 120 s, and a request with the same `(lane, key)` in that time takes it
back. The CLI's `--wait` defaults to 9 minutes so the wrapper, not the Bash tool, ends the wait and
exits 75.

A waiter disconnected within its 120 s grace keeps its place but is never granted, never reserved as
the queue's head, and never starts an `alone` drain: there is no one to start the command. Expiry of
`wait_s` (exit 75) also keeps the place for the grace.

### The operations table

One table in `waaagh-builds`, served to the CLI and, from milestone 5, to MCP (stdio, the
template's method table). **MCP is read-only plus `cancel` and `uninstall`**: an agent can't hold a
connection open or know a PID, so it asks through `waaagh build run` in its shell. `summary` and
`uninstall` are the rows the CLI does itself, without the daemon (`ops::LOCAL`).

| Op | CLI | MCP tool | In | Out |
|---|---|---|---|---|
| `request` | `waaagh build run -- CMD` (does request, start, end) | (none) | the request below | `granted` or `queued` |
| `start` | (by `run`) | (none) | `id`, `pgid` | `ok` |
| `end` | (by `run`) | (none) | `id`, `exit_code` | `ok`, the run's record |
| `cancel` | `waaagh build cancel ID\|--lane L` | `build_cancel` | `id` or `lane` | `ok`; a running grant answers `running` (the daemon never kills) |
| `status` | `waaagh build status ID\|--lane L` | `build_status` | `id` or `lane` | one grant or waiter |
| `queue` | `waaagh build queue [--json]` | `build_queue` | | every grant and waiter; the cores promised, granted and used; who crowds the host; the daemon's own cost |
| `history` | `waaagh build history [--repo R]` | `build_history` | `repo`, `key` | learned time and peak per key, in as many lines as it takes |
| `forget` | `waaagh build history forget KEY [--over-mb N]` | (none) | `key`, `over_mb` | how many runs went; what waits or runs under the key gets its peak anew |
| `summary` | `waaagh build summary [--since T]` | `build_summary` | `since` | grants, their waits and what they waited for, how busy the cores were, builds without a grant |
| `shutdown` | `waaagh build shutdown [--when-idle]` | (none) | `when_idle` | `ok` |
| `uninstall` | `waaagh build uninstall` | `build_uninstall` | | the launchd agent booted out and its plist deleted, or "nothing to remove"; exit 0 |

`request` fields (only `argv`, `cwd` and `lane` are required; the adapter fills the rest):

| Field | Type | Meaning |
|---|---|---|
| `argv` | string list | the command as the lane will run it |
| `cwd`, `worktree`, `repo`, `lane` | string | where, which checkout, `owner/name`, the lane's id |
| `tool` | `cargo\|nextest\|gradle\|xcodebuild\|make\|generic` | else from `argv` |
| `kind` | `check\|build\|test\|lint\|doc\|bench\|device\|other` | else from `argv` |
| `priority` | `red-main\|review\|normal\|speculative` | default `normal` |
| `cores_max`, `cores_min` | int | default: a quarter of the CPUs, at least 2 (all of them for `alone`), and the adapter's minimum, at most an eighth of the CPUs |
| `mem_peak_mb` | int | default: history, else the adapter's setting |
| `alone` | bool | a timing run: the host alone |
| `resources` | string list | exclusive names (`device:<id>`, `port:5432`, `class:<name>`); `gate-slot.sh --class` maps here |
| `serial_key` | string | default: the adapter's (the target dir, the Gradle project, the derived-data path) |
| `wait_s` | int | give up after this; the CLI exits 75, as the scripts do |
| `adopt` | `{id, pgid, cores}` | a build still running under an earlier daemon's grant (section 5) |

`granted`: `id`, `cores`, `env` (map), `nice`, `jobserver` (a FIFO path or null). `queued`: `id`,
`position`, `reason` (one line: "14 of 16 cores busy, needs 4", "serial behind grant 7 on the same
target dir", "alone run draining"), `est_wait_s` (null without history). The CLI prints one line when
it starts waiting and one when granted, both to stderr.

`waaagh build run` exits with the command's code, 75 when not granted within `--wait`, 69 when the
daemon is unavailable, 2 on usage.

## 3. Adapters

**Caps go in the environment, on every grant, never in `argv`:** lanes run `just`, hooks and
`sh -c`, and an added flag reaches only the outermost command. Every grant exports every variable of
the table, whatever the tool, plus `WAAAGH_BUILD_CORES=N`, so a cargo call three levels down inside a
`just test` grant is bounded too.

| Tool | Kind from | Cores set by (env) | Serial key | Jobserver | Milestone |
|---|---|---|---|---|---|
| cargo build/check/clippy/doc | subcommand after `+toolchain`/flags | `CARGO_BUILD_JOBS`, `CARGO_MAKEFLAGS` | target dir: `--target-dir`, `CARGO_TARGET_DIR`, `.cargo/config.toml`, else `<workspace>/target` | yes | 1 |
| cargo test | `test` | build: as above; run: `RUST_TEST_THREADS` | target dir | build phase only | 1 |
| cargo nextest | `nextest run` | build: as above; run: `NEXTEST_TEST_THREADS` | target dir | build phase only | 1 |
| make | any | `MAKEFLAGS=-jN --jobserver-auth=fifo:PATH` | `cwd` | yes | 1 |
| generic | `--kind`, else `other` | `WAAAGH_BUILD_CORES` and the rest; else the grant is a reservation | `--serial-key`, else none | no | 1 |
| Gradle | tasks: `assemble`, `test`, `check`, `lint`, … | `GRADLE_OPTS=-Dorg.gradle.workers.max=N -Dorg.gradle.daemon=false` (to verify) | root project dir (`settings.gradle*`) | no | 3 |
| xcodebuild | `build`, `test`, `build-for-testing`, `test-without-building` | no environment variable known; `-jobs N` and `-parallel-testing-worker-count N` only when it is the granted command itself, else a reservation | `-derivedDataPath` | no | 3 |

Deferred, in no milestone: Bazel, ninja and npm/pnpm.

Defaults per adapter (`cores_min`; `mem_peak_mb` before there is history): cargo 4 cores (today's
`ORCHESTRATE_CARGO_MIN_JOBS`); Gradle and xcodebuild 4; each at most an eighth of the host's cores and
at least 1 (4 on a host of 4 kept every cargo build out while anything else ran); generic 1. The memory defaults are settings,
not measurements: 4,096 MB for cargo, 6,144 for Gradle and xcodebuild, 2,048 for the rest, replaced by
each key's measured peak after its first run. Lane-private output (`_build_dirs.sh`, #213) stays the
scripts' job.

### The jobserver

Each jobserver grant gets its own FIFO, `build-daemon/js/<id>`, in GNU make's `fifo:` form. A client holds
one implicit token, so a grant whose `allot` is N has N − 1 bytes in its FIFO. A grant's idle bytes
can be lent (section 4, Lending): the daemon reads them without blocking and writes them into another
grant's FIFO. The jobserver can't revoke a token, so a loan comes back from the borrower's idle bytes
or when the borrower's grant ends, not when the lender asks.

This workspace's `Cargo.lock` has no `jobserver` crate; the daemon doesn't need it (it writes bytes
to a FIFO). The newest copy in the local registry, `jobserver` 0.1.35, reads `CARGO_MAKEFLAGS`, then
`MAKEFLAGS`, then `MFLAGS` (`src/lib.rs`, `from_env`) and parses `--jobserver-auth=fifo:PATH` (its
`unix.rs`, with a test of `fifo:/myfifo`); which version cargo 1.100.1 links isn't checked here. To
verify in milestone 1, with a test each: that cargo given the FIFO uses it rather than its own server,
which bound wins when `-j` or `CARGO_BUILD_JOBS` is also set, that it returns tokens as jobs finish,
and that rustc's codegen units take tokens from it.

Measured 2026-12-21 (UTC) on the owner's Mac with cargo 1.100.1, a workspace of build scripts that record
how many run at once, `MAKEFLAGS=--jobserver-auth=fifo:PATH` and a FIFO holding N bytes: cargo
takes its jobs from the FIFO, not from its own server; the FIFO bounds it, not `CARGO_BUILD_JOBS`
(7 bytes with `CARGO_BUILD_JOBS=2` ran 6 at once, 0 bytes ran 1, 3 bytes ran 4); every byte was back
in the FIFO when cargo exited. The e2e test `cargo_takes_its_jobs_from_the_grants_fifo_and_gives_them_back`
checks the bound and the return. Whether rustc's codegen units take tokens is not checked yet.

## 4. Overlap heuristics

### Sampling

Once a second for as long as the daemon is up, idle or not (section 8, 2026-12-21): one pass over
the process table (pid, ppid,
pgid, CPU time, that of its ended children, resident size); each grant's process group and its descendants; its CPU use as
Δ CPU time / Δ wall time over 3 s, and beside it that of processes that ended (below); the tree's resident size. Host-wide: busy cores from
`kae-spectra-host` (`host_processor_info` on macOS, `/proc/stat` on Linux), available memory, free disk on each build volume. Not the
1-minute load: it lags (#445). macOS only; a Linux sampler (`/proc`) is deferred.

**Processes that ended** (waaagh#1014): a process that starts and ends between two tables is in neither. What
it used is in the CPU time of the ended children its parent waited for (`proc_pid_rusage`'s `ri_child_*` on macOS,
`cutime` and `cstime` on Linux), and a parent that ends passes that on to its own. A child's whole time
arrives at once, so what the table 3 s before showed of it is taken off; where that one had a child
whose time can't be read (another user's), nothing is added for its parent. Still missed: a child no one waits
for, such as one that outlives its parent, a build's last second or two, and on macOS
what a shell's children used in the 3 s before it calls `exec`. A child of a process that ignores
`SIGCHLD` counts twice on macOS. The rest is the grant's in `used`, `queue` and `history`, and not
other programs'. The rules that share out cores read what they did before: `g.live` below is without it, and `E`
has it. A test's or a script's claim is the cores it holds, whatever it uses, so with that CPU out
of `E` builds would start on cores that are busy. The crowding warning reads `used`, and the learned CPU time
has all of it: so does the estimated run time, which orders the waiters and decides who may borrow.

**Units:** `proc_pidinfo`'s `pti_total_user` and `pti_total_system` are Mach absolute-time ticks, not
nanoseconds, and are multiplied by `mach_timebase_info`'s numer/denom (125/3 on Apple Silicon, 1/1 on
Intel). Measured on 2026-12-21 at 01:55 UTC on the owner's Mac (Apple M3 Max, macOS 26.6.2) with a
throwaway C program that spins and then reads both for itself: `getrusage` said 0.378 s,
`pti_total_user + pti_total_system` was 9,076,888, which is 0.009 s read as nanoseconds and 0.378 s
times 125/3. The cost numbers below are unaffected: the probe sums those fields only to keep them
alive and takes its own cost from `getrusage`.

**Cost**, measured on 2026-12-21 at 01:50 UTC, on the same Mac (1-minute load about 4), with the
probe in the appendix (`cc -O2 -o sample sample.c && ./sample 200`, three runs of 200 samples): one
sample of every process, 739 pids, costs **0.58 ms of CPU**. 444 of them were read in full; the other
295 are root's and other users', which `proc_pidinfo` refuses in both flavors: they count only in the host-wide
busy cores, also one that a build started itself (`sudo`; Unread memory, below). A variant five minutes earlier, at 775 to
788 pids, took 0.81 to 0.87 ms. The same reading through `ps -A -o pid=,ppid=,%cpu=,rss=` cost
**14 ms** a call (10 calls, 0.14 s user + system, `/usr/bin/time -p`). At 1 Hz the sample is under
0.1% of one core.

### Admission

The budget is promised cores: `B = round(1.2 × C × thermal)` (section 8, 2026-12-22), `C` the logical CPU count,
`thermal` 1, 0.75 (serious) or 0.5 (critical), from milestone 3 (1 before). More are promised than there
are because most builds use one or two of the cores they hold; `serve --tokens N` sets `B`, from `C` to `2 × C`. A battery factor is deferred. External load
`E` is what runs beside the grants: the owner's apps, simulators, databases tests start, detached
servers, a fallback lane.

```
claim(g) = g.allot                                   if g.kind is test, g is alone, g.age < 3 s, or g is not a jobserver grant
         = max(g.tokens_in_use, ceil(g.live) + 1)    a jobserver grant otherwise
E        = max(0, host_busy − Σ g.live)  averaged over 10 s
free     = B − E − Σ claim(g)
mem_free = available − Σ max(0, g.peak − g.rss) − floor_mem       (floor_mem: 8 GB, host-load's, at most a quarter of the host's memory; available unknown: no memory check)
mem_room = min(available + Σ g.rss + freed, total) − floor_mem     # mem_free once every grant ended; total: the host's memory, no cap if unknown
disk_ok(w) = free_disk(volume of w.serial_key) ≥ disk_floor        (section 6)

order waiters by (priority, waited ≥ 5 min first by arrival, est_time(w) ascending, arrival)
past = waiters memory held while 3 grants started                # the bound on passing (waaagh#852)
d = first by arrival in past with mem_free < d.peak ≤ mem_room   # ending what runs makes room for it
if d's drain pauses: d = none                                   # 5 min on, 5 off, 10 on, 10 off, …
if no d: move the first by arrival in past with mem_free ≥ peak to the front
for w in order:
  if d and w ≠ d and not beside(d, w): skip, reason "behind d"   # drain for d: start only what leaves it room
  if a grant is alone: stop                                  # nothing beside a timing run
  if w.alone:
    if any grants: draining = true; stop
    if E < 1: grant(w, B); stop
    if a grant ran in E's window: stop                        # what the sampler missed of it reads as E
    skip, and so all after it but those overdue and of its priority or higher
  if draining: stop                                          # an alone run waits: start nothing
  if w.serial_key or any of w.resources is held or reserved:
    if w is overdue: reserve them all                         # for w: nothing after it takes one
    skip
  if not disk_ok(w): skip, reason "disk"
  if mem_free < w.peak: skip, reason "memory"
  if grants and now − last_start < 0.5 s: stop               # one start per 0.5 s: see the effect
  n = min(w.cores_max, free)                                 # with no grants, free ≥ 1 while E < B
  if w is overdue and no one before it lacks only cores:
    if no grants: grant(w, max(n, 1)); stop                   # halted or not
    if B − E < w.cores_min: w.cores_min = 1 if w can grow, else ⌊B − E⌋
  if n < w.cores_min:
    if w has waited ≥ 5 min, or is the head and has waited ≥ 60 s: stop    # reserve: freed cores go to w
    skip
  grant(w, n); free −= n; mem_free −= w.peak; last_start = now
```

An alone grant (`--alone`, a timing run) takes every token, so that nothing starts beside it, but its command is
given the host's `C` real cores, in its environment and in its FIFO. It waits until no grant is left and
`E` is under one core, up to its `wait_s`; nothing else starts while it waits, except an overdue build once the host is
drained and `E` is still one core or more (Overdue, below). Outside load counts
in whole cores, so invariant 1 holds for it as for every grant: `⌊E⌋ + B ≤ B`.

A test-kind grant is never lent from: nextest and libtest take no tokens, so a jobserver claim would
fall to about 1 just as N test threads start. `tokens_in_use` is `allot − 1` minus the bytes the
daemon finds in its FIFO; `ceil(live) + 1` keeps a build whose threads run without tokens from
being counted idle. Nothing is killed or reniced after the start; grants start at `nice 5`, as today.

**A crowded host** is said, not acted on (section 8, 2026-12-22). It is crowded from the moment

- the 1-minute load passes `2.5 × C`, until it is under `2 × C`; or
- for 60 s on end, a build waited while the grants used under a quarter of the busy cores, those being at
  least half the host's. On 2026-12-21 a storm of forking processes and test programs outside the grants
  kept a dozen builds waiting for an hour at a load that never passed 27 on 16 cores.

Then the daemon logs `build.crowded` once, and `queue` shows the same line until it is over. An idle daemon reads no
process table, so a warning that begins then names no one at first: the daemon reads the table until two samples
show who it is, then renews the line and logs it once more (`build.crowded.named`, waaagh#876). It names the two
programs outside the grants that use the most cores, and the two with the most processes, each with its
count, cores and largest process group. A build's wrapper, or whoever waited for that, has no ended children counted
while one of the tables of the last 3 s shows the build (waaagh#1017): their time was the build's. The count is what finds a storm: each of its processes is too short
to be seen using a core. Nothing is killed. Outside load counts for at most `C`, so on 3 cores or more some
promised cores are always left and builds still start; on fewer, one starts after 5 minutes (Overdue). `serve --halt-when-crowded` also holds starts and loans back while the load is over
the limit and a grant runs; it is off by default because it saves few threads and costs much waiting
("Milestone 0 as measured").

**A grant over its cores** is said, not acted on, either (waaagh#1014): one that used more than twice the cores its command
was told of, and two more at least, on average over the last 60 s,
each second against the cores it had then. The daemon logs `build.over` once with its lane, id and cores,
and `queue` shows it in `over`, a line each, for as long as it does.

**To compare with the simulation**, the daemon appends what happens to `build-daemon/events.jsonl`, in the state
directory so that it outlives a restart of the host, a JSON line each with `at` in Unix seconds: `started`, `granted`
(lane, key, cores, and the wait as below), `ended` (lane, key, cores, wall, wait, CPU, core-seconds held, peaks, exit status), `expired` (lane, key, wait, last reason), `gave_back`, `grew`,
`crowded`, `crowded_named`, `crowded_over`, `over`, `unread`, `left_running`, `forgot`, and every 30 s while builds run or wait `load`: the host's cores, and the cores promised, granted, used, busy and used outside, the
load, and how many run and wait. Past 10 MB it becomes `events.1.jsonl`. `replay live EVENTS` prints them in the
simulation's numbers. `history.jsonl` has each run's end time, wait, lane and core-seconds held too. "Used" reads low
for short builds: by about half for builds of 3 s before waaagh#1014, which counts the processes that ended but not a build's last second.

**How long builds waited, and for what** (waaagh#856): a `granted` line has `waited_s`; `waited_for_s`, its
seconds by cause, which add up to it; and the `cause` that held it longest, with the last `reason` that
said so (both null for a build that didn't wait). The causes are `cores`, `memory`, `disk`, `serial`,
`resource`, `alone` (an alone run holds, drains or came first), `outside-load`, `halted`, `start-gap`,
`measuring` (the daemon's first 10 s), `disconnected` and `retry` (the cores couldn't be handed over). Every grant's end is an `ended` line. Its
`exit_code` is null when nobody saw it: the wrapper was killed, or the command never started (then
`"started": false`). An adopted build's line has `"adopted": true` and counts from the adoption.

A build that asked and got no grant leaves nothing with the daemon, so the scripts write it: with the flag on, one
that goes to their own slots appends `ungranted` with `by` (the script) and `why`: `unavailable`, `silent`
(stopped answering), `late` (the client outlived its `--wait`), `no-run` (the client ended without running it), `no-binary`,
`no-temp`, or `no-adapter` (Gradle, Xcode and fastlane, which the daemon doesn't schedule yet). A build
outside the scripts, or with the flag off, is not counted.

`waaagh build summary [--since 24h] [--json]` adds the log up, the file before the last cut included: grants, median and
95th percentile wait, what builds waited for, ends and errors, how busy the cores were while builds ran or waited (the mean of
the `load` lines), and how many builds ran without a grant. It reads the files, so it needs no daemon. The wait numbers are of
granted builds; those that gave up are counted beside them.

A waiter memory holds is passed by at most 3 grants (`mem_pass_max`, waaagh#830 and #852). Every
grant that starts while memory holds a waiting build counts, whatever its place in the order: a
later, shorter build sorts ahead of a memory-heavy one by `est_time`, and a stream of them would
pass it forever, as it would an alone run. A grant to a waiter that is itself past the bound doesn't
count. Past the bound, the scheduler drains for the waiter, only while draining can make room for it:
`mem_free < peak ≤ mem_room`, i.e. what runs holds the memory it needs and gives it back when it ends. One whose peak
is over `mem_room`, because other programs hold the memory or because it needs more than the host
less the floor (a peak from history can), holds nothing up: builds behind it run and it keeps
waiting, with the reason, until memory frees or its `--wait` ends. It isn't failed at once, because
outside memory comes and goes. Once it fits, it is tried first, so a shorter build can't take the
memory it was drained for.

`mem_room` is an estimate, and it can read high: memory that several processes share is in the RSS of each. The
host's memory caps it (waaagh#880). Without the cap a build that needs more than the host could look as if the end
of the running ones made room for it. The scheduler then drained for that one, and a build behind it, which
does fit, was passed a 4th time and more. What other programs hold isn't capped that way: while the grants' RSS and
`available` add up to too much, a build that needs what those programs hold can still be drained for, with its
pauses, and the bound doesn't hold for the ones behind it.

While it drains, a build of any priority still starts if the waiter could start beside it (`State::beside`): the peaks
of the waiter, of the build and of all that started since the drain began are within `mem_room`, their most cores and the waiter's fewest
within `B` less `E`, and the two share no serial key or resource. So nothing let in keeps the waiter out once what ran
before has ended. And a drain pauses: it is on for 5 minutes (`Config::mem_drain`), off for 5, on for
10, off for 10, and so on. In a pause other builds start as if no one were past the bound, so a build
that runs for hours can't stop every other for hours; and since the drains get longer, a waiter whose room
needs the end of every running build gets it once one drain outlasts them. Before (waaagh#871), one wrong record,
a key said to need 67 GB on a host with 110 GB available, let one build at a time run beside idle cores.

This is deadlock-free: a drain never stops a running grant, it lasts only
while some grant holds memory or one has ended since the last sample (with neither, `mem_room` is
`mem_free`), and each end brings `mem_free` closer to `mem_room`. A long build ahead of it makes for
a long drain, as for an alone run. `freed` is the RSS, at the last sample, of the grants freed
since: the daemon admits on an `end` at once, while `available` is still the sample taken with that
build resident. Without `freed` the waiter would look as if no end could make room for it, and a
build that fits the stale sample would take that room until the next sample (the second review of
waaagh#852). The next sample sets `freed` back to 0. The model (`model.rs`, invariants 12 and 13)
gives the host 40,000 MB and checks the bound, admitting on each `end` before the next sample as the
daemon does, and that once the arrivals stop every waiter that could fit runs and nothing waits
behind one that never can.

**Overdue.** Shortest-first alone has no bound: a stream of short builds passes a long one for ever,
since each new one sorts ahead of it. Seen on 2026-12-21 on the owner's Mac (`waaagh build queue`,
25 lanes): waiters 1675, 1681 and 1713 still waited, four cores each, when ids near 1898 ran, and a
`cargo nextest run` waited 24 minutes until it was stopped. So a waiter that has waited 5 minutes
(`Config::overdue`, a setting) is overdue:

- It goes before every younger one **of its priority**, the overdue among themselves by arrival. It
  never goes before a higher priority: not in the order, and not by starting on fewer cores while one
  of a higher priority still lacks its own.
- It reserves what it lacks. While it lacks cores, nothing after it starts. While its serial key or a
  resource is held, nothing after it takes any key or resource it needs: a build that needs a target
  folder and a port would else wait for ever beside builds that take one or the other in turn.
- It starts short where outside load leaves less than its `cores_min`. With no grant running it
  starts with what there is, one core at least, even while starts are halted, since only programs the
  daemon doesn't schedule hold the rest and they may never stop; so the most the scheduler adds to a
  full host is one core (section 8, to confirm). Beside other grants, when ending them all wouldn't free
  its minimum, it starts on what is free instead of draining the host for it; a test or a build
  without a jobserver, which can't grow, waits for all that outside load leaves.
- Started short, a jobserver build grows from the pool as cores free up (`Why::Grow`): to its
  `cores_min`, or to its `cores_max` while no one waits, and not while a higher priority waits. Tests and
  builds without a jobserver keep the cores they started with, and so does any build that started with
  its minimum.
- An alone run drains the host first, as it does without them: no overdue build passes it while a grant
  runs, or in the 10 s after, because the CPU the sampler misses in the daemon's own builds reads as
  outside load. If `E` is still a core or more then, outside load alone keeps the alone run out, and an
  overdue build of its priority or a higher one goes.

The time counts from the first request, through the reconnects that keep its place. It starts again
when the daemon restarts, and when the wait ran out (75) and the command isn't run again within 120 s.

A bound in time, not in passes, and five minutes: a separate simulation that drives `sched.rs`
(waaagh#864, 2026-12-21) reported a median wait of 29 s with it and a longest one of 417 s, 1,583 s without;
every number of passes it tried brought the median to about 130 s.

**What can still hold a build** until its `--wait` ends, with exit 75 and the reason in the message:

- A stream of higher-priority work, or a series of alone runs of a higher priority: there is no aging
  across priorities.
- Memory: what other programs hold, or a peak over what this host can give. Or a volume below the
  disk floor. A reason for memory names the three processes that hold the most, whoever started them, each with
  its program, pid and resident size (waaagh#885). The daemon stops none of them. One whose memory the system
  doesn't give isn't named, and memory that was swapped out or compressed isn't in the size.
- A peak learned from a wrong record. The reason says that it was learned, and how to forget it (`waaagh build
  history forget`) or to say another (`--mem-peak-mb`).
- What runs already, for as long as it runs: the grant on its serial key or resource, an alone run, or
  the grants whose cores it needs.

**Small hosts.** The memory floor is at most a quarter of the host's memory (8 GB from 32 GB up, as
before): on 16 GB with 12,000 MB available, 8 GB left no room for a cargo build's 4,096 MB. A build
whose peak is over the host's memory less the floor is not started: it holds nothing up, and its wait
ends with 75 and the reason. The peak comes from history or `--mem-peak-mb`, which overrides it.

### Giving idle cores back

A grant that has needed fewer cores than it holds for 30 s (`Config::idle_after`), while a build waits, gives the
rest back to the pool, and keeps one at least. What it needed is its tokens in use or its live CPU, the most seen in
those 30 s.

- **With a FIFO**, the daemon takes the idle bytes out of it, all but one spare: an empty FIFO is how a build says it
  wants more.
- **Without one**, and for the threads of test programs, only the count moves: the threads were set at the start and can't be taken
  away. Such a grant asks for its cores back by using more than it holds (a test also by an empty FIFO, while it
  compiles), and until it gets them it may run on more cores than are counted for it. Nothing counts the surplus:
  outside load is the busy cores less all the live CPU of the grants. So builds together can run more threads than were
  promised; the number of lanes and the memory check bound it.
- **Back again:** a grant that needs what it gave back gets it from the pool at the next tick, unless a waiting build of
  a higher priority could start with those cores now. It has no first claim on them: when a build ends, the daemon
  admits the next at once, not at the tick, so with builds always waiting the cores can go to several others first.
- Alone runs, adopted grants and grants in a loan give nothing back.

Why: in the live history as read on 2026-12-22 at 05:05 UTC (3,272 runs), runs over 5 s used 0.21 of each core they held,
the last 250 of them 0.31, and 95% of what those 250 held was held by runs over 30 s, mostly scripts that wait.
CPU is what the daemon's sample saw, which reads low.

### Lending

In milestone 1 (Q3); its gain is capped by the core-seconds that sat idle while a waiter waited,
which milestone 2 measures. Only jobserver grants that are not `test` lend or borrow.

- **Ledger.** Per grant: `cores` (its own, from the pool of unheld tokens), `lent` and `borrowed`
  (outstanding, per lender and borrower pair), and `allot = cores − lent + borrowed`. Its FIFO holds
  at most `allot − 1` bytes; `tokens_in_use` and the fixed claim are computed from `allot`, so a
  lender doesn't read as busy when its bytes are taken.
- **Demand.** A lender's FIFO always keeps one spare byte: at most its bytes minus one are lent. An
  empty FIFO means it wants tokens: its claim rises to `allot`, it lends nothing more, and it is
  repaid first.
- **No minting.** Every FIFO read is `O_NONBLOCK`. A new grant's bytes come from the pool, then from
  lenders' FIFOs; it and every loan are sized from the bytes actually read, never from `free`. A
  grant that gets fewer than its `cores_min` puts them back and waits.
- **Take-back.** The jobserver has no revocation, and a 1 Hz read loses to a busy borrower. A lender
  that wants its tokens is repaid from the borrower's idle bytes first, and the rest is credited to it
  (written into its FIFO) when the borrower's grant ends. Until then the lender waits with what it
  has; the daemon never writes it bytes it doesn't hold. To bound that wait, a grant borrows only when
  its `est_time` at its `allot` is at most **120 s** (a setting); a key without history doesn't
  borrow. A lender repaid lends nothing for 10 s, so tokens don't swing between two grants. A grant
  with `borrowed > 0` lends nothing, so a loan never passes through a second grant.
- **Ends.** When the borrower ends, its own `cores` go back to the pool and each loan to its lender.
  When the lender ends first, its loans stay with the borrower and in the borrower's claim; they go
  to the pool when the borrower ends.
- **The halt**, where it is on, stops new loans, not repayments.

`rebalance(state) -> Vec<TokenMove>` proposes the tick's moves, a `TokenMove` being
`{from, to, n, why}`: `from` and `to` each a grant or the pool, `why` one of `lend`, `repay`, `end`.
The daemon reads up to `n` bytes without blocking, writes what it read, and reports the count back;
the ledger records only that count. An `end` move is the exception: the group is empty, so a killed
build's unwritten tokens can't be read back, and the ledger credits its own count instead.

### History

Per key `(repo, tool, kind, argv with paths and test filters removed, warm|cold)`: wall time, CPU
seconds, peak tree RSS, peak parallelism, the cores granted, the exit code, the last 20 runs. A run
is cold when its target dir is missing or its lock file changed since the key's last run.
`est_time(n) = max(p50_wall_at_C, p50_cpu_s / n)`, `p50_wall_at_C` being the median wall time of the
runs granted `C` cores, or of all the key's runs when none was (section 8, 2026-12-21); with no history, the kind's default (check 60 s,
build 300 s, test 600 s: settings, replaced by the first run). `w.peak` is the max of the last 20
peaks × 1.2, but for an outlier.

**A run that no sample saw** (most that end within a second) has no peak, not one of 0 MB (waaagh#877): its line has no
`peak_rss_mb`, and an older line with 0 there is read the same. Its time counts. It takes no peak's place among the last 20 and
doesn't count as a run after an outlier, so 20 short runs no longer make a large key ask for 0 MB. A command
that always ends that soon keeps the default, and `history` shows its peak as "not seen". In the live history 100 of the 1,893
runs that ended on 2026-12-22 from 06:00 to 20:35 UTC had 0 MB, none of them longer than a second. `replay memory` over those hours (16
cores, 6 busy outside) gives the same waits as before with 110,000 MB available, and 35 s on average against 36 with 40,000 MB; with the
largest record of the file learned last and 40,000 MB it is 70 s against 77. Small changes of the machine move that last number far more than the
rule does: over 15 machines of 38,000 to 42,000 MB and 5.9 to 6.1 cores busy outside, it is 29 to 132 s, and 74 on average with either rule.

**An outlier** (waaagh#871) is the largest peak of a key where it is over 4 times the next largest (taken for 1 GB at least)
and 3 runs came after it. It then counts for twice the next largest, and for the default at least. Only runs that ended with exit
code 0 count as after it. Until those 3 runs it counts in full, and so it does while another of the last 20 runs took a quarter of it
or more: a key that really grew keeps its peak. One that is rarely large doesn't always. Of runs that need 60 GB one time in ten, at
random among runs of 3 GB, 36% start with less reserved, against 12% before this rule; one time in twenty, 68% against 36% (200,000
simulated runs, 2026-12-22).

**A shell's or an interpreter's command** (`bash`, `sh`, `python3`, `node`, `perl`, `ruby` and their like) is keyed by its script's file name
and next word, or by a hash of its code (`bash -c #85944171f73967e8`), so two scripts of different names don't learn from each other. One without runs of its
own takes the median time of the last 20 runs of its shell with the same options, and for its peak what nine in ten of those stayed within
(× 1.2, from 5 runs on), if that is over the default. Lines from before count there. The file's fields are
the same, so an older daemon reads the new lines and a newer one the old.

**A command behind a launcher** (`timeout`, `env`, `nice`, `nohup`, `time`, `stdbuf`, `setsid`, `caffeinate`) is keyed as if it ran
alone: `timeout 600 bash all.sh` learns with `bash all.sh`, where `timeout 600` was one key for all it ran. The values that `env`
sets aren't in the key either. Only the key looks past a launcher: such a command still gets the generic defaults and no serial
key. Runs recorded under a launcher's key teach nothing now, so its commands start from the default once more.

**A build's peak is its own:** the sample counts the processes of its group and what descends from them, no other
command of the same agent. The wrong-looking record of waaagh#871, 55,861 MB for a `bash -c`, was real: the command started
scripts with a time limit that stopped only the script, not its children, and four of those ran away. They outlived the
grant, which is now logged.

**Unread memory:** a build can run a program whose memory the system won't give: on macOS one of another user, such as what
`sudo` starts, or any setuid root program. The build's memory and CPU then read too low by that program's. A build with a program
that two samples in a row couldn't read is named in the log and in `events.jsonl` (`unread`, and on its `ended` line), and its peak is
learned as a lower bound (waaagh#877): `peak_at_least_mb` in its line of `history.jsonl`, in place of `peak_rss_mb`. A
lower bound can raise what its key reserves, with the same margin, and never lowers it:

- It takes no other peak's place among the last 20, doesn't count as a run after an outlier, and says nothing of other scripts
  of its shell. A key with lower bounds alone reserves the largest or what it would without history, whichever is more.
- It goes when 20 runs whose memory was all read came after it, or after 3 where it is an outlier. Later lower bounds
  don't age it, since they don't say that the key needs less. So a command that always runs such a program keeps
  its largest until `history forget`, and doesn't start before that where the host can't free as much.
- Its time isn't learned: the CPU time is too low as well. A run of which nothing could be read leaves no line.
- `history` shows it apart, as "at least N MB". A daemon from before skips the line, since it has no `peak_rss_mb`, and keeps it
  in the file; its `forget` leaves such a line there.

A program that a single sample missed doesn't count, since every
`ps` is setuid root on macOS. A zombie has no memory and doesn't count either. On Linux a process whose files are refused
(`hidepid`) isn't in the table at all, so nothing is said of it.

**What one wrong record cost** (`replay memory`, 2026-12-22, a simulation of 16 cores with 110,000 MB available and 6 cores
busy outside; the 552 builds of 3 hours of the live history, asked for when they were). "Learned last" puts the
55,861 MB run in the history just before them; "new scripts" also takes each shell or interpreter run for a script never seen, the
least the daemon can know, since the old lines don't say which it was:

| | Wait, mean / p95 / longest, s | Ask to done, mean, s | Core-seconds idle while a build waited |
|---|---|---|---|
| before, no wrong record | 6 / 28 / 148 | 144 | 7,802 |
| before, learned last | 2,095 / 3,902 / 4,416 | 2,244 | 52,806 |
| now, no wrong record | 5 / 27 / 81 | 143 | 6,516 |
| now, learned last | 73 / 384 / 1,134 | 212 | 17,988 |
| now, learned last, new scripts | 6 / 27 / 146 | 142 | 6,569 |

```bash
cargo run --release -p waaagh-builds --example replay -- memory HISTORY FROM TO 110000 6   # a history.jsonl, Unix seconds
```

**To forget a wrong record:** `waaagh build history` prints each key's name, and `waaagh build history forget KEY` takes its runs (with
`--over-mb N` only those over N MB) out of the file and of memory, without a restart. What waits or runs
under that key gets its peak anew at once.

### Sharing

Two grants with the same serial key don't overlap: cargo blocks on the target dir's lock anyway,
Gradle on its project lock, and the blocked one would hold cores doing nothing. The second waits with
reason "serial behind grant N". Builds sharing only a cache (sccache, Gradle's build cache) may
overlap (Q4).

### The model

`waaagh-builds` keeps the rule pure: `admit(state, now) -> Vec<Grant>` and
`rebalance(state) -> Vec<TokenMove>`. Its `model` module drives it with a fake clock and a fake
process table, where each build is a list of phases `(seconds, parallelism, rss, takes_tokens)` (for
a cargo build: fan-out at C, a serial tail at 1, a link at 1, tests at C without tokens), and checks
after every step:

1. At every grant, alone grants included, `⌊E⌋ + Σ claim ≤ B`: tokens in use plus outside load,
   in whole cores, stay within the promised `1.2 × C` (also checked with `C` and `2 × C`). Every other grant also keeps `E + Σ claim ≤ B`, since `free`
   rounds `B − E` down, except a build with no other grant, whose one core counts `E` in whole cores.
   One grant may pass both: an overdue build's one core, with no other grant (to confirm).
2. (Removed on 2026-12-22 with the halt at `1.25 × C` busy cores, which could never fire.)
3. No two grants share a serial key or a resource; nothing runs beside an alone grant.
4. Within one priority, no younger waiter passes one that has waited 5 minutes, and none starts with
   cores that a waiter of a higher priority could have had, or short before it, except for what holds
   that one alone back (its serial key, a resource, memory, an alone run); none takes a key or
   resource an overdue one before it is kept from; and beside a
   stream of short builds that never ends, and outside load of up to twice the cores, a long one starts
   within 5 minutes and the time of the builds that were ahead of it, on 1, 2, 4 and 16 cores.
5. A grant is freed in the tick after its connection is closed and its group is empty, and not before.
6. A waiter that reconnects within 120 s keeps its place.
7. The sampler runs whenever the daemon is up, so after an idle spell `E` reads from a full window
   and only a restart waits 10 s for one.
8. On generated workloads, the makespan is no worse than today's token rule run on the same model.
9. At every step the tokens held (FIFO bytes, implicit tokens and tokens in use) sum to at most `B`, but for the
   one token over it that a build adopted with the pool empty holds (section 5).
10. Every loan is repaid to a live lender by the end of the borrower's grant.
11. No oscillation: no grant lends within 10 s of being repaid.

A bug the model finds gets a named regression test (docs/development.md).

## 5. State

**In memory only:** the waiters, the grants with their groups, live CPU and RSS, the last start.

**Daemon restart:** a wrapper whose connection drops reconnects for up to its `--wait`. A waiter asks
again and takes its place back by `(lane, key)` if within 120 s, else joins at the back. A running
build is re-registered with `adopt {id, pgid, cores}`; the daemon checks the group is alive, keeps
the FIFO by path, and records the claim as the full `cores`, at most the pool's and one at least. The same adopt
again (same id and group, a retry on a dropped connection) answers the grant already held and takes
nothing. An adopt is refused, and the build counts as external load, when its id is this daemon's
own, its id is held with another group, or its group is held under another id:
so no token is taken twice or lost with an overwritten grant. After cores were given back, the
builds ask for more than there is, since a wrapper knows only the cores it was told at its start. Those that find the pool
empty hold one core each over the promise, and nothing new starts until the total is within it again. The ledger of loans
is gone with the old daemon: an adopted grant gets `allot = cores`, no refill, and neither lends nor borrows until it
ends. Bytes it held on loan stay in its FIFO, so a borrower may run with more than its `cores` and its
lender with fewer; only their sum is conserved, since nothing was minted. A group whose wrapper died
with the daemon is not adopted and counts as external load.

After a restart the daemon admits nothing until it has a full 10 s window of live CPU for `E`, since
without it `E` would read 0. This is the only wait for a window: the sampler doesn't stop while idle. Grant ids are unique across restarts (a boot id prefix, for example), so
a new grant never refills the live FIFO of an old one.

**Persisted: history only**, `${ORCHESTRATE_STATE_DIR:-~/.claude/orchestrate}/build-daemon/history.jsonl`,
one JSON line per ended run (none for one of which no memory could be read, section 4), appended, capped at 10,000 lines (past that, the newest 5,000 are
rewritten to a temporary file and renamed into place). The daemon reads it at its start, and again to forget a key.

**PID watching:** the 1-second sample lists every PID with its pgid and start time, so a group is
empty when no sampled process has its pgid, and a reused PID is told apart by its start time, as
`_slots.sh` does.

**Idle costs one sample a second:** the sampler runs at 1 Hz whenever the daemon is up (section 8,
2026-12-21), so `E` is always over a full window and a build after an idle spell starts without
waiting 10 s. The sample's measured cost (section 4) is 0.58 ms of CPU, under 0.1% of one core.
Since waaagh#1014 macOS is asked twice for each process: kae-spectra-proc's README measured a table of some 1,430
going from 1.70 to 2.44 ms, 0.24% of one core once a second.

**The daemon's own budget:** under 1% of one core while busy and under 0.1% while idle (the sample),
under 30 MB resident. It reads its own `getrusage` each tick and `queue` reports it. Checked by an
e2e test that runs the daemon on a fake process table for ten fake idle minutes and counts one
sample a fake second and nothing else, and in milestone 2 by `ps -o time=,rss= -p <pid>` before and
after the run and after an idle hour.

## 6. Disk (#812), as scripts first

Pruning needs no daemon and the disk was 94% full, so it ships in milestone 0 as scripts:
`host-load.sh` gets the floor row and a new `build-prune.sh` the rules below. The orchestrator's
tick passes the branches whose pull request merged or closed, as `worktree-gc.sh` reads them today.
Once the daemon exists, `disk_ok` reads the same floor.

- **Floor:** no build starts below `disk_floor` free on the folder's volume, 100 GB or 5% of it,
  whichever is larger (Q5), with the reason named.
- **Prunable folder:** not an active lane's (`lanes.tsv`), not the orchestrator's checkout, no slot
  or grant on it, no live process with its working directory inside it, nothing in it changed for
  6 hours, and its branch's pull request merged or closed, or none.
- **What is deleted:** only the build folder (`target/`, Gradle's `build/` and `.gradle/`, derived
  data), never the worktree or its uncommitted changes, and nothing in a repository another
  orchestrator owns (a configured list).
- **Order:** below the floor plus 50 GB, the oldest idle folders first until back above it; at any
  time, folders whose pull request closed more than 24 hours ago. A dry run unless `--apply`; the
  tick's report names what it freed.
- Removing old artifacts inside an active lane's target is measured before it is a rule (Q6).

## 7. Rollout

Each its own pull request, with its tests (fake clock, fake process table; the rules as model tests):

0. **No daemon.** Upstream the cargo budget of `heavy-build-slot.sh` with `cargo-cores.bats`; ship
   the disk floor and `build-prune.sh` (section 6); run the baseline measurement below on the
   scripts.
1. **Daemon and CLI.** `waaagh-builds` (operations table, admission, lending as in section 4
   and never from a `test` grant (Q3), history), `kae-spectra-host`, the daemon (Q1's start, the lifetime flock), the wrapper (`setpgid`,
   signals, nesting, reconnect), the cargo, nextest, make and generic adapters with env caps and
   per-grant jobserver FIFOs, the slot mirroring of section 1, and the jobserver checks of section 3.
   `gate-slot.sh`, `heavy-build-slot.sh`, `trial-slot.sh --alone` and `boot-slot.sh` use
   `waaagh build run` behind a flag (`ORCHESTRATE_BUILD_DAEMON=1`) and fall back to their slots on 69.
2. **Measure** the flag on against milestone 0's baseline, idle core-seconds included.
3. Gradle and xcodebuild adapters; spectra's thermal and device signals.
4. MCP: the read-only operations, `cancel` and `uninstall` over stdio.

### Milestone 1 as built

- Start on demand: `waaagh build run` exits 69 when no daemon answers, and the scripts fall back to
  their slots; `waaagh build serve` starts one (Linux, tests, and macOS without an agent). Started
  by launchd, the daemon takes the listening socket of its job's `Sockets` entry `Listeners`
  (`kae-spectra-sys`'s `launch_activate_socket`) instead of binding one, and leaves it in place when it
  stops, so the next connection starts it again; `NotLaunchedByLaunchd` and `NoSuchSocket` (a job
  with no `Listeners` entry) mean it binds its own. A `serve` from a shell that finds something
  listening on the socket without holding the lock (launchd, for the agent) leaves that socket
  alone and says whose it is: it refuses rather than hands over, because taking the socket would
  delete launchd's and leave the agent unreachable until it is reloaded, and launchd already starts
  a daemon on that socket's next connection (waaagh#830). It exits 0 when a daemon answers `hello`
  there, and 69 when none does (waaagh#832), so a script can tell a served socket from a broken agent.
- **By hand, without launchd** (the owner's decision, 2026-12-21, for the first trial):
  `ORCHESTRATE_BUILD_AGENT=0` beside `ORCHESTRATE_BUILD_DAEMON=1` keeps everything the flag turns on
  but never installs, loads or reloads the agent: `run` never calls launchctl or writes a plist. The
  wrappers use whichever `serve` answers on the state directory's socket, and with none they exit 69
  and the scripts take their slots. A separate variable rather than a new value of the flag, because
  the scripts (`_build_daemon.sh`, `gate-slot.sh`, `host-load.sh`, `trial-slot.sh`) test the flag for
  exactly `1`, and a value such as `manual` would turn the daemon off for all of them. Start and stop:

  ```bash
  export ORCHESTRATE_BUILD_DAEMON=1 ORCHESTRATE_BUILD_AGENT=0   # in every lane's environment
  waaagh build serve                 # in its own terminal; the state dir is $ORCHESTRATE_STATE_DIR
  waaagh build shutdown --when-idle  # or `shutdown`, or Ctrl-C (SIGINT) / SIGTERM in that terminal
  ```

  **Replacing a running daemon** while builds run and wait (tried on 2026-12-22 on a state directory of its own, from
  the binary of e95b48e to this one):

  1. Build the new binary in another folder than the old one, which the running wrappers use.
  2. `kill -TERM` the old daemon, wait for it to exit, and start the new one at once, in one command: a `serve`
     beside a daemon that still holds the lock exits 0 and serves nothing, and a `run` in between exits 69.
     Not `shutdown --when-idle`: with builds always waiting it never comes.
  3. Running builds go on. Their wrappers look for the daemon every 250 ms, for up to their `--wait`, and re-register
     with the cores they were told at their start; those don't grow, give nothing back and leave no history. If the old
     daemon had taken cores back, the last to come get fewer, one at least, and new builds wait until enough have ended.
  4. Waiting builds ask again by themselves and lose their place and their age. For 10 s nothing starts.
  5. Point the callers at the new binary: a binary from before waaagh#1017 can't read a `queue` with a field it doesn't know. Its `run` still works.

  Stopped, a hand-started daemon removes its socket; what stays is in `<state dir>/build-daemon/`
  only (`lock`, `history.jsonl`, `events.jsonl`, an empty `js/`). An agent installed earlier is untouched by the
  variable: `waaagh build uninstall` removes it.
- **The launchd agent** (the owner's decision, 2026-12-21): one per user, label
  `io.github.tinkworks.waaagh.build`, plist `~/Library/LaunchAgents/io.github.tinkworks.waaagh.build.plist`.
  It is installed only with `ORCHESTRATE_BUILD_DAEMON=1` and only on macOS, by `waaagh build run` the
  first time it finds no daemon; it then connects once more, which starts the daemon. The plist holds
  the absolute path of the `waaagh` that installed it, `build --state-dir <state dir> serve`,
  `ORCHESTRATE_STATE_DIR` and `RUST_LOG=info`, a `Sockets` entry `Listeners` on
  `<state dir>/build-daemon/sock` (mode 0600), stdout and stderr in `build-daemon/daemon.out.log` and
  `daemon.err.log`, and `ThrottleInterval` 1, so a connection right after a `shutdown` starts the next
  daemon within the client's 2 s. No `KeepAlive` or `RunAtLoad`: socket activation only.
  - Installing is idempotent: the plist on disk is compared byte for byte with the one this binary
    would write. The same, and loaded, is left alone (loaded if launchd doesn't have it, reloaded if
    nothing listens on its socket). A different one, for the same socket, is replaced and reloaded
    (`bootout`, then `bootstrap`). One for another socket is another state directory's agent and is
    left alone: one agent per user, serving the state dir it was installed for; `uninstall` first to
    move it.
  - Upgrades: a plugin update leaves the plist naming a binary that is gone. launchd still accepts
    the connection but starts nothing, so no `hello` comes within 2 s, the wrapper finds the plist
    different from the new binary's and rewrites and reloads it. While an older binary's daemon is
    still up it keeps serving (the protocol is the same version); `waaagh build shutdown --when-idle`
    ends it, and the next `run` moves the agent to the new binary.
  - Removing it: `waaagh build uninstall` boots it out (stopping its daemon) and deletes the plist;
    with no agent it says so and exits 0. Turning the flag off doesn't remove it, and an agent whose
    daemon nobody connects to costs nothing. With the flag still at 1, the next `run` that finds no
    daemon installs the agent again (waaagh#832): to keep it off, unset the flag, or set
    `ORCHESTRATE_BUILD_AGENT=0`, before or right after `uninstall`.
  - Guards (waaagh#832). Two `run`s on first use: `ensure` holds `flock` on
    `build-daemon/agent.lock`, and each load's time goes in `build-daemon/agent.loaded`; a `run`
    whose connect failed before another loaded the agent leaves it loaded instead of booting out
    the other's agent because nothing listened yet. A plist at the agent's path whose `Label` is
    not the agent's (or has none) is never rewritten, booted out or deleted: install and `uninstall`
    say whose it is and stop. A socket path of 104 bytes or more (`sun_path` on macOS, its NUL
    included) installs nothing, since launchd could never bind it: `run` falls back to the slots
    (69) and says why once per path (`build-daemon/agent.sock-too-long`). An agent for another
    state directory is said once per socket too (`build-daemon/agent.foreign`), naming
    `waaagh build uninstall`. Each launchctl call runs in a process group of its own and is ended
    after 5 s, so a hung launchctl never holds `agent.lock` past it; that `run` falls back. A load
    time in `agent.loaded` later than now (the clock stepped back) is stale, not fresh.
  - Tests never touch the real agent: `WAAAGH_LAUNCH_AGENTS_DIR`, `WAAAGH_LAUNCHD_LABEL` and
    `WAAAGH_LAUNCHCTL` point the plist, the label and launchctl elsewhere, and the e2e tests turn
    the flag off for every other `waaagh` they run. They stay in release builds, because the e2e
    tests (Cargo's and Bazel's) run the binary that ships, not a test build; instead the label
    must be reverse-DNS characters only (`[A-Za-z0-9.-]`, no empty part, so no `/` or `..`) and
    either the agent's own or a throwaway `com.github.tinkworks.waaagh.test.*` one, so no variable
    makes waaagh write, boot out or delete another app's agent. The ignored live test
    `the_wrapper_replaces_a_stale_launchd_agent_and_uninstall_removes_it` loads a throwaway agent
    (`com.github.tinkworks.waaagh.test.install.<pid>`, plist in its scratch directory) whose binary is
    gone, checks that `run` replaces it and the daemon answers through launchd, then that `uninstall`
    removes it; a guard boots it out and deletes it however the test ends. Run it with
    `WAAAGH_LIVE_LAUNCHD=1 cargo nextest run -p waaagh --run-ignored only -E 'test(/launchd/)'`,
    which also runs `a_launchd_agent_starts_the_daemon_on_its_first_connection` (label
    `com.github.tinkworks.waaagh.test.<pid>`). Both passed on 2026-12-21 on the owner's Mac (macOS
    26.6.2). The stub tests of `run`'s install (`with_the_flag_on_...`, `two_runs_on_first_use_...`,
    `a_socket_path_too_long_...`, `a_hung_launchctl_...`, `another_state_directory_agent_...`) are
    `cfg(target_os = "macos")`, since `run` installs nothing elsewhere: CI is Linux, so they run
    only where `cargo t` runs on a Mac (each lane's gates, before a push); `launchctl bootout` returns before launchd drops the job, so the test waits for
    `launchctl print` to stop finding it.
- The jobserver FIFOs come from `kae-spectra-sys` (section 8, 2026-12-21): `create_fifo_in` makes a
  new grant's in `js/` and opens both its ends, `open_fifo_in` opens one an earlier daemon left
  (adopt), each with the directory as a descriptor and the name apart. Both refuse a directory that
  isn't this user's alone, so `js/` is 0700 inside the 0700 `build-daemon/`, and check with `fstat`
  that what they opened is one FIFO of this user's with one link and mode 0600 at most.
- A FIFO's byte count: macOS's `FIONREAD` reads 0 on an `O_RDWR` descriptor and the count on an
  `O_RDONLY` one, so the daemon counts on the read-only end (`Fifo::waiting`). The wrapper holds both
  ends too, opened the same way, so the bytes outlive a daemon restart.
- Memory admission: available memory from `kae-spectra-host`'s `memory()`, read each tick. `None`
  (a count it is made of could not be read) is unknown, not zero, and admission then goes on CPU
  alone. `queue` reports it with the 1-minute load and the busy cores averaged over the window.
- Slot mirroring is the scripts' launcher, `_build_grant.sh`: the grant's group leader takes free
  `cargo` slot files up to its cores, without waiting, and gives them back when its command ends.
- An alone run that waits holds its place: a later build of the same or lower priority doesn't pass
  it, but for an overdue one of the same priority while outside load alone keeps it waiting (the
  reviews' "shorter builds passing an alone waiter"). The daemon ends a wait at `wait_s`
  (default 9 minutes), with `Expired`; `run` exits 75.
- Idle cost: measured 2026-12-21 04:41 to 04:51 UTC on the owner's 16-core Mac, a release build of
  `waaagh build serve` on a temporary state dir, sampling at 1 Hz with no build: `ps -o time=,rss= -p PID`
  10 s after start and 600 s later read 0:00.02 and 7,744 KB, then 0:01.59 and 9,520 KB. That is
  1.57 s of CPU in 600 s, about 0.26 % of one core, and under 10 MB resident. A review's run on the
  same Mac (04:56:45 to 05:01:45 UTC, 1-minute load 4.7 to 6, same command) read 1.14 s in 300 s,
  0.38 %. Both were over section 5's idle budget of 0.1 % of one core, by three to four times. Most
  of it was the full process table read through `kae-spectra-proc` each tick, which an idle daemon
  doesn't need: groups are read only for grants, and `E` needs only the host's CPU times. Since
  waaagh#830 the daemon reads the table only while it holds a grant (or a build waits, or for two samples to name who
  crowds the host), and clears the sampler while it
  holds none, so a grant's live CPU is never averaged across an idle spell. Measured 2026-12-21
  13:05:01 to 13:15:11 UTC on the same Mac (1-minute load 5.3 falling to 2.6), two release builds
  side by side on temporary state dirs, `waaagh build --state-dir DIR serve` with no build and
  `ps -o time=,rss= -p PID` 10 s and 610 s after start: with the table every tick 0:00.03 then
  0:01.50 (1.47 s in 600 s, 0.25 %, 9.5 MB); without it while idle 0:00.01 then 0:00.09 (0.08 s
  in 600 s, **0.013 %**, 5 MB), within the budget at 1 Hz. Section 5's e2e check of the idle sample
  (ten fake minutes on a fake process table) is not written yet.
- A group is judged alive by its pgid alone (in the sample, else `kill(-pgid, 0)`), not yet by the
  start time section 5 names: a group that empties and whose pgid is reused within one tick would
  be counted alive. The risk is small, and the start-time check is still to do.
- The daemon's files are in `build-daemon/` under the state dir, apart from the scripts' lane build
  root (`build/`), so no lane id can land on them.
- Tests: the daemon's hidden flags `--busy-from`, `--disk-from` and `--memory-from` read the host's
  busy cores, the builds' disk and available memory from files, so the e2e tests read none of them
  from the host.
- Lanes ask the daemon for the host's load: with `ORCHESTRATE_BUILD_DAEMON=1` and the daemon up,
  `host-load.sh` takes the 1-minute load, the CPU count and available memory from `waaagh build
  queue --json` instead of `spectra load`, and for its lag re-check the busy cores over the daemon's
  window, with no wait; it falls back to `spectra load` when the daemon is down. It then prints no
  devices or attribution rows. `--lifeline-stdin` ends
  the daemon when its stdin reaches end of file; the tests hold the other end, so a test the runner
  kills takes its daemon with it.
- `waaagh build run --unavailable-file FILE` writes `unavailable` to FILE when it exits 69 having run
  nothing (no daemon answered). The scripts fall back to their slots only then: a command that ran and
  itself exited 69 is not run a second time.

Deferred, in no milestone: the Linux sampler, the battery factor, aging across priorities, Bazel, ninja, npm/pnpm.

### Measuring throughput

In milestone 0 (the scripts) and milestone 2 (the flag on), on the owner's 16-core Mac, with the host
otherwise idle and spectra's daemon running:

- **Workload:** ten lanes, each a worktree of a public repository at a fixed commit (five of this
  workspace, five of mek), each running the same script: a cold `cargo build`, `cargo nextest run`,
  then three times: touch one source file, `cargo build`, `cargo nextest run`. Lanes start 30 s apart.
- **Recorded:** the 1-minute load and busy cores every 5 s; every test that timed out; each lane's
  total time and the makespan of all ten; each build's wait and run time; the core-seconds idle while
  a build waited (what lending could take); peak memory used; the daemon's CPU time and RSS.
- **Runs:** three per arm, alternating arms, each after a `cargo clean` of every lane.
- **Pass:** median 1-minute load ≤ 17.6 (1.1 × 16) and 95th percentile ≤ 20 (1.25 × 16); no test
  timed out from load; median makespan no later than the scripts' arm; the daemon within its budget.
  The results go in this doc, with the date and the commands.

### Milestone 0 as measured

2026-12-21 and 22 (UTC), on the owner's 16-core Mac. **As shipped, the daemon is slower than what it
replaced.** With many agents it finishes later than the scripts' old fixed slots in every simulated
case but one (about even if overload halves throughput), and on 4 cores with any outside load it starts
no cargo build at all. Other settings change that; the owner chose 1.2 promised cores a core, and
"What the owner decided on" below has its numbers beside the others'. "As shipped" is the daemon of 2026-12-21, before waaagh#865, which lets every build start in the end but
makes none of it faster: 4,761 s against 4,812 with 29 agents, the longest wait 415 s against 1,583.
Its rows below come from the same tool in a checkout with it merged (head c6ff4a5); the new settings gave
the same numbers there.
Nearly all of this is simulation; the run described under "Measuring throughput" has not been made.

The tables up to "What the owner decided on" were made with the tool as of waaagh#864 (commit 62e2667), where "new settings"
means 2 tokens a core and nothing is given back. The tool now calls the daemon of 2026-12-21 "daemon before" and
its "daemon as it ships" is the one built.

**How.** `crates/waaagh-builds/examples/replay` runs the same builds under each policy on a modeled
machine. The daemon rows run this crate's own `sched` and `history`. The builds come from the live
daemon: 1,624 runs from 15:54 to 23:30 UTC, numbers only (`builds-2026-12-21.csv`), taken from its
history and its log of grants. Neither holds the time a build was asked for, so that is the latest
time the order of the grant ids allows, and a run was paired with its grant by its cores and end time.
"Heavy lanes" are generated: the workload of "Measuring throughput", with CPU times around the largest
recorded builds. Every number is the median of 5 seeds. The simulated daemon starts without history, so
each key counts as 300 or 600 s the first time; the live one has history.

```bash
cargo run --release -p waaagh-builds --example replay              # each policy, six cases
cargo run --release -p waaagh-builds --example replay -- crowd     # 29 agents, each change alone
cargo run --release -p waaagh-builds --example replay -- rank      # overload costs, CPU reads low
cargo run --release -p waaagh-builds --example replay -- sweep     # settings chosen, then checked
cargo run --release -p waaagh-builds --example replay -- options   # the owner's choices, two machines
cargo run --release -p waaagh-builds --example replay -- tune      # each change, six cases
```

**The recorded day itself** (no model): the median build took 2.9 s and the 95th percentile 31.9 s.
144 of the 1,624 waited over 1 s, 74 over 10 s, the longest 617 s, 8,363 s in all, each at least. Grants
held 147,131 core-seconds, of which the daemon saw 13,025 used (9%).

**The policies.** "Fixed slots" is 3 cargo builds of half the cores with unbounded test threads. "Quarter
slots" is the same idea with builds of a quarter of the cores, tests bounded too, and twice the cores in
all. Outside load is 0 here.

| Case | Policy | All done, s | The same if overload costs 30%, s | Ask to done, median / p95, s | Short builds' wait, mean / p95, s | Threads over cores, p95 / max |
|---|---|---|---|---|---|---|
| 16 cores, the recorded day 8 times as dense | no limit | 3,574 | 3,575 | 3.0 / 31.9 | 0.0 / 0.1 | 0.74 / 1.63 |
| | fixed slots | 3,575 | 3,576 | 8.9 / 126 | 21 / 112 | 0.65 / 1.39 |
| | core budget | 7,535 | 7,535 | 709 / 4,139 | 1,251 / 4,128 | 0.46 / 0.91 |
| | daemon as shipped | 11,840 | 11,840 | 328 / 7,775 | 2,321 / 7,631 | 0.19 / 0.94 |
| | quarter slots | 3,576 | 3,576 | 3.3 / 35.4 | 0.4 / 2.0 | 0.53 / 1.17 |
| | daemon, new settings | 3,589 | 3,589 | 3.5 / 37.7 | 0.6 / 2.3 | 0.53 / 1.10 |
| 16 cores, ten heavy lanes | no limit | 701 | 997 | 28 / 73 | 0.1 / 0.1 | 4.56 / 5.69 |
| | fixed slots | 736 | 858 | 33 / 91 | 25 / 80 | 2.25 / 3.00 |
| | core budget | 1,326 | 1,326 | 83 / 282 | 95 / 276 | 0.88 / 1.00 |
| | daemon as shipped | 1,170 | 1,170 | 36 / 456 | 87 / 492 | 1.00 / 1.00 |
| | quarter slots | 785 | 833 | 47 / 91 | 0.9 / 4.0 | 1.81 / 2.00 |
| | daemon, new settings | 797 | 841 | 48 / 87 | 0.2 / 0.8 | 1.75 / 1.94 |
| 4 cores, four heavy lanes | no limit | 966 | 1,495 | 91 / 207 | 0.1 / 0.1 | 4.00 / 4.00 |
| | fixed slots | 975 | 1,196 | 88 / 186 | 5.0 / 30 | 2.50 / 3.00 |
| | core budget | 1,113 | 1,113 | 98 / 196 | 35 / 82 | 1.00 / 1.00 |
| | daemon as shipped | 1,224 | 1,224 | 64 / 244 | 22 / 39 | 1.00 / 1.00 |
| | quarter slots | 1,013 | 1,178 | 106 / 204 | 0.1 / 0.1 | 2.00 / 2.00 |
| | daemon, new settings | 997 | 1,140 | 98 / 221 | 0.0 / 0.1 | 2.00 / 2.00 |

On the recorded day at its own pace every policy finishes within 1% on 16 cores: builds asked for
over 7.6 hours can't end sooner. Only the waits differ.

**Why the shipped daemon is slow.** A grant takes every free core, up to all 16, for builds that mostly
use one or two, and claims them whole for its first 10 s, longer than the median build runs. Then one
start per 2 s lets only about 1.5 builds of 2.9 s overlap, however many cores are free.

**29 agents at once**, the crowd the live daemon had, 16 cores, 4 of them busy outside, overload free,
each change alone:

| Policy | All done, s | Wait, median / p95 / longest, s |
|---|---|---|
| no limit | 1,465 | 0 / 0 / 0 |
| fixed slots | 1,669 | 2 / 84 / 246 |
| core budget | 3,994 | 16 / 394 / 820 |
| daemon as shipped: shortest first, no bound | 4,812 | 7 / 877 / 1,583 |
| passed 3 / 5 / 10 times at most, then first | 5,417 / 4,769 / 5,186 | p95 308 / 264 / 293, median about 130 |
| first after 2 minutes | 5,164 | 127 / 261 / 747 |
| first after 5 minutes | 4,747 | 29 / 337 / 417 |
| first come, first served | 5,153 | 121 / 250 / 334 |
| small builds pass the reserving head | 4,782 | 7 / 876 / 1,409 |
| no lending | 4,790 | 8 / 867 / 1,365 |
| at least 2 cores, not 4 | 4,547 | 7 / 751 / 1,282 |
| starts 0.5 s apart, not 2 | 4,178 | 6 / 582 / 1,025 |
| the whole claim for 3 s, not 10 | 3,800 | 6 / 628 / 1,003 |
| at most 1.5 times the cores the key used before, plus one | 3,502 | 5 / 577 / 833 |

Differences under about 10% in "all done" are within what the seeds vary, so lending, the reserving head
and the bounds on being passed show no gain or loss there. The bounds change who waits.

**The new settings** (`new_settings` in `main.rs`), for `C` cores:

- **Tokens for more than `C`**: `2 × C` in this section's tables; how many is the owner's choice, below.
- **A build gets at most `C/4` cores (at least 2) and at least `C/8` (at least 1)**: 2 to 4 of 16, 1 to 2 of 4.
  The cap is not a daemon setting yet: see "What the daemon needs first".
- **Starts 0.5 s apart**, and the whole claim for 3 s.
- **First in line after 5 minutes.** It changes nothing measurable once the queue is short, but keeps a
  long build from starving when it isn't.

It was picked on seeds 1 to 5 and checked on 6 to 10, overload costing 30% and builds using 1.5 times
the CPU the sample saw. Outside load is 1 and 2 cores of 16, and 0.3 of 4. "Worst" is its mean time
from asking to done over the best policy's of the 42 tried, in the case where that is largest:

| Policy | Worst, seeds 1-5 / 6-10 | 16 cores: 29 agents / 10 heavy lanes, s | 4 cores: 7 agents / 4 heavy lanes, s |
|---|---|---|---|
| no limit | 1.64 / 1.62 | 11 / 80 | 17 / 156 |
| fixed slots | 2.91 / 2.48 | 28 / 56 | 16 / 121 |
| core budget | 10.57 / 8.91 | 102 / 108 | 28 / 110 |
| daemon as shipped | never starts | 158 / 78 | never starts |
| daemon with waaagh#865 | 16.07 / 16.70 | 192 / 80 | 40 / 137 |
| daemon, asked for 2 to 6 cores | 5.44 / 4.79 | 55 / 74 | 51 / 129 |
| measured use (a sketch), at least `C/8`, 0.5 s, 3 s | 2.14 / 2.04 | 21 / 52 | 28 / 130 |
| **daemon, new settings** | **1.17 / 1.19** | 14 / 53 | 16 / 109 |
| the same, tokens for `1.5 × C` | 1.69 / 1.70 | 19 / 53 | 17 / 104 |
| the same, tokens for `C` | 2.79 / 2.86 | 33 / 76 | 26 / 133 |
| the same, but starts 2 s apart | 3.45 / 2.99 | 34 / 54 | 16 / 109 |
| the same, but the whole claim for 10 s | 1.34 / 1.29 | 15 / 53 | 16 / 109 |
| the same, but at least 4 cores (`C/4` on 4 cores) | 1.41 / 1.41 | 16 / 53 | 16 / 109 |
| as shipped, only the tokens doubled | 7.13 / 7.85 | 90 / 51 | 36 / 96 |
| as shipped, only at most `C/4` | 5.18 / 5.18 | 59 / 86 | 51 / 181 |
| quarter slots | 1.27 / 1.23 | 13 / 56 | 14 / 119 |

**On a busy host** that 1.19 is 1.44. The same measure with 12 and 16 threads outside (29 agents), 14 (ten
heavy lanes) and 4 of 4 cores (7 agents); the live readings below had 10.6 of 16 cores busy:

| Policy | Worst, seeds 1-5 / 6-10 | 16 cores: 29 agents, 12 / 16 outside, s | 10 heavy lanes, 14 outside, s | 4 cores: 7 agents, 4 outside, s |
|---|---|---|---|---|
| no limit | 1.19 / 1.22 | 21 / 26 | 136 | 35 |
| fixed slots | 2.07 / 2.11 | 44 / 55 | 119 | 34 |
| daemon as shipped | never starts | 383 / never | never | never |
| daemon with waaagh#865 | 18.87 / 19.78 | 326 / 517 | 1,101 | 124 |
| **daemon, new settings** | **1.47 / 1.44** | 27 / 38 | 122 | 45 |
| the same, tokens for `1.5 × C` | 2.34 / 2.56 | 43 / 67 | 151 | 53 |
| the same, tokens for `C` | 10.98 / 11.98 | 218 / 313 | 525 | 102 |
| quarter slots | 1.32 / 1.52 | 30 / 40 | 118 | 33 |

Here no limit does best and quarter slots about as well as the new settings. The daemon counts outside
load against its tokens and the others don't. Part of their lead is taken from the outside programs: in
the model cores are shared by thread, so more build threads get a larger share, and what the other
programs lose is not counted. For the choice of tokens it means: on a busy host each step down costs
much more than on a quiet one, and tokens for `C` alone leave almost nothing to build with.

Tokens over `C`, the cap and the short gap are needed together. Plain slots are about as fast and much
simpler; the daemon adds memory admission and one queue.

**Tests under half a core.** In the cases of `rank`, with overload free and the storm aside, no test run
had its threads under half a core with the new settings. With overload costing 30% that is no longer so:
see the table of choices.

**If overload costs throughput** (0, 30 or 100% per unit of threads over cores) **or the CPU reading is
low** (by 1.5 or 2 times): "no limit" loses its lead with ten heavy lanes, 722, 1,078 and 2,249 s
against 836, 843 and 956 s for the new settings (at twice the CPU reading). The shipped daemon stays behind
the fixed slots in the agent crowds at every setting; with ten heavy lanes at 100% they are about even.

**Real builds**, 2026-12-22 00:53 to 00:57 UTC, the Mac in use by other agents (1-minute load 5.2 to 6.9):
4 lanes of a small generated workspace, a cold build and one after an edit each, about 3.4 s a build on
at most 2 threads, a budget of 8 cores, each policy twice in turn:

| Policy | All done, s, each round | Simulated, s |
|---|---|---|
| no limit | 13, 13 | 13 |
| fixed slots | 15, 15 | 15 |
| core budget | 33, 33 | 31 |
| daemon as shipped | 27, 27 | 27 |
| quarter slots | 13, 13 | 13 |
| daemon, new settings | 13, 13 | 13 |

So the model gets the waiting right for short, narrow builds. This run can't say anything about
overload: at most 8 threads ran on 16 cores, and the daemons were told the host was otherwise idle.
It also measured the sampler: the daemon recorded 3.6 CPU seconds for cold builds that used 6.7, and
1.5 for edited ones that used 3.4. It loses a process's last second and every process that starts and
ends between two samples. The missing half reads as outside load, which makes the daemon admit less. (Since waaagh#1014
`used` and `history` have the processes that ended; `E` still counts them as outside load, on purpose: section 4.)

**The live daemon.** 33 readings of `waaagh build queue --json` between 23:39 and 00:12 UTC, most
before 23:48, found 17 builds waiting and 2.2 running on average, holding 8.0 cores, with 10.6 of the 16 busy. The model of 29 agents
has 19 waiting and 1.4 running. Some outside load came from a fault, a storm of forking processes from
about 23:58 to 00:20. From 00:06 the lanes asked for 2 to 6 cores, not 4 to 16:

| UTC | Grants a minute | Wait, p95, at least, s |
|---|---|---|
| 23:20 to 00:06, 4 to 16 cores | 8.1 | 171 |
| 00:06 to 00:20, 2 to 6 cores, the storm | 5.9 | 734 |
| 00:21 to 00:58, 2 to 6 cores | 9.7 | 299 |

The three spells had different builds and different outside load, so this doesn't show what the smaller
requests gained.

**Defects found on the way.** waaagh#865 fixes the first two and ends the endless wait of the third; the rest are
fixed as built:

- On 4 cores a cargo build needs 4, and `free` is `⌊4 − E⌋`, so any outside load at all stops every cargo
  build. On any machine, outside load near `C` stops everything.
- On a machine with 16 GB no cargo build could start: with 12 GB available, the 8 GB floor left 3.8 GB, and a
  build without history asks for 4 GB. waaagh#865 lowers the floor to a quarter of the memory.
- A key without history counts as 300 s (600 for tests) and sorts behind every known one. One build of
  this work waited 1,800 s and was never started.
- The halt at `1.25 × C` couldn't fire: it compared busy cores, which never exceed `C`. It reads the 1-minute
  load now, and is off by default.
- When outside load filled the machine, the daemon said only "16 of 16 cores busy". It names who does now (section 4).
- History had no times and no lane, so this comparison had to infer when a build was asked for.

**What the daemon needed first**, built on 2026-12-22 on top of waaagh#865. With only `--cores 32
--start-gap-ms 500 --young-ms 3000`, a request without a cap got 31 jobs and 31 test threads, and an `--alone` run
32 threads on 16 cores (waaagh#864's review); the scripts pass no cap.

1. **Tokens apart from cores.** `Config` gets `tokens` beside `cpus`, and `budget()` returns it. `serve
   --tokens N` sets it (default `1.2 × C`, at least `C`, at most `2 × C`). `cpus` stays the real count, for estimates
   and the halt. Invariants 1 and 9 are checked against the tokens.
2. **The cap.** A request without `cores_max` gets `max(2, ⌊C / 4⌋)`, never over `C`. A caller's own
   `cores_max` still counts, up to `C`. The default `cores_min` is `max(1, ⌊C / 8⌋)`, where
   waaagh#865 has a quarter, at most 4.
3. **Alone runs get real cores.** A `--alone` grant takes every token, so nothing starts beside it, but its
   FIFO holds `C − 1` bytes and its environment says `C`. It still waits for outside load under one core.
4. **A warning, and a halt that can fire** (section 4, "A crowded host"). The halt is off by default because it buys
   little: with a storm of 48 threads on 16 cores that never ends, tokens for `2 × C` and the halt at `2.5 × C`, builds take
   1,449 s from asking to done, not 177, and the most threads a core fall from 4.0 to 3.25, 3 of them the storm's.
5. **A memory floor for small machines:** `min(8 GB, a quarter of the memory)`, in waaagh#865.

**What the owner decided on** (section 8, 2026-12-22): how many cores to promise. More than `C` breaks invariant 1, "tokens in use plus
outside load stay within `C`" (section 8, 2026-12-21). Each option is with the changes above and idle cores given back (`replay options`), on seeds 6 to
10, overload costing 30% (assumed) and builds using 1.5 times the CPU the sample saw. "Busy" is 12 of 16
or 3 of 4 cores used outside. The second machine has 12 of its 16 GB available:

16 cores, 128 GB, seconds from asking to done. "Storm" is 48 threads outside:

| Option | Agents / busy / heavy lanes | Storm | Test runs under half a core, agents / busy / heavy | Peak MB |
|---|---|---|---|---|
| the scripts' old fixed slots | 28 / 44 / 53 | 233 | 1 / 15 / 92% | 9,000 |
| waaagh#865 alone | 192 / 323 / 78 | 2,096 | 0 / 0 / 0% | 7,900 |
| tokens for `C` | 30 / 203 / 73 | 2,096 | 0 / 0 / 0% | 12,800 |
| **tokens for `1.2 × C`, as built** | 25 / 83 / 57 | 1,161 | 0 / 0 / 0% | 14,700 |
| tokens for `1.5 × C` | 17 / 41 / 51 | 373 | 0 / 0 / 0% | 15,400 |
| tokens for `2 × C` | 13 / 26 / 50 | 171 | 0 / 14 / 62% | 19,750 |
| plain slots, 8 of 4 cores | 13 / 30 / 51 | 154 | 0 / 56 / 68% | 18,800 |

4 cores, 16 GB; the storm is 12 threads:

| Option | Agents / busy / heavy lanes | Storm | Test runs under half a core, agents / busy / heavy | Peak MB |
|---|---|---|---|---|
| the scripts' old fixed slots | 16 / 28 / 121 | 121 | 31 / 72 / 100% | 9,000 |
| waaagh#865 alone | 43 / 78 / 140 | 527 | 0 / 0 / 0% | 5,700 |
| tokens for `C` | 43 / 78 / 164 | 527 | 0 / 0 / 0% | 5,700 |
| **tokens for `1.2 × C`, as built** (5) | 34 / 78 / 154 | 502 | 0 / 0 / 0% | 5,700 |
| tokens for `1.5 × C` | 30 / 61 / 145 | 341 | 0 / 0 / 0% | 5,700 |
| tokens for `2 × C` | 29 / 44 / 145 | 257 | 0 / 34 / 0% | 5,700 |
| plain slots, 4 of 2 cores | 14 / 26 / 119 | 103 | 28 / 68 / 81% | 12,000 |

**Against the old fixed slots**, 1.2 tokens a core is a little faster with the agents on 16 cores (25 s against 28),
slower with heavy lanes (57 against 53) and takes almost twice as long on a busy host (83 against 44). **On 4 cores the
fixed slots are faster in every case**, at every number of tokens. What the daemon buys is test runs that
aren't squeezed, and memory: neither kind of slots checks it, and on the small machine the plain slots fill all 12 GB, for which
the model doesn't slow them down. In a storm fewer tokens cost the most: outside load above the cores nearly stops the
daemon at 1.2 (1,161 s against 233).

By the measure of the sweep above, the worst case over the best policy's, as built is 2.18 on a quiet host and 7.79
on a busy one (seeds 6 to 10; the busy one is 29 agents beside 16 busy threads, 204 s), against 2.48 and 2.11 for the
fixed slots.

When the owner chose, 1.5 tokens a core stood at 19 / 45 / 51 s, before idle cores were given back; 1.2 costs up to twice as
much waiting on a busy host.

Giving idle cores back (`replay giveback`, seeds 6 to 10, the same assumptions), mean seconds from asking to done, cores
kept / given back after 30 s. The second recording is the 1,652 builds after the first, with many idle scripts:

| Case | 1.0 tokens a core | 1.2 | 1.5 |
|---|---|---|---|
| 16 cores, 29 agents, first recording | 33 / 30 | 25 / 25 | 19 / 17 |
| 16 cores, 29 agents, second recording | 142 / 124 | 107 / 100 | 85 / 77 |
| the same, 8 cores busy outside | 299 / 272 | 204 / 185 | 137 / 124 |
| 16 cores, 10 agents, second recording | 58 / 49 | 48 / 42 | 43 / 40 |
| 16 cores, ten heavy lanes | 73 / 73 | 57 / 57 | 51 / 51 |
| 4 cores, 7 agents, second recording | 137 / 139 | 121 / 117 | 102 / 98 |
| 4 cores, four heavy lanes | 164 / 164 | 154 / 154 | 145 / 145 |

It is worth 3 to 13% at 1.2 where scripts hold idle cores, and nothing elsewhere. Promising more is worth more. No
test run fell under half a core in any of these. At 1.2, giving back after 10 s or 60 s differs by at most 4 s on 16 cores, and starts 1 s apart
with a whole claim for 5 s, as the live daemon ran on 2026-12-22, cost up to 5 s.

**What remains unproven:**

- Throughput under real overload. The cost of overload is assumed, not measured, and memory pressure
  slows nothing in the model.
- Waits on a light day. On the recorded day at its own pace the model has short builds wait 49 s on
  average under the shipped daemon, where the log shows about 5 s for all builds. The replay asks at
  fixed times, while an agent that waits asks later. The crowd and the heavy lanes don't have that fault.
- Small memory. Except in the table of choices, the modeled 4-core machine has 28 GB available.
- Other tools than cargo, timing runs (`--alone`) and shared target folders are not in the workloads.

The run that would settle the first, on this Mac with nothing else on it, is one command, about an hour
(20 minutes a round by the simulation):

```bash
cargo build --release && cargo build --release -p waaagh-builds --example replay &&
  target/release/examples/replay real --waaagh target/release/waaagh \
    --scripts skills/orchestrate/scripts --dir /tmp/replay --cores 16 --lanes 10 --wide 16 --edits 2 --rounds 3 --heft 100
```

## 8. The owner's decisions

### 2026-12-20

- **Q1, who starts the daemon:** a launchd agent the plugin installs, with a `Sockets` entry, started on
  the first connect ("launchd on first use").
- **Q2, the `unsafe` boundary:** a small crate of our own on `libc` (replaced on 2026-12-21, below). The owner also wants parts of
  spectra split into small crates and repositories that tools compose; this process-reading crate is
  a natural first one. How to split is a separate proposal, not settled here.
- **Q3, lending:** build it now, not after a threshold ("Build it now"). Milestone 2 still records
  the idle core-seconds while builds wait, so the gain is known.
- **Q4, builds that share a cache:** overlap them; measure sccache in the throughput run.
- **Q5, the disk floor:** 100 GB or 5%, whichever is larger.
- **Q6, pruning inside an active lane's target:** never, until measured.
- **Q7, priorities:** any lane may ask for them; the tick's report shows who did.

### 2026-12-21

- **An alone grant waits for a quiet host:** a `--alone` (timing) grant takes every token and waits
  until outside load is under one core, up to its wait limit. (Its second half, that tokens in use plus
  outside load stay within `C` for every grant, is replaced on 2026-12-22, below.)
- **The sampler never stops:** it runs at 1 Hz whenever the daemon is up, idle included, so the
  10 s load window is waited for only after a restart (sections 4 and 5).
- **System calls and host load:** the daemon uses `rustix` for `mkfifo` (replaced below), `killpg`, `statvfs` and `flock`, and
  `kae-spectra-host`, a new repository (tinkworks/kae-spectra-host) for the host's CPU load on
  macOS and Linux; the process table stays on
  `kae-spectra-proc` (section 1). `waaagh-builds` assumes neither: it takes busy cores and free disk
  as numbers in an `Observation`.
- **Milestone 1's system calls** (waaagh#821): the FIFO is made by a crate's one `unsafe` call,
  `kae-spectra-sys`'s, not `/usr/bin/mkfifo`; available memory comes from `kae-spectra-host`
  (live sysctls on macOS, `/proc/meminfo` on Linux; a count that fails makes it unknown, not zero,
  and the daemon admits on CPU alone); launchd socket activation on first use goes through
  `kae-spectra-sys`'s `launch_activate_socket`.
- **`spectra load` and the daemon:** lanes ask the build daemon only; `host-load.sh` skips `spectra
  load` while `ORCHESTRATE_BUILD_DAEMON=1` and the daemon is up, and falls back otherwise. `spectra
  load` stays for people and hosts without the daemon.
- **`p50_wall_at_C` without a run at `C`:** the median wall time of all the key's runs stands
  (section 4, History).

### 2026-12-22

- **How many cores to promise: 1.2 times the machine's.** The owner first took 1.5 ("Milestone 0 as measured" has what
  each costs), then 1.2 on the same day. Tokens in use plus outside load stay within `1.2 × C`, not `C`, for every
  grant. With it: a build that names no maximum gets at most a quarter of the cores (at least 2), an alone run gets
  the real cores, builds start 0.5 s apart, and a crowded host is warned about, with the halt off by default. The
  owner wants the measured numbers beside the simulated ones: `queue` and `events.jsonl` show promised, granted and
  used cores.

### To confirm

Chosen in waaagh#871 and #877, not by the owner:

- **A drain for memory lasts 5 minutes, then pauses for 5, then 10 and 10, and so on**, and lets in what the waiter fits beside.
  Without pauses a build that runs for hours could stop most others that long; with a limit and no second drain, a
  large build could wait for ever.
- **An outlier is over 4 times the next largest, after 3 later runs, and then counts for twice that.** More caution (5 runs)
  keeps a wrong record longer; less makes it likelier that a build that is rarely large
  starts with too little reserved, which this doesn't rule out either.
- **A new script is judged by its shell's other runs** (nine in ten of them), not by the default alone. With two of the last 20 at
  40,000 MB it gets the default, 2,048 MB; with three, 48,000.
- **A lower bound ages only by runs that were read in full** (waaagh#877), so one that is far too large stays until such runs
  come or it is forgotten. The other choice, letting 20 later lower bounds push it out, could reserve less than is
  known to be needed.
- **A run that no sample saw says nothing of memory** (waaagh#877), so a command that always ends within a second reserves the
  default instead of 0 MB. The other choice, a small amount for such keys, starts more beside a full
  host, and too little is reserved the day the command has work to do.
- **`forget` is no MCP tool**: like `run`, it is left to the shell.

From before:

- **1.2 × `C` goes to the nearest whole core: 5 on 4 cores** (4.8). The rounding is ours, not the owner's number. The
  other choice, rounding down to 4, took 139 s against 117 with 7 agents and 164 against 154 with four heavy lanes, in
  simulation (`replay giveback`), and no test run fell under half a core with either. On 16 cores both give 19.
- **An overdue build starts beside any outside load** (section 4), with one core at least and no other
  grant. With `1.2 × C` tokens, outside load, `C` at most, always leaves some on 3 cores or more, so this matters on
  smaller hosts and with `--tokens` at `C`; there it passes the promise by at most one core, so that no build
  waits for ever on programs the daemon doesn't schedule. An alone grant has no such exception. The other
  choice: such a build waits until its `--wait` ends (75).

## Appendix: the sample probe

The program behind the cost in section 4 (macOS; `cc -O2 -o sample sample.c && ./sample 200`). It
reads the task times without converting them, since it only keeps them alive in `sink`:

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
