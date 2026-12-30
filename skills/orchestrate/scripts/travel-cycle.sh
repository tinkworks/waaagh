#!/usr/bin/env bash
# One traveling-mode orchestrator pass for a target repository (traveling-mode.md, "Hourly cycle"):
# what the hourly cloud routine runs while the host is off. It writes no code, never merges or posts
# orchestrate/review with its own identity (the App broker does: app-broker.sh), and works only
# while the store says MODE=traveling and it holds the store's lease.
#
# Usage: travel-cycle.sh run --repo OWNER/REPO --store DIR --holder ID [--app LOGIN]
#                            [--merge-cap N] [--review-cap N] [--repair-cap N] [--busy N]
#                            [--repair-total N] [--fix-first-total N] [--workers N] [--ready-label L] [--stale-hours H] [--route-low N] [--route-cap N]
#                            [--route-hours H] [--route-again-hours H] [--schedule-hours H] [--dry-run]
#        travel-cycle.sh refill --repo OWNER/REPO --store DIR --holder cloud-refill:ID [--target N]
#                            [--busy N] [--workers N] [the other options of run, --dry-run too]
#   --store   a checkout of the state store; its <owner>__<repo>/ folder is the state dir
#   --holder  this run's lease holder id, e.g. cloud-run:<session id>
#   --app     the App's login, whose orchestrate/review statuses count (default ORCHESTRATE_APP_LOGIN,
#             else tinkworks-bot[bot] on a tinkworks repository, else waaagh-bot[bot])
#   caps      merges per pass (8), cloud-review labels per pass (6), cloud-repair labels per pass
#             (4), worker labels live at once before dispatch stops (10)
#   --repair-total  automatic repairs of one PR in all, whatever its heads (6; 0 starts none)
#   --fix-first-total  of those, repairs that a review's fix-first alone asked for (3; 0 starts none)
#   --workers  implement workers in flight in this repository at once (#904). Default: the number in
#              the store's <owner>__<repo>/workers file, else 3. 0 dispatches nothing
#   --ready-label  issues a cloud worker may take (default cloud-ready)
#   --stale-hours  a worker label this old with no activity on its item is removed (default 3)
#   --route-low    fewer dispatchable --ready-label issues than this asks for routing (default twice
#                  --busy); --route-cap issues per request (10); --route-hours between requests (6);
#                  --route-again-hours before an issue still unrouted is asked for again (72)
#   --schedule-hours  at most this often, the scheduled workflows are read (6; 0 never)
#   --target   refill only: open non-draft PRs that count, plus workers in flight with no open PR, that
#              it fills up to (#666). Default: the number in the store's <owner>__<repo>/refill-target
#              file, else 6
#   --dry-run  read everything, take no lease and write nothing: each write is printed as
#              `would <action> ...` instead, and a "workers:" line says how many implement workers this
#              pass and the next could start, with the issues it would have routed
# refill (#666) is the supply of pull requests, a routine of its own ("travel: refill"): steps 1, 3, 7, 7b, 8
#   and 9 below and no other, so it merges, reviews and repairs nothing. What differs:
#   - First it compares the open issues and PRs (numbers, labels, drafts) and its limits with what its last pass
#     saw. The same: that pass is repeated 1 hour after it, then 2, then every 4, and a start in between ends
#     "skipped=unchanged" with no lease and no write. Anything changed: it runs at once. So does a worker slot
#     that has freed since with time alone (a dispatch now --stale-hours old, its PR open): no label shows that.
#   - Step 7 also stops at --target, except for a main-red issue; step 7b asks for routing when the dispatchable issues were fewer than
#     twice the slots that were empty (--route-low sets a fixed number).
#   - It journals "refill". While the last such row is under 6 hours old, run leaves steps 7 and 7b to it;
#     with no refill routine, or a dead one, run does them itself.
#   - run and refill start on the same merge: each waits up to 5 minutes for the other's lease.
# Labels start paid runs, and a trigger's label filter matches every label the item carries, not the one
#   just added (#904). So: a worker's label (cloud-dispatch, cloud-repair, cloud-review, cloud-triage) is
#   always added alone and last; the worker takes it off first (travel-claim.sh) and carries a mark no
#   trigger filters on (cloud-dispatched, cloud-repairing, cloud-reviewing, cloud-triaging); a pull
#   request has one worker at a time; and cloud-tick comes off once a pass has seen it.
# Steps, each journaled to the store (journal.tsv) unless --dry-run:
#   1 lease     MODE must be traveling and the lease must be free, expired or this holder's. It is for 10
#               minutes, so a pass that dies stops the repository no longer than that; before each step
#               and each item in it, one last renewed 2 minutes ago is renewed (keep_lease). A
#               pass that finds it lost, or cannot renew it in time, stops there
#   2 main      main-health.sh, reported as main=<state>; it never stops merging (forward-fix.md:
#               a red main is one worklane's job while the rest keep merging). Red: file the
#               main-red issue (or comment on the open one) with cloud-triage, once per set of red
#               runs (again when GitHub refused the label); that issue is the one fix lane's claim
#   2b schedules  every --schedule-hours, schedule-health.sh: a red scheduled workflow gets an issue of its own,
#               labelled schedule-red, with cloud-triage; at most 3 a pass. While that issue is open a new red run
#               is a comment on it with cloud-triage again, but only when 7 days have gone by and nothing on it
#               says that somebody has it (cloud-ready, a worker's label, hold, a decision or a person needed). Its
#               fix is an issue like any other: no priority over them, and it waits for a slot. A triage run that
#               died is asked for again, 3 starts in all for a red run or in 7 days, then the owner is told
#   3 settle    review-ledger.sh settle; end a repair --stale-hours old whose PR carries neither
#               cloud-repair nor cloud-repairing (its worker ended without a REPAIR-END comment): the PR stays held until
#               a review says ship; mirror the App's orchestrate/review statuses into the
#               ledger; confirm earlier merge requests that GitHub shows merged; remove worker
#               labels and marks (triage's only on main-red and schedule-red issues) older than --stale-hours with no
#               activity since; remove cloud-dispatched
#               from an issue whose work/<N>-auto PR merged after its latest dispatch (a "Part of
#               #N" PR leaves the issue open, cloud-ready kept), or that has no open PR on that
#               branch or naming #N and is --stale-hours idle. Here and in steps 7 and 7b only a PR
#               that counts is one: from a branch of this repository, or by an OWNER, a MEMBER or the
#               App (orch_pr_counts in _lib.sh). Any other that names such an issue gets a
#               "pr-ignored" line and changes nothing
#   4 merge     whether main is green, red or unknown: READY (pr-ready.sh: the PR's own checks
#               green), App status success at the head (newer than any answered thread the row
#               counts: pr-ready.sh answered:<time>), latest ledger verdict ship, no repair in
#               flight, not held: app-broker.sh merge
#   5 review    READY PRs, and PRs otherwise READY but held until review-ship (a repair's hold)
#               or SKIP review:stale (the head moved past its ship verdict), with no App status at the head (or none newer than an answered thread), no
#               worker's label or mark and no review asked for at that head in the last hour: add
#               cloud-review
#   6 repair    BLOCK PRs with a failing check or a conflict; PRs SKIP review:stale or
#               review:fix-first, or held until review-ship (never the hold label or an owner's
#               hold), whose judged verdict is BLOCK with a failing check or a conflict; BLOCK PRs
#               whose only blocker is unresolved review threads (no review-ship hold; only threads that
#               count, _threads.sh: any other gets a "thread-ignored" line); and PRs whose
#               App orchestrate/review at the head is failure (fix-first); with no worker's label
#               or mark (a review's too), no repair in flight and none added at this head in the last hour (all but the first kind:
#               none ever at that head): add it and record the repair (review-ledger.sh repair).
#               A Dependabot PR is never labelled: a conflict gets `@dependabot rebase` once per head
#   7 dispatch  open --ready-label issues, main-red first, then by priority:p<0-9> label (none: last), then
#               the oldest, opened by somebody trusted (orch_mark_outside in _lib.sh; any other gets an
#               "outside" line and starts nothing), with no worker or triage label, no open PR closing
#               them, no open blocker (open-blockers.sh), no `hold` label and not held by another engine
#               (`hive: in progress`, hive-ready, an active lanes.tsv row, a cloud-sessions.tsv
#               dispatch of the last 24 hours): add cloud-dispatched, then cloud-dispatch, until
#               --workers are in flight, or those and the PRs with a worker label are --busy. In flight:
#               every issue with either label, but not one whose open PR's dispatch is over
#               --stale-hours old
#               An issue whose last worker opened no PR and commented instead waits for a newer comment: see answer()
#   7b route    fewer than --route-low dispatchable --ready-label issues left after step 7 (no worker
#               label, no open PR closing them, not found blocked): ask worker-triage to route the
#               oldest --route-cap unrouted open issues (no route label, no skip label, not
#               excluded by the owner: route:parked or a label in <state dir>/route-exclude; opened
#               by the owner or a bot of ours, unassigned, no worker label or hold, not held by
#               another engine as in step 7, no open PR
#               naming it, not asked for in the last --route-again-hours). One open route-request
#               issue carries the batch and cloud-triage, like main-red; no new request within
#               --route-hours of the last. A cloud-triage or cloud-triaging left on it longer is a
#               failed run: the label is taken off and added again with the next batch (#672)
#   Steps 5 to 7 give up after 3 automatic starts: a review with no App status since, a repair of a failing
#               check at one head (the other repairs: 1), a dispatch with no merged PR since. A PR gets
#               --repair-total repairs in all: a repair that pushes one failing head after another
#               never reaches the limit per head, and a push does not start this count again. At most
#               --fix-first-total of them are for a review's fix-first alone. A "gave
#               up" line for the owner says so; the worker's label added by hand starts one more. A label
#               nobody took counts for none of these; from the third in a row an "untaken" line says so
#   8 hygiene   strip Co-Authored-By and "Generated with" lines from bodies of PRs on work/*-auto
#   9 release   journal the pass and release the lease
# Output: progress lines; then, when there is anything only the owner can look at (review threads and
#   pull requests by people who don't count, replies nobody can judge, work given up on), "for the
#   owner:" and a line for each with its link, those that hold a merge first, then those by people who may be members, at most 20 and then "and <n> more"; last, always,
#   one summary line. The routine's report ends with this part (templates/routines/orchestrator.txt):
#   pass merged=<n> reviews=<n> repairs=<n> dispatched=<n> main=<green|red|unknown> [skipped=<why>] [store=<what>]
#   refill dispatched=<n> supply=<n> pipeline=<n> target=<n> [skipped=<why>] [store=<what>]
#   store= appears only when the store missed a write: lease-not-released (it stays held until it
#   expires), lease-lost (it expired and another run took it), lease-not-renewed (the pass stopped
#   before it expired), journal-rows-lost:<n>
# Exit: 0 the pass ran, or was skipped (mode local, lease held) | 3 the store or GitHub could not be
#   read where the pass cannot go on | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_outgoing.sh
source "$here/_outgoing.sh"
orch_gh_priority normal

