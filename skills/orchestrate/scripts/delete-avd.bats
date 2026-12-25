#!/usr/bin/env bats
# delete-avd.sh (#669): a lane deletes only an AVD it recorded creating. Run: bats delete-avd.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  export HOME="$T/home" ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_LEDGER_LOCK_WAIT=5
  unset ANDROID_AVD_HOME ANDROID_USER_HOME ANDROID_PREFS_ROOT ANDROID_SDK_HOME WAAAGH_LANE_ROOT
  AVDS="$HOME/.android/avd"
  mkdir -p "$AVDS" "$T/main" "$T/bin"
  git -C "$T/main" init -q
  git -C "$T/main" commit -q --allow-empty -m init
  git -C "$T/main" worktree add -q "$T/lane" -b lane
  git -C "$T/main" worktree add -q "$T/other" -b other
  # The host's avdmanager, if any, is never run: like the real one, this knows only an AVD with an .ini.
  cat >"$T/bin/avdmanager" <<STUB
#!/usr/bin/env bash
echo "\$* home=\${ANDROID_AVD_HOME:-}" >>"$T/avdmanager.calls"
[[ "\$1 \$2 \$3" == "delete avd -n" && -f "\$ANDROID_AVD_HOME/\$4.ini" ]] || { echo "Error: no AVD named \$4" >&2; exit 1; }
rm -rf "\$ANDROID_AVD_HOME/\$4.avd" "\$ANDROID_AVD_HOME/\$4.ini"
STUB
  chmod +x "$T/bin/avdmanager"
  export PATH="$T/bin:$PATH"
}
# avd LANE ARG...: delete-avd.sh run from that worktree.
avd() { local d=$1; shift; (cd "$T/$d" && "$SCRIPTS/delete-avd.sh" "$@"); }
# create NAME: what `avdmanager create avd` leaves.
create() { mkdir -p "$AVDS/$1.avd"; echo "hw=1" >"$AVDS/$1.avd/config.ini"; printf 'avd.ini.encoding=UTF-8\npath=%s\n' "$AVDS/$1.avd" >"$AVDS/$1.ini"; }

@test "a recorded AVD is deleted through avdmanager, with its record; others stay" {
  create golden
  run avd lane --record cs-r2
  [ "$status" -eq 0 ]
  create cs-r2
  run avd lane cs-r2
  [ "$status" -eq 0 ]
  [ "$output" = "deleted cs-r2" ]
  [ "$(cat "$T/avdmanager.calls")" = "delete avd -n cs-r2 home=$AVDS" ]
  [ ! -e "$AVDS/cs-r2.avd" ]
  [ ! -e "$AVDS/cs-r2.ini" ]
  [ ! -e "$T/state/avds/cs-r2" ]
  [ -f "$AVDS/golden.avd/config.ini" ]
  [ -f "$AVDS/golden.ini" ]
}

@test "an empty shell avdmanager does not list is removed all the same" {
  avd lane --record shell
  mkdir "$AVDS/shell.avd"
  run avd lane shell
  [ "$status" -eq 0 ]
  [[ "$output" == *"deleted shell" ]]
  [ ! -e "$AVDS/shell.avd" ]
}

@test "without avdmanager the files are removed" {
  rm "$T/bin/avdmanager"
  # Only what the script needs is on PATH, so a host's own avdmanager is not found.
  if command -v avdmanager; then skip "this host has an avdmanager on PATH"; fi
  avd lane --record plain
  create plain
  run avd lane plain
  [ "$status" -eq 0 ]
  [ "$output" = "deleted plain" ]
  [ ! -e "$AVDS/plain.avd" ]
  [ ! -e "$AVDS/plain.ini" ]
}

@test "an AVD nobody recorded is refused, a device-lock claim on it included" {
  create golden
  (cd "$T/lane" && "$SCRIPTS/device-lock.sh" claim --name lane-a --no-pid --device golden --state-dir "$T/locks")
  run avd lane golden
  [ "$status" -eq 4 ]
  [[ "$output" == "refused: no lane recorded creating golden"* ]]
  [ -f "$AVDS/golden.avd/config.ini" ]
  [ ! -e "$T/avdmanager.calls" ]
}

@test "another lane's AVD is refused" {
  avd other --record theirs
  create theirs
  run avd lane theirs
  [ "$status" -eq 4 ]
  [[ "$output" == *"recorded by the lane in $T/other"* ]]
  [ -f "$AVDS/theirs.avd/config.ini" ]
  [ -f "$T/state/avds/theirs" ]
}

@test "an AVD that exists cannot be recorded, nor a leftover of one" {
  create golden
  mkdir "$AVDS/shell.avd"
  for n in golden shell; do
    run avd lane --record "$n"
    [ "$status" -eq 4 ]
    [[ "$output" == *"exists already"* ]]
    [ ! -e "$T/state/avds/$n" ]
  done
}

