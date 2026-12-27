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
    WAAAGH_BUILD_GRANT WAAAGH_BUILD_WRAPPER WAAAGH_BUILD_NESTED ORCHESTRATE_SLOT_HELD ORCHESTRATE_SLOT_HOLDER ORCHESTRATE_SLOT_START ORCHESTRATE_TRIAL_HELD \
    ORCHESTRATE_TRIAL_HOLDER ORCHESTRATE_TRIAL_START ORCHESTRATE_TRIAL_JOBS ORCHESTRATE_TRIAL_IN ORCHESTRATE_TRIAL_SETTLE \
    ORCHESTRATE_BUILD_DAEMON_SKIP ORCHESTRATE_GRANT_CLAIM ORCHESTRATE_BOOT_SLOT_HELD ORCHESTRATE_GRANT_ENV_FILE ORCHESTRATE_GRANT_SETTLE
  mkdir -p "$T/bin" "$T/stubs"
  # The stub daemon client: STUB=down answers 69 having run nothing (its --unavailable-file
  # written), STUB=busy 75; otherwise it grants STUB_CORES (3) and runs the launcher with the
  # command, as `waaagh build run` does. The broken ones: `nothing` ends with 0 having run nothing,
  # `garbage` prints noise and ends with 2, `crash` is killed, `hang` never answers (`build queue`
  # neither) and ignores SIGTERM, `dies` waits in the queue of a daemon that is up until $T/dead is there.
  # `slow` is granted after 4 s in the queue of a healthy daemon; `outlives` ignores its own --wait.
  cat >"$T/bin/waaagh" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == "build queue" ]]; then
  echo asked >>"$T/queue.args"
  case "${STUB:-}" in hang) exec sleep 60 ;; dies) [[ ! -e "$T/dead" ]] || exit 69 ;; esac
  exit 0
fi
printf '%s\n' "$*" >>"$T/waaagh.args"
launcher="" cmd=() down=""
while (($#)); do
  case "$1" in --launcher) launcher=$2; shift 2 ;; --unavailable-file) down=$2; shift 2 ;; --) shift; cmd=("$@"); break ;; *) shift ;; esac
done
case "${STUB:-}" in down) [[ -z "$down" ]] || echo unavailable >"$down"; exit 69 ;; busy) exit 75 ;;
  nothing) exit 0 ;;
  garbage) echo '{"v":9,"what":"noise"}' >&2; exit 2 ;;
  crash) kill -9 $$ ;;
  hang) trap '' TERM; echo $$ >"$T/hung"; while :; do sleep 0.1; done ;;
  dies) (sleep 2; touch "$T/dead") >/dev/null 2>&1 3>&- & echo $$ >"$T/hung"; exec sleep 60 ;;
  outlives) echo $$ >"$T/hung"; exec sleep 60 ;;
  slow) sleep 4 ;;
esac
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
  run "$SCRIPTS/trial-slot.sh" --wait 5 --alone -- sh -c 'echo "alone slots=$(find "$ORCHESTRATE_SLOT_DIR/cargo" -name holder | wc -l | tr -d " ")"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"alone slots=4"* ]]
  [ ! -e "$T/waaagh.args" ]
  ORCHESTRATE_BUILD_DAEMON=1 STUB_CORES=4 run "$SCRIPTS/trial-slot.sh" --wait 5 --alone -- sh -c 'echo "alone cores=$WAAAGH_BUILD_CORES slots=$(find "$ORCHESTRATE_SLOT_DIR/cargo" -name holder | wc -l | tr -d " ")"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"alone cores=4 slots=4"* ]]
  grep -Eq -- "build run --unavailable-file [^ ]+ --wait 5s --launcher $SCRIPTS/_build_grant.sh --alone -- sh -c" "$T/waaagh.args"
  ORCHESTRATE_BUILD_DAEMON=1 STUB=down run "$SCRIPTS/trial-slot.sh" --wait 5 --alone -- sh -c 'echo "alone slots=$(find "$ORCHESTRATE_SLOT_DIR/cargo" -name holder | wc -l | tr -d " ")"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"using the slots"* && "$output" == *"alone slots=4"* ]]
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

# ungranted: why each build in the daemon's log went to the slots, one word a line.
ungranted() { sed -n 's/^{"at":[0-9]*,"event":"ungranted","by":"[a-z-]*[.]sh","why":"\([a-z-]*\)"}$/\1/p' "$ORCHESTRATE_STATE_DIR/build-daemon/events.jsonl" 2>/dev/null; }

