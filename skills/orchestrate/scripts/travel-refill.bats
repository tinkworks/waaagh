#!/usr/bin/env bats
# travel-cycle.sh refill (#666): the routine that keeps enough pull requests in the works, how it backs off
# while nothing changes, and how the orchestrator's pass and it share the work. Helpers:
# travel-cycle-common.bash. Run: bats travel-refill.bats

load travel-cycle-common
bats_require_minimum_version 1.5.0

refill() { "$SCRIPTS/travel-cycle.sh" refill --repo o/r --store "$T/store" --holder cloud-refill:1 "$@"; }
started() { sed -nE 's|^gh api -X POST repos/o/r/issues/([0-9]+)/labels -f labels\[\]=cloud-dispatch$|\1|p' "$FX/calls" | paste -sd, -; }
later() { export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + $1)); }
refills() { awk -F'\t' '$3 == "refill"' "$T/store/o__r/journal.tsv" | wc -l | tr -d ' '; }
draft() { jq -c --argjson n "$1" 'map(if .number == $n then .isDraft = true else . end)' "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"; }
lease() { "$SCRIPTS/travel-store.sh" lease "$@" --store "$T/store" --repo o/r; }

@test "refill: open PRs and workers without one are filled up to the target; drafts and strangers' PRs don't count" {
  ready_issues 1 9
  set_issue 9 '.labels += [{name: "cloud-dispatched"}]'   # a worker with no PR yet
  for n in 50 51 52 53 54; do pr "$n"; done
  draft 53
  by 54 stranger NONE fork
  # 50, 51, 52 and issue 9: four of six.
  run refill
  [ "$status" -eq 0 ]
  [ "$(started)" = 1,2 ]
  [[ "${lines[${#lines[@]}-1]}" == "refill dispatched=2 supply=6 pipeline=6 target=6" ]]
  grep -q '^holder=none ' "$T/store/o__r/LEASE"
}

@test "refill: an issue whose PR is open counts once, and the limit on workers still holds" {
  ready_issues 1 9
  set_issue 9 '.labels += [{name: "cloud-dispatched"}]'
  pr 50 "" work/9-auto
  run refill --target 3
  [ "$(started)" = 1,2 ]
  : >"$FX/calls"
  run refill --target 20
  [ "$(started)" = 1,2 ]   # three workers in flight, 9 among them
}

@test "refill: a full target holds back every issue but main-red, whose fix the open PRs may be waiting for" {
  for n in 50 51 52 53 54 55; do pr "$n"; done
  ready_issues 1 9
  run refill
  [ -z "$(started)" ]
  set_issue 9 '.labels += [{name: "main-red"}]'
  run refill
  [ "$(started)" = 9 ]
  # The limit on workers holds for it too.
  forget_starts; : >"$FX/calls"
  run refill --workers 0
  [ -z "$(started)" ]
}

@test "refill: the target is --target, else the store's refill-target file, else 6; run has none" {
  ready_issues 1 9
  mkdir -p "$T/store/o__r"
  echo '2 # quiet repository' >"$T/store/o__r/refill-target"
  run refill
  [ "$(started)" = 1,2 ]
  forget_starts; : >"$FX/calls"
  run refill --target 1
  [ "$(started)" = 1 ]
  run cyc --target 3
  [ "$status" -eq 2 ]
  run refill --target x
  [ "$status" -eq 2 ]
}

@test "refill: it merges, reviews and repairs nothing, reads no readiness and leaves cloud-tick to the orchestrator" {
  pr 50 cloud-tick
  printf '50\tREADY\t%s\tMERGEABLE\t-\t-\t-\n' "$H40" >"$FX/rows"
  echo 1 >"$FX/main-rc"
  run refill
  [ "$status" -eq 0 ]
  for c in pr-ready.sh main-health.sh app-broker.sh cloud-tick cloud-review cloud-repair main-red; do
    run ! grep -E "^($c|gh .*$c)" "$FX/calls"
  done
}

