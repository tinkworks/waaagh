#!/usr/bin/env bats
# The cargo core budget (owner, 2026-12-20): tokens, test threads, staggered and load-gated starts,
# lower priority, and trial-slot.sh --alone taking every core.
# Run: bats cargo-cores.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_SLOT_DIR="$BATS_TEST_TMPDIR/slots" SLOT_POLL=0.05 ORCHESTRATE_BUILD_ROOT="$BATS_TEST_TMPDIR/build"
  unset ORCHESTRATE_GATE_ENV ORCHESTRATE_BUILD_DIRS ORCHESTRATE_LANE_ID CARGO_BUILD_JOBS HEAVY_BUILD_CARGO_JOBS \
    NEXTEST_TEST_THREADS RUST_TEST_THREADS ORCHESTRATE_CARGO_MAX_LOAD ORCHESTRATE_CARGO_MIN_JOBS ORCHESTRATE_CARGO_NICE
  export ORCHESTRATE_CARGO_CORES=16 ORCHESTRATE_CARGO_STAGGER=0
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "jobs=${CARGO_BUILD_JOBS:-}|nextest=${NEXTEST_TEST_THREADS:-}|rust=${RUST_TEST_THREADS:-}|nice=$(ps -o nice= -p $$ | tr -d " ")|$*"\n' >"$BATS_TEST_TMPDIR/bin/cargo"
  # sysctl: hw.ncpu 16, the load from LOAD_STUB.
  printf '#!/bin/sh\ncase "$2" in hw.ncpu) echo 16 ;; vm.loadavg) echo "{ ${LOAD_STUB:-1.00} 1.00 1.00 }" ;; *) exit 1 ;; esac\n' >"$BATS_TEST_TMPDIR/bin/sysctl"
  chmod +x "$BATS_TEST_TMPDIR/bin/cargo" "$BATS_TEST_TMPDIR/bin/sysctl"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  holder_pid=""
}
teardown() { if [[ -n "$holder_pid" ]]; then kill "$holder_pid" || true; fi; }  # the test's own sleeper, by its recorded PID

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
  [[ "$output" == *"jobs=8|nextest=8|rust=8|nice=5|nextest run" ]]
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
  [[ "$output" == *"nice=0|"* ]]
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
