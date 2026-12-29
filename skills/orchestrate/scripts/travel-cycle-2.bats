#!/usr/bin/env bats
# travel-cycle.bats, part 2 of 3 (split for CI shards, #112; every test keeps its name). Helpers: travel-cycle-common.bash.

load travel-cycle-common

@test "cloud-dispatched: a merged Part-of PR clears it, an open PR keeps it, a stale one with no PR is cleared" {
  # 60: its work/60-auto PR merged ("Part of #60"), the issue still open. 61: its PR is open.
  # 62: no PR and idle past --stale-hours. 63: no PR, updated within the hour.
  jq -n '[{number: 60, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-21T00:00:00Z"},
          {number: 61, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"},
          {number: 62, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"},
          {number: 63, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-21T00:00:00Z"}]' >"$FX/issues.json"
  echo '[{"number": 70, "merged_at": "2026-11-20T23:00:00Z"}]' >"$FX/closed-60.json"
  # No dispatch of 60 in the journal: its label's timeline event dates the dispatch, before the merge.
  echo '[{"event": "labeled", "label": {"name": "cloud-dispatched"}, "created_at": "2026-11-20T20:00:00Z"}]' >"$FX/events-60.json"
  echo '[{"number": 72, "merged_at": null}]' >"$FX/closed-62.json"   # closed unmerged: no PR left
  pr 71 "" work/61-auto
  export ORCHESTRATE_NOW=1795222800   # 2026-11-21T01:00:00Z
  run cyc --workers 4
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X DELETE repos/o/r/issues/60/labels/cloud-dispatched' "$FX/calls"
  [[ "$output" == *"cloud-dispatched on #60: PR #70 merged, removed"* ]]
  [ "$(calls 'issues/61/labels')" -eq 0 ]          # its PR is open
  grep -qxF 'gh api -X DELETE repos/o/r/issues/62/labels/cloud-dispatched' "$FX/calls"
  [[ "$output" == *"stale cloud-dispatched on #62"* ]]
  [ "$(calls 'issues/63/labels')" -eq 0 ]          # no PR yet, but not stale
  [ "$(calls 'labels/cloud-ready')" -eq 0 ]        # cloud-ready is kept
  # Both cleared issues are candidates again in the same pass.
  grep -qxF 'gh api -X POST repos/o/r/issues/60/labels -f labels[]=cloud-dispatch' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/62/labels -f labels[]=cloud-dispatch' "$FX/calls"
  [[ "$output" == *" dispatched=2 "* ]]
  git -C "$T/store" pull -q --ff-only
  grep -q $'\tlabel-cleared\titem=60 label=cloud-dispatched pr=70 merged' "$T/store/o__r/journal.tsv"
  grep -q $'\tlabel-stale\titem=62 label=cloud-dispatched' "$T/store/o__r/journal.tsv"
}

@test "a held or review-flagged PR that conflicts or fails is labelled for repair, once per head" {
  # pr-ready.sh --judged column 7 keeps the BLOCK a SKIP row hides. 80 held and conflicting; 81
  # review:stale and failing; 82 held and only pending; 83 a label exclusion that conflicts; 84
  # held by the owner's hand and conflicting: never repaired.
  printf '80\tSKIP\t%s\tCONFLICTING\t3\thold\tBLOCK conflict\n81\tSKIP\t%s\tMERGEABLE\t2\treview:stale\tBLOCK fail:build\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  printf '82\tSKIP\t%s\tMERGEABLE\t2\thold\tWAIT\n83\tSKIP\tddddddddd\tCONFLICTING\t3\tlabel:deps\tBLOCK conflict\n' "${C40:0:9}" >>"$FX/rows"
  printf '84\tSKIP\teeeeeeeee\tCONFLICTING\t3\thold\tBLOCK conflict\n' >>"$FX/rows"
  # 85 review:rethink and 86 review:fixing, both conflicting: not repaired. 87 review:fix-first and
  # failing, with a repair in flight. 88 held until review-ship, but carrying the owner's hold label.
  printf '85\tSKIP\t111111111\tCONFLICTING\t3\treview:rethink\tBLOCK conflict\n86\tSKIP\t222222222\tCONFLICTING\t3\treview:fixing\tBLOCK conflict\n' >>"$FX/rows"
  printf '87\tSKIP\t333333333\tMERGEABLE\t2\treview:fix-first\tBLOCK fail:build\n88\tSKIP\t444444444\tCONFLICTING\t3\thold\tBLOCK conflict\n' >>"$FX/rows"
  printf '87\tlabel:cloud-repair\t2026-11-20T00:00:00Z\n' >"$FX/inflight-87"
  pr 80; pr 81; pr 82; pr 83; pr 84; pr 85; pr 86; pr 87; pr 88 hold
  printf '80\n82\n84\n88\n' >"$FX/held"
  printf '80\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n82\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n84\towner\t2026-11-21T00:00:00Z\t0\tby hand\n88\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n' >"$FX/holds"
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/80/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/81/labels -f labels[]=cloud-repair' "$FX/calls"
  [ "$(calls 'issues/82/labels')" -eq 0 ]
  [ "$(calls 'issues/83/labels')" -eq 0 ]
  [ "$(calls 'issues/84/labels')" -eq 0 ]          # the owner's hold: never repaired
  for n in 85 86 87 88; do [ "$(calls "issues/$n/labels")" -eq 0 ]; done
  grep -q 'review-ledger.sh repair --repo o/r --pr 80 --session label:cloud-repair' "$FX/calls"
  [[ "$output" == *"repairs=2 "* ]]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  # The same head two hours later: not labelled again.
  : >"$FX/calls"; export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
}

@test "a BLOCK row held up only by unresolved review threads is labelled for repair, once per head" {
  printf '90\tBLOCK\t%s\tMERGEABLE\t3\tthreads=2\n91\tBLOCK\t%s\tMERGEABLE\t3\tthreads=unknown\n92\tBLOCK\t%s\tMERGEABLE\t3\tpolicy=unknown threads=1\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  pr 90; pr 91; pr 92
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/90/labels -f labels[]=cloud-repair' "$FX/calls"
  [ "$(calls 'issues/91/labels')" -eq 0 ]          # unreadable threads are no repair
  [ "$(calls 'issues/92/labels')" -eq 0 ]          # not threads only
  [[ "$output" == *"repairs=1 "* ]]
  # No review-ship hold: once the threads are answered the PR goes READY and to review.
  [ "$(calls 'review-ledger.sh repair')" -eq 0 ]
  : >"$FX/calls"; export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
}

@test "Dependabot PRs get rows and go through the same review and merge rules" {
  # pr-ready.sh answers Dependabot's PRs only when asked for that author.
  stub pr-ready.sh 'case "$*" in *"--author app/dependabot"*) cat "$FX/rows" ;; esac'
  printf '95\tREADY\t%s\tMERGEABLE\t3\t-\n96\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  pr 95 "" dependabot/npm/x; pr 96 "" dependabot/npm/y
  for p in 95:$H40 96:$B40; do jq -n --arg s "${p#*:}" '{head: {sha: $s}}' >"$FX/pull-${p%%:*}.json"; done
  app_status "$H40" success; app_status "${H40:0:9}" success
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/96/labels -f labels[]=cloud-review' "$FX/calls"
  # App success at the head but no ship in the ledger: no merge shortcut.
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  printf 'x\t95\tship\t%s\t-\n' "$H40" >"$FX/ledger-95"
  run cyc
  grep -qx "app-broker.sh merge --repo o/r --pr 95 --sha $H40" "$FX/calls"
}

@test "the App's own PRs get rows, and merge only after a review says ship" {
  # tinkworks/release-plan#152: the bump after a release, opened by the App, reviewed and green, sat for hours.
  stub pr-ready.sh 'case "$* " in *"--author app/waaagh-bot "*) cat "$FX/rows" ;; esac'
  printf '97\tREADY\t%s\tMERGEABLE\t3\t-\n98\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  pr 97 "" release-bump; pr 98 "" release-bump-2
  by 97 app/waaagh-bot NONE; by 98 app/waaagh-bot NONE
  for p in 97:$H40 98:$B40; do jq -n --arg s "${p#*:}" '{head: {sha: $s}}' >"$FX/pull-${p%%:*}.json"; done
  app_status "$H40" success; app_status "${H40:0:9}" success
  printf 'x\t97\tship\t%s\t-\n' "$H40" >"$FX/ledger-97"
  run cyc
  [ "$status" -eq 0 ]
  grep -qx "app-broker.sh merge --repo o/r --pr 97 --sha $H40" "$FX/calls"
  # 98 has no verdict: a review is asked for, and it does not merge.
  grep -qxF 'gh api -X POST repos/o/r/issues/98/labels -f labels[]=cloud-review' "$FX/calls"
  [ "$(calls 'app-broker.sh merge')" -eq 1 ]
}

@test "pin: a READY PR with App success and a ship verdict merges exactly as before" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\t-\n' "${H40:0:9}" >"$FX/rows"
  jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-5.json"
  app_status "$H40" success; app_status "${H40:0:9}" success
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"
  pr 5
  run cyc
  [ "$status" -eq 0 ]
  [ "$(grep -c '^app-broker.sh ' "$FX/calls")" -eq 1 ]
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  [ "$(calls 'labels[]=')" -eq 0 ]
  [[ "$output" == *"pass merged=1 reviews=0 repairs=0 dispatched=0 main=green" ]]
}

@test "a ship that ends a repair's hold merges in the pass that records it, not in the next" {
  printf '20\tSKIP\t%s\tMERGEABLE\t3\thold ready-but-skipped\tREADY\n' "$H40" >"$FX/rows"
  echo 20 >"$FX/held"; printf '20\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n' >"$FX/holds"
  pr 20
  jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-20.json"
  app_status "$H40" success
  # The real ledger's record releases the hold; the stub does what that shows here.
  stub review-ledger.sh 'case "$1" in
  record) printf "x\t20\tship\t%s\t-\n" "$H" >"$FX/ledger-20"; rm -f "$FX/held" "$FX/holds"; printf "20\tREADY\t%s\tMERGEABLE\t3\t-\n" "$H" >"$FX/rows" ;;
  latest) cat "$FX/ledger-20" 2>/dev/null || exit 3 ;; esac'
  H=$H40 run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"merge requested #20"*"pass merged=1 "* ]]
  [ "$(calls pr-ready.sh)" -eq 2 ]
  # No worker was started, so nothing asks for a sweep.
  [ "$(calls event_type=travel-sweep)" -eq 0 ]
  # With nothing newly shipped the rows are read once.
  : >"$FX/calls"
  H=$H40 run cyc
  [ "$(calls pr-ready.sh)" -eq 1 ]
}

