#!/usr/bin/env bats
# When a process started (_proc_start.sh, #870), and the locks judged by it: hold.sh, lane-claim.sh,
# shared-build.sh and device-lock.sh. A live holder's lock is never free, whatever the time zone and locale
# of the two, a set clock on Linux or an unreadable start time; a dead or reused PID's is. Linux's
# /proc is a folder of files written here in its format (ORCHESTRATE_PROC_ROOT); one case reads the real
# one where there is one. Run: bats scripts/proc-start.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export T ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_BUILD_ROOT="$T/build" ORCHESTRATE_PROC_ROOT="$T/proc" \
    ORCHESTRATE_LANE_CLAIM_WAIT=1 ORCHESTRATE_DEVICE_LOCK_WAIT=1
  unset ORCHESTRATE_DEVICE_LOCK_DIR ORCHESTRATE_LANE_CLASS ORCHESTRATE_BUILD_SHARE ORCHESTRATE_NOW TZ
  ST="$ORCHESTRATE_STATE_DIR/o__r"
  mkdir -p "$ST" "$T/bin"
  export PATH="$T/bin:$PATH"
  stub_spectra   # shared-build.sh asks who works in a tree
  # The scripts wait for a held lock a number of times, not until a time: here each wait is no wait.
  printf '#!/bin/sh\nexit 0\n' >"$T/bin/sleep"
  chmod +x "$T/bin/sleep"
  BOOT=0b7a4c1e-93f5-4b0e-8d5f-6f2f6d1f0a11
  source "$SCRIPTS/_slots.sh"
}

lstart() { ps -o lstart= -p "$1" | sed 's/^ *//; s/ *$//; s/  */ /g'; }
# linux PID TICKS [NAME]: a Linux /proc in $T/proc on which PID started TICKS after boot.
linux() {
  mkdir -p "$T/proc/sys/kernel/random" "$T/proc/$1"
  echo "$BOOT" >"$T/proc/sys/kernel/random/boot_id"
  printf '%s (%s) S 41 %s %s 34816 512 4194304 1093 2210 0 3 1 0 2 0 20 0 1 0 %s 8204288 1008 18446744073709551615 94188 94999 140731 0 0 0 65536 3686404 1266761467 1 0 0 17 5 0 0 0 0 0 95310 95359 95867 140736 140741 140741 140744 0\n' \
    "$1" "${3:-bash}" "$1" "$1" "$2" >"$T/proc/$1/stat"
}
# ps_says TEXT: every ps call for one PID's start time prints TEXT (as after a set clock); with none, it fails.
ps_says() {
  cat >"$T/bin/ps" <<STUB
#!/bin/sh
case "\$*" in
  "-o lstart= -o stat= -o ppid= -p "*) [ -n "$1" ] || exit 1; echo "$1 S 41"; exit 0 ;;
  "-o lstart= -p "*) [ -n "$1" ] || exit 1; echo "$1"; exit 0 ;;
esac
exec /bin/ps "\$@"
STUB
  chmod +x "$T/bin/ps"
}

