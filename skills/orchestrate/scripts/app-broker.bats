#!/usr/bin/env bats
# The waaagh-bot App broker (#268): app-broker.sh dispatches the app-broker.yml workflow (which
# alone holds the App's key) and reads its result; travel-guard.sh switches the ruleset that makes
# GitHub require the App's orchestrate/review status while traveling. gh is stubbed.
# Run: bats app-broker.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" GH_READ_JITTER=0 GH_READ_FAKE_SLEEP=1
  unset WAAAGH_APP_ID ORCHESTRATE_APP_LOGIN
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
gh_args=("$@")
printf '%s\n' "$*" >>"$FX/calls"
# The body a call sends on stdin (--input -), if any.
for a in "$@"; do [ "$a" != "--input" ] || cat >>"$FX/bodies"; done
case "$*" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  "api -X POST repos/o/r/dispatches --input -")
    [ ! -f "$FX/dispatch-fails" ] || { echo "HTTP 403: Resource not accessible by integration" >&2; exit 1; } ;;
  "api --paginate repos/o/r/commits/"*"/statuses"*) cat "$FX/statuses.json" ;;
  "api repos/o/r/issues/5/comments?per_page=100&page="*) echo "[]" ;;   # review-limits.sh: review-limits.bats
  "api repos/o/r/commits/"*"/statuses?per_page=100"*) echo "[]" ;;
  "api repos/o/r/actions/workflows/post-merge.yml/runs?branch=work/7-auto&event=workflow_dispatch&per_page=1"*)
    [ ! -f "$FX/runs-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/runs.json" ;;
  "api repos/o/r/rulesets?"*) [ ! -f "$FX/rulesets-fail" ] || { echo "HTTP 404" >&2; exit 1; }; cat "$FX/rulesets.json" 2>/dev/null || echo '[]' ;;
  "api repos/o/r/rulesets/"*) cat "$FX/ruleset.json" ;;
  "api -X POST repos/o/r/rulesets --input -") echo '{"id": 77}' ;;
  "api -X PUT repos/o/r/rulesets/"*) echo '{}' ;;
  "api repos/tinkworks/waaagh/git/matching-refs/tags/v --jq .[].ref"*)
    [ ! -f "$FX/tags-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/tags" 2>/dev/null || true ;;
  "api repos/tinkworks/waaagh/commits/main --jq .sha"*) echo fedcba9876543210fedcba9876543210fedcba98 ;;
  "api repos/tinkworks/waaagh/commits/v0.10.0 --jq .sha"*) echo 1111111111111111111111111111111111111111 ;;
  "api repos/tinkworks/waaagh/commits/nope --jq .sha"*) echo "HTTP 404: No commit found" >&2; exit 1 ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  SHA=0123456789abcdef0123456789abcdef01234567
}
ab() { "$SCRIPTS/app-broker.sh" "$@" --repo o/r; }
tg() { "$SCRIPTS/travel-guard.sh" "$@" --repo o/r; }
# review_by LOGIN: a ship review of SHA by LOGIN on the PR, the proof op=status needs (#675).
review_by() {
  jq -cn --arg l "$1" --arg b "<!-- waaagh:review $SHA ship -->" \
    '[{id: 1, user: {login: $l}, created_at: "2026-12-01T00:00:00Z", body: $b}]' >>"$FX/comments.json"
}

@test "a status description with a secret is not dispatched (#759)" {
  key="ghp_$(printf 'aB3d%.0s' 1 2 3 4 5 6 7 8 9)"
  unset ORCHESTRATE_GH_API CLAUDE_CODE_REMOTE
  run ab status --pr 5 --sha "$SHA" --description "ship $key"
  [ "$status" -eq 11 ]
  [[ "$output" == *"what looks like a secret in the status description"* && "$output" != *"$key"* ]]
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" run ab status --pr 5 --sha "$SHA" --description "ship"
  [ "$status" -eq 12 ]
  [ ! -e "$FX/calls" ]
  # A cloud session without erk goes on and says so, also the review routine's, which sets no
  # ORCHESTRATE_GH_API; an erk that is there still stops the text.
  for cloud in ORCHESTRATE_GH_API=rest CLAUDE_CODE_REMOTE=true; do
    run env "$cloud" ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" "$SCRIPTS/app-broker.sh" status --pr 5 --sha "$SHA" --description "ship" --repo o/r
    [ "$status" -eq 0 ]
    [[ "$output" == *"the status description was not scanned for secrets"* ]]
    run env "$cloud" "$SCRIPTS/app-broker.sh" status --pr 5 --sha "$SHA" --description "ship $key" --repo o/r
    [ "$status" -eq 11 ]
  done
  [ "$(grep -c dispatches "$FX/calls")" -eq 2 ]
  # A status with no description needs no erk.
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" run ab status --pr 5 --sha "$SHA"
  [ "$status" -eq 0 ]
}

@test "status and merge send a repository_dispatch with the request as its payload" {
  run ab status --pr 5 --sha "$SHA" --description "ship at head"
  [ "$status" -eq 0 ]
  [[ "$output" == "dispatched status pr=5 sha=0123456789ab repo=o/r: confirm with app-broker.sh check --sha $SHA"* ]]
  grep -qxF "api -X POST repos/o/r/dispatches --input -" "$FX/calls"
  [ "$(jq -sc 'last' "$FX/bodies")" = "$(jq -cn --arg s "$SHA" '{event_type: "app-broker", client_payload: {op: "status", pr: "5", sha: $s, state: "success", description: "ship at head"}}')" ]
  run ab merge --pr 5 --sha "$SHA" --method merge
  [ "$status" -eq 0 ]
  [ "$(jq -sc 'last' "$FX/bodies")" = "$(jq -cn --arg s "$SHA" '{event_type: "app-broker", client_payload: {op: "merge", pr: "5", sha: $s, method: "merge"}}')" ]
  # No workflow_dispatch: a cloud session lacks the Actions write it needs (#268).
  [ "$(grep -c 'actions/workflows' "$FX/calls" || true)" -eq 0 ]
  touch "$FX/dispatch-fails"
  run ab status --pr 5 --sha "$SHA"
  [ "$status" -eq 3 ]
  [[ "$output" == "app-broker.sh: dispatch refused: HTTP 403"* ]]
}

@test "rerun sends op=rerun with the run ID, failed jobs unless --full (#648)" {
  run ab rerun --run 4242
  [ "$status" -eq 0 ]
  [[ "$output" == "dispatched rerun run=4242 full=false repo=o/r: confirm on the next pass that run 4242's run_attempt is 2"* ]]
  [ "$(jq -sc 'last' "$FX/bodies")" = '{"event_type":"app-broker","client_payload":{"op":"rerun","run":"4242","full":"false"}}' ]
  run ab rerun --run 4242 --full
  [ "$status" -eq 0 ]
  [ "$(jq -sc 'last.client_payload.full' "$FX/bodies")" = '"true"' ]
  # Never the Actions API itself: the caller has no Actions write.
  [ "$(grep -c 'actions/runs' "$FX/calls" || true)" -eq 0 ]
  touch "$FX/dispatch-fails"
  run ab rerun --run 4242
  [ "$status" -eq 3 ]
  [[ "$output" == "app-broker.sh: dispatch refused: HTTP 403"* ]]
}

