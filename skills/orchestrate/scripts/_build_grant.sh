#!/usr/bin/env bash
# The command of a daemon grant: `waaagh build run --launcher _build_grant.sh -- CMD...` runs this as the
# grant's process-group leader (docs/build-scheduler.md, section 1, "When it is down"). It mirrors the
# grant into the scripts' cargo pool, then runs CMD and releases the mirror when CMD ends.
#   - Mirroring is try-only: it takes whichever of the pool's slot files are free, up to the grant's
#     own cores (WAAAGH_BUILD_CORES, which an alone grant has at the whole budget), and never waits, since two grants each blocking on part of the pool would deadlock. Its holder is
#     this process, so _slots.sh reclaims a crashed grant's slots by PID and start time.
#   - A nested run (WAAAGH_BUILD_NESTED=1) is inside a grant already mirrored: it takes nothing.
#   - ORCHESTRATE_GRANT_ENV_FILE is sourced before CMD runs (the gates' environment file).
#     A CARGO_BUILD_JOBS, NEXTEST_TEST_THREADS or RUST_TEST_THREADS it raises goes back to the grant's.
#   - ORCHESTRATE_GRANT_SETTLE=N keeps the grant N seconds after CMD succeeds (boot-slot.sh's settle).
#   - ORCHESTRATE_GRANT_CLAIM (_build_daemon.sh): a link this makes before anything else. When it cannot,
#     the script that asked for the grant has given up on it and runs CMD itself, so this doesn't.
# None of these variables reaches CMD, whose own grants set theirs.
# Usage: _build_grant.sh [--] CMD...
# Exit: CMD's exit code | 75 the claim was lost, CMD not run | 2 usage
if [ -n "${BASH_VERSION:-}" ]; then set +o posix; else exec bash "$0" "$@"; fi
# ^ `sh SCRIPT`: an sh that is bash leaves its POSIX mode, any other shell starts bash (#856).
set -euo pipefail
case "${1:-}" in
  -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
  --) shift ;;
  -*) echo "_build_grant.sh: unknown argument: $1 (put the command after --)" >&2; exit 2 ;;
esac
(($#)) || { echo "usage: _build_grant.sh [--] CMD..." >&2; exit 2; }
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
if [[ -n "${ORCHESTRATE_GRANT_CLAIM:-}" ]]; then
  ln -s grant "$ORCHESTRATE_GRANT_CLAIM" 2>/dev/null || { echo "_build_grant.sh: this grant was given up; not run" >&2; exit 75; }
fi
env_file=${ORCHESTRATE_GRANT_ENV_FILE:-} settle=${ORCHESTRATE_GRANT_SETTLE:-0}
unset ORCHESTRATE_GRANT_CLAIM ORCHESTRATE_GRANT_ENV_FILE ORCHESTRATE_GRANT_SETTLE
# shellcheck source=_slots.sh
source "$here/_slots.sh"
mirror=()
if [[ "${WAAAGH_BUILD_NESTED:-}" != 1 ]]; then
  budget=${ORCHESTRATE_CARGO_CORES:-$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)}
  [[ "$budget" =~ ^[1-9][0-9]*$ ]] || budget=4
  want=${WAAAGH_BUILD_CORES:-1}
  [[ "$want" =~ ^[0-9]+$ ]] || want=1
  ((want <= budget)) || want=$budget
  trap 'for d in ${mirror[@]+"${mirror[@]}"}; do slot_release "$d" $$; done' EXIT
  while ((${#mirror[@]} < want)) && d=$(slot_try cargo "$budget" $$ "build-grant ${WAAAGH_BUILD_GRANT:-}"); do mirror+=("$d"); done
fi
rc=0
if [[ -n "$env_file" ]]; then
  bash -c "$(slot_env_run)" gate-env "$env_file" "$@" || rc=$?
else
  "$@" || rc=$?
fi
if ((rc == 0)) && [[ "$settle" =~ ^[1-9][0-9]*$ ]]; then sleep "$settle"; fi
exit "$rc"
