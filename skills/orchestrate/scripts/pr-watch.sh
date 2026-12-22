#!/usr/bin/env bash
# Event-driven PR watch for a local orchestrator (#636): follows a set of open PRs with
# `gh event listen --follow` (gh 2.106+), one stream per PR, and prints one line per meaningful
# change, so the host's Monitor wakes the orchestrator within seconds of a PR's CI finishing,
# without a polling tick. Arm one watch per session, under the host's Monitor; keep the timed tick
# only as a long heartbeat (30 min or more).
#
# Usage: pr-watch.sh watch --repo OWNER/REPO (--prs N[,M...] | --mine) [--cap N] [--poll SECONDS]
#                    [--polls N]
#        pr-watch.sh mode [--repo OWNER/REPO]...
#   watch  one line per change on stdout: `<repo>#<n> <kind> [detail]`, kind one of
#            checks-done pass|fail:<checks>   every check run on the head completed
#            merged | closed                  the PR left the open state (its stream ends)
#            review count=<n>                 a review was submitted
#            conflict                         GitHub reports the PR's merge state dirty
#            pushed head=<sha7>               the head changed
#          Each stream is `gh event listen --resource <PR URL> --follow --event <the five PR
#          types> --timeout 24h` (a subscription's lifetime, so a watch killed with no cleanup
#          leaves no gh behind for longer), its events tagged by --jq and its stderr merged in.
#          Each event only wakes the watch: it re-reads the PR (pulls/<n>, the head's check runs
#          and commit statuses, the review count) and prints what differs from the last reading,
#          so an event GitHub repeats, or one that changes nothing above, prints nothing. Events
#          are not replayed, so each attach and reattach of the stream re-reads it the same way.
#          Lines less than a second apart (an attach prints two) share one reading. A read that fails is tried again until it
#          succeeds, after 5, 10, 20 ... at most 300 s. The reading before the stream starts is
#          the baseline and prints nothing.
#          A stream that ends while the PR is open is subscribed again, after the same growing
#          waits, and says `pr-watch: resubscribe pr=<n> reason=timeout|rate-limit|stream-dropped
#          exit=<gh's status> wait=<s>` on stderr: timeout is gh's exit 8, the 24 h bound. A
#          stream that lasted a minute starts the waits over.
#          Falls back to the bounded `pr-ready.sh --repo R --delta` poll (every --poll seconds,
#          default 600, at most --polls passes, default 6; each changed row printed as
#          `<repo>#<n> poll <VERDICT> <detail>`) and says so on stderr with
#          `pr-watch: fallback=poll reason=<reason> ...` where reason is no-gh-event (no `gh event
#          listen`, or a gh that refuses its flags: said once), cap (more PRs open than --cap,
#          default 8; accounts have a limited number of subscriptions), auth (gh exit 4 or HTTP
#          401), not-found (HTTP 404), forbidden (a sixth HTTP 403 in a row on a read, rate limits
#          aside), no-ps (neither Linux's /proc nor `ps -o lstart` says when a process started, so a gh
#          could not be stopped safely), or timeout or stream-dropped for a sixth stream in a row that
#          lasted under a minute (a rate limit never counts). A stream's line carries `pr=<n>
#          exit=<gh's status>` and gh's own last stderr line (`stderr=...`). Other streams keep
#          running.
#          --mine: the open PRs authored by ORCHESTRATE_AUTHOR (else the gh user).
#          While it runs, <state dir>/pr-watch.armed holds `pid= host= since= mode=events|poll
#          prs= [reason=] [expires=]`, and <state dir>/pr-watch.pids.<pid>/ one file per process it started
#          (each gh included), `<pid> <start time>`; both are removed on exit. The watch ends when
#          the process that started it ends. Killed with SIGKILL, its guard process stops the
#          recorded processes within 10 s; the next watch of the repo stops any that are left. A
#          PID is signalled only while it has its recorded start time, checked right before. On Linux
#          a start time is the boot id and the ticks since boot, which setting the clock does not
#          move (_proc_start.sh), on a second line; an older copy reads the first, `ps`'s time, which
#          does move there. A watch in fallback no-ps has none, so its number alone would keep
#          its file valid for ever once it is reused: it writes the file again at each pass, with
#          expires= an hour after the next one is due, and past that the file counts as dead.
#   mode   for each --repo, else each repository with a state dir: one line
#            mode <repo> traveling since=<iso>        the host's TRAVELING marker (travel.sh enter:
#                                                     ci-tick, broker and webhook routine drive it)
#            mode <repo> local-event prs=<list>       a live pr-watch.sh on event streams
#            mode <repo> polling [pr-watch=<state>]   no live watch, or one in fallback=poll
#          `modes none` when no repository has a state dir.
# Env: PR_WATCH_FAKE_SLEEP=1 (tests: waits logged as "pr-watch: wait <s>"), PR_WATCH_GUARD (seconds
#   between the guard's checks, 10), PR_WATCH_STEADY (seconds after which a stream counts as having
#   worked, 60), ORCHESTRATE_STATE_DIR, ORCHESTRATE_AUTHOR, ORCHESTRATE_NOW
# Exit: 0 every watched PR left the open state, the poll bound was reached, or mode printed |
#       2 usage | 3 another live pr-watch.sh already watches the repo on this host (one watch per
#       session) | 4 --mine could not read the gh user or the open PRs
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_proc_start.sh
source "$here/_proc_start.sh"
orch_gh_priority normal

