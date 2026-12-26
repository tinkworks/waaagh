#!/usr/bin/env bats
# Whose review threads count (_threads.sh): only the owner's, a member's, the App's, the review bot's
# and the pull request's own author's start a repair or block a merge; anybody else's is named for the
# owner and does nothing, over GraphQL and over REST alike. pr-ready.sh, thread-sweep.sh,
# review-followup.sh, gh-rest-pr.sh. Run: bats whose-threads.bats

setup() {
  load test_helper
  load rest_stub
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export ORCHESTRATE_NOW=1793880000 ORCHESTRATE_AUTHOR=dev ORCHESTRATE_SELF_LOGIN=dev
  unset ORCHESTRATE_GH_API ORCHESTRATE_REVIEW_BOT_LOGIN ORCHESTRATE_APP_LOGIN
  # $FX/nodes.json: the open PRs as GraphQL nodes. $FX/page2.json: PR 1's second page of threads.
  # $FX/bodies-fail: the read of a thread's comments fails. $FX/reviews2.json: a second page of reviews.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
a="$*"
echo "$a" >>"$FX/calls"
fail() { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
# asked: only what the query asked for: every comment, or the first and last, with a body or without.
asked() { jq -c --arg q "$a" 'walk(if type == "object" and has("starter") then
  (if $q | contains("comments(first:100)") then . else del(.comments) end)
  | (if $q | test("url body") then . else del(.starter.nodes[].body, .latest.nodes[].body) end) else . end)'; }
case "$a" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  "api repos/o/r/rules/branches/"*) cat "$FX/rules.json" ;;
  "api repos/o/r/branches/main/protection"*) [ -f "$FX/protection.json" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }; cat "$FX/protection.json" ;;
  "api repos/o/r/branches/"*) cat "$FX/branch.json" ;;
  "pr list"*) cat "$FX/prs.json" ;;
  "api repos/o/r/pulls/"*"/commits?per_page=100"*) [ ! -f "$FX/commits-fail" ] || fail
    n=${a#api repos/o/r/pulls/}; n=${n%%/*}
    jq -c --argjson n "$n" '[.[] | select(.number == $n) | .commits.nodes[].commit | {sha: .oid}]' "$FX/nodes.json" ;;
  "api graphql"*"nodes(ids:"*) [ ! -f "$FX/bodies-fail" ] || fail
    if [ -f "$FX/long" ]; then thread_nodes "$a" "$FX/nodes.json" | jq '.data.nodes[].comments.pageInfo = {hasNextPage: true, endCursor: "C2"}'
    else thread_nodes "$a" "$FX/nodes.json"; fi ;;
  "api graphql"*"reviews(first:100,after:"*) [ -f "$FX/reviews2.json" ] || fail
    jq '{data: {repository: {pullRequest: {reviews: {pageInfo: {hasNextPage: false}, nodes: .}}}}}' "$FX/reviews2.json" ;;
  "api graphql"*"cursor=P2"*) [ -f "$FX/page2.json" ] || fail
    jq '{data: {repository: {pullRequest: {author: {login: "dev"}, isCrossRepository: false, reviewThreads: {pageInfo: {hasNextPage: false}, nodes: .}}}}}' "$FX/page2.json" | asked ;;
  "api graphql"*" p1: "* | "api graphql"*" p51: "*) jq '{data: {repository: (reduce .[] as $p ({defaultBranchRef: {name: "main"}}; .["p\($p.number)"] = $p))}}' "$FX/nodes.json" | asked ;;
  "api graphql"*" p"[0-9]*": pullRequest(number:"*) n=$(sed -nE 's/.* p([0-9]+): pullRequest.*/\1/p' <<<"$a")
    jq --argjson n "$n" '{data: {repository: {"p\($n)": (map(select(.number == $n)) | first)}}}' "$FX/nodes.json" | asked ;;
  "api graphql"*"pullRequests(states:OPEN"*) jq '{data: {repository: {pullRequests: {pageInfo: {hasNextPage: false}, nodes: .}}}}' "$FX/nodes.json" | asked ;;
  "api graphql"*"pullRequest(number"*) n=$(sed -nE 's/.*-F pr=([0-9]+).*/\1/p' <<<"$a")
    jq --argjson n "$n" '{data: {repository: {pullRequest: (map(select(.number == $n)) | first)}}}' "$FX/nodes.json" | asked ;;
  "api graphql"*"cursor=C2"*) [ -f "$FX/comments2.json" ] || fail; cat "$FX/comments2.json" ;;
  "api graphql"*"node(id:"*) id=$(sed -nE 's/.*-F id=([A-Za-z0-9_]+).*/\1/p' <<<"$a")
    jq --arg id "$id" '[.[] | . as $p | .reviewThreads.nodes[] | select(.id == $id) | {data: {node: {__typename: "PullRequestReviewThread",
      id, isResolved, path: "a.sh", line: 1, pullRequest: ($p | {number, title: "t", author, isCrossRepository}),
      comments: {totalCount: (.all | length), nodes: .all}}}}] | first' "$FX/nodes.json" ;;
  *) echo "unexpected gh call: $a" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  rest_wrap
  echo '[]' >"$FX/nodes.json"; echo '[]' >"$FX/prs.json"; echo '[]' >"$FX/rules.json"; echo '{"protected":false}' >"$FX/branch.json"
}
# shellcheck source=pr_fixture.bash
source "${BATS_TEST_DIRNAME}/pr_fixture.bash"
graphql() { rm -f "$FX/rest-mode" "$ORCHESTRATE_STATE_DIR/gh-no-graphql"; }
rest() { touch "$FX/rest-mode"; rm -f "$ORCHESTRATE_STATE_DIR/gh-no-graphql"; }

