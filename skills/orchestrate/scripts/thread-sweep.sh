#!/usr/bin/env bash
# Find review threads that already carry an answer and resolve them from the local orchestrator.
# Cloud repair sessions can reply on a thread but cannot resolve it (no GraphQL; the REST resolve
# route is denied as an external write), so they reply and the orchestrator resolves afterwards
# (see ../thread-resolution.md).
#
# Usage: thread-sweep.sh scan [--pr N] [--summary] [--repo OWNER/REPO]
#        thread-sweep.sh resolve --pr N [--dry-run] [--repo OWNER/REPO]
#   scan     read-only. One TSV row per unresolved, current (not outdated) review thread on every
#            open PR, or on PR N:   pr  thread-id  answer  ref  url
#            Only threads that count (_threads.sh) are answered, open or stalled, judged by the comments
#            of people who count: a stranger's comment neither reopens nor answers a thread.
#            answer: ignored  a thread by somebody who doesn't count: nothing to do but tell the
#                           owner; ref is who started it, "login (ASSOCIATION)"
#                  | unclear  a stranger's thread whose latest trusted reply begins like an answer but is
#                           not an exact one (_threads.sh): no repair, no resolve, a person has to look;
#                           ref is who replied, url the reply
#                  | issue  the last reply links an issue (`#N` or an issues/N URL; not the PR itself)
#                  | fix    the last reply names a commit of the PR (a 7-40 hex sha or a commit URL)
#                  | declined  an optional finding answered without a fix (#257): the starter's
#                           comment carries an optional marker (review-followup.sh list) and the
#                           last reply starts "Optional" or "Declined" (review-followup.sh
#                           decline writes "Optional, not fixed: <reason>"); ref `optional`
#                  | stalled  our own account replied last, after the PR's newest own commit, and
#                           the reply names neither: an "agreed, proposed fix" reply with no push
#                           (#209). A GitHub update-branch merge (two parents, committer
#                           noreply@github.com) is not a push of a fix and does not count (#242).
#                           A reply that starts "Disagree" is a stated disagreement and stays open.
#                           Our account is ORCHESTRATE_SELF_LOGIN, else `gh api user`, read only
#                           when such a reply exists (a failed read leaves the thread open)
#                  | open   no reply yet, the thread's starter spoke last, or the reply names neither,
#                           or it goes on "but", "however", "except", "still" ... right after the commit or issue
#            Last line, on stderr (with --summary, the only line, on stdout):
#              threads unresolved=<n> answered=<n> resolve-now=#a,#b|- repair=#c|- [stalled=#d,...] [ignored=#e,...] [unclear=#f,...]
#            resolve-now: every unresolved thread on the PR is answered, so resolving them is all it
#            needs (not a repair target). repair: at least one thread is open or stalled. stalled
#            (only when there is one): PRs with a stalled thread, which no session is still working
#            on: send a repair, do not wait. ignored (only when there is one): PRs with an ignored
#            thread, which unresolved= does not count; unclear, likewise, those with an unclear one. "reply-ignored #<pr> ..." lines before it (stderr) name
#            comments, in threads that count, by people who may be members.
#   resolve  resolve each answered thread on PR N with thread-resolve.sh (no new reply: the answer
#            is already on the thread); open, stalled, unclear and ignored threads are left alone. Prints
#            thread-resolve.sh's lines, then "pr=<n> resolved=<n> open=<n> failed=<n> [ignored=<n>] [unclear=<n>]".
# GraphQL first; where GitHub refuses it (Claude Code cloud sessions) the same scan runs over REST
# (orch_gh_api / orch_gh_refused in _lib.sh, ORCHESTRATE_GH_API=auto|rest|graphql): the open PRs
# from gh-rest-pr.sh list, each PR's threads from gh-rest-pr.sh thread-nodes (ccr/review_threads,
# pulls/<n>/comments, pulls/<n>/commits, pulls/<n>; every page). Same answers; the
# thread-id column is then the REST id of the thread's first comment, which thread-resolve.sh
# resolves over REST.
# Exit: 0 ok | 2 usage | 4 a read failed | 5 a resolve failed (rerun finishes it) |
#       9 a resolve's outcome is unknown (rerun reconciles).
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_threads.sh
source "$here/_threads.sh"
orch_gh_priority normal

