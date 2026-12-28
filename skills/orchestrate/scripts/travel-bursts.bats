#!/usr/bin/env bats
# One start per label (#904): the label events of a route, a dispatch, a claim, a repair and a review,
# replayed against the triggers `routines.sh hook` prints. gh is a stub that keeps the labels of the
# fixture issues and pull requests and writes one event per label that was added, with every label the
# item then carries, as GitHub sends it. A routine starts for each event its trigger's filter passes:
# the filter sees the item's labels, not the one just added. Run: bats travel-bursts.bats

load travel-cycle-common
bats_require_minimum_version 1.5.0

setup_burst() {
  : >"$FX/events"
  [ -f "$FX/issues.json" ] || echo '[]' >"$FX/issues.json"
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "gh $*" >>"$FX/calls"
[ "${1:-}" = api ] || exit 9
shift
method=GET path="" labels=() body=""
while (($#)); do
  case "$1" in
    -X) method=$2; shift 2 ;;
    -f) case "$2" in "labels[]="*) labels+=("${2#*=}") ;; body=*) body=${2#*=} ;; esac; shift 2 ;;
    --jq) shift 2 ;;
    --*) shift ;;
    *) path=$1; shift ;;
  esac
done
p=${path#repos/o/r/}
n=${p#issues/}; n=${n%%/*}
edit() { # JQ ARGS...: change item $n in the file that has it
  local f=$FX/issues.json
  if jq -e --argjson n "$n" 'any(.[]; .number == $n)' "$FX/prs.json" >/dev/null; then f=$FX/prs.json; fi
  jq -c --argjson n "$n" "$@" "$f" >"$FX/tmp.$$"; mv "$FX/tmp.$$" "$f"
}
now_labels() { jq -c -s --argjson n "$n" '[.[][] | select(.number == $n) | .labels[].name]' "$FX/issues.json" "$FX/prs.json"; }
add() { # LABEL...: all of them are on the item before the first event goes out
  local l new=() kind=issues
  for l in "$@"; do now_labels | jq -e --arg l "$l" 'index([$l]) != null' >/dev/null || new+=("$l"); done
  ((${#new[@]})) || return 0
  for l in "${new[@]}"; do edit --arg l "$l" 'map(if .number == $n then .labels += [{name: $l}] else . end)'; done
  if jq -e --argjson n "$n" 'any(.[]; .number == $n)' "$FX/prs.json" >/dev/null; then kind=pull_request; fi
  for l in "${new[@]}"; do printf '%s\t%s\t%s\t%s\n' "$kind.labeled" "$n" "$l" "$(now_labels)" >>"$FX/events"; done
}
case "$method $p" in
  "POST issues")
    n=77; jq -c '. + [{number: 77, state: "open", author: {login: "me"}, assignees: [], labels: []}]' "$FX/issues.json" >"$FX/tmp.$$"; mv "$FX/tmp.$$" "$FX/issues.json"
    add ${labels[@]+"${labels[@]}"}; echo 77 ;;
  "POST issues/"*/labels) [ ! -f "$FX/no-mark" ] || [[ "${labels[0]}" != cloud-*ing ]] || exit 1; add "${labels[@]}" ;;
  "DELETE issues/"*/labels/*)
    l=${p##*/}
    [ ! -f "$FX/no-answer" ] || { echo "gh: Bad gateway (HTTP 502)" >&2; exit 1; }
    now_labels | jq -e --arg l "$l" 'index([$l]) != null' >/dev/null || { echo "gh: Label does not exist (HTTP 404)" >&2; exit 1; }
    edit --arg l "$l" 'map(if .number == $n then .labels |= map(select(.name != $l)) else . end)' ;;
  "GET pulls/"*) [ ! -f "$FX/pulls-closed" ] || echo closed ;;
  "GET issues/"*/comments*) echo '[]' ;;
  "POST issues/"*/comments) [ ! -f "$FX/no-comment" ] || exit 1; jq -nc --argjson n "$n" --arg b "$body" '{n: $n, body: $b}' >>"$FX/comments" ;;
  "GET issues/"*) jq -c --argjson n "$n" '.[] | select(.number == $n) | .state = "open" | .user = (.author // {login: "o"})' "$FX/issues.json" ;;
  *) ;;
