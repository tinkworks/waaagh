#!/bin/sh
# When a process started: what tells it from a later one with the same PID. Source, do not execute.
# _slots.sh sources this file, and so does pr-watch.sh, also in the `sh` that records a gh: keep it
# to what dash runs, with no `local` (the look_* names are its own).
#
# A start time has one of two forms:
#   boot <boot id> <ticks>     Linux: /proc's boot id and field 22 of /proc/PID/stat, the clock ticks
#                              from boot to the start. Neither moves when the clock is set.
#   Tue Dec 22 20:37:45 2026   elsewhere: `ps -o lstart`, in UTC and the C locale. On Linux ps works
#                              it out from the boot time, so there it moves with the clock (#870).
# Compare two of the same form only: proc_look PID START answers in START's.
# ORCHESTRATE_PROC_ROOT (tests): read this folder in place of /proc.

# shellcheck disable=SC2034 # read by the scripts that source this file
look_start="" look_stat="" look_ppid=""

# proc_start PID: as ps prints it in the caller's time zone and locale. For older copies only.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//; s/  */ /g' || true; }
# proc_start_utc PID: the second form.
proc_start_utc() { LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//; s/  */ /g' || true; }

# proc_stat_look BOOT_ID STAT: set look_start, look_stat and look_ppid from the text of a
# /proc/PID/stat; leave them empty when either is not what Linux writes. The command's name, field
# 2, may hold spaces, newlines and parentheses: the fields are counted from the last ")".
proc_stat_look() {
  look_start="" look_stat="" look_ppid=""
  case "$1" in "" | *[!0-9A-Za-z-]*) return 0 ;; esac
  case "$2" in *") "*) ;; *) return 0 ;; esac
  look_boot=$1 look_out=${2##*") "}
  case "$look_out" in *[!0-9A-Za-z\ -]*) return 0 ;; esac
  # shellcheck disable=SC2086 # split into words; nothing left in it can match a file
  set -- $look_out
  [ $# -ge 20 ] || return 0
  case "${20}" in *[!0-9]*) return 0 ;; esac
  look_start="boot $look_boot ${20}" look_stat=$1 look_ppid=$2
}

# proc_look PID [START]: set look_start (when PID started, in START's form, else in the best one here),
# look_stat (its state; Z: ended, not reaped yet) and look_ppid. All three are empty when it is gone or
# this host cannot say.
proc_look() {
  look_start="" look_stat="" look_ppid=""
  case "${2:-boot }" in
    "boot "*)
      look_boot=""
      { read -r look_boot <"${ORCHESTRATE_PROC_ROOT:-/proc}/sys/kernel/random/boot_id"; } 2>/dev/null || true
      if [ -n "$look_boot" ]; then
        look_out=$(cat "${ORCHESTRATE_PROC_ROOT:-/proc}/$1/stat" 2>/dev/null) || look_out=""
        proc_stat_look "$look_boot" "$look_out"
      fi
      [ -z "$look_start" ] && [ -z "${2:-}" ] || return 0 ;;
  esac
  look_out=$(LC_ALL=C TZ=UTC0 ps -o lstart= -o stat= -o ppid= -p "$1" 2>/dev/null) || look_out=""
  case "$look_out" in *[*?[]*) return 0 ;; esac
  # shellcheck disable=SC2086 # split into words; nothing in it can match a file
  set -- $look_out
  [ $# -eq 7 ] || return 0
  # shellcheck disable=SC2034 # as above
  look_start="$1 $2 $3 $4 $5" look_stat=$6 look_ppid=$7
}

# proc_record PID: print what a file records of it: "PID START" with ps's UTC form (all that an older
# pr-watch.sh reads), then on Linux a line with the boot form, the one compared.
proc_record() {
  proc_look "$1"
  case "$look_start" in
    "boot "*) printf '%s %s\n%s\n' "$1" "$(proc_start_utc "$1")" "$look_start" ;;
    *) printf '%s %s\n' "$1" "$look_start" ;;
  esac
}

# proc_id PID: print its start time in the best form here; nothing when it is gone or cannot be read.
proc_id() { (proc_look "$1"; [ -z "$look_start" ] || printf '%s\n' "$look_start"); }
# proc_boot PID: the same in the first form only; nothing where there is no Linux /proc.
proc_boot() { (proc_look "$1" "boot "; [ -z "$look_start" ] || printf '%s\n' "$look_start"); }