@test "Linux: start, state and parent are read from /proc, whatever the command is called" {
  for sh in bash sh dash; do
    command -v "$sh" >/dev/null || continue
    for name in bash 'tmux: server' 'a) S 1 (b' '((x))' $'two\nlines) R 7' '*'; do
      linux 700 123456 "$name"
      run "$sh" -c '. "$1"; proc_look 700; echo "$look_start|$look_stat|$look_ppid"; proc_id 700' _ "$SCRIPTS/_proc_start.sh"
      [ "$output" = "boot $BOOT 123456|S|41
boot $BOOT 123456" ] || { echo "$sh, $name: $output"; false; }
    done
  done
}

@test "Linux: the real /proc agrees with a second reading of it" {
  unset ORCHESTRATE_PROC_ROOT
  [ -r /proc/sys/kernel/random/boot_id ] || skip "no /proc here"
  [ "$(proc_id $$)" = "boot $(cat /proc/sys/kernel/random/boot_id) $(sed 's/.*) //' "/proc/$$/stat" | cut -d' ' -f20)" ]
  proc_look $$
  [ "$look_ppid" = "$PPID" ]
}

@test "a /proc that is not Linux's gives no start time of its form; ps answers when no form was asked for" {
  ps_says "Tue Dec 22 10:00:00 2026"
  linux 700 1
  good=$(cat "$T/proc/700/stat")
  for bad in "" "700 (bash" "700 (bash) S 41 700" "${good/ 0 1 8204288/ 0 x1 8204288}" "${good/ S 41/ * 41}"; do
    [ "$bad" != "$good" ]
    printf '%s\n' "$bad" >"$T/proc/700/stat"
    proc_look 700 "boot $BOOT 1"
    [ -z "$look_start$look_stat$look_ppid" ] || { echo "read: $bad"; false; }
    proc_look 700
    [ "$look_start|$look_stat|$look_ppid" = "Tue Dec 22 10:00:00 2026|S|41" ]
  done
  printf '%s\n' "$good" >"$T/proc/700/stat"
  for boot in "" "not an id"; do
    echo "$boot" >"$T/proc/sys/kernel/random/boot_id"
    proc_look 700 "boot $BOOT 1"
    [ -z "$look_start" ]
  done
  # No /proc and no ps: nothing.
  ps_says ""
  rm -rf "$T/proc"
  [ -z "$(proc_id 700)" ]
  proc_look 700 "Tue Dec 22 10:00:00 2026"
  [ -z "$look_start" ]
}

@test "start_same: a set clock changes nothing on Linux; other ticks or another boot is another process" {
  linux 700 5000
  id=$(proc_id 700)
  ps_says "Mon Jan 5 03:04:05 2026"
  start_same 700 "Tue Dec 22 10:00:00 2026" "$id"
  run start_same 700 "" "boot $BOOT 5001"
  [ "$status" -eq 1 ]
  run start_same 700 "" "boot ${BOOT/0b/0c} 5000"
  [ "$status" -eq 1 ]
  # What cannot be read, or a record from a host with a /proc read on one without, says nothing.
  rm "$T/proc/700/stat"
  start_same 700 "" "$id"
  rm -rf "$T/proc"
  start_same 700 "" "$id"
  # The UTC form is compared with ps.
  start_same 700 "" "Mon Jan 5 03:04:05 2026"
  run start_same 700 "" "Mon Jan 5 03:04:06 2026"
  [ "$status" -eq 1 ]
}

# --- the four scripts ---------------------------------------------------------------------------
# put SCRIPT PID START [ID]: a lock of SCRIPT held by PID, with these start times; no ID: as the copies
# before #870 wrote it. busy SCRIPT: another run finds it held, and it stays. taken SCRIPT: another run
# takes it.
put() {
  local id=${4:+$'\n'$4}
  case "$1" in
    hold) d="$ST/holds.lock" ;;
    lane) d="$ST/.lanes.lock" ;;
    guard) d="$ST/device.lock.guard" ;;
    shared) d="$ORCHESTRATE_BUILD_ROOT/shared/$(key)--apk.lock" ;;
    device) d="$ST/device.lock.d" ;;
  esac
  rm -rf "$d"
  mkdir -p "$d"
  case "$1" in
    shared) printf '%s\n%s\nother%s\n' "$2" "$3" "$id" >"$d/owner" ;;
    device) printf '%s %s other\ntoken=abc start=%s\ndevices=d1%s\n' "$2" "$(orch_now_iso)" "$3" "${4:+$'\n'proc=$4}" >"$d/d1.lock" ;;
    *) printf '%s%s\n' "$3" "$id" >"$d/start"; echo "$2" >"$d/pid" ;;
  esac
}
orch_now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
key() {
  [ -d "$T/src" ] || { git init -q "$T/src"; echo one >"$T/src/f"; git -C "$T/src" add -A; git -C "$T/src" commit -qm one; }
  "$SCRIPTS/fingerprint.sh" --dir "$T/src" --fingerprint-only
}
go() {
  case "$1" in
    hold) run "$SCRIPTS/hold.sh" add --repo o/r --pr 12 --until owner ;;
    lane) printf 'wt-a\twork/1-a\t1\ta.ts\t-\tactive\n' >"$ST/lanes.tsv"
      run "$SCRIPTS/lane-claim.sh" set --worktree wt-a --status done --repo o/r ;;
    guard) run "$SCRIPTS/device-lock.sh" claim --name me --no-pid --device d2 --repo o/r ;;
    shared) rm -rf "$ORCHESTRATE_BUILD_ROOT/shared/$(key)--apk"
      run "$SCRIPTS/shared-build.sh" --class verify --name apk --dir "$T/src" --wait 0 -- true ;;
    device) run "$SCRIPTS/device-lock.sh" claim --name me --no-pid --device d1 --repo o/r ;;
  esac
}
busy() {
  local want
  case "$1" in hold | lane) want=4 ;; guard | device) want=3 ;; shared) want=75 ;; esac
  go "$1"
  [ "$status" -eq "$want" ] && [ -d "$d" ] || { echo "$1 under ${TZ:-no TZ} ${LC_ALL:-}: exit $status, $output"; false; }
}
taken() { go "$1"; [ "$status" -eq 0 ] || { echo "$1 not taken: exit $status, $output"; false; }; }
SCRIPTS_WITH_LOCKS="hold lane guard shared device"

