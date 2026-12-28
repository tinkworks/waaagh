#!/usr/bin/env bats
# What a review may hold a pull request for (review-limits.sh), and app-broker.sh status asking it first.
# gh is stubbed. Run: bats review-limits.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" GH_READ_JITTER=0 GH_READ_FAKE_SLEEP=1 ORCHESTRATE_SELF_LOGIN=me
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FX/calls"
case "$*" in
  "api repos/o/r/issues/5/comments?per_page=100&page="*)
    p=${2##*=}
    [ ! -f "$FX/fail-$p" ] || { echo "HTTP 502" >&2; exit 1; }
    jq -c --argjson p "$p" '.[(($p - 1) * 100):($p * 100)]' "$FX/comments.json" ;;
  "api repos/o/r/commits/"*"/statuses?per_page=100"*) cat "$FX/statuses.json" ;;
  "api repos/o/r/issues?state=all&labels=priority:p"*) cat "$FX/issues.json" ;;
  "api -X POST repos/o/r/issues --input -")
    [ ! -f "$FX/post-fails" ] || { echo "HTTP 502" >&2; exit 1; }
    cat >"$FX/issue"; echo '{"number": 31}' ;;
  "api -X POST repos/o/r/dispatches --input -") cat >"$FX/dispatched" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  A=$(printf 'a%.0s' {1..40}) B=$(printf 'b%.0s' {1..40}) C=$(printf 'c%.0s' {1..40})
  echo '[]' >"$FX/comments.json"; echo '[]' >"$FX/issues.json"; echo '[]' >"$FX/statuses.json"; : >"$FX/calls"
}
rl() { "$SCRIPTS/review-limits.sh" "$@" --repo o/r --pr 5; }
# comment BODY [LOGIN] [ASSOCIATION]: the next comment on #5.
comment() {
  jq -c --arg b "$1" --arg l "${2:-me}" --arg a "${3:-OWNER}" '. + [{id: (length + 1), user: {login: $l},
    author_association: $a, created_at: (1795200000 + length * 60 | todate), body: $b}]' "$FX/comments.json" >"$FX/c"
  mv "$FX/c" "$FX/comments.json"
}
# review SHA VERDICT [P1 P2 P3]
review() { comment "Findings.${3:+$'\n'<!-- waaagh:findings p1=$3 p2=$4 p3=$5 -->}"$'\n'"<!-- waaagh:review $1 $2 -->"; }

@test "the round counts reviewed commits before this one, by people who count" {
  run -0 rl round --sha "$A"
  [ "$output" = "round=1 since=- holds=p1,p2" ]
  review "$A" fix-first 0 1 0; review "$A" fix-first 0 1 0
  run -0 rl round --sha "$A"                   # reviewed twice at one commit: still the first
  [ "$output" = "round=1 since=- holds=p1,p2" ]
  comment "<!-- waaagh:review $C fix-first -->" stranger NONE
  comment "> <!-- waaagh:review $C fix-first -->"
  run -0 rl round --sha "$B"
  [ "$output" = "round=2 since=$A holds=p1" ]
  comment "<!-- waaagh:review $B ship -->" me CONTRIBUTOR   # my own login, whatever the association says
  run -0 rl round --sha "$C"
  [ "$output" = "round=3 since=$B holds=p1" ]
}

@test "a second review of the same commit is a later round once the first one's status is posted" {
  review "$A" fix-first 0 1 0
  jq -n '[{context: "orchestrate/review", created_at: (1795200030 | todate)}, {context: "ci", created_at: (1795200031 | todate)}]' >"$FX/statuses.json"
  run -0 rl check --sha "$A" --state failure        # the review the status is for
  run -0 rl round --sha "$A"
  [ "$output" = "round=2 since=$A holds=p1" ]
  review "$A" fix-first 0 1 0                       # a repair answered a thread, and pushed nothing
  run -6 rl check --sha "$A" --state failure
  [[ "$output" == "refused: this is review 2 of #5"* ]]
}

