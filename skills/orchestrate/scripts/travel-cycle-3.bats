#!/usr/bin/env bats
# travel-cycle.bats, part 3 of 3 (split for CI shards, #112; every test keeps its name). Helpers: travel-cycle-common.bash.

load travel-cycle-common

@test "pin: enough dispatchable cloud-ready issues: no route request, and the pass is exactly as before" {
  # 25 cloud-ready, 10 dispatched at --busy 10: 15 left, fewer than 20; at --route-low 15, enough.
  ready_issues 1 25
  unrouted 40 lint-parity
  run cyc --workers 10 --route-low 15
  [ "$status" -eq 0 ]
  [ "$(grep -c 'labels\[\]=cloud-dispatch$' "$FX/calls")" -eq 10 ]
  [ "$(grep -c '^gh ' "$FX/calls")" -eq 21 ]   # the ten dispatches, a mark and a label each, and one request for a sweep
  [[ "$output" != *"route"* ]]
  [[ "$output" == *"pass merged=0 reviews=0 repairs=0 dispatched=10 main=green" ]]
  # The default --route-low is twice --busy: 15 left is low then.
  : >"$FX/calls"
  run cyc --workers 10
  [[ "$output" == *"route-request issue #77 supply=15 batch=40"* ]]
  # A candidate found blocked, or claimed by an open PR, is no supply; one past --busy is not
  # checked, so it counts. 40 cloud-ready at --busy 5: 1..5 blocked, 6..10 dispatched, 31..34
  # claimed: 26 left.
  rm -f "$FX/issues.json"; ready_issues 1 40; unrouted 41
  for n in 1 2 3 4 5; do touch "$FX/blocked-$n"; done
  jq -c '.[0].closingIssuesReferences = [{number: 31}, {number: 32}, {number: 33}, {number: 34}]' <<<'[{"number": 90, "headRefName": "work/90-x", "labels": [], "updatedAt": "2026-11-21T00:00:00Z", "body": "", "isDraft": false}]' >"$FX/prs.json"
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600))
  : >"$FX/calls"
  run cyc --busy 5 --workers 9 --route-low 27
  [[ "$output" == *" dispatched=5 "* ]]
  [[ "$output" == *"route-request issue #77 supply=26 batch=41"* ]]
  [ "$(calls 'open-blockers.sh')" -eq 10 ]   # no blocker check past --busy
  forget_starts
  : >"$FX/calls"; export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600))
  run cyc --busy 5 --workers 9 --route-low 26
  [[ "$output" != *"route"* ]]
}