@test "dispatch asks the App to start a workflow on main or a work/* branch only (#659)" {
  run ab dispatch --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 0 ]
  [[ "$output" == "dispatched dispatch workflow=post-merge.yml ref=work/7-auto repo=o/r: read the run on the next pass with app-broker.sh result --repo o/r --workflow post-merge.yml --ref work/7-auto"* ]]
  [ "$(jq -sc 'last' "$FX/bodies")" = '{"event_type":"app-broker","client_payload":{"op":"dispatch","workflow":"post-merge.yml","ref":"work/7-auto"}}' ]
  run ab dispatch --workflow release.yaml --ref main
  [ "$status" -eq 0 ]
  [ "$(jq -sc 'last.client_payload | [.workflow, .ref]' "$FX/bodies")" = '["release.yaml","main"]' ]
  # Never the Actions API itself: the caller has no Actions write.
  [ "$(grep -c 'actions/workflows' "$FX/calls" || true)" -eq 0 ]
  n=$(wc -l <"$FX/calls")
  # The allowlist: no other branch, no tag or SHA, no path, never the broker itself.
  for bad in "--ref feature/x" "--ref develop" "--ref work/" "--ref work/../main" "--ref refs/heads/main" \
    "--ref $SHA" "--ref work/7;rm" "--ref" "--workflow"; do
    case "$bad" in --ref*) args=(--workflow post-merge.yml $bad) ;; *) args=(--ref main $bad) ;; esac
    run ab dispatch "${args[@]}"
    [ "$status" -eq 2 ] || { echo "accepted: $bad"; false; }
  done
  for bad in ../ci.yml .github/workflows/ci.yml ci ci.yml.bak app-broker.yml app-broker.yaml '$(id).yml'; do
    run ab dispatch --workflow "$bad" --ref main
    [ "$status" -eq 2 ] || { echo "accepted: $bad"; false; }
  done
  [ "$(wc -l <"$FX/calls")" -eq "$n" ]
  touch "$FX/dispatch-fails"
  run ab dispatch --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 3 ]
  [[ "$output" == "app-broker.sh: dispatch refused: HTTP 403"* ]]
}

@test "result reads the newest workflow_dispatch run of the workflow on the branch (#659)" {
  echo '{"total_count": 0, "workflow_runs": []}' >"$FX/runs.json"
  run ab result --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 4 ]
  [ "$output" = absent ]
  jq -n --arg s "$SHA" '{workflow_runs: [{id: 99, status: "completed", conclusion: "success", head_sha: $s,
    created_at: "2026-12-11T08:00:00Z", html_url: "https://github.com/o/r/actions/runs/99"}]}' >"$FX/runs.json"
  run ab result --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 0 ]
  [ "$output" = "completed success run=99 head=$SHA at 2026-12-11T08:00:00Z https://github.com/o/r/actions/runs/99" ]
  jq '.workflow_runs[0] |= (.status = "in_progress" | .conclusion = null)' "$FX/runs.json" >"$FX/r2" && mv "$FX/r2" "$FX/runs.json"
  run ab result --workflow post-merge.yml --ref work/7-auto
  [[ "$output" == "in_progress - run=99 "* ]]
  touch "$FX/runs-fail"
  run ab result --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 3 ]
  # Reads only: never a dispatch.
  [ "$(grep -c dispatches "$FX/calls" || true)" -eq 0 ]
}

