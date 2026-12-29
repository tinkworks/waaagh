#!/usr/bin/env bats
# issue-ref.sh (#848): open PRs whose description has neither a closing reference nor "Part of #N".
# Stubbed gh: $FX/prs is the open list. Run: bats scripts/issue-ref.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export FX="$BATS_TEST_TMPDIR" ORCHESTRATE_READ_SLEEP=0
  mkdir -p "$FX/bin"
  export PATH="$FX/bin:$PATH"
  cat >"$FX/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
[ -f "$FX/prs" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
case "$*" in "api repos/o/r/pulls?state=open&per_page=100"*) cat "$FX/prs" ;; *) exit 9 ;; esac
STUB
  chmod +x "$FX/bin/gh"
}
ref() { run "$SCRIPTS/issue-ref.sh" --repo o/r "$@"; }
# prs BODY...: open PRs 1, 2, ... with these descriptions.
prs() { jq -n '[$ARGS.positional | to_entries[] | {number: (.key + 1), body: .value, draft: false, user: {login: "me"}, head: {ref: "work/x"}}]' --args "$@" >"$FX/prs"; }

@test "every closing word, Part of, other repositories and links count as a reference" {
  prs "Closes #4" "text
fixes: #4 and more" "RESOLVED o/x#12" "Part of #9: the parser" "Fix https://github.com/o/r/issues/7" "part of o/x#3"
  ref
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a bare mention, a template's comment, code and an empty description are no reference" {
  prs "See #4" "<!-- Fixes #N or
Fixes #12 -->
done" "Says \`Fixes #4\`" "" "prefixes #4" "Fixes the crash in #4" "\`\`\`
Fixes #4
\`\`\`"
  jq '.[3].body = null' "$FX/prs" >"$FX/p2" && mv "$FX/p2" "$FX/prs"
  ref
  [ "$status" -eq 0 ]
  [ "$(cut -d' ' -f2 <<<"$output" | tr '\n' ' ')" = "#1 #2 #3 #4 #5 #6 #7 " ]
  [ "${lines[0]}" = 'no-issue-ref #1 add "Fixes #N", or "Part of #N" when it is one of several' ]
}

@test "drafts and Dependabot's PRs are left out; --rows judges its own PRs but the skipped ones" {
  prs "a" "b" "c" "d"
  jq '.[0].draft = true | .[1].user.login = "dependabot[bot]" | .[2].head.ref = "dependabot/cargo/x"' "$FX/prs" >"$FX/p2" && mv "$FX/p2" "$FX/prs"
  ref
  [ "$(cut -d' ' -f2 <<<"$output")" = "#4" ]
  prs "a" "b" "c"
  printf '1\tREADY\tx\t\t\t\n2\tSKIP\tx\t\t\tdraft\n' >"$FX/rows"
  ref --rows "$FX/rows"
  [ "$(cut -d' ' -f2 <<<"$output")" = "#1" ]
  : >"$FX/calls"
  printf '2\tSKIP\tx\t\t\tdraft\n' >"$FX/rows"
  ref --rows "$FX/rows"
  [ "$status" -eq 0 ]
  [ ! -s "$FX/calls" ]
}

@test "PRs or rows that can't be read are exit 3, never an empty answer" {
  ref
  [ "$status" -eq 3 ]
  [ "$output" = "issue-ref.sh: the open PRs could not be read" ]
  ref --rows "$FX/none"
  [ "$status" -eq 3 ]
}

@test "the briefs ask for Fixes, Closes or Part of in every pull request body" {
  D="$SCRIPTS/.."
  for f in briefs/implement.md roles/cloud-session-brief.md roles/implementation-lane.md external-agents.md SKILL.md; do
    grep -qE '`(Fixes|Closes) #' "$D/$f" || { echo "$f: no closing reference"; false; }
    grep -qF '`Part of #' "$D/$f" || { echo "$f: no Part of"; false; }
  done
}
