#!/usr/bin/env bash
# One review round per PR: review threads that arrive after a PR's first review round become
# follow-up issues instead of blocking its merge (pr-ready.sh counts every unresolved thread by
# somebody who counts: _threads.sh).
#
# Usage: review-followup.sh list --pr N [--round-end ISO] [--after-fix] [--repo OWNER/REPO]
#        review-followup.sh file --pr N --thread ID (--title TEXT | --append M) [--note TEXT]
#                                [--route cloud-ready|none] [--released hN] [--repo OWNER/REPO] [--dry-run]
#        review-followup.sh decline --pr N --thread ID --reason TEXT [--repo OWNER/REPO] [--dry-run]
#   list  read-only. One TSV row per unresolved, current (not outdated) review thread:
#           class  thread-id  path:line  reviewer  url  summary
#         class: first (part of the first review round) | later (started after it) | own (started
#         by the PR author) | optional (an optional finding after round 1, #257: not the author's,
#         its first comment carries an optional marker, and it is `later` or the PR's fix round
#         happened: a fixing or repairing row in review-ledger.sh, or --after-fix). Optional
#         markers: a yellow or purple circle (Claude Code Review's nit and pre-existing), the word
#         "(optional)", or a `severity: nit|optional|pre-existing` HTML comment. The first round
#         ends when the earliest review by an OWNER, a MEMBER, the App or the review bot, other than
#         the PR author, was submitted; --round-end overrides that time. A thread by anybody else is
#         class `ignored`, with its author and link and no summary: nothing to fix, file or answer,
#         only to show the owner. Class `unclear` is one whose latest trusted reply begins like an
#         answer but is not an exact one: who and link are that reply's, and a person has to look.
#         One in which an owner or a member asked for something counts from
#         that comment on (_threads.sh). Last line on stderr:
#         "pr=<n> unresolved=<n> first=<n> later=<n> own=<n> optional=<n> round-end=<iso|none> [ignored=<n>] [unclear=<n>]".
#   file  settle ONE thread as a follow-up: open a new issue (--title) or add the finding to an
#         open issue with the same root cause (--append M), reply "follow-up #M" on the thread and
#         resolve it (thread-resolve.sh), then put the issue in the cloud dispatch queue
#         (issue-route.sh set --route cloud-ready). An appended issue that already has a route
#         keeps it; --route none skips routing. The issue text quotes the finding and links the
#         thread; --note adds the filer's own line (e.g. the shared root cause). It names the PR in the
#         line "Fixes-PR: OWNER/REPO#N" (_fix_line.sh, #850), for the pull request that fixes it.
#         Refused, like decline, for a thread that `list` calls ignored: a stranger's text must not become a queued issue.
#         erk scans the title and text first (#759). A finding holds them (exit 11): once the owner
#         released them (outgoing.sh), the same command with --released hN posts the redacted text.
#   decline  answer ONE optional finding without fixing it (#257): reply "Optional, not fixed:
#         <reason>" on the thread and resolve it (thread-resolve.sh), no issue. Refused when the
#         thread's first comment carries no optional marker. thread-sweep.sh counts such a reply
#         as an answer, so a cloud session that can only reply leaves it resolvable.
# A new issue is journaled (<state dir>/ops/followup-<thread>.json) and carries a hidden marker;
# a rerun finds it (journal, else the 100 newest issues) instead of filing it twice, and an append
# is skipped when the issue already has that thread's marker.
# Exit: 0 ok (or would) | 2 usage | 3 refused (thread not on the PR or ignored, --append issue not open, or
#       decline of a thread with no optional marker) |
#       4 a read failed | 5 a write failed (rerun finishes it) | 9 outcome unknown (rerun reconciles) |
#       file: 11 held, 12 not scanned (no erk): nothing was posted | decline: 11 erk found a secret in
#       the reason (give it again without the secret), 12 not scanned: nothing was posted
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_threads.sh
source "$here/_threads.sh"
# shellcheck source=_outgoing.sh
source "$here/_outgoing.sh"
# shellcheck source=_decision_line.sh
source "$here/_decision_line.sh"
# shellcheck source=_fix_line.sh
source "$here/_fix_line.sh"
orch_gh_priority low