@test "check reads the newest orchestrate/review on the head, and its poster" {
  jq -n '[[{context: "ci", state: "success", creator: {login: "x"}, updated_at: "2026-11-20T01:00:00Z"},
           {context: "orchestrate/review", state: "pending", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-20T01:00:00Z"},
           {context: "orchestrate/review", state: "success", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-20T02:00:00Z"}]]' \
    | jq -c '.[]' >"$FX/statuses.json"
  run ab check --sha "$SHA"
  [ "$status" -eq 0 ]
  [ "$output" = "success by waaagh-bot[bot] at 2026-11-20T02:00:00Z" ]
  echo '[{"context": "ci", "state": "success"}]' >"$FX/statuses.json"
  run ab check --sha "$SHA"
  [ "$status" -eq 4 ]
  [ "$output" = absent ]
}

@test "bad requests are refused before any GitHub call" {
  run ab status --pr 5 --sha abc123
  [ "$status" -eq 2 ]
  run ab merge --pr x --sha "$SHA"
  [ "$status" -eq 2 ]
  run ab status --pr 5 --sha "$SHA" --state shipped
  [ "$status" -eq 2 ]
  run ab merge --pr 5 --sha "$SHA" --method fast-forward
  [ "$status" -eq 2 ]
  run ab status --pr 5 --sha "$SHA" --description "$(printf 'x%.0s' $(seq 1 141))"
  [ "$status" -eq 2 ]
  run "$SCRIPTS/app-broker.sh" approve
  [ "$status" -eq 2 ]
  run ab rerun
  [ "$status" -eq 2 ]
  run ab rerun --run 12abc
  [ "$status" -eq 2 ]
  run ab rerun --run 0
  [ "$status" -eq 2 ]
  [ ! -e "$FX/calls" ]
}

@test "travel-guard creates the ruleset requiring the App's status, then switches it off and on" {
  run tg status
  [ "$output" = absent ]
  run tg on --app-id x
  [ "$status" -eq 2 ]
  run tg on
  [ "$status" -eq 0 ]
  [ "$output" = "on id=77 (created)" ]
  jq -e '.name == "waaagh travel guard" and .enforcement == "active" and .conditions.ref_name.include == ["~DEFAULT_BRANCH"]
    and .rules[0].parameters.required_status_checks == [{context: "orchestrate/review", integration_id: 5846220}]' "$FX/bodies"
  echo '[{"id": 77, "name": "waaagh travel guard"}, {"id": 9, "name": "other"}]' >"$FX/rulesets.json"
  run tg off
  [ "$status" -eq 0 ]
  [ "$output" = "off id=77" ]
  grep -qx 'api -X PUT repos/o/r/rulesets/77 --input -' "$FX/calls"
  [ "$(jq -rs 'last | .enforcement' "$FX/bodies")" = disabled ]
  echo '{"id": 77, "enforcement": "disabled"}' >"$FX/ruleset.json"
  run tg status
  [ "$output" = "off id=77" ]
  # An existing ruleset may name another App (made before #771): on sets the App too.
  run tg on --app-id 42
  [ "$output" = "on id=77" ]
  [ "$(jq -rs 'last | "\(.enforcement) \(.rules[0].parameters.required_status_checks[0].integration_id)"' "$FX/bodies")" = "active 42" ]
  rm "$FX/rulesets.json"; run tg off
  [ "$output" = "absent (nothing to turn off)" ]
  touch "$FX/rulesets-fail"; run tg status
  [ "$status" -eq 3 ]
}

@test "travel-guard: the App ID follows the login; another App needs its ID given (#771)" {
  ORCHESTRATE_APP_LOGIN='TinkWorks-Bot[bot]' WAAAGH_APP_ID=5846220 run tg on
  [ "$status" -eq 0 ]
  [ "$(jq -rs 'last | .rules[0].parameters.required_status_checks[0].integration_id' "$FX/bodies")" = 6221913 ]
  : >"$FX/calls"
  ORCHESTRATE_APP_LOGIN='other[bot]' run tg on
  [ "$status" -eq 2 ]
  [[ "$output" == *"the ID of other[bot] is not known: on needs --app-id"* ]]
  [ ! -s "$FX/calls" ]
  ORCHESTRATE_APP_LOGIN='other[bot]' WAAAGH_APP_ID=42 run tg on
  [ "$status" -eq 0 ]
  [ "$(jq -rs 'last | .rules[0].parameters.required_status_checks[0].integration_id' "$FX/bodies")" = 42 ]
}

@test "workflow pins the broker action; waaagh's own copy differs only in running it locally" {
  # Before the first release tag: main.
  run "$SCRIPTS/app-broker.sh" workflow
  [ "$status" -eq 0 ]
  [[ "$output" == *"uses: tinkworks/waaagh/actions/app-broker@fedcba9876543210fedcba9876543210fedcba98 # main"* ]]
  [[ "$output" != *__WAAAGH_* ]]
  # The newest vX.Y.Z tag by version order, so Dependabot can bump the pin (#359).
  printf 'refs/tags/v0.9.0\nrefs/tags/v0.10.0\nrefs/tags/v0.10.0-rc1\nrefs/tags/vnext\n' >"$FX/tags"
  run "$SCRIPTS/app-broker.sh" workflow
  [ "$status" -eq 0 ]
  [[ "$output" == *"uses: tinkworks/waaagh/actions/app-broker@1111111111111111111111111111111111111111 # v0.10.0"* ]]
  run "$SCRIPTS/app-broker.sh" workflow --ref main
  [[ "$output" == *"@fedcba9876543210fedcba9876543210fedcba98 # main"* ]]
  touch "$FX/tags-fail"; run "$SCRIPTS/app-broker.sh" workflow
  [ "$status" -eq 3 ]
  [[ "$output" == *"cannot list the release tags"* ]]
  rm "$FX/tags-fail" "$FX/tags"
  run "$SCRIPTS/app-broker.sh" workflow --sha "$SHA"
  [[ "$output" == *"actions/app-broker@$SHA # pinned"* ]]
  WAAAGH_REPO=me/fork run "$SCRIPTS/app-broker.sh" workflow --sha "$SHA"
  [[ "$output" == *"uses: me/fork/actions/app-broker@$SHA"* ]]
  run "$SCRIPTS/app-broker.sh" workflow --ref nope
  [ "$status" -eq 3 ]
  run "$SCRIPTS/app-broker.sh" workflow --sha abc
  [ "$status" -eq 2 ]
  # Everything above the steps is the same file: triggers, permissions, concurrency.
  t="$ROOT/skills/orchestrate/templates/app-broker.yml" w="$ROOT/.github/workflows/app-broker.yml"
  diff <(sed -n '1,/^    steps:$/p' "$t") <(sed -n '1,/^    steps:$/p' "$w")
  # The job runs in the main-only environment, with no deployment record (#673).
  [ "$(sed -n '/^  broker:$/,/^    steps:$/p' "$t" | grep -A2 '^    environment:$')" = "    environment:
      name: app-broker
      deployment: false" ]
  grep -qF 'uses: ./actions/app-broker' "$w"
  for f in "$t" "$w"; do
    grep -qF 'private-key: ${{ secrets.GH_APP_PRIVATE_KEY }}' "$f"
    grep -qF 'allowed-actors: ${{ vars.APP_BROKER_ACTORS }}' "$f"
    grep -qF 'types: [app-broker]' "$f"
  done
}

@test "the broker action keeps the key in the run and checks the head and the App's status" {
  a="$ROOT/actions/app-broker/action.yml"
  grep -qF 'repositories: ${{ github.event.repository.name }}' "$a"
  # Inputs reach the shell through the environment only: no ${{ }} inside any run block.
  spliced=$(awk '/^ +run: \|/ { inrun = 1; ind = match($0, /[^ ]/); next }
    inrun && NF && match($0, /[^ ]/) <= ind { inrun = 0 }
    inrun && /\$\{\{/ { print NR ": " $0 }' "$a")
  [ -z "$spliced" ] || { echo "expression in a run block: $spliced"; false; }
  [ "$(grep -c 'run: |' "$a")" -eq 5 ]
  grep -qF '[[ "$head" == "$SHA" ]]' "$a"
  grep -qF '"$BOT"' "$a"
  grep -qF 'case "$OP" in status | merge | rerun | dispatch)' "$a"
  # rerun (#648): once per run, never a fork's, and the token gets Actions write only for it.
  grep -qF '[[ "$attempt" == 1 ]]' "$a"
  grep -qF '.head_repository.full_name' "$a"
  grep -qF "permission-actions: \${{ (steps.request.outputs.op == 'rerun' || steps.request.outputs.op == 'dispatch') && 'write' || '' }}" "$a"
  grep -qF 'actions/runs/$RUN/rerun-failed-jobs' "$a"
  # dispatch (#659, #673): the checks are in dispatch-check.sh (app-broker-dispatch.bats runs them);
  # the list is an input, the check runs from the action's own directory, and the dispatch step
  # refuses when the branch moved since the check.
  grep -qF 'DISPATCH_WORKFLOWS: ${{ inputs.dispatch-workflows }}' "$a"
  grep -qF 'bash "$ACTION_PATH/dispatch-check.sh"' "$a"
  grep -qF 'bash "$ACTION_PATH/dispatch-run.sh"' "$a"
  grep -qF '[[ "$now" == "$CHECKED_SHA" ]]' "$ROOT/actions/app-broker/dispatch-run.sh"
  grep -qF 'actions/workflows/$WORKFLOW/dispatches" -f ref="refs/heads/$REF"' "$ROOT/actions/app-broker/dispatch-run.sh"
  # Every third-party step is pinned to a commit.
  [ -z "$(grep -E '^ +uses: [^.][^@]*@[^0-9a-f]' "$a")" ]
}

@test "a merge asks for Workflows write only when the PR changes a workflow file" {
  a="$ROOT/actions/app-broker/action.yml"
  grep -qF "permission-workflows: \${{ steps.request.outputs.workflows == 'true' && 'write' || '' }}" "$a"
  # Run the action's own request step against a fake gh.
  awk '/^      run: \|/ { on = 1; next } on && /^    - name:/ { exit } on { sub(/^        /, ""); print }' "$a" >"$FX/request.sh"
  mkdir -p "$FX/rbin"
  cat >"$FX/rbin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"/files?"*) [[ ! -e "$FX/files-fail" ]] || exit 1; jq -r "${@: -1}" "$FX/files.json" ;;
  *"/issues/5/comments?"*) cat "$FX/comments.json" ;;
  *) cat "$FX/pr.json" ;;
esac
EOF
  chmod +x "$FX/rbin/gh"
  export FX
  review_by o
  request() { # op changed_files files-json
    jq -n --arg s "$SHA" --argjson n "$2" '{state: "open", changed_files: $n, head: {sha: $s, repo: {full_name: "o/r"}}}' >"$FX/pr.json"
    echo "$3" >"$FX/files.json"; : >"$FX/out"
    run env PATH="$FX/rbin:$PATH" GH_REPO=o/r ACTOR=o OWNER=o OWNER_TYPE=User ALLOWED="" OP="$1" PR=5 SHA="$SHA" STATE=success \
      DESCRIPTION="" METHOD="" RUN="" FULL="" WORKFLOW="" REF="" GITHUB_OUTPUT="$FX/out" ACTION_PATH="${a%/*}" RUNNER_TEMP="$FX" bash "$FX/request.sh"
  }
  request merge 1 '[{"filename": "src/a.sh"}, {"filename": "docs/.github/workflows/x.yml"}, {"filename": ".github/dependabot.yml"}]'
  [ "$status" -eq 0 ]; grep -qx workflows=false "$FX/out"
  request merge 2 '[{"filename": "src/a.sh"}, {"filename": ".github/workflows/ci.yml"}]'
  [ "$status" -eq 0 ]; grep -qx workflows=true "$FX/out"
  request merge 1 '[{"filename": "old/ci.yml", "previous_filename": ".github/workflows/ci.yml"}]'
  [ "$status" -eq 0 ]; grep -qx workflows=true "$FX/out"
  request merge 3001 '[{"filename": "src/a.sh"}]'
  [ "$status" -eq 0 ]; grep -qx workflows=true "$FX/out"
  # A status never asks for it, and never lists the files.
  touch "$FX/files-fail"
  request status 1 '[]'
  [ "$status" -eq 0 ]; grep -qx workflows=false "$FX/out"
  request merge 1 '[]'
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot list the files of PR 5"* ]]
  [ ! -s "$FX/out" ]
}

@test "on an organization's repository an unset APP_BROKER_ACTORS refuses every caller, naming the variable (#810)" {
  a="$ROOT/actions/app-broker/action.yml"
  grep -qF 'OWNER_TYPE: ${{ github.event.repository.owner.type }}' "$a"
  awk '/^      run: \|/ { on = 1; next } on && /^    - name:/ { exit } on { sub(/^        /, ""); print }' "$a" >"$FX/request.sh"
  mkdir -p "$FX/rbin"
  # The owner's type from the API, when the event does not carry it; anything else is the PR.
  cat >"$FX/rbin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FX/rcalls"
case "$*" in
  "api repos/tinkworks/r --jq .owner.type") [[ ! -e "$FX/owner-fail" ]] || exit 1; echo "${API_OWNER_TYPE:?}" ;;
  *"/issues/5/comments?"*) cat "$FX/comments.json" ;;
  *) cat "$FX/pr.json" ;;
esac
EOF
  chmod +x "$FX/rbin/gh"
  export FX
  review_by kaeawc; review_by tinkworks
  jq -n --arg s "$SHA" '{state: "open", changed_files: 1, head: {sha: $s, repo: {full_name: "tinkworks/r"}}}' >"$FX/pr.json"
  request() { # actor allowed owner-type
    : >"$FX/out"
    run env PATH="$FX/rbin:$PATH" GH_REPO=tinkworks/r ACTOR="$1" OWNER=tinkworks OWNER_TYPE="$3" ALLOWED="$2" OP=status PR=5 \
      SHA="$SHA" STATE=success DESCRIPTION="" METHOD="" RUN="" FULL="" WORKFLOW="" REF="" GITHUB_OUTPUT="$FX/out" \
      ACTION_PATH="${a%/*}" RUNNER_TEMP="$FX" bash "$FX/request.sh"
  }
  for allowed in "" " " " , "; do
    request kaeawc "$allowed" Organization
    [ "$status" -eq 1 ]
    [[ "$output" == "::error::APP_BROKER_ACTORS is unset, and tinkworks/r belongs to an organization (tinkworks), which is never a caller"* ]]
    [[ "$output" == *"gh variable set APP_BROKER_ACTORS --repo tinkworks/r --body LOGIN[,LOGIN]"* ]]
    [[ "$output" != *"allowed: tinkworks"* ]]
    [ ! -s "$FX/out" ]
  done
  # Not even the organization's name passes.
  request tinkworks "" Organization
  [ "$status" -eq 1 ]
  # With the variable set, the listed login passes and another does not.
  request kaeawc "someone, kaeawc" Organization
  [ "$status" -eq 0 ]; grep -qx op=status "$FX/out"
  request stranger "kaeawc" Organization
  [ "$status" -eq 1 ]
  [ "$output" = "::error::stranger may not use the broker (allowed: kaeawc)" ]
  # A personal repository keeps the owner as the default caller.
  request tinkworks "" User
  [ "$status" -eq 0 ]
  request kaeawc "" User
  [ "$status" -eq 1 ]
  [ "$output" = "::error::kaeawc may not use the broker (allowed: tinkworks)" ]
  # The event's type is used as given; without one the API says, and an unreadable owner refuses.
  [ "$(grep -c owner.type "$FX/rcalls" || true)" -eq 0 ]
  API_OWNER_TYPE=Organization request kaeawc "" ""
  [ "$status" -eq 1 ]; [[ "$output" == *"APP_BROKER_ACTORS is unset"* ]]
  API_OWNER_TYPE=User request tinkworks "" ""
  [ "$status" -eq 0 ]
  touch "$FX/owner-fail"
  API_OWNER_TYPE=User request tinkworks "" ""
  [ "$status" -eq 1 ]; [[ "$output" == *"owner of tinkworks/r is unreadable"* ]]
}

# A target repository for workflow --repo and doctor (#810), from files in $FX/t: repo (login, type,
# default branch), me, actors (absent: 404), app-broker.yml (absent: 404), installations.json; and,
# for the App's key (#673), JSON answers environments, policies, custom, env-secrets, repo-secrets and
# org-secrets (absent: 403, as for a login that may not read them).
target() {
  mkdir -p "$FX/t"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FX/calls"
t=$FX/t q="${*: -1}"
answer() {
  [[ -e "$t/$1" ]] || { echo "HTTP ${NO_READ:-403}: Must have admin rights" >&2; exit 1; }
  jq -r "$q" "$t/$1"
}
case "$*" in
  "api repos/tinkworks/r --jq "*) [[ ! -e "$t/repo-fail" ]] || { echo "HTTP 502" >&2; exit 1; }; cat "$t/repo" ;;
  "api user --jq .login"*) cat "$t/me" ;;
  "api repos/tinkworks/r/actions/variables/APP_BROKER_ACTORS --jq .value"*)
    [[ ! -e "$t/actors-forbidden" ]] || { echo "HTTP 403: Resource not accessible" >&2; exit 1; }
    [[ -e "$t/actors" ]] || { echo "HTTP 404: Not Found" >&2; exit 1; }; cat "$t/actors" ;;
  "api --paginate repos/tinkworks/r/actions/organization-variables?per_page=100 --jq "*) answer org-variables ;;
  "api repos/tinkworks/r/contents/.github/workflows/app-broker.yml --jq "*)
    [[ -e "$t/app-broker.yml" ]] || { echo "HTTP 404: Not Found" >&2; exit 1; }; cat "$t/app-broker.yml" ;;
  "api repos/tinkworks/waaagh/commits/v0.1.5 --jq .sha"*) echo 1111111111111111111111111111111111111111 ;;
  "api repos/tinkworks/waaagh/commits/v0.1.4 --jq .sha"*) echo 4444444444444444444444444444444444444444 ;;
  "api repos/tinkworks/waaagh/git/matching-refs/tags/v --jq .[].ref"*) printf 'refs/tags/v0.1.4\nrefs/tags/v0.1.5\nrefs/tags/v0.1.10\n' ;;
  "api --paginate orgs/tinkworks/installations?per_page=100 --jq "*)
    [[ -e "$t/installations.json" ]] || { echo "HTTP 403: Must have admin rights" >&2; exit 1; }
    jq -c "${@: -1}" "$t/installations.json" ;;
  "api --paginate repos/tinkworks/r/environments?per_page=100 --jq "*) answer environments ;;
  "api --paginate repos/tinkworks/r/environments/app-broker/deployment-branch-policies?per_page=100 --jq "*) answer policies ;;
  "api repos/tinkworks/r/environments/app-broker/deployment_protection_rules --jq "*) q=$4; answer custom ;;
  "api --paginate repos/tinkworks/r/environments/app-broker/secrets?per_page=100 --jq "*) answer env-secrets ;;
  "api --paginate repos/tinkworks/r/actions/secrets?per_page=100 --jq "*) answer repo-secrets ;;
  "api --paginate repos/tinkworks/r/actions/organization-secrets?per_page=100 --jq "*) answer org-secrets ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  printf 'tinkworks\tOrganization\tmain\n' >"$FX/t/repo"
  echo kaeawc >"$FX/t/me"
  org_actors
  environment main; holds env-secrets; holds repo-secrets; holds org-secrets GH_APP_ID GH_APP_PRIVATE_KEY
}
# environment POLICY...: app-broker exists and allows the branches named (tag:NAME for a tag).
environment() {
  echo '{"environments": [{"name": "production", "deployment_branch_policy": null},
    {"name": "app-broker", "protection_rules": [{"type": "branch_policy"}],
     "deployment_branch_policy": {"custom_branch_policies": true, "protected_branches": false}}]}' >"$FX/t/environments"
  echo '{"total_count": 0, "custom_deployment_protection_rules": []}' >"$FX/t/custom"
  jq -n '{branch_policies: [$ARGS.positional[] | if startswith("tag:") then {type: "tag", name: .[4:]} else {type: "branch", name: .} end]}' --args "$@" >"$FX/t/policies"
}
# org_actors [VALUE]: the organization's variables this repository sees, APP_BROKER_ACTORS among them when given.
org_actors() { jq -n '{variables: ([{name: "OTHER", value: "x"}] + [$ARGS.positional[] | {name: "APP_BROKER_ACTORS", value: .}])}' --args "$@" >"$FX/t/org-variables"; }
# holds WHERE NAME...: the secret names a listing answers with.
holds() { local w=$1; shift; jq -n '{secrets: [$ARGS.positional[] | {name: .}]}' --args "$@" >"$FX/t/$w"; }
doctor() { run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r; }
# The broker workflow as GitHub stores it, pinned to v0.1.5's commit with the comment given.
installed() {
  "$SCRIPTS/app-broker.sh" workflow --sha 1111111111111111111111111111111111111111 |
    sed "s|# pinned|# ${1:-v0.1.5}|" >"$FX/t/app-broker.yml"
}
perms() {
  jq -n --argjson p "$1" '{installations: [{app_slug: "other", repository_selection: "all", permissions: {}},
    {app_slug: "tinkworks-bot", repository_selection: "all", permissions: $p}]}' >"$FX/t/installations.json"
}
ALL='{"statuses": "write", "contents": "write", "pull_requests": "write", "workflows": "write", "actions": "write", "metadata": "read"}'