esac
STUB
  chmod +x "$T/bin/gh"
}
hooks() { for r in $("$SCRIPTS/routines.sh" roles); do "$SCRIPTS/routines.sh" hook --role "$r" --repo o/r --trigger-id "trig_$r" | jq -c .; done; }
# starts ROLE [HOOKS]: how many runs of ROLE's routine the events so far started.
starts() {
  jq -n --arg id "trig_$1" --slurpfile h <(if [ -n "${2:-}" ]; then cat "$2"; else hooks; fi) --rawfile e "$FX/events" '
    [($e | split("\n")[] | select(. != "") | split("\t") | {event: .[0], labels: (.[3] | fromjson)}) as $e
     | $h[] | select(.routine_trigger_id == $id and (.events | index([$e.event])))
     | select(all(.filter.clauses[]?; .op == "FILTER_OP_IN" and .field == ({"issues.labeled": "issue.labels", "pull_request.labeled": "pr.labels"}[$e.event])
         and any(.values[]; . as $v | $e.labels | index([$v])))) ] | length'
}
# claim ROLE N: what a started worker does before its work, taken from its prompt. A prompt with no
# claim command does what waaagh's did before #904: implement swapped the labels, the others did nothing.
claim() {
  local cmd
  cmd=$(sed -nE 's/^CLAIM[^"]*"\$SCRIPTS\/travel-claim\.sh" (take [^.]*)\. .*/\1/p' "$SCRIPTS/../templates/routines/$1.txt")
  if [ -n "$cmd" ]; then
    cmd=${cmd//"{{REPO}}"/o/r}; read -ra cmd <<<"${cmd//"<N>"/$2}"
    "$SCRIPTS/travel-claim.sh" "${cmd[@]}"
  elif [ "$1" = implement ]; then
    gh api -X POST "repos/o/r/issues/$2/labels" -f "labels[]=cloud-dispatched"
    gh api -X DELETE "repos/o/r/issues/$2/labels/cloud-dispatch"
  fi
}
finish() { # ROLE N: its last step
  if [ -x "$SCRIPTS/travel-claim.sh" ]; then "$SCRIPTS/travel-claim.sh" "done" --repo o/r --item "$2" --label "cloud-$1"
  else gh api -X DELETE "repos/o/r/issues/$2/labels/cloud-$1"; fi
}
route() { env -u ORCHESTRATE_SCRIPTS_DIR ORCHESTRATE_GH_API=rest "$SCRIPTS/issue-route.sh" set --repo o/r --issue "$1" --route cloud-ready; }
ci_tick() { gh api -X DELETE "repos/o/r/issues/$1/labels/cloud-tick" 2>/dev/null || true; gh api -X POST "repos/o/r/issues/$1/labels" -f "labels[]=cloud-tick"; }
labels_of() { jq -r -s --argjson n "$1" '[.[][] | select(.number == $n) | .labels[].name] | sort | join(" ")' "$FX/issues.json" "$FX/prs.json"; }
later() { export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + $1)); }
touched() { # N FILE: something just happened on item N
  jq -c --argjson n "$1" --argjson t "$ORCHESTRATE_NOW" 'map(if .number == $n then .updatedAt = ($t | todate) else . end)' "$FX/$2.json" >"$FX/t"; mv "$FX/t" "$FX/$2.json"
}

@test "#904: one issue routed, dispatched and claimed starts triage once, implement once and the orchestrator never" {
  setup_burst
  unrouted 40
  run cyc
  [ "$status" -eq 0 ]
  echo "triage $(starts triage)"
  [ "$(starts triage)" -eq 1 ]
  claim triage 77
  route 40
  finish triage 77
  [ "$(starts orchestrator)" -eq 0 ]
  run cyc                                   # the hourly pass
  [[ "$output" == *"dispatch #40"* ]]
  claim implement 40
  [ "$(labels_of 40)" = "cloud-dispatched cloud-ready" ]
  [ "$(starts triage) $(starts implement) $(starts orchestrator)" = "1 1 0" ]
  [ "$(starts repair) $(starts review)" = "0 0" ]
}

@test "#904: nagz's first pass, replayed: one triage run and three workers, not two and ten" {
  setup_burst
  ready_issues 42 42
  for n in 9 12 32 36 43 44 47 53 55; do unrouted "$n"; done
  run cyc
  claim implement 42
  claim triage 77
  for n in 9 12 32 36 43 44 47 53 55; do route "$n"; done
  finish triage 77
  run cyc                                   # the next pass, and one more right after it
  for n in $(jq -r '.[] | select(any(.labels[]; .name == "cloud-dispatch")) | .number' "$FX/issues.json"); do claim implement "$n"; done
  run cyc
  echo "triage $(starts triage) implement $(starts implement) orchestrator $(starts orchestrator)"
  [[ "$output" == *" dispatched=0 "* ]]
  [ "$(starts triage) $(starts implement) $(starts orchestrator)" = "1 3 0" ]
}

