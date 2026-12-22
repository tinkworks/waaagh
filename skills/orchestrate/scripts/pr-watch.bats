#!/usr/bin/env bats
# pr-watch.sh (#636): a local orchestrator wakes on PR events (`gh event listen --follow`) instead
# of polling ticks. gh is stubbed: `event listen` takes only the flags gh 2.108's help lists and
# refuses any other as real gh does (`unknown flag: --repo`, usage on stderr, exit 1). Each stream is
# a script that changes the PR's fixtures, prints gh's two attach lines on stderr (`attached`) or an
# event through the caller's --jq (`ev TYPE`), and waits until the watch has re-read the PR, so
# every event is judged against the state it announced. Covers the change lines, repeated events,
# one re-read per attach and reconnect, statuses, resubscribing after the timeout or a drop, failed
# reads, the --cap, missing-gh, refused-flag and auth fallbacks, no gh left behind however the watch
# ends, one watch per repo, and the mode report.
bats_require_minimum_version 1.5.0

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" PR_WATCH_FAKE_SLEEP=1 ORCHESTRATE_AUTHOR=me
  stub_gh_routes
  for n in 5 6; do
    pr "$n" open aaaaaaaa clean
    echo '[]' >"$FX/reviews-$n.json"
    gh_route "api repos/o/r/pulls/$n" "pr-$n.json"
    gh_route "api repos/o/r/pulls/$n/reviews*" "reviews-$n.json"
  done
  checks pending
  status none
  gh_route "api repos/o/r/commits/*/check-runs?per_page=100" checks.json
  gh_route "api repos/o/r/commits/*/status?per_page=100" status.json
  gh_routes <<'R'
case "$a" in
  "event listen --help") [ -f "$FX/no-event" ] && exit 1; exit 0 ;;
  "event listen "*)
    [ ! -f "$FX/no-listen" ] || { printf 'unknown command "listen" for "gh event"\n\nUsage:  gh event <command> [flags]\n' >&2; exit 1; }
    shift 2
    url="" jqx=. follow=no
    while [ $# -gt 0 ]; do
      case "$1" in
        --follow) follow=yes; shift ;;
        --count | --event | --jq | -q | --resource | --subscription | --template | -t | --timeout)
          [ $# -ge 2 ] || { echo "flag needs an argument: $1" >&2; exit 1; }
          [ "$1" != --resource ] || url=$2
          [ "$1" != --jq ] || jqx=$2
          shift 2 ;;
        *) printf 'unknown flag: %s\n\nUsage:  gh event listen [flags]\n\nFlags:\n  --resource string\n' "$1" >&2; exit 1 ;;
      esac
    done
    [ "$follow" = yes ] || exit 7
    n=${url#https://github.com/o/r/pull/}
    [ "$n" != "$url" ] || exit 7
    # reads K: wait until the watch has read PR n's reviews K times (the last read of a reading).
    reads() { local i=0; until [ "$(grep -c "pulls/$n/reviews" "$FX/calls")" -ge "$1" ]; do
      i=$((i + 1)); [ "$i" -lt 400 ] || exit 7; sleep 0.05; done; }
    # exactly K: like reads K, then half a second more in which no further read may come.
    exactly() { reads "$1"; sleep 0.5; [ "$(grep -c "pulls/$n/reviews" "$FX/calls")" -eq "$1" ] || echo "want $1 reads" >>"$FX/extra-reads"; }
    # gh 2.108's own words, one write per line.
    attached() { echo "Listening for events." >&2; echo "Changes made before this point are not reported; read the current state now." >&2; }
    timed_out() { echo "Timed out waiting for events." >&2; exit 8; }
    # attempt: which subscription of PR n this is. hang: stay attached, PID in $FX/gh-pid.
    attempt=$(grep -c "^event listen --resource $url " "$FX/calls")
    hang() { echo $$ >"$FX/gh-pid"; exec sleep 300; }
    ev() { printf '{"type":"com.github.pull_request.%s.v1","data":{}}\n' "$1" | jq -r "$jqx"; }
    [ -f "$FX/stream-$n.sh" ] && . "$FX/stream-$n.sh"
    exit 0 ;;
esac
R
  mkdir -p "$BATS_TEST_TMPDIR/scripts"
  printf '#!/bin/sh\necho "pr-ready $*" >>"%s/pr-ready-calls"\nprintf "5\\tREADY\\tabc\\tMERGEABLE\\t3\\t-\\n"\n' \
    "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/scripts/pr-ready.sh"
  chmod +x "$BATS_TEST_TMPDIR/scripts/pr-ready.sh"
  export ORCHESTRATE_SCRIPTS_DIR="$BATS_TEST_TMPDIR/scripts"
  SD="$ORCHESTRATE_STATE_DIR/o__r"
}

teardown() {
  [ -z "${LIVE:-}" ] || kill "$LIVE" 2>/dev/null || true
  [ -z "${WPID:-}" ] || kill "$WPID" 2>/dev/null || true
  [ -z "${GHPID:-}" ] || kill "$GHPID" 2>/dev/null || true
}

