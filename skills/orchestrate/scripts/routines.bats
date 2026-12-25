#!/usr/bin/env bats
# routines.sh (../routines.md): the RemoteTrigger bodies for the six traveling-mode routines, the
# record a teardown reads, and the labels. gh is stubbed. Run: bats routines.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR FX="$T/fx"
  mkdir -p "$FX" "$T/bin"
  export FX PATH="$T/bin:$PATH" ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_NOW=1795200000
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >>"$FX/calls"
case "$*" in
  "api repos/o/r/labels?per_page=100&page=1 --jq .[].name")
    [ ! -f "$FX/labels-fail" ] || exit 1
    if [ -f "$FX/labels-two-pages" ]; then seq -f 'l%g' 100; else printf 'bug\ncloud-ready\ncloud-review\n'; fi ;;
  "api repos/o/r/labels?per_page=100&page=2 --jq .[].name") printf 'cloud-dispatch\n' ;;
  "api -X POST repos/o/r/labels "*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$T/bin/gh"
}
rt() { "$SCRIPTS/routines.sh" "$@"; }
ENV=env_0123abc

@test "render: the orchestrator gets its schedule, three sources and the cycle; created disabled" {
  run rt render --role orchestrator --repo o/r --env "$ENV"
  [ "$status" -eq 0 ]
  [ "$(jq -r .name <<<"$output")" = "travel: orchestrator (o/r)" ]
  [ "$(jq -r .enabled <<<"$output")" = false ]
  [ "$(jq -r .clear_mcp_connections <<<"$output")" = true ]
  [ "$(jq -r .cron_expression <<<"$output")" = "7 * * * *" ]
  [ "$(jq -r .job_config.ccr.environment_id <<<"$output")" = "$ENV" ]
  [ "$(jq -r .job_config.ccr.session_context.model <<<"$output")" = claude-haiku-5-5 ]
  [ "$(jq -r '[.job_config.ccr.session_context.sources[].git_repository.url] | join(" ")' <<<"$output")" = \
    "https://github.com/o/r https://github.com/o/orchestrate-state https://github.com/tinkworks/waaagh" ]
  p=$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")
  # A pass can wait 5 minutes for refill's lease, longer than a command may run by default.
  [[ "$p" == *'with a timeout of 10 minutes: "$SCRIPTS/travel-cycle.sh" run --repo o/r --store "$STORE"'* ]]
  [[ "$p" != *"{{"* ]]
  [[ "$(jq -r '.job_config.ccr.events[0].data.uuid' <<<"$output")" =~ ^[0-9a-f-]{36}$ ]]
  run rt render --role orchestrator --repo o/r --env "$ENV" --minute 37 --store o/s --waaagh me/w --model claude-opus-5-5
  [ "$(jq -r .cron_expression <<<"$output")" = "37 * * * *" ]
  [ "$(jq -r .job_config.ccr.session_context.model <<<"$output")" = claude-opus-5-5 ]
  [[ "$(jq -c .job_config.ccr.session_context.sources <<<"$output")" == *'o/s"'*'me/w"'* ]]
}