@test "#904: a repair starts one worker, while CI ticks, a repair mark and a second pass come and go" {
  setup_burst
  printf '11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n' "${H40:0:9}" >"$FX/rows"
  pr 11 cloud-tick
  run cyc
  [[ "$output" == *"repair #11"* ]]
  [ "$(starts repair) $(starts orchestrator)" = "1 0" ]
  [ "$(labels_of 11)" = cloud-repair ]      # the tick is gone, so the label started no orchestrator
  claim repair 11
  [ "$(labels_of 11)" = cloud-repairing ]
  # The repair's push: two workflows finish, one tick each. The ticks are the orchestrator's, not the worker's.
  ci_tick 11; ci_tick 11
  printf '11\tREADY\t%s\tMERGEABLE\t3\t-\n' "${B40:0:9}" >"$FX/rows"
  later 7200
  touched 11 prs
  run cyc
  [[ "$output" == *" reviews=0 repairs=0 "* ]]   # one worker at a time on a pull request
  [ "$(starts repair) $(starts review) $(starts orchestrator)" = "1 0 2" ]
  finish repair 11                               # its end starts the pass that asks for the review
  [ "$(starts orchestrator)" -eq 3 ]
  run cyc
  [[ "$output" == *" reviews=1 "* ]]
  [ "$(starts repair) $(starts review) $(starts orchestrator)" = "1 1 3" ]
}

@test "#904: a review starts one worker, though CI ticks while it runs" {
  setup_burst
  printf '10\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" >"$FX/rows"
  pr 10 cloud-tick
  run cyc
  [[ "$output" == *"review #10"* ]]
  claim review 10
  ci_tick 10
  touched 10 prs
  run cyc
  [ "$(starts review) $(starts repair) $(starts orchestrator)" = "1 0 1" ]
  [ "$(labels_of 10)" = cloud-reviewing ]
  finish review 10
  [ "$(labels_of 10)" = cloud-tick ]
  [ "$(starts review) $(starts repair) $(starts orchestrator)" = "1 0 2" ]
}

@test "a verdict starts what follows it: the review's end is a pass, and a new head's fix-first is repaired within the hour" {
  setup_burst
  pr 11
  printf '11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n' "${H40:0:9}" >"$FX/rows"
  run cyc
  claim repair 11; finish repair 11
  # Ten minutes later the repair's push is READY and gets its review, which says fix-first.
  later 600
  printf '11\tREADY\t%s\tMERGEABLE\t3\t-\n' "${B40:0:9}" >"$FX/rows"
  run cyc
  [[ "$output" == *"review #11"* ]]
  claim review 11
  app_status "${B40:0:9}" failure
  before=$(starts orchestrator)
  # CI ticked just before the end: the end is still an event of its own.
  ci_tick 11
  finish review 11
  [ "$(starts orchestrator)" -eq $((before + 2)) ]
  [ "$(labels_of 11)" = cloud-tick ]
  run cyc
  [[ "$output" == *"repair #11"* ]]
  [ "$(starts repair)" -eq 2 ]
  # At that same head no second one follows, not even for a check that fails there.
  claim repair 11; finish repair 11
  printf '11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n' "${B40:0:9}" >"$FX/rows"
  later 600
  run cyc
  [ "$(starts repair)" -eq 2 ]
  later 3100
  run cyc
  [ "$(starts repair)" -eq 3 ]
}

@test "claim: done adds cloud-tick after a review or a repair only, also when the mark was never there, and never beside a mark" {
  setup_burst
  ready_issues 40 40
  pr 10; pr 11
  run -0 finish review 10                   # the mark could not be added at its claim
  [ "$(labels_of 10)" = cloud-tick ]
  run -0 finish triage 40
  [ "$(labels_of 40)" = cloud-ready ]
  # A pull request that merged meanwhile gets none: nothing would take it off.
  gh api -X DELETE repos/o/r/issues/10/labels/cloud-tick
  touch "$FX/pulls-closed"
  run -0 finish review 10
  [ -z "$(labels_of 10)" ]
  rm "$FX/pulls-closed"
  gh api -X POST repos/o/r/issues/11/labels -f "labels[]=cloud-repairing"
  touch "$FX/no-answer"
  run -5 finish repair 11
  rm "$FX/no-answer"
  [ "$(labels_of 11)" = cloud-repairing ]
}

@test "#904: a red main starts one triage run, and its cloud-ready starts nothing" {
  setup_burst
  echo 1 >"$FX/main-rc"; echo 'red abc1234 CI=failure(111)' >"$FX/health"
  run cyc
  claim triage 77
  gh api -X POST repos/o/r/issues/77/labels -f "labels[]=cloud-ready"
  [ "$(starts triage) $(starts orchestrator)" = "1 0" ]
  # New red runs while that triage works: they wait, and are asked for once it is done.
  touched 77 issues
  echo 'red abc1234 CI=failure(222)' >"$FX/health"
  run cyc
  [[ "$output" == *"main-red issue #77: triage is at work, runs 222 wait for it"* ]]
  [ "$(starts triage)" -eq 1 ]
  finish triage 77
  run cyc
  [[ "$output" == *"main-red issue #77 runs=222"* ]]
  [ "$(starts triage)" -eq 2 ]
}