op=${1:-}
[[ "$op" == run || "$op" == refill ]] || { [[ "${1:-}" == -h || "${1:-}" == --help ]] && { orch_usage; exit 0; }; orch_usage >&2; exit 2; }
shift
repo="" store="" holder="" app="" merge_cap=8 review_cap=6 repair_cap=4 repair_total=6 fix_first_total=3 busy=10 wlimit="" ready_label=cloud-ready stale_h=3 dry=no
route_low="" route_cap=10 route_h=6 route_again_h=72 schedule_h=6 target=""
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 ;;
    --store) store=${2:-}; shift 2 ;;
    --holder) holder=${2:-}; shift 2 ;;
    --app) app=${2:-}; shift 2 ;;
    --merge-cap) merge_cap=${2:-}; shift 2 ;;
    --review-cap) review_cap=${2:-}; shift 2 ;;
    --repair-cap) repair_cap=${2:-}; shift 2 ;;
    --repair-total) repair_total=${2:-}; shift 2 ;;
    --fix-first-total) fix_first_total=${2:-}; shift 2 ;;
    --busy) busy=${2:-}; shift 2 ;;
    --workers) wlimit=${2:-}; shift 2 ;;
    --target) target=${2:-}; shift 2 ;;
    --ready-label) ready_label=${2:-}; shift 2 ;;
    --stale-hours) stale_h=${2:-}; shift 2 ;;
    --route-low) route_low=${2:-}; shift 2 ;;
    --route-cap) route_cap=${2:-}; shift 2 ;;
    --route-hours) route_h=${2:-}; shift 2 ;;
    --route-again-hours) route_again_h=${2:-}; shift 2 ;;
    --schedule-hours) schedule_h=${2:-}; shift 2 ;;
    --dry-run) dry=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "travel-cycle.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
for v in merge_cap review_cap repair_cap repair_total fix_first_total busy wlimit target stale_h route_low route_cap route_h route_again_h schedule_h; do
  [[ -n "${!v}" || "$v" != wlimit && "$v" != target && "$v" != route_low ]] || continue   # not given: set below
  [[ "${!v}" =~ ^[0-9]{1,9}$ ]] && printf -v "$v" %d "$((10#${!v}))" || { echo "travel-cycle.sh: caps and --stale-hours must be numbers" >&2; exit 2; }
done
[[ "$op" == refill || -z "$target" ]] || { echo "travel-cycle.sh: --target goes with refill" >&2; exit 2; }
[[ "$op" == refill ]] || route_low=${route_low:-$((busy * 2))}
[[ "$repo" == */* && -n "$store" && -n "$holder" ]] || { echo "travel-cycle.sh: --repo, --store and --holder are required" >&2; exit 2; }
[[ -n "$app" ]] || orch_app_login_into app "$repo"
[[ -d "$store/.git" ]] || { echo "travel-cycle.sh: --store must be a checkout of the state store" >&2; exit 2; }
export ORCHESTRATE_STATE_DIR=$store ORCHESTRATE_GH_API=${ORCHESTRATE_GH_API:-rest}
ns=${repo//\//__} sdir="$store/$ns"
now=$(orch_now)
# store_number VAR FILE DEFAULT: the number in the store's FILE, else DEFAULT.
store_number() {
  local w
  printf -v "$1" '%s' "$3"
  [[ -s "$sdir/$2" ]] || return 0
  w=$(sed -E 's/#.*//; s/[[:space:]]//g' "$sdir/$2" | awk 'NF { print; exit }')
  if [[ "$w" =~ ^[0-9]{1,3}$ ]]; then printf -v "$1" '%s' "$((10#$w))"
  else echo "$2: $ns/$2 is not a number, using $3"; fi
}
# The one setting for the workers in flight (#904): --workers, else the store's file, else 3.
[[ -n "$wlimit" ]] || store_number wlimit workers 3
[[ "$op" == run || -n "$target" ]] || store_number target refill-target 6
merged=0 reviews=0 repairs=0 dispatched=0 main=unknown leased=no lost_rows=0 supply=0 pipeline=0 handed=no
max_starts=3   # automatic starts of one worker for one item (a PR: at one head), each a paid run

ts() { orch_run travel-store.sh "$@" --store "$store" --repo "$repo"; }
say() { printf '%s\n' "$*"; }
journal() { # ACTION DETAIL
  [[ "$dry" == yes ]] || ts journal --actor "$holder" --action "$1" --detail "$2" >/dev/null || lost_rows=$((lost_rows + 1))
}
# release: give the lease back, once; what went wrong, if anything, goes in $store_note.
store_note=""
release() {
  [[ "$leased" == yes ]] || return 0
  leased=no
  local rc=0; ts lease release --holder "$holder" >/dev/null || rc=$?
  case "$rc" in 0) ;; 4) store_note=lease-lost ;; *) store_note=lease-not-released ;; esac
}
# keep_lease: before a step or an item of one. Renews the lease once it is $lease_renew seconds old, so at least
# lease_ttl - lease_renew seconds (8 minutes) are left for what comes next. Another run has it, or it could not be
# renewed until its last minute: the pass ends here, before it writes to GitHub beside another. By SECONDS, since $now stands still.
lease_ttl=${ORCHESTRATE_LEASE_TTL:-600} lease_renew=${ORCHESTRATE_LEASE_RENEW:-120} lease_at=0 renew_at=0
keep_lease() {
  [[ "$leased" == yes ]] && ((SECONDS >= renew_at)) || return 0
  local rc=0 at=$SECONDS
  ts lease renew --holder "$holder" --ttl "$lease_ttl" >/dev/null </dev/null || rc=$?
  case "$rc" in
    0) lease_at=$at renew_at=$((at + lease_renew)); return 0 ;;
    4) leased=no store_note=lease-lost ;;
    *)
      renew_at=$((SECONDS + 30))   # the next try
      ((SECONDS - lease_at >= lease_ttl - 60)) || return 0
      store_note=lease-not-renewed ;;
  esac
  say "the pass stops here: $store_note"
  finish
}
# for_owner: print the lines on stdin and keep them for the end of the report, each once.
owner_lines=""
for_owner() {
  local l
  while IFS= read -r l; do
    [[ -n "$l" ]] || continue
    say "$l"
    [[ $'\n'"$owner_lines" == *$'\n'"$l"$'\n'* ]] || owner_lines+=$l$'\n'
  done
}
# ask_sweep: once, however the pass ends, if it added a worker's label. travel-sweep.yml looks from now on whether the
# labels were taken, and adds one again that nobody took in seven minutes: about one label event in a hundred never
# reaches its routine. A repository without the workflow ignores this.
asked_any=no   # a worker's label was added in this pass
ask_sweep() {
  [[ "$asked_any" == yes && "$dry" == no ]] || return 0
  asked_any=no
  gh api -X POST "repos/$repo/dispatches" -f event_type=travel-sweep >/dev/null 2>&1 </dev/null || true
}
finish() {
  ask_sweep
  release
  [[ -z "$owner_lines" ]] || printf '%s' "$owner_lines" |
    sed -E "s|^(pr-ignored open PR #([0-9]+))|\\1 https://github.com/$repo/pull/\\2|; s|^(not mergeable #([0-9]+))|\\1 https://github.com/$repo/pull/\\2|" |
    awk '/^(thread-(unclear|unknown|request)|not mergeable|gave up (review|repair|triage)) / { hold[++h] = $0; next }
      / may be a member whose membership / { maybe[++m] = $0; next } { rest[++r] = $0 }
      END { print "for the owner:"; n = h + m + r
        for (i = 1; i <= n && i <= 20; i++) print (i <= h ? hold[i] : i <= h + m ? maybe[i - h] : rest[i - h - m])
        if (n > 20) print "and " (n - 20) " more" }'
  ((lost_rows == 0)) || store_note="${store_note:+$store_note,}journal-rows-lost:$lost_rows"
  local line="pass merged=$merged reviews=$reviews repairs=$repairs dispatched=$dispatched main=$main"
  [[ "$op" == run ]] || line="refill dispatched=$dispatched supply=$supply pipeline=$pipeline target=$target"
  say "$line${1:+ skipped=$1}${store_note:+ store=$store_note}"
  exit 0
}
read_json() { orch_run gh-read.sh --json -- api "$1" 2>/dev/null; }
# write ARGS...: a GitHub write (gh api ...), or its `would` line under --dry-run.
write() { if [[ "$dry" == yes ]]; then say "would gh $*"; else gh "$@" >/dev/null; fi; }
add_label() {
  case "$2" in cloud-dispatch | cloud-repair | cloud-review | cloud-triage) asked_any=yes ;; esac
  write api -X POST "repos/$repo/issues/$1/labels" -f "labels[]=$2"
}
remove_label() { write api -X DELETE "repos/$repo/issues/$1/labels/$2"; }
# drop_label N L: remove_label where L may be gone already (a 404 is no failure).
drop_label() { remove_label "$1" "$2" 2>/dev/null || true; }
# starts ITEM LABEL [HEAD] [SINCE] [threads|all|fix-first]: how many workers LABEL started for ITEM, per the journal: for a PR
# at HEAD since SINCE, for an issue since its last merged work/N-auto PR. A label that went stale was never
# taken, so it started nobody. A threads repair fixes no check: it counts only when the last argument is
# threads or all; with fix-first there, only the repairs a review's fix-first asked for count.
starts() {
  local head=${3:-}
  [[ -f "$sdir/journal.tsv" ]] || { echo 0; return; }
  awk -F'\t' -v d="item=$1 label=$2 " -v h="${head:0:9}" -v since="${4:-}" -v t="${5:-}" -v m="item=$1 label=cloud-dispatched pr=" '
    $3 == "label-cleared" && h == "" && index($4, m) == 1 { c = last = 0 }
    index($4 " ", d) != 1 { next }
    $3 == "label" { last = ((h == "" || index($4 " ", " head=" h " ")) && $1 >= since && (t == "fix-first" ? $4 ~ / kind=fix-first$/ : (t != "" || $4 !~ / kind=threads$/))) ? 1 : 0; c += last }
    $3 == "label-stale" { c -= last; last = 0 }
    END { print c + 0 }' "$sdir/journal.tsv"
}
# untaken ITEM LABEL: how many LABELs in a row nobody took off ITEM before they went stale. A label row that
# no label-stale row follows was taken, and starts the count again.
untaken() {
  [[ -f "$sdir/journal.tsv" ]] || { echo 0; return; }
  awk -F'\t' -v d="item=$1 label=$2 " 'index($4 " ", d) != 1 { next }
    $3 == "label" { if (on) c = 0; on = 1 }
    $3 == "label-stale" { c++; on = 0 }
    END { print (on ? 0 : c) + 0 }' "$sdir/journal.tsv"
}
# ended_empty ITEM: "FROM<tab>TO" of ITEM's latest dispatch, if a worker took it and it ended with no PR: from the
# dispatch to the pass that found it ended (label-stale on cloud-dispatched, per the journal; under --dry-run
# that may be this pass, unjournaled: $ended_now). A start by hand has no row of its own: it began after the last end.
ended_now=" "
ended_empty() {
  local x=""
  [[ -f "$sdir/journal.tsv" ]] || return 0
  [[ "$dry" == no || "$ended_now" != *" $1 "* ]] || x=$(orch_iso "$now")
  awk -F'\t' -v i="item=$1 " -v x="$x" 'function over(at) { if (e != "") t = e; e = at }
    index($4 " ", i) != 1 { next }
    $3 == "label-cleared" { t = e = ""; next }
    ($4 " ") !~ / label=cloud-dispatch(ed)? / { next }
    $3 == "label" { t = $1; e = "" }
    $3 == "label-stale" { if (($4 " ") ~ / label=cloud-dispatch /) t = e = ""; else over($1) }
    END { if (x != "") over(x); if (t != "" && e != "") print t "\t" e }' "$sdir/journal.tsv"
}
# answer ITEM: the link of the comment in which ITEM's last worker said why it opened no PR, or nothing. On
# 2026-12-25 23 of 24 dispatches made after one ended with no merged PR again. It is the only comment by someone
# who counts since that dispatch, and made before it ended: a later one is news, and the issue may go again. A
# worker writes with the owner's login, so an owner's only comment before that pass is taken for it. "Blocked by #N" is no
# answer: open-blockers.sh reads it, and lets the issue go once #N is closed. Exit 1: unreadable.
answer() {
  local span c
  span=$(ended_empty "$1")
  [[ -n "$span" ]] || return 0
  c=$(read_json "repos/$repo/issues/$1/comments?since=${span%%$'\t'*}&per_page=100") || return 1
  jq -r --arg t "${span%%$'\t'*}" --arg e "${span#*$'\t'}" --arg n "$1" --arg app "$app" --arg me "$me" --arg repo "${repo//./\\.}" "$ORCH_BY_OWNER_JQ"'
    [.[] | select(.created_at > $t and (trusted_author($app) or ($me != "" and .user.login == $me)))]
    | select(length == 1 and .[0].created_at <= $e) | .[0]
    | select([(.body // "") | gsub("\\b(no longer|not|isn.t)\\s+blocked\\s+by\\b"; ""; "i") | split("\n")[]
        | select(test("\\bblocked\\s+by\\b"; "i")) | sub("^.*?\\bblocked\\s+by\\b"; ""; "i")
        | (scan("(?:^|[^\\w/])#(\\d+)\\b"), scan("github\\.com/" + $repo + "/issues/(\\d+)"; "i")) | .[0] | select(. != $n)] == [])
    | .html_url' <<<"$c" 2>/dev/null
}
hours_since() { echo $(( (now - $(jq -rn --arg t "$1" '$t | fromdateiso8601' 2>/dev/null || echo "$now")) / 3600 )); }

# --- 1 lease -----------------------------------------------------------------------------------
mode=$(ts mode) || { echo "travel-cycle.sh: the store could not be read" >&2; exit 3; }
[[ "$mode" == traveling ]] || finish mode-local
# The last refill pass, from the journal: its time, what it saw, and how many passes in a row saw the same.
last_refill=$(awk -F'\t' '$3 == "refill" { t = $1; d = $4 } END { if (t != "") print t, d }' "$sdir/journal.tsv" 2>/dev/null || true)
last_refill_at=${last_refill%% *}
seen="" idle=0
if [[ "$op" == refill ]]; then
  # Read before the lease and journaled at the end, so a change during the pass is one the next start sees.
  seen=$({ echo "[{\"number\": \"$target $wlimit $busy\"}]" && orch_run gh-issues.sh issues --repo "$repo" --limit 1000 --fields number,labels 2>/dev/null &&
    orch_run gh-issues.sh prs-open --repo "$repo" --limit 1000 --fields number,labels,isDraft 2>/dev/null; } |
    jq -c 'map([.number, .isDraft, ([.labels[]?.name | select(. != "cloud-tick")] | sort)]) | sort' | git hash-object --stdin) ||
    { echo "travel-cycle.sh: open issues or PRs unreadable" >&2; exit 3; }
  seen=${seen:0:12}
  # frees=: when the next slot was to free with time alone. Once that has come, there is a change `seen` can't show.
  freed=no
  [[ ! "$last_refill" =~ \ frees=([^ ]+)\  || "${BASH_REMATCH[1]}" > "$(orch_iso "$now")" ]] || freed=yes
  if [[ "$freed" == no && " $last_refill " == *" seen=$seen "* && "$last_refill" =~ \ idle=([0-9]+)$ ]]; then
    idle=$((BASH_REMATCH[1] + 1))
    # 1, 2, then 4 hours, less 10 minutes: an hourly schedule does not start on the second.
    wait_h=$((idle < 3 ? 1 << (idle - 1) : 4))
    [[ ! "$last_refill_at" > "$(orch_iso $((now - wait_h * 3600 + 600)))" ]] || finish unchanged
  fi
fi
if [[ "$dry" == no ]]; then
  # One merge starts both routines, and a skipped one would leave its work for an hour. Either waits for the
  # other. An event that comes during a pass started this run, and that pass may have read GitHub before it: run
  # waits for its own kind too, but not for long, since a pass takes some 20 seconds and a dead one's lease 10 minutes.
  other=cloud-refill:; [[ "$op" == run ]] || other=cloud-run:
  wait_until=$((SECONDS + ${ORCHESTRATE_LEASE_WAIT:-300})) own_until=$((SECONDS + ${ORCHESTRATE_LEASE_WAIT_OWN:-90}))
  while :; do
    lease_at=$SECONDS
    rc=0; err=$(ts lease take --holder "$holder" --ttl "$lease_ttl" 2>&1 >/dev/null) || rc=$?
    ((rc == 4 && SECONDS < wait_until)) || break
    case "$(ts lease show 2>/dev/null || true)" in
      "holder=$other"*) ;;
      "holder=cloud-run:"*) ((SECONDS < own_until)) || break ;;
      *) break ;;
    esac
    sleep "${ORCHESTRATE_LEASE_POLL:-15}"
  done
  now=$(orch_now)
  case "$rc" in 0) ;; 4) finish lease-held ;; *) printf '%s\n' "$err" >&2; finish store-unwritable ;; esac
  leased=yes renew_at=$((lease_at + lease_renew))
  trap 'ask_sweep; release' EXIT   # a pass that dies before finish
  # The host may have come back while this pass waited.
  mode=$(ts mode) || { echo "travel-cycle.sh: the store could not be read" >&2; exit 3; }
  [[ "$mode" == traveling ]] || finish mode-local
