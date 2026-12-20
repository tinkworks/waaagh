#!/usr/bin/env bats
# Owner decisions through a named decision session (#803): the owner setting that names it,
# decision.sh send, sent, answer, withdraw and gone, batch following the setting, and relay.sh
# send --intent decision. Stubbed gh. Run: bats scripts/decision-session.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SKILL="$(cd "$SCRIPTS/.." && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_READ_SLEEP=0
  export ORCHESTRATE_NOW=1794096000 # 2026-11-08T00:00:00Z
  ST="$ORCHESTRATE_STATE_DIR/o__r"
  export FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$FX"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  # issue comment appends its body to $FX/comments; issue view returns them and the label.
  echo '[]' >"$FX/comments"
  echo '[{"name":"needs-decision"}]' >"$FX/labels"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
case "$*" in
  "issue view"*) jq -n --slurpfile c "$FX/comments" --slurpfile l "$FX/labels" '{state: "OPEN", labels: $l[0], comments: $c[0]}' ;;
  "issue comment"*)
    while [ $# -gt 0 ]; do [ "$1" != --body ] || b=$2; shift; done
    jq --arg b "$b" '. + [{body: $b}]' "$FX/comments" >"$FX/c2" && mv "$FX/c2" "$FX/comments" ;;
  "issue edit"*) echo '[]' >"$FX/labels" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

d() { "$SCRIPTS/decision.sh" "$@" --repo o/r; }
name_it() { "$SCRIPTS/tick.sh" set decisions-go-to "${1:-Owner questions}" --quote "send all decisions to ${1:-Owner questions}" --repo o/r >/dev/null; }
ask() {
  d send --issue "${1:-12}" --question "${2:-which retry cap?}" \
    --option "three: slower recovery" --option "five: more load on the API" \
    --blocks "#31" --meanwhile "three, easy to change later" "${@:3}"
}
relay_state() { awk -F'\t' -v id="$1" '$1 == id { print $3 }' "$ST/relay.tsv"; }
comments() { jq length "$FX/comments"; }

@test "send writes one self-contained message to the named session and lists the question as sent" {
  name_it
  run ask
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = 'r1 to session "Owner questions"; pass it this message unchanged:' ]
  [[ "$output" == *"https://github.com/o/r/issues/12"* ]]
  [[ "$output" == *"Question: which retry cap?"* ]]
  [[ "$output" == *$'1. three (recommended): slower recovery\n2. five: more load on the API'* ]]
  [[ "$output" == *"Blocks: #31"* ]]
  [[ "$output" == *"Meanwhile: three, easy to change later"* ]]
  [[ "$output" == *'"ACK r1"'*'"ANSWER r1"'*"wording mine, choice theirs"* ]]
  [[ "$output" != *"DONE r1"* ]]
  [ "$(cat "$ST/decisions.md")" = "- [ ] #12 which retry cap? — three / five — recommend: three — blocks #31 — meanwhile: three, easy to change later — sent (2026-11-08, r1)" ]
  [ "$(awk -F'\t' '{ print $2, $3, $6, $9 }' "$ST/relay.tsv")" = "Owner-questions queued #12 decision" ]
  run d sent
  [ "$output" = $'r1\t#12\tsent\twhich retry cap?' ]
  [ ! -e "$FX/calls" ]
}

@test "send refuses without a named session, and asks for every part of the question" {
  run ask
  [ "$status" -eq 3 ]
  [[ "$output" == *"tick.sh set decisions-go-to"* ]]
  [ ! -s "$ST/relay.tsv" ]
  name_it
  run d send --issue 12 --question "q?" --option "a: x" --blocks b --meanwhile m
  [ "$status" -eq 2 ]
  run d send --issue 12 --question "q?" --option "a: x" --option "no cost named" --blocks b --meanwhile m
  [ "$status" -eq 2 ]
  run d send --issue 12 --question "q?" --option "a: x" --option "b: y" --meanwhile m
  [ "$status" -eq 2 ]
  run d send --question "q?" --option "a: x" --option "b: y" --blocks b --meanwhile m
  [ "$status" -eq 2 ]
  run ask 12 "a — b?"
  [ "$status" -eq 2 ]
  [ ! -e "$ST/decisions.md" ]
}