@test "render: workers have no schedule, the sources and model their role needs; --update leaves name and enabled alone" {
  for r in implement repair; do
    run rt render --role "$r" --repo o/r --env "$ENV"
    [ "$(jq -r .name <<<"$output")" = "travel: worker-$r (o/r)" ]
    [ "$(jq -r 'has("cron_expression")' <<<"$output")" = false ]
    [ "$(jq -r .job_config.ccr.session_context.model <<<"$output")" = claude-opus-5-5 ]
    # waaagh too: a post-merge workflow runs on the branch through the App broker (#659).
    [ "$(jq -c '[.job_config.ccr.session_context.sources[].git_repository.url]' <<<"$output")" = '["https://github.com/o/r","https://github.com/tinkworks/waaagh"]' ]
    p=$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")
    [[ "$p" == *'"$SCRIPTS/app-broker.sh" dispatch --repo o/r --workflow <file> --ref '* && "$p" == *'app-broker.sh" result --repo o/r'* ]]
    [[ "$p" == *"SCRIPTS: run waaagh's scripts only from tinkworks/waaagh's main."* && "$p" != *"{{"* ]]
  done
  run rt render --role review --repo o/r --env "$ENV"
  [ "$(jq -r '.job_config.ccr.session_context.sources | length' <<<"$output")" -eq 2 ]
  [[ "$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")" == *'app-broker.sh" status --repo o/r'* ]]
  run rt render --role review --repo o/r --env "$ENV" --update
  [ "$(jq -r 'has("name") or has("enabled") or has("clear_mcp_connections")' <<<"$output")" = false ]
  [ "$(jq -r '.job_config.ccr.session_context.model' <<<"$output")" = claude-sonnet-5-5 ]
}

@test "hook: workers get github.com scope_id, a labeled event and a filter clause on their label; the orchestrator three events, none on an issue (#904)" {
  run rt hook --role implement --repo o/r --trigger-id trig_01A
  [ "$(jq -r '.scope_id' <<<"$output")" = github.com/o/r ]
  [ "$(jq -c '[.routine_trigger_id, .hook_type, .source]' <<<"$output")" = '["trig_01A","app","github"]' ]
  [ "$(jq -c '.events' <<<"$output")" = '["issues.labeled"]' ]
  [ "$(jq -c '.filter' <<<"$output")" = '{"clauses":[{"field":"issue.labels","op":"FILTER_OP_IN","values":["cloud-dispatch"]}]}' ]
  run rt hook --role review --repo o/r --trigger-id trig_01B
  [ "$(jq -r '.scope_id' <<<"$output")" = github.com/o/r ]
  [ "$(jq -c '.events' <<<"$output")" = '["pull_request.labeled"]' ]
  [ "$(jq -c '.filter' <<<"$output")" = '{"clauses":[{"field":"pr.labels","op":"FILTER_OP_IN","values":["cloud-review"]}]}' ]
  run rt hook --role repair --repo o/r --trigger-id trig_01C
  [ "$(jq -r '.scope_id' <<<"$output")" = github.com/o/r ]
  [ "$(jq -c '.events' <<<"$output")" = '["pull_request.labeled"]' ]
  [ "$(jq -c '.filter' <<<"$output")" = '{"clauses":[{"field":"pr.labels","op":"FILTER_OP_IN","values":["cloud-repair"]}]}' ]
  run rt hook --role triage --repo o/r --trigger-id trig_01F
  [ "$(jq -c '.events' <<<"$output")" = '["issues.labeled"]' ]
  [ "$(jq -c '.filter' <<<"$output")" = '{"clauses":[{"field":"issue.labels","op":"FILTER_OP_IN","values":["cloud-triage"]}]}' ]
  # The orchestrator: one compact body per line, every one scoped and wired to the same routine.
  run rt hook --role orchestrator --repo o/r --trigger-id trig_01D
  [ "$status" -eq 0 ]
  [ "$(wc -l <<<"$output" | tr -d ' ')" -eq 3 ]
  [ "$(jq -sc '[.[] | .routine_trigger_id + " " + .scope_id] | unique' <<<"$output")" = '["trig_01D github.com/o/r"]' ]
  [ "$(jq -sc '[.[] | .events[0]]' <<<"$output")" = '["pull_request.labeled","pull_request.closed","pull_request_review.submitted"]' ]
  [ "$(jq -sc '[.[] | .filter.clauses[0].values[0] // null]' <<<"$output")" = '["cloud-tick","true",null]' ]
  [ "$(jq -sc '.[1].filter.clauses[0] | [.field, .op]' <<<"$output")" = '["pr.merged","FILTER_OP_EQ"]' ]
}

@test "render: triage is a Sonnet worker with no schedule, on the repo and waaagh; re-runs go through the broker" {
  run rt render --role triage --repo o/r --env "$ENV"
  [ "$status" -eq 0 ]
  [ "$(jq -r .name <<<"$output")" = "travel: worker-triage (o/r)" ]
  [ "$(jq -r '.cron_expression // "none"' <<<"$output")" = none ]
  [ "$(jq -r .job_config.ccr.session_context.model <<<"$output")" = claude-sonnet-5-5 ]
  [ "$(jq -c '[.job_config.ccr.session_context.sources[].git_repository.url]' <<<"$output")" = '["https://github.com/o/r","https://github.com/tinkworks/waaagh"]' ]
  p=$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")
  [[ "$p" == *"cloud-triage"* && "$p" == *"repos/o/r/actions/runs/"* && "$p" != *"{{"* ]]
  # The session has no Actions write (#648): the App re-runs, and the prompt never POSTs a rerun.
  [[ "$p" == *'"$SCRIPTS/app-broker.sh" rerun --repo o/r --run <id>'* && "$p" == *"SCRIPTS: run waaagh's scripts only from tinkworks/waaagh's main."* ]]
  [[ "$p" != *"POST repos/o/r/actions/runs/"* ]]
  # waaagh's own triage routine lists it once.
  run rt render --role triage --repo tinkworks/waaagh --env "$ENV"
  [ "$(jq -c '[.job_config.ccr.session_context.sources[].git_repository.url]' <<<"$output")" = '["https://github.com/tinkworks/waaagh"]' ]
}

@test "refill: hourly on its own minute and on every closed PR, on Haiku, with the store and the refill command (#666)" {
  run rt render --role refill --repo o/r --env "$ENV"
  [ "$status" -eq 0 ]
  [ "$(jq -r .name <<<"$output")" = "travel: refill (o/r)" ]
  [ "$(jq -r .enabled <<<"$output")" = false ]
  [ "$(jq -r .cron_expression <<<"$output")" = "37 * * * *" ]
  [ "$(jq -r .job_config.ccr.session_context.model <<<"$output")" = claude-haiku-5-5 ]
  [ "$(jq -r '[.job_config.ccr.session_context.sources[].git_repository.url] | join(" ")' <<<"$output")" = \
    "https://github.com/o/r https://github.com/o/orchestrate-state https://github.com/tinkworks/waaagh" ]
  p=$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")
  # The holder's prefix is what travel-cycle.sh tells the two routines apart by.
  [[ "$p" == *'"$SCRIPTS/travel-cycle.sh" refill --repo o/r --store "$STORE" --holder "cloud-refill:'* && "$p" != *"{{"* ]]
  run rt render --role refill --repo o/r --env "$ENV" --minute 5
  [ "$(jq -r .cron_expression <<<"$output")" = "5 * * * *" ]
  run rt hook --role refill --repo o/r --trigger-id trig_01G
  [ "$(jq -c '[.scope_id, .events, .filter]' <<<"$output")" = '["github.com/o/r",["pull_request.closed"],null]' ]
}

@test "ci-tick: names every pull_request workflow, none twice, never itself or the broker; no PR code runs" {
  d=$BATS_TEST_TMPDIR/co; mkdir -p "$d/.github/workflows"
  printf 'name: CI\non:\n  pull_request:\n  push:\n' >"$d/.github/workflows/ci.yml"
  printf "name: 'Lint'\non: [push, pull_request]\n" >"$d/.github/workflows/lint.yaml"
  printf 'name: Deploy\non:\n  push:\n' >"$d/.github/workflows/deploy.yml"
  printf 'name: app-broker\non:\n  pull_request:\n' >"$d/.github/workflows/app-broker.yml"
  printf 'name: ci-tick\non:\n  pull_request:\n' >"$d/.github/workflows/ci-tick.yml"
  printf 'on:\n  pull_request:\n' >"$d/.github/workflows/unnamed.yml"
  run rt ci-tick --dir "$d"
  [ "$status" -eq 0 ]
  [[ "$output" == *'workflows: [".github/workflows/unnamed.yml","CI","Lint"]'* ]]
  [[ "$output" != *"__WORKFLOWS__"* && "$output" != *"actions/checkout"* ]]
  [[ "$output" == *"permissions: {}"* ]]
  # Labelling a pull request needs pull-requests: write; issues: write alone is a 403 (every run in waaagh, spectra, krit).
  [[ "$output" == *"      pull-requests: write"* ]]
  # GitHub's docs ask for Issues or Pull requests write, not both.
  [[ "$output" != *"issues: write"$'\n'* ]]
  rm "$d"/.github/workflows/{ci,lint,unnamed}.y*ml
  run rt ci-tick --dir "$d"
  [ "$status" -eq 2 ]
}

@test "ci-tick: a workflow that a label change starts isn't watched: each pass would start the next" {
  d=$BATS_TEST_TMPDIR/co; mkdir -p "$d/.github/workflows"
  w() { cat >"$d/.github/workflows/$1.yml"; }
  # Left out: the types in one line, as a list, over several lines, quoted, and pull_request_target.
  printf 'name: Flow\non:\n  pull_request:\n    types: [opened, synchronize, labeled]\njobs:\n' | w flow
  printf 'name: Block\non:\n  push:\n  pull_request:\n    types:\n      - opened\n      - "unlabeled" # why\njobs:\n' | w block
  printf 'name: Wrapped\non:\n  pull_request:\n    types: [opened,\n      labeled]\n' | w wrapped
  printf 'name: Target\n"on":\n    pull_request_target:\n        types: [unlabeled]\n' | w target
  printf 'name: Inline\non: {pull_request: {types: [labeled]}}\n' | w inline
  # Watched: "labeled" in a comment, on another trigger, or in a job.
  printf 'name: Comment\non:\n  pull_request: # not labeled\n    # types: [labeled]\n    types: [opened]\n' | w comment
  printf 'name: Issues\non:\n  pull_request:\n    types: [opened]\n  issues:\n    types: [labeled]\n' | w issues
  printf 'name: Job\non:\n  pull_request:\njobs:\n  a:\n    steps:\n      - run: echo labeled\n' | w job
  run --separate-stderr rt ci-tick --dir "$d"
  [ "$status" -eq 0 ]
  [[ "$output" == *'    workflows: ["Comment","Issues","Job"]'* ]]
  [[ "$output" == *"WORKFLOWS: '[\"Comment\",\"Issues\",\"Job\"]'"* ]]
  for n in Flow Block Wrapped Target Inline; do [[ "$stderr" == *"left out $n: a label change starts it"* ]]; done
  # Nothing else to watch is an error, not a workflow that never ticks.
  rm "$d"/.github/workflows/{comment,issues,job}.yml
  run rt ci-tick --dir "$d"
  [ "$status" -eq 2 ]
}

@test "ci-tick: five workflows on one head are one tick, by the last to finish; runs that don't count hold nothing back" {
  f="$SCRIPTS/../templates/ci-tick.yml"
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "api repos/o/r/actions/runs?head_sha=abc&event=pull_request&per_page=100 --jq "*) [ ! -f "$FX/runs-fail" ] || exit 1; jq -r "$4" "$FX/runs" ;;
  "api repos/o/r/commits/abc/pulls --jq "*) jq -r "$4" <<<'[{"number":1,"state":"open","head":{"sha":"abc","repo":{"full_name":"o/r"}}}]' ;;
  "api -X POST "*) echo tick >>"$FX/ticks" ;;
  "api -X DELETE "*) ;;
  *) exit 9 ;;
