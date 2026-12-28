#!/usr/bin/env bash
# Ask the App broker (the app-broker.yml workflow in the target repository, #268; the App is
# tinkworks-bot on tinkworks, waaagh-bot elsewhere) to act
# as the App: post the `orchestrate/review` commit status on a PR's head, or merge the PR at that
# head once the App's own status there is success, re-run a failed workflow run, or start a
# workflow_dispatch workflow on a work/* branch or main (#659). For cloud
# sessions, which must never hold the App's key: this script only dispatches the workflow and reads results; the token is minted and
# used inside the workflow run.
#
# Usage: app-broker.sh status --pr N --sha SHA [--state success|failure|pending|error]
#                             [--description TEXT] [--repo OWNER/REPO]
#        app-broker.sh merge  --pr N --sha SHA [--method squash|merge|rebase] [--repo OWNER/REPO]
#        app-broker.sh rerun  --run ID [--full] [--repo OWNER/REPO]
#        app-broker.sh dispatch --workflow FILE --ref BRANCH [--repo OWNER/REPO]
#        app-broker.sh result --workflow FILE --ref BRANCH [--repo OWNER/REPO]
#        app-broker.sh check  --sha SHA [--repo OWNER/REPO]
#        app-broker.sh workflow [--ref REF | --sha SHA] [--repo OWNER/REPO] [--agents FILE]
#        app-broker.sh doctor [--repo OWNER/REPO]
#   status  dispatch op=status: the App posts orchestrate/review=STATE (default success) on SHA,
#           which must still be the PR's head when the run starts. The run refuses without proof of a
#           review of SHA (#675): a comment on PR N by a broker caller with a line of its own
#           `<!-- waaagh:review SHA VERDICT -->`, whose newest VERDICT matches STATE (success: ship;
#           failure: fix-first or rethink). Nothing is dispatched (exit 6) for a fix-first that its review
#           round may not hold the PR for (review-limits.sh). TEXT is public on the commit, so erk scans it first (#759);
#           a cloud session (CLAUDE_CODE_REMOTE=true, or ORCHESTRATE_GH_API=rest) without erk sends
#           it unscanned, with a note on stderr
#   merge   dispatch op=merge: the run merges PR N at SHA only if the newest orchestrate/review on
#           SHA is success and was posted by the App itself
#   rerun   dispatch op=rerun: the App re-runs the failed jobs of workflow run ID (--full: every
#           job, for a job whose `needs` dependency did not succeed), only while the run is
#           completed, not a success, on its first attempt and not from a fork (#648: the Claude
#           GitHub App has no Actions write, so a cloud session's own rerun-failed-jobs is a 403)
#   dispatch dispatch op=dispatch: the App starts workflow FILE (a file name in .github/workflows)
#           on BRANCH, through workflow_dispatch, so a forward-fix lane can run the post-merge
#           workflow its fix touches on its own branch (#659). BRANCH is work/* or main; the
#           workflow must declare workflow_dispatch at BRANCH, and may not be app-broker.yml. The
#           broker starts only the files in the dispatch-workflows list of its installed workflow
#           (read from the default branch; empty starts nothing), and only when FILE, and any
#           workflow or local action it calls, is the same at BRANCH as on the default branch (#673)
#   result  print the newest workflow_dispatch run of FILE on BRANCH:
#           `<status> <conclusion|-> run=<id> head=<sha> at <created_at> <url>`, or `absent`
#   check   print the newest orchestrate/review on SHA: `<state> by <login> at <time>`, or `absent`
#   workflow print the app-broker.yml a target repository commits as .github/workflows/app-broker.yml:
#           templates/app-broker.yml with the tinkworks/waaagh actions/app-broker action pinned to the
#           commit REF resolves to, or to --sha as given. REF defaults to the newest release tag
#           (vX.Y.Z, cut by release-tag.yml when the action changes), so the pin reads
#           `@<sha> # vX.Y.Z` and the repository's Dependabot (github-actions) bumps it; main until
#           the first release. WAAAGH_REPO overrides tinkworks/waaagh (a fork). With --repo, the
#           target, it then checks APP_BROKER_ACTORS there and says on stderr which logins it needs
#           and the `gh variable set` command that sets it; it never sets it (#810). --agents FILE, the
#           AGENTS.md of the target's checkout, gets the line that names the app-broker skill (#811),
#           once: a FILE that already names it is left alone, a missing one is created
#   doctor  read-only report on the broker of one repository (#810), one `key: value` line each:
#           repo (owner type), workflow (installed or absent), pin (the action's commit and the
#           release tag it matches), callers (APP_BROKER_ACTORS, or what unset means there), app (its
#           installation), op status|merge|rerun|dispatch (the App permission each needs: ok,
#           missing or unknown where GitHub gives no read), then the fixes it found, as commands.
#           Where the App's key is (#673): environment (whether app-broker exists and allows only the
#           default branch), environment rules (required reviewers would hold every run; a custom
#           protection rule fails a job with deployment: false), broker job (whether the job that uses
#           the action runs in the environment, whatever another job of the file does), and key in
#           environment|repository|organization: whether each holds GH_APP_ID and GH_APP_PRIVATE_KEY
#           (yes, no, or unknown when this login may not read it). Names only: GitHub never returns a
#           value. `move:` lines say what is left until only the environment holds the key; they do
#           not change the exit status, since the broker works meanwhile
# The request is a `repository_dispatch` event (type app-broker, the request in client_payload),
# which needs only Contents write: a Claude Code cloud session has that, but not the Actions write a
# workflow_dispatch needs. It runs app-broker.yml from the default branch; only the actors in the
# repository variable APP_BROKER_ACTORS may start it (unset: the owner of a personal repository; on
# an organization's, nobody, #810). Sending returns before
# the run does: confirm with `check` (status), a read of the PR (merge) or of the run's
# run_attempt (rerun), or `result` (dispatch: a run whose head is BRANCH's head, created after the
# dispatch) on the next pass.
# How an agent uses it, with each refusal and its fix: ../../app-broker/SKILL.md (#811).
# Logins: APP_BROKER_ACTORS needs the login that dispatches, the gh user running this (the owner),
#   which is also the account cloud routines and Hive workers reach GitHub as.
# Exit: 0 dispatched, or check/result printed, or doctor found nothing that would refuse an op | 1 doctor: something
#   would refuse an op (the fixes are printed) | 3 the dispatch was refused, or check/result/doctor
#   could not read | 4 check: no orchestrate/review on SHA; result: no workflow_dispatch run | 2 usage
#   | 11 erk found a secret in --description | 12 it could not be scanned; nothing was dispatched
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_broker_env.sh
source "$here/_broker_env.sh"
# shellcheck source=_outgoing.sh
source "$here/_outgoing.sh"
orch_gh_priority high

