#!/usr/bin/env bash
# PreToolUse hook (#759): what goes to Hive through its MCP tools (a worker's brief, a message, an
# answer, a scheduled task) is scanned with erk before the call is made. No script makes these
# calls, so outgoing.sh check was only a step in a skill, which a session can skip. Wired by
# hooks/hooks.json.
#
# Usage: outgoing-hook.sh < payload.json      (payload: {"tool_name","tool_input"})
# Judges a tool named ...__hive_NAME, whatever its MCP server is called. Passed without a scan: tools
#   that only read (get, list, read, find, search, follow, wait_for, workers, standup, api_info), and
#   the addresses in any call (to, session, after, idempotencyKey, names ending in Id or Ids): erk
#   0.1.0 takes some session IDs for secrets. Every other text in the call is scanned, a parameter
#   this hook has never heard of too; a call with none needs no erk.
# A finding, or an erk that is missing or fails, denies the call. The reason names the parameter,
#   line, column and kind, never the secret. Nothing is held: outgoing.sh check does that. A cloud
#   session without erk (ORCHESTRATE_GH_API=rest) is let through with a note on stderr, as in
#   thread-resolve.sh.
# Env: ORCHESTRATE_ERK (the erk binary, default erk on PATH)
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

# One path (a JSON array) per text to scan. An item of a list goes by the name of the list.
fields=$(jq -c '.tool_input // {} | paths(type == "string")
  | select(map(strings) | last // "" | test("^(to|session|after|idempotencyKey)$|Ids?$") | not)' <<<"$payload")
denied="" note=""
while IFS= read -r field; do
  [[ -n "$field" ]] || continue
  text=$(jq -r --argjson p "$field" '.tool_input | getpath($p)' <<<"$payload")
  # A name that is not a plain parameter name could itself hold what must not be printed.
  name=$(jq -r 'map(tostring) | if all(.[]; test("^[A-Za-z0-9_]{1,30}$")) then join(".") else "unnamed parameter" end' <<<"$field")
  rc=0
  said=$(outgoing_refuse_cloud "$name of $tool" "$text" "call it again without the secret" 2>&1) || rc=$?
  if ((rc)); then denied+=${denied:+$'\n'}$said; else note=${said:-$note}; fi
  # Without erk every text gets the same answer.
  ((rc != OUTGOING_UNSCANNED)) || break
done <<<"$fields"

if [[ -n "$denied" ]]; then
  jq -cn --arg r "$denied" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
elif [[ -n "$note" ]]; then
  printf '%s\n' "$note" >&2
fi
