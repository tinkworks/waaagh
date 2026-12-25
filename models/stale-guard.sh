#!/usr/bin/env bash
# Fail when a script a model covers changed and its model did not (#487).
# Usage: stale-guard.sh --base REF --head REF [--body-file FILE] [--root DIR] [--coverage FILE]
#   Lists `git diff --name-only BASE...HEAD`. For each script in models/coverage.tsv that is in
#   the list while nothing under its model directory is, prints one line naming the script and the
#   model and fails, unless the PR body has a line `model-unaffected: <reason>` (after optional
#   whitespace or a `- `/`* ` bullet; the key is case-sensitive) with a reason that is not empty
#   and not the placeholder `<reason>` (the escape: the change does not touch what the model
#   models). The model directory counts as changed only for a path that starts with `dir/`.
#   A line `invariant-changed: yes` (the review header of roles/review.md, #496; the first such line
#   counts) needs more, whichever files changed: a `## Changed invariants` section with at least one
#   entry `- `<model file>` `<Invariant>`: <what it says>`, where each named file changed in the
#   range and is under a model directory of the map. `model-unaffected:` does not excuse it. The
#   body may be a reviewer's findings file: the format is the one review-ledger.sh checks.
#   --body-file FILE  the PR body (default: the env PR_BODY, else empty)
#   --root DIR        the git repository (default: the one this script is in)
#   --coverage FILE   the map (default: models/coverage.tsv under the root)
# Exit: 0 fine | 1 stale, or a changed invariant without its model | 2 usage error
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
base="" head="" body_file="" coverage=""
while (($#)); do
  case "$1" in
    --base) base=${2:-}; shift 2 ;;
    --head) head=${2:-}; shift 2 ;;
    --body-file) body_file=${2:-}; shift 2 ;;
    --root) root=${2:-}; shift 2 ;;
    --coverage) coverage=${2:-}; shift 2 ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "stale-guard.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$base" && -n "$head" ]] || { echo "stale-guard.sh: --base and --head are required" >&2; exit 2; }
[[ -n "$coverage" ]] || coverage=$root/models/coverage.tsv
[[ -r "$coverage" ]] || { echo "stale-guard.sh: no coverage map at $coverage" >&2; exit 2; }
if [[ -n "$body_file" ]]; then
  [[ -r "$body_file" ]] || { echo "stale-guard.sh: cannot read $body_file" >&2; exit 2; }
  body=$(cat "$body_file")
else
  body=${PR_BODY:-}
fi
clean=$(tr -d '\r' <<<"$body")
changed=$(git -C "$root" diff --name-only "$base...$head") || { echo "stale-guard.sh: git diff $base...$head failed" >&2; exit 2; }

# invariant-changed: yes. The same rules as changed_invariants in review-ledger.sh, printing only
# the model file of each entry; nothing when the line is missing or says no.
named=$(awk '
  { line = tolower($0) }
  line ~ /^[[:space:]]*(```|~~~)/ { fenced = !fenced; next }
  fenced { next }
  decl == "" && line ~ /^[[:space:]*-]*invariant-changed:/ {
    decl = line; sub(/.*invariant-changed:[[:space:]]*/, "", decl); sub(/[^a-z].*/, "", decl); next
  }
  line ~ /^(#+[[:space:]]+changed invariants|(\*\*)?changed invariants(:\*\*|\*\*:|:))[[:space:]]*$/ { insec = 1; next }
  /^#+[[:space:]]/ || /^[^-*[:space:]].*:[[:space:]]*$/ || /^\*\*.*(:\*\*|\*\*:)[[:space:]]*$/ { insec = 0; next }
  insec && /^[[:space:]]*[-*][[:space:]]+`?[^[:space:]`<>]+\/[^[:space:]`<>]+`?[[:space:]]+`?[A-Za-z_][A-Za-z0-9_]*`?:[[:space:]]*[^[:space:]<]/ {
    f = $0; sub(/^[[:space:]]*[-*][[:space:]]+`?/, "", f); sub(/[`[:space:]].*/, "", f); file[++n] = f
  }
  END { if (decl == "yes") { print "yes"; for (i = 1; i <= n; i++) print file[i] } }' <<<"$clean")
if [[ "$named" == yes ]]; then
  # shellcheck disable=SC2016 # the backticks are Markdown, not expansions
  echo 'stale-guard: invariant-changed: yes, but no invariant is listed; add a "## Changed invariants" section with "- `<model file>` `<Invariant>`: <what it says>"' >&2
  exit 1
elif [[ -n "$named" ]]; then
  bad=0
  while IFS= read -r f; do
    if ! F="$f" awk -F'\t' '!/^#/ && $1 != "" { d = $1; sub(/\/$/, "", d); if (index(ENVIRON["F"], d "/") == 1) found = 1 } END { exit !found }' "$coverage"; then
      echo "invariant-changed: $f is not under a model directory of the coverage map"; bad=1
    elif ! grep -Fxq -- "$f" <<<"$changed"; then
      echo "invariant-changed: $f holds a changed invariant, but did not change"; bad=1
    fi
  done < <(tail -n +2 <<<"$named")
  if ((bad)); then
    echo "stale-guard: a changed invariant needs its covering model updated in the same PR (model-unaffected: does not excuse it)" >&2
    exit 1
  fi
fi

stale=()
while IFS=$'\t' read -r model script _; do
  [[ -z "${model:-}" || "$model" == \#* || -z "${script:-}" ]] && continue
  model=${model%/}
  grep -Fxq -- "$script" <<<"$changed" || continue
  if ! M="$model" awk 'index($0, ENVIRON["M"] "/") == 1 { found = 1 } END { exit !found }' <<<"$changed"; then
    stale+=("$script changed, $model/ did not")
  fi
done <"$coverage"
((${#stale[@]})) || exit 0

# The escape: a line `model-unaffected: <reason>`, optionally after leading whitespace or a list
# bullet (`- ` or `* `); the key is case-sensitive. The reason must not be empty or the literal
# placeholder `<reason>`.
marker='^[[:space:]]*([-*][[:space:]]+)?model-unaffected:'
reason=""
while IFS= read -r line; do
  r=$(sed -E "s/${marker}[[:space:]]*//; s/[[:space:]]+$//" <<<"$line")
  [[ -n "$r" && "$r" != "<reason>" ]] && { reason=$r; break; }
done < <(grep -E "$marker" <<<"$clean" || true)
if [[ -n "$reason" ]]; then
  for s in "${stale[@]}"; do echo "stale-guard: $s; allowed by model-unaffected: $reason"; done
  exit 0
fi
for s in "${stale[@]}"; do echo "stale-model: $s"; done
if grep -Eq "$marker" <<<"$clean"; then
  echo "stale-guard: the model-unaffected: line has no reason (or only <reason>); say why the model is unaffected" >&2
else
  echo "stale-guard: update the model, or add a line 'model-unaffected: <reason>' to the PR body" >&2
fi
exit 1