op=${1:-}
case "$op" in status | merge | rerun | dispatch | result | check | workflow | doctor) shift ;; -h | --help) orch_usage; exit 0 ;; *) orch_usage >&2; exit 2 ;; esac
repo="" pr="" sha="" state=success description="" method=squash ref="" run="" full=false workflow="" agents=""
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 ;;
    --pr) pr=${2:-}; shift 2 ;;
    --sha) sha=${2:-}; shift 2 ;;
    --state) state=${2:-}; shift 2 ;;
    --description) description=${2:-}; shift 2 ;;
    --method) method=${2:-}; shift 2 ;;
    --ref) ref=${2:-}; shift 2 ;;
    --run) run=${2:-}; shift 2 ;;
    --full) full=true; shift ;;
    --workflow) workflow=${2:-}; shift 2 ;;
    --agents) agents=${2:-}; [[ -n "$agents" ]] || { echo "app-broker.sh: --agents needs a file" >&2; exit 2; }; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "app-broker.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
bad() { echo "app-broker.sh: $1" >&2; exit 2; }
[[ -z "$repo" || "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || bad "--repo must be OWNER/REPO"
[[ -z "$agents" || "$op" == workflow ]] || bad "--agents goes with workflow only"
[[ -z "$agents" || ( ! -d "$agents" && -d "$(dirname -- "$agents")" ) ]] || bad "--agents: no such directory, or not a file: $agents"
rd() { "$here/gh-read.sh" -- "$@" 2>/dev/null; }

# actors_read REPO: reads into owner, owner_type, actors (the value, the repository's or else the
# organization's, which actors_from then says; empty when neither is set), actors_state
# (set, unset or unreadable) and me (the login running this, the one that dispatches). The fix, if
# one is needed, goes into actors_fix (a gh variable set command) and actors_note says why.
actors_read() {
  local r=$1 info rc=0 want
  info=$(rd api "repos/$r" --jq '[.owner.login, .owner.type, .default_branch] | @tsv') ||
    { echo "app-broker.sh: cannot read $r" >&2; exit 3; }
  IFS=$'\t' read -r owner owner_type default_branch <<<"$info"
  me=$(rd api user --jq .login) || me=""
  actors=$(rd api "repos/$r/actions/variables/APP_BROKER_ACTORS" --jq .value) || rc=$?
  if ((rc == 0)); then actors_state="set"; elif ((rc == 3)); then actors_state=unset actors=""; else actors_state=unreadable actors=""; fi
  # The job reads vars.APP_BROKER_ACTORS: without a repository variable that is the organization's.
  actors_from=""
  if [[ "$actors_state" == unset && "$owner_type" != User ]]; then
    if actors=$(rd api --paginate "repos/$r/actions/organization-variables?per_page=100" --jq '.variables[] | select(.name == "APP_BROKER_ACTORS") | .value'); then
      [[ -z "$actors" ]] || actors_state="set" actors_from=" (the organization's variable)"
    else actors_state=unreadable actors=""; fi
  fi
  want=${me:-LOGIN} actors_fix="" actors_note=""
  case "$actors_state" in
    set)
      if [[ -n "$me" && ",${actors// /}," != *",$me,"* ]]; then
        actors_note="APP_BROKER_ACTORS on $r is \"$actors\"$actors_from, without $me, the login that dispatches (the owner's, as cloud routines and Hive workers do)"
        [[ -z "$actors_from" ]] || actors_note+="; the fix sets a repository variable, which then overrides the organization's"
        actors_fix="gh variable set APP_BROKER_ACTORS --repo $r --body \"${actors// /},$me\""
      fi ;;
    unset)
      if [[ "$owner_type" == User ]]; then
        [[ -z "$me" || "$me" == "$owner" ]] ||
          { actors_note="APP_BROKER_ACTORS on $r is unset: the broker accepts the owner ($owner) only, not $me"; actors_fix="gh variable set APP_BROKER_ACTORS --repo $r --body \"$owner,$me\""; }
      else
        actors_note="APP_BROKER_ACTORS on $r is unset, and $owner is an organization, never a caller: the broker refuses everyone. It needs $want, the login that dispatches (the owner's, as cloud routines and Hive workers do)"
        actors_fix="gh variable set APP_BROKER_ACTORS --repo $r --body \"$want\""
      fi ;;
    unreadable)
      actors_note="cannot read APP_BROKER_ACTORS on $r (reading a variable needs a login that can manage the repository): check that it lists $want"
      [[ "$owner_type" == User ]] || actors_note+=", since unset refuses every caller on an organization's repository"
      actors_fix="gh variable set APP_BROKER_ACTORS --repo $r --body \"$want\"" ;;
  esac
}
AGENTS_LINE='App broker: to post `orchestrate/review`, merge, re-run a flaky run or start a listed workflow as the GitHub App, read waaagh'"'"'s [app-broker skill](https://github.com/tinkworks/waaagh/blob/main/skills/app-broker/SKILL.md).'
if [[ "$op" == workflow ]]; then
  src=${WAAAGH_REPO:-tinkworks/waaagh}
  [[ "$src" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || bad "WAAAGH_REPO must be OWNER/REPO"
  [[ -z "$sha" || -z "$ref" ]] || bad "workflow takes --ref or --sha, not both"
  if [[ -z "$sha" && -z "$ref" ]]; then
    # The newest release tag (vX.Y.Z), so the pin's comment is a version Dependabot can bump; main
    # until the first release.
    tags=$("$here/gh-read.sh" -- api "repos/$src/git/matching-refs/tags/v" --jq '.[].ref' 2>/dev/null) ||
      { echo "app-broker.sh: cannot list the release tags of $src" >&2; exit 3; }
    ref=$(sed -n 's|^refs/tags/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$|\1|p' <<<"$tags" |
      sort -V | tail -1)
  fi
  if [[ -z "$sha" ]]; then
    ref=${ref:-main}
    [[ "$ref" =~ ^[A-Za-z0-9._/-]+$ ]] || bad "--ref is not a ref name"
    sha=$("$here/gh-read.sh" -- api "repos/$src/commits/$ref" --jq .sha 2>/dev/null) ||
      { echo "app-broker.sh: cannot resolve $src@$ref" >&2; exit 3; }
  fi
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || bad "--sha needs a full 40-character commit SHA"
  sed -e "s|tinkworks/waaagh/actions/app-broker@__WAAAGH_SHA__ # __WAAAGH_REF__|$src/actions/app-broker@$sha # ${ref:-pinned}|" \
    "$here/../templates/app-broker.yml"
  if [[ -n "$agents" ]]; then
    # The line that tells every agent in the repository the broker exists (#811).
    if [[ -f "$agents" ]] && grep -qF skills/app-broker/SKILL.md "$agents"; then
      echo "app-broker.sh: $agents already names the app-broker skill" >&2
    else
      lead=""
      if [[ -s "$agents" ]]; then lead=$'\n'; [[ -z "$(tail -c 1 "$agents")" ]] || lead=$'\n\n'; fi
      printf '%s%s\n' "$lead" "$AGENTS_LINE" >>"$agents"
      echo "app-broker.sh: added the app-broker line to $agents" >&2
    fi
  fi
  # Check the callers where it goes (#810), on stderr: stdout is the file. Setting is the owner's step.
  if [[ -n "$repo" ]]; then
    actors_read "$repo"
    if [[ -n "$actors_note" ]]; then
      { echo "app-broker.sh: $actors_note. Set it (the owner's step):"; echo "  $actors_fix"; } >&2
    else
      echo "app-broker.sh: APP_BROKER_ACTORS on $repo: ${actors:-unset (the owner, $owner)}$actors_from" >&2
    fi
  fi
  exit 0
fi
if [[ "$op" == doctor ]]; then
  # Read-only (#810): every call goes through gh-read.sh, which refuses a write.
  [[ -z "$sha$ref$pr$run$workflow$description" ]] || bad "doctor takes only --repo"
  repo=$(orch_repo "$repo")
  actors_read "$repo"
  problems=() fixes=()
  echo "repo: $repo ($owner_type, default branch $default_branch)"
  wf=$(rd api "repos/$repo/contents/.github/workflows/app-broker.yml" --jq '.content | gsub("\n"; "") | @base64d') && rc=0 || rc=$?
  if ((rc == 3)); then
    echo "workflow: absent (.github/workflows/app-broker.yml on $default_branch)"
    problems+=("no broker workflow: every op is refused")
    fixes+=("app-broker.sh workflow --repo $repo > .github/workflows/app-broker.yml, through a PR")
  elif ((rc != 0)); then
    echo "workflow: unknown (cannot read .github/workflows/app-broker.yml)"; wf=""
  else
    echo "workflow: installed (.github/workflows/app-broker.yml on $default_branch)"
  fi
  # The pin: `uses: OWNER/REPO/actions/app-broker@<sha> # <ref>`, or waaagh's own `./actions/app-broker`.
  pin="" tag="" dw=""
  while IFS= read -r line; do
    if [[ -z "$pin" && "$line" =~ ^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*([^[:space:]]*actions/app-broker[^[:space:]]*)([[:space:]]+#[[:space:]]*([^[:space:]]+))? ]]; then
      pin=${BASH_REMATCH[2]} tag=${BASH_REMATCH[4]}
    elif [[ -z "$dw" && "$line" =~ ^[[:space:]]*dispatch-workflows:[[:space:]]*\"?([^\"]*)\"?[[:space:]]*$ ]]; then
      dw=${BASH_REMATCH[1]}
    fi
  done <<<"$wf"
  if [[ -z "$wf" ]]; then :
  elif [[ "$pin" == ./actions/app-broker ]]; then echo "pin: local (./actions/app-broker, this repository's own copy)"
  elif [[ "$pin" =~ ^([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/actions/app-broker@([0-9a-f]{40})$ ]]; then
    src=${BASH_REMATCH[1]} pinsha=${BASH_REMATCH[2]} match="matches no release tag checked"
    if [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      if tagsha=$(rd api "repos/$src/commits/$tag" --jq .sha); then
        [[ "$tagsha" == "$pinsha" ]] && match="matches $tag" || match="its comment says $tag, but $tag is ${tagsha:0:12}"
      else match="its comment says $tag, which is unreadable"; fi
    fi
    newest=$(rd api "repos/$src/git/matching-refs/tags/v" --jq '.[].ref' |
      sed -n 's|^refs/tags/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$|\1|p' | sort -V | tail -1) || newest=""
    [[ -z "$newest" || "$newest" == "$tag" ]] || match+="; newest release $newest"
    echo "pin: $src/actions/app-broker@$pinsha ($match)"
  else
    echo "pin: unknown (no pinned actions/app-broker step: ${pin:-none})"
    problems+=("the broker workflow does not pin actions/app-broker to a commit")
  fi
  case "$actors_state" in
    set) echo "callers: $actors$actors_from" ;;
    unset) [[ "$owner_type" == User ]] && echo "callers: unset: the owner ($owner) only" || echo "callers: unset: refused on an organization" ;;
    unreadable) echo "callers: unknown (APP_BROKER_ACTORS unreadable)" ;;
  esac
  if [[ -n "$actors_fix" ]]; then
    [[ "$actors_state" == unreadable ]] || problems+=("$actors_note")
    fixes+=("$actors_fix")
  fi
  # Where the App's key can be read (#673).
  env_state="" env_note="" env_blocks="" env_reviewers="" env_custom=""   # set by _broker_env.sh
  broker_env_read "$repo" "$default_branch"
  echo "environment: $BROKER_ENV: $env_note"
  if [[ "$env_state" == absent ]]; then env_custom=none; else broker_custom_read "$repo"; fi
  [[ "$env_state" == absent ]] || echo "environment rules: required reviewers: $env_reviewers; custom protection rules: $env_custom"
  # The job that uses the broker action, not another job of the file.
  jobenv="" jobname="" nodeploy=no in_env="" in_repo="" in_org=""
  while IFS=$'\t' read -r name v; do
    [[ -n "$name" ]] || continue
    [[ "$v" != false ]] || nodeploy=yes
    if [[ "$(tr '[:upper:]' '[:lower:]' <<<"$name")" == "$BROKER_ENV" ]]; then jobenv=${jobenv:-yes}
    elif [[ "$name" == "?" ]]; then [[ "$jobenv" == no ]] || jobenv=unknown
    else jobenv=no jobname=$name; fi
  done < <([[ -z "$wf" ]] || broker_job_env <<<"$wf")
  jobenv=${jobenv:-unknown}
  case "$jobenv" in
    yes) echo "broker job: runs in environment $BROKER_ENV" ;;
    no) [[ "$jobname" == - ]] && v="" || v=" (it names $jobname)"
      echo "broker job: runs in no environment $BROKER_ENV$v" ;;
    *) [[ -z "$wf" ]] && v="no workflow read" || v="its environment cannot be told from the workflow"
      echo "broker job: unknown ($v)" ;;
  esac
  if [[ "$env_state" == absent ]]; then in_env="no no"
  else broker_names_read in_env "repos/$repo/environments/$BROKER_ENV/secrets"; fi
  broker_names_read in_repo "repos/$repo/actions/secrets"
  if [[ "$owner_type" == User ]]; then in_org="no no"
  else broker_names_read in_org "repos/$repo/actions/organization-secrets"; fi
  for src in environment repository organization; do
    case "$src" in environment) v=$in_env ;; repository) v=$in_repo ;; *) v=$in_org ;; esac
    echo "key in $src: GH_APP_ID ${v% *}, GH_APP_PRIVATE_KEY ${v#* }"
  done
  moves=()
  case "$env_state" in
    only) ;;
    unknown) moves+=("cannot tell whether environment $BROKER_ENV allows only $default_branch: run doctor as a login that manages the repository") ;;
    *) while IFS= read -r line; do moves+=("(the owner's step) $line"); done < <(broker_env_fix "$repo" "$default_branch") ;;
  esac
  [[ "$jobenv" != no ]] || moves+=("run the broker job in the environment: app-broker.sh workflow --repo $repo > .github/workflows/app-broker.yml, through a PR (keep its dispatch-workflows list)")
  case "$in_env" in
    "yes yes") ;;
    *unknown*) moves+=("cannot tell whether environment $BROKER_ENV holds the key") ;;
    *) moves+=("(the owner's step, in a terminal) app-broker-key.sh --pem FILE --apply $repo") ;;
  esac
  case "$in_repo $in_org" in
    *yes*)
      where=""
      [[ "$in_repo" != *yes* ]] || where="repository"
      [[ "$in_org" != *yes* ]] || where+="${where:+ and }organization"
      moves+=("a workflow on any branch can still read the key: delete the $where secrets once the environment holds it and no other workflow reads them") ;;
    *unknown*) moves+=("cannot tell whether a repository or organization secret still holds the key") ;;
  esac
  # What would refuse an op: a policy that keeps the default branch out, or a name no source gives the job.
  [[ "$jobenv" != yes || "$env_blocks" != yes ]] ||
    problems+=("environment $BROKER_ENV does not let $default_branch in: every op is refused")
  # Two rules that stop the broker (#673): a reviewer has to approve each run, and a custom rule fails
  # a job with deployment: false, or holds one without it. Before the job runs there, a step to take.
  rules=()
  [[ "$env_reviewers" != yes ]] || rules+=("environment $BROKER_ENV has required reviewers: every op waits until one approves its run")
  case "$env_custom" in
    none | unknown) ;;
    *) [[ "$nodeploy" == yes || "$jobenv" != yes ]] && v="GitHub fails a job with deployment: false there" || v="every op waits for it"
      rules+=("environment $BROKER_ENV has a custom protection rule ($env_custom): $v") ;;
  esac
  for v in ${rules[@]+"${rules[@]}"}; do
    v+="; remove it at https://github.com/$repo/settings/environments"
    if [[ "$jobenv" == yes ]]; then problems+=("$v"); else moves+=("(the owner's step) $v"); fi
  done
  [[ "$env_reviewers" != unknown && "$env_custom" != unknown ]] ||
    moves+=("cannot tell whether environment $BROKER_ENV has required reviewers or a custom protection rule, which would stop the broker")
  for name in $BROKER_NAMES; do
    if [[ "$name" == GH_APP_ID ]]; then v="${in_repo% *} ${in_org% *}" k=${in_env% *}; else v="${in_repo#* } ${in_org#* }" k=${in_env#* }; fi
    [[ "$jobenv" == no ]] || v+=" $k"
    [[ "$jobenv" == unknown || "$v" == *yes* || "$v" == *unknown* ]] ||
      problems+=("the broker job can read no $name: every op is refused")
  done
  # The App's installation and its permissions: an organization lists them to its owner; a personal
  # account's installation can only be read with an App token, so it is unknown there.
  app="" slug=""; orch_app_login_into app "$repo"; slug=${app%\[bot\]}
  perms=unknown
  if [[ "$owner_type" == User ]]; then
    echo "app: $slug: unknown (a personal account's installation is readable only with an App token)"
  elif inst=$(rd api --paginate "orgs/$owner/installations?per_page=100" --jq ".installations[] | select(.app_slug == \"$slug\") | {repository_selection, permissions}"); then
    if [[ -z "$inst" ]]; then
      echo "app: $slug: not installed on $owner"
      problems+=("$slug is not installed on $owner: every op is refused")
      perms='{}'
    else
      sel=$(jq -r .repository_selection <<<"$inst" | head -1)
      perms=$(jq -c .permissions <<<"$inst" | head -1)
      [[ "$sel" == all ]] && echo "app: $slug installed on all repositories of $owner" ||
        echo "app: $slug installed on selected repositories of $owner (whether $repo is one: unknown)"
    fi
  else
    echo "app: $slug: unknown (the installations of $owner are unreadable to $me)"
  fi
  # perm NAME...: into pline, "NAME write: ok", "missing (has LEVEL)" or "unknown" for each.
  perm() {
    local n l
    pline=""
    for n in "$@"; do
      if [[ "$perms" == unknown ]]; then l=unknown
      else
        l=$(jq -r --arg n "$n" '.[$n] // "none"' <<<"$perms")
        case "$l" in write | admin) l=ok ;; *) l="missing (has $l)"; problems+=("$slug lacks $n write") ;; esac
      fi
      pline+="${pline:+, }$n write: $l"
    done
  }
  perm statuses; echo "op status: $pline"
  perm contents pull_requests; m=$pline; perm workflows; echo "op merge: $m; a PR that changes a workflow file: $pline"
  perm actions; echo "op rerun: $pline"
  echo "op dispatch: $pline; dispatch-workflows: ${dw:-empty (starts nothing)}"
  ((${#moves[@]} == 0)) || printf 'move: %s\n' "${moves[@]}"
  if ((${#problems[@]})); then
    printf 'problem: %s\n' "${problems[@]}"
    ((${#fixes[@]} == 0)) || printf 'fix: %s\n' "${fixes[@]}"
    exit 1
  fi
  # Nothing refused, but something unread: say what to check.
  if ((${#fixes[@]})); then echo "check: $actors_note"; printf 'fix: %s\n' "${fixes[@]}"; fi
  exit 0
fi
if [[ "$op" == rerun ]]; then
  [[ "$run" =~ ^[1-9][0-9]*$ ]] || bad "--run needs a workflow run ID"
elif [[ "$op" == dispatch || "$op" == result ]]; then
  # The allowlist the broker action enforces again (#659): a workflow file by name, never the
  # broker itself, on main or a work/* branch.
  [[ "$workflow" =~ ^[A-Za-z0-9._-]+\.ya?ml$ ]] || bad "--workflow needs a workflow file name (e.g. post-merge.yml)"
  [[ "$workflow" != app-broker.yml && "$workflow" != app-broker.yaml ]] || bad "--workflow may not be the broker itself"
  [[ "$ref" == main || ( "$ref" =~ ^work/[A-Za-z0-9._/-]+$ && "$ref" != *..* && "$ref" != */ ) ]] ||
    bad "--ref must be main or a work/* branch"
else
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || bad "--sha needs the full 40-character head SHA"
fi
case "$op" in status | merge) [[ "$pr" =~ ^[1-9][0-9]*$ ]] || bad "--pr needs a pull request number" ;; esac
case "$state" in success | failure | pending | error) ;; *) bad "--state must be success, failure, pending or error" ;; esac
case "$method" in squash | merge | rebase) ;; *) bad "--method must be squash, merge or rebase" ;; esac
((${#description} <= 140)) || bad "--description is over 140 characters"
repo=$(orch_repo "$repo")

if [[ "$op" == check ]]; then
  out=$("$here/gh-read.sh" --json -- api --paginate "repos/$repo/commits/$sha/statuses?per_page=100" 2>/dev/null) ||
    { echo "app-broker.sh: statuses of $sha unreadable" >&2; exit 3; }
  line=$(jq -rs '[.[][]? | select(.context == "orchestrate/review")] | sort_by(.updated_at // .created_at) | last
    | if . == null then "absent" else "\(.state) by \(.creator.login // "?") at \(.updated_at // .created_at)" end' <<<"$out")
  echo "$line"
  [[ "$line" != absent ]] || exit 4
  exit 0
fi

if [[ "$op" == result ]]; then
  out=$("$here/gh-read.sh" --json -- api "repos/$repo/actions/workflows/$workflow/runs?branch=$ref&event=workflow_dispatch&per_page=1" 2>/dev/null) ||
    { echo "app-broker.sh: runs of $workflow on $ref unreadable" >&2; exit 3; }
  line=$(jq -r '.workflow_runs[0] | if . == null then "absent"
    else "\(.status) \(.conclusion // "-") run=\(.id) head=\(.head_sha) at \(.created_at) \(.html_url)" end' <<<"$out")
  echo "$line"
  [[ "$line" != absent ]] || exit 4
  exit 0
fi

if [[ "$op" == rerun ]]; then
  body=$(jq -cn --arg run "$run" --arg full "$full" '{event_type: "app-broker", client_payload: {op: "rerun", run: $run, full: $full}}')
elif [[ "$op" == dispatch ]]; then
  body=$(jq -cn --arg w "$workflow" --arg ref "$ref" '{event_type: "app-broker", client_payload: {op: "dispatch", workflow: $w, ref: $ref}}')
else
  if [[ "$op" == status && -n "$description" ]]; then
    # The review routine sets no ORCHESTRATE_GH_API, and without its status nothing merges.
    if [[ "${CLAUDE_CODE_REMOTE:-}" == true ]]; then ORCHESTRATE_GH_API=${ORCHESTRATE_GH_API:-rest}; fi
    outgoing_refuse_cloud "status description" "$description" "give the description again without the secret" || exit $?
  fi
  # A review holds a PR for what its round allows, or its findings become issues (review-limits.sh).
  if [[ "$op" == status && ("$state" == success || "$state" == failure) ]]; then
    said=$("$here/review-limits.sh" check --repo "$repo" --pr "$pr" --sha "$sha" --state "$state") || { echo "app-broker.sh: $said" >&2; exit 6; }
  fi
  body=$(jq -cn --arg op "$op" --arg pr "$pr" --arg sha "$sha" --arg state "$state" --arg d "$description" --arg m "$method" '
    {event_type: "app-broker", client_payload: ({op: $op, pr: $pr, sha: $sha}
      + (if $op == "status" then {state: $state, description: $d} else {method: $m} end))}')
fi
if ! err=$(gh api -X POST "repos/$repo/dispatches" --input - <<<"$body" 2>&1); then
  echo "app-broker.sh: dispatch refused: ${err:0:300}" >&2
  exit 3
fi
if [[ "$op" == rerun ]]; then
  echo "dispatched rerun run=$run full=$full repo=$repo: confirm on the next pass that run $run's run_attempt is 2 (gh api repos/$repo/actions/runs/$run --jq .run_attempt)"
  exit 0
fi
if [[ "$op" == dispatch ]]; then
  echo "dispatched dispatch workflow=$workflow ref=$ref repo=$repo: read the run on the next pass with app-broker.sh result --repo $repo --workflow $workflow --ref $ref (its head must be $ref's head, created after now)"
  exit 0
fi
echo "dispatched $op pr=$pr sha=${sha:0:12} repo=$repo: confirm with $( [[ "$op" == status ]] && echo "app-broker.sh check --sha $sha" || echo "a read of PR $pr" ) on the next pass"
