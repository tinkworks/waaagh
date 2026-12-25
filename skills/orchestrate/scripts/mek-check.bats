#!/usr/bin/env bats
# mek as the CI gate (#755): on a repository whose <state dir>/ci-judge names mek, pr-ready.sh and
# main-health.sh take mek's one check as the answer and a red PR's repair note quotes mek's reason;
# without the setting nothing is read and nothing changes. Stubbed gh and mek; the summaries have the
# shape mek posts (a job table, failed jobs as ### sections, passed ones folded).
# Run: bats mek-check.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx" STUBS="$BATS_TEST_TMPDIR/stubs"
  mkdir -p "$FX" "$STUBS" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export ORCHESTRATE_AUTHOR=me ORCHESTRATE_NOW=1790510400 ORCHESTRATE_READ_SLEEP=0 GH_READ_FAKE_SLEEP=1 GH_READ_JITTER=0
  ST="$ORCHESTRATE_STATE_DIR/o__r"; mkdir -p "$ST"
  SHA=abcdef0123456789abcdef0123456789abcdef01
  # $FX/mek.json: the check runs named mek on any commit; $FX/mek-fails: that read answers 502.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
case "$*" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  *"/check-runs?check_name=mek&"*) [ ! -f "$FX/mek-fails" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
    jq '{total_count: length, check_runs: .}' "$FX/mek.json" ;;
  *"actions/runs?branch="*) jq '{workflow_runs: .}' "$FX/runs.json" ;;
  *"actions/runs/77/jobs"*) cat "$FX/jobs.json" ;;
  "api repos/o/r/pulls/1 "*) echo abcdef0123456789abcdef0123456789abcdef01 ;;
  *rules/branches*) cat "$FX/rules.json" 2>/dev/null || echo '[]' ;;
  "api repos/o/r/branches/"*) echo '{"protected":false}' ;;
  *graphql*) echo '{"data":{"repository":{"defaultBranchRef":{"name":"main"}}}}' ;;
  "pr list"*) cat "$FX/prs.json" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  : >"$FX/calls"
  mek_says 5 completed success Passed
}

judged() { echo "${1:-mek}" >"$ST/ci-judge"; }
# mek_says ID STATUS CONCLUSION TITLE [APP] [SUMMARY]: one check run named mek, replacing the others.
mek_says() { check "$@" | jq -s . >"$FX/mek.json"; }
check() {
  jq -cn --argjson id "$1" --arg s "$2" --arg c "$3" --arg t "$4" --arg a "${5:-mek-tinkworks}" --arg m "${6:-}" --arg h "$SHA" \
    '{id: $id, name: "mek", status: $s, conclusion: (if $c == "" then null else $c end), head_sha: $h, app: {slug: $a}, output: {title: $t, summary: $m}}'
}
RED='## Jobs

| Job | Result | | Time |
| --- | --- | --- | --- |
| `test [1/2]` | failed | Failed with exit code 101 | 61.20 s |
| `nagz` | failed | 2 findings, a\|b |  |
| `test cranelift` | advisory: failed | Failed with exit code 1 | |
| `repoRules` | passed | Rules hold |  |

### `test [1/2]`: Failed with exit code 101

assertion failed: left == right
https://github.com/o/r/actions/runs/77

<details><summary><code>repoRules</code>: Rules hold</summary>

Every rule holds.

</details>'
REASON='mek red abcdef012: Failed: test [1/2]: Failed with exit code 101; nagz: 2 findings, a|b'
mc() { run "$SCRIPTS/mek-check.sh" "$@" --repo o/r; }
calls() { grep -c -- "$1" "$FX/calls" || true; }

# shellcheck source=pr_fixture.bash
source "${BATS_TEST_DIRNAME}/pr_fixture.bash"
ci() { jq -cn --arg b "$1" '[{name: "build", workflowName: "CI", conclusion: $b, startedAt: "2026-09-27T01:00:00Z"},
  {name: "ci", workflowName: "CI", conclusion: $b, startedAt: "2026-09-27T01:00:00Z"}]'; }
one_pr() { pr_fixture_row 1 me false false MERGEABLE "$1" | jq -s . >"$FX/prs.json"; }
ready() { run bash -c '"$1/pr-ready.sh" --repo o/r --base main --author me --no-threads "${@:2}" 2>/dev/null | cut -f2,5,6' _ "$SCRIPTS" "$@"; }

