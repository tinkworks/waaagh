#!/usr/bin/env bash
# Delete an Android virtual device (AVD) that this lane recorded creating, and no other (#669). The
# lane-safety hook refuses every rm under ~/.android; this is the one way to remove an AVD whose
# creation failed half-way (an empty NAME.avd, which avdmanager does not list).
#
# Usage: delete-avd.sh --record NAME
#        delete-avd.sh NAME
#   --record NAME   run it before `avdmanager create avd -n NAME`: records that this lane creates NAME.
#                   Refused when an AVD, or a leftover of one, has that name already, or when another
#                   lane whose worktree still exists has recorded it: choose another name.
#   NAME            delete the AVD: `avdmanager delete avd` when it is installed, then whatever is left
#                   of NAME.avd and NAME.ini in the AVD directory. Refused when this lane did not record
#                   NAME, when an emulator is running it, when NAME.avd is a symlink, or when NAME.ini
#                   names another directory. The record goes with the AVD.
# The lane is the linked git worktree of the working directory, or $WAAAGH_LANE_ROOT when the working
# directory is in it (a jj workspace). A main checkout is no lane: several agents share it. Delete the
# AVD before the worktree is removed; an AVD with no record is the owner's to delete.
# A device-lock.sh claim is not a record: lanes claim goldens and long-lived AVDs, too.
# Records: <state root>/avds/NAME (the state root is $ORCHESTRATE_STATE_DIR or ~/.claude/orchestrate):
# line 1 the worktree, line 2 the AVD directory. They are read and written under one lock, waited for
# $ORCHESTRATE_LEDGER_LOCK_WAIT seconds (default 60).
# AVD directory: $ANDROID_AVD_HOME; else $ANDROID_USER_HOME/avd; else .android/avd in
# $ANDROID_PREFS_ROOT, $ANDROID_SDK_HOME or $HOME.
# Exit: 0 recorded, or deleted | 1 the deletion failed, the record stays | 2 usage | 4 refused, nothing
#   changed | 7 another run holds the lock, or the records can't be written: nothing changed
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_ledger_lock.sh
source "$here/_ledger_lock.sh"

op=delete name=""
while (($#)); do
  case "$1" in
    -h | --help) orch_usage; exit 0 ;;
    --record) op=record; shift ;;
    -*) echo "delete-avd.sh: unknown argument: $1" >&2; exit 2 ;;
    *) [[ -z "$name" ]] || { echo "delete-avd.sh: one NAME at a time" >&2; exit 2; }
      name=$1; shift ;;
  esac
done
# avdmanager's own characters, without a leading dot or dash: never a path, `..` or an option.
[[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || { echo "delete-avd.sh: NAME is required: letters, digits, . _ and -, not starting with . or -" >&2; exit 2; }

refuse() { echo "refused: $1"; exit 4; }

# lane_root: this lane's worktree, resolved.
lane_root() {
  local top dirs
  if [[ -n "${WAAAGH_LANE_ROOT:-}" ]]; then
    top=$(cd -P "$WAAAGH_LANE_ROOT" 2>/dev/null && pwd) || return 1
    [[ "$(pwd -P)/" == "$top/"* ]] || return 1
    echo "$top"
    return
  fi
  dirs=$(git rev-parse --path-format=absolute --git-dir --git-common-dir 2>/dev/null) || return 1
  [[ "${dirs%%$'\n'*}" != "${dirs##*$'\n'}" ]] || return 1
  top=$(git rev-parse --show-toplevel 2>/dev/null) && (cd -P "$top" && pwd)
}
lane=$(lane_root) || refuse "$PWD is in no lane worktree, so no lane can own $name"

if [[ -n "${ANDROID_AVD_HOME:-}" ]]; then avds=$ANDROID_AVD_HOME
elif [[ -n "${ANDROID_USER_HOME:-}" ]]; then avds=$ANDROID_USER_HOME/avd
else avds=${ANDROID_PREFS_ROOT:-${ANDROID_SDK_HOME:-$HOME}}/.android/avd; fi
[[ "$avds" == /* ]] || { echo "delete-avd.sh: the AVD directory must be an absolute path: $avds" >&2; exit 2; }
# Resolved once it exists, so that a record made before the first AVD still matches.
real() { if [[ -d "$1" ]]; then (cd -P "$1" && pwd); else echo "$1"; fi; }
dir=$avds/$name.avd ini=$avds/$name.ini
records=$(orch_state_root)/avds rec=$(orch_state_root)/avds/$name

there() { [[ -e "$dir" || -L "$dir" || -e "$ini" || -L "$ini" ]]; }
# read_record: r_lane and r_avds from the record; 1 when there is none.
read_record() {
  r_lane="" r_avds=""
  [[ -f "$rec" ]] || return 1
  { read -r r_lane || true; read -r r_avds || true; } <"$rec"
}

record() {
  if there; then refuse "$name exists already in $avds: this lane did not create it, choose another name"; fi
  # No such AVD: an earlier record is stale, unless its lane may be about to create it.
  if read_record && [[ "$r_lane" != "$lane" && -d "$r_lane" ]]; then refuse "$name is recorded by the lane in $r_lane: choose another name"; fi
  printf '%s\n%s\n' "$lane" "$avds" >"$rec.new.$$"
  mv -f "$rec.new.$$" "$rec"
  echo "recorded $name: create it now"
}

# running: the emulator's lock on the AVD (a file, or a directory with a file pid) names a live process.
running() {
  local f pid
  for f in "$dir/hardware-qemu.ini.lock" "$dir/hardware-qemu.ini.lock/pid"; do
    [[ -f "$f" ]] || continue
    pid=""
    read -r pid <"$f" || true
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$pid" 2>/dev/null; then echo "$pid"; return 0; fi
  done
  return 1
}

delete() {
  local path="" pid tool
  read_record || refuse "no lane recorded creating $name: ask the owner to delete it"
  [[ "$r_lane" == "$lane" ]] || refuse "$name was recorded by the lane in $r_lane, not by $lane"
  [[ "$(real "$r_avds")" == "$(real "$avds")" ]] || refuse "$name was recorded in $r_avds, not in $avds"
  if ! there; then rm -f "$rec"; echo "deleted $name: it was gone already"; return 0; fi
  [[ ! -L "$dir" && ! -L "$ini" ]] || refuse "$name.avd or $name.ini in $avds is a symlink: ask the owner"
  # avdmanager deletes the directory the .ini names, which can be another AVD's.
  if [[ -f "$ini" ]]; then
    path=$(sed -n 's/^path[[:space:]]*=[[:space:]]*//p' "$ini" | tr -d '\r')
    [[ -z "$path" || "$(real "$path")" == "$(real "$dir")" ]] || refuse "$ini names another directory, $path: ask the owner"
  fi
  if pid=$(running); then refuse "an emulator (pid $pid) is running $name: stop it first"; fi
  tool=$(command -v avdmanager || true)
  # It does not know an AVD without its .ini or config.ini, so its failure is not the answer.
  if [[ -n "$tool" ]]; then
    ANDROID_AVD_HOME=$avds "$tool" delete avd -n "$name" </dev/null 8>&- ||
      echo "delete-avd.sh: avdmanager did not delete $name; removing its files" >&2
  fi
  rm -rf -- "$dir" || true
  rm -f -- "$ini" || true
  if there; then echo "delete-avd.sh: $name is still in $avds" >&2; exit 1; fi
  rm -f "$rec"
  echo "deleted $name"
}

mkdir -p "$records"
# In a dot directory: no NAME starts with a dot, so no record can be the lock.
ledger_locked "$records/.lock" "$op"
