#!/usr/bin/env bats
# The cargo core budget (owner, 2026-12-20): tokens, test threads, staggered and load-gated starts,
# lower priority, and trial-slot.sh --alone taking every core.
# Run: bats cargo-cores.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_SLOT_DIR="$BATS_TEST_TMPDIR/slots" SLOT_POLL=0.05 ORCHESTRATE_BUILD_ROOT="$BATS_TEST_TMPDIR/build"
  unset ORCHESTRATE_GATE_ENV ORCHESTRATE_BUILD_DIRS ORCHESTRATE_LANE_ID CARGO_BUILD_JOBS HEAVY_BUILD_CARGO_JOBS \
    NEXTEST_TEST_THREADS RUST_TEST_THREADS ORCHESTRATE_CARGO_MAX_LOAD ORCHESTRATE_CARGO_MIN_JOBS ORCHESTRATE_CARGO_NICE \
    ORCHESTRATE_SLOT_HELD ORCHESTRATE_SLOT_HOLDER ORCHESTRATE_SLOT_START ORCHESTRATE_TRIAL_HELD \
    ORCHESTRATE_TRIAL_HOLDER ORCHESTRATE_TRIAL_START ORCHESTRATE_TRIAL_JOBS ORCHESTRATE_TRIAL_IN ORCHESTRATE_TRIAL_SETTLE \
    ORCHESTRATE_BUILD_DAEMON WAAAGH_BUILD_GRANT
  export ORCHESTRATE_CARGO_CORES=16 ORCHESTRATE_CARGO_STAGGER=0
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "jobs=${CARGO_BUILD_JOBS:-}|nextest=${NEXTEST_TEST_THREADS:-}|rust=${RUST_TEST_THREADS:-}|nice=$(ps -o nice= -p $$ | tr -d " ")|$*"\n' >"$BATS_TEST_TMPDIR/bin/cargo"
  # sysctl: hw.ncpu 16, the load from LOAD_STUB.
  printf '#!/bin/sh\ncase "$2" in hw.ncpu) echo 16 ;; vm.loadavg) echo "{ ${LOAD_STUB:-1.00} 1.00 1.00 }" ;; *) exit 1 ;; esac\n' >"$BATS_TEST_TMPDIR/bin/sysctl"
  chmod +x "$BATS_TEST_TMPDIR/bin/cargo" "$BATS_TEST_TMPDIR/bin/sysctl"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  holder_pid="" bg_pids=()
  base_nice=$(ps -o nice= -p $$ | tr -d ' ')
}
# The test's own sleepers and wrappers, by their recorded PIDs.
teardown() {
  if [[ -n "$holder_pid" ]]; then kill "$holder_pid" || true; fi
  local p
  for p in ${bg_pids[@]+"${bg_pids[@]}"}; do kill "$p" 2>/dev/null || true; done
}
# nice_plus N: the niceness of a command run at N above this test's own (the suite may run under nice).
nice_plus() { local n=$((base_nice + $1)); ((n <= 19)) || n=19; echo "$n"; }
# wait_for FILE: until FILE exists, at most 20 s (the event, with wall time only as a cap).
wait_for() { local _; for _ in $(seq 1 400); do [[ -e "$1" ]] && return 0; sleep 0.05; done; return 1; }
# log_cargo: a cargo stub that appends "<epoch> start|end <args>" to $CARGO_LOG, sleeping CARGO_SLEEP between.
log_cargo() {
  printf '#!/bin/sh
echo "$(date +%%s) start $*" >>"$CARGO_LOG"
sleep ${CARGO_SLEEP:-0}
echo "$(date +%%s) end $*" >>"$CARGO_LOG"
' >"$BATS_TEST_TMPDIR/bin/cargo"
  export CARGO_LOG="$BATS_TEST_TMPDIR/cargo.log"
}

# hold N: a live process of this test holds N cargo cores (slots 1..N).
hold() {
  sleep 60 &
  holder_pid=$!
  local i d start
  start=$(ps -o lstart= -p "$holder_pid" | sed 's/^ *//; s/ *$//; s/  */ /g')
  for ((i = 1; i <= $1; i++)); do
    d="$ORCHESTRATE_SLOT_DIR/cargo/slot-$i"
    mkdir -p "$d"
    printf '%s\n%s\n%s\n' "$holder_pid" "$start" other-lane >"$d/holder"
  done
}
release_hold() { kill "$holder_pid"; holder_pid=""; }
cores_held() { find "$ORCHESTRATE_SLOT_DIR/cargo" -name holder 2>/dev/null | wc -l | tr -d ' '; }

