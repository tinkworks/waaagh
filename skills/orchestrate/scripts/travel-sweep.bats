#!/usr/bin/env bats
# travel-sweep.yml: a label that no routine took is added again, one that a worker took never is. The step
# comes from the template and runs against a fake gh that keeps labels and their events. Run: bats travel-sweep.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  WF="$SCRIPTS/../templates/travel-sweep.yml"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX/bin"
  PAUSE=$(sed -n 's/^          PAUSE: "\([0-9]*\)".*/\1/p' "$WF"); export PAUSE # the workflow's own
  export FX REPO=o/r EVENT=workflow_run NOW=1795200000 PATH="$FX/bin:$PATH"
  sed -n '/^        run: |$/,$p' "$WF" | sed '1d; s/^          //' >"$FX/step.sh"
  echo '{"issues":[],"prs":[]}' >"$FX/db"; : >"$FX/log"; echo "$NOW" >"$FX/now"
  printf '#!/usr/bin/env bash\necho $(($(cat "$FX/now") + $1)) >"$FX/now"; echo "sleep $1" >>"$FX/log"\n[ ! -x "$FX/meanwhile" ] || "$FX/meanwhile"\n' >"$FX/bin/sleep"
  printf '#!/usr/bin/env bash\ncat "$FX/now"\n' >"$FX/bin/date"
  cat >"$FX/bin/gh" <<'STUB'
