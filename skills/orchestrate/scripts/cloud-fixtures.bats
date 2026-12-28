#!/usr/bin/env bats
# The device-to-cloud handoff (#89): cloud-dispatch.sh fixtures / payload refuse a cloud-ready
# issue whose captured fixtures stay on the local host, and the brief names the fixtures exactly.
# gh is stubbed: issue, comments and timeline JSON come from $FX. Run: bats cloud-fixtures.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$FX"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
f=""
case "$*" in
  "api repos/o/r/issues/"*"/comments?per_page=100"*) f=comments ;;
  "api repos/o/r/issues/"*"/timeline?per_page=100"*) f=timeline ;;
  "api repos/o/r/issues/"*) f=issue ;;
  "api repos/o/r/pulls/"*) f=pull-${2##*/} ;;
  "api repos/o/r/commits/"*) f=commit-${2##*/} ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
case "$2" in *"&page="*) f=$f-p${2##*&page=} ;; esac   # page 2: comments-p2.json
[ -f "$FX/$f.json" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
cat "$FX/$f.json"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  own_issues
  export ORCHESTRATE_NOW=1790510400 GH_READ_JITTER=0
  ST="$ORCHESTRATE_STATE_DIR/o__r"
  echo '[]' >"$FX/comments.json"
  echo '[]' >"$FX/timeline.json"
}
cd_() { "$SCRIPTS/cloud-dispatch.sh" "$@" --repo o/r --no-blocker-check; }   # blockers: cloud-blockers.bats
issue() { # issue BODY [LABEL [ASSOCIATION]]
  jq -n --arg b "$1" --arg l "${2:-}" --arg a "${3:-MEMBER}" '{number: 7, html_url: "https://github.com/o/r/issues/7", body: $b, author_association: $a, user: {login: (if $a == "MEMBER" then "o" else "pal" end)},
    labels: (if $l == "" then [] else [{name: $l}] end)}' >"$FX/issue.json"
}
comment() { # comment ID BODY [ASSOCIATION] (appended)
  jq --arg id "$1" --arg b "$2" --arg a "${3:-MEMBER}" '. + [{id: ($id | tonumber), body: $b, author_association: $a, user: {login: "pal"},
    html_url: ("https://github.com/o/r/issues/7#issuecomment-" + $id)}]' "$FX/comments.json" >"$FX/c.tmp"
  mv "$FX/c.tmp" "$FX/comments.json"
}
# linked NUMBER STATE MERGED_AT ASSOCIATION [REPO [TITLE]]: the timeline, one cross-referencing PR
linked() {
  jq -n --argjson n "$1" --arg s "$2" --arg m "$3" --arg a "$4" --arg r "${5:-o/r}" --arg t "${6:-Fixtures}" '[{event: "cross-referenced", source: {issue: {
    number: $n, html_url: "https://github.com/\($r)/pull/\($n)", title: $t, state: $s, author_association: $a, user: {login: "pal"},
    repository: {full_name: $r}, pull_request: {merged_at: (if $m == "" then null else $m end)}}}}]' >"$FX/timeline.json"
}
# merged_as NUMBER SHA MESSAGE [BASE] FILES...: what GitHub keeps of a merged PR: its merge commit
merged_as() {
  jq -n --arg s "$2" --arg b "$4" '{merged: true, merge_commit_sha: $s, base: {ref: $b, repo: {default_branch: "main"}}}' >"$FX/pull-$1.json"
  jq -n --arg m "$3" '{commit: {message: $m}, files: [$ARGS.positional[] | {filename: ., status: "added"}]}' --args "${@:5}" >"$FX/commit-$2.json"
}
has() { grep -qF -- "$2" "$1" || { echo "missing in ${1#"$ROOT"/}: $2"; return 1; }; }

@test "an issue that never mentions fixtures needs none, and the timeline is not read" {
  issue "Rename the flag --foo to --bar in the CLI."
  run cd_ fixtures --issue 7
  [ "$status" -eq 0 ]
  [ "$output" = "fixtures none" ]
  ! grep -q timeline "$FX/calls"
}