@test "a build on a quiet host takes the cores it wants; test threads follow; it runs under nice 5" {
  run "$SCRIPTS/gate-slot.sh" -- cargo nextest run
  [ "$status" -eq 0 ]
  [[ "$output" == *"jobs=8|nextest=8|rust=8|nice=$(nice_plus 5)|nextest run" ]]
  [ "$(cores_held)" -eq 0 ]
  CARGO_BUILD_JOBS=16 run "$SCRIPTS/gate-slot.sh" -- cargo test
  [[ "$output" == *"jobs=16|nextest=16|rust=16|"* ]]
  CARGO_BUILD_JOBS=40 run "$SCRIPTS/gate-slot.sh" -- cargo test
  [[ "$output" == *"jobs=16|"* ]]
}

@test "beside other builds it takes what is free, never under the minimum, never more jobs than cores" {
  hold 10
  run "$SCRIPTS/gate-slot.sh" -- cargo build
  [ "$status" -eq 0 ]
  [[ "$output" == *"jobs=6|nextest=6|rust=6|"* ]]
  release_hold
  hold 13
  run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 75 ]
  [[ "$output" == *"13 of 16 cargo cores busy, this build needs 4"* ]]
  ORCHESTRATE_CARGO_MIN_JOBS=2 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 0 ]
  [[ "$output" == *"jobs=3|"* ]]
  [ "$(cores_held)" -eq 13 ]
}

@test "a lower test-thread count the caller set is kept; a higher one is cut to the cores taken" {
  NEXTEST_TEST_THREADS=2 RUST_TEST_THREADS=99 run "$SCRIPTS/gate-slot.sh" -- cargo test
  [[ "$output" == *"jobs=8|nextest=2|rust=8|"* ]]
}

@test "starts are staggered while another build runs, and wait on a high load; a quiet host starts at once" {
  hold 2
  date +%s >"$ORCHESTRATE_SLOT_DIR/cargo/last-start"
  ORCHESTRATE_CARGO_STAGGER=600 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 75 ]
  [[ "$output" == *"staggered: a cargo build started"* ]]
  LOAD_STUB=30.5 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 75 ]
  [[ "$output" == *"1-minute load 30.5 is at or over 20.00"* ]]
  LOAD_STUB=19.9 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 0 ]
  release_hold
  # Nothing else running: no stagger, no load gate.
  date +%s >"$ORCHESTRATE_SLOT_DIR/cargo/last-start"
  LOAD_STUB=99 ORCHESTRATE_CARGO_STAGGER=600 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 0 ]
}

@test "ORCHESTRATE_CARGO_NICE=0 runs at normal priority; a gated cargo inside a cargo build takes no cores" {
  ORCHESTRATE_CARGO_NICE=0 run "$SCRIPTS/gate-slot.sh" -- cargo build
  [[ "$output" == *"nice=$base_nice|"* ]]
  run "$SCRIPTS/gate-slot.sh" --wait 1 -- "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo test
  [ "$status" -eq 0 ]
  [[ "$output" == *"already inside a heavy slot"* ]]
  [[ "$output" == *"jobs=8|"* ]]
}

@test "trial-slot.sh --alone waits for running builds and holds every core while it runs" {
  export ORCHESTRATE_TRIAL_LOCK="$BATS_TEST_TMPDIR/trial.lock" ORCHESTRATE_TRIAL_MAX_LOAD=999
  hold 1
  run "$SCRIPTS/trial-slot.sh" --wait 1 --alone -- true
  [ "$status" -eq 75 ]
  [[ "$output" == *"cargo builds still running"* ]]
  release_hold
  run "$SCRIPTS/trial-slot.sh" --wait 5 --alone -- sh -c "find '$ORCHESTRATE_SLOT_DIR/cargo' -name holder | wc -l"
  [ "$status" -eq 0 ]
  [[ "$output" == *16* ]]
  [ "$(cores_held)" -eq 0 ]
}

@test "a CARGO_BUILD_JOBS that is not a positive number (-1, 0, default) counts as unset" {
  for j in -1 0 default; do
    CARGO_BUILD_JOBS=$j run "$SCRIPTS/gate-slot.sh" -- cargo build
    [ "$status" -eq 0 ] || { echo "CARGO_BUILD_JOBS=$j: $output"; false; }
    [[ "$output" == *"jobs=8|nextest=8|rust=8|"* ]] || { echo "CARGO_BUILD_JOBS=$j: $output"; false; }
  done
  # Nested in a cargo build, the same rule.
  CARGO_BUILD_JOBS=4 run "$SCRIPTS/gate-slot.sh" -- env CARGO_BUILD_JOBS=-1 "$SCRIPTS/gate-slot.sh" -- cargo test
  [ "$status" -eq 0 ]
  [[ "$output" == *"jobs=8|"* ]]
}

