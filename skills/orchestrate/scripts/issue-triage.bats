#!/usr/bin/env bats
# skills/issue-triage/scripts/triage.py against a stubbed gh. (Its suite is here because
# dev/test.sh and the CI shards read this directory.)

setup() {
  load test_helper
  # The interpreter itself: a pyenv shim is a bash script that fails under an exported nounset.
  PY=$(env -u SHELLOPTS python3 -c "import sys; print(sys.executable)")
  T="$BATS_TEST_DIRNAME/../../issue-triage/scripts/triage.py"
  cd "$BATS_TEST_TMPDIR" || return
  mkdir bin fix
  export GH_LOG="$BATS_TEST_TMPDIR/gh.log" FIX="$BATS_TEST_TMPDIR/fix" REAL403="$BATS_TEST_DIRNAME/testdata/graphql403"
  export TRIAGE_PACER=off TRIAGE_PAUSE=0 FAIL_ON=- LIMIT_ON=- CLOSED=- MOVED=- PARENT=1 PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export LABELS="[{\"name\":\"bug\"}]"
  : >"$GH_LOG"
  # The fake gh runs without bashcov's trace (xtrace in SHELLOPTS, and a BASH_XTRACEFD that triage.py's
  # subprocess doesn't pass on), which would otherwise fill its stderr; NOISE stands in for it.
  cat >bin/gh <<'GH'
#!/usr/bin/env -S env -u SHELLOPTS -u BASH_XTRACEFD bash
in=""
[[ " $* " != *" --input "* ]] || in=$(cat)
all=$(printf '%s ' "$@" | tr '\n' ' ')
printf '%s%s\n' "$all" "$in" >>"$GH_LOG"
if [[ "$all" == *"$LIMIT_ON"* && "$LIMIT_ON" != - ]]; then echo "API rate limit exceeded" >&2; exit 1; fi
if [[ "$all" == *"$FAIL_ON"* && "$FAIL_ON" != - ]]; then echo "HTTP 500" >&2; exit 1; fi
# NOISE: stderr output before the answer, as a shell trace under bashcov writes it (one line names
# GraphQL, another is an HTTP 403), longer than the 600 characters a failure's message keeps.
if [[ -n "${NOISE:-}" && "$all" == *graphql* ]]; then
  for i in $(seq 40); do echo "+++ trace $i: query=\$(cat GraphQL.txt) status=pending" >&2; done
  echo "+++ trace: curl said HTTP 403 for an image" >&2
fi
# A Claude Code cloud session: every GraphQL call (gh repo list too) is an HTTP 403 that names GraphQL.
# The answers are a real session's (testdata/graphql403); REFUSE=lines has the name and the 403 on two lines.
if [[ -n "${REFUSE:-}" && ( "$all" == *graphql* || "$all" == "repo list "* ) ]]; then
  if [[ "$REFUSE" == lines ]]; then printf 'gh: GitHub GraphQL is not available;\nuse the REST API (HTTP 403)\n' >&2
  elif [[ "$all" == "repo list "* ]]; then cat "$REAL403/repo-list.err" >&2
  else cat "$REAL403/api-graphql.out"; cat "$REAL403/api-graphql.err" >&2; fi
  exit 1
fi
# An HTTP 403 that is not a GraphQL refusal.
if [[ -n "${SAML:-}" && "$all" == *graphql* ]]; then
  echo "HTTP 403: Resource protected by organization SAML enforcement" >&2; exit 1
fi
case "$all" in
  "api rate_limit ") cat "$FIX/rate.json" ;;  # only the pacer asks; without the file it can't be read
  "api -X GET repos/o/api " | "api -X GET repos/o/web ") r=${all#*repos/o/}; r=${r% }
    echo "{\"full_name\":\"o/$r\",\"visibility\":\"$([[ $r == api ]] && echo public || echo private)\",\"default_branch\":\"main\"}" ;;
  *"repos/o/api/issues?state=open"*) cat "$FIX/api-rest.json" ;;
  *"repos/o/web/issues?state=open"*) cat "$FIX/web-rest.json" ;;
  *"orgs/o/repos?"*) echo '[{"full_name":"o/api"},{"full_name":"o/web"},{"full_name":"o/old","archived":true}]' ;;
  *"repos/o/api/issues/1/sub_issues?"*) echo '[{"id":1006,"number":6,"state":"open","repository_url":"https://api.github.com/repos/o/api"}]' ;;
  *"repos/o/api/issues/3/dependencies/blocked_by?"*) echo '[{"id":1009,"number":9,"state":"closed","repository_url":"https://api.github.com/repos/o/api"}]' ;;
  *"repos/o/api/issues/5/dependencies/blocked_by?"*) echo '[{"id":1002,"number":2,"state":"open","repository_url":"https://api.github.com/repos/o/api"}]' ;;
  *"/issues/comments?"*) p=${all##*&page=}; cat "$FIX/all-comments-${p% }.json" ;;
  "repo list "*) echo '[{"nameWithOwner":"o/api"},{"nameWithOwner":"o/web"}]' ;;
  *graphql*name=api*) cat "$FIX/api.json" ;;
  *graphql*name=web*) cat "$FIX/web.json" ;;
  *"/issues?state=all"*"&page=2"*) cat "$FIX/all2.json" ;;
  *"/issues?state=all"*) cat "$FIX/all.json" ;;
  *"/comments?"*) cat "$FIX/comments.json" ;;
  *"/sub_issues?"* | *"/blocked_by?"*) cat "$FIX/links.json" ;;
  *"/labels?"*) cat "$FIX/labels.json" ;;
  *"/milestones?"*) echo '[{"title":"M1","number":1,"state":"open","description":null},{"title":"Old","number":2,"state":"closed","description":null}]' ;;
  *"POST repos/o/api/issues "*) echo '{"number":90}' ;;
  *"/comments "*) echo '{"html_url":"https://example.com/c"}' ;;
  *"/parent "*) echo "{\"number\":$PARENT,\"repository_url\":\"https://api.github.com/repos/o/api\"}" ;;
  *"-X GET repos/"*"/issues/"*)
    n=${all##*/issues/}; n=${n%% *}; repo=${all#*repos/}; repo=${repo%%/issues*}
    state=open; [[ "$n" != "$CLOSED" ]] || state=closed
    [[ "$n" != "$MOVED" ]] || repo=o/elsewhere
    echo "{\"id\":$((1000 + n)),\"state\":\"$state\",\"labels\":$LABELS,\"milestone\":null,\"repository_url\":\"https://api.github.com/repos/$repo\"}" ;;
  *) echo '{}' ;;
esac
GH
  chmod +x bin/gh
  echo "[]" | tee fix/comments.json fix/all.json >fix/links.json
  "$PY" -I - "$FIX" <<'PY'
import json, sys
def conn(nodes): return {"totalCount": len(nodes), "nodes": nodes}
def other(n, repo="o/api", state="OPEN"): return {"number": n, "state": state, "title": "t", "repository": {"nameWithOwner": repo}}
def issue(n, title, body="## Done when", labels=(), milestone=None, parent=None, subs=(), blocked=()):
    return {"number": n, "title": title, "body": body, "createdAt": "2026-01-0%dT00:00:00Z" % min(n, 9),
            "updatedAt": "2026-01-09T00:00:00Z", "author": {"login": "a"},
            "labels": conn([{"name": x} for x in labels]), "milestone": {"title": milestone} if milestone else None,
            "comments": conn([]), "parent": parent, "subIssues": conn(list(subs)), "blockedBy": conn(list(blocked)),
            "closedByPullRequestsReferences": {"nodes": []}}
def write(name, visibility, issues):
    json.dump({"data": {"repository": {"nameWithOwner": "o/" + name, "visibility": visibility,
               "defaultBranchRef": {"name": "main"},
               "issues": {**conn(issues), "pageInfo": {"hasNextPage": False, "endCursor": None}}}}},
              open(f"{sys.argv[1]}/{name}.json", "w"))
write("api", "PUBLIC", [
    issue(1, "Epic", labels=["epic"], milestone="M1", subs=[other(6)]),
    issue(2, "Crash on start", "Part of #1. Blocked by web#7.\n## Done when", ["bug"]),
    issue(3, "Old wait", labels=["bug", "blocked"], milestone="M1", blocked=[other(9, state="CLOSED")]),
    issue(4, "main is red", labels=["main-red"]),
    issue(8, "Alone", "Part of #3 is already fixed. This is not part of #3, which is separate.\n## Done when", ["bug"], "M1"),
    issue(5, "Format", "Two ways. The owner picks.", ["bug"], "M1", blocked=[other(2)]),
    issue(6, "Step", labels=["bug"], parent=other(1)),
])
write("web", "PRIVATE", [issue(7, "Crash on start", labels=["bug"], milestone="M1")])
json.dump([{"name": x, "description": None} for x in ("bug", "enhancement", "blocked", "epic", "main-red",
           "needs-decision", "cloud-ready")], open(f"{sys.argv[1]}/labels.json", "w"))
PY
}

snap() { "$PY" -I "$T" snapshot out o/api o/web >/dev/null && : >"$GH_LOG"; }
# rest_fixtures: fix/*-rest.json, the GraphQL fixtures as GET /repos/R/issues answers them (one pull
# request among them), with the summaries that say which issues have sub-issues and blockers.
# As on GitHub, only an issue with a parent (o/api#6) has a parent_issue_url. o/api#3's only blocker is
# closed (the summary's open count is 0); o/api#5 has no summary.
rest_fixtures() {
  "$PY" -I - "$FIX" <<'PY'
import json, sys
for name in ("api", "web"):
    repo = json.load(open(f"{sys.argv[1]}/{name}.json"))["data"]["repository"]
    out = [{"number": 99, "title": "a pull request", "pull_request": {}}]
    for n in repo["issues"]["nodes"]:
        x = {"number": n["number"], "title": n["title"], "body": n["body"], "created_at": n["createdAt"],
             "updated_at": n["updatedAt"], "user": n["author"], "labels": n["labels"]["nodes"],
             "milestone": n["milestone"], "comments": 0,
             "sub_issues_summary": {"total": n["subIssues"]["totalCount"]},
             # blocked_by counts open blockers only, total_blocked_by closed ones too.
             "issue_dependencies_summary": {
                 "blocked_by": sum(b["state"] == "OPEN" for b in n["blockedBy"]["nodes"]),
                 "total_blocked_by": n["blockedBy"]["totalCount"]}}
        if n["number"] == 5:
            del x["issue_dependencies_summary"]  # no summary: the list is read
        if p := n["parent"]:
            x["parent_issue_url"] = f"https://api.github.com/repos/{p['repository']['nameWithOwner']}/issues/{p['number']}"
        out.append(x)
    json.dump(out, open(f"{sys.argv[1]}/{name}-rest.json", "w"))
PY
}
check() { "$PY" -I "$T" apply plan.json --snapshot out "$@"; }
id() { check "$@" | sed -n 's/.*Plan id: //p'; }
# newer JQ: out/snapshot.json as a snapshot taken a minute from now, with what JQ changes in it.
newer() {
  jq --arg t "$(date -u -d "@$(($(date +%s) + 60))" +%FT%T+00:00 2>/dev/null || date -u -v+60S +%FT%T+00:00)" \
    ".taken = \$t | $1" out/snapshot.json >x && mv x out/snapshot.json
}

@test "the header is the help, and an unknown flag exits 2 before any GitHub call" {
  run "$PY" -I "$T" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: triage.py snapshot"* ]]
  run "$PY" -I "$T" snapshot out o/api --nope
  [ "$status" -eq 2 ]
  [ ! -s "$GH_LOG" ]
}

@test "snapshot and audit: finds the gaps across two repositories" {
  run "$PY" -I "$T" snapshot out 'o/*'
  [ "$status" -eq 0 ]
  [[ "$output" == *"8 open issues in 2 repositories"* ]]
  run "$PY" -I "$T" audit out
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 belong to a bot"* ]]
  audit=$(cat out/audit.md)
  [[ "$audit" == *"## 'Part of' without a sub-issue link (1)"*"- o/api#2"* ]]
  [[ "$audit" == *"names a blocker that isn't linked (1)"*"o/api#2 Crash on start: o/web#7"* ]]
  [[ "$audit" == *"'blocked' with no open blocker (1)"* ]]
  [[ "$audit" == *"same title as another open issue (2)"* ]]
  [[ "$audit" == *"decision lead, no 'needs-decision' (1)"* ]]
  [[ "$audit" == *"'part of' within a sentence (1)"*"- o/api#8 Alone: o/api#3"* ]]
  [[ "$audit" != *"o/api#4"* ]]
  jq -e '.issues == [
    {"ref":"o/api#2","why":"the body says '"'Part of o/api#1'"'","parent":"o/api#1"},
    {"ref":"o/api#5","why":"blocked by o/api#2, which is open","add_labels":["blocked"]},
    {"ref":"o/api#6","why":"o/api#1 above it is in this milestone","milestone":"M1"}]' out/mechanical.json
  # What the audit proposes is a plan that apply accepts.
  "$PY" -I "$T" merge plan.json out/mechanical.json
  check
}