@test "a build that goes to the slots with the flag on is one line in the daemon's log, with why (#856)" {
  run "$SCRIPTS/gate-slot.sh" -- cargo build
  [ "$status" -eq 0 ]
  [ -z "$(ungranted)" ] # the flag is off: the daemon isn't in use
  export ORCHESTRATE_BUILD_DAEMON=1
  run "$SCRIPTS/gate-slot.sh" -- cargo build
  [ "$status" -eq 0 ]
  STUB=busy run "$SCRIPTS/gate-slot.sh" -- cargo build
  [ "$status" -eq 75 ]
  [ -z "$(ungranted)" ] # granted, and refused in time: neither ran without a grant
  STUB=down run "$SCRIPTS/gate-slot.sh" -- cargo build # through heavy-build-slot.sh too, and said once
  [ "$status" -eq 0 ]
  STUB=nothing run "$SCRIPTS/heavy-build-slot.sh" -- cargo build
  [ "$status" -eq 0 ]
  ORCHESTRATE_WAAAGH="$T/none/waaagh" run "$SCRIPTS/gate-slot.sh" -- sh -c true
  [ "$status" -eq 0 ]
  printf '#!/bin/sh\necho gradle\n' >"$T/bin/gradle"
  chmod +x "$T/bin/gradle"
  run "$SCRIPTS/gate-slot.sh" -- gradle build
  [ "$status" -eq 0 ]
  WAAAGH_BUILD_GRANT=ab-1 run "$SCRIPTS/gate-slot.sh" -- gradle build # inside a grant
  [ "$status" -eq 0 ]
  [ "$(ungranted | tr '\n' ' ')" = "unavailable no-run no-binary no-adapter " ]
  [ "$(wc -l <"$ORCHESTRATE_STATE_DIR/build-daemon/events.jsonl")" -eq 4 ]
}

