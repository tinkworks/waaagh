#!/usr/bin/env bash
# Run a trial, benchmark, fuzz or replay binary: a few at a time on this host, and only once the load admits it.
# Cargo commands go through gate-slot.sh instead. Inside an --alone command, a cargo command run through
# gate-slot.sh or heavy-build-slot.sh (`env X=1 cargo build`, `sh -c 'cargo test'`; not `sh -c 'cd . && cargo test'`)
# runs in its tokens, even under another gate; cargo a script runs directly, with no wrapper, runs at its defaults.
#
# Usage: trial-slot.sh [--wait SECONDS] [--alone] -- CMD...
#   --wait   longest wait for a slot, then again for the load (default 3600); then exit 75, CMD not run
#   --alone  take every slot: for a run whose times are the result. Also takes every cargo core of
#            heavy-build-slot.sh's budget, so no build shares the host with a timing run: it holds
#            the cargo-drain slot while it waits, so no build takes new cores meanwhile, and the run
#            starts once the builds already running end
# Env: ORCHESTRATE_TRIAL_SLOTS (4), ORCHESTRATE_TRIAL_MAX_LOAD (24), ORCHESTRATE_TRIAL_LOCK
# Each slot is an flock (perl, as _slots.sh's) held by this process: it is free again as soon as the
# process ends. Runs on macOS and Linux (load from sysctl vm.loadavg, else /proc/loadavg).
# ORCHESTRATE_BUILD_DAEMON=1 (_build_daemon.sh): --alone asks the build daemon for the host instead
# (`waaagh build run --alone`: every core, once outside load is under one core); when the daemon is
# unavailable (69) it takes the slots and cores as without the flag.
# Exit: the exit code of CMD | 75 not started | 2 usage
set -euo pipefail
wait_s=3600 alone=no limit=${ORCHESTRATE_TRIAL_MAX_LOAD:-24} slots=${ORCHESTRATE_TRIAL_SLOTS:-4}
lock=${ORCHESTRATE_TRIAL_LOCK:-$HOME/.claude/orchestrate/trial.lock}
# load1: the 1-minute load average (0 when it cannot be read).
load1() {
  local l
  l=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{ print $1 }') || true
  [[ -n "$l" ]] || l=$(awk '{ print $1 }' /proc/loadavg 2>/dev/null) || true
  echo "${l:-0}"
}
# trial_flock FD SECONDS: an exclusive flock on this shell's FD, held until it ends; waits up to SECONDS.
trial_flock() {
  perl -MFcntl=:flock -e 'open(my $f, ">&=", $ARGV[0]) or exit 2; my $end = time + $ARGV[1];
    until (flock($f, LOCK_EX | LOCK_NB)) { exit 1 if time >= $end; select(undef, undef, undef, 0.2) }' "$1" "$2"
}
run() { # waits for the load, then runs CMD without the lock descriptors
  local end=$((SECONDS + wait_s)) load
  while load=$(load1); awk -v l="$load" -v m="$limit" "BEGIN{exit !(l>=m)}"; do
    ((SECONDS < end)) || { echo "trial-slot: load $load is still at or above $limit; not started" >&2; exit 75; }
    sleep 5
  done
  local rc=0
  nice -n 10 "$@" 11>&- 12>&- 13>&- 14>&- 15>&- 16>&- 17>&- 18>&- || rc=$?
  exit "$rc"
}
# A waiter that the one-slot version of this script started calls this form, and holds slot 1.
if [[ ${1:-} == --locked ]]; then wait_s=$2; shift 2; run "$@"; fi
while :; do
  case "${1:-}" in
    --wait) [[ ${2:-} =~ ^[0-9]+$ ]] || { echo "trial-slot: --wait SECONDS" >&2; exit 2; }; wait_s=$2; shift 2 ;;
    --alone) alone=yes; shift ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) break ;;
  esac