#!/usr/bin/env bash
ev() { # TYPE NUMBER LABEL ACTOR: change the label and record the event
  jq -c --arg t "$1" --argjson n "$2" --arg l "$3" --arg a "$4" --argjson now "$(cat "$FX/now")" '(.issues, .prs) |= map(if .number != $n then . else
    .labels = (if $t == "LabeledEvent" then (.labels - [$l]) + [$l] else .labels - [$l] end)
    | .events += [{__typename: $t, createdAt: ($now | todate), label: {name: $l}, actor: {login: $a}}] end)' "$FX/db" >"$FX/db2"
  mv "$FX/db2" "$FX/db"
}
has() { jq -e --argjson n "$1" --arg l "$2" 'any((.issues + .prs)[]; .number == $n and (.labels | index($l)))' "$FX/db" >/dev/null; }
who=${ACTOR:-github-actions}
if [[ "$*" == "api graphql"*"number="* ]]; then
  # lookup-fails: this many lookups of one item get no answer.
  if [ -f "$FX/lookup-fails" ] && left=$(cat "$FX/lookup-fails") && [ "$left" -gt 0 ]; then echo $((left - 1)) >"$FX/lookup-fails"; echo "HTTP 502" >&2; exit 1; fi
  n=${8#number=}; jq -c --argjson n "$n" '{data: {repository: {item: {timelineItems: {nodes: ((.issues + .prs)[] | select(.number == $n) | .events)}}}}}' "$FX/db"
elif [[ "$2" == graphql ]]; then
  [ ! -f "$FX/graphql-fails" ] || exit 1
  # graphql-odd: an answer that jq can't take apart.
  [ ! -f "$FX/graphql-odd" ] || { echo '{"data":{"repository":null}}'; exit 0; }
  jq -c 'def n: {number, labels: {nodes: [.labels[] | {name: .}]}, timelineItems: {nodes: .events}};
    def with($w): map(select((.labels - (.labels - $w)) != []) | n);
    {data: {repository: {issues: {nodes: (.issues | with(["cloud-dispatch", "cloud-triage"]))}, pullRequests: {nodes: (.prs | with(["cloud-repair", "cloud-review", "cloud-tick"]))}}}}' "$FX/db"
elif [[ "$2 $3" == "-X DELETE" ]]; then
  n=${4#repos/o/r/issues/}; l=${n##*/}; n=${n%%/*}
  [ ! -x "$FX/race" ] || "$FX/race"
  # delete-fails: no answer; "done" in it means GitHub did it all the same.
  if [ -f "$FX/delete-fails" ] && [ "$l" != cloud-tick ]; then
    [ "$(cat "$FX/delete-fails")" != "done" ] || ev UnlabeledEvent "$n" "$l" "$who"
    echo "HTTP 502" >&2; exit 1
  fi
  has "$n" "$l" || { echo "HTTP 404" >&2; exit 1; }
  ev UnlabeledEvent "$n" "$l" "$who"
elif [[ "$2 $3" == "-X POST" ]]; then
  n=${4#repos/o/r/issues/}; n=${n%%/*}; l=${6#labels\[\]=}
  # posts-fail: "10 9" fails the next 9 adds on #10, and none elsewhere.
  if [ -f "$FX/posts-fail" ]; then read -r on left <"$FX/posts-fail"
    if [ "$on" = "$n" ] && [ "$left" -gt 0 ]; then echo "$on $((left - 1))" >"$FX/posts-fail"; echo "HTTP 502" >&2; exit 1; fi; fi
  has "$n" "$l" || { ev LabeledEvent "$n" "$l" "$who"; echo "$who $l #$n" >>"$FX/log"; }
  # post-unanswered: the add works, its answer is lost, and a worker claims the label at once.
  if [ -f "$FX/post-unanswered" ] && [ "$who" = github-actions ]; then rm "$FX/post-unanswered"; ev UnlabeledEvent "$n" "$l" owner; echo "HTTP 502" >&2; exit 1; fi
elif [[ "$2" == "repos/o/r/issues?state=open&labels=cloud-ready&sort=updated&per_page=100" ]]; then
  jq -c '[.issues[] | select(.labels | index("cloud-ready")) | {number, labels: [.labels[] | {name: .}]}]' "$FX/db" | jq -r "$4"
elif [[ "$2" == "repos/o/r/pulls?state=open&per_page=100" ]]; then
  jq -c '[.prs[] | {number, head: {repo: {full_name: (.repo // "o/r")}}, labels: [.labels[] | {name: .}]}]' "$FX/db" | jq -r "$4"
else echo "unexpected gh call: $*" >&2; exit 9; fi
STUB
  chmod +x "$FX/bin/"*
}
item() { jq -c --arg k "$1" --argjson n "$2" --arg r "${3:-o/r}" '.[$k] += [{number: $n, labels: [], events: [], repo: $r}]' "$FX/db" >"$FX/d" && mv "$FX/d" "$FX/db"; }
label() { ACTOR=${3:-owner} gh api -X POST "repos/o/r/issues/$1/labels" -f "labels[]=$2"; }
unlabel() { ACTOR=owner gh api -X DELETE "repos/o/r/issues/$1/labels/$2"; }
later() { echo $(($(cat "$FX/now") + $1)) >"$FX/now"; }
sweep() { : >"$FX/log"; run bash "$FX/step.sh"; [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }
added() { grep -c '^github-actions ' "$FX/log" || true; }

@test "sweep: a worker's label that nobody took in seven minutes is a new event, a younger one is left alone" {
  item prs 10; item prs 11; item issues 40; item issues 41
  label 10 cloud-review; label 40 cloud-dispatched; label 40 cloud-dispatch
  later 419; label 11 cloud-repair
  sweep; [ "$(added)" -eq 0 ]
  later 1; sweep
  [ "$(sort "$FX/log")" = $'github-actions cloud-dispatch #40\ngithub-actions cloud-review #10' ]
}

@test "sweep: a label that a worker takes meanwhile is not added again" {
  item prs 10; label 10 cloud-review; later 420
  printf '#!/usr/bin/env bash\nrm "$FX/race"; ACTOR=owner gh api -X DELETE repos/o/r/issues/10/labels/cloud-review\n' >"$FX/race"; chmod +x "$FX/race"
  sweep
  [[ "$output" == *"cloud-review on #10: taken meanwhile"* ]]
  [ "$(added)" -eq 0 ]
}

@test "sweep: three tries in a row, then the stale rule has it; a label by somebody else starts the count again" {
  item prs 10; label 10 cloud-repair
  # Seven minutes, then ten, then thirty: sessions that start late or queue are not given company.
  for w in 420 600 1800; do later $((w - 1)); sweep; [ "$(added)" -eq 0 ]; later 1; sweep; [ "$(added)" -eq 1 ]; done
  later 9000; sweep; [ "$(added)" -eq 0 ]
  unlabel 10 cloud-repair; label 10 cloud-repair; later 420
  sweep; [ "$(added)" -eq 1 ]
}

@test "sweep: a lost tick gets three tries whoever added it; a CI tick on top of a lost one counts as a try" {
  item prs 10; label 10 cloud-tick github-actions
  for i in 1 2 3 4 5; do later 4500; sweep; [ "$(added)" -eq $((i <= 3 ? 1 : 0)) ]; done
  # The waits are 5, 25 and 75 minutes.
  unlabel 10 cloud-tick; label 10 cloud-tick
  for w in 300 1500 4500; do later $((w - 1)); sweep; [ "$(added)" -eq 0 ]; later 1; sweep; [ "$(added)" -eq 1 ]; done
  # A pass takes it, and CI ticks again: the count starts again.
  unlabel 10 cloud-tick; label 10 cloud-tick github-actions
  for i in 1 2 3 4 5; do later 4500; sweep; [ "$(added)" -eq $((i <= 3 ? 1 : 0)) ]; done
  # Added by a worker's claim, not by Actions.
  unlabel 10 cloud-tick; label 10 cloud-tick
  for i in 1 2 3 4 5; do later 4500; sweep; [ "$(added)" -eq $((i <= 3 ? 1 : 0)) ]; done
  # Three CI ticks in a row that no pass took: the first is the label, two are tries, one is left.
  unlabel 10 cloud-tick; label 10 cloud-tick github-actions
  for i in 1 2; do gh api -X DELETE repos/o/r/issues/10/labels/cloud-tick; label 10 cloud-tick github-actions; done
  for i in 1 2 3; do later 4500; sweep; [ "$(added)" -eq $((i <= 1 ? 1 : 0)) ]; done
}

@test "sweep: an item with a second worker's label or mark is left alone" {
  item prs 10; item prs 11; item prs 12
  label 10 cloud-review; label 10 cloud-repairing
  label 11 cloud-tick github-actions; label 11 cloud-reviewing
  label 12 cloud-review; label 12 cloud-repair
  later 1000; sweep
  [ "$(added)" -eq 0 ]
}

@test "sweep: a tick that no pass took in five minutes goes again; beside a worker's label it comes off" {
  item prs 10; item prs 11
  label 11 cloud-tick github-actions; label 11 cloud-review; later 121
  label 10 cloud-tick github-actions
  later 299; sweep
  [ "$(cat "$FX/log")" = "github-actions cloud-review #11" ]
  jq -e '.prs[1].labels == ["cloud-review"]' "$FX/db"
  later 1; sweep
  [ "$(cat "$FX/log")" = "github-actions cloud-tick #10" ]
}

@test "sweep: after a pass it looks until every label is taken, and adds one that is still there after seven minutes" {
  export EVENT=repository_dispatch
  item prs 10; label 10 cloud-review
  # Taken before look N: the job ends there and adds nothing.
  for n in 1 2 3; do
    printf '#!/usr/bin/env bash\n[ "$(grep -c sleep "$FX/log")" -ne %s ] || ACTOR=owner gh api -X DELETE repos/o/r/issues/10/labels/cloud-review\n' "$n" >"$FX/meanwhile"; chmod +x "$FX/meanwhile"
    sweep
    [ "$(grep -c 'sleep 145' "$FX/log")" -eq "$n" ]; [ "$(added)" -eq 0 ]
    label 10 cloud-review
  done
  # Lost: added at the third look, and the next try is due after this job's time.
  rm "$FX/meanwhile"; sweep
  [ "$(cat "$FX/log")" = $'sleep 145\nsleep 145\nsleep 145\ngithub-actions cloud-review #10' ]
  # Added again twice, so due in half an hour: nothing this job could do, so one look.
  later 600; sweep; [ "$(added)" -eq 1 ]
  sweep
  [ "$(cat "$FX/log")" = $'sleep 145' ]
  # Nothing waits: one look.
  unlabel 10 cloud-review; sweep
  [ "$(cat "$FX/log")" = "sleep 145" ]
}

@test "sweep: a routed issue ticks one pull request that starts nothing else" {
  export EVENT=issues
  item prs 9 x/fork; item prs 10; item prs 11; item prs 12
  label 10 cloud-reviewing; label 11 cloud-dispatched
  sweep
  [ "$(tail -1 "$FX/log")" = "github-actions cloud-tick #11" ]; [ "$(added)" -eq 1 ]
  echo '{"issues":[],"prs":[]}' >"$FX/db"
  sweep; [[ "$output" == *"the hourly pass finds the issue"* ]]
  grep -qF "if: github.event_name != 'issues' || github.event.label.name == 'cloud-ready'" "$WF"
}

@test "sweep: the tick for the fix of a red main waits until its triage has ended" {
  export EVENT=issues
  item issues 40; item prs 11; label 40 cloud-triaging; label 40 cloud-ready
  printf '#!/usr/bin/env bash\n[ "$(grep -c "sleep 30" "$FX/log")" -ne 3 ] || ACTOR=owner gh api -X DELETE repos/o/r/issues/40/labels/cloud-triaging\n' >"$FX/meanwhile"; chmod +x "$FX/meanwhile"
  sweep
  [ "$(cat "$FX/log")" = $'sleep 20\nsleep 30\nsleep 30\nsleep 30\ngithub-actions cloud-tick #11' ]
}

@test "sweep: the tick waits for the triage of every cloud-ready issue: its run may have replaced another's; other triage holds nothing" {
  export EVENT=issues
  # 41 started this run; 40's run waited and was replaced. 42 is not routed yet.
  item issues 40; item issues 41; item issues 42; item prs 11
  label 40 cloud-triage; label 40 cloud-ready; label 41 cloud-ready; label 42 cloud-triaging
  printf '#!/usr/bin/env bash\n[ "$(grep -c "sleep 30" "$FX/log")" -ne 2 ] || ACTOR=owner gh api -X DELETE repos/o/r/issues/40/labels/cloud-triage\n' >"$FX/meanwhile"; chmod +x "$FX/meanwhile"
  sweep
  [ "$(cat "$FX/log")" = $'sleep 20\nsleep 30\nsleep 30\ngithub-actions cloud-tick #11' ]
}

@test "sweep: a label that came off goes on again though GitHub fails for a while; one that can't is an error, and the rest goes on" {
  item prs 10; item prs 11; label 10 cloud-review; label 11 cloud-review; later 420
  echo "10 3" >"$FX/posts-fail"
  sweep; [ "$(added)" -eq 2 ]
  later 700; echo "10 9" >"$FX/posts-fail"; : >"$FX/log"
  run bash "$FX/step.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::cloud-review came off #10 and could not be added again"* ]]
  [ "$(added)" -eq 1 ]
}

@test "sweep: a removal that GitHub did not answer: the label goes on again only if this job took it off" {
  item prs 10; label 10 cloud-review; later 420; touch "$FX/delete-fails"
  sweep
  [ "$(added)" -eq 0 ]; [[ "$output" == *"not taken off, the next sweep has it"* && "$output" != *"taken meanwhile"* ]]
  echo "done" >"$FX/delete-fails"
  sweep
  [ "$(added)" -eq 1 ]
  jq -e '.prs[0].labels == ["cloud-review"]' "$FX/db"
}

@test "sweep: a removal without an answer whose lookup fails too is an error; one failed lookup is not" {
  item prs 10; label 10 cloud-review; later 420; echo "done" >"$FX/delete-fails"; echo 1 >"$FX/lookup-fails"
  sweep; [ "$(added)" -eq 1 ]
  later 700; echo 9 >"$FX/lookup-fails"; : >"$FX/log"
  run bash "$FX/step.sh"
  [ "$status" -eq 1 ]; [ "$(added)" -eq 0 ]
  [[ "$output" == *"::error::cloud-review on #10: whether it came off could not be read"* && "$output" != *"not taken off"* ]]
}

@test "sweep: an add whose answer was lost is not repeated once a worker has the label" {
  item prs 10; label 10 cloud-review; later 420; touch "$FX/post-unanswered"
  sweep
  [ "$(added)" -eq 1 ]; jq -e '.prs[0].labels == []' "$FX/db"
}

@test "sweep: an add that failed waits for a lookup that works; with none it is an error, not a blind second add" {
  item prs 10; label 10 cloud-review; later 420; echo "10 1" >"$FX/posts-fail"; echo 2 >"$FX/lookup-fails"
  sweep; [ "$(added)" -eq 1 ]
  later 700; echo "10 1" >"$FX/posts-fail"; echo 9 >"$FX/lookup-fails"; : >"$FX/log"
  run bash "$FX/step.sh"
  [ "$status" -eq 1 ]; [ "$(added)" -eq 0 ]
  [[ "$output" == *"::error::cloud-review came off #10, and whether it is on again could not be read"* ]]
}

@test "sweep: no item is begun after 12 minutes, so the job's end can't fall between a removal and its add" {
  item prs 10; item prs 11; item prs 12
  for n in 10 11 12; do label "$n" cloud-review; done
  later 420
  printf '#!/usr/bin/env bash\n[[ "$(cat "$FX/log")" == *"cloud-review #11"* ]] || echo $(($(cat "$FX/now") + 200)) >"$FX/now"\n' >"$FX/race"; chmod +x "$FX/race"
  sweep                                      # each item makes two removals, its label's and a tick's: 400 seconds
  [ "$(cat "$FX/log")" = $'github-actions cloud-review #10\ngithub-actions cloud-review #11' ]
  [[ "$output" == *"out of time before cloud-review on #12"* ]]
  jq -e '.prs[2].labels == ["cloud-review"]' "$FX/db"
  # After a pass: no wait that would end past the 12 minutes.
  export EVENT=repository_dispatch PAUSE=400
  rm "$FX/race"; sweep
  [ "$(grep -c sleep "$FX/log")" -eq 1 ]
}

@test "sweep: after a pass, a label that could not be taken off is tried again" {
  export EVENT=repository_dispatch
  item prs 10; label 10 cloud-review; touch "$FX/delete-fails"
  printf '#!/usr/bin/env bash\n[ "$(grep -c "sleep 145" "$FX/log")" -ne 4 ] || rm -f "$FX/delete-fails"\n' >"$FX/meanwhile"; chmod +x "$FX/meanwhile"
  sweep
  [ "$(cat "$FX/log")" = $'sleep 145\nsleep 145\nsleep 145\nsleep 10\nsleep 145\ngithub-actions cloud-review #10' ]
}

@test "sweep: labels that can't be read change nothing" {
  item prs 10; label 10 cloud-review; later 500; touch "$FX/graphql-fails"
  sweep; [ "$(added)" -eq 0 ]; [[ "$output" == *"could not be read"* ]]
  rm "$FX/graphql-fails"; touch "$FX/graphql-odd"
  sweep; [ "$(added)" -eq 0 ]; [[ "$output" == *"could not be read"* && "$output" != *"added again:"* ]]
}

@test "sweep: after a pass, labels that can't be read are no reason to stop: the next try reads them" {
  export EVENT=repository_dispatch
  for f in graphql-fails graphql-odd; do
    echo '{"issues":[],"prs":[]}' >"$FX/db"; item prs 10; label 10 cloud-review; later 300
    # The first read fails, the second works.
    touch "$FX/$f"
    printf '#!/usr/bin/env bash\n[ "$(grep -c sleep "$FX/log")" -ne 2 ] || rm "$FX/%s"\n' "$f" >"$FX/meanwhile"; chmod +x "$FX/meanwhile"
    sweep
    [ "$(cat "$FX/log")" = $'sleep 145\nsleep 145\ngithub-actions cloud-review #10' ]
    # Never readable: it looks for as long as it may begin an item, not longer.
    rm "$FX/meanwhile"; touch "$FX/$f"
    sweep
    [ "$(cat "$FX/log")" = $'sleep 145\nsleep 145\nsleep 145\nsleep 145' ]
    rm "$FX/$f"
  done
}

@test "sweep: no pull request event, no checkout; the generator fills in the workflows, the broker and a minute" {
  run ! grep -qE 'pull_request(_target)?:|^  push:|actions/checkout|secrets\.' "$WF"
  d=$BATS_TEST_TMPDIR/co; mkdir -p "$d/.github/workflows"
  printf 'name: CI\non:\n  pull_request:\n' >"$d/.github/workflows/ci.yml"
  run -0 "$SCRIPTS/routines.sh" travel-sweep --dir "$d"
  [[ "$output" == *'    workflows: ["CI"]'* ]]
  printf 'name: app-broker\non:\n  repository_dispatch:\n' >"$d/.github/workflows/app-broker.yml"
  cp "$WF" "$d/.github/workflows/travel-sweep.yml"
  git -C "$d" init -q; git -C "$d" remote add origin https://github.com/o/some-repo.git
  run -0 "$SCRIPTS/routines.sh" travel-sweep --dir "$d"
  [[ "$output" == *'    workflows: ["CI","app-broker"]'* && "$output" != *__WORKFLOWS__* ]]
  [[ "$output" =~ cron:\ \"[1-9]/10\ \*\ \*\ \*\ \*\" ]]
  # waaagh's own copy is the template, apart from those two lines.
  [ "$(diff "$WF" "$ROOT/.github/workflows/travel-sweep.yml" | grep -c '^>')" -eq 2 ]
}