@test "audit: an Owner decision settles a decision lead only when an OWNER or MEMBER wrote it" {
  decided() { # author_association
    jq --arg a "$1" '(.data.repository.issues.nodes[] | select(.number == 5) | .comments) = {totalCount: 1, nodes: [
      {author: {login: "x"}, authorAssociation: $a, createdAt: "2026-01-09T00:00:00Z", body: "Owner decision (2026-01-09): two."}]}' \
      "$FIX/api.json" >api.new
    mv api.new "$FIX/api.json"
    snap
    "$PY" -I "$T" audit out >/dev/null
  }
  decided NONE
  grep -qF "decision lead, no 'needs-decision' (1)" out/audit.md
  decided MEMBER
  run ! grep -qF "decision lead, no 'needs-decision'" out/audit.md
  # REST spells the field author_association; the snapshot keeps it.
  rest_fixtures
  jq 'map(if .number == 5 then .comments = 1 else . end)' "$FIX/api-rest.json" >r.new && mv r.new "$FIX/api-rest.json"
  echo '[{"user":{"login":"x"},"author_association":"NONE","created_at":"2026-01-09T00:00:00Z","body":"Owner decision (2026-01-09): two."}]' >"$FIX/comments.json"
  REFUSE=1 "$PY" -I "$T" snapshot out o/api >/dev/null
  jq -e '[.issues[] | select(.number == 5) | .last_comments[0].association] == ["NONE"]' out/snapshot.json
}

@test "audit: an Owner decision by the waaagh-bot App counts only from before 2026-12-14, over GraphQL and REST" {
  lead() { "$PY" -I "$T" audit out >/dev/null; grep -qF "decision lead, no 'needs-decision' (1)" out/audit.md; }
  gql() { # TYPENAME CREATED UPDATED
    jq --arg t "$1" --arg c "$2" --arg u "$3" '(.data.repository.issues.nodes[] | select(.number == 5) | .comments) = {totalCount: 1, nodes: [
      {author: {login: "waaagh-bot", __typename: $t}, authorAssociation: "NONE", createdAt: $c, updatedAt: $u, body: "Owner decision (2026-12-13): two."}]}' \
      "$FIX/api.json" >api.new
    mv api.new "$FIX/api.json"
    snap
  }
  gql Bot 2026-12-14T00:00:00Z 2026-12-14T00:00:00Z; lead
  gql Bot 2026-12-13T00:00:00Z 2026-12-14T00:00:00Z; lead
  gql User 2026-12-13T00:00:00Z 2026-12-13T00:00:00Z; lead
  gql Bot 2026-12-13T00:00:00Z 2026-12-13T00:00:00Z; run ! lead
  rest_fixtures
  jq 'map(if .number == 5 then .comments = 1 else . end)' "$FIX/api-rest.json" >r.new && mv r.new "$FIX/api-rest.json"
  rest() { # LOGIN
    jq -n --arg l "$1" '[{user: {login: $l, type: "Bot"}, author_association: "NONE", created_at: "2026-12-13T00:00:00Z", updated_at: "2026-12-13T00:00:00Z",
      body: "Owner decision (2026-12-13): two."}]' >"$FIX/comments.json"
    REFUSE=1 "$PY" -I "$T" snapshot out o/api >/dev/null
  }
  rest 'tinkworks-bot[bot]'; lead
  rest 'waaagh-bot[bot]'; run ! lead
}

@test "snapshot: GraphQL refused (a cloud session) reads over REST, the same snapshot, and audit names what it skipped (#824)" {
  "$PY" -I "$T" snapshot gql o/api o/web >/dev/null
  rest_fixtures
  : >"$GH_LOG"
  REFUSE=1 run "$PY" -I "$T" snapshot out 'o/*'
  [ "$status" -eq 0 ]
  [[ "$output" == *"GitHub refused GraphQL; reading over REST"* ]]
  [[ "$output" == *"o/api: 7 open issues, no checkout, over REST (no merged_prs)"* ]]
  [[ "$output" == *"8 open issues in 2 repositories"* ]]
  grep -q "orgs/o/repos?" "$GH_LOG"
  [ "$(grep -c "/parent " "$GH_LOG" || true)" -eq 0 ]   # o/api#6 has a parent_issue_url: without one, no parent
  [ "$(grep -c "issues/2/sub_issues" "$GH_LOG" || true)" -eq 0 ]
  [ "$(grep -c "issues/2/dependencies" "$GH_LOG" || true)" -eq 0 ]
  grep -q "repos/o/api/issues/3/dependencies/blocked_by" "$GH_LOG"   # its one blocker is closed
  # The same issues and repositories as GraphQL gave, but for what REST can't read.
  jq -e --slurpfile g gql/snapshot.json '.issues == $g[0].issues
    and (.repos | map_values(del(.partial))) == ($g[0].repos | map_values(del(.partial)))
    and ([.repos[].partial] | unique) == [["merged_prs"]] and ([$g[0].repos[].partial] | unique) == [[]]' out/snapshot.json
  "$PY" -I "$T" audit out >/dev/null
  [[ "$(cat out/audit.md)" == *"Read over REST, which has no pull request that closes an issue: o/api, o/web. Check skipped: 'done lead' from a merged pull request; and with no checkout, the whole 'done lead' check: o/api, o/web."* ]]
  "$PY" -I "$T" audit gql >/dev/null
  [[ "$(cat gql/audit.md)" != *"over REST"* ]]
  # The refusal is remembered: the next snapshot asks GraphQL nothing.
  [ -s "$ORCHESTRATE_STATE_DIR/gh-no-graphql" ]
  : >"$GH_LOG"
  REFUSE=1 "$PY" -I "$T" snapshot out o/api >/dev/null
  [ "$(grep -c graphql "$GH_LOG" || true)" -eq 0 ]
  # ORCHESTRATE_GH_API=graphql never falls back: the refusal is exit 4.
  rm "$ORCHESTRATE_STATE_DIR/gh-no-graphql"
  REFUSE=1 ORCHESTRATE_GH_API=graphql run "$PY" -I "$T" snapshot out o/api
  [ "$status" -eq 4 ]
  [[ "$output" == *"GraphQL is not available"* ]]
}

@test "snapshot: a server that sends no parent_issue_url is asked for each issue's parent (#836)" {
  rest_fixtures
  jq 'map(del(.parent_issue_url))' "$FIX/api-rest.json" >r.new && mv r.new "$FIX/api-rest.json"
  ORCHESTRATE_GH_API=rest "$PY" -I "$T" snapshot out o/api >/dev/null
  [ "$(grep -c "/parent " "$GH_LOG")" -eq 7 ]
  jq -e '.issues["o/api#6"].parent == "o/api#1"' out/snapshot.json
}

@test "snapshot: over REST the last comments of all issues come together, while a page saves calls (#836)" {
  rest_fixtures
  # o/api#1 has 4 comments, #2 and #4 one, #3 two; #5 has 3, older than the pages that are worth reading.
  jq 'map(.comments = ({"1": 4, "2": 1, "4": 1, "3": 2, "5": 3}[.number | tostring] // 0))' "$FIX/api-rest.json" >r.new && mv r.new "$FIX/api-rest.json"
  "$PY" -I - "$FIX" <<'PY'
import json, sys
def c(i, n): return {"id": i, "issue_url": f"https://api.github.com/repos/o/api/issues/{n}", "body": f"c{i}",
                     "user": {"login": "a", "type": "User"}, "author_association": "OWNER",
                     "created_at": f"2026-01-01T00:{i // 60:02}:{i % 60:02}Z", "updated_at": "2026-01-02T00:00:00Z"}
def page(p, ids): json.dump(ids, open(f"{sys.argv[1]}/all-comments-{p}.json", "w"))
other = [c(i, 99) for i in range(1000, 800, -1)]  # on a pull request, or a closed issue
page(1, [c(791, 4), c(790, 1), c(789, 2), c(788, 3), c(787, 1)] + other[:95])
# A comment written meanwhile moved #1's c787 to the second page too: it counts once.
page(2, [c(787, 1), c(786, 3), c(785, 1), c(784, 1)] + other[95:191])
page(3, other[:100])
json.dump([c(i, 5) for i in (10, 11, 12)], open(f"{sys.argv[1]}/comments.json", "w"))
PY
  ORCHESTRATE_GH_API=rest "$PY" -I "$T" snapshot out o/api >/dev/null
  jq -e '[.issues[] | select(.comments > 0) | {(.ref): [.last_comments[].body]}] | add
    == {"o/api#1": ["c785", "c787", "c790"], "o/api#2": ["c789"], "o/api#3": ["c786", "c788"], "o/api#4": ["c791"], "o/api#5": ["c10", "c11", "c12"]}' out/snapshot.json
  # Two pages, then #5 on its own: one issue left is one call.
  [ "$(grep -c "/issues/comments?" "$GH_LOG")" -eq 2 ]
  [ "$(grep -c "/issues/[0-9]*/comments?" "$GH_LOG")" -eq 1 ]
  # Pages that finish no issue: one is read, then each issue.
  cp "$FIX/all-comments-3.json" "$FIX/all-comments-1.json"
  : >"$GH_LOG"
  ORCHESTRATE_GH_API=rest "$PY" -I "$T" snapshot out o/api >/dev/null
  [ "$(grep -c "/issues/comments?" "$GH_LOG")" -eq 1 ]
  [ "$(grep -c "/issues/[0-9]*/comments?" "$GH_LOG")" -eq 5 ]
}

@test "snapshot: the refusal is found past other stderr output, on one line or two, and only in gh's own message (#824, #836)" {
  rest_fixtures
  REFUSE=1 NOISE=1 run "$PY" -I "$T" snapshot out o/api
  [ "$status" -eq 0 ]
  [[ "$output" == *"GitHub refused GraphQL; reading over REST"* ]]
  [[ "$output" == *"o/api: 7 open issues, no checkout, over REST"* ]]
  rm "$ORCHESTRATE_STATE_DIR/gh-no-graphql"
  REFUSE=lines NOISE=1 run "$PY" -I "$T" snapshot out o/api
  [ "$status" -eq 0 ]
  [[ "$output" == *"GitHub refused GraphQL; reading over REST"* ]]
  # A 403, and GraphQL named only by the output before it: a failure, and no memory of a refusal.
  rm "$ORCHESTRATE_STATE_DIR/gh-no-graphql"
  SAML=1 NOISE=1 run "$PY" -I "$T" snapshot out o/api
  [ "$status" -eq 4 ]
  [[ "$output" != *"reading over REST"* ]]
  [[ "$output" == *"SAML enforcement"* ]]   # the error at the end of the output is in the message
  [ ! -e "$ORCHESTRATE_STATE_DIR/gh-no-graphql" ]
}

@test "snapshot: a repository with mutation in its name is read over GraphQL (#836)" {
  sed 's#o/api#o/mutation-lab#g' "$FIX/api.json" >x && mv x "$FIX/api.json"
  sed 's/name=api/name=mutation-lab/' bin/gh >x && cat x >bin/gh
  run "$PY" -I "$T" snapshot out o/mutation-lab
  [ "$status" -eq 0 ]
  [[ "$output" == *"o/mutation-lab: 7 open issues, no checkout"* ]]
  [[ "$output" != *"over REST"* ]]
}

@test "snapshot: a partial read is an error, not a small tracker" {
  jq '.data.repository.issues.totalCount = 60' fix/api.json >fix/x && mv fix/x fix/api.json
  run "$PY" -I "$T" snapshot out o/api
  [ "$status" -eq 4 ]
  [[ "$output" == *"read 7 of 60"* ]]
  [ ! -e out/snapshot.json ]
}

@test "snapshot: --checkout reads commits of the default branch, from a clone of that repository only" {
  git init -q --bare o/api.git
  git clone -q o/api.git clone 2>/dev/null
  git -C clone commit -q --allow-empty -m "Fix the wait (#3)"
  git -C clone push -q origin HEAD:main
  "$PY" -I "$T" snapshot out o/api --checkout o/api="$PWD/clone"
  "$PY" -I "$T" audit out >/dev/null
  audit=$(cat out/audit.md)
  [[ "$audit" == *"done lead: a merged change names it (1)"*"o/api#3 Old wait: "*"Fix the wait (#3)"* ]]
  run "$PY" -I "$T" snapshot out o/web --checkout o/web="$PWD/clone"
  [ "$status" -eq 4 ]
  [[ "$output" == *"not of o/web"* ]]
}

