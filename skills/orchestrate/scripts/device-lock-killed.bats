#!/usr/bin/env bats
# device-lock.sh runs killed mid-way, at the steps models/device-lock/DeviceClaims.tla names (#616): a
# claim its caller already had keeps its lock, and older copies stay out. Then `idle`: live claims
# with no device activity, for the tick.
# Run: bats scripts/device-lock-killed.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400
  unset ORCHESTRATE_DEVICE_LOCK_DIR ORCHESTRATE_DEVICE_IDLE_MINUTES
  L="$BATS_TEST_TMPDIR/locks/device.lock"; mkdir -p "${L%/*}" "$BATS_TEST_TMPDIR/bin"
}

dl() { run "$SCRIPTS/device-lock.sh" "$@"; }

# killed_after_rm FILE CMD...: device-lock.sh CMD, SIGKILLed right after it removes FILE (never, when it
# does not).
killed_after_rm() {
  export KILL_FILE=$1 REAL_RM; shift
  REAL_RM=$(command -v rm)
  cat >"$BATS_TEST_TMPDIR/bin/rm" <<'STUB'
#!/usr/bin/env bash
"$REAL_RM" "$@"
for a in "$@"; do if [[ "$a" == "$KILL_FILE" ]]; then kill -9 "$PPID"; fi; done
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/rm"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$SCRIPTS/device-lock.sh" "$@"
}

# old CMD...: the copy from before per-device locks (#563).
old() {
  local d="$BATS_TEST_TMPDIR/old"
  mkdir -p "$d"
  cp "$SCRIPTS/testdata/pre563/device-lock.sh.txt" "$d/device-lock.sh"
  cp "$SCRIPTS/testdata/pre563/_lib.sh.txt" "$d/_lib.sh"
  chmod +x "$d/device-lock.sh"
  run "$d/device-lock.sh" "$@"
}

# quiet_since FILE SECONDS: FILE last changed that long ago.
quiet_since() { perl -e 'my $t = time - $ARGV[1]; utime($t, $t, $ARGV[0]) or exit 1' "$1" "$2"; }

@test "a re-claim killed once it set the caller's device lock aside: the next run puts it back (DeviceClaims_aside)" {
  dl claim --name a --no-pid --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  before=$(cat "$L.d/emulator-5554.lock")
  killed_after_rm "$L.d/emulator-5554.lock" claim --name a --no-pid --device emulator-5554 --path "$L"
  [ "$status" -eq 137 ]
  [ ! -e "$L.d/emulator-5554.lock" ]
  dl claim --name b --no-pid --device emulator-5554 --path "$L"
  [ "$status" -eq 3 ]
  [[ "$output" == "held by a (pid 0, "*"s) on device emulator-5554" ]]
  [ "$(cat "$L.d/emulator-5554.lock")" = "$before" ]
  run ls "$L.d"
  [ "$output" = emulator-5554.lock ]
}

@test "a set-aside lock replaces what the killed claim left; a dead holder's is dropped" {
  dl claim --name a --no-pid --device emulator-5554 --path "$L"
  t1=$(sed -n 's/^token //p' <<<"$output")
  f="$L.d/emulator-5554.lock"
  # Killed after its own lock was in place: the caller was never told its token.
  cp "$f" "$f.old.2147483646"
  sed 's/token=[0-9a-f]*/token=feed/' "$f" >"$f.x"; mv "$f.x" "$f"
  dl release --name nobody --path "$L"
  dl check --token "$t1" --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  # Killed between the link and the rm: both names are one file, and one is left.
  ln "$f" "$f.old.2147483646"
  dl release --name nobody --path "$L"
  run ls "$L.d"
  [ "$output" = emulator-5554.lock ]
  # A holder that died meanwhile has no lock to put back.
  sed '1s/^0 /2147483646 /' "$f" >"$f.old.2147483645"
  rm "$f"
  dl release --name nobody --path "$L"
  [ -z "$(ls "$L.d")" ]
}