@test "send refuses the same question twice, in other spacing or case, also once answered" {
  name_it
  ask >/dev/null
  run ask 12 "Which  retry cap"
  [ "$status" -eq 3 ]
  [[ "$output" == *"already sent: r1"* ]]
  [ "$(wc -l <"$ST/relay.tsv")" -eq 1 ]
  d answer --id r1 --chose three --covers "the API client" >/dev/null
  run ask
  [ "$status" -eq 3 ]
  [[ "$output" == *"already answered: r1"* ]]
  [ "$(grep -c . "$ST/decisions.md")" -eq 1 ]
}

@test "a second open question on the issue needs --another" {
  name_it
  ask >/dev/null
  run ask 12 "how many retries?"
  [ "$status" -eq 3 ]
  [[ "$output" == *"#12 has an open question already: r1"*"--another"* ]]
  run ask 12 "how many retries?" --another
  [ "$status" -eq 0 ]
  run ask 120
  [ "$status" -eq 0 ]
  [ "$(d sent | cut -f1,2 | tr '\t\n' '  ')" = "r1 #12 r2 #12 r3 #120 " ]
}

@test "send marks a question that is queued already instead of adding a second line" {
  name_it
  d default --issue 12 --question "which retry cap?" --default three >/dev/null
  run ask
  [ "$status" -eq 0 ]
  [ "$(cat "$ST/decisions.md")" = "- [ ] #12 which retry cap? — default taken (2026-11-08): three — recommend: three — overridable — sent (2026-11-08, r1)" ]
  [ "$(d defaults)" = "- #12 which retry cap? → three (taken 2026-11-08)" ]
}

@test "answer records the owner's words, date, scope and that they were relayed" {
  name_it
  ask >/dev/null
  run d answer --id r1 --said 'three, but "only" for now' --covers "the API client only" --open "the upload client" --date 2026-11-07
  [ "$status" -eq 0 ]
  body=$(jq -r '.[0].body' "$FX/comments")
  [[ "$body" == 'Owner decision (2026-11-07), relayed: "three, but "only" for now"'$'\n'* ]]
  [[ "$body" == *"Question: which retry cap?"* ]]
  [[ "$body" == *"Covers: the API client only"* ]]
  [[ "$body" == *"Still open: the upload client"* ]]
  [[ "$body" == *"can't be undone"* ]]
  # The issue is public: the session's name stays out of it.
  [[ "$body" != *"Owner questions"* && "$body" != *"Owner-questions"* ]]
  [[ "$(cat "$ST/decisions.md")" == "- [x] #12 "*" — answered (2026-11-07, relayed)" ]]
  grep -q $'\trelayed\tissue=12\tid=r1\t' "$ST/decisions.log"
  [ "$(relay_state r1)" = done ]
  # Something is still open, so the label stays.
  [ "$(jq length "$FX/labels")" -eq 1 ]
  [ "$(d sent)" = $'r1\t#12\tanswered\twhich retry cap?' ]
}

@test "a chosen option is kept apart from the owner's words, and must be one that was offered" {
  name_it
  ask >/dev/null
  run d answer --id r1 --chose seven --covers x
  [ "$status" -eq 3 ]
  [[ "$output" == *"not an option of r1"* ]]
  [ "$(comments)" -eq 0 ]
  run d answer --id r1 --chose three --covers "the API client" --step "raise the API quota"
  [ "$status" -eq 0 ]
  body=$(jq -r '.[0].body' "$FX/comments")
  [[ "$body" == "Owner decision (2026-11-08), relayed: chose three (wording theirs, choice the owner's)"* ]]
  [ "$(jq length "$FX/labels")" -eq 0 ]
  run d steps --issues 12
  [ "$output" = "- [ ] #12 raise the API quota" ]
}

@test "answer needs words or a choice, and what it covers; --dry-run writes nothing" {
  name_it
  ask >/dev/null
  run d answer --id r1 --said yes
  [ "$status" -eq 2 ]
  run d answer --id r1 --covers x
  [ "$status" -eq 2 ]
  run d answer --id r1 --said yes --chose three --covers x
  [ "$status" -eq 2 ]
  run d answer --id r1 --said yes --covers x --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == "would record on 12"* ]]
  [ "$(d sent | cut -f3)" = sent ]
  [ ! -e "$FX/calls" ]
}