@test "a log that can't be written never holds up the build (#856)" {
  export ORCHESTRATE_BUILD_DAEMON=1 STUB=down
  mkdir -p "$ORCHESTRATE_STATE_DIR"
  : >"$ORCHESTRATE_STATE_DIR/build-daemon"
  run "$SCRIPTS/gate-slot.sh" -- sh -c 'echo ran'
  [ "$status" -eq 0 ]
  [ "$output" = "gate-slot.sh: the build daemon is unavailable; using the slots
ran" ]
}

# falls_back STUB MESSAGE: a cargo build through gate-slot.sh runs once, in the slots' cores, with MESSAGE on
# stderr, and the daemon was tried once.
falls_back() {
  rm -f "$T/waaagh.args" "$T/hung" "$T/dead"
  STUB=$1 run "$SCRIPTS/gate-slot.sh" --wait 60 -- cargo build
  [ "$status" -eq 0 ] || { echo "$1: exit $status: $output"; return 1; }
  [ "$(grep -c '^cargo jobs=4 build$' <<<"$output")" -eq 1 ] || { echo "$1: $output"; return 1; }
  [[ "$output" == *"$2; using the slots"* ]] || { echo "$1: $output"; return 1; }
  [ "$(calls)" -eq 1 ] || { echo "$1: asked $(calls) times"; return 1; }
  # bash's report of a stopped client, with the client's whole text, stays off the build's stderr (#820).
  [[ "$output" != *Terminated* && "$output" != *Killed* && "$output" != *'my ($claim'* ]] || { echo "$1: $output"; return 1; }
  [ "$(held)" -eq 0 ]
}

@test "fallback: a client that ends without running the command (nonsense, a crash, a false 0) never loses the build" {
  export ORCHESTRATE_BUILD_DAEMON=1
  falls_back down "the build daemon is unavailable"
  falls_back nothing "ended with 0 without running the command"
  falls_back garbage "ended with 2 without running the command"
  [[ "$output" == *'"what":"noise"'* ]] # what the client itself says on stderr still shows
  falls_back crash "ended with 137 without running the command"
  printf 'not a program\n' >"$T/bin/noise"
  chmod +x "$T/bin/noise"
  ORCHESTRATE_WAAAGH="$T/bin/noise" run "$SCRIPTS/gate-slot.sh" -- cargo build
  [ "$status" -eq 0 ]
  [[ "$output" == *"using the slots"*"cargo jobs=4 build"* ]]
}

@test "fallback: a hung daemon, and one that dies while the build waits in its queue, are given up in seconds and the client is gone" {
  export ORCHESTRATE_BUILD_DAEMON=1 ORCHESTRATE_BUILD_DAEMON_CHECK=1
  for stub in hang dies; do
    start=$SECONDS
    falls_back "$stub" "the build daemon stopped answering"
    # 1 s checks: far under the 60 s wait and the stub's 60 s sleep, with room for a loaded host.
    ((SECONDS - start < 40)) || { echo "$stub took $((SECONDS - start)) s"; false; }
    run kill -0 "$(cat "$T/hung")"
    [ "$status" -ne 0 ]
  done
}

@test "fallback: a client that outlives its --wait by 15 s is stopped, and the time it took counts against the wait" {
  # Perl's clock stands still until the client runs, then is LATE seconds on: nothing waits, and the
  # scripts are the real ones (coverage doesn't see a changed copy).
  cat >"$T/LateClock.pm" <<'CLOCK'
package LateClock;
BEGIN { *CORE::GLOBAL::time = sub () { 1000 + (-s "$ENV{T}/hung" ? $ENV{LATE} : 0) } }
1;
CLOCK
  export ORCHESTRATE_BUILD_DAEMON=1 ORCHESTRATE_BUILD_DAEMON_CHECK=1 PERL5LIB="$T" PERL5OPT=-MLateClock
  LATE=75 falls_back outlives "outlived its --wait"
  run kill -0 "$(cat "$T/hung")"
  [ "$status" -ne 0 ]
  # An attempt that took 9 s (rm, its last step, moves bash's clock) leaves 21 of 30 s, and 0 of 5.
  for wait in 30 5; do
    rm -f "$T/hung"
    run env STUB=outlives LATE=$((wait + 15)) bash -c 'set -euo pipefail; here=$1 wait_s=$2; source "$1/_slots.sh"; source "$1/_build_dirs.sh"
      source "$1/_build_daemon.sh"; rm() { SECONDS=$((SECONDS + 9)); command rm "$@"; }
      build_daemon_run "$wait_s" -- true; echo "down=$build_daemon_down left=$wait_s"' _ "$SCRIPTS" "$wait"
    [ "$status" -eq 0 ]
    [[ "$output" == *"outlived its --wait; using the slots"*"down=1 left="* ]]
    left=${output##*left=}
    # Room for a loaded host's own seconds.
    if ((wait == 30)); then ((left > 0 && left <= 21)); else ((left == 0)); fi
  done
}

@test "a long wait in a healthy daemon's queue is not given up: it is asked, and the command runs in the grant once" {
  export ORCHESTRATE_BUILD_DAEMON=1 ORCHESTRATE_BUILD_DAEMON_CHECK=1 STUB=slow
  run "$SCRIPTS/gate-slot.sh" --wait 60 -- sh -c 'echo "ran in $WAAAGH_BUILD_GRANT"'
  [ "$status" -eq 0 ]
  [ "$output" = "ran in ab-1" ]
  [ -s "$T/queue.args" ]
}

@test "the grant's launcher runs nothing once the scripts gave the grant up, and hides its variables from the command" {
  ln -s script "$T/claim"
  ORCHESTRATE_GRANT_CLAIM="$T/claim" run "$SCRIPTS/_build_grant.sh" sh -c 'echo started'
  [ "$status" -eq 75 ]
  [[ "$output" != *started* ]]
  # The scripts removed the claim's folder.
  ORCHESTRATE_GRANT_CLAIM="$T/gone/claim" run "$SCRIPTS/_build_grant.sh" sh -c 'echo started'
  [ "$status" -eq 75 ]
  echo 'export FROM_ENV=1' >"$T/env.sh"
  ORCHESTRATE_GRANT_CLAIM="$T/claim2" ORCHESTRATE_GRANT_ENV_FILE="$T/env.sh" ORCHESTRATE_GRANT_SETTLE=0 run "$SCRIPTS/_build_grant.sh" \
    sh -c 'echo "ran $FROM_ENV [${ORCHESTRATE_GRANT_CLAIM:-}${ORCHESTRATE_GRANT_ENV_FILE:-}${ORCHESTRATE_GRANT_SETTLE:-}]"'
  [ "$status" -eq 0 ]
  [ "$output" = "ran 1 []" ]
  [ "$(readlink "$T/claim2")" = grant ]
}

@test "a launcher that claims the grant while its client dies runs the command, and the scripts do not" {
  # The first look finds no claim; the launcher makes it before the script can.
  printf '#!/bin/sh\nif mkdir "%s/looked" 2>/dev/null; then ln -s grant "$1"; exit 1; fi\nexec %s "$@"\n' "$T" "$(command -v readlink)" >"$T/bin/readlink"
  chmod +x "$T/bin/readlink"
  ORCHESTRATE_BUILD_DAEMON=1 STUB=crash run "$SCRIPTS/gate-slot.sh" -- sh -c 'echo started'
  [ "$status" -eq 137 ]
  [ -d "$T/looked" ]
  [[ "$output" != *started* && "$output" != *"using the slots"* ]]
}
