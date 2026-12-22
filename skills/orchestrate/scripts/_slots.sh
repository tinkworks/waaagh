#!/usr/bin/env bash
# Host-wide counting semaphores for gate-slot.sh, heavy-build-slot.sh and boot-slot.sh.
# Source, do not execute. (The process-cwd listing is _lib.sh's proc_cwds, from spectra, #331.)
# A slot is a directory (mkdir is atomic) holding "holder": PID, process start time as `ps` prints it in the
# holder's time zone and locale, label, that start time in UTC and the C locale, and on Linux a fifth line
# with /proc's form of it (_proc_start.sh). The last of these is the one compared (start_id): a set clock
# moves what ps says on Linux, not /proc's form (#874). Older copies of this file share the slots, so the
# other lines stay: they compare the fourth (#867) or, before that, the second as text, and can still take
# a live holder for gone once the clock is set. start_alike reads what the oldest write.
# A holder whose PID is gone, or whose PID now belongs to a different process (start time or boot differs),
# is stale: its slot is renamed away atomically (mv) and taken. A live PID whose start time cannot be
# read (ps failed under load, now or at claim time) is live: nothing sweeps a slot it cannot disprove.
# Sweeping and claiming run under a per-pool lock (a flock on POOL/.lock.flock, fd 8, and under it
# the directory POOL/.lock; see slot_lock), so a sweeper never acts on a verdict about a slot that was
# claimed since (#236): every process that makes or moves a slot dir holds it, and slot_release
# removes only its own live claim, which no sweeper judges stale (models/slots-lock, #524). The
# holder is hard-linked into place (ln fails if one exists), and a claim whose slot vanished
# mid-write retries instead of running unslotted.
# Re-entrancy (#313): both wrappers export the slot they hold to their command
# (ORCHESTRATE_SLOT_HELD, the slot dir, and ORCHESTRATE_SLOT_HOLDER, the PID). A wrapper started
# inside that command finds the marker with slot_held and runs inside the ancestor's slot instead of
# waiting on it: a holder waiting on itself is alive, so stale-holder reclaim never frees it. The
# marker counts only while that PID still holds that slot, so one inherited by a process that
# outlived its wrapper is ignored. ORCHESTRATE_SLOT_START, "PID START", is the holder's UTC start
# time from its holder file: a later wrapper given the same PID and slot is not taken for the ancestor (#820).
# A START of another PID is an older wrapper's and says nothing.
# Nothing here kills a process.

slot_root() { echo "${ORCHESTRATE_SLOT_DIR:-${ORCHESTRATE_STATE_DIR:-$HOME/.claude/orchestrate}/slots}"; }

# proc_start, proc_start_utc, proc_boot and proc_look: when a process started.
# shellcheck source=_proc_start.sh
source "${BASH_SOURCE[0]%/*}/_proc_start.sh"

