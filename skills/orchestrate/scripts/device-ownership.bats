#!/usr/bin/env bats
# Lane-driver hygiene (#68): the device lock records the lane's serial or UDID and `check` confirms
# ownership before any adb or simctl command; one blocking wait per gate; ready PRs that list
# missing device evidence; blocked-by links checked before dispatch. Run: bats device-ownership.bats

setup() {
  load test_helper
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
  SCRIPTS="$ROOT/skills/orchestrate/scripts"
  L="$BATS_TEST_TMPDIR/device.lock"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  # The device lists come from spectra alone (#787): any call to xcrun, or to adb for more than an
  # AVD name, is recorded and fails the test. `adb -s SERIAL emu avd name` prints the AVD named in
  # $BIN/avd-SERIAL, then OK.
  cat >"$BIN/adb" <<EOF
#!/usr/bin/env bash
[[ "\$1" == -s && "\$3 \$4 \$5" == "emu avd name" ]] || { echo "adb \$*" >>"$BATS_TEST_TMPDIR/direct.calls"; exit 1; }
f="$BIN/avd-\$2"
[[ -f "\$f" ]] || { echo "error: device '\$2' not found" >&2; exit 1; }
printf '%s\r\nOK\r\n' "\$(cat "\$f")"
EOF
  cat >"$BIN/xcrun" <<EOF
#!/usr/bin/env bash
echo "xcrun \$*" >>"$BATS_TEST_TMPDIR/direct.calls"; exit 1
EOF
  chmod +x "$BIN/adb" "$BIN/xcrun"
  export PATH="$BIN:$PATH"
  # spectra devices (#369): adb's server not running and no simulator, until a test calls devices.
  stub_spectra
}

teardown() {
  [ ! -e "$BATS_TEST_TMPDIR/direct.calls" ] || { echo "asked directly: $(cat "$BATS_TEST_TMPDIR/direct.calls")"; return 1; }
}

