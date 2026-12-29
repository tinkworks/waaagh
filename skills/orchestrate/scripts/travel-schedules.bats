#!/usr/bin/env bats
# travel-cycle.sh step 2b: an issue for each red scheduled workflow. Helpers: travel-cycle-common.bash.

load travel-cycle-common

red_runs() { # "<run> <name>"...: what schedule-health.sh answers
  { local r; for r in "$@"; do printf 'red\t%s\tfailure\t2026-11-20T04:00:00Z\t%s\n' "${r%% *}" "${r#* }"; done; echo "schedules red checked=9 red=$#"; } >"$FX/schedules"
  stub schedule-health.sh 'cat "$FX/schedules"; exit 1'
}
later() { export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + $1 * 3600)); : >"$FX/calls"; }
issue() { # N TITLE [LABEL]...
  [ -f "$FX/issues.json" ] || echo '[]' >"$FX/issues.json"
  jq --argjson n "$1" --arg t "$2" '. + [{number: $n, title: $t, updatedAt: "2026-11-20T18:00:00Z", labels: (["schedule-red"] + $ARGS.positional | map({name: .}))}]' --args "${@:3}" \
    <"$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
}
triaged() { calls "issues/$1/labels -f labels[]=cloud-triage"; }

@test "schedules: a red one gets an issue of its own with cloud-triage, and the same run never a second" {
  red_runs "501 Generated SQL"
  run cyc
  [ "$status" -eq 0 ]
  grep -q '^gh api -X POST repos/o/r/issues -f title=Scheduled workflow is red: Generated SQL -f body=' "$FX/calls"
  grep -q 'actions/runs/501$' "$FX/calls"
  grep -q ' -f labels\[\]=schedule-red --jq .number$' "$FX/calls"
  [ "$(triaged 77)" -eq 1 ]
  [[ "$output" == *"schedule-red issue #77 run=501 (Generated SQL)"* ]] || { echo "$output"; false; }
  # Looked at every 6 hours only.
  later 5; run cyc
  [ "$(calls schedule-health.sh)" -eq 0 ]
  # The issue is closed and the workflow has not run again: nothing. It fails again: a new issue.
  later 2; run cyc
  [ "$(calls schedule-health.sh)" -eq 1 ]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  later 7; red_runs "502 Generated SQL"; run cyc
  [ "$(calls 'issues -f title=')" -eq 1 ]
}

@test "schedules: an open issue is asked for again after 7 days, and not while somebody has it" {
  red_runs "501 Fuzz"; run cyc
  issue 77 "Scheduled workflow is red: Fuzz"
  later 24; red_runs "502 Fuzz"; run cyc
  [ "$(calls repos/o/r/issues)" -eq 0 ]
  later 150; red_runs "503 Fuzz"; run cyc
  grep -q '^gh api -X POST repos/o/r/issues/77/comments -f body=' "$FX/calls"
  [ "$(triaged 77)" -eq 1 ]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  # The same run, however old: no.
  later 200; run cyc
  [ "$(triaged 77)" -eq 0 ]
  for l in cloud-ready cloud-dispatched Needs-Decision needs-local:mac hold; do
    rm "$FX/issues.json"; issue 77 "Scheduled workflow is red: Fuzz" "$l"
    later 200; red_runs "504 Fuzz"; run cyc
    [ "$(triaged 77)" -eq 0 ] || { echo "$l"; false; }
  done
}

@test "schedules: a triage nobody finished is taken off after 3 hours and asked for again, without a comment" {
  red_runs "501 Fuzz"; run cyc
  issue 77 "Scheduled workflow is red: Fuzz" cloud-triaging
  later 7; run cyc
  grep -qxF 'gh api -X DELETE repos/o/r/issues/77/labels/cloud-triaging' "$FX/calls"
  [ "$(triaged 77)" -eq 0 ]
  rm "$FX/issues.json"; issue 77 "Scheduled workflow is red: Fuzz"
  later 7; run cyc
  [ "$(triaged 77)" -eq 1 ] || { echo "$output"; false; }
  [ "$(calls 'issues/77/comments')" -eq 0 ]
}

@test "schedules: a refused label is tried again at the next look, on the same issue" {
  red_runs "501 Fuzz"
  printf '#!/usr/bin/env bash\necho "gh $*" >>"$FX/calls"\ncase "$*" in *"labels[]=cloud-triage"*) exit 1 ;; *"repos/o/r/issues -f title="*) echo 77 ;; esac\n' >"$T/bin/gh"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"cloud-triage could not be added to #77"* ]]
  issue 77 "Scheduled workflow is red: Fuzz"
  later 7; run cyc
  [ "$(triaged 77)" -eq 1 ]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  [ "$(calls 'issues/77/comments')" -eq 0 ]
}

@test "schedules: at most three a pass; a list of issues that can't be read files nothing and is read again" {
  red_runs "1 A" "2 B" "3 C" "4 D"
  run cyc
  [ "$(calls 'issues -f title=')" -eq 3 ]
  later 7
  stub gh-issues.sh '[ "$1" != prs-open ] || { echo "[]"; exit 0; }; exit 5'
  red_runs "9 E"; run cyc
  [ "$(calls 'issues -f title=')" -eq 0 ]
  [[ "$output" == *"schedules: unreadable; the next pass tries again"* ]] || { echo "$output"; false; }
  : >"$FX/calls"; run cyc
  [ "$(calls schedule-health.sh)" -eq 1 ]
}

@test "schedules: unknown files nothing, --schedule-hours 0 and refill never look, --dry-run only says it" {
  stub schedule-health.sh 'echo "unknown the workflow list is unreadable"; exit 2'
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  red_runs "501 Fuzz"; : >"$FX/calls"
  run cyc --schedule-hours 0
  run "$SCRIPTS/travel-cycle.sh" refill --repo o/r --store "$T/store" --holder cloud-refill:1
  [ "$(calls schedule-health.sh)" -eq 0 ]
  run cyc --dry-run
  [[ "$output" == *"would file or label the schedule-red issue for run 501 (Fuzz)"* ]] || { echo "$output"; false; }
  [ "$(calls 'gh api -X')" -eq 0 ]
}

@test "schedules: this pass does not dispatch an issue whose triage it asked for, nor a red main's" {
  echo 1 >"$FX/main-rc"; echo 'red abc1234 CI=failure(111)' >"$FX/health"
  jq -n '[{number: 70, title: "main is red: CI", labels: [{name: "main-red"}, {name: "cloud-ready"}]}]' >"$FX/issues.json"
  issue 71 "Scheduled workflow is red: Fuzz"
  set_issue 71 '.labels += [{name: "Cloud-later"}]'
  red_runs "501 Fuzz"
  run cyc
  [ "$(triaged 70)" -eq 1 ]
  [ "$(triaged 71)" -eq 1 ]
  [ "$(calls 'labels[]=cloud-dispatch')" -eq 0 ] || { cat "$FX/calls"; false; }
}