esac
STUB
  chmod +x "$T/bin/gh"; : >"$FX/ticks"
  sed -n '/^        run: |$/,$p' "$f" | sed '1d; s/^          //' >"$T/step.sh"
  names='["CI","Coverage","Lint","Test","bazel"]'
  step() { REPO=o/r HEAD_SHA=abc WORKFLOWS=$names run bash "$T/step.sh"; [ "$status" -eq 0 ] || { echo "$output"; false; }; }
  runs() { jq -n --argjson w "$names" --argjson done "$1" '{workflow_runs: [$w | to_entries[] | {name: .value, status: (if .key < $done then "completed" else "in_progress" end), head_repository: {full_name: "o/r"}}]}' >"$FX/runs"; }
  for i in 1 2 3 4 5; do runs "$i"; step; done   # they finish one after another
  [ "$(grep -c tick "$FX/ticks")" -eq 1 ] || { echo "$(grep -c tick "$FX/ticks") ticks"; false; }
  # A fork's run at the same commit, a workflow that ci-tick isn't told about and one that waits for an approval.
  jq '.workflow_runs += [{name: "CI", status: "in_progress", head_repository: {full_name: "x/r"}}, {name: "Other", status: "queued", head_repository: {full_name: "o/r"}},
    {name: "Lint", status: "waiting", head_repository: {full_name: "o/r"}}]' "$FX/runs" >"$FX/r" && mv "$FX/r" "$FX/runs"
  step
  [ "$(grep -c tick "$FX/ticks")" -eq 2 ]
  runs 2; touch "$FX/runs-fail"
  step
  [ "$(grep -c tick "$FX/ticks")" -eq 3 ]
  grep -qx '      actions: read .*' "$f"
}