fi

# --- 2 main health -------------------------------------------------------------------------------
# refill leaves main, and below readiness and cloud-tick, to run: with no readiness rows, steps 4 to 6 do nothing.
if [[ "$op" == run ]]; then
keep_lease
rc=0; health=$(orch_run main-health.sh --repo "$repo" 2>/dev/null) || rc=$?
case "$rc" in 0) main=green ;; 1) main=red ;; *) main=unknown ;; esac
say "main $main"
fi
# Red: one open main-red issue names the red runs and carries cloud-triage, which fires the
# worker-triage routine (Sonnet). A new set of red runs comments on that issue and re-adds the
# label; the same runs seen again do nothing, so frequent passes file nothing twice.
keep_lease
triage_asked='[]'   # main-red and schedule-red issues whose triage this pass asked for: step 7 leaves them alone
if [[ "$main" == red ]]; then
  red_runs=$(grep -oE '\([0-9]+\)' <<<"$health" | tr -d '()' | sort -u | paste -sd, - || true)
  # mek's verdict (#755) names a commit, not a run: that commit's checks, and mek's reason, stand for the runs.
  mek_red=""
  if [[ -z "$red_runs" && "$health" =~ ^red\ ([0-9a-f]{7,40})\ mek=failure ]]; then
    mek_red=${BASH_REMATCH[1]}; red_runs="mek@$mek_red"
  fi
  seen=$(awk -F'\t' '$3 == "main-red" { d = $4 } END { print d }' "$sdir/journal.tsv" 2>/dev/null || true)
  if [[ -n "$red_runs" && "$seen" != *"runs=$red_runs" ]]; then
    links=$(tr ',' '\n' <<<"$red_runs" | sed "s|^|- https://github.com/$repo/actions/runs/|")
    if [[ -n "$mek_red" ]]; then
      links=$(orch_run mek-check.sh why --repo "$repo" --sha "$mek_red" --line 2>/dev/null) || links="mek's reason could not be read"
      # It can quote a log line, so erk reads it first (#759). The issue is filed either way.
      outgoing_refuse_cloud "reason mek gives" "$links" "read it in the commit's checks" ||
        links="mek's reason is left out: erk found what looks like a secret in it, or could not scan it. Read it in the checks."
      links=$(printf -- '- https://github.com/%s/commit/%s/checks\n\n```text\n%s\n```' "$repo" "$mek_red" "$(tr '`' "'" <<<"$links")")
    fi
    text=$(printf 'The default branch is red (main-health.sh, traveling mode):\n\n`%s`\n\nRed runs:\n%s\n\nworker-triage reads these runs and comments with a diagnosis.' "$health" "$links")
    red=$(orch_run gh-issues.sh issues --repo "$repo" --label main-red --fields number,labels,updatedAt --limit 20 2>/dev/null |
      jq -c '[.[] | select(any(.labels[]?; .name == "main-red"))] | first // empty' 2>/dev/null || true)
    issue=$(jq -r '.number // empty' <<<"$red" 2>/dev/null || true)
    if [[ -n "$issue" ]] && jq -e 'any(.labels[]?; .name == "cloud-triaging")' <<<"$red" >/dev/null 2>&1 &&
      (($(hours_since "$(jq -r '.updatedAt // ""' <<<"$red")") < stale_h)); then
      # Two triage runs never work on one issue: these runs wait, not journaled, for a later pass.
      say "main-red issue #$issue: triage is at work, runs $red_runs wait for it"; red_runs=""
    elif [[ "$dry" == yes ]]; then
      say "would ${issue:+comment on #$issue and }file or label the main-red issue for runs $red_runs"
    elif [[ -n "$issue" ]]; then
      # Runs whose label was refused last time are on the issue already.
      told=$(awk -F'\t' '$3 == "main-red-unlabelled" { d = $4 } END { print d }' "$sdir/journal.tsv" 2>/dev/null || true)
      [[ "$told" == "issue=$issue runs=$red_runs" ]] ||
        gh api -X POST "repos/$repo/issues/$issue/comments" -f body="$text" >/dev/null 2>&1 || true
      drop_label "$issue" cloud-triaging
      drop_label "$issue" cloud-triage
    else
      # cloud-triage on its own, after the issue exists: labels given together are an event each, and
      # each event carries both, so each would start a triage run.
      issue=$(gh api -X POST "repos/$repo/issues" -f title="main is red: $(grep -oE '[^ ]+=(failure|timed_out|startup_failure|cancelled|action_required)' <<<"$health" | cut -d= -f1 | paste -sd, -)" \
        -f body="$text" -f "labels[]=main-red" --jq .number 2>/dev/null || true)
    fi
    # Journaled as asked for only once cloud-triage is on; until then every pass tries again.
    if [[ "$dry" == yes || -z "$red_runs" ]]; then :
    elif [[ ! "$issue" =~ ^[0-9]+$ ]]; then say "main-red: the issue could not be filed; the next pass tries again"
    else
      triage_asked="[$issue]"
      if add_label "$issue" cloud-triage 2>/dev/null; then
        journal main-red "issue=$issue runs=$red_runs"; say "main-red issue #$issue runs=$red_runs"
      else
        journal main-red-unlabelled "issue=$issue runs=$red_runs"
        say "main-red: cloud-triage could not be added to #$issue; the next pass tries again"
      fi
    fi
  fi
fi

# --- 2b schedules ----------------------------------------------------------------------------------
# main-health.sh reads push runs: a red nightly would be seen by nobody. One issue per workflow, since each has a
# cause and a fix of its own; a hidden marker in its body finds it again, or its title. worker-triage reads the run,
# as for a red main.
schedules_at=$(awk -F'\t' '$3 == "schedules" { t = $1 } END { print t }' "$sdir/journal.tsv" 2>/dev/null || true)
if [[ "$op" == run ]] && ((schedule_h > 0)) && [[ ! "$schedules_at" > "$(orch_iso $((now - schedule_h * 3600)))" ]]; then
  keep_lease
  rc=0; schedules=$(orch_run schedule-health.sh --repo "$repo" 2>/dev/null) || rc=$?
  # Exit 1 is also what a script that broke leaves: red is what its last line says.
  ((rc != 1)) || [[ "${schedules##*$'\n'}" == "schedules red "* ]] || rc=2
  # An unreadable issue list is not "no issue": that would file a second one.
  open='[]'
  if ((rc == 1)); then
    open=$(orch_run gh-issues.sh issues --repo "$repo" --label schedule-red --fields number,title,body,labels --limit 100 2>/dev/null | jq -ce 'arrays') || rc=2
  fi
  say "$(tail -n 1 <<<"$schedules")"
  if ((rc > 1)); then say "schedules: unreadable; the next pass tries again"
  else journal schedules "red=$(grep -c $'^red\t' <<<"$schedules" || true)"; fi
  asked=0 closed=""
  while ((rc == 1)) && IFS=$'\t' read -r _ run conclusion at file name; do
    keep_lease
    [[ "$run" =~ ^[0-9]+$ ]] || continue
    title="Scheduled workflow is red: $name ($file)"
    text=$(printf 'A scheduled workflow failed on the default branch (schedule-health.sh, traveling mode). The branch itself may be green, and no pull request waits for this.\n\nWorkflow: %s (%s)\nRed runs (%s, %s):\n- https://github.com/%s/actions/runs/%s\n\nworker-triage reads this run and comments with a diagnosis. This issue is for this workflow alone. Its fix closes it.' \
      "$name" "$file" "$conclusion" "$at" "$repo" "$run")
    # The marker survives an edited title; an issue from before it has only the title.
    marker=$(jq -rn --arg f "$file" --arg n "$name" '"<!-- waaagh:schedule-red file=\($f | @uri) name=\($n | @uri) -->"')
    issue=$(jq -r --arg f " ($file)" --arg m "${marker% name=*} " '[.[] | select(((.title // "") | endswith($f)) or ((.body // "") | contains($m)))] | sort_by(.number) | first // empty | .number' <<<"$open")
    if [[ -z "$issue" ]]; then
      # A renamed file: the issue of a workflow of this name whose own file is gone (two workflows can share a name).
      while IFS=$'\t' read -r n old; do
        gone=0; read_json "repos/$repo/contents/.github/workflows/$old" >/dev/null </dev/null || gone=$?
        case "$gone" in
          0) ;;
          3) issue=$n; break ;;
          *) say "schedule-red: whether $old was renamed to $file is unreadable; the next look tries again"; continue 2 ;;
        esac
      done < <(jq -r --arg n "${marker##* name=}" 'sort_by(.number)[] | .number as $i | (.body // "")
        | capture("<!-- waaagh:schedule-red file=(?<f>[A-Za-z0-9._~%-]+) name=(?<n>[^ ]* -->)") | select(.n == $n) | "\($i)\t\(.f)"' <<<"$open")
    fi
    if [[ -z "$issue" ]]; then
      # Not a run that had its issue already, nor one older than the end of this workflow's last issue: a run of the
      # night before the fix merged says nothing about the fix.
      ! awk -F'\t' -v r="run=$run" '$3 == "schedule-red" && $4 ~ (" " r "$") { f = 1 } END { exit !f }' "$sdir/journal.tsv" 2>/dev/null || continue
      [[ -n "$closed" ]] || closed=$(read_json "repos/$repo/issues?state=closed&labels=schedule-red&sort=updated&direction=desc&per_page=100" | jq -ce 'arrays') ||
        { say "schedules: the closed schedule-red issues are unreadable; the next look tries again"; break; }
      ! jq -e --arg f " ($file)" --arg m "${marker% name=*} " --arg at "$at" 'any(.[]; (((.title // "") | endswith($f)) or ((.body // "") | contains($m))) and (.closed_at // "") >= $at)' <<<"$closed" >/dev/null || continue
    else
      ! jq -e --argjson n "$issue" '.[] | select(.number == $n) | any(.labels[]?.name | ascii_downcase; IN("cloud-ready", "cloud-dispatch", "cloud-dispatched",
        "cloud-triage", "cloud-triaging", "hold", "hive-ready", "hive: in progress", "needs-decision", "needs-human", "route:parked") or startswith("needs-local:"))' <<<"$open" >/dev/null || continue
      # What this pass or an earlier one did last for its triage: "<time> <run>", or "stale" for one nobody finished.
      last=$(awk -F'\t' -v i="issue=$issue " -v l="item=$issue label=cloud-triag" '$3 == "schedule-red" && index($4, i) == 1 { d = $4; sub(/.* run=/, "", d); r = $1 " " d }
        $3 == "label-stale" && index($4, l) == 1 { r = "stale" } END { print r }' "$sdir/journal.tsv" 2>/dev/null || true)
      # Triage runs that die are started again, but not without end: this many for one run, or in 7 days.
      if [[ "$last" == stale ]] && (($(awk -F'\t' -v i="issue=$issue " -v r="issue=$issue run=$run" -v t="$(orch_iso $((now - 7 * 86400)))" '
          $3 == "schedule-red" && index($4, i) == 1 { same += $4 == r; week += $1 > t } END { print (same > week ? same : week) + 0 }' "$sdir/journal.tsv") >= max_starts)); then
        for_owner <<<"gave up triage #$issue https://github.com/$repo/issues/$issue: $max_starts workers ended without a diagnosis; cloud-triage by hand starts one more"
        continue
      fi
      case "$last" in
        "" | stale) ;;
        *" $run") continue ;;
        *) [[ ! "${last%% *}" > "$(orch_iso $((now - 7 * 86400)))" ]] || continue ;;
      esac
    fi
    ((asked < 3)) || { say "schedule-red: more than 3 are red; the rest wait for the next look"; break; }
    asked=$((asked + 1))
    if [[ "$dry" == yes ]]; then say "would ${issue:+comment on #$issue and }file or label the schedule-red issue for run $run ($name)"; continue; fi
    if [[ -z "$issue" ]]; then
      # cloud-triage on its own, after the issue exists: see main-red.
      issue=$(gh api -X POST "repos/$repo/issues" -f title="$title" -f body="$text"$'\n\n'"$marker" -f "labels[]=schedule-red" --jq .number 2>/dev/null || true)
    elif [[ "$last" == *" "* ]] || { [[ "$last" == stale ]] &&
      ! awk -F'\t' -v r="issue=$issue run=$run" '$3 == "schedule-red" && $4 == r { f = 1 } END { exit !f }' "$sdir/journal.tsv" 2>/dev/null; }; then
      # Triage reads the runs the issue names: one it does not name yet, also after a triage that died.
      gh api -X POST "repos/$repo/issues/$issue/comments" -f body="$text" >/dev/null 2>&1 || true
    fi
    if [[ ! "$issue" =~ ^[0-9]+$ ]]; then say "schedule-red: the issue for $name could not be filed; the next look tries again"; continue; fi
    triage_asked=$(jq -c --argjson n "$issue" '. + [$n]' <<<"$triage_asked")
    # Without its row, an issue whose label GitHub refused is asked for again at the next look.
    if add_label "$issue" cloud-triage 2>/dev/null; then journal schedule-red "issue=$issue run=$run"; say "schedule-red issue #$issue run=$run ($name)"
    else say "schedule-red: cloud-triage could not be added to #$issue; the next look tries again"; fi
  done <<<"$schedules"
fi

# --- reads shared by every step ------------------------------------------------------------------
# The owner's PRs, Dependabot's and the App's own (the version bump after a release): all pass the same
# readiness, review and merge rules. gh names the App app/X where a commit status says X[bot].
authors=(--author app/dependabot)
[[ "$app" != *"[bot]" ]] || authors+=(--author "app/${app%"[bot]"}")
keep_lease
if me=$(orch_author 2>/dev/null) && [[ -n "$me" ]]; then authors=(--author "$me" "${authors[@]}"); fi
prs=$(orch_run gh-issues.sh prs-open --repo "$repo" --limit 1000 \
  --fields number,title,headRefName,labels,updatedAt,body,closingIssuesReferences,isDraft,counts,who 2>/dev/null) ||
  { echo "travel-cycle.sh: open PRs unreadable" >&2; exit 3; }
# Only a PR that counts stops work on the issue it names (#898, orch_pr_counts in _lib.sh): a stranger's
# is said below, for each issue this pass would otherwise have skipped. A list cut at its limit proves
# no issue free: nothing is then dispatched or cleared.
pr_ours=$(jq -c 'map(select(.counts != false))' <<<"$prs")
prs_all=yes; (($(jq length <<<"$prs") < 1000)) || { prs_all=no; say "open PRs not all read (1000 or more): no dispatch, no cloud-dispatched label cleared"; }
# orchestrate/review is what this pass asks for (step 5) and checks itself (step 4: App success at
# the head), so it is no gate on readiness here: with the travel guard on it is a required check,
# and counting it would leave every PR BLOCK, never labelled for review, never merged (#610).
# --judged adds column 7: what a SKIP row (held, review-flagged) would be without its exclusion,
# with a BLOCK's reasons, so the repair step sees a held PR's conflict or failing check.
# --answered-threads: a thread the PR's author answered (the repair worker cannot resolve it over
# REST) no longer blocks; the review that follows judges each answer.
# read_rows: rows, and held, as they are now.
rows="" held=""
read_rows() {
  local ready_err got
  keep_lease
  ready_err=$(mktemp)
  [[ "$op" == refill ]] || got=$(orch_run pr-ready.sh --repo "$repo" --ignore-check orchestrate/review --judged --answered-threads "${authors[@]}" 2>"$ready_err") || got=$rows   # a second read that fails keeps the first
  rows=${got:-}
  # Threads that don't count block nothing and start nothing: these lines are all that tells the owner.
  for_owner < <(orch_thread_lines "$ready_err")
  rm -f "$ready_err"
  for_owner < <(awk -F'\t' '$2 == "BLOCK" && $6 ~ /(^| )conversations=[0-9]/ { print "not mergeable #" $1 ": GitHub wants every conversation resolved, and only the owner can settle the ignored ones (" $6 ")" }' <<<"$rows")
  held=$(orch_run hold.sh prs --repo "$repo" 2>/dev/null || true)
}
read_rows
keep_lease
has_label() { jq -e --argjson n "$1" --arg l "$2" '.[] | select(.number == $n) | any(.labels[]?; .name == $l)' <<<"$prs" >/dev/null 2>&1; }
# A pull request has one worker at a time: with two workers' labels on it, each label added would start
# both. pr_worker N: N carries a worker's label or mark, or got one in this pass.
asked_prs=" "
pr_worker() {
  [[ "$asked_prs" == *" $1 "* ]] || jq -e --argjson n "$1" 'any(.[]; .number == $n and any(.labels[]?;
    .name | IN("cloud-repair", "cloud-repairing", "cloud-review", "cloud-reviewing")))' <<<"$prs" >/dev/null 2>&1
}
# ask_worker N LABEL: start a worker on pull request N. cloud-tick comes off first, or this label would
# start the orchestrator too; also when the list doesn't show it, since CI may have ticked meanwhile.
ask_worker() {
  [[ "$dry" == yes ]] || drop_label "$1" cloud-tick
  add_label "$1" "$2"
  asked_prs+="$1 "
}
# A tick has done its work once a pass runs. Left on, every later label would start another pass.
while read -r n; do
  keep_lease
  [[ "$op" == refill || ! "$n" =~ ^[0-9]+$ ]] || drop_label "$n" cloud-tick
