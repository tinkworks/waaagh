#!/usr/bin/env bash
# The command of a daemon grant: `waaagh build run --launcher _build_grant.sh -- CMD...` runs this as the
# grant's process-group leader (docs/build-scheduler.md, section 1, "When it is down"). It mirrors the
# grant into the scripts' cargo pool, then runs CMD and releases the mirror when CMD ends.
#   - Mirroring is try-only: it takes whichever of the pool's slot files are free, up to the grant's
#     own cores (WAAAGH_BUILD_CORES, which an alone grant has at the whole budget), and never waits, since two grants each blocking on part of the pool would deadlock. Its holder is
#     this process, so _slots.sh reclaims a crashed grant's slots by PID and start time.
#   - A nested run (WAAAGH_BUILD_NESTED=1) is inside a grant already mirrored: it takes nothing.
#   - ORCHESTRATE_GRANT_ENV_FILE is sourced before CMD runs (the gates' environment file).
#   - ORCHESTRATE_GRANT_SETTLE=N keeps the grant N seconds after CMD succeeds (boot-slot.sh's settle).
# Usage: _build_grant.sh [--] CMD...
# Exit: CMD's exit code | 2 usage
set -euo pipefail
case "${1:-}" in
  -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
  --) shift ;;
  -*) echo "_build_grant.sh: unknown argument: $1 (put the command after --)" >&2; exit 2 ;;
esac
(($#)) || { echo "usage: _build_grant.sh [--] CMD..." >&2; exit 2; }
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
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
if [[ -n "${ORCHESTRATE_GRANT_ENV_FILE:-}" ]]; then
  # shellcheck disable=SC2016  # expanded by the inner bash
  bash -c 'source "$1"; shift; "$@"' gate-env "$ORCHESTRATE_GRANT_ENV_FILE" "$@" || rc=$?
else
  "$@" || rc=$?
fi
if ((rc == 0)) && [[ "${ORCHESTRATE_GRANT_SETTLE:-0}" =~ ^[1-9][0-9]*$ ]]; then sleep "$ORCHESTRATE_GRANT_SETTLE"; fi
exit "$rc"