@test "a first review holds for p1 or p2, never for p3 alone" {
  review "$A" fix-first 0 1 3
  run -0 rl check --sha "$A" --state failure
  review "$A" fix-first 0 0 3
  run -6 rl check --sha "$A" --state failure
  [[ "$output" == "refused: nothing in the review of aaaaaaaaa is a p1 or p2."* ]]
  review "$A" fix-first
  run -6 rl check --sha "$A" --state failure
  [[ "$output" == *"has no line <!-- waaagh:findings p1=N p2=N p3=N -->"*"review 1 of #5, which holds it for p1 or p2 only"* ]]
}

@test "a later review holds for p1 only, and a ship never carries one" {
  review "$A" fix-first 1 0 0
  review "$B" fix-first 0 4 1
  run -6 rl check --sha "$B" --state failure
  [[ "$output" == "refused: this is review 2 of #5, and from the second on only a p1 holds it."* ]]
  review "$B" fix-first 1 4 1
  run -0 rl check --sha "$B" --state failure
  review "$B" ship 1 0 0
  run -6 rl check --sha "$B" --state success
  review "$B" ship 0 4 1
  run -0 rl check --sha "$B" --state success
  review "$B" ship                             # no counts: a local review's ship
  run -0 rl check --sha "$B" --state success
  review "$B" rethink                          # the owner's to settle
  run -0 rl check --sha "$B" --state failure
}

@test "comments are read past page one; what can't be read allows a verdict and gives no round" {
  review "$A" fix-first 1 0 0
  for _ in {1..99}; do comment "chat"; done
  review "$B" fix-first 0 1 0
  run -6 rl check --sha "$B" --state failure
  touch "$FX/fail-2"
  run -0 rl check --sha "$B" --state failure
  [[ "$output" == *"could not all be read"* ]]
  run -3 rl round --sha "$B"
}

@test "the broker client sends no failure that the round refuses" {
  ab() { "$SCRIPTS/app-broker.sh" status --repo o/r --pr 5 --description "fix-first" "$@"; }
  review "$A" fix-first 1 0 0
  run -0 ab --sha "$A" --state failure
  [ -s "$FX/dispatched" ]; rm "$FX/dispatched"
  review "$B" fix-first 0 1 0
  run -6 ab --sha "$B" --state failure
  [[ "$output" == *"app-broker.sh: refused: this is review 2 of #5"* ]]
  [ ! -e "$FX/dispatched" ]
}

@test "file: one labelled issue per title, with its Fixes-PR line, and never a p1" {
  echo "src/a.rs:3 drops the last row of an empty page." >"$FX/body"
  f() { rl file --sha "$A" --body-file "$FX/body" "$@"; }
  run -0 f --priority p2 --title "Empty page drops a row"
  [ "$output" = "filed #31 pr=5 priority=p2" ]
  jq -e '.title == "Empty page drops a row" and .labels == ["priority:p2"]' "$FX/issue"
  jq -r .body "$FX/issue" | grep -x "Fixes-PR: o/r#5"
  jq -e '.body | contains("drops the last row")' "$FX/issue"
  jq -c '[. + {number: 31}]' "$FX/issue" >"$FX/issues.json"; rm "$FX/issue"
  run -0 f --priority p2 --title "Empty page drops a row"
  [ "$output" = "already filed #31 pr=5" ]
  [ ! -e "$FX/issue" ]
  run -0 f --priority p2 --title "Another"
  [ -e "$FX/issue" ]
  touch "$FX/post-fails"
  run -3 f --priority p2 --title "A third"
  run -2 f --priority p1 --title "x"
  run -2 f --priority p3 --title "x" --body-file "$FX/none"
}

@test "file: a text with a secret is not filed" {
  printf 'token ghp_%s\n' "$(printf 'aB3d%.0s' 1 2 3 4 5 6 7 8 9)" >"$FX/body"
  unset ORCHESTRATE_GH_API CLAUDE_CODE_REMOTE
  run -11 rl file --sha "$A" --priority p3 --title "Small things" --body-file "$FX/body"
  [ ! -e "$FX/issue" ]
}
