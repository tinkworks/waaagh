#!/usr/bin/env bats
# The line "Decision: <id>" (#849): its form and parser (_decision_line.sh), and decision-line.sh of-issue
# and backfill. gh is stubbed: issue N's comments are $FX/comments-N.json, the merged pull requests are
# $FX/pulls.json, and a PATCH puts its body there. Run: bats scripts/decision-line.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_READ_SLEEP=0 GH_READ_JITTER=0
  export ORCHESTRATE_NOW=1794096000 # 2026-11-08T00:00:00Z
  export FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$FX"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
case "$*" in
  "api -X PATCH repos/o/r/pulls/"*)
    n=${4##*/}
    [ ! -e "$FX/no-patch-$n" ] || { echo "HTTP 403" >&2; exit 1; }
    jq --argjson n "$n" --slurpfile b /dev/stdin 'map(if .number == $n then .body = $b[0].body else . end)' "$FX/pulls.json" >"$FX/p2" && mv "$FX/p2" "$FX/pulls.json" ;;
  "api repos/o/r/pulls?"*) cat "$FX/pulls.json" ;;
  "api repos/o/r/pulls/"*) n=${2##*/}; jq --argjson n "$n" '.[] | select(.number == $n)' "$FX/pulls.json" ;;
  "api repos/o/r/issues/"*"/comments?"*)
    n=${2#repos/o/r/issues/} n=${n%%/*}
    [ ! -e "$FX/unreadable-$n" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
    if [ -f "$FX/comments-$n.json" ]; then cat "$FX/comments-$n.json"; else echo '[]'; fi ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  echo '[]' >"$FX/pulls.json"
}

dl() { "$SCRIPTS/decision-line.sh" "$@"; }
parse() { printf '%s' "$1" | dl parse; }
# comment N ASSOCIATION BODY [CREATED_AT [LOGIN [TYPE]]]: one more comment on issue N.
comment() {
  local f="$FX/comments-$1.json"
  [ -f "$f" ] || echo '[]' >"$f"
  jq --arg a "$2" --arg b "$3" --arg t "${4:-2026-11-01T00:00:00Z}" --arg l "${5:-someone}" --arg y "${6:-User}" \
    '. + [{author_association: $a, body: $b, created_at: $t, updated_at: $t, user: {login: $l, type: $y}}]' "$f" >"$f.2" && mv "$f.2" "$f"
}
# merged N BODY [MERGED_AT [LOGIN]]: pull request N; "" for MERGED_AT is one closed without a merge.
merged() {
  jq --argjson n "$1" --arg b "$2" --arg t "${3-2026-11-05T00:00:00Z}" --arg l "${4:-lane}" \
    '. + [{number: $n, body: $b, merged_at: (if $t == "" then null else $t end), user: {login: $l}}]' "$FX/pulls.json" >"$FX/p2" && mv "$FX/p2" "$FX/pulls.json"
}
pr_body() { jq -r --argjson n "$1" '.[] | select(.number == $n) | .body' "$FX/pulls.json"; }
patches() { grep -c PATCH "$FX/calls" || true; }

@test "an id is rN, #N or OWNER/REPO#N, and format and parse agree on it" {
  for i in r1 r120 '#7' 'o/r#12' 'tink-works/a.b_c-d#849'; do
    run dl format "$i"
    [ "$status" -eq 0 ]
    [ "$output" = "Decision: $i" ]
    [ "$(parse "$output")" = "$i" ]
  done
  for i in "" r r0 r01 R1 q3 '#0' '#01' 12 'r#1' '/r#1' 'o/#1' '-o/r#1' 'o/r/x#1' 'o/r:r1' 'r1.' 'r1 r2' 'r1, #2' '#1 (three)' '<id>' 'https://github.com/o/r/issues/1' $'r1\nr2'; do
    run dl format "$i"
    [ "$status" -eq 2 ] || { echo "taken as an id: $i"; false; }
    [ -z "$(parse "Decision: $i" | grep -vx 'r1' || true)" ] || { echo "parsed: $i"; false; }
  done
  # Nothing is printed when one of several is no id.
  run dl format r1 "use three"
  [ "$status" -eq 2 ]
  [[ "$output" != *"Decision: r1"* ]]
}

@test "the line stands alone: nothing before the word or after the id" {
  for l in " Decision: r1" "> Decision: r1" "- Decision: r1" "decision: r1" "Decision:r1" "Decision:  r1" "Decision r1" \
    "**Decision:** r1" '`Decision: r1`' "Decision: r1 three retries" "Decision: r1, r2" "The Decision: r1" "Owner Decision: r1"; do
    [ -z "$(parse "$l")" ] || { echo "parsed: $l"; false; }
  done
  # Trailing blanks and GitHub's CRLF are not content; each id counts once, in order.
  [ "$(parse $'Closes #5\r\n\r\nDecision: r3 \t\r\nDecision: o/r#12\r\nDecision: r3\r\n\r\nText')" = $'r3\no/r#12' ]
  [ -z "$(parse '')" ]
  printf 'Decision: #4' >"$FX/body"
  [ "$(dl parse "$FX/body")" = "#4" ]
}

@test "an example in a code block or an HTML comment is no line" {
  [ "$(parse $'```text\nDecision: r1\n```\nDecision: r2')" = r2 ]
  # A fence closes with its own mark, at least as long.
  [ "$(parse $'~~~~\nDecision: r1\n```\n~~~\nDecision: r3\n~~~~\nDecision: r2')" = r2 ]
  [ "$(parse $'<!-- write\nDecision: r1\n-->\nDecision: r2')" = r2 ]
  [ "$(parse $'<!-- waaagh:decision issue=1 key=2 -->\n\nDecision: r2')" = r2 ]
  # Inline code that only looks like the start of either changes nothing.
  [ "$(parse $'```a``` and `<!--` in prose\nDecision: r2')" = r2 ]
}

@test "of-issue prints the lines of trusted comments, and the issue itself when the decision on it names none" {
  comment 5 NONE "Decision: r8" "" stranger
  comment 5 OWNER "Decision: r3"
  comment 5 MEMBER $'Owner decision (2026-11-01): yes\n\n<!-- waaagh:decision issue=5 key=1 -->\n\nDecision: r4'
  run --separate-stderr dl of-issue --issue 5 --repo o/r
  [ "$status" -eq 0 ]
  [ "$output" = $'Decision: r3\nDecision: r4' ]
  [[ "$stderr" == *"ignored on #5"*"stranger (NONE)"* ]]
  comment 6 OWNER "Owner decision (2026-11-01), relayed: \"three\""
  comment 6 COLLABORATOR "Owner decision (2026-11-01): five"
  [ "$(dl of-issue --issue 6 --repo o/r)" = "Decision: #6" ]
  # The App recorded decisions until 2026-12-13, but wrote no line.
  comment 7 NONE "Owner decision (2026-11-01): five" 2026-11-01T00:00:00Z 'waaagh-bot[bot]' Bot
  [ "$(dl of-issue --issue 7 --repo o/r)" = "Decision: #7" ]
  comment 8 OWNER "Let us talk about the owner decision"
  run dl of-issue --issue 8 --repo o/r
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  touch "$FX/unreadable-9"
  run dl of-issue --issue 9 --repo o/r
  [ "$status" -eq 4 ]
}

fill() {
  comment 5 OWNER "Decision: r3" 2026-09-20T00:00:00Z
  comment 6 OWNER "Owner decision (2026-11-01): five"
  comment 7 OWNER "Owner decision (2026-11-06): after the merge" 2026-11-06T00:00:00Z
  comment 8 NONE "Decision: r9"
  merged 20 $'Closes #5\r\nPart of #6\r\n'
  merged 21 $'Fixes o/r#5.\n\nDecision: r3'                       # has it
  merged 22 "Closes #7, fixes #8, fixes x/y#5, see #5, prefixes #5"     # decided later; a stranger's; not its issue
  merged 23 "Closes #5" ""                                         # not merged
  merged 24 "Closes #5" 2026-10-01T00:00:00Z                       # before --since
  merged 25 "Fixes #5" 2026-11-05T00:00:00Z 'dependabot[bot]'
  merged 26 "resolves: #6"
}

@test "backfill proposes the missing lines of merged pull requests and writes nothing" {
  fill
  run --separate-stderr dl backfill --repo o/r
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "#20 (issue #5): Decision: r3" ]
  [ "${lines[1]}" = "#20 (issue #6): Decision: #6" ]
  [ "${lines[2]}" = "#26 (issue #6): Decision: #6" ]
  [[ "${lines[3]}" == "plan "*": nothing was written. With the owner's yes: decision-line.sh backfill --repo o/r --since 2026-10-09 --yes "* ]]
  [ "${#lines[@]}" -eq 4 ]
  [ "$(patches)" -eq 0 ]
  # An earlier --since takes in the older pull request.
  run --separate-stderr dl backfill --repo o/r --since 2026-09-01
  [[ "$output" == *"#24 (issue #5): Decision: r3"* ]]
  [ "$(patches)" -eq 0 ]
}

