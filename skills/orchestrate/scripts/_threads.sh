# shellcheck shell=bash
# Whose review threads count. Source, do not execute; _lib.sh comes first.
#
# On a public repository anyone can open a review thread. A thread starts a repair, blocks a merge or
# steers a worker only from its first comment that counts:
# - its first comment, when that is by an OWNER or MEMBER (author_association), the repository's App,
#   the configured review bot (orch_review_bot_into) or the pull request's own author, if the pull
#   request's branch is in this repository (it was opened by someone with write access: cloud workers
#   open theirs under the owner's login, which a cloud token may show as CONTRIBUTOR);
# - else the first later comment by an OWNER, a MEMBER or that author which is not one of the replies
#   that settle a thread ("fixed in", "follow-up #", "Disagree", "Optional", "Declined", or one
#   thread-resolve.sh posted). Everything the owner writes there otherwise is taken as a request.
# Any other thread is ignored, and named with its author and link. So is a later comment by an author
# who may be a member this token can't see (unclear_author in _lib.sh): not obeyed, never dropped.
# The GraphQL and the REST readers both judge with orch_threads, so they agree.

# The comment fields orch_threads needs, for a GraphQL query.
# shellcheck disable=SC2034  # read by the scripts that source this file
ORCH_COMMENT_FIELDS='author{login __typename} authorAssociation createdAt url body'

