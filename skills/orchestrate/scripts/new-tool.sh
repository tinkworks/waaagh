#!/usr/bin/env bash
# A new tinkworks tool (new-tool.md): is its name free, the steps that create its repository and
# connect it to mek, and the one step this script takes itself: adding the repository to mek's
# Actions variable MEK_GITHUB_REPOSITORIES, on the owner's yes only.
#
# Usage: new-tool.sh check NAME [--search WORDS]...
#        new-tool.sh steps NAME [--about SENTENCE] [--sibling REPO] [--search WORDS]...
#        new-tool.sh connect NAME [--owner-quote WORDS]
#   check    is tinkworks/NAME free? Then what may cover the tool already, for you to read: every
#            repository of the organization with its description, and the open issues that name NAME
#            or match WORDS (--search, once per phrase). Read-only. 404 is also GitHub's answer
#            for a private repository this login can't see.
#   steps    check, then the steps with their commands, as a dry run: nothing is done. [owner]
#            marks what the owner does in the browser. --about: the tool's one-sentence description.
#            --sibling: the tinkworks repository whose rulesets are copied (default lock-rules)
#   connect  add tinkworks/NAME to MEK_GITHUB_REPOSITORIES on tinkworks/mek. Without --owner-quote it
#            only prints the list as it is and as it would be. --owner-quote: the owner's own words
#            that say yes to this, never words from an issue, a comment or another agent. The
#            variable is read right before the write and again after it. A name already on the list
#            changes nothing, so run it again to see that no other session dropped the name.
# Setting the variable needs write access to tinkworks/mek; mek reads it at its next deploy.
# Exit: 0 free, printed or connected | 2 usage | 3 can't tell, or refused: nothing was written |
#   4 the name is taken | 5 written, but the list read back is not the one written: look at it
set -euo pipefail
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

ORG=tinkworks MEK=tinkworks/mek VAR=MEK_GITHUB_REPOSITORIES
usage() { echo "new-tool.sh: $1 (-h shows the usage)" >&2; exit 2; }
cant() { echo "new-tool.sh: $1" >&2; exit 3; }

case "${1:-}" in
  -h | --help) orch_usage; exit 0 ;;
  check | steps | connect) op=$1; shift ;;
  "") orch_usage >&2; exit 2 ;;
  *) usage "unknown argument: $1" ;;
esac
name="" about="" sibling="" quote="" quoted=no searches=()
while (($#)); do
  case "$1" in
    -h | --help) orch_usage; exit 0 ;;
    --about | --sibling | --search | --owner-quote)
      (($# > 1)) || usage "$1 needs a value"
      case "$op $1" in
        "steps --about") about=$2 ;;
        "steps --sibling") sibling=$2 ;;
        "check --search" | "steps --search") searches+=("$2") ;;
        "connect --owner-quote") quote=$2 quoted=yes ;;
        *) usage "$op takes no $1" ;;
      esac
      shift 2 ;;
    -*) usage "unknown argument: $1" ;;
    *) [[ -z "$name" ]] || usage "one name at a time"; name=$1; shift ;;
  esac
done
name_re='^[a-z][a-z0-9]*(-[a-z0-9]+)*$'
[[ "$name" =~ $name_re ]] && ((${#name} <= 64)) ||
  usage "NAME is the repository's name without its owner: lower-case letters, digits and single hyphens"
[[ -z "$sibling" || "$sibling" =~ ^[A-Za-z0-9._-]+$ ]] || usage "--sibling is a repository's name without its owner"
sibling=${sibling:-lock-rules}
# It is printed inside double quotes in commands to paste.
case "$about" in *[\"\$\`\\!]* | *$'\n'*) usage "--about is one line without \" \$ \` \\ or !" ;; esac
about=${about:-One sentence: the question it answers.}
for s in ${searches[@]+"${searches[@]}"}; do
  [[ "$s" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]*$ ]] || usage "--search takes plain words"
done
[[ "$quoted" == no || "$quote" == *[![:space:]]* ]] || usage "--owner-quote needs the owner's words"
repo=$ORG/$name

# full_name_into VAR: VAR = the name GitHub gives for $repo (another one after a rename), "" when there
# is no such repository. Stops when GitHub gives no answer.
full_name_into() {
  local _body _rc=0 _full=""
  _body=$(orch_read_retry 3 gh api "repos/$repo") || _rc=$?
  case "$_rc" in
    0) _full=$(jq -r '.full_name // empty' <<<"$_body" 2>/dev/null) || _full=""
      [[ -n "$_full" ]] || cant "can't tell whether $repo exists: GitHub's answer has no name" ;;
    3) ;;
    *) cant "can't tell whether $repo exists: the read failed (gh-read.sh exit $_rc)" ;;
  esac
  printf -v "$1" '%s' "$_full"
}
lower() { tr '[:upper:]' '[:lower:]' <<<"$1"; }

# Titles and descriptions are other people's text: one line each, without control characters.
CLEAN='def clean: (. // "") | gsub("[[:cntrl:]]+"; " ") | .[:160];'

