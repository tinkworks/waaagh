#!/usr/bin/env bash
# Run one heavy native build (Gradle, Xcode) alone on this host: one heavy build at a time, and only
# once running gates have drained; gate-slot.sh starts no new gate meanwhile. Caps Gradle workers.
#
# Usage: heavy-build-slot.sh [--wait SECONDS] [--workers N] [--label TEXT] [--env-file FILE] -- CMD...
#   --wait     longest wait for the slot and for gates to drain (default $ORCHESTRATE_HEAVY_WAIT or
#              3600); then exit 75 and the slot is released
#   --workers  org.gradle.workers.max, added to GRADLE_OPTS (default $HEAVY_BUILD_WORKERS or 2)
#   --env-file sourced before CMD, as in gate-slot.sh
# Re-entrant (#313): called from inside a command a heavy build is already running, it takes no slot
# and runs CMD in its ancestor's. Called from inside a gate's command, it marks that gate parked
# (the gate only waits on this build), so neither this build nor another gate's waits for it; work
# the gate runs beside this call is then not held back.
# The build gets lane-private output as every gate does (#213, _build_dirs.sh): Xcode derived data
# (-derivedDataPath), Gradle's --project-cache-dir, TMPDIR and XDG_CACHE_HOME under
# ORCHESTRATE_LANE_BUILD_DIR, from the build-dirs table, before --env-file is sourced.
# Gradle runs without a long-lived daemon (#318): -Dorg.gradle.daemon=false is added to GRADLE_OPTS
# unless GRADLE_OPTS already sets org.gradle.daemon or HEAVY_BUILD_GRADLE_DAEMON=1. A daemon outlives
# the command that started it and keeps that command's sandbox and JDK path; every later build from
# any lane reconnects to it.
# A Gradle command that fails (#335): spectra is asked (`spectra jvm --json`, required) for a
# Gradle or Kotlin daemon whose JDK is gone (java_home_missing or executable_deleted; the Kotlin
# daemon is reused even by a Gradle run with no daemon of its own), and each is named on stderr
# with its PID and missing java.home: such a daemon fails every build that reconnects to it, so the
# failure is likely the daemon, not the change. Nothing is stopped here.
# Cargo (#450): a command with a cargo word gets CARGO_BUILD_JOBS (rustc jobs per cargo, which defaults
# to every CPU, per process): $HEAVY_BUILD_CARGO_JOBS, else half the CPUs (hw.ncpu, else nproc; 2 when
# neither reads) and at least 2, because lanes still compile outside the gate. A CARGO_BUILD_JOBS the
# caller set is only a ceiling (the tokens below cap it); one that is not a positive number (-1, 0,
# default) counts as unset. A lower build.jobs in the working directory's .cargo/config.toml (or
# .cargo/config) wins over the default (#621). Nested in a heavy slot it takes no slot and applies the same rule.
# Cargo runs beside other builds (owner, 2026-12-20), without waiting for gates, on a host-wide core
# budget (owner, 2026-12-20: "stagger cargo builds in worklanes to avoid this crush of cpu core resource"):
#   - the budget is $ORCHESTRATE_CARGO_CORES tokens (default: the CPU count); a build takes as many
#     tokens as it wants jobs (CARGO_BUILD_JOBS as above), but at least $ORCHESTRATE_CARGO_MIN_JOBS
#     (default 4, never above what it wants), and runs with that many jobs. So builds run wide when
#     the host is quiet and narrower side by side, never more jobs than cores. Tokens are slots of
#     the cargo pool. A cargo build of an older copy holds the heavy slot instead: it counts as the
#     older copy's default jobs (as above; a CARGO_BUILD_JOBS its caller set is not seen).
#   - test threads follow: NEXTEST_TEST_THREADS and RUST_TEST_THREADS are set to the tokens taken
#     (a lower value the caller set is kept), since a test run otherwise uses every core.
#   - starts are staggered: while another build runs, a new one starts only $ORCHESTRATE_CARGO_STAGGER
#     seconds (default 20) after the last start, and only while the 1-minute load is under
#     $ORCHESTRATE_CARGO_MAX_LOAD (default 1.25 x CPUs). With no build running it starts at once. The
#     check, the take and the new start's stamp are one critical section (the cargo-start pool lock),
#     so two waiters never pass the same stagger.
#   - an older copy's cargo build counts as a start: its slot file's mtime is the last start.
#   - the build runs under nice $ORCHESTRATE_CARGO_NICE (default 5), so the desktop stays responsive.
#   - trial-slot.sh --alone takes every token, so a timing run never shares the host with a build;
#     while it waits it holds the cargo-drain slot, and no build that came after it takes new tokens
#     meanwhile; a build that was waiting before it goes first (#820). A cargo build inside its command
#     is nested (it exports the marker of one of its tokens): it runs in the trial's tokens at once, with
#     CARGO_BUILD_JOBS and the test threads at the whole budget, or lower where the caller set that.
#   - an --env-file may lower the jobs and test threads, not raise them past the tokens taken.
# Gradle and Xcode still run one at a time.
# ORCHESTRATE_BUILD_DAEMON=1 (_build_daemon.sh): a cargo command runs through the build daemon
# (`waaagh build run`, which sets its caps and jobserver) instead of the cargo budget above; when the
# daemon is unavailable (69) it takes its tokens as without the flag. Gradle and Xcode stay here.
# Exit: CMD's exit code | 75 not started within --wait | 2 usage
if [ -n "${BASH_VERSION:-}" ]; then set +o posix; else exec bash "$0" "$@"; fi
# ^ `sh SCRIPT`: an sh that is bash leaves its POSIX mode, any other shell starts bash (#856).
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_slots.sh
source "$here/_slots.sh"
# shellcheck source=_build_dirs.sh
source "$here/_build_dirs.sh"
# shellcheck source=_build_daemon.sh
source "$here/_build_daemon.sh"