@test "backfill --yes applies the plan that was shown, once, and refuses another one" {
  fill
  cmd=$(dl backfill --repo o/r 2>/dev/null | sed -n 's/^plan.*yes: decision-line.sh //p')
  run dl backfill --repo o/r --yes 1
  [ "$status" -eq 3 ]
  [ "$(patches)" -eq 0 ]
  # The proposals changed since the owner saw them.
  comment 6 OWNER "Decision: r5"
  # shellcheck disable=SC2086
  run dl $cmd
  [ "$status" -eq 3 ]
  [ "$(patches)" -eq 0 ]
  cmd=$(dl backfill --repo o/r 2>/dev/null | sed -n 's/^plan.*yes: decision-line.sh //p')
  # shellcheck disable=SC2086
  run --separate-stderr dl $cmd
  [ "$status" -eq 0 ]
  [ "$output" = $'#20: added r3 #6 r5\n#26: added #6 r5' ]
  [ "$(pr_body 20)" = $'Closes #5\r\nPart of #6\n\nDecision: r3\nDecision: #6\nDecision: r5' ]
  [ "$(pr_body 21)" = $'Fixes o/r#5.\n\nDecision: r3' ]
  run --separate-stderr dl backfill --repo o/r
  [[ "$output" == "nothing to propose: "* ]]
}