@test "workflow --repo checks APP_BROKER_ACTORS and prints the command that sets it, never setting it (#810)" {
  target
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --repo tinkworks/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"actions/app-broker@$SHA # pinned"* && "$output" != *"APP_BROKER_ACTORS on"* ]]
  [[ "$stderr" == *"APP_BROKER_ACTORS on tinkworks/r is unset, and tinkworks is an organization, never a caller: the broker refuses everyone. It needs kaeawc"* ]]
  [[ "$stderr" == *$'\n''  gh variable set APP_BROKER_ACTORS --repo tinkworks/r --body "kaeawc"' ]]
  echo "someone" >"$FX/t/actors"
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --repo tinkworks/r
  [[ "$stderr" == *'is "someone", without kaeawc'* && "$stderr" == *'--body "someone,kaeawc"' ]]
  echo "someone, kaeawc" >"$FX/t/actors"
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --repo tinkworks/r
  [ "$stderr" = "app-broker.sh: APP_BROKER_ACTORS on tinkworks/r: someone, kaeawc" ]
  # A personal repository: unset is the owner, which is enough when the owner dispatches.
  rm "$FX/t/actors"; printf 'kaeawc\tUser\tmain\n' >"$FX/t/repo"
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --repo tinkworks/r
  [ "$stderr" = "app-broker.sh: APP_BROKER_ACTORS on tinkworks/r: unset (the owner, kaeawc)" ]
  # Only reads: no gh call writes.
  [ "$(grep -c -e ' -X ' -e 'variable set' "$FX/calls" || true)" -eq 0 ]
  # Without --repo, no check at all.
  : >"$FX/calls"
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA"
  [ -z "$stderr" ]; [ ! -s "$FX/calls" ]
  run "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --repo 'bad repo'
  [ "$status" -eq 2 ]
}

