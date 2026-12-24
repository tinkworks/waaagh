#!/usr/bin/env bash
# The owner's step of #673: put the GitHub App's ID and private key into the `app-broker`
# environment of each repository, where only a run on the default branch can read them.
# The owner runs this in a terminal. An agent never does: it never handles the key, and the script
# refuses when stdin is not a terminal, or inside Claude Code.
#
# Usage: app-broker-key.sh --pem FILE [--app-id ID] [--apply] OWNER/REPO...
#   --pem FILE   the App's private key as GitHub gave it (a .pem file). It is only ever read on a
#                program's stdin: by the checks below (openssl is one) and by `gh secret set`. It is
#                never printed, logged, copied or passed as an argument. Refused before any GitHub
#                call: a file that its group or others can read or write (chmod 600 it: a browser
#                saves it readable), a symbolic link, anything but one unencrypted private key with
#                nothing around it, and a key that is not a valid RSA key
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
# waaagh-bot elsewhere). It cannot tell whether the key is that App's: have the broker do one op
# after the write. It deletes no other copy of the key.
# Output: one line per repository (would set, set, refused, failed), then the totals. `set` means that
# gh exited 0 for both; a failure says which of the two was written and how to finish.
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
    *) [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*/[A-Za-z0-9._-]+$ && "$1" != */. && "$1" != */.. && "$1" != *.git ]] || bad "a repository must be OWNER/REPO"
       repos+=("$1"); shift ;;
  esac
done
[[ -n "$pem" ]] || bad "--pem FILE is required"
((${#repos[@]})) || bad "name at least one OWNER/REPO"
[[ -t 0 && -z "${CLAUDECODE:-}" ]] ||
  bad "the owner runs this in a terminal: stdin is not one, or this is Claude Code"

# Every check reads the file itself, on stdin, and prints nothing of it: the key never enters a
# variable, an argument, a log or another file.
case "$pem" in -*) pem=./$pem ;; esac
[[ ! -L "$pem" ]] || bad "--pem is a symbolic link: name the file itself"
[[ -f "$pem" && -r "$pem" ]] || bad "--pem is not a readable file"
loose=$(find "$pem" -maxdepth 0 \( -perm -g=r -o -perm -g=w -o -perm -o=r -o -perm -o=w \) -exec echo yes \;) ||
  bad "the permissions of --pem cannot be read"
[[ -z "$loose" ]] || bad "--pem is open to its group or to others: run chmod 600 on it first"
(($(wc -c <"$pem") <= 48 * 1024)) || bad "--pem is over 48 KB, GitHub's limit for a secret"
# One unencrypted block and nothing around it: no other line, byte or header.
[[ "$(LC_ALL=C tr -d 'A-Za-z0-9+/= \n-' <"$pem" | wc -c)" -eq 0 ]] && LC_ALL=C awk '
  done { bad = 1 }
  NR == 1 { if ($0 !~ /^-----BEGIN (RSA )?PRIVATE KEY-----$/) bad = 1; end = $0; sub(/BEGIN/, "END", end); next }
  $0 == end { done = 1; next }
  $0 !~ /^[A-Za-z0-9+\/]+=*$/ { bad = 1 }
  END { exit bad || !done }' <"$pem" || bad "--pem is not exactly one unencrypted private key with nothing around it"
command -v openssl >/dev/null || bad "openssl is needed to check --pem"
# Its exit status is not enough: some versions exit 0 for a key whose numbers don't fit together.
[[ "$(openssl rsa -check -noout -passin pass: <"$pem" 2>/dev/null | grep -cx 'RSA key ok')" == 1 ]] ||
  bad "--pem is not a valid RSA private key (a GitHub App's key is RSA): download it again"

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

# put NAME REPO: set one secret from this function's stdin. Its status is gh's own exit status: any
# but 0, a signal included, is a failure. gh's output decides nothing: only an HTTP status in it is
# kept, for the message, before anything else holds it; its debug output is off. GH_BUDGET_ACTIVE
# sends the call straight to gh, not through the pacer.
put() {
  local rc=0
  why=$(set +e
    env -u GH_DEBUG -u DEBUG GH_BUDGET_ACTIVE=1 gh secret set "$1" --env "$BROKER_ENV" -R "$2" 2>&1 >/dev/null |
      grep -aoE 'HTTP [0-9]{3}' | tail -1
    exit "${PIPESTATUS[0]}") || rc=$?
  why="${why:+$why, }gh exit $rc"
  return "$rc"
}

echo "App: ${app%\[bot\]} (ID $app_id); environment: $BROKER_ENV; $([[ "$apply" == yes ]] && echo "writing" || echo "dry run, nothing is written")"
again="app-broker-key.sh --pem FILE --app-id $app_id --apply"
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
    echo "$r: failed: GH_APP_ID ($why): the ID may not be written, and the key was not sent. To finish: $again $r"; missed+=("$r")
  elif ! put GH_APP_PRIVATE_KEY "$r" <"$pem"; then
    echo "$r: failed: GH_APP_PRIVATE_KEY ($why): GH_APP_ID is written ($app_id), the key may not be, so an older key may now stand beside this ID. To finish: $again $r"; missed+=("$r")
  else
    echo "$r: set GH_APP_ID and GH_APP_PRIVATE_KEY"; done_+=("$r")
  fi
done
verb=$([[ "$apply" == yes ]] && echo "set" || echo "would set")
echo "$verb: ${#done_[@]} of ${#repos[@]}${done_[*]:+ (${done_[*]})}"
if ((${#missed[@]})); then echo "not done: ${missed[*]}: fix and run it again"; exit 1; fi
[[ "$apply" == yes ]] || echo "Run it again with --apply to write."
