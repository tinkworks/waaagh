#!/usr/bin/env bats
# A new tinkworks tool (#825): the name check, the printed steps, and MEK_GITHUB_REPOSITORIES written only
# on the owner's yes. gh is stubbed: $FX/value is the variable, and any write but `variable set` fails.
# Run: bats new-tool.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  DOC="$SCRIPTS/.."
  FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export ORCHESTRATE_AUTHOR=me ORCHESTRATE_READ_SLEEP=0
  # $FX/repo: tinkworks/newt's full name (missing: 404). $FX/fail: a read whose arguments match it answers 403.
  # $FX/set-rc: what `variable set` exits with, writing nothing. $FX/race: what the list is after a write.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
a="$*"; a=${a% --include} # gh-read.sh asks for the headers too
echo "$a" >>"$FX/calls"
if [ -f "$FX/fail" ] && [[ "$a" == *"$(cat "$FX/fail")"* ]]; then echo "gh: not enabled (HTTP 403)" >&2; exit 1; fi
case "$a" in
  "api repos/tinkworks/newt")
    [ -f "$FX/repo" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    jq -n --arg n "$(cat "$FX/repo")" '{full_name: $n}' ;;
  "api orgs/tinkworks/repos?per_page=100") cat "$FX/repos.json" ;;
  "api -X GET search/issues "*) cat "$FX/issues.json" ;;
  "api repos/tinkworks/mek/actions/variables/MEK_GITHUB_REPOSITORIES")
    [ -f "$FX/value" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    jq -n --rawfile v "$FX/value" '{name: "MEK_GITHUB_REPOSITORIES", value: ($v | rtrimstr("\n"))}' ;;
  "variable set MEK_GITHUB_REPOSITORIES --repo tinkworks/mek --body "*)
    [ ! -f "$FX/set-rc" ] || exit "$(cat "$FX/set-rc")"
    if [ -f "$FX/race" ]; then cp "$FX/race" "$FX/value"; else echo "${a##*--body }" >"$FX/value"; fi ;;
  *) echo "unexpected gh call: $a" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  : >"$FX/calls"
  echo "tinkworks/mek,tinkworks/pgmem" >"$FX/value"
  echo '[{"name":"pgmem","description":"Postgres in\nmemory"},{"name":"mek","description":null,"archived":true}]' >"$FX/repos.json"
  echo '{"total_count":3,"incomplete_results":false,"items":[{"number":7,"title":"A newt\u001b[31m tool","repository_url":"https://api.github.com/repos/tinkworks/mek"}]}' >"$FX/issues.json"
}
nt() { run "$SCRIPTS/new-tool.sh" "$@"; }
writes() { grep -c '^variable set' "$FX/calls" || true; }
says() { [[ "$output" == *"$1"* ]] || { echo "not said: $1"; echo "$output"; return 1; }; }

@test "check: a free name lists the repositories and the open issues to read (#825)" {
  nt check newt --search "amphibian tool"
  [ "$status" -eq 0 ]
  says "free: no tinkworks/newt that this login can see"
  says "  mek (archived): no description"
  says "  pgmem: Postgres in memory"
  says "Open issues for 'newt': 3, the first 1 here"
  says "Open issues for 'amphibian tool'"
  says "  tinkworks/mek#7 A newt [31m tool"
  grep -qF 'q=org:tinkworks is:issue is:open amphibian tool' "$FX/calls"
  [ "$(writes)" -eq 0 ]
}

@test "check: a taken name, and the old name of a renamed repository, exit 4 (#825)" {
  echo tinkworks/Newt >"$FX/repo"
  nt check newt
  [ "$status" -eq 4 ]
  says "taken: tinkworks/Newt exists"
  echo tinkworks/salamander >"$FX/repo"
  nt steps newt
  [ "$status" -eq 4 ]
  says "old name of tinkworks/salamander"
  [[ "$output" != *"gh repo create"* ]]
}