@test "doctor reports the workflow, its pin, the callers and the App's permissions per op (#810)" {
  target; installed; perms "$ALL"; echo kaeawc >"$FX/t/actors"
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r
  [ "$status" -eq 0 ]
  [ "$output" = "repo: tinkworks/r (Organization, default branch main)
workflow: installed (.github/workflows/app-broker.yml on main)
pin: tinkworks/waaagh/actions/app-broker@1111111111111111111111111111111111111111 (matches v0.1.5; newest release v0.1.10)
callers: kaeawc
environment: app-broker: exists, allows only branch main
environment rules: required reviewers: no; custom protection rules: none
broker job: runs in environment app-broker
key in environment: GH_APP_ID no, GH_APP_PRIVATE_KEY no
key in repository: GH_APP_ID no, GH_APP_PRIVATE_KEY no
key in organization: GH_APP_ID yes, GH_APP_PRIVATE_KEY yes
app: tinkworks-bot installed on all repositories of tinkworks
op status: statuses write: ok
op merge: contents write: ok, pull_requests write: ok; a PR that changes a workflow file: workflows write: ok
op rerun: actions write: ok
op dispatch: actions write: ok; dispatch-workflows: empty (starts nothing)
move: (the owner's step, in a terminal) app-broker-key.sh --pem FILE --apply tinkworks/r
move: a workflow on any branch can still read the key: delete the organization secrets once the environment holds it and no other workflow reads them" ]
  # Unset on an organization: refused, and the fix is the command, not done.
  rm "$FX/t/actors"
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r
  [ "$status" -eq 1 ]
  [[ "$output" == *$'\n''callers: unset: refused on an organization'$'\n'* ]]
  [[ "$output" == *$'\n''problem: APP_BROKER_ACTORS on tinkworks/r is unset'* ]]
  [[ "$output" == *$'\n''fix: gh variable set APP_BROKER_ACTORS --repo tinkworks/r --body "kaeawc"' ]]
  # A missing permission names the op it breaks; a comment that is not the pin's tag is said.
  echo kaeawc >"$FX/t/actors"
  perms '{"statuses": "write", "contents": "write", "pull_requests": "write", "workflows": "read"}'
  installed v0.1.4
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r
  [ "$status" -eq 1 ]
  [[ "$output" == *"(its comment says v0.1.4, but v0.1.4 is 444444444444; newest release v0.1.10)"* ]]
  [[ "$output" == *"workflows write: missing (has read)"* && "$output" == *"op rerun: actions write: missing (has none)"* ]]
  [[ "$output" == *$'\n''problem: tinkworks-bot lacks workflows write'$'\n''problem: tinkworks-bot lacks actions write' ]]
  # Unreadable installations and variable: unknown, not a problem; what to check is printed.
  rm "$FX/t/installations.json"; touch "$FX/t/actors-forbidden"; installed
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"callers: unknown (APP_BROKER_ACTORS unreadable)"* ]]
  [[ "$output" == *"app: tinkworks-bot: unknown (the installations of tinkworks are unreadable to kaeawc)"* ]]
  [[ "$output" == *"op status: statuses write: unknown"* ]]
  [[ "$output" == *$'\n''check: cannot read APP_BROKER_ACTORS on tinkworks/r'*$'\n''fix: gh variable set APP_BROKER_ACTORS --repo tinkworks/r --body "kaeawc"' ]]
  # No broker workflow; then the dispatch list as installed.
  rm "$FX/t/actors-forbidden"; perms "$ALL"; rm "$FX/t/app-broker.yml"
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r
  [ "$status" -eq 1 ]
  [[ "$output" == *"workflow: absent"* && "$output" == *"problem: no broker workflow: every op is refused"* ]]
  installed; sed -i.bak 's|dispatch-workflows: ""|dispatch-workflows: "lint.yml, coverage.yml"|' "$FX/t/app-broker.yml"
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r
  [[ "$output" == *"dispatch-workflows: lint.yml, coverage.yml"* ]]
  # waaagh's own copy runs the local action.
  sed -i.bak 's|uses: tinkworks/waaagh/actions/app-broker@.*|uses: ./actions/app-broker|' "$FX/t/app-broker.yml"
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r
  [[ "$output" == *"pin: local (./actions/app-broker"* ]]
  # A personal repository: the App's installation is unknown; unset means the owner.
  printf 'kaeawc\tUser\tmain\n' >"$FX/t/repo"; rm "$FX/t/actors"; holds repo-secrets GH_APP_ID GH_APP_PRIVATE_KEY
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"callers: unset: the owner (kaeawc) only"* && "$output" == *"app: tinkworks-bot: unknown"* ]]
  # Read-only, and an unreadable repository is exit 3.
  [ "$(grep -c -e ' -X ' -e 'variable set' "$FX/calls" || true)" -eq 0 ]
  touch "$FX/t/repo-fail"
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r
  [ "$status" -eq 3 ]
  run "$SCRIPTS/app-broker.sh" doctor --repo tinkworks/r --sha "$SHA"
  [ "$status" -eq 2 ]
}

