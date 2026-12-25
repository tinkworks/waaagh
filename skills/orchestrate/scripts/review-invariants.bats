#!/usr/bin/env bats
# Changed invariants (#496): a ship verdict's findings must say `invariant-changed: yes|no` and, for
# `yes`, list each changed invariant with its model file for owner sign-off; otherwise the ship is
# recorded `incomplete`. The model half (the listed file changed) is stale-guard's, in models.bats.
# No gh calls. Run: bats scripts/review-invariants.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ORCH="$(cd "$SCRIPTS/.." && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400
  F="$BATS_TEST_TMPDIR/findings.md"
}

rl() { "$SCRIPTS/review-ledger.sh" "$1" --repo o/r "${@:2}"; }
findings() { printf 'input-meaning: unchanged\n%s\n' "$1" >"$F"; }
YES='invariant-changed: yes

## Changed invariants
- `models/lock/Lock.tla` `Mutex`: at most one holder at a time
- models/lock/Lock.tla Reclaim: a dead holder is judged stale

## Findings
- `a/b.sh` `f`: not an invariant'

@test "a ship without the invariant-changed line is incomplete: recorded, exit 6" {
  local s
  for s in 'No findings.' 'invariant-changed: maybe'; do
    findings "$s"
    run rl record --pr 5 --verdict ship --findings "$F"
    [ "$status" -eq 6 ]
    [[ "$output" == *"incomplete ship: no invariant-changed: yes|no line"* ]]
    [ "$(rl latest --pr 5 | cut -f3)" = incomplete ]
  done
}

@test "a ship with invariant-changed: no is recorded, with nothing to sign off" {
  findings '- Invariant-Changed: No'
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 0 ]
  [[ "$output" != *"owner sign-off"* ]]
}

@test "a yes with its invariants listed is recorded and prints each one for owner sign-off" {
  findings "$YES"
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 0 ]
  [ "$(rl latest --pr 5 | cut -f3)" = ship ]
  [[ "$output" == *'owner sign-off: `models/lock/Lock.tla` `Mutex`: at most one holder at a time'* ]]
  [ "$(grep -c '^owner sign-off: ' <<<"$output")" -eq 2 ]
}

@test "a yes that lists no invariant is incomplete, in check and record" {
  local s
  for s in '' '## Changed invariants' $'## Changed invariants\nThe lock.' \
    $'## Changed invariants\n```\n- `models/l/L.tla` `M`: x\n```' \
    $'## Changed invariants\n- `models/<dir>/<file>` `<Invariant>`: <what it says>' \
    $'## Changed invariants\n\nFindings:\n- `a/b.sh` `f`: a bug'; do
    findings $'invariant-changed: yes\n\n'"$s"
    run rl check --findings "$F"
    [ "$status" -eq 6 ] || { printf '%s\n%s\n' "$s" "$output"; false; }
    [[ "$output" == *"invariant changed but no Changed invariants entry"* ]]
  done
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 6 ]
}

@test "a non-ship verdict does not need the line" {
  findings 'No line.'
  run rl record --pr 5 --verdict fix-first --findings "$F"
  [ "$status" -eq 0 ]
}

@test "the review brief, review-rounds.md and SKILL.md carry the rule" {
  local b
  b=$(cat "$ORCH/roles/review.md")
  [[ "$b" == *'`invariant-changed: yes` or `invariant-changed: no`'* ]]
  [[ "$b" == *"## Changed invariants"* ]]
  [[ "$b" == *"for owner sign-off"* ]]
  [[ "$b" == *"models/stale-guard.sh --base"* ]]
  [[ "$(cat "$ORCH/review-rounds.md")" == *'`invariant-changed: yes|no`'* ]]
  [[ "$(cat "$ORCH/SKILL.md")" == *'`invariant-changed: yes|no`'* ]]
}
