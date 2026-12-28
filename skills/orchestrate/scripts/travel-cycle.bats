#!/usr/bin/env bats
# travel-cycle.bats, part 1 of 3 (split for CI shards, #112; every test keeps its name). Helpers: travel-cycle-common.bash.

load travel-cycle-common

@test "a local mode or a held lease skips the pass without acting" {
  "$SCRIPTS/travel-store.sh" set-mode local --store "$T/store" --repo o/r >/dev/null
  run cyc
  [ "$status" -eq 0 ]
  [ "$output" = "pass merged=0 reviews=0 repairs=0 dispatched=0 main=unknown skipped=mode-local" ]
  "$SCRIPTS/travel-store.sh" set-mode traveling --store "$T/store" --repo o/r >/dev/null
  "$SCRIPTS/travel-store.sh" lease take --holder host --store "$T/store" --repo o/r >/dev/null
  run cyc
  [ "$output" = "pass merged=0 reviews=0 repairs=0 dispatched=0 main=unknown skipped=lease-held" ]
  [ "$(calls main-health)" -eq 0 ]
}

@test "another repository's push during the pass costs nothing; a lease that stays held is reported" {
  git clone -q "$T/store.git" "$T/other" 2>/dev/null
  # The push lands in the middle of the pass, after the lease is taken.
  stub main-health.sh '"$REAL/travel-store.sh" journal --actor x --action n --push --store "$OTHER" --repo o/other >/dev/null'
  REAL="$SCRIPTS" OTHER="$T/other" run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"pass merged=0 "*"main=green" ]]
  [[ "$(git -C "$T/store.git" show main:o__r/LEASE)" == "holder=none "* ]]
  [[ "$(git -C "$T/store.git" show main:o__r/journal.tsv)" == *$'\tpass\t'* ]]
  # The store stops taking pushes after the lease: the summary says the lease is still held.
  git -C "$T/store.git" config core.hooksPath "$T/store.git/hooks"   # test_helper turns hooks off
  stub main-health.sh 'printf "#!/bin/sh\nexit 1\n" >"$BARE/hooks/pre-receive"; chmod +x "$BARE/hooks/pre-receive"'
  BARE="$T/store.git" run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"pass merged=0 "*"main=green store=lease-not-released" ]]
  # And a lease that cannot be taken says why.
  run cyc --holder cloud-run:1
  [[ "$output" == *"push failed"*"skipped=store-unwritable" ]]
}

@test "a pass that dies holds its lease for 10 minutes, not longer (#1009)" {
  # Killed in the middle of the pass, with no chance to release: main-health.sh kills the pass that called it.
  stub main-health.sh 'until [ -s "$FX/pid" ]; do sleep 0.05; done; kill -9 "$(cat "$FX/pid")"'
  "$SCRIPTS/travel-cycle.sh" run --repo o/r --store "$T/store" --holder cloud-run:dead >/dev/null 2>&1 &
  pid=$!
  echo "$pid" >"$FX/pid"
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 137 ]
  [[ "$(git -C "$T/store.git" show main:o__r/LEASE)" == "holder=cloud-run:dead expires=$((ORCHESTRATE_NOW + 600)) "* ]]
  stub main-health.sh ''
  ORCHESTRATE_LEASE_WAIT_OWN=0 ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 599)) run cyc
  [[ "$output" == *"skipped=lease-held"* ]]
  ORCHESTRATE_LEASE_WAIT_OWN=0 ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 600)) run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"main=green" ]]
  [[ "$(git -C "$T/store.git" show main:o__r/journal.tsv)" == *$'\tlease-take\tfrom=cloud-run:dead expired=1'* ]]
  [[ "$(git -C "$T/store.git" show main:o__r/LEASE)" == "holder=none "* ]]
}

mergeable_pr() { # PR 5: READY, App success, ledger ship
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" >"$FX/rows"
  jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-5.json"
  app_status "$H40" success; app_status "${H40:0:9}" success
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"
  pr 5
}