@test "audit: an open blocker without the 'blocked' label is fixed mechanically, unless something else speaks for the issue (#827)" {
  fixes() { # JQ: what it changes in o/api#5, whose blocker o/api#2 is open; prints its mechanical labels
    snap
    jq "$1" out/snapshot.json >x && mv x out/snapshot.json
    "$PY" -I "$T" audit out >/dev/null
    jq -r '.issues[] | select(.ref == "o/api#5") | .add_labels // [] | join(",")' out/mechanical.json
  }
  finding="## open blocker, no 'blocked' label (1)"
  [ "$(fixes .)" = blocked ]
  [[ "$(cat out/audit.md)" == *"$finding"$'\n\n'"- o/api#5 Format: o/api#2"* ]]
  # The fix is what apply would write: that label and nothing else.
  "$PY" -I "$T" merge plan.json out/mechanical.json
  run check --only issues
  [ "$status" -eq 0 ]
  [[ "$output" == *"WOULD o/api#5 +blocked"* ]]
  # A closed blocker beside the open one isn't named.
  [ "$(fixes '.issues["o/api#5"].blocked_by["o/api#9"] = "CLOSED"')" = blocked ]
  jq -e '.issues[] | select(.ref == "o/api#5") | .why == "blocked by o/api#2, which is open"' out/mechanical.json
  # On its own it needs no judgment: without its decision lead the issue is in no shard.
  [ "$(fixes '.issues["o/api#5"].body = "## Done when"')" = blocked ]
  jq -se 'add | map(.ref) | index("o/api#5") == null' out/shards/*.json
  none() { [ -z "$(fixes "$1")" ] && [[ "$(cat out/audit.md)" != *"open blocker, no 'blocked' label"* ]] || { echo "fixed anyway: $1"; return 1; }; }
  none '.issues["o/api#5"].blocked_by["o/api#2"] = "CLOSED"'
  none '.issues["o/api#5"].labels += ["blocked"]'
  none '.issues["o/api#5"].labels += ["epic"]'
  none 'del(.repos["o/api"].labels.blocked)'
  # Queued or ready work that waits is a person's call, not a label to add.
  none '.issues["o/api#5"].labels += ["cloud-ready"]'
  [[ "$(cat out/audit.md)" == *"## 'cloud-ready', but it can't start (1)"*"- o/api#5 Format: o/api#2"* ]]
  none '.issues["o/api#5"].labels += ["queued"]'
  [[ "$(cat out/audit.md)" == *"## 'queued', but it can't start (1)"*"- o/api#5 Format: o/api#2"* ]]
}

@test "audit: an issue whose every sub-issue is closed needs judgment, one with an open one doesn't (#827)" {
  subs() { # SUB_ISSUES of o/api#1, which nothing else puts in a shard
    snap
    jq --argjson s "$1" '.issues["o/api#1"].sub_issues = $s' out/snapshot.json >x && mv x out/snapshot.json
    "$PY" -I "$T" audit out >/dev/null
    jq -s 'add | map(select(.ref == "o/api#1") | .findings)' out/shards/*.json
  }
  subs '{"o/api#20":"CLOSED","o/web#21":"CLOSED"}' >got
  jq -e '. == [["every sub-issue is closed: 2 closed"]]' got
  [[ "$(cat out/audit.md)" == *"## every sub-issue is closed (1)"$'\n\n'"- o/api#1 Epic: 2 closed"* ]]
  # It is only a lead: nothing is closed mechanically.
  jq -e '.issues | map(.ref) | index("o/api#1") == null' out/mechanical.json
  for s in '{"o/api#20":"CLOSED","o/api#6":"OPEN"}' '{}'; do
    subs "$s" >got
    jq -e '. == []' got
    [[ "$(cat out/audit.md)" != *"every sub-issue is closed"* ]]
  done
}

@test "audit and apply: from-decision is made in each repository that lacks it, but not where its own label file has a name for it (#847)" {
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  snap
  "$PY" -I "$T" audit out >said
  grep -qF "Shared label 'from-decision' to make in: o/api, o/web." said
  jq -e '.labels == [{name: "from-decision", color: "0e8a16", description: "Implements a recorded owner decision",
    repos: ["o/api", "o/web"]}]' out/mechanical.json
  # o/web keeps its own label file: triage makes nothing there and says what the file lacks.
  mkdir -p state/o__web
  printf 'from-decision\tdecision-work\n' >state/o__web/labels.tsv
  "$PY" -I "$T" audit out >said
  grep -qF "o/web lacks the label 'decision-work', its own name for 'from-decision'" said
  jq -e '.labels | map(.repos) == [["o/api"]]' out/mechanical.json
  "$PY" -I "$T" merge plan.json out/mechanical.json
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [ "$(grep -cE 'POST repos/[^/ ]+/[^/ ]+/labels ' "$GH_LOG")" -eq 1 ]
  grep -q 'POST repos/o/api/labels .*from-decision' "$GH_LOG"
  # Both have it now, in another case or under the repository's own name: nothing to declare.
  jq '. + [{name: "From-Decision", description: null}, {name: "decision-work", description: null}]' fix/labels.json >l && mv l fix/labels.json
  snap
  "$PY" -I "$T" audit out >said
  run ! grep -qi "from-decision" said
  jq -e '.labels == []' out/mechanical.json
}

@test "audit: --since and --all choose what is judged, --shard-size and the epics how it is dealt (#827)" {
  snap
  shards() { # AUDIT_ARGS...: the numbers in each shard, as [[1,6],[2]]
    "$PY" -I "$T" audit out "$@" >/dev/null
    jq -sc 'map(map(.number))' out/shards/*.json
  }
  # Only the issues with a finding that needs judgment; o/api#4 belongs to a bot.
  [ "$(shards)" = "[[2,3,5,8,7]]" ]
  # The day itself counts: o/api#6 is from 2026-01-06. Its epic, from 01-01, stays out.
  [ "$(shards --since 2026-01-06)" = "[[6,2,3,5,8,7]]" ]
  [ "$(shards --since 2026-01-07)" = "[[2,3,5,8,7]]" ]
  # All: an epic's issue beside the epic, before the lower numbers; o/web after o/api. Never the bot's.
  [ "$(shards --all)" = "[[1,6,2,3,5,8,7]]" ]
  [ "$(shards --all --shard-size 3)" = "[[1,6,2],[3,5,8],[7]]" ]
  [ "$(cd out/shards && echo *)" = "01.json 02.json 03.json" ]
  [ "$(shards --all --shard-size 7)" = "[[1,6,2,3,5,8,7]]" ]   # the shards of the run before are gone
  # A grandchild goes with the top of its tree, and by number, not by digits.
  jq '.issues["o/api#8"].parent = "o/api#6" | .issues["o/api#10"] = (.issues["o/api#2"] | .ref = "o/api#10" | .number = 10)' \
    out/snapshot.json >x && mv x out/snapshot.json
  [ "$(shards --all --shard-size 4)" = "[[1,6,8,2],[3,5,10,7]]" ]
  for bad in "--since 2026-1-6" "--since yesterday" "--shard-size 0" "--shard-size -1" "--shard-size x"; do
    # shellcheck disable=SC2086 # an option and its value
    run "$PY" -I "$T" audit out $bad
    [ "$status" -eq 2 ] || { echo "accepted: $bad"; false; }
  done
  [ ! -s "$GH_LOG" ]
}

@test "settings: bot_labels with a wildcard, skip_labels and repos overrides reach audit and apply (#827)" {
  jq '. + [{name: "hive-mac", description: null}, {name: "hive", description: null}, {name: "dependencies", description: null}]' \
    fix/labels.json >x && mv x fix/labels.json
  with() { # SETTINGS
    printf '%s\n' "$1" >s.json
    "$PY" -I "$T" snapshot out o/api o/web --settings s.json >/dev/null
    "$PY" -I "$T" audit out --all >/dev/null
  }
  plan() { # REF FIELD LABEL
    jq -n --arg r "$1" --arg f "$2" --arg l "$3" '{issues: [{ref: $r, why: "w", ($f): [$l]}]}' >plan.json
    run check
  }
  bots() { plan "$@"; [ "$status" -eq 3 ] && [[ "$output" == *"$1: label '$3' belongs to a bot"* ]] || { echo "not refused: $*"; echo "$output"; return 1; }; }
  ours() { plan "$@"; [ "$status" -eq 0 ] || { echo "refused: $*"; echo "$output"; return 1; }; }

  with '{"bot_labels":["hive-*"]}'
  bots o/api#2 add_labels hive-mac
  bots o/api#2 remove_labels hive-mac
  ours o/api#2 add_labels hive
  ours o/api#2 add_labels dependencies   # a default: the setting replaces the list
  echo '{"labels":[{"repos":["o/api"],"name":"hive-linux","color":"aabbcc","description":"d"}]}' >plan.json
  run check
  [ "$status" -eq 3 ]
  [[ "$output" == *"label hive-linux belongs to a bot"* ]]

  # skip_labels: o/api#3 (blocked) is the bot's now, and o/api#4 (main-red) isn't any more.
  with '{"skip_labels":["blocked"]}'
  [[ "$(cat out/audit.md)" == *"1 belong to a bot"* ]]
  jq -se 'add | map(.ref) | (index("o/api#3") == null) and (index("o/api#4") != null)' out/shards/*.json
  plan o/api#3 add_labels enhancement
  [ "$status" -eq 3 ]
  [[ "$output" == *"o/api#3: a bot opens and closes this issue"* ]]
  ours o/api#4 add_labels enhancement

  # repos: only for that repository, however it is spelled; a key it doesn't have comes from the rest.
  with '{"types":["bug"],"bot_labels":["hive-*"],"repos":{"O/API":{"types":["enhancement"]},"o/web":{"bot_labels":["dependencies"]}}}'
  none=$(sed -n '/^## no type /,/^## /p' out/audit.md)
  [[ "$none" == *"- o/api#2 "* && "$none" != *"o/web#"* ]]
  bots o/api#2 add_labels hive-mac
  ours o/web#7 add_labels hive-mac
  bots o/web#7 add_labels dependencies
  ours o/api#2 add_labels dependencies
  sed 's#o/web#O/Web#g' out/snapshot.json >x
  jq '.settings.repos |= with_entries(.key |= ascii_downcase)' x >out/snapshot.json   # GitHub's spelling has capitals
  bots O/Web#7 add_labels dependencies
}

@test "settings: a file that isn't JSON or isn't there is refused before any GitHub call (#827)" {
  echo '{"types": [' >s.json
  run "$PY" -I "$T" snapshot out o/api --settings s.json
  [ "$status" -eq 3 ]
  [[ "$output" == *"doesn't have the form it should"* && "$output" != *Traceback* ]]
  run "$PY" -I "$T" snapshot out o/api --settings missing.json
  [ "$status" -eq 2 ]
  [[ "$output" == *"missing.json"* && "$output" != *Traceback* ]]
  [ ! -s "$GH_LOG" ]
  [ ! -e out ]
}

# rate REMAINING: what GitHub says is left of the hour, for the pacer.
rate() {
  jq -n --argjson n "$1" --argjson r "$((ORCHESTRATE_NOW + 1000))" \
    '{limit: 5000, remaining: $n, reset: $r} | {resources: {core: ., graphql: ., search: .}}' >"$FIX/rate.json"
}

@test "pacer: every gh call goes through gh-shim, and out of budget is exit 75 with nothing written (#827)" {
  "$PY" -I "$T" snapshot plain o/api o/web >/dev/null
  # The pacer runs without bashcov's trace, as the fake gh does: it would push the pacer's message out
  # of the part of stderr that triage.py keeps.
  paced() { env -u SHELLOPTS -u BASH_XTRACEFD "$PY" -I "$T" "$@"; }
  check() { paced apply plan.json --snapshot out "$@"; }
  # On, with the pacer's fake clock: waits are logged, not slept.
  unset TRIAGE_PACER GH_BUDGET_PRIORITY GH_BUDGET_MAX_WAIT GH_BUDGET_TTL
  export ORCHESTRATE_NOW=1790510400 GH_BUDGET_FAKE_SLEEP=1
  budget="$ORCHESTRATE_STATE_DIR/gh-budget/rate_limit.json"
  [ ! -e "$budget" ]
  rate 5000
  : >"$GH_LOG"
  paced snapshot out o/api o/web >/dev/null
  jq -e --slurpfile p plain/snapshot.json 'del(.taken) == ($p[0] | del(.taken))' out/snapshot.json
  [ "$(grep -c '^api rate_limit' "$GH_LOG")" -eq 1 ]
  # Each call was counted: two GraphQL reads, and the labels and milestones of two repositories.
  jq -e '.resources | .graphql.remaining == 4998 and .core.remaining == 4996' "$budget"

  # Below the floor of its priority: no call goes out, for a read or for a write.
  spent() { rm -rf "$ORCHESTRATE_STATE_DIR/gh-budget"; rate "$1"; : >"$GH_LOG"; }
  spent 900
  run paced snapshot late o/api
  [ "$status" -eq 75 ]
  # A GraphQL read goes through gh-read.sh, whose line carries the pacer's (#836).
  [[ "$output" == *"rate limit: gh-read: budget "*" msg=gh-budget: out-of-budget priority=normal resource=graphql remaining=900"* ]]
  [ ! -e late ]
  # The snapshot is from the real clock, so apply takes it.
  echo '{"issues":[{"ref":"o/api#2","add_labels":["blocked"],"comment":"Hello.","why":"w"}]}' >plan.json
  plan_id=$(id)
  spent 900
  run check --yes "$plan_id"
  [ "$status" -eq 75 ]
  [[ "$output" == *"Rate limit, stopped: gh-budget: out-of-budget"*"Run the same command later"* ]]
  [ "$(grep -vc '^api rate_limit' "$GH_LOG" || true)" -eq 0 ]
  # With budget again, the same command writes both, through the pacer.
  spent 5000
  run check --yes "$plan_id"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '-X POST' "$GH_LOG")" -eq 2 ]
  jq -e --argjson n "$(grep -vc '^api rate_limit' "$GH_LOG")" '.resources.core.remaining == 5000 - $n' "$budget"
}

@test "merge: the first fragment wins and a disagreement exits 3" {
  echo '{"issues":[{"ref":"o/api#2","add_labels":["bug"],"milestone":"M1","why":"a"}]}' >a.json
  echo '{"issues":[{"ref":"o/api#2","add_labels":["blocked"],"milestone":"M2","why":"b"}]}' >b.json
  run "$PY" -I "$T" merge plan.json a.json b.json
  [ "$status" -eq 3 ]
  [[ "$output" == *"CONFLICT o/api#2 milestone: kept 'M1', dropped 'M2'"* ]]
  jq -e '.issues == [{"ref":"o/api#2","add_labels":["blocked","bug"],"milestone":"M1","why":"a; b"}]' plan.json
  # A move that one fragment names doesn't cover what another one replaces.
  snap
  echo '{"milestones":[{"repo":"o/api","title":"M2"}],"issues":[{"ref":"o/api#6","milestone":"M2","move":["milestone"],"why":"a"}]}' >a.json
  echo '{"issues":[{"ref":"o/api#6","parent":"#3","why":"b"}]}' >b.json
  "$PY" -I "$T" merge plan.json a.json b.json
  run check
  [ "$status" -eq 3 ]
  [[ "$output" == *"its parent is 'o/api#1'"* ]]
}

@test "merge: a reason that several fragments give is written once, whatever stands between (#827)" {
  for n in 1 2 3; do echo "{\"issues\":[{\"ref\":\"o/api#2\",\"why\":\"w$((n % 2))\"}]}" >"$n.json"; done
  "$PY" -I "$T" merge plan.json 1.json 2.json 3.json
  jq -e '.issues == [{"ref":"o/api#2","why":"w1; w0"}]' plan.json
}

# The model: fragments drawn from a few names, so that they often meet, merged in several orders.
# Every plan is what the model below says for its order, and between two orders only the winner of a
# disagreement, the order of rows and the order of the reasons may differ.
@test "property: merge keeps the first fragment's word, and the order of fragments changes nothing else (#827)" {
  local seed=${MERGE_SEED:-$RANDOM}
  echo "seed $seed (MERGE_SEED=$seed to repeat)"
  "$PY" -I - "$T" "$seed" <<'PY'
import argparse, contextlib, importlib.util, io, json, random, sys

spec = importlib.util.spec_from_file_location("triage", sys.argv[1])
sys.dont_write_bytecode = True
triage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(triage)
rnd = random.Random(int(sys.argv[2]))
LISTS = {"add_labels": "abc", "remove_labels": "cde", "blocked_by": ["#1", "#2"], "blocks": ["#3", "#4"],
         "move": ["milestone", "parent"]}
WORDS = {"milestone": ["M1", "M2"], "parent": ["#8", "#9"], "comment": ["Hi.", "Ho."],
         "close": [{"as": "fixed", "pr": 3}, {"as": "completed"}]}


def some(chance):
    return rnd.random() < chance


def fragment():
    f = {"issues": [], "labels": [], "milestones": [], "new_issues": []}
    for _ in range(rnd.randrange(4)):
        x = {"ref": rnd.choice(["o/api#1", "O/API#1", "o/api#2", "o/web#1"])}
        x.update({k: rnd.sample(list(v), rnd.randrange(len(v) + 1)) for k, v in LISTS.items() if some(.3)})
        x.update({k: rnd.choice(v) for k, v in WORDS.items() if some(.25)})
        if some(.8):
            x["why"] = rnd.choice(["w1", "w2", "w3"])
        f["issues"].append(x)
    for _ in range(rnd.randrange(2)):
        f["labels"].append({"repos": rnd.sample(["o/api", "o/web"], rnd.randrange(1, 3)), "name": rnd.choice("xy"),
                            "color": "aabbcc", "description": rnd.choice(["d1", "d1", "d2"])})
    for _ in range(rnd.randrange(2)):
        f["milestones"].append({"repo": "o/api", "title": rnd.choice(["M1", "M2"]), "description": rnd.choice(["d1", "d1", "d2"])})
    for _ in range(rnd.randrange(2)):
        f["new_issues"].append({"key": rnd.choice("kl"), "title": "t", "body": rnd.choice(["b1", "b1", "b2"])})
    return {k: v for k, v in f.items() if v or some(.5)}


def firsts(rows, key):
    """The first row of each key, in the order they came, and whether a later one differs."""
    out, differ = {}, False
    for x in rows:
        differ |= out.setdefault(key(x), x) != x
    return list(out.values()), differ


def model(fragments):
    def rows(kind):
        return [x for f in fragments for x in f.get(kind, [])]

    labels, c1 = firsts([{**x, "repos": [r]} for x in rows("labels") for r in x["repos"]], lambda x: (x["repos"][0], x["name"]))
    milestones, c2 = firsts(rows("milestones"), lambda x: (x["repo"], x["title"]))
    new, c3 = firsts(rows("new_issues"), lambda x: x["key"])
    conflict, issues = c1 or c2 or c3, []
    for name in sorted({x["ref"].lower() for x in rows("issues")}):
        mine = [x for x in rows("issues") if x["ref"].lower() == name]
        out = {"ref": mine[0]["ref"], "why": "; ".join(dict.fromkeys(x["why"] for x in mine if "why" in x))}
        for k in LISTS:
            union = {e for x in mine for e in x.get(k, [])}
            if union:
                out[k] = sorted(union)
        for k in WORDS:
            said = [x[k] for x in mine if k in x]
            if said:
                out[k] = said[0]
                conflict |= any(v != said[0] for v in said)
        conflict |= bool(set(out.get("add_labels", [])) & set(out.get("remove_labels", [])))
        issues.append(out)
    return {"labels": labels, "milestones": milestones, "issues": issues, "new_issues": new}, conflict


def merge(fragments):
    names = []
    for n, f in enumerate(fragments):
        names.append(f"f{n}.json")
        with open(names[-1], "w") as out:
            json.dump(f, out)
    said, code = io.StringIO(), None
    with contextlib.redirect_stdout(said):
        try:
            triage.merge(argparse.Namespace(plan="merged.json", fragments=names))
        except SystemExit as e:
            code = e.code
    with open("merged.json") as f:
        plan = json.load(f)
    assert (code == 3) == ("CONFLICT" in said.getvalue()) and code in (0, 3), (code, said.getvalue())
    return plan, code == 3


def unordered(plan, conflict):
    """What no order may change: the rows, and without a conflict all that is in them."""
    key = {"labels": lambda x: (x["repos"][0], x["name"]), "milestones": lambda x: x["title"],
           "issues": lambda x: x["ref"].lower(), "new_issues": lambda x: x["key"]}
    out = {}
    for kind, rows in plan.items():
        for x in rows:
            y = {k: v for k, v in x.items() if k not in ("ref", "why")}
            if conflict:  # a disagreement has another winner: which fields there are, and the lists
                y = {k: v if k in LISTS else None for k, v in y.items()}
            out[(kind, key[kind](x))] = (y, sorted(x.get("why", "").split("; ")))
    return out


agreed = clashed = 0
for case in range(400):
    fragments = [fragment() for _ in range(rnd.randrange(1, 5))]
    first = None
    for turn in range(4):
        got, want = merge(fragments), model(fragments)
        assert got == want, f"case {case}.{turn}\nfragments {json.dumps(fragments)}\ngot  {got}\nwant {want}"
        rest = (unordered(*got), got[1])
        first = first or rest
        assert rest == first, f"case {case}.{turn}: the order changed more\n{json.dumps(fragments)}\n{rest}\n{first}"
        rnd.shuffle(fragments)
    clashed += first[1]
    agreed += not first[1]
print(f"{agreed} cases agreed, {clashed} disagreed")
assert agreed > 40 and clashed > 40, "the generator makes only one kind of case"
PY
}

@test "apply: a plan a cloud pass pushed with its snapshot applies locally on the same id; a changed snapshot is refused (#824)" {
  git init -q --bare -b main store.git
  git clone -q store.git cloud 2>/dev/null
  git -C cloud commit -q --allow-empty -m init && git -C cloud push -q origin HEAD:main
  git clone -q store.git home 2>/dev/null
  # The cloud pass (briefs/triage.md): GraphQL refused, a fresh store with no plans/ yet.
  rest_fixtures
  REFUSE=1 "$PY" -I "$T" snapshot out o/api >/dev/null
  "$PY" -I "$T" audit out >/dev/null
  C=cloud/o__api/triage
  "$PY" -I "$T" merge "$C/plans/d.json" out/mechanical.json
  mkdir -p "$C/snapshots/d" && cp out/snapshot.json "$C/snapshots/d/"
  cid=$("$PY" -I "$T" apply "$C/plans/d.json" --snapshot "$C/snapshots/d" | sed -n 's/.*Plan id: //p')
  [ -n "$cid" ]
  "$BATS_TEST_DIRNAME/travel-store.sh" push --scan --store "$PWD/cloud" --repo o/api >/dev/null
  # The local session: the store's plan and snapshot, the cloud's id, and the writes go out.
  git -C home pull -q
  H=home/o__api/triage
  : >"$GH_LOG"
  run "$PY" -I "$T" apply "$H/plans/d.json" --snapshot "$H/snapshots/d" --yes "$cid"
  [ "$status" -eq 0 ]
  grep -q "sub_issues" "$GH_LOG"
  # A snapshot changed after the id was given is another plan: nothing is written.
  rm "$H/plans/d.json.applied.jsonl"
  jq '.issues["o/api#2"].title = "changed"' "$H/snapshots/d/snapshot.json" >x && mv x "$H/snapshots/d/snapshot.json"
  : >"$GH_LOG"
  run "$PY" -I "$T" apply "$H/plans/d.json" --snapshot "$H/snapshots/d" --yes "$cid"
  [ "$status" -eq 3 ]
  [[ "$output" == *"is for another plan, snapshot or --only"* ]]
  ! grep -q -- "-X POST" "$GH_LOG" || return 1
}

@test "apply: without --yes it asks GitHub nothing" {
  snap
  echo '{"issues":[{"ref":"api#2","add_labels":["blocked"],"blocked_by":["web#7"],"why":"w"}]}' >plan.json
  run check
  [ "$status" -eq 0 ]
  [[ "$output" == *"WOULD o/api#2 +blocked"*"WOULD o/api#2 blocked by o/web#7"*"2 action(s); nothing written. Plan id: "* ]]
  [ ! -s "$GH_LOG" ]
}

@test "apply: refuses a bad plan and names the problem" {
  snap
  refuses() { # refuses EXPECTED PLAN
    printf '%s\n' "$2" >plan.json
    run check --yes x "${@:3}"
    [ "$status" -eq 3 ] && [[ "$output" == *"$1"* ]] || { echo "wanted: $1"; echo "$output"; return 1; }
  }
  refuses "no 'why'" '{"issues":[{"ref":"o/api#2"}]}'
  refuses "unknown field 'issue'" '{"issue":[]}'
  refuses "add_labels needs a list" '{"issues":[{"ref":"o/api#2","add_labels":"bug","why":"w"}]}'
  refuses "unknown field 'label'" '{"issues":[{"ref":"o/api#2","label":["bug"],"why":"w"}]}'
  refuses "new_issues[0] k: no title" '{"new_issues":[{"key":"k","body":"b","why":"w"}]}'
  refuses "not an open issue in the snapshot" '{"issues":[{"ref":"o/api#99","why":"w"}]}'
  refuses "a bot opens and closes this issue" '{"issues":[{"ref":"o/api#4","why":"w"}]}'
  refuses "belongs to a bot" '{"issues":[{"ref":"o/api#2","add_labels":["main-red"],"why":"w"}]}'
  refuses "label 'nope' doesn't exist" '{"issues":[{"ref":"o/api#2","add_labels":["nope"],"why":"w"}]}'
  refuses "no open milestone 'Old'" '{"issues":[{"ref":"o/api#2","milestone":"Old","why":"w"}]}'
  refuses 'say "move": ["milestone"]' '{"milestones":[{"repo":"o/api","title":"M2"}],"issues":[{"ref":"o/api#3","milestone":"M2","why":"w"}]}'
  refuses "2 items for one issue" '{"issues":[{"ref":"o/api#2","why":"w"},{"ref":"api#2","why":"w"}]}'
  refuses "blocked-by cycle" '{"issues":[{"ref":"o/api#2","blocked_by":["#5"],"why":"w"}]}'
  refuses "parent cycle" '{"issues":[{"ref":"o/api#1","parent":"#6","why":"w"}]}'
  refuses "can't start" '{"issues":[{"ref":"o/api#5","add_labels":["cloud-ready"],"why":"w"}]}'
  refuses "new:k: 'cloud-ready'" '{"new_issues":[{"key":"k","repo":"o/api","title":"t","body":"b","labels":["cloud-ready"],"blocked_by":["#2"],"why":"w"}]}'
  refuses "o/api#6: 'cloud-ready'" '{"issues":[{"ref":"o/api#6","add_labels":["cloud-ready"],"why":"w"},{"ref":"o/api#2","blocks":["#6"],"why":"w"}]}'
  refuses "can't close it: it has epic" '{"issues":[{"ref":"o/api#1","close":{"as":"not_planned","evidence":"The upstream tool does this."},"why":"w"}]}'
  refuses "outside the snapshot" '{"issues":[{"ref":"o/api#2","blocks":["o/other#1"],"why":"w"}]}'
  refuses "evidence of 20" '{"issues":[{"ref":"o/api#2","close":{"as":"fixed","pr":3,"evidence":"done"},"why":"w"}]}'
  refuses "needs 'pr'" '{"issues":[{"ref":"o/api#2","close":{"as":"fixed","evidence":"src/a.rs:10 no longer crashes"},"why":"w"}]}'
  refuses "already has this title" '{"new_issues":[{"key":"k","repo":"o/api","title":"crash on START","body":"b","why":"w"}]}'
  refuses "names the private repository o/web" '{"issues":[{"ref":"o/api#2","comment":"Like o/web#7.","why":"w"}]}'
  refuses "names the private repository o/web" '{"issues":[{"ref":"o/api#2","comment":"Same as web#7.","why":"w"}]}'
  refuses "names the private repository o/web" '{"issues":[{"ref":"o/api#2","close":{"as":"fixed","pr":3,"evidence":"Fixed by the same change.\nweb#7 says so"},"why":"w"}]}'
  refuses "close it: it has needs-decision" '{"issues":[{"ref":"o/api#2","add_labels":["needs-decision"],"close":{"as":"not_planned","evidence":"The upstream tool does this."},"why":"w"}]}'
  refuses "label x in o/api: names the private" '{"labels":[{"repos":["o/api"],"name":"x","color":"aabbcc","description":"see o/web"}]}'
  refuses "milestone M3 in o/api: names the private" '{"milestones":[{"repo":"o/api","title":"M3","description":"after o/web ships"}]}'
  refuses "doesn't have the label" '{"labels":[{"repos":["o/api"],"name":"x","color":"aabbcc","description":"d"}],"issues":[{"ref":"o/api#2","add_labels":["x"],"why":"w"}]}' --only issues
  [ ! -s "$GH_LOG" ]
}

@test "apply: a parent with 100 sub-issues takes no more, closed ones included" {
  snap
  jq '.issues["o/api#1"].sub_issues = ([range(100; 200) | {"o/api#\(.)": "CLOSED"}] | add)' out/snapshot.json >x && mv x out/snapshot.json
  echo '{"issues":[{"ref":"o/api#2","parent":"#1","why":"w"}]}' >plan.json
  run check
  [ "$status" -eq 3 ]
  [[ "$output" == *"would have 101 sub-issues"* ]]
}

@test "apply: --yes takes only this plan's id, and that id covers --only" {
  snap
  echo '{"issues":[{"ref":"o/api#2","milestone":"M1","comment":"Hello.","why":"w"}]}' >plan.json
  all=$(id) part=$(id --only issues)
  [ "$all" != "$part" ]
  run check --yes "$all" --only issues
  [ "$status" -eq 3 ]
  echo '{"issues":[{"ref":"o/api#2","milestone":"M1","comment":"Changed.","why":"w"}]}' >plan.json
  run check --yes "$all"
  [ "$status" -eq 3 ]
  [[ "$output" == *"for another plan"* ]]
  [ ! -s "$GH_LOG" ]
}

@test "apply: a yes doesn't carry over to another snapshot" {
  "$PY" -I "$T" snapshot out o/api >/dev/null
  echo '{"labels":[{"repos":["*"],"name":"x","color":"aabbcc","description":"d"}]}' >plan.json
  old=$(id)
  snap
  run check --yes "$old"
  [ "$status" -eq 3 ]
  [[ "$output" == *"for another plan, snapshot or --only"* ]]
  [ ! -s "$GH_LOG" ]
}

@test "apply: doesn't undo what a person changed since the snapshot" {
  snap
  # Issue 2 had the label bug and no milestone; issue 3 had blocked and M1.
  echo '{"issues":[{"ref":"o/api#2","add_labels":["bug"],"remove_labels":["epic"],"why":"w"},{"ref":"o/api#3","milestone":"M1","why":"w"}]}' >plan.json
  run check
  [[ "$output" == *"0 action(s)"* ]]
  LABELS='[{"name":"epic"}]' run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 action(s)"* ]]
  log=$(cat "$GH_LOG")
  [[ "$log" != *POST* && "$log" != *PATCH* && "$log" != *DELETE* ]]
}

@test "apply: a parent is replaced only when it is still the one the plan saw" {
  snap
  echo '{"issues":[{"ref":"o/api#6","parent":"#3","move":["parent"],"why":"w"}]}' >plan.json
  run check
  [[ "$output" == *"WOULD o/api#6 parent o/api#3 (was o/api#1)"* ]]
  PARENT=5 run check --yes "$(id)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"its parent changed since the snapshot"* ]]
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  log=$(cat "$GH_LOG")
  [[ "$log" == *'issues/3/sub_issues --input - {"sub_issue_id": 1006, "replace_parent": true}'* ]]
}

@test "apply: one run of a plan at a time" {
  snap
  echo '{"issues":[{"ref":"o/api#2","comment":"Hello.","why":"w"}]}' >plan.json
  yes=$(id)
  mkfifo hold
  "$PY" -I -c 'import fcntl
f = open("plan.json.applied.jsonl", "a"); fcntl.flock(f, fcntl.LOCK_EX); open("held2", "w").write("x"); open("hold").read()' 3>&- &
  holder=$!
  until [ -s held2 ]; do sleep 0.05; done
  run check --yes "$yes"
  : >hold
  wait "$holder"
  [ "$status" -eq 3 ]
  [[ "$output" == *"another run is applying this plan"* ]]
  [ ! -s "$GH_LOG" ]
  run check --yes "$yes"
  [ "$status" -eq 0 ]
}

@test "apply: an issue that moved to another repository is an error" {
  snap
  echo '{"issues":[{"ref":"o/api#2","comment":"Hello.","why":"w"}]}' >plan.json
  MOVED=2 run check --yes "$(id)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"o/api#2 moved to another repository"* ]]
  log=$(cat "$GH_LOG")
  [[ "$log" != *POST* ]]
}

@test "apply: a snapshot older than 24 hours writes nothing" {
  snap
  echo '{"issues":[{"ref":"o/api#2","milestone":"M1","why":"w"}]}' >plan.json
  jq '.taken = "2020-01-01T00:00:00+00:00"' out/snapshot.json >x && mv x out/snapshot.json
  run check --yes "$(id)"
  [ "$status" -eq 3 ]
  [[ "$output" == *"older than 24 hours"* ]]
  [ ! -s "$GH_LOG" ]
}

@test "apply: writes new issues, links and labels, and a rerun writes nothing again" {
  snap
  cat >plan.json <<'J'
{"labels":[{"repos":["*"],"name":"needs-plan","color":"aabbcc","description":"d"}],
 "new_issues":[{"key":"k","repo":"o/api","title":"decision: format","body":"b","labels":["needs-decision"],"milestone":"M1","blocks":["o/web#7"],"why":"w"}],
 "issues":[{"ref":"o/api#2","add_labels":["bug","needs-plan"],"parent":"#1","blocked_by":["new:k"],"comment":"Hello.","why":"w"}]}
J
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  log=$(cat "$GH_LOG")
  [[ "$log" == *'POST repos/o/web/labels --input - {"name": "needs-plan"'* ]]
  [[ "$log" == *'POST repos/o/api/issues --input - {"title": "decision: format", "body": "b", "labels": ["needs-decision"], "milestone": 1}'* ]]
  [[ "$log" == *'POST repos/o/web/issues/7/dependencies/blocked_by --input - {"issue_id": 1090}'* ]]
  [[ "$log" == *'POST repos/o/api/issues/2/labels --input - {"labels": ["needs-plan"]}'* ]]
  [[ "$log" == *'POST repos/o/api/issues/1/sub_issues --input - {"sub_issue_id": 1002}'* ]]
  [[ "$log" == *'POST repos/o/api/issues/2/dependencies/blocked_by --input - {"issue_id": 1090}'* ]]
  : >"$GH_LOG"
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 action(s)"* ]]
  log=$(cat "$GH_LOG")
  [[ "$log" != *POST* ]]
  run check
  [[ "$output" == *"DONE  new issue k in o/api"*"0 action(s); nothing written"* ]]
}

@test "apply: a rate limit exits 75 and the rerun goes on where it stopped" {
  snap
  echo '{"issues":[{"ref":"o/api#2","add_labels":["blocked"],"comment":"Hello.","why":"w"}]}' >plan.json
  LIMIT_ON="POST repos/o/api/issues/2/comments" run check --yes "$(id)"
  [ "$status" -eq 75 ]
  : >"$GH_LOG"
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 action(s)"* ]]
  log=$(cat "$GH_LOG")
  [[ "$log" == *"POST repos/o/api/issues/2/comments"* && "$log" != *"POST repos/o/api/issues/2/labels"* ]]
}

@test "apply: a comment whose answer was lost isn't posted twice" {
  snap
  echo '{"issues":[{"ref":"o/api#2","comment":"Hello.","why":"w"}]}' >plan.json
  FAIL_ON="POST repos/o/api/issues/2/comments" run check --yes "$(id)"
  [ "$status" -eq 1 ]
  echo '[{"body":"Hello.","html_url":"https://example.com/c"}]' >fix/comments.json
  : >"$GH_LOG"
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  log=$(cat "$GH_LOG")
  [[ "$log" != *POST* ]]
}

@test "apply: an issue that closed since the snapshot is left alone" {
  snap
  echo '{"issues":[{"ref":"o/api#2","add_labels":["blocked"],"why":"w"}]}' >plan.json
  CLOSED=2 run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip o/api#2: closed since the snapshot"* ]]
  log=$(cat "$GH_LOG")
  [[ "$log" != *POST* ]]
}

@test "apply: closes go through issue-close.sh, and not_planned posts its reason first" {
  snap
  mkdir orch
  printf '#!/usr/bin/env bash\nprintf "%%s " "$@" >>"$GH_LOG"; echo >>"$GH_LOG"\n' >orch/issue-close.sh
  chmod +x orch/issue-close.sh
  export TRIAGE_ORCHESTRATE="$PWD/orch"
  cat >plan.json <<'J'
{"issues":[{"ref":"o/api#2","close":{"as":"fixed","pr":9,"evidence":"src/a.rs:10 no longer crashes"},"why":"w"},
 {"ref":"o/api#3","close":{"as":"not_planned","evidence":"The upstream tool does this now."},"why":"w"}]}
J
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  log=$(cat "$GH_LOG")
  [[ "$log" == *"--repo o/api --issue 2 --as fixed --evidence src/a.rs:10 no longer crashes --pr 9"* ]]
  [[ "$log" == *'issues/3/comments --input - {"body": "The upstream tool does this now."}'*'PATCH repos/o/api/issues/3 --input - {"state": "closed", "state_reason": "not_planned"}'* ]]
}

@test "apply: a plan with a secret in any text it posts is refused, and the secret isn't printed" {
  snap
  secret=ghp_$(printf 'a%.0s' {1..36})
  jq -n --arg s "$secret" '{issues: [
    {ref: "o/api#2", comment: "Hello.\nThe key is \($s)", why: "w"},
    {ref: "o/api#3", close: {as: "not_planned", evidence: "Uses \($s) upstream."}, why: "w"},
    {ref: "o/api#5", close: {as: "fixed", pr: 9, evidence: "src/a.rs:10 has \($s)"}, why: "w"}],
    new_issues: [{key: "k", repo: "o/api", title: "Rotate \($s)", body: "## Done when\n\nIt is.", labels: ["bug"], why: "w"}]}' >plan.json
  : >"$GH_LOG"
  run check
  [ "$status" -eq 3 ]
  [[ "$output" == *"4 problem(s), nothing applied"* ]]
  [[ "$output" == *"o/api#2 comment "*"line 2 column 12 of its text (github-pat)"* ]]
  [[ "$output" == *"o/api#3 comment "* && "$output" == *"o/api#5 close as fixed: "* ]]
  [[ "$output" == *"new ...: erk found what looks like a secret in its name (github-pat)"* ]]
  [[ "$output" != *"$secret"* && "$output" != *"Plan id"* ]]
  [ ! -s "$GH_LOG" ]
  # A part that is left out isn't scanned.
  run check --only issues
  [ "$status" -eq 0 ]
}

@test "apply: without a working erk the check says so and --yes writes nothing" {
  snap
  echo '{"issues":[{"ref":"o/api#2","comment":"Hello.","why":"w"}]}' >plan.json
  yes=$(id)
  : >"$GH_LOG"
  ERK_STUB_FAIL=1 run check
  [ "$status" -eq 0 ]
  [[ "$output" == *"NOTE   not scanned for secrets, so --yes will refuse: erk scan failed (exit 2)"* ]]
  ERK_STUB_FAIL=1 run check --yes "$yes"
  [ "$status" -eq 3 ]
  ORCHESTRATE_ERK="$PWD/none" run check --yes "$yes"
  [ "$status" -eq 3 ]
  [[ "$output" == *"erk not found"* ]]
  # An erk that hangs is stopped at the time limit.
  ERK_STUB_HANG=1 ORCHESTRATE_ERK_TIMEOUT=1 run check
  [ "$status" -eq 0 ]
  [[ "$output" == *"so --yes will refuse: erk scan did not finish in 1 s"* ]]
  ERK_STUB_HANG=1 ORCHESTRATE_ERK_TIMEOUT=1 run check --yes "$yes"
  [ "$status" -eq 3 ]
  [ ! -s "$GH_LOG" ]
}

@test "apply: a secret in a milestone's title without a description, or after a line break in a title, is refused and not printed" {
  snap
  secret=ghp_$(printf 'a%.0s' {1..36})
  jq -n --arg s "$secret" '{milestones: [{repo: "o/api", title: "M \($s)", why: "w"}]}' >plan.json
  run check
  [ "$status" -eq 3 ]
  [[ "$output" == *"milestone ...: erk found what looks like a secret in its name (github-pat)"* ]]
  [[ "$output" != *"$secret"* && "$output" != *"Plan id"* ]]
  jq -n --arg s "$secret" '{new_issues: [{key: "k", repo: "o/api", title: "A\n\($s)", body: "## Done when\n\nIt is.", labels: ["bug"], why: "w"}]}' >plan.json
  run check
  [ "$status" -eq 3 ]
  [[ "$output" == *"new ...: erk found what looks like a secret in its name (github-pat)"* ]]
  [[ "$output" != *"$secret"* ]]
  # Such a milestone alone still needs a working erk.
  echo '{"milestones":[{"repo":"o/api","title":"M9","why":"w"}]}' >plan.json
  yes=$(id)
  : >"$GH_LOG"
  ERK_STUB_FAIL=1 run check --yes "$yes"
  [ "$status" -eq 3 ]
  [ ! -s "$GH_LOG" ]
}

@test "audit: a parent is proposed only when the body names no other issue it is part of (#805)" {
  parent() { # BODY: the mechanical parent of o/api#2
    jq --arg b "$1" '(.data.repository.issues.nodes[] | select(.number == 2) | .body) = $b' "$FIX/api.json" >api.new
    mv api.new "$FIX/api.json"
    snap
    "$PY" -I "$T" audit out >/dev/null
    jq -r '.issues[] | select(.ref == "o/api#2") | .parent // empty' out/mechanical.json
  }
  [ -z "$(parent $'Part of #1. It crashes.\nPart of #3 (second half).')" ]
  [[ "$(cat out/audit.md)" == *"## several 'Part of' (1)"*"- o/api#2 Crash on start: o/api#1 o/api#3"* ]]
  [ -z "$(parent $'Part of #1. It crashes.\nPart of: #3 (second half).')" ]
  # One that the snapshot doesn't have is another issue too.
  [ -z "$(parent $'Part of #1. It crashes.\nPart of elsewhere#3 (second half).')" ]
  [ "$(parent $'Part of #1. It is the part of #1 that crashes, and part of #2 itself.')" = "o/api#1" ]
}

@test "snapshot and apply: a string where a list belongs is refused by name (#805)" {
  bad() { # SETTINGS EXPECTED
    echo "$1" >s.json
    run "$PY" -I "$T" snapshot out o/api --settings s.json
    [ "$status" -eq 2 ] && [[ "$output" == *"$2"* && "$output" != *Traceback* ]] || { echo "wanted: $2"; echo "$output"; return 1; }
  }
  bad '{"types":"bug"}' "need a list of strings: types"
  bad '{"repos":{"o/a.b":{"bot_labels":["x",1]}}}' "repos.o/a.b.bot_labels"
  bad '{"devices":"ios=x"}' "unknown settings: devices"
  bad '{"x.types":["bug"]}' "unknown settings: x.types"
  bad '{"repos":["o/api"]}' "settings: needs an object"
  bad '["bug"]' "settings: needs an object"
  [ ! -s "$GH_LOG" ]
  echo '{"types":["bug"],"repos":{"o/api":{"types":["bug"]}}}' >s.json
  "$PY" -I "$T" snapshot out o/api --settings s.json
  snap
  close() { # FIELD EXPECTED
    echo "{\"issues\":[{\"ref\":\"o/api#2\",\"close\":{\"as\":\"completed\",\"evidence\":\"src/a.rs:10 no longer crashes\",$1},\"why\":\"w\"}]}" >plan.json
    run check
    [ "$status" -eq 3 ] && [[ "$output" == *"$2"* ]] || { echo "wanted: $2"; echo "$output"; return 1; }
  }
  close '"devices":"ios=ran it"' "o/api#2: close needs 'devices' as a list of strings, each platform=evidence"
  close '"pr":true' "close needs 'pr' as a number"
  close '"platforms":["ios"]' "close needs 'platforms' as a string"
}

@test "apply: a finished write that a newer snapshot shows undone is GONE, not DONE, and isn't redone (#805)" {
  snap
  echo '{"issues":[{"ref":"o/api#2","add_labels":["blocked"],"milestone":"M1","parent":"#1","blocked_by":["web#7"],"comment":"Hello.","why":"w"}]}' >plan.json
  check --yes "$(id)"
  # The snapshot from before the writes can't show them.
  run check
  [[ "$output" == *"DONE  o/api#2 +blocked"* && "$output" != *GONE* ]]
  # The label and the parent are still there; the milestone and the blocker were taken away.
  newer '.issues["o/api#2"] |= (.labels += ["blocked"] | .parent = "o/api#1")'
  run check
  [ "$status" -eq 0 ]
  [[ "$output" == *"GONE  o/api#2 milestone M1: written 20"*"undone in the newer snapshot; not written again"* ]]
  [[ "$output" == *"GONE  o/api#2 blocked by o/web#7: "* ]]
  [[ "$output" == *"DONE  o/api#2 comment "* ]]   # the snapshot can't tell
  [[ "$output" != *"+blocked"* && "$output" != *"parent"* && "$output" == *"0 action(s)"* ]]
  : >"$GH_LOG"
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [ "$(grep -cE -- '-X (POST|PATCH|DELETE)' "$GH_LOG" || true)" -eq 0 ]
  # A ledger from before the time was written down can't tell either.
  jq -c 'del(.at)' plan.json.applied.jsonl >x && mv x plan.json.applied.jsonl
  run check
  [[ "$output" == *"DONE  o/api#2 milestone M1"* && "$output" != *GONE* ]]
}

@test "apply: a copy of a plan without its ledger posts no comment, new issue or link again (#805)" {
  snap
  cat >plan.json <<'J'
{"new_issues":[{"key":"k","repo":"o/api","title":"decision: format","body":"b","why":"w"}],
 "issues":[{"ref":"o/api#2","blocked_by":["web#7"],"comment":"Hello.","why":"w"}]}
J
  yes=$(id)
  check --yes "$yes"
  mkdir copy && cp plan.json copy/
  echo '[{"body":"Hello.\r\n","html_url":"https://example.com/c"}]' >fix/comments.json
  echo '[{"id":1007}]' >fix/links.json
  copy() { rm -f copy/*.jsonl; : >"$GH_LOG"; run "$PY" -I "$T" apply copy/plan.json --snapshot out --yes "$yes"; }
  # The new issue's body was edited since: it is still the plan's, as it was made after the snapshot.
  echo '[{"number":90,"title":"decision: format","body":"edited","created_at":"2099-01-01T00:00:00Z"}]' >fix/all.json
  copy
  [ "$status" -eq 0 ]
  [ "$(grep -c "already on GitHub, not written again" <<<"$output")" -eq 3 ]
  [ "$(grep -c -- "-X POST" "$GH_LOG" || true)" -eq 0 ]
  jq -se 'any(.[]; (.op | startswith("new issue k")) and .result == 90)' copy/plan.json.applied.jsonl
  # An older issue with this title and another body, or a pull request, isn't.
  echo '[{"number":70,"title":"decision: format","body":"other","created_at":"2020-01-01T00:00:00Z"},
    {"number":71,"title":"decision: format","body":"b","created_at":"2099-01-01T00:00:00Z","pull_request":{"url":"u"}}]' >fix/all.json
  copy
  [ "$status" -eq 0 ]
  [ "$(grep -c -- "-X POST" "$GH_LOG")" -eq 1 ] || { echo "$output"; cat "$GH_LOG"; return 1; }
  grep -q 'POST repos/o/api/issues --input' "$GH_LOG"
}

# half: a plan whose new issue k is made (o/api#90), and whose comment on o/api#2 still has to be posted.
half() {
  snap
  cat >plan.json <<'J'
{"new_issues":[{"key":"k","repo":"o/api","title":"decision: format","body":"b","labels":["bug"],"parent":"#1","blocks":["#6"],"why":"w"}],
 "issues":[{"ref":"o/api#2","parent":"new:k","comment":"Hello.","why":"w"}]}
J
  LIMIT_ON="POST repos/o/api/issues/2/comments" run check --yes "$(id)"
  [ "$status" -eq 75 ]
}
NEW='.issues["o/api#90"] = (.issues["o/api#8"] + {ref: "o/api#90", number: 90, title: "decision: format", body: "b", labels: ["bug"], milestone: null, parent: "o/api#1"})'

@test "apply: a partly applied plan goes on with a fresh snapshot that has its own new issue (#805)" {
  half
  # 100 sub-issues, the new one among them: it isn't counted twice.
  newer "$NEW"' | .issues["o/api#2"].parent = "o/api#90" | .issues["o/api#6"].blocked_by = {"o/api#90": "OPEN"}
    | .issues["o/api#1"].sub_issues = ([range(101; 200) | {"o/api#\(.)": "CLOSED"}] | add + {"o/api#90": "OPEN"})'
  run check
  [ "$status" -eq 0 ]
  [[ "$output" == *"DONE  new issue k in o/api"*"WOULD o/api#2 comment "*"1 action(s)"* && "$output" != *GONE* ]]
  : >"$GH_LOG"
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- "-X POST" "$GH_LOG")" -eq 1 ]
  grep -q "POST repos/o/api/issues/2/comments" "$GH_LOG"
  # Somebody else's issue with that title is still a problem.
  newer '.issues["o/api#91"] = (.issues["o/api#90"] + {ref: "o/api#91", number: 91}) | del(.issues["o/api#90"])'
  mv plan.json.applied.jsonl kept
  run check
  [ "$status" -eq 3 ]
  [[ "$output" == *"o/api#91 already has this title"* ]]
}

@test "apply: with a fresh snapshot, a new issue whose answer was lost is known, and its changed links aren't redone (#805)" {
  half
  # As when the answer to the POST never came: the ledger has the start only.
  jq -c 'select((.op | startswith("new issue") | not) or (has("result") | not))' plan.json.applied.jsonl >x && mv x plan.json.applied.jsonl
  jq -c 'select(.op | startswith("new:k parent") | not)' plan.json.applied.jsonl >x && mv x plan.json.applied.jsonl
  newer "$NEW"' | .issues["o/api#90"].parent = "o/api#3" | .issues["o/api#2"].parent = "o/api#90"'
  run check
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip new:k parent o/api#1: its parent is o/api#3 now"* ]]   # a person's choice
  [[ "$output" == *"GONE  o/api#6 blocked by new:k: "* ]]
  : >"$GH_LOG"
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [ "$(grep -cE "POST repos/o/api/issues --input|sub_issues --input" "$GH_LOG" || true)" -eq 0 ]
  jq -se 'any(.[]; (.op | startswith("new issue k")) and .result == 90)' plan.json.applied.jsonl
}

@test "apply: a link is skipped when the issue on its other side closed or moved since the snapshot (#805)" {
  snap
  one() { # ITEM: its link with o/api#3, closed since
    echo "{\"issues\":[{\"ref\":\"o/api#2\",$1,\"why\":\"w\"}]}" >plan.json
    rm -f plan.json.applied.jsonl; : >"$GH_LOG"
    CLOSED=3 run check --yes "$(id)"
    [ "$status" -eq 0 ] && [[ "$output" == *"o/api#3 closed since the snapshot"*"0 action(s)"* ]] &&
      [ "$(grep -c -- "-X POST" "$GH_LOG" || true)" -eq 0 ] || { echo "$output"; return 1; }
  }
  one '"parent":"#3"'
  one '"blocked_by":["#3"]'
  one '"blocks":["#3"]'
  MOVED=3 run check --yes "$(id)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"o/api#3 moved to another repository"* ]]
  # One that was closed in the snapshot already is what the plan's reader saw.
  echo '{"issues":[{"ref":"o/api#2","blocked_by":["#9"],"why":"w"}]}' >plan.json
  CLOSED=9 run check --yes "$(id)"
  [ "$status" -eq 0 ]
  grep -q "POST repos/o/api/issues/2/dependencies/blocked_by" "$GH_LOG"
}

@test "apply: one of several added labels, a moved milestone or a moved parent that a person changed is GONE (#805)" {
  snap
  cat >plan.json <<'J'
{
 "issues":[{"ref":"o/api#2","add_labels":["blocked","epic"],"why":"w"},
 {"ref":"o/api#6","parent":"#3","milestone":"M1","move":["parent"],"why":"w"}]}
J
  check --yes "$(id)"
  run check
  [[ "$output" == *"DONE  o/api#2 +blocked, epic"* && "$output" != *GONE* ]]
  gone() {
    run check
    [ "$status" -eq 0 ]
    [[ "$output" == *"GONE  o/api#2 +epic: written 20"* && "$output" != *"+blocked"* ]]
    [[ "$output" == *"GONE  o/api#6 parent o/api#3 (was o/api#1): "* && "$output" == *"GONE  o/api#6 milestone M1: "* ]]
    [[ "$output" == *"0 action(s)"* && "$output" != *WOULD* ]]
    : >"$GH_LOG"
    run check --yes "$(id)"
    [ "$status" -eq 0 ]
    [ "$(grep -cE -- '-X (POST|PATCH|DELETE)' "$GH_LOG" || true)" -eq 0 ]
  }
  newer '.issues["o/api#2"].labels += ["blocked"] | .issues["o/api#6"] |= (.parent = "o/api#5" | .milestone = "M2") | .repos["o/api"].milestones.M2 = {number: 3, state: "open"}'
  gone
  jq -se 'any(.[]; .result == ["blocked","epic"])' plan.json.applied.jsonl
  # A ledger that has the names of the labels in the action only.
  jq -c 'if .result | type == "array" then .result = true else . end' plan.json.applied.jsonl >x && mv x plan.json.applied.jsonl
  gone
}

@test "apply: a partly applied plan that closed an issue goes on with a fresh snapshot (#805)" {
  snap
  cat >plan.json <<'J'
{"issues":[{"ref":"o/api#2","close":{"as":"not_planned","evidence":"The upstream tool does this now."},"why":"w"},
 {"ref":"o/api#3","comment":"Hello.","why":"w"}]}
J
  LIMIT_ON="POST repos/o/api/issues/3/comments" run check --yes "$(id)"
  [ "$status" -eq 75 ]
  newer 'del(.issues["o/api#2"])'
  run check
  [ "$status" -eq 0 ]
  [[ "$output" == *"o/api#2: an earlier run of this plan closed it (as not_planned)"*"WOULD o/api#3 comment "*"1 action(s)"* ]]
  : >"$GH_LOG"
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- "-X POST" "$GH_LOG")" -eq 1 ]
  # One that somebody else closed is still refused.
  rm plan.json.applied.jsonl
  run check
  [ "$status" -eq 3 ]
  [[ "$output" == *"o/api#2: not an open issue in the snapshot"* ]]
}

@test "apply: a copied plan finds its new issue past the newest 100 (#805)" {
  snap
  echo '{"new_issues":[{"key":"k","repo":"o/api","title":"decision: format","body":"b","why":"w"}]}' >plan.json
  jq -n '[range(100) | {number: (200 + .), title: "t", body: "", created_at: "2099-01-01T00:00:00Z"}]' >fix/all.json
  echo '[{"number":90,"title":"decision: format","body":"b","created_at":"2099-01-01T00:00:00Z"}]' >fix/all2.json
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- "-X POST" "$GH_LOG" || true)" -eq 0 ]
  # A page that ends before the snapshot is the last one read.
  rm plan.json.applied.jsonl; : >"$GH_LOG"
  jq '.[99].created_at = "2020-01-01T00:00:00Z"' fix/all.json >x && mv x fix/all.json
  run check --yes "$(id)"
  [ "$status" -eq 0 ]
  [ "$(grep -c "page=2" "$GH_LOG" || true)" -eq 0 ]
  grep -q 'POST repos/o/api/issues --input' "$GH_LOG"
}

# edit JQ: out/snapshot.json, changed by JQ.
edit() { jq "$1" out/snapshot.json >x && mv x out/snapshot.json; }
ready() { "$PY" -I "$T" ready out "$@" 2>/dev/null; }

@test "diff: names what is new, closed, changed and unblocked, and nothing else (#822)" {
  snap
  cp -R out old
  # The same tracker: a touched issue (updated, a label, another spelling of an App's login) is no change.
  edit '.issues["o/api#8"].updated = "2026-02-02T00:00:00Z" | .issues["o/api#8"].labels += ["enhancement"]'
  run "$PY" -I "$T" diff old out
  [ "$status" -eq 0 ]
  [ "$output" = "0 new, 0 closed, 0 changed, 0 unblocked" ]
  newer 'del(.issues["o/api#4"])
    | .issues["o/api#20"] = (.issues["o/api#8"] | .ref = "o/api#20" | .number = 20 | .title = "Fresh\tone\n")
    | .issues["o/api#8"].body = "other" | .issues["o/api#6"].comments = 2
    | .issues["o/api#5"].blocked_by["o/api#2"] = "CLOSED"
    | .issues["o/api#3"].labels = ["bug"]'
  run "$PY" -I "$T" diff old out
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\t%s\t%s\t%s\n' new "o/api#20" "Fresh one" "opened 2026-01-08" \
    closed "o/api#4" "main is red" "" \
    changed "o/api#6" Step "2 comment(s) more" changed "o/api#8" Alone body \
    unblocked "o/api#3" "Old wait" "was: blocked" unblocked "o/api#5" Format "was: o/api#2"
    echo "1 new, 1 closed, 2 changed, 2 unblocked")" ]
  [ ! -s "$GH_LOG" ]
  # The older one goes first.
  run "$PY" -I "$T" diff out old
  [ "$status" -eq 2 ]
  [[ "$output" == *"the older snapshot goes first"* ]]
}

@test "diff: a stale label, one hold of two, an edited comment, and a repository only one snapshot has (#822)" {
  snap
  edit '.issues["o/api#5"].labels += ["blocked"] | .issues["o/api#8"].labels += ["needs-human", "needs-evidence"]
    | .issues["o/api#6"] += {comments: 1, last_comments: [{author: "waaagh-bot", created: "2026-01-01T00:00:00Z", body: "a"}]}
    | .issues["o/api#2"] += {comments: 1, last_comments: [{author: "waaagh-bot", created: "2026-01-01T00:00:00Z", body: "a"}]}'
  cp -R out old
  newer '.issues["o/api#5"].blocked_by["o/api#2"] = "CLOSED" | .issues["o/api#8"].labels -= ["needs-human"]
    | .issues["o/api#6"].last_comments[0].body = "b" | .issues["o/api#2"].last_comments[0].author = "waaagh-bot[bot]"
    | del(.repos["o/web"], .issues["o/web#7"])'
  run "$PY" -I "$T" diff old out
  [ "$status" -eq 0 ]
  [ "$output" = "$(echo "o/web: only in old, not compared"
    printf '%s\t%s\t%s\t%s\n' changed "o/api#6" Step comments \
      unblocked "o/api#5" Format "was: o/api#2 blocked; still labelled blocked"
    echo "0 new, 0 closed, 1 changed, 1 unblocked")" ]
}

@test "ready: leaves out what is held, epics and a bot's issues (#822)" {
  snap
  run "$PY" -I "$T" ready out
  [ "$status" -eq 0 ]
  # Not #1 (epic), #3 (labelled blocked, its blocker closed), #4 (main-red) or #5 (an open blocker).
  [ "$output" = "$(printf '%s\tbug\t%s\n' "o/api#2" "Crash on start" "o/api#6" Step "o/api#8" Alone "o/web#7" "Crash on start"
    echo "4 ready")" ]
  local l
  for l in needs-decision needs-evidence needs-human blocked; do
    snap
    edit ".issues[\"o/api#8\"].labels += [\"$l\"]"
    [ "$(ready | cut -f1 | tr '\n' ' ')" = "o/api#2 o/api#6 o/web#7 " ]
  done
  # The snapshot's settings say what an epic is.
  snap
  edit '.settings = {repos: {"O/API": {epic_labels: ["epic", "bug"]}}}'
  [ "$(ready | cut -f1)" = "o/web#7" ]
  [ ! -s "$GH_LOG" ]
}

@test "ready: an issue is reported once, and again only when it changed (#822)" {
  snap
  # Without --record nothing is written, so a list that wasn't delivered is given again.
  [ "$(ready --sent state/sent.tsv | wc -l)" -eq 4 ]
  [ ! -e state ]
  [ "$(ready --sent state/sent.tsv --record "lead 1" | wc -l)" -eq 4 ]
  [ "$(cut -f2,4 state/sent.tsv)" = "$(printf '%s\tlead 1\n' "o/api#2" "o/api#6" "o/api#8" "o/web#7")" ]
  # The same pass again, and a pass over a tracker with nothing new.
  cp state/sent.tsv before
  run "$PY" -I "$T" ready out --sent state/sent.tsv --record "lead 1"
  [ "$status" -eq 0 ]
  [ "$output" = "0 ready, 4 more already sent" ]
  snap
  [ -z "$(ready --sent state/sent.tsv)" ]
  cmp state/sent.tsv before
  # Freed, edited and commented on: these three; a label is no change.
  newer '.issues["o/api#5"].blocked_by["o/api#2"] = "CLOSED" | .issues["o/api#8"].body = "other"
    | .issues["o/web#7"].comments = 1 | .issues["o/api#6"].labels += ["enhancement"]'
  [ "$(ready --sent state/sent.tsv --record two | cut -f1 | tr '\n' ' ')" = "o/api#5 o/api#8 o/web#7 " ]
  [ "$(wc -l <state/sent.tsv)" -eq 7 ]
  [ -z "$(ready --sent state/sent.tsv)" ]
}

@test "ready: refuses a record without a file or a one-line name, and a sent.tsv it can't read (#822)" {
  snap
  run "$PY" -I "$T" ready out --record x
  [ "$status" -eq 2 ]
  local name
  for name in "" " " $'a\tb' $'a\nb'; do
    run "$PY" -I "$T" ready out --sent sent.tsv --record "$name"
    [ "$status" -eq 2 ]
  done
  [ ! -e sent.tsv ]
  ready --sent sent.tsv --record x >/dev/null
  cp sent.tsv good
  echo "o/api#2" >>sent.tsv
  cp sent.tsv bad
  run "$PY" -I "$T" ready out --sent sent.tsv --record x
  [ "$status" -eq 3 ]
  [[ "$output" == *"sent.tsv:5: "* ]]
  cmp sent.tsv bad
  printf '%s' "$(cat good)" >sent.tsv
  run "$PY" -I "$T" ready out --sent sent.tsv
  [ "$status" -eq 3 ]
  [[ "$output" == *"cut off"* ]]
}

@test "ready: two passes that record at once report each issue once (#822)" {
  snap
  "$PY" - sent.tsv <<'PY' &
import fcntl, pathlib, sys, time
with open(sys.argv[1], "a") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    pathlib.Path("held").touch()
    while not pathlib.Path("go").exists():
        time.sleep(0.01)
PY
  local holder=$! one two
  until [ -e held ]; do sleep 0.01; done
  ready --sent sent.tsv --record one >one &
  one=$!
  ready --sent sent.tsv --record two >two &
  two=$!
  touch go
  wait "$holder" "$one" "$two"
  [ "$(cat one two | wc -l)" -eq 4 ]
  [ "$(wc -l <sent.tsv)" -eq 4 ]
}

@test "the recurring pass of SKILL.md: a rerun reports nothing new, and two snapshots are kept (#822)" {
  # The block itself, so that the doc can't drift from what works.
  sed -n '/^\*\*The pass\*\*/,/^A variable/p' "$BATS_TEST_DIRNAME/../../issue-triage/SKILL.md" |
    sed -n '/^```bash$/,/^```$/p' | sed -e '/^```/d' -e "s|python3 -I|\"$PY\" -I|" -e 's|OWNER/REPO|o/api o/web|' >pass.sh
  [ -s pass.sh ]
  # A clock of its own: passes in the same second would share a name.
  printf '#!/bin/sh\necho "20260101T00000${PASS}Z"\n' >bin/date && chmod +x bin/date
  export STATE="$PWD/state" OUT="$PWD/out" T
  PASS=1 run bash -e pass.sh
  [ "$status" -eq 0 ]
  [[ "$output" == *"o/api#2"*"4 ready, 0 more already sent"* ]]
  PASS=2 run bash -e pass.sh
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 new, 0 closed, 0 changed, 0 unblocked"*"0 ready, 4 more already sent"* ]]
  [[ "$output" != *"o/api#"* ]]
  PASS=3 bash -e pass.sh
  [ "$(ls state/passes | tr '\n' ' ')" = "20260101T000002Z 20260101T000003Z " ]
  [ "$(grep -c -- "-X \(POST\|PATCH\|DELETE\)" "$GH_LOG" || true)" -eq 0 ]
}

# research_state: a rotation of o/api and o/web, and a host whose load the real host-load.sh reads from a
# build daemon (load LOAD1 on 4 CPUs: its limit is 6) instead of from spectra.
research_state() {
  snap
  edit 'del(.settings.speed_labels)'
  printf '#!/bin/sh\necho "{\\"load1\\":${LOAD1:-1},\\"cpus\\":4,\\"mem_available_mb\\":${MEM:-32768},\\"host_busy\\":0.5}"\n' >bin/waaagh
  chmod +x bin/waaagh
  export ORCHESTRATE_BUILD_DAEMON=1 ORCHESTRATE_WAAAGH="$PWD/bin/waaagh" ORCHESTRATE_DISK_FLOOR_GB=0 ORCHESTRATE_DISK_BACKOFF_GB=0
  C1=$(printf 'a%.0s' {1..40}) C2=$(printf 'b%.0s' {1..40})
  cat >research.md <<MD
# Notes above the table are the user's

| Repository | Tool | Commit | Date | Result |
| --- | --- | --- | --- | --- |
| o/api | api check | - | - | - |
| o/web | web build | - | - | - |
| o/api | api check | $C1 | 2026-01-02 | no gap: 1 s |
MD
  jq -n --arg c "$C2" '{repo: "o/web", commit: $c, command: "web build | tail -n 1", runs: [3.5, 3, 3.25],
    unit: "s", limit: 2, limit_from: "README.md", machine: "Example CPU, 4 CPUs, Linux"}' >result.json
}
research() { "$PY" -I "$T" research out --rotation research.md "$@"; }

@test "research: names the repository measured longest ago, with its earlier results (#826)" {
  research_state
  run research
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'next\to/web\tweb build')" ]
  echo "| o/web | web build | $C2 | 2026-01-03 | gap: 3 s; a \\| b |" >>research.md
  run research
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'next\to/api\tapi check\nearlier\t2026-01-02\t%s\tno gap: 1 s' "$C1")" ]
  echo "| o/api | api check | $C1 | 2026-01-03 | no gap: 1 s |" >>research.md
  run research
  [ "$output" = "$(printf 'next\to/web\tweb build\nearlier\t2026-01-03\t%s\tgap: 3 s; a | b' "$C2")" ]
  [ ! -s "$GH_LOG" ]
}