# pr N STATE HEAD MERGEABLE_STATE [merged]
pr() {
  printf '{"number":%s,"state":"%s","merged":%s,"head":{"sha":"%s"},"mergeable_state":"%s"}\n' \
    "$1" "$2" "${5:-false}" "$3" "$4" >"$FX/pr-$1.json"
}
# checks pending|pass|fail
checks() {
  case "$1" in
    pending) echo '{"check_runs":[{"name":"test","status":"in_progress","conclusion":null}]}' ;;
    pass) echo '{"check_runs":[{"name":"test","status":"completed","conclusion":"success"},{"name":"lint","status":"completed","conclusion":"skipped"}]}' ;;
    fail) echo '{"check_runs":[{"name":"unit tests","status":"completed","conclusion":"failure"},{"name":"lint","status":"completed","conclusion":"success"}]}' ;;
  esac >"$FX/checks.json"
}
# status STATE: one commit status, context ci/legacy, in STATE; none: no status
status() {
  case "$1" in
    none) echo '{"state":"pending","statuses":[]}' ;;
    *) printf '{"state":"%s","statuses":[{"context":"ci/legacy","state":"%s"}]}\n' "$1" "$1" ;;
  esac >"$FX/status.json"
}
# stream N <<'S' ... S: the event stream of PR N; inside it, fixtures change, `reads K` waits.
stream() { cat >"$FX/stream-$1.sh"; }

@test "each event re-reads the PR and prints only what changed; a repeated event prints nothing" {
  stream 5 <<'S'
attached; reads 2
. "$FX/helpers"; checks pass; ev check_suite.status.changed; reads 3
ev check_suite.status.changed; reads 4
echo '[{"state":"COMMENTED"}]' >"$FX/reviews-5.json"; ev review.submitted; reads 5
pr 5 open bbbbbbbbbb clean; checks pending; ev head.changed; reads 6
checks fail; ev check_suite.status.changed; reads 7
pr 5 open bbbbbbbbbb dirty; ev merge_conflict; reads 8
pr 5 closed bbbbbbbbbb dirty true; ev state.changed
S
  declare -f pr checks status >"$FX/helpers"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 checks-done pass
o/r#5 review count=1
o/r#5 pushed head=bbbbbbb
o/r#5 checks-done fail:unit_tests
o/r#5 conflict
o/r#5 merged" ]
  [ -z "$stderr" ]
  [ ! -e "$SD/pr-watch.armed" ]
  [ ! -e "$BATS_TEST_TMPDIR/pr-ready-calls" ]
}

@test "the stream is gh's real call: --resource URL, --follow, the five event types, a 24h --timeout" {
  declare -f pr checks status >"$FX/helpers"
  stream 6 <<'S'
attached; reads 2
. "$FX/helpers"; pr 6 closed aaaaaaaa clean; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 6
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#6 closed" ]
  want='event listen --resource https://github.com/o/r/pull/6 --follow --event com.github.pull_request.check_suite.status.changed.v1,com.github.pull_request.state.changed.v1,com.github.pull_request.review.submitted.v1,com.github.pull_request.head.changed.v1,com.github.pull_request.merge_conflict.v1 --timeout 24h --jq "pr-watch-event " + (.type // "-")'
  [ "$(grep -c -F -x "$want" "$FX/calls")" -eq 1 ]
}

@test "the attach message and every reconnect re-read the PR: a change while detached is not lost" {
  stream 5 <<'S'
. "$FX/helpers"; checks pass; attached; reads 2
pr 5 open bbbbbbbbbb clean; checks fail; attached; reads 3
pr 5 closed bbbbbbbbbb clean true; ev state.changed
S
  declare -f pr checks status >"$FX/helpers"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 checks-done pass
o/r#5 pushed head=bbbbbbb
o/r#5 checks-done fail:unit_tests
o/r#5 merged" ]
  [ -z "$stderr" ]
}

@test "commit statuses count with check runs: pending holds checks-done, a failed status fails it" {
  checks pass
  status pending
  stream 5 <<'S'
attached; reads 2
. "$FX/helpers"; status failure; ev check_suite.status.changed; reads 3
status success; ev check_suite.status.changed; reads 4
pr 5 closed aaaaaaaa clean true; ev state.changed
S
  declare -f pr checks status >"$FX/helpers"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 checks-done fail:ci/legacy
o/r#5 checks-done pass
o/r#5 merged" ]
}

@test "two PRs: one stream each, each ends when its PR leaves the open state" {
  declare -f pr checks status >"$FX/helpers"
  stream 5 <<'S'
attached; reads 2
. "$FX/helpers"; pr 5 closed aaaaaaaa clean true; ev state.changed
S
  stream 6 <<'S'
attached; reads 2
. "$FX/helpers"; pr 6 closed aaaaaaaa clean; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6
  [ "$status" -eq 0 ]
  [[ "$output" == *"o/r#5 merged"* ]]
  [[ "$output" == *"o/r#6 closed"* ]]
  [ "${#lines[@]}" -eq 2 ]
  [ "$(grep -c '^event listen --resource https://github.com/o/r/pull/' "$FX/calls")" -eq 2 ]
}