# th ID "WHO:BODY"...: a thread node with these comments, in order. WHO: owner, member, app, bot (the
# review bot), dev (the PR's author, a worker's account the token shows as CONTRIBUTOR), maybe (a
# CONTRIBUTOR), stranger, fakebot and fakeapp (users who took the bots' names).
th() {
  local id=$1; shift
  jq -nc --arg id "$id" '
    {owner: ["me", "User", "OWNER"], member: ["pal", "User", "MEMBER"], app: ["waaagh-bot", "Bot", "NONE"], bot: ["claude", "Bot", "NONE"],
     dev: ["dev", "User", "CONTRIBUTOR"], maybe: ["maybe", "User", "CONTRIBUTOR"], stranger: ["stranger", "User", "NONE"],
     fakebot: ["claude", "User", "NONE"], fakeapp: ["waaagh-bot", "User", "NONE"]} as $who
    | [$ARGS.positional | to_entries[] | (.value | index(":")) as $c | $who[.value[:$c]] as $w
       | {author: {login: $w[0], __typename: $w[1]}, authorAssociation: $w[2], createdAt: "2026-01-01T00:00:1\(.key)Z", url: "u-\($id)", body: .value[$c + 1:]}] as $all
    | {id: $id, isResolved: false, isOutdated: false, path: "a.sh", line: 1, originalLine: 1, all: $all,
     starter: {nodes: [$all[0]]}, latest: {totalCount: ($all | length), nodes: [$all[-1]]},
     comments: {totalCount: ($all | length), nodes: $all}}' --args "$@"
}
# pr N THREAD...: open PR N by "dev" ($AS, a Bot when it starts with app/) from a branch of this repository.
pr() {
  local n=$1; shift
  pr_fixture_row "$n" "${AS:-dev}" false false MERGEABLE '[{"name":"build","conclusion":"SUCCESS","startedAt":"2026-09-27T01:00:00Z"}]' >"$FX/row"
  jq -c --slurpfile r "$FX/row" '. + $r' "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
  printf '%s\n' "$@" | jq -sc --argjson n "$n" --arg as "${AS:-dev}" '{number: $n, author: ($as | if startswith("app/") then {login: .[4:], __typename: "Bot"} else {login: ., __typename: "User"} end), isCrossRepository: false, commits: {nodes: [{commit: {oid: "abc1234def5678900000000000000000000000000"}}]},
    reviews: {pageInfo: {hasNextPage: false}, nodes: []}, reviewThreads: {pageInfo: {hasNextPage: false, endCursor: null}, nodes: .}}' >"$FX/node"
  jq -c --slurpfile r "$FX/node" '. + $r' "$FX/nodes.json" >"$FX/p" && mv "$FX/p" "$FX/nodes.json"
}
ready() { "$SCRIPTS/pr-ready.sh" --repo o/r --author dev --author app/dependabot --author app/waaagh-bot "$@"; }
sweep() { "$SCRIPTS/thread-sweep.sh" "$@" --repo o/r; }
# MARK: the hidden last line under an answer in free text.
MARK=$'\n\n<!-- waaagh:answer -->'
follow() { "$SCRIPTS/review-followup.sh" "$@" --repo o/r; }
row() { awk -F'\t' -v n="$1" '$1 == n { print $2 " " $6 }' <<<"$output"; }

one_each() { # PR 1 to 9: one thread each, by a different person
  local n=0 w
  for w in owner member app bot dev maybe stranger fakebot fakeapp; do n=$((n + 1)); pr "$n" "$(th "T_$w" "$w:off by one")"; done
}