@test "doctor: with no repository variable the organization's APP_BROKER_ACTORS counts, as it does in the job" {
  target; installed; perms "$ALL"
  org_actors "kaeawc"
  doctor
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *$'\n'"callers: kaeawc (the organization's variable)"$'\n'* && "$output" != *"unset"* ]]
  # Without the login that dispatches, the fix is still printed, with the organization's names kept.
  org_actors "someone"
  doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *'problem: APP_BROKER_ACTORS on tinkworks/r is "someone" (the organization'"'"'s variable), without kaeawc'* && "$output" == *'--body "someone,kaeawc"' ]]
  # The repository's own variable wins.
  echo kaeawc >"$FX/t/actors"
  doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\n''callers: kaeawc'$'\n'* ]]
  # A list that can't be read is unknown, never unset.
  rm "$FX/t/actors" "$FX/t/org-variables"
  doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"callers: unknown (APP_BROKER_ACTORS unreadable)"* ]]
}

@test "workflow --repo says when the list is the organization's, and that the fix overrides it" {
  target
  org_actors "kaeawc"
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --repo tinkworks/r
  [ "$status" -eq 0 ]
  [ "$stderr" = "app-broker.sh: APP_BROKER_ACTORS on tinkworks/r: kaeawc (the organization's variable)" ]
  org_actors "someone"
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --repo tinkworks/r
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"is \"someone\" (the organization's variable), without kaeawc"* ]]
  [[ "$stderr" == *"the fix sets a repository variable, which then overrides the organization's. Set it"* ]]
  [[ "$stderr" == *'--body "someone,kaeawc"' ]]
  # The repository's own list is not called the organization's.
  echo "someone" >"$FX/t/actors"
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --repo tinkworks/r
  [[ "$stderr" == *'is "someone", without kaeawc'* && "$stderr" != *"the organization's"* ]]
}

@test "doctor says where the App's key can be read, and what is left to move (#673)" {
  target; installed; perms "$ALL"; echo kaeawc >"$FX/t/actors"
  # Moved: only the environment holds it, and nothing is left.
  holds env-secrets GH_APP_ID GH_APP_PRIVATE_KEY OTHER; holds org-secrets HOMEBREW
  doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\n''key in environment: GH_APP_ID yes, GH_APP_PRIVATE_KEY yes'$'\n'* ]]
  [[ "$output" == *$'\n''key in organization: GH_APP_ID no, GH_APP_PRIVATE_KEY no'$'\n'* ]]
  [[ "$output" != *"move:"* && "$output" != *"problem:"* ]]
  # A copy left on the repository is named; so is a job outside the environment, which reads nothing.
  holds repo-secrets GH_APP_PRIVATE_KEY
  doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"key in repository: GH_APP_ID no, GH_APP_PRIVATE_KEY yes"* && "$output" == *"delete the repository secrets once"* ]]
  holds repo-secrets
  sed -i.bak -e '/^    environment:$/d' -e '/^      name: app-broker$/d' -e '/^      deployment: false$/d' "$FX/t/app-broker.yml"
  doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"broker job: runs in no environment app-broker"* && "$output" == *"move: run the broker job in the environment"* ]]
  [[ "$output" == *"problem: the broker job can read no GH_APP_ID"* && "$output" == *"problem: the broker job can read no GH_APP_PRIVATE_KEY"* ]]
  # The short form counts too.
  awk '{ print } /^    timeout-minutes: 5$/ { print "    environment: \"app-broker\" # main only" }' "$FX/t/app-broker.yml" >"$FX/t/new"
  mv "$FX/t/new" "$FX/t/app-broker.yml"
  doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"broker job: runs in environment app-broker"* ]]
  # Only reads.
  [ "$(grep -c -e ' -X ' -e ' set ' "$FX/calls" || true)" -eq 0 ]
}

@test "doctor accepts only an environment that allows the default branch and nothing else (#673)" {
  target; installed; perms "$ALL"; echo kaeawc >"$FX/t/actors"
  for p in "main work/*" "main tag:main" "*" "main*"; do
    set -f; environment $p; set +f
    doctor
    [ "$status" -eq 0 ]
    [[ "$output" == *"environment: app-broker: exists, but does not allow only branch main (it allows: "* ]] || { echo "$p: $output"; false; }
    [[ "$output" == *"move: (the owner's step) https://github.com/tinkworks/r/settings/environments"* ]]
  done
  # One that keeps main out refuses every op.
  for p in "" "release" "tag:main"; do
    environment $p
    doctor
    [ "$status" -eq 1 ]
    [[ "$output" == *"problem: environment app-broker does not let main in: every op is refused"* ]]
  done
  for p in null '{"custom_branch_policies": false, "protected_branches": true}'; do
    jq -n --argjson p "$p" '{environments: [{name: "App-Broker", deployment_branch_policy: $p}]}' >"$FX/t/environments"
    doctor
    [[ "$output" == *"environment: app-broker: exists, but allows every "* ]]
  done
  # Absent: GitHub would create it with no policy, so the owner creates it first.
  echo '{"environments": []}' >"$FX/t/environments"
  doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"environment: app-broker: absent"* && "$output" == *"key in environment: GH_APP_ID no, GH_APP_PRIVATE_KEY no"* ]]
  [[ "$output" == *"move: (the owner's step) gh api -X PUT repos/tinkworks/r/environments/app-broker "* ]]
  [[ "$output" == *"move: (the owner's step) gh api -X POST repos/tinkworks/r/environments/app-broker/deployment-branch-policies -f name=main -f type=branch"* ]]
  # The default branch counts under its own name.
  printf 'tinkworks\tOrganization\ttrunk\n' >"$FX/t/repo"; environment trunk
  doctor
  [[ "$output" == *"environment: app-broker: exists, allows only branch trunk"* ]]
}

