#!/usr/bin/env bash
# SessionStart hook (#701, #704): tell the session how to write a Bash command lane-safety.sh can
# read, before a refusal costs it a turn or asks the owner. Lanes get the same from
# roles/_common.md; a session started by hand got it only from the first refusal.
#
# Usage: lane-safety-hint.sh        (the hook; prints the advice, reads nothing)
# Prints nothing with WAAAGH_LANE_SAFETY=off or without jq (the guard judges nothing then).
# The spellings it advises, and the ones it warns about, are judged by the real guard in
# lane-safety-hint.bats: when the guard learns to read one, the suite fails and the line goes.
# Exit: always 0 as a hook; 2 an unknown argument.
set -uo pipefail
case "${1:-}" in
  -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
  "") ;;
  *) echo "lane-safety-hint.sh: unknown argument: $1" >&2; exit 2 ;;
esac
[[ "${WAAAGH_LANE_SAFETY:-on}" != off ]] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
cat <<'HINT'
waaagh: a hook reads each Bash command before it runs and refuses what it cannot read. To pass the first time:
- After a `cd`, write and delete by absolute path: `cd /abs/dir; make > /abs/dir/out.txt`, not `cd $D; make > out.txt`.
- Delete literal paths, one per word: `rm -r /abs/a /abs/b`, not `for n in a b; do rm -r /abs/$n; done`.
- Record a process's PID when you start it and `kill` that number, never pkill or a `ps`/`pgrep`/`lsof` search.
- Put a long or looping command in a script file, and run the file by its absolute path.
HINT