@test "regression (review r2): waiters behind one stagger start it apart, never together" {
  log_cargo
  hold 2
  date +%s >"$ORCHESTRATE_SLOT_DIR/cargo/last-start"
  export ORCHESTRATE_CARGO_STAGGER=2 ORCHESTRATE_CARGO_MAX_LOAD=999 CARGO_BUILD_JOBS=4 SLOT_POLL=0.05
  local i p
  for i in 1 2 3; do "$SCRIPTS/heavy-build-slot.sh" --wait 30 -- cargo build "$i" 2>/dev/null & bg_pids+=($!); done
  for p in "${bg_pids[@]}"; do wait "$p"; done
  bg_pids=()
  starts=$(awk '$2 == "start" { print $1 }' "$CARGO_LOG" | sort -n | tr '\n' ' ')
  # Integer seconds: a 2 s stagger is at least 1 s between stamps.
  run awk -v s="$starts" 'BEGIN { n = split(s, t, " "); if (n != 3) exit 1; for (i = 2; i <= n; i++) if (t[i] - t[i - 1] < 1) exit 1 }'
  [ "$status" -eq 0 ] || { echo "starts: $starts"; cat "$CARGO_LOG"; false; }
}

@test "regression (review r3): no build takes cores while trial-slot.sh --alone waits; the trial runs next" {
  log_cargo
  export ORCHESTRATE_CARGO_CORES=8 CARGO_BUILD_JOBS=4 ORCHESTRATE_CARGO_MAX_LOAD=999
  export ORCHESTRATE_TRIAL_LOCK="$BATS_TEST_TMPDIR/trial.lock" ORCHESTRATE_TRIAL_MAX_LOAD=999
  : >"$CARGO_LOG"
  CARGO_SLEEP=2 "$SCRIPTS/heavy-build-slot.sh" --wait 30 -- cargo build A 2>/dev/null & bg_pids+=($!)
  local _
  for _ in $(seq 1 400); do grep -q "start build A" "$CARGO_LOG" && break; sleep 0.05; done
  # The trial polls slowly and the later build fast: without the drain mark, the build wins A's cores.
  SLOT_POLL=1 "$SCRIPTS/trial-slot.sh" --wait 30 --alone -- sh -c 'echo "$(date +%s) trial" >>"$CARGO_LOG"' 2>"$BATS_TEST_TMPDIR/trial.err" & bg_pids+=($!)
  wait_for "$ORCHESTRATE_SLOT_DIR/cargo-drain/slot-1/holder"
  SLOT_POLL=0.05 "$SCRIPTS/heavy-build-slot.sh" --wait 30 -- cargo build B 2>"$BATS_TEST_TMPDIR/b.err" & bg_pids+=($!)
  for p in "${bg_pids[@]}"; do wait "$p"; done
  bg_pids=()
  order=$(awk '{ $1 = ""; print }' "$CARGO_LOG" | tr '\n' ',')
  [ "$order" = " start build A, end build A, trial, start build B, end build B," ] || { echo "$order"; false; }
  grep -q "a timing run (trial-slot.sh --alone) is waiting for every cargo core" "$BATS_TEST_TMPDIR/b.err"
  [ ! -e "$ORCHESTRATE_SLOT_DIR/cargo-drain/slot-1" ]
  [ "$(cores_held)" -eq 0 ]
}

@test "regression (review r5): an older copy's cargo build in the heavy slot counts against the budget" {
  # The older copy holds heavy/slot-1 while its cargo runs; its wrapper's command line names cargo.
  sh -c 'while :; do sleep 0.2; done' heavy-build-slot.sh -- cargo build &
  holder_pid=$!
  mkdir -p "$ORCHESTRATE_SLOT_DIR/heavy/slot-1"
  printf '%s\n%s\nheavy-build\n' "$holder_pid" "$(ps -o lstart= -p "$holder_pid" | sed 's/^ *//; s/ *$//; s/  */ /g')" \
    >"$ORCHESTRATE_SLOT_DIR/heavy/slot-1/holder"
  # It counts as the older copy's default, half the CPUs: 8 of 10.
  ORCHESTRATE_CARGO_CORES=10 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 75 ]
  [[ "$output" == *"8 of 10 cargo cores busy (8 for an older copy's cargo build in the heavy slot), this build needs 4"* ]]
  # On 16 it takes the 8 left, staggered and load-gated as beside any build.
  LOAD_STUB=30 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 75 ]
  [[ "$output" == *"1-minute load 30 is at or over 20.00"* ]]
  run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 0 ]
  [[ "$output" == *"jobs=8|"* ]]
  release_hold
  # A heavy holder that is not cargo (Gradle) counts for nothing.
  sh -c 'while :; do sleep 0.2; done' heavy-build-slot.sh -- ./gradlew build &
  holder_pid=$!
  printf '%s\n%s\nheavy-build\n' "$holder_pid" "$(ps -o lstart= -p "$holder_pid" | sed 's/^ *//; s/ *$//; s/  */ /g')" \
    >"$ORCHESTRATE_SLOT_DIR/heavy/slot-1/holder"
  CARGO_BUILD_JOBS=16 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 0 ]
  [[ "$output" == *"jobs=16|"* ]]
}