usage() { orch_usage >&2; exit 2; }
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
repo="" pr="" round_end="" thread="" title="" append="" note="" route=cloud-ready dry=no after_fix=no reason="" released=""
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --after-fix) after_fix=yes; shift ;;
    --reason) reason=$2; shift 2 ;;
    --pr) pr=$2; shift 2 ;;
    --round-end) round_end=$2; shift 2 ;;
    --thread) thread=$2; shift 2 ;;
    --title) title=$2; shift 2 ;;
    --append) append=$2; shift 2 ;;
    --note) note=$2; shift 2 ;;
    --released) released=$2; shift 2 ;;
    --route) route=$2; shift 2 ;;
    --dry-run) dry=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "review-followup.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$cmd" in list | file | decline) ;; -h | --help) orch_usage; exit 0 ;; *) usage ;; esac
[[ "$pr" =~ ^[0-9]+$ ]] || usage
repo=$(orch_repo "$repo")
ghr() { "$here/gh-read.sh" --json --tries 3 -- "$@" 2>/dev/null; }
# The optional-finding markers (#257). thread-sweep.sh carries the same pattern for its `declined`
# answer; keep the two in step.
optional_re='🟡|🟣|\(optional\)|<!--\s*severity:\s*(nit|optional|pre-existing)\s*-->'

# read_thread: $thread as orch_threads judges it, with its PR's number and title, in $t. Its comments
# count whether or not it is resolved (a rerun of file finds it resolved). Exits 3 or 4 when it can't be used.
read_thread() {
  # shellcheck disable=SC2016  # GraphQL variables, not shell expansions
  t=$(ghr api graphql -F id="$thread" -f query='query($id:ID!){node(id:$id){__typename
    ... on PullRequestReviewThread{id path line originalLine pullRequest{number title author{login __typename} isCrossRepository}
    comments(first:100){totalCount nodes{'"$ORCH_COMMENT_FIELDS"'}}}}}') ||
    { echo "review-followup: thread $thread could not be read" >&2; exit 4; }
  [[ "$(jq -r '.data.node.__typename // ""' <<<"$t")" == PullRequestReviewThread ]] ||
    { echo "refused: $thread is not a pull request review thread"; exit 3; }
  [[ "$(jq -r .data.node.pullRequest.number <<<"$t")" == "$pr" ]] || { echo "refused: thread $thread is not on PR #$pr"; exit 3; }
  t=$(jq -c --arg id "$thread" '.data.node | .pullRequest as $p | [{number: $p.number, title: $p.title,
      own: ($p | if .isCrossRepository then "" else (.author | if . == null then "" elif .__typename == "Bot" then "\(.login)[bot]" else .login end) end), threads: [. + {id: $id, isResolved: false, isOutdated: false}]}]' <<<"$t" |
    orch_threads "$repo") && jq -e '.[0].threads[0].unread | not' >/dev/null <<<"$t" ||
    { echo "review-followup: the comments of thread $thread could not all be read" >&2; exit 4; }
  jq -e '.[0].threads[0].lead' >/dev/null <<<"$t" ||
    { echo "refused: thread $thread is by $(jq -r '.[0].threads[0].by' <<<"$t"), and nobody who counts asked for anything in it; it is the owner's to settle (thread-resolve.sh)"; exit 3; }
  ! jq -e '.[0].threads[0].doubt' >/dev/null <<<"$t" ||
    { echo "refused: the latest reply in thread $thread, $(jq -r '.[0].threads[0].last.url // "-"' <<<"$t"), begins like an answer but is not an exact one (_threads.sh); a person has to look"; exit 3; }
}