done < <(jq -r '.[] | select(any(.labels[]?; .name == "cloud-tick")) | .number' <<<"$prs")
# app_state SHA: the newest orchestrate/review the App posted on SHA (success, failure, ...), or none.
app_state() { local a; a=$(app_status "$1"); printf '%s\n' "${a%%$'\t'*}"; }
# app_status SHA: that status as "state<TAB>time" (time empty when none).
app_status() {
  read_json "repos/$repo/commits/$1/statuses?per_page=100" | jq -r --arg a "$app" \
    '[.[]? | select(.context == "orchestrate/review" and .creator.login == $a)] | sort_by(.updated_at // .created_at) | last
     | "\(.state // "none")\t\(.updated_at // .created_at // "")"' 2>/dev/null || printf 'none\t\n'
}
# answered_at JUDGED: the answered:<time> token pr-ready.sh --answered-threads puts in column 7, or
# empty. A row with one is READY only because the PR's author answered a thread, and that answer
# has not been reviewed unless the App's status is newer than it.
answered_at() { [[ " $1 " =~ \ answered:([^ ]+)\  ]] && printf '%s' "${BASH_REMATCH[1]}" || true; }
review_covers() { # SHA ANSWERED: the App's status at SHA is success and newer than ANSWERED (empty: any)
  local a; a=$(app_status "$1")
  [[ "${a%%$'\t'*}" == success ]] || return 1
  [[ -z "$2" ]] || [[ "$2" != "?" && "${a#*$'\t'}" > "$2" ]]
}