@test "research: a pass skips a tool with an open speed issue (#826)" {
  research_state
  local change
  for change in '.issues["o/web#7"].labels += ["performance"]' '.issues["o/web#7"].title = "The build is slow"' \
    '.settings.repos["o/web"].speed_labels = ["bug"]'; do
    snap
    edit "$change"
    run research
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 3 ]
    [[ "${lines[0]}" == "$(printf 'skip\to/web\to/web#7 is open: ')"* ]]
    [ "${lines[1]}" = "$(printf 'next\to/api\tapi check')" ]
    cp research.md before
    run research --record result.json --draft draft.json
    [ "$status" -eq 3 ]
    [[ "$output" == *"o/web#7 is open for this already"* ]]
    cmp research.md before
    [ ! -e draft.json ]
  done
  # Both have one: nothing to measure, and the host isn't asked. A repository whose issues weren't read is skipped too.
  edit '.issues["o/api#2"].labels += ["bench-regression"] | del(.repos["o/web"], .issues["o/web#7"])'
  LOAD1=50 run research
  [ "$status" -eq 0 ]
  [[ "$output" == *"not in the snapshot"*"o/api#2 is open"*"nothing to measure"* ]]
  [[ "$output" != *next* ]]
}

@test "research: holds back when host-load.sh doesn't admit (#826)" {
  research_state
  LOAD1=6.5 run research
  [ "$status" -eq 75 ]
  [[ "$output" == *"host-load.sh holds, so nothing is measured: HOLD "* ]]
  [[ "$output" != *next* ]]
  MEM=1024 run research
  [ "$status" -eq 75 ]
  [[ "$output" == *"nothing is measured: BACKOFF "* ]]
  # A load that can't be read is not a yes, and neither is a missing script.
  mkdir none
  TRIAGE_ORCHESTRATE="$PWD/none" run research
  [ "$status" -eq 4 ]
  [[ "$output" != *next* ]]
  printf '#!/bin/sh\necho no spectra >&2\nexit 5\n' >none/host-load.sh
  chmod +x none/host-load.sh
  TRIAGE_ORCHESTRATE="$PWD/none" run research
  [ "$status" -eq 4 ]
  [[ "$output" == *"exit 5"*"no spectra"* ]]
  [[ "$output" != *next* ]]
}

