# Shared by lane-safety-gaps.bats and its parts lane-safety-gaps-2.bats to lane-safety-gaps-9.bats: the suite was split so
# CI can deal its tests to several shards (#112); each part loads this and keeps its own tests.
# Gaps in lane-safety.bats: variable-spelled paths ($HOME, ${HOME}, $PWD, ${PWD}, $TMPDIR,
# ${TMPDIR} and their /sub forms), commands hidden behind prefixes (assignments, wrappers, sudo,
# env, nice, timeout, xargs, eval), the stdin/no-argument contract, and empty or "." targets.
# Run: bats lane-safety-gaps.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export HOME="$T/home" WAAAGH_LANE_TEMP="$T/scratch" ORCHESTRATE_STATE_DIR="$T/state"
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS WAAAGH_LANE_SAFETY ANDROID_SERIAL TMPDIR
  # No test here reads the decision log, a fifth of a call's cost (#796); one that does sets it on.
  export WAAAGH_LANE_SAFETY_LOG=off
  mkdir -p "$HOME/Library" "$T/scratch" "$T/main"
  git -C "$T/main" init -q
  git -C "$T/main" commit -q --allow-empty -m init
  git -C "$T/main" worktree add -q "$T/lane" -b lane
  LANE="$T/lane" MAIN="$T/main"
  register_lane "$LANE"
  FAILS=""
}

payload() { jq -cn --arg c "$1" --arg d "$2" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}'; }

# expect VERDICT CMD [CWD] [REASON]: VERDICT is allow|deny|ask. Mismatches are collected in $FAILS,
# so one table reports every failing row at once (done_ asserts there were none).
# HOOK_BASH: the bash that runs the hook, when not the one its first line finds (old_bash).
expect() {
  local want=$1 cmd=$2 cwd=${3:-$LANE} why=${4:-} out rc=0 got
  out=$(${HOOK_BASH:+"$HOOK_BASH"} "$SCRIPTS/lane-safety.sh" <<<"$(payload "$cmd" "$cwd")") || rc=$?
  if ((rc != 0)); then FAILS="$FAILS
[$cmd] exit $rc"; return 0; fi
  got=allow
  [ -z "$out" ] || got=$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")
  if [ "$got" != "$want" ]; then FAILS="$FAILS
[$cmd] in $cwd: want $want, got $got $out"
  elif [ -n "$why" ] && [[ "$out" != *"$why"* ]]; then FAILS="$FAILS
[$cmd]: reason lacks '$why': $out"; fi
}
# expect_each_denied PREFIX...: one hook call with one line per prefix, "PREFIX rm -rf ~/.ssh/cN"
# (outside a lane); every line must be denied under its own marker cN.
expect_each_denied() {
  local text="" k=0 p out
  for p in "$@"; do k=$((k + 1)); text="$text$p rm -rf ~/.ssh/c$k
"; done
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload "$text" "$MAIN")") || { FAILS="$FAILS
[prefix table] hook failed"; return 0; }
  k=0
  for p in "$@"; do
    k=$((k + 1))
    [[ "$out" == *"rm -r ~/.ssh/c$k: protected path $HOME/.ssh"* ]] || FAILS="$FAILS
[$p rm -rf ~/.ssh/c$k] not denied: $out"
  done
}
done_() { [ -z "$FAILS" ] || { echo "mismatches:$FAILS"; return 1; }; }
# unregister_lane: drop the lanes.tsv row, so the lane is the owner's own session (ask, not deny).
unregister_lane() { rm -f "$ORCHESTRATE_STATE_DIR/o__r/lanes.tsv"; }

# many_rows N: a lanes.tsv of N live rows for worktrees that are not this lane, with no symlink
# along their paths (#707).
many_rows() {
  mkdir -p "$ORCHESTRATE_STATE_DIR/many"
  awk -v n="$1" 'BEGIN { for (i = 1; i <= n; i++) printf "/nonexistent-707/r%d/lane-%d\twork/%d-x\t%d\tsrc/\tlane-agent\tpr-open\n", i % 7, i, i, i }' >"$ORCHESTRATE_STATE_DIR/many/lanes.tsv"
}
# probed CMD CWD: the hook judges CMD; its decision in out, and in $T/probe one line per lane lookup
# and per row it resolved (WAAAGH_LANE_SAFETY_PROBE). Not xtrace: under bashcov the trace is bashcov's.
probed() {
  : >"$T/probe"
  out=$(WAAAGH_LANE_SAFETY_PROBE="$T/probe" "$SCRIPTS/lane-safety.sh" <<<"$(payload "$1" "$2")")
}
# count ERE: the probe lines matching ERE.
count() { awk -v re="$1" '$0 ~ re { n++ } END { print n + 0 }' "$T/probe"; }