@test "trial-slot.sh: -h prints its header; usage errors exit 2; a plain run takes a slot, then runs at once" {
  export ORCHESTRATE_TRIAL_LOCK="$BATS_TEST_TMPDIR/trial.lock" ORCHESTRATE_TRIAL_MAX_LOAD=999
  run "$SCRIPTS/trial-slot.sh" -h
  [ "$status" -eq 0 ]
  [[ "$output" == "# Run a trial"*"# Exit: "* ]]
  run "$SCRIPTS/trial-slot.sh" --wait x -- true
  [ "$status" -eq 2 ]
  run "$SCRIPTS/trial-slot.sh" true
  [ "$status" -eq 2 ]
  [[ "$output" == "usage: trial-slot.sh"* ]]
  ORCHESTRATE_TRIAL_SLOTS=9 run "$SCRIPTS/trial-slot.sh" -- true
  [ "$status" -eq 2 ]
  ORCHESTRATE_CARGO_CORES=x run "$SCRIPTS/trial-slot.sh" --alone -- true
  [ "$status" -eq 2 ]
  run "$SCRIPTS/trial-slot.sh" --wait 5 -- sh -c 'exit 7'
  [ "$status" -eq 7 ]
  # Every slot held by another trial: no slot within the wait.
  ORCHESTRATE_TRIAL_SLOTS=1 "$SCRIPTS/trial-slot.sh" --wait 30 -- \
    sh -c "touch '$BATS_TEST_TMPDIR/in'; while [ ! -e '$BATS_TEST_TMPDIR/done' ]; do sleep 0.05; done" & bg_pids+=($!)
  wait_for "$BATS_TEST_TMPDIR/in"
  ORCHESTRATE_TRIAL_SLOTS=1 run "$SCRIPTS/trial-slot.sh" --wait 1 -- true
  [ "$status" -eq 75 ]
  [[ "$output" == *"no slot in 1 s"* ]]
  ORCHESTRATE_TRIAL_SLOTS=1 run "$SCRIPTS/trial-slot.sh" --wait 1 --alone -- true
  [ "$status" -eq 75 ]
  # A load at the limit: not started.
  LOAD_STUB=30 ORCHESTRATE_TRIAL_MAX_LOAD=24 run "$SCRIPTS/trial-slot.sh" --wait 0 -- true
  [ "$status" -eq 75 ]
  [[ "$output" == *"load 30 is still at or above 24"* ]]
  touch "$BATS_TEST_TMPDIR/done"
  wait "${bg_pids[0]}"
  bg_pids=()
}

@test "regression (review p3 4): a cargo build inside trial-slot.sh --alone runs at once in the trial's tokens, at the whole budget" {
  export ORCHESTRATE_TRIAL_LOCK="$BATS_TEST_TMPDIR/trial.lock" ORCHESTRATE_TRIAL_MAX_LOAD=999
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/gate-slot.sh" --wait 3 -- cargo bench
  [ "$status" -eq 0 ]
  [[ "$output" == *"already inside a heavy slot; running in it"* ]]
  [[ "$output" == *"jobs=16|nextest=16|rust=16|"* ]]
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/heavy-build-slot.sh" --wait 3 -- cargo build
  [ "$status" -eq 0 ]
  [[ "$output" == *"jobs=16|"* ]]
  [ "$(cores_held)" -eq 0 ]
}

@test "regression (review p3 2): an older copy's cargo build counts as a start for the stagger" {
  sh -c 'while :; do sleep 0.2; done' heavy-build-slot.sh -- cargo build &
  holder_pid=$!
  mkdir -p "$ORCHESTRATE_SLOT_DIR/heavy/slot-1"
  printf '%s\n%s\nheavy-build\n' "$holder_pid" "$(ps -o lstart= -p "$holder_pid" | sed 's/^ *//; s/ *$//; s/  */ /g')" \
    >"$ORCHESTRATE_SLOT_DIR/heavy/slot-1/holder"
  ORCHESTRATE_CARGO_STAGGER=600 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 75 ]
  [[ "$output" == *"staggered: a cargo build started"* ]]
  ORCHESTRATE_CARGO_STAGGER=0 run "$SCRIPTS/gate-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 0 ]
}

