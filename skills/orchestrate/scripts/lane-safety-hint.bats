#!/usr/bin/env bats
# lane-safety-hint.sh, the SessionStart hook (#701): its advice is judged by the real guard, so a
# line the guard has outgrown fails here. Run: bats lane-safety-hint.bats

load lane-safety-common

@test "the hint is short, names each habit, and hooks.json runs it at session start" {
  run "$SCRIPTS/lane-safety-hint.sh"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 4 ]
  [ "${#output}" -lt 800 ]
  [[ "$output" == *"by absolute path"* && "$output" == *"literal paths"* && "$output" == *"PID when you start it"* ]]
  jq -e '[.hooks.SessionStart[].hooks[].command | select(endswith("/lane-safety-hint.sh"))] | length == 1' "$ROOT/hooks/hooks.json"
}

@test "nothing is said when the guard judges nothing" {
  WAAAGH_LANE_SAFETY=off run "$SCRIPTS/lane-safety-hint.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  mkdir -p "$T/nojq"
  PATH="$T/nojq" run /bin/bash "$SCRIPTS/lane-safety-hint.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "an argument is a usage error" {
  run "$SCRIPTS/lane-safety-hint.sh" --now
  [ "$status" -eq 2 ]
}

@test "the guard passes every spelling the hint advises" {
  mkdir -p "$LANE/sub/a" "$LANE/sub/b"
  decide "cd $LANE/sub; make > $LANE/sub/out.txt"; allowed
  decide "D=$LANE/sub; mkdir -p \$D/a; cd \$D/a; echo x > \$D/a/out.txt"; allowed
  decide "rm -r $LANE/sub/a $LANE/sub/b"; allowed
  decide "kill 12345"; allowed
}

@test "the guard still refuses every spelling the hint warns about" {
  mkdir -p "$LANE/sub"
  decide "cd \$D; echo x > out.txt"; denied ls-cwd-lost
  decide "for n in a b; do rm -r $LANE/sub/\$n; done"; [ "$(verdict)" != "" ] && [ -n "$output" ]
  decide "pkill node"; [ -n "$output" ]
  decide "kill \$(pgrep node)"; [ -n "$output" ]
}

# A campaign lists the orchestrator's checkout as forbidden, so this is every lane's case.
@test "in a lane with a forbidden root, git after a cd to a variable is refused as roles/_common.md says" {
  export WAAAGH_LANE_FORBID="$MAIN"
  decide "cd \$W && git commit -m x"; denied ls-cwd-lost
  # A literal set in the same command is followed (#699).
  decide "W=$LANE; cd \$W && git commit -m x"; allowed
  decide "git -C $LANE commit -m x"; allowed
}
