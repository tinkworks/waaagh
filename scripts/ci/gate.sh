#!/usr/bin/env bash
# The verdict of the `ci` job, the one required check: `ci-verdict gate` (red if a job it needs failed
# or was cancelled, or if a dispatch ran no job; on a push, the merges the run covers), plus the one
# rule it leaves out: a job that was skipped is red too, unless SKIPPABLE names it. `gate` has no plan
# to judge a skip against, and none of our jobs has an `if:` that may skip it, so a skipped one means
# a condition went wrong (or a job it needs did not run) and its checks never ran.
#
# Env: NEEDS (toJSON(needs)), EVENT, WORKFLOW, REPO, SHA, RUN_ID, GH_TOKEN, as `ci-verdict gate`
# reads them; SKIPPABLE (job ids, space-separated; default none); CI_VERDICT (the binary; default the
# one on the PATH, which tinkworks/ci-verdict's action puts there).
set -euo pipefail

skipped=$(jq -r --arg ok " ${SKIPPABLE:-} " 'to_entries[] | select(.value.result == "skipped") | .key as $k | select(($ok | contains(" " + $k + " ")) | not) | $k' <<<"$NEEDS")
if [[ -n "$skipped" ]]; then
  # Reported as a failure, so gate's summary and exit say it.
  NEEDS=$(jq -c --arg skipped "$skipped" '($skipped | split("\n")) as $s | with_entries(if .key as $k | $s | index($k) then .value.result = "failure" else . end)' <<<"$NEEDS")
  export NEEDS
  echo "::error title=skipped::$(paste -sd' ' - <<<"$skipped") was skipped, and nothing lets it be"
fi
"${CI_VERDICT:-ci-verdict}" gate
