#!/usr/bin/env bats
# ORCHESTRATE_BUILD_DAEMON=1 (docs/build-scheduler.md, section 7, milestone 1): gate-slot.sh,
# heavy-build-slot.sh, trial-slot.sh --alone and boot-slot.sh run their command through
# `waaagh build run`, and fall back to their own slots when it exits 69 having run nothing (its
# --unavailable-file written). `waaagh` is a stub
# (ORCHESTRATE_WAAAGH) that logs its arguments and either answers 69 or runs the grant's launcher.
# Run: bats build-daemon.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export ORCHESTRATE_SLOT_DIR="$T/slots" SLOT_POLL=0.05 ORCHESTRATE_BUILD_ROOT="$T/build" ORCHESTRATE_STATE_DIR="$T/state"
  export ORCHESTRATE_GATE_ENV=/dev/null ORCHESTRATE_TRIAL_LOCK="$T/trial.lock" ORCHESTRATE_TRIAL_MAX_LOAD=100000
  # HEAVY_BUILD_CARGO_JOBS: the fallback's want, which is otherwise half the host's CPUs.
  export HEAVY_BUILD_CARGO_JOBS=4 ORCHESTRATE_CARGO_CORES=4 ORCHESTRATE_CARGO_STAGGER=0 ORCHESTRATE_CARGO_MAX_LOAD=100000 ORCHESTRATE_WAAAGH="$T/bin/waaagh"
  unset ORCHESTRATE_BUILD_DAEMON ORCHESTRATE_BUILD_DIRS CARGO_BUILD_JOBS NEXTEST_TEST_THREADS RUST_TEST_THREADS \
    WAAAGH_BUILD_GRANT WAAAGH_BUILD_WRAPPER WAAAGH_BUILD_NESTED ORCHESTRATE_SLOT_HELD ORCHESTRATE_SLOT_HOLDER \
    ORCHESTRATE_TRIAL_HELD ORCHESTRATE_TRIAL_HOLDER ORCHESTRATE_BOOT_SLOT_HELD ORCHESTRATE_GRANT_ENV_FILE ORCHESTRATE_GRANT_SETTLE
  mkdir -p "$T/bin" "$T/stubs"
  # The stub daemon client: STUB=down answers 69 having run nothing (its --unavailable-file
  # written), STUB=busy 75; otherwise it grants STUB_CORES (3) and runs the launcher with the
  # command, as `waaagh build run` does.
  cat >"$T/bin/waaagh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$T/waaagh.args"
launcher="" cmd=() down=""
while (($#)); do
  case "$1" in --launcher) launcher=$2; shift 2 ;; --unavailable-file) down=$2; shift 2 ;; --) shift; cmd=("$@"); break ;; *) shift ;; esac
done
case "${STUB:-}" in down) [[ -z "$down" ]] || echo unavailable >"$down"; exit 69 ;; busy) exit 75 ;; esac
export WAAAGH_BUILD_CORES=${STUB_CORES:-3} WAAAGH_BUILD_GRANT=ab-1
exec "$launcher" "${cmd[@]}"
STUB
  printf '#!/bin/sh\necho "cargo jobs=${CARGO_BUILD_JOBS:-} $*"\n' >"$T/bin/cargo"
  # host-load.sh for boot-slot.sh's fallback: a quiet host.
  printf '#!/bin/sh\nprintf "verdict\\tADMIT\\tok\\nload\\t1.00\\t16 CPUs, limit 24.0\\ndevices\\t0\\t0\\t300\\n"\n' >"$T/stubs/host-load.sh"
  chmod +x "$T/bin/waaagh" "$T/bin/cargo" "$T/stubs/host-load.sh"
  export T PATH="$T/bin:$PATH" ORCHESTRATE_SCRIPTS_DIR="$T/stubs"
}

held() { find "$ORCHESTRATE_SLOT_DIR/cargo" -name holder 2>/dev/null | wc -l | tr -d ' '; }
calls() { wc -l <"$T/waaagh.args" 2>/dev/null | tr -d ' ' || echo 0; }

@test "flag off: gate-slot.sh never asks the daemon" {
  run "$SCRIPTS/gate-slot.sh" -- sh -c 'echo ran'
  [ "$status" -eq 0 ]
  [ "$output" = ran ]
  [ ! -e "$T/waaagh.args" ]
}

