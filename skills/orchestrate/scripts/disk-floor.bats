#!/usr/bin/env bats
# Free disk space (#812): _disk.sh's reading and floors, host-load.sh's disk row and verdicts, and
# gate-slot.sh, which starts no build on a nearly full disk. df is a stub. Run: bats disk-floor.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  stub_spectra
  export SPECTRA_STUB_CPUS=4 SPECTRA_STUB_LOAD1=1 ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_BUILD_DIRS=off SLOT_POLL=0.1
  unset ORCHESTRATE_WORKTREE_ROOT WAAAGH_BUILD_GRANT ORCHESTRATE_SLOT_HELD
  printf '#!/bin/sh\necho "$*" >"%s/df-args"\ncat "%s/df-out"\n' "$T" "$T" >"$ORCHESTRATE_DF"
  chmod +x "$ORCHESTRATE_DF"
  cd "$T"
}
HEAD_ROW='Filesystem 1024-blocks Used Available Capacity Mounted on'
# disk TOTAL_GB FREE_GB: what df says.
disk() { printf '%s\n/dev/d1 %s 5 %s 9%% /vol\n' "$HEAD_ROW" "$(($1 * 1048576))" "$(($2 * 1048576))" >"$T/df-out"; }
row() { printf '%s\n' "$output" | awk -F'\t' -v k="$1" '$1 == k { sub("^[^\t]*\t", ""); print; exit }'; }
hl() { run "$SCRIPTS/host-load.sh" --top 0 "$@"; }
gate() { run "$SCRIPTS/gate-slot.sh" --wait 5 "$@"; }

@test "the floors: the smaller of 100 GB and 5% of the volume, and half of that" {
  disk 1000 600; hl; [ "$status" -eq 0 ]; [ "$(row disk)" = $'600.0\tmin 50, backoff 25, 1000.0 GB on /vol' ]
  disk 4000 600; hl; [ "$(row disk)" = $'600.0\tmin 100, backoff 50, 4000.0 GB on /vol' ]
  export ORCHESTRATE_DISK_FLOOR_GB=30
  hl; [ "$(row disk)" = $'600.0\tmin 30, backoff 15, 4000.0 GB on /vol' ]
  export ORCHESTRATE_DISK_BACKOFF_GB=7.5
  hl --min-disk-gb 20; [ "$(row disk)" = $'600.0\tmin 20, backoff 7.5, 4000.0 GB on /vol' ]
}

@test "host-load: HOLD below the floor, BACKOFF below the lower one, each naming the disk" {
  disk 1000 50; hl; [ "$status" -eq 0 ]
  disk 1000 49; hl
  [ "$status" -eq 3 ]
  [[ "$(row verdict)" == $'HOLD\tfree disk 49.0 GB on /vol < 50 GB; worktree-gc.sh targets'* ]]
  disk 1000 24; hl
  [ "$status" -eq 4 ]
  [[ "$(row verdict)" == $'BACKOFF\tfree disk 24.0 GB on /vol < 25 GB: start nothing;'* ]]
  hl --min-disk-gb 0; [ "$status" -eq 0 ]
  hl --min-disk-gb 10 --disk-backoff-gb 5; [ "$status" -eq 0 ]
}

@test "host-load: a load or memory reason stays first, and --lag-admit does not lift a disk hold" {
  disk 1000 40
  export SPECTRA_STUB_LOAD1=9
  hl
  [ "$status" -eq 3 ]
  [[ "$(row verdict)" == $'HOLD\t1-min load 9 >= 6.00'*"; free disk 40.0 GB on /vol < 50 GB" ]]
  export SPECTRA_STUB_BUSY=0
  hl --lag-admit
  [ "$status" -eq 3 ]
  [[ "$(row verdict)" == $'HOLD\tfree disk 40.0 GB'* ]]
  export SPECTRA_STUB_FREE_GB=2
  hl
  [ "$status" -eq 4 ]
  [[ "$(row verdict)" == $'BACKOFF\tfree memory 2.0 GB'*"free disk 40.0 GB"* ]]
}

@test "host-load reads the worktree root's volume, through a root that does not exist yet" {
  disk 1000 600; mkdir -p "$T/a b"
  hl --worktree-root "$T/a b"
  [ "$(cat "$T/df-args")" = "-Pk $(cd "$T/a b" && pwd -P)" ]
  hl --worktree-root "$T/a b/none/yet"
  [ "$(cat "$T/df-args")" = "-Pk $T/a b" ]
}

@test "df answers: spaces in names, a negative or missing number, no df; unknown holds nothing" {
  printf '%s\nmap auto 7 1048576000 1 629145600 40%%    /Volumes/My Disk 2\n' "$HEAD_ROW" >"$T/df-out"
  hl; [ "$(row disk)" = $'600.0\tmin 50, backoff 25, 1000.0 GB on /Volumes/My Disk 2' ]
  printf '%s\n/dev/x 1048576000 1048576005 -5 101%% /\n' "$HEAD_ROW" >"$T/df-out"
  hl; [ "$status" -eq 4 ]; [[ "$(row disk)" == $'0.000\t'* ]]
  printf '%s\nproc 0 0 0 - /proc\n' "$HEAD_ROW" >"$T/df-out"
  hl; [ "$status" -eq 0 ]; [ "$(row disk)" = $'unknown\tmin 100, backoff 50, unknown GB on -' ]
  gate -- sh -c 'exit 6'; [ "$status" -eq 6 ]
  rm "$ORCHESTRATE_DF"
  hl; [ "$status" -eq 0 ]; [[ "$(row disk)" == $'unknown\t'* ]]
}

