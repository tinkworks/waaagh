#!/usr/bin/env bats
# pr-merge.sh names the squash commit's message itself, from the pull request's title and description
# (#800), and reads gh's answer past the hint lines gh can print after it. merge-queue.sh merges
# through pr-merge.sh; its own test is in merge-queue.bats. Run: bats scripts/pr-merge-message.bats

setup() {
  load test_helper
  load selftest_helper
  load rest_stub
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  merge_fixture
  export ORCHESTRATE_AUTHOR=me ORCHESTRATE_READ_SLEEP=0 ORCHESTRATE_MERGE_FAKE_SLEEP=1
  unset ORCHESTRATE_DIRECT_MERGE ORCHESTRATE_MERGE_SENSITIVE ORCHESTRATE_GH_API
  HEAD=abcdef0123456789abcdef0123456789abcdef01
  OPS="$ORCHESTRATE_STATE_DIR/o__r/ops"
}

describe() { # TITLE BODY: the pull request's own text
  jq --arg t "$1" --arg b "$2" '. + {title: $t, body: $b}' "$FX/pr.json" >"$FX/pr.tmp" && mv "$FX/pr.tmp" "$FX/pr.json"
}
pm() { run "$SCRIPTS/pr-merge.sh" --repo o/r --pr 1 --head abcdef0 "$@"; }
body() { cat "$OPS"/merge-pr1-*.msg.body; }
# before_merge CODE: run CODE in the gh stub when it is asked to merge.
before_merge() {
  mv "$BATS_TEST_TMPDIR/bin/gh" "$BATS_TEST_TMPDIR/bin/gh-inner"
  { printf '#!/usr/bin/env bash\ncase "$*" in "pr merge"*)\n%s\n;; esac\n' "$1"
    printf 'exec "%s" "$@"\n' "$BATS_TEST_TMPDIR/bin/gh-inner"; } >"$BATS_TEST_TMPDIR/bin/gh"
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

@test "a squash merge passes the title with its number and the description, not the commits" {
  describe 'Fix `a` & $HOME' $'Closes #9\r\n\r\nWhy: `x` costs $5.\r\n'
  pm
  [ "$status" -eq 0 ]
  grep -qF -- "--squash --match-head-commit $HEAD --subject Fix \`a\` & \$HOME (#1) --body-file $OPS/merge-pr1-" "$FX/calls"
  [ "$(body)" = $'Closes #9\n\nWhy: `x` costs $5.' ]
}

@test "agents' co-author lines are dropped, a person's is kept, and a skip-CI phrase loses its brackets" {
  describe 'Docs [skip ci] (#1)' $'Text about [CI Skip].\n\nCo-Authored-By: Claude <noreply@anthropic.com>\nCo-authored-by: x[bot] <1+x[bot]@users.noreply.github.com>\nCo-authored-by: Ann <ann@example.com>\nskip-checks: true'
  pm
  [ "$status" -eq 0 ]
  grep -qF -- '--subject Docs skip ci (#1) --body-file ' "$FX/calls"
  [ "$(body)" = $'Text about CI Skip.\n\nCo-authored-by: Ann <ann@example.com>\nskip-checks true' ]
}

@test "an empty description still gives a message, so GitHub never falls back to the commits" {
  describe 'Title' ''
  pm
  [ "$status" -eq 0 ]
  [ "$(body)" = 'Pull request #1.' ]
}

@test "--merge and --rebase keep GitHub's own message" {
  describe 'Title' 'Text'
  pm --method merge
  [ "$status" -eq 0 ]
  grep -q "^pr merge 1 --repo o/r --merge --match-head-commit $HEAD$" "$FX/calls"
}

@test "rest: the PUT carries commit_title and the description as commit_message" {
  rest_wrap
  pr_row 1 me false false MERGEABLE "$OKC" | jq -c --arg h "$HEAD" '.headRefOid = $h | .state = "OPEN"
    | .title = "Title" | .body = "Text"' >"$FX/view-1.json"
  jq -s . "$FX/view-1.json" >"$FX/prs.json"
  touch "$FX/rest-mode"
  ORCHESTRATE_GH_API=rest pm
  [ "$status" -eq 0 ]
  grep -q "^api -X PUT repos/o/r/pulls/1/merge -f merge_method=squash -f sha=$HEAD -f commit_title=Title (#1) -F commit_message=@$OPS/merge-pr1-.*\.msg\.body$" "$FX/rest-calls"
  [ "$(body)" = Text ]
}

@test "a hint after gh's answer is not reported as the answer" {
  before_merge 'echo "GraphQL: Pull request is not mergeable"; echo "Hint: use --auto to merge later"; exit 1'
  pm
  [ "$status" -eq 5 ]
  [ "$output" = "merge failed: GraphQL: Pull request is not mergeable" ]
}

@test "a hint that names auto-merge does not make an unmerged PR queued" {
  before_merge 'echo "nothing done"; echo "tip: gh pr merge --auto enables auto-merge"; exit 0'
  pm
  [ "$status" -eq 5 ]
  [ "$output" = "merge failed: nothing done" ]
}

@test "no script takes the last line of a gh create or view" {
  run grep -nE 'gh (pr|issue) (create|view)[^#]*\| *tail' "$SCRIPTS"/*.sh
  [ "$status" -eq 1 ]
}