@test "a live holder's lock is held in any time zone and locale, by its own form or an older copy's (#870)" {
  for s in $SCRIPTS_WITH_LOCKS; do
    put "$s" $$ "$(TZ=America/Chicago lstart $$)"
    TZ=Asia/Kathmandu busy "$s"
    LC_ALL=fr_FR.UTF-8 TZ=UTC busy "$s"
    put "$s" $$ "$(TZ=America/Chicago lstart $$)" "$(proc_id $$)"
    TZ=Asia/Kathmandu busy "$s"
    # What ps prints in Korean, and in a zone off the quarter hours, by an older copy.
    put "$s" $$ "2026년 12월 22일 화요일 12시 57분 02초"
    busy "$s"
    put "$s" $$ "$(TZ=XYZ0:07 lstart $$)"
    TZ=XYZ0:07 busy "$s"
  done
}

@test "a lock whose PID went to another process is taken, by either form (#870)" {
  for s in $SCRIPTS_WITH_LOCKS; do
    put "$s" $$ "Mon Jan 1 00:00:00 2001"
    taken "$s"
    # The first start time agrees and the one that counts does not.
    put "$s" $$ "$(lstart $$)" "Mon Jan 1 00:00:00 2001"
    taken "$s"
  done
}

@test "a dead holder's lock is taken, whatever its start times say (#870)" {
  sh -c 'exit 0' &
  dead=$!
  wait "$dead"
  for s in $SCRIPTS_WITH_LOCKS; do
    put "$s" "$dead" "$(lstart $$)" "$(proc_id $$)"
    taken "$s"
  done
}

@test "Linux: a set clock frees no live holder's lock, and a reboot frees every one (#870)" {
  linux $$ 777
  id=$(proc_id $$)
  ps_says "Mon Jan 5 03:04:05 2026"
  for s in $SCRIPTS_WITH_LOCKS; do
    put "$s" $$ "Tue Dec 22 10:00:00 2026" "$id"
    busy "$s"
  done
  echo 11111111-2222-3333-4444-555555555555 >"$T/proc/sys/kernel/random/boot_id"
  for s in $SCRIPTS_WITH_LOCKS; do
    put "$s" $$ "Mon Jan 5 03:04:05 2026" "$id"
    taken "$s"
  done
}

@test "a start time that cannot be read, now or then, frees no live holder's lock (#870)" {
  start=$(lstart $$) id=$(proc_id $$)
  ps_says ""
  for s in $SCRIPTS_WITH_LOCKS; do
    put "$s" $$ "$start" "$id"
    busy "$s"
    put "$s" $$ ""
    busy "$s"
  done
}