@test "a long pass renews its lease; a short one does not (#1009)" {
  mergeable_pr
  stub travel-store.sh 'exec "$REAL/travel-store.sh" "$@"'   # logs each call
  export REAL="$SCRIPTS"
  run cyc
  [[ "$output" == *"pass merged=1 "* ]]
  [ "$(calls 'travel-store.sh lease take')" -eq 1 ]
  [ "$(calls 'travel-store.sh lease renew')" -eq 0 ]
  # Every check finds a renewal due: one comes before main's health is read, and one between that and the merge.
  : >"$FX/calls"
  ORCHESTRATE_LEASE_RENEW=0 run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"pass merged=1 "*"main=green" ]]
  order=$(awk '/^travel-store.sh lease renew --holder cloud-run:1 --ttl 600 / { r = 1 }
    /^(main-health|app-broker).sh / { print $1, r + 0; r = 0 }' "$FX/calls")
  [ "$order" = $'main-health.sh 1\napp-broker.sh 1' ]
  [[ "$(git -C "$T/store.git" show main:o__r/LEASE)" == "holder=none "* ]]
}

@test "a pass whose lease another run took, or that cannot renew it, stops before it merges (#1009)" {
  mergeable_pr
  git clone -q "$T/store.git" "$T/other" 2>/dev/null
  # The pass outlasts its lease in main-health.sh, and another run takes it there.
  stub main-health.sh 'ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 700)) "$REAL/travel-store.sh" lease take --holder cloud-run:2 --store "$OTHER" --repo o/r >/dev/null'
  REAL="$SCRIPTS" OTHER="$T/other" ORCHESTRATE_LEASE_RENEW=0 run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"pass merged=0 "*"store=lease-lost" ]]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  [[ "$(git -C "$T/store.git" show main:o__r/LEASE)" == "holder=cloud-run:2 "* ]]
  "$SCRIPTS/travel-store.sh" lease release --holder cloud-run:2 --store "$T/other" --repo o/r >/dev/null
  # The store takes no push: the pass goes on while its lease has time left, and stops in the last minute.
  git -C "$T/store.git" config core.hooksPath "$T/store.git/hooks"   # test_helper turns hooks off
  stub main-health.sh 'printf "#!/bin/sh\nexit 1\n" >"$BARE/hooks/pre-receive"; chmod +x "$BARE/hooks/pre-receive"'
  BARE="$T/store.git" ORCHESTRATE_LEASE_RENEW=0 ORCHESTRATE_LEASE_TTL=60 run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"the pass stops here: lease-not-renewed"*"pass merged=0 "*"store=lease-not-released" ]]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  rm "$T/store.git/hooks/pre-receive"
  "$SCRIPTS/travel-store.sh" lease release --holder cloud-run:1 --store "$T/store" --repo o/r >/dev/null
  BARE="$T/store.git" ORCHESTRATE_LEASE_RENEW=0 run cyc
  [[ "$output" == *"pass merged=1 "*"store=lease-not-released" ]]
}

@test "merge: only READY, App success at the head, ledger ship, no repair, not held; then the lease is released" {
  # pr-ready.sh prints heads abbreviated to 9 characters; the merge reads the full SHA from the PR.
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\n6\tREADY\t%s\tMERGEABLE\t3\t-\n7\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  for p in 5:$H40 6:$B40 7:$C40; do jq -n --arg s "${p#*:}" '{head: {sha: $s}}' >"$FX/pull-${p%%:*}.json"; done
  app_status "$H40" success; app_status "$B40" success "someone"; app_status "$C40" success
  app_status "${H40:0:9}" success; app_status "${B40:0:9}" success "someone"; app_status "${C40:0:9}" success
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"
  printf 'x\t7\tship\t%s\t-\n' "$C40" >"$FX/ledger-7"; echo 7 >"$FX/held"
  pr 5; pr 6; pr 7
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"merge requested #5"* ]]
  [[ "$output" == *"pass merged=1 "*"main=green" ]]
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  [ "$(calls 'app-broker.sh merge --repo o/r --pr 6')" -eq 0 ]   # status from someone else: no verdict
  [ "$(calls 'app-broker.sh merge --repo o/r --pr 7')" -eq 0 ]   # held
  # PR 6 has no App verdict at its head: it gets a review label instead.
  grep -qxF 'gh api -X POST repos/o/r/issues/6/labels -f labels[]=cloud-review' "$FX/calls"
  git -C "$T/store" pull -q --ff-only
  [[ "$(cat "$T/store/o__r/LEASE")" == "holder=none"* ]]
  grep -q $'\tmerge-request\tpr=5 ' "$T/store/o__r/journal.tsv"
  # The next pass confirms the earlier request once GitHub shows it merged.
  echo 1 >"$FX/main-rc"; : >"$FX/calls"; echo '{"merged": true, "state": "closed"}' >"$FX/pull-5.json"
  run cyc
  [[ "$output" == *"merged #5 (confirmed)"* && "$output" == *"main=red" ]]
}