@test "ci-tick: a run that timed out (cancelled) or was skipped still ticks: it can be the head's last" {
  for w in "$SCRIPTS/../templates/ci-tick.yml" "$SCRIPTS/../../../.github/workflows/ci-tick.yml"; do
    # The job's condition, evaluated for each conclusion of a run of our own pull request.
    cond=$(sed -n 's/^    if: //p' "$w" | sed 's/github\.event\.workflow_run\./$run./g; s/github\.repository/"o\/r"/g; s/&&/and/g')
    cond=${cond//\'/\"}
    for c in success failure timed_out cancelled skipped action_required; do
      want=true; [ "$c" != action_required ] || want=false
      got=$(jq -n --arg c "$c" '{event: "pull_request", conclusion: $c, head_repository: {full_name: "o/r"}} as $run | '"$cond")
      [ "$got" = "$want" ] || { echo "$w: $c: $got"; false; }
    done
  done
}

@test "ci-tick: a fork's pull request and a run that waits for approval get no label" {
  f="$SCRIPTS/../templates/ci-tick.yml"
  cond=$(grep '^    if: ' "$f")
  [[ "$cond" == *"github.event.workflow_run.head_repository.full_name == github.repository"* ]]
  [[ "$cond" == *"github.event.workflow_run.conclusion != 'action_required'"* ]]
  # A fork's pull request can have our head commit: its run must not share (and so cancel) our run's group.
  for w in "$f" "$SCRIPTS/../../../.github/workflows/ci-tick.yml"; do
    [[ "$(grep '^  group: ' "$w")" == *'${{ github.event.workflow_run.head_repository.full_name }}-${{ github.event.workflow_run.head_sha }}' ]]
  done
  # The step itself, on a commit that is the head of our own PR 1, a fork's PR 2, a deleted fork's PR 3 and a closed PR 4,
  # and that our PR 5 has moved on from: the newer push cancelled this head's runs.
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >>"$FX/calls"
case "$*" in
  "api repos/o/r/commits/abc/pulls --jq "*)
    jq -r "$4" <<<'[{"number":1,"state":"open","head":{"sha":"abc","repo":{"full_name":"o/r"}}},{"number":2,"state":"open","head":{"sha":"abc","repo":{"full_name":"x/r"}}},
      {"number":3,"state":"open","head":{"sha":"abc","repo":null}},{"number":4,"state":"closed","head":{"sha":"abc","repo":{"full_name":"o/r"}}},
      {"number":5,"state":"open","head":{"sha":"def","repo":{"full_name":"o/r"}}}]' ;;
  "api -X "*) ;;
  *) exit 9 ;;