@test "a gh that still runs when the PR leaves the open state is stopped; one that ended gets no signal" {
  declare -f pr checks status >"$FX/helpers"
  # Every signal the watch sends, as "ARGS".
  export KILLS="$BATS_TEST_TMPDIR/kills"
  kill() { echo "$*" >>"$KILLS"; builtin kill "$@"; }
  export -f kill
  stream 5 <<'S'
attached; reads 2
echo $$ >"$FX/ended"
. "$FX/helpers"; pr 5 closed aaaaaaaa clean true; ev state.changed
S
  stream 6 <<'S'
attached; reads 2
. "$FX/helpers"; pr 6 closed aaaaaaaa clean; ev state.changed
hang
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6
  unset -f kill
  [ "$status" -eq 0 ]
  GHPID=$(cat "$FX/gh-pid")
  gone "$GHPID"
  run grep -cx "$GHPID" "$KILLS"
  [ "$output" -eq 1 ]
  run grep -v '^-0 ' "$KILLS"
  [[ " ${output//$'\n'/ } " != *" $(cat "$FX/ended") "* ]]
}

@test "a gh whose start time ps could not give is still stopped when the PR leaves the open state" {
  declare -f pr checks status >"$FX/helpers"
  # Only the recording shell's call fails.
  export ORCHESTRATE_PROC_ROOT="$BATS_TEST_TMPDIR/no-proc"
  printf '#!/bin/sh\ncase "$(/bin/ps -o args= -p "$PPID")" in *"proc_record \$\$"*) exit 1 ;; esac\nexec /bin/ps "$@"\n' >"$BATS_TEST_TMPDIR/bin/ps"
  chmod +x "$BATS_TEST_TMPDIR/bin/ps"
  stream 5 <<'S'
attached; reads 2
. "$FX/helpers"; pr 5 closed aaaaaaaa clean true; ev state.changed
hang
S
  "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 >"$BATS_TEST_TMPDIR/out" 2>&1 3>&- &
  WPID=$!
  until_ok test -s "$FX/gh-pid"
  GHPID=$(cat "$FX/gh-pid")
  until_ok gone "$GHPID"
  wait "$WPID"
  [ "$(cat "$BATS_TEST_TMPDIR/out")" = "o/r#5 merged" ]
}

@test "a PR already merged at the start ends its stream with no subscription" {
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 merged" ]
  ! grep -q '^event listen --resource' "$FX/calls"
}

# listens N: how many times PR N was subscribed to.
listens() { grep -c "^event listen --resource https://github.com/o/r/pull/$1 " "$FX/calls"; }
# full_reads N: how many times PR N was read.
full_reads() { grep -c "^api repos/o/r/pulls/$1/reviews" "$FX/calls"; }
# fail_reads COUNT TEXT: the next COUNT reads of PR 5 print TEXT on stderr and exit 1.
fail_reads() {
  echo "$1" >"$FX/fail-reads"
  echo "$2" >"$FX/fail-text"
}
# failing_reads: route PR 5's reads through fail_reads' counter.
failing_reads() {
  grep -v 'pulls/5	' "$FX/routes.tsv" >"$FX/routes.new"
  mv "$FX/routes.new" "$FX/routes.tsv"
  cat >>"$FX/routes.sh" <<'R'
case "$a" in
  "api repos/o/r/pulls/5")
    left=$(cat "$FX/fail-reads" 2>/dev/null || echo 0)
    if [ "$left" -gt 0 ]; then echo $((left - 1)) >"$FX/fail-reads"; cat "$FX/fail-text" >&2; exit 1; fi
    cat "$FX/pr-5.json"; exit 0 ;;
esac
R
}

