#!/usr/bin/env bats
# travel-cycle.bats, part 4 (#904): how many implement workers may be in flight, which issues another engine
# or the owner holds, and what --dry-run says about it. Helpers: travel-cycle-common.bash.

load travel-cycle-common

started() { sed -nE 's|^gh api -X POST repos/o/r/issues/([0-9]+)/labels -f labels\[\]=cloud-dispatch$|\1|p' "$FX/calls" | paste -sd, -; }
label() { # N LABEL: issue N gets LABEL
  set_issue "$1" ".labels += [{name: \"$2\"}]"
}

@test "workers: three in flight by default; the store's workers file is the one setting; --workers wins" {
  ready_issues 1 9
  run cyc
  [ "$status" -eq 0 ]
  [ "$(started)" = 1,2,3 ]
  # The mark goes on before the label that starts the worker.
  [ "$(grep -n 'issues/1/labels' "$FX/calls" | cut -d= -f2 | paste -sd' ' -)" = "cloud-dispatched cloud-dispatch" ]
  mkdir -p "$T/store/o__r"
  printf '# small machine quota\n5   # was 3\n' >"$T/store/o__r/workers"; : >"$FX/calls"
  run cyc
  [ "$(started)" = 1,2,3,4,5 ]
  : >"$FX/calls"
  run cyc --workers 1
  [ "$(started)" = 1 ]
  : >"$FX/calls"
  run cyc --workers 0
  [ -z "$(started)" ]
  forget_starts
  echo many >"$T/store/o__r/workers"; : >"$FX/calls"
  run cyc
  [[ "$output" == *"o__r/workers is not a number, using 3"* ]]
  [ "$(started)" = 1,2,3 ]
  run cyc --workers x
  [ "$status" -eq 2 ]
}

@test "a number with leading zeros is that number, not octal: --workers 08 starts eight" {
  ready_issues 1 10
  run cyc --workers 08 --busy 010
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(started)" = 1,2,3,4,5,6,7,8 ] || { echo "$(started) $output"; false; }
  run cyc --review-cap 1x
  [ "$status" -eq 2 ]
}

@test "--busy: a dispatched issue whose worker is over takes none of it" {
  # 1 and 2 keep cloud-dispatched for PRs that nobody moves, dispatched 40 minutes past --stale-hours.
  ready_issues 1 9
  label 1 cloud-dispatched; label 2 cloud-dispatched
  pr 50 "" work/1-auto; pr 51 cloud-repairing work/2-auto
  local n
  for n in 1 2; do
    echo '[{"event": "labeled", "label": {"name": "cloud-dispatch"}, "created_at": "2026-11-20T15:00:00Z"}]' >"$FX/events-$n.json"
  done
  export ORCHESTRATE_NOW=1795200000   # 2026-11-20T18:40:00Z
  run cyc --dry-run --busy 3 --workers 8
  [ "$status" -eq 0 ]
  # The one labelled PR is all that is live: two more may start.
  [[ "$output" == *"workers: limit 8, 0 in flight; this pass could start 2, "* ]] || { echo "$output"; false; }
}

@test "--dry-run: the workers line keeps to --busy, which counts reviews and repairs too" {
  ready_issues 1 9
  pr 50 cloud-reviewing; pr 51 cloud-repairing
  run cyc --dry-run --busy 4 --workers 8
  [ "$status" -eq 0 ]
  [[ "$output" == *"workers: limit 8, 0 in flight; this pass could start 2, the next 0, or up to 4 if running ones end first ("* ]] || { echo "$output"; false; }
}

@test "workers: dispatched, claimed and running ones count; an open PR's stops counting once its dispatch is old" {
  # 1 dispatched and not claimed, 2 claimed, 3 with an open PR and a fresh dispatch: three in flight.
  ready_issues 1 6
  label 1 cloud-dispatched; label 1 cloud-dispatch; label 2 cloud-dispatched; label 3 cloud-dispatched
  pr 50 "" work/3-auto
  echo '[{"event": "labeled", "label": {"name": "cloud-dispatch"}, "created_at": "2026-11-20T18:00:00Z"}]' >"$FX/events-3.json"
  export ORCHESTRATE_NOW=1795200000   # 2026-11-20T18:40:00Z
  run cyc
  [ -z "$(started)" ]
  # Four hours after its dispatch, 3's worker is done and its PR waits: one slot is free again.
  jq 'map(.updatedAt = "2026-11-20T21:30:00Z")' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 4 * 3600)); : >"$FX/calls"
  run cyc
  [ "$(started)" = 4 ]
}