@test "an answer to an unknown or withdrawn question is refused and posts nothing" {
  name_it
  run d answer --id r9 --said yes --covers x
  [ "$status" -eq 3 ]
  [[ "$output" == *"no question r9 was sent"* ]]
  ask >/dev/null
  d withdraw --id r1 --why "the client is gone" >/dev/null
  run d answer --id r1 --said yes --covers x
  [ "$status" -eq 3 ]
  [[ "$output" == *"r1 was withdrawn"* ]]
  [ ! -e "$FX/calls" ]
}

@test "a relayed answer is refused for a step that can't be undone" {
  name_it
  run ask 12 "publish 1.0?" --irreversible
  [ "$status" -eq 0 ]
  [[ "$output" == *"can't be undone or reaches outsiders"* ]]
  run d answer --id r1 --said "yes, publish" --covers "1.0"
  [ "$status" -eq 3 ]
  [[ "$output" == *"a relayed answer is no permission for it"* ]]
  [ "$(d sent | cut -f3)" = sent ]
  [ ! -e "$FX/calls" ]
  # The owner says it here: recorded as said to this session.
  run d record --issue 12 --text "publish 1.0"
  [ "$status" -eq 0 ]
  [[ "$output" == *"r1 was sent to the decision session"* ]]
  [ "$(d sent | cut -f3)" = answered ]
  [ "$(relay_state r1)" = done ]
}

@test "a relayed answer is not the owner's yes to close; the owner's own is" {
  name_it
  ask >/dev/null
  d answer --id r1 --said "three, done" --covers "#12" >/dev/null
  run "$SCRIPTS/issue-close.sh" --issue 12 --as completed --evidence "the cap is in client.sh:10" --repo o/r --dry-run
  [ "$status" -eq 3 ]
  [[ "$output" == *"no owner decision recorded on issue 12"* ]]
  d record --issue 12 --text "close it" >/dev/null
  run "$SCRIPTS/issue-close.sh" --issue 12 --as completed --evidence "the cap is in client.sh:10" --repo o/r --dry-run
  [ "$status" -eq 0 ]
}

@test "a second, different answer goes back to the owner with both shown; the same one is a no-op" {
  name_it
  ask >/dev/null
  d answer --id r1 --chose three --covers "the API client" >/dev/null
  run d answer --id r1 --chose three --covers "the API client"
  [ "$status" -eq 0 ]
  [ "$output" = "already recorded: r1" ]
  run d answer --id r1 --chose five --covers "the API client"
  [ "$status" -eq 3 ]
  [[ "$output" == *"earlier: "*"chose three"* ]]
  [[ "$output" == *"now: "*"chose five"* ]]
  [[ "$output" == *"show the owner both"* ]]
  [ "$(comments)" -eq 1 ]
}

@test "answer lists earlier decisions on the same issue, to compare" {
  name_it
  d record --issue 12 --text "never more than two retries" >/dev/null
  ask >/dev/null
  run d answer --id r1 --chose three --covers "the API client"
  [ "$status" -eq 0 ]
  [[ "$output" == *"earlier on #12: "*"never more than two retries"* ]]
}

@test "the label stays while another question on the issue is open" {
  name_it
  ask >/dev/null
  ask 12 "how many retries?" --another >/dev/null
  d answer --id r1 --chose three --covers "the API client" >/dev/null
  [ "$(jq length "$FX/labels")" -eq 1 ]
  [ "$(d sent | cut -f1,3 | tr '\t\n' '  ')" = "r1 answered r2 sent " ]
  d answer --id r2 --said two --covers "the API client" >/dev/null
  [ "$(jq length "$FX/labels")" -eq 0 ]
}

@test "withdraw says so once, closes the question, and lets it be asked again later" {
  name_it
  ask >/dev/null
  run d withdraw --id r1 --why "the client is gone"
  [ "$status" -eq 0 ]
  [[ "$output" == *"WITHDRAWN r1"*"the client is gone"* ]]
  [ "$(d sent | cut -f3)" = withdrawn ]
  [ "$(relay_state r1)" = done ]
  run d withdraw --id r1 --why again
  [ "$status" -eq 3 ]
  run d withdraw --id r4 --why again
  [ "$status" -eq 3 ]
  run ask
  [ "$status" -eq 0 ]
  [ "$(d sent | cut -f1,3 | tr '\t\n' '  ')" = "r1 withdrawn r2 sent " ]
}