@test "flag on: gate-slot.sh runs the gate in a grant, its classes as resources, the grant mirrored into the cargo pool" {
  export ORCHESTRATE_BUILD_DAEMON=1
  run "$SCRIPTS/gate-slot.sh" --class db --wait 30 -- sh -c 'echo "ran with $(find "$ORCHESTRATE_SLOT_DIR/cargo" -name holder | wc -l | tr -d " ") cargo slots"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"ran with 3 cargo slots"* ]]
  [ "$(calls)" -eq 1 ]
  grep -Eq -- "build run --unavailable-file [^ ]+ --wait 30s --launcher $SCRIPTS/_build_grant.sh --resource class:db -- sh -c" "$T/waaagh.args"
  [ "$(held)" -eq 0 ]
  [ ! -d "$ORCHESTRATE_SLOT_DIR/gate" ] || [ -z "$(find "$ORCHESTRATE_SLOT_DIR/gate" -name holder)" ]
}

@test "flag on: the command's exit code comes back, and 75 is not a fallback" {
  export ORCHESTRATE_BUILD_DAEMON=1
  run "$SCRIPTS/gate-slot.sh" -- sh -c 'exit 7'
  [ "$status" -eq 7 ]
  STUB=busy run "$SCRIPTS/gate-slot.sh" -- sh -c 'echo ran'
  [ "$status" -eq 75 ]
  [[ "$output" != *ran* ]]
}

@test "flag on, daemon unavailable (69): gate-slot.sh takes its own slot and runs the command once" {
  export ORCHESTRATE_BUILD_DAEMON=1 STUB=down
  run "$SCRIPTS/gate-slot.sh" -- sh -c 'echo ran'
  [ "$status" -eq 0 ]
  [[ "$output" == *"the build daemon is unavailable; using the slots"* ]]
  [ "$(grep -c '^ran$' <<<"$output")" -eq 1 ]
  [ "$(calls)" -eq 1 ]
}

@test "flag on, a command that itself exits 69 runs once and its 69 comes back" {
  export ORCHESTRATE_BUILD_DAEMON=1
  run "$SCRIPTS/gate-slot.sh" -- sh -c 'echo ran >>"$T/count"; exit 69'
  [ "$status" -eq 69 ]
  [ "$(wc -l <"$T/count" | tr -d ' ')" -eq 1 ]
  [[ "$output" != *"using the slots"* ]]
  [ "$(calls)" -eq 1 ]
  # The marker file the script made for it is gone.
  f=$(sed -n 's/.*--unavailable-file \([^ ]*\) .*/\1/p' "$T/waaagh.args")
  [ -n "$f" ] && [ ! -e "$f" ]
}

@test "flag on, no waaagh binary: the slots, with a note" {
  export ORCHESTRATE_BUILD_DAEMON=1 ORCHESTRATE_WAAAGH="$T/none/waaagh"
  run "$SCRIPTS/gate-slot.sh" -- sh -c 'echo ran'
  [ "$status" -eq 0 ]
  [[ "$output" == *"is not found; using the slots"* ]]
  [[ "$output" == *ran* ]]
}

@test "heavy-build-slot.sh: cargo goes to the daemon with the flag, to its tokens without it or on 69" {
  run "$SCRIPTS/heavy-build-slot.sh" -- cargo build
  [ "$status" -eq 0 ]
  [[ "$output" == *"cargo jobs="*"build"* ]]
  [ ! -e "$T/waaagh.args" ]
  ORCHESTRATE_BUILD_DAEMON=1 run "$SCRIPTS/heavy-build-slot.sh" -- cargo build
  [ "$status" -eq 0 ]
  [ "$(calls)" -eq 1 ]
  grep -q -- "-- cargo build$" "$T/waaagh.args"
  ORCHESTRATE_BUILD_DAEMON=1 STUB=down run "$SCRIPTS/heavy-build-slot.sh" -- cargo build
  [ "$status" -eq 0 ]
  [[ "$output" == *"using the slots"* && "$output" == *"cargo jobs=4 build"* ]]
}

