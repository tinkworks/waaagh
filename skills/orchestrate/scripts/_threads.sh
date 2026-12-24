# shellcheck shell=bash
# Whose review threads count. Source, do not execute; _lib.sh comes first.
#
# On a public repository anyone can open a review thread. A thread starts a repair, blocks a merge or
# steers a worker only when it counts. Trusted people are an OWNER, a MEMBER (author_association), the
# login the scripts run as (orch_self_into in _lib.sh: a token may show the owner as CONTRIBUTOR, but
# nobody can take a login) and the pull request's own author when its branch is in this repository.
# - A thread started by one of them, the repository's App or the configured review bot
#   (orch_review_bot_into) counts from its first comment.
# - In a thread started by anybody else, the latest reply by a trusted person decides:
#   a request   the thread counts, from the first request after the last answer;
#   an answer   the thread is cleared until somebody trusted asks again (the App can answer too): "Fixed
#               in", a commit's SHA or link, "Disagree", "Optional", "Declined", an issue it is deferred
#               to, or a reply thread-resolve.sh posted (`kind` below). Owner and workers share a
#               login, so only the words tell the two apart: what is no answer is a request;
#   thanks      only named: it changes nothing.
#   Without one it is ignored. Ignored and cleared threads are named with their author and link.
# Someone who may be a member this token can't see (unclear_author in _lib.sh) is not obeyed, never
# dropped: named. When the login the scripts run as can't be read, that person may be the owner: unless
# the thread is open anyway, or somebody trusted spoke later, it is `unsure` and holds the merge.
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
  def human($who): is($who) and (($who | bare) != $who or (.author.__typename // .user.type // "") != "Bot");
  def trusted($t): by_owner or human($t.own) or human($t.self);
  def counts($t): trusted($t) or is($t.app) or is($t.bot);
  # kind: what a reply is, by its own words (quotes left out, links read as what they point to).
  def kind:
    "\\b(?=[0-9a-f]*[0-9])[0-9a-f]{7,40}\\b" as $sha
    | "\\b(please|pls|revert|undo|not|never|\\w+n.t|should|must|needs? to|can you|could you|was|were|is this|why|still|instead)\\b" as $ask
    | (.body // "") as $raw
    | ($raw | ascii_downcase | gsub("(?m)^\\s*>.*$"; "") | gsub("<!--[^>]*-->"; "")
       | gsub("https?://\\S*/commits?/(?<s>[0-9a-f]{7,40})\\S*"; " \(.s) ")
       | gsub("https?://\\S*/issues/(?<n>[0-9]+)\\S*"; " #\(.n) ") | gsub("https?://\\S+"; " ")
       | gsub("[`*_\\[\\]()]"; " ") | gsub("[\\p{So}\\p{Sk}\\x{FE0F}\\x{200D}]"; "") | gsub("^\\s+|\\s+$"; "")) as $b
    # Its sentences that ask nothing: up to a SHA they name, then without a "but".
    | [$b | splits("[.;!\\n]+") | select([splits($sha)] | (.[0] | test($ask) | not)
        and (.[1:] | all(.[]; test("\\b(but|still|again|however|yet)\\b") | not)))] as $says
    | if $raw | contains("<!-- waaagh:reply ") then "answer"
      elif $b | test("^(disagree|optional|declined|fixed in|follow-up #)") then "answer"
      elif $b | test("^(@\\S+\\s+)?((ok|okay|great|nice|ah|oh|many),?\\s+)?(thanks|thank you|thx|cheers)(\\s+(a lot|so much|very much|again|all))?(,?\\s+@\\S+)?(\\s+for [^,.;:?!\\n]{0,80})?[\\s.!]*$")
        and (test("\\b(please|pls|but|and|should|fix)\\b") | not) then "thanks"
      elif $b | test("\\?|\\b(please|pls|revert|undo)\\b") then "request"
      elif $b | test("^((agreed|done|yes|ok|okay|fixed)\\b)?[\\s:,.\u2013\u2014-]*((in|by|as|with|see|commit)\\s+)*\($sha)([\\s.]*\($sha))?[\\s.]*$") then "answer"
      elif any($says[]; test("\\b(fixed|done|addressed|changed|resolved|handled|updated|added|removed|implemented|renamed|applied|corrected|pushed|landed|reverted|covered|moved|dropped)\\b.{0,80}\($sha)")
          or test("\\b(deferred|deferring|filed|tracked|tracking|follow-?up)\\b.{0,80}#[0-9]+")) then "answer"
      elif ($b | test("^(agreed|done|fixed|addressed|implemented)\\b.{0,80}\($sha)|^\($sha)\\s*[:,\u2013\u2014-]"; "s")) and ($b | test($ask) | not) then "answer"
      else "request" end;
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
  def who_counts($app; $bot; $self): {app: $app, bot: $bot, self: $self, own: (.own // "")};'

# orch_threads OWNER/REPO: a JSON array of {number, own, threads} on stdin, own being the pull request
# author's login ("x[bot]" for an App) when its branch is in this repository, else "", and threads review thread nodes (GraphQL
# names: id isResolved isOutdated, with starter: comments(first:1){..} latest: comments(last:1){totalCount
# ..}, or comments{totalCount nodes}, each comment with the fields above; gh-rest-pr.sh thread-nodes gives
# the same). Prints the array with only the unresolved, current threads, each with
#   lead     the comment it counts from; null when it is ignored or cleared
#   last     the last comment, from lead on, by somebody who counts (lead itself when nobody replied; in a
#            stranger's thread the last request)
#   replied  whether last is a later comment than lead
#   by, at   the thread's author, "login (ASSOCIATION)", and the link to its first comment
#   unclear  [{by, at}]: the comments that don't count, by authors who may be members
#   answer   the answer that cleared a stranger's thread, else null; asked: whether a request came before it
#   thanks   the thanks that is the latest reply by somebody trusted in a stranger's thread, else null
#   unsure   true when somebody who may be the owner spoke last and the thread would not block otherwise
#   unread   true when its comments could not all be read: the thread is then neither there nor not there
# Comments the nodes lack are read here (GraphQL, every page). Exit 1 when the input is not such an array.
orch_threads() {
  local _orch_d _orch_app _orch_bot _orch_ids _orch_page _orch_q _orch_id _orch_cur _orch_last _orch_self="" _orch_rc=0
  _orch_d=$(mktemp -d "${TMPDIR:-/tmp}/orch-threads.XXXXXX")
  orch_app_login_into _orch_app "$1"; orch_review_bot_into _orch_bot
  cat >"$_orch_d/in"; : >"$_orch_d/got"
  if _orch_ids=$(jq -r --arg app "$_orch_app" --arg bot "$_orch_bot" "$ORCH_THREAD_JQ"'
      .[] | who_counts($app; $bot; "") as $t | .threads[] | select(current and (enough($t) | not))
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
    # Our own login is read only when a person wrote whom the association doesn't prove trusted.
    ! jq -n -e "$ORCH_THREAD_JQ"' any(inputs | .. | objects | select(has("authorAssociation")); (by_owner or .author.__typename == "Bot") | not)' \
      "$_orch_d/in" "$_orch_d/got" >/dev/null || orch_self_into _orch_self
    # Read whole only when the last page read says so.
    jq -c --arg self "$_orch_self" --arg app "$_orch_app" --arg bot "$_orch_bot" --slurpfile got "$_orch_d/got" "$ORCH_THREAD_JQ"'
      (reduce $got[] as $g ({}; .[$g.id] = {nodes: ((.[$g.id].nodes // []) + $g.nodes), next: $g.next})) as $got
      | map(who_counts($app; $bot; $self) as $t | .threads |= map(select(current)
        | (if enough($t) then held else $got[.id // ""] | if . == null or .next != "" or .nodes == [] then null else .nodes end end) as $c
        | if $c == null then . + {unread: true, lead: null, last: null, replied: false, answer: null, asked: false, thanks: null, unsure: false, by: "unknown (unread)", at: "-", unclear: []}
          else (if $c[0] | counts($t) then {lead: 0, last: ([range(0; $c | length) as $i | select($c[$i] | counts($t)) | $i][-1])}
              else [range(1; $c | length) as $i | $c[$i]
                | (if trusted($t) then kind elif is($t.app) and kind == "answer" then "answer" else empty end) | {i: $i, k: .}] as $r
              | ([$r[] | select(.k == "answer") | .i] | max // 0) as $a
              | [$r[] | select(.k == "request" and .i > $a) | .i] as $q
              | {lead: $q[0], last: $q[-1], answer: (if $q == [] and $a > 0 then $a else null end),
                 asked: any($r[]; .k == "request"), thanks: ($r[-1] | if .k == "thanks" then .i else null end)} end) as $j
          | (def at: if . == null then null else $c[.] end;
            . + {unread: false, lead: ($j.lead | at), last: ($j.last | at), replied: ($j.last != $j.lead),
              answer: ($j.answer | at), asked: ($j.asked // false), thanks: ($j.thanks | at),
              unsure: ($self == "" and ($j.lead == null or $j.last != $j.lead)
                and any(range(($j.last // $j.answer // -1) + 1; $c | length) as $i | $c[$i];
                  unclear_author and (counts($t) | not) and login != "" and (.author.__typename // "") != "Bot")),
              by: ($c[0] | by_whom), at: ($c[0].url // "-"),
              unclear: [$c[1:][] | select(unclear_author and (counts($t) | not)) | {by: by_whom, at: (.url // "-")}]}) end))' "$_orch_d/in" || _orch_rc=1
  else _orch_rc=1; fi
  rm -rf "$_orch_d"
  return "$_orch_rc"
}

# orch_threads_ignored JUDGED: what orch_threads' answer leaves to the owner, a line each: the threads
# that don't count (and who answered or only thanked there), those that may be the owner's, and in the
# others the comments of people who may be members.
orch_threads_ignored() {
  jq -r "$ORCH_THREAD_JQ"'def maybe: if test("\\((COLLABORATOR|CONTRIBUTOR|no association)\\)$") then ", who may be a member whose membership this token can\u0027t see" else "" end;
    .[] | .number as $n | .threads[] | select(.unread | not)
    | (if .unsure then "thread-unknown #\($n) \(.at) by \(.by): it, or a later comment, may be the owner\u0027s, whose login could not be read (set ORCHESTRATE_AUTHOR); it holds the merge"
       elif .lead == null then "thread-ignored #\($n) \(.at) by \(.by)\(.by | maybe)"
         + (.answer | if . then "; answered by \(by_whom) \(.url // "-")" else "" end)
         + (.thanks | if . then "; \(by_whom) only thanked \(.url // "-")" else "" end)
       else empty end),
      (.unclear[] | "reply-ignored #\($n) \(.at) by \(.by)\(.by | maybe)")' <<<"$1"
}