# --- 3 settle ------------------------------------------------------------------------------------
keep_lease
[[ "$dry" == yes ]] || orch_run review-ledger.sh settle --repo "$repo" 2>/dev/null | sed -n -e 's/^ignored /repair-end-ignored /p' -e 's/^unknown /repair-unknown /p' || true
# A worker that ends without its REPAIR-END comment leaves the repair in flight for good: every ship
# is then refused and the PR never merges. Its label and mark gone (removed by the worker, or as
# stale below) and --stale-hours passed, the repair is over. The hold stays until a review says ship.
while IFS=$'\t' read -r n session since; do
  keep_lease
  [[ "$n" =~ ^[0-9]+$ && "$session" == label:cloud-repair ]] || continue
  jq -e --argjson n "$n" 'any(.[]; .number == $n)' <<<"$prs" >/dev/null 2>&1 || continue
  { has_label "$n" cloud-repair || has_label "$n" cloud-repairing; } && continue
  age=$(hours_since "$since")
  ((age >= stale_h)) || continue
  if [[ "$dry" == yes ]]; then say "would end the repair on #$n (${age}h, label gone)"; continue; fi
  orch_run review-ledger.sh repaired --repo "$repo" --pr "$n" --session "$session" --note "no REPAIR-END comment; cloud-repair label gone" >/dev/null 2>&1 || continue
  say "repair on #$n ended (${age}h, label gone, no REPAIR-END)"
  journal repair-ended "item=$n idle_h=$age"
done < <(orch_run review-ledger.sh inflight --repo "$repo" 2>/dev/null || true)
shipped=no
while IFS=$'\t' read -r n verdict head _; do
  keep_lease
  [[ "$n" =~ ^[0-9]+$ && "$head" =~ ^[0-9a-f]{7,40}$ ]] || continue
  st=$(app_state "$head")
  case "$st" in success) want=ship ;; failure) want=fix-first ;; *) continue ;; esac
  last=$(orch_run review-ledger.sh latest --repo "$repo" --pr "$n" 2>/dev/null | awk -F'\t' '{ print $3 "\t" $4 }' || true)
  [[ "$last" != "$want	$head" ]] || continue
  if [[ "$dry" == yes ]]; then say "would review-ledger.sh record --pr $n --verdict $want --head $head"
  else orch_run review-ledger.sh record --repo "$repo" --pr "$n" --verdict "$want" --head "$head" --note "orchestrate/review from $app" >/dev/null 2>&1 || true; fi
  journal verdict-mirrored "pr=$n verdict=$want head=${head:0:9}"
  [[ "$want" != ship || "$verdict" == READY ]] || shipped=yes