@test "forward-fix: a red main still merges a READY shipped PR and still files the main-red issue" {
  echo 1 >"$FX/main-rc"
  echo 'red abc1234 CI=failure(111)' >"$FX/health"
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\n6\tBLOCK\t%s\tMERGEABLE\t2\tfail:build\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  for p in 5:$H40 6:$B40; do jq -n --arg s "${p#*:}" '{head: {sha: $s}}' >"$FX/pull-${p%%:*}.json"; done
  for s in "$H40" "${H40:0:9}" "$B40" "${B40:0:9}"; do app_status "$s" success; done
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"; printf 'x\t6\tship\t%s\t-\n' "$B40" >"$FX/ledger-6"
  pr 5; pr 6
  run cyc
  [ "$status" -eq 0 ]
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  [[ "$output" == *"merge requested #5"* ]]
  [[ "$output" == *"pass merged=1 "*"main=red" ]]
  # The PR's own checks red: still no merge, main red or not.
  [ "$(calls 'app-broker.sh merge --repo o/r --pr 6')" -eq 0 ]
  # The main-red issue is filed as before: the one fix lane's claim.
  grep -q ' -f labels\[\]=main-red --jq .number$' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/77/labels -f labels[]=cloud-triage' "$FX/calls"
  [[ "$output" == *"main-red issue #77 runs=111"* ]]
  # main unknown merges too.
  echo 2 >"$FX/main-rc"; : >"$FX/health"; : >"$FX/calls"
  run cyc
  [[ "$output" == *"main=unknown" ]]
  [ "$(calls 'app-broker.sh merge --repo o/r --pr 5')" -eq 1 ]
}

@test "merge: a PR whose head moved past the READY row's abbreviated head, or is unreadable, is not merged" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\n6\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  jq -n --arg s "$C40" '{head: {sha: $s}}' >"$FX/pull-5.json"   # moved on
  for s in "$H40" "${H40:0:9}" "$B40" "${B40:0:9}"; do app_status "$s" success; done
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"; printf 'x\t6\tship\t%s\t-\n' "$B40" >"$FX/ledger-6"
  pr 5; pr 6
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  [[ "$output" == *"pass merged=0 "* ]]
}