@test "regression (review 817-c 2): a gradle build or a plain gate inside trial-slot.sh --alone still waits for the heavy slot, and has no cargo budget" {
  export ORCHESTRATE_TRIAL_LOCK="$BATS_TEST_TMPDIR/trial.lock" ORCHESTRATE_TRIAL_MAX_LOAD=999
  printf '#!/bin/sh\necho "gradle jobs=${CARGO_BUILD_JOBS:-}|rust=${RUST_TEST_THREADS:-}|opts=${GRADLE_OPTS:-}"\n' >"$BATS_TEST_TMPDIR/bin/gradle"
  chmod +x "$BATS_TEST_TMPDIR/bin/gradle"
  # With no other build: a gradle build runs in its own slot, without the trial's budget.
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/gate-slot.sh" --wait 3 -- gradle build
  [ "$status" -eq 0 ]
  [[ "$output" != *"already inside"* ]]
  [[ "$output" == *"gradle jobs=|rust=|opts="*"workers.max="* ]]
  # Another lane's heavy build holds the slot.
  sh -c 'while :; do sleep 0.2; done' heavy-build-slot.sh -- gradle build &
  holder_pid=$!
  mkdir -p "$ORCHESTRATE_SLOT_DIR/heavy/slot-1"
  printf '%s\n%s\nheavy-build\n' "$holder_pid" "$(ps -o lstart= -p "$holder_pid" | sed 's/^ *//; s/ *$//; s/  */ /g')" \
    >"$ORCHESTRATE_SLOT_DIR/heavy/slot-1/holder"
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/gate-slot.sh" --wait 1 -- gradle build
  [ "$status" -eq 75 ]
  [[ "$output" == *"heavy"* ]]
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/heavy-build-slot.sh" --wait 1 -- gradle build
  [ "$status" -eq 75 ]
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/gate-slot.sh" --wait 1 -- true
  [ "$status" -eq 75 ]
  [[ "$output" != *"already inside"* ]]
  [ "$(cores_held)" -eq 0 ]
}

@test "regression (review 817-d 1): a cargo build reached through a plain gate inside trial-slot.sh --alone nests in the trial's tokens" {
  export ORCHESTRATE_TRIAL_LOCK="$BATS_TEST_TMPDIR/trial.lock" ORCHESTRATE_TRIAL_MAX_LOAD=999
  printf '#!/bin/sh\nexec "%s/gate-slot.sh" --wait 3 -- cargo build\n' "$SCRIPTS" >"$BATS_TEST_TMPDIR/bin/make-wrapped"
  chmod +x "$BATS_TEST_TMPDIR/bin/make-wrapped"
  # The outer gate takes its own slot; the cargo build under it runs at once, at the trial's budget.
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/gate-slot.sh" --wait 3 -- make-wrapped
  [ "$status" -eq 0 ]
  [[ "$output" == *"already inside a heavy slot; running in it"* ]]
  [[ "$output" == *"jobs=16|nextest=16|rust=16|"* ]]
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/heavy-build-slot.sh" --wait 3 -- make-wrapped
  [ "$status" -eq 0 ]
  [[ "$output" == *"jobs=16|"* ]]
  [ "$(cores_held)" -eq 0 ]
}

# trial_env: a timing run's settings here: its own lock, and a load limit the stub load is under.
trial_env() { export ORCHESTRATE_TRIAL_LOCK="$BATS_TEST_TMPDIR/trial.lock" ORCHESTRATE_TRIAL_MAX_LOAD=999; }

@test "regression (#820): a build that waits before a second timing run came goes before it" {
  trial_env
  log_cargo
  export ORCHESTRATE_CARGO_CORES=4
  : >"$CARGO_LOG"
  "$SCRIPTS/trial-slot.sh" --wait 60 --alone -- sh -c 'echo "$(date +%s) trial 1" >>"$CARGO_LOG"
    while [ ! -e "$CARGO_LOG.go" ]; do sleep 0.05; done' 2>/dev/null & bg_pids+=($!)
  for _ in $(seq 1 400); do grep -q "trial 1" "$CARGO_LOG" && break; sleep 0.05; done
  # The build polls slowly and the trials fast, as at the defaults (2 s and 0.2 s), so by poll alone it loses.
  SLOT_POLL=4 "$SCRIPTS/heavy-build-slot.sh" --wait 60 -- cargo build 2>/dev/null & bg_pids+=($!)
  for _ in $(seq 1 400); do [ -n "$(ls "$ORCHESTRATE_SLOT_DIR/cargo-wait" 2>/dev/null)" ] && break; sleep 0.05; done
  sleep 1.1 # the order is by whole seconds
  "$SCRIPTS/trial-slot.sh" --wait 60 --alone -- sh -c 'echo "$(date +%s) trial 2" >>"$CARGO_LOG"' 2>/dev/null & bg_pids+=($!)
  sleep 1 # the second trial is at the lock
  touch "$CARGO_LOG.go"
  for p in "${bg_pids[@]}"; do wait "$p"; done
  bg_pids=()
  order=$(awk '{ $1 = ""; print }' "$CARGO_LOG" | tr '\n' ',')
  [ "$order" = " trial 1, start build, end build, trial 2," ] || { echo "$order"; false; }
  [ -z "$(ls "$ORCHESTRATE_SLOT_DIR/cargo-wait")" ]
}