esac
STUB
  sed -n '/^        run: |$/,$p' "$f" | sed '1d; s/^          //' >"$T/step.sh"
  REPO=o/r HEAD_SHA=abc run bash "$T/step.sh"
  [ "$status" -eq 0 ]
  [ "$output" = "cloud-tick on #1" ]
  run ! grep -qE 'issues/[2345]/' "$FX/calls"
}

@test "hook #599: no bare owner/repo scope, no bare event name, no old labels filter, no draft event on repair" {
  run rt hook --role repair --repo o/r --trigger-id trig_01E
  [ "$(jq -r '.scope_id | startswith("github.com/")' <<<"$output")" = true ]
  [ "$(jq -r '.events | map(contains(".")) | all' <<<"$output")" = true ]
  [ "$(jq -r '.filter | has("labels")' <<<"$output")" = false ]
  [ "$(jq -r '.events | index("pull_request.labeled.draft")' <<<"$output")" = null ]
}

@test "record, list and forget keep the teardown's list" {
  run rt list --repo o/r
  [ "$output" = "none recorded" ]
  rt record --role orchestrator --repo o/r --trigger-id trig_01A
  rt record --role review --repo o/r --trigger-id trig_01B
  run rt record --role review --repo o/r --trigger-id trig_01B
  [ "$output" = "already recorded: trig_01B" ]
  run rt list --repo o/r
  [ "${#lines[@]}" -eq 2 ]
  [[ "${lines[0]}" == $'orchestrator\ttrig_01A\t2026-'* ]]
  run rt forget --repo o/r --trigger-id trig_01A
  [ "$output" = "forgot trig_01A" ]
  run rt forget --repo o/r --trigger-id trig_01A
  [ "$output" = "not recorded: trig_01A" ]
  run rt list --repo o/r
  [[ "$output" == review$'\t'trig_01B* ]]
}