@test "dispatch: an issue on hold or held by another engine is left alone, and main-red goes first" {
  ready_issues 1 9
  label 1 hold; label 2 "hive: in progress"; label 3 hive-ready
  mkdir -p "$T/store/o__r"
  printf 'wt-a\twork/4-x\t4,#5\t-\tlocal\tactive\nwt-b\twork/6-x\t6\t-\tlocal\tmerged\n' >"$T/store/o__r/lanes.tsv"
  # A day-old cloud dispatch holds nothing any more, an expired one neither.
  printf '7\ttrig_a\t2026-11-20T18:00:00Z\t2026-11-20T17:59:00Z\n6\ttrig_b\t2026-11-18T00:00:00Z\t2026-11-18T00:00:00Z\n8\ttrig_c\t2026-11-20T18:00:00Z\t2026-11-20T18:00:00Z\n8\ttrig_c\t2026-11-20T18:00:00Z\t2026-11-20T18:10:00Z\texpired\n' >"$T/store/o__r/cloud-sessions.tsv"
  label 9 main-red
  run cyc
  [ "$status" -eq 0 ]
  [ "$(started)" = 9,6,8 ]
  for w in "#1: held (label hold)" "#2: held (label hive: in progress)" "#3: held (label hive-ready)" "#4: held (lane wt-a)" "#5: held (lane wt-a)" "#7: held (cloud:trig_a)"; do
    [[ "$output" == *"not dispatched $w"* ]]
  done
}

@test "dispatch: by priority, then age: a newer p1 goes before older p2, p3 and unlabelled issues" {
  ready_issues 1 7
  label 2 priority:p3; label 3 priority:p2; label 5 Priority:P1; label 6 priority:p1; label 7 main-red
  label 4 priority:p3; label 4 priority:p2   # two labels: the higher one counts
  run cyc --workers 7
  [ "$status" -eq 0 ]
  [ "$(started)" = 7,5,6,3,4,2,1 ]
}

@test "route: an issue on hold or held by another engine is neither asked for nor routed" {
  for n in 40 41 42 43; do unrouted "$n"; done
  label 40 "Hive: In Progress"; label 41 hold
  mkdir -p "$T/store/o__r"; printf 'wt-a\twork/42-x\t42\t-\tlocal\tactive\n' >"$T/store/o__r/lanes.tsv"
  run cyc
  [[ "$output" == *"route-request issue #77 supply=0 batch=43"* ]]
  grep -q 'never route an issue carrying one): .*hold, hive: in progress, ' "$FX/calls"
  # issue-route.sh, which triage routes with, refuses them too.
  for l in hold "hive: in progress"; do
    jq -n --arg l "$l" '{state: "open", user: {login: "o"}, labels: [{name: $l}]}' >"$FX/issue"
    printf '#!/usr/bin/env bash\ncase "$*" in *comments*) echo "[]" ;; *) cat "$FX/issue" ;; esac\n' >"$T/bin/gh"
    run env -u ORCHESTRATE_SCRIPTS_DIR ORCHESTRATE_GH_API=rest "$SCRIPTS/issue-route.sh" set --repo o/r --issue 40 --route cloud-ready
    [ "$status" -eq 3 ]
    [[ "$output" == *"issue 40 is labelled $l"* ]]
  done
}

@test "--dry-run says how many workers this pass and the next could start, routing included" {
  # nagz on 2026-12-24: one routed issue, nine to route.
  ready_issues 42 42
  for n in 9 12 32 36 43 44 47 53 55; do unrouted "$n"; done
  run cyc --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"workers: limit 3, 0 in flight; this pass could start 1, the next 2, or up to 3 if running ones end first (0 ready now, 9 more once routed)"* ]]
  run cyc --dry-run --workers 20
  [[ "$output" == *"this pass could start 1, the next 9, or up to 9 if"* ]]
  # A request already out counts as well.
  run cyc
  unrouted 77 route-request cloud-triaging
  run cyc --dry-run
  [[ "$output" == *"request #77 still in flight"* && "$output" == *"9 more once routed)"* ]]
  [ "$(grep -c '^workers:' <<<"$(cyc)")" -eq 0 ]   # a real pass doesn't print it
}

@test "a dispatch GitHub refuses halfway leaves no mark behind, and the pass goes on" {
  ready_issues 1 2
  printf '#!/usr/bin/env bash\necho "gh $*" >>"$FX/calls"\ncase "$*" in *"issues/1/labels -f labels[]=cloud-dispatch") exit 1 ;; *"issues/2/labels -f"*) exit 1 ;; esac\n' >"$T/bin/gh"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"dispatch #1: cloud-dispatch could not be added"*"dispatch #2: cloud-dispatched could not be added"*" dispatched=0 "* ]]
  grep -qxF 'gh api -X DELETE repos/o/r/issues/1/labels/cloud-dispatched' "$FX/calls"
}
