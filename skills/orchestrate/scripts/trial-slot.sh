#!/usr/bin/env bash
# Run a trial, benchmark, fuzz or replay binary: a few at a time on this host, and only once the load admits it.
# Cargo commands go through gate-slot.sh instead. Inside an --alone command, a cargo command run through
# gate-slot.sh or heavy-build-slot.sh (`env X=1 cargo build`, `sh -c 'cargo test'`; not `sh -c 'cd . && cargo test'`)
# runs in its tokens, even under another gate; cargo a script runs directly, with no wrapper, runs at cargo's
# defaults: no budget is exported, so none leaks into a process that outlives the timing run (#820).
#
# Usage: trial-slot.sh [--wait SECONDS] [--alone] -- CMD...
#   --wait   longest wait for a slot, then again for the load (default 3600; with --alone one wait covers
#            both); then exit 75, CMD not run
#   --alone  take every slot: for a run whose times are the result. Also takes every cargo core of
#            heavy-build-slot.sh's budget, so no build shares the host with a timing run: it holds
#            the cargo-drain slot while it waits, so no later build takes new cores meanwhile, and the
#            run starts once the builds already running, and those that waited before it came, end
#            (first come, first served). With the cores it waits at most ORCHESTRATE_TRIAL_SETTLE
#            seconds for the load to fall; if it is still high the load is not the builds', and it gives
#            the cores back until it has fallen
# Inside a timing run, or a trial inside a trial, CMD runs in place at once. --alone inside a trial without
# it, or inside a cargo build, would wait on its own ancestor: refused with exit 2.
# Env: ORCHESTRATE_TRIAL_SLOTS (4), ORCHESTRATE_TRIAL_MAX_LOAD (24), ORCHESTRATE_TRIAL_SETTLE (120),
# ORCHESTRATE_TRIAL_LOCK
# Each slot is an flock (perl, as _slots.sh's) held by this process: it is free again as soon as the
# process ends. Runs on macOS and Linux (load from sysctl vm.loadavg, else /proc/loadavg).
# ORCHESTRATE_BUILD_DAEMON=1 (_build_daemon.sh): --alone asks the build daemon for the host instead
# (`waaagh build run --alone`: every core, once outside load is under one core); when the daemon is
# unavailable (69) it takes the slots and cores as without the flag.
# Exit: the exit code of CMD | 75 not started | 2 usage, or --alone where it can never start
if [ -n "${BASH_VERSION:-}" ]; then set +o posix; else exec bash "$0" "$@"; fi
# ^ `sh SCRIPT`: an sh that is bash leaves its POSIX mode, any other shell starts bash (#856).
set -euo pipefail
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_slots.sh
source "$here/_slots.sh"
wait_s=3600 alone=no limit=${ORCHESTRATE_TRIAL_MAX_LOAD:-24} slots=${ORCHESTRATE_TRIAL_SLOTS:-4}
lock=${ORCHESTRATE_TRIAL_LOCK:-$HOME/.claude/orchestrate/trial.lock} settle=${ORCHESTRATE_TRIAL_SETTLE:-120}
came=$(date +%s)
# load1: the 1-minute load average (0 when it cannot be read).
load1() {
  local l
  l=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{ print $1 }') || true
  [[ -n "$l" ]] || l=$(awk '{ print $1 }' /proc/loadavg 2>/dev/null) || true
  echo "${l:-0}"
}
# load_high: the load is at or over the limit; sets load.
load_high() { load=$(load1); awk -v l="$load" -v m="$limit" 'BEGIN { exit !(l >= m) }'; }
# trial_flock FD SECONDS: an exclusive flock on this shell's FD, held until it ends; waits up to SECONDS.
trial_flock() {
  perl -MFcntl=:flock -e 'open(my $f, ">&=", $ARGV[0]) or exit 2; my $end = time + $ARGV[1];
    until (flock($f, LOCK_EX | LOCK_NB)) { exit 1 if time >= $end; select(undef, undef, undef, 0.2) }' "$1" "$2"
}
run() { # waits for the load, then runs CMD
  local end=$((SECONDS + wait_s))
  while load_high; do
    ((SECONDS < end)) || { echo "trial-slot: load $load is still at or above $limit; not started" >&2; exit 75; }
    sleep 5
  done
  start "$@"
}
start() { # runs CMD without the lock descriptors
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
[[ $settle =~ ^[0-9]+$ ]] || { echo "trial-slot: bad ORCHESTRATE_TRIAL_SETTLE" >&2; exit 2; }
shift
# Inside another trial (#820): waiting for a slot or a core would wait on this process's own ancestor.
if trial_held; then
  echo "trial-slot: already inside a timing run; running in it" >&2
  exec "$@"
fi
in=${ORCHESTRATE_TRIAL_IN:-} pid=${ORCHESTRATE_TRIAL_IN:-}
pid=${pid%% *}
# On Linux setting the clock moves the start time ps gives, so there ORCHESTRATE_TRIAL_IN_BOOT has /proc's
# form of it (#874); ORCHESTRATE_TRIAL_IN stays for older copies.
if [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null &&
  { [[ $in == "$pid $(proc_start_utc "$pid") $lock" ]] || [[ ${ORCHESTRATE_TRIAL_IN_BOOT:-} == "$pid boot "* && $ORCHESTRATE_TRIAL_IN_BOOT == "$pid $(proc_boot "$pid") $lock" ]]; }; then
  [[ $alone == no ]] || { echo "trial-slot: --alone inside a trial that shares the host can never start; put --alone on the outer trial" >&2; exit 2; }
  echo "trial-slot: already inside a trial; running in it" >&2
  exec "$@"
fi
if [[ $alone == yes && "$(slot_held || true)" == cargo ]]; then
  echo "trial-slot: --alone inside a cargo build can never start; run it outside the build" >&2
  exit 2
fi
end=$((SECONDS + wait_s))
if [[ $alone == yes && "${ORCHESTRATE_BUILD_DAEMON:-}" == 1 ]]; then
  # shellcheck source=_build_dirs.sh
  source "$here/_build_dirs.sh"
  # shellcheck source=_build_daemon.sh
  source "$here/_build_daemon.sh"
  build_daemon_run "$wait_s" --alone -- "$@"
fi
name() { if (($1 == 1)); then echo "$lock"; else echo "$lock.$1"; fi; }
# Closed first: where the caller left one open, bash 3.2's `exec 11>>FILE` keeps the caller's file on it (#820).
exec 11>&- 12>&- 13>&- 14>&- 15>&- 16>&- 17>&- 18>&-
# shellcheck disable=SC2034 # f is read by the eval below
for ((n = 1; n <= slots; n++)); do f=$(name "$n"); eval "exec $((10 + n))>>\"\$f\""; done
if [[ $alone == yes ]]; then
  for ((n = 1; n <= slots; n++)); do
    left=$((end - SECONDS)); ((left > 0)) || left=0
    trial_flock "$((10 + n))" "$left" || { echo "trial-slot: no slot in ${wait_s} s; not started" >&2; exit 75; }
  done
  # Every cargo core (heavy-build-slot.sh's budget): each one taken stops a new build from starting
  # on it, and the run waits for the running builds to end.
  budget=${ORCHESTRATE_CARGO_CORES:-$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)}
  [[ $budget =~ ^[1-9][0-9]*$ ]] || { echo "trial-slot: bad ORCHESTRATE_CARGO_CORES" >&2; exit 2; }
  cores=() said=no drain=""
  cores_release() {
    local d
    for d in ${cores[@]+"${cores[@]}"}; do slot_release "$d" $$; done
    cores=()
  }
  trap 'cores_release; slot_release "$drain" $$' EXIT
  # cores_take: the drain mark, then every core. While the mark holds, heavy-build-slot.sh starts no
  # build that came after this run, so the cores of builds that end come here; but a build that was
  # already waiting when this run came goes first (cargo_wait_before), and gets the cores held so far.
  cores_take() {
    local d
    until drain=$(slot_try cargo-drain 1 $$ "trial-alone since=$came"); do
      ((SECONDS < end)) || { echo "trial-slot: another timing run holds cargo-drain after ${wait_s} s; not started" >&2; exit 75; }
      slot_sleep
    done
    while :; do
      if cargo_wait_before "$came"; then
        cores_release
      else
        while ((${#cores[@]} < budget)) && d=$(slot_try cargo "$budget" $$ trial-alone); do cores+=("$d"); done
        ((${#cores[@]} < budget)) || return 0
      fi
      ((SECONDS < end)) || { echo "trial-slot: cargo builds still running after ${wait_s} s; not started" >&2; exit 75; }
      [[ $said == yes ]] || { echo "trial-slot: waiting for cargo builds to end ($(slot_busy cargo "$budget") of $budget cores busy)" >&2; said=yes; }
      slot_sleep
    done
  }
  # The builds that just ended are still in the 1-minute load, so it gets ORCHESTRATE_TRIAL_SETTLE seconds
  # to fall with every core held. After that the load is something else's: builds may run until it falls.
  while :; do
    cores_take
    until_s=$((SECONDS + settle))
    ((until_s <= end)) || until_s=$end
    while load_high && ((SECONDS < until_s)); do slot_sleep; done
    load_high || break
    if ((SECONDS < end)); then
      echo "trial-slot: load $load is still at or above $limit with no build running; giving the cores back until it falls" >&2
      cores_release
      slot_release "$drain" $$
      while load_high && ((SECONDS < end)); do slot_sleep; done
    fi
    ((SECONDS < end)) || { echo "trial-slot: load $load is still at or above $limit; not started" >&2; exit 75; }
  done
  # A cargo build inside CMD (cargo bench, a script that builds then times) is nested in these
  # tokens as in a build's: heavy-build-slot.sh and gate-slot.sh find the marker and run in them,
  # also under a plain gate (ORCHESTRATE_TRIAL_HELD). START tells this run from a later one with its PID.
  mark="$$ $(sed -n 4p "${cores[0]}/holder" 2>/dev/null || true)"
  export ORCHESTRATE_SLOT_HELD="${cores[0]}" ORCHESTRATE_SLOT_HOLDER=$$ ORCHESTRATE_SLOT_START="$mark"
  # Kept when a gate or heavy build inside replaces the marker above (see trial_held).
  export ORCHESTRATE_TRIAL_HELD="${cores[0]}" ORCHESTRATE_TRIAL_HOLDER=$$ ORCHESTRATE_TRIAL_START="$mark" ORCHESTRATE_TRIAL_JOBS=$budget
  start "$@"
fi
ORCHESTRATE_TRIAL_IN="$$ $(proc_start_utc $$) $lock"
ORCHESTRATE_TRIAL_IN_BOOT="$$ $(proc_boot $$) $lock"
export ORCHESTRATE_TRIAL_IN ORCHESTRATE_TRIAL_IN_BOOT
while :; do
  for ((n = slots; n >= 1; n--)); do
    if trial_flock "$((10 + n))" 0; then run "$@"; fi
  done
  ((SECONDS < end)) || { echo "trial-slot: no slot in ${wait_s} s; not started" >&2; exit 75; }
  sleep 1
done
