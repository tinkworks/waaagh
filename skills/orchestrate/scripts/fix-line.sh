#!/usr/bin/env bash
# The lines "Fixes-PR: OWNER/REPO#N" and "Reverts: OWNER/REPO#N", which name the merged pull request
# that a pull request or an issue fixes or reverts (#850). Their form is specified in _fix_line.sh.
#
# Usage: fix-line.sh format fixes|reverts OWNER/REPO#N...
#        fix-line.sh parse [FILE]
#   format    prints the line for each pull request, to put in a body.
#   parse     prints "fixes OWNER/REPO#N" or "reverts OWNER/REPO#N" for each line in the text in FILE
#             (default stdin). The line GitHub's Revert button writes counts as a revert.
# Exit: 0 ok | 2 usage, or not a pull request
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_decision_line.sh
source "$here/_decision_line.sh"
# shellcheck source=_fix_line.sh
source "$here/_fix_line.sh"

usage() { orch_usage >&2; exit 2; }
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
case "$cmd" in
  format) (($# >= 2)) || usage
    fix_lines "$@" ;;
  parse) (($# <= 1)) && [[ "${1:-}" != -* ]] || usage
    jq -Rrs "$ORCH_FIX_JQ"'fix_refs[] | "\(.kind) \(.ref)"' ${1+"$1"} ;;
  -h | --help) orch_usage ;;
  *) usage ;;
esac