@test "the 24 h timeout (exit 8) subscribes again, and a change made in between is reported (#789)" {
  declare -f pr checks status >"$FX/helpers"
  stream 5 <<'S'
. "$FX/helpers"
if [ "$attempt" -eq 1 ]; then attached; reads 2; checks pass; timed_out; fi
attached; reads 3
pr 5 closed aaaaaaaa clean true; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 checks-done pass
o/r#5 merged" ]
  [ "$stderr" = "pr-watch: resubscribe pr=5 reason=timeout exit=8 wait=5 stderr=Timed out waiting for events.
pr-watch: wait 5" ]
  [ "$(listens 5)" -eq 2 ]
  [ "$(full_reads 5)" -eq 4 ]
  [ ! -e "$BATS_TEST_TMPDIR/pr-ready-calls" ]
}

@test "one re-read per attach, though gh prints two lines; gh's own retry lines cost none (#789)" {
  declare -f pr checks status >"$FX/helpers"
  stream 5 <<'S'
. "$FX/helpers"
echo 'Could not create the subscription, retrying: Post "https://api.github.com/event-subscriptions": EOF' >&2
echo 'Could not attach the event stream, retrying: EOF' >&2
attached; exactly 2
echo 'Event stream closed, reconnecting.' >&2
echo 'Event stream failed, reconnecting: EOF' >&2
attached; exactly 3
echo 'Listening for events on a new subscription.' >&2; exactly 4
pr 5 closed aaaaaaaa clean true; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 merged" ]
  [ -z "$stderr" ]
  [ ! -e "$FX/extra-reads" ]
  [ "$(full_reads 5)" -eq 5 ]
}

@test "a stream that keeps dropping is subscribed again after growing waits, then the bounded poll" {
  stream 5 <<'S'
attached; reads $((attempt + 1))
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --poll 30 --polls 2
  [ "$status" -eq 0 ]
  [ "$(listens 5)" -eq 6 ]
  [ "$(grep '^pr-watch: wait' <<<"$stderr" | tr '\n' ' ')" = "pr-watch: wait 5 pr-watch: wait 10 pr-watch: wait 20 pr-watch: wait 40 pr-watch: wait 80 pr-watch: wait 30 " ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=stream-dropped pr=5 exit=0 stderr=Changes made before"* ]]
  [[ "$stderr" == *"bound reached (2 passes)"* ]]
  [ "$output" = "o/r#5 poll READY -
o/r#5 poll READY -" ]
  [ "$(cat "$BATS_TEST_TMPDIR/pr-ready-calls")" = "pr-ready --repo o/r --delta
pr-ready --repo o/r --delta" ]
}

@test "a stream that worked for a while starts the waits over, and never reaches the poll" {
  declare -f pr checks status >"$FX/helpers"
  stream 5 <<'S'
. "$FX/helpers"
attached; reads $((attempt + 1))
[ "$attempt" -lt 8 ] || { pr 5 closed aaaaaaaa clean true; ev state.changed; }
S
  PR_WATCH_STEADY=0 run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 merged" ]
  [ "$(grep -c '^pr-watch: wait 5$' <<<"$stderr")" -eq 7 ]
  [ "$(grep -c '^pr-watch: wait' <<<"$stderr")" -eq 7 ]
}

@test "a rate-limited subscription is tried again until it works, 300 s apart at most" {
  declare -f pr checks status >"$FX/helpers"
  stream 5 <<'S'
. "$FX/helpers"
[ "$attempt" -gt 8 ] || { echo "HTTP 403: API rate limit exceeded (https://api.github.com/event-subscriptions)" >&2; exit 1; }
attached; reads 2
pr 5 closed aaaaaaaa clean true; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 merged" ]
  [ "$(sed -n 's/^pr-watch: wait //p' <<<"$stderr" | tr '\n' ' ')" = "5 10 20 40 80 160 300 300 " ]
  [ "$(full_reads 5)" -eq 3 ]
}

@test "a burst of events costs one read, and the last state is the one reported" {
  declare -f pr checks status >"$FX/helpers"
  stream 5 <<'S'
. "$FX/helpers"
attached; reads 2
checks fail; ev check_suite.status.changed; ev check_suite.status.changed; ev review.submitted
checks pass; ev check_suite.status.changed; exactly 3
pr 5 closed aaaaaaaa clean true; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 checks-done pass
o/r#5 merged" ]
  [ ! -e "$FX/extra-reads" ]
}

@test "events that never pause for a second are read all the same, 5 s after the first (#870)" {
  declare -f pr checks status >"$FX/helpers"
  # Ten events a second, until the watch has read the PR again or 15 s have passed.
  stream 5 <<'S'
. "$FX/helpers"
attached; reads 2
checks pass
t0=$(date +%s)
while [ "$(grep -c "pulls/$n/reviews" "$FX/calls")" -lt 3 ]; do
  [ $(($(date +%s) - t0)) -lt 15 ] || { touch "$FX/never-read"; break; }
  ev check_suite.status.changed
  sleep 0.1
done
echo $(($(date +%s) - t0)) >"$FX/took"
pr 5 closed aaaaaaaa clean true; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ ! -e "$FX/never-read" ]
  [ "$(cat "$FX/took")" -ge 3 ]
  [ "$output" = "o/r#5 checks-done pass
o/r#5 merged" ]
}

@test "an error right after the attach line is told apart: a 401 there is not tried again" {
  stream 5 <<'S'
echo "Listening for events." >&2
echo "HTTP 401: Bad credentials (https://api.github.com/event-subscriptions)" >&2
exit 1
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=auth pr=5 exit=1 stderr=HTTP 401: Bad credentials"* ]]
  [ "$(listens 5)" -eq 1 ]
}

@test "an error gh recovers from by itself does not mute the events after it" {
  declare -f pr checks status >"$FX/helpers"
  stream 5 <<'S'
. "$FX/helpers"
echo "HTTP 429: slow down" >&2
attached; reads 2
echo "HTTP 429: slow down" >&2
pr 5 closed aaaaaaaa clean true; ev state.changed; hang
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 merged" ]
  [ -z "$stderr" ]
}

@test "an event whose read fails is not lost: the read is tried again after growing waits" {
  declare -f pr checks status fail_reads >"$FX/helpers"
  failing_reads
  fail_reads 2 "gh: API rate limit exceeded (HTTP 403)"
  stream 5 <<'S'
. "$FX/helpers"
attached; reads 2
checks pass; fail_reads 3 "gh: Bad Gateway (HTTP 502)"; ev check_suite.status.changed; reads 3
pr 5 closed aaaaaaaa clean true; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 checks-done pass
o/r#5 merged" ]
  [[ "$stderr" == *"pr-watch: reread pr=5 failed=3 wait=20 stderr=gh: Bad Gateway (HTTP 502)"* ]]
  [ "$(sed -n 's/^pr-watch: wait //p' <<<"$stderr" | tr '\n' ' ')" = "5 10 5 10 20 " ]
  [ "$(listens 5)" -eq 1 ]
}

@test "a PR that cannot be read (404, 401) falls back at once, with no retry and no subscription" {
  failing_reads
  fail_reads 1 "gh: Not Found (HTTP 404)"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == "pr-watch: fallback=poll reason=not-found pr=5 exit=- stderr=gh: Not Found (HTTP 404)"* ]]
  fail_reads 1 "gh: Bad credentials (HTTP 401)"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [[ "$stderr" == "pr-watch: fallback=poll reason=auth pr=5 exit=- stderr=gh: Bad credentials (HTTP 401)"* ]]
  [ "$(grep -c '^event listen --resource' "$FX/calls" || true)" -eq 0 ]
}

@test "auth (exit 4, or a refused token's HTTP 401 and exit 1) is not retried; the poll runs once" {
  stream 5 <<'S'
printf 'HTTP 401: Bad credentials (https://api.github.com/event-subscriptions)\nTry authenticating with:  gh auth login -h github.com\n' >&2
exit 1
S
  stream 6 <<'S'
echo "To get started with GitHub CLI, please run:  gh auth login" >&2
exit 4
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=auth pr=5 exit=1 stderr=HTTP 401: Bad credentials"* ]]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=auth pr=6 exit=4 stderr=To get started with GitHub CLI, please run:  gh auth login"* ]]
  [ "$(listens 5)" -eq 1 ]
  [ "$(cat "$BATS_TEST_TMPDIR/pr-ready-calls")" = "pr-ready --repo o/r --delta" ]
}