@test "each script writes both start times: the caller's for older copies, then the one that is compared (#870)" {
  export TZ=Asia/Tokyo
  # Copies of the lock as it is held: hold.sh runs mv, lane-claim.sh gh, shared-build.sh its command.
  printf '#!/bin/sh\ncp "%s/holds.lock/start" "%s/hold" 2>/dev/null; cp "%s/holds.lock/pid" "%s/hold-pid" 2>/dev/null; %s\nexec /bin/mv "$@"\n' \
    "$ST" "$T" "$ST" "$T" "[ -e \"$T/hold-now\" ] || { read p <\"$T/hold-pid\"; . \"$SCRIPTS/_proc_start.sh\"; { proc_start \$p; proc_id \$p; } >\"$T/hold-now\"; }" >"$T/bin/mv"
  printf '#!/bin/sh\ncp "%s/.lanes.lock/start" "%s/lane"; . "%s/_proc_start.sh"; read p <"%s/.lanes.lock/pid"; { proc_start $p; proc_id $p; } >"%s/lane-now"\necho "[]"\n' \
    "$ST" "$T" "$SCRIPTS" "$ST" "$T" >"$T/bin/gh"
  chmod +x "$T/bin/mv" "$T/bin/gh"
  "$SCRIPTS/hold.sh" add --repo o/r --pr 12 --until owner
  rm "$T/bin/mv"
  cmp "$T/hold" "$T/hold-now"
  "$SCRIPTS/lane-claim.sh" add --worktree wt-a --branch work/1-x --issues 1 --files a.ts --repo o/r
  cmp "$T/lane" "$T/lane-now"
  key >/dev/null
  "$SCRIPTS/shared-build.sh" --class verify --name apk --dir "$T/src" -- sh -c \
    'cat "$ORCHESTRATE_BUILD_ROOT"/shared/*.lock/owner >"$T/shared"; . "$0"; p=$(sed -n 1p "$T/shared"); { proc_start $p; proc_id $p; } >"$T/shared-now"' "$SCRIPTS/_proc_start.sh"
  cmp <(sed -n '2p;4p' "$T/shared") "$T/shared-now"
  [ "$(wc -l <"$T/shared")" -eq 4 ]
  # device-lock.sh's guard, seen by the perl that links the lock into place.
  printf '#!/bin/sh\n[ ! -s "%s/device.lock.guard/pid" ] || { cp "%s/device.lock.guard/start" "%s/guard"; . "%s/_proc_start.sh"; read p <"%s/device.lock.guard/pid"; { proc_start $p; proc_id $p; } >"%s/guard-now"; }\nexec /usr/bin/perl "$@"\n' \
    "$ST" "$ST" "$T" "$SCRIPTS" "$ST" "$T" >"$T/bin/perl"
  chmod +x "$T/bin/perl"
  "$SCRIPTS/device-lock.sh" claim --name me --no-pid --device d2 --repo o/r
  cmp "$T/guard" "$T/guard-now"
  for f in hold lane shared guard; do [ "$(sed -n 1p "$T/$f-now")" != "$(sed -n 2p "$T/$f-now")" ]; done
}

@test "device-lock.sh keeps proc= through record, a copy of the host claim, and a claim's new devices (#870)" {
  dl() { run "$SCRIPTS/device-lock.sh" "$@" --repo o/r; }
  proc="proc=$(proc_id $$)"
  TZ=Asia/Tokyo dl claim --name me --pid $$ --device d1
  tok=$(sed -n 's/^token //p' <<<"$output")
  f="$ST/device.lock.d"
  [ "$(sed -n 2p "$f/d1.lock")" = "token=$tok start=$(TZ=Asia/Tokyo lstart $$)" ]
  [ "$(sed -n '3,$p' "$f/d1.lock")" = "devices=d1"$'\n'"$proc" ]
  dl record --token "$tok" --device d2
  [ "$output" = "recorded d1,d2" ]
  [ "$(sed -n 2p "$f/d2.lock")" = "$(sed -n 2p "$f/d1.lock")" ]
  [ "$(sed -n 4p "$f/d2.lock")" = "$proc" ]
  dl release --name me
  # The host claim, first with no device: older copies find the copy line in line 3 or 4.
  TZ=Asia/Tokyo dl claim --name me --pid $$ --host
  tok=$(sed -n 's/^token //p' <<<"$output")
  h="$ORCHESTRATE_STATE_DIR/host-claim.lock"
  [ "$(sed -n '3,$p' "$h")" = "$proc" ]
  [ "$(sed -n '3,$p' "$ST/device.lock")" = "copy=host-claim"$'\n'"$proc" ]
  dl record --token "$tok" --device d3
  dl record --token "$tok" --device d4
  [ "$output" = "recorded d3,d4" ]
  [ "$(sed -n '3,$p' "$h")" = "devices=d3,d4"$'\n'"$proc" ]
  [ "$(sed -n '3,$p' "$ST/device.lock")" = "devices=d3,d4"$'\n'"copy=host-claim"$'\n'"$proc" ]
  dl status
  [[ "$output" == "held name=me pid=$$ age="*" live=yes devices=d3,d4" ]]
  # The copy at 08a4ab7 reads it too, in the claimer's time zone.
  mkdir "$T/old"
  cp "$SCRIPTS/testdata/pre626/device-lock.sh.txt" "$T/old/device-lock.sh"
  cp "$SCRIPTS/testdata/pre626/_lib.sh.txt" "$T/old/_lib.sh"
  chmod +x "$T/old/device-lock.sh"
  TZ=Asia/Tokyo run "$T/old/device-lock.sh" status --host --repo o/r
  [[ "$output" == "held name=me pid=$$ age="*" live=yes devices=d3,d4" ]]
  dl release --token "$tok"
  [ "$output" = released ]
  [ ! -e "$ST/device.lock" ]
}