@test "research: a gap is drafted with command, commit, machine and numbers, and apply takes the draft (#826)" {
  research_state
  run research --record result.json --draft draft.json
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'gap\to/web\t3.25 s\tlimit 2 s\tdraft.json')" ]
  local body part
  body=$(jq -r '.new_issues[0].body' draft.json)
  for part in "web build | tail -n 1" "Commit: $C2" "Machine: Example CPU, 4 CPUs, Linux" "Runs: 3.5, 3, 3.25 s" \
    "3.25 s, the median of 3 runs" "limit is 2 s (README.md)" "## Done when"; do
    [[ "$body" == *"$part"* ]]
  done
  [ "$(jq -c '[.new_issues[] | .repo, .labels]' draft.json)" = '["o/web",[]]' ]
  [[ "$(tail -n 1 research.md)" == "| o/web | web build | $C2 | "*" | gap: 3.25 s, median of 3, limit 2 s (README.md); web build \\| tail -n 1; Example CPU, 4 CPUs, Linux |" ]]
  # Into the plan, which writes nothing without a yes.
  "$PY" -I "$T" merge plan.json draft.json
  run "$PY" -I "$T" apply plan.json --snapshot out
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing written. Plan id:"* ]]
  [ ! -s "$GH_LOG" ]
  # Once it is filed, the tool's turn is skipped, by the title alone.
  snap
  edit ".issues[\"o/web#7\"].title = $(jq '.new_issues[0].title' draft.json)"
  sed '$d' research.md >x && mv x research.md
  run research
  [[ "${lines[0]}" == "$(printf 'skip\to/web\to/web#7')"* ]]
  # The speed label when the repository has it, never one that a bot owns.
  snap
  edit '.repos["o/web"].labels += {"bench-regression": null, "performance": null}'
  research --record result.json --draft second.json
  [ "$(jq -c '.new_issues[0].labels' second.json)" = '["performance"]' ]
}