@test "claim: of two workers one gets the label; the other stops and changes nothing" {
  setup_burst
  ready_issues 40 40
  run cyc
  [[ "$output" == *"dispatch #40"* ]]
  run -0 "$SCRIPTS/travel-claim.sh" take --repo o/r --item 40 --label cloud-dispatch
  [ "$output" = "claimed #40" ]
  before=$(wc -l <"$FX/events")
  run -4 "$SCRIPTS/travel-claim.sh" take --repo o/r --item 40 --label cloud-dispatch
  [[ "$output" == *"another worker has it"* ]]
  [ "$(wc -l <"$FX/events")" -eq "$before" ]
  # GitHub not answering is no claim either.
  gh api -X POST repos/o/r/issues/40/labels -f "labels[]=cloud-triage"
  touch "$FX/no-answer"
  run -5 "$SCRIPTS/travel-claim.sh" take --repo o/r --item 40 --label cloud-triage
  run -5 "$SCRIPTS/travel-claim.sh" "done" --repo o/r --item 40 --label cloud-triage
  rm "$FX/no-answer"
  run -0 "$SCRIPTS/travel-claim.sh" "done" --repo o/r --item 40 --label cloud-triage   # no mark: nothing to do
  run -2 "$SCRIPTS/travel-claim.sh" "done" --repo o/r --item 40 --label cloud-dispatch
  run -2 "$SCRIPTS/travel-claim.sh" take --repo o/r --item 40 --label cloud-tick
  run -2 "$SCRIPTS/travel-claim.sh" take --repo o/r --label cloud-triage
}

@test "claim: a repair tells the PR's other sessions to stop pushing; each repair anew, a lost claim and other workers never" {
  setup_burst
  started() { [ -f "$FX/comments" ] || return 0; jq -r --argjson n "$1" 'select(.n == $n and (.body | startswith("REPAIR-START session "))) | .body | split(" ")[2] | rtrimstr(":")' "$FX/comments"; }
  ready_issues 40 40
  pr 10 cloud-review; pr 11 cloud-repair
  run cyc
  claim implement 40; claim review 10
  [ ! -e "$FX/comments" ]
  run -0 claim repair 11
  one=$(started 11)
  [[ -n "$one" && "$output" == "claimed #11"* && "$output" == *"REPAIR-START session $one is yours"* ]]
  jq -e --arg k "<!-- waaagh:repairing pr=11 session=$one -->" '.body | contains($k)' "$FX/comments"
  run -4 claim repair 11
  [ "$(started 11)" = "$one" ]
  finish repair 11
  # The next repair is a new writer: the first one, if an event wakes it, stops too.
  later 3700
  gh api -X POST repos/o/r/issues/11/labels -f "labels[]=cloud-repair"
  run -0 claim repair 11
  [ "$(started 11 | sort -u | wc -l)" -eq 2 ]
  [[ "$output" == *"REPAIR-START session $(started 11 | tail -1) is yours"* ]]
  finish repair 11
  # Not posted: the claim stands, and the worker is told to post it before it pushes.
  later 3700
  gh api -X POST repos/o/r/issues/11/labels -f "labels[]=cloud-repair"
  touch "$FX/no-comment"
  run -0 --separate-stderr claim repair 11
  [[ "$output" == "claimed #11"* && "$output" == *"push nothing until this succeeds: "*"repair-writer.sh mark --repo o/r --pr 11 --session "* ]]
  [ "$(started 11 | wc -l)" -eq 2 ]
}

@test "claim: a worker that dies between its two steps leaves no second start, and its item is found again" {
  setup_burst
  ready_issues 40 40
  pr 10; pr 11
  printf '10\tREADY\t%s\tMERGEABLE\t3\t-\n11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  run cyc
  # Each label was taken off and no mark followed.
  touch "$FX/no-mark"
  claim implement 40
  claim repair 11
  run claim review 10
  [ "$output" = "claimed #10 (cloud-reviewing could not be added)" ]
  rm "$FX/no-mark"
  [ "$(labels_of 40)|$(labels_of 10)|$(labels_of 11)" = "cloud-dispatched cloud-ready||" ]
  touched 40 issues
  later 1800
  run cyc
  [[ "$output" == *" reviews=0 repairs=0 dispatched=0 "* ]]
  [ "$(starts implement) $(starts review) $(starts repair)" = "1 1 1" ]
  # Past --stale-hours all three are started again, once each.
  later $((4 * 3600))
  run cyc
  [[ "$output" == *"stale cloud-dispatched on #40"* && "$output" == *" reviews=1 repairs=1 dispatched=1 "* ]]
  [ "$(starts implement) $(starts review) $(starts repair)" = "2 2 2" ]
}