done
[[ ${1:-} == -- && $# -ge 2 ]] || { echo "usage: trial-slot.sh [--wait SECONDS] [--alone] -- CMD..." >&2; exit 2; }
[[ $slots =~ ^[1-8]$ ]] || { echo "trial-slot: ORCHESTRATE_TRIAL_SLOTS takes 1 to 8" >&2; exit 2; }
shift
name() { if (($1 == 1)); then echo "$lock"; else echo "$lock.$1"; fi; }
# shellcheck disable=SC2034 # f is read by the eval below
for ((n = 1; n <= slots; n++)); do f=$(name "$n"); eval "exec $((10 + n))>>\"\$f\""; done
end=$((SECONDS + wait_s))
if [[ $alone == yes && "${ORCHESTRATE_BUILD_DAEMON:-}" == 1 ]]; then
  case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
  # shellcheck source=_slots.sh
  source "$here/_slots.sh"
  # shellcheck source=_build_dirs.sh
  source "$here/_build_dirs.sh"
  # shellcheck source=_build_daemon.sh
  source "$here/_build_daemon.sh"
  build_daemon_run "$wait_s" --alone -- "$@"
fi
if [[ $alone == yes ]]; then
  for ((n = 1; n <= slots; n++)); do
    left=$((end - SECONDS)); ((left > 0)) || left=0
    trial_flock "$((10 + n))" "$left" || { echo "trial-slot: no slot in ${wait_s} s; not started" >&2; exit 75; }
  done
  # Every cargo core (heavy-build-slot.sh's budget): each one taken stops a new build from starting
  # on it, and the run waits for the running builds to end.
  case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
  # shellcheck source=_slots.sh
  source "$here/_slots.sh"
  budget=${ORCHESTRATE_CARGO_CORES:-$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)}
  [[ $budget =~ ^[1-9][0-9]*$ ]] || { echo "trial-slot: bad ORCHESTRATE_CARGO_CORES" >&2; exit 2; }
  cores=() said=no drain=""
  trap 'for d in ${cores[@]+"${cores[@]}"}; do slot_release "$d" $$; done; slot_release "$drain" $$' EXIT
  # The drain mark first: while it holds, heavy-build-slot.sh starts no build, so the cores of
  # builds that end come here.
  until drain=$(slot_try cargo-drain 1 $$ trial-alone); do
    ((SECONDS < end)) || { echo "trial-slot: another timing run holds cargo-drain after ${wait_s} s; not started" >&2; exit 75; }
    slot_sleep
  done
  while ((${#cores[@]} < budget)); do
    if d=$(slot_try cargo "$budget" $$ trial-alone); then cores+=("$d"); continue; fi
    ((SECONDS < end)) || { echo "trial-slot: cargo builds still running after ${wait_s} s; not started" >&2; exit 75; }
    [[ $said == yes ]] || { echo "trial-slot: waiting for cargo builds to end ($(slot_busy cargo "$budget") of $budget cores busy)" >&2; said=yes; }
    slot_sleep
  done
  # A cargo build inside CMD (cargo bench, a script that builds then times) is nested in these
  # tokens as in a build's: heavy-build-slot.sh and gate-slot.sh find the marker and run in them,
  # also under a plain gate (ORCHESTRATE_TRIAL_HELD). Cargo run directly by a script is not seen: default jobs.
  export ORCHESTRATE_SLOT_HELD="${cores[0]}" ORCHESTRATE_SLOT_HOLDER=$$
  # Kept when a gate or heavy build inside replaces the marker above (see trial_held).
  export ORCHESTRATE_TRIAL_HELD="${cores[0]}" ORCHESTRATE_TRIAL_HOLDER=$$ ORCHESTRATE_TRIAL_JOBS=$budget
  export CARGO_BUILD_JOBS=$budget NEXTEST_TEST_THREADS=$budget RUST_TEST_THREADS=$budget
  run "$@"
fi
while :; do
  for ((n = slots; n >= 1; n--)); do
    if trial_flock "$((10 + n))" 0; then run "$@"; fi
  done
  ((SECONDS < end)) || { echo "trial-slot: no slot in ${wait_s} s; not started" >&2; exit 75; }
  sleep 1
done