case "$cmd" in
  list)
    [[ -z "$round_end" || "$round_end" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || usage
    # shellcheck disable=SC2016  # GraphQL variables, not shell expansions
    q='query($owner:String!,$name:String!,$pr:Int!,$cursor:String){repository(owner:$owner,name:$name){
      pullRequest(number:$pr){author{login __typename} isCrossRepository
      reviews(first:100){pageInfo{hasNextPage endCursor} nodes{author{login __typename} authorAssociation state submittedAt}}
      reviewThreads(first:100,after:$cursor){pageInfo{hasNextPage endCursor}
      nodes{id isResolved isOutdated path line originalLine
      comments(first:100){totalCount nodes{'"$ORCH_COMMENT_FIELDS"'}}}}}}}'
    unread() { echo "review-followup: review threads of PR $pr could not be read" >&2; exit 4; }
    pages="[]" cursor="" first=yes last=""
    while [[ "$first" == yes || -n "$cursor" ]]; do
      first=no
      [[ -z "$cursor" || ("$cursor" != "?" && "$cursor" != "$last") ]] || unread   # more threads, and no way to them
      last=$cursor
      args=(-F owner="${repo%%/*}" -F name="${repo##*/}" -F pr="$pr" -f query="$q")
      [[ -z "$cursor" ]] || args+=(-f cursor="$cursor")
      page=$(ghr api graphql "${args[@]}") &&
        jq -e '.data.repository.pullRequest.reviewThreads.nodes | type == "array"' >/dev/null 2>&1 <<<"$page" || unread
      pages=$(jq -c --slurpfile p <(printf '%s\n' "$page") '. + [$p[0].data.repository.pullRequest]' <<<"$pages")
      cursor=$(jq -r '.data.repository.pullRequest.reviewThreads.pageInfo
        | if .hasNextPage then (.endCursor // "?") else "" end' <<<"$page")
    done
    # The first round ends with the earliest review that counts, on the first page of reviews that holds one.
    app="" bot="" self=""; orch_app_login_into app "$repo"; orch_review_bot_into bot; orch_self_into self
    reviews=$(jq -c '.[0].reviews' <<<"$pages")
    last=""
    while [[ -z "$round_end" ]]; do
      round_end=$(jq -r --arg app "$app" --arg bot "$bot" --arg self "$self" --argjson p "$(jq -c '.[0] | {me: (.author | if . == null then "" elif .__typename == "Bot" then "\(.login)[bot]" else .login end)}' <<<"$pages")" "$ORCH_THREAD_JQ"'
        [.nodes[] | select(.submittedAt != null and counts({app: $app, bot: $bot, self: $self, own: ""}) and (human($p.me) | not)) | .submittedAt] | min // ""' <<<"$reviews") || unread
      cursor=$(jq -r '.pageInfo | if .hasNextPage then .endCursor // "?" else "" end' <<<"$reviews")
      [[ -z "$round_end" && -n "$cursor" ]] || break
      [[ "$cursor" != "?" && "$cursor" != "$last" ]] || unread
      last=$cursor
      # shellcheck disable=SC2016  # GraphQL variables, not shell expansions
      reviews=$(ghr api graphql -F owner="${repo%%/*}" -F name="${repo##*/}" -F pr="$pr" -f cursor="$cursor" -f query='
        query($owner:String!,$name:String!,$pr:Int!,$cursor:String!){repository(owner:$owner,name:$name){pullRequest(number:$pr){
          reviews(first:100,after:$cursor){pageInfo{hasNextPage endCursor} nodes{author{login __typename} authorAssociation state submittedAt}}}}}' |
        jq -ce '.data.repository.pullRequest.reviews | select((.nodes | type) == "array")') || unread
    done
    judged=$(jq -c --argjson n "$pr" '[{number: $n, me: (.[0].author | if . == null then "" elif .__typename == "Bot" then "\(.login)[bot]" else .login end), own: (.[0] | if .isCrossRepository then "" else (.author | if . == null then "" elif .__typename == "Bot" then "\(.login)[bot]" else .login end) end),
      threads: [.[].reviewThreads.nodes[]]}]' <<<"$pages" | orch_threads "$repo") &&
      jq -e 'any(.[0].threads[]; .unread) | not' >/dev/null <<<"$judged" || unread
    # The fix round happened when the ledger has a fixing or repairing row for the PR. An
    # unreadable ledger counts as no fix round: optional first-round threads stay `first`.
    if [[ "$after_fix" == no ]] && "$here/review-ledger.sh" list --repo "$repo" --pr "$pr" 2>/dev/null |
      awk -F'\t' '$3 == "fixing" || $3 == "repairing" { f = 1 } END { exit !f }'; then
      after_fix=yes
    fi
    orch_threads_ignored "$judged" | sed -E '/^thread-(ignored|unclear) /d' >&2   # those are rows
    jq -r --arg end "$round_end" --arg pr "$pr" --arg re "$optional_re" --arg fixed "$after_fix" "$ORCH_THREAD_JQ"'
      .[0] | .me as $me
      | [.threads[] | .lead as $c
         | (if $c == null then "ignored" elif .doubt then "unclear" elif ($me != "" and ($c | human($me))) then "own" elif $end == "" or $c.createdAt <= $end then "first"
            else "later" end) as $k
         | {class: (if ($k == "later" or ($k == "first" and $fixed == "yes")) and (($c.body // "") | test($re; "i"))
                    then "optional" else $k end),
            id, at: "\(.path):\(.line // .originalLine // "-")", who: (if $c == null then .by elif .doubt then (.last | by_whom) else $c.author.login // "-" end),
            url: (if $c == null then .at elif .doubt then .last.url // "-" else $c.url // "-" end),
            sum: ($c.body // "" | gsub("<[^>]*>|!\\[[^]]*\\]\\([^)]*\\)|\\*\\*"; "") | split("\n")
                  | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != "")) | (first // "-") | gsub("\t"; " ") | .[0:120])}]
      | (map(select(.class == "ignored")) | length) as $ign | (map(select(.class == "unclear")) | length) as $unc
      | (.[] | [.class, .id, .at, .who, .url, .sum] | @tsv),
        ("pr=\($pr) unresolved=\(length - $ign - $unc) first=\(map(select(.class == "first")) | length) later=\(map(select(.class == "later")) | length) own=\(map(select(.class == "own")) | length) optional=\(map(select(.class == "optional")) | length) round-end=\(if $end == "" then "none" else $end end)\(if $ign > 0 then " ignored=\($ign)" else "" end)\(if $unc > 0 then " unclear=\($unc)" else "" end)"
         | "SUMMARY\t" + .)' <<<"$judged" | awk -F'\t' '$1 == "SUMMARY" { print $2 > "/dev/stderr"; next } { print }'
    ;;

  file)
    [[ "$thread" =~ ^[A-Za-z0-9_=-]+$ ]] || usage
    [[ -n "$title" && -z "$append" ]] || [[ -z "$title" && "$append" =~ ^[0-9]+$ ]] || usage
    [[ "$route" == cloud-ready || "$route" == none ]] || usage
    state=$(orch_state_dir "$repo")
    refuse() { echo "refused: $*"; exit 3; }
    marker="<!-- waaagh:followup pr=$pr thread=$thread -->"
    journal="$state/ops/followup-$thread.json"

    read_thread
    # The finding is the comment the thread counts from: the owner's reply, not the stranger's text it answers.
    finding=$(jq -r '.[0].threads[0] | .lead as $c
      | "- Thread: \($c.url // "-")\n- File: `\(.path):\(.line // .originalLine // "-")`\n- Reviewer: `\($c.author.login // "-")`\n\n"
        + ($c.body // "" | split("\n") | map("> " + .) | join("\n"))' <<<"$t")
    pr_title=$(jq -r '.[0].title' <<<"$t")
    # Above the finding and the note, whose text could hide it from the parser (an open code block).
    fixes=$(fix_lines fixes "$repo#$pr")
    issue="" verb=""
    # outgoing_text WHAT TEXT: sets post to TEXT once erk finds nothing in it, or to the released one.
    outgoing_text() {
      post=$2
      if [[ -n "$released" ]]; then post=$(outgoing_released "$state" "$released" "$1") || exit $?; fi
      outgoing_gate "$state" "$1" "$post" || exit $?
    }

    if [[ -n "$append" ]]; then
      info=$(ghr issue view "$append" --repo "$repo" --json state,labels,comments) ||
        { echo "review-followup: issue $append could not be read" >&2; exit 4; }
      [[ "$(jq -r .state <<<"$info")" == OPEN ]] || refuse "issue $append is not open"
      # Before the comment and the resolve: issue-route.sh would refuse to route it afterwards.
      who=$(orch_issue_outside "$repo" "$append") || { echo "review-followup: who opened issue $append could not be read" >&2; exit 4; }
      [[ -z "$who" ]] || refuse "issue $who: $ORCH_OUTSIDE_HOW"
      issue=$append verb=appended
      if jq -e --arg m "$marker" 'any(.comments[]?; .body | contains($m))' >/dev/null <<<"$info"; then
        verb=already-appended
      elif [[ "$dry" == yes ]]; then
        echo "would append thread $thread to #$append"
      else
        outgoing_text "comment on #$append about thread $thread" "Same root cause, from a later-round review thread on #$pr ($pr_title).

$fixes

$finding${note:+

$note}"
        gh issue comment "$append" --repo "$repo" --body "$post

$marker" >/dev/null 2>&1 || { echo "review-followup: comment on issue $append failed; rerun to finish" >&2; exit 5; }
      fi
    else
      [[ -f "$journal" ]] && issue=$(jq -r '.issue // ""' "$journal")
      if [[ -z "$issue" ]]; then   # no journal: the marker on a recent issue proves an earlier filing
        recent=$(ghr issue list --repo "$repo" --state all --limit 100 --json number,body) ||
          { echo "review-followup: recent issues could not be read" >&2; exit 4; }
        issue=$(jq -r --arg m "$marker" '[.[] | select(.body | contains($m)) | .number] | min // ""' <<<"$recent")
      fi
      verb=already-filed
      if [[ -z "$issue" ]]; then
        verb=filed
        if [[ "$dry" == yes ]]; then
          echo "would file \"$title\" for thread $thread"
        else
          # The title is the first line of what is scanned, held and released.
          outgoing_text "follow-up issue for thread $thread" "${title//$'\n'/ }

Follow-up from a later-round review thread on #$pr ($pr_title). The PR keeps its one review round; this finding is tracked here instead of blocking the merge.

$fixes

$finding${note:+

$note}"
          orch_journal "$journal" "$(jq -cn --arg p "$pr" --arg t "$thread" '{pr: $p, thread: $t, state: "intent"}')"
          out=$(gh issue create --repo "$repo" --title "${post%%$'\n'*}" --body "${post#*$'\n\n'}

$marker" 2>/dev/null) || { echo "unverified: issue create for thread $thread failed or was lost; rerun to reconcile"; exit 9; }
          issue=$(sed -nE 's#.*/issues/([0-9]+).*#\1#p' <<<"$out" | awk 'NR == 1')
          [[ -n "$issue" ]] || { echo "unverified: issue create for thread $thread printed no issue; rerun to reconcile"; exit 9; }
        fi
      fi
      [[ -z "$issue" || "$dry" == yes ]] ||
        orch_journal "$journal" "$(jq -cn --arg p "$pr" --arg t "$thread" --argjson i "$issue" '{pr: $p, thread: $t, issue: $i, state: "filed"}')"
    fi
    [[ -z "$issue" ]] || echo "$verb #$issue pr=$pr thread=$thread"

    if [[ "$dry" == yes ]]; then
      echo "would reply \"follow-up #${issue:-N}\" on $thread and resolve it${route:+; route: $route}"
      exit 0
    fi
    rc=0
    "$here/thread-resolve.sh" --repo "$repo" --pr "$pr" --thread "$thread" --reply "follow-up #$issue" || rc=$?
    routed=none
    if [[ "$route" == cloud-ready ]]; then
      have=""
      if [[ -n "$append" ]]; then
        have=$(jq -r '[.labels[].name | select(. == "cloud-ready" or startswith("needs-local:"))] | join(",")' <<<"$info")
      fi
      if [[ -n "$have" ]]; then
        routed="$have (kept)"
      elif "$here/issue-route.sh" set --repo "$repo" --issue "$issue" --route cloud-ready; then
        routed=cloud-ready
      else
        routed=failed; ((rc)) || rc=5
      fi
    fi
    jstate=partial; ((rc)) || jstate="done"
    [[ -n "$append" ]] || orch_journal "$journal" "$(jq -c --arg s "$jstate" '.state = $s' "$journal")"
    printf '%s\tfollowup\tpr=%s\tthread=%s\tissue=%s\t%s\troute=%s\n' "$(orch_iso "$(orch_now)")" "$pr" "$thread" \
      "$issue" "$verb" "$routed" >>"$state/thread-actions.log"
    echo "followup pr=$pr thread=$thread issue=#$issue route=$routed$([[ $rc == 0 ]] || echo " incomplete; rerun to finish")"
    exit "$rc"
    ;;

  decline)
    [[ "$thread" =~ ^[A-Za-z0-9_=-]+$ && -n "${reason//[[:space:]]/}" ]] || usage
    read_thread
    jq -e --arg re "$optional_re" '.[0].threads[0].lead.body // "" | test($re; "i")' >/dev/null <<<"$t" ||
      { echo "refused: thread $thread carries no optional marker; fix it, file it (file) or answer it by hand"; exit 3; }
    args=(--repo "$repo" --pr "$pr" --thread "$thread" --reply "Optional, not fixed: ${reason//$'\n'/ }")
    [[ "$dry" == no ]] || args+=(--dry-run)
    exec "$here/thread-resolve.sh" "${args[@]}"   # it logs the resolve to thread-actions.log
    ;;
esac
