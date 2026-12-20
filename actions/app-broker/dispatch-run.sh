#!/usr/bin/env bash
# The call of op=dispatch (#659, #673), after dispatch-check.sh allowed it. It starts WORKFLOW on
# the branch REF and then checks which commit the started run has:
#   1. the branch head is read again and must still be CHECKED_SHA, the commit that was compared;
#   2. the call names the branch as refs/heads/REF, never the bare name, which could also be a tag
#      of the same name that carries a changed workflow;
#   3. the run that appears (the newest workflow_dispatch run of WORKFLOW on REF whose id is higher
#      than any before the call; no clock is compared) must have head_sha CHECKED_SHA: if not, it is
#      cancelled and the step fails. A run that does not appear in time fails the step too, since
#      nothing then says what it runs. Limit: a run that somebody else starts on the same workflow
#      and ref in that minute can be taken for the broker's.
# Environment: GH_TOKEN (the App's), READ_TOKEN, GH_REPO, WORKFLOW, REF, CHECKED_SHA, DEFAULT_BRANCH; optional
# ATTEMPTS (default 12) and SLEEP (default `sleep 5`) for the wait. Exit: 0 started and confirmed, 1 not.
set -euo pipefail

fail() { echo "::error::$1"; exit 1; }
[[ "$WORKFLOW" =~ ^[A-Za-z0-9._-]+\.ya?ml$ && "$WORKFLOW" != *..* ]] || fail "not a workflow file name: nothing done"
[[ "$REF" == "$DEFAULT_BRANCH" || ( "$REF" =~ ^work/[A-Za-z0-9._/-]+$ && "$REF" != *..* && "$REF" != */ ) ]] || fail "not a branch the broker dispatches on: nothing done"
[[ "$CHECKED_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "no checked commit: nothing done"

now=$(GH_TOKEN="$READ_TOKEN" gh api "repos/$GH_REPO/branches/$REF" --jq .commit.sha) || fail "cannot re-read $REF: nothing done"
[[ "$now" == "$CHECKED_SHA" ]] || fail "$REF moved since $WORKFLOW was checked: nothing done"

runs_url="repos/$GH_REPO/actions/workflows/$WORKFLOW/runs?event=workflow_dispatch&branch=$REF&per_page=10"
before=$(gh api "$runs_url" --jq '[.workflow_runs[].id] | max // 0') || fail "cannot list the runs of $WORKFLOW: nothing done"
[[ "$before" =~ ^[0-9]+$ ]] || fail "cannot read the runs of $WORKFLOW: nothing done"
gh api -X POST "repos/$GH_REPO/actions/workflows/$WORKFLOW/dispatches" -f ref="refs/heads/$REF" >/dev/null
echo "dispatched $WORKFLOW on $REF"

for ((i = 0; i < ${ATTEMPTS:-12}; i++)); do
  run=$(gh api "$runs_url" 2>/dev/null |
    jq -r --argjson b "$before" '[.workflow_runs[] | select(.id > $b)] | sort_by(.id) | last | select(. != null) | "\(.id) \(.head_sha)"' 2>/dev/null || true)
  if [[ "$run" =~ ^([0-9]+)\ ([0-9a-f]{40})$ ]]; then
    id=${BASH_REMATCH[1]}
    if [[ "${BASH_REMATCH[2]}" == "$CHECKED_SHA" ]]; then
      echo "run $id is on the checked commit"
      exit 0
    fi
    gh api -X POST "repos/$GH_REPO/actions/runs/$id/cancel" >/dev/null || true
    fail "run $id of $WORKFLOW on $REF is not on the checked commit (it runs ${BASH_REMATCH[2]}): cancelled"
  fi
  # shellcheck disable=SC2086 # a command and its argument
  ${SLEEP:-sleep 5}
done
fail "$WORKFLOW was started on $REF but no run appeared to confirm its commit: check the run by hand"
