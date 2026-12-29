#!/usr/bin/env bats
# schedule-health.sh: which scheduled workflows are red. gh-read.sh is a stub that answers from files.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export FX="$BATS_TEST_TMPDIR/fx" ORCHESTRATE_SCRIPTS_DIR="$BATS_TEST_TMPDIR/stubs" ORCHESTRATE_NOW=1795200000
  mkdir -p "$FX" "$ORCHESTRATE_SCRIPTS_DIR"
  cat >"$ORCHESTRATE_SCRIPTS_DIR/gh-read.sh" <<'STUB'
#!/usr/bin/env bash
r=${@: -1}; echo "$r" >>"$FX/calls"
case "$r" in
  */actions/workflows\?*) cat "$FX/workflows" ;;
  */actions/workflows/*) i=${r#*workflows/}; [ ! -f "$FX/refused-${i%%/*}" ] || exit 5; cat "$FX/runs-${i%%/*}" 2>/dev/null || echo '{"workflow_runs": []}' ;;
esac
STUB
  chmod +x "$ORCHESTRATE_SCRIPTS_DIR/gh-read.sh"
  echo '{"workflows": []}' >"$FX/workflows"
}
workflow() { # ID [STATE] [PATH]; its runs have names of their own
  jq --argjson i "$1" --arg s "${2:-active}" --arg p "${3:-.github/workflows/$1.yml}" '.workflows += [{id: $i, state: $s, path: $p, name: "Nightly \($i)"}]' "$FX/workflows" >"$FX/w"
  mv "$FX/w" "$FX/workflows"
}
runs() { # ID "<run> <hours ago> <conclusion or status> [attempt]"...
  local id=$1; shift
  printf '%s\n' "$@" | jq -Rn --argjson now "$ORCHESTRATE_NOW" --arg w "run of $id" '{workflow_runs: [inputs | split(" ") | {id: (.[0] | tonumber), name: $w,
    created_at: ($now - (.[1] | tonumber) * 3600 | todate), run_attempt: ((.[3] // "1") | tonumber)}
    + (if .[2] == "in_progress" then {status: .[2], conclusion: null} else {status: "completed", conclusion: .[2]} end)]}' >"$FX/runs-$id"
}
health() { run "$SCRIPTS/schedule-health.sh" --repo o/r --branch main; }

@test "a workflow whose newest scheduled run failed is red, whatever came before, oldest failure first" {
  workflow 1; workflow 2; workflow 3; workflow 4
  runs 1 "11 5 failure" "10 29 success"
  runs 2 "21 5 success" "20 29 failure"
  runs 3 "31 100 timed_out"
  health
  [ "$status" -eq 1 ]
  [ "${lines[0]}" = $'red\t31\ttimed_out\t2026-11-16T14:40:00Z\t3.yml\tNightly 3' ] || { echo "$output"; false; }
  [[ "${lines[1]}" == $'red\t11\tfailure\t'*$'\t1.yml\tNightly 1' ]]
  # The fourth has no scheduled run: it isn't one of them.
  [ "${lines[2]}" = "schedules red checked=3 red=2" ]
  grep -qxF 'repos/o/r/actions/workflows/1/runs?event=schedule&branch=main&per_page=10' "$FX/calls"
}

@test "cancelled and skipped runs, a run in progress and neutral decide nothing" {
  workflow 1; workflow 2; workflow 3
  runs 1 "13 1 cancelled" "12 2 skipped" "11 25 failure"
  runs 2 "22 0 in_progress" "21 24 failure"
  runs 3 "31 1 neutral" "30 25 failure"
  health
  [ "$status" -eq 1 ]
  [ "${lines[2]}" = "schedules red checked=3 red=2" ] || { echo "$output"; false; }
  [[ "$output" == *$'red\t11\t'* && "$output" == *$'red\t21\t'* ]]
}

@test "a workflow that runs often is red after three failures in a row" {
  workflow 1; workflow 2; workflow 3
  runs 1 "13 0 failure" "12 1 success" "11 2 failure"
  runs 2 "23 0 failure" "22 1 failure" "21 2 failure"
  runs 3 "32 0 failure" "31 1 failure"
  health
  [ "$status" -eq 1 ]
  [ "$(grep -c $'^red\t' <<<"$output")" -eq 1 ] || { echo "$output"; false; }
  [[ "${lines[0]}" == $'red\t23\t'* ]]
}

@test "a run that is being re-run, a schedule that is gone and a workflow that is off are not red" {
  workflow 1; workflow 2; workflow 3 disabled_manually; workflow 4 active dynamic/dependabot/dependabot-updates
  runs 1 "11 5 in_progress 2" "10 29 failure"
  runs 2 "21 900 failure"
  runs 3 "31 1 failure"; runs 4 "41 1 failure"
  health
  [ "$status" -eq 0 ]
  [ "$output" = "schedules green checked=2" ] || { echo "$output"; false; }
}

@test "a list that can't be read is unknown, and nothing is called red" {
  workflow 1; workflow 2
  runs 1 "11 5 failure"; touch "$FX/refused-2"
  health
  [ "$status" -eq 2 ]
  [ "$output" = "unknown the scheduled runs of workflow 2 are unreadable" ] || { echo "$output"; false; }
  echo '{"message": "no"}' >"$FX/runs-2"; rm "$FX/refused-2"
  health
  [ "$status" -eq 2 ]
  echo '{"message": "no"}' >"$FX/workflows"
  health
  [ "$status" -eq 2 ]
  [ "$output" = "unknown the workflow list is unreadable" ] || { echo "$output"; false; }
  # The default branch: exit 1 would say red.
  mkdir -p "$BATS_TEST_TMPDIR/bin"; printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/bin/gh"; chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" run "$SCRIPTS/schedule-health.sh" --repo o/r
  [ "$status" -eq 2 ]
  [ "$output" = "unknown the default branch is unreadable" ] || { echo "$output"; false; }
  run "$SCRIPTS/schedule-health.sh" --nope
  [ "$status" -eq 2 ]
}

@test "a name with a tab or a line break stays one field" {
  workflow 1; runs 1 "11 5 failure"
  jq '.workflows[0].name = "a\tb\nred\t9"' "$FX/workflows" >"$FX/x" && mv "$FX/x" "$FX/workflows"
  health
  [ "${lines[0]##*$'\t'}" = "a b red 9" ] || { echo "$output"; false; }
  [ "${#lines[@]}" -eq 2 ]
}