# start_alike OLD UTC: OLD, a start time in an unknown time zone and locale, can be the time UTC. Zones
# are quarter hours apart, so the minutes agree modulo 15 and the seconds exactly; the years differ by
# at most one. A reused PID passes by chance once in 900 times: its slot then waits for that process.
start_alike() {
  local hms='[0-9]{1,2}[:.]([0-9]{2})[:.]([0-9]{2})' year='(^|[^0-9+-])([0-9]{4})([^0-9]|$)' m s y
  [[ "$1" != "$2" ]] || return 0
  [[ "$2" =~ $hms ]] || return 1
  m=${BASH_REMATCH[1]} s=${BASH_REMATCH[2]}
  [[ "$1" =~ $hms ]] || return 1
  ((10#$m % 15 == 10#${BASH_REMATCH[1]} % 15)) && [[ "$s" == "${BASH_REMATCH[2]}" ]] || return 1
  [[ "$2" =~ $year ]] || return 0
  y=${BASH_REMATCH[2]}
  [[ "$1" =~ $year ]] || return 0
  y=$((10#$y - 10#${BASH_REMATCH[2]}))
  ((y >= -1 && y <= 1))
}

# start_same PID OLD ID: the live process PID can be the one recorded with these start times: OLD as ps
# printed it in the holder's time zone, ID in either form of _proc_start.sh. Either may be empty; ID is
# empty in an older copy's record. A time that cannot be read, then or now, says yes; so does an OLD
# with no h:m:s in it (ps in Korean) and one that ps prints the same here (a zone off the quarter hours).
start_same() {
  local now hms='[0-9][:.][0-9]{2}[:.][0-9]{2}'
  [[ -n "$2$3" ]] || return 0
  case "$3" in
    "boot "*) proc_look "$1" "$3"; now=${look_start:-} ;;
    *) now=$(proc_start_utc "$1") ;;
  esac
  [[ -n "$now" ]] || return 0
  if [[ -n "$3" ]]; then [[ "$now" == "$3" ]]; return; fi
  [[ "$2" =~ $hms ]] || return 0
  start_alike "$2" "$now" || [[ "$(proc_start "$1")" == "$2" ]]
}

# start_id FILE UTC BOOT: the start time to compare from a record: its line BOOT when that has /proc's form
# and this host has a Linux /proc to compare it with, else its line UTC (empty in the oldest copies' records).
start_id() {
  local boot=""
  [[ ! -r "${ORCHESTRATE_PROC_ROOT:-/proc}/sys/kernel/random/boot_id" ]] || boot="${3}{/^boot [0-9A-Za-z-][0-9A-Za-z-]* [0-9][0-9]*\$/h;};"
  sed -n "${2}h;$boot\${x;p;}" "$1" 2>/dev/null || true
}

# slot_live DIR: the slot's holder is a running process (the same one that claimed it, as far as
# can be told: a start time that cannot be read, then or now, does not make a live PID stale).
slot_live() {
  local pid start
  [[ -f "$1/holder" ]] || return 1
  pid=$(sed -n 1p "$1/holder" 2>/dev/null || true)
  start=$(sed -n 2p "$1/holder" 2>/dev/null || true)
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  start_same "$pid" "$start" "$(start_id "$1/holder" 4 5)"
}

# The pool lock (#524): a kernel flock on POOL/.lock.flock, on fd 8 (fd 9 is the flock of
# shared-build.sh, which sources this file, and of hold.sh and main-sync.sh; nothing that sources
# this file may use fd 8), and, held under it, the directory POOL/.lock with files start (as the
# holder's: the ps line, its UTC form, on Linux /proc's form) and pid: the process that holds both
# (slot_try's own process, a $(...) subshell in the wrappers).
# Only the flock holder judges or removes the directory, after re-reading it, so two waiters never
# both break it and a verdict on a lock that changed hands is never acted on. The directory is
# stale when its pid is gone, or alive with another start time; a pid without a start time (an
# older copy's lock) or no pid at all, when it is also over a minute old. A live holder with a
# start time is never broken. The directory is released, and broken, by renaming it to a tombstone
# first (slot_lock_bury, #531). The kernel drops the flock when its process ends, SIGKILL included;
# slot_unlock closes fd 8 before slot_try returns, so no wrapper's command ever holds it.
slot_flock_try() { perl -MFcntl=:flock -e 'open(my $f, ">&=", 8) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1'; }

# slot_lock_busy LOCKDIR (with the flock held): 0 while the lock is a live holder's, or young and
# not provably dead; 1 when it is gone or was just removed, so the caller runs mkdir again.
slot_lock_busy() {
  local lock=$1 p s u p2 s2 u2
  [[ -d "$lock" ]] || return 1
  p=$(sed -n 1p "$lock/pid" 2>/dev/null || true) s=$(sed -n 1p "$lock/start" 2>/dev/null || true)
  u=$(start_id "$lock/start" 2 3)
  if [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null; then
    if [[ -n "$s$u" ]]; then
      ! start_same "$p" "$s" "$u" || return 0
    else
      [[ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]] || return 0
    fi
  elif ! [[ "$p" =~ ^[0-9]+$ ]]; then
    [[ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]] || return 0
  fi
  # Remove it only while it is still the lock judged, and holds nothing else (else leave it, and wait).
  p2=$(sed -n 1p "$lock/pid" 2>/dev/null || true) s2=$(sed -n 1p "$lock/start" 2>/dev/null || true)
  u2=$(start_id "$lock/start" 2 3)
  [[ "$p2" == "$p" && "$s2" == "$s" && "$u2" == "$u" ]] || return 0
  [[ -z "$(find "$lock" -mindepth 1 -maxdepth 1 ! -name pid ! -name start 2>/dev/null)" ]] || return 0
  slot_pause lockbreak
  slot_lock_bury "$lock" || return 0
  return 1
}

# slot_lock_bury LOCKDIR (with the flock held): rename the lock dir to a tombstone,
# LOCKDIR.dead.<pid>.<random>, in one step, then remove the tombstone. A process killed between the
# two leaves a tombstone, which nobody waits on, never a pid-less lock that blocks every wrapper for
# a minute (#531); the next flock holder sweeps it (slot_lock_sweep).
slot_lock_bury() {
  local t="$1.dead.${slot_me:-$$}.$RANDOM"
  mv "$1" "$t" 2>/dev/null || return 1
  slot_pause bury
  rm -rf "$t"
}

# slot_lock_sweep LOCKDIR (on taking the flock): remove the tombstones of processes killed mid-bury.
# Every process holds the flock while it buries, so a tombstone the flock holder sees is no live one's.
slot_lock_sweep() {
  local t
  for t in "$1".dead.*; do [[ ! -d "$t" ]] || rm -rf "$t"; done
}

# slot_lock POOLDIR: take the pool's sweep/claim lock (about 1 s of tries); 1 if still busy (fd 8
# is then closed). Sets slot_me and slot_mystart, the holder written into the lock.
slot_lock() {
  local lock="$1/.lock" _ rc flocked=no said=no boot
  { exec 8>>"$1/.lock.flock"; } 2>/dev/null || return 1
  # This process's own pid, also in a $(...) subshell; bash 3.2 has no BASHPID.
  slot_me=${BASHPID:-$(exec sh -c 'echo "$PPID"')}
  slot_mystart=$(proc_start "$slot_me") boot=$(proc_boot "$slot_me")
  for _ in $(seq 1 20); do
    if [[ "$flocked" == no ]]; then
      rc=0; slot_flock_try || rc=$?
      ((rc <= 1)) || break
      ((rc == 1)) || { flocked=yes; slot_lock_sweep "$lock"; }
    fi
    if [[ "$flocked" == yes ]]; then
      if mkdir "$lock" 2>/dev/null; then
        # start first: a process killed before its pid write leaves a pid-less lock, judged by age.
        { printf '%s\n' "$slot_mystart" "$(proc_start_utc "$slot_me")" ${boot:+"$boot"} >"$lock/start" && printf '%s\n' "$slot_me" >"$lock/pid"; } 2>/dev/null && return 0
        slot_lock_bury "$lock" || true
        break
      fi
      slot_lock_busy "$lock" || continue
    fi
    [[ "$said" == yes ]] || { slot_pause lockwait nowait; said=yes; }
    sleep 0.05 8>&-
  done
  exec 8>&-
  return 1
}

# slot_unlock POOLDIR: drop the lock directory while it is still this process's, then the flock.
slot_unlock() {
  local lock="$1/.lock"
  local p s
  p=$(sed -n 1p "$lock/pid" 2>/dev/null || true) s=$(sed -n 1p "$lock/start" 2>/dev/null || true)
  if [[ -n "${slot_me:-}" && "$p" == "$slot_me" && "$s" == "${slot_mystart:-}" ]]; then slot_lock_bury "$lock" || true; fi
  exec 8>&- # the kernel drops the flock
}

# slot_try POOL N PID LABEL: take a free (or stale) slot of POOL for PID; prints the slot dir.
slot_try() {
  # A line break in the label would move the lines below it.
  local pool n=$2 pid=$3 label=${4//$'\n'/ } i d tomb _ lost rc=1 boot
  pool="$(slot_root)/$1" boot=$(proc_boot "$3")
  mkdir -p "$pool"
  slot_lock "$pool" || return 1
  for _ in 1 2 3; do
    lost=no
    for ((i = 1; i <= n; i++)); do
      d="$pool/slot-$i"
      if [[ -d "$d" ]] && ! slot_live "$d"; then
        # Holder-less and young: a claim still being written by someone who broke the lock. Leave it.
        if [[ -f "$d/holder" ]] || [[ -n "$(find "$d" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
          tomb="$pool/.stale-$i-$$-$RANDOM"
          slot_pause sweep
          if mv "$d" "$tomb" 2>/dev/null; then rm -rf "$tomb"; fi
        fi
      fi
      if mkdir "$d" 2>/dev/null; then
        slot_pause claim
        # Written aside and hard-linked in (ln fails if a holder exists), so no reader ever sees a
        # half-written holder and no claim overwrites another's.
        if { printf '%s\n' "$pid" "$(proc_start "$pid")" "$label" "$(proc_start_utc "$pid")" ${boot:+"$boot"} >"$d/.holder-$pid"; } 2>/dev/null &&
          ln "$d/.holder-$pid" "$d/holder" 2>/dev/null; then
          rm -f "$d/.holder-$pid"
          echo "$d"
          rc=0
          break 2
        fi
        rm -f "$d/.holder-$pid" 2>/dev/null || true
        lost=yes # the slot was swept out from under this claim: scan again
      fi
    done
    [[ "$lost" == yes ]] || break
  done
  slot_unlock "$pool"
  return "$rc"
}

# slot_busy POOL N: how many slots of POOL a live process holds.
slot_busy() {
  local pool n=$2 i c=0
  pool="$(slot_root)/$1"
  for ((i = 1; i <= n; i++)); do slot_live "$pool/slot-$i" && c=$((c + 1)); done
  echo "$c"
}

# slot_marked DIR PID START: PID holds DIR, alive, and is the process a marker named: START ("PID
# START-TIME", may be empty) agrees with the holder file wherever both give this PID's start time.
slot_marked() {
  local start
  [[ "$(sed -n 1p "$1/holder" 2>/dev/null || true)" == "$2" ]] && slot_live "$1" || return 1
  [[ "$3" == "$2 "?* ]] || return 0
  start=$(sed -n 4p "$1/holder" 2>/dev/null || true)
  [[ -z "$start" || "$3" == "$2 $start" ]]
}

# slot_held: prints the pool (gate or heavy) of the slot an ancestor wrapper holds for this process,
# from the marker it exported; returns 1 when there is none or it is no longer true.
slot_held() {
  local d=${ORCHESTRATE_SLOT_HELD:-} pid=${ORCHESTRATE_SLOT_HOLDER:-}
  [[ -n "$d" && "$pid" =~ ^[0-9]+$ && "$d" == "$(slot_root)"/*/slot-* && -f "$d/holder" ]] || return 1
  slot_marked "$d" "$pid" "${ORCHESTRATE_SLOT_START:-}" || return 1
  basename -- "$(dirname -- "$d")"
}

# trial_held: the same for the timing run (trial-slot.sh --alone) an ancestor holds, from the
# marker it keeps in ORCHESTRATE_TRIAL_HELD/HOLDER/START beside the slot marker. A gate or heavy build
# inside the trial replaces the slot marker with its own; this one stays, so a cargo build further
# down still nests in the trial's tokens. Returns 1 when there is none or it is no longer true.
trial_held() {
  local d=${ORCHESTRATE_TRIAL_HELD:-} pid=${ORCHESTRATE_TRIAL_HOLDER:-}
  [[ -n "$d" && "$pid" =~ ^[0-9]+$ && "$d" == "$(slot_root)"/cargo/slot-* && -f "$d/holder" ]] || return 1
  slot_marked "$d" "$pid" "${ORCHESTRATE_TRIAL_START:-}"
}

# First come, first served between cargo builds and timing runs (#820). A build that has to wait puts
# a file in the cargo-wait folder, named by its PID: its start time in UTC, the second it came, and on
# Linux /proc's form of the start time, the one compared there. A timing run names the second it came in
# its cargo-drain holder's label ("trial-alone since=EPOCH"). Its drain holds back only the builds that
# came in that second or later, and it takes no core while an earlier build waits. So a stream of timing
# runs cannot keep a build out.
# cargo_wait_enter EPOCH / cargo_wait_leave: this process's file.
cargo_wait_enter() {
  local dir boot
  dir="$(slot_root)/cargo-wait" boot=$(proc_boot $$)
  mkdir -p "$dir" 2>/dev/null || return 0
  { printf '%s\n' "$(proc_start_utc $$)" "$1" ${boot:+"$boot"} >"$dir/.$$" && mv -f "$dir/.$$" "$dir/$$"; } 2>/dev/null || true
}
cargo_wait_leave() { rm -f "$(slot_root)/cargo-wait/$$" 2>/dev/null || true; }
# cargo_wait_before EPOCH: a live build that came before EPOCH waits. Files of ended builds are removed.
cargo_wait_before() {
  local f pid came rc=1
  for f in "$(slot_root)"/cargo-wait/*; do
    [[ -f "$f" ]] || continue
    pid=${f##*/} came=$(sed -n 2p "$f" 2>/dev/null || true)
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    if ! kill -0 "$pid" 2>/dev/null || ! start_same "$pid" "" "$(start_id "$f" 1 3)"; then rm -f "$f" 2>/dev/null || true; continue; fi
    [[ ! "$came" =~ ^[0-9]+$ ]] || ((came >= $1)) || rc=0
  done
  return "$rc"
}
# cargo_drained EPOCH: a timing run holds the drain, and a build that came at EPOCH waits for it.
cargo_drained() {
  local d since
  d="$(slot_root)/cargo-drain/slot-1"
  slot_live "$d" || return 1
  since=$(sed -n '3s/.* since=//p' "$d/holder" 2>/dev/null || true)
  [[ ! "$since" =~ ^[0-9]+$ ]] || (($1 >= since))
}

# Exclusive classes (#396): class NAME is a one-slot pool, class-NAME, beside gate and heavy, so
# its holder runs alone among the commands of that class on this host (a shared local database, a
# port, a generator's output). gate-slot.sh holds it with its gate slot. Its re-entrancy marker is
# ORCHESTRATE_CLASS_HELD, "NAME=PID" words, one per class an ancestor wrapper holds.
slot_class_ok() { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]*$ && ${#1} -le 40 ]]; }

# slot_class_held NAME: an ancestor wrapper holds class NAME for this process, and still does.
slot_class_held() {
  local e pid d
  d="$(slot_root)/class-$1/slot-1"
  for e in ${ORCHESTRATE_CLASS_HELD:-}; do
    [[ "${e%%=*}" == "$1" ]] || continue
    pid=${e#*=}
    [[ "$pid" =~ ^[0-9]+$ && "$(sed -n 1p "$d/holder" 2>/dev/null || true)" == "$pid" ]] && slot_live "$d" && return 0
  done
  return 1
}

# slot_holder_desc DIR: "<label> pid <PID>" of a slot's holder, or "a claim in progress".
slot_holder_desc() {
  local pid label
  pid=$(sed -n 1p "$1/holder" 2>/dev/null || true) label=$(sed -n 3p "$1/holder" 2>/dev/null || true)
  if [[ -n "$pid" ]]; then echo "${label:-?} pid $pid"; else echo "a claim in progress"; fi
}

# slot_parked DIR: a heavy build started inside this gate's command is waiting for, or running in,
# the heavy slot (DIR/parked holds its PID, and it is alive). The gate only waits on that build.
slot_parked() {
  local pid
  pid=$(cat "$1/parked" 2>/dev/null || true)
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

# slot_busy_unparked POOL N: as slot_busy, without the parked slots.
slot_busy_unparked() {
  local pool n=$2 i c=0
  pool="$(slot_root)/$1"
  for ((i = 1; i <= n; i++)); do
    if slot_live "$pool/slot-$i" && ! slot_parked "$pool/slot-$i"; then c=$((c + 1)); fi
  done
  echo "$c"
}

# slot_release DIR PID: free the slot if PID still holds it.
slot_release() {
  local pid
  [[ -n "${1:-}" && -f "$1/holder" ]] || return 0
  pid=$(sed -n 1p "$1/holder" 2>/dev/null || true)
  [[ "$pid" == "$2" ]] && rm -rf "$1"
  return 0
}

# slot_pause POINT [nowait]: test-only. With SLOT_TEST_PAUSE=POINT[,POINT...]:DIR naming POINT, mark
# DIR/POINT.reached and, unless nowait, wait (bounded, 10 s) for DIR/POINT.go.
# Points: sweep (stale verdict made, before the move), claim (slot dir made, before the holder),
# lockwait (pool lock found busy; never waits), lockbreak (the flock holder judged the pool lock
# dir dead and re-read it, before the removal), bury (the pool lock dir renamed to its tombstone,
# before the tombstone's removal).
slot_pause() {
  local spec=${SLOT_TEST_PAUSE:-} _
  [[ "$spec" == *:* && ",${spec%%:*}," == *",$1,"* ]] || return 0
  touch "${spec#*:}/$1.reached"
  [[ "${2:-}" != nowait ]] || return 0
  for _ in $(seq 1 200); do [[ -e "${spec#*:}/$1.go" ]] && return 0; sleep 0.05 8>&-; done
}

# Waits poll every SLOT_POLL seconds (default 2) up to a deadline; nothing waits unbounded. A whole number
# of seconds varies by up to a quarter either way, so waiters that started together drift apart (#820).
slot_sleep() {
  local p=${SLOT_POLL:-2} ms
  if [[ "$p" =~ ^[1-9][0-9]{0,5}$ ]]; then
    ms=$((p * (750 + RANDOM % 501)))
    p=$(printf '%d.%03d' $((ms / 1000)) $((ms % 1000)))
  fi
  sleep "$p"
}

# slot_env_run: prints the script of `bash -c "$(slot_env_run)" gate-env FILE CMD...`: CMD after sourcing
# the gate environment FILE, which may lower the build's jobs and test threads but not raise them past
# the cores the build took (#820).
slot_env_run() {
  cat <<'EOF'
_caps="${CARGO_BUILD_JOBS:-}/${NEXTEST_TEST_THREADS:-}/${RUST_TEST_THREADS:-}"
source "$1"; shift
IFS=/ read -r _j _n _r <<<"$_caps"
_cap() {
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || return 0
  [[ "${!1:-}" =~ ^[1-9][0-9]*$ ]] && ((${!1} <= $2)) || export "$1=$2"
}
_cap CARGO_BUILD_JOBS "$_j"; _cap NEXTEST_TEST_THREADS "$_n"; _cap RUST_TEST_THREADS "$_r"
unset -f _cap; unset _caps _j _n _r
"$@"
EOF
}