@test "review, repair and dispatch labels respect their caps, the busy target and blockers" {
  printf '10\tREADY\t%s\tMERGEABLE\t3\t-\n11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n12\tBLOCK\t%s\tCONFLICTING\t3\t-\n13\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\n' "$H40" "$B40" "$C40" "$C40" >"$FX/rows"
  pr 10; pr 11; pr 12; pr 13
  jq -n '[{number: 20, labels: [{name: "cloud-ready"}]}, {number: 21, labels: [{name: "cloud-ready"}]},
          {number: 22, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}]}, {number: 23, labels: []}]' >"$FX/issues.json"
  touch "$FX/blocked-21"
  run cyc --busy 4
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/10/labels -f labels[]=cloud-review' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/11/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/12/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/13/labels -f labels[]=cloud-repair' "$FX/calls"   # threads only
  grep -qxF 'gh api -X POST repos/o/r/issues/20/labels -f labels[]=cloud-dispatch' "$FX/calls"
  [ "$(calls 'issues/21/labels')" -eq 0 ]          # open blocker
  [ "$(calls 'issues/22/labels')" -eq 0 ]          # already dispatched
  [ "$(calls 'issues/23/labels')" -eq 0 ]          # not cloud-ready
  [[ "$output" == *"pass merged=0 reviews=1 repairs=3 dispatched=1 main=green" ]]
  grep -q 'review-ledger.sh repair --repo o/r --pr 11 --session label:cloud-repair' "$FX/calls"
  # Busy: 1 review + 2 repairs + 1 dispatched issue already live = 4 >= --busy 4: no more dispatch.
  # (22's cloud-dispatched stays: its work/22-auto PR is open.)
  pr 50 "" work/22-auto
  : >"$FX/calls"
  pr 30 cloud-review; pr 31 cloud-repair; pr 32 cloud-repair
  jq '. + [{number: 24, labels: [{name: "cloud-ready"}]}]' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
  jq '(.[] | select(.number == 20) | .labels) += [{name: "cloud-dispatch"}]' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
  run cyc --busy 4
  [ "$(calls 'issues/24/labels')" -eq 0 ]
  # A repair added within the hour is not added again.
  [ "$(calls 'issues/11/labels -f labels[]=cloud-repair')" -eq 0 ]
}

@test "a repair whose worker left no REPAIR-END is ended once its label is gone and it is stale" {
  # 90: label gone, old. 91: still labelled. 92: label gone, but recent. 93: not an open PR.
  # 94: a local session's repair, which only that session ends.
  pr 90; pr 91 cloud-repair; pr 92; pr 94
  printf '90\tlabel:cloud-repair\t2026-11-20T00:00:00Z\n91\tlabel:cloud-repair\t2026-11-20T00:00:00Z\n92\tlabel:cloud-repair\t%s\n93\tlabel:cloud-repair\t2026-11-20T00:00:00Z\n94\tsess_1\t2026-11-20T00:00:00Z\n' \
    "$(jq -rn '1795200000 - 3600 | todateiso8601')" >"$FX/inflight-"
  run cyc --dry-run
  [[ "$output" == *"would end the repair on #90"* ]]
  [ "$(calls 'review-ledger.sh repaired')" -eq 0 ]
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'review-ledger.sh repaired')" -eq 1 ]
  [ "$(calls 'review-ledger.sh repaired --repo o/r --pr 90 --session label:cloud-repair')" -eq 1 ]
  grep -q $'\trepair-ended\titem=90 ' "$T/store/o__r/journal.tsv"
}

@test "a pass says which REPAIR-END it ignored, and which issue a comment by an unclear author holds" {
  stub review-ledger.sh 'case "$1" in settle) printf "inflight #90 session:s since:x\nignored #90 session:s by:pal association:COLLABORATOR count:1 u\n" ;; latest) exit 3 ;; esac'
  stub open-blockers.sh 'echo "20 unreadable comment by pal (COLLABORATOR) naming #1"; exit 4'
  ready_issues 20 20
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"repair-end-ignored #90 session:s by:pal association:COLLABORATOR count:1 u"* ]]
  [[ "$output" == *"not dispatched #20: blocked according to a comment by pal (COLLABORATOR) naming #1"* ]]
  [[ "$output" == *" dispatched=0 "* ]]
}

@test "a pass says every blocker comment that did not count, and why comments could not be judged" {
  stub review-ledger.sh 'case "$1" in settle) echo "unknown #90 session:s comments unreadable"; exit 7 ;; latest) exit 3 ;; esac'
  ready_issues 20 21
  stub open-blockers.sh 'case "$*" in
    *" 20") echo "open-blockers.sh: #20: ignored \"Blocked by\" #1 in a comment by x (NONE)" >&2; echo "20 clear" ;;
    *) echo "21 unreadable comments (not all read: 2000 or more)"; exit 4 ;; esac'
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"repair-unknown #90 session:s comments unreadable"* ]]
  [[ "$output" == *'blocker-ignored #20 "Blocked by" #1 in a comment by x (NONE)'* ]]
  [[ "$output" == *"dispatch #20"* ]]
  [[ "$output" == *"not dispatched #21: blockers unverified (comments (not all read: 2000 or more))"* ]]
  [[ "$output" == *" dispatched=1 "* ]]
}