@test "a name another lane recorded is refused while its worktree exists, and free afterwards" {
  avd other --record name
  run avd lane --record name
  [ "$status" -eq 4 ]
  [ "$(sed -n 1p "$T/state/avds/name")" = "$T/other" ]
  git -C "$T/main" worktree remove "$T/other"
  run avd lane --record name
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p "$T/state/avds/name")" = "$T/lane" ]
}

@test "only a lane worktree owns an AVD: the main checkout and a directory outside git are refused" {
  run avd main --record x
  [ "$status" -eq 4 ]
  mkdir "$T/plain"
  run env GIT_CEILING_DIRECTORIES="$T" bash -c 'cd "$1" && "$2" --record x' _ "$T/plain" "$SCRIPTS/delete-avd.sh"
  [ "$status" -eq 4 ]
  [ ! -e "$T/state/avds" ]
  # WAAAGH_LANE_ROOT names a lane that is no git worktree, for a directory in it only.
  mkdir "$T/plain/sub"
  export WAAAGH_LANE_ROOT="$T/plain"
  run avd plain/sub --record x
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p "$T/state/avds/x")" = "$T/plain" ]
  run avd lane x
  [ "$status" -eq 4 ]
}

@test "a running AVD is refused, a dead emulator's lock is not in the way" {
  avd lane --record run
  create run
  echo "$$" >"$AVDS/run.avd/hardware-qemu.ini.lock"
  run avd lane run
  [ "$status" -eq 4 ]
  [[ "$output" == *"an emulator (pid $$) is running run"* ]]
  rm "$AVDS/run.avd/hardware-qemu.ini.lock"
  mkdir "$AVDS/run.avd/hardware-qemu.ini.lock"
  echo "$$" >"$AVDS/run.avd/hardware-qemu.ini.lock/pid"
  run avd lane run
  [ "$status" -eq 4 ]
  bash -c 'exit 0' & dead=$!
  wait "$dead"
  echo "$dead" >"$AVDS/run.avd/hardware-qemu.ini.lock/pid"
  run avd lane run
  [ "$status" -eq 0 ]
}

@test "a symlink, or an .ini that names another directory, is refused" {
  create golden
  avd lane --record link
  ln -s "$AVDS/golden.avd" "$AVDS/link.avd"
  run avd lane link
  [ "$status" -eq 4 ]
  avd lane --record stray
  mkdir "$AVDS/stray.avd"
  echo "path=$AVDS/golden.avd" >"$AVDS/stray.ini"
  run avd lane stray
  [ "$status" -eq 4 ]
  [[ "$output" == *"names another directory"* ]]
  [ -f "$AVDS/golden.avd/config.ini" ]
  [ ! -e "$T/avdmanager.calls" ]
}

@test "the AVD directory follows the SDK's variables, and a record holds for its own only" {
  mkdir -p "$T/avds"
  ANDROID_AVD_HOME="$T/avds" avd lane --record moved
  mkdir "$T/avds/moved.avd"
  create moved
  run avd lane moved
  [ "$status" -eq 4 ]
  [ -f "$AVDS/moved.avd/config.ini" ]
  ANDROID_AVD_HOME="$T/avds" run avd lane moved
  [ "$status" -eq 0 ]
  [ ! -e "$T/avds/moved.avd" ]
  ANDROID_USER_HOME="$T/user" avd lane --record user
  [ "$(sed -n 2p "$T/state/avds/user")" = "$T/user/avd" ]
  ANDROID_AVD_HOME=rel run avd lane --record rel
  [ "$status" -eq 2 ]
}

@test "an AVD already gone only drops the record; a deletion that fails keeps it" {
  avd lane --record gone
  run avd lane gone
  [ "$status" -eq 0 ]
  [ ! -e "$T/state/avds/gone" ]
  avd lane --record stuck
  create stuck
  printf '#!/bin/sh\nexit 1\n' >"$T/bin/rm"
  chmod +x "$T/bin/rm"
  run avd lane stuck
  /bin/rm "$T/bin/rm"
  [ "$status" -eq 1 ]
  [[ "$output" == *"stuck is still in"* ]]
  [ -f "$T/state/avds/stuck" ]
}

@test "an AVD named like the lock directory is recorded and deleted like any other" {
  run avd lane --record ledger-lock
  [ "$status" -eq 0 ]
  [ -f "$T/state/avds/ledger-lock" ]
  create ledger-lock
  run avd lane ledger-lock
  [ "$status" -eq 0 ]
  [ "$output" = "deleted ledger-lock" ]
  [ ! -e "$AVDS/ledger-lock.avd" ]
  [ ! -e "$T/state/avds/ledger-lock" ]
}

@test "a name that could be a path or an option is a usage error" {
  for n in "" ../x a/b . .. .hid "a b" "x*"; do
    run avd lane "$n"
    [ "$status" -eq 2 ]
  done
  run avd lane a b
  [ "$status" -eq 2 ]
  [ ! -e "$T/state/avds" ]
}