@test "refill: with nothing changed it runs again after 1, 2, then every 4 hours; a start in between writes nothing" {
  run refill
  [ "$(refills)" -eq 1 ]
  ran=""
  for h in 1 2 3 4 5 6 7 8 9 10 11 12; do
    later 3600
    before=$(git -C "$T/store.git" rev-parse main); : >"$FX/calls"
    run refill
    [ "$status" -eq 0 ]
    if [[ "$output" == *"skipped=unchanged"* ]]; then
      [ "$(git -C "$T/store.git" rev-parse main)" = "$before" ]
      [ "$(calls 'gh ')" -eq 0 ]
    else ran+="$h "; fi
  done
  [ "$ran" = "1 3 7 11 " ]
}

@test "refill: a change runs it at once and starts the waits anew; a CI tick is no change" {
  pr 50
  refill >/dev/null
  later 3600; refill >/dev/null
  later 60
  run refill
  [[ "$output" == *"skipped=unchanged"* ]]
  jq -c 'map(.labels += [{name: "cloud-tick"}])' "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
  run refill
  [[ "$output" == *"skipped=unchanged"* ]]
  ready_issues 1 1
  run refill
  [ "$(started)" = 1 ]
  [[ "$(tail -2 "$T/store/o__r/journal.tsv")" == *"seen="*" idle=0"* ]]
}

@test "refill: a worker slot that frees with time alone runs it, once, though nothing it compares has changed" {
  ready_issues 1 4
  set_issue 4 '.labels += [{name: "cloud-dispatched"}]'
  pr 50 "" work/4-auto
  at() { jq -n --arg t "$(jq -rn --argjson t "$1" '$t | todateiso8601')" '[{event: "labeled", label: {name: "cloud-dispatched"}, created_at: $t}]' >"$FX/events-4.json"; }
  at "$((ORCHESTRATE_NOW - 1800))"
  run refill --workers 1
  [ -z "$(started)" ]   # issue 4 fills the one slot, until 2.5 hours from now
  later 3600
  run refill --workers 1
  [ -z "$(started)" ]
  [[ "$output" != *skipped* ]]
  # The next pass by the back-off is due 3 hours after the first.
  later 3600
  run refill --workers 1
  [[ "$output" == *"skipped=unchanged"* ]]
  later 1800
  run refill --workers 1
  [ "$(started)" = 1 ]
  [[ "$(tail -2 "$T/store/o__r/journal.tsv")" == *" idle=0"* ]]
}

@test "refill: a freed slot that starts nobody is one change, not a pass at every start" {
  ready_issues 4 4
  set_issue 4 '.labels = [{name: "cloud-dispatched"}]'
  pr 50 "" work/4-auto
  jq -n --arg t "$(jq -rn --argjson t "$ORCHESTRATE_NOW" '$t | todateiso8601')" '[{event: "labeled", label: {name: "cloud-dispatched"}, created_at: $t}]' >"$FX/events-4.json"
  ran=""
  refill >/dev/null
  for h in 1 2 3 4 5 6 7 8 9 10; do
    later 3600
    run refill
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped=unchanged"* ]] || ran+="$h "
  done
  # 1 by the back-off, 3 because the slot frees, then 1, 2 and 4 hours after that.
  [ "$ran" = "1 3 4 6 10 " ]
}

@test "refill: open issues that cannot be read are an error, not a change" {
  printf '#!/usr/bin/env bash\nexit 1\n' >"$S/gh-issues.sh"
  run refill
  [ "$status" -eq 3 ]
  [ ! -f "$T/store/o__r/LEASE" ]
}

@test "refill: it asks for routing below twice the empty slots, and not when no slot is empty" {
  for n in 40 41; do unrouted "$n"; done
  ready_issues 1 6
  # Three slots, six ready: enough.
  run refill
  [ "$(calls 'title=Route')" -eq 0 ]
  set_issue 6 '.labels = [{name: "hold"}]'
  forget_starts; : >"$FX/calls"
  run refill
  [ "$(started)" = 1,2,3 ]
  [[ "$output" == *"route-request issue #77 supply=2 batch=40,41"* ]]
  # Full: nothing to route for, though nothing is ready.
  echo '[]' >"$FX/issues.json"; unrouted 40; forget_starts; : >"$FX/calls"
  rm -f "$T/store/o__r/LEASE"
  run refill --workers 0
  [ "$(calls 'title=Route')" -eq 0 ]
}