@test "a build that was killed while it waited does not hold a timing run back" {
  trial_env
  mkdir -p "$ORCHESTRATE_SLOT_DIR/cargo-wait"
  sleep 60 & dead=$!
  kill "$dead"; wait "$dead" || true
  printf 'Mon Jan 1 00:00:00 2001\n1\n' >"$ORCHESTRATE_SLOT_DIR/cargo-wait/$dead"
  # Its PID now another process's: the start time differs.
  printf 'Mon Jan 1 00:00:00 2001\n1\n' >"$ORCHESTRATE_SLOT_DIR/cargo-wait/$$"
  run "$SCRIPTS/trial-slot.sh" --wait 5 --alone -- echo ran
  [ "$status" -eq 0 ]
  [ "$output" = ran ]
  [ -z "$(ls "$ORCHESTRATE_SLOT_DIR/cargo-wait")" ]
}

@test "regression (#820): a trial inside a trial runs in place; --alone inside one that shares the host, or a cargo build, is refused at once" {
  trial_env
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"already inside a timing run; running in it"*ran ]]
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/trial-slot.sh" --wait 3 -- echo ran
  [ "$status" -eq 0 ]
  ORCHESTRATE_TRIAL_SLOTS=1 run "$SCRIPTS/trial-slot.sh" --wait 3 -- "$SCRIPTS/trial-slot.sh" --wait 3 -- echo ran
  [ "$status" -eq 0 ]
  [[ "$output" == *"already inside a trial; running in it"*ran ]]
  run "$SCRIPTS/trial-slot.sh" --wait 3 -- "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- echo ran
  [ "$status" -eq 2 ]
  [[ "$output" == *"can never start"* ]]
  printf '#!/bin/sh\nexec "%s/trial-slot.sh" --wait 3 --alone -- echo ran\n' "$SCRIPTS" >"$BATS_TEST_TMPDIR/bin/cargo"
  run "$SCRIPTS/gate-slot.sh" -- cargo bench
  [ "$status" -eq 2 ]
  [[ "$output" == *"inside a cargo build can never start"* ]]
}

@test "regression (#820): inside a timing run a build without ORCHESTRATE_TRIAL_JOBS runs at the default jobs" {
  trial_env
  for j in "" 0 x; do
    run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- env ORCHESTRATE_SLOT_HELD= ORCHESTRATE_TRIAL_JOBS="$j" "$SCRIPTS/heavy-build-slot.sh" --wait 1 -- cargo build
    [ "$status" -eq 0 ] || { echo "jobs '$j': $output"; false; }
    [[ "$output" == *"jobs=8|nextest=8|rust=8|"* ]] || { echo "jobs '$j': $output"; false; }
  done
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- env -u ORCHESTRATE_SLOT_HELD -u ORCHESTRATE_TRIAL_JOBS "$SCRIPTS/heavy-build-slot.sh" --wait 1 -- cargo build
  [ "$status" -eq 0 ]
  [[ "$output" != *"unbound variable"* ]]
}

@test "regression (#820): a timing run exports no budget; a lower CARGO_BUILD_JOBS inside it is kept through a gate" {
  trial_env
  # A daemon started in a timing run outlives it with this environment.
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- sh -c 'echo "[${CARGO_BUILD_JOBS:-}${NEXTEST_TEST_THREADS:-}${RUST_TEST_THREADS:-}]"'
  [ "$output" = "[]" ]
  "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- env >"$BATS_TEST_TMPDIR/env"
  run env ORCHESTRATE_TRIAL_JOBS=16 "$(grep '^ORCHESTRATE_TRIAL_HELD=' "$BATS_TEST_TMPDIR/env")" "$(grep '^ORCHESTRATE_TRIAL_HOLDER=' "$BATS_TEST_TMPDIR/env")" \
    "$SCRIPTS/heavy-build-slot.sh" -- cargo build
  [[ "$output" == "jobs=8|"* ]]
  printf '#!/bin/sh\nexec "%s/gate-slot.sh" --wait 3 -- cargo build\n' "$SCRIPTS" >"$BATS_TEST_TMPDIR/bin/make-wrapped"
  chmod +x "$BATS_TEST_TMPDIR/bin/make-wrapped"
  run "$SCRIPTS/trial-slot.sh" --wait 3 --alone -- "$SCRIPTS/gate-slot.sh" --wait 3 -- env CARGO_BUILD_JOBS=4 make-wrapped
  [ "$status" -eq 0 ]
  [[ "$output" == *"jobs=4|nextest=4|rust=4|"* ]]
}

