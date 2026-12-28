#!/usr/bin/env bats
# A stranger's open pull request that names an issue does not stop work on it (#898): anyone can open
# one that says "Fixes #N". travel-cycle.sh, gh-issues.sh prs-open (whose PR counts), triage-tick.sh,
# lane-claim.sh, engine-route.sh, issues-ranked.sh. cloud-stale.bats has cloud-dispatch.sh's stale and
# cloud-briefs.bats the briefs. Helpers: travel-cycle-common.bash. Run: bats strangers-prs.bats

load travel-cycle-common

# Whose open PR stops work, and whose doesn't: LOGIN ASSOCIATION [fork].
COUNTS=("me OWNER fork" "pal MEMBER fork" "waaagh-bot[bot] NONE fork" "app/waaagh-bot NONE fork"
  "me CONTRIBUTOR" "me COLLABORATOR" "worker NONE")   # the last three: a branch of this repository, as cloud workers push
STRANGERS=("stranger NONE fork" "maybe CONTRIBUTOR fork" "maybe COLLABORATOR fork" "waaagh-bot NONE fork")
closing() { # N ISSUE: GitHub says PR N closes ISSUE
  jq -c --argjson n "$1" --argjson i "$2" 'map(if .number == $n then .closingIssuesReferences = [{number: $i}] else . end)' "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
}
dispatched_issue() { # idle past --stale-hours, its dispatch without a PR of ours
  jq -n '[{number: 62, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"}]' >"$FX/issues.json"
  export ORCHESTRATE_NOW=1795222800   # 2026-11-21T01:00:00Z
}

# each N BRANCH-PREFIX BODY-PREFIX: an open PR 100+I for issue N+I by the I-th of STRANGERS, then of COUNTS.
each() {
  local i=0 who
  for who in "${STRANGERS[@]}" "${COUNTS[@]}"; do
    pr "$((100 + i))" "" "$2" "$3 #$(($1 + i))"
    by "$((100 + i))" $who
    i=$((i + 1))
  done
}
# named N I: the pass named the I-th stranger's PR for issue N.
named() {
  local login assoc
  read -r login assoc _ <<<"${STRANGERS[$2]}"
  [[ "$output" == *"pr-ignored open PR #$((100 + $2)) by $login ($assoc) names #$1 and does not stop work on it"* ]] || { echo "not named: $login $assoc: $output"; return 1; }
  [[ "$assoc" == NONE || "$output" == *"by $login ($assoc) names #$1 and does not stop work on it; its author may be a member whose membership this token can't see"* ]]
}

@test "dispatch: a stranger's PR that closes the issue does not stop it, and is named; one that counts does" {
  ready_issues 30 40
  each 30 x Fixes
  for i in 0 1 2 3 4 5 6 7 8 9 10; do closing "$((100 + i))" "$((30 + i))"; done
  run cyc --busy 50 --workers 50
  [ "$status" -eq 0 ]
  for i in 0 1 2 3; do
    grep -qxF "gh api -X POST repos/o/r/issues/$((30 + i))/labels -f labels[]=cloud-dispatch" "$FX/calls" || { echo "${STRANGERS[$i]}: $output"; false; }
    named "$((30 + i))" "$i"
  done
  for i in 4 5 6 7 8 9 10; do
    [ "$(calls "issues/$((30 + i))/labels")" -eq 0 ] || { echo "${COUNTS[$((i - 4))]}: $output"; false; }
  done
  [ "$(sed '/^for the owner:$/,$d' <<<"$output" | grep -c '^pr-ignored')" -eq 4 ]
}

@test "stale label: a stranger's PR naming the issue does not keep it; one that counts does" {
  jq -n '[range(60; 71) | {number: ., labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"}]' >"$FX/issues.json"
  export ORCHESTRATE_NOW=1795222800   # 2026-11-21T01:00:00Z
  each 60 x "Part of"
  run cyc
  for i in 0 1 2 3; do
    grep -qxF "gh api -X DELETE repos/o/r/issues/$((60 + i))/labels/cloud-dispatched" "$FX/calls" || { echo "${STRANGERS[$i]}: $output"; false; }
    named "$((60 + i))" "$i"
  done
  for i in 4 5 6 7 8 9 10; do
    [ "$(calls "issues/$((60 + i))/labels")" -eq 0 ] || { echo "${COUNTS[$((i - 4))]}: $output"; false; }
  done
}

@test "stale label: a fork's branch with the worker's name proves nothing" {
  dispatched_issue
  pr 81 "" work/62-auto "Part of #62"
  by 81 stranger NONE fork
  run cyc
  grep -qxF 'gh api -X DELETE repos/o/r/issues/62/labels/cloud-dispatched' "$FX/calls" || { echo "$output"; false; }
}