@test "judge: no file, an empty one and off are not judged; mek names its App; anything else is refused" {
  mc judge; [ "$status" -eq 3 ]; [ -z "$output" ]
  printf '# mek\n\n' >"$ST/ci-judge"; mc judge; [ "$status" -eq 3 ]
  judged off; mc judge; [ "$status" -eq 3 ]
  judged; mc judge; [ "$status" -eq 0 ]; [ "$output" = mek-tinkworks ]
  judged "mek my-mek"; mc judge; [ "$output" = my-mek ]
  for bad in mekk "mek a b" "mek A/b" "off now"; do judged "$bad"; mc judge; [ "$status" -eq 9 ]; done
  printf 'mek\noff\n' >"$ST/ci-judge"; mc judge; [ "$status" -eq 9 ]
  [ ! -s "$FX/calls" ]
}

@test "state: the newest check by mek's App counts, only success is a pass, and nobody else's check is mek's" {
  judged
  mc state --sha "$SHA"; [ "$output" = "success $SHA 5" ]
  { check 5 completed success Passed; check 6 in_progress "" ""; } | jq -s . >"$FX/mek.json"
  mc state --sha "$SHA"; [ "$output" = "pending $SHA 6" ]
  mek_says 5 completed neutral Skipped; mc state --sha "$SHA"; [ "$output" = "failure $SHA 5" ]
  mek_says 5 completed success Passed github-actions; mc state --sha "$SHA"; [ "$output" = "none $SHA -" ]
  touch "$FX/mek-fails"; mc state --sha "$SHA"; [ "$status" -eq 9 ]
}

@test "why: mek's title and its failed jobs on one line, then what they said, then mek run why" {
  judged; mek_says 5 completed failure Failed mek-tinkworks "$RED"
  mc why --pr 1 --line
  [ "$status" -eq 0 ]; [ "$output" = "$REASON" ]
  printf '#!/bin/sh\necho "mek $*" >>"$FX/calls"\necho "First error: left == right"\n' >"$BATS_TEST_TMPDIR/bin/mek"
  chmod +x "$BATS_TEST_TMPDIR/bin/mek"
  mc why --sha "$SHA"
  [ "${lines[0]}" = "$REASON" ]
  [[ "$output" == *"assertion failed: left == right"*"run 77 (mek):"*"First error: left == right"* ]]
  [[ "$output" != *"Every rule holds"* ]]
  [ "$(calls '^mek run why 77 --repo o/r$')" -eq 1 ]
  [ "$(calls 'actions/runs/77')" -eq 0 ]
}

@test "why --run: falls back to the failed job's log through gh when mek has no answer" {
  judged
  printf '#!/bin/sh\nexit 3\n' >"$BATS_TEST_TMPDIR/bin/mek"; chmod +x "$BATS_TEST_TMPDIR/bin/mek"
  printf '#!/usr/bin/env bash\necho "available /x 9"; echo "excerpt of $*"\n' >"$STUBS/job-log.sh"; chmod +x "$STUBS/job-log.sh"
  export ORCHESTRATE_SCRIPTS_DIR="$STUBS"
  echo '{"jobs":[{"id":1,"name":"ok","conclusion":"success"},{"id":2,"name":"unit","conclusion":"failure"}]}' >"$FX/jobs.json"
  mc why --run 77
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "run 77 (gh):" ]
  [ "${lines[1]}" = "first failed job: unit" ]
  [[ "$output" == *"excerpt of --repo o/r --job 2"* ]]
  echo '{"jobs":[]}' >"$FX/jobs.json"; mc why --run 77; [ "$status" -eq 1 ]
}

@test "why: not judged is 3 with no read, green is 1, unanswered is 10; --app asks without the setting" {
  mc why --sha "$SHA"; [ "$status" -eq 3 ]; [ ! -s "$FX/calls" ]
  mc why --sha "$SHA" --app mek-tinkworks; [ "$status" -eq 1 ]
  judged; mc why --sha "$SHA"; [ "$status" -eq 1 ]
  mek_says 5 queued "" ""; mc why --sha "$SHA"; [ "$status" -eq 10 ]
  echo '[]' >"$FX/mek.json"; mc why --sha "$SHA"; [ "$status" -eq 10 ]
}

