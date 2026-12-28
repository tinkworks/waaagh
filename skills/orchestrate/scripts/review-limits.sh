#!/usr/bin/env bash
# What a review may hold a pull request for, so that review and repair don't go round for ever (the
# owner's rule of 2026-12-28). The first review holds for p1 and p2 findings. Every later one holds for
# p1 only: its other findings become issues, and the pull request ships. ../roles/review.md says what
# p1, p2 and p3 are.
#
# Usage: review-limits.sh round --pr N --sha SHA [--repo OWNER/REPO]
#        review-limits.sh check --pr N --sha SHA --state success|failure [--repo OWNER/REPO]
#        review-limits.sh file  --pr N --sha SHA --priority p2|p3 --title T --body-file F [--repo OWNER/REPO]
#   round  which review of PR N one of SHA is: `round=1 since=- holds=p1,p2`, or
#          `round=<n> since=<SHA of the review before> holds=p1`. Read only what changed since then
#   check  may a review of SHA say STATE? app-broker.sh status asks this before it dispatches. The
#          newest review comment at SHA needs, for a fix-first, a line of its own with its counts:
#          `<!-- waaagh:findings p1=N p2=N p3=N -->`. Refused: a fix-first with nothing in it that may
#          hold the PR in this round, one without the line, and a ship with a p1
#   file   file findings as an issue labelled priority:<p2|p3>, with the Fixes-PR line of N. It is not
#          routed: triage does that. The same title for the same PR is filed once. erk scans the text first
# A review is a comment on N with the line `<!-- waaagh:review SHA VERDICT -->` by an owner or member of the
# repository, or by the login this runs as. Rounds count the commits that have one. A second review of the
# same commit (a repair that only answered threads) is a round of its own when the status of the first,
# orchestrate/review, was posted between the two; a comment that corrects another is not.
# Exit: 0 done or allowed | 2 usage | 3 could not be read or written | 6 refused (stdout says what to do) |
#   11 a secret in the text | 12 the text was not scanned
# check allows what it can't read: the broker still wants its own proof of the review (#675).
set -euo pipefail
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_decision_line.sh
source "$here/_decision_line.sh"
# shellcheck source=_fix_line.sh
source "$here/_fix_line.sh"
# shellcheck source=_outgoing.sh
source "$here/_outgoing.sh"
orch_gh_priority high

op=${1:-}
case "$op" in round | check | file) shift ;; -h | --help) orch_usage; exit 0 ;; *) orch_usage >&2; exit 2 ;; esac
bad() { echo "review-limits.sh: $1" >&2; exit 2; }
repo="" pr="" sha="" state="" priority="" title="" file=""
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 ;;
    --pr) pr=${2:-}; shift 2 ;;
    --sha) sha=${2:-}; shift 2 ;;
    --state) state=${2:-}; shift 2 ;;
    --priority) priority=${2:-}; shift 2 ;;
    --title) title=${2:-}; shift 2 ;;
    --body-file) file=${2:-}; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) bad "unknown argument: $1" ;;
  esac
done
[[ "$pr" =~ ^[1-9][0-9]*$ ]] || bad "--pr needs a pull request number"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || bad "--sha needs the full 40-character head SHA"
case "$op" in
  check) [[ "$state" == success || "$state" == failure ]] || bad "--state must be success or failure" ;;
  file)
    [[ "$priority" == p2 || "$priority" == p3 ]] || bad "--priority must be p2 or p3: a p1 is fixed on the pull request"
    [[ -n "${title//[[:space:]]/}" && "$title" != *$'\n'* ]] || bad "--title needs one line"
    [[ -s "$file" ]] || bad "--body-file needs a file with the findings" ;;
esac
repo=$(orch_repo "$repo")
rd() { "$here/gh-read.sh" --json -- api "$1" 2>/dev/null; }

if [[ "$op" == file ]]; then
  text=$(<"$file")
  # The review routine sets no ORCHESTRATE_GH_API (as in app-broker.sh).
  if [[ "${CLAUDE_CODE_REMOTE:-}" == true ]]; then ORCHESTRATE_GH_API=${ORCHESTRATE_GH_API:-rest}; fi
  outgoing_refuse_cloud "follow-up issue" "$title"$'\n\n'"$text" "write it again without the secret" || exit $?
  marker="<!-- waaagh:finding pr=$pr id=$(printf '%s' "$title" | cksum | cut -d' ' -f1) -->"
  recent=$(rd "repos/$repo/issues?state=all&labels=priority:$priority&sort=created&direction=desc&per_page=100") ||
    { echo "review-limits.sh: the issues of $repo could not be read: nothing filed" >&2; exit 3; }
  n=$(jq -r --arg m "$marker" '[.[] | select((.body // "") | contains($m)) | .number] | min // ""' <<<"$recent")
  [[ -z "$n" ]] || { echo "already filed #$n pr=$pr"; exit 0; }
  body="Follow-up from the review of #$pr at ${sha:0:9}. It is a $priority, so it did not hold that pull request.

