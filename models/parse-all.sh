#!/usr/bin/env bash
# Parse every TLA+ spec under models/ and docs/ with tlala (#840), those no configuration checks too.
# Usage: parse-all.sh [--root DIR]
#   --root DIR     the repository root (default: the one this script is in)
# Env: TLALA  the tlala binary (default: the pinned one, tlala.sh)
# Exit: 0 every spec parsed | 1 one didn't, also when it is valid TLA+ that tlala doesn't read (its exit 4) |
#   2 usage, no tlala or no specs
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$here/..
while (($#)); do
  case "$1" in
    --root) root=${2:-}; shift 2 || break ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "parse-all.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$root" && -d "$root/models" ]] || { echo "parse-all.sh: no models/ under $root" >&2; exit 2; }
tlala=$("$here/tlala.sh") || { echo "parse-all.sh: no tlala" >&2; exit 2; }
cd "$root"

dirs=(models)
[[ ! -d docs ]] || dirs+=(docs)
specs=$(find "${dirs[@]}" -name '*.tla' | LC_ALL=C sort)
[[ -n "$specs" ]] || { echo "parse-all.sh: no .tla files under $root" >&2; exit 2; }

ran=0 bad=0
while IFS= read -r spec; do
  ran=$((ran + 1)) rc=0
  out=$("$tlala" parse "$spec" 2>&1 </dev/null) || rc=$?
  verdict=ok
  ((rc == 0)) || { verdict=FAIL; bad=$((bad + 1)); }
  printf '%-4s exit %s %s\n' "$verdict" "$rc" "$spec"
  [[ $rc == 0 ]] || printf '%s\n' "$out" | sed 's/^/     | /'
done <<<"$specs"

status=PASS
((bad == 0)) || status=FAIL
printf '%s: %s specs, %s failed\n' "$status" "$ran" "$bad"
((bad == 0))
