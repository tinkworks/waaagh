#!/usr/bin/env bash
# Mechanical blocker check before any lane or cloud dispatch: is an issue blocked by an open issue?
# Reads GitHub's native "blocked by" dependencies and "Blocked by #N" lines in the issue body and in
# comments by an owner or member of the repository or its GitHub App, and looks up each referenced issue's state.
# Read-only; every read goes through gh-read.sh.
#
# Usage: open-blockers.sh [--repo OWNER/REPO] [--unnamed] <issue>...
#   <issue>  an issue number (a leading # is accepted)
#   --unnamed  after the line of an issue that could be read, also print what it says it is "blocked by"
#            without an issue number of this repository ("Blocked by the upstream 2.0 release",
#            OWNER/REPO#N), which no lookup here covers: "<n> names no issue: TEXT", one line each. From the
#            body and the comments that count, and from those whose author is unclear. Under a "Blocked by"
#            heading it is the next line, whatever it names. "none" and "nothing" are no blocker. The exit code stays the same.
# Sources, per issue:
#   GET repos/{o}/{r}/issues/{n}/dependencies/blocked_by   open entries (other repositories too)
#   body lines containing "blocked by" (any case, "Blocked by: #12, #13" too): each #N, or
#   https://github.com/OWNER/REPO/issues/N of this repository, after the phrase on that line;
#   each one's state is looked up (a reference that does not exist is not a blocker)
#   the same lines in comments whose author_association is OWNER or MEMBER, or by the App (#672: ORCHESTRATE_APP_LOGIN,
#   default tinkworks-bot[bot] on a tinkworks repository, else waaagh-bot[bot]); a comment
#   by anyone else states no blocker, and stderr says it was ignored. One by a COLLABORATOR or CONTRIBUTOR, or with no
#   association, may be a member's whose membership the token can't see: while the issue it names
#   is open (and nothing else blocks), the result is unreadable, not clear. An owner then links the blocker,
#   repeats the line, or deletes the comment. GET repos/{o}/{r}/issues/{n}/comments, read only when the issue has
#   comments: every page, to ORCHESTRATE_COMMENT_PAGES (20) of 100. Past that, or when a page fails,
#   the result is unreadable (or BLOCKED, by a blocker found before the cap), never clear
# Output, one line per issue, in argument order:
#   <n> BLOCKED by #a #b       open blockers (OWNER/REPO#c for another repository)
#   <n> clear                  no open blocker
#   <n> unreadable <what>      the issue, its dependencies, its comments or a referenced issue
#                              could not be read, or the author of a blocker comment is unclear
# Exit: 0 all clear | 2 usage | 3 at least one blocked (none unreadable) | 4 at least one unreadable
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# The caller's budget priority when it declared one (issue-candidates.sh sweep runs it at low).
caller_priority=${GH_BUDGET_PRIORITY:-}
orch_gh_priority normal
[[ -z "$caller_priority" ]] || orch_gh_priority "$caller_priority"