# --- nothing left behind ------------------------------------------------------------------------
# until_ok CMD...: wait until CMD succeeds (20 s at most).
until_ok() {
  local i=0
  until "$@"; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || { echo "timed out: $*" >&2; return 1; }
    sleep 0.05
  done
}
gone() { ! kill -0 "$1" 2>/dev/null; }
recorded_gh() { [ -s "$FX/gh-pid" ] && [ "$(full_reads 5)" -ge 2 ]; }
# arm_hanging: a watch on PR 5 in the background (WPID) whose gh (GHPID) stays attached.
arm_hanging() {
  stream 5 <<<'attached; hang'
  "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 >"$BATS_TEST_TMPDIR/out" 2>&1 3>&- &
  WPID=$!
  until_ok recorded_gh
  GHPID=$(cat "$FX/gh-pid")
}

@test "gh's PID is recorded with its start time; SIGTERM stops gh and removes the record (#789)" {
  arm_hanging
  read -r pid _ <"$SD/pr-watch.pids.$WPID/listen-5"
  [ "$pid" = "$GHPID" ]
  [ "$(cat "$SD/pr-watch.pids.$WPID/listen-5")" = "$(. "$SCRIPTS/_proc_start.sh"; proc_record "$GHPID")" ]
  kill -TERM "$WPID"
  rc=0; wait "$WPID" || rc=$?
  [ "$rc" -eq 143 ]
  gone "$GHPID"
  [ -z "$(ls -A "$SD")" ]
  [ ! -s "$BATS_TEST_TMPDIR/out" ]
}

@test "a watch killed with SIGKILL: its guard stops gh and removes the record (#789)" {
  export PR_WATCH_GUARD=1
  arm_hanging
  read -r guard _ <"$SD/pr-watch.pids.$WPID/guard"
  kill -KILL "$WPID"
  until_ok gone "$GHPID"
  until_ok gone "$guard"
  [ -z "$(ls -A "$SD")" ]
}

@test "the watch ends, and stops gh, when the process that started it dies" {
  export PR_WATCH_GUARD=1
  stream 5 <<<'attached; hang'
  # The parent waits for the watch, as the host's Monitor does.
  bash -c '"$1" watch --repo o/r --prs 5 & echo $! >"$2"; wait' _ "$SCRIPTS/pr-watch.sh" "$BATS_TEST_TMPDIR/wpid" >/dev/null 2>&1 3>&- &
  parent=$!
  until_ok recorded_gh
  GHPID=$(cat "$FX/gh-pid")
  kill -KILL "$parent"
  until_ok gone "$GHPID"
  until_ok gone "$(cat "$BATS_TEST_TMPDIR/wpid")"
  until_ok test ! -e "$SD/pr-watch.armed"
}

@test "watch and guard both killed: the next watch stops the gh left behind, never a reused PID" {
  arm_hanging
  dir="$SD/pr-watch.pids.$WPID"
  read -r guard _ <"$dir/guard"
  read -r shell _ <"$dir/stream-5"
  kill -KILL "$guard" "$shell" "$WPID"
  wait "$WPID" 2>/dev/null || true
  until_ok gone "$WPID"
  kill -0 "$GHPID"
  sleep 300 3>&- &
  LIVE=$!
  echo "$LIVE Thu Jan  1 00:00:00 1970" >"$dir/listen-6"
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  until_ok gone "$GHPID"
  kill -0 "$LIVE"
  [ -z "$(ls -A "$SD")" ]
}

# stranger: a process that is not the watch's (LIVE), under another parent than the watch's.
stranger() {
  bash -c 'sleep 300 >/dev/null 2>&1 3>&- & echo $!' >"$BATS_TEST_TMPDIR/stranger"
  LIVE=$(cat "$BATS_TEST_TMPDIR/stranger")
}

