#!/usr/bin/env bash
# Parse every TLA+ spec under models/ and docs/ with tlala (#840), beside TLC's checks (check-all.sh).
# Usage: parse-all.sh [--root DIR]
#   --root DIR     the repository root (default: the one this script is in)
# Valid TLA+ that tlala doesn't read yet (its exit 4) is reported, not failed: file the construct in
# tinkworks/tlala and link it from the table in models/README.md. Any other exit but 0 fails.
# Env: TLALA  the tlala binary (default: tlala on PATH)
# Exit: 0 every spec parsed or was reported | 1 a spec failed to parse | 2 usage, no tlala or no specs
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
while (($#)); do
  case "$1" in
    --root) root=${2:-}; shift 2 || break ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "parse-all.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$root" && -d "$root/models" ]] || { echo "parse-all.sh: no models/ under $root" >&2; exit 2; }
tlala=${TLALA:-tlala}
command -v "$tlala" >/dev/null 2>&1 || { echo "parse-all.sh: tlala not found (TLALA=$tlala)" >&2; exit 2; }
cd "$root"

dirs=(models)
[[ ! -d docs ]] || dirs+=(docs)
specs=$(find "${dirs[@]}" -name '*.tla' | LC_ALL=C sort)
[[ -n "$specs" ]] || { echo "parse-all.sh: no .tla files under $root" >&2; exit 2; }

ran=0 unread=0 bad=0
while IFS= read -r spec; do
  ran=$((ran + 1)) rc=0
  out=$("$tlala" parse "$spec" 2>&1 </dev/null) || rc=$?
  case $rc in
    0) verdict=ok ;;
    4) verdict=unread unread=$((unread + 1)) ;;
    *) verdict=FAIL bad=$((bad + 1)) ;;
  esac
  printf '%-6s exit %s %s\n' "$verdict" "$rc" "$spec"
  [[ $rc == 0 ]] || printf '%s\n' "$out" | sed 's/^/     | /'
done <<<"$specs"

status=PASS
((bad == 0)) || status=FAIL
printf '%s: %s specs, %s not read by tlala yet, %s failed\n' "$status" "$ran" "$unread" "$bad"
((bad == 0))