@test "check: a read that fails or is incomplete is 'can't tell', never free (#825)" {
  local what
  for what in "api repos/tinkworks/newt" "orgs/tinkworks/repos" "search/issues"; do
    echo "$what" >"$FX/fail"
    nt steps newt
    [ "$status" -eq 3 ] || { echo "$what: exit $status"; return 1; }
    says "can't tell"
    [[ "$output" != *"gh repo create"* ]]
  done
  rm "$FX/fail"
  echo '{"total_count":0,"incomplete_results":true,"items":[]}' >"$FX/issues.json"
  nt check newt
  [ "$status" -eq 3 ]
  says "is incomplete"
  echo '[]' >"$FX/repos.json"
  nt check newt
  [ "$status" -eq 3 ]
  says "came back empty"
}

@test "steps: prints every step for the name and does none of them (#825)" {
  nt steps newt --about "Says which newt it is." --sibling pgmem
  [ "$status" -eq 0 ]
  says "A dry run: nothing was done"
  says 'scaffold.py --repo tinkworks/newt --about "Says which newt it is." ./newt'
  says 'gh repo create tinkworks/newt --public --description "Says which newt it is."'
  says "repos/tinkworks/pgmem/rulesets"
  says "gh api -X POST repos/tinkworks/newt/rulesets"
  says "Add mek/pull-request.js"
  says "6. [owner] Give mek's GitHub App access"
  says 'new-tool.sh" connect newt --owner-quote'
  says "mek's next deploy"
  says "Tell the session that runs the work"
  [ "$(grep -vc '^api ' "$FX/calls" || true)" -eq 0 ]
  [ "$(grep -c 'POST' "$FX/calls" || true)" -eq 0 ]
}

@test "steps: the printed ruleset copy keeps the bypass actors and stops when they are not shown (#825)" {
  nt steps newt
  local filter
  filter=$(sed -nE "s/.*rulesets\/\\\$id\" --jq '(.*)' \|$/\1/p" <<<"$output")
  [ -n "$filter" ]
  run jq -c "$filter" <<<'{"id":1,"name":"main","target":"branch","enforcement":"active","conditions":{},"rules":[],"bypass_actors":[{"actor_id":5}]}'
  [ "$output" = '{"name":"main","target":"branch","enforcement":"active","conditions":{},"rules":[],"bypass_actors":[{"actor_id":5}]}' ]
  run jq -c "$filter" <<<'{"id":1,"name":"main"}'
  [ "$status" -ne 0 ]
}

@test "connect: without the owner's words it shows the change and writes nothing (#825)" {
  echo tinkworks/newt >"$FX/repo"
  nt connect newt
  [ "$status" -eq 0 ]
  says "would: tinkworks/mek,tinkworks/pgmem,tinkworks/newt"
  says "nothing written: ask the owner"
  nt connect newt --owner-quote "  "
  [ "$status" -eq 2 ]
  nt connect newt --owner-quote
  [ "$status" -eq 2 ]
  [ "$(writes)" -eq 0 ]
  [ "$(cat "$FX/value")" = "tinkworks/mek,tinkworks/pgmem" ]
}

@test "connect: on the owner's yes it adds the name, reading the list right before and after the write (#825)" {
  echo tinkworks/newt >"$FX/repo"
  nt connect newt --owner-quote "yes, add newt"
  [ "$status" -eq 0 ]
  says "on the owner's yes: yes, add newt"
  [ "$(cat "$FX/value")" = "tinkworks/mek,tinkworks/pgmem,tinkworks/newt" ]
  [ "$(tail -n 3 "$FX/calls" | cut -d' ' -f1,2)" = $'api repos/tinkworks/mek/actions/variables/MEK_GITHUB_REPOSITORIES\nvariable set\napi repos/tinkworks/mek/actions/variables/MEK_GITHUB_REPOSITORIES' ]
  # Again: nothing to do, whatever the case or the spaces.
  echo "tinkworks/mek, tinkworks/Newt" >"$FX/value"
  nt connect newt --owner-quote "yes, add newt"
  [ "$status" -eq 0 ]
  says "already listed"
  [ "$(writes)" -eq 1 ]
}