repo="" unnamed=no issues=()
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --unnamed) unnamed=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    -*) echo "open-blockers.sh: unknown argument: $1" >&2; exit 2 ;;
    *) n=${1#\#}
       [[ "$n" =~ ^[0-9]+$ ]] || { echo "open-blockers.sh: not an issue number: $1" >&2; exit 2; }
       issues+=("$n"); shift ;;
  esac
done
((${#issues[@]})) || { orch_usage >&2; exit 2; }
repo=$(orch_repo "$repo")

ghr() { "$here/gh-read.sh" --json -- "$@"; }   # bounded, typed, read-only
blocker_app=""; orch_app_login_into blocker_app "$repo"   # besides owners and members, the one comment author whose blocker lines count
work=$(mktemp -d "${TMPDIR:-/tmp}/open-blockers.XXXXXX")
trap 'rm -rf "$work"' EXIT
: >"$work/states"   # cache: "<n> <state>" per issue read in this run

# state_of N -> open | closed | missing (does not exist); exit 1 when it cannot be read.
state_of() {
  local s rc=0
  s=$(awk -v n="$1" '$1 == n { print $2; exit }' "$work/states")
  if [[ -z "$s" ]]; then
    s=$(ghr api "repos/$repo/issues/$1" 2>/dev/null | jq -r '.state // empty') || rc=$?
    if ((rc == 3)); then s=missing; elif ((rc != 0)) || [[ -z "$s" ]]; then return 1; fi
    echo "$1 $s" >>"$work/states"
  fi
  echo "$s"
}

# The jq rules for a "Blocked by" line. unnegated: "no longer blocked by #N" (or "not", or the contraction)
# states no blocker; anything less clear blocks. own_refs($re): the issues of the repository $re it names.
BLOCKED_JQ='def unnegated: gsub("\\b(no longer|not|isn.t)\\s+blocked\\s+by\\b([:\\s]*(issues?\\b)?[:\\s]*#?[0-9]+(\\s*(,|and|&)\\s*#?[0-9]+)*|[:\\s]*\\S*)"; ""; "i");
  def blocked_by: select(test("\\bblocked\\s+by\\b"; "i")) | sub("^.*?\\bblocked\\s+by\\b"; ""; "i");
  def own_refs($re): [scan("(?:^|[^\\w/])#(\\d+)\\b") | .[0]] + [scan("github\\.com/" + $re + "/issues/(\\d+)"; "i") | .[0]];'

# refs_in N <<< JSON array of texts -> the issues of this repository the "Blocked by" lines name, but N.
refs_in() {
  jq -r --arg repo "$repo" --argjson self "$1" "$BLOCKED_JQ"'
  ($repo | gsub("\\."; "\\.")) as $re
  | [.[] | split("\n")[] | unnegated | blocked_by | own_refs($re)[]
     | tonumber | select(. != $self)] | unique | .[]'
}

# unnamed_in <<< JSON array of texts -> what their "Blocked by" lines name that refs_in can't look up.
unnamed_in() {
  jq -r --arg repo "$repo" "$BLOCKED_JQ"'
  ($repo | gsub("\\."; "\\.")) as $re
  | [.[] | gsub("<!--[\\s\\S]*?-->"; "") | split("\n") as $l | range($l | length) as $i | $l[$i] | unnegated | blocked_by
     | if test("\\w") then select(own_refs($re) == []) else first($l[$i + 1:][] | select(test("\\w"))) end
     | gsub("[\\t\\r]"; " ") | gsub("^[\\s:*_>-]+|\\s+$"; "")
     | select(test("^(none|nothing|nobody|no one|no issues?|n/a)\\b"; "i") | not) | .[0:80]] | unique | .[]'
}

# others_lines: the comments in $comments that say "blocked by" but whose author doesn't count, one JSON object a line.
others_lines() {
  jq -c --arg app "$blocker_app" "$ORCH_BY_OWNER_JQ"'.[]? | select(trusted_author($app) | not)
    | select((.body // "") | test("blocked\\s+by"; "i"))' <<<"$comments"
}

any_blocked=no any_unreadable=no
for n in "${issues[@]}"; do
  if ! issue=$(ghr api "repos/$repo/issues/$n" 2>/dev/null); then
    echo "$n unreadable issue"; any_unreadable=yes; continue
  fi
  echo "$n $(jq -r .state <<<"$issue")" >>"$work/states"
  # Native dependencies; a repository without the feature answers 404, which means none.
  rc=0 deps=$(ghr api "repos/$repo/issues/$n/dependencies/blocked_by?per_page=100" 2>/dev/null) || rc=$?
  if ((rc == 3)); then deps='[]'
  elif ((rc != 0)); then echo "$n unreadable dependencies"; any_unreadable=yes; continue
  fi
  blockers=$(jq -r --arg repo "$repo" '.[] | select(.state == "open")
    | (.repository_url // "" | sub("^.*/repos/"; "")) as $r
    | if $r == "" or ($r | ascii_downcase) == ($repo | ascii_downcase) then "#\(.number)" else "\($r)#\(.number)" end' <<<"$deps")
  known=$(jq -r --arg repo "$repo" '.[] | (.repository_url // "" | sub("^.*/repos/"; "")) as $r
    | select($r == "" or ($r | ascii_downcase) == ($repo | ascii_downcase)) | .number' <<<"$deps")
  # Comments by an owner, a member or the App: a blocker stated there counts like one in the body (#672).
  texts=$(jq -c '[.body // ""]' <<<"$issue") comments='[]' rc=0
  if [[ "$(jq -r 'if (.comments | type) == "number" and .comments > 0 then "yes" else "no" end' <<<"$issue")" == yes ]]; then
    comments=$(orch_pages "repos/$repo/issues/$n/comments?per_page=100") || rc=$?
    if ((rc != 0 && rc != 5)); then echo "$n unreadable comments"; any_unreadable=yes; continue; fi
    texts=$(jq -c --argjson t "$texts" --arg app "$blocker_app" "$ORCH_BY_OWNER_JQ"'$t + [.[]? | select(trusted_author($app)) | .body // ""]' <<<"$comments")
  fi
  # Body and comment references not already answered by the dependency list.
  refs=$(refs_in "$n" <<<"$texts")
  unreadable=""
  for m in $refs; do
    grep -qx "$m" <<<"$known" && continue
    if ! s=$(state_of "$m"); then unreadable="#$m"; break; fi
    [[ "$s" != open ]] || blockers+=$'\n'"#$m"
  done
  if [[ -n "$unreadable" ]]; then echo "$n unreadable $unreadable"; any_unreadable=yes; continue; fi
  # Blocker lines that don't count: named on stderr, and one by an unclear author keeps the issue from
  # being clear while the issue it names is open.
  unclear=""
  while IFS= read -r c; do
    [[ -n "$c" ]] || continue
    named=$(jq -c '[.body // ""]' <<<"$c" | refs_in "$n")
    [[ -n "$named" ]] || continue
    IFS=$'\t' read -r who assoc hold <<<"$(jq -r "$ORCH_BY_OWNER_JQ"'[.user.login // "unknown", (if (.author_association // "") == "" then "no association" else .author_association end), unclear_author] | @tsv' <<<"$c")"
    echo "open-blockers.sh: #$n: ignored \"Blocked by\" #${named//$'\n'/ #} in a comment by $who ($assoc)" >&2
    [[ "$hold" == true && -z "$unclear" ]] || continue
    for m in $named; do
      if s=$(state_of "$m") && [[ "$s" != open ]]; then continue; fi
      unclear="comment by $who ($assoc) naming #$m"; break
    done
  done < <(others_lines)
  list=$(awk 'NF && !seen[$0]++' <<<"$blockers" | tr '\n' ' ' | sed 's/ $//')
  if [[ -n "$list" ]]; then echo "$n BLOCKED by $list"; any_blocked=yes
  elif ((rc == 5)); then echo "$n unreadable comments ($(orch_pages_why 5))"; any_unreadable=yes
  elif [[ -n "$unclear" ]]; then echo "$n unreadable $unclear"; any_unreadable=yes
  else echo "$n clear"; fi
  [[ "$unnamed" == no ]] || jq -c --argjson t "$texts" --arg app "$blocker_app" "$ORCH_BY_OWNER_JQ"'
    $t + [.[]? | select((trusted_author($app) | not) and unclear_author) | .body // ""]' <<<"$comments" | unnamed_in | sed "s/^/$n names no issue: /"
done
if [[ "$any_unreadable" == yes ]]; then exit 4; fi
if [[ "$any_blocked" == yes ]]; then exit 3; fi
exit 0
