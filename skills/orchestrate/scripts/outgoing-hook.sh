#!/usr/bin/env bash
# PreToolUse hook (#759): what goes to Hive through its MCP tools (a worker's brief, a message, an
# answer, a scheduled task) is scanned with erk before the call is made. No script makes these
# calls, so outgoing.sh check was only a step in a skill, which a session can skip. Wired by
# hooks/hooks.json.
#
# Usage: outgoing-hook.sh < payload.json      (payload: {"tool_name","tool_input"})
# Judges a tool named ...__hive_NAME, whatever its MCP server is called. Passed without a scan: tools
#   that only read (get, list, read, find, search, follow, wait_for, workers, standup, api_info), and
#   the addresses in any call (to, session, after, idempotencyKey, plain words ending in Id or Ids):
#   erk 0.1.0 takes some session IDs for secrets. Every other text in the call is scanned, a parameter
#   this hook has never heard of too, and so are parameter names that are not plain words (a map's
#   keys can be free text). A call with none of these needs no erk.
# A finding, or an erk that is missing or fails, denies the call. The reason names the parameter,
#   line, column and kind, never the secret. Nothing is held: outgoing.sh check does that. A cloud
#   session without erk (ORCHESTRATE_GH_API=rest) is let through with a note on stderr, as in
#   thread-resolve.sh.
# The scans of one call share 45 seconds, less than the hook's timeout in hooks.json: a Claude Code
#   that does not know onFailure lets a call through when its hook times out.
# Env: ORCHESTRATE_ERK (the erk binary, default erk on PATH), ORCHESTRATE_ERK_TIMEOUT (seconds for one
#   erk run, default 20)
# Exit: 0 (allow, or the denial on stdout) | 2 bad usage, or the call could not be judged (no jq, a
#       payload that is not JSON): Claude Code blocks the call
set -euo pipefail
# Claude Code lets the call go ahead on any other failure's exit code.
trap 'rc=$?; ((rc == 0)) || { echo "outgoing-hook.sh: the call was not scanned for secrets, so it is blocked" >&2; exit 2; }' EXIT
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_outgoing.sh
source "$here/_outgoing.sh"

case "${1:-}" in
  -h | --help) orch_usage; exit 0 ;;
  "") ;;
  *) echo "outgoing-hook.sh: unknown argument: $1" >&2; exit 2 ;;
esac

payload=$(cat)
tool=$(jq -er '.tool_name | strings' <<<"$payload")
tool=${tool##*__}
case "$tool" in
  hive_get_* | hive_list_* | hive_read_* | hive_find_* | hive_search_* | hive_follow | hive_wait_for | hive_workers | hive_standup | hive_api_info) exit 0 ;;
  hive_*) ;;
  *) exit 0 ;;
esac

# A plain word, which may be printed as it is and is not scanned. In jq, ^ also matches after a line break.
plain='\A[A-Za-z][A-Za-z_]{0,29}\z'
# One path (a JSON array) per text to scan. An item of a list goes by the name of the list. Only a plain
# word can be the name of an address: "Which project Id" is a question, and its answer is free text.
fields=$(jq -c --arg plain "$plain" '.tool_input // {} | paths(type == "string")
  | select(map(strings) | last // "" | test($plain) and test("\\A(to|session|after|idempotencyKey)\\z|Ids?\\z") | not)' <<<"$payload")
denied="" note="" limit=${ORCHESTRATE_ERK_TIMEOUT:-20}
# scan WHAT TEXT: adds to denied or note. Returns 1 when no other text need be tried: without erk, or
# past a time limit, every text gets the same answer.
scan() {
  local rc=0 said left=$((45 - SECONDS))
  # A limit of 0 stops erk at once, which denies the call.
  ((left > 0)) || left=0
  if [[ ! "$limit" =~ ^[0-9]+$ ]] || ((10#$limit > left)); then ORCHESTRATE_ERK_TIMEOUT=$left; fi
  said=$(outgoing_refuse_cloud "$1 of $tool" "$2" "call it again without the secret" 2>&1) || rc=$?
  if ((rc)); then denied+=${denied:+$'\n'}$said; else note=${said:-$note}; fi
  ((rc != OUTGOING_UNSCANNED))
}

names=$(jq -r --arg plain "$plain" '[.tool_input // {} | .. | objects | keys[] | select(test($plain) | not)] | unique[]' <<<"$payload")
if [[ -n "$names" ]] && ! scan "parameter names" "$names"; then fields=""; fi
while IFS= read -r field; do
  [[ -n "$field" ]] || continue
  text=$(jq -r --argjson p "$field" '.tool_input | getpath($p)' <<<"$payload")
  # A name that is not a plain word could itself hold what must not be printed.
  name=$(jq -r --arg plain "$plain" 'if all(.[]; type == "number" or test($plain)) then map(tostring) | join(".") else "unnamed parameter" end' <<<"$field")
  scan "$name" "$text" || break
done <<<"$fields"

if [[ -n "$denied" ]]; then
  jq -cn --arg r "$denied" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
elif [[ -n "$note" ]]; then
  printf '%s\n' "$note" >&2
fi