usage() { orch_usage; }
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
repo="" pr="" summary=no dry=no
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --pr) pr=$2; shift 2 ;;
    --summary) summary=yes; shift ;;
    --dry-run) dry=yes; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "thread-sweep.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$cmd" in
  scan) [[ -z "$pr" || "$pr" =~ ^[0-9]+$ ]] || { usage >&2; exit 2; } ;;
  resolve) [[ "$pr" =~ ^[0-9]+$ ]] || { usage >&2; exit 2; } ;;
  -h | --help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
api=$(orch_gh_api thread-sweep.sh) || exit 2
repo=$(orch_repo "$repo")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

tnode="id isResolved isOutdated starter: comments(first:1){nodes{$ORCH_COMMENT_FIELDS}}
    latest: comments(last:1){totalCount nodes{$ORCH_COMMENT_FIELDS}}"
fields="number author{login __typename} isCrossRepository
  commits(last:100){nodes{commit{oid committedDate parents{totalCount} committer{email}}}}
  reviewThreads(first:100){pageInfo{hasNextPage endCursor} nodes{$tnode}}"
# all_threads < PRS -> the same pull request nodes with every page of their review threads.
all_threads() {
  local all n cursor page last
  all=$(cat)
  while IFS=$'\t' read -r n cursor; do
    last=""
    while [[ -n "$cursor" ]]; do
      [[ "$cursor" != "?" && "$cursor" != "$last" ]] || return 1   # more threads, and no way to them
      last=$cursor
      # shellcheck disable=SC2016  # GraphQL variables, not shell expansions
      page=$("$here/gh-read.sh" --json --tries 3 -- api graphql -F owner="${repo%%/*}" -F name="${repo##*/}" -F pr="$n" -f cursor="$cursor" \
        -f query='query($owner:String!,$name:String!,$pr:Int!,$cursor:String!){repository(owner:$owner,name:$name){
          pullRequest(number:$pr){reviewThreads(first:100,after:$cursor){pageInfo{hasNextPage endCursor} nodes{'"$tnode"'}}}}}' 2>"$work/err" </dev/null) || return
      page=$(jq -ce '.data.repository.pullRequest.reviewThreads | select((.nodes | type) == "array")' <<<"$page") || return 1
      all=$(jq -c --argjson n "$n" --slurpfile p <(printf '%s\n' "$page") 'map(if .number == $n then .reviewThreads.nodes += $p[0].nodes else . end)' <<<"$all")
      cursor=$(jq -r '.pageInfo | if .hasNextPage then .endCursor // "?" else "" end' <<<"$page")
    done
  done < <(jq -r '.[] | select(.reviewThreads.pageInfo.hasNextPage) | "\(.number)\t\(.reviewThreads.pageInfo.endCursor // "?")"' <<<"$all")
  printf '%s\n' "$all"
}
# prs_graphql -> a JSON array of pull request nodes (every open PR, or PR $pr). A failed read
# returns gh-read.sh's exit code, with its stderr in $work/err.
prs_graphql() {
  local page cursor="" first=yes all="[]" args
  if [[ -n "$pr" ]]; then
    page=$("$here/gh-read.sh" --json --tries 3 -- api graphql -F owner="${repo%%/*}" -F name="${repo##*/}" \
      -F pr="$pr" -f query="query(\$owner:String!,\$name:String!,\$pr:Int!){repository(owner:\$owner,name:\$name){
        pullRequest(number:\$pr){$fields}}}" 2>"$work/err") || return
    page=$(jq -ce '.data.repository.pullRequest | select(.reviewThreads.nodes | type == "array") | [.]' <<<"$page") || return
    all_threads <<<"$page"
    return
  fi
  while [[ "$first" == yes || -n "$cursor" ]]; do
    first=no
    args=(-F owner="${repo%%/*}" -F name="${repo##*/}" -f query="query(\$owner:String!,\$name:String!,\$cursor:String){
      repository(owner:\$owner,name:\$name){pullRequests(states:OPEN,first:25,after:\$cursor){
        pageInfo{hasNextPage endCursor} nodes{$fields}}}}")
    [[ -z "$cursor" ]] || args+=(-f cursor="$cursor")
    page=$("$here/gh-read.sh" --json --tries 3 -- api graphql "${args[@]}" 2>"$work/err") || return
    jq -e '.data.repository.pullRequests.nodes | type == "array"' >/dev/null 2>&1 <<<"$page" || return 1
    all=$(jq -c --slurpfile p <(printf '%s\n' "$page") '. + $p[0].data.repository.pullRequests.nodes' <<<"$all")
    cursor=$(jq -r '.data.repository.pullRequests.pageInfo | if .hasNextPage then (.endCursor // "") else "" end' <<<"$page")
  done
  all_threads <<<"$all"
}

