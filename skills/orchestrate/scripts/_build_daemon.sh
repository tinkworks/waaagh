#!/usr/bin/env bash
# Source, do not execute: the build daemon behind a flag (docs/build-scheduler.md, section 7,
# milestone 1). The sourcing script has sourced _slots.sh and _build_dirs.sh and set `here`.
# With ORCHESTRATE_BUILD_DAEMON=1, gate-slot.sh, heavy-build-slot.sh (cargo), trial-slot.sh --alone and
# boot-slot.sh run their command through `waaagh build run` (ORCHESTRATE_WAAAGH names the binary,
# default `waaagh` on PATH) instead of taking their own slots. When the daemon is unavailable (exit
# 69 with its --unavailable-file written, or no binary) they fall back to their slots, as without
# the flag: never no limit. A command that ran and itself exited 69 is not run again: its 69 is
# passed through, since the file says "not run" and only `waaagh build run` writes it.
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
  local down
  down=$(mktemp "${TMPDIR:-/tmp}/build-daemon-down.XXXXXX") || { echo "${0##*/}: cannot make a temporary file; using the slots" >&2; return 0; }
  # shellcheck disable=SC2154  # here: the sourcing script's directory
  "$bin" build run --unavailable-file "$down" --wait "${wait_s}s" --launcher "$here/_build_grant.sh" ${opts[@]+"${opts[@]}"} -- "${BUILD_ARGV[@]}" || rc=$?
  if ((rc != 69)) || [[ ! -s "$down" ]]; then
    rm -f "$down"
    exit "$rc"
  fi
  rm -f "$down"
  echo "${0##*/}: the build daemon is unavailable; using the slots" >&2
}