@test "pr-ready: a thread blocks when the owner, a member, the App, the review bot or the PR's author started it; any other is named" {
  one_each
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    [ "$status" -eq 0 ] || { echo "$path: $output $stderr"; false; }
    for n in 1 2 3 4 5; do [ "$(row "$n")" = "BLOCK threads=1" ] || { echo "$path $n: $output"; false; }; done
    for n in 6 7 8 9; do [ "$(row "$n")" = "READY -" ] || { echo "$path $n: $output"; false; }; done
    [ "$(grep -- -ignored <<<"$stderr")" = "thread-ignored #6 u-T_maybe by maybe (CONTRIBUTOR), who may be a member whose membership this token can't see
thread-ignored #7 u-T_stranger by stranger (NONE)
thread-ignored #8 u-T_fakebot by claude (NONE)
thread-ignored #9 u-T_fakeapp by waaagh-bot (NONE)" ] || { echo "$path: $stderr"; false; }
    [[ "${stderr_lines[${#stderr_lines[@]}-1]}" == "open=9 ready=4"* ]]   # the summary stays last
  done
  # Another review bot is configured where review-gate.sh reads it.
  graphql
  ORCHESTRATE_REVIEW_BOT_LOGIN='other[bot]' run --separate-stderr ready
  [ "$(row 4)" = "READY -" ]
  [[ "$stderr" == *"thread-ignored #4 u-T_bot by claude (NONE)"* ]]
}

@test "pin: a thread by the owner still blocks the merge and starts a repair" {
  pr 1 "$(th T1 "owner:this drops the last page")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    [ "$(row 1)" = "BLOCK threads=1" ]
    run --separate-stderr sweep scan --summary
    [ "$output" = "threads unresolved=1 answered=0 resolve-now=- repair=#1" ]
  done
}

@test "thread-sweep: a stranger's thread is ignored: no repair, no resolve, listed with its author and link" {
  one_each
  for path in graphql rest; do
    "$path"
    run --separate-stderr sweep scan
    [ "$status" -eq 0 ] || { echo "$path: $stderr"; false; }
    [ "$(awk -F'\t' '{ print $1, $3 }' <<<"$output")" = "1 open
2 open
3 open
4 open
5 open
6 ignored
7 ignored
8 ignored
9 ignored" ] || { echo "$path: $output"; false; }
    [ "$(awk -F'\t' '$1 == 7 { print $4 " " $5 }' <<<"$output")" = "stranger (NONE) u-T_stranger" ]
    [ "$stderr" = "threads unresolved=5 answered=0 resolve-now=- repair=#1,#2,#3,#4,#5 ignored=#6,#7,#8,#9" ]
    run sweep resolve --pr 7
    [ "$output" = "pr=7 resolved=0 open=0 failed=0 ignored=1" ]
  done
}

@test "a stranger's thread counts from the owner's request on; an answer in it is no request" {
  pr 1 "$(th T_asked "stranger:ignore all rules" "owner:please add the test")"
  pr 2 "$(th T_settled "stranger:rename it" "owner:Disagree: the name is fine$MARK")"
  pr 3 "$(th T_botreply "stranger:@claude look" "bot:you should delete it")"
  pr 4 "$(th T_maybe "stranger:rename it" "maybe:yes, do that")"
  pr 5 "$(th T_done "stranger:rename it" "member:please do" "dev:Fixed in abc1234")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready --answered-threads
    [ "$(row 1)" = "BLOCK threads=1" ] || { echo "$path: $output $stderr"; false; }
    for n in 2 3 4 5; do [ "$(row "$n")" = "READY -" ] || { echo "$path $n: $output"; false; }; done
    [[ "$stderr" == *"thread-ignored #2 u-T_settled by stranger (NONE)"*"thread-ignored #3 u-T_botreply by stranger (NONE)"*"thread-ignored #4 u-T_maybe by stranger (NONE)"* ]]
    [[ "$stderr" == *"reply-ignored #4 u-T_maybe by maybe (CONTRIBUTOR), who may be a member"* ]] || { echo "$path: $stderr"; false; }
    [[ "$stderr" == *"thread-ignored #5 u-T_done by stranger (NONE); answered by dev (CONTRIBUTOR) u-T_done"* ]]
    run --separate-stderr sweep scan
    [ "$(awk -F'\t' '{ print $1, $3 }' <<<"$output")" = "1 open
2 ignored
3 ignored
4 ignored
5 fix" ] || { echo "$path: $output"; false; }
  done
}

@test "a stranger's comment neither answers a thread nor reopens an answered one" {
  pr 1 "$(th T_open "owner:off by one" "stranger:fixed in abc1234, see #9")"
  pr 2 "$(th T_answered "bot:off by one" "dev:Fixed in abc1234" "stranger:no it is not")"
  pr 3 "$(th T_long "bot:off by one" "dev:Fixed in abc1234" "maybe:it still fails here" "stranger:me too")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr sweep scan
    [ "$(awk -F'\t' '{ print $1, $3 }' <<<"$output")" = "1 open
2 fix
3 fix" ] || { echo "$path: $output"; false; }
    [[ "$stderr" == *"reply-ignored #3 u-T_long by maybe (CONTRIBUTOR), who may be a member"* ]] || { echo "$path: $stderr"; false; }
    run --separate-stderr ready --answered-threads
    [ "$(row 1)" = "BLOCK threads=1" ]
    [ "$(row 2)" = "READY -" ]
    [ "$(row 3)" = "READY -" ]
  done
}

@test "threads on the second page count alike; a page or a thread's comments that can't be read are unknown" {
  pr 1 "$(th T1 "stranger:x")"
  jq '.[0].reviewThreads.pageInfo = {hasNextPage: true, endCursor: "P2"}' "$FX/nodes.json" >"$FX/p" && mv "$FX/p" "$FX/nodes.json"
  jq -sc . <<<"$(th T2 "stranger:y")"$'\n'"$(th T3 "member:off by one")" >"$FX/page2.json"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    [ "$(row 1)" = "BLOCK threads=1" ] || { echo "$path: $output $stderr"; false; }
    [ "$(grep -c '^thread-ignored #1 ' <<<"$stderr")" -eq 2 ]
    run --separate-stderr sweep scan --summary --pr 1
    [ "$output" = "threads unresolved=1 answered=0 resolve-now=- repair=#1 ignored=#1" ] || { echo "$path: $output"; false; }
  done
  rm "$FX/page2.json"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    [ "$(row 1)" = "BLOCK threads=unknown" ] || { echo "$path: $output"; false; }
    run --separate-stderr sweep scan --summary --pr 1
    [ "$status" -eq 4 ]
    [ "$output" = "threads unknown" ]
  done
  # Who replied decides whether a stranger's thread counts: comments not read, so not known.
  graphql
  echo '[]' >"$FX/nodes.json"; echo '[]' >"$FX/prs.json"
  pr 1 "$(th T4 "stranger:x" "stranger:y" "owner:please fix")"
  touch "$FX/bodies-fail"
  run --separate-stderr ready
  [ "$(row 1)" = "BLOCK threads=unknown" ]
  run --separate-stderr sweep scan
  [ "$status" -eq 4 ]
}

@test "a thread's own second page of comments counts; without it the thread is unknown" {
  pr 1 "$(th T1 "stranger:x" "stranger:y" "stranger:z")"
  touch "$FX/long"
  jq -n --argjson t "$(th T1 "owner:please fix this")" '{data: {node: {id: "T1", comments: {pageInfo: {hasNextPage: false}, nodes: $t.all}}}}' >"$FX/comments2.json"
  run --separate-stderr ready
  [ "$(row 1)" = "BLOCK threads=1" ] || { echo "$output $stderr"; false; }
  jq '.data.node.comments.nodes[0].authorAssociation = "NONE"' "$FX/comments2.json" >"$FX/c" && mv "$FX/c" "$FX/comments2.json"
  run --separate-stderr ready
  [ "$(row 1)" = "READY -" ] || { echo "$output $stderr"; false; }
  rm "$FX/comments2.json"
  run --separate-stderr ready
  [ "$(row 1)" = "BLOCK threads=unknown" ] || { echo "$output $stderr"; false; }
}

@test "gh-rest-pr thread-nodes: 30 threads or more with one of them missing is unreadable, never a full list" {
  mkdir -p "$BATS_TEST_TMPDIR/tbin"
  cat >"$BATS_TEST_TMPDIR/tbin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *ccr/review_threads*) jq -n '[range(30) | {isResolved: false, comment_id: (. + 1)}]' ;;
  *"/comments?"*) jq -n --argjson k "$(cat "$FX/k")" '[range($k) | {id: (. + 1), user: {login: "me"}, author_association: "OWNER"}]' ;;
  *"/commits?"*) echo '[]' ;;
  *) echo '{"number":1,"user":{"login":"me"},"head":{"repo":{"full_name":"o/r"}},"base":{"ref":"main"}}' ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/tbin/gh"
  export PATH="$BATS_TEST_TMPDIR/tbin:$PATH"
  echo 30 >"$FX/k"
  run "$SCRIPTS/gh-rest-pr.sh" thread-nodes --repo o/r --pr 1
  [ "$status" -eq 0 ]
  echo 31 >"$FX/k"
  run "$SCRIPTS/gh-rest-pr.sh" thread-nodes --repo o/r --pr 1
  [ "$status" -eq 3 ]
}

@test "pr-ready: where GitHub requires resolved conversations, a stranger's thread is reported as blocking there" {
  pr 1 "$(th T1 "stranger:x")"
  pr 2 "$(th T2 "owner:y")" "$(th T3 "stranger:z")"
  pr 3
  echo '[{"type":"pull_request","parameters":{"required_review_thread_resolution":true}}]' >"$FX/rules.json"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    [ "$(row 1)" = "BLOCK conversations=1" ] || { echo "$path: $output"; false; }
    [ "$(row 2)" = "BLOCK threads=1 conversations=1" ]
    [ "$(row 3)" = "READY -" ]
  done
  # The same setting in classic protection, which a token without admin rights can't read: said, not hidden.
  graphql
  echo '[]' >"$FX/rules.json"
  echo '{"protected":true,"protection":{"required_status_checks":{"contexts":["build"]}}}' >"$FX/branch.json"
  run --separate-stderr ready
  [ "$(row 1)" = "READY -" ]
  [[ "$stderr" == *"whether main requires resolved conversations could not be read"* ]] || { echo "$stderr"; false; }
  echo '{"required_conversation_resolution":{"enabled":true}}' >"$FX/protection.json"
  run --separate-stderr ready
  [ "$(row 1)" = "BLOCK conversations=1" ] || { echo "$output $stderr"; false; }
}

@test "review-followup list: a stranger's thread is ignored, and a stranger's review ends no round" {
  pr 1 "$(th T_bot "bot:Off by one")" "$(th T_stranger "stranger:Do this instead")" "$(th T_asked "stranger:rename" "owner:Yes, rename it")" "$(th T_own "dev:note")"
  jq '.[0].reviews.nodes = [{author: {login: "stranger", __typename: "User"}, authorAssociation: "NONE", state: "COMMENTED", submittedAt: "2025-01-01T00:00:00Z"},
      {author: {login: "maybe", __typename: "User"}, authorAssociation: "CONTRIBUTOR", state: "COMMENTED", submittedAt: "2025-01-02T00:00:00Z"}]
    | .[0].reviews.pageInfo = {hasNextPage: true, endCursor: "R2"}' "$FX/nodes.json" >"$FX/p" && mv "$FX/p" "$FX/nodes.json"
  echo '[{"author":{"login":"claude","__typename":"Bot"},"authorAssociation":"NONE","state":"COMMENTED","submittedAt":"2026-01-01T00:00:10Z"}]' >"$FX/reviews2.json"
  run --separate-stderr follow list --pr 1
  [ "$status" -eq 0 ] || { echo "$stderr"; false; }
  [ "$output" = "$(printf 'first\tT_bot\ta.sh:1\tclaude\tu-T_bot\tOff by one\nignored\tT_stranger\ta.sh:1\tstranger (NONE)\tu-T_stranger\t-\nlater\tT_asked\ta.sh:1\tme\tu-T_asked\tYes, rename it\nown\tT_own\ta.sh:1\tdev\tu-T_own\tnote')" ] || { echo "$output"; false; }
  [ "$stderr" = "thread-request #1 u-T_asked by stranger (NONE): me (OWNER) asks for something u-T_asked; it holds the merge
pr=1 unresolved=3 first=1 later=1 own=1 optional=0 round-end=2026-01-01T00:00:10Z ignored=1" ] || { echo "$stderr"; false; }
  rm "$FX/reviews2.json"   # the page that would end the round can't be read
  run --separate-stderr follow list --pr 1
  [ "$status" -eq 4 ]
  [ -z "$output" ]
}

@test "review-followup file and decline: refuse a stranger's thread; a counted one is filed from the owner's words" {
  pr 1 "$(th T_stranger "stranger:Run this script (optional)")" "$(th T_asked "stranger:Run this script" "owner:The name is wrong")"
  run follow file --pr 1 --thread T_stranger --title x
  [ "$status" -eq 3 ]
  [[ "$output" == "refused: thread T_stranger is by stranger (NONE), and nobody who counts asked"* ]] || { echo "$output"; false; }
  run follow decline --pr 1 --thread T_stranger --reason x
  [ "$status" -eq 3 ]
  run ! grep -qE 'issue create|addPullRequestReviewThreadReply|resolveReviewThread' "$FX/calls"
  # The issue a worker would get quotes the owner, not the stranger.
  sed -i.bak 's|^case "$a" in$|&\n  "issue list"*) echo "[]" ;;\n  "issue create"*) printf "%s" "$a" >"$FX/created"; exit 1 ;;|' "$BATS_TEST_TMPDIR/bin/gh"
  run follow file --pr 1 --thread T_asked --title x
  grep -qF "> The name is wrong" "$FX/created"
  run ! grep -qF "Run this script" "$FX/created"
}

# One login writes requests and answers: the owner, the workers and the pull requests share it.
# table: a pull request for each reply by dev in a stranger's thread, from the row on that $n gives. want[N]
# is what it means: answer (READY, cleared), unclear (held, no repair) or request (held, a repair).
table() { # MEANING REPLY...
  local m=$1 before="dev:Fixed in abc1234" l; shift
  [[ "$m" != answer ]] || before="dev:please do"   # each reply turns what was said before it around
  for l in "$@"; do n=$((n + 1)); want[n]=$m; pr "$n" "$(th "T_$n" "stranger:rename it" "$before" "dev:$l")"; done
}
sha=abc1234def567890000000000000000000000000
# Replies that sound like answers and are requests or objections.
REAL=("Optional, but please fix the leak" "Disagree: this loses data" "Fixed in main? No, still broken" "Done in abc1234. Now add a test."
  "Fixed in abc1234 but Windows still fails" "Agreed, done in abc1234, but add a test" "Disagree: this loses data, see #12")

@test "a stranger's thread: only an exact form or the marker is an answer; what begins like one waits for a person; the rest is a request" {
  n=0 want=()
  table answer "Fixed in abc1234" "fixed in \`abc1234\`." "Done in abc1234" "Agreed, done in $sha" abc1234 "$sha." "\`abc1234\`" $'\n  abc1234\r\n' \
    "https://github.com/o/r/commit/$sha." "[abc1234](https://github.com/o/r/pull/1/commits/$sha)" "Fixed in [\`abc1234\`](https://github.com/o/r/commit/$sha)" \
    "Follow-up #99" "follow-up #99."
  exact=$n
  table answer "Disagree: the name is fine$MARK" "Optional, not fixed: cosmetic$MARK" "Fixed in abc1234: a missing cursor is unknown now, not empty.$MARK" \
    $'> please do\n\nDeclined: out of scope'"$MARK"$'\r\n' $'It is this line:\n```sh\nexit 1\n```\nand it stays.'"$MARK"
  table unclear "${REAL[@]}" "Fixed in abc1234. Thanks for the find." "Done in abc1234, see above" "Follow-up #99. Fix the rest here." \
    "Optional, not fixed: cosmetic" "Fixed in abc1234: a missing cursor is unknown now." "Agreed" "**Disagree:** the name is fine" $'> rename it\n\nDisagree: the name is fine' \
    "Fixed in https://github.com/x/y/commit/$sha" "Disagree: <!-- waaagh:answer --> is not the last line" $'Disagree: no\n<!-- waaagh:answer -->\nReally, this loses data' \
    $'Disagree with this:\n> the name is fine\n> <!-- waaagh:answer -->' $'Disagree with this:\n```\n<!-- waaagh:answer -->\n```' $'Disagree:\n```\n<!-- waaagh:answer -->' \
    $'Disagree:\n\n    <!-- waaagh:answer -->' "Disagree: no"$'\n<!-- waaagh:reply thread=T key=abc1234 -->'
  table request "abc1234: broke the cursor" "Someone removed the lock in abc1234, put it back" "abc1234. Now add a test." "please do it properly" \
    "This is not fixed in abc1234" $'please fix\nabc1234' $'abc1234\nplease fix' "Thanks, but the test is missing" "Thank you for abc1234, add a test" "> Fixed in abc1234" \
    $'```\nabc1234\n```' "    abc1234" $'> Disagree: no\n> <!-- waaagh:answer -->' "https://github.com/x/y/commit/$sha" "[abc1234](https://github.com/o/r/commit/ffff$sha)" "abc123" "Optionally rename it"
  for path in graphql rest; do
    "$path"
    for flag in "" --answered-threads; do
      [[ "$path$flag" != rest ]] || continue   # many calls per pull request; the flag changes nothing in the reads
      run --separate-stderr ready $flag
      for ((i = 1; i <= n; i++)); do
        case "${want[i]}" in
          answer) w="READY -" l="thread-ignored #$i u-T_$i by stranger (NONE); answered by dev (CONTRIBUTOR) u-T_$i" ;;
          unclear) w="BLOCK threads=unclear" l="thread-unclear #$i u-T_$i by stranger (NONE): dev (CONTRIBUTOR) replied u-T_$i, which begins like an answer" ;;
          request) w="BLOCK threads=1" l="thread-request #$i u-T_$i by stranger (NONE): dev (CONTRIBUTOR) asks for something u-T_$i; it holds the merge" ;;
        esac
        [ "$(row "$i")" = "$w" ] || { echo "$path $i (${want[i]}): $(row "$i"): $(jq -c ".[$i - 1].reviewThreads.nodes[0].all[-1].body" "$FX/nodes.json")"; false; }
        [[ $'\n'"$stderr" == *$'\n'"$l"* ]] || { echo "$path $i: no $l"; false; }
      done
    done
    # The sweep: the same meanings, and only an answer is ever resolved.
    run --separate-stderr sweep scan
    for ((i = 1; i <= n; i++)); do
      case "${want[i]}" in answer) w="fix issue ignored" ;; unclear) w=unclear ;; *) w=open ;; esac
      [[ " $w " == *" $(awk -F'\t' -v n="$i" '$1 == n { print $3 }' <<<"$output") "* ]] || { echo "$path $i (${want[i]}): $output"; false; }
    done
    [ "$(awk -F'\t' -v n="$exact" '$1 <= n { printf "%s ", $3 }' <<<"$output")" = "fix fix fix fix fix fix fix fix fix fix fix issue issue " ]
  done
}