@test "regression (#820): a marker does not match a later holder with the same PID and slot" {
  hold 1
  export ORCHESTRATE_TRIAL_HELD="$ORCHESTRATE_SLOT_DIR/cargo/slot-1" ORCHESTRATE_TRIAL_HOLDER=$holder_pid
  export ORCHESTRATE_SLOT_HELD=$ORCHESTRATE_TRIAL_HELD ORCHESTRATE_SLOT_HOLDER=$holder_pid
  source "$SCRIPTS/_slots.sh"
  now="$holder_pid $(LC_ALL=C TZ=UTC0 ps -o lstart= -p "$holder_pid" | sed 's/^ *//; s/ *$//; s/  */ /g')"
  printf '%s\n' "${now#* }" >>"$ORCHESTRATE_TRIAL_HELD/holder"
  ORCHESTRATE_TRIAL_START=$now ORCHESTRATE_SLOT_START=$now
  trial_held
  [ "$(slot_held)" = cargo ]
  ORCHESTRATE_TRIAL_START="$holder_pid Mon Jan 1 00:00:00 2001" ORCHESTRATE_SLOT_START="$holder_pid Mon Jan 1 00:00:00 2001"
  run trial_held
  [ "$status" -eq 1 ]
  run slot_held
  [ "$status" -eq 1 ]
  # Another PID's start time is an older wrapper's: it says nothing about this marker.
  ORCHESTRATE_TRIAL_START="1 Mon Jan 1 00:00:00 2001"
  trial_held
}

@test "regression (#820): a timing run gives the cores back when the load stays high, and starts when it has fallen" {
  trial_env
  export ORCHESTRATE_TRIAL_MAX_LOAD=24 ORCHESTRATE_TRIAL_SETTLE=1
  # The load is LOAD_STUB's until $T/calm is there.
  printf '#!/bin/sh\ncase "$2" in hw.ncpu) echo 16 ;; vm.loadavg) [ -e "%s/calm" ] && echo "{ 1.00 }" || echo "{ 30.00 }" ;; esac\n' "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/bin/sysctl"
  "$SCRIPTS/trial-slot.sh" --wait 60 --alone -- touch "$BATS_TEST_TMPDIR/ran" 2>"$BATS_TEST_TMPDIR/err" & bg_pids+=($!)
  for _ in $(seq 1 400); do grep -q "giving the cores back" "$BATS_TEST_TMPDIR/err" && break; sleep 0.05; done
  run "$SCRIPTS/heavy-build-slot.sh" --wait 5 -- cargo build
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/ran" ]
  touch "$BATS_TEST_TMPDIR/calm"
  wait "${bg_pids[0]}"
  bg_pids=()
  [ -e "$BATS_TEST_TMPDIR/ran" ]
  # One wait covers the slots and the load.
  rm "$BATS_TEST_TMPDIR/calm"
  run "$SCRIPTS/trial-slot.sh" --wait 0 --alone -- true
  [ "$status" -eq 75 ]
  [[ "$output" == *"load 30.00 is still at or above 24; not started"* ]]
  [ "$(cores_held)" -eq 0 ]
}

@test "regression (#820): a timing run takes its slots when the caller left descriptors 10 to 18 open" {
  trial_env
  # Stock bash 3.2 (CI's $BASH32, macOS's /bin/bash) kept the caller's file on them, and locked that.
  for b in bash "${BASH32:-/bin/bash}"; do
    run "$b" "$SCRIPTS/trial-slot.sh" --wait 5 --alone -- perl -MFcntl=:flock -e '
      for my $n ("", ".2", ".3", ".4") { open(my $f, ">>", "$ENV{ORCHESTRATE_TRIAL_LOCK}$n") or die; print flock($f, LOCK_EX | LOCK_NB) ? "free " : "held " }' \
      10</dev/null 11</dev/null 12</dev/null 13</dev/null 14</dev/null 15</dev/null 16</dev/null 17</dev/null 18</dev/null
    [ "$status" -eq 0 ] || { echo "$b: exit $status: $output"; false; }
    [ "$output" = "held held held held " ] || { echo "$b: $output"; false; }
  done
}

@test "regression (#820): a plain gate inside a cargo build keeps the build's jobs for the cargo below it" {
  printf '#!/bin/sh\ncase "$1" in build) exec "%s/gate-slot.sh" --wait 3 -- make-plain ;; *) echo "inner=${CARGO_BUILD_JOBS:-}" ;; esac\n' "$SCRIPTS" >"$BATS_TEST_TMPDIR/bin/cargo"
  printf '#!/bin/sh\nexec cargo inner\n' >"$BATS_TEST_TMPDIR/bin/make-plain"
  chmod +x "$BATS_TEST_TMPDIR/bin/make-plain"
  CARGO_BUILD_JOBS=5 run "$SCRIPTS/gate-slot.sh" -- cargo build
  [ "$status" -eq 0 ]
  [ "$output" = "inner=5" ]
}