@test "the owner's fork PR stops work by its login whatever the token shows; with no login to read a possible owner's does too" {
  ready_issues 30 33
  pr 100 "" x "Fixes #30"; closing 100 30; by 100 boss CONTRIBUTOR fork
  pr 101 "" x "Fixes #31"; closing 101 31; by 101 maybe CONTRIBUTOR fork
  pr 102 "" x "Fixes #32"; closing 102 32; by 102 stranger NONE fork
  ORCHESTRATE_AUTHOR=boss run cyc
  [ "$(calls 'issues/30/labels')" -eq 0 ] || { echo "$output"; false; }
  [ "$(calls 'issues/31/labels')" -eq 2 ]   # its mark and its label
  [[ "$output" != *"by boss"* ]]
  : >"$FX/calls"; rm -rf "$ORCHESTRATE_STATE_DIR/.author"
  printf '#!/bin/sh\nexit 1\n' >"$FX/no-user"
  ORCHESTRATE_AUTHOR='app/x' run cyc --dry-run
  [[ "$output" == *"pr-ignored open PR #101 by maybe (CONTRIBUTOR) names #31 and stops work on it: its author may be the owner"* ]] || { echo "$output"; false; }
  [[ "$output" == *"#102 by stranger (NONE) names #32 and does not stop work on it"* ]]
  [[ "$output" == *$'\nfor the owner:\n'*"pr-ignored open PR #102 https://github.com/o/r/pull/102 by stranger (NONE) names #32"*$'\npass merged='* ]] || { echo "$output"; false; }
}

@test "a list of open PRs cut at its limit proves no issue free: no dispatch, no label cleared" {
  dispatched_issue; ready_issues 30 30
  jq -n '[range(1000) | {number: (1000 + .), headRefName: "x", labels: [], updatedAt: "2026-11-21T00:00:00Z", body: "", closingIssuesReferences: [], isDraft: false}]' >"$FX/prs.json"
  run cyc
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"open PRs not all read (1000 or more)"* ]]
  [ "$(calls 'labels[]=cloud-dispatch')" -eq 0 ]
  [ "$(calls 'issues/62/labels')" -eq 0 ]
}

@test "threads: a pass says which threads it ignored and what only the owner can settle; both start no repair" {
  printf '90\tBLOCK\t%s\tMERGEABLE\t3\tthreads=2 conversations=1\n91\tBLOCK\t%s\tMERGEABLE\t3\tconversations=1\n92\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  stub pr-ready.sh 'cat "$FX/rows"; echo "thread-ignored #92 https://x by stranger (NONE)" >&2; echo "reply-ignored #90 https://y by maybe (CONTRIBUTOR), who may be a member" >&2; echo "open=3 ready=1" >&2'
  pr 90; pr 91; pr 92
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"thread-ignored #92 https://x by stranger (NONE)"*"reply-ignored #90 https://y by maybe"* ]] || { echo "$output"; false; }
  [[ "$output" == *"not mergeable #91: GitHub wants every conversation resolved"* ]]
  [[ "$output" != *"open=3 ready=1"* ]]
  grep -qxF 'gh api -X POST repos/o/r/issues/90/labels -f labels[]=cloud-repair' "$FX/calls"
  [ "$(calls 'issues/91/labels')" -eq 0 ]
  [ "$(calls 'issues/92/labels -f labels[]=cloud-repair')" -eq 0 ]
}

@test "a pass ends with what only the owner can look at: each once with its link, holds first, capped; an unclear reply starts no repair" {
  printf '90\tBLOCK\t%s\tMERGEABLE\t3\tthreads=unclear\n' "${H40:0:9}" >"$FX/rows"
  stub pr-ready.sh 'cat "$FX/rows"; for i in $(seq "$(cat "$FX/k")"); do echo "thread-ignored #92 https://x/$i by stranger (NONE)" >&2; done
    echo "thread-ignored #92 https://x/1 by stranger (NONE)" >&2
    echo "thread-unclear #90 https://y by stranger (NONE): dev (OWNER) replied https://y2, which begins like an answer" >&2'
  pr 90
  echo 2 >"$FX/k"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nfor the owner:\nthread-unclear #90 https://y by stranger (NONE): dev (OWNER) replied https://y2, which begins like an answer
thread-ignored #92 https://x/1 by stranger (NONE)\nthread-ignored #92 https://x/2 by stranger (NONE)\npass merged='* ]] || { echo "$output"; false; }
  [ "$(calls 'issues/90/labels')" -eq 0 ]
  echo 25 >"$FX/k"
  run cyc
  [ "$(sed -n '/^for the owner:$/,$p' <<<"$output" | grep -c .)" -eq 23 ] || { echo "$output"; false; }
  [[ "$output" == *$'\nfor the owner:\nthread-unclear #90 '*$'\nthread-ignored #92 https://x/19 by stranger (NONE)\nand 6 more\npass merged='* ]] || { echo "$output"; false; }
  # Nothing to say: no such part. And the routine is told to copy it.
  echo 'exit 0' >"$FX/k"; stub pr-ready.sh 'cat "$FX/rows"'
  run cyc
  [[ "$output" != *"for the owner:"* ]]
  grep -qF 'from its line "for the owner:" on' "$SCRIPTS/../templates/routines/orchestrator.txt"
}