# is($login): this comment is by that account. "x[bot]" (or gh's "app/x") is the App x only, never a
# user who took the name x: GraphQL drops the suffix, so the author's type decides.
# shellcheck disable=SC2016  # jq variables, not shell expansions
ORCH_THREAD_JQ="$ORCH_BY_OWNER_JQ"'
  def bare: sub("^app/"; "") | sub("\\[bot\\]$"; "");
  def login: (.author.login // .user.login // "") | ascii_downcase;
  def is($who): ($who | ascii_downcase) as $w | login as $l | $w != "" and $l != ""
    and (if ($w | bare) == $w then $l == $w else (.author.__typename // .user.type // "") == "Bot" and ($l | bare) == ($w | bare) end);
  def counts($t): by_owner or is($t.app) or is($t.bot) or is($t.own);
  def settles: (.body // "") | test("^[\\s*_>]*(disagree|optional|declined|fixed in|follow-up #)"; "i") or contains("<!-- waaagh:reply ");
  def by_whom: "\(if login == "" then "unknown" else (.author.login // .user.login) end) (\((.authorAssociation // .author_association // "") | if . == "" then "no association" else . end))";
  def total: .latest.totalCount // .comments.totalCount;
  # The comments the thread already carries, null when some are missing.
  def held: total as $n | ([.starter.nodes[]?] + (if $n == 2 then [.latest.nodes[]?] else [] end)) as $ends
    | if $n == null or $n < 1 then null
      elif ((.comments.nodes // []) | length) == $n and (.comments.nodes[0] | has("author")) then .comments.nodes
      elif $n <= 2 and ($ends | length) == $n then $ends else null end;
  # A two-comment thread read without bodies needs them when the second one may be a request.
  def enough($t): held as $c | $c != null and (($c | length) == 1 or ($c[0] | counts($t)) or ($c[1] | has("body")));
  def current: (.isResolved | not) and (.isOutdated | not);
  def who_counts($app; $bot): {app: $app, bot: $bot, own: (.own // "")};'

# orch_threads OWNER/REPO: a JSON array of {number, own, threads} on stdin, own being the pull request
# author's login when its branch is in this repository, else "", and threads review thread nodes (GraphQL
# names: id isResolved isOutdated, with starter: comments(first:1){..} latest: comments(last:1){totalCount
# ..}, or comments{totalCount nodes}, each comment with the fields above; gh-rest-pr.sh thread-nodes gives
# the same). Prints the array with only the unresolved, current threads, each with
#   lead     the comment it counts from; null when it is ignored
#   last     the last comment, from lead on, by somebody who counts (lead itself when nobody replied)
#   replied  whether last is a later comment than lead
#   by, at   the thread's author, "login (ASSOCIATION)", and the link to its first comment
#   unclear  [{by, at}]: the comments that don't count, by authors who may be members
#   unread   true when its comments could not all be read: the thread is then neither there nor not there
# Comments the nodes lack are read here (GraphQL, every page). Exit 1 when the input is not such an array.
orch_threads() {
  local _orch_d _orch_app _orch_bot _orch_ids _orch_page _orch_q _orch_id _orch_cur _orch_last _orch_rc=0
  _orch_d=$(mktemp -d "${TMPDIR:-/tmp}/orch-threads.XXXXXX")
  orch_app_login_into _orch_app "$1"; orch_review_bot_into _orch_bot
  cat >"$_orch_d/in"; : >"$_orch_d/got"
  if _orch_ids=$(jq -r --arg app "$_orch_app" --arg bot "$_orch_bot" "$ORCH_THREAD_JQ"'
      .[] | who_counts($app; $bot) as $t | .threads[] | select(current and (enough($t) | not))
      | .id // "" | select(test("^[A-Za-z0-9_=-]+$"))' "$_orch_d/in"); then
    while [[ -n "$_orch_ids" ]]; do   # 50 threads per query
      _orch_page=$(awk 'NR <= 50 { printf "%s\"%s\"", (NR > 1 ? "," : ""), $0 }' <<<"$_orch_ids")
      _orch_ids=$(awk 'NR > 50' <<<"$_orch_ids")
      _orch_q="query{nodes(ids:[$_orch_page]){... on PullRequestReviewThread{id comments(first:100){pageInfo{hasNextPage endCursor} nodes{$ORCH_COMMENT_FIELDS}}}}}"
      orch_read_retry 3 gh api graphql -f query="$_orch_q" </dev/null |
        jq -c '.data.nodes[]? | select(.id != null and (.comments.nodes | type) == "array")
          | {id, nodes: .comments.nodes, next: (.comments.pageInfo | if .hasNextPage then .endCursor // "?" else "" end)}' >>"$_orch_d/got" 2>/dev/null || true
    done
    while IFS=$'\t' read -r _orch_id _orch_cur; do   # threads of more than 100 comments
      _orch_last=""
      while [[ -n "$_orch_cur" && "$_orch_cur" != "?" && "$_orch_cur" != "$_orch_last" ]]; do
        _orch_last=$_orch_cur
        # shellcheck disable=SC2016  # GraphQL variables, not shell expansions
        _orch_page=$(orch_read_retry 3 gh api graphql -F id="$_orch_id" -f cursor="$_orch_cur" -f query='query($id:ID!,$cursor:String!){
          node(id:$id){... on PullRequestReviewThread{id comments(first:100,after:$cursor){pageInfo{hasNextPage endCursor} nodes{'"$ORCH_COMMENT_FIELDS"'}}}}}' </dev/null |
          jq -ce '.data.node | select((.comments.nodes | type) == "array")
            | {id, nodes: .comments.nodes, next: (.comments.pageInfo | if .hasNextPage then .endCursor // "?" else "" end)}' 2>/dev/null) || break
        printf '%s\n' "$_orch_page" >>"$_orch_d/got"
        _orch_cur=$(jq -r .next <<<"$_orch_page")
      done
    done < <(jq -r 'select(.next != "") | "\(.id)\t\(.next)"' "$_orch_d/got")
    # Read whole only when the last page read says so.
    jq -c --arg app "$_orch_app" --arg bot "$_orch_bot" --slurpfile got "$_orch_d/got" "$ORCH_THREAD_JQ"'
      (reduce $got[] as $g ({}; .[$g.id] = {nodes: ((.[$g.id].nodes // []) + $g.nodes), next: $g.next})) as $got
      | map(who_counts($app; $bot) as $t | .threads |= map(select(current)
        | (if enough($t) then held else $got[.id // ""] | if . == null or .next != "" or .nodes == [] then null else .nodes end end) as $c
        | if $c == null then . + {unread: true, lead: null, last: null, replied: false, by: "unknown (unread)", at: "-", unclear: []}
          else ([range(0; $c | length) as $i | select($c[$i] | if $i == 0 then counts($t) else (by_owner or is($t.own)) and (settles | not) end) | $i][0]) as $lead
          | ([range($lead // 0; $c | length) as $i | select($lead != null and ($c[$i] | counts($t))) | $i][-1]) as $last
          | . + {unread: false, lead: (if $lead == null then null else $c[$lead] end), last: (if $last == null then null else $c[$last] end),
              replied: ($last != $lead), by: ($c[0] | by_whom), at: ($c[0].url // "-"),
              unclear: [$c[1:][] | select(unclear_author and (counts($t) | not)) | {by: by_whom, at: (.url // "-")}]} end))' "$_orch_d/in" || _orch_rc=1
  else _orch_rc=1; fi
  rm -rf "$_orch_d"
  return "$_orch_rc"
}

# orch_threads_ignored JUDGED: what orch_threads' answer leaves to the owner, a line each: the threads
# that don't count, and in the others the comments of people who may be members.
orch_threads_ignored() {
  jq -r 'def maybe: if test("\\((COLLABORATOR|CONTRIBUTOR|no association)\\)$") then ", who may be a member whose membership this token can\u0027t see" else "" end;
    .[] | .number as $n | .threads[] | select(.unread | not)
    | (select(.lead == null) | "thread-ignored #\($n) \(.at) by \(.by)\(.by | maybe)"),
      (.unclear[] | "reply-ignored #\($n) \(.at) by \(.by)\(.by | maybe)")' <<<"$1"
}