@test "the real df is read on this system" {
  export ORCHESTRATE_DF=df ORCHESTRATE_DISK_FLOOR_GB=0
  hl
  [ "$status" -eq 0 ]
  [[ "$(row disk)" =~ ^[0-9]+\.[0-9].min\ 0,\ backoff\ 0,\ [0-9]+\.[0-9]\ GB\ on\ / ]]
}

@test "a setting that is not a number is ignored with a warning: it stops no command and moves no floor" {
  disk 1000 600
  hl --min-disk-gb x; [ "$status" -eq 2 ]   # a flag is the caller's own mistake
  for v in 100GB lots ' 100' 1e2 .5 -1; do
    export ORCHESTRATE_DISK_FLOOR_GB="$v" ORCHESTRATE_DISK_BACKOFF_GB="$v"
    disk 1000 600
    gate -- sh -c 'exit 6'; [ "$status" -eq 6 ]
    [[ "$output" == *"ORCHESTRATE_DISK_BACKOFF_GB is not a number of GB, ignored: $v"* ]]
    disk 1000 24
    gate -- cargo build; [ "$status" -eq 75 ]
    gate -- rm -f "$T/none"; [ "$status" -eq 0 ]
  done
  hl; [ "$status" -eq 4 ]; [[ "$(row disk)" == $'24.0\tmin 50, backoff 25,'* ]]
}

@test "tiny volumes get floors of their own size; 0 available with most of the size unused is no reading" {
  # 90 MB, 80 MB free, then 2 MB free.
  printf '%s\n/dev/d 92160 10240 81920 12%% /tiny\n' "$HEAD_ROW" >"$T/df-out"
  hl; [ "$status" -eq 0 ]; [ "$(row disk)" = $'0.078\tmin 0.004, backoff 0.002, 0.087 GB on /tiny' ]
  gate -- sh -c 'exit 6'; [ "$status" -eq 6 ]
  printf '%s\n/dev/d 92160 91000 1160 99%% /tiny\n' "$HEAD_ROW" >"$T/df-out"
  hl; [ "$status" -eq 4 ]
  printf '%s\nsrv:/x 1048576000 0 0 0%% /net\n' "$HEAD_ROW" >"$T/df-out"
  hl; [ "$status" -eq 0 ]; [[ "$(row disk)" == $'unknown\t'* ]]
  gate -- sh -c 'exit 6'; [ "$status" -eq 6 ]
  printf '%s\n/dev/d 1048576000 1048576000 0 100%% /full\n' "$HEAD_ROW" >"$T/df-out"
  gate -- sh -c 'exit 6'; [ "$status" -eq 75 ]
}

@test "gate-slot refuses a build below the lower floor: how much is free, which setting, what frees space" {
  disk 1000 24
  gate -- sh -c "echo ran >'$T/ran'"
  [ "$status" -eq 75 ]
  [ ! -e "$T/ran" ]
  [[ "$output" == *"disk nearly full: 24.0 GB free on /vol, under the 25 GB a build needs to start (ORCHESTRATE_DISK_BACKOFF_GB; 0 turns this off)"* ]]
  [[ "$output" == *"'$SCRIPTS/worktree-gc.sh' targets --all"* ]]
  [ ! -d "$T/state/slots/gate/slot-1" ]
  disk 1000 25; gate -- sh -c 'exit 7'; [ "$status" -eq 7 ]   # at the floor it runs
  disk 1000 24; export ORCHESTRATE_DISK_BACKOFF_GB=0
  gate -- sh -c "echo ran >'$T/ran'"
  [ "$status" -eq 0 ]
  [ -e "$T/ran" ]
}

@test "gate-slot with the build daemon: refused before the daemon is asked" {
  disk 1000 24
  printf '#!/bin/sh\necho "$*" >"%s/daemon-asked"\n' "$T" >"$ORCHESTRATE_WAAAGH"; chmod +x "$ORCHESTRATE_WAAAGH"
  export ORCHESTRATE_BUILD_DAEMON=1
  gate -- cargo test
  [ "$status" -eq 75 ]
  [ ! -e "$T/daemon-asked" ]
}

@test "gate-slot still runs what frees space, and a gate inside one that has started" {
  disk 1000 1; mkdir -p "$T/full"; : >"$T/full/x"
  gate -- rm -r "$T/full"
  [ "$status" -eq 0 ]
  [ ! -e "$T/full" ]
  export WAAAGH_BUILD_GRANT=1
  gate -- sh -c 'exit 3'
  [ "$status" -eq 3 ]
}

@test "which commands are light" {
  source "$SCRIPTS/_disk.sh"
  while IFS= read -r c; do
    # shellcheck disable=SC2086
    disk_light $c || { echo "should run: $c"; false; }
  done <<'LIGHT'
cargo clean
cargo +nightly --color never clean -p x
/x/bin/cargo fmt --all --check
env A=1 cargo deny check
cargo --version
rm -rf target
git push
/p/worktree-gc.sh targets --apply
wt-cleanup.sh --apply
cargo-seed.sh sweep --apply
./gradlew clean
gradle :app:clean --quiet
shellcheck a.sh
LIGHT
  while IFS= read -r c; do
    # shellcheck disable=SC2086
    if disk_light $c; then echo "should be refused: $c"; false; fi
  done <<'BUILD'
cargo build
cargo +nightly t
cargo --manifest-path clean test
cargo nextest run clean
env RUSTFLAGS=-g cargo clippy
sh -c rm
scripts/prepush.sh
./gradlew clean assemble
./gradlew
npm test
cargo-seed.sh baseline
BUILD
  run disk_light
  [ "$status" -eq 1 ]
}
