#!/usr/bin/env bash
# The lock over relay.tsv and decisions.md, for relay.sh and decision.sh.
# Source, do not execute (after _lib.sh). A question's id is taken from both files and written to both, so every run that
# writes one of them holds this one lock from its first read to its last write.
# It is _slots.sh's slot_lock on <state dir>/ledger-lock: the kernel drops the flock when its process
# ends, SIGKILL included, and a directory left by a dead process is removed by the next run.
# shellcheck source=_slots.sh
source "${BASH_SOURCE[0]%/*}/_slots.sh"

# ledger_locked STATE_DIR FUNCTION ARGS...: run FUNCTION under the lock, held until this run exits.
# Exit 7, with nothing written, when another run still holds it after ORCHESTRATE_LEDGER_LOCK_WAIT
# seconds (default 60). The flock is on fd 8: FUNCTION closes it for a child that can run for long
# (`8>&-`, and `$(exec 8>&-; ...)`, as a subshell keeps it too), so that a killed run's child
# doesn't hold the lock on. decision.sh starts relay.sh under its own lock and passes the holder's pid in
# ORCHESTRATE_LEDGER_LOCK_PID: it counts only while that process runs and is the one in the lock. The
# child of a killed run takes the lock itself.
# A folder that can't be written is no busy lock: exit 7 at once, naming the folder.
ledger_locked() {
  ledger_lock_dir=$1/ledger-lock
  local state_dir=$1 wait=${ORCHESTRATE_LEDGER_LOCK_WAIT:-60} end
  shift
  [[ "$wait" =~ ^[0-9]+$ ]] || { echo "${0##*/}: ORCHESTRATE_LEDGER_LOCK_WAIT must be whole seconds" >&2; exit 2; }
  if ledger_lock_held_by "${ORCHESTRATE_LEDGER_LOCK_PID:-}"; then "$@"; return; fi
  mkdir -p "$ledger_lock_dir" 2>/dev/null || ledger_unwritable "$ledger_lock_dir"
  [[ -w "$state_dir" ]] || ledger_unwritable "$state_dir"
  [[ -w "$ledger_lock_dir" ]] || ledger_unwritable "$ledger_lock_dir"
  { : >>"$ledger_lock_dir/.lock.flock"; } 2>/dev/null || ledger_unwritable "$ledger_lock_dir/.lock.flock"
  end=$((SECONDS + 10#$wait))
  until slot_lock "$ledger_lock_dir"; do
    if ((SECONDS >= end)); then
      echo "${0##*/}: another run holds $ledger_lock_dir; nothing was written, try again" >&2
      exit 7
    fi
    sleep 0.1
  done
  trap 'slot_unlock "$ledger_lock_dir"' EXIT
  "$@"
}

# ledger_lock_held_by PID: PID is the process in the lock, and it still runs.
ledger_lock_held_by() {
  local lock=$ledger_lock_dir/.lock
  [[ "$1" =~ ^[0-9]+$ && "$(sed -n 1p "$lock/pid" 2>/dev/null || true)" == "$1" ]] || return 1
  kill -0 "$1" 2>/dev/null || return 1
  start_same "$1" "$(sed -n 1p "$lock/start" 2>/dev/null || true)" "$(start_id "$lock/start" 2 3)"
}

ledger_unwritable() {
  echo "${0##*/}: cannot write $1 (permissions, a read-only or full disk?); nothing was written, and trying again won't help until that is fixed" >&2
  exit 7
}

# end_line FILE: give a FILE that was cut off in its last line its newline, so an append starts a new one.
end_line() { [[ ! -s "$1" || -z "$(tail -c 1 "$1")" ]] || echo >>"$1"; }
