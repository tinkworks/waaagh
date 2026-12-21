#!/usr/bin/env bash
# Source, do not execute: the build daemon behind a flag (docs/build-scheduler.md, section 7,
# milestone 1). The sourcing script has sourced _slots.sh and _build_dirs.sh and set `here`.
# With ORCHESTRATE_BUILD_DAEMON=1, gate-slot.sh, heavy-build-slot.sh (cargo), trial-slot.sh --alone and
# boot-slot.sh run their command through `waaagh build run` (ORCHESTRATE_WAAAGH names the binary,
# default `waaagh` on PATH) instead of taking their own slots. When the daemon is unavailable (exit
# 69, or no binary) they fall back to their slots, as without the flag: never no limit.
# Inside a daemon grant (WAAAGH_BUILD_GRANT) a call nests in it through `waaagh build run`; inside one
# of the scripts' own slots it stays on the slots.
# The command runs under _build_grant.sh, the grant's process-group leader, which mirrors the grant
# into the scripts' cargo pool (try-only), so a lane on the fallback sees the daemon's builds.

# build_daemon_run WAIT_SECONDS [waaagh build run options...] -- CMD...: with the flag on, runs CMD in a
# grant and exits with its code (75 when not granted within WAIT_SECONDS). Returns, having run
# nothing, when the flag is off, when this call is inside a script slot, or when the daemon is
# unavailable; the caller then takes its slots. Lane build dirs are applied first, so the daemon
# plans the command as it will run.
build_daemon_run() {
  [[ "${ORCHESTRATE_BUILD_DAEMON:-}" == 1 ]] || return 0
  local wait_s=$1 bin=${ORCHESTRATE_WAAAGH:-waaagh} opts=() rc=0
  shift
  while (($#)) && [[ "$1" != -- ]]; do opts+=("$1"); shift; done
  shift
  if [[ -z "${WAAAGH_BUILD_GRANT:-}" ]] && { slot_held >/dev/null 2>&1 || trial_held 2>/dev/null; }; then return 0; fi
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "${0##*/}: ORCHESTRATE_BUILD_DAEMON=1 but $bin is not found; using the slots" >&2
    return 0
  fi
  build_dirs_apply "$@"
  # shellcheck disable=SC2154  # here: the sourcing script's directory
  "$bin" build run --wait "${wait_s}s" --launcher "$here/_build_grant.sh" ${opts[@]+"${opts[@]}"} -- "${BUILD_ARGV[@]}" || rc=$?
  ((rc == 69)) || exit "$rc"
  echo "${0##*/}: the build daemon is unavailable; using the slots" >&2
}