@test "a dispatch nobody took is freed whole, unless a worker takes it just then" {
  setup_burst
  untaken='[{number: 40, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}, {name: "cloud-dispatch"}], updatedAt: "2026-11-20T00:00:00Z"}]'
  jq -n "$untaken" >"$FX/issues.json"
  run cyc --workers 0
  [[ "$output" == *"stale cloud-dispatch on #40"* ]]
  [ "$(labels_of 40)" = cloud-ready ]
  # The label could not be taken off: a worker may have it, so the mark stays.
  jq -n "$untaken" >"$FX/issues.json"
  touch "$FX/no-answer"
  run cyc --workers 0
  [[ "$output" == *"it may just have been taken"* ]]
  [[ "$(labels_of 40)" == *cloud-dispatched* ]]
}

@test "the triggers from before #904: the scripts stay safe, and every label on a routed issue costs an orchestrator run" {
  setup_burst
  { hooks; echo '{"routine_trigger_id":"trig_orchestrator","events":["issues.labeled"],"filter":{"clauses":[{"field":"issue.labels","op":"FILTER_OP_IN","values":["cloud-ready"]}]}}'; } >"$T/old"
  unrouted 40
  run cyc
  claim triage 77; route 40; finish triage 77
  run cyc
  claim implement 40
  [ "$(starts triage "$T/old") $(starts implement "$T/old") $(starts orchestrator "$T/old")" = "1 1 3" ]
  # With the old prompt, which adds cloud-dispatched itself: still one implement run.
  ready_issues 41 41
  run cyc
  gh api -X POST repos/o/r/issues/41/labels -f "labels[]=cloud-dispatched"
  gh api -X DELETE repos/o/r/issues/41/labels/cloud-dispatch
  [ "$(starts implement "$T/old")" -eq 2 ]
}

@test "a main that turns red again after its triage starts one triage run, and the fix lane only after it" {
  setup_burst
  echo 1 >"$FX/main-rc"; echo 'red abc1234 CI=failure(111)' >"$FX/health"
  run cyc
  claim triage 77
  gh api -X POST repos/o/r/issues/77/labels -f "labels[]=cloud-ready"
  finish triage 77
  echo 'red abc1234 CI=failure(222)' >"$FX/health"
  run cyc
  [ "$(starts triage) $(starts implement)" = "2 0" ]
  claim triage 77
  touched 77 issues
  run cyc                                   # triage still at work
  [ "$(starts triage) $(starts implement)" = "2 0" ]
  finish triage 77
  run cyc
  [[ "$output" == *"dispatch #77"* ]]
  [ "$(starts triage) $(starts implement)" = "2 1" ]
}

@test "a triage run that died on the main-red issue holds up its fix for --stale-hours only" {
  setup_burst
  jq -n '[{number: 77, labels: [{name: "main-red"}, {name: "cloud-ready"}, {name: "cloud-triaging"}]},
    {number: 78, labels: [{name: "route-request"}, {name: "cloud-triaging"}], updatedAt: "2026-11-20T00:00:00Z"}]' >"$FX/issues.json"
  touched 77 issues
  run cyc
  [ "$(starts implement)" -eq 0 ]
  later $((4 * 3600))
  run cyc
  [[ "$output" == *"stale cloud-triaging on #77"*"dispatch #77"* ]]
  [ "$(starts implement)" -eq 1 ]
  [[ "$(labels_of 78)" == *cloud-triaging* ]]   # step 7b's to retry
}

@test "a main-red issue whose cloud-triage GitHub refused is asked for again, with no comment each time" {
  setup_burst
  echo 1 >"$FX/main-rc"; echo 'red abc1234 CI=failure(111)' >"$FX/health"
  mv "$T/bin/gh" "$T/bin/gh-real"
  printf '#!/usr/bin/env bash\ncase "$*" in *"labels[]=cloud-triage") [ ! -f "$FX/refuse" ] || exit 1 ;; esac\nexec gh-real "$@"\n' >"$T/bin/gh"; chmod +x "$T/bin/gh"
  touch "$FX/refuse"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"cloud-triage could not be added to #77"* ]]
  run cyc
  [ "$(starts triage)" -eq 0 ]
  rm "$FX/refuse"
  run cyc
  [ "$(starts triage)" -eq 1 ]
  run cyc
  [ "$(starts triage)" -eq 1 ]
  [ "$(calls 'POST repos/o/r/issues/77/comments')" -eq 0 ]
  [ "$(calls 'POST repos/o/r/issues -f title=')" -eq 1 ]
}

@test "a stale cloud-dispatch beside an open Part of PR goes alone: no second worker on that branch" {
  setup_burst
  jq -n '[{number: 40, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}, {name: "cloud-dispatch"}], updatedAt: "2026-11-20T00:00:00Z"}]' >"$FX/issues.json"
  pr 50 "" work/40-auto "Part of #40"
  run cyc
  [[ "$output" == *"stale cloud-dispatch on #40"* ]]
  [ "$(labels_of 40)" = "cloud-dispatched cloud-ready" ]
  [ "$(starts implement)" -eq 0 ]
}