# prs_rest -> the same array over REST: the open PRs (gh-rest-pr.sh list), then each one's threads
# with their comments and commits (gh-rest-pr.sh thread-nodes).
prs_rest() {
  local nums n
  if [[ -n "$pr" ]]; then nums=$pr
  else nums=$(orch_rest_pr list --repo "$repo" | jq -r '.[].number') || return 1; fi
  : >"$work/nodes"
  for n in $nums; do
    orch_rest_pr thread-nodes --repo "$repo" --pr "$n" >>"$work/nodes" || return 1
  done
  jq -sc . "$work/nodes"
}

# prs_json -> the array: GraphQL first (orch_gh_api), REST when GitHub refuses GraphQL.
prs_json() {
  local rc=0 out
  if [[ "$api" == graphql ]]; then
    out=$(prs_graphql) || rc=$?
    if ((rc == 0)); then echo "$out"; return; fi
    orch_gh_refused "$rc" "$(cat "$work/err")" || return 1
  fi
  prs_rest
}

unreadable() {
  echo "thread-sweep: review threads${pr:+ of PR $pr} could not be read" >&2
  [[ "$summary" == no ]] || echo "threads unknown"
  exit 4
}
prs=$(prs_json) || unreadable
# Which threads count, and from which comment (_threads.sh). Only unresolved, current ones remain.
prs=$(jq -c 'map({number, commits, own: (. | if .isCrossRepository then "" else (.author | if . == null then "" elif .__typename == "Bot" then "\(.login)[bot]" else .login end) end), threads: .reviewThreads.nodes})' <<<"$prs" |
  orch_threads "$repo") || unreadable
! jq -e 'any(.[].threads[]; .unread)' >/dev/null <<<"$prs" || unreadable

