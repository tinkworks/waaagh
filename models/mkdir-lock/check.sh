#!/usr/bin/env bash
# Run tlala on one config and print the result; a counterexample comes out one line per step.
# Usage: check.sh [CONFIG.cfg]   (default MkdirLock.cfg; a bare name is looked up next to this
#   script, a path is taken as given, so ../device-lock/DeviceLock.cfg works too). The spec is the
#   .tla next to the config, named by the config's name up to its first _; with no such file, the
#   directory's only .tla (docs/spec-review/blind-main-sync, whose configs are named by their question).
# TLALA: the tlala to run (default: the pinned one, downloaded once; ../tlala.sh).
# TLALA_WORKERS: its threads (default: one for each core).
# Exit: 0 no violation | 1 an invariant or property is violated | 2 the check failed to run: no tlala, or
#   any other exit code of it (a spec it can't read or work out, a false ASSUME).
set -euo pipefail
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
cfg=${1:-MkdirLock.cfg}
case "$cfg" in /*) ;; */*) cfg=$PWD/$cfg ;; *) cfg=$here/$cfg ;; esac
[[ -r "$cfg" ]] || { echo "check.sh: no config at $cfg" >&2; exit 2; }
# The spec is the config's name up to the first _ (MkdirLock_round2.cfg -> MkdirLock.tla), else the
# only .tla beside the config (Base.cfg -> MainSyncLock.tla).
spec=${cfg##*/}; spec=${spec%%_*}; spec=${spec%.cfg}.tla
if [[ ! -e ${cfg%/*}/$spec ]]; then
  only=("${cfg%/*}"/*.tla)
  [[ ${#only[@]} == 1 && -e ${only[0]} ]] && spec=${only[0]##*/}
fi
tlala=$("$here/../tlala.sh") || { echo "check.sh: no tlala to check with" >&2; exit 2; }
args=(check --no-deadlock --config "$cfg")
[[ -z "${TLALA_WORKERS:-}" ]] || args+=(--workers "$TLALA_WORKERS")
rc=0
out=$("$tlala" "${args[@]}" "${cfg%/*}/$spec" 2>&1) || rc=$?
grep -E 'states generated|Finished in|No error has been found' <<<"$out" || true
# 12 is an invariant, 13 an action or temporal property. The answer needs both the code and its line.
if ((rc == 12 || rc == 13)) && grep -m1 'is violated' <<<"$out"; then
  # One line per state: step number, action, then pc, lock, mutex, alive.
  awk '/^State [0-9]+:/ { if (line != "") print line; line = $0; next }
       /^\/\\ / && line != "" { sub(/^\/\\ /, ""); line = line "  " $0 }
       END { if (line != "") print line }' <<<"$out"
  exit 1
fi
((rc == 0)) && grep -q 'No error has been found' <<<"$out" && exit 0
echo "check.sh: tlala exited $rc" >&2
tail -n 20 <<<"$out" >&2
exit 2