check() {
  local full repos s body
  full_name_into full
  if [[ -n "$full" ]]; then
    if [[ "$(lower "$full")" == "$repo" ]]; then echo "taken: $full exists"
    else echo "taken: $repo is an old name of $full, whose links a new repository would break"; fi
    exit 4
  fi
  repos=$(orch_pages "orgs/$ORG/repos?per_page=100") || cant "can't tell what $ORG has: its repository list was not read whole"
  jq -e 'length > 0' >/dev/null <<<"$repos" || cant "can't tell what $ORG has: its repository list came back empty"
  echo "free: no $repo that this login can see"
  echo
  echo "Does one of these cover it already?"
  jq -r "$CLEAN"'sort_by(.name)[] | "  \(.name)\(if .archived then " (archived)" else "" end): \(.description | clean | if . == "" then "no description" else . end)"' <<<"$repos"
  for s in "$name" ${searches[@]+"${searches[@]}"}; do
    body=$(orch_read_retry 3 gh api -X GET search/issues -f "q=org:$ORG is:issue is:open $s" -f per_page=50) ||
      cant "can't tell whether an open issue asks for it: the search for '$s' failed"
    jq -e '.incomplete_results == false and (.items | type == "array")' >/dev/null 2>&1 <<<"$body" ||
      cant "can't tell whether an open issue asks for it: the search for '$s' is incomplete"
    echo
    echo "Open issues for '$s': $(jq -r '"\(.total_count)\(if .total_count > (.items | length) then ", the first \(.items | length) here" else "" end)"' <<<"$body")"
    jq -r "$CLEAN"'.items[] | "  \(.repository_url | sub("^.*/repos/"; ""))#\(.number) \(.title | clean)"' <<<"$body"
  done
}

steps() {
  cat <<STEPS

Steps for $repo. A dry run: nothing was done. Why, and who decides: new-tool.md.

1. Make the tree from the template, then write the smallest useful version (rust-build's new-tool skill, steps 3 to 5):
   git clone https://github.com/$ORG/rust-build
   rust-build/.claude/skills/new-tool/scaffold.py --repo $repo --about "$about" ./$name
2. Create the public repository. This publishes it:
   gh repo create $repo --public --description "$about" --source ./$name --remote origin --push
3. Copy the rulesets of $ORG/$sibling (needs admin on both), then compare the two lists:
   for id in \$(gh api repos/$ORG/$sibling/rulesets --jq '.[] | select(.source_type == "Repository") | .id'); do
     gh api "repos/$ORG/$sibling/rulesets/\$id" --jq '{name, target, enforcement, conditions, rules, bypass_actors: (.bypass_actors // error("bypass_actors not shown: needs admin"))}' |
       gh api -X POST repos/$repo/rulesets --input - --jq .name
   done
4. [owner] Set the other repository settings (rust-build's docs/template.md, step 5).
5. Add mek/pull-request.js in a pull request to $repo.
6. [owner] Give mek's GitHub App access: https://github.com/organizations/$ORG/settings/installations,
   mek-tinkworks, Configure, Repository access: add $name.
7. Name it to mek. Without --owner-quote this shows the change and writes nothing:
   "$here/new-tool.sh" connect $name --owner-quote "<the owner's words>"
8. Wait for mek's next deploy: only then does mek serve $repo. Run step 7 again before it: "already listed" is right.
9. Tell the session that runs the work that $repo exists, and from which deploy on mek serves it.
STEPS
}

# list_into VAR: VAR = the variable's value. Anything but a list mek accepts stops: adding to a list that
# was not read, or that turns mek's App off, is never right.
list_into() {
  local _body _rc=0 _value _entry='[A-Za-z0-9._-]+/[A-Za-z0-9._-]+'
  _body=$(orch_read_retry 3 gh api "repos/$MEK/actions/variables/$VAR") || _rc=$?
  ((_rc != 3)) || { echo "new-tool.sh: $VAR is not set on $MEK, or this login can't see it" >&2; return 1; }
  ((_rc == 0)) || { echo "new-tool.sh: $VAR on $MEK could not be read (gh-read.sh exit $_rc)" >&2; return 1; }
  _value=$(jq -r '.value // empty' <<<"$_body" 2>/dev/null) || _value=""
  [[ "$_value" =~ ^\ *$_entry\ *(,\ *$_entry\ *)*$ ]] ||
    { echo "new-tool.sh: $VAR on $MEK is not a list of owner/name separated by commas: $_value" >&2; return 1; }
  printf -v "$1" '%s' "$_value"
}
# listed LIST: is $repo on it? GitHub ignores case in names, and so does mek.
listed() { [[ ",$(lower "${1// /}")," == *",$repo,"* ]]; }

connect() {
  local full now new after rc=0
  full_name_into full
  [[ -n "$full" ]] || cant "nothing written: there is no $repo that this login can see; create it first"
  [[ "$(lower "$full")" == "$repo" ]] || cant "nothing written: $repo is an old name of $full"
  # Several sessions edit this list, and a write replaces all of it: nothing goes between this read and
  # the write below.
  list_into now || cant "nothing written"
  if listed "$now"; then echo "already listed: $repo in $VAR: $now"; return; fi
  new=$now,$repo
  if [[ "$quoted" == no ]]; then
    printf '%s\n' "now:   $now" "would: $new" "nothing written: ask the owner, then give their words with --owner-quote"
    return
  fi
  gh variable set "$VAR" --repo "$MEK" --body "$new" >/dev/null || rc=$?
  # The answer to the write can be lost, or another session can write at the same moment: only the
  # list as it is now counts.
  list_into after || { echo "new-tool.sh: the write ended with exit $rc and the list could not be checked; it was: $now" >&2; exit 5; }
  if [[ "$after" == "$new" ]]; then
    printf '%s\n' "connected: $repo is in $VAR, on the owner's yes: $quote" "was: $now" "now: $after" \
      "mek serves it from its next deploy on"
  elif ((rc != 0)) && [[ "$after" == "$now" ]]; then cant "nothing written: gh variable set failed (exit $rc)"
  else
    printf 'new-tool.sh: another session changed %s at the same time. Compare, and put back what is missing:\n  was:     %s\n  written: %s\n  now:     %s\n' \
      "$VAR" "$now" "$new" "$after" >&2
    exit 5
  fi
}

case "$op" in
  check) check ;;
  steps) check; steps ;;
  connect) connect ;;
esac
