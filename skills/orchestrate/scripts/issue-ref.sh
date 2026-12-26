#!/usr/bin/env bash
# Open PRs whose description names no issue (#848): every pull request body says `Fixes #N` (or another of GitHub's
# closing words) when it finishes its issue, or `Part of #N` when it is one of several. Without
# either, nothing links the work to its issue. It reports and holds nothing; merge-pass.sh runs it once per pass.
#
# Usage: issue-ref.sh [--repo OWNER/REPO] [--rows FILE]
#   --rows FILE  judge only the PRs in the rows of a pr-ready.sh run (its stdout), without its SKIP
#                rows; default every open PR that is no draft
# A reference is close(s|d), fix(es|ed), resolve(s|d) or "part of", an optional colon, then #N,
# OWNER/REPO#N or an issue's https://github.com link, in any case. Text in an HTML comment (a
# template's hint) or in code is none, and neither is an issue linked only in the sidebar.
# Dependabot's PRs are left out: they have no issue.
# Output, one line per PR without one, by number:
#   no-issue-ref #<pr> add "Fixes #N", or "Part of #N" when it is one of several
# Exit: 0 ok | 2 usage | 3 the open PRs or FILE could not be read (nothing printed)
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

repo="" rows_file=""
while (($#)); do
  case "$1" in
    --repo) repo=${2:?--repo needs OWNER/REPO}; shift 2 ;;
    --rows) rows_file=${2:?--rows needs a FILE}; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "issue-ref.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
repo=$(orch_repo "$repo")
only=null
if [[ -n "$rows_file" ]]; then
  [[ -f "$rows_file" && -r "$rows_file" ]] || { echo "issue-ref.sh: --rows $rows_file is not readable" >&2; exit 3; }
  only=$(awk -F'\t' '$1 ~ /^[0-9]+$/ && $2 != "SKIP" { print $1 }' "$rows_file" | jq -cs .)
  [[ "$only" != "[]" ]] || exit 0
fi
prs=$(orch_pages "repos/$repo/pulls?state=open&per_page=100") ||
  { echo "issue-ref.sh: the open PRs could not be read" >&2; exit 3; }
jq -r --argjson only "$only" '
  def names_issue: gsub("<!--.*?(-->|$)"; ""; "m") | gsub("```.*?(```|$)"; ""; "m") | gsub("`[^`\n]*`"; "")
    | test("\\b(close[sd]?|fix(e[sd])?|resolve[sd]?|part of)\\s*:?\\s+(([\\w.-]+/[\\w.-]+)?#|https://github\\.com/[\\w.-]+/[\\w.-]+/issues/)[0-9]+"; "i");
  sort_by(.number)[] | .number as $n
  | select(if $only == null then .draft != true else ($only | index([$n])) end)
  | select(((.user.login // "") | startswith("dependabot")) or ((.head.ref // "") | startswith("dependabot/")) | not)
  | select(.body // "" | names_issue | not)
  | "no-issue-ref #\($n) add \"Fixes #N\", or \"Part of #N\" when it is one of several"' <<<"$prs"