@test "research: numbers keep every digit in the record and the draft (#826)" {
  research_state
  jq '.runs = [12345678, 12345679, 12345677] | .limit = 12345600 | .unit = "bytes"' result.json >r.json
  run research --record r.json --draft draft.json
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'gap\to/web\t12345678 bytes\tlimit 12345600 bytes\tdraft.json')" ]
  [[ "$(tail -n 1 research.md)" == *"| gap: 12345678 bytes, median of 3, limit 12345600 bytes ("* ]]
  [ "$(jq -r '.new_issues[0].title' draft.json)" = "performance: web build measures 12345678 bytes, above its limit of 12345600 bytes" ]
  local body
  body=$(jq -r '.new_issues[0].body' draft.json)
  [[ "$body" == *"Runs: 12345678, 12345679, 12345677 bytes"* ]]
  [[ "$body" == *"median is at most 12345600 bytes on"* ]]
  # Between two runs too, without the noise of a float: 0.1 and 0.2 are not above 0.15.
  jq '.runs = [12345678, 12345679, 1, 99999999] | .limit = 1234567.125' result.json >r.json
  run research --record r.json --draft d2.json
  [ "$output" = "$(printf 'gap\to/web\t12345678.5 s\tlimit 1234567.125 s\td2.json')" ]
  jq '.runs = [0.1, 0.1, 0.2, 0.2] | .limit = 0.15' result.json >r.json
  run research --record r.json --draft d3.json
  [ "$output" = "$(printf 'no gap\to/web\t0.15 s\tlimit 0.15 s')" ]
}