@test "run leaves dispatch and routing to a live refill routine, and takes them back from a dead one" {
  refill >/dev/null
  ready_issues 1 3; unrouted 40; : >"$FX/calls"
  run cyc
  [ "$status" -eq 0 ]
  [ -z "$(started)" ]
  [ "$(calls 'title=Route')" -eq 0 ]
  [[ "$output" == *"left to the refill routine"* ]]
  later $((6 * 3600 + 60))
  run cyc
  [ "$(started)" = 1,2,3 ]
  [ "$(calls 'title=Route')" -eq 1 ]
}

@test "lease: refill and run wait for each other; refill never waits for its own kind, run a short while" {
  export ORCHESTRATE_LEASE_POLL=0 ORCHESTRATE_LEASE_WAIT=60
  # A sleep that frees the lease: whoever waits gets it on the next try, with no real wait.
  printf '#!/usr/bin/env bash\n[ "$1" = 0 ] || exec /bin/sleep "$@"\necho waited >>"$FX/calls"\n"%s/travel-store.sh" lease release --holder "$(cat "$FX/holder")" --store "%s" --repo o/r >/dev/null\n' "$SCRIPTS" "$T/store" >"$T/bin/sleep"
  chmod +x "$T/bin/sleep"
  echo cloud-run:9 >"$FX/holder"; lease take --holder cloud-run:9 >/dev/null
  run refill
  [[ "$output" != *skipped* ]]
  [ "$(calls waited)" -eq 1 ]
  echo cloud-refill:9 >"$FX/holder"; lease take --holder cloud-refill:9 >/dev/null
  run cyc
  [[ "$output" != *skipped* ]]
  [ "$(calls waited)" -eq 2 ]
  # Its own kind, and a wait that is used up.
  lease take --holder cloud-refill:9 >/dev/null
  pr 60
  run refill
  [[ "$output" == *"skipped=lease-held"* ]]
  [ "$(calls waited)" -eq 2 ]
  ORCHESTRATE_LEASE_WAIT=0 run cyc
  [[ "$output" == *"skipped=lease-held"* ]]
  [ "$(calls waited)" -eq 2 ]
  lease release --holder cloud-refill:9 >/dev/null
  # An event during a pass: its own pass waits for that one, unless the short wait is used up.
  echo cloud-run:9 >"$FX/holder"; lease take --holder cloud-run:9 >/dev/null
  ORCHESTRATE_LEASE_WAIT_OWN=0 run cyc
  [[ "$output" == *"skipped=lease-held"* ]]
  [ "$(calls waited)" -eq 2 ]
  ORCHESTRATE_LEASE_WAIT_OWN=60 run cyc
  [[ "$output" != *skipped* ]]
  [ "$(calls waited)" -eq 3 ]
}

@test "lease: a host that came back while the pass waited keeps the work" {
  export ORCHESTRATE_LEASE_POLL=0 ORCHESTRATE_LEASE_WAIT=60
  ready_issues 1 2
  printf '#!/usr/bin/env bash\n[ "$1" = 0 ] || exec /bin/sleep "$@"\n"%s/travel-store.sh" lease release --holder cloud-run:9 --store "%s" --repo o/r >/dev/null\n"%s/travel-store.sh" set-mode local --store "%s" --repo o/r >/dev/null\n' "$SCRIPTS" "$T/store" "$SCRIPTS" "$T/store" >"$T/bin/sleep"
  chmod +x "$T/bin/sleep"
  lease take --holder cloud-run:9 >/dev/null
  run refill
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped=mode-local"* ]]
  [ -z "$(started)" ]
  grep -q '^holder=none ' "$T/store/o__r/LEASE"
}

@test "refill: a local mode skips it, and --dry-run writes nothing" {
  ready_issues 1 2
  before=$(git -C "$T/store.git" rev-parse main)
  run refill --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"would gh api -X POST repos/o/r/issues/1/labels -f labels[]=cloud-dispatch"* ]]
  [ -z "$(started)" ]
  [ "$(git -C "$T/store.git" rev-parse main)" = "$before" ]
  "$SCRIPTS/travel-store.sh" set-mode local --store "$T/store" --repo o/r >/dev/null
  run refill
  [[ "$output" == "refill dispatched=0 supply=0 pipeline=0 target=6 skipped=mode-local" ]]
}
