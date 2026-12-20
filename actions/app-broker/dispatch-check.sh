#!/usr/bin/env bash
# The checks behind op=dispatch of the app-broker action (tinkworks/waaagh#659, #673). It decides
# whether the broker may start WORKFLOW on REF, and writes op, workflow (resolved to its file name),
# ref and sha (the commit that will run) to GITHUB_OUTPUT. Any doubt is a refusal.
#   1. The list of workflow files the broker may start (DISPATCH_WORKFLOWS) comes from the installed
#      broker workflow, which runs from the default branch: a run on any other ref is refused. An
#      empty or missing list starts nothing. An entry is an exact file name (no glob, path, display
#      name or numeric id); one that is not makes the whole list unusable.
#   2. The request names the workflow by file name, numeric id or display name; an id or a display
#      name is resolved to its file through the API, then the file is compared with the list
#      exactly (case included). A path, or anything with `..`, is refused.
#   3. REF is the default branch or a work/* branch of this repository.
#   4. At the commit REF points to now, the workflow's file, and every reusable workflow and local
#      action it calls from this repository (followed to a depth of 5), has the content it has on
#      the default branch: a branch that changes a named workflow is never run, so it cannot be
#      made to leak a key. Files and action directories are compared by their Git object ids.
# Not covered: a script the workflow's steps run from the checkout, or a file it reads there, is not
# a `uses:` and so is not compared; the YAML is scanned as text for `uses:`; the branch can move
# between this check and the call (the dispatch step re-reads its head just before and refuses if
# it moved, which narrows the window and does not close it).
# Environment: GH_TOKEN (read), GH_REPO, WORKFLOW, REF, DISPATCH_WORKFLOWS, DEFAULT_BRANCH,
# GITHUB_REF, GITHUB_OUTPUT. Exit: 0 allowed, 1 refused.
set -euo pipefail