@test "doctor calls what it may not read unknown, never ok or absent (#673)" {
  target; installed; perms "$ALL"; echo kaeawc >"$FX/t/actors"
  # GitHub answers 403 or, to hide something, 404: neither says a secret is not there.
  for code in 403 404; do
    export NO_READ=$code
    rm -f "$FX/t/environments" "$FX/t/policies" "$FX/t/custom" "$FX/t"/*-secrets
    doctor
    [ "$status" -eq 0 ]
    [[ "$output" == *"environment: app-broker: unknown (cannot list the environments of tinkworks/r)"* ]]
    for w in environment repository organization; do
      [[ "$output" == *$'\n'"key in $w: GH_APP_ID unknown, GH_APP_PRIVATE_KEY unknown"$'\n'* ]]
    done
    [[ "$output" == *"move: cannot tell whether environment app-broker allows only main"* ]]
    [[ "$output" == *"move: cannot tell whether environment app-broker holds the key"* ]]
    [[ "$output" == *"environment rules: required reviewers: unknown; custom protection rules: unknown"* ]]
    [[ "$output" == *"move: cannot tell whether environment app-broker has required reviewers or a custom protection rule"* ]]
    [[ "$output" == *"move: cannot tell whether a repository or organization secret still holds the key"* ]]
    # The environment is there, but not its policies.
    environment main; rm "$FX/t/policies"
    doctor
    [[ "$output" == *"environment: app-broker: exists; its branch policy is unknown (unreadable)"* && "$output" != *"allows only branch"* ]]
  done
  # An answer in a form this script does not know is unknown too.
  echo '{"branch_policies": [{"name": "main"}]}' >"$FX/t/policies"
  doctor
  [[ "$output" == *"environment: app-broker: exists; its branch policy is unknown"* && "$output" != *"allows only branch"* ]]
  echo '{"environments": [{"name": "app-broker", "deployment_branch_policy": {}}]}' >"$FX/t/environments"
  doctor
  [[ "$output" == *"environment: app-broker: exists; its branch policy is unknown"* && "$output" != *"allows only branch"* ]]
}

@test "doctor judges the broker job's own environment, not another job's (#673)" {
  target; perms "$ALL"; echo kaeawc >"$FX/t/actors"
  # wf ENVIRONMENT_LINES: a file with three jobs, of which only the second is the broker.
  wf() {
    printf '%s\n' 'on: push' 'jobs:' '  before:' '    environment: app-broker' '    steps:' '      - run: true' \
      '  broker:' '    runs-on: x' "$@" '    steps:' '      - name: Act' \
      '        uses: tinkworks/waaagh/actions/app-broker@1111111111111111111111111111111111111111 # v0.1.5' \
      '  after:' '    environment:' '      name: app-broker' '    steps:' '      - run: true' >"$FX/t/app-broker.yml"
  }
  wf; doctor
  [[ "$output" == *$'\n''broker job: runs in no environment app-broker'$'\n'* && "$output" == *"move: run the broker job in the environment"* ]]
  wf '    environment: production'; doctor
  [[ "$output" == *$'\n''broker job: runs in no environment app-broker (it names production)'$'\n'* ]]
  # A name elsewhere in the job is not its environment.
  wf '    env:' '      name: app-broker'; doctor
  [[ "$output" == *$'\n''broker job: runs in no environment app-broker'$'\n'* ]]
  wf '    environment: ${{ vars.WHERE }}'; doctor
  [[ "$output" == *"broker job: unknown (its environment cannot be told from the workflow)"* ]]
  for e in '    environment: "app-broker"' '    environment: {name: app-broker, deployment: false}'; do
    wf "$e"; doctor
    [[ "$output" == *$'\n''broker job: runs in environment app-broker'$'\n'* ]] || { echo "$e: $output"; false; }
  done
  wf '    environment:' '      deployment: false' '      # the key' '      name: app-broker'; doctor
  [[ "$output" == *$'\n''broker job: runs in environment app-broker'$'\n'* ]]
}

@test "doctor reports required reviewers and custom protection rules, which stop the broker (#673)" {
  target; installed; perms "$ALL"; echo kaeawc >"$FX/t/actors"
  jq '.environments[1].protection_rules += [{type: "required_reviewers", reviewers: []}]' "$FX/t/environments" >"$FX/t/e2"
  cp "$FX/t/environments" "$FX/t/e1"; cp "$FX/t/e2" "$FX/t/environments"
  doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"environment rules: required reviewers: yes; custom protection rules: none"* ]]
  [[ "$output" == *"problem: environment app-broker has required reviewers: every op waits until one approves its run; remove it at https://github.com/tinkworks/r/settings/environments"* ]]
  cp "$FX/t/e1" "$FX/t/environments"
  echo '{"custom_deployment_protection_rules": [{"enabled": true, "app": {"slug": "gate"}}, {"enabled": false, "app": {"slug": "off"}}]}' >"$FX/t/custom"
  doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"environment rules: required reviewers: no; custom protection rules: gate"$'\n'* ]]
  [[ "$output" == *"problem: environment app-broker has a custom protection rule (gate): GitHub fails a job with deployment: false there"* ]]
  # With a deployment record the job waits; a job outside the environment is not stopped yet.
  sed -i.bak '/^      deployment: false$/d' "$FX/t/app-broker.yml"
  doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"custom protection rule (gate): every op waits for it"* ]]
  sed -i.bak -e '/^    environment:$/d' -e '/^      name: app-broker$/d' "$FX/t/app-broker.yml"
  doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"move: (the owner's step) environment app-broker has a custom protection rule (gate)"* && "$output" != *"problem:"* ]]
}

# --- the app-broker skill (#811) ----------------------------------------------------------------

@test "the app-broker skill lists exactly the ops app-broker.sh takes, each with an example (#811)" {
  local skill="$ROOT/skills/app-broker/SKILL.md" ops listed op
  # From the usage lines of the header, and from the case that accepts them: all three agree.
  ops=$(sed -n '/^# Usage:/,/^#   status /p' "$SCRIPTS/app-broker.sh" | grep -oE 'app-broker\.sh +[a-z]+' | awk '{print $2}' | sort -u)
  [ "$(wc -l <<<"$ops")" -ge 8 ]
  [ "$ops" = "$(sed -nE 's/^case "\$op" in ([a-z |]+)\) shift.*/\1/p' "$SCRIPTS/app-broker.sh" | tr -d ' ' | tr '|' '\n' | sort)" ]
  listed=$(awk '/^## /{on = ($0 == "## The ops")} on' "$skill" | sed -nE 's/^\| `([a-z]+)` \|.*/\1/p' | sort)
  [ "$listed" = "$ops" ] || { diff <(echo "$listed") <(echo "$ops"); false; }
  for op in $ops; do
    grep -qF "| \`$op\` | \`\"\$SCRIPTS/app-broker.sh\" $op --repo \"\$R\"" "$skill" || { echo "no example: $op"; false; }
  done
}

