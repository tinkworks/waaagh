#!/usr/bin/env bats
# What decision.sh record and answer print after a decision (#823): the issues that wait on it, each
# with the unblock to propose, and no write to them but the label from-decision (#847) and the line
# "Decision: <id>" (#849). Also the whole path of a found decision:
# decision-queue.sh add, ask through the decision session, decision.sh answer --said, mark.
# Stubbed gh: issue N's comments are $FX/comments-N, its labels are $FX/labels-N (default none), "closed" in $FX/closed-N closes it,
# $FX/unreadable-N makes it fail, $FX/no-label-N refuses every label it is given, and $FX/no-comment-N every comment. $FX/private
# makes o/r private. Run: bats scripts/decision-unblock.bats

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
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
n=${3:-0} c="$FX/comments-${3:-0}"
[ -e "$c" ] || [ "$1" != issue ] || echo '[]' >"$c"
case "$*" in
  "issue view"*)
    [ ! -e "$FX/unreadable-$n" ] || { echo "HTTP 404" >&2; exit 1; }
    l='[]'; [ ! -f "$FX/labels-$n" ] || l=$(cat "$FX/labels-$n")
    s=OPEN; [ ! -e "$FX/closed-$n" ] || s=CLOSED
    jq -n --slurpfile c "$c" --argjson l "$l" --arg s "$s" '{state: $s, labels: $l, comments: $c[0]}' ;;
  "issue comment"*)
    [ ! -e "$FX/no-comment-$n" ] || { echo "HTTP 403" >&2; exit 1; }
    while [ $# -gt 0 ]; do [ "$1" != --body ] || b=$2; shift; done
    jq --arg b "$b" '. + [{body: $b, viewerDidAuthor: true}]' "$c" >"$FX/c2" && mv "$FX/c2" "$c" ;;
  "api repos/o/r"*) if [ -e "$FX/private" ]; then echo '{"private": true}'; else echo '{"private": false}'; fi ;;
  "issue edit"*) echo "$*" >>"$FX/edits"
    [[ "$*" != *--add-label* || ! -e "$FX/no-label-$n" ]] || { echo "'${*: -1}' not found" >&2; exit 1; } ;;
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

