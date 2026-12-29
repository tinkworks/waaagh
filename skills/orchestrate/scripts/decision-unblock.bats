#!/usr/bin/env bats
# What decision.sh record and answer do for the issues that wait on a decision: the native link to the
# decision's issue and the `blocked` label (#848), the label from-decision (#847) and the line "Decision: <id>" (#849); the issue record
# --new-issue makes for a decision without one; and the whole path of a found decision:
# decision-queue.sh add, ask through the decision session, decision.sh answer --said, mark.
# The fake gh keeps its state in $FX, per issue N of o/r (other repositories: N prefixed with the
# repository's name and "."): labels-N, title-N, body-N, parent-N ("OWNER/REPO/issues/M"), deps-N (database ids
# that block it), closed-N, pr-N, comments-N, rest-comments-N (its comments as REST gives them). An issue's database id is N + 1000 (N + 5000 in another repository).
# unreadable-N and broken-N fail its read (404, 502), no-label-N every label it is given, no-comment-N every comment, and a file fail-WRITE (sub, dep, undep,
# close) fails that write, with its text for the error (default: a 502). $FX/private makes o/r private. Every write is a line of $FX/writes. Run: bats scripts/decision-unblock.bats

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
fail() { echo "gh: $1" >&2; exit 1; }
failing() { [ ! -e "$FX/fail-$1" ] || fail "$(grep . "$FX/fail-$1" || echo "Server Error (HTTP 502)")"; }
labels() { if [ -f "$FX/labels-$1" ]; then cat "$FX/labels-$1"; else echo '[]'; fi; }
text() { if [ -f "$FX/$1" ]; then cat "$FX/$1"; else echo "${2:-}"; fi; }
# issue KEY: one issue as REST gives it. KEY is N, or REPO.N outside o/r.
issue() {
  local n=${1##*.} base=1000 st=open deps=0
  [ "$n" = "$1" ] || base=5000
  [ ! -e "$FX/closed-$1" ] || st=closed
  [ ! -s "$FX/deps-$1" ] || deps=$(grep -c . "$FX/deps-$1")
  jq -n --argjson n "$n" --argjson id "$((base + n))" --argjson l "$(labels "$1")" --arg st "$st" --arg t "$(text "title-$1" "issue $n")" \
    --argjson rc "$(text "rest-comments-$1" '[]' | jq length)" --arg b "$(text "body-$1")" --arg p "$(text "parent-$1")" --argjson d "$deps" --arg pr "$(ls "$FX/pr-$1" 2>/dev/null)" '
    {id: $id, number: $n, title: $t, body: $b, state: $st, labels: $l, comments: $rc,
     parent_issue_url: (if $p == "" then null else "https://api.github.com/repos/" + $p end),
     issue_dependencies_summary: {total_blocked_by: $d}} + (if $pr == "" then {} else {pull_request: {}} end)'
}
# key PATH: the KEY of repos/OWNER/REPO/issues/N...
key() { local r n; r=${1#repos/*/} r=${r%%/*} n=${1#*/issues/} n=${n%%/*}; if [ "$r" = r ]; then echo "$n"; else echo "$r.$n"; fi; }
if [ "$1 ${2:-}" = "api -X" ]; then
  m=$3 p=$4 v=""; k=$(key "$p"); shift 4
  case "$m $p" in
    "POST repos/o/r/issues")
      echo "create $*" >>"$FX/writes"
      n=90; while [ -e "$FX/title-$n" ]; do n=$((n + 1)); done
      while [ $# -gt 0 ]; do case "$2" in
        title=*) echo "${2#title=}" >"$FX/title-$n" ;;
        body=*) echo "${2#body=}" >"$FX/body-$n" ;;
        labels*) jq -n --arg l "${2#*=}" '[{name: $l}]' >"$FX/labels-$n" ;;
      esac; shift 2; done
      [ ! -e "$FX/fail-create" ] || fail "502 (HTTP 502)"
      issue "$n" ;;
    "POST "*/sub_issues) failing sub; v=${2#sub_issue_id=}; echo "sub-issue $v of $k" >>"$FX/writes"
      if [ "$v" -ge 5000 ]; then c=x.$((v - 5000)); else c=$((v - 1000)); fi
      echo "o/r/issues/$k" >"$FX/parent-$c" ;;
    "POST "*/blocked_by) failing dep; echo "$k blocked by ${2#issue_id=}" >>"$FX/writes"; echo "${2#issue_id=}" >>"$FX/deps-$k" ;;
    "DELETE "*/blocked_by/*) failing undep; echo "$k not blocked by ${p##*/}" >>"$FX/writes"
      { grep -vx "${p##*/}" "$FX/deps-$k" || true; } >"$FX/d2"; mv "$FX/d2" "$FX/deps-$k" ;;
    "PATCH "*) failing close; echo "close $k $*" >>"$FX/writes"; touch "$FX/closed-$k" ;;
    *) echo "unexpected gh write: $m $p" >&2; exit 9 ;;
  esac
  exit 0
