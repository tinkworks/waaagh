#!/usr/bin/env bash
# Source, do not execute: free disk space and its two floors (#812), for host-load.sh (the disk row),
# gate-slot.sh (disk_gate) and worktree-gc.sh.
# Free space is the "Available" column of POSIX `df -Pk`, what a build can write right now:
#   macOS  the APFS container's free space. It leaves out purgeable space (caches and snapshots that
#          macOS may drop later), which Finder adds to its number: a write can fail before the purge.
#   Linux  what an unprivileged user may still write. It leaves out the blocks reserved for root
#          (5% by default on ext4), which df's Size minus Used would count as free.
# Settings, in GB (1024^3 bytes), read from the environment; 0 turns a floor off:
#   ORCHESTRATE_DISK_FLOOR_GB    HOLD below it: no new lane. Default: the smaller of 100 GB and 5% of
#                                the volume, so that a small disk is not held for ever.
#   ORCHESTRATE_DISK_BACKOFF_GB  BACKOFF below it: no new build. Default: half of the floor.
# ORCHESTRATE_DF names the df command (tests). Free space that cannot be read holds nothing.

# disk_read DIR: sets DISK_FREE_GB and DISK_TOTAL_GB (one decimal, rounded down) and DISK_MOUNT for
# the volume of DIR, or of its nearest parent that exists; returns 1 when df gives no reading.
disk_read() {
  local d=$1 row
  DISK_FREE_GB=unknown DISK_TOTAL_GB=unknown DISK_MOUNT=-
  while [[ -n "$d" && ! -e "$d" ]]; do case "$d" in */*) d=${d%/*} ;; *) d=. ;; esac; done
  # The device name and the mount point may hold spaces: find the four numbers, the last with a %.
  row=$(LC_ALL=C "${ORCHESTRATE_DF:-df}" -Pk "${d:-/}" 2>/dev/null | awk '
    NR > 1 && !n && match($0, / [0-9]+ +-?[0-9]+ +-?[0-9]+ +[0-9]+% /) {
      m = substr($0, RSTART + RLENGTH); sub(/^ +/, "", m); split(substr($0, RSTART + 1, RLENGTH), f, / +/); n = 1
      if (f[1] > 0) printf "%.1f\t%.1f\t%s\n", int((f[3] > 0 ? f[3] : 0) / 104857.6) / 10, int(f[1] / 104857.6) / 10, m
    }') || return 1
  [[ -n "$row" ]] || return 1
  IFS=$'\t' read -r DISK_FREE_GB DISK_TOTAL_GB DISK_MOUNT <<<"$row"
}

# shellcheck disable=SC2034  # DISK_FLOOR_GB is read by host-load.sh
# disk_floors: sets DISK_FLOOR_GB and DISK_BACKOFF_GB from the settings and DISK_TOTAL_GB (disk_read
# first); returns 2, with a message, when a setting is not a number.
disk_floors() {
  local v
  for v in "${ORCHESTRATE_DISK_FLOOR_GB:-0}" "${ORCHESTRATE_DISK_BACKOFF_GB:-0}"; do
    [[ "$v" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
      { echo "${0##*/}: ORCHESTRATE_DISK_FLOOR_GB and ORCHESTRATE_DISK_BACKOFF_GB need a number of GB, not: $v" >&2; return 2; }
  done
  read -r DISK_FLOOR_GB DISK_BACKOFF_GB < <(awk -v t="$DISK_TOTAL_GB" -v f="${ORCHESTRATE_DISK_FLOOR_GB:-}" -v b="${ORCHESTRATE_DISK_BACKOFF_GB:-}" 'BEGIN {
    if (f == "") f = (t + 0 > 0 && t * 0.05 < 100) ? t * 0.05 : 100
    if (b == "") b = f / 2
    print int(f * 10 + 0.5) / 10, int(b * 10 + 0.5) / 10 }')
}

# disk_below GB: the free space was read and is under GB.
disk_below() { [[ "$DISK_FREE_GB" != unknown ]] && awk -v a="$DISK_FREE_GB" -v b="$1" 'BEGIN { exit !(a + 0 < b + 0) }'; }

# disk_light CMD...: CMD frees space or writes almost nothing, told from its words alone. Anything
# else, a script or an `sh -c` string included, may build, so it is not light.
disk_light() {
  local w skip=0
  while [[ "${1:-}" == env || "${1:-}" == *=* ]]; do shift; done
  w=${1:-}; w=${w##*/}
  (($# == 0)) || shift
  case "$w" in
    rm | rmdir | du | df | ls | find | git | gh | jq | rg | grep | shellcheck | actionlint | rustfmt | true | false | echo) return 0 ;;
    worktree-gc.sh | wt-cleanup.sh | campaign-gc.sh | host-load.sh) return 0 ;;
    gradle | gradlew)   # only cleaning, or stopping its daemon
      (($#)) || return 1
      for w in "$@"; do case "$w" in clean | *:clean | --stop | -q | --quiet | --offline) ;; *) return 1 ;; esac; done
      return 0 ;;
    cargo)
      for w in "$@"; do
        if ((skip)); then skip=0; continue; fi
        case "$w" in
          -C | -Z | --config | --color | --manifest-path) skip=1 ;;
          +* | -*) ;;
          clean | fmt | metadata | tree | deny | machete | pkgid | locate-project) return 0 ;;
          *) return 1 ;;
        esac
      done
      return 0 ;;   # no subcommand: --version, --help
  esac
  return 1
}

# disk_gate CMD...: gate-slot.sh's check. Below the lower floor on the working directory's volume,
# says why and exits 75 (not started, try later: as for no slot), unless CMD is light or runs inside
# a gate that has started already, which may finish (needs _slots.sh).
disk_gate() {
  local dir
  disk_read "$PWD" || return 0
  disk_floors || exit 2
  disk_below "$DISK_BACKOFF_GB" || return 0
  if disk_light "$@" || [[ -n "${WAAAGH_BUILD_GRANT:-}" ]] || slot_held >/dev/null 2>&1; then return 0; fi
  dir=$(cd "${BASH_SOURCE[0]%/*}" && pwd)
  echo "gate-slot: disk nearly full: $DISK_FREE_GB GB free on $DISK_MOUNT, under the $DISK_BACKOFF_GB GB a build needs to start (ORCHESTRATE_DISK_BACKOFF_GB; 0 turns this off). Not started: $*" >&2
  echo "gate-slot: to free space: '$dir/worktree-gc.sh' targets --all (lists the build folders of finished lanes; --apply deletes them). Commands that free space, such as cargo clean, still run here." >&2
  exit 75
}