# devices ANDROID_STATUS SERIALS SIM_STATUS UDIDS: what the spectra stub's `devices --json` lists,
# space-separated: SERIAL or SERIAL=AVD (the name spectra reports, which check must not trust), and UDID
# (shut down) or UDID=Booted.
devices() {
  jq -n --arg as "$1" --arg ad "$2" --arg ss "$3" --arg su "$4" '
    [$su | splits(" ") | select(. != "") | split("=") | {udid: .[0], name: "iPhone 17", state: (.[1] // "Shutdown")}] as $sims
    | {os: "darwin",
    android: {status: $as, devices: [$ad | splits(" ") | select(. != "") | split("=")
      | {serial: .[0], state: "device", emulator: true} + (if .[1] then {avd: .[1]} else {} end)]},
    ios_simulators: {status: $ss, booted: [$sims[] | select(.state == "Booted")], all: $sims}}' \
    >"$BATS_TEST_TMPDIR/spectra-devices.json"
}

lock() { "$SCRIPTS/device-lock.sh" "$@" --path "$L"; }
has() { grep -qF -- "$2" "$1" || { echo "missing in ${1#"$ROOT"/}: $2"; return 1; }; }

@test "claim records each --device in its own lock (moved there by #563); status shows them; old locks still read" {
  run lock claim --name lane-car --pid $$ --device emulator-5554 --device emulator-5556
  [ "$status" -eq 0 ]
  [ "$(sed -n 3p "$L.d/emulator-5556.lock")" = "devices=emulator-5556" ]
  run lock status
  [[ "$output" == "held name=lane-car pid=$$ "*" live=yes devices=emulator-5554,emulator-5556" ]]
  lock release --name lane-car >/dev/null
  echo "$$ 1000 old" >"$L"
  ORCHESTRATE_NOW=1100 run lock status
  [ "$output" = "held name=old pid=$$ age=100 live=yes" ]
}

@test "check passes only for the holder and its recorded device" {
  lock claim --name lane-a --pid $$ --device emulator-5554 >/dev/null
  run lock check --name lane-a --device emulator-5554
  [ "$status" -eq 0 ]
  [ "$output" = "owned emulator-5554 by lane-a" ]
  # Another lane's emulator: the incident in #68.
  run lock check --name lane-a --device emulator-5556
  [ "$status" -eq 4 ]
  [[ "$output" == "not owned: emulator-5556 is not a device of lane-a (recorded: emulator-5554)" ]]
  run lock check --name lane-b --device emulator-5554
  [ "$status" -eq 4 ]
  [[ "$output" == "not owned: the lock is held by lane-a" ]]
}

@test "check refuses with no lock, a stale lock, or a lock without devices" {
  run lock check --name lane-a --device emulator-5554
  [ "$status" -eq 4 ]
  [[ "$output" == "not owned: no live device lock"* ]]
  printf '999999 1000 lane-a\ntoken=t start=\ndevices=emulator-5554\n' >"$L"
  ORCHESTRATE_NOW=1100 run lock check --name lane-a --device emulator-5554
  [ "$status" -eq 4 ]
  [[ "$output" == "not owned: no live device lock"* ]]
  rm -f "$L"
  lock claim --name lane-a --pid $$ >/dev/null
  run lock check --name lane-a --device emulator-5554
  [ "$status" -eq 4 ]
  [[ "$output" == *"(recorded: none)" ]]
}

@test "check --avd compares the emulator's own AVD name with the lane's suffix" {
  lock claim --name lane-a --pid $$ --device emulator-5554 --device emulator-5556 >/dev/null
  echo "Pixel_9_API_36_lane-a" >"$BIN/avd-emulator-5554"
  echo "Automotive_API_35_lane-b" >"$BIN/avd-emulator-5556"
  devices ok "emulator-5554 emulator-5556" ok ""
  run lock check --name lane-a --device emulator-5554 --avd _lane-a
  [ "$status" -eq 0 ]
  [ "$output" = "owned emulator-5554 by lane-a" ]
  # adb's server is started when none runs, as the adb command after the check would do.
  grep -qx 'devices --json --start-adb' "$BATS_TEST_TMPDIR/spectra-calls"
  # Recorded by mistake, but the emulator runs another lane's AVD.
  run lock check --name lane-a --device emulator-5556 --avd _lane-a
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: emulator-5556 runs AVD Automotive_API_35_lane-b, not *_lane-a" ]
  # Listed, but the emulator gives no name; then not listed.
  rm "$BIN/avd-emulator-5554"
  devices ok "emulator-5554=Pixel_9_API_36_lane-a" ok ""
  run lock check --name lane-a --device emulator-5554 --avd _lane-a
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: adb could not read the AVD name of emulator-5554" ]
  run lock check --name lane-a --device emulator-5556 --avd _lane-a
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: spectra lists no Android device emulator-5556" ]
}

@test "check --avd: the lane's boot still waiting does not make another AVD on its port the lane's (#787)" {
  # Spectra names the AVD after the waiting command (-avd Pixel_lane-b -port 5554); the emulator
  # already on 5554 is another one.
  lock claim --name lane-b --pid $$ --device emulator-5554 >/dev/null
  devices ok "emulator-5554=Pixel_lane-b" ok ""
  echo "Pixel_other" >"$BIN/avd-emulator-5554"
  run lock check --name lane-b --device emulator-5554 --avd _lane-b
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: emulator-5554 runs AVD Pixel_other, not *_lane-b" ]
}

@test "record adds a simulator UDID after the claim; check --simulator needs spectra to list it" {
  udid=0D3C1E2A-1111-4222-8333-944455556666
  out=$(lock claim --name lane-ios --pid $$)
  tok=$(echo "$out" | sed -n 's/^token //p')
  run lock record --token wrong --device "$udid"
  [ "$status" -eq 4 ]
  run lock record --token "$tok" --device "$udid"
  [ "$status" -eq 0 ]
  [ "$output" = "recorded $udid" ]
  run lock record --token "$tok" --device "$udid"
  [ "$output" = "recorded $udid" ]
  [[ "$(sed -n 2p "$L")" == "token=$tok start="* ]]
  [ "$(sed -n 3p "$L")" = "devices=$udid" ]
  [[ "$(sed -n 4p "$L")" == proc=?* ]]
  [ "$(wc -l <"$L" | tr -d ' ')" -eq 4 ]
  devices ok "" ok ""
  run lock check --token "$tok" --device "$udid" --simulator
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: spectra lists no simulator $udid" ]
  devices ok "" ok "$udid"
  run lock check --token "$tok" --device "$udid" --simulator
  [ "$status" -eq 0 ]
  run lock check --token wrong --device "$udid"
  [ "$status" -eq 4 ]
  # The token survives record, so release still works.
  run lock release --token "$tok"
  [ "$output" = released ]
}

@test "check --simulator: a simulator is present booted or shut down, from spectra alone (#787)" {
  udid=0D3C1E2A-1111-4222-8333-944455556666
  lock claim --name lane-ios --pid $$ --device "$udid" >/dev/null
  for sims in "$udid=Booted" "AAAA0000-1111-4222-8333-944455556666=Booted $udid"; do
    devices ok "" ok "$sims"
    run lock check --name lane-ios --device "$udid" --simulator
    [ "$status" -eq 0 ]
    [ "$output" = "owned $udid by lane-ios" ]
  done
  grep -qx 'devices --json --all-simulators' "$BATS_TEST_TMPDIR/spectra-calls"
  devices ok "" ok "AAAA0000-1111-4222-8333-944455556666=Booted"
  run lock check --name lane-ios --device "$udid" --simulator
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: spectra lists no simulator $udid" ]
}

@test "check --avd or --simulator: a probe spectra could not run is not owned, naming its status (#787)" {
  udid=0D3C1E2A-1111-4222-8333-944455556666
  lock claim --name lane-a --pid $$ --device emulator-5554 --device "$udid" >/dev/null
  echo "Pixel_lane-a" >"$BIN/avd-emulator-5554"
  devices error "emulator-5554" unsupported "$udid"
  run lock check --name lane-a --device emulator-5554 --avd _lane-a
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: spectra could not list the Android devices (error)" ]
  run lock check --name lane-a --device "$udid" --simulator
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: spectra could not list the simulators (unsupported)" ]
  : >"$BATS_TEST_TMPDIR/spectra-devices.json"
  run lock check --name lane-a --device emulator-5554 --avd _lane-a
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: spectra could not list the Android devices (no answer)" ]
}

@test "check --avd or --simulator without spectra is not owned, with spectra's named error" {
  lock claim --name lane-a --pid $$ --device emulator-5554 >/dev/null
  rm "$BIN/spectra"
  run lock check --name lane-a --device emulator-5554 --avd _lane-a
  [ "$status" -eq 4 ]
  [[ "$output" == *"spectra: not found ($SPECTRA). waaagh requires it; install spectra 0.1.3 or newer:"* ]]
  [[ "$output" == *"not owned: spectra cannot list the host's devices" ]]
  run lock check --name lane-a --device emulator-5554 --simulator
  [ "$status" -eq 4 ]
  # A plain check reads only the lock.
  run lock check --name lane-a --device emulator-5554
  [ "$status" -eq 0 ]
}

@test "bad device ids and incomplete check or record calls are usage errors" {
  run lock claim --name a --pid $$ --device 'emu 1'
  [ "$status" -eq 2 ]
  run lock check --device emulator-5554
  [ "$status" -eq 2 ]
  run lock check --name a --device a --device b
  [ "$status" -eq 2 ]
  run lock record --device a
  [ "$status" -eq 2 ]
  run "$SCRIPTS/device-lock.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"check (--name WHO | --token T)"* ]]
  [[ "$output" == *"Never kills any process."* ]]
  [[ "$output" != *"set -euo pipefail"* ]]
}

@test "doctrine: one blocking wait per gate, device ownership, ready PRs, blockers before dispatch" {
  HYG="$ROOT/skills/orchestrate/subagent-hygiene.md"
  COMMON="$ROOT/skills/orchestrate/roles/_common.md"
  has "$HYG" "## Lanes on gates and devices"
  has "$HYG" "**One blocking wait per gate.**"
  has "$HYG" "until grep -q EXIT= <log>; do sleep 30; done"
  has "$HYG" "Never arm a repeating monitor"
  has "$HYG" "**Confirm device ownership before acting.**"
  has "$HYG" "device-lock.sh check"
  has "$HYG" "**Open PRs ready for review.**"
  has "$HYG" "**Check blockers before dispatch.**"
  has "$COMMON" "device-lock.sh check"
  has "$COMMON" "one blocking command"
  has "$ROOT/skills/orchestrate/SKILL.md" "**Lanes wait once and own their devices**"
  has "$ROOT/skills/orchestrate/SKILL.md" "Missing device evidence is no reason for a draft"
  has "$ROOT/skills/orchestrate/roles/verify-batch.md" "--device <serial or UDID>"
  has "$ROOT/skills/orchestrate/roles/verification.md" "--device <serial or UDID>"
}