# set_aside_by PID: a's claim on emulator-5554, as a re-claim run with that pid left it when killed
# after its rm: only the set-aside file.
set_aside_by() {
  dl claim --name a --no-pid --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  f="$L.d/emulator-5554.lock"
  mv "$f" "$f.old.$1"
}

@test "a set-aside lock never goes over another name's live lock" {
  set_aside_by 2147483646
  mv "$f.old.2147483646" "$BATS_TEST_TMPDIR/aside"
  dl claim --name b --no-pid --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  before=$(cat "$f")
  mv "$BATS_TEST_TMPDIR/aside" "$f.old.2147483646"
  dl release --name nobody --path "$L"
  [ "$(cat "$f")" = "$before" ]
  run ls "$L.d"
  [ "$output" = emulator-5554.lock ]
  dl check --name a --device emulator-5554 --path "$L"
  [ "$status" -eq 4 ]
  dl check --name b --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
}

@test "a set-aside lock never comes back beside a live host claim, its own name's included" {
  for who in a b; do
    for at in "--path $L" "--path $L --host-path $BATS_TEST_TMPDIR/locks/host.lock"; do
      set_aside_by $$   # the pid was reused: the sweep leaves the file
      cp "$f.old.$$" "$BATS_TEST_TMPDIR/aside"
      # shellcheck disable=SC2086 # $at is a list of flags
      dl claim --name "$who" --no-pid --host $at
      [ "$status" -eq 0 ]
      # a's own host claim supersedes it; put it back, as an older copy of this script would leave it.
      if [ "$who" = a ]; then [ ! -e "$f.old.$$" ]; else [ -e "$f.old.$$" ]; fi
      rm -f "$f.old.$$"
      mv "$BATS_TEST_TMPDIR/aside" "$f.old.2147483646"   # that process is gone
      # shellcheck disable=SC2086
      dl release --name nobody $at
      [ -z "$(ls "$L.d")" ]
      # shellcheck disable=SC2086
      dl release --name "$who" $at
      [ "$output" = released ]
    done
  done
}

@test "a claim supersedes a set-aside lock whose pid was reused" {
  for who in a b; do
    set_aside_by $$
    dl claim --name "$who" --no-pid --device emulator-5554 --path "$L"
    [ "$status" -eq 0 ]
    t=$(sed -n 's/^token //p' <<<"$output")
    run ls "$L.d"
    [ "$output" = emulator-5554.lock ]
    dl release --token "$t" --path "$L"
    [ "$output" = released ]
  done
}

@test "a released claim never comes back from its set-aside lock" {
  for by in name token; do
    set_aside_by $$   # the pid was reused: the sweep leaves the file
    who=a
    if [ "$by" = token ]; then who=$(sed -n 's/^token //p' <<<"$output"); fi
    dl release --name nobody --path "$L"
    [ "$output" = "not held by nobody" ]
    [ -e "$f.old.$$" ]
    dl release "--$by" "$who" --path "$L"
    [ "$output" = released ]
    if [ -e "$f.old.$$" ]; then mv "$f.old.$$" "$f.old.2147483646"; fi   # that process is gone
    dl release --name nobody --path "$L"
    [ -z "$(ls "$L.d")" ]
  done
}

@test "a release by the earlier token also frees the lock a killed re-claim left, its token never printed" {
  set_aside_by $$
  t=$(sed -n 's/^token //p' <<<"$output")
  sed 's/token=[0-9a-f]*/token=feed/' "$f.old.$$" >"$f"
  dl release --token "$t" --path "$L"
  [ "$output" = released ]
  [ -z "$(ls "$L.d")" ]
}

@test "a record supersedes a set-aside lock whose pid was reused" {
  set_aside_by $$
  dl claim --name a --no-pid --device sim-1 --path "$L"
  t=$(sed -n 's/^token //p' <<<"$output")
  dl record --token "$t" --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  if [ -e "$f.old.$$" ]; then mv "$f.old.$$" "$f.old.2147483646"; fi   # that process is gone
  dl release --name nobody --path "$L"
  dl check --token "$t" --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
}

