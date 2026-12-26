#!/usr/bin/env bash
# The line "Decision: <id>", which names the owner decision that a pull request or an issue follows
# from (#849). Its form is specified in _decision_line.sh.
#
# Usage: decision-line.sh format ID...
#        decision-line.sh parse [FILE]
#        decision-line.sh of-issue --issue N [--repo OWNER/REPO]
#        decision-line.sh backfill [--since YYYY-MM-DD] [--repo OWNER/REPO]
#        decision-line.sh backfill --yes PLAN [--since YYYY-MM-DD] [--repo OWNER/REPO]
#   format    prints the line for each ID, to put in a pull request's body.
#   parse     prints the ids that the text in FILE (default stdin) names, one per line.
#   of-issue  prints the lines for the decisions issue N follows from: those its comments name, and
#             "#N" when an owner decision is recorded on N itself by a comment that names none.
#             Nothing when there is no decision. Only comments by an OWNER or MEMBER count; others
#             with such a line are named on stderr.
#   backfill  proposes the line for each pull request merged since DATE (default: 30 days ago, UTC)
#             whose issue has a decision that was recorded before the merge and that its body does not name:
#             "#P (issue #N): Decision: ID". An issue is one the body names after close, fix, resolve
#             or "part of". Dependabot's pull requests are left out: their bodies quote other projects.
#             It writes nothing; the last line is the plan's id and the command that applies it.
#             With --yes PLAN, and the owner's yes to that plan, it adds the lines at the end of each
#             body. Refused (exit 3) when the proposals are no longer that plan's.
# Exit: 0 ok | 2 usage, or not an id | 3 refused | 4 something could not be read (what was found is
#       still printed; nothing is written) | 5 a write failed (the others were made; run backfill again)
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_decision_line.sh
source "$here/_decision_line.sh"
orch_gh_priority normal

usage() { orch_usage >&2; exit 2; }
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
repo="" issue="" since="" yes=""
args=()
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 || usage ;;
    --issue) issue=${2:-}; shift 2 || usage ;;
    --since) since=${2:-}; shift 2 || usage ;;
    --yes) yes=${2:-}; [[ -n "$yes" ]] || usage; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    -*) echo "decision-line.sh: unknown argument: $1" >&2; exit 2 ;;
    *) args+=("$1"); shift ;;
  esac
done

