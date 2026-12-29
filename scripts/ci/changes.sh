#!/usr/bin/env bash
# Which parts of CI a change needs, decided inside each job as its first step (not in a separate
# `changes` job: `needs:` would put a whole job in front of `test`, the critical path). A job that
# skips its steps still reports success, so required checks stay green.
#
#   EVENT=pull_request scripts/ci/changes.sh   # PR checkout (fetch-depth: 2): diffs HEAD^1..HEAD
#   scripts/ci/changes.sh --stdin < paths      # classify a list of paths (tests, prepush.sh)
#
# Prints and appends to $GITHUB_OUTPUT:
#   rust=true|false     the Rust jobs' steps (ci.yml's `check`)
#   scripts=true|false  the plugin's suites (test.yml's `scripts`)
#   tla=true|false      tlala on the TLA+ safety configs (docs/verification.md)
#   loom=true|false     the loom model tests
#   kani=<crates>       the crates whose Kani harnesses to run (space-separated; empty: none)
# All five come from ci-verdict.toml, through scripts/ci/verdict.sh: `ci-verdict plan` for the first
# four, `ci-verdict kani` for the last (a pull request and the merge queue run none, a push the crates
# its last commit changed, a dispatch every crate with harnesses; no workflow runs it yet). A pull
# request runs what its files need, anything else (push to main, merge queue, dispatch) everything,
# and so does a file no rule covers. Fails safe: if the plan can't be made (no binary, no download, a
# bad config, no base commit), everything runs, with a warning.
set -euo pipefail
cd "$(dirname "$0")/../.."

checks=(rust scripts tla loom)
# Outside target/, which the Rust jobs' cache saves.
export PINNED_DIR=${PINNED_DIR:-${RUNNER_TEMP:+$RUNNER_TEMP/tools}}

# The plan's lines, one per check in order, or every check true when ci-verdict can't answer. Its
# own GITHUB_OUTPUT is off: this script writes the answer once, kani included.
plan() {
  local out want="" c args=()
  for c in "${checks[@]}"; do
    args+=(--check "$c")
    want+="$c=(true|false)"$'\n'
  done
  if out=$(GITHUB_OUTPUT='' scripts/ci/verdict.sh plan "$@" "${args[@]}") && [[ "$out"$'\n' =~ ^${want}$ ]]; then
    echo "$out"
  else
    echo "::warning title=plan failed::ci-verdict couldn't plan this change, so every check runs" >&2
    for c in "${checks[@]}"; do echo "$c=true"; done
  fi
}

# The crates with Kani harnesses that ci-verdict names for these arguments, space-separated. When it
# can't say, every crate it knows of: running more is safe.
kani() {
  local out
  if out=$(GITHUB_OUTPUT='' scripts/ci/verdict.sh kani "$@" 2>/dev/null) && [[ "$out" =~ ^kani=([^$'\n']*)$ ]]; then
    echo "${BASH_REMATCH[1]}"
  elif out=$(GITHUB_OUTPUT='' scripts/ci/verdict.sh kani --all 2>/dev/null) && [[ "$out" =~ ^kani=([^$'\n']*)$ ]]; then
    echo "::warning title=kani failed::ci-verdict couldn't name the Kani crates, so every one runs" >&2
    echo "${BASH_REMATCH[1]}"
  else
    echo "::warning title=kani failed::ci-verdict couldn't name the Kani crates" >&2
  fi
}

if [[ "${1:-}" == --stdin ]]; then
  paths=$(grep -v '^$' || true)
  # No paths, nothing to plan (scripts/prepush.sh with nothing changed). In CI an empty change runs
  # everything: ci-verdict decides that.
  if [[ -z "$paths" ]]; then
    printf '%s=false\n' "${checks[@]}"
    echo kani=
    exit
  fi
  printf '%s\nkani=%s\n' "$(plan --paths - <<<"$paths")" "$(kani --paths - <<<"$paths")"
  exit
fi

case "${EVENT:-}" in
  push)
    # A new repository's first commit has no parent: everything in it is new.
    if git rev-parse -q --verify HEAD^1 >/dev/null; then
      crates=$(kani --base HEAD^1 --event push)
    else
      crates=$(git ls-files | kani --paths -)
    fi
    ;;
  *_dispatch) crates=$(kani --all) ;;
  *) crates= ;;
esac
out=$(printf '%s\nkani=%s\n' "$(plan)" "$crates")
echo "$out"
[[ -z "${GITHUB_OUTPUT:-}" ]] || echo "$out" >>"$GITHUB_OUTPUT"