@test "captured fixtures behind only a local path and an excerpt are refused (exit 5)" {
  issue 'Parse the Smart Stack XCUI dump. Excerpt: `<Other id="x">`. Full captured dumps in ~/.claude/orchestrate/o__r/evidence-l16833c/dump.txt'
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  [[ "$output" == *"#7 needs captured fixtures but none travel with it"* ]]
  [[ "$output" == *"only a local path: ~/.claude/orchestrate/o__r/evidence-l16833c/dump.txt"* ]]
  [[ "$output" == *"Route it back to the lane"* ]]
}

@test "a <details> fixtures comment satisfies the check and is named by URL" {
  issue "Parser for the captured XCUI dumps; fixtures in the comments."
  comment 11 "Looks good."
  comment 12 $'Fixtures for #7:\n<details><summary>fixtures/stack.xml</summary>\n\n```xml\n<a/>\n```\n</details>'
  run cd_ fixtures --issue 7
  [ "$status" -eq 0 ]
  [ "$output" = "fixtures https://github.com/o/r/issues/7#issuecomment-12" ]
  ! grep -q timeline "$FX/calls"
}

@test "a <details> block in the body itself counts" {
  issue $'Captured on watchOS 11:\n<details><summary>fixtures/a.txt</summary>\n\nraw\n</details>'
  run cd_ fixtures --issue 7
  [ "$output" = "fixtures https://github.com/o/r/issues/7" ]
}

@test "a linked open or merged fixtures-only PR counts; a closed unmerged one does not" {
  issue "Parser for the captured dumps."
  jq -n '[{event: "cross-referenced", source: {issue: {html_url: "https://github.com/o/r/pull/30",
      title: "Add XCUI fixtures for #7", state: "closed", pull_request: {merged_at: null}}}},
    {event: "cross-referenced", source: {issue: {html_url: "https://github.com/o/r/issues/31",
      title: "fixtures tracking", state: "open"}}},
    {event: "labeled"}]' >"$FX/timeline.json"
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  linked 32 closed 2026-11-08T00:00:00Z MEMBER o/r "Smart Stack fixtures"
  run cd_ fixtures --issue 7
  [ "$status" -eq 0 ]
  [ "$output" = "fixtures https://github.com/o/r/pull/32" ]
}

@test "a stranger's fixture is never named to the worker: a comment, the body or an open PR" {
  block=$'<details><summary>fixtures/a.txt</summary>\n\nraw\n</details>'
  issue "Parser for the captured dumps."
  comment 11 "$block" NONE
  comment 12 "$block" COLLABORATOR
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  [[ "$output" == *"not counted as fixtures, the author is not an OWNER or MEMBER: https://github.com/o/r/issues/7#issuecomment-11 by pal (NONE), https://github.com/o/r/issues/7#issuecomment-12 by pal (COLLABORATOR)"* ]]
  # A member's beside them is the only one named.
  comment 13 "$block"
  run --separate-stderr cd_ fixtures --issue 7
  [ "$output" = "fixtures https://github.com/o/r/issues/7#issuecomment-13" ]
  # The body of a stranger's issue.
  echo '[]' >"$FX/comments.json"
  issue "Captured: $block" "" NONE
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  [[ "$output" == *"OWNER or MEMBER: https://github.com/o/r/issues/7 by pal (NONE)"* ]]
  # An open pull request counts only when a member opened it.
  issue "Parser for the captured dumps."
  linked 32 open "" CONTRIBUTOR
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  [[ "$output" == *"not counted as a fixtures PR, by its author or its merge commit: https://github.com/o/r/pull/32 by pal (CONTRIBUTOR)"* ]]
  linked 32 open "" MEMBER
  run cd_ fixtures --issue 7
  [ "$output" = "fixtures https://github.com/o/r/pull/32" ]
  # A stranger's comment that only mentions fixtures does not hold an issue that needs none.
  echo '[]' >"$FX/timeline.json"
  issue "Rename the flag."
  comment 14 "Needs captured fixtures!" NONE
  run cd_ fixtures --issue 7
  [ "$output" = "fixtures none" ]
}