@test "triggers: what routines that exist must lose and keep, for every recorded repository or one (#904)" {
  run rt triggers
  [ "$output" = "none recorded" ]
  for r in o/a__b o/r; do
    for role in orchestrator implement repair review triage refill; do rt record --role "$role" --repo "$r" --trigger-id "trig_${role}1" >/dev/null; done
  done
  run rt triggers
  [ "$status" -eq 0 ]
  # One trigger per repository goes, eight stay, none is made.
  [ "$(grep -c '^remove' <<<"$output") $(grep -c '^keep' <<<"$output") $(grep -c '^make' <<<"$output")" = "2 16 1" ]
  [[ "$output" == *$'remove\to/a__b\torchestrator\ttrig_orchestrator1\tissues.labeled\tissue.labels IN cloud-ready\thttps://claude.ai/code/routines/trig_orchestrator1'* ]]
  [[ "$output" == *$'keep\to/r\timplement\ttrig_implement1\tissues.labeled\tissue.labels IN cloud-dispatch\t'* ]]
  [[ "$output" == *$'keep\to/r\torchestrator\ttrig_orchestrator1\tpull_request.closed\tpr.merged EQ true\t'* ]]
  [[ "$output" == *$'\tpull_request_review.submitted\t-\t'* ]]
  # What is to be removed is no longer in hook's bodies.
  [[ "$(rt hook --role orchestrator --repo o/r --trigger-id trig_orchestrator1)" != *cloud-ready* ]]
  run rt triggers --repo o/r
  [ "$(grep -c '^remove' <<<"$output")" -eq 1 ]
  [[ "$output" != *a__b* ]]
  run rt triggers --repo bad
  [ "$status" -eq 2 ]
}

@test "render: a source is listed once when the target repository is the waaagh checkout itself" {
  for role in orchestrator review; do
    run rt render --role "$role" --repo tinkworks/waaagh --env "$ENV"
    [ "$status" -eq 0 ]
    urls=$(jq -r '[.job_config.ccr.session_context.sources[].git_repository.url] | join(" ")' <<<"$output")
    [ "$(tr ' ' '\n' <<<"$urls" | sort | uniq -d)" = "" ]
    [[ "$urls" == "https://github.com/tinkworks/waaagh"* ]]
  done
  run rt render --role orchestrator --repo tinkworks/waaagh --env "$ENV"
  [ "$(jq '.job_config.ccr.session_context.sources | length' <<<"$output")" -eq 2 ]
}

