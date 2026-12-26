#!/usr/bin/env bats
# What goes to Hive through its MCP tools is scanned with erk first (#759): the PreToolUse hook
# outgoing-hook.sh. erk is testdata/erk-stub here; test.yml's `checks` runs the hook on the pinned
# release. Run: bats outgoing-hook.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  HOOKS="$SCRIPTS/../../../hooks/hooks.json"
  unset ORCHESTRATE_GH_API
  # Put together here, so that no scanner takes this file for a leak.
  KEY="ghp_$(printf 'aB3d%.0s' 1 2 3 4 5 6 7 8 9)"
}

# H TOOL INPUT: the hook on one call.
H() { jq -cn --arg t "$1" --argjson i "$2" '{tool_name: $t, tool_input: $i}' | "$SCRIPTS/outgoing-hook.sh"; }
# launch GOAL: a worker's launch, as the hive-cloud-agent skill makes it.
launch() {
  H mcp__hive__hive_launch_session "$(jq -cn --arg g "$1" '{goal: $g, name: "o/r#7: fix", repoUrl: "https://github.com/o/r",
    brainIds: ["b1"], idempotencyKey: "waaagh-o-r-7-1", workerOptions: {delivery: "pull-request", planFirst: true}}')"
}
allowed() { [ "$status" -eq 0 ] && [ -z "$output" ] || { echo "not allowed ($status): $output"; return 1; }; }
denied() {
  [ "$status" -eq 0 ] || { echo "exit $status"; return 1; }
  [ "$(jq -r '.hookSpecificOutput | "\(.hookEventName) \(.permissionDecision)"' <<<"$output")" = "PreToolUse deny" ]
  reason=$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")
  [[ "$output$stderr" != *"$KEY"* ]] || { echo "the key was printed"; return 1; }
}

@test "a clean brief launches, and one with a fake key does not" {
  run --separate-stderr launch $'Fix #7.\nRun the tests.'
  allowed
  [ -z "$stderr" ]
  run --separate-stderr launch $'Fix #7.\nUse '"$KEY to push."
  denied
  [[ "$reason" == *"what looks like a secret in the goal of hive_launch_session:"*"line 2 column 5 github-pat"* ]]
}

@test "messages, answers and texts deep in a call are scanned, whatever the server is called" {
  run --separate-stderr H mcp__hive__hive_message_session "{\"to\":\"s1\",\"intent\":\"steer\",\"text\":\"use $KEY\"}"
  denied
  [[ "$reason" == *"the text of hive_message_session:"* ]]
  run --separate-stderr H mcp__claude_ai_Hive__hive_answer_question "{\"sessionId\":\"s1\",\"questionId\":\"q1\",\"answer\":\"$KEY\"}"
  denied
  [[ "$reason" == *"the answer of hive_answer_question:"* ]]
  run --separate-stderr H mcp__hive__hive_brand_new "{\"note\":\"ok\",\"steps\":[{\"run\":\"echo $KEY\"}]}"
  denied
  [[ "$reason" == *"the steps.0.run of hive_brand_new:"* ]]
}

@test "each parameter with a finding is named, but not a name that is itself the key" {
  run --separate-stderr H mcp__hive__hive_schedule_task "{\"name\":\"$KEY\",\"message\":\"$KEY\",\"env\":{\"$KEY\":\"$KEY\"}}"
  denied
  [[ "$reason" == *"the name of hive_schedule_task:"*"the message of hive_schedule_task:"*"the unnamed parameter of hive_schedule_task:"* ]]
}

@test "a parameter name that is not a plain word is scanned too, and never printed" {
  run --separate-stderr H mcp__hive__hive_answer_question "{\"questionId\":\"q1\",\"answers\":{\"use $KEY?\":\"yes\"}}"
  denied
  [[ "$reason" == *"the parameter names of hive_answer_question:"*"line 1 column 5 github-pat"* ]]
  # A line break in the name does not hide the key, from the scan or in the reason.
  run --separate-stderr H mcp__hive__hive_brand_new "$(jq -cn --arg k "$KEY" '{("note\n" + $k): $k, ($k + "\nId"): "s1"}')"
  denied
  [[ "$reason" == *"the parameter names of hive_brand_new:"*"the unnamed parameter of hive_brand_new:"* ]]
  run H mcp__hive__hive_answer_question '{"questionId":"q1","answers":{"Which branch?":"main"}}'
  allowed
}

@test "free text that ends in Id is not the name of an address: its value is scanned" {
  for name in "Which project Id" "Which session Ids"; do
    run --separate-stderr H mcp__hive__hive_answer_question "{\"questionId\":\"q1\",\"answers\":{\"$name\":\"$KEY\"}}"
    denied
    [[ "$reason" == *"the unnamed parameter of hive_answer_question:"*"line 1 column 1 github-pat"* ]]
  done
}

@test "an erk that hangs is stopped at the time limit, and the call is denied" {
  ERK_STUB_HANG=1 ORCHESTRATE_ERK_TIMEOUT=1 run --separate-stderr launch "clean"
  denied
  [[ "$reason" == *"erk scan did not finish in 1 s"* ]]
  # One text's time limit ends the scan of the whole call.
  [ "$(grep -c 'did not finish' <<<"$reason")" -eq 1 ]
}

@test "without erk, or when it fails, nothing goes to Hive" {
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" run --separate-stderr launch "clean"
  denied
  [[ "$reason" == *"not sent: erk not found"*"install erk"* ]]
  ERK_STUB_FAIL=1 run --separate-stderr launch "clean"
  denied
  [[ "$reason" == *"erk scan failed (exit 2)"* ]]
}

@test "reads, addresses and other tools need no erk" {
  export ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk"
  run H mcp__hive__hive_workers '{"status":"running"}'
  allowed
  run H mcp__hive__hive_search_docs '{"query":"snapshots"}'
  allowed
  run H mcp__hive__hive_follow '{"session":"s1","waitSeconds":60}'
  allowed
  run H mcp__hive__hive_cancel_session '{"sessionId":"s1"}'
  allowed
  run H mcp__hive__hive_claim_session '{"to":"@t","sessionIds":["s1","s2"],"extendMs":5}'
  allowed
  run H mcp__other__send '{"text":"hello"}'
  allowed
}

@test "a cloud session without erk goes on, with one note; with erk its texts are scanned" {
  export ORCHESTRATE_GH_API=rest
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" run --separate-stderr launch "clean"
  allowed
  [ "$(grep -c 'was not scanned for secrets' <<<"$stderr")" -eq 1 ]
  run --separate-stderr launch "use $KEY"
  denied
}

@test "a payload it cannot read blocks the call (exit 2)" {
  run --separate-stderr "$SCRIPTS/outgoing-hook.sh" <<<'not json'
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"not scanned for secrets, so it is blocked"* ]]
  run "$SCRIPTS/outgoing-hook.sh" <<<'{"tool_input":{}}'
  [ "$status" -eq 2 ]
}

@test "hooks.json runs it before every Hive tool, and blocks when it fails" {
  run jq -r '.hooks.PreToolUse[] | select(any(.hooks[]; .command | endswith("/outgoing-hook.sh"))) | "\(.matcher) \(.hooks[0].onFailure)"' "$HOOKS"
  [ "$status" -eq 0 ]
  [ "$output" = "mcp__.*__hive_.* block" ]
  re="^(${output% *})$"
  for t in mcp__hive__hive_launch_session mcp__claude_ai_Hive__hive_message_session; do [[ "$t" =~ $re ]]; done
  [[ ! mcp__github__create_issue =~ $re ]]
}
