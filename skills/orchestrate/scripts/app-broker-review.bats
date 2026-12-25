#!/usr/bin/env bats
# The review proof of the app-broker action (#675): op=status posts orchestrate/review only when a
# review of that commit, with the same verdict, is on the PR. The action's own request step runs here,
# with review-check.sh, against a fake gh. Run: bats app-broker-review.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ACTION="$(cd "$SCRIPTS/../../.." && pwd)/actions/app-broker"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX/bin"
  export FX PATH="$FX/bin:$PATH"
  SHA=0123456789abcdef0123456789abcdef01234567
  OLD=89abcdef0123456789abcdef0123456789abcdef
  awk '/^      run: \|/ { on = 1; next } on && /^    - name:/ { exit } on { sub(/^        /, ""); print }' \
    "$ACTION/action.yml" >"$FX/request.sh"
  cat >"$FX/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FX/calls"
case "$*" in
  "api repos/o/r/pulls/5") cat "$FX/pr.json" ;;
  "api --paginate repos/o/r/issues/5/comments?per_page=100")
    cat "$FX/comments.json"
    [[ ! -e "$FX/comments-fail" ]] || { echo "HTTP 502" >&2; exit 1; } ;;
  "api --paginate repos/o/r/pulls/5/files?per_page=100 --jq "*) echo src/a.sh ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$FX/bin/gh"
  jq -n --arg s "$SHA" '{state: "open", changed_files: 1, head: {sha: $s, repo: {full_name: "o/r"}}}' >"$FX/pr.json"
  echo '[]' >"$FX/comments.json"
  n=0
}
# comment LOGIN BODY: one more comment on the PR, a minute after the last. Each is its own page.
comment() {
  n=$((n + 1))
  jq -cn --arg l "$1" --arg b "$2" --argjson n "$n" \
    '[{id: $n, user: {login: $l}, created_at: "2026-12-01T00:0\($n):00Z", body: $b}]' >>"$FX/comments.json"
}
mark() { printf '<!-- waaagh:review %s %s -->' "$1" "$2"; }
# request STATE [OP]: the action's request step, called by the allowed login "owner".
request() {
  : >"$FX/out"
  run env GH_REPO=o/r ACTOR=owner OWNER=o OWNER_TYPE=Organization ALLOWED="owner, second" OP="${2:-status}" \
    PR=5 SHA="$SHA" STATE="$1" DESCRIPTION="" METHOD="" RUN="" FULL="" WORKFLOW="" REF="" DISPATCH_WORKFLOWS="" \
    ACTION_PATH="$ACTION" GITHUB_OUTPUT="$FX/out" RUNNER_TEMP="$FX" bash "$FX/request.sh"
}
allowed() { [ "$status" -eq 0 ] && grep -qx op=status "$FX/out" || { echo "refused: $output"; return 1; }; }
# The outputs are what the steps that mint the token and post read: a refusal writes none.
refused() { [ "$status" -eq 1 ] && [ ! -s "$FX/out" ] && [[ "$output" == *"$1"* ]] || { echo "not refused with '$1': $output"; return 1; }; }

@test "an allowed caller gets no status without a review of the head (#675)" {
  for st in success failure pending error; do
    request "$st"; refused "no review of $SHA on PR 5"
  done
  # A review of an earlier head, a short SHA, and prose about a review prove nothing.
  comment owner "ship"$'\n\n'"$(mark "$OLD" ship)"
  comment owner "$(mark "${SHA:0:9}" ship)"
  comment owner "ship at $SHA"
  request success; refused "no review of $SHA on PR 5"
}

@test "a review comment that names the head lets its own verdict through, and no other" {
  comment owner "Nothing blocking."$'\r\n\r\n'"$(mark "$SHA" ship)"$'\r\n'
  request success; allowed
  request failure; refused "says ship, not state failure"
  request pending; allowed
  # The newest review of the head counts, whichever way it changed.
  comment second "$(mark "$SHA" fix-first)"
  request success; refused "says fix-first, not state success"
  request failure; allowed
  comment Owner "$(mark "$SHA" rethink)"
  request failure; allowed
  request success; refused "says rethink, not state success"
  comment owner "$(mark "$SHA" ship)"
  # A later review of another commit does not hide this one.
  comment owner "$(mark "$OLD" fix-first)"
  request success; allowed
}

@test "only a broker caller's comment, with the line on its own, is proof" {
  comment stranger "$(mark "$SHA" ship)"
  comment own "$(mark "$SHA" ship)"
  comment "" "$(mark "$SHA" ship)"
  comment owner "> $(mark "$SHA" ship)"
  comment owner "write $(mark "$SHA" ship)"
  comment owner "$(mark "$SHA" shipped)"
  jq -cn '[{id: 90, user: null, created_at: "2026-12-01T01:00:00Z", body: null}]' >>"$FX/comments.json"
  request success; refused "no review of $SHA on PR 5"
  # Nor does a stranger's newer line overrule the review.
  comment owner "$(mark "$SHA" ship)"
  comment stranger "$(mark "$SHA" fix-first)"
  request success; allowed
}

@test "comments that cannot all be read are a refusal; a merge does not ask for them" {
  comment owner "$(mark "$SHA" ship)"
  touch "$FX/comments-fail"
  request success; refused "cannot read the comments of PR 5"
  rm "$FX/comments-fail"; echo '{"message": "odd"' >"$FX/comments.json"
  request success; refused "cannot parse the comments of PR 5"
  : >"$FX/calls"
  request "" merge
  [ "$status" -eq 0 ]
  [ "$(grep -c comments "$FX/calls" || true)" -eq 0 ]
}