@test "connect: a list that can't be read, is unset or is malformed is never written over (#825)" {
  echo tinkworks/newt >"$FX/repo"
  echo actions/variables >"$FX/fail"
  nt connect newt --owner-quote yes
  [ "$status" -eq 3 ]
  says "could not be read"
  rm "$FX/fail" "$FX/value"
  nt connect newt --owner-quote yes
  [ "$status" -eq 3 ]
  says "is not set"
  local bad
  for bad in "" "tinkworks/mek," "mek" "tinkworks/mek tinkworks/pgmem"; do
    echo "$bad" >"$FX/value"
    nt connect newt --owner-quote yes
    [ "$status" -eq 3 ] || { echo "accepted: '$bad'"; return 1; }
  done
  [ "$(writes)" -eq 0 ]
}

@test "connect: a repository that does not exist, moved or can't be read is refused (#825)" {
  nt connect newt --owner-quote yes
  [ "$status" -eq 3 ]
  says "create it first"
  echo tinkworks/salamander >"$FX/repo"
  nt connect newt --owner-quote yes
  [ "$status" -eq 3 ]
  says "old name of tinkworks/salamander"
  echo repos/tinkworks/newt >"$FX/fail"
  nt connect newt --owner-quote yes
  [ "$status" -eq 3 ]
  [ "$(writes)" -eq 0 ]
}

@test "connect: a failed write says so, and another session's write at the same moment is exit 5 (#825)" {
  echo tinkworks/newt >"$FX/repo"
  echo 1 >"$FX/set-rc"
  nt connect newt --owner-quote yes
  [ "$status" -eq 3 ]
  says "nothing written: gh variable set failed"
  rm "$FX/set-rc"
  echo "tinkworks/mek,tinkworks/pgmem,tinkworks/other" >"$FX/race"
  nt connect newt --owner-quote yes
  [ "$status" -eq 5 ]
  says "written: tinkworks/mek,tinkworks/pgmem,tinkworks/newt"
  says "now:     tinkworks/mek,tinkworks/pgmem,tinkworks/other"
  # A list that can't be read back is not a success either.
  echo "tinkworks/mek" >"$FX/value"
  echo "broken" >"$FX/race"
  nt connect newt --owner-quote yes
  [ "$status" -eq 5 ]
  says "could not be checked"
}

@test "bad arguments exit 2 before any GitHub call (#825)" {
  local args
  while IFS='|' read -ra args; do
    nt "${args[@]}"
    [ "$status" -eq 2 ] || { echo "exit $status: ${args[*]}"; return 1; }
  done <<'ROWS'
check
create|newt
check|tinkworks/newt
check|Newt
check|newt-
check|newt|toad
check|newt|--search|org:other
check|newt|--owner-quote|yes
connect|newt|--about|x
steps|newt|--about|$(id)
steps|newt|--sibling|a/b
ROWS
  nt
  [ "$status" -eq 2 ]
  [ ! -s "$FX/calls" ]
}

@test "the checklist holds the gates, and the skill and the mek page link to it (#825)" {
  local want
  while IFS='|' read -r f want; do
    grep -qF -- "$want" "$DOC/$f" || { echo "missing in $f: $want"; return 1; }
  done <<'ROWS'
new-tool.md|Only the owner's own request starts this.
new-tool.md|Naming it to mek needs its own yes.
new-tool.md|can't tell, which is not "free"
new-tool.md|mek/pull-request.js
new-tool.md|The variable counts from mek's next deploy on
new-tool.md|The session that runs the work knows.
SKILL.md|(new-tool.md)
tinkworks-tools.md|(new-tool.md)
../../README.md|`skills/orchestrate/new-tool.md`
../../README.md|`new-tool.sh`
ROWS
}
