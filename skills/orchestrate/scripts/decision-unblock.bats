#!/usr/bin/env bats
# What decision.sh record and answer print after a decision (#823): the issues that wait on it, each
# with the unblock to propose, and no write to them. Also the whole path of a found decision:
# decision-queue.sh add, ask through the decision session, decision.sh answer --said, mark.
# Stubbed gh: issue N's labels are $FX/labels-N (default none), "closed" in $FX/closed-N closes it,
# and $FX/unreadable-N makes it fail. Run: bats scripts/decision-unblock.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_READ_SLEEP=0
  export ORCHESTRATE_NOW=1794096000 # 2026-11-08T00:00:00Z
  export ORCHESTRATE_LEDGER_LOCK_WAIT=300
  ST="$ORCHESTRATE_STATE_DIR/o__r"
  Q="$BATS_TEST_TMPDIR/triage/o__r/decisions-queue.md"
  export FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$FX"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  echo '[]' >"$FX/comments"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
n=${3:-0}
case "$*" in
  "issue view"*)
    [ ! -e "$FX/unreadable-$n" ] || { echo "HTTP 404" >&2; exit 1; }
    l='[]'; [ ! -f "$FX/labels-$n" ] || l=$(cat "$FX/labels-$n")
    s=OPEN; [ ! -e "$FX/closed-$n" ] || s=CLOSED
    jq -n --slurpfile c "$FX/comments" --argjson l "$l" --arg s "$s" '{state: $s, labels: $l, comments: $c[0]}' ;;
  "issue comment"*)
    while [ $# -gt 0 ]; do [ "$1" != --body ] || b=$2; shift; done
    jq --arg b "$b" '. + [{body: $b}]' "$FX/comments" >"$FX/c2" && mv "$FX/c2" "$FX/comments" ;;
  "issue edit"*) echo "$*" >>"$FX/edits" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  echo '[{"name":"needs-decision"}]' >"$FX/labels-12"
  echo '[{"name":"blocked"},{"name":"bug"}]' >"$FX/labels-31"
}

d() { "$SCRIPTS/decision.sh" "$@" --repo o/r; }
dq() { "$SCRIPTS/decision-queue.sh" "$1" --file "$Q" "${@:2}"; }
name_it() { "$SCRIPTS/tick.sh" set decisions-go-to "Owner questions" --quote "send all decisions to Owner questions" --repo o/r >/dev/null; }

@test "record lists what waits on the decision, with an unblock for each, and edits none of them" {
  mkdir -p "$ST" && touch "$FX/closed-33" "$FX/unreadable-34"
  echo "- [ ] #12 which retry cap? — three / five — recommend: three — blocks #31, #32, o/x#33 and o/r#34 — meanwhile: three" >"$ST/decisions.md"
  run d record --issue 12 --text "three" --blocks "#35 #31"
  [ "$status" -eq 0 ]
  [ "$output" = "recorded decision on 12
waiting on this decision (propose; apply only with the owner's yes):
- #31: remove \`blocked\` if nothing else blocks it (open-blockers.sh --repo o/r 31)
- #32: no \`blocked\` label; add the blocked_by link the answer implies, if it makes #32 wait on other work
- o/x#33: closed; nothing to unblock
- #34: could not be read; check it by hand
- #35: no \`blocked\` label; add the blocked_by link the answer implies, if it makes #35 wait on other work" ]
  grep -q -- '--repo o/x' "$FX/calls"
  # Only the decision's own label came off.
  [ "$(cat "$FX/edits")" = "issue edit 12 --repo o/r --remove-label needs-decision" ]
}

@test "nothing waits: record prints no list, and --dry-run reads nothing" {
  run d record --issue 12 --text "three" --dry-run --blocks "#31"
  [[ "$output" != *"waiting on"* ]]
  [ ! -e "$FX/calls" ]
  run d record --issue 12 --text "three"
  [ "$output" = "recorded decision on 12" ]
}

@test "a found decision goes from the queue to the session, comes back in the owner's words, and is not asked again" {
  name_it
  dq add --repo o/r --question "which retry cap?" --option "three: slower recovery" --option "five: more load" --blocks "#31 #32" >/dev/null
  run dq ask
  [ "${lines[0]}" = "q1 asked as r1" ]
  run d answer --id r1 --from "Owner questions" --said "Three, and revisit in March" --covers "the API client"
  [ "$status" -eq 0 ]
  [[ "$output" == *"recorded relayed decision r1 on 31"* ]]
  [[ "$output" == *$'waiting on this decision (propose; apply only with the owner\'s yes):\n- #31: remove `blocked`'*$'\n- #32: no `blocked` label'* ]]
  # The comment quotes the owner exactly.
  [[ "$(jq -r '.[0].body' "$FX/comments")" == 'Owner decision (2026-11-08), relayed: "Three, and revisit in March"'* ]]
  [ ! -e "$FX/edits" ]
  dq mark --id q1 --answered >/dev/null
  run dq add --repo o/r --question "Which retry cap" --option "a: x" --option "b: y" --blocks "#31"
  [ "$output" = "already answered: q1 o/r which retry cap?" ]
  run dq ask
  [ "$output" = "nothing to ask" ]
}

@test "asked here: the record command ask --here prints is run as printed, and records the right line" {
  # Another open question on #31, so that record must be told which one the owner decided.
  mkdir -p "$ST"
  echo "- [ ] #31 which log level? — info / debug — recommend: info — blocks #31 — meanwhile: info" >"$ST/decisions.md"
  q='retry "three" or $(echo five)?'
  dq add --repo o/r --question "$q" --option "three: slower recovery" --option "five: more load" --blocks "#31 #32" >/dev/null
  run dq ask --here
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "q1 asked here; ask the owner this, then record their words with:" ]
  [[ "$output" == *"Question: $q"* ]]
  # The printed line, with the script's path for its name and the owner's words for the placeholder.
  cmd=${lines[1]%'"<the owner'*}
  [ "$cmd" != "${lines[1]}" ]
  run eval "\"\$SCRIPTS/decision.sh\" ${cmd#decision.sh } 'Three, for now'"
  [ "$status" -eq 0 ]
  [[ "$output" == "recorded decision on 31"$'\n'*"- #31: remove \`blocked\`"*"- #32: no \`blocked\` label"* ]]
  [[ "$(jq -r '.[0].body' "$FX/comments")" == "Owner decision (2026-11-08): Three, for now"* ]]
  # Its own line is ticked, the other one stays open, and so does needs-decision.
  [ "$(grep -c '^- \[x\] #31 retry "three" or $(echo five)? — three / five — ' "$ST/decisions.md")" -eq 1 ]
  [ "$(grep -c '^- \[ \] #31 which log level?' "$ST/decisions.md")" -eq 1 ]
  [ ! -e "$FX/edits" ]
  dq mark --id q1 --answered >/dev/null
  [ "$(dq list | cut -f2)" = answered ]
}