@test "a fixtures PR in another repository never counts, open or merged: a stranger is OWNER in their own" {
  issue "Parser for the captured dumps."
  linked 1 open "" OWNER stranger/own
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  linked 1 closed 2026-11-08T00:00:00Z OWNER stranger/own
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  [[ "$output" != *stranger/own* ]]
}

@test "a merged PR by another author counts by its merge commit, not by a title edited later" {
  issue "Parser for the captured dumps."
  linked 32 closed 2026-11-08T00:00:00Z CONTRIBUTOR   # titled "Fixtures" and naming #7, now
  merged_as 32 abc1234 "Fix a typo (#32)" main README.md
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  [[ "$output" == *"or its merge commit: https://github.com/o/r/pull/32 by pal (CONTRIBUTOR)"* ]]
  merged_as 32 abc1234 "Fixtures for #70 (#32)" main fixtures/a.txt   # another issue's
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  merged_as 32 abc1234 "Notes for #7 (#32)" main README.md   # no fixture file
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  merged_as 32 abc1234 "Fixtures for #7 (#32)" side fixtures/a.txt   # not on the default branch
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  merged_as 32 abc1234 "Fixtures for #7 (#32)" main "fixtures/a b.txt" README.md fixtures/c.txt
  run --separate-stderr cd_ fixtures --issue 7
  [ "$status" -eq 0 ]
  # The fixtures come from somebody who is not an owner or a member: said, with the PR and its author.
  [ "$stderr" = "cloud-dispatch.sh: #7: fixtures taken from a merged PR whose author is not an OWNER or MEMBER, at its merge commit: https://github.com/o/r/pull/32 by pal (CONTRIBUTOR)" ] || { echo "$stderr"; false; }
  [ "$output" = "fixtures https://github.com/o/r/blob/abc1234/fixtures/a%20b.txt https://github.com/o/r/blob/abc1234/fixtures/c.txt" ]
  rm "$FX/commit-abc1234.json"
  run cd_ fixtures --issue 7
  [ "$status" -eq 7 ]
}

@test "fixtures by an author who may be a member are refused with a named warning, not sent as none" {
  issue "Rename the flag."
  for who in COLLABORATOR CONTRIBUTOR; do
    echo '[]' >"$FX/comments.json"
    comment 40 $'captured fixtures:\n<details>raw</details>' "$who"
    run --separate-stderr cd_ fixtures --issue 7
    [ "$status" -eq 5 ]
    [ -z "$output" ]
    [[ "$stderr" == *"OWNER or MEMBER: https://github.com/o/r/issues/7#issuecomment-40 by pal ($who)"* ]]
  done
  # A <details> block that says nothing of fixtures asks for none, and is still named.
  echo '[]' >"$FX/comments.json"
  comment 41 "<details>log</details>" CONTRIBUTOR
  run --separate-stderr cd_ fixtures --issue 7
  [ "$output" = "fixtures none" ]
  [[ "$stderr" == *"issuecomment-41 by pal (CONTRIBUTOR)"* ]]
}

@test "every page of the comments and the timeline is read; a page that fails refuses" {
  issue "Parser for the captured dumps."
  jq -n '[range(100) | {id: ., body: "hi", author_association: "NONE", html_url: "u"}]' >"$FX/comments.json"
  jq -n '[{id: 200, author_association: "MEMBER", body: "<details>raw</details>", html_url: "late"}]' >"$FX/comments-p2.json"
  run cd_ fixtures --issue 7
  [ "$output" = "fixtures late" ]
  rm "$FX/comments-p2.json"
  run cd_ fixtures --issue 7
  [ "$status" -eq 7 ]
  echo '[]' >"$FX/comments.json"
  linked 32 open "" MEMBER
  mv "$FX/timeline.json" "$FX/timeline-p2.json"
  jq -n '[range(100) | {event: "labeled"}]' >"$FX/timeline.json"
  run cd_ fixtures --issue 7
  [ "$output" = "fixtures https://github.com/o/r/pull/32" ]
}