@test "stale worker labels are removed; attribution lines are stripped from worker PRs" {
  pr 40 cloud-review work/40-auto $'Fixes #3\n\nCo-Authored-By: Someone <x@y>\n🤖 Generated with [Claude Code](https://claude.ai/code)'
  jq '(.[] | select(.number == 40) | .updatedAt) = "2026-11-20T00:00:00Z"' "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
  run cyc
  [[ "$output" == *"stale cloud-review on #40"* ]]
  grep -qxF 'gh api -X DELETE repos/o/r/issues/40/labels/cloud-review' "$FX/calls"
  grep -q 'gh api -X PATCH repos/o/r/pulls/40 -f body=Fixes #3' "$FX/calls"
  [ "$(calls 'Co-Authored-By')" -eq 0 ]
}

@test "--dry-run takes no lease and writes nothing; it says what it would do" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\n6\tREADY\t%s\tMERGEABLE\t3\t-\n' "$H40" "$B40" >"$FX/rows"
  app_status "$H40" success; printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"; pr 5; pr 6; jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-5.json"
  run cyc --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"would app-broker.sh merge --pr 5 --sha $H40"* ]]
  [[ "$output" == *"would gh api -X POST repos/o/r/issues/6/labels -f labels[]=cloud-review"* ]]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  [ "$(grep -c '^gh ' "$FX/calls" 2>/dev/null || true)" = 0 ] || [ ! -f "$FX/calls" ]
  git -C "$T/store" pull -q --ff-only
  [ ! -f "$T/store/o__r/LEASE" ]
  [ "$(grep -c . "$T/store/o__r/journal.tsv")" -eq 1 ]   # only set-mode's row
}

@test "usage" {
  run "$SCRIPTS/travel-cycle.sh" run --repo o/r --store "$T/store"
  [ "$status" -eq 2 ]
  run cyc --merge-cap x
  [ "$status" -eq 2 ]
  run "$SCRIPTS/travel-cycle.sh" go
  [ "$status" -eq 2 ]
}

@test "readiness ignores orchestrate/review, the status this pass requests and checks itself (#610)" {
  run cyc
  [ "$status" -eq 0 ]
  grep -q -- '^pr-ready.sh --repo o/r --ignore-check orchestrate/review --judged --answered-threads --author me --author app/dependabot --author app/waaagh-bot$' "$FX/calls"
}

@test "a repaired PR held until review-ship is labelled for review; other holds are not" {
  # pr-ready.sh shows a held PR as SKIP. A repair holds its PR until a review says ship, so the
  # review must still be asked for, or the hold never lifts.
  printf '40\tSKIP\t%s\tMERGEABLE\t8\thold ready-but-skipped\n41\tSKIP\t%s\tMERGEABLE\t8\thold ready-but-skipped\n42\tSKIP\t%s\tMERGEABLE\t2\thold\n' "$H40" "$B40" "$C40" >"$FX/rows"
  pr 40; pr 41; pr 42
  printf '40\n41\n42\n' >"$FX/held"
  printf '40\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n41\towner\t2026-11-21T00:00:00Z\t0\tby hand\n42\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n' >"$FX/holds"
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/40/labels -f labels[]=cloud-review' "$FX/calls"
  [ "$(calls 'issues/41/labels')" -eq 0 ]          # held by hand: not ours to review past
  [ "$(calls 'issues/42/labels')" -eq 0 ]          # held and not otherwise ready (checks failing)
  [[ "$output" == *"pass merged=0 reviews=1 "* ]]
  # Held PRs still never merge, even with App success at the head.
  app_status "$H40" success
  echo "x	40	ship	$H40	-" >"$FX/ledger-40"
  run cyc
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
}