@test "the watch's PID went to a stranger: the guard cleans up and signals only its own" {
  export PR_WATCH_GUARD=1
  arm_hanging
  read -r guard _ <"$SD/pr-watch.pids.$WPID/guard"
  stranger
  echo "$LIVE Thu Jan 1 00:00:00 1970" >"$BATS_TEST_TMPDIR/watch"
  # The guard reads whom it guards once, at its start: give it the stranger from the first look.
  kill -KILL "$WPID" "$guard"
  wait "$WPID" 2>/dev/null || true
  sed -n '/^read_record()/,/^}/p; /^is_gone()/,/^}/p; /^stop_recorded()/,/^}/p; /^guard()/,/^}/p' "$SCRIPTS/pr-watch.sh" >"$BATS_TEST_TMPDIR/guard.sh"
  mv "$BATS_TEST_TMPDIR/watch" "$SD/pr-watch.pids.$WPID/.watch"
  run bash -c 'set -euo pipefail; . "$3"; . "$1"; pids=$2; pause() { :; }; cleanup() { stop_recorded "$pids"; }; guard' \
    _ "$BATS_TEST_TMPDIR/guard.sh" "$SD/pr-watch.pids.$WPID" "$SCRIPTS/_proc_start.sh"
  [ "$status" -eq 0 ]
  until_ok gone "$GHPID"
  [ ! -e "$SD/pr-watch.pids.$WPID" ]
  kill -0 "$LIVE"
}

@test "an armed file whose PID went to a stranger is taken over, its gh stopped, the stranger spared" {
  arm_hanging
  read -r guard _ <"$SD/pr-watch.pids.$WPID/guard"
  read -r shell _ <"$SD/pr-watch.pids.$WPID/stream-5"
  kill -KILL "$guard" "$shell" "$WPID"
  wait "$WPID" 2>/dev/null || true
  stranger
  mv "$SD/pr-watch.pids.$WPID" "$SD/pr-watch.pids.$LIVE"
  echo "$LIVE Thu Jan 1 00:00:00 1970" >"$SD/pr-watch.pids.$LIVE/.watch"
  echo "pid=$LIVE host=${HOSTNAME:-$(uname -n)} since=1 mode=events prs=5" >"$SD/pr-watch.armed"
  run "$SCRIPTS/pr-watch.sh" mode --repo o/r
  [ "$output" = "mode o/r polling pr-watch=dead" ]
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  until_ok gone "$GHPID"
  kill -0 "$LIVE"
  [ -z "$(ls -A "$SD")" ]
}

# no_start_times: a host on which neither /proc nor ps says when a process started.
no_start_times() {
  export ORCHESTRATE_PROC_ROOT="$BATS_TEST_TMPDIR/no-proc"
  printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/bin/ps"
  chmod +x "$BATS_TEST_TMPDIR/bin/ps"
}

@test "without a working ps: no subscription, the poll instead, and SIGTERM still ends it all" {
  no_start_times
  PR_WATCH_FAKE_SLEEP=0 "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --poll 300 --polls 2 >"$BATS_TEST_TMPDIR/out" 2>&1 3>&- &
  WPID=$!
  until_ok grep -q 'poll READY' "$BATS_TEST_TMPDIR/out"
  poller=$(command -p ps -A -o pid=,ppid= | awk -v p="$WPID" '$2 == p { print $1 }')
  [ -n "$poller" ]
  [[ "$(cat "$BATS_TEST_TMPDIR/out")" == *"pr-watch: fallback=poll reason=no-ps"* ]]
  [ ! -e "$FX/calls" ]
  kill -TERM "$WPID"
  rc=0; wait "$WPID" || rc=$?
  [ "$rc" -eq 143 ]
  until_ok gone "$poller"
  [ -z "$(ls -A "$SD")" ]
}

@test "a watch without start times, killed with SIGKILL: its reused PID holds the repo no longer than expires= (#870)" {
  no_start_times
  export ORCHESTRATE_NOW=1000000
  PR_WATCH_FAKE_SLEEP=0 "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --poll 300 --polls 2 >"$BATS_TEST_TMPDIR/out" 2>&1 3>&- &
  WPID=$!
  until_ok grep -q 'poll READY' "$BATS_TEST_TMPDIR/out"
  poller=$(command -p ps -A -o pid=,ppid= | awk -v p="$WPID" '$2 == p { print $1 }')
  kill -KILL $poller "$WPID"
  wait "$WPID" 2>/dev/null || true
  armed=$(cat "$SD/pr-watch.armed")
  [[ "$armed" == *" mode=poll prs=5 reason=no-ps expires=1003900" ]]
  # Its number is a stranger's now.
  stranger
  mv "$SD/pr-watch.pids.$WPID" "$SD/pr-watch.pids.$LIVE"
  echo "${armed/pid=$WPID /pid=$LIVE }" >"$SD/pr-watch.armed"
  ORCHESTRATE_NOW=1003900 run "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [ "$status" -eq 3 ]
  export ORCHESTRATE_NOW=1003901
  run "$SCRIPTS/pr-watch.sh" mode --repo o/r
  [ "$output" = "mode o/r polling pr-watch=dead" ]
  run "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [ "$status" -eq 0 ]
  [ ! -e "$SD/pr-watch.armed" ]
  kill -0 "$LIVE"
  # Once the stranger ends too, the next watch removes the folder left under its number.
  kill "$LIVE"
  until_ok gone "$LIVE"
  run "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$SD")" ]
}