@test "backfill: a failed read leaves no plan, and a body that would hide the line or refuses it is named" {
  fill
  touch "$FX/unreadable-6"
  run dl backfill --repo o/r
  [ "$status" -eq 4 ]
  [[ "$output" == *"comments of #6 could not be read"*"#20 (issue #5): Decision: r3"*"no plan to apply"* ]]
  [[ "$output" != *"--yes"* ]]
  run dl backfill --repo o/r --yes 1
  [ "$status" -eq 4 ]
  rm "$FX/unreadable-6"
  merged 27 $'Closes #5\n```\nnever closed'
  touch "$FX/no-patch-26"
  id=$(dl backfill --repo o/r 2>/dev/null | sed -n 's/^plan \([0-9]*\):.*/\1/p')
  run dl backfill --repo o/r --yes "$id"
  [ "$status" -eq 5 ]
  [[ "$output" == *"#20: added r3 #6"* && "$output" == *"#26: not written"* && "$output" == *"#27: not written"* ]]
  [ "$(pr_body 27)" = $'Closes #5\n```\nnever closed' ]
  # Every page of pull requests, or no plan.
  echo '{"message": "no list"}' >"$FX/pulls.json"
  run dl backfill --repo o/r
  [ "$status" -eq 4 ]
}

@test "usage" {
  for a in "" "nope" "format" "parse a b" "of-issue" "of-issue --issue x" "of-issue --issue" "backfill --since yesterday" "backfill --yes" "--nope"; do
    # shellcheck disable=SC2086
    run dl $a
    [ "$status" -eq 2 ] || { echo "$a: $status"; false; }
  done
  run dl --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: decision-line.sh format ID..."* ]]
}