# issue_decisions N [BEFORE]: the ids of the decisions that issue N's comments name, one per line; with
# BEFORE (an ISO time), only comments made before it. Exit 1 when they can't all be read.
issue_decisions() {
  local com
  com=$(orch_pages "repos/$repo/issues/$1/comments?per_page=100") || return 1
  jq -r --arg n "$1" "$ORCH_BY_OWNER_JQ$ORCH_DECISION_JQ"'[.[] | select((.body | decision_ids | length > 0) and (by_owner | not))
      | "\(.user.login // "unknown") (\(if (.author_association // "") == "" then "no association" else .author_association end))"] | unique
    | select(length > 0) | "decision-line.sh: ignored on #\($n): a Decision line whose author is not an OWNER or MEMBER: " + join(", ")' <<<"$com" >&2
  jq -r --arg n "$1" --arg before "${2:-}" "$ORCH_BY_OWNER_JQ$ORCH_DECISION_JQ"'
    [.[] | select(decides and ($before == "" or .created_at < $before)) | (if by_owner then .body | decision_ids else [] end) as $ids
      | if $ids != [] then $ids[]
        elif (.body // "") | test("^Owner decision \\([0-9]{4}-[0-9]{2}-[0-9]{2}\\)(, relayed)?: ") then "#" + $n else empty end]
    | reduce .[] as $i ([]; if index([$i]) then . else . + [$i] end) | .[]' <<<"$com"
}

# proposals: "P<TAB>N<TAB>ID" for each line a merged pull request's body lacks. Exit 4 when a read failed.
proposals() {
  local prs pr n at has ids i rc=0 said="" seen
  prs=$(orch_pages "repos/$repo/pulls?state=closed&sort=updated&direction=desc&per_page=100") || {
    rc=$?
    echo "decision-line.sh: the pull requests of $repo: $(orch_pages_why "$rc")" >&2
    ((rc == 5)) || return 4
    rc=4
  }
  # "PR<TAB>MERGED_AT<TAB>IDS ITS BODY NAMES<TAB>ISSUES", oldest first. A merge also updates a pull request.
  prs=$(jq -r --arg since "$since" --arg repo "$repo" "$ORCH_DECISION_JQ"'[.[] | select((.merged_at // "") >= $since and .merged_at != null and .user.login != "dependabot[bot]")
      | (.body // "") as $b
      | [$b | scan("(?i)(?:^|[^a-z0-9_-])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|part of):?[ \t]+([a-z0-9-]+/[a-z0-9._-]+)?#([1-9][0-9]*)")
          | select(.[0] == null or (.[0] | ascii_downcase) == ($repo | ascii_downcase)) | .[1]] as $n
      | select($n != []) | [.number, .merged_at, ($b | decision_ids | join(" ") | if . == "" then "-" else . end), ($n | unique | join(" "))]]
    | sort_by(.[0])[] | @tsv' <<<"$prs")
  while IFS=$'\t' read -r pr at has said; do
    [[ -n "$pr" ]] || continue
    seen=" $has "
    for n in $said; do
      ids=$(issue_decisions "$n" "$at") || { echo "decision-line.sh: the comments of #$n could not be read (for PR #$pr)" >&2; rc=4; continue; }
      for i in $ids; do
        [[ "$seen" != *" $i "* ]] || continue
        seen+="$i "
        printf '%s\t%s\t%s\n' "$pr" "$n" "$i"
      done
    done
  done <<<"$prs"
  return "$rc"
}

# add_lines P ID...: the lines at the end of pull request P's body as it is now, but none it already has.
add_lines() {
  local p=$1 body i has new=()
  shift
  body=$(orch_read_retry 3 gh api "repos/$repo/pulls/$p") || return 1
  jq -e 'type == "object" and has("body")' >/dev/null 2>&1 <<<"$body" || return 1
  has=" $(jq -r "$ORCH_DECISION_JQ"'.body | decision_ids | join(" ")' <<<"$body") "
  for i in "$@"; do [[ "$has" == *" $i "* ]] || new+=("$i"); done
  ((${#new[@]})) || return 0
  # What GitHub gave back, unchanged, then the lines as a paragraph. A body whose last block is not
  # closed would swallow them: then the parser does not find them, and nothing is written.
  body=$(jq -c --arg l "$(decision_lines "${new[@]}")" '{body: ((.body // "") | sub("[ \t\r\n]+$"; "") | if . == "" then $l else . + "\n\n" + $l end)}' <<<"$body")
  has=" $(jq -r "$ORCH_DECISION_JQ"'.body | decision_ids | join(" ")' <<<"$body") "
  for i in "${new[@]}"; do [[ "$has" == *" $i "* ]] || return 1; done
  gh api -X PATCH "repos/$repo/pulls/$p" --input - <<<"$body" >/dev/null 2>&1
}

backfill() {
  local plan rc=0 id p n i ids
  if [[ -z "$since" ]]; then since=$(orch_iso "$(($(orch_now) - 30 * 86400))" | cut -c1-10); fi
  plan=$(proposals) || rc=$?
  if [[ -z "$plan" ]]; then
    ((rc != 0)) || echo "nothing to propose: no pull request of $repo merged since $since lacks a decision of its issues"
    return "$rc"
  fi
  id=$(printf '%s\n%s\n' "$repo" "$plan" | cksum | cut -d' ' -f1)
  if [[ -z "$yes" ]]; then
    while IFS=$'\t' read -r p n i; do echo "#$p (issue #$n): Decision: $i"; done <<<"$plan"
    if ((rc != 0)); then echo "incomplete: not everything could be read, so there is no plan to apply; run it again"; return "$rc"; fi
    echo "plan $id: nothing was written. With the owner's yes: decision-line.sh backfill --repo $repo --since $since --yes $id"
    return 0
  fi
  if ((rc != 0)); then echo "decision-line.sh: not everything could be read; nothing written" >&2; return "$rc"; fi
  [[ "$yes" == "$id" ]] || { echo "decision-line.sh: the proposals are now plan $id, not $yes; nothing written. Show the owner the new ones (backfill --since $since)" >&2; return 3; }
  for p in $(cut -f1 <<<"$plan" | uniq); do
    ids=$(awk -F'\t' -v p="$p" '$1 == p { print $3 }' <<<"$plan")
    # shellcheck disable=SC2086  # ids hold no spaces
    if add_lines "$p" $ids </dev/null; then echo "#$p: added $(paste -sd' ' - <<<"$ids")"
    else echo "#$p: not written" >&2; rc=5; fi
  done
  return "$rc"
}

case "$cmd" in
  format) ((${#args[@]})) || usage
    decision_lines "${args[@]}"; exit ;;
  parse) ((${#args[@]} <= 1)) || usage
    jq -Rrs "$ORCH_DECISION_JQ"'decision_ids[]' ${args[@]+"${args[@]}"}; exit ;;
  of-issue) [[ "$issue" =~ ^[1-9][0-9]*$ ]] && ((${#args[@]} == 0)) || usage ;;
  backfill) ((${#args[@]} == 0)) && [[ -z "$since" || "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage ;;
  -h | --help) orch_usage; exit 0 ;;
  *) usage ;;
esac
repo=$(orch_repo "$repo")
if [[ "$cmd" == backfill ]]; then backfill; exit; fi
ids=$(issue_decisions "$issue") || { echo "decision-line.sh: the comments of #$issue could not be read" >&2; exit 4; }
# shellcheck disable=SC2086  # ids hold no spaces
[[ -z "$ids" ]] || decision_lines $ids