# The jq definitions both passes below share. epoch: an ISO time as epoch seconds, null when absent
# or unparsable. head: the epoch of the PR's newest own commit, 0 without one: a commit with two
# parents committed by GitHub (noreply@github.com) is an update-branch merge, which moves the head
# without anyone writing (#242), so it is skipped (the API carries no tree to check it the way
# orch_update_merge in _lib.sh does). answered: somebody who counts replied, and not the one who
# started the thread. late: that reply came after that commit, so whoever wrote it pushed nothing since.
defs="$ORCH_THREAD_JQ"'
  def epoch: if type == "string" then (try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch null) else null end;
  def update_merge: (.commit.parents.totalCount // 0) == 2 and (.commit.committer.email // "") == "noreply@github.com";
  def head: [(.commits.nodes // [])[] | select(update_merge | not) | (.commit.committedDate // null | epoch) // 0] | max // 0;
  def answered: .replied and ((.last | login) != (.lead | login));
  def late($h): answered and ((.last.createdAt | epoch) // -1) > $h;'

# Our own login, read only when some current thread has a late reply: an agreed but unpushed reply
# is ours, and a reply from anyone else is not a stalled session of ours.
self=""
if jq -e "$defs"' any(.[]; head as $h | any(.threads[]; late($h)))' >/dev/null 2>&1 <<<"$prs"; then
  self=${ORCHESTRATE_SELF_LOGIN:-}
  if [[ -z "$self" ]]; then
    self=$("$here/gh-read.sh" --json --tries 3 -- api user 2>/dev/null | jq -r '.login // empty' 2>/dev/null) || self=""
  fi
  self=${self%\[bot\]}
fi

# One TSV row per unresolved, current thread.
# The optional-finding markers: the same pattern as review-followup.sh's optional_re.
optional_re='🟡|🟣|\(optional\)|<!--\s*severity:\s*(nit|optional|pre-existing)\s*-->'
rows=$(jq -r --arg self "$self" --arg re "$optional_re" "$defs"'
  # objects: "Fixed in abc1234 but Windows still fails": the commit or issue is named and the point stands.
  # Under the marker the reply is an answer whatever its words.
  def objects: (own_lines.mark | not) and ((.body // "")
    | test("(?:\\b[0-9a-f]{7,40}\\b|#[0-9]+|/issues/[0-9]+)[`)\\]]*[ \\t,;.:]*(?:but|however|except|although|though|yet|still)\\b"; "i"));
  def answer($n; $oids; $h):
    (.last // .answer // {}) as $l
    | if .unsure or (.lead == null and .answer == null) then ["ignored", .by] elif .doubt then ["unclear", (.last | by_whom)]
      elif .lead != null and (.strange or (answered | not) or ($l | objects)) then ["open", "-"]
      else ($l.body // "") as $b
      | ([$b | (scan("(?:^|[^\\w&/])#([0-9]+)"), scan("/issues/([0-9]+)")) | .[0]
          | select(. != ($n | tostring))] | first) as $iss
      | ([$b | scan("\\b[0-9a-fA-F]{7,40}\\b") | ascii_downcase | . as $s
          | select(any($oids[]; startswith($s)))] | first) as $sha
      | if $iss then ["issue", "#\($iss)"] elif $sha then ["fix", $sha[0:12]]
        elif .lead == null then ["ignored", .by]
        elif ((.lead.body // "") | test($re; "i"))
          and ($b | test("^[\\s*_>]*(optional|declined)\\b"; "i")) then ["declined", "optional"]
        elif $self != "" and ($l | login) == ($self | ascii_downcase) and late($h)
          and ($b | test("^[\\s*_>]*disagree"; "i") | not) then ["stalled", "-"]
        else ["open", "-"] end
      end;
  .[] | .number as $n | [(.commits.nodes // [])[] | .commit.oid] as $oids | head as $h
  | .threads[] | [$n, .id] + answer($n; $oids; $h) + [if .doubt then .last.url // .at else .lead.url // .at end] | @tsv' <<<"$prs")

summary_line=$(awk -F'\t' '
  $3 == "ignored" { if (!($1 in ig)) { ig[$1] = 1; il = il (il == "" ? "" : ",") "#" $1 }; next }
  $3 == "unclear" { if (!($1 in uc)) { uc[$1] = 1; ul = ul (ul == "" ? "" : ",") "#" $1 }; next }
  NF >= 5 { u++; if (!($1 in seen)) { seen[$1] = 1; order[++k] = $1 }
            if ($3 == "open" || $3 == "stalled") open[$1]++; else a++
            if ($3 == "stalled" && !($1 in st)) { st[$1] = 1; sl = sl (sl == "" ? "" : ",") "#" $1 } }
  END {
    now = ""; rep = ""
    for (i = 1; i <= k; i++) { p = order[i]
      if (open[p] > 0) rep = rep (rep == "" ? "" : ",") "#" p
      else now = now (now == "" ? "" : ",") "#" p }
    printf "threads unresolved=%d answered=%d resolve-now=%s repair=%s%s%s%s\n", u, a, (now == "" ? "-" : now), (rep == "" ? "-" : rep), (sl == "" ? "" : " stalled=" sl), (il == "" ? "" : " ignored=" il), (ul == "" ? "" : " unclear=" ul)
  }' <<<"$rows")

if [[ "$cmd" == scan ]]; then
  if [[ "$summary" == yes ]]; then orch_threads_ignored "$prs" >&2; echo "$summary_line"; exit 0; fi
  awk 'NF' <<<"$rows"
  orch_threads_ignored "$prs" | sed -E '/^thread-(ignored|unclear) /d' >&2   # those are rows
  echo "$summary_line" >&2
  exit 0
fi

# ---- resolve -----------------------------------------------------------------------------------
resolved=0 open=0 failed=0 ignored=0 unclear=0 rc=0
while IFS=$'\t' read -r n id answer _ref _url; do
  [[ -n "$id" ]] || continue
  if [[ "$answer" == ignored ]]; then ignored=$((ignored + 1)); continue; fi
  if [[ "$answer" == unclear ]]; then unclear=$((unclear + 1)); continue; fi
  if [[ "$answer" == open || "$answer" == stalled ]]; then open=$((open + 1)); continue; fi
  args=(--repo "$repo" --pr "$pr" --thread "$id")
  [[ "$dry" == no ]] || args+=(--dry-run)
  r=0
  "$here/thread-resolve.sh" "${args[@]}" </dev/null || r=$?
  case "$r" in
    0) resolved=$((resolved + 1)) ;;
    9) failed=$((failed + 1)); rc=9 ;;
    *) failed=$((failed + 1)); ((rc == 9)) || rc=5 ;;
  esac
done <<<"$rows"
echo "pr=$pr resolved=$resolved open=$open failed=$failed$( ((ignored == 0)) || echo " ignored=$ignored")$( ((unclear == 0)) || echo " unclear=$unclear")"
exit "$rc"