@test "a PR whose head moved past its ship verdict is labelled for review once it is otherwise ready" {
  # tinkworks/pgmem#525: a cloud-repair label added by hand sets no review-ship hold, so the repaired
  # PR shows as review:stale. 43 is otherwise ready; 44 still has a check running; 45 is review:rethink.
  printf '43\tSKIP\t%s\tMERGEABLE\t8\treview:stale ready-but-skipped\tREADY\n44\tSKIP\t%s\tMERGEABLE\t2\treview:stale\tWAIT\n45\tSKIP\t%s\tMERGEABLE\t8\treview:rethink ready-but-skipped\tREADY\n' "$H40" "$B40" "$C40" >"$FX/rows"
  pr 43; pr 44; pr 45
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/43/labels -f labels[]=cloud-review' "$FX/calls"
  [ "$(calls 'issues/44/labels')" -eq 0 ]
  [ "$(calls 'issues/45/labels')" -eq 0 ]
  [[ "$output" == *"pass merged=0 reviews=1 repairs=0 "* ]]
  # A verdict at the head: no second review, and a stale PR never merges.
  : >"$FX/calls"; app_status "$H40" success
  echo "x	43	ship	$B40	-" >"$FX/ledger-43"
  jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-43.json"
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'labels[]=cloud-review')" -eq 0 ]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
}

@test "main red: one main-red issue with cloud-triage per set of red runs; a new set comments and re-labels" {
  echo 1 >"$FX/main-rc"
  echo 'red abc1234 CI=failure(111) Lint=failure(222)' >"$FX/health"
  run cyc
  [ "$status" -eq 0 ]
  grep -q '^gh api -X POST repos/o/r/issues -f title=main is red: CI,Lint -f body=' "$FX/calls"
  grep -q ' -f labels\[\]=main-red --jq .number$' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/77/labels -f labels[]=cloud-triage' "$FX/calls"
  grep -q 'actions/runs/111' "$FX/calls"
  [[ "$output" == *"main-red issue #77 runs=111,222"* ]]
  [[ "$(cat "$T/store/o__r/journal.tsv")" == *$'\tmain-red\tissue=77 runs=111,222'* ]]
  # The same red runs on the next pass: nothing filed, nothing labelled.
  : >"$FX/calls"
  run cyc
  [ "$(calls 'repos/o/r/issues')" -eq 0 ]
  # New red runs while the issue is open: a comment and cloud-triage again on that issue.
  : >"$FX/calls"
  echo 'red def5678 CI=failure(333)' >"$FX/health"
  jq -n '[{number: 77, labels: [{name: "main-red"}]}]' >"$FX/issues.json"
  run cyc
  grep -q '^gh api -X POST repos/o/r/issues/77/comments -f body=' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/77/labels -f labels[]=cloud-triage' "$FX/calls"
  [ "$(calls 'issues -f title=')" -eq 0 ]
  # Green files nothing.
  : >"$FX/calls"; echo 0 >"$FX/main-rc"; echo 'green abc' >"$FX/health"
  run cyc
  [ "$(calls 'repos/o/r/issues/77')" -eq 0 ]
}