$(fix_lines fixes "$repo#$pr")

$text

> Written by an AI agent (Claude) at the account owner's request.

$marker"
  n=$(jq -n --arg t "$title" --arg b "$body" --arg l "priority:$priority" '{title: $t, body: $b, labels: [$l]}' |
    gh api -X POST "repos/$repo/issues" --input - | jq -er .number) ||
    { echo "review-limits.sh: the issue could not be filed; run this again" >&2; exit 3; }
  echo "filed #$n pr=$pr priority=$priority"
  exit 0
fi

# Page by page: in a cloud session gh api --paginate can stop after page one (../briefs/README.md).
comments='[]' complete=no
for ((p = 1; p <= 30; p++)); do
  page=$(rd "repos/$repo/issues/$pr/comments?per_page=100&page=$p") && jq -e 'type == "array"' >/dev/null 2>&1 <<<"$page" || break
  comments=$(jq -c --slurpfile p <(printf '%s\n' "$page") '. + $p[0]' <<<"$comments")
  if (($(jq length <<<"$page") < 100)); then complete=yes; break; fi
done
if [[ "$complete" == no ]]; then
  echo "review-limits.sh: the comments of #$pr could not all be read, so its review round is unknown" >&2
  [[ "$op" == check ]] || exit 3
  exit 0
fi
self=""; orch_self_into self
# The reviews that count, oldest first: {sha, verdict, p: [p1, p2, p3] or null}.
reviews=$(jq -c --arg self "$self" "$ORCH_BY_OWNER_JQ"'
  [.[] | select(by_owner or ($self != "" and (.user.login // "" | ascii_downcase) == ($self | ascii_downcase)))
   | .created_at as $at | .id as $id | [(.body // "") | split("\n")[] | sub("[ \t\r]+$"; "")] as $lines
   | ([$lines[] | capture("^<!-- waaagh:findings p1=(?<a>[0-9]{1,3}) p2=(?<b>[0-9]{1,3}) p3=(?<c>[0-9]{1,3}) -->$")
       | [.a, .b, .c] | map(tonumber)] | last) as $p
   | $lines[] | capture("^<!-- waaagh:review (?<sha>[0-9a-f]{40}) (?<verdict>ship|fix-first|rethink) -->$") | . + {at: $at, id: $id, p: $p}]
  | sort_by(.at, .id)' <<<"$comments")
# When verdicts on SHA were posted. Unread: a second review of SHA counts as the first, which holds more.
posted=$(rd "repos/$repo/commits/$sha/statuses?per_page=100" |
  jq -c '[.[] | select(.context == "orchestrate/review") | .created_at]' 2>/dev/null) || posted='[]'
# The reviews before this one: of other commits, and of SHA where its status is posted. For `round` this one is
# still to come; for `check` it is the newest comment on SHA.
read -r round since < <(jq -r --arg s "$sha" --arg op "$op" --argjson posted "${posted:-[]}" '
  (if $op == "check" then (map(.sha == $s) | rindex(true)) else null end) as $i
  | (if $i == null then "9" else .[$i].at end) as $at
  | (if $i == null then . else .[:$i] end)
  | map(select(.sha != $s or (.at as $r | any($posted[]; . >= $r and . < $at))) | .sha)
  | "\(unique | length + 1) \(last // "-")"' <<<"$reviews")
holds=p1; ((round > 1)) || holds=p1,p2
if [[ "$op" == round ]]; then echo "round=$round since=$since holds=$holds"; exit 0; fi

read -r verdict p1 p2 < <(jq -r --arg s "$sha" 'map(select(.sha == $s)) | last | if . == null then "none - -"
  else "\(.verdict) \(.p[0] // "-") \(.p[1] // "-")" end' <<<"$reviews")
refuse() { echo "refused: $1"; exit 6; }
again="then post a new comment that ends with the counts line and <!-- waaagh:review $sha ship -->, and ask for --state success"
case "$state $verdict" in
  "success ship")
    [[ "$p1" == - || "$p1" == 0 ]] || refuse "the review of ${sha:0:9} says ship and counts $p1 p1: a p1 is fix-first" ;;
  "failure fix-first")
    [[ "$p1" != - ]] || refuse "the review of ${sha:0:9} has no line <!-- waaagh:findings p1=N p2=N p3=N -->. This is review $round of #$pr, which holds it for ${holds/,/ or } only. Post a new comment with the counts, then the review line"
    if ((round > 1 && p1 == 0)); then
      refuse "this is review $round of #$pr, and from the second on only a p1 holds it. File the p2 and p3 findings (review-limits.sh file), $again"
    elif ((p1 + p2 == 0)); then
      refuse "nothing in the review of ${sha:0:9} is a p1 or p2. File its p3 findings as one issue (review-limits.sh file), $again"
    fi ;;
esac
echo "allowed: round=$round $verdict p1=$p1 p2=$p2"