@test "cloud-dispatched: a merge before the latest dispatch is the last round's and keeps the label" {
  # PR 70 on work/60-auto merged at 23:00; 60 was dispatched again at 00:30 (journal), and its new
  # worker has no PR yet. 64 has no PR on its branch, but an open PR's body says "Part of #64".
  jq -n '[{number: 60, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"},
          {number: 64, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"}]' >"$FX/issues.json"
  echo '[{"number": 70, "merged_at": "2026-11-20T23:00:00Z"}]' >"$FX/closed-60.json"
  echo '[{"event": "labeled", "label": {"name": "cloud-dispatched"}, "created_at": "2026-11-20T20:00:00Z"}]' >"$FX/events-60.json"
  pr 71 "" work/other-branch $'Part of #64\n\nMore to do.'
  ORCHESTRATE_NOW=1795221000 "$SCRIPTS/travel-store.sh" journal --actor cloud-run:0 --action label --detail "item=60 label=cloud-dispatch" --store "$T/store" --repo o/r >/dev/null
  export ORCHESTRATE_NOW=1795222800   # 2026-11-21T01:00:00Z
  run cyc --stale-hours 100
  [ "$status" -eq 0 ]
  [ "$(calls 'issues/60/labels')" -eq 0 ]          # the merge predates the dispatch
  # Stale (idle 25h) still clears it when nothing refers to it; an open PR naming #64 keeps 64's.
  : >"$FX/calls"
  run cyc
  grep -qxF 'gh api -X DELETE repos/o/r/issues/60/labels/cloud-dispatched' "$FX/calls"
  [ "$(calls 'issues/64/labels')" -eq 0 ]
}

@test "a Dependabot PR is never labelled for repair: a conflict asks it to rebase once per head" {
  printf '97\tBLOCK\t%s\tCONFLICTING\t3\tconflict\n98\tBLOCK\t%s\tMERGEABLE\t2\tfail:build\n99\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  pr 97 "" dependabot/npm/a; pr 98 "" dependabot/npm/b; pr 99 "" dependabot/npm/c
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/97/comments -f body=@dependabot rebase' "$FX/calls"
  [ "$(calls 'issues/98/')" -eq 0 ]                # a failing check waits for the host
  [ "$(calls 'issues/99/')" -eq 0 ]
  [ "$(calls 'review-ledger.sh repair')" -eq 0 ]
  # The same head two hours later: not asked again.
  : >"$FX/calls"; export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc
  [ "$(calls 'issues/97/comments')" -eq 0 ]
}

@test "an answered thread needs an App review newer than the answer before the PR merges" {
  # Ship at head H (01:00); then a reviewer's thread, answered by the author at 02:00 with no push.
  # pr-ready.sh --answered-threads shows the row READY with the answer's time in column 7.
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\tanswered:2026-11-21T02:00:00Z\n' "${H40:0:9}" >"$FX/rows"
  jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-5.json"
  app_status "$H40" success; app_status "${H40:0:9}" success
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"
  pr 5
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/5/labels -f labels[]=cloud-review' "$FX/calls"
  [[ "$output" == *"pass merged=0 reviews=1 "* ]]
  # The review routine posts a newer success at the same head: now it merges, and asks no review.
  for s in "$H40" "${H40:0:9}"; do
    jq -n '[{context: "orchestrate/review", state: "success", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-21T03:00:00Z"}]' >"$FX/statuses-$s.json"
  done
  : >"$FX/calls"
  run cyc
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  [ "$(calls 'labels[]=cloud-review')" -eq 0 ]
}

@test "a failure newer than the answer is a fix-first, not another review; an answer with no time asks none" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\tanswered:2026-11-21T02:00:00Z\n6\tSKIP\t%s\tMERGEABLE\t3\thold ready-but-skipped\tREADY answered:2026-11-21T02:00:00Z\n7\tREADY\t%s\tMERGEABLE\t3\t-\tanswered:?\n' \
    "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  printf '6\treview-ship\n' >"$FX/holds"
  for s in "${H40:0:9}" "${B40:0:9}"; do
    jq -n '[{context: "orchestrate/review", state: "failure", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-21T03:00:00Z"}]' >"$FX/statuses-$s.json"
  done
  jq -n --arg s "$C40" '{head: {sha: $s}}' >"$FX/pull-7.json"
  app_status "$C40" success; app_status "${C40:0:9}" success
  printf 'x\t7\tship\t%s\t-\n' "$C40" >"$FX/ledger-7"
  pr 5; pr 6; pr 7
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'labels[]=cloud-review')" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/5/labels -f labels[]=cloud-repair' "$FX/calls"
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
}

@test "no threads repair while a review is running on the PR" {
  printf '90\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\n' "${H40:0:9}" >"$FX/rows"
  pr 90 cloud-review
  jq '.[0].updatedAt = "2026-11-20T23:50:00Z"' "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
  run cyc --stale-hours 999999
  [ "$status" -eq 0 ]
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
}

