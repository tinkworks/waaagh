#!/usr/bin/env bats
# The lines "Fixes-PR: OWNER/REPO#N" and "Reverts: OWNER/REPO#N" (#850): their form and parser
# (_fix_line.sh), and the texts that write them. The follow-up issue of a review: review-followup.bats.
# Run: bats scripts/fix-line.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  O="$(cd "$SCRIPTS/.." && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
}

fl() { "$SCRIPTS/fix-line.sh" "$@"; }
parse() { printf '%s' "$1" | fl parse; }

@test "a pull request is OWNER/REPO#N, and format and parse agree on it" {
  for i in 'o/r#7' 'tink-works/a.b_c-d#850' 'jo_acme/app#7'; do
    [ "$(fl format fixes "$i")" = "Fixes-PR: $i" ]
    [ "$(fl format reverts "$i")" = "Reverts: $i" ]
    [ "$(parse "$(fl format fixes "$i")")" = "fixes $i" ]
    [ "$(parse "$(fl format reverts "$i")")" = "reverts $i" ]
  done
  [ "$(fl format fixes 'o/r#7' 'o/r#8')" = $'Fixes-PR: o/r#7\nFixes-PR: o/r#8' ]
  for i in "" '#7' 7 r7 'r#7' '/r#7' 'o/#7' '-o/r#7' 'o/r/x#7' 'o/r#0' 'o/r#07' 'o/r#7.' 'o/r#7, o/r#8' 'https://github.com/o/r/pull/7' $'o/r#7\nx'; do
    run fl format fixes "$i"
    [ "$status" -eq 2 ] || { echo "taken as a pull request: $i"; false; }
    [ -z "$(parse "Fixes-PR: $i" | grep -vxF 'fixes o/r#7' || true)" ] || { echo "parsed: $i"; false; }
  done
  # Nothing is printed when one of several is none.
  run --separate-stderr fl format fixes 'o/r#7' '#8'
  [ "$status" -eq 2 ]
  [ -z "$output" ]
}

@test "the line stands alone; each pull request counts once, in order" {
  for l in " Fixes-PR: o/r#7" "> Fixes-PR: o/r#7" "- Reverts: o/r#7" "fixes-pr: o/r#7" "Fixes-PR:o/r#7" "Fixes-PR:  o/r#7" "Fixes-PR o/r#7" \
    "**Fixes-PR:** o/r#7" '`Fixes-PR: o/r#7`' "Fixes-PR: o/r#7 the loop" "Fixes o/r#7" "Fixes: o/r#7" "This Reverts: o/r#7" "reverts o/r#7"; do
    [ -z "$(parse "$l")" ] || { echo "parsed: $l"; false; }
  done
  [ "$(parse $'Closes #5\r\n\r\nFixes-PR: o/r#7 \t\r\nDecision: r3\r\nReverts: o/r#7\r\nFixes-PR: o/r#7\r\n')" = $'fixes o/r#7\nreverts o/r#7' ]
  [ "$(parse $'```\nFixes-PR: o/r#1\n```\n<!-- write\nReverts: o/r#2\n-->\nFixes-PR: o/r#3')" = "fixes o/r#3" ]
  printf 'Fixes-PR: o/r#4' >"$BATS_TEST_TMPDIR/body"
  [ "$(fl parse "$BATS_TEST_TMPDIR/body")" = "fixes o/r#4" ]
  [ -z "$(parse '')" ]
}

@test "a revert made with GitHub's button is recognised" {
  [ "$(parse 'Reverts tinkworks/waaagh#123')" = "reverts tinkworks/waaagh#123" ]
  # With what its author adds, and once when the fixed form is there too.
  [ "$(parse $'Reverts o/r#12\r\n\r\nIt broke the build.\r\n\r\nReverts: o/r#12')" = "reverts o/r#12" ]
  for l in "Reverts #12" "Reverts o/r#12 and more" "It Reverts o/r#12" "> Reverts o/r#12"; do
    [ -z "$(parse "$l")" ] || { echo "parsed: $l"; false; }
  done
}

@test "the lane briefs, the follow-up steps and the red-main report write the line" {
  for f in briefs/implement.md briefs/repair.md roles/cloud-session-brief.md roles/implementation-lane.md external-agents.md SKILL.md \
    roles/pr-shepherd.md roles/triage-tick.md templates/routines/triage.txt forward-fix.md; do
    grep -qF 'Fixes-PR: ' "$O/$f" || { echo "no Fixes-PR line: $f"; false; }
  done
  for f in briefs/implement.md briefs/repair.md roles/cloud-session-brief.md forward-fix.md; do
    grep -qF 'Reverts: ' "$O/$f" || { echo "no Reverts line: $f"; false; }
  done
}

@test "usage" {
  for a in "" "nope" "format" "format fixes" "format mends o/r#7" "parse a b" "parse --nope"; do
    # shellcheck disable=SC2086
    run fl $a
    [ "$status" -eq 2 ] || { echo "$a: $status"; false; }
  done
  run fl --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: fix-line.sh format fixes|reverts"* ]]
}