@test "the needs-fixtures label and --require demand fixtures without any mention" {
  issue "Write the parser." needs-fixtures
  run cd_ fixtures --issue 7
  [ "$status" -eq 5 ]
  issue "Write the parser."
  run cd_ fixtures --issue 7 --require
  [ "$status" -eq 5 ]
  run cd_ fixtures --issue 7
  [ "$output" = "fixtures none" ]
}

@test "an unreadable issue is exit 7, never a dispatch" {
  rm -f "$FX/issue.json"
  run cd_ fixtures --issue 7
  [ "$status" -eq 7 ]
  [[ "$output" == *"could not be read; do not dispatch"* ]]
}

@test "payload runs the check: refuses without fixtures, and the brief names them when present" {
  issue "Parser; captured dumps at /Users/me/evidence-1/d.txt"
  run cd_ payload --issue 7 --env env_1 --source u --base main
  [ "$status" -eq 5 ]
  [ ! -s "$ST/cloud-sessions.tsv" ]
  comment 40 $'<details><summary>fixtures/d.txt</summary>\n\nraw\n</details>'
  run cd_ payload --issue 7 --env env_1 --source u --base main
  [ "$status" -eq 0 ]
  msg=$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")
  [[ "$msg" == *"Implement the issue, with tests. Commit the captured fixtures from https://github.com/o/r/issues/7#issuecomment-40 verbatim; never hand-write, trim or regenerate them."* ]]
  [[ "$msg" != *'{{'* ]]
  # Real limit: 65,536 characters on a routine run's text (brief-size.bats, #239); held to half.
  [ "${#msg}" -lt 32768 ]
}

@test "brief: --fixtures none adds nothing; an override template without the placeholder gets a line" {
  run cd_ brief --issue 7 --base main --fixtures none
  [[ "$output" == *"Implement the issue, with tests."$'\n'* ]]
  [[ "$output" != *"Commit the captured fixtures"* ]]
  mkdir -p "$ST"
  printf 'Fix {{REPO}}#{{ISSUE}}.\n' >"$ST/cloud-brief.md"
  run cd_ brief --issue 7 --base main --fixtures "https://x/1 https://x/2"
  [ "$output" = "$(printf 'Fix o/r#7.\nCommit the captured fixtures from https://x/1 https://x/2 verbatim; never hand-write, trim or regenerate them.')" ]
  ! [ -s "$FX/calls" ]
}

@test "queue drop takes an issue routed back out of the queue" {
  cd_ queue add 7 8 9
  run cd_ queue drop 8 12
  [ "$status" -eq 0 ]
  [ "$output" = "dropped 8" ]
  run cd_ queue list
  [ "$output" = "$(printf '7\n9')" ]
  run cd_ queue add 8
  [ "$output" = "queued 8" ]
}

@test "handoff doctrine: local side attaches, dispatcher checks, brief names the comment (#89)" {
  D="$ROOT/skills/orchestrate/device-cloud-handoff.md"
  has "$D" "A local path is never enough"
  has "$D" "<details>"
  has "$D" "fixtures-only PR"
  has "$D" "sha256"
  has "$D" "Exit 5, refused"
  has "$D" "queue drop N"
  has "$D" "verbatim"
  has "$ROOT/skills/orchestrate/roles/cloud-dispatch.md" "device-cloud-handoff.md"
  has "$ROOT/skills/orchestrate/roles/cloud-session-brief.md" "{{FIXTURES}}"
  has "$ROOT/skills/orchestrate/roles/verification.md" "device-cloud-handoff.md"
  has "$ROOT/skills/orchestrate/roles/verify-batch.md" "device-cloud-handoff.md"
  has "$ROOT/skills/orchestrate/roles/implementation-lane.md" "device-cloud-handoff.md"
  has "$ROOT/skills/orchestrate/roles/router.md" "device-cloud-handoff.md"
  has "$ROOT/skills/orchestrate/SKILL.md" "device-cloud-handoff.md"
}
