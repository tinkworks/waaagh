#!/usr/bin/env bash
# How coverage.yml splits the suites into shards (#112, tinkworks/rust-build#325).
#
# Usage: dev/coverage-plan.sh [--target SECONDS] [--max N] [--timings FILE]...
# Prints, and appends to $GITHUB_OUTPUT:
#   matrix=JSON   the shards: {"include":[{"shard":K,"suites":"a.bats b.bats"}]}
# Every run measures every suite and judges every floor. A run on only the suites that reach a
# changed script is not sound: a change can lower a script it calls (a.sh stops calling `helper.sh
# deep`, the lines only that call reached go unhit), and that script is not in the change, so no
# partial run would judge it, and main would go red for the pull request that was green.
# --target: seconds of bashcov per shard (default 120), --max: shards at most (default 24).
# Needs: jq (dev/shard.sh). Exit: 0 | 2 usage
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

target=120 max=24 timings=()
while (($#)); do
  case "$1" in
    --target) target=${2:?--target needs seconds}; shift 2 ;;
    --max) max=${2:?--max needs a number}; shift 2 ;;
    --timings) [[ -f "${2:-}" ]] || { echo "dev/coverage-plan.sh: --timings needs an existing file" >&2; exit 2; }
      timings+=(--timings "$2"); shift 2 ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "dev/coverage-plan.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

matrix=$(dev/shard.sh plan "$target" --max "$max" ${timings[@]+"${timings[@]}"} 2>/dev/null)
echo "dev/coverage-plan.sh: $(jq '.include | length' <<<"$matrix") shard(s) of about ${target}s" >&2
out=$(printf 'matrix=%s\n' "$matrix")
echo "$out"
[[ -z "${GITHUB_OUTPUT:-}" ]] || echo "$out" >>"$GITHUB_OUTPUT"