@test "the armed file without start times: written again at each pass; an older copy's counts for a day (#870)" {
  no_start_times
  # The second pass comes with the clock moved on: it writes a later expires=.
  printf '#!/bin/sh\ngrep -o "expires=.*" "%s" >>"%s/expires"\nprintf "5\\tREADY\\tabc\\tMERGEABLE\\t3\\t-\\n"\n' \
    "$SD/pr-watch.armed" "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/scripts/pr-ready.sh"
  printf '#!/bin/sh\nn=$(cat "%s/tick" 2>/dev/null || echo 0); echo $((n + 700)) >"%s/tick"; echo $((5000 + n))\n' \
    "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/bin/date"
  chmod +x "$BATS_TEST_TMPDIR/bin/date"
  # bash 5 reads the time from EPOCHSECONDS, unset here so that both versions ask date.
  printf 'unset EPOCHSECONDS\n' >"$BATS_TEST_TMPDIR/env"
  BASH_ENV="$BATS_TEST_TMPDIR/env" run "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 3
  [ "$status" -eq 0 ]
  [ "$(sort -u "$BATS_TEST_TMPDIR/expires" | wc -l)" -eq 3 ]
  rm "$BATS_TEST_TMPDIR/bin/date"
  sleep 300 3>&- &
  LIVE=$!
  echo "pid=$LIVE host=${HOSTNAME:-$(uname -n)} since=1000 mode=poll prs=5 reason=no-ps" >"$SD/pr-watch.armed"
  ORCHESTRATE_NOW=87400 run "$SCRIPTS/pr-watch.sh" mode --repo o/r
  [ "$output" = "mode o/r polling pr-watch=fallback:no-ps" ]
  ORCHESTRATE_NOW=87401 run "$SCRIPTS/pr-watch.sh" mode --repo o/r
  [ "$output" = "mode o/r polling pr-watch=dead" ]
  # A watch that has a start time is not judged by the clock.
  echo "pid=$LIVE host=${HOSTNAME:-$(uname -n)} since=1000 mode=poll prs=5 reason=cap" >"$SD/pr-watch.armed"
  ORCHESTRATE_NOW=87401 run "$SCRIPTS/pr-watch.sh" mode --repo o/r
  [ "$output" = "mode o/r polling pr-watch=fallback:cap" ]
}

@test "Linux: the clock is set while a watch runs: it stays the repo's watch, and SIGTERM stops its gh (#870)" {
  # A Linux host: /proc/PID/stat, written by cat from what the real ps says, and a ps whose start times
  # move with the clock ($BATS_TEST_TMPDIR/stepped).
  export ORCHESTRATE_PROC_ROOT="$BATS_TEST_TMPDIR/proc"
  mkdir -p "$ORCHESTRATE_PROC_ROOT/sys/kernel/random"
  echo 0b7a4c1e-93f5-4b0e-8d5f-6f2f6d1f0a11 >"$ORCHESTRATE_PROC_ROOT/sys/kernel/random/boot_id"
  cat >"$BATS_TEST_TMPDIR/bin/cat" <<'S'
#!/bin/sh
case "${1:-}" in
  "$ORCHESTRATE_PROC_ROOT"/*/stat)
    p=${1%/stat} p=${p##*/}
    set -- $(LC_ALL=C TZ=UTC0 /bin/ps -o lstart= -o stat= -o ppid= -p "$p")
    [ $# -eq 7 ] || exit 1
    echo "$p (x) S $7 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 $(echo "$3$4" | tr -d :) 0 0" ;;
  *) exec /bin/cat "$@" ;;
esac
S
  cat >"$BATS_TEST_TMPDIR/bin/ps" <<'S'
#!/bin/sh
case "$*" in "-o lstart="*) if [ -e "$BATS_TEST_TMPDIR/stepped" ]; then /bin/ps "$@" | sed 's/ [0-9:]* \([0-9]\{4\}\)/ 03:04:05 \1/'; exit; fi ;; esac
exec /bin/ps "$@"
S
  chmod +x "$BATS_TEST_TMPDIR/bin/cat" "$BATS_TEST_TMPDIR/bin/ps"
  export PR_WATCH_GUARD=1
  arm_hanging
  before=$(ps -o lstart= -p "$WPID")
  # Line 1 is all that an older copy reads: ps's time, so it sees a live watch until the clock is set.
  [ "$(cat "$SD/pr-watch.pids.$WPID/.watch")" = "$(. "$SCRIPTS/_proc_start.sh"; hash -r; echo "$WPID $(proc_start_utc "$WPID")"; proc_id "$WPID")" ]
  touch "$BATS_TEST_TMPDIR/stepped"
  [ "$(ps -o lstart= -p "$WPID")" != "$before" ]
  run "$SCRIPTS/pr-watch.sh" mode --repo o/r
  [ "$output" = "mode o/r local-event prs=5" ]
  run "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 3 ]
  # The guard has looked since.
  read -r guard _ <"$SD/pr-watch.pids.$WPID/guard"
  sleep 1.5
  kill -0 "$guard"
  kill -0 "$GHPID"
  kill -TERM "$WPID"
  wait "$WPID" || true
  until_ok gone "$GHPID"
  [ -z "$(ls -A "$SD")" ]
}

@test "a read refused with HTTP 403 six times in a row falls back to the poll; a rate limit never does" {
  failing_reads
  fail_reads 6 "gh: Resource not accessible by personal access token (HTTP 403)"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=forbidden pr=5 exit=- stderr=gh: Resource not accessible"* ]]
  [ "$(sed -n 's/^pr-watch: wait //p' <<<"$stderr" | tr '\n' ' ')" = "5 10 20 40 80 " ]
  fail_reads 8 "gh: You have exceeded a secondary rate limit (HTTP 403)"
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$output" = "o/r#5 merged" ]
  [[ "$stderr" != *"fallback=poll"* ]]
}