@test "a named session that is gone: questions stay open, sending stops until the owner names one again" {
  name_it
  run d gone
  [ "$status" -eq 0 ]
  ORCHESTRATE_NOW=1794182400 name_it
  ask >/dev/null
  ask 13 "drop the old flag?" >/dev/null
  d answer --id r1 --chose three --covers x >/dev/null
  run d gone
  [ "$status" -eq 0 ]
  [[ "$output" == *'"Owner questions" is gone'*"1 question"* ]]
  [[ "$output" == *"#13 drop the old flag?"* ]]
  [[ "$output" != *"#12"* ]]
  [ "$(relay_state r2)" = failed ]
  [ "$(d sent | cut -f3 | tr '\n' ' ')" = "answered unsent " ]
  run ask 14 "another?"
  [ "$status" -eq 3 ]
  [[ "$output" == *"is gone"* ]]
  # batch asks here again, so nothing is stuck.
  run d batch
  [[ "${lines[0]}" == "1 decision is pending."* ]]
  name_it Desk
  run ask 13 "drop the old flag?"
  [ "$status" -eq 0 ]
  [ "$(d sent | cut -f1,3 | tr '\t\n' '  ')" = "r1 answered r3 sent " ]
  [ "$(grep -c '#13' "$ST/decisions.md")" -eq 1 ]
}

@test "gone without a named session is refused" {
  run d gone
  [ "$status" -eq 3 ]
}

@test "batch follows the setting: what to send and what waits; --here asks the owner" {
  mkdir -p "$ST"
  echo '- [ ] #3 split the parser? — split / keep — recommend: split — blocks #4' >"$ST/decisions.md"
  run d batch
  [[ "${lines[0]}" == "1 decision is pending."* ]]
  name_it
  ask >/dev/null
  run d batch
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = 'Decisions go to session "Owner questions". Do not ask the owner here.' ]
  [ "${lines[1]}" = "Not sent yet (decision.sh send):" ]
  [ "${lines[2]}" = "   - #3 split the parser?" ]
  [ "${lines[3]}" = "Sent, waiting for the owner:" ]
  [ "${lines[4]}" = "   - r1 #12 which retry cap?" ]
  run d batch --here
  [[ "${lines[0]}" == "2 decisions are pending."* ]]
  rm "$ST/decisions.md"
  run d batch
  [ "$output" = "no open decisions" ]
}

@test "sent with nothing sent says so" {
  run d sent
  [ "$status" -eq 0 ]
  [ "$output" = "no questions sent" ]
}

@test "relay: a decision has its own reply contract and is never overdue once acknowledged" {
  R() { "$SCRIPTS/relay.sh" "$1" --repo o/r "${@:2}"; }
  run R send --to desk --intent decision --text "Q?"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"ANSWER r1"'* && "$output" != *"DONE r1"* ]]
  ORCHESTRATE_NOW=$((1794096000 + 31 * 60)) run R check
  [ "$status" -eq 4 ]
  [[ "$output" == overdue-ack$'\t'r1* ]]
  R reply --from desk --text "ACK r1" >/dev/null
  ORCHESTRATE_NOW=$((1794096000 + 100000)) run R check
  [ "$status" -eq 0 ]
  run R send --to desk --intent steer --text x
  [ "$status" -eq 2 ]
  run R send --hive s --intent decision --text x
  [ "$status" -eq 2 ]
}

@test "doctrine: the arrangement, its limits and the setting are written down and linked" {
  od="$SKILL/owner-decisions.md"
  grep -q '^## Decision session' "$od"
  grep -q 'decisions-go-to' "$od"
  for c in send sent answer withdraw gone; do grep -q "decision.sh\" $c" "$od" || { echo "missing $c"; false; }; done
  grep -q 'permission prompt' "$od"
  grep -q '^| \*\*Decision session\*\*' "$SKILL/session-topology.md"
  grep -q 'decisions-go-to' "$SKILL/SKILL.md"
}
