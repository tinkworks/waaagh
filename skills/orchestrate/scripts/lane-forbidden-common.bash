# Shared by lane-forbidden.bats and its parts lane-forbidden-2.bats: the suite was split so
# CI can deal its tests to several shards (#112); each part loads this and keeps its own tests.
# The orchestrator's own checkout is forbidden to lanes (#218). A lane subagent inherits the
# orchestrator's cwd; lane-safety.sh refuses its writes, deletions, mutating git and Edit/Write calls
# under every root named in $WAAAGH_LANE_FORBID or <state root>/lane-forbidden, while the
# orchestrator's own calls and the lane's own nested worktree stay free. Every lane brief names that
# path through {{FORBIDDEN}}. Run: bats lane-forbidden.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  T=$BATS_TEST_TMPDIR
  export HOME="$T/home" WAAAGH_LANE_TEMP="$T/scratch" ORCHESTRATE_STATE_DIR="$T/state"
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS \
    WAAAGH_LANE_SAFETY WAAAGH_LANE_FORBID ANDROID_SERIAL TMPDIR
  # No test here reads the decision log, a fifth of a call's cost (#796); one that does sets it on.
  export WAAAGH_LANE_SAFETY_LOG=off
  mkdir -p "$HOME" "$T/scratch" "$T/state" "$T/main"
  git -C "$T/main" init -q
  git -C "$T/main" commit -q --allow-empty -m init
  git -C "$T/main" worktree add -q "$T/orch" -b orch
  git -C "$T/main" worktree add -q "$T/lane" -b lane
  git -C "$T/main" worktree add -q "$T/main/.claude/worktrees/l1" -b l1
  git -C "$T/main" worktree add -q "$T/main/.claude/worktrees/l2" -b l2
  MAIN="$T/main" ORCH="$T/orch" LANE="$T/lane" NEST="$T/main/.claude/worktrees/l1" SIB="$T/main/.claude/worktrees/l2"
  FAILS=""
}

forbid() { printf '%s\n' "$@" >"$T/state/lane-forbidden"; }

# expect VERDICT TOOL TEXT CWD AGENT [REASON]: TOOL is Bash (TEXT a command) or an edit tool (TEXT
# its file path); AGENT is the payload's agent_id ("" for the orchestrator's own call). Mismatches
# collect in $FAILS so one table reports every failing row (done_ asserts there were none).
expect() {
  local want=$1 tool=$2 text=$3 cwd=$4 agent=$5 why=${6:-} p out rc=0 got
  p=$(jq -cn --arg t "$tool" --arg x "$text" --arg d "$cwd" --arg a "$agent" '{tool_name: $t, cwd: $d}
    + (if $t == "Bash" then {tool_input: {command: $x}} elif $t == "NotebookEdit" then {tool_input: {notebook_path: $x}}
       else {tool_input: {file_path: $x}} end) + (if $a == "" then {} else {agent_id: $a} end)')
  out=$("$SCRIPTS/lane-safety.sh" <<<"$p") || rc=$?
  if ((rc != 0)); then FAILS="$FAILS
[$tool $text] exit $rc"; return 0; fi
  got=allow
  [ -z "$out" ] || got=$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")
  if [ "$got" != "$want" ]; then FAILS="$FAILS
[$tool $text] in $cwd agent=$agent: want $want, got $got $out"
  elif [ -n "$why" ] && [[ "$out" != *"$why"* ]]; then FAILS="$FAILS
[$tool $text]: reason lacks '$why': $out"; fi
}
done_() { [ -z "$FAILS" ] || { echo "$FAILS"; return 1; }; }