@test "a second read of the rows that fails keeps the first; a pass that starts a worker asks for one sweep" {
  printf '20\tREADY\t%s\tMERGEABLE\t3\t-\n21\tSKIP\t%s\tMERGEABLE\t3\thold ready-but-skipped\tREADY\n' "$B40" "$H40" >"$FX/rows"
  pr 20; pr 21
  app_status "$H40" success
  # The mirrored ship asks for the second read, and that one fails.
  stub review-ledger.sh 'case "$1" in
  record) printf "x\t21\tship\t%s\t-\n" "$H" >"$FX/ledger-21"; touch "$FX/rows-fail" ;;
  latest) [[ "$*" == *"--pr 21"* ]] && cat "$FX/ledger-21" 2>/dev/null || exit 3 ;; esac'
  stub pr-ready.sh '[ ! -f "$FX/rows-fail" ] || exit 1; cat "$FX/rows"'
  H=$H40 run cyc
  [ "$status" -eq 0 ]
  [ "$(calls pr-ready.sh)" -eq 2 ]
  [[ "$output" == *"review #20"* ]]
  [ "$(calls 'dispatches -f event_type=travel-sweep')" -eq 1 ]
  H=$H40 run cyc --dry-run
  [ "$(calls 'dispatches -f event_type=travel-sweep')" -eq 1 ]
}

