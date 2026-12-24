#!/usr/bin/env bash
# The App broker's environment (#673): what app-broker.sh doctor and app-broker-key.sh read about
# `app-broker`, the environment that should hold the App's key. Source, do not execute. Read-only:
# every call goes through gh-read.sh. Anything that cannot be read is "unknown", never a yes: a
# listing is believed only when it came back, and a 404 of a secrets listing is not an empty one.
# shellcheck disable=SC2034   # the env_* results are read by the scripts that source this

BROKER_ENV=app-broker
BROKER_NAMES="GH_APP_ID GH_APP_PRIVATE_KEY"
env_state="" env_note="" env_blocks=""
_broker_dir=${BASH_SOURCE[0]%/*}
_broker_rd() { "$_broker_dir/gh-read.sh" -- "$@" 2>/dev/null; }

# broker_env_read REPO DEFAULT_BRANCH -> env_state (only: exists and allows only DEFAULT_BRANCH;
# open: exists and allows something else; absent; unknown), env_note (that in words) and
# env_blocks=yes when no policy lets DEFAULT_BRANCH in.
broker_env_read() {
  local repo=$1 branch=$2 envs kind="" name k type n=0 match=no odd=no list=""
  env_state=unknown env_note="unknown (cannot list the environments of $repo)" env_blocks=no
  envs=$(_broker_rd api --paginate "repos/$repo/environments?per_page=100" --jq \
    '.environments[] | [.name, (.deployment_branch_policy | if . == null then "any" elif .custom_branch_policies then "custom" elif .protected_branches then "protected" else "?" end)] | @tsv') || return 0
  while IFS=$'\t' read -r name k; do
    # Environment names are not case sensitive on GitHub.
    [[ "$(tr '[:upper:]' '[:lower:]' <<<"$name")" != "$BROKER_ENV" ]] || kind=$k
  done <<<"$envs"
  case "$kind" in
    "") env_state=absent env_note="absent"; return 0 ;;
    any) env_state=open env_note="exists, but allows every branch and tag"; return 0 ;;
    protected) env_state=open env_note="exists, but allows every protected branch, not $branch by name"; return 0 ;;
    custom) ;;
    *) env_note="exists; its branch policy is unknown"; return 0 ;;
  esac
  env_note="exists; its branch policy is unknown (unreadable)"
  envs=$(_broker_rd api --paginate "repos/$repo/environments/$BROKER_ENV/deployment-branch-policies?per_page=100" --jq \
    '.branch_policies[] | [(.type // "?"), .name] | @tsv') || return 0
  # A policy is a pattern: $name is matched unquoted, as GitHub does it.
  # shellcheck disable=SC2053
  while IFS=$'\t' read -r type name; do
    [[ -n "$type" ]] || continue
    n=$((n + 1)) list+="${list:+, }$type $name"
    case "$type" in
      branch) [[ "$branch" != $name ]] || match=yes ;;
      tag) ;;
      *) odd=yes ;;
    esac
  done <<<"$envs"
  [[ "$odd" == no ]] || return 0
  [[ "$match" == yes ]] || env_blocks=yes
  if [[ "$n" == 1 && "$list" == "branch $branch" ]]; then
    env_state=only env_note="exists, allows only branch $branch"
  else
    env_state=open env_note="exists, but does not allow only branch $branch (it allows: ${list:-nothing})"
  fi
}

# broker_env_fix REPO DEFAULT_BRANCH -> the owner's commands for what broker_env_read found, one per line.
broker_env_fix() {
  if [[ "$env_state" == absent ]]; then
    echo "gh api -X PUT repos/$1/environments/$BROKER_ENV -F 'deployment_branch_policy[protected_branches]=false' -F 'deployment_branch_policy[custom_branch_policies]=true'"
    echo "gh api -X POST repos/$1/environments/$BROKER_ENV/deployment-branch-policies -f name=$2 -f type=branch"
  else
    echo "https://github.com/$1/settings/environments: $BROKER_ENV, deployment branches and tags: selected, only the branch $2"
  fi
}

# broker_names_read VAR API_PATH: VAR = "ID KEY", each yes, no or unknown: whether the secrets
# listing at API_PATH holds that name. GitHub lists names only, never a value.
broker_names_read() {
  local out name ans=""
  if out=$(_broker_rd api --paginate "$2?per_page=100" --jq '.secrets[].name'); then
    for name in $BROKER_NAMES; do
      [[ $'\n'"$out"$'\n' == *$'\n'"$name"$'\n'* ]] && ans+=" yes" || ans+=" no"
    done
  else ans=" unknown unknown"; fi
  printf -v "$1" '%s' "${ans# }"
}
