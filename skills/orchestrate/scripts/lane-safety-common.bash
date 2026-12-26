# Shared by lane-safety.bats and its parts lane-safety-2.bats to lane-safety-5.bats: the suite was split so
# CI can deal its tests to several shards (#112); each part loads this and keeps its own tests.
# Lane safety contract hook (#73): feed lane-safety.sh PreToolUse payloads and assert allow, deny
# or ask. Run: bats lane-safety.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  T=$BATS_TEST_TMPDIR
  export HOME="$T/home" WAAAGH_LANE_TEMP="$T/scratch" ORCHESTRATE_STATE_DIR="$T/state"
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS WAAAGH_LANE_SAFETY ANDROID_SERIAL
  # No test here reads the decision log, a fifth of a call's cost (#796); one that does sets it on.
  export WAAAGH_LANE_SAFETY_LOG=off
  mkdir -p "$HOME/Library/Android/sdk" "$T/scratch" "$T/main"
  git -C "$T/main" init -q
  git -C "$T/main" commit -q --allow-empty -m init
  git -C "$T/main" worktree add -q "$T/lane" -b lane
  LANE="$T/lane" MAIN="$T/main"
  register_lane "$LANE"
}

# decide CMD [CWD]: run the hook on a Bash payload; $output is the decision JSON (empty = allow).
decide() {
  local payload
  payload=$(jq -cn --arg c "$1" --arg d "${2:-$LANE}" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}')
  run "$SCRIPTS/lane-safety.sh" <<<"$payload"
  [ "$status" -eq 0 ]
}
allowed() { [ -z "$output" ] || { echo "expected allow, got: $output"; return 1; }; }
verdict() { jq -r '.hookSpecificOutput.permissionDecision' <<<"$output"; }
reason() { jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output"; }
denied() {
  [ "$(verdict)" = deny ] || { echo "expected deny, got: ${output:-allow}"; return 1; }
  [ -z "${1:-}" ] || [[ "$(reason)" == *"$1"* ]] || { echo "reason lacks '$1': $(reason)"; return 1; }
}
asked() {
  [ "$(verdict)" = ask ] || { echo "expected ask, got: ${output:-allow}"; return 1; }
  [ -z "${1:-}" ] || [[ "$(reason)" == *"$1"* ]] || { echo "reason lacks '$1': $(reason)"; return 1; }
}

# decide_as AGENT CMD [CWD]: decide, with the payload's agent_id set to AGENT (a subagent's call).
decide_as() {
  local payload
  payload=$(jq -cn --arg a "$1" --arg c "$2" --arg d "${3:-$LANE}" \
    '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d, agent_id: $a}')
  run "$SCRIPTS/lane-safety.sh" <<<"$payload"
  [ "$status" -eq 0 ]
}