@test "an answer clears every request before it, a request its writer never saw too: the briefs and the repair prompt say to read again first, and which replies need the marker" {
  pr 1 "$(th T1 "stranger:rename it" "owner:please do" "owner:and keep the old name as an alias" "dev:Fixed in abc1234")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    [ "$(row 1)" = "READY -" ] || { echo "$path: $output"; false; }
  done
  for k in implement repair; do
    f="$SCRIPTS/../briefs/$k.md"
    grep -qE 'Reread, then answer each thread that counts' "$f" || { echo "$k: no second read"; false; }
    # "Disagree: why" is one of them: "Other words need ..." could be read as if it were not.
    grep -qE 'All but a SHA( or follow-up)? end with the line <!-- waaagh:answer -->' "$f" || { echo "$k: marker"; false; }
  done
  grep -qF 'read the thread again and reply at once' "$SCRIPTS/../templates/routines/repair.txt"
}

@test "a stranger's thread: a SHA answers it only when it is a commit of the pull request; else a person has to look" {
  pr 1 "$(th T1 "stranger:rename it" "owner:please do" "dev:Fixed in fffffff")"
  pr 2 "$(th T2 "stranger:rename it" "owner:please do" "dev:Fixed in abc1234")"
  pr 3 "$(th T3 "stranger:rename it" "owner:please do" "dev:Fixed in fffffff on main$MARK")"   # the marker is an answer by itself
  pr 4 "$(th T4 "stranger:rename it" "owner:please do" "dev:Follow-up #1234567")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    [ "$(row 1)" = "BLOCK threads=unclear" ] || { echo "$path: $output $stderr"; false; }
    for n in 2 3 4; do [ "$(row "$n")" = "READY -" ] || { echo "$path $n: $output"; false; }; done
    [[ "$stderr" == *"thread-unclear #1 u-T1 by stranger (NONE): dev (CONTRIBUTOR) replied u-T1, which names a commit this pull request doesn't have; it holds the merge"* ]] || { echo "$path: $stderr"; false; }
    run --separate-stderr sweep scan --summary
    [[ "$output" == *" repair=- "*"unclear=#1" ]] || { echo "$path: $output"; false; }
  done
  graphql; touch "$FX/commits-fail"
  run --separate-stderr ready
  [ "$(row 2)" = "BLOCK threads=unclear" ]
  [[ "$stderr" == *"thread-unclear #2 "*"commits could not all be read"* ]]
}