file_re='^[A-Za-z0-9._-]+\.ya?ml$'
# Text from the request or the list never reaches a workflow command unescaped.
safe() { local s=${1//[^A-Za-z0-9._\/ ,-]/?}; echo "${s:0:100}"; }
list_text=""
refuse() { echo "::error::dispatch refused: $1 (workflows the broker may start: ${list_text:-none})"; exit 1; }
gh_() { gh api "$@"; }

[[ -n "${DEFAULT_BRANCH:-}" ]] || refuse "the default branch is unknown"
[[ "${GITHUB_REF:-}" == "refs/heads/$DEFAULT_BRANCH" ]] ||
  refuse "the list is read from the broker workflow on $DEFAULT_BRANCH, and this run is on $(safe "${GITHUB_REF:-}")"

list=()
while IFS= read -r e; do list+=("$e"); done < <(tr -s ',[:space:]' '\n' <<<"${DISPATCH_WORKFLOWS:-}" | sed '/^$/d')
list_text=$(IFS=,; echo "${list[*]:-}")
list_text=${list_text//,/, }
req=$(safe "${WORKFLOW:-}")
((${#list[@]})) || refuse "the broker's dispatch-workflows list is empty, so it starts no workflow ($req)"
for e in "${list[@]}"; do
  [[ "$e" =~ $file_re && "$e" != *..* && "$e" != app-broker.yml && "$e" != app-broker.yaml ]] ||
    refuse "dispatch-workflows entry $(safe "$e") is not a workflow file name in .github/workflows"
done

# The request, resolved to a file name.
w=${WORKFLOW:-}
if [[ "$w" =~ ^[0-9]+$ ]]; then
  path=$(gh_ "repos/$GH_REPO/actions/workflows/$w" --jq .path 2>/dev/null) || refuse "workflow id $req not found"
elif [[ "$w" =~ $file_re && "$w" != *..* ]]; then
  path=".github/workflows/$w"
elif [[ -z "$w" || "$w" == */* || "$w" == *..* ]]; then
  refuse "$req is not a workflow file name, id or name"
else
  names=$(gh_ --paginate "repos/$GH_REPO/actions/workflows?per_page=100" 2>/dev/null |
    jq -r --arg n "$w" '.workflows[] | select(.name == $n) | .path') || refuse "cannot list the workflows to resolve $req"
  [[ -n "$names" && "$names" != *$'\n'* ]] || refuse "$req does not name exactly one workflow"
  path=$names
fi
[[ "$path" =~ ^\.github/workflows/([A-Za-z0-9._-]+\.ya?ml)$ ]] || refuse "$req does not resolve to a file in .github/workflows"
file=${BASH_REMATCH[1]}
[[ "$file" != *..* ]] || refuse "$req does not resolve to a file in .github/workflows"

found=""
for e in "${list[@]}"; do [[ "$e" == "$file" ]] && found=1; done
[[ -n "$found" ]] || refuse "$file is not in the list"

[[ "${REF:-}" == "$DEFAULT_BRANCH" || "${REF:-}" == main || ( "${REF:-}" =~ ^work/[A-Za-z0-9._/-]+$ && "${REF:-}" != *..* && "${REF:-}" != */ ) ]] ||
  refuse "$file: ref must be main or a work/* branch, not $(safe "${REF:-}")"
head=$(gh_ "repos/$GH_REPO/branches/$REF" --jq .commit.sha 2>/dev/null) || refuse "$file: branch $(safe "$REF") not found in this repository"
base=$(gh_ "repos/$GH_REPO/branches/$DEFAULT_BRANCH" --jq .commit.sha 2>/dev/null) || refuse "$file: cannot read $DEFAULT_BRANCH"
[[ "$head" =~ ^[0-9a-f]{40}$ && "$base" =~ ^[0-9a-f]{40}$ ]] || refuse "$file: cannot resolve the commits to compare"

# An object id of a file, or of a directory's listing, at a commit; empty and failing if it is missing.
object() { gh_ "repos/$GH_REPO/contents/$1?ref=$2" --jq 'if type == "array" then [.[] | [.path, .sha]] | tostring else .sha end' 2>/dev/null; }
same() { # file|dir path
  local b h
  b=$(object "$1" "$base") && [[ -n "$b" ]] || refuse "$file: $1 is not on $DEFAULT_BRANCH, so it cannot be compared"
  h=$(object "$1" "$head") && [[ -n "$h" ]] || refuse "$file: cannot read $1 at the commit to run ($head)"
  [[ "$b" == "$h" ]] || refuse "$file: $1 on $(safe "$REF") differs from $DEFAULT_BRANCH, and the broker runs only unchanged workflows"
}

declare -A seen=()
text=""
scan() { # path of a workflow or action file; depth
  local p=$1 depth=$2 body u local_path
  ((depth <= 5)) || refuse "$file: workflows call each other more than 5 deep"
  [[ -z "${seen[$p]:-}" ]] || return 0
  seen[$p]=1
  body=$(gh_ "repos/$GH_REPO/contents/$p?ref=$head" --jq .content 2>/dev/null | base64 -d) && [[ -n "$body" ]] ||
    refuse "$file: cannot read $p at the commit to run ($head)"
  [[ "$depth" -gt 0 ]] || text=$body
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    case "$u" in
      docker://*) continue ;;
      ./*)
        local_path=${u#./}; local_path=${local_path%/}
        [[ "$local_path" =~ ^[A-Za-z0-9._/-]+$ && "$local_path" != *..* && "$local_path" != /* ]] ||
          refuse "$file: cannot compare the local call $(safe "$u")"
        if [[ "$local_path" =~ ^\.github/workflows/[^/]+\.ya?ml$ ]]; then
          same "$local_path"
          scan "$local_path" $((depth + 1))
        else
          same "$local_path"
          if object "$local_path/action.yml" "$head" >/dev/null; then scan "$local_path/action.yml" $((depth + 1))
          elif object "$local_path/action.yaml" "$head" >/dev/null; then scan "$local_path/action.yaml" $((depth + 1))
          else refuse "$file: $(safe "$u") has no action.yml to read"; fi
        fi ;;
      *@*)
        [[ "${u%%@*}" =~ ^([^/]+/[^/@]+) ]] || continue
        [[ "${BASH_REMATCH[1],,}" != "${GH_REPO,,}" ]] || refuse "$file: it calls this repository by name ($(safe "$u")), which cannot be compared" ;;
    esac
  done < <(sed -e 's/^[[:space:]]*#.*$//' -e 's/[[:space:]]#.*$//' <<<"$body" |
    grep -oE '(^|[[:space:]{,-])uses:[[:space:]]*[^[:space:],}]+' | sed -E 's/^.*uses:[[:space:]]*//' | tr -d "\"'" || true)
}

same ".github/workflows/$file"
scan ".github/workflows/$file" 0
# shellcheck disable=SC2001
sed -e 's/#.*$//' <<<"$text" | grep -Eq '(^|[^A-Za-z0-9_-])workflow_dispatch([^A-Za-z0-9_-]|$)' ||
  refuse "$file does not declare workflow_dispatch at $(safe "$REF")"

{
  echo "op=dispatch"
  echo "workflow=$file"
  echo "ref=$REF"
  echo "sha=$head"
} >>"$GITHUB_OUTPUT"
