#!/usr/bin/env bash
# What coverage.yml runs for a change, and how it splits (#112, tinkworks/rust-build#325).
#
# Usage: dev/coverage-plan.sh [--rev REV] [--target SECONDS] [--max N] [--timings FILE]...
# Prints, and appends to $GITHUB_OUTPUT:
#   partial=true|false   true: run only the suites that reach the scripts the change touches, and judge
#                        only those scripts; false: run every suite and judge every floor
#   changed=A B ...      the changed scripts (partial only), repo-relative, space-separated
#   matrix=JSON          the first stage's shards: {"include":[{"shard":K,"suites":"a.bats b.bats"}]}
#   full=JSON            the shards of the whole run, the second stage when a partial run is not enough
# Why a partial run is sound. A script's coverage is the lines hit by every suite that runs it, so
# the lines a subset of the suites hits are a lower bound on the whole run's. A subset that holds a
# script's floor proves the whole run does; a subset below it proves nothing, and coverage.yml then
# runs every suite. A run is never partial when something other than a covered script changed: a suite,
# a helper or a fixture can lower the coverage of a script it is not named by, and only a whole run
# sees that. Nor when a changed script no suite names, or the suites that name them weigh more than
# half of the whole run (the second stage would then cost more than it saves).
# --rev REV: the base of the change (a pull request: HEAD^1, of its merge commit); none: a push to
# main or a dispatch, which is always whole. --target: seconds of bashcov per shard (default 180), --max: shards at most (default 16).
# Needs: git, jq. Exit: 0 | 2 usage
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

rev="" target=150 max=16 timings=()
while (($#)); do
  case "$1" in
    --rev) rev=${2:?--rev needs a revision}; shift 2 ;;
    --target) target=${2:?--target needs seconds}; shift 2 ;;
    --max) max=${2:?--max needs a number}; shift 2 ;;
    --timings) [[ -f "${2:-}" ]] || { echo "dev/coverage-plan.sh: --timings needs an existing file" >&2; exit 2; }
      timings+=(--timings "$2"); shift 2 ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "dev/coverage-plan.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

shard() { dev/shard.sh plan "$target" --max "$max" ${timings[@]+"${timings[@]}"} "$@" 2>/dev/null; }
weight() { dev/shard.sh deal 1 ${timings[@]+"${timings[@]}"} "$@" | awk -F'\t' '{ s += $2 } END { print s + 0 }'; }

full=$(shard)
partial=false changed="" matrix=$full why="a whole run"
if [[ -n "$rev" ]]; then
  files=$(git diff --name-only "$rev" HEAD --)
  # Only covered scripts, and prose, can be judged by a partial run.
  other=$(grep -vE '^(skills/orchestrate/scripts/gh-shim/gh|skills/orchestrate/scripts/[^/]*\.sh|bin/[^/]*\.sh)$|\.md$' <<<"$files" || true)
  if [[ -z "$files" ]]; then why="a whole run: no changed file"
  elif [[ -n "$other" ]]; then why="a whole run: $(head -1 <<<"$other") is not a covered script"
  else
    # --changed reads the working tree against the merge base: HEAD is the merge commit, clean.
    picked=$(dev/coverage.sh --changed "$rev" --list 2>/dev/null | grep -E '^(changed|unnamed|suite) ' || true)
    scripts=$(sed -n 's/^changed //p' <<<"$picked")
    unnamed=$(sed -n 's/^unnamed //p' <<<"$picked")
    picked_suites=$(sed -n 's/^suite //p' <<<"$picked")
    if [[ -z "$scripts" ]]; then why="a whole run: only prose changed, so nothing to measure"
    elif [[ -n "$unnamed" ]]; then why="a whole run: no suite names $(head -1 <<<"$unnamed")"
    elif [[ -z "$picked_suites" ]]; then why="a whole run: no suite reaches the changed scripts"
    else
      # shellcheck disable=SC2086 # one word per suite
      mine=$(weight $picked_suites) all=$(weight)
      if ((mine * 2 > all)); then why="a whole run: the suites that reach the change weigh ${mine}s of ${all}s"
      else
        partial=true changed=$(tr '\n' ' ' <<<"$scripts" | sed 's/ $//')
        # shellcheck disable=SC2086
        matrix=$(shard $picked_suites)
        why="a partial run: $(wc -l <<<"$picked_suites" | tr -d ' ') suite(s), ${mine}s of ${all}s"
      fi
    fi
  fi
fi

echo "dev/coverage-plan.sh: $why" >&2
out=$(printf 'partial=%s\nchanged=%s\nmatrix=%s\nfull=%s\n' "$partial" "$changed" "$matrix" "$full")
echo "$out"
[[ -z "${GITHUB_OUTPUT:-}" ]] || echo "$out" >>"$GITHUB_OUTPUT"