@test "a pass that started a worker and then stops early still asks for one sweep (#1013)" {
  printf '20\tREADY\t%s\tMERGEABLE\t3\t-\n' "$B40" >"$FX/rows"
  pr 20
  git clone -q "$T/store.git" "$T/other" 2>/dev/null
  # Another run takes the lease right after the review label goes on.
  cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >>"$FX/calls"
case "$*" in *"labels[]=cloud-review"*)
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 700)) "$REAL/travel-store.sh" lease take --holder cloud-run:2 --store "$OTHER" --repo o/r >/dev/null ;; esac
EOF
  REAL="$SCRIPTS" OTHER="$T/other" ORCHESTRATE_LEASE_RENEW=0 run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"the pass stops here: lease-lost"*"pass merged=0 reviews=1 "*"store=lease-lost" ]]
  [ "$(calls 'labels[]=cloud-review')" -eq 1 ]
  [ "$(calls 'dispatches -f event_type=travel-sweep')" -eq 1 ]
}

@test "a pass that asked for main's triage and then cannot read the PRs still asks for one sweep (#1013)" {
  echo 1 >"$FX/main-rc"; echo "red ci (111)" >"$FX/health"
  stub gh-issues.sh '[ "$1" != prs-open ] || exit 5; echo "[]"'
  run cyc
  [ "$status" -eq 3 ]
  [[ "$output" == *"main-red issue #77 runs=111"*"open PRs unreadable"* ]]
  [ "$(calls 'dispatches -f event_type=travel-sweep')" -eq 1 ]
  [[ "$(git -C "$T/store.git" show main:o__r/LEASE)" == "holder=none "* ]]
}