@test "the skill's setup fetches waaagh at the commit the repository's broker pins (#811)" {
  export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_NOSYSTEM=1 TMPDIR="$BATS_TEST_TMPDIR"
  git config --global user.name t; git config --global user.email t@example.invalid
  git config --global init.defaultBranch main
  local up="$BATS_TEST_TMPDIR/up" s=skills/orchestrate/scripts pin
  git init -q "$up"; mkdir -p "$up/$s"
  git -C "$up" config uploadpack.allowAnySHA1InWant true
  echo pinned >"$up/$s/app-broker.sh"; git -C "$up" add .; git -C "$up" commit -qm pinned
  pin=$(git -C "$up" rev-parse HEAD)
  echo main >"$up/$s/app-broker.sh"; git -C "$up" commit -qam main
  git config --global "url.file://$up.insteadOf" https://github.com/tinkworks/waaagh
  awk '/app-broker.bats runs this block/{on = 1; next} on && /^```bash/{p = 1; next} p && /^```/{exit} p' \
    "$ROOT/skills/app-broker/SKILL.md" >"$BATS_TEST_TMPDIR/setup.sh"
  [ -s "$BATS_TEST_TMPDIR/setup.sh" ]
  # gh answers with the contents API's shape, run through the block's own --jq filter.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ "$1 $3" = "api --jq" ] && [[ "$2" == repos/*/contents/.github/workflows/app-broker.yml ]] || exit 9
[ -f "$FX/wf" ] || { echo "HTTP 404" >&2; exit 1; }
jq -Rs '{content: (@base64 | gsub("(?<l>.{60})"; "\(.l)\n"))}' "$FX/wf" | jq -r "$4"
STUB
  "$SCRIPTS/app-broker.sh" workflow --sha "$pin" >"$FX/wf"
  run env R=tinkworks/r bash "$BATS_TEST_TMPDIR/setup.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == SCRIPTS=/*"/$s" ]]
  [ "$(cat "${output#SCRIPTS=}/app-broker.sh")" = pinned ]
  # waaagh runs its own copy of the action, which has no pin: main.
  cp "$ROOT/.github/workflows/app-broker.yml" "$FX/wf"
  run env R=tinkworks/waaagh bash "$BATS_TEST_TMPDIR/setup.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "${output#SCRIPTS=}/app-broker.sh")" = main ]
  # Elsewhere a missing pin, or no broker at all, gives no SCRIPTS: never main instead.
  run env R=tinkworks/r bash "$BATS_TEST_TMPDIR/setup.sh"
  [ "$status" -ne 0 ]
  [[ "$output" != *SCRIPTS=* ]]
  rm "$FX/wf"
  run env R=tinkworks/r bash "$BATS_TEST_TMPDIR/setup.sh"
  [ "$status" -ne 0 ]
  [[ "$output" != *SCRIPTS=* ]]
}

@test "the skill names the broker's own refusals, as the action words them (#811)" {
  local skill="$ROOT/skills/app-broker/SKILL.md" src t
  src=$(cat "$ROOT/actions/app-broker/action.yml" "$ROOT/actions/app-broker/review-check.sh" "$ROOT/actions/app-broker/dispatch-check.sh")
  for t in "may not use the broker" "APP_BROKER_ACTORS is unset" "is not open" "comes from a fork" "no review of" \
    "the newest review of" "is not success" "was posted by" "is on attempt" "not completed" "dispatch refused:" \
    "op must be status, merge, rerun or dispatch"; do
    [[ "$src" == *"$t"* ]] || { echo "the action no longer says: $t"; false; }
    grep -qF -- "$t" "$skill" || { echo "the skill does not name: $t"; false; }
  done
}

@test "workflow --agents adds the line that names the skill once, and touches nothing when it can't (#811)" {
  local f="$BATS_TEST_TMPDIR/co/AGENTS.md" link=https://github.com/tinkworks/waaagh/blob/main/skills/app-broker/SKILL.md
  mkdir "$BATS_TEST_TMPDIR/co"
  printf '# r\n\nlast line, no newline' >"$f"
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --agents "$f"
  [ "$status" -eq 0 ]
  [[ "$output" == *"actions/app-broker@$SHA # pinned"* && "$output" != *"$link"* ]]
  [[ "$stderr" == *"added the app-broker line to $f"* ]]
  [ "$(sed -n 3p "$f")" = "last line, no newline" ]
  [ -z "$(sed -n 4p "$f")" ]
  [[ "$(sed -n 5p "$f")" == "App broker: "*"($link)." ]]
  [ "$(wc -l <"$f")" -eq 5 ]
  cp "$f" "$BATS_TEST_TMPDIR/before"
  run --separate-stderr "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --agents "$f"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"already names"* ]]
  cmp "$f" "$BATS_TEST_TMPDIR/before"
  # A missing file is created with the line alone.
  rm "$f"
  run "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --agents "$f"
  [ "$(wc -l <"$f")" -eq 1 ]
  # waaagh's own AGENTS.md has the same line.
  grep -qxF -- "$(cat "$f")" "$ROOT/AGENTS.md"
  # A commit that does not resolve writes nothing.
  rm "$f"
  run "$SCRIPTS/app-broker.sh" workflow --ref nope --agents "$f"
  [ "$status" -eq 3 ]
  [ ! -e "$f" ]
  run "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --agents "$BATS_TEST_TMPDIR/none/AGENTS.md"
  [ "$status" -eq 2 ]
  run "$SCRIPTS/app-broker.sh" workflow --sha "$SHA" --agents ""
  [ "$status" -eq 2 ]
  run "$SCRIPTS/app-broker.sh" check --sha "$SHA" --agents "$f"
  [ "$status" -eq 2 ]
  [ ! -e "$f" ]
}

@test "the routine prompts that call the broker, the Hive skills and the Brain point to the skill (#811)" {
  local f
  for f in implement repair review triage; do
    grep -qF '"$SCRIPTS/../../app-broker/SKILL.md"' "$ROOT/skills/orchestrate/templates/routines/$f.txt" || { echo "$f"; false; }
  done
  [ -f "$SCRIPTS/../../app-broker/SKILL.md" ]
  for f in skills/hive-cloud-agent/SKILL.md skills/hive-learnings/SKILL.md skills/travel-routines-create/SKILL.md README.md; do
    grep -qF 'app-broker' "$ROOT/$f" || { echo "$f"; false; }
  done
  grep -qF 'https://github.com/tinkworks/waaagh/blob/main/skills/app-broker/SKILL.md' "$ROOT/skills/hive-cloud-agent/SKILL.md"
  ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_ERK=true run "$SCRIPTS/hive-brain.sh" render
  [ "$status" -eq 0 ]
  [[ "$output" == *"https://github.com/tinkworks/waaagh/blob/main/skills/app-broker/SKILL.md"* ]]
}