@test "record lists what waits on the decision, with an unblock for each, and only labels the open ones" {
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
- #35: no \`blocked\` label; add the blocked_by link the answer implies, if it makes #35 wait on other work
labelled \`from-decision\`: #31
labelled \`from-decision\`: #32
labelled \`from-decision\`: #35
Decision line on #31: #12
Decision line on #32: #12
Decision line on #35: #12" ]
  grep -q -- '--repo o/x' "$FX/calls"
  # Only the decision's own label came off, and the closed and the unreadable issue were left alone.
  [ "$(cat "$FX/edits")" = "issue edit 12 --repo o/r --remove-label needs-decision
issue edit 31 --repo o/r --add-label from-decision
issue edit 32 --repo o/r --add-label from-decision
issue edit 35 --repo o/r --add-label from-decision" ]
}

@test "from-decision: an issue that has it is not edited, and each repository's own name for it is used (#847)" {
  mkdir -p "$ORCHESTRATE_STATE_DIR/o__x"
  printf 'other\tzzz\nfrom-decision\tkind/decision work\r\n' >"$ORCHESTRATE_STATE_DIR/o__x/labels.tsv"
  echo '[{"name":"from-decision"}]' >"$FX/labels-31"
  run d record --issue 12 --text "three" --blocks "#31 o/x#33 o/y#36"
  [ "$status" -eq 0 ]
  [ "$(grep -- --add-label "$FX/edits")" = "issue edit 33 --repo o/x --add-label kind/decision work
issue edit 36 --repo o/y --add-label from-decision" ]
  [[ "$output" == *$'\nlabelled `from-decision`: #31\nlabelled `kind/decision work`: o/x#33\nlabelled `from-decision`: o/y#36\n'* ]]
  # Naming a repository in "blocks" makes no state dir for it.
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__y" ]
}

@test "from-decision: a label that can't be added is named, and the decision is still recorded (#847)" {
  mkdir -p "$ST" && touch "$FX/no-label-31"
  echo "- [ ] #12 which retry cap? — three / five — recommend: three — blocks #31, #32 — meanwhile: three" >"$ST/decisions.md"
  run d record --issue 12 --text "three"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nlabelled `from-decision`: #32\nnot labelled `from-decision`: #31 (does o/r have the label?'*"gh issue edit 31 --repo o/r --add-label 'from-decision')"* ]]
  grep -q '^- \[x\] #12 ' "$ST/decisions.md"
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
  [[ "$output" == *$'\nlabelled `from-decision`: #31\nlabelled `from-decision`: #32\nDecision line on #32: r1' ]]
  # The comment quotes the owner exactly.
  [[ "$(jq -r '.[0].body' "$FX/comments-31")" == 'Owner decision (2026-11-08), relayed: "Three, and revisit in March"'* ]]
  [ "$(cat "$FX/edits")" = "issue edit 31 --repo o/r --add-label from-decision
issue edit 32 --repo o/r --add-label from-decision" ]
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
  [[ "$(jq -r '.[0].body' "$FX/comments-31")" == "Owner decision (2026-11-08): Three, for now"* ]]
  # Its own line is ticked, the other one stays open, and so does needs-decision.
  [ "$(grep -c '^- \[x\] #31 retry "three" or $(echo five)? — three / five — ' "$ST/decisions.md")" -eq 1 ]
  [ "$(grep -c '^- \[ \] #31 which log level?' "$ST/decisions.md")" -eq 1 ]
  [ "$(cat "$FX/edits")" = "issue edit 31 --repo o/r --add-label from-decision
issue edit 32 --repo o/r --add-label from-decision" ]
  dq mark --id q1 --answered >/dev/null
  [ "$(dq list | cut -f2)" = answered ]
}

# body N I: the body of comment I of issue N.
body() { jq -r --argjson i "$2" '.[$i].body' "$FX/comments-$1"; }

@test "Decision line: the decision's comment ends with it, and a waiting issue gets it alone, once (#849)" {
  name_it
  dq add --repo o/r --question "which retry cap?" --option "three: slower recovery" --option "five: more load" --blocks "#31 #32" >/dev/null
  dq ask >/dev/null
  # Somebody else's line and a member's prose do not count as ours; a member's line for r1 on #33 does.
  echo '[{"body":"Decision: r1","authorAssociation":"NONE"},{"body":"see Decision: r1","authorAssociation":"MEMBER"}]' >"$FX/comments-32"
  run d answer --id r1 --from "Owner questions" --said $'Three\nDecision: r9' --covers "the API client"
  [ "$status" -eq 0 ]
  # The owner's words, quoted, are no line of their own.
  [ "$(body 31 0 | "$SCRIPTS/decision-line.sh" parse)" = r1 ]
  [[ "$(body 31 0)" == *$'-->\n\nDecision: r1' ]]
  [ "$(jq length "$FX/comments-31")" -eq 1 ]
  [ "$(body 32 2)" = "Decision: r1" ]
  echo '[{"body":"Decision: #12\r\n","authorAssociation":"OWNER"}]' >"$FX/comments-33"
  run d record --issue 12 --text "three" --blocks "#33"
  [[ "$output" == *"Decision line on #33: #12" ]]
  [ "$(jq length "$FX/comments-33")" -eq 1 ]
}

@test "Decision line: several decisions give several lines, and a rerun posts nothing again (#849)" {
  mkdir -p "$ST"
  printf '%s\n' "- [ ] #12 cap? — a / b — recommend: a — blocks #31 — meanwhile: a — not delivered (2026-11-01, r1) — sent (2026-11-02, r4)" \
    "- [ ] #12 level? — a / b — recommend: a — blocks #31 — meanwhile: a" "- [ ] #12 name? — a / b — recommend: a — blocks #31 — meanwhile: a" >"$ST/decisions.md"
  run d record --issue 12 --text "a for all" --all
  [ "$status" -eq 0 ]
  [[ "$(body 12 0)" == *$'-->\n\nDecision: r4\nDecision: #12' ]]
  [ "$(body 31 0)" = $'Decision: r4\nDecision: #12' ]
  # Every question is answered now, so the rerun has other ids; it still finds its comment, on a later day too.
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 86400)) run d record --issue 12 --text "a for all" --all --blocks "#31"
  [ "$status" -eq 0 ]
  [ "$(jq length "$FX/comments-12")" -eq 1 ]
  [ "$(jq length "$FX/comments-31")" -eq 1 ]
}

@test "Decision line: another repository gets the reference, and none when this one is private (#849)" {
  mkdir -p "$ST"
  echo "- [ ] #12 cap? — a / b — recommend: a — blocks o/x#33, o/y#36 — meanwhile: a — sent (2026-11-02, r4)" >"$ST/decisions.md"
  run d record --issue 12 --id r4 --text "a"
  [ "$status" -eq 0 ]
  [ "$(body 33 0)" = "Decision: o/r#12" ]
  [[ "$output" == *$'\nDecision line on o/x#33: o/r#12\nDecision line on o/y#36: o/r#12' ]]
  [ "$(grep -c '^api repos/o/r ' "$FX/calls")" -eq 1 ]
  touch "$FX/private"
  run d record --issue 13 --text "b" --blocks "o/x#37 o/y#38 #39"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no Decision line on o/x#37: o/r is not known to be public"*"no Decision line on o/y#38"* ]]
  [ "$(jq length "$FX/comments-37")" -eq 0 ]
  [ "$(body 39 0)" = "Decision: #13" ]
}

@test "Decision line: a comment that fails is named, and the decision is still recorded (#849)" {
  touch "$FX/no-comment-31"
  run d record --issue 12 --text "three" --blocks "#31 #32"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nDecision line on #32: #12\nno Decision line on #31: the comment failed; if it is not there, comment on o/r#31: Decision: #12' ]]
}
