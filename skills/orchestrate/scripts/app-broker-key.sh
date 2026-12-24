#!/usr/bin/env bash
# The owner's step of #673: put the GitHub App's ID and private key into the `app-broker`
# environment of each repository, where only a run on the default branch can read them.
# The owner runs this in a terminal. An agent never does: it never handles the key, and the script
# refuses when stdin is not a terminal, or inside Claude Code.
#
# Usage: app-broker-key.sh --pem FILE [--app-id ID] [--apply] OWNER/REPO...
#   --pem FILE   the App's private key as GitHub gave it (a .pem file). Only `gh secret set` reads
#                it, from its stdin; it is never printed, logged, copied or passed as an argument
#   --app-id ID  the App's ID, for GH_APP_ID. Default: read from GitHub by the App's name, which
#                works only for a public App
#   --apply      write the secrets. Without it, only say what would be done
# For each repository it first checks that the environment exists and allows only the default branch,
# and refuses that repository when it does not or when that cannot be read (`app-broker.sh doctor`
# prints how to fix it). It creates and changes no environment. Then it runs, for each one,
#   gh secret set GH_APP_ID --env app-broker -R OWNER/REPO
#   gh secret set GH_APP_PRIVATE_KEY --env app-broker -R OWNER/REPO
# with the value on stdin. A secret that exists is overwritten, so running it again is safe. One key
# belongs to one App, so all repositories must use the same one (tinkworks-bot on tinkworks,
# waaagh-bot elsewhere). It deletes no other copy of the key.
# Output: one line per repository (would set, set, refused, failed), then the totals.
# Exit: 0 every repository is set (or would be) | 1 one or more refused or failed | 2 usage, or not
#   run in a terminal | 3 the App's ID could not be read
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_broker_env.sh
source "$here/_broker_env.sh"
orch_gh_priority high

# Arguments are not echoed in errors: one could be a key pasted by mistake.
bad() { echo "app-broker-key.sh: $1" >&2; exit 2; }
pem="" app_id="" apply=no repos=()
while (($#)); do
  case "$1" in
    --pem) [[ -n "${2:-}" ]] || bad "--pem needs a file"; pem=$2; shift 2 ;;
    --app-id) [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || bad "--app-id needs a number"; app_id=$2; shift 2 ;;
    --apply) apply=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    -*) bad "unknown option (see --help)" ;;
    *) [[ "$1" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || bad "a repository must be OWNER/REPO"
       repos+=("$1"); shift ;;
  esac
done
[[ -n "$pem" ]] || bad "--pem FILE is required"
((${#repos[@]})) || bad "name at least one OWNER/REPO"
[[ -t 0 && -z "${CLAUDECODE:-}" ]] ||
  bad "the owner runs this in a terminal: stdin is not one, or this is Claude Code"

# grep looks at the file itself, so the key never enters a shell variable.
[[ -f "$pem" && -r "$pem" ]] || bad "--pem is not a readable file"
begins=$(grep -cE '^-----BEGIN (RSA )?PRIVATE KEY-----' <"$pem") || true
ends=$(grep -cE '^-----END (RSA )?PRIVATE KEY-----' <"$pem") || true
[[ "$begins" == 1 && "$ends" == 1 ]] || bad "--pem does not hold exactly one unencrypted private key"
(($(wc -c <"$pem") <= 48 * 1024)) || bad "--pem is over 48 KB, GitHub's limit for a secret"

app="" login=""
for r in "${repos[@]}"; do
  orch_app_login_into login "$r"
  [[ -z "$app" || "$app" == "$login" ]] || bad "these repositories use two Apps ($app, $login), and a key belongs to one: run it once for each"
  app=$login
done
if [[ -z "$app_id" ]]; then
  app_id=$("$here/gh-read.sh" -- api "apps/${app%\[bot\]}" --jq .id 2>/dev/null) && [[ "$app_id" =~ ^[1-9][0-9]*$ ]] ||
    { echo "app-broker-key.sh: cannot read the ID of ${app%\[bot\]} (a private App?): give --app-id" >&2; exit 3; }
fi

# put NAME REPO: set one secret from this function's stdin. gh's output is reduced to an HTTP status
# and its exit code before anything keeps it, and its debug output is off. GH_BUDGET_ACTIVE sends the
# call straight to gh, not through the pacer.
put() {
  why=$({ env -u GH_DEBUG -u DEBUG GH_BUDGET_ACTIVE=1 gh secret set "$1" --env "$BROKER_ENV" -R "$2" 2>&1 >/dev/null || echo "gh exit $?"; } |
    grep -oE 'HTTP [0-9]{3}|^gh exit [0-9]+$') || true
  [[ "$why" == *"gh exit "* ]] || return 0
  why=${why//$'\n'/, }
  return 1
}

echo "App: ${app%\[bot\]} (ID $app_id); environment: $BROKER_ENV; $([[ "$apply" == yes ]] && echo "writing" || echo "dry run, nothing is written")"
env_state="" env_note=""   # set by broker_env_read
done_=() missed=()
for r in "${repos[@]}"; do
  branch=$("$here/gh-read.sh" -- api "repos/$r" --jq .default_branch 2>/dev/null) && [[ -n "$branch" ]] ||
    { echo "$r: refused: the repository cannot be read"; missed+=("$r"); continue; }
  broker_env_read "$r" "$branch"
  if [[ "$env_state" != only ]]; then
    echo "$r: refused: environment $BROKER_ENV: $env_note"; missed+=("$r")
  elif [[ "$apply" == no ]]; then
    echo "$r: would set GH_APP_ID and GH_APP_PRIVATE_KEY (the environment allows only $branch)"; done_+=("$r")
  elif ! put GH_APP_ID "$r" < <(printf '%s' "$app_id"); then
    echo "$r: failed: GH_APP_ID ($why); the key was not sent"; missed+=("$r")
  elif ! put GH_APP_PRIVATE_KEY "$r" <"$pem"; then
    echo "$r: failed: GH_APP_PRIVATE_KEY ($why)"; missed+=("$r")
  else
    echo "$r: set GH_APP_ID and GH_APP_PRIVATE_KEY"; done_+=("$r")
  fi
done
verb=$([[ "$apply" == yes ]] && echo "set" || echo "would set")
echo "$verb: ${#done_[@]} of ${#repos[@]}${done_[*]:+ (${done_[*]})}"
if ((${#missed[@]})); then echo "not done: ${missed[*]}: fix and run it again"; exit 1; fi
[[ "$apply" == yes ]] || echo "Run it again with --apply to write."