done <<<"$rows"
# A ship ends a repair's hold and an older fix-first, but the rows were read before it was recorded: read them
# again, or the PR would show as SKIP here and merge only with the next pass.
[[ "$shipped" == no || "$dry" == yes ]] || read_rows
# Earlier merge requests that GitHub now shows merged.
if [[ -f "$sdir/journal.tsv" ]]; then
  while read -r n; do
    keep_lease
    [[ -n "$n" ]] || continue
    state=$(read_json "repos/$repo/pulls/$n" | jq -r 'if .merged then "merged" else .state end' 2>/dev/null || echo unknown)
    [[ "$state" != merged ]] || { say "merged #$n (confirmed)"; journal merged "pr=$n"; }
  done < <(awk -F'\t' '$3 == "merge-request" { split($4, a, " "); sub("pr=", "", a[1]); req[a[1]] = 1 }
    $3 == "merged" { split($4, a, " "); sub("pr=", "", a[1]); delete req[a[1]] } END { for (p in req) print p }' "$sdir/journal.tsv")
fi
named_by_open_pr() { # N: the body of an open PR that counts names #N (Part of, Closes, Fixes, Refs ...)
  jq -e --argjson n "$1" 'any(.[]; any(.closingIssuesReferences[]?; .number == $n)
    or ((.body // "") | test("(^|[^0-9A-Za-z_&])#\($n)([^0-9]|$)")))' <<<"$pr_ours" >/dev/null 2>&1
}
has_open_pr() { # N: an open PR that counts is on work/N-auto or names #N
  jq -e --arg b "work/$1-auto" 'any(.[]; .headRefName == $b)' <<<"$pr_ours" >/dev/null 2>&1 || named_by_open_pr "$1"
}
# Worker labels and marks with no activity for --stale-hours: remove them, once. An issue nobody took is
# free again at once, so its cloud-dispatched goes too; but not when cloud-dispatch is gone already:
# then a worker has just claimed it; nor when a PR is open for it (or not all were read): its worker ran.
# A triage label counts only on a main-red or schedule-red issue, whose fix it holds up; step 7b retries a routing request.
cleared=""
for label in cloud-dispatch cloud-repair cloud-repairing cloud-review cloud-reviewing cloud-triage cloud-triaging; do
  keep_lease
  items=$(orch_run gh-issues.sh issues --repo "$repo" --label "$label" --fields number,labels,updatedAt --limit 100 2>/dev/null || echo '[]')
  [[ "$label" != cloud-triag* ]] || items=$(jq -c --argjson t "$triage_asked" 'map(select((.number | IN($t[]) | not) and any(.labels[]?; .name | IN("main-red", "schedule-red"))))' <<<"$items" 2>/dev/null || echo '[]')
  items=$(jq -c --argjson p "$(jq -c --arg l "$label" '[.[] | select(any(.labels[]?; .name == $l)) | {number, updatedAt}]' <<<"$prs")" '. + $p | unique_by(.number)' <<<"$items" 2>/dev/null || echo '[]')
  while IFS=$'\t' read -r n upd; do
    keep_lease
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    age=$(hours_since "$upd")
    ((age >= stale_h)) || continue
    remove_label "$n" "$label" 2>/dev/null || { say "stale $label on #$n (${age}h idle): not removed, it may just have been taken"; continue; }
    say "stale $label on #$n (${age}h idle): removed"
    if [[ "$label" == cloud-dispatch && "$prs_all" == yes ]] && ! has_open_pr "$n"; then drop_label "$n" cloud-dispatched; cleared+="$n "; fi
    journal label-stale "item=$n label=$label idle_h=$age"
    # A run that starts and ends before its claim is paid for and leaves no trace but this: a label nobody
    # took. Spent usage looks the same, so nothing is given up; the owner is told to look.
    case "$label" in
      cloud-dispatch | cloud-repair | cloud-review)
        u=$(untaken "$n" "$label")
        ((u < max_starts)) ||
          for_owner <<<"untaken $label #$n https://github.com/$repo/issues/$n: $u in a row that no worker claimed; look at the routine's last runs (usage, environment, a failed script fetch): each may have been paid for" ;;
    esac
  done < <(jq -r '.[] | "\(.number)\t\(.updatedAt)"' <<<"$items" 2>/dev/null)
done
# cloud-dispatched: on the issue from just before its dispatch, and a "Part of #N" PR leaves the
# issue open when it merges, so nothing else ever removes it and the issue is never dispatched
# again. Its PR is on work/<N>-auto (the implement brief's branch). An open PR keeps the label. A
# PR there that merged after the issue's latest dispatch clears it (cloud-ready stays: what is left
# is still to do); one merged before it is the previous round's, and the worker of this round may
# still be running. With neither, and no open PR naming #N in its body, the label is cleared once
# the issue is --stale-hours idle (its last update is no earlier than the label).
dispatched_at() { # N: the latest dispatch of N (the journal, else the label's timeline event), or empty
  local t=""
  [[ ! -f "$sdir/journal.tsv" ]] ||
    t=$(awk -F'\t' -v d="item=$1 label=cloud-dispatch" '$3 == "label" && $4 == d { t = $1 } END { print t }' "$sdir/journal.tsv")
  [[ -n "$t" ]] || t=$(read_json "repos/$repo/issues/$1/events?per_page=100" | jq -r '[.[]? | select(.event == "labeled"
    and ((.label.name // "") | IN("cloud-dispatch", "cloud-dispatched"))) | .created_at] | last // empty' 2>/dev/null || true)
  printf '%s' "$t"
}
items=$(orch_run gh-issues.sh issues --repo "$repo" --label cloud-dispatched --fields number,labels,updatedAt --limit 100 2>/dev/null || echo '[]')
while IFS=$'\t' read -r n upd; do
  keep_lease
  [[ "$n" =~ ^[0-9]+$ && " $cleared" != *" $n "* ]] || continue
  [[ "$prs_all" == yes ]] || continue
  jq -e --arg b "work/$n-auto" 'any(.[]; .headRefName == $b)' <<<"$pr_ours" >/dev/null 2>&1 && continue
  merged_prs=$(read_json "repos/$repo/pulls?state=closed&head=${repo%%/*}:work/$n-auto&per_page=10" |
    jq -c '[.[]? | select(.merged_at != null) | {number, merged_at}]' 2>/dev/null || echo '[]')
  mp=""
  if [[ "$merged_prs" != "[]" && -n "$merged_prs" ]]; then
    since=$(dispatched_at "$n")
    # The dispatch time unknown: no merge counts (the stale rule below still applies).
    [[ -z "$since" ]] || mp=$(jq -r --arg t "$since" '[.[] | select(.merged_at > $t) | .number] | first // empty' <<<"$merged_prs" 2>/dev/null || true)
  fi
  if [[ "$mp" =~ ^[0-9]+$ ]]; then
    say "cloud-dispatched on #$n: PR #$mp merged, removed"
    drop_label "$n" cloud-dispatched
    journal label-cleared "item=$n label=cloud-dispatched pr=$mp merged"
  else
    age=$(hours_since "$upd")
    ((age >= stale_h)) || continue
    named_by_open_pr "$n" && continue
    say "stale cloud-dispatched on #$n (${age}h idle, no open PR): removed"
    for_owner < <(orch_ignored_prs "$prs" "[$n]" | sed 's/^/pr-ignored /')
    drop_label "$n" cloud-dispatched
    journal label-stale "item=$n label=cloud-dispatched idle_h=$age"
    ended_now+="$n "
  fi
  cleared+="$n "
done < <(jq -r '.[] | select(any(.labels[]?; .name == "cloud-dispatched")) | "\(.number)\t\(.updatedAt)"' <<<"$items" 2>/dev/null)

# --- 4 merge ---------------------------------------------------------------------------------------
# Main's state never gates this step (forward-fix.md): the PR's own checks (READY) and its review
# are the merge gate; a red main is fixed forward by the one lane holding the main-red issue.
while IFS=$'\t' read -r n verdict head _ _ _ judged; do
  keep_lease
  ((merged < merge_cap)) || break
  # pr-ready.sh prints the head abbreviated (9 characters). The merge takes the full SHA, so read
  # it from the PR and require it to extend the row's head: a head that moved since is no merge.
  [[ "$verdict" == READY && "$head" =~ ^[0-9a-f]{7,40}$ ]] || continue
  grep -qx "$n" <<<"$held" && continue
  full=$(read_json "repos/$repo/pulls/$n" | jq -r '.head.sha // empty' 2>/dev/null || true)
  [[ "$full" =~ ^[0-9a-f]{40}$ && "$full" == "$head"* ]] || continue
  head=$full
  # Success at the head, and newer than every answering reply the row's readiness counted.
  review_covers "$head" "$(answered_at "${judged:-}")" || continue
  [[ "$(orch_run review-ledger.sh latest --repo "$repo" --pr "$n" 2>/dev/null | cut -f3)" == ship ]] || continue
  [[ -z "$(orch_run review-ledger.sh inflight --repo "$repo" --pr "$n" 2>/dev/null)" ]] || continue
  if [[ "$dry" == yes ]]; then say "would app-broker.sh merge --pr $n --sha $head"
  else orch_run app-broker.sh merge --repo "$repo" --pr "$n" --sha "$head" >/dev/null 2>&1 || { say "merge request for #$n refused"; continue; }; fi
  journal merge-request "pr=$n sha=${head:0:9}"
  say "merge requested #$n"
  merged=$((merged + 1))
done <<<"$rows"

# --- 5 review --------------------------------------------------------------------------------------
# A repair holds its PR until a review says ship (review-ledger.sh repair: hold until review-ship),
# and pr-ready.sh shows a held PR as SKIP. Such a PR, otherwise READY, is exactly what this step
# must review: skipping it would leave the hold waiting on a review that is never asked for.
# So is a PR whose head moved past its ship verdict (SKIP review:stale), otherwise READY: a repair
# whose cloud-repair label a person added sets no hold, and nor does any other push after a ship.
review_held=$(orch_run hold.sh list --repo "$repo" 2>/dev/null | awk -F'\t' '$2 == "review-ship" { print $1 }' || true)
# review_asked N HEAD STATUS_TIME: asked for at HEAD in the last hour, with no App status since. A worker
# takes cloud-review off before it puts cloud-reviewing on, so for a moment (for good, if it died there)
# the PR shows neither.
review_asked() {
  [[ -f "$sdir/journal.tsv" ]] || return 1
  awk -F'\t' -v d="item=$1 label=cloud-review head=${2:0:9}" -v since="$(orch_iso $((now - 3600)))" -v st="$3" \
    '$3 == "label" && $4 == d && $1 > since && $1 >= st { f = 1 } END { exit !f }' "$sdir/journal.tsv"
}
while IFS=$'\t' read -r n verdict head _ _ detail judged; do
  keep_lease
  ((reviews < review_cap)) || break
  [[ "$head" =~ ^[0-9a-f]{7,40}$ ]] || continue
  if [[ "$verdict" == SKIP && "$detail" == "hold ready-but-skipped"* ]] && grep -qx "$n" <<<"$review_held"; then :
  elif [[ "$verdict" == SKIP && "$detail" == "review:stale ready-but-skipped"* ]]; then :
  elif [[ "$verdict" != READY ]]; then continue; fi
  pr_worker "$n" && continue
  # No App verdict at the head, or (an answered thread) none newer than the newest answer: a reply
  # with no push leaves the head's earlier verdict in place, and that answer still needs a review.
  # A verdict of any kind posted after the answer has judged it: a failure goes to step 6, not to
  # another review of the same head. An answer with no time (`?`) waits for the host.
  at=$(answered_at "${judged:-}")
  st=$(app_status "$head")
  if [[ "${st%%$'\t'*}" == none ]]; then :
  elif [[ -n "$at" && "$at" != "?" && ! "${st#*$'\t'}" > "$at" ]]; then :
  else continue; fi
  review_asked "$n" "$head" "${st#*$'\t'}" && continue
  if (($(starts "$n" cloud-review "$head" "${st#*$'\t'}") >= max_starts)); then
    for_owner <<<"gave up review #$n https://github.com/$repo/pull/$n: $max_starts reviews at ${head:0:9} posted no orchestrate/review status; cloud-review by hand starts one more"
    continue
  fi
  ask_worker "$n" cloud-review
  journal label "item=$n label=cloud-review head=${head:0:9}"
  say "review #$n"
  reviews=$((reviews + 1))
done <<<"$rows"

# --- 6 repair --------------------------------------------------------------------------------------
# At the same head: a worker that died between the two steps of its claim shows no label for that hour. A head
# that moved since is a repair that pushed; what CI or a review then finds there waits for nobody.
recent_repair() { # N HEAD: a cloud-repair label added at HEAD in the last hour, per the journal
  [[ -f "$sdir/journal.tsv" ]] || return 1
  awk -F'\t' -v n="item=$1 label=cloud-repair head=${2:0:9} " -v since="$(orch_iso $((now - 3600)))" '$1 >= since && $3 == "label" && index($4 " ", n) == 1 { f = 1 } END { exit !f }' "$sdir/journal.tsv"
}
# head_repaired N HEAD [threads]: a repair of N at HEAD was started. A threads repair only answers
# threads, so it counts for another threads repair alone: a review that finds the answer inadequate
# still gets its own fix-first repair at that head.
head_repaired() { (($(starts "$1" cloud-repair "$2" "" "${3:-}") > 0)); }
# A fix-first verdict is a failing commit status, not a failing check run, and readiness ignores
# orchestrate/review (#610), so the row alone never shows it: read the App's status at the head
# (#647). It needs one repair per head: a repair that pushes nothing is not sent again. Once the
# ledger mirrors the verdict, pr-ready.sh shows the PR as SKIP review:fix-first, and a repaired PR
# as SKIP hold (review-ship): both count. Forks, label exclusions and other holds do not.
fix_first_candidate() { # N VERDICT DETAIL
  case "$2" in
    READY | BEHIND | WAIT | BLOCK) return 0 ;;
    SKIP) [[ "${3%% *}" == review:stale || "${3%% *}" == review:fix-first || "$3" == draft* ]] ||
      { [[ "$3" == hold* ]] && grep -qx "$1" <<<"$review_held"; } ;;
    *) return 1 ;;
  esac
}
# A review-flagged PR (SKIP review:stale, review:fix-first) or one held until review-ship by a
# repair (SKIP hold) shows its exclusion, not its checks: column 7 (pr-ready.sh --judged) keeps
# what it would be without it. Conflicting or failing there, it needs the repair as much as a BLOCK
# row does, and a review would never see it READY; it is repaired once per head. A hold the owner
# set (the hold label, or any other hold-file entry) and the verdicts rethink and fixing are never
# repaired. A BLOCK row whose only blocker is unresolved review threads is repaired once per head
# with no review-ship hold: the worker answers the threads, pr-ready.sh --answered-threads then
# lets the PR go READY, and the review routine judges the answers. A repair in flight
# (review-ledger.sh inflight) is never doubled. A Dependabot PR is never pushed to: on a conflict
# it is asked to rebase itself (@dependabot rebase, once per head); anything else waits for the host.
judged_broken() { # JUDGED: a judged BLOCK with a failing check or a conflict
  [[ "$1" == "BLOCK "* && " $1 " == *" fail:"* ]] || [[ "$1" == "BLOCK "* && " $1 " == *" conflict "* ]]
}
is_dependabot() { jq -e --argjson n "$1" 'any(.[]; .number == $n and ((.headRefName // "") | startswith("dependabot/")))' <<<"$prs" >/dev/null 2>&1; }
rebase_asked() { # N HEAD: @dependabot rebase was journaled for N at HEAD
  [[ -f "$sdir/journal.tsv" ]] || return 1
  awk -F'\t' -v d="item=$1 head=${2:0:9}" '$3 == "dependabot-rebase" && $4 == d { f = 1 } END { exit !f }' "$sdir/journal.tsv"
}
while IFS=$'\t' read -r n verdict head mergeable _ detail judged; do
  keep_lease
  ((repairs < repair_cap)) || break
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  # Not while a review runs either: its verdict could be posted after a reply it never read.
  pr_worker "$n" && continue
  has_label "$n" hold && continue
  kind=""
  if [[ "$verdict" == BLOCK && ("$detail" == *fail:* || "$mergeable" == CONFLICTING) ]]; then kind=check
  elif [[ "$verdict" == SKIP ]] && judged_broken "${judged:-}" &&
    { [[ "${detail%% *}" == review:stale || "${detail%% *}" == review:fix-first ]] ||
      { [[ "${detail%% *}" == hold ]] && grep -qx "$n" <<<"$review_held"; }; }; then kind=judged
  elif [[ "$verdict" == BLOCK && "$detail" =~ ^threads=[1-9][0-9]*(\ conversations=[0-9]+)?$ ]]; then
    kind=threads
  elif fix_first_candidate "$n" "$verdict" "$detail" && [[ "$head" =~ ^[0-9a-f]{7,40}$ ]] &&
    [[ "$(app_state "$head")" == failure ]]; then kind=fix-first
  else continue; fi
  if is_dependabot "$n"; then
    if [[ ("$mergeable" == CONFLICTING || " ${judged:-} " == *" conflict "*) && "$head" =~ ^[0-9a-f]{7,40}$ ]] && ! rebase_asked "$n" "$head"; then
      write api -X POST "repos/$repo/issues/$n/comments" -f body="@dependabot rebase"
      journal dependabot-rebase "item=$n head=${head:0:9}"
      say "dependabot rebase #$n"
    fi
    continue
  fi
  # A failing check gets max_starts repairs at a head, the other kinds one; then the owner is told.
  spent=no
  case "$kind" in
    check) (($(starts "$n" cloud-repair "$head") < max_starts)) || spent=yes ;;
    *)
      [[ "$head" =~ ^[0-9a-f]{7,40}$ ]] || continue
      t=""; [[ "$kind" != threads ]] || t=threads
      ! head_repaired "$n" "$head" "$t" || spent=yes ;;
  esac
  # All its heads and kinds together: a repair that pushes, and fails again, has a new head each time.
  total=$(starts "$n" cloud-repair "" "" all)
  ((total < repair_total)) || spent=total
  if [[ "$kind" == fix-first && "$spent" != total ]]; then
    judged_total=$(starts "$n" cloud-repair "" "" fix-first)
    ((judged_total < fix_first_total)) || spent=reviews
  fi
  [[ -z "$(orch_run review-ledger.sh inflight --repo "$repo" --pr "$n" 2>/dev/null)" ]] || continue
  recent_repair "$n" "$head" && continue
  if [[ "$spent" != no ]]; then
    why=$detail; [[ "$kind" != judged ]] || why=$judged
    [[ "$kind" != fix-first ]] || why="the review's fix-first"
    if [[ "$spent" == total ]]; then
      for_owner <<<"gave up repair #$n https://github.com/$repo/pull/$n: $total repairs in all and still $why at ${head:0:9}; cloud-repair by hand starts one more"
      continue
    fi
    if [[ "$spent" == reviews ]]; then
      for_owner <<<"gave up repair #$n https://github.com/$repo/pull/$n: $judged_total repairs for reviews and still a p1 at ${head:0:9}; cloud-repair by hand starts one more"
      continue
    fi
    for_owner <<<"gave up repair #$n https://github.com/$repo/pull/$n: repaired at ${head:0:9} and still $why; a push, or cloud-repair by hand, starts again"
    continue
  fi
  ask_worker "$n" cloud-repair
  if [[ "$kind" != threads && "$dry" == no ]]; then
    orch_run review-ledger.sh repair --repo "$repo" --pr "$n" --session "label:cloud-repair" >/dev/null 2>&1 || true
  fi
  journal label "item=$n label=cloud-repair head=${head:0:9}${kind:+ kind=$kind}"
  say "repair #$n"
  repairs=$((repairs + 1))