@test "research: a draft of an earlier result is refused, not kept for a result without a gap (#826)" {
  research_state
  research --record result.json --draft draft.json
  cp research.md before
  cp draft.json old.json
  jq '.limit = 9' result.json >r.json
  run research --record r.json --draft draft.json
  [ "$status" -eq 3 ]
  [[ "$output" == *"draft.json exists"*"nothing recorded"* ]]
  cmp research.md before
  cmp draft.json old.json
}

@test "research: a result with no gap is recorded and not drafted (#826)" {
  research_state
  jq '.limit = 3.25' result.json >r.json
  run research --record r.json --draft draft.json
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'no gap\to/web\t3.25 s\tlimit 3.25 s')" ]
  [ ! -e draft.json ]
  [[ "$(tail -n 1 research.md)" == *"| no gap: 3.25 s, median of 3, "* ]]
  # The next pass is the other repository's.
  run research
  [ "${lines[0]}" = "$(printf 'next\to/api\tapi check')" ]
}

@test "research: refuses a result that lacks something, and a rotation it can't read (#826)" {
  research_state
  cp research.md good
  local change row
  for change in 'del(.command)' 'del(.machine)' '.machine = "a\nb"' '.commit = "abc1234"' '.runs = [1, 2]' '.runs = [1, 2, true]' \
    '.runs = [1, 2, 0]' 'del(.limit)' '.limit = "2"' '.limit_from = " "' '.host = "x"' '.repo = "o/other"' '[.]'; do
    jq "$change" result.json >r.json
    run research --record r.json --draft draft.json
    [ "$status" -eq 3 ]
    cmp research.md good
    [ ! -e draft.json ]
  done
  run research --record result.json
  [ "$status" -eq 2 ]
  for row in "| o/web | web build | - | - |" "| o/web | web build | abc | 2026-01-03 | gap |" "| o/web | web build | $C2 | yesterday | gap |" \
    "| o/web | web build | $C2 | 2026-01-03 | - |" "| web | web build | - | - | - |" "a note"; do
    { cat good; echo "$row"; } >research.md
    run research
    [ "$status" -eq 3 ]
    [[ "$output" == *"research.md:8: "* ]]
  done
  printf '%s' "$(cat good)" >research.md
  run research
  [ "$status" -eq 3 ]
  [[ "$output" == *"cut off"* ]]
  rm research.md
  run research
  [ "$status" -eq 2 ]
}