@test "the App login: tinkworks-bot[bot] on a tinkworks repository, waaagh-bot[bot] elsewhere, ORCHESTRATE_APP_LOGIN over both" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\t-\n' "${H40:0:9}" >"$FX/rows"
  jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-5.json"
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"
  pr 5
  # On o/r, a success from tinkworks-bot is not the App's: no merge, a review label instead.
  app_status "$H40" success 'tinkworks-bot[bot]'; app_status "${H40:0:9}" success 'tinkworks-bot[bot]'
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/5/labels -f labels[]=cloud-review' "$FX/calls"
  # ORCHESTRATE_APP_LOGIN names it: the same status merges.
  : >"$FX/calls"
  ORCHESTRATE_APP_LOGIN='tinkworks-bot[bot]' run cyc
  [ "$status" -eq 0 ]
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  # On a tinkworks repository (any case) it is the default; waaagh-bot's status no longer counts there.
  "$SCRIPTS/travel-store.sh" set-mode traveling --store "$T/store" --repo TinkWorks/r >/dev/null
  app_status "$H40" success; app_status "${H40:0:9}" success
  : >"$FX/calls"
  run cyc --repo TinkWorks/r
  [ "$status" -eq 0 ]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  app_status "$H40" success 'tinkworks-bot[bot]'; app_status "${H40:0:9}" success 'tinkworks-bot[bot]'
  : >"$FX/calls"
  run cyc --repo TinkWorks/r
  [ "$status" -eq 0 ]
  grep -qx "app-broker.sh merge --repo TinkWorks/r --pr 5 --sha $H40" "$FX/calls"
  app_status "$H40" success; app_status "${H40:0:9}" success
  # --app still wins over everything.
  : >"$FX/calls"
  ORCHESTRATE_APP_LOGIN='tinkworks-bot[bot]' run cyc --app 'waaagh-bot[bot]'
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
}

