#!/usr/bin/env bash
# Table test for gate.sh, with the pinned ci-verdict (scripts/ci/pinned-binary.sh): want (green|red),
# event, SKIPPABLE, then the jobs' results. No network: only a push asks GitHub for the previous run,
# and that is best effort.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
export CI_VERDICT
CI_VERDICT=$("$here/pinned-binary.sh" tinkworks/ci-verdict)
fail=0
check() {
  local want=$1 event=$2 skippable=$3 needs=$4 got=red out
  out=$(NEEDS=$needs EVENT=$event SKIPPABLE=$skippable WORKFLOW=ci.yml REPO=o/r SHA=0123456789ab RUN_ID=1 GITHUB_STEP_SUMMARY=/dev/null \
    "$here/gate.sh" 2>&1) && got=green
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: $event [$skippable] $needs -> $got, want $want: $out" >&2
    fail=1
  fi
}
ok='{"check":{"result":"success"},"policy":{"result":"success"}}'
check green pull_request "" "$ok"
check green push "" "$ok"
check green merge_group "" "$ok"
check green workflow_dispatch "" "$ok"
# A job it needs failed or was cancelled.
check red pull_request "" '{"check":{"result":"failure"},"policy":{"result":"success"}}'
check red pull_request "" '{"check":{"result":"success"},"policy":{"result":"failure"}}'
check red pull_request "" '{"check":{"result":"cancelled"},"policy":{"result":"success"}}'
check red push "" '{"check":{"result":"success"},"policy":{"result":"cancelled"}}'
check red merge_group "" '{"check":{"result":"failure"},"policy":{"result":"failure"}}'
# One that was skipped, with no leave to be.
check red pull_request "" '{"check":{"result":"success"},"policy":{"result":"skipped"}}'
check red push "" '{"check":{"result":"skipped"},"policy":{"result":"success"}}'
check red merge_group "" '{"check":{"result":"skipped"},"policy":{"result":"skipped"}}'
check red workflow_dispatch "" '{"check":{"result":"skipped"},"policy":{"result":"success"}}'
check red workflow_dispatch "" '{"check":{"result":"skipped"},"policy":{"result":"skipped"}}'
# Leave for one job covers that job only.
check green pull_request "policy" '{"check":{"result":"success"},"policy":{"result":"skipped"}}'
check red pull_request "policy" '{"check":{"result":"skipped"},"policy":{"result":"success"}}'
check red pull_request "check" '{"check":{"result":"skipped"},"policy":{"result":"skipped"}}'
check red pull_request "polic" '{"check":{"result":"success"},"policy":{"result":"skipped"}}'
# Leave to skip is no leave to fail.
check red pull_request "policy" '{"check":{"result":"success"},"policy":{"result":"failure"}}'
# A dispatch that ran no job is red, whatever was left to skip.
check red workflow_dispatch "check policy" '{"check":{"result":"skipped"},"policy":{"result":"skipped"}}'
# Needs that can't be read are red too, never green.
check red pull_request "" 'not json'
[[ $fail == 0 ]] && echo "gate.sh: ok"
exit $fail
