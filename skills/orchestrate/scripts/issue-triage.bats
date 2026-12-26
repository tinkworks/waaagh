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
  export GH_LOG="$BATS_TEST_TMPDIR/gh.log" FIX="$BATS_TEST_TMPDIR/fix"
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
if [[ -n "${REFUSE:-}" && ( "$all" == *graphql* || "$all" == "repo list "* ) ]]; then
  echo "gh: GitHub GraphQL is not available in this session (HTTP 403)" >&2; exit 1
fi
# An HTTP 403 that is not a GraphQL refusal.
if [[ -n "${SAML:-}" && "$all" == *graphql* ]]; then
  echo "HTTP 403: Resource protected by organization SAML enforcement" >&2; exit 1
fi
case "$all" in
  "api -X GET repos/o/api " | "api -X GET repos/o/web ") r=${all#*repos/o/}; r=${r% }
    echo "{\"full_name\":\"o/$r\",\"visibility\":\"$([[ $r == api ]] && echo public || echo private)\",\"default_branch\":\"main\"}" ;;
  *"repos/o/api/issues?state=open"*) cat "$FIX/api-rest.json" ;;
  *"repos/o/web/issues?state=open"*) cat "$FIX/web-rest.json" ;;
  *"orgs/o/repos?"*) echo '[{"full_name":"o/api"},{"full_name":"o/web"},{"full_name":"o/old","archived":true}]' ;;
  *"repos/o/api/issues/1/sub_issues?"*) echo '[{"id":1006,"number":6,"state":"open","repository_url":"https://api.github.com/repos/o/api"}]' ;;
  *"repos/o/api/issues/3/dependencies/blocked_by?"*) echo '[{"id":1009,"number":9,"state":"closed","repository_url":"https://api.github.com/repos/o/api"}]' ;;
  *"repos/o/api/issues/5/dependencies/blocked_by?"*) echo '[{"id":1002,"number":2,"state":"open","repository_url":"https://api.github.com/repos/o/api"}]' ;;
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
# o/api#6 has no parent_issue_url, so its parent is read from /parent; o/api#3's only blocker is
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
        if n["number"] != 6:
            p = n["parent"]
            x["parent_issue_url"] = (f"https://api.github.com/repos/{p['repository']['nameWithOwner']}/issues/{p['number']}"
                                     if p else None)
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
  grep -q "repos/o/api/issues/6/parent" "$GH_LOG"
  [ "$(grep -c "repos/o/api/issues/2/parent" "$GH_LOG" || true)" -eq 0 ]   # its parent_issue_url said: none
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

@test "snapshot: the refusal is found past other stderr output, and only on its own line (#824)" {
  rest_fixtures
  REFUSE=1 NOISE=1 run "$PY" -I "$T" snapshot out o/api
  [ "$status" -eq 0 ]
  [[ "$output" == *"GitHub refused GraphQL; reading over REST"* ]]
  [[ "$output" == *"o/api: 7 open issues, no checkout, over REST"* ]]
  # A 403 and a line naming GraphQL, but no line that is both: a failure, and no memory of a refusal.
  rm "$ORCHESTRATE_STATE_DIR/gh-no-graphql"
  SAML=1 NOISE=1 run "$PY" -I "$T" snapshot out o/api
  [ "$status" -eq 4 ]
  [[ "$output" != *"reading over REST"* ]]
  [[ "$output" == *"SAML enforcement"* ]]   # the error at the end of the output is in the message
  [ ! -e "$ORCHESTRATE_STATE_DIR/gh-no-graphql" ]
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