wait_s=${ORCHESTRATE_HEAVY_WAIT:-3600} workers=${HEAVY_BUILD_WORKERS:-2} label=heavy-build env_file=""
gate_slots=${ORCHESTRATE_GATE_SLOTS:-4}
while (($#)); do
  case "$1" in
    --wait) wait_s=$2; shift 2 ;;
    --workers) workers=$2; shift 2 ;;
    --label) label=$2; shift 2 ;;
    --env-file) env_file=$2; shift 2 ;;
    --) shift; break ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "heavy-build-slot.sh: unknown argument: $1 (put the command after --)" >&2; exit 2 ;;
  esac
done
(($#)) || { awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0" >&2; exit 2; }
[[ "$wait_s" =~ ^[0-9]+$ && "$workers" =~ ^[1-9][0-9]*$ ]] || { echo "heavy-build-slot.sh: bad --wait or --workers" >&2; exit 2; }

came=$(date +%s) # this build's place among waiting timing runs (cargo_wait_before)
# cap_export NAME LIMIT: NAME is LIMIT unless the caller set a lower positive number.
cap_export() { [[ "${!1:-}" =~ ^[1-9][0-9]*$ ]] && ((${!1} <= $2)) || export "$1=$2"; }
# cargo_jobs_export [N]: CARGO_BUILD_JOBS unless the caller set a positive one (-1, 0 or default count
# as unset): N, else the default.
cargo_jobs_export() {
  [[ ! "${CARGO_BUILD_JOBS:-}" =~ ^[1-9][0-9]*$ ]] || return 0
  local n=${1:-${HEAVY_BUILD_CARGO_JOBS:-}}
  if [[ ! "$n" =~ ^[1-9][0-9]*$ ]]; then
    n=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || true)
    if [[ "$n" =~ ^[1-9][0-9]*$ ]]; then n=$((n / 2)); else n=2; fi
    ((n >= 2)) || n=2
  fi
  local f c
  for f in .cargo/config.toml .cargo/config; do
    [[ -f "$f" ]] || continue
    c=$(awk '/^[ \t]*\[/ { t = ($0 ~ /^[ \t]*\[build\][ \t]*(#.*)?$/) } t && /^[ \t]*jobs[ \t]*=/ { v = $0; sub(/^[^=]*=[ \t]*/, "", v); print v + 0; exit } /^[ \t]*build\.jobs[ \t]*=/ { v = $0; sub(/^[^=]*=[ \t]*/, "", v); print v + 0; exit }' "$f")
    if [[ "$c" =~ ^[1-9][0-9]*$ ]] && ((c < n)); then n=$c; fi
    break
  done
  export CARGO_BUILD_JOBS=$n
}

pool=heavy pool_slots=1
for w in "$@"; do
  [[ "$(basename -- "${w%% *}")" != cargo ]] || { pool=cargo; break; }
done
if [[ "$pool" == cargo ]]; then
  [[ -z "$env_file" ]] || export ORCHESTRATE_GRANT_ENV_FILE="$env_file"
  build_daemon_run "$wait_s" -- "$@"
  unset ORCHESTRATE_GRANT_ENV_FILE
elif [[ "${ORCHESTRATE_BUILD_DAEMON:-}" == 1 && -z "${WAAAGH_BUILD_GRANT:-}" ]] && ! slot_held >/dev/null 2>&1; then
  build_daemon_note no-adapter # the daemon schedules no Gradle or Xcode build yet
fi
deadline=$(($(date +%s) + wait_s)) slot="" parked="" tokens=()

# cpu_count: the CPU count (hw.ncpu, else nproc), or nothing when neither reads.
cpu_count() {
  local n
  n=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || true)
  [[ "$n" =~ ^[1-9][0-9]*$ ]] && echo "$n"
}
# load1: the 1-minute load average, or nothing when it cannot be read.
load1() {
  local l
  l=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{ print $1 }') || true
  [[ -n "$l" ]] || l=$(awk '{ print $1 }' /proc/loadavg 2>/dev/null) || true
  [[ "$l" =~ ^[0-9]+([.][0-9]+)?$ ]] && echo "$l"
}
tokens_release() {
  local d
  for d in ${tokens[@]+"${tokens[@]}"}; do slot_release "$d" $$; done
  tokens=()
}
# old_cargo_cores: the cores an older copy's cargo build counts for (0 when there is none). That copy
# runs cargo in the heavy slot (this one never does), so a live heavy holder whose command is cargo is
# one; it runs with the older copy's default jobs. Its command is the first word after `--` that is not
# a prefix (env, nice, a shell, NAME=VALUE, a flag, a number): a label or a path named cargo is not it.
old_cargo_cores() {
  local d pid w n seen=0
  d="$(slot_root)/heavy/slot-1"
  slot_live "$d" || { echo 0; return 0; }
  pid=$(sed -n 1p "$d/holder" 2>/dev/null || true)
  read -r -a w <<<"$(ps -o args= -p "$pid" 2>/dev/null || true)"
  for n in ${w[@]+"${w[@]}"}; do
    if ((seen == 0)); then [[ "$n" != -- ]] || seen=1; continue; fi
    case "${n##*/}" in
      cargo) ;;
      env | nice | time | timeout | sh | bash | -* | *=*) continue ;;
      *) [[ "$n" =~ ^[0-9]+[smh]?$ ]] && continue; break ;;
    esac
    n=${HEAVY_BUILD_CARGO_JOBS:-}
    if [[ ! "$n" =~ ^[1-9][0-9]*$ ]]; then n=$((${cpus:-4} / 2)); ((n >= 2)) || n=2; fi
    ((n <= budget)) || n=$budget
    echo "$n"
    return 0
  done
  echo 0
}
# cargo_tokens_take: wait (bounded) for at least min_jobs of the budget's tokens, taking up to
# want_jobs; staggered and load-gated while another build runs, and none while a timing run drains
# the budget (the cargo-drain slot), unless this build came before it. The checks, the take and the stamp of this start run under the
# cargo-start pool lock, so no two waiters pass one stagger. Sets tokens and slot.
cargo_tokens_take() {
  local stamp start busy old free n l said=no why last d
  stamp="$(slot_root)/cargo/last-start" start="$(slot_root)/cargo-start"
  mkdir -p "$(slot_root)/cargo" "$start"
  while :; do
    why=""
    if ! slot_lock "$start"; then
      why="another cargo build is starting"
    else
      if cargo_drained "$came"; then
        why="a timing run (trial-slot.sh --alone) is waiting for every cargo core"
      else
        busy=$(slot_busy cargo "$budget") old=$(old_cargo_cores)
        free=$((budget - busy - old))
        if ((free < min_jobs)); then
          why="$((busy + old)) of $budget cargo cores busy, this build needs $min_jobs"
          ((old == 0)) || why="$((busy + old)) of $budget cargo cores busy ($old for an older copy's cargo build in the heavy slot), this build needs $min_jobs"
        elif ((busy + old > 0)); then
          last=$(cat "$stamp" 2>/dev/null || echo 0)
          [[ "$last" =~ ^[0-9]+$ ]] || last=0
          # An older copy writes no stamp: its holder file's mtime is when its build started.
          if ((old > 0)); then
            # GNU first: its `stat -f` reads %m as a file and prints a report. Only all digits counts.
            h="$(slot_root)/heavy/slot-1/holder" d=""
            for fmt in "-c %Y" "-f %m"; do
              # shellcheck disable=SC2086  # fmt is two words
              d=$(stat $fmt "$h" 2>/dev/null) || d=""
              [[ "$d" =~ ^[0-9]+$ ]] && break
              d=""
            done
            [[ -z "$d" ]] || { ((d <= last)) || last=$d; }
          fi
          l=$(load1) || l=""
          if (($(date +%s) - last < stagger)); then
            why="staggered: a cargo build started $(($(date +%s) - last))s ago (every ${stagger}s)"
          elif [[ -n "$l" ]] && awk -v l="$l" -v m="$max_load" 'BEGIN { exit !(l >= m) }'; then
            why="1-minute load $l is at or over $max_load"
          fi
        fi
      fi
      if [[ -z "$why" ]]; then
        n=$((free < want_jobs ? free : want_jobs))
        while ((${#tokens[@]} < n)) && d=$(slot_try cargo "$budget" $$ "$label"); do tokens+=("$d"); done
        if ((${#tokens[@]} >= min_jobs)); then
          date +%s >"$stamp.$$" && mv -f "$stamp.$$" "$stamp"
          slot_unlock "$start"
          cargo_wait_leave
          slot=${tokens[0]}
          return 0
        fi
        why="lost a race for cargo cores (${#tokens[@]} of $min_jobs)"
        tokens_release
      fi
      slot_unlock "$start"
    fi
    (($(date +%s) < deadline)) || { echo "heavy-build-slot: no cargo cores after ${wait_s}s ($why)" >&2; exit 75; }
    [[ "$said" == yes ]] || { cargo_wait_enter "$came"; echo "heavy-build-slot: waiting ($why)" >&2; said=yes; }
    slot_sleep
  done
}

held=$(slot_held) || held=""
trial=0
# A cargo build under a plain gate or Gradle build that itself runs inside a timing run: the
# trial's marker is still there (trial_held), and its tokens are this build's.
[[ "$pool" != cargo ]] || ! trial_held || trial=1
if [[ "$held" == heavy || ( "$held" == cargo && "$pool" == cargo ) || "$trial" == 1 ]]; then
  # Nested in a heavy build: its slot, its worker cap. Waiting here would wait on this process's
  # own ancestor until --wait ran out, with every other lane's build queued behind it.
  echo "heavy-build-slot: already inside a heavy slot; running in it" >&2
  if [[ "$trial" == 1 ]]; then
    # The trial's budget is a ceiling, like the tokens of a build of its own. Without it (an environment
    # cut to an allowlist, #820) the default jobs: the trial holds every core, so waiting for one would
    # wait on this process's own ancestor.
    j=${ORCHESTRATE_TRIAL_JOBS:-}
    [[ "$j" =~ ^[1-9][0-9]*$ ]] || j=""
    cargo_jobs_export "$j"
    cap_export CARGO_BUILD_JOBS "${j:-$CARGO_BUILD_JOBS}"
    cap_export NEXTEST_TEST_THREADS "$CARGO_BUILD_JOBS"
    cap_export RUST_TEST_THREADS "$CARGO_BUILD_JOBS"
  fi
else
  # Not cargo inside a cargo build or a timing run (--alone): it takes its slot and caps as usual.
  trap 'cargo_wait_leave; tokens_release; slot_release "$slot" $$; [[ -z "$parked" || "$(cat "$parked" 2>/dev/null || true)" != $$ ]] || rm -f "$parked"' EXIT
  if [[ "$held" == gate ]]; then
    parked="$ORCHESTRATE_SLOT_HELD/parked"
    echo $$ >"$parked" 2>/dev/null || parked=""
  fi
  if [[ "$pool" == cargo ]]; then
    cpus=$(cpu_count) || cpus=""
    budget=${ORCHESTRATE_CARGO_CORES:-${cpus:-4}}
    [[ "$budget" =~ ^[1-9][0-9]*$ ]] || { echo "heavy-build-slot: bad ORCHESTRATE_CARGO_CORES" >&2; exit 2; }
    cargo_jobs_export
    want_jobs=$CARGO_BUILD_JOBS
    ((want_jobs <= budget)) || want_jobs=$budget
    min_jobs=${ORCHESTRATE_CARGO_MIN_JOBS:-4}
    [[ "$min_jobs" =~ ^[1-9][0-9]*$ ]] || { echo "heavy-build-slot: bad ORCHESTRATE_CARGO_MIN_JOBS" >&2; exit 2; }
    ((min_jobs <= want_jobs)) || min_jobs=$want_jobs
    stagger=${ORCHESTRATE_CARGO_STAGGER:-20}
    [[ "$stagger" =~ ^[0-9]+$ ]] || { echo "heavy-build-slot: bad ORCHESTRATE_CARGO_STAGGER" >&2; exit 2; }
    max_load=${ORCHESTRATE_CARGO_MAX_LOAD:-$(awk -v c="${cpus:-4}" 'BEGIN { printf "%.2f", c * 1.25 }')}
    cargo_tokens_take
    export CARGO_BUILD_JOBS=${#tokens[@]}
    cap_export NEXTEST_TEST_THREADS "$CARGO_BUILD_JOBS"
    cap_export RUST_TEST_THREADS "$CARGO_BUILD_JOBS"
  else
    until slot=$(slot_try "$pool" "$pool_slots" $$ "$label"); do
      (($(date +%s) < deadline)) || { echo "heavy-build-slot: another heavy build holds the slot after ${wait_s}s" >&2; exit 75; }
      slot_sleep
    done
  fi
  # Holding the slot stops new gates; wait for the running ones to finish (not the parked ones:
  # each only waits on a heavy build of its own).
  while [[ "$pool" == heavy && "$(slot_busy_unparked gate "$gate_slots")" != 0 ]]; do
    (($(date +%s) < deadline)) || { echo "heavy-build-slot: gates still running after ${wait_s}s" >&2; exit 75; }
    slot_sleep
  done
  export GATE_SLOT_KIND=heavy GRADLE_OPTS="${GRADLE_OPTS:+$GRADLE_OPTS }-Dorg.gradle.workers.max=$workers"
  export ORCHESTRATE_SLOT_HELD="$slot" ORCHESTRATE_SLOT_HOLDER=$$
  ORCHESTRATE_SLOT_START="$$ $(sed -n 4p "$slot/holder" 2>/dev/null || true)"
  export ORCHESTRATE_SLOT_START
fi
build_dirs_apply "$@"
if [[ "${HEAVY_BUILD_GRADLE_DAEMON:-0}" != 1 && "${GRADLE_OPTS:-}" != *org.gradle.daemon=* ]]; then
  export GRADLE_OPTS="${GRADLE_OPTS:+$GRADLE_OPTS }-Dorg.gradle.daemon=false"
fi
for w in "$@"; do
  [[ "$(basename -- "${w%% *}")" != cargo ]] || { cargo_jobs_export; break; }
done
# A cargo build that took cores here runs at a lower priority (nested ones already do).
pre=()
if ((${#tokens[@]})); then
  nice_n=${ORCHESTRATE_CARGO_NICE:-5}
  [[ "$nice_n" =~ ^[0-9]+$ ]] || { echo "heavy-build-slot: bad ORCHESTRATE_CARGO_NICE" >&2; exit 2; }
  ((nice_n == 0)) || pre=(nice -n "$nice_n")
fi
rc=0
if [[ -n "$env_file" && -f "$env_file" ]]; then
  ${pre[@]+"${pre[@]}"} bash -c "$(slot_env_run)" gate-env "$env_file" "${BUILD_ARGV[@]}" || rc=$?
else
  ${pre[@]+"${pre[@]}"} "${BUILD_ARGV[@]}" || rc=$?
fi
# stale_daemons: the Gradle and Kotlin daemons whose JDK spectra says is gone, one line each.
stale_daemons() {
  orch_spectra_require jvm 2>/dev/null || { echo "heavy-build-slot: spectra unavailable; could not check for a Gradle or Kotlin daemon on a missing JDK" >&2; return 0; }
  orch_spectra jvm --json 2>/dev/null | jq -r '.[]? | select((.main_class // "") | test("(GradleDaemon|KotlinCompileDaemon)$"))
    | select(.java_home_missing == true or .executable_deleted == true)
    | "heavy-build-slot: \(if (.main_class | test("Kotlin")) then "Kotlin" else "Gradle" end) daemon \(.pid) runs on a JDK that is gone (java.home \(.java_home // "?")\(if .executable_deleted then ", executable deleted" else "" end)): builds that reconnect to it fail, so this failure is likely the daemon. Let it idle out or stop PID \(.pid); never gradle --stop" ' >&2 2>/dev/null || true
}
if ((rc != 0)); then
  for w in "$@"; do
    case "$(basename -- "${w%% *}")" in gradle | gradlew) slot_release "$slot" $$; stale_daemons; break ;; esac
  done
fi
exit "$rc"