@test "a host re-claim never leaves the caller's host claim without a lock (DeviceClaims_hostrm)" {
  dl claim --name a --no-pid --host --repo o/a
  [ "$status" -eq 0 ]
  t1=$(sed -n 's/^token //p' <<<"$output")
  killed_after_rm "$ORCHESTRATE_STATE_DIR/host-claim.lock" claim --name a --no-pid --host --repo o/a
  [ "$status" -eq 0 ]
  t2=$(sed -n 's/^token //p' <<<"$output")
  [ "$t1" != "$t2" ]
  dl claim --name b --no-pid --host --repo o/b
  [ "$status" -eq 3 ]
  [[ "$output" == "held by a "* ]]
  dl release --token "$t2" --repo o/a
  [ "$output" = released ]
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__a/device.lock" ]
}

@test "a record that updates the host claim's copy never leaves <path> empty for an older copy (DeviceClaims_standinrm)" {
  dl claim --name a --no-pid --host --repo o/a
  t=$(sed -n 's/^token //p' <<<"$output")
  P="$ORCHESTRATE_STATE_DIR/o__a/device.lock"
  killed_after_rm "$P" record --token "$t" --device emulator-5554 --repo o/a
  [ "$status" -eq 0 ]
  grep -qx 'devices=emulator-5554' "$P"
  old claim --name old --no-pid --repo o/a
  [ "$status" -eq 3 ]
  [[ "$output" == "held by a "* ]]
}

@test "idle lists a live claim with no device activity past the age; a check or a record is activity" {
  dl claim --name a --no-pid --device emulator-5554 --device emulator-5556 --path "$L"
  ta=$(sed -n 's/^token //p' <<<"$output")
  dl claim --name b --no-pid --device sim-1 --path "$L"
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 3600))
  # Old claims, their files just written: active.
  dl idle --path "$L"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  for f in "$L.d"/*.lock; do quiet_since "$f" 2400; done
  dl idle --path "$L"
  [ "${#lines[@]}" -eq 2 ]
  [[ "${lines[0]}" =~ ^"idle name=a pid=0 age=3600 idle="24[0-9][0-9]" devices=emulator-5554,emulator-5556"$ ]]
  [[ "${lines[1]}" == "idle name=b pid=0 age=3600 idle="*" devices=sim-1" ]]
  dl idle --minutes 45 --path "$L"
  [ -z "$output" ]
  # A check of one device is activity for its whole claim; a refused one is not.
  dl check --name a --device sim-1 --path "$L"
  [ "$status" -eq 4 ]
  dl check --token "$ta" --device emulator-5556 --path "$L"
  [ "$status" -eq 0 ]
  dl idle --path "$L"
  [[ "$output" == "idle name=b "*" devices=sim-1" ]]
  # A dead or stale holder is reclaimable, not idle.
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 9 * 3600)) dl idle --path "$L"
  [ -z "$output" ]
}

@test "idle lists the whole-host claim once, from any repo; a young claim is not idle" {
  dl claim --name measure --no-pid --host --repo o/a
  quiet_since "$ORCHESTRATE_STATE_DIR/host-claim.lock" 7200
  dl idle --repo o/a
  [ -z "$output" ]
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200)) ORCHESTRATE_DEVICE_IDLE_MINUTES=60 dl idle --repo o/a
  [ "${#lines[@]}" -eq 1 ]
  [[ "$output" =~ ^"idle name=measure pid=0 age=7200 idle="72[0-9][0-9]$ ]]
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200)) dl idle --repo o/b
  [[ "$output" == "idle name=measure "* ]]
}

@test "idle refuses a bad age, and --minutes belongs to idle" {
  for m in 0 x 1.5; do
    dl idle --minutes "$m" --path "$L"
    [ "$status" -eq 2 ]
  done
  dl idle --path "$L" --minutes
  [ "$status" -eq 2 ]
  dl status --minutes 5 --path "$L"
  [ "$status" -eq 2 ]
  [ "$output" = "device-lock.sh: --minutes is for idle" ]
}