@test "pr-ready: without the setting a PR is judged by its own checks and mek is never asked" {
  one_pr "$(ci FAILURE)"
  ready; [ "$output" = $'BLOCK\t0\tfail:build,ci few-checks=0' ]
  one_pr "$(ci SUCCESS)"; ready; [ "$output" = $'READY\t2\t-' ]
  [ "$(calls check_name=mek)" -eq 0 ]
}

@test "pr-ready: on a judged repository mek green is READY whatever else is red, and mek red is fail:mek" {
  judged; one_pr "$(ci FAILURE)"
  ready --min-pass 5; [ "$output" = $'READY\t1\t-' ]
  one_pr "$(ci SUCCESS)"; mek_says 5 completed failure Failed
  ready; [ "$output" = $'BLOCK\t0\tfail:mek few-checks=0' ]
}

@test "pr-ready: mek unanswered is WAIT, unreadable is unknown, and a job named mek is not mek's answer" {
  judged; echo '[]' >"$FX/mek.json"
  one_pr '[{"name":"mek","workflowName":"CI","conclusion":"SUCCESS","startedAt":"2026-09-27T01:00:00Z"}]'
  ready; [ "$output" = $'WAIT\t0\tpending:mek' ]
  mek_says 5 completed success Passed github-actions; ready; [ "$output" = $'WAIT\t0\tpending:mek' ]
  touch "$FX/mek-fails"; ready; [[ "$output" == BLOCK*"checks=unknown" ]]
}

@test "pr-ready: a check GitHub requires still counts beside mek, and a bad setting gives no verdicts" {
  judged; one_pr "$(ci FAILURE)"
  echo '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci"}]}}]' >"$FX/rules.json"
  ready; [ "$output" = $'BLOCK\t1\tfail:ci' ]
  judged mekk
  run "$SCRIPTS/pr-ready.sh" --repo o/r --base main --author me --no-threads
  [ "$status" -eq 3 ]; [[ "$output" == *"ci-judge"*"no verdicts"* ]]
}

@test "main-health: mek's check on main's newest commit is the verdict; with none, the workflow runs are" {
  jq -n '[{name: "CI", id: 9, run_attempt: 1, status: "completed", conclusion: "failure", head_sha: "ffffffffffff", created_at: "2026-12-09T00:00:00Z"}]' >"$FX/runs.json"
  mh() { run bash -c '"$1/main-health.sh" --repo o/r --branch main 2>"$FX/err"' _ "$SCRIPTS"; }
  mh; [ "$status" -eq 1 ]; [ "$output" = "red fffffffff CI=failure(9)" ]
  [ "$(calls check_name=mek)" -eq 0 ]; [ ! -s "$FX/err" ]
  judged; mh; [ "$status" -eq 0 ]; [ "$output" = "green abcdef012 mek@abcdef012" ]; [ ! -f "$ST/MAIN_RED" ]
  mek_says 5 completed failure Failed; mh
  [ "$status" -eq 1 ]; [ "$output" = "red abcdef012 mek=failure" ]; [ "$(head -1 "$ST/MAIN_RED")" = "$output" ]
  mek_says 5 in_progress "" ""; mh; [ "$status" -eq 2 ]; [ -f "$ST/MAIN_RED" ]
  touch "$FX/mek-fails"; mh; [ "$status" -eq 2 ]; rm "$FX/mek-fails"
  echo '[]' >"$FX/mek.json"; mh; [ "$status" -eq 1 ]; [ "$output" = "red fffffffff CI=failure(9)" ]
  grep -q 'mek posted no check on the newest commit of main' "$FX/err"
}

@test "doctrine: the PR doctor asks mek first, and the cloud repair quotes mek's reason" {
  grep -q 'mek-check.sh why' "$SCRIPTS/../roles/pr-doctor.md"
  run "$SCRIPTS/routines.sh" render --role repair --repo o/r --store o/state --env env_none
  [[ "$output" == *"mek-check.sh"*"why --repo o/r --pr <N> --app mek-tinkworks"*"REPAIR-END"* ]]
}
