#!/usr/bin/env bash
# Scan a text with erk before it leaves the host, and hold it when erk finds a secret (#759).
# relay.sh send and cloud-dispatch.sh brief and payload do this themselves; use check for a text you
# send with a tool of your own, such as a Hive worker's brief (hive_launch_session's goal; the hook
# outgoing-hook.sh denies that call when erk finds something, but holds no redacted text).
#
# Usage: outgoing.sh <command> [--repo OWNER/REPO] [options]
#   check --what LABEL [--file FILE]
#             scan FILE (default stdin). Clean: prints the text, to send as it is. A finding: prints
#             nothing on stdout, keeps the redacted text and says on stderr where each finding is
#             and what kind, never the secret (exit 11)
#   list      one line per held text not yet released: id, findings, what it is
#   show --id ID      what it is, the findings and the redacted text, for the owner to judge
#   release --id ID   after the owner agrees: marks it released and prints the redacted text, the
#             only form that may be sent. The original is not kept
# State: <state dir>/held/hN.what, hN.report, hN.txt (redacted), hN.released
# Env: ORCHESTRATE_ERK (the erk binary, default erk on PATH), ORCHESTRATE_STATE_DIR
# Exit: 0 ok | 2 usage | 3 nothing is held under that id | 11 held | 12 could not be scanned (no erk,
#       or it failed): do not send it
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_outgoing.sh
source "$here/_outgoing.sh"
orch_gh_priority normal

usage() { orch_usage >&2; exit 2; }
cmd=${1:-}
case "$cmd" in
  check | list | show | release) shift ;;
  -h | --help) orch_usage; exit 0 ;;
  *) usage ;;
esac
repo="" what="" file=- id=""
while (($#)); do
  case "$1" in --repo | --what | --file | --id) (($# >= 2)) || usage ;; esac
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --what) what=$2; shift 2 ;;
    --file) file=$2; shift 2 ;;
    --id) id=$2; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "outgoing.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$cmd" in
  check) [[ -n "$what" && "$what" != *$'\n'* ]] || usage
    [[ "$file" == - || ( -r "$file" && ! -d "$file" ) ]] || { echo "outgoing.sh: cannot read $file" >&2; exit 2; } ;;
  show | release) [[ "$id" =~ ^h[0-9]+$ ]] || usage ;;
esac
repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
held=$state/held
if [[ -n "$id" && ! ( -f "$held/$id.what" && -f "$held/$id.txt" ) ]]; then echo "outgoing.sh: nothing is held as $id" >&2; exit 3; fi

case "$cmd" in
  check)
    if [[ "$file" == - ]]; then text=$(cat); else text=$(cat "$file"); fi
    outgoing_gate "$state" "$what" "$text" || exit $?
    printf '%s\n' "$text" ;;
  list)
    n=0
    for f in "$held"/h*.what; do
      if [[ ! -f "$f" || -e "${f%.what}.released" ]]; then continue; fi
      n=$((n + 1)) i=${f##*/}
      printf '%s\t%s\t%s\n' "${i%.what}" "$(paste -sd, - <"${f%.what}.report")" "$(<"$f")"
    done
    ((n)) || echo "nothing is held" ;;
  show)
    printf '%s: %s\n%s\n\n' "$id" "$(<"$held/$id.what")" "$(<"$held/$id.report")"
    cat "$held/$id.txt" ;;
  release)
    : >"$held/$id.released"
    cat "$held/$id.txt" ;;
esac