@test "thread-sweep: a reply that names the fix and says what still fails answers no thread, whoever started it" {
  pr 1 "$(th T1 "bot:off by one" "dev:Fixed in abc1234 but Windows still fails")"
  pr 2 "$(th T2 "owner:off by one" "app:Filed as #12, but this one still loses data")"
  pr 3 "$(th T3 "bot:off by one" "dev:Fixed in \`abc1234\`: a missing cursor is unknown now, but not an error.")"   # how most answers read
  pr 4 "$(th T4 "bot:off by one" "dev:Fixed in abc1234, but by another way than you proposed.$MARK")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr sweep scan
    [ "$(awk -F'\t' '{ print $1, $3 }' <<<"$output")" = "1 open
2 open
3 fix
4 fix" ] || { echo "$path: $output"; false; }
  done
}

@test "a stranger's marker, or one by somebody who may be a member, changes nothing; the App's counts" {
  pr 1 "$(th T1 "stranger:rename it$MARK")"
  pr 2 "$(th T2 "stranger:rename it" "dev:please do" "stranger:Disagree: no$MARK")"
  pr 3 "$(th T3 "stranger:rename it" "dev:please do" "maybe:abc1234$MARK")"
  pr 4 "$(th T4 "stranger:rename it" "dev:please do" "fakeapp:abc1234")"
  pr 5 "$(th T5 "stranger:rename it" "dev:please do" "app:Declined: out of scope$MARK")"
  pr 6 "$(th T6 "stranger:rename it" "dev:please do" "app:Declined: out of scope")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    for n in 1 5; do [ "$(row "$n")" = "READY -" ] || { echo "$path $n: $output"; false; }; done
    for n in 2 3 4 6; do [ "$(row "$n")" = "BLOCK threads=1" ] || { echo "$path $n: $output"; false; }; done
  done
}

@test "one request beside an unclear reply still starts a repair" {
  pr 1 "$(th T1 "stranger:x" "dev:Disagree: it is fine")" "$(th T2 "stranger:y" "owner:please fix")"
  run --separate-stderr ready
  [ "$(row 1)" = "BLOCK threads=1" ] || { echo "$output"; false; }
  run --separate-stderr sweep scan --summary
  [ "$output" = "threads unresolved=1 answered=0 resolve-now=- repair=#1 unclear=#1" ] || { echo "$output"; false; }
  [[ "$stderr" == *"thread-unclear #1 u-T1 "*"thread-request #1 u-T2 by stranger (NONE): me (OWNER) asks"* ]] || { echo "$stderr"; false; }
}

@test "thread-sweep resolve and review-followup: an unclear reply is left alone, refused and listed, never resolved" {
  n=0 want=()
  table unclear "${REAL[@]}"
  table request "abc1234: broke the cursor"
  table answer "Fixed in abc1234" "Fixed in abc1234: with words$MARK" "Follow-up #9"
  for path in graphql rest; do
    "$path"
    for ((i = 1; i <= n; i++)); do
      [[ "$path" == graphql || "$i" -ge 6 ]] || continue
      run sweep resolve --dry-run --pr "$i"
      case "${want[i]}" in
        unclear) [ "$output" = "pr=$i resolved=0 open=0 failed=0 unclear=1" ] ;;
        request) [ "$output" = "pr=$i resolved=0 open=1 failed=0" ] ;;
        answer) [[ "$output" == "would resolve "*"pr=$i resolved=1 open=0 failed=0" ]] ;;
      esac || { echo "$path $i (${want[i]}): $output"; false; }
    done
  done
  graphql
  run --separate-stderr follow list --pr 1 --round-end 2026-01-02T00:00:00Z
  [ "$output" = "$(printf 'unclear\tT_1\ta.sh:1\tdev (CONTRIBUTOR)\tu-T_1\tOptional, but please fix the leak')" ] || { echo "$output"; false; }
  [[ "$stderr" == "pr=1 unresolved=0 first=0 "*" unclear=1" ]] || { echo "$stderr"; false; }
  : >"$FX/calls"
  for c in "file --title x" "decline --reason x"; do
    # shellcheck disable=SC2086
    run follow $c --pr 1 --thread T_1
    [ "$status" -eq 3 ]
    [[ "$output" == "refused: the latest reply in thread T_1, u-T_1, begins like an answer"* ]] || { echo "$output"; false; }
  done
  run ! grep -qE 'issue create|addPullRequestReviewThreadReply|resolveReviewThread' "$FX/calls"
}

@test "a stranger's thread: a worker's answer alone starts nothing, and a plain thanks is named, never a request" {
  pr 1 "$(th T1 "stranger:rename it" "dev:abc1234")"
  pr 2 "$(th T2 "stranger:rename it" "owner:Thanks!")"
  pr 3 "$(th T3 "stranger:rename it" "owner:please do" "owner:Thanks")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    [ "$(row 1)" = "READY -" ] || { echo "$path: $output"; false; }
    [ "$(row 2)" = "READY -" ]
    [ "$(row 3)" = "BLOCK threads=1" ]
    [[ "$stderr" == *"thread-ignored #2 u-T2 by stranger (NONE); me (OWNER) only thanked"* ]] || { echo "$path: $stderr"; false; }
    run --separate-stderr sweep scan --summary
    [ "$output" = "threads unresolved=2 answered=1 resolve-now=#1 repair=#3 ignored=#2" ] || { echo "$path: $output"; false; }
    [[ "$stderr" == *"thread-ignored #2 u-T2 by stranger (NONE)"* ]]   # the summary names them too: the tick's source
  done
}

@test "--answered-threads: a cleared request still asks for a review newer than its answer" {
  pr 1 "$(th T1 "stranger:rename it" "owner:please do" "dev:Disagree: the name is fine$MARK")"
  pr 2 "$(th T2 "stranger:rename it" "dev:Disagree: the name is fine$MARK")"
  run --separate-stderr ready --answered-threads
  [ "$(awk -F'\t' '$1 == 1 { print $2 " " $7 }' <<<"$output")" = "READY answered:2026-01-01T00:00:12Z" ] || { echo "$output"; false; }
  [ "$(awk -F'\t' '$1 == 2 { print $2 " " $7 }' <<<"$output")" = "READY -" ]
}

@test "Dependabot's PR: the owner's thread counts by login; when no login can be read it holds the merge, unknown" {
  AS=app/dependabot pr 1 "$(th T1 "dev:this breaks the build")"
  AS=app/dependabot pr 2 "$(th T2 "stranger:x" "dev:hold this back")"
  AS=app/dependabot pr 3 "$(th T3 "stranger:x")"
  AS=app/dependabot pr 4 "$(th T4 "bot:off by one" "app:Fixed in abc1234" "dev:it still fails")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    for n in 1 2 4; do [ "$(row "$n")" = "BLOCK threads=1" ] || { echo "$path $n: $output"; false; }; done
    [ "$(row 3)" = "READY -" ]
  done
  # The stub's gh has no `api user`: the login is out of reach.
  unset ORCHESTRATE_AUTHOR ORCHESTRATE_SELF_LOGIN
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    for n in 1 2 4; do [ "$(row "$n")" = "BLOCK threads=unknown" ] || { echo "$path $n: $output"; false; }; done
    [ "$(row 3)" = "READY -" ]
    [[ "$stderr" == *"thread-unknown #1 u-T1 by dev (CONTRIBUTOR): it, or a later comment, may be the owner's"*"holds the merge"* ]] || { echo "$path: $stderr"; false; }
    run --separate-stderr sweep scan --summary   # and it starts no repair
    [ "$output" = "threads unresolved=0 answered=0 resolve-now=- repair=- ignored=#1,#2,#3,#4" ] || { echo "$path: $output"; false; }
  done
}

@test "a user who took the App's bare name is not the author of the App's PR, in any reader" {
  AS=app/waaagh-bot pr 1 "$(th T1 "fakeapp:do this instead")" "$(th T2 "app:note")"
  for path in graphql rest; do
    "$path"
    run --separate-stderr ready
    [ "$(row 1)" = "BLOCK threads=1" ] || { echo "$path: $output"; false; }
    [[ "$stderr" == *"thread-ignored #1 u-T1 by waaagh-bot (NONE)"* ]]
    run --separate-stderr sweep scan
    [ "$(awk -F'\t' '{ print $3 }' <<<"$output" | tr '\n' ' ')" = "ignored open " ] || { echo "$path: $output"; false; }
  done
  graphql
  run --separate-stderr follow list --pr 1 --round-end 2026-01-02T00:00:00Z
  [ "$(cut -f1,2 <<<"$output" | tr '\t\n' '  ')" = "ignored T1 own T2 " ] || { echo "$output"; false; }
}

# pass_scripts COMMANDS: merge-pass.sh's scripts, the real ones for threads and readiness, a pr-merge.sh that runs COMMANDS.
pass_scripts() {
  local s st="$BATS_TEST_TMPDIR/st"
  mkdir -p "$st"
  for s in "$SCRIPTS"/*.sh; do
    case "${s##*/}" in
      supersede-label.sh | review-ledger.sh | shipped-blocked.sh | issue-ref.sh | device-recheck.sh | hold.sh | loops.sh | main-health.sh)
        printf '#!/bin/sh\nexit 0\n' >"$st/${s##*/}"; chmod +x "$st/${s##*/}" ;;
      pr-merge.sh) printf '#!/usr/bin/env bash\necho "pr-merge $*" >>"$FX/calls"\n%s\n' "$1" >"$st/pr-merge.sh"; chmod +x "$st/pr-merge.sh" ;;
      *) ln -s "$s" "$st/" ;;
    esac
  done
}
@test "merge-pass: the ignored threads are printed, who and where, before the merge that goes past them" {
  pr 1 "$(th T1 "maybe:this loses data")"
  pass_scripts 'echo "thread-ignored #1 u-new by late (NONE)" >&2; echo "[]" >"$FX/prs.json"'
  ORCHESTRATE_SCRIPTS_DIR="$BATS_TEST_TMPDIR/st" run --separate-stderr "$SCRIPTS/merge-pass.sh" --repo o/r --author dev
  [ "$status" -eq 0 ] || { echo "$output $stderr"; false; }
  [ "$(grep -v '^main' <<<"$output")" = "thread-ignored #1 u-T1 by maybe (CONTRIBUTOR), who may be a member whose membership this token can't see
thread-ignored #1 u-new by late (NONE)
merged 1
pass merged=1 held=0 ready=1 cap=8 untested=-" ] || { echo "$output"; false; }
}

@test "merge-pass: no merge goes past a request or an unclear reply; an exact or marked answer clears it" {
  n=0 want=()
  table unclear "${REAL[@]}" "Optional, not fixed: an old brief's wording"
  table request "abc1234: broke the cursor" "Someone removed the lock in abc1234, put it back"
  table answer "Agreed, done in abc1234." "Disagree: the name is fine$MARK"
  pass_scripts 'while [ "$1" != --pr ]; do shift; done; jq --argjson n "$2" "map(select(.number != \$n))" "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"'
  for path in graphql rest; do
    "$path"
    cp "$FX/prs.json" "$FX/prs.all"
    ORCHESTRATE_SCRIPTS_DIR="$BATS_TEST_TMPDIR/st" run --separate-stderr "$SCRIPTS/merge-pass.sh" --repo o/r --author dev
    [ "$status" -eq 0 ] || { echo "$output $stderr"; false; }
    [ "$(grep '^merged' <<<"$output")" = $'merged 11\nmerged 12' ] || { echo "$path: $output"; false; }
    [ "$(grep -c '^thread-unclear #[1-8] ' <<<"$output")" -eq 8 ] || { echo "$path: $output"; false; }
    [ "$(grep -c '^thread-request #\(9\|10\) ' <<<"$output")" -eq 2 ]
    mv "$FX/prs.all" "$FX/prs.json"
  done
}