@test "research: two results recorded at once are both kept (#826)" {
  research_state
  jq '.repo = "o/api"' result.json >api.json
  "$PY" - research.md <<'PY' &
import fcntl, pathlib, sys, time
with open(sys.argv[1], "a") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    pathlib.Path("held").touch()
    while not pathlib.Path("go").exists():
        time.sleep(0.01)
PY
  local holder=$! one two
  until [ -e held ]; do sleep 0.01; done
  research --record result.json --draft d1.json >one &
  one=$!
  research --record api.json --draft d2.json >two &
  two=$!
  touch go
  wait "$holder" "$one" "$two"
  [ "$(wc -l <research.md)" -eq 9 ]
  [ "$(grep -c '| gap: ' research.md)" -eq 2 ]
}

@test "research: SKILL.md's rotation and result are what the script takes (#826)" {
  research_state
  sed -n '/^## Research/,/^## Decisions/p' "$BATS_TEST_DIRNAME/../../issue-triage/SKILL.md" |
    sed -e 's|OWNER/REPO|o/web|g' -e "s/<40 characters>/$C2/g" >section
  sed -n '/^```text$/,/^```$/p' section | sed '/^```/d' >research.md
  sed -n '/^ *```json$/,/^ *```$/p' section | sed '/^ *```/d' >result.json
  run research
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "$(printf 'next\to/web\tits tool')" ]]
  run research --record result.json --draft draft.json
  [ "$status" -eq 0 ]
  [[ "$output" == "gap"* ]]
}