@test "with the budget pacer on, the attach is still seen as it happens and gh is what is recorded" {
  export ORCHESTRATE_GH_BUDGET=1 GH_BUDGET_FAKE_SLEEP=1
  echo '{"resources":{"core":{"limit":5000,"remaining":5000,"reset":0}}}' >"$FX/rate.json"
  gh_route "api rate_limit" rate.json
  arm_hanging
  read -r pid _ <"$SD/pr-watch.pids.$WPID/listen-5"
  [ "$pid" = "$GHPID" ]
  kill -TERM "$WPID"
  wait "$WPID" || true
  gone "$GHPID"
}

@test "a gh that refuses 'event listen' falls back to the poll, says so once with gh's error, and stops reading" {
  touch "$FX/no-listen"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6 --polls 1
  [ "$status" -eq 0 ]
  [ "$(grep -c 'fallback=poll reason=no-gh-event' <<<"$stderr")" -eq 1 ]
  [[ "$stderr" == *"exit=1 stderr=unknown command \"listen\" for \"gh event\""* ]]
  [ "$output" = "o/r#5 poll READY -" ]
  [ "$(grep -c 'pulls/5/reviews' "$FX/calls")" -eq 1 ]
}

@test "gh with no 'event listen' falls back to the poll and says so" {
  touch "$FX/no-event"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=no-gh-event"* ]]
  [[ "$stderr" != *"pr-watch: wait"* ]]
  [ "$output" = "o/r#5 poll READY -" ]
  ! grep -q '^event listen --resource' "$FX/calls"
}

@test "more open PRs than --cap: no subscription, the poll instead" {
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6,7 --cap 2 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=cap (3 PRs > --cap 2)"* ]]
  ! grep -q '^event listen --resource' "$FX/calls"
}

@test "--mine watches the open PRs of ORCHESTRATE_AUTHOR only" {
  echo '[{"number":5,"user":{"login":"me"}},{"number":6,"user":{"login":"else"}}]' >"$FX/open.json"
  gh_route "api repos/o/r/pulls?state=open&per_page=100" open.json
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --mine
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 merged" ]
  ! grep -q 'pulls/6' "$FX/calls"
}

@test "--mine with no open PR of mine exits 0 and says so; an unreadable list is exit 4" {
  echo '[]' >"$FX/open.json"
  gh_route "api repos/o/r/pulls?state=open&per_page=100" open.json
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --mine
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"no open PR to watch"* ]]
  : >"$FX/routes.tsv"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --mine
  [ "$status" -eq 4 ]
}

@test "one watch per repo: a live armed watch refuses a second (exit 3); a dead one's file is taken over" {
  sleep 30 &
  LIVE=$!
  mkdir -p "$SD"
  echo "pid=$LIVE host=${HOSTNAME:-$(uname -n)} since=1 mode=events prs=5" >"$SD/pr-watch.armed"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"already armed for o/r"* ]]
  kill "$LIVE"; wait "$LIVE" 2>/dev/null || true
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ ! -e "$SD/pr-watch.armed" ]
}

@test "mode: traveling, local-event, polling (fallback, dead, none) per repository" {
  sleep 30 &
  LIVE=$!
  h=${HOSTNAME:-$(uname -n)}
  mkdir -p "$ORCHESTRATE_STATE_DIR"/{a__t,b__e,c__f,d__d,e__p}
  echo 2026-12-10T00:00:00Z >"$ORCHESTRATE_STATE_DIR/a__t/TRAVELING"
  echo "pid=$LIVE host=$h since=1 mode=events prs=5,6" >"$ORCHESTRATE_STATE_DIR/b__e/pr-watch.armed"
  echo "pid=$LIVE host=$h since=1 mode=poll prs=5 reason=cap" >"$ORCHESTRATE_STATE_DIR/c__f/pr-watch.armed"
  echo "pid=999999999 host=$h since=1 mode=events prs=5" >"$ORCHESTRATE_STATE_DIR/d__d/pr-watch.armed"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" mode
  [ "$status" -eq 0 ]
  [ "$output" = "mode a/t traveling since=2026-12-10T00:00:00Z
mode b/e local-event prs=5,6
mode c/f polling pr-watch=fallback:cap
mode d/d polling pr-watch=dead
mode e/p polling" ]
  run --separate-stderr "$SCRIPTS/pr-watch.sh" mode --repo b/e
  [ "$output" = "mode b/e local-event prs=5,6" ]
  [ ! -s "$FX/calls" ]
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/empty"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" mode
  [ "$output" = "modes none" ]
}

@test "usage: watch needs one repo and PRs; bad numbers and mode flags are refused with exit 2" {
  for args in "watch --prs 5" "watch --repo o/r" "watch --repo o/r --prs 5,x" "watch --repo o/r --prs 5 --mine" \
    "watch --repo bad --prs 5" "watch --repo o/r --prs 5 --cap 0" "watch --repo o/r --prs 5 --poll x" \
    "mode --prs 5" "watch --repo o/r --prs" "nope" ""; do
    # shellcheck disable=SC2086 # split on purpose
    run --separate-stderr "$SCRIPTS/pr-watch.sh" $args
    [ "$status" -eq 2 ] || { echo "args: $args -> $status"; false; }
  done
  [ ! -s "$FX/calls" ]
  [ ! -e "$ORCHESTRATE_STATE_DIR" ]
}