fi
n=${3:-0}
k=$n; [ "${5:-o/r}" = o/r ] || k=${5#*/}.$n
c="$FX/comments-$k"
[ -e "$c" ] || [ "$1" != issue ] || echo '[]' >"$c"
case "$*" in
  "api repos/o/r/issues?state=all&labels="*)
    [ ! -e "$FX/fail-list" ] || fail "Not Found (HTTP 404)"
    for f in "$FX"/labels-*; do k=${f##*-}; case "$k" in *.*) ;; *) issue "$k" ;; esac; done |
      jq -s --arg l "$(sed 's/.*labels=//; s/&.*//' <<<"$2")" '[.[] | select(any(.labels[]; .name == $l))]' ;;
  "api repos/"*/dependencies/blocked_by*) k=$(key "$2")
    while read -r id; do if [ "$id" -ge 5000 ]; then issue "x.$((id - 5000))"; else issue "$((id - 1000))"; fi; done < <(text "deps-$k" | grep . || true) | jq -s . ;;
  "api repos/"*/issues/*/comments*) text "rest-comments-$(key "$2")" '[]' ;;
  "api repos/"*/issues/*) k=$(key "$2"); [ ! -e "$FX/unreadable-$k" ] || fail "Not Found (HTTP 404)"
    [ ! -e "$FX/broken-$k" ] || fail "Server Error (HTTP 502)"; issue "$k" ;;
  "issue view"*)
    jq -n --slurpfile c "$c" --argjson l "$(labels "$k")" '{labels: $l, comments: $c[0]}' ;;
  "issue comment"*)
    [ ! -e "$FX/no-comment-$k" ] || { echo "HTTP 403" >&2; exit 1; }
    while [ $# -gt 0 ]; do [ "$1" != --body ] || b=$2; shift; done
    [[ "$b" == "Decision: "* ]] || echo comment >>"$FX/writes"
    jq --arg b "$b" '. + [{body: $b, viewerDidAuthor: true}]' "$c" >"$FX/c2" && mv "$FX/c2" "$c" ;;
  "api repos/o/r" | "api repos/o/r "*) if [ -e "$FX/private" ]; then echo '{"private": true}'; else echo '{"private": false}'; fi ;;
  "issue edit"*) echo "$*" >>"$FX/edits"; echo "$*" >>"$FX/writes"
    [[ "$*" != *--add-label* || ! -e "$FX/no-label-$k" ]] || { echo "'${*: -1}' not found" >&2; exit 1; }
    f='. + [{name: $l}]'; [ "$6" = --add-label ] || f='map(select(.name != $l))'
    labels "$k" | jq --arg l "$7" "$f" >"$FX/l2"; mv "$FX/l2" "$FX/labels-$k" ;;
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

writes() { cat "$FX/writes" 2>/dev/null || true; }
# line ON: a decisions.md with one open question on #12 that the issues ON wait for.
line() { mkdir -p "$ST"; echo "- [ ] #12 which retry cap? — three / five — recommend: three — blocks $1 — meanwhile: three" >"$ST/decisions.md"; }
rec() { run d record --issue 12 --text "three" "$@"; }

@test "record makes what waited a sub-issue of the decision's issue, across repositories, and takes blocked off (#848)" {
  touch "$FX/closed-x.33" "$FX/unreadable-34"
  line "#31, #32, o/x#33, o/x#36 and o/r#34"
  rec --blocks "#35 #31"
  [ "$status" -eq 0 ]
  [ "$output" = "recorded decision on 12
waited on this decision:
- #31: sub-issue of #12; \`blocked\` removed
- #32: sub-issue of #12
- o/x#33: closed; left alone
- o/x#36: sub-issue of o/r#12
- #34: could not be read; run this again
- #35: sub-issue of #12
labelled \`from-decision\`: #31
labelled \`from-decision\`: #32
labelled \`from-decision\`: o/x#36
labelled \`from-decision\`: #35
Decision line on #31: #12
Decision line on #32: #12
Decision line on o/x#36: o/r#12
Decision line on #35: #12" ]
  [ "$(writes)" = "comment
issue edit 12 --repo o/r --remove-label needs-decision
sub-issue 1031 of 12
issue edit 31 --repo o/r --remove-label blocked
issue edit 31 --repo o/r --add-label from-decision
sub-issue 1032 of 12
issue edit 32 --repo o/r --add-label from-decision
sub-issue 5036 of 12
issue edit 36 --repo o/x --add-label from-decision
sub-issue 1035 of 12
issue edit 35 --repo o/r --add-label from-decision" ]
}

@test "running record again changes nothing and says the same; after a failure it does what is left (#848)" {
  line "#31 #32"
  touch "$FX/fail-sub"
  rec
  [ "$status" -eq 0 ]
  [[ "$output" == *"- #32: could not be made a sub-issue of #12; run this again"* ]]
  rm "$FX/fail-sub"
  # The line is ticked by now: the issues come from the log.
  rec
  [[ "$output" == *$'\n- #31: sub-issue of #12\n- #32: sub-issue of #12\n'* ]]
  before=$(writes)
  grep -qx 'sub-issue 1032 of 12' "$FX/writes"
  first=$output
  rec
  [ "$output" = "$first" ]
  [ "$(writes)" = "$before" ]
  [ "$(grep -c $'\twaiting\t' "$ST/decisions.log")" -eq 1 ]
}

@test "blocked stays while something else blocks the issue, or that can't be read (#848)" {
  line "#31 #32"
  echo '[{"name":"blocked"}]' >"$FX/labels-32"
  echo 1040 >"$FX/deps-31"
  echo "Blocked by #41" >"$FX/body-32"; touch "$FX/broken-41"
  rec
  [[ "$output" == *$'\n- #31: sub-issue of #12; keeps `blocked`: #40\n'* ]]
  [[ "$output" == *$'\n- #32: sub-issue of #12; keeps `blocked`: what blocks it could not be read; run this again\n'* ]]
  [ "$(grep -c -- '--remove-label blocked' "$FX/writes" || true)" -eq 0 ]
}

@test "a blocked-by link to a decision's own issue goes with the answer; one to an issue with work stays (#848)" {
  line "#31"
  echo 1012 >"$FX/deps-31"
  rec
  [[ "$output" == *'- #31: sub-issue of #12; still blocked by #12, which is more than the decision: remove that link if only the answer was missing; keeps `blocked`: #12'* ]]
  [ -s "$FX/deps-31" ]
  echo "decision: the retry cap" >"$FX/title-12"
  echo "Blocked by #12" >"$FX/body-31"
  rec
  [[ "$output" == *'- #31: sub-issue of #12; no longer blocked by #12; `blocked` removed; its text still says it is blocked by #12: edit that'* ]]
  [ ! -s "$FX/deps-31" ]
  grep -qx '31 not blocked by 1012' "$FX/writes"
}

@test "an issue that waits for another answer is marked blocked by it until that one is recorded (#848)" {
  line "#31"
  echo "- [ ] #12 which log level? — info / debug — recommend: info — blocks #31 #32 — meanwhile: info" >>"$ST/decisions.md"
  rec --question "which retry cap?"
  [ "$status" -eq 0 ]
  [[ "$output" == *'- #31: sub-issue of #12; blocked by #12; still waits for an answer on #12'* ]]
  [ "$(cat "$FX/deps-31")" = 1012 ]
  [ "$(grep -c 'issue edit 31 .*--remove-label' "$FX/writes" || true)" -eq 0 ]
  # The link this made goes with the last answer, though #12 is an issue with work of its own.
  run d record --issue 12 --question "which log level?" --text "info"
  [[ "$output" == *'- #31: sub-issue of #12; no longer blocked by #12; `blocked` removed'* ]]
  [ ! -s "$FX/deps-31" ]
}

@test "an issue waiting for a question elsewhere keeps blocked, and an answer with an open part unblocks nothing (#848)" {
  line "#31"
  echo "- [ ] #13 which log level? — info / debug — recommend: info — blocks #31 — meanwhile: info" >>"$ST/decisions.md"
  echo "- [ ] pause? — default taken (2026-11-01): no — recommend: no — overridable — blocks #31" >>"$ST/decisions.md"
  rec
  [[ "$output" == *'- #31: sub-issue of #12; still waits for an answer on #13 a question without an issue'* ]]
  [ ! -e "$FX/deps-31" ]
  name_it
  d send --issue 14 --question "which host?" --option "a: x" --option "b: y" --blocks "#32" --meanwhile m >/dev/null
  run d answer --id r1 --from "Owner questions" --said "a, for now" --covers "staging" --open "production"
  [[ "$output" == *'- #32: sub-issue of #14; blocked by #14; still waits for an answer on #14'* ]]
}

@test "a question open in another repository's decisions.md keeps blocked on the issue it names (#848)" {
  local a="$ORCHESTRATE_STATE_DIR/o__a_b"
  mkdir -p "$a" "$ORCHESTRATE_STATE_DIR/o__x"
  name_it
  "$SCRIPTS/tick.sh" set decisions-go-to "Owner questions" --quote "send all decisions to Owner questions" --repo o/a_b >/dev/null
  "$SCRIPTS/decision.sh" send --repo o/a_b --issue 5 --question "which host?" --option "a: x" --option "b: y" --blocks "o/r#31" --meanwhile m >/dev/null
  # A bare #N is an issue of the repository whose file has it: #31 here is o/x#31.
  echo "- [ ] #7 which name? — a / b — recommend: a — blocks #31 — meanwhile: a" >"$ORCHESTRATE_STATE_DIR/o__x/decisions.md"
  line "#31"
  rec
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\n- #31: sub-issue of #12; still waits for an answer on o/a_b#5\n'* ]]
  grep -q '"blocked"' "$FX/labels-31"
  # Answered in part there: it still holds the work.
  run "$SCRIPTS/decision.sh" answer --repo o/a_b --id r1 --from "Owner questions" --said "a, for now" --covers staging --open production
  [ "$status" -eq 0 ]
  rec
  [[ "$output" == *'- #31: sub-issue of #12; still waits for an answer on o/a_b#5'* ]]
  # A question without an issue, too.
  echo "- [ ] pause? — default taken (2026-11-01): no — recommend: no — overridable — blocks o/r#31" >"$a/decisions.md"
  rec
  [[ "$output" == *'still waits for an answer on a question without an issue in o/a_b'* ]]
  grep -q '"blocked"' "$FX/labels-31"
  sed -i.bak 's/^- \[ \]/- [x]/' "$a/decisions.md"
  rm "$FX/deps-31" # the link that the answer in part made
  rec
  [[ "$output" == *$'\n- #31: sub-issue of #12; `blocked` removed\n'* ]]
}

@test "another repository's decisions.md that can't be read unblocks nothing (#848)" {
  local f="$ORCHESTRATE_STATE_DIR/o__a/decisions.md"
  mkdir -p "$f"
  line "#31"
  rec
  [ "$status" -eq 0 ]
  [[ "$output" == *"what else it waits for could not be read, so nothing is unblocked: fix $f and run this again"* ]]
  grep -q '"blocked"' "$FX/labels-31"
  rmdir "$f"
  rec
  [[ "$output" == *'- #31: sub-issue of #12; `blocked` removed'* ]]
}

@test "a parent is never replaced; a closed decision issue is linked by blocked-by instead (#848)" {
  line "#31"
  echo "o/r/issues/7" >"$FX/parent-31"
  rec
  [[ "$output" == *'- #31: keeps its parent o/r#7, so it is no sub-issue of #12; `blocked` removed'* ]]
  [ "$(cat "$FX/parent-31")" = "o/r/issues/7" ]
  [ ! -e "$FX/deps-31" ]
  touch "$FX/closed-12"
  rec
  [[ "$output" == *'- #31: keeps its parent o/r#7, so it is no sub-issue of #12; blocked by #12, which is closed'* ]]
  [ "$(cat "$FX/deps-31")" = 1012 ]
}

@test "pull requests take no link, and a decision issue that can't be read links nothing (#848)" {
  line "#31 #32"
  touch "$FX/pr-32"
  rec
  [[ "$output" == *"- #32: a pull request, which takes no link"* ]]
  [ ! -e "$FX/parent-32" ]
  line "#35"; touch "$FX/unreadable-12"
  rec
  [[ "$output" == *"- #35: not linked: #12 could not be read; run this again"* ]]
  rm "$FX/unreadable-12"; touch "$FX/pr-12"
  rec
  [[ "$output" == *"- #35: not linked: #12 is a pull request"* ]]
}

@test "a link write that fails is named, and a rerun finishes it (#848)" {
  line "#31"
  echo "decision: cap" >"$FX/title-12"
  echo 1012 >"$FX/deps-31"; touch "$FX/fail-undep"
  rec
  [[ "$output" == *"its blocked-by link to #12 could not be removed; run this again"* ]]
  [ "$(grep -c 'issue edit 31 .*--remove-label' "$FX/writes" || true)" -eq 0 ]
  rm "$FX/fail-undep"
  rec
  [[ "$output" == *'- #31: sub-issue of #12; no longer blocked by #12; `blocked` removed'* ]]
  echo "- [ ] #12 which log level? — info / debug — recommend: info — blocks #32 — meanwhile: info" >>"$ST/decisions.md"
  touch "$FX/fail-dep"
  rec --none --blocks "#32"
  [[ "$output" == *"could not be marked blocked by #12; run this again"* ]]
}

@test "blocked stays while a queued decision that nobody has asked yet names the issue (#848)" {
  name_it
  dq add --repo o/r --question "which retry cap?" --option "three: x" --option "five: y" --blocks "#31 #32" --issue 14 >/dev/null
  dq add --repo o/r --question "which log level?" --option "info: x" --option "debug: y" --blocks "#31" --issue 15 >/dev/null
  dq add --repo o/my-app --question "which name?" --option "a: x" --option "b: y" --blocks "o/r#31" --issue 3 >/dev/null
  echo '[{"name":"blocked"}]' >"$FX/labels-32"
  dq ask >/dev/null
  run ans r1 three all --queue "$Q"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\n- #31: sub-issue of #14; still waits for an answer on #15 o/my-app#3\n'* ]]
  # The answered question itself is still "asked" in the queue: it holds nothing.
  [[ "$output" == *$'\n- #32: sub-issue of #14; `blocked` removed\n'* ]]
  grep -q '"blocked"' "$FX/labels-31"
  dq mark --id q1 --answered >/dev/null
  dq mark --id q3 --dropped --why "no app" >/dev/null
  dq ask >/dev/null
  run ans r2 info all --queue "$Q"
  [[ "$output" == *'- #31: keeps its parent o/r#14, so it is no sub-issue of #15; `blocked` removed'* ]]
}

@test "issue-triage's queues in the state folder are read without --queue, and an unreadable one unblocks nothing (#848)" {
  for Q in "$ORCHESTRATE_STATE_DIR/triage/o/decisions-queue.md" "$ST/triage/decisions-queue.md"; do
    dq add --repo o/r --question "which port?" --option "a: x" --option "b: y" --blocks "#31" --issue 15 >/dev/null
    line "#31"
    rec
    [[ "$output" == *'- #31: sub-issue of #12; still waits for an answer on #15'* ]]
    rm "$Q"
  done
  echo "not a decision" >"$Q"
  echo "decision: cap" >"$FX/title-12"; echo 1012 >"$FX/deps-31"
  rec
  [ "$status" -eq 0 ]
  [[ "$output" == *"- #31: sub-issue of #12; still blocked by #12; what else it waits for could not be read, so nothing is unblocked: fix $Q and run this again"* ]]
  held 31
  rm "$Q"
  rec
  [[ "$output" == *'no longer blocked by #12; `blocked` removed'* ]]
  run d record --issue 12 --text three --queue "$Q"
  [ "$status" -eq 2 ]
}

# partial: r1 on #14, which #32 waits for, answered for staging only.
partial() {
  name_it
  echo '[{"name":"blocked"}]' >"$FX/labels-32"
  echo '[{"name":"needs-decision"}]' >"$FX/labels-14"
  d send --issue 14 --question "which host?" --option "a: x" --option "b: y" --blocks "#32" --meanwhile m >/dev/null
  run ans r1 "a, for now" staging --open production
  [ "$status" -eq 0 ]
  [[ "$output" == *'- #32: sub-issue of #14; blocked by #14; still waits for an answer on #14'* ]]
}
ans() { d answer --id "$1" --from "Owner questions" --said "$2" --covers "$3" "${@:4}"; }
# held N: issue N is still blocked, by its label and by a link.
held() { grep -q '"blocked"' "$FX/labels-$1" && [ -s "$FX/deps-$1" ]; }

@test "an open part of an answer holds the work back when the same answer is recorded again without --open (#848)" {
  partial
  before=$(writes)
  run ans r1 "a, for now" staging
  [ "$status" -eq 0 ]
  [[ "$output" == $'already recorded: r1\nstill open: production. '*"still waits for an answer on #14"* ]]
  held 32
  [ "$(writes)" = "$before" ]
  run ans r1 "a, for now" staging --open "something else"
  [[ "$output" == *"--open changes nothing: r1 is recorded with production open"* ]]
}

@test "an open part of an answer holds the work back when another question on the issue is answered (#848)" {
  partial
  d send --issue 14 --question "which log level?" --option "info: x" --option "debug: y" --blocks "#32" --meanwhile m >/dev/null
  run ans r2 info all
  [ "$status" -eq 0 ]
  [[ "$output" == *"still waits for an answer on #14"* ]]
  held 32
  grep -q needs-decision "$FX/labels-14"
  # So does a decision recorded for another question, or for none; without saying which it is refused.
  echo "- [ ] #14 which colour? — red / blue — recommend: red — blocks #32 — meanwhile: red" >>"$ST/decisions.md"
  run d record --issue 14 --text red
  [ "$status" -eq 3 ]
  [[ "$output" == *"#14 has 2 open questions"*"which host?"*"(answered in part)"* ]]
  d record --issue 14 --question "which colour?" --text red >/dev/null
  d record --issue 14 --none --text "nothing to do with it" --blocks "#32" >/dev/null
  held 32
  grep -q needs-decision "$FX/labels-14"
}

@test "the rest of an answer comes under the same id, and unblocks (#848)" {
  partial
  run ans r1 "b" production
  [ "$status" -eq 0 ]
  [[ "$output" == *'earlier part of r1: 2026-11-08 "a, for now"; covers: staging; open then: production (if they disagree, show the owner both)'* ]]
  [[ "$output" == *'- #32: sub-issue of #14; no longer blocked by #14; `blocked` removed'* ]]
  [ "$(jq '[.[] | select(.body | startswith("Owner decision"))] | length' "$FX/comments-14")" -eq 2 ]
  [ "$(cat "$FX/labels-14" | jq length)" -eq 0 ]
  before=$(writes)
  run ans r1 "b" production
  [[ "$output" == "already recorded: r1"* && "$output" != *"still"* ]]
  [ "$(writes)" = "$before" ]
  # Nothing is open any more, so another answer goes back to the owner.
  run ans r1 "c" production
  [ "$status" -eq 3 ]
}

@test "the rest of an answer that stopped after its comment is finished by a rerun (#848)" {
  partial
  # The run died right after it logged the comment: its line has no second "answered" and the label is on.
  cp "$ST/decisions.md" "$BATS_TEST_TMPDIR/md"; cp "$FX/labels-14" "$BATS_TEST_TMPDIR/l14"
  ans r1 "b" production >/dev/null
  cp "$BATS_TEST_TMPDIR/md" "$ST/decisions.md"; cp "$BATS_TEST_TMPDIR/l14" "$FX/labels-14"
  n=$(jq length "$FX/comments-14")
  run ans r1 "b" production
  [ "$status" -eq 0 ]
  [[ "$output" == *"recorded relayed decision r1 on 14"* ]]
  [ "$(jq length "$FX/comments-14")" -eq "$n" ]
  [ "$(jq length "$FX/labels-14")" -eq 0 ]
  run ans r1 "b" production
  [[ "$output" == "already recorded: r1"* ]]
}

@test "an open part named only by the rerun of a stopped answer is kept, and holds the work back (#848)" {
  name_it
  echo '[{"name":"blocked"}]' | tee "$FX/labels-32" >"$FX/labels-14"
  d send --issue 14 --question "which host?" --option "a: x" --option "b: y" --blocks "#32" --meanwhile m >/dev/null
  cp "$ST/decisions.md" "$BATS_TEST_TMPDIR/md"
  # The first run stopped after its comment: the line is still open, and nothing was unblocked.
  ans r1 "a, for now" staging >/dev/null
  cp "$BATS_TEST_TMPDIR/md" "$ST/decisions.md"; echo '[{"name":"blocked"}]' >"$FX/labels-32"
  run ans r1 "a, for now" staging --open $'production\nand more'
  [ "$status" -eq 0 ]
  [[ "$output" == *"still waits for an answer on #14"* ]]
  held 32
  before=$(writes) md=$(cat "$ST/decisions.md")
  run ans r1 "a, for now" staging --open $'production\nand more'
  [[ "$output" == *"already recorded: r1"* && "$output" != *"changes nothing"* ]]
  held 32
  [ "$(writes)" = "$before" ]
  [ "$(cat "$ST/decisions.md")" = "$md" ]
  run ans r1 b production
  [[ "$output" == *'`blocked` removed'* ]]
}

@test "record settles the open part of an answer, and a rerun changes nothing (#848)" {
  partial
  run d record --issue 14 --id r1 --text "b for production"
  [ "$status" -eq 0 ]
  [[ "$output" == *'- #32: sub-issue of #14; no longer blocked by #14; `blocked` removed'* ]]
  [ "$(jq length "$FX/labels-14")" -eq 0 ]
  before=$(writes)
  run d record --issue 14 --id r1 --text "b for production"
  [ "$status" -eq 0 ]
  [ "$(writes)" = "$before" ]
  [ "$(grep -c $'\tsettled\t' "$ST/decisions.log")" -eq 1 ]
}

@test "a link that GitHub refuses for good is named with its reason, not with a rerun (#848)" {
  line "#31"
  echo "Parent cannot have more than 100 sub-issues (HTTP 422)" >"$FX/fail-sub"
  rec
  [ "$status" -eq 0 ]
  [[ "$output" == *"- #31: could not be made a sub-issue of #12; GitHub refused it, and will again until that changes: Parent cannot have more than 100 sub-issues (HTTP 422)"* ]]
  [[ "$output" != *"run this again"* ]]
  # A rate limit passes, though it is a 403.
  echo "You have exceeded a secondary rate limit (HTTP 403)" >"$FX/fail-sub"
  rec
  [[ "$output" == *"- #31: could not be made a sub-issue of #12; run this again"* ]]
}

# on N: issue N has the label blocked.
on() { grep -q '"blocked"' "$FX/labels-$1"; }

@test "an answer that holds the work back keeps blocked, on a rerun and after other answers, until it is lifted (#848)" {
  line "#31 #32"
  echo "- [ ] #12 which log level? — info / debug — recommend: info — blocks #31 — meanwhile: info" >>"$ST/decisions.md"
  no() { run d record --issue 12 --question "which retry cap?" --text "not yet, after the release" "$@"; }
  no --keep-blocked
  [ "$status" -eq 0 ]
  [[ "$output" == *"- #31: sub-issue of #12; blocked by #12; held back by the decision on #12: "*"--lift-hold; still waits for an answer on #12"* ]]
  # One without the label gets it.
  [[ "$output" == *$'--lift-hold; labelled `blocked`\n'* ]]
  on 31; on 32
  before=$(writes)
  no
  [[ "$output" == *"- #32: sub-issue of #12; held back by the decision on #12"* ]]
  no --keep-blocked
  [ "$(writes)" = "$before" ]
  [ "$(grep -c $'\theld\t' "$ST/decisions.log")" -eq 2 ] # #12 itself, and what waited
  # Neither the other question there nor a decision elsewhere frees it.
  run d record --issue 12 --question "which log level?" --text info
  [[ "$output" == *"- #31: sub-issue of #12; still blocked by #12; held back by the decision on #12"* ]]
  run d record --issue 13 --text yes --blocks "#31"
  [[ "$output" == *"held back by the decision on #12"* ]]
  run "$SCRIPTS/decision.sh" record --repo o/x --issue 5 --text yes --blocks "o/r#31"
  [[ "$output" == *"- o/r#31: "*"held back by the decision on o/r#12"* ]]
  on 31
  # The go, for one issue and then for the rest.
  run d record --issue 12 --text "go for 31" --blocks "#31" --lift-hold
  [[ "$output" == *'- #31: sub-issue of #12; no longer blocked by #12; `blocked` removed'* ]]
  on 32; on 12
  run d record --issue 12 --text "go" --lift-hold
  [[ "$output" == *'- #32: sub-issue of #12; `blocked` removed'* ]]
  before=$(writes)
  run d record --issue 12 --text "go" --lift-hold
  [[ "$output" == *$'\n- #32: sub-issue of #12\n'* ]]
  no --keep-blocked # the old one again: it holds nothing any more
  [[ "$output" != *"held back"* ]]
  [ "$(writes)" = "$before" ]
}

@test "a relayed not yet holds the work back, and the go to a later question lifts it (#848)" {
  name_it
  echo '[{"name":"blocked"}]' >"$FX/labels-32"
  ask() { d send --issue 14 --question "$1" --option "yes: x" --option "no: y" --blocks "#32" --meanwhile m >/dev/null; }
  ask "start the migration?"
  run ans r1 "not yet" all --keep-blocked
  [ "$status" -eq 0 ]
  [[ "$output" == *"- #32: sub-issue of #14; held back by the decision on #14"* ]]
  run ans r1 "not yet" all
  [[ "$output" == "already recorded: r1"*"held back by the decision on #14"* ]]
  on 32
  ask "start the migration now?"
  run ans r2 "go" all
  [[ "$output" == *"held back by the decision on #14"* ]]
  on 32
  run ans r2 "go" all --lift-hold
  [[ "$output" == "already recorded: r2"*'- #32: sub-issue of #14; `blocked` removed'* ]]
  run ans r1 "not yet" all
  [[ "$output" != *"held back"* ]]
}

@test "a not yet holds the issue it is recorded on, before needs-decision goes, until it is lifted (#848)" {
  no() { run d record --issue 12 --text "not yet, after the release" "$@"; }
  held='- #12: the decision is on it; held back by the decision on #12: when the owner lets it start, record that there with --lift-hold'
  # While it can't be read or labelled, needs-decision still holds it.
  touch "$FX/unreadable-12"
  no --keep-blocked
  [ "$status" -eq 5 ]
  rm "$FX/unreadable-12"; touch "$FX/no-label-12"
  no --keep-blocked
  [ "$status" -eq 5 ]
  grep -q needs-decision "$FX/labels-12"
  rm "$FX/no-label-12" "$FX/edits"
  no --keep-blocked
  [ "$status" -eq 0 ]
  [ "$output" = "recorded decision on 12
waited on this decision:
$held" ]
  [ "$(cat "$FX/edits")" = "issue edit 12 --repo o/r --add-label blocked
issue edit 12 --repo o/r --remove-label needs-decision" ]
  before=$(writes)
  no
  [[ "$output" == *"$held" ]]
  no --keep-blocked
  [ "$(writes)" = "$before" ]
  # Another decision there leaves it on; the go takes it off, and the old one again holds nothing.
  run d record --issue 12 --text "use three"
  [[ "$output" == *"$held" ]]
  on 12
  run d record --issue 12 --text go --lift-hold
  [[ "$output" == *'- #12: the decision is on it; `blocked` removed' ]]
  before=$(writes)
  no --keep-blocked
  [ "$status" -eq 0 ]
  [ "$(writes)" = "$before" ]
}

@test "a rerun without --keep-blocked after a failed label write still labels what is held (#1031)" {
  no() { run d record --issue 12 --text "not yet, after the release" "$@"; }
  touch "$FX/no-label-12" "$FX/no-label-32"
  no --keep-blocked
  [ "$status" -eq 5 ]
  # While it can't be labelled, needs-decision stays, with or without the flag.
  no
  [ "$status" -eq 5 ]
  [[ "$output" == *"adding blocked failed; rerun to finish"* ]]
  grep -q needs-decision "$FX/labels-12"
  rm "$FX/no-label-12" "$FX/edits"
  no
  [ "$status" -eq 0 ]
  [ "$(head -n 2 "$FX/edits")" = "issue edit 12 --repo o/r --add-label blocked
issue edit 12 --repo o/r --remove-label needs-decision" ]
  [ "$(jq -r '.[].name' "$FX/labels-12")" = blocked ]
  # An issue that waited: its label failed after the hold was logged.
  run d record --issue 13 --text "not yet" --blocks "#32" --keep-blocked
  [[ "$output" == *'- #32: '*'held back by the decision on #13'*'`blocked` could not be added; run this again'* ]]
  rm "$FX/no-label-32"
  run d record --issue 13 --text "not yet" --blocks "#32"
  [[ "$output" == *'- #32: '*'held back by the decision on #13'*'; labelled `blocked`'* ]]
  on 32
  before=$(writes)
  run d record --issue 13 --text "not yet" --blocks "#32"
  [ "$(writes)" = "$before" ]
}

@test "a relayed not yet holds its own issue too, and the go that names the other frees both (#848)" {
  name_it
  echo '[{"name":"needs-decision"}]' >"$FX/labels-14"
  ask() { d send --issue 14 --question "$1" --option "yes: x" --option "no: y" --blocks "$2" --meanwhile m >/dev/null; }
  ask "start the migration?" "#32"
  run ans r1 "not yet" all --keep-blocked
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[].name' "$FX/labels-14")" = blocked ]
  on 32
  ask "start the migration now?" "#32"
  run ans r2 go all --lift-hold
  [[ "$output" == *'- #32: sub-issue of #14; `blocked` removed'* ]]
  [[ "$output" == *'- #14: the decision is on it; `blocked` removed'* ]]
  # A question that names no issue.
  ask "drop the old table?" "the cleanup"
  run ans r3 "not yet" all --keep-blocked
  [ "$status" -eq 0 ]
  on 14
}

@test "--keep-blocked labels an issue that can't be linked, and --lift-hold takes the label off (#848)" {
  no() { run d record --issue 12 --text "not yet" --blocks "$1" --keep-blocked; }
  go() { run d record --issue 12 --text "go" --lift-hold; }
  # The issue is a pull request.
  touch "$FX/pr-32"
  no "#32"
  [[ "$output" == *'- #32: a pull request, which takes no link; held back by the decision on #12'*'; labelled `blocked`'* ]]
  on 32
  go
  [[ "$output" == *'- #32: a pull request, which takes no link; `blocked` removed'* ]]
  # The decision's issue is one.
  touch "$FX/pr-13"
  run d record --issue 13 --text "not yet" --blocks "#33" --keep-blocked
  [[ "$output" == *'- #33: not linked: #13 is a pull request; held back by the decision on #13'*'; labelled `blocked`'* ]]
  on 33
  run d record --issue 13 --text go --lift-hold
  [[ "$output" == *'- #33: not linked: #13 is a pull request; `blocked` removed'* ]]
  # GitHub refuses the blocked-by link, which an open question there asks for.
  echo "- [ ] #15 which log level? — info / debug — recommend: info — blocks #34 — meanwhile: info" >"$ST/decisions.md"
  echo "Validation Failed (HTTP 422)" >"$FX/fail-dep"
  run d record --issue 15 --none --text "not yet" --blocks "#34" --keep-blocked
  [[ "$output" == *'- #34: sub-issue of #15; could not be marked blocked by #15; GitHub refused it'*'held back by the decision on #15'*'; labelled `blocked`'* ]]
  on 34
}

@test "--keep-blocked and --lift-hold: what they can't do is said or refused, and record takes no --open (#848)" {
  # A closed issue and a pull request hold no work.
  touch "$FX/closed-12"
  run d record --issue 12 --text three --keep-blocked
  [ "$status" -eq 0 ]
  [[ "$output" == *"--keep-blocked holds nothing"* ]]
  rm "$FX/closed-12"; touch "$FX/pr-12"
  run d record --issue 12 --text three --keep-blocked
  [[ "$output" == *"--keep-blocked holds nothing"* ]]
  [ "$(grep -c -- --add-label "$FX/writes")" -eq 0 ]
  rm "$FX/pr-12"
  run d record --issue 12 --text three --lift-hold --blocks "#31"
  [[ "$output" == *"--lift-hold frees nothing"* ]]
  run d record --issue 12 --text three --keep-blocked --lift-hold
  [ "$status" -eq 2 ]
  run d sent --keep-blocked
  [ "$status" -eq 2 ]
  run d record --issue 12 --text three --open more
  [ "$status" -eq 2 ]
  [[ "$output" == *"--keep-blocked"* ]]
}

@test "blocked stays on an issue whose text says it is blocked by something without an issue (#848)" {
  line "#31 #32"
  echo '[{"name":"blocked"}]' >"$FX/labels-32"
  echo '[{"body":"Blocked by the upstream 2.0 release\r\n","author_association":"OWNER","user":{"login":"o"}}]' >"$FX/rest-comments-31"
  echo "Blocked by: none" >"$FX/body-32"
  rec
  [ "$status" -eq 0 ]
  [[ "$output" == *'- #31: sub-issue of #12; keeps `blocked`: its text says it is blocked by "the upstream 2.0 release", which is no issue of o/r'* ]]
  [[ "$output" == *$'\n- #32: sub-issue of #12; `blocked` removed\n'* ]]
  on 31
  # A stranger's comment holds nothing.
  sed -i.bak 's/OWNER/NONE/' "$FX/rest-comments-31"
  rec
  [[ "$output" == *'- #31: sub-issue of #12; `blocked` removed'* ]]
}

@test "--new-issue: a decision without an issue gets one, closed as decided, once (#848)" {
  d default --question "pause merging?" --default "keep merging" >/dev/null
  run d record --new-issue --question "Pause merging" --text "never pause" --blocks "#31 #32" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == 'would record on a new issue "decision: Pause merging", closed as decided:'* ]]
  [ ! -e "$FX/calls" ]
  echo "o/r/issues/7" >"$FX/parent-32"
  new() { run d record --new-issue --question "pause merging?" --text "never pause" --blocks "#31 #32"; }
  new
  [ "$status" -eq 0 ]
  [ "$output" = "recorded decision on 90
waited on this decision:
- #31: sub-issue of #90; \`blocked\` removed
- #32: keeps its parent o/r#7, so it is no sub-issue of #90; blocked by #90, which is closed
labelled \`from-decision\`: #31
labelled \`from-decision\`: #32
Decision line on #31: #90
Decision line on #32: #90" ]
  [ "$(cat "$FX/title-90")" = "decision: pause merging?" ]
  [ "$(jq -r '.[].name' "$FX/labels-90")" = decided ]
  grep -qx 'close 90 -f state=closed -f state_reason=completed' "$FX/writes"
  [[ "$(jq -r '.[0].body' "$FX/comments-90")" == "Owner decision (2026-11-08): never pause"* ]]
  grep -q '^- \[x\] #90 pause merging? — default taken' "$ST/decisions.md"
  before=$(writes)
  new
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\n- #31: sub-issue of #90\n- #32: keeps its parent o/r#7, '*"which is closed"* ]]
  [ "$(writes)" = "$before" ]
}

@test "--new-issue: an issue made by a run that failed is found by its marker, not made again (#848)" {
  touch "$FX/fail-create"
  new() { run d record --new-issue --text "$1"; }
  new "use one crate"
  [ "$status" -eq 9 ]
  [ ! -e "$ST/decisions.log" ]
  rm "$FX/fail-create"; touch "$FX/fail-list"
  new "use one crate"
  [ "$status" -eq 9 ]
  [[ "$output" == *"nothing recorded"* ]]
  rm "$FX/fail-list"; touch "$FX/fail-close"
  new "use one crate"
  [ "$status" -eq 5 ]
  again="#90 was made for a decision with this same text, so it is used again; if this is another decision, record it in other words"
  [ "$output" = "$again
decision recorded on 90 but closing the issue failed; rerun to finish" ]
  rm "$FX/fail-close"
  new "use one crate"
  [ "$status" -eq 0 ]
  [ "$output" = "$again
recorded decision on 90" ]
  [ "$(grep -c '^create ' "$FX/writes")" -eq 1 ]
  [ "$(jq length "$FX/comments-90")" -eq 1 ]
  [ -e "$FX/closed-90" ]
}

@test "--new-issue is refused for a question that has an issue or is not there, and with a way to name an issue (#848)" {
  line "#31"
  run d record --new-issue --question "which retry cap?" --text three
  [ "$status" -eq 3 ]
  [[ "$output" == *"the question is on #12 already"* ]]
  run d record --new-issue --question "which colour?" --text three
  [ "$status" -eq 3 ]
  for a in "--issue 12" "--id r1" --all --none; do
    # shellcheck disable=SC2086 # a flag and its value
    run d record --new-issue $a --text three
    [ "$status" -eq 2 ]
  done
  run d record --text three
  [ "$status" -eq 2 ]
  # A secret stops it before the issue is made: the title would carry it.
  run d record --new-issue --text "use ghp_$(printf 'a%.0s' {1..36})"
  [ "$status" -eq 11 ]
  [ ! -e "$FX/writes" ]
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
  [[ "$output" == *$'waited on this decision:\n- #31: the decision is on it; `blocked` removed\n- #32: sub-issue of #31\n'* ]]
  [[ "$output" == *$'\nlabelled `from-decision`: #31\nlabelled `from-decision`: #32\nDecision line on #32: r1' ]]
  # The comment quotes the owner exactly.
  [[ "$(jq -r '.[0].body' "$FX/comments-31")" == 'Owner decision (2026-11-08), relayed: "Three, and revisit in March"'* ]]
  [ "$(cat "$FX/edits")" = "issue edit 31 --repo o/r --remove-label blocked
issue edit 31 --repo o/r --add-label from-decision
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
  [[ "$output" == "recorded decision on 31"$'\n'*"- #31: the decision is on it"*"- #32: sub-issue of #31"* ]]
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
  [ "$(body x.33 0)" = "Decision: o/r#12" ]
  [[ "$output" == *$'\nDecision line on o/x#33: o/r#12\nDecision line on o/y#36: o/r#12' ]]
  [ "$(grep -c '^api repos/o/r ' "$FX/calls")" -eq 1 ]
  touch "$FX/private"
  run d record --issue 13 --text "b" --blocks "o/x#37 o/y#38 #39"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no Decision line on o/x#37: o/r is not known to be public"*"no Decision line on o/y#38"* ]]
  [ "$(jq length "$FX/comments-x.37")" -eq 0 ]
  [ "$(body 39 0)" = "Decision: #13" ]
}

@test "Decision line: a comment that fails is named, and the decision is still recorded (#849)" {
  touch "$FX/no-comment-31"
  run d record --issue 12 --text "three" --blocks "#31 #32"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nDecision line on #32: #12\nno Decision line on #31: the comment failed; if it is not there, comment on o/r#31: Decision: #12' ]]
}

@test "Decision line: a rerun of record names the id its comment has, though the question is ticked by then (#849)" {
  mkdir -p "$ST"
  echo "- [ ] #12 cap? — a / b — recommend: a — blocks #32 — meanwhile: a — sent (2026-11-02, r4)" >"$ST/decisions.md"
  run d record --issue 12 --id r4 --text "a"
  [[ "$output" == *"Decision line on #32: r4" ]]
  run d record --issue 12 --text "a"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Decision line on #32: r4" ]]
  [ "$(jq length "$FX/comments-32")" -eq 1 ]
}