@test "the owner's part: somebody who may be a member comes before other ignored lines, so 25 strangers can't hide them" {
  printf '90\tBLOCK\t%s\tMERGEABLE\t3\tthreads=unclear\n' "${H40:0:9}" >"$FX/rows"
  stub pr-ready.sh 'cat "$FX/rows"; for i in $(seq 25); do echo "thread-ignored #92 https://x/$i by stranger (NONE)" >&2; done
    echo "thread-ignored #93 https://z by maybe (CONTRIBUTOR), who may be a member whose membership this token does not show" >&2
    echo "thread-unclear #90 https://y by stranger (NONE): dev (OWNER) replied https://y2, which begins like an answer" >&2'
  pr 90
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nfor the owner:\nthread-unclear #90 '*$'\nthread-ignored #93 https://z by maybe (CONTRIBUTOR), '*$'\nthread-ignored #92 https://x/1 '*$'\nand 7 more\npass merged='* ]] || { echo "$output"; false; }
}

# --- the readers of open PRs, against a gh that answers `gh pr list` (no association there) and REST
# $FX/list.json: rows {number, login, assoc, fork, branch, body, closes}. $FX/rest-fails-<page>: that page fails.
gh_prs() {
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >>"$FX/calls"
if [ -f "$FX/no-graphql" ]; then case "$*" in "pr "* | "issue "* | "api graphql"*)
  echo "HTTP 403: GitHub GraphQL is not available from Claude Code sessions; use the REST API" >&2; exit 1 ;; esac; fi
case "$*" in
  "pr list"*) jq -c 'map({number, title: "t", body, author: {login}, headRefName: .branch, isCrossRepository: .fork, isDraft: false, labels: [],
    files: [], updatedAt: "2026-11-21T00:00:00Z", closingIssuesReferences: [(.closes // empty) | {number: .}]})' "$FX/list.json" ;;
  "api repos/o/r/pulls?state=open"*)
    p=$(sed -nE 's/.*[?&]page=([0-9]+).*/\1/p' <<<"$*"); p=${p:-1}
    [ ! -f "$FX/rest-fails-$p" ] || { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
    jq -c --argjson p "$p" '.[($p - 1) * 100:$p * 100] | map({number, title: "t", body, state: "open", author_association: .assoc,
      user: {login: (.login | sub("^app/"; "") | sub("^waaagh-bot$"; "waaagh-bot[bot]")), type: "User"}, draft: false, labels: [],
      head: {ref: .branch, sha: "a", repo: {full_name: (if .fork then "f/r" else "o/r" end)}}, base: {ref: "main", repo: {full_name: "o/r"}},
      created_at: "2026-11-21T00:00:00Z", updated_at: "2026-11-21T00:00:00Z", html_url: "u"})' "$FX/list.json" ;;
  "issue list"*) cat "$FX/issues.json" ;;
  "api repos/o/r/issues?"*) jq -c 'map({number, title: "t", body: "", state: "open", labels, user: {login: "me"}, created_at: "2026-11-21T00:00:00Z", updated_at: "2026-11-21T00:00:00Z"})' "$FX/issues.json" ;;
  "api repos/o/r/issues/"*) echo '{"user": {"login": "o"}}' ;;
  *) echo "HTTP 404: $*" >&2; exit 1 ;;
esac
STUB
  chmod +x "$T/bin/gh"
  unset ORCHESTRATE_SCRIPTS_DIR
  export ORCHESTRATE_STATE_DIR="$T/state"
}
row() { # NUMBER LOGIN ASSOCIATION FORK BRANCH ISSUE
  jq -nc --argjson n "$1" --arg l "$2" --arg a "$3" --argjson f "$4" --arg b "$5" --argjson i "$6" \
    '{number: $n, login: $l, assoc: $a, fork: $f, branch: $b, body: "Fixes #\($i)", closes: $i}'
}
# 1-3 count by their author, 4 by its branch; 5-6 are strangers', 7 is Dependabot's own branch.
seven() {
  { row 1 me OWNER true x 11; row 2 pal MEMBER true x 12; row 3 app/waaagh-bot NONE true x 13; row 4 worker CONTRIBUTOR false work/14-auto 14
    row 5 stranger NONE true work/15-auto 15; row 6 maybe CONTRIBUTOR true x 16; row 7 app/dependabot NONE false dependabot/npm/x 17; } | jq -sc . >"$FX/list.json"
  jq -n '[range(11; 18) | {number: ., title: "t", author: {login: "me"}, labels: [{name: "cloud-ready"}], createdAt: "2026-11-20T00:00:00Z", updatedAt: "2026-11-20T00:00:00Z", milestone: null}]' >"$FX/issues.json"
}