@test "regression (#820): a heavy holder with cargo only in a label or a path is not a cargo build" {
  source "$SCRIPTS/_slots.sh"
  eval "$(sed -n '/^old_cargo_cores() {/,/^}/p' "$SCRIPTS/heavy-build-slot.sh")"
  cpus=16 budget=16
  slot_live() { return 0; }
  while IFS='|' read -r want args; do
    ps() { echo "$args"; }
    [ "$(old_cargo_cores)" -eq "$want" ] || { echo "$args: $(old_cargo_cores), not $want"; false; }
  done <<'EOF_ROWS'
8|bash /x/heavy-build-slot.sh -- cargo build
8|bash /x/heavy-build-slot.sh --label a -- env X=1 nice -n 5 /y/cargo +nightly test
8|bash /x/heavy-build-slot.sh -- sh -c cargo test
8|bash /x/heavy-build-slot.sh -- timeout 600 cargo test
0|bash /x/heavy-build-slot.sh --label cargo -- gradle build
0|bash /x/heavy-build-slot.sh -- ./gradlew -p /y/cargo build
EOF_ROWS
}

@test "regression (#820): an env file may lower the jobs and test threads, not raise them past the cores taken" {
  hold 12
  printf 'export CARGO_BUILD_JOBS=12 NEXTEST_TEST_THREADS=2\nunset RUST_TEST_THREADS\n' >"$BATS_TEST_TMPDIR/env.sh"
  run "$SCRIPTS/heavy-build-slot.sh" --env-file "$BATS_TEST_TMPDIR/env.sh" -- cargo build "two words"
  [ "$status" -eq 0 ]
  [[ "$output" == "jobs=4|nextest=2|rust=4|"*"|build two words" ]]
}

@test "waits of a whole number of seconds vary by up to a quarter; others are exact" {
  source "$SCRIPTS/_slots.sh"
  sleep() { echo "$1" >>"$BATS_TEST_TMPDIR/naps"; }
  unset SLOT_POLL
  for _ in $(seq 1 40); do slot_sleep; done
  awk '$1 < 1.5 || $1 > 2.5 { exit 1 }' "$BATS_TEST_TMPDIR/naps"
  [ "$(sort -u "$BATS_TEST_TMPDIR/naps" | wc -l)" -gt 5 ]
  : >"$BATS_TEST_TMPDIR/naps"
  SLOT_POLL=0.05 slot_sleep
  [ "$(cat "$BATS_TEST_TMPDIR/naps")" = 0.05 ]
}

@test "every entry script runs when it is started with sh, dash or bash in POSIX mode (#856)" {
  trial_env
  export ORCHESTRATE_BOOT_SETTLE=0 ORCHESTRATE_SCRIPTS_DIR="$BATS_TEST_TMPDIR/stubs" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  mkdir "$BATS_TEST_TMPDIR/stubs"
  # boot-slot.sh's view of the host: a quiet one.
  printf '#!/bin/sh\nprintf "verdict\\tADMIT\\tok\\nload\\t1.00\\t16 CPUs, limit 24.0\\ndevices\\t0\\t0\\t300\\n"\n' >"$BATS_TEST_TMPDIR/stubs/host-load.sh"
  chmod +x "$BATS_TEST_TMPDIR/stubs/host-load.sh"
  n=0
  for f in "$SCRIPTS"/gate-slot.sh "$SCRIPTS"/heavy-build-slot.sh "$SCRIPTS"/trial-slot.sh "$SCRIPTS"/_build_grant.sh "$SCRIPTS"/boot-slot.sh; do
    for sh in sh dash "bash --posix"; do
      command -v "${sh%% *}" >/dev/null || continue
      # shellcheck disable=SC2086  # "bash --posix" is two words
      run $sh "$f" -- cargo build "two words"
      [ "$status" -eq 0 ] || { echo "$sh $f: $output"; false; }
      [[ "$output" == *"|build two words" ]] || { echo "$sh $f: $output"; false; }
      n=$((n + 1))
    done
  done
  [ "$n" -ge 10 ]
  # No bash: one line that says so.
  mkdir "$BATS_TEST_TMPDIR/nobash"
  if command -v dash >/dev/null; then
    dash=$(command -v dash)
    rc=0
    out=$(PATH="$BATS_TEST_TMPDIR/nobash" "$dash" "$SCRIPTS/gate-slot.sh" -- true 2>&1) || rc=$?
    [ "$rc" -eq 127 ]
    [[ "$out" == *"bash: not found"* && "$out" != *$'\n'* ]] || { echo "$out"; false; }
  fi
}

@test "regression (#867): a build in another time zone or locale does not take a live build's cores" {
  log_cargo
  : >"$CARGO_LOG"
  export ORCHESTRATE_CARGO_CORES=4
  CARGO_SLEEP=4 "$SCRIPTS/heavy-build-slot.sh" --wait 5 -- cargo one & bg_pids+=($!)
  for _ in $(seq 1 400); do grep -q "start one" "$CARGO_LOG" && break; sleep 0.05; done
  TZ=Asia/Tokyo run "$SCRIPTS/heavy-build-slot.sh" --wait 0 -- cargo two
  [ "$status" -eq 75 ]
  wait "${bg_pids[0]}"
  bg_pids=()
  run grep -c two "$CARGO_LOG"
  [ "$output" -eq 0 ]
}