@test "route: a request whose triage run failed is started again, with issues not asked for yet first" {
  for n in 40 41 42; do unrouted "$n"; done
  run cyc --route-cap 2
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41"* ]]
  unrouted 77 route-request cloud-triage   # the label never came off
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600)); : >"$FX/calls"
  run cyc --route-cap 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=42,40"* ]]
  del=$(grep -nF 'gh api -X DELETE repos/o/r/issues/77/labels/cloud-triage' "$FX/calls" | cut -d: -f1)
  add=$(grep -nF 'gh api -X POST repos/o/r/issues/77/labels -f labels[]=cloud-triage' "$FX/calls" | cut -d: -f1)
  [ "$del" -lt "$add" ]
  # Past --route-again-hours the first ones, still unrouted, are asked for again.
  set_issue 77 '.labels = [{name: "route-request"}]'
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 73 * 3600))
  run cyc --route-cap 2
  [[ "$output" == *"batch=40,41"* ]]
}

@test "route: strangers' issues and claimed ones are never in a request" {
  for n in 40 41 42 43 44 45 46 47 48; do unrouted "$n"; done
  set_issue 48 '.author.login = "github-actions"'   # a user's login, not the App's
  pr 91 "" dependabot/npm/x 'Bumps x. <a href="u">#46</a>'   # an upstream number
  set_issue 40 '.author.login = "stranger"'
  set_issue 41 '.assignees = [{login: "me"}]'
  set_issue 42 '.labels = [{name: "hold"}]'
  set_issue 43 '.labels = [{name: "cloud-dispatched"}]'
  set_issue 44 '.author = null'
  set_issue 47 '.author.login = "app/github-actions"'
  pr 90 "" work/90-x "Part of #45"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=46,47"* ]]
}

@test "route: a request GitHub refuses is not journaled, so the next pass asks again" {
  unrouted 40
  printf '#!/usr/bin/env bash\necho "gh $*" >>"$FX/calls"\nexit 1\n' >"$T/bin/gh"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"the request could not be posted"* ]]
  git -C "$T/store" pull -q --ff-only
  ! grep -q route-request "$T/store/o__r/journal.tsv"
}

@test "an answer the review finds inadequate gets one fix-first repair at the head its threads repair used" {
  pr 5
  printf '5\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\t-\n' "${H40:0:9}" >"$FX/rows"
  run cyc --stale-hours 999999
  [[ "$output" == *"repairs=1 "* ]]
  # The worker replied and pushed nothing; the review then judged the answer: failure.
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\tanswered:2026-11-21T02:00:00Z\n' "${H40:0:9}" >"$FX/rows"
  jq -n '[{context: "orchestrate/review", state: "failure", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-21T03:00:00Z"}]' >"$FX/statuses-${H40:0:9}.json"
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc --stale-hours 999999
  [[ "$output" == *"reviews=0 repairs=1 "* ]]
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc --stale-hours 999999
  [[ "$output" == *"reviews=0 repairs=0 "* ]]
  # Nor does a new thread at that head start another threads repair.
  printf '5\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\t-\n' "${H40:0:9}" >"$FX/rows"
  run cyc --stale-hours 999999
  [[ "$output" == *"repairs=0 "* ]]
}

@test "route: a request whose label GitHub refused is retried after --route-hours, not --route-again-hours" {
  for n in 40 41; do unrouted "$n"; done
  unrouted 77 route-request   # an open request, without the label
  # The comment posts; adding cloud-triage is refused.
  printf '#!/usr/bin/env bash\necho "gh $*" >>"$FX/calls"\ncase "$*" in *"issues/77/labels"*) exit 1 ;; esac\n' >"$T/bin/gh"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"cloud-triage could not be added to #77"* ]]
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41"* ]]
  # Within --route-hours: nothing new. Past it, well inside --route-again-hours: asked again.
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600)); : >"$FX/calls"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41"* ]]
  [ "$(calls 'issues/77/comments')" -eq 1 ]
}

@test "route: a request whose label was added still waits --route-again-hours for the same batch" {
  for n in 40 41; do unrouted "$n"; done
  unrouted 77 route-request
  run cyc
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41"* ]]
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600)); : >"$FX/calls"
  run cyc
  [[ "$output" != *"batch=40,41"* ]]
  [[ "$output" == *"nothing unrouted to route"* ]]
}
