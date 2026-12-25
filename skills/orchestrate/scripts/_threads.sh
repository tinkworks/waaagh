# shellcheck shell=bash
# Whose review threads count. Source, do not execute; _lib.sh comes first.
#
# On a public repository anyone can open a review thread. A thread starts a repair, blocks a merge or
# steers a worker only when it counts. Trusted people are an OWNER, a MEMBER (author_association), the
# login the scripts run as (orch_self_into in _lib.sh: a token may show the owner as CONTRIBUTOR, but
# nobody can take a login) and the pull request's own author when its branch is in this repository.
# - A thread started by one of them, the repository's App or the configured review bot
#   (orch_review_bot_into) counts from its first comment.
# - In a thread started by anybody else, the latest reply by a trusted person decides (`kind` below). Owner
#   and workers share a login and free text can't be told apart by its words, so nothing is guessed:
#   answer      the thread is cleared until somebody trusted asks again. The whole reply is a commit's SHA
#               (bare, in backticks, or a link to a commit of this repository), "Fixed in <sha>", "Done in
#               <sha>", "Agreed, done in <sha>" or "Follow-up #N", with nothing after it but a full stop;
#               or its last line is the hidden marker <!-- waaagh:answer -->, which the briefs and
#               thread-resolve.sh write under every answer in free text. The App can answer too. A SHA
#               without the marker answers only when it is a commit of the pull request, else it is unclear;
#   no-op       only "thanks" or "thank you": named, and the reply before it decides;
#   unclear     begins like an answer ("Disagree", "Optional", "Declined", "Fixed", "Done", "Agreed",
#               "Follow-up") and is none: an old brief's answer without the marker, or an objection. It
#               holds the merge and starts no repair: a person has to look;
#   request     anything else: the thread counts, from the first request after the last answer.
#   Quotes and code blocks are never read as an answer, a marker or its beginning.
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
  # own_lines: whether the last line is the marker, and the lines outside quotes and code blocks.
  def own_lines: reduce ((.body // "") | gsub("\r"; "") | split("\n") | .[]) as $l ({fence: "", mark: false, own: []};
    if .fence != "" then .fence as $f
      | (if $l | test("\\A {0,3}\($f)\($f[0:1])*[ \t]*\\z") then .fence = "" else . end) | .mark = false
    elif $l | test("\\A {0,3}(```+[^`]*|~~~+.*)\\z") then .fence = ($l | capture("\\A *(?<f>`+|~+)").f) | .mark = false
    elif $l | test("\\A( {4}| {0,3}\t| {0,3}>)") then .mark = (.mark and ($l | test("\\A[ \t]*\\z")))
    elif $l | test("\\A[ \t]*\\z") then .
    else .mark = ($l | test("\\A<!-- waaagh:answer -->[ \t]*\\z")) | .own += [$l] end);
  # kind($repo): what a trusted reply in a thread started by somebody who does not count means.
  def kind($repo): own_lines as $o
    | "[0-9a-f]{7,40}" as $h | "https://github\\.com/\($repo | split(".") | join("\\."))/(?:commit|pull/[0-9]+/commits)/" as $url
    | "(?:\($h)|`\($h)`|\($url)\($h)|\\[(?<q>`?)(?<s>\($h))\\k<q>\\]\\(\($url)\\k<s>[0-9a-f]{0,33}\\))" as $sha
    | ((.body // "") | gsub("\r"; "") | sub("\\A([ \t]*\n)+"; "") | sub("[ \t\n]+\\z"; "")) as $all
    | if $o.mark or ($all | test("\\A {0,3}(?:(?:(?:agreed, done|fixed|done) in )?\($sha)|follow-up #[0-9]+)\\.?\\z"; "i")) then "answer"
      elif $all | test("\\A(?:thanks|thank you)[ .!,]*\\z"; "i") then "noop"
      elif ($o.own | join("\n")) | test("\\A[\\s*_#]*(?:disagree|optional|declined|fixed|done|agreed|follow[- ]?up)(?![a-z0-9])"; "i") then "unclear"
      else "request" end;
  # fix_sha: the commit an answer without the marker names, else null.
  def fix_sha: if own_lines.mark or ((.body // "") | test("\\A\\s*follow-up"; "i")) then null
    else [(.body // "") | ascii_downcase | scan("[0-9a-f]{7,40}")] | last end;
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
#   answer   the answer that cleared a stranger's thread, else null; asked: whether it had been open before
#   thanks   the thanks that is the latest reply by somebody trusted in a stranger's thread, else null
#   strange  true when somebody who doesn't count started it; doubt: when its latest reply that decides is
#            unclear (above), so that it holds the merge and starts no repair
#   stray    why doubt holds for an answer that names a commit: "missing" when the pull request doesn't
#            have it, "unread" when its commits could not all be read; absent otherwise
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
    jq -c --arg repo "$1" --arg self "$_orch_self" --arg app "$_orch_app" --arg bot "$_orch_bot" --slurpfile got "$_orch_d/got" "$ORCH_THREAD_JQ"'
      (reduce $got[] as $g ({}; .[$g.id] = {nodes: ((.[$g.id].nodes // []) + $g.nodes), next: $g.next})) as $got
      | map(who_counts($app; $bot; $self) as $t | .threads |= map(select(current)
        | (if enough($t) then held else $got[.id // ""] | if . == null or .next != "" or .nodes == [] then null else .nodes end end) as $c
        | if $c == null then . + {unread: true, lead: null, last: null, replied: false, answer: null, asked: false, thanks: null, strange: false, doubt: false, unsure: false, by: "unknown (unread)", at: "-", unclear: []}
          else (if $c[0] | counts($t) then {lead: 0, last: ([range(0; $c | length) as $i | select($c[$i] | counts($t)) | $i][-1])}
              else [range(1; $c | length) as $i | $c[$i]
                | (if trusted($t) then kind($repo) elif is($t.app) and kind($repo) == "answer" then "answer" else empty end) | {i: $i, k: .}] as $r
              | ([$r[] | select(.k == "answer") | .i] | max // 0) as $a
              | [$r[] | select((.k == "request" or .k == "unclear") and .i > $a)] as $q
              | {lead: $q[0].i, last: $q[-1].i, strange: true, doubt: ($q[-1].k == "unclear"), answer: (if $q == [] and $a > 0 then $a else null end),
                 asked: any($r[]; .k == "request" or .k == "unclear"), thanks: ($r[-1] | if .k == "noop" then .i else null end)} end) as $j
          | (def at: if . == null then null else $c[.] end;
            . + {unread: false, lead: ($j.lead | at), last: ($j.last | at), replied: ($j.last != $j.lead),
              answer: ($j.answer | at), asked: ($j.asked // false), strange: ($j.strange // false), doubt: ($j.doubt // false), thanks: ($j.thanks | at),
              unsure: ($self == "" and ($j.lead == null or $j.last != $j.lead)
                and any(range(($j.last // $j.answer // -1) + 1; $c | length) as $i | $c[$i];
                  unclear_author and (counts($t) | not) and login != "" and (.author.__typename // "") != "Bot")),
              by: ($c[0] | by_whom), at: ($c[0].url // "-"),
              unclear: [$c[1:][] | select(unclear_author and (counts($t) | not)) | {by: by_whom, at: (.url // "-")}]}) end))' "$_orch_d/in" >"$_orch_d/out" || _orch_rc=1
    # A commit that clears a thread has to be the pull request's own. Read only for such an answer.
    : >"$_orch_d/shas"
    ((_orch_rc != 0)) || for _orch_id in $(jq -r "$ORCH_THREAD_JQ"'[.[] | select(any(.threads[]; .strange and .answer != null and (.answer | fix_sha) != null)) | .number] | unique[]' "$_orch_d/out"); do
      # GitHub lists 250 commits of a pull request at most: a full list proves no commit missing.
      _orch_page=$(orch_pages "repos/$1/pulls/$_orch_id/commits?per_page=100") || _orch_page=null
      jq -c --argjson n "$_orch_id" '{n: $n, shas: (if . == null then [] else map(.sha // "") end), whole: (. != null and length < 250)}' <<<"$_orch_page" >>"$_orch_d/shas"
    done
    ((_orch_rc != 0)) || jq -c --slurpfile s "$_orch_d/shas" "$ORCH_THREAD_JQ"'
      map((.number as $n | first($s[] | select(.n == $n)) // null) as $p | if $p == null then . else .threads |= map(
        (if .strange and .answer != null then (.answer | fix_sha) else null end) as $sha
        | if $sha == null or any($p.shas[]; startswith($sha)) then .
          else . + {lead: .answer, last: .answer, answer: null, doubt: true, stray: (if $p.whole then "missing" else "unread" end)} end) end)' "$_orch_d/out" || _orch_rc=1
  else _orch_rc=1; fi
  rm -rf "$_orch_d"
  return "$_orch_rc"
}

# orch_threads_ignored JUDGED: what orch_threads' answer leaves to the owner, a line each: the threads
# that don't count (and who answered or only thanked there), those that may be the owner's, those a trusted
# reply holds open (thread-request, thread-unclear), and in the threads that count the comments of people
# who may be members.
orch_threads_ignored() {
  jq -r "$ORCH_THREAD_JQ"'def maybe: if test("\\((COLLABORATOR|CONTRIBUTOR|no association)\\)$") then ", who may be a member whose membership this token can\u0027t see" else "" end;
    .[] | .number as $n | .threads[] | select(.unread | not)
    | (if .unsure then "thread-unknown #\($n) \(.at) by \(.by): it, or a later comment, may be the owner\u0027s, whose login could not be read (set ORCHESTRATE_AUTHOR); it holds the merge"
       elif .lead == null then "thread-ignored #\($n) \(.at) by \(.by)\(.by | maybe)"
         + (.answer | if . then "; answered by \(by_whom) \(.url // "-")" else "" end)
         + (.thanks | if . then "; \(by_whom) only thanked \(.url // "-")" else "" end)
       elif .strange then "thread-\(if .doubt then "unclear" else "request" end) #\($n) \(.at) by \(.by): \(.last | by_whom) "
         + (if .doubt then "replied \(.last.url // "-"), which " + (if .stray == "missing" then "names a commit this pull request doesn\u0027t have" elif .stray == "unread" then "names a commit, but the pull request\u0027s commits could not all be read" else "begins like an answer but is not an exact one" end) + "; it holds the merge, starts no repair, and a person has to look"
            else "asks for something \(.last.url // "-"); it holds the merge" end)
         + (.thanks | if . then "; \(by_whom) only thanked \(.url // "-")" else "" end)
       else empty end),
      (.unclear[] | "reply-ignored #\($n) \(.at) by \(.by)\(.by | maybe)")' <<<"$1"
}