done <<<"$rows"

# --- 7 dispatch ------------------------------------------------------------------------------------
keep_lease
live=$(jq '[.[] | select(any(.labels[]?; .name | IN("cloud-repair", "cloud-repairing", "cloud-review", "cloud-reviewing")))] | length' <<<"$prs")
issues=$(orch_run gh-issues.sh issues --repo "$repo" --limit 1000 --fields number,labels,author,assignees 2>/dev/null) || issues='[]'
# The dispatch labels step 3 removed count as gone, even where the list still shows them.
issues=$(jq -c --arg c "$cleared" '($c | split(" ") | map(select(. != "") | tonumber)) as $c
  | map(if (.number as $n | $c | index($n)) then .labels |= map(select(.name != "cloud-dispatched" and .name != "cloud-dispatch")) else . end)' <<<"$issues" 2>/dev/null) || issues='[]'
# Whose issues a worker may take. Unknown is null: nothing is then dispatched or routed.
marked=$(ORCHESTRATE_APP_LOGIN="$app" orch_mark_outside "$repo" <<<"$issues") || {
  marked=$(jq -c 'map(.outside = null)' <<<"$issues" 2>/dev/null) || marked='[]'
  say "dispatch and routing: whose issues are trusted could not be read (../outside-issues.md): nothing started"
}
issues=$marked
closed_by=$(jq -r '[.[] | .closingIssuesReferences[]?.number] | unique | .[]' <<<"$pr_ours")
[[ "$prs_all" == yes ]] || busy=0
# The refill routine is alive: dispatch and routing are its work (#666).
if [[ "$op" == run && -n "$last_refill_at" && "$last_refill_at" > "$(orch_iso $((now - 6 * 3600)))" ]]; then
  say "dispatch and routing: left to the refill routine (last pass $last_refill_at)"
  busy=0 route_low=0 handed=yes
fi
# Workers in flight (#904): dispatched, claimed or running. cloud-dispatched stays on until the PR merges,
# long after its worker ended, so an issue with an open PR stops counting --stale-hours after its
# dispatch: PRs that wait for the owner must not use up the limit for good.
inflight=0
frees=""   # when the first of them that has an open PR stops counting, with no label changed
# What refill fills up to --target: open non-draft PRs that count, and dispatched issues with no PR yet.
pipeline=$(jq '[.[] | select(.isDraft != true)] | length' <<<"$pr_ours")
while IFS=$'\t' read -r n unclaimed; do
  keep_lease
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  has_open_pr "$n" || pipeline=$((pipeline + 1))
  if [[ "$unclaimed" == false ]] && has_open_pr "$n"; then
    at=$(dispatched_at "$n")
    [[ -z "$at" ]] || (($(hours_since "$at") < stale_h)) || continue
    until=$(jq -rn --arg t "$at" --argjson h "$stale_h" '$t | fromdateiso8601 + $h * 3600 | todateiso8601' 2>/dev/null || true)
    [[ -z "$until" || ( -n "$frees" && ! "$until" < "$frees" ) ]] || frees=$until
  fi
  inflight=$((inflight + 1))
done < <(jq -r '.[] | select(any(.labels[]?; .name == "cloud-dispatch" or .name == "cloud-dispatched"))
  | "\(.number)\t\(any(.labels[]; .name == "cloud-dispatch"))"' <<<"$issues" 2>/dev/null)
in_flight=$inflight
# slots: how many more workers may start now; room: how many of them --target leaves for issues other than main-red.
slots=$((wlimit - inflight))
# --busy: the labelled PRs and the issues in flight. A dispatched issue whose worker is over doesn't count: PRs that
# nobody moves kept their issues cloud-dispatched, ten of them in one repository, and nothing more started there.
((slots <= busy - live - inflight)) || slots=$((busy - live - inflight))
((slots >= 0)) || slots=0
room=$slots
[[ "$op" == run ]] || ((room <= target - pipeline)) || room=$((target - pipeline))
((room >= 0)) || room=0
empty=$room
# The PRs that fill the target may themselves fail until main is fixed, so that fix never waits for them.
red_issues=$(jq -r '.[] | select(any(.labels[]?; .name == "main-red")) | .number' <<<"$issues")
# Issues another engine holds, as "number<TAB>who": the claims engine-route.sh reads. A cloud dispatch
# counts for a day: nothing marks its row as ended while the host is off.
held_by=$({
  [[ ! -f "$sdir/lanes.tsv" ]] || awk -F'\t' 'NF >= 6 && $1 !~ /^#/ && $6 !~ /^(done|merged|closed|abandoned)$/ {
    k = split($3, a, ","); for (i = 1; i <= k; i++) { gsub(/[^0-9]/, "", a[i]); if (a[i] != "") print a[i] "\tlane " $1 } }' "$sdir/lanes.tsv"
  [[ ! -f "$sdir/cloud-sessions.tsv" ]] || awk -F'\t' -v since="$(orch_iso $((now - 86400)))" '$1 == "" || $5 == "repair" { next }
    $5 == "expired" { delete t[$1]; next } { t[$1] = ($3 > $4 ? $3 : $4); w[$1] = $2 }
    END { for (i in t) if (t[i] > since) print i "\tcloud:" w[i] }' "$sdir/cloud-sessions.tsv"
  jq -r '.[] | .number as $n | [.labels[]?.name | select(ascii_downcase | IN("hold", "hive: in progress", "hive-ready"))] | first // empty | "\($n)\tlabel \(.)"' <<<"$issues"
} 2>/dev/null || true)
# Order: main-red, then the priority:p<0-9> label (the highest of several; an issue with none after all
# that have one), then the lowest number, which is the oldest.
# An issue that triage works on waits: cloud-triage on it would start triage again with each label added.
candidates=""
while read -r n; do
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  who=$(awk -F'\t' -v n="$n" '$1 == n && !f { print $2; f = 1 }' <<<"$held_by")
  if [[ -n "$who" ]]; then say "not dispatched #$n: held ($who)"; else candidates+=$n$'\n'; fi
done < <(jq -r --arg l "$ready_label" --argjson t "$triage_asked" '
  def priority: [.labels[]?.name | ascii_downcase | capture("^priority:p(?<p>[0-9])$").p | tonumber] | min // 10;
  [.[] | select(.outside == false) | select(any(.labels[]?; .name == $l))
  | select((.number | IN($t[]) | not) and all(.labels[]?; .name | IN("cloud-dispatch", "cloud-dispatched", "cloud-triage", "cloud-triaging") | not))]
  | sort_by([all(.labels[]; .name != "main-red"), priority, .number]) | .[].number' <<<"$issues")
candidates=${candidates%$'\n'}
for_owner < <(jq -r --arg l "$ready_label" --arg r "$repo" --arg how "$ORCH_OUTSIDE_HOW" '.[] | select(.outside == true and any(.labels[]?; .name == $l))
  | "outside #\(.number) https://github.com/\($r)/issues/\(.number) by \(.author.login? // "an unknown author") is labelled \($l), not dispatched: \($how)"' <<<"$issues" 2>/dev/null)
for_owner < <(orch_ignored_prs "$prs" "$(jq -Rsc 'split("\n") | map(select(. != "") | tonumber)' <<<"$candidates")" | sed 's/^/pr-ignored /')
unavailable=0   # candidates with an open PR closing them, given up on, answered, or found blocked
while read -r n; do
  keep_lease
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  if grep -qx "$n" <<<"$closed_by"; then unavailable=$((unavailable + 1)); continue; fi
  if (($(starts "$n" cloud-dispatch) >= max_starts)); then
    for_owner <<<"gave up dispatch #$n https://github.com/$repo/issues/$n: $max_starts workers ended without a merged PR; cloud-dispatch by hand starts one more"
    unavailable=$((unavailable + 1)); continue
  fi
  # Main's fix is never held up by an answer.
  if ! grep -qx "$n" <<<"$red_issues"; then
    said=$(answer "$n") || { say "not dispatched #$n: the comments since its last dispatch are unreadable"; unavailable=$((unavailable + 1)); continue; }
    if [[ -n "$said" ]]; then
      for_owner <<<"answered dispatch #$n $said: its last worker left no open or merged pull request, and that comment came before a pass found it ended; a newer one by you, a member or the App, or cloud-dispatch by hand, starts one more"
      unavailable=$((unavailable + 1)); continue
    fi
  fi
  ((slots > 0)) || continue
  ((room > 0)) || grep -qx "$n" <<<"$red_issues" || continue
  rc=0 ob=$(orch_run open-blockers.sh --repo "$repo" "$n" 2>&1) || rc=$?
  # A "Blocked by" comment that didn't count is passed on whatever the answer: nobody else reads this check.
  sed -n 's/^open-blockers\.sh: \(#[0-9]*\): ignored /blocker-ignored \1 /p' <<<"$ob"
  if ((rc != 0)); then
    unavailable=$((unavailable + 1))
    ob=$(grep "^$n " <<<"$ob" || true)
    # A person has to settle these, so they are said: an author who may not be a member, comments not all read, a failed read.
    case "$ob" in
      "$n BLOCKED "*) ;;
      "$n unreadable comment by "*) say "not dispatched #$n: blocked according to a ${ob#"$n unreadable "}" ;;
      *) say "not dispatched #$n: blockers unverified (${ob#"$n unreadable "})" ;;
    esac
    continue
  fi
  # The mark first, the label that starts the worker last: one start, and from here to the merge the
  # issue is never without a mark, so a worker that dies while it claims leaves no gap to dispatch into.
  add_label "$n" cloud-dispatched || { say "dispatch #$n: cloud-dispatched could not be added"; continue; }
  add_label "$n" cloud-dispatch || { drop_label "$n" cloud-dispatched; say "dispatch #$n: cloud-dispatch could not be added"; continue; }
  journal label "item=$n label=cloud-dispatch"
  say "dispatch #$n"
  dispatched=$((dispatched + 1)) inflight=$((inflight + 1)) pipeline=$((pipeline + 1)) slots=$((slots - 1)) room=$((room - 1))