@test "trial-slot.sh --alone asks the daemon for the host with the flag, takes every slot without it or on 69" {
  run "$SCRIPTS/trial-slot.sh" --wait 5 --alone -- sh -c 'echo "alone jobs=$CARGO_BUILD_JOBS"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"alone jobs=4"* ]]
  [ ! -e "$T/waaagh.args" ]
  ORCHESTRATE_BUILD_DAEMON=1 STUB_CORES=4 run "$SCRIPTS/trial-slot.sh" --wait 5 --alone -- sh -c 'echo "alone cores=$WAAAGH_BUILD_CORES slots=$(find "$ORCHESTRATE_SLOT_DIR/cargo" -name holder | wc -l | tr -d " ")"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"alone cores=4 slots=4"* ]]
  grep -Eq -- "build run --unavailable-file [^ ]+ --wait 5s --launcher $SCRIPTS/_build_grant.sh --alone -- sh -c" "$T/waaagh.args"
  ORCHESTRATE_BUILD_DAEMON=1 STUB=down run "$SCRIPTS/trial-slot.sh" --wait 5 --alone -- sh -c 'echo "alone jobs=$CARGO_BUILD_JOBS"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"using the slots"* && "$output" == *"alone jobs=4"* ]]
  [ "$(held)" -eq 0 ]
}

@test "boot-slot.sh holds class:boot in the daemon with the flag, its own slot without it or on 69" {
  run "$SCRIPTS/boot-slot.sh" --settle 0 --wait 5 -- sh -c 'echo booted'
  [ "$status" -eq 0 ]
  [[ "$output" == *booted* ]]
  [ ! -e "$T/waaagh.args" ]
  ORCHESTRATE_BUILD_DAEMON=1 run "$SCRIPTS/boot-slot.sh" --settle 0 --wait 5 -- sh -c 'echo booted'
  [ "$status" -eq 0 ]
  [[ "$output" == *booted* ]]
  grep -q -- "--tool generic --kind device --cores-min 1 --cores-max 1 --resource class:boot -- sh -c" "$T/waaagh.args"
  ORCHESTRATE_BUILD_DAEMON=1 STUB=down run "$SCRIPTS/boot-slot.sh" --settle 0 --wait 5 -- sh -c 'echo booted'
  [ "$status" -eq 0 ]
  [[ "$output" == *"using the slots"* && "$output" == *booted* ]]
}

@test "the grant's launcher keeps the grant for the settle time after a boot succeeds, and not after a failure" {
  start=$SECONDS
  WAAAGH_BUILD_CORES=1 ORCHESTRATE_GRANT_SETTLE=1 run "$SCRIPTS/_build_grant.sh" sh -c 'exit 0'
  [ "$status" -eq 0 ]
  ((SECONDS - start >= 1))
  WAAAGH_BUILD_CORES=1 ORCHESTRATE_GRANT_SETTLE=30 run "$SCRIPTS/_build_grant.sh" sh -c 'exit 4'
  [ "$status" -eq 4 ]
}

@test "the launcher mirrors only free slots, never waits, and a nested one takes none" {
  mkdir -p "$ORCHESTRATE_SLOT_DIR/cargo"
  sleep 30 &
  pid=$!
  start=$(ps -o lstart= -p "$pid" | sed 's/^ *//; s/ *$//; s/  */ /g')
  for i in 1 2 3; do mkdir -p "$ORCHESTRATE_SLOT_DIR/cargo/slot-$i"; printf '%s\n%s\nother\n' "$pid" "$start" >"$ORCHESTRATE_SLOT_DIR/cargo/slot-$i/holder"; done
  # Three of the four are another lane's: the grant of 3 takes the one left, at once.
  WAAAGH_BUILD_CORES=3 run "$SCRIPTS/_build_grant.sh" sh -c 'find "$ORCHESTRATE_SLOT_DIR/cargo" -name holder | wc -l | tr -d " "'
  [ "$status" -eq 0 ]
  [ "$output" -eq 4 ]
  WAAAGH_BUILD_CORES=3 WAAAGH_BUILD_NESTED=1 run "$SCRIPTS/_build_grant.sh" sh -c 'find "$ORCHESTRATE_SLOT_DIR/cargo" -name holder | wc -l | tr -d " "'
  kill "$pid"
  [ "$output" -eq 3 ]
  [ "$(held)" -eq 3 ]
}

@test "inside a daemon grant a gate nests through the daemon" {
  export ORCHESTRATE_BUILD_DAEMON=1 WAAAGH_BUILD_GRANT=ab-1
  run "$SCRIPTS/gate-slot.sh" -- sh -c 'echo ran'
  [ "$status" -eq 0 ]
  [ "$(calls)" -eq 1 ]
}
