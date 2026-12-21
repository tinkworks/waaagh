#!/usr/bin/env bash
# Run a trial, benchmark, fuzz or replay binary: a few at a time on this host, and only once the load admits it.
# Cargo commands go through gate-slot.sh instead; never nest the two.
#
# Usage: trial-slot.sh [--wait SECONDS] [--alone] -- CMD...
#   --wait   longest wait for a slot, then again for the load (default 3600); then exit 75, CMD not run
#   --alone  take every slot: for a run whose times are the result. Also takes every cargo core of
#            heavy-build-slot.sh's budget (waiting for running builds to end, starting none meanwhile),
#            so no build shares the host with a timing run
# Env: ORCHESTRATE_TRIAL_SLOTS (4), ORCHESTRATE_TRIAL_MAX_LOAD (24), ORCHESTRATE_TRIAL_LOCK
# Each slot is an flock held by this process: it is free again as soon as the process ends.
# Exit: the exit code of CMD | 75 not started | 2 usage
set -euo pipefail
wait_s=3600 alone=no limit=${ORCHESTRATE_TRIAL_MAX_LOAD:-24} slots=${ORCHESTRATE_TRIAL_SLOTS:-4}
lock=${ORCHESTRATE_TRIAL_LOCK:-$HOME/.claude/orchestrate/trial.lock}
run() { # waits for the load, then runs CMD without the lock descriptors
  local end=$((SECONDS + wait_s)) load
  while load=$(sysctl -n vm.loadavg | tr -d "{}" | cut -d" " -f2); awk -v l="$load" -v m="$limit" "BEGIN{exit !(l>=m)}"; do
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
if [[ $alone == yes ]]; then
  for ((n = 1; n <= slots; n++)); do
    left=$((end - SECONDS)); ((left > 0)) || left=0
    /usr/bin/lockf -s -t "$left" "$((10 + n))" || { echo "trial-slot: no slot in ${wait_s} s; not started" >&2; exit 75; }
  done
  # Every cargo core (heavy-build-slot.sh's budget): each one taken stops a new build from starting
  # on it, and the run waits for the running builds to end.
  case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
  # shellcheck source=_slots.sh
  source "$here/_slots.sh"
  budget=${ORCHESTRATE_CARGO_CORES:-$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)}
  [[ $budget =~ ^[1-9][0-9]*$ ]] || { echo "trial-slot: bad ORCHESTRATE_CARGO_CORES" >&2; exit 2; }
  cores=() said=no
  trap 'for d in ${cores[@]+"${cores[@]}"}; do slot_release "$d" $$; done' EXIT
  while ((${#cores[@]} < budget)); do
    if d=$(slot_try cargo "$budget" $$ trial-alone); then cores+=("$d"); continue; fi
    ((SECONDS < end)) || { echo "trial-slot: cargo builds still running after ${wait_s} s; not started" >&2; exit 75; }
    [[ $said == yes ]] || { echo "trial-slot: waiting for cargo builds to end ($(slot_busy cargo "$budget") of $budget cores busy)" >&2; said=yes; }
    slot_sleep
  done
  run "$@"
fi
while :; do
  for ((n = slots; n >= 1; n--)); do
    if /usr/bin/lockf -s -t 0 "$((10 + n))"; then run "$@"; fi
  done
  ((SECONDS < end)) || { echo "trial-slot: no slot in ${wait_s} s; not started" >&2; exit 75; }
  sleep 1
done