@test "gh-issues prs-open: counts and who agree over GraphQL and REST, past the first page; an unread page is an error" {
  gh_prs; seven
  want='[[1,true,""],[2,true,""],[3,true,""],[4,true,""],[5,false,"stranger (NONE)"],[6,false,"maybe (CONTRIBUTOR)"],[7,false,""]]'
  counted() { "$SCRIPTS/gh-issues.sh" prs-open --repo o/r --limit 1000 --fields number,counts,who | jq -c 'map([.number, .counts, .who]) | sort'; }
  [ "$(counted)" = "$want" ] || { counted; false; }
  touch "$FX/no-graphql"
  [ "$(counted)" = "$want" ] || { counted; false; }
  # A stranger's PR on the second page of the list.
  jq -c '[range(100) | {number: (200 + .), login: "me", assoc: "OWNER", fork: false, branch: "b", body: "", closes: null}] + .' "$FX/list.json" >"$FX/l" && mv "$FX/l" "$FX/list.json"
  for m in rest graphql; do
    [ "$m" = rest ] || rm -rf "$FX/no-graphql" "$T/state"
    [ "$(counted | jq -c 'map(select(.[0] < 10))')" = "$want" ] || { counted; false; }
    touch "$FX/rest-fails-2"
    run --separate-stderr "$SCRIPTS/gh-issues.sh" prs-open --repo o/r --limit 1000 --fields number,counts,who
    [ "$status" -ne 0 ] || { echo "$m: $output"; false; }
    [ -z "$output" ]
    rm "$FX/rest-fails-2"
  done
}

@test "triage-tick, engine-route, issues-ranked: a stranger's PR takes no issue off the queue, and is named" {
  gh_prs; seven
  stub_spectra
  unset ORCHESTRATE_DEVICE_SLOTS ORCHESTRATE_CLASSIFIER_CMD ORCHESTRATE_HOST_LOAD
  run "$SCRIPTS/triage-tick.sh" snapshot --repo o/r --branch main --ready-label cloud-ready
  [[ "$output" == *$'\ndispatch 3 next=#15,#16,#17\n'* ]] || { echo "$output"; false; }
  [[ "$output" == *$'\npr-ignored open PR #5 by stranger (NONE) names #15 and does not stop work on it\n'* ]]
  [[ "$output" == *$'\npr-ignored open PR #6 by maybe (CONTRIBUTOR) names #16 and does not stop work on it; its author may be a member'* ]]
  run --separate-stderr "$SCRIPTS/engine-route.sh" plan --repo o/r --free cloud=9
  [ "$(sed -n 's/^assign \(#[0-9]*\) .*/\1/p' <<<"$output" | tr '\n' ' ')" = "#15 #16 #17 " ] || { echo "$output $stderr"; false; }
  [[ "$stderr" == *"engine-route.sh: open PR #5 by stranger (NONE) names #15"* ]]
  run --separate-stderr "$SCRIPTS/issues-ranked.sh" --repo o/r
  [ "$status" -eq 0 ] || { echo "$stderr"; false; }
  for n in 11 12 13 14; do line=$(grep -E "(^|[^0-9])$n([^0-9]|$)" <<<"$output"); grep -qE "#?$((n - 10))([^0-9]|$)" <<<"$line" || { echo "$n: $output"; false; }; done
  [[ "$stderr" == *"issues-ranked.sh: open PR #5 by stranger (NONE) names #15"* ]]
}

@test "lane-claim: a stranger's PR is a warning, one that counts a conflict; an unread association is unverified" {
  gh_prs; seven
  check() { "$SCRIPTS/lane-claim.sh" check --repo o/r --issues "$1"; }
  for m in graphql rest; do
    [ "$m" = graphql ] || touch "$FX/no-graphql"
    for n in 11 12 13 14; do
      run --separate-stderr check "$n"
      [ "$status" -eq 3 ] || { echo "$m $n: $output $stderr"; false; }
      [ "$output" = "conflict: PR $((n - 10)) covers issue $n" ]
    done
    for n in 15 16; do
      run --separate-stderr check "$n"
      [ "$status" -eq 0 ] || { echo "$m $n: $output $stderr"; false; }
      [[ "$stderr" == "warning: open PR #$((n - 10)) by "*"names #$n and does not stop work on it"* ]] || { echo "$stderr"; false; }
    done
  done
  rm "$FX/no-graphql"; rm -rf "$T/state"
  touch "$FX/rest-fails-1"
  run check 15
  [ "$status" -eq 4 ]
}