done <<<"$candidates"

# --- 7b route ---------------------------------------------------------------------------------------
# Nothing else routes issues while the host is off (routing.md): once the ready queue drains,
# dispatch stops, however large the unrouted backlog (#672). Routing is judgment, so this pass only
# notices the need and hands a bounded batch to worker-triage, the way step 2 hands it a red main.
supply=$(($(grep -c . <<<"$candidates" || true) - dispatched - unavailable))
# refill: twice the slots that were empty, counting what this pass has just dispatched.
route_low=${route_low:-$((empty * 2 - dispatched))}
keep_lease
coming=0   # issues a routing request, sent now or already out, could add to the supply
if ((supply < route_low)); then
  # Not routable: routed already (hive-ready too), a skip label (issue-route.sh's defaults), the
  # owner's exclusion, or the orchestrator's own issues.
  exclude=(physical-device needs-human blocked desktop epic needs-decision "${ORCHESTRATE_VERIFY_ON_MAIN_LABEL:-verify-on-main}"
    route:parked main-red schedule-red route-request hold "hive: in progress" cloud-dispatch cloud-dispatched cloud-triage cloud-triaging)
  if [[ -s "$sdir/route-exclude" ]]; then
    while IFS= read -r l; do exclude+=("$l"); done < <(sed -E 's/#.*//; s/^[[:space:]]+//; s/[[:space:]]+$//' "$sdir/route-exclude" | awk 'NF')
  fi
  # GitHub label names ignore case, so the comparison does too.
  ex_json=$(printf '%s\n' "${exclude[@]}" | jq -R ascii_downcase | jq -sc .)
  # Numbers asked for lately: an issue triage leaves unrouted (done, needs a decision) gets no mark,
  # and would otherwise stay the oldest and fill every batch. cloud-triage or cloud-triaging still on the request means
  # its run failed, so that last batch may go again, after everything not asked for yet.
  req=$(jq -r '[.[] | select(any(.labels[]?; .name == "route-request"))] | sort_by(.number) | first // empty
    | "\(.number) \(any(.labels[]?; .name == "cloud-triage" or .name == "cloud-triaging"))"' <<<"$issues" 2>/dev/null || true)
  retry='[]'
  [[ "$req" != *" true" ]] || retry=$(awk -F'\t' '$3 == "route-request" { d = $4 } END { sub(/.*batch=/, "", d); gsub(/,/, "\n", d); print d }' \
    "$sdir/journal.tsv" 2>/dev/null | jq -R 'tonumber? // empty' | jq -sc .) || retry='[]'
  # A request journaled "unlabelled" (comment posted, cloud-triage refused) never started a run: not asked.
  asked=$(awk -F'\t' -v t="$(orch_iso $((now - route_again_h * 3600)))" '$3 == "route-request" && $1 > t && $4 !~ / unlabelled=yes /{
      sub(/.*batch=/, "", $4); gsub(/,/, "\n", $4); print $4 }' "$sdir/journal.tsv" 2>/dev/null | jq -R 'tonumber? // empty' | jq -sc .) || asked='[]'
  batch=$(jq -r --argjson ex "$ex_json" --argjson asked "$asked" --argjson retry "$retry" \
      --argjson held "$(cut -f1 <<<"$held_by" | jq -R 'tonumber? // empty' | jq -sc .)" --slurpfile p <(printf '%s\n' "$pr_ours") '
      ([$p[0][].closingIssuesReferences[]?.number] + [$p[0][] | select((.headRefName // "") | startswith("dependabot/") | not) | .body // "" | scan("(?:^|[^0-9A-Za-z_&])#([0-9]+)") | .[0] | tonumber]) as $claimed
      | [.[] | select(.number as $n | (($asked - $retry) + $claimed + $held) | index([$n]) | not)
        | select(.outside == false) | select((.assignees // []) == [])
        | select(all(.labels[]?.name | ascii_downcase; . != "cloud-ready" and . != "hive-ready"
      and (startswith("needs-local:") | not) and (. as $x | $ex | index([$x]) | not))) | .number] | sort_by([(. as $n | $retry | index([$n]) != null), .]) | .[]' <<<"$issues" |
    head -n "$route_cap" | paste -sd, - || true)
  last=$(awk -F'\t' '$3 == "route-request" { t = $1 } END { print t }' "$sdir/journal.tsv" 2>/dev/null || true)
  if [[ -z "$batch" ]]; then say "route supply=$supply: nothing unrouted to route"
  elif [[ -n "$last" && "$last" > "$(orch_iso $((now - route_h * 3600)))" ]]; then
    if [[ "$req" == *" true" ]]; then coming=$(jq length <<<"$retry"); say "route supply=$supply: request #${req%% *} still in flight"
    else say "route supply=$supply: last request at $last"; fi
  else
    issue=${req%% *} unlabelled="" coming=$(tr ',' '\n' <<<"$batch" | grep -c . || true)
    text=$(printf 'Traveling mode is short of routed work: %s dispatchable `%s` issues, fewer than %s (travel-cycle.sh).\n\nRoute these unrouted open issues, oldest first, at most %s: %s\n\nExcluded from routing (never route an issue carrying one): %s.\n\nworker-triage routes each with issue-route.sh set and comments a summary here.' \
      "$supply" "$ready_label" "$route_low" "$route_cap" "$batch" "$(printf '%s\n' "${exclude[@]}" | paste -sd, - | sed 's/,/, /g')")
    if [[ "$dry" == yes ]]; then
      say "would ${issue:+comment on #$issue and }file or label the route-request issue for $batch"
    elif [[ -n "$issue" ]]; then
      # Still labelled after --route-hours: that run failed. Only adding the label starts another.
      if [[ "$req" == *" true" ]]; then drop_label "$issue" cloud-triage; drop_label "$issue" cloud-triaging; fi
      gh api -X POST "repos/$repo/issues/$issue/comments" -f body="$text" >/dev/null 2>&1 || issue=""
    else
      issue=$(gh api -X POST "repos/$repo/issues" -f title="Route unrouted issues (traveling mode)" \
        -f body="$text" -f "labels[]=route-request" --jq .number 2>/dev/null || true)
    fi
    # cloud-triage alone and last, so one event passes worker-triage's filter: one run. Journaled either
    # way, so a label GitHub refuses does not bring a comment every pass.
    if [[ "$dry" == no && "$issue" =~ ^[0-9]+$ ]]; then
      add_label "$issue" cloud-triage 2>/dev/null || { unlabelled=" unlabelled=yes"; say "route: cloud-triage could not be added to #$issue"; }
    fi
    if [[ "$dry" == yes ]]; then :
    elif [[ ! "$issue" =~ ^[0-9]+$ ]]; then say "route supply=$supply: the request could not be posted; the next pass tries again"
    else journal route-request "issue=$issue supply=$supply${unlabelled} batch=$batch"; say "route-request issue #$issue supply=$supply batch=$batch"; fi
  fi
fi

if [[ "$dry" == yes && "$handed" == no ]]; then
  least() { local m=$1 v; for v in "$@"; do ((v >= m)) || m=$v; done; echo $((m < 0 ? 0 : m)); }
  say "workers: limit $wlimit, $in_flight in flight; this pass could start $dispatched, the next $(least "$room" $((supply + coming))), or up to $(least "$wlimit" "$busy" $((supply + coming))) if running ones end first ($supply ready now, $coming more once routed)"
fi

# --- 8 hygiene -------------------------------------------------------------------------------------
while IFS=$'\t' read -r n; do
  keep_lease
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  body=$(jq -r --argjson n "$n" '.[] | select(.number == $n) | .body // ""' <<<"$prs")
  clean=$(grep -viE '^(co-authored-by:|.*generated with \[?claude)' <<<"$body" || true)
  [[ "$clean" != "$body" ]] || continue
  if [[ "$dry" == yes ]]; then say "would strip attribution from #$n"
  else gh api -X PATCH "repos/$repo/pulls/$n" -f body="$clean" >/dev/null || continue; fi
  journal hygiene "pr=$n stripped=attribution"
done < <(jq -r '.[] | select((.headRefName // "") | test("^work/[0-9]+-auto")) | .number' <<<"$pr_ours")

# --- 9 release -------------------------------------------------------------------------------------
if [[ "$op" == run ]]; then journal pass "merged=$merged reviews=$reviews repairs=$repairs dispatched=$dispatched main=$main"
else journal refill "dispatched=$dispatched supply=$supply pipeline=$pipeline target=$target${frees:+ frees=$frees} seen=$seen idle=$idle"; fi
finish