cmd=${1:-}
case "$cmd" in -h | --help) orch_usage; exit 0 ;; esac
[[ -z "$cmd" ]] || shift
repos=() prs="" mine=no cap=8 poll=600 polls=6
bad() { echo "pr-watch.sh: $1" >&2; exit 2; }
while (($#)); do
  case "$1" in
    --repo) [[ -n "${2:-}" ]] || bad "--repo needs OWNER/REPO"; repos+=("$2"); shift 2 ;;
    --prs) prs=${2:-}; shift 2 || bad "--prs needs N[,M...]" ;;
    --mine) mine=yes; shift ;;
    --cap) cap=${2:-}; shift 2 || bad "--cap needs a number" ;;
    --poll) poll=${2:-}; shift 2 || bad "--poll needs seconds" ;;
    --polls) polls=${2:-}; shift 2 || bad "--polls needs a number" ;;
    -h | --help) orch_usage; exit 0 ;;
    *) bad "unknown argument: $1" ;;
  esac
done
for v in "cap:$cap" "poll:$poll" "polls:$polls"; do
  [[ "${v#*:}" =~ ^[1-9][0-9]*$ ]] || bad "--${v%%:*} is a positive number"
done
host=${HOSTNAME:-$(uname -n)}

# --- mode -------------------------------------------------------------------------------------
# read_record FILE: rec_pid and rec_start from a file that proc_record wrote (its second line's start
# time when there is one); both empty when it has no PID or no start time.
read_record() {
  local a="" b="" c="" d="" e="" id=""
  rec_pid="" rec_start=""
  { read -r rec_pid a b c d e; read -r id; } 2>/dev/null <"$1" || true
  if [[ "$id" == "boot "* ]]; then rec_start=$id; elif [[ -n "$e" ]]; then rec_start="$a $b $c $d $e"; fi
  if ! [[ "$rec_pid" =~ ^[1-9][0-9]*$ && -n "$rec_start" ]]; then rec_pid="" rec_start=""; fi
}
# is_gone PID START: PID is no longer the process that started at START: it ended (a zombie is one its
# parent has not reaped yet), or the number is somebody else's now. When this host cannot say, it is
# not gone.
is_gone() {
  proc_look "$1" "$2"
  kill -0 "$1" 2>/dev/null || return 0
  [[ -n "$look_start" ]] || return 1
  [[ "$look_start" == "$2" ]] || return 0
  case "${look_stat:-}" in Z*) return 0 ;; esac
  return 1
}
# watch_gone DIR: the watch that made DIR (its .watch holds "PID START") is gone. Without a start time
# (fallback no-ps) only the PID in DIR's name can say so.
watch_gone() {
  read_record "$1/.watch"
  if [[ -n "$rec_pid" ]]; then is_gone "$rec_pid" "$rec_start"; return; fi
  [[ "${1##*.}" =~ ^[1-9][0-9]*$ ]] && ! kill -0 "${1##*.}" 2>/dev/null
}
# overdue REASON SINCE EXPIRES: a no-ps watch has not written its armed file again in time. An older
# copy's file has no EXPIRES: a day after SINCE.
overdue() {
  local by=$3
  [[ "$1" == no-ps ]] || return 1
  if [[ -z "$by" && "$2" =~ ^[0-9]{1,12}$ ]]; then by=$((10#$2 + 86400)); fi
  [[ "$by" =~ ^[0-9]{1,12}$ ]] && (($(orch_now) > 10#$by))
}
# armed_state FILE: "events <prs>" / "poll <reason>" for a live watch, "dead" for one whose PID is
# gone on this host, empty when FILE is absent.
armed_state() {
  local f=$1 kv kvs=() pid="" h="" mode="" p="" reason="" since="" expires=""
  [[ -f "$f" ]] || return 0
  read -r -a kvs <"$f" || true
  for kv in ${kvs[@]+"${kvs[@]}"}; do
    case "$kv" in pid=*) pid=${kv#*=} ;; host=*) h=${kv#*=} ;; mode=*) mode=${kv#*=} ;; prs=*) p=${kv#*=} ;; reason=*) reason=${kv#*=} ;;
      since=*) since=${kv#*=} ;; expires=*) expires=${kv#*=} ;; esac
  done
  if [[ "$h" == "$host" && -n "$pid" ]]; then
    if ! kill -0 "$pid" 2>/dev/null || watch_gone "${f%/*}/pr-watch.pids.$pid" || overdue "$reason" "$since" "$expires"; then echo dead; return; fi
  fi
  if [[ "$mode" == events ]]; then echo "events $p"; else echo "poll ${reason:-unknown}"; fi
}
if [[ "$cmd" == mode ]]; then
  [[ -z "$prs" && "$mine" == no ]] || bad "mode takes only --repo"
  root=$(orch_state_root)
  if ((${#repos[@]} == 0)) && [[ -d "$root" ]]; then
    for d in "$root"/*__*; do
      [[ -d "$d" ]] || continue
      b=${d##*/}
      repos+=("${b%%__*}/${b#*__}")
    done
  fi
  ((${#repos[@]})) || { echo "modes none"; exit 0; }
  for r in "${repos[@]}"; do
    sd="$root/${r//\//__}"
    if [[ -f "$sd/TRAVELING" ]]; then
      echo "mode $r traveling since=$(head -n 1 "$sd/TRAVELING")"
      continue
    fi
    s=$(armed_state "$sd/pr-watch.armed")
    case "$s" in
      events\ *) echo "mode $r local-event prs=${s#events }" ;;
      poll\ *) echo "mode $r polling pr-watch=fallback:${s#poll }" ;;
      dead) echo "mode $r polling pr-watch=dead" ;;
      *) echo "mode $r polling" ;;
    esac
  done
  exit 0
fi

# --- watch ------------------------------------------------------------------------------------
[[ "$cmd" == watch ]] || { orch_usage >&2; exit 2; }
((${#repos[@]} == 1)) || bad "watch needs exactly one --repo"
repo=${repos[0]}
[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || bad "--repo is OWNER/REPO: $repo"
if [[ "$mine" == yes ]]; then
  [[ -z "$prs" ]] || bad "--prs and --mine are exclusive"
else
  [[ "$prs" =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]] || bad "watch needs --prs N[,M...] or --mine"
fi

orch_state_dir_into sd "$repo"
armed="$sd/pr-watch.armed"
prior=$(armed_state "$armed")
if [[ -n "$prior" && "$prior" != dead ]]; then
  echo "pr-watch: already armed for $repo: $(cat "$armed")" >&2
  exit 3
fi
work=$(mktemp -d)
# A pipe nobody writes to: `read -t` on it waits with no sleep process to leave behind.
mkfifo "$work/never"
pause() { local _; read -r -t "$1" _ <>"$work/never" || true; }

# Every process that can outlive a killed watch has a file in $pids, "PID START" (START from
# proc_look, so a reused PID is never signalled). A program is started as `sh -c "$recorded" sh
# "$here/_proc_start.sh" FILE CMD ...`: the shell writes FILE, then becomes CMD, so CMD never runs unrecorded, and never starts once
# stop_recorded has moved the directory away. $$ stays the PID that `$!` names.
pids="$sd/pr-watch.pids.$$"
# shellcheck disable=SC2016 # expanded by the sh it runs in
recorded='. "$1"; f=$2; shift 2
{ proc_record $$ >"$f.$$" && mv "$f.$$" "$f"; } 2>/dev/null || exit 1
exec "$@"'
record() { # NAME PID: a shell of this script
  { proc_record "$2" >"$pids/$1"; } 2>/dev/null || true
}
# stop_recorded DIR: SIGTERM every process recorded in DIR, SIGKILL one still there after 1 s. The
# streams' shells go first, so none of them acts on its gh ending.
stop_recorded() {
  local dir="$1.stop.$$" f i live sig=TERM
  mv "$1" "$dir" 2>/dev/null || return 0
  for ((i = 1; i <= 20; i++)); do
    live=no
    for f in "$dir"/stream-* "$dir"/*; do
      [[ -f "$f" ]] || continue
      read_record "$f"
      [[ -n "$rec_pid" ]] || continue
      proc_look "$rec_pid" "$rec_start"
      [[ "$look_start" == "$rec_start" ]] || continue
      live=yes
      kill "-$sig" "$rec_pid" 2>/dev/null || true
    done
    [[ "$live" == yes ]] || break
    ((i < 10)) || sig=KILL
    sleep 0.1
  done
  rm -rf "$dir"
}
cleanup() {
  trap '' TERM INT HUP
  # Without start times nothing is recorded: stop this shell's own running children.
  if [[ -z "$self" ]]; then for p in $(jobs -pr); do kill "$p" 2>/dev/null || true; done; fi
  stop_recorded "$pids"
  [[ ! -f "$armed" ]] || ! grep -q "^pid=$$ " "$armed" || rm -f "$armed"
  rm -rf "$work"
}
proc_look "$$"
self=$look_start
trap cleanup EXIT
trap 'exit 143' TERM INT HUP

# guard: ends the watch when the process that started it is gone, and cleans up after a watch that
# was killed before it could. It checks who has the PID right before each signal: once the watch is
# gone, the number may be a stranger's.
guard() {
  local p s sig
  read_record "$pids/.watch"; p=$rec_pid s=$rec_start
  [[ -n "$p" ]] || return 0
  while :; do
    pause "${PR_WATCH_GUARD:-10}"
    ! is_gone "$p" "$s" || break
    [[ -n "$look_ppid" && "$look_ppid" != "$PPID" ]] || continue
    for sig in TERM KILL; do
      ! is_gone "$p" "$s" || break
      [[ -n "$look_start" ]] || continue 2   # it could not be read just now: look again
      kill "-$sig" "$p" 2>/dev/null || true
      pause 5   # on TERM, its cleanup stops this guard
    done
    break
  done
  rm -f "$pids/guard"
  cleanup
}

# What a watch killed together with its guard left behind.
for d in "$sd"/pr-watch.pids.*; do
  [[ -d "$d" ]] && watch_gone "$d" || continue
  stop_recorded "$d"
done

if [[ "$mine" == yes ]]; then
  author=$(orch_author) || { echo "pr-watch: cannot read the gh user" >&2; exit 4; }
  list=$(gh api "repos/$repo/pulls?state=open&per_page=100") || { echo "pr-watch: cannot list $repo's open PRs" >&2; exit 4; }
  prs=$(jq -r --arg a "$author" '[.[] | select(.user.login == $a) | .number] | map(tostring) | join(",")' <<<"$list")
fi
IFS=, read -r -a nums <<<"$prs"

since=$(orch_now)
arm() { # MODE [REASON]
  local expires=""
  [[ -n "$self" ]] || expires=$(($(orch_now) + poll + 3600))   # an hour for the pass itself (overdue)
  printf 'pid=%s host=%s since=%s mode=%s prs=%s%s%s\n' "$$" "$host" "$since" "$1" "${prs:--}" "${2:+ reason=$2}" "${expires:+ expires=$expires}" >"$armed.$$"
  mv "$armed.$$" "$armed"
}

nap() {
  if [[ "${PR_WATCH_FAKE_SLEEP:-0}" == 1 ]]; then echo "pr-watch: wait $1" >&2; else pause "$1"; fi
}
# backoff_into VAR N: the wait after the Nth failure in a row: 5, 10, 20 ... at most 300 s.
backoff_into() { printf -v "$1" '%s' "$(($2 > 6 ? 300 : 5 << ($2 - 1)))"; }

# poll_loop REASON: the bounded pr-ready.sh --delta fallback. Runs once per watch, whichever
# caller gets there first.
poll_loop() {
  mkdir "$work/polling" 2>/dev/null || return 0
  local i out num verdict detail
  for ((i = 1; i <= polls; i++)); do
    ((i > 1)) && [[ -n "$self" ]] || arm poll "$1"
    if out=$(sh -c "$recorded" sh "$here/_proc_start.sh" "$pids/poll" "$(orch_script_path pr-ready.sh)" --repo "$repo" --delta 2>/dev/null); then
      while IFS=$'\t' read -r num verdict _ _ _ detail; do
        [[ "$num" =~ ^[0-9]+$ ]] || continue
        echo "$repo#$num poll $verdict${detail:+ $detail}"
      done <<<"$out"
    else
      echo "pr-watch: poll $i/$polls: pr-ready.sh failed" >&2
    fi
    ((i == polls)) || nap "$poll"
  done
  echo "pr-watch: fallback=poll bound reached ($polls passes); re-arm the watch" >&2
}

if ((${#nums[@]} == 0)); then
  echo "pr-watch: no open PR to watch in $repo" >&2
  exit 0
fi
# wait_all: `wait` is the one command a signal's trap interrupts, so the main shell only ever waits.
streams=()
start() { # NAME CMD ARGS...: a function of this script in the background, recorded
  local name=$1 p
  shift
  "$@" &
  p=$!
  streams+=("$p")
  record "stream-$name" "$p"
}
wait_all() { local p; for p in "${streams[@]}"; do wait "$p" || true; done; }

mkdir -p "$pids"
if [[ -z "$self" ]]; then
  echo "pr-watch: fallback=poll reason=no-ps (neither /proc nor ps -o lstart gives start times here, so a gh could be left behind)" >&2
  start poll poll_loop no-ps
  wait_all
  exit 0
fi
record .watch "$$"
guard </dev/null >/dev/null 2>&1 &
p=$!   # record's own process substitution changes $!
record guard "$p"
disown "$p"
if ! gh event listen --help >/dev/null 2>&1; then
  echo "pr-watch: fallback=poll reason=no-gh-event (gh event listen needs gh 2.106+)" >&2
  start poll poll_loop no-gh-event
  wait_all
  exit 0
fi
if ((${#nums[@]} > cap)); then
  echo "pr-watch: fallback=poll reason=cap (${#nums[@]} PRs > --cap $cap)" >&2
  start poll poll_loop cap
  wait_all
  exit 0
fi

# pr_state N: one line "state head mergeable checks reviews": state open|closed|merged; checks
# none|pending|pass|fail:<names> (for an open PR, else -); reviews the count submitted. gh's errors
# go to $work/err-N. Fails with 4 when gh is not authenticated, 5 when the PR is not found, else 1.
pr_state() {
  local n=$1 pr st head ms checks="-" reviews runs sts rc=0 err="$work/err-$1"
  api() { sh -c "$recorded" sh "$here/_proc_start.sh" "$pids/api-$n" gh api "$1" </dev/null 2>"$err"; }
  pr=$(api "repos/$repo/pulls/$n") || rc=$?
  if ((rc)); then
    case "$rc:$(cat "$err")" in 4:* | *"HTTP 401"*) return 4 ;; *"HTTP 404"*) return 5 ;; *) return 1 ;; esac
  fi
  read -r st head ms < <(jq -r '"\(if .merged then "merged" else .state end) \(.head.sha) \(.mergeable_state // "unknown")"' <<<"$pr") || return 1
  if [[ "$st" == open ]]; then
    # Check runs and commit statuses (CI that reports through the status API), first 100 each.
    runs=$(api "repos/$repo/commits/$head/check-runs?per_page=100") || return 1
    sts=$(api "repos/$repo/commits/$head/status?per_page=100") || return 1
    checks=$(printf '%s\n%s\n' "$runs" "$sts" | jq -rs '
      [.[0].check_runs[] | {name, done: (.status == "completed"), bad: (.conclusion as $c | ["failure", "timed_out", "cancelled", "action_required", "startup_failure"] | index($c) != null)}]
      + [.[1].statuses[] | {name: .context, done: (.state != "pending"), bad: (.state == "failure" or .state == "error")}]
      | . as $r
      | if ($r | length) == 0 then "none"
        elif any($r[]; .done | not) then "pending"
        else ([$r[] | select(.bad) | .name | gsub("[[:space:],]"; "_")] | unique) as $f
          | if ($f | length) > 0 then "fail:" + ($f | join(",")) else "pass" end
        end') || return 1
  fi
  reviews=$(api "repos/$repo/pulls/$n/reviews?per_page=100" | jq -r 'length') || return 1
  echo "$st $head $ms $checks $reviews"
}

# report N OLD NEW: the meaningful changes from reading OLD to reading NEW, one line each.
report() {
  local tag="$repo#$1" os oh om oc orv ns nh nm nc nr
  [[ -n "$2" && "$2" != "$3" ]] || return 0
  read -r os oh om oc orv <<<"$2"
  read -r ns nh nm nc nr <<<"$3"
  case "$ns" in
    merged | closed) [[ "$os" == "$ns" ]] || echo "$tag $ns"; return 0 ;;
  esac
  [[ "$nh" == "$oh" ]] || echo "$tag pushed head=${nh:0:7}"
  case "$nc" in
    pass | fail:*) [[ "$nc" == "$oc" && "$nh" == "$oh" ]] || echo "$tag checks-done $nc" ;;
  esac
  [[ "$nm" != dirty || "$om" == dirty ]] || echo "$tag conflict"
  ((nr <= orv)) || echo "$tag review count=$nr"
}

# The event types the watch needs; `gh event listen --help` lists them.
events=com.github.pull_request.check_suite.status.changed.v1,com.github.pull_request.state.changed.v1,com.github.pull_request.review.submitted.v1,com.github.pull_request.head.changed.v1,com.github.pull_request.merge_conflict.v1
# --jq tags each event so gh's status and error lines, merged into the same pipe, are told apart.
evtag="pr-watch-event"
# reread N: read the PR until it succeeds, report what changed since the last reading, and keep the
# new one (follow's `last`). An event is spent once it was read, so a failed read is never skipped.
# Fails only when trying again cannot help: with pr_state's status, or 6 for the sixth HTTP 403 in a
# row that is no rate limit (a token that may not read this).
reread() {
  local now rc fails=0 refused=0 wait err
  while :; do
    rc=0
    now=$(pr_state "$1") || rc=$?
    if ((rc == 0)); then break; fi
    ((rc == 1)) || return "$rc"
    fails=$((fails + 1))
    err=$(cat "$work/err-$1" 2>/dev/null || true)
    case "$err" in
      *"rate limit"* | *"abuse detection"*) refused=0 ;;
      *"HTTP 403"*) refused=$((refused + 1)) ;;
      *) refused=0 ;;
    esac
    ((refused < 6)) || return 6
    backoff_into wait "$fails"
    err=${err%%$'\n'*}
    echo "pr-watch: reread pr=$1 failed=$fails wait=$wait${err:+ stderr=${err:0:120}}" >&2
    nap "$wait"
  done
  report "$1" "$last" "$now"
  last=$now
}
left_open() { case "${last%% *}" in merged | closed) return 0 ;; esac; return 1; }

# follow N: PR N's event streams, one after another, until it leaves the open state. Each event, and
# each attach, re-reads the PR. See the header for when it subscribes again and when it gives up.
follow() {
  local n=$1 last="" line due burst=0 ev="" msg="" why="" gp rc=- bad=0 fails=0 wait t0 now fifo="$work/stream-$1"
  reread "$n" || bad=$?
  if left_open; then echo "$repo#$n ${last%% *}"; return 0; fi
  mkfifo "$fifo"
  while ((bad == 0)); do
    kill -0 "$$" 2>/dev/null || return 0
    ev="" msg="" why="" rc=0 t0=$SECONDS
    # GH_BUDGET_ACTIVE: past the pacer (gh-shim), which holds stderr back until gh ends, so an
    # attach would go unseen, and which would be the recorded process in gh's place.
    GH_BUDGET_ACTIVE=1 sh -c "$recorded" sh "$here/_proc_start.sh" "$pids/listen-$n" \
      gh event listen --resource "https://github.com/$repo/pull/$n" --follow --event "$events" \
      --timeout 24h --jq "\"$evtag \" + (.type // \"-\")" >"$fifo" 2>&1 &
    gp=$!
    # A burst of lines (an attach is two, a push several events) costs one reading: read the PR once
    # the stream was quiet for a second, or 5 s after the burst began.
    due=no
    while :; do
      if [[ "$due" == no ]]; then
        IFS= read -r line || break
      elif ((SECONDS - burst >= 5)) || ! IFS= read -r -t 1 line; then
        due=no
        reread "$n" || { bad=$?; break; }
        ! left_open || break
        continue
      fi
      [[ -n "$line" ]] || continue
      case "$line" in
        "$evtag "*) ev=${line#"$evtag "} why="" ;;
        "Listening for events"*) msg=$line why="" ;;   # "Changes made before this point ..." follows
        # After an error that ends the stream, only advice or usage follows: keep the error.
        *) [[ -z "$why" ]] || continue ;;
      esac
      case "$line" in
        "$evtag "* | "Listening for events"*) ;;
        *", retrying"* | *", reconnecting"* | "Timed out waiting for events"*) msg=$line; continue ;;   # an attach follows, or the end
        "unknown flag"* | "unknown shorthand flag"* | "unknown command"*) msg=$line why=no-gh-event; continue ;;
        *"HTTP 401"*) msg=$line why=auth; continue ;;
        *"HTTP 404"*) msg=$line why=not-found; continue ;;
        *"rate limit"* | *"HTTP 429"*) msg=$line why=rate-limit; continue ;;
        *) msg=$line ;;
      esac
      [[ "$due" == yes ]] || burst=$SECONDS
      due=yes
    done <"$fifo"
    if ((bad)) || left_open; then
      # Its stream may have ended minutes ago, while the PR was read again, and its number may be a
      # stranger's by now. gh is this shell's child: `jobs -pr` lists it only while it runs.
      case " $(jobs -pr | tr '\n' ' ') " in *" $gp "*) kill "$gp" 2>/dev/null || true ;; esac
      wait "$gp" 2>/dev/null || rc=$?
      break
    fi
    wait "$gp" 2>/dev/null || rc=$?
    ((rc != 4)) || why=auth
    case "$why" in no-gh-event | auth | not-found) break ;; esac
    ((rc != 8)) || why="timeout"
    why=${why:-stream-dropped}
    ((SECONDS - t0 < ${PR_WATCH_STEADY:-60})) || fails=0
    fails=$((fails + 1))
    if ((fails >= 6)) && [[ "$why" != rate-limit ]]; then
      if now=$(pr_state "$n"); then report "$n" "$last" "$now"; last=$now; fi
      break
    fi
    backoff_into wait "$fails"
    echo "pr-watch: resubscribe pr=$n reason=$why exit=$rc wait=$wait${msg:+ stderr=${msg:0:120}}" >&2
    nap "$wait"
  done
  if left_open; then return 0; fi
  if ((bad)); then
    # Reading the PR failed for good: that error, not the stream's last message.
    msg=""
    case "$bad" in 4) why=auth ;; 5) why=not-found ;; *) why=forbidden ;; esac
    read -r msg <"$work/err-$n" || true
  fi
  # A gh without these flags fails every stream the same way: say it once.
  if [[ "$why" != no-gh-event ]] || mkdir "$work/said-no-gh-event" 2>/dev/null; then
    echo "pr-watch: fallback=poll reason=$why pr=$n exit=$rc${msg:+ stderr=${msg:0:120}}${ev:+ last-event=${ev:0:80}}" >&2
  fi
  poll_loop "$why"
}

arm events
for n in "${nums[@]}"; do start "$n" follow "$n"; done
wait_all