@test "route: low cloud-ready supply files one route-request for worker-triage with the oldest unrouted issues (#672)" {
  # 3 cloud-ready, all dispatched at --busy 10: supply 0 < 20. Unrouted: 40..52; routed or skipped
  # ones (needs-local, hive-ready, epic, main-red) never go in the batch.
  ready_issues 1 3
  for n in 52 51 50 49 48 47 46 45 44 43 42 41 40; do unrouted "$n" lint-parity; done
  unrouted 30 needs-local:research; unrouted 31 hive-ready; unrouted 32 epic; unrouted 33 main-red
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41,42,43,44,45,46,47,48,49"* ]]
  grep -q '^gh api -X POST repos/o/r/issues -f title=Route unrouted issues (traveling mode) -f body=' "$FX/calls"
  grep -q ' -f labels\[\]=route-request --jq .number$' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/77/labels -f labels[]=cloud-triage' "$FX/calls"
  grep -q 'at most 10: 40,41,42,43,44,45,46,47,48,49$' "$FX/calls"
  [[ "$output" == *"pass merged=0 reviews=0 repairs=0 dispatched=3 main=green" ]]   # the summary is unchanged
  git -C "$T/store" pull -q --ff-only
  grep -q $'\troute-request\tissue=77 supply=0 batch=40,41,42,43,44,45,46,47,48,49$' "$T/store/o__r/journal.tsv"
  # The request is still in flight (cloud-triage on it): nothing new. Once the label is gone, not
  # again within --route-hours; after that, a comment and the label on the same issue.
  unrouted 77 route-request cloud-triage
  : >"$FX/calls"
  run cyc
  [[ "$output" == *"route supply=0: request #77 still in flight"* ]]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  [ "$(calls 'issues/77/')" -eq 0 ]
  jq '(.[] | select(.number == 77) | .labels) = [{name: "route-request"}]' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
  run cyc
  [[ "$output" == *"route supply=0: last request at "* ]]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  [ "$(calls 'issues/77/')" -eq 0 ]
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 6 * 3600 + 60))
  run cyc
  grep -q '^gh api -X POST repos/o/r/issues/77/comments -f body=Traveling mode is short of routed work' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/77/labels -f labels[]=cloud-triage' "$FX/calls"
  [ "$(calls 'issues -f title=')" -eq 0 ]
}

@test "route: an issue the owner excluded (route:parked, <state dir>/route-exclude) is never in a request" {
  unrouted 40 route:parked; unrouted 41 lint-parity p3; unrouted 42 P3; unrouted 44; unrouted 43 lint-parity
  mkdir -p "$T/store/o__r"
  printf '# the parked p3 backlog\np3\n' >"$T/store/o__r/route-exclude"
  run cyc --route-cap 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=43,44"* ]]
  grep -q 'never route an issue carrying one): .*route:parked, main-red, schedule-red, route-request, .*, p3\.' "$FX/calls"
  # Everything excluded or routed: no request at all.
  unrouted 45 p3; jq 'map(select(.number != 44))' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
  printf 'p3\nlint-parity\n' >"$T/store/o__r/route-exclude"; : >"$FX/calls"
  run cyc
  [[ "$output" == *"route supply=0: nothing unrouted to route"* ]]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  [ "$(calls 'issues/77/')" -eq 0 ]
}

@test "route: --dry-run says what it would request and writes nothing" {
  unrouted 40
  run cyc --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"would file or label the route-request issue for 40"* ]]
  [ "$(grep -c '^gh ' "$FX/calls" 2>/dev/null || true)" = 0 ] || [ ! -f "$FX/calls" ]
}