@test "a fix-first verdict at the head gets one cloud-repair per head, with all checks green (#647)" {
  # A fix-first review is a failing orchestrate/review status, not a failing check run, and
  # readiness ignores that status: the row is READY (or SKIP review:fix-first once the ledger
  # mirrors it), never BLOCK fail:. 50 READY and 51 SKIP review:fix-first, both App failure at the
  # head; 52 App success; 53 failure from someone else; 54 a fork; 55 held by hand.
  printf '50\tREADY\t%s\tMERGEABLE\t3\t-\n51\tSKIP\t%s\tMERGEABLE\t3\treview:fix-first\tREADY\n52\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  printf '53\tREADY\tddddddddd\tMERGEABLE\t3\t-\n54\tSKIP\teeeeeeeee\tMERGEABLE\t3\tfork\t-\n55\tSKIP\tfffffffff\tMERGEABLE\t3\thold ready-but-skipped\tREADY\n' >>"$FX/rows"
  app_status "${H40:0:9}" failure; app_status "${B40:0:9}" failure; app_status "${C40:0:9}" success
  app_status ddddddddd failure someone; app_status eeeeeeeee failure; app_status fffffffff failure
  echo 55 >"$FX/held"; printf '55\towner\t2026-11-21T00:00:00Z\t0\tby hand\n' >"$FX/holds"
  pr 50; pr 51; pr 52; pr 53; pr 54; pr 55
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/50/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/51/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -q 'review-ledger.sh repair --repo o/r --pr 50 --session label:cloud-repair' "$FX/calls"
  for n in 52 53 54 55; do [ "$(calls "issues/$n/labels -f labels[]=cloud-repair")" -eq 0 ]; done
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  [[ "$output" == *"repairs=2 "* ]]
  grep -q $'\tlabel\titem=50 label=cloud-repair head='"${H40:0:9}" "$T/store/o__r/journal.tsv"
  # The repair session removed its label but pushed nothing: the same head is never labelled again,
  # even after the hour has passed.
  : >"$FX/calls"
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
  [[ "$output" == *"repairs=0 "* ]]
  # A new head, held until review-ship by the repair, comes back fix-first: one more repair.
  printf '50\tSKIP\t%s\tMERGEABLE\t3\thold ready-but-skipped\tREADY\n' "${C40:0:9}" >"$FX/rows"
  app_status "${C40:0:9}" failure
  echo 50 >"$FX/held"; printf '50\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n' >"$FX/holds"
  run cyc
  grep -qxF 'gh api -X POST repos/o/r/issues/50/labels -f labels[]=cloud-repair' "$FX/calls"
  [[ "$output" == *"repairs=1 "* ]]
}

@test "mek's red main files one main-red issue with the commit's checks and mek's reason (#755)" {
  echo 1 >"$FX/main-rc"; echo 'red aaaaaaaaa mek=failure' >"$FX/health"
  stub mek-check.sh 'echo "mek red aaaaaaaaa: Failed: \`test\`: exit 101"'
  cyc
  grep -q 'title=main is red: mek' "$FX/calls"
  grep -qF -- '- https://github.com/o/r/commit/aaaaaaaaa/checks' "$FX/calls"
  grep -qF "mek red aaaaaaaaa: Failed: 'test': exit 101" "$FX/calls"
  grep -q 'runs=mek@aaaaaaaaa' "$T/store/o__r/journal.tsv"
  : >"$FX/calls"; cyc
  [ "$(calls 'issues -f title=')" -eq 0 ]
}

@test "a key in mek's reason stays out of the main-red issue, which is filed all the same (#759)" {
  local key; key="ghp_$(printf 'aB3d%.0s' 1 2 3 4 5 6 7 8 9)"
  echo 1 >"$FX/main-rc"; echo 'red aaaaaaaaa mek=failure' >"$FX/health"
  export MEK_SAYS="mek red aaaaaaaaa: Failed: push with $key"
  stub mek-check.sh 'echo "$MEK_SAYS"'
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"line 1 column "* && "$output" != *"$key"* ]]
  grep -q 'title=main is red: mek' "$FX/calls"
  grep -qF -- '- https://github.com/o/r/commit/aaaaaaaaa/checks' "$FX/calls"
  grep -q "mek's reason is left out" "$FX/calls"
  [ "$(grep -cF -- "$key" "$FX/calls")" -eq 0 ]
  # An erk that fails leaves the reason out as well.
  echo 'red bbbbbbbbb mek=failure' >"$FX/health"; : >"$FX/calls"
  export MEK_SAYS="mek red bbbbbbbbb: Failed: test"
  ERK_STUB_FAIL=1 run cyc
  grep -qF -- 'commit/bbbbbbbbb/checks' "$FX/calls"
  grep -q "mek's reason is left out" "$FX/calls"
  [ "$(grep -cF -- "Failed: test" "$FX/calls")" -eq 0 ]
}