@test "labels: dry run by default, --apply creates only the missing ones" {
  run rt labels --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"have cloud-ready"*"would create cloud-dispatch"*"have cloud-review"* ]]
  [ -z "$(grep -- "-X POST" "$FX/calls" 2>/dev/null)" ]
  run rt labels --repo o/r --apply
  [ "$(grep -c -- '-X POST' "$FX/calls")" -eq 11 ]
  grep -q 'api -X POST repos/o/r/labels -f name=cloud-dispatched' "$FX/calls"
  grep -vq 'label list' "$FX/calls"
  touch "$FX/labels-two-pages"
  run rt labels --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"have cloud-dispatch"*"would create cloud-dispatched"* ]]
  rm "$FX/labels-two-pages"
  touch "$FX/labels-fail"
  run rt labels --repo o/r
  [ "$status" -eq 3 ]
}

# The setup block of a rendered prompt: the line that makes the worktree.
setup_line() {
  rt render --role "$1" --repo tinkworks/waaagh --env "$ENV" |
    jq -r '.job_config.ccr.events[0].data.message.content' | grep '^D="\$(mktemp -d)/waaagh" && '
}

@test "render: every role sets SCRIPTS up the same way, once, before the first script runs" {
  want=$(setup_line orchestrator)
  for r in orchestrator implement repair review triage refill; do
    [ "$(setup_line "$r")" = "$want" ]
    p=$(rt render --role "$r" --repo o/r --env "$ENV" | jq -r '.job_config.ccr.events[0].data.message.content')
    [[ "${p%%'D="$(mktemp -d)'*}" != *'"$SCRIPTS/'* ]]
    [[ "$p" == *"never run these scripts from the checkout itself"* ]]
    [[ "$p" != *"checkout's skills/orchestrate/scripts"* ]]
  done
}

@test "render: the setup line runs main's scripts while a PR's branch is checked out, and fails closed" {
  export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
  git config --global user.name t; git config --global user.email t@example.invalid
  git config --global init.defaultBranch main
  up="$T/up" s=skills/orchestrate/scripts
  git init -q "$up"; mkdir -p "$up/$s"
  echo old >"$up/$s/x.sh"; git -C "$up" add .; git -C "$up" commit -qm old
  git clone -q "$up" "$T/co"
  git -C "$T/co" switch -qc work/pr; echo pr >"$T/co/$s/x.sh"; git -C "$T/co" commit -qam pr
  echo dirty >"$T/co/dirty"
  echo main >"$up/$s/x.sh"; git -C "$up" commit -qam main   # the checkout's origin/main is now stale
  git config --global "url.$up.insteadOf" https://github.com/tinkworks/waaagh
  line=$(setup_line orchestrator)
  run env W="$T/co" TMPDIR="$T" bash -c "$line"
  [ "$status" -eq 0 ]
  [[ "$output" == SCRIPTS=/*"/$s" ]]
  [ "$(cat "${output#SCRIPTS=}/x.sh")" = main ]
  [ "$(git -C "$T/co" branch --show-current)" = work/pr ]
  [ "$(cat "$T/co/$s/x.sh") $(cat "$T/co/dirty")" = "pr dirty" ]
  # A second run in a reused sandbox gets its own copy.
  run env W="$T/co" TMPDIR="$T" bash -c "$line"
  [ "$status" -eq 0 ]
  # No fetch, no SCRIPTS, even with an old FETCH_HEAD to fall back on.
  mv "$up" "$up.gone"
  run env W="$T/co" TMPDIR="$T" bash -c "$line"
  [ "$status" -ne 0 ]
  [[ "$output" != *SCRIPTS=* ]]
}

@test "usage" {
  run rt roles
  [ "$output" = $'orchestrator\nimplement\nrepair\nreview\ntriage\nrefill' ]
  run rt render --role orchestrator --repo o/r
  [ "$status" -eq 2 ]
  run rt render --role nope --repo o/r --env "$ENV"
  [ "$status" -eq 2 ]
  run rt render --role orchestrator --repo o/r --env "$ENV" --minute 60
  [ "$status" -eq 2 ]
  run rt hook --role review --repo o/r --trigger-id bad
  [ "$status" -eq 2 ]
  run rt list --repo bad
  [ "$status" -eq 2 ]
  run rt
  [ "$status" -eq 2 ]
}
