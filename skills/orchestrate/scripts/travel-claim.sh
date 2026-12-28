#!/usr/bin/env bash
# A traveling-mode worker's claim on the issue or pull request whose label started it (#904,
# traveling-mode.md "One start per label").
#
# Usage: travel-claim.sh take --label LABEL --item N --repo OWNER/REPO
#        travel-claim.sh done --label LABEL --item N --repo OWNER/REPO
#   take   run it before any other work. It takes LABEL off item N; GitHub removes a label once, so
#          of two workers started for one label only one gets it, and the other finds it gone (404).
#          Then it puts the mark on: a label no trigger filters on, which says that a worker is running:
#            cloud-dispatch  cloud-dispatched (there since the dispatch; stays until the PR merges)
#            cloud-repair    cloud-repairing
#            cloud-review    cloud-reviewing
#            cloud-triage    cloud-triaging
#          LABEL goes first, so that no label added after it, the mark included, starts another worker.
#          On a pull request cloud-tick goes too, so that the mark does not start the orchestrator.
#          For cloud-repair it then posts this repair's own REPAIR-START comment on the pull request
#          (repair-writer.sh mark): the session that opened it, and an earlier repair, can still wake on
#          its events, and their briefs stop at that comment before a push. If it can't be posted the claim
#          stands, and the line says which command must succeed before the worker pushes.
#          Prints "claimed ...", with a note when the mark could not be added (the claim stands:
#          travel-cycle.sh's journal keeps the item from a second worker for an hour, a PR while its head stays).
#   done   take the mark off, as the worker's last step. Not for cloud-dispatch. After a review or a repair
#          it then adds cloud-tick: a verdict is a commit status and a comment, and neither starts a routine,
#          so what follows (a merge, a repair, the next review) waited for another event or the hourly run.
#          Not on a pull request that is closed by now: a pass can merge once the verdict is posted.
# Exit: 0 claimed, or done | 4 another worker has it: stop, change nothing | 5 GitHub did not answer,
#   so nobody knows: stop (travel-cycle.sh frees a label left idle for --stale-hours) | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority high

op=${1:-}
case "$op" in take | done) shift ;; -h | --help) orch_usage; exit 0 ;; *) orch_usage >&2; exit 2 ;; esac
label="" item="" repo=""
while (($#)); do
  case "$1" in
    --label) label=${2:-}; shift 2 ;;
    --item) item=${2:-}; shift 2 ;;
    --repo) repo=${2:-}; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "travel-claim.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$label" in
  cloud-dispatch) mark=cloud-dispatched ;;
  cloud-repair) mark=cloud-repairing ;;
  cloud-review) mark=cloud-reviewing ;;
  cloud-triage) mark=cloud-triaging ;;
  *) echo "travel-claim.sh: --label must be cloud-dispatch, cloud-repair, cloud-review or cloud-triage" >&2; exit 2 ;;
esac
[[ "$item" =~ ^[0-9]+$ && "$repo" == */* ]] || { echo "travel-claim.sh: --item N and --repo OWNER/REPO are required" >&2; exit 2; }
[[ "$op $label" != "done cloud-dispatch" ]] || { echo "travel-claim.sh: cloud-dispatched stays until the PR merges" >&2; exit 2; }

labels="repos/$repo/issues/$item/labels"
# drop LABEL: 0 it was there and is gone | 4 it was not there | 5 no answer, twice. After a first call with
# no answer a 404 may be that call's own work: it still counts as 4, so at worst nobody works.
drop() {
  local err _
  for _ in 1 2; do
    if err=$(gh api -X DELETE "$labels/$1" 2>&1 >/dev/null); then return 0; fi
    [[ "$err" != *"HTTP 404"* ]] || return 4
  done
  echo "travel-claim.sh: $err" >&2
  return 5
}
add() { gh api -X POST "$labels" -f "labels[]=$1" >/dev/null 2>&1; }

rc=0
if [[ "$op" == "done" ]]; then
  drop "$mark" || rc=$?
  ((rc != 5)) || { echo "$mark could not be taken off #$item: travel-cycle.sh removes it once it is idle"; exit 5; }
  said="done #$item"
  case "$label" in cloud-repair | cloud-review)
    # Off first, so that the add is a new labeled event even where CI has just ticked. The mark is gone by
    # now: a pass starts no review or repair beside a worker it still sees.
    if [[ "$(gh api "repos/$repo/pulls/$item" --jq .state 2>/dev/null)" != closed ]]; then
      drop cloud-tick 2>/dev/null || true
      add cloud-tick || add cloud-tick || said+=" (cloud-tick could not be added: the next pass has it)"
    fi ;;
  esac
  echo "$said"
  exit 0
fi
drop "$label" || rc=$?
case "$rc" in
  0) ;;
  4) echo "not claimed #$item: $label is gone, another worker has it. Stop here."; exit 4 ;;
  *) echo "not claimed #$item: GitHub did not answer. Stop here."; exit 5 ;;
esac
case "$label" in cloud-repair | cloud-review) drop cloud-tick 2>/dev/null || true ;; esac
said="claimed #$item"
add "$mark" || add "$mark" || said+=" ($mark could not be added)"
if [[ "$label" == cloud-repair ]]; then
  session="cloud-repair-$(orch_now)"   # one claim, one marker: the label can be claimed once
  if "$here/repair-writer.sh" mark --repo "$repo" --pr "$item" --session "$session" >/dev/null; then
    said+="; the comment REPAIR-START session $session is yours"
  else said+="; REPAIR-START is not posted, push nothing until this succeeds: $here/repair-writer.sh mark --repo $repo --pr $item --session $session"; fi
fi
echo "$said"