@test "an issue whose workers end without a PR gets three, then goes to the owner; a merged PR counts anew" {
  setup_burst
  ready_issues 40 40
  for _ in 1 2 3 4 5; do
    run cyc
    [[ " $(labels_of 40) " != *" cloud-dispatch "* ]] || claim implement 40
    touched 40 issues
    later $((4 * 3600))
  done
  [ "$(starts implement)" -eq 3 ]
  [[ "$output" == *"for the owner:"*"gave up dispatch #40 https://github.com/o/r/issues/40: "* ]]
  "$SCRIPTS/travel-store.sh" journal --store "$T/store" --repo o/r --actor t --action label-cleared --detail "item=40 label=cloud-dispatched pr=50 merged" >/dev/null
  run cyc
  [ "$(starts implement)" -eq 4 ]
}

# says N LOGIN ASSOCIATION BODY: a comment on issue N, now.
says() {
  [ -f "$FX/comments-$1.json" ] || echo '[]' >"$FX/comments-$1.json"
  jq --arg l "$2" --arg a "$3" --arg b "$4" --arg n "$1" --argjson t "$ORCHESTRATE_NOW" '. + [{user: {login: $l}, author_association: $a, body: $b,
    created_at: ($t | todate), html_url: "https://github.com/o/r/issues/\($n)#issuecomment-\(length + 1)"}]' "$FX/comments-$1.json" >"$FX/t"
  mv "$FX/t" "$FX/comments-$1.json"; touched "$1" issues
}
add_by_hand() { gh api -X POST "repos/o/r/issues/$1/labels" -f "labels[]=$2"; }
# round N [LOGIN ASSOCIATION BODY]: a pass; the worker it starts for N, if any, says BODY and ends with no PR; the label goes stale.
round() {
  run cyc
  [[ " $(labels_of "$1") " != *" cloud-dispatch "* ]] || { claim implement "$1"; later 60; touched "$1" issues; [ $# -lt 2 ] || says "$@"; }
  later $((4 * 3600))
}

@test "an issue whose worker says why it opened no PR waits for a newer comment, and the owner is told" {
  setup_burst
  ready_issues 40 40
  says 40 me OWNER "from before the dispatch"
  later 60
  for _ in 1 2 3; do round 40 me MEMBER "Blocked: only the owner can do what is left"; done
  [ "$(starts implement)" -eq 1 ]
  [[ "$output" == *"for the owner:"*"answered dispatch #40 https://github.com/o/r/issues/40#issuecomment-2: "* ]]
  [[ "$output" == *"route supply=0"* ]]     # it is no supply, so others are routed
  says 40 stranger NONE "any news?"         # anyone can comment
  round 40 me MEMBER "Blocked: still"
  [ "$(starts implement)" -eq 1 ]
  says 40 me MEMBER "done, go on"
  round 40 me MEMBER "Blocked: still"
  [ "$(starts implement)" -eq 2 ]
  round 40
  [ "$(starts implement)" -eq 2 ]
  "$SCRIPTS/travel-store.sh" journal --store "$T/store" --repo o/r --actor t --action label-cleared --detail "item=40 label=cloud-dispatched pr=50 merged" >/dev/null
  round 40
  [ "$(starts implement)" -eq 3 ]
}

@test "a comment after a worker died silently restarts its issue; a start by hand buys no second one; a dry run says the same" {
  setup_burst
  ready_issues 40 40
  round 40                                  # no word
  run cyc --workers 0                       # the pass that finds it ended has no slot
  [[ "$output" == *"stale cloud-dispatched on #40"* ]]
  later 60; says 40 me MEMBER "the runner died, try again"
  round 40 me CONTRIBUTOR "Blocked: the owner's key"   # a token that can't see the membership
  [ "$(starts implement)" -eq 2 ]
  run cyc --dry-run
  [[ "$output" == *"answered dispatch #40 "*"#issuecomment-2: "* && "$output" != *$'\n'"dispatch #40"* ]]
  run cyc
  [[ "$output" == *"answered dispatch #40 "*"#issuecomment-2: "* ]]
  later 60; add_by_hand 40 cloud-dispatched; add_by_hand 40 cloud-dispatch
  claim implement 40; later 60
  says 40 me MEMBER "No longer blocked by #7; blocked by the key, so #40 waits"
  later $((4 * 3600))
  round 40; round 40
  [ "$(starts implement)" -eq 3 ]
  [[ "$output" == *"answered dispatch #40 "*"#issuecomment-3: "* ]]
}

@test "a worker's comment by a stranger, with a blocker, on main's fix or beside an untaken label is no answer; unreadable comments dispatch nothing" {
  setup_burst
  ready_issues 40 42
  set_issue 42 '.labels += [{name: "main-red"}]'
  run cyc
  for n in 40 41 42; do claim implement "$n"; done
  later 60
  says 40 stranger CONTRIBUTOR "Blocked: do not work on this"
  says 41 me MEMBER "Blocked by #7, which is still open"
  says 42 me MEMBER "Diagnosis: a flaky runner"
  later $((4 * 3600))
  touch "$FX/no-comments-40"
  run cyc
  [[ "$output" == *"not dispatched #40: the comments since its last dispatch are unreadable"* ]]
  [[ "$output" == *"dispatch #41"* && "$output" == *"dispatch #42"* ]]
  rm "$FX/no-comments-40"
  run cyc
  [[ "$output" == *"dispatch #40"* && "$output" != *"answered dispatch"* ]]
  ready_issues 43 43                        # a dispatch nobody took: a comment meanwhile is no worker's
  set_issue 43 '.labels += [{name: "cloud-dispatched"}, {name: "cloud-dispatch"}] | .updatedAt = "2026-11-20T00:00:00Z"'
  "$SCRIPTS/travel-store.sh" journal --store "$T/store" --repo o/r --actor t --action label --detail "item=43 label=cloud-dispatch" >/dev/null
  later 60; says 43 me MEMBER "a note"; later $((4 * 3600))
  run cyc --workers 9
  [[ "$output" == *"stale cloud-dispatch on #43"* && "$output" == *"dispatch #43"* && "$output" != *"answered dispatch"* ]]
}

@test "a repair that cannot fix a check gets three at one head, then the owner; a new head counts anew" {
  setup_burst
  pr 11
  printf '11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n' "${H40:0:9}" >"$FX/rows"
  for _ in 1 2 3 4 5; do
    run cyc
    [ "$(starts repair)" -eq 3 ] || [[ "$output" != *"gave up"* ]]
    if [[ "$(labels_of 11)" == *cloud-repair* ]]; then claim repair 11; finish repair 11; fi
    later 3700
  done
  [ "$(starts repair)" -eq 3 ]
  [[ "$output" == *"for the owner:"*"gave up repair #11 https://github.com/o/r/pull/11: "*"fail:lint"* ]]
  printf '11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n' "${B40:0:9}" >"$FX/rows"
  run cyc
  [ "$(starts repair)" -eq 4 ]
}

@test "a repair that keeps pushing failing heads gets six in all, then the owner; a push starts none, a label by hand does" {
  setup_burst
  pr 11; pr 12
  local i h
  # Every repair pushes a new head that fails again. #12 alternates a failing check and a fix-first.
  for i in 1 2 3 4 5 6 7 8 9; do
    h=$(printf '%09x' "$((0xabc000 + i))")
    if ((i % 2)); then printf '12\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n' "$h" >"$FX/rows"
    else printf '12\tSKIP\t%s\tMERGEABLE\t2\treview:fix-first\tREADY\n' "$h" >"$FX/rows"; app_status "$h" failure; fi
    printf '11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n' "$h" >>"$FX/rows"
    run cyc
    if ((i <= 6)); then [[ "$output" != *"gave up"* && "$output" == *" repairs=2 "* ]]
    else [[ "$output" == *" repairs=0 "* ]]; fi
    for n in 11 12; do if [[ "$(labels_of "$n")" == *cloud-repair* ]]; then claim repair "$n"; finish repair "$n"; fi; done
    later 3700
  done
  [ "$(starts repair)" -eq 12 ]
  for n in 11 12; do [[ "$output" == *"for the owner:"*"gave up repair #$n https://github.com/o/r/pull/$n: 6 repairs in all"* ]]; done
  [[ "$output" != *"a push, or"* ]]
  gh api -X POST repos/o/r/issues/11/labels -f "labels[]=cloud-repair"
  [ "$(starts repair)" -eq 13 ]
  claim repair 11; finish repair 11
  later 3700
  run cyc --repair-total 7
  [[ "$output" == *" repairs=2 "* ]]
}

@test "a fix-first gets three repairs in all, then the owner; a failing check still gets its own" {
  setup_burst
  pr 12
  local i h
  for i in 1 2 3 4; do
    h=$(printf '%09x' "$((0xabc000 + i))")
    printf '12\tSKIP\t%s\tMERGEABLE\t2\treview:fix-first\tREADY\n' "$h" >"$FX/rows"; app_status "$h" failure
    run cyc
    if ((i <= 3)); then [[ "$output" != *"gave up"* && "$output" == *" repairs=1 "* ]]; claim repair 12; finish repair 12; fi
    later 3700
  done
  [ "$(starts repair)" -eq 3 ]
  [[ "$output" == *"for the owner:"*"gave up repair #12 https://github.com/o/r/pull/12: 3 repairs for reviews and still a p1"* ]]
  run cyc --fix-first-total 4 --dry-run
  [[ "$output" == *"repair #12"* && "$output" != *"gave up"* ]]
  printf '12\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n' abc0000ff >"$FX/rows"
  run cyc
  [ "$(starts repair)" -eq 4 ]
}

@test "a held or fix-first PR whose one repair at that head changed nothing goes to the owner" {
  setup_burst
  pr 11; pr 12
  printf '11\tSKIP\t%s\tMERGEABLE\t2\thold\tBLOCK fail:lint\n12\tSKIP\t%s\tMERGEABLE\t2\treview:fix-first\tREADY\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  printf '11\treview-ship\n' >"$FX/holds"
  app_status "${B40:0:9}" failure
  run cyc
  [ "$(starts repair)" -eq 2 ]
  for n in 11 12; do claim repair "$n"; finish repair "$n"; done
  run cyc                                   # just asked: not given up yet
  [[ "$output" != *"gave up"* ]]
  later 3700
  echo busy >"$FX/inflight-11"
  run cyc
  [ "$(starts repair)" -eq 2 ]
  [[ "$output" != *"gave up repair #11"* && "$output" == *"gave up repair #12"* ]]
  rm "$FX/inflight-11"
  run cyc
  [[ "$output" == *"for the owner:"*"gave up repair #11"* ]]
}

@test "a review whose status never posts gets three at one head, then the owner; a posted status counts anew" {
  setup_burst
  pr 10
  printf '10\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" >"$FX/rows"
  for _ in 1 2 3 4 5; do
    run cyc
    if [[ "$(labels_of 10)" == *cloud-review* ]]; then claim review 10; finish review 10; fi
    later 3700
  done
  [ "$(starts review)" -eq 3 ]
  [[ "$output" == *"for the owner:"*"gave up review #10 https://github.com/o/r/pull/10: "* ]]
  # A status came after all, and then an answered thread: that asks for a new review at the same head.
  jq -n --argjson t "$ORCHESTRATE_NOW" '[{context: "orchestrate/review", state: "success", creator: {login: "waaagh-bot[bot]"}, updated_at: ($t | todate)}]' >"$FX/statuses-${H40:0:9}.json"
  later 3700
  printf '10\tREADY\t%s\tMERGEABLE\t3\t-\tanswered:%s\n' "${H40:0:9}" "$(jq -nr --argjson t "$ORCHESTRATE_NOW" '$t | todate')" >"$FX/rows"
  run cyc
  [ "$(starts review)" -eq 4 ]
}

@test "a worker that dies before its claim: from the third label in a row that nobody took, the owner is told; a claim ends the row" {
  setup_burst
  pr 10
  printf '10\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" >"$FX/rows"
  told=""
  for i in 1 2 3 4; do                      # each review label starts a run that never claims it
    run cyc                                 # from the second round on this takes the stale label off
    [[ "$output" != *"for the owner:"*"untaken cloud-review #10 https://github.com/o/r/issues/10: "* ]] || told+="$i "
    touched 10 prs; run cyc; touched 10 prs # and this asks again
    [[ " $(labels_of 10) " == *" cloud-review "* && "$output" != *"gave up"* ]]
    later $((4 * 3600))
  done
  [ "$told" = "4 " ] || { echo "told: $told"; false; }
  claim review 10; finish review 10         # this one worked, and posted no status
  later 3700
  run cyc; touched 10 prs
  later $((4 * 3600))
  run cyc
  [[ "$output" == *"stale cloud-review on #10"* && "$output" != *"untaken"* ]] || { echo "$output"; false; }
}

@test "a label nobody took is no start: with the usage spent for hours, nothing is given up" {
  setup_burst
  fresh() { touched 40 issues; for n in 10 11 12; do touched "$n" prs; done; }   # GitHub does it when a label changes
  ready_issues 40 40
  pr 10; pr 11; pr 12
  printf '10\tREADY\t%s\tMERGEABLE\t3\t-\n11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n12\tBLOCK\t%s\tMERGEABLE\t2\tthreads=1\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  for _ in 1 2 3 4 5; do                    # no worker starts, so every label goes stale
    run cyc; fresh; run cyc                 # a pull request whose label one pass clears is asked for by the next
    [[ "$output" != *"gave up"* ]]
    [ "$(labels_of 40)|$(labels_of 10)|$(labels_of 11)|$(labels_of 12)" = "cloud-dispatch cloud-dispatched cloud-ready|cloud-review|cloud-repair|cloud-repair" ]
    fresh
    later $((4 * 3600))
  done
  # Usage is back: from here each start counts, and the ones before still don't.
  for i in 1 2 3; do
    run cyc; fresh; run cyc
    [[ "$output" != *"gave up review"* && "$(labels_of 40)" == *"cloud-dispatch "* ]]
    claim implement 40; claim review 10; finish review 10; claim repair 11; finish repair 11
    if ((i == 1)); then claim repair 12; finish repair 12; fi
    fresh
    later $((4 * 3600))
  done
  run cyc
  [[ "$output" == *" reviews=0 repairs=0 dispatched=0 "* ]]
  for w in "dispatch #40" "review #10" "repair #11" "repair #12"; do [[ "$output" == *"gave up $w "* ]]; done
}
