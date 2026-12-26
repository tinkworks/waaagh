#!/usr/bin/env bash
# Merge-readiness list: one verdict line per open PR this orchestrator may merge. Read-only.
#
# Usage: pr-ready.sh [--repo OWNER/REPO] [--author LOGIN]... [--base BRANCH]
#                    [--ignore-check NAME]... [--hold PR]... [--hold-label LABEL]
#                    [--exclude-label LABEL]... [--head-match REGEX]
#                    [--min-pass N] [--no-threads] [--delta] [--pr N] [--advisory-file] [--judged]
#                    [--answered-threads]
# Output (TSV): number  verdict  head  mergeable  passed  detail  [judged]
#   READY  mergeable, no pending check, no failed check, every required check passed, and no
#          unresolved review thread
#   BEHIND would be READY, but the base branch requires branches to be up to date (strict
#          protection) and GitHub's mergeStateStatus is BEHIND: merge the base in first. Detail
#          "behind". Over REST the state is pulls/<n> mergeable_state ("behind"). Strict is read from
#          rulesets (strict_required_status_checks_policy) and, for a protected branch, classic
#          protection (branches/<base>/protection/required_status_checks .strict, which needs admin
#          and may answer 404): an unreadable setting counts as not strict, so the row stays READY
#          and GitHub has the last word (#251). A WAIT or BLOCK row that is behind under strict
#          protection carries the token "behind" in its detail too.
#   WAIT   checks still pending (detail lists them)
#   BLOCK  detail gives EVERY reason, space separated: conflict | fail:<checks>
#          | missing-required:<checks> | few-checks=<n> | pending:<checks> | mergeable=<state>
#          | threads=<n> | threads=unknown (a page of review threads was unreadable)
#          | threads=unclear (only threads whose latest reply begins like an answer but is not an exact
#            one, _threads.sh: no repair, a person has to look; the thread-unclear lines name them)
#          | conversations=<n> (GitHub requires every conversation resolved before a merge, and n threads
#            by people who don't count are open: only the owner can settle those)
#          | policy=unknown (required checks could not be read)
#          | checks=unknown (REST path: the PR's checks or mergeable state could not be read)
#          | base-merged:#M | base-closed:#M | base-gone, then "base=<branch> retarget: gh pr edit
#            <n> --base <the base PR's own base branch>" (--base names a stacked base, not the default branch, and its own
#            PR #M already merged or closed, or the branch is gone: a merge would strand the PR's
#            changes off the default branch, #410; an open base PR changes nothing; a lookup per pass, only for a base other than the
#            default; the default branch is read only when no fetched data names it) | stacked-base=unknown (that read failed)
#          Review threads and policy are checked for BLOCK rows too, so a row whose only blocker
#          is a failed check really has no other: the admin path depends on that.
#          Only threads that count are in threads=<n>: those by an OWNER, a MEMBER, the App, the
#          review bot or the PR's own author, or in which an owner, a member or that author asked for
#          something (_threads.sh). Every other open thread is a line on stderr, "thread-ignored #<pr>
#          <url> by <login> (<association>)", and "reply-ignored ..." names a comment in a counted
#          thread by somebody who may be a member; "thread-request ..." and "thread-unclear ..." name a
#          reply that holds a stranger's thread open. All come before the summary line.
#   SKIP   draft | fork | hold | review:<verdict> | label:<label> | branch, then
#          " ready-but-skipped" when the PR would otherwise be READY (checks, review threads and
#          policy are judged for it too)
#   --judged adds a 7th column: for a SKIP row other than draft or fork, the verdict it would have
#          had without its exclusion, and for BLOCK its reasons too (`BLOCK conflict fail:build`;
#          review threads are judged only for an otherwise READY one); `-` for every other row.
#          Without it the output keeps six columns, so consumers that read six are unchanged.
#   --answered-threads (traveling mode only): an unresolved thread started by someone else whose
#          last comment by somebody who counts is a reply from the PR's own author account counts as answered and does not
#          block (a thread the author started never does, whoever replies); the review that follows
#          judges whether each answer is adequate. It also prints column 7 (`-` as with --judged),
#          with the token `answered:<time of the newest answering reply>` (`?` when unknown) on a
#          row with an answered thread.
# Selection is by author and base, never by branch name: a lane that names its branches
# differently is still judged. Exclusions are explicit and visible as SKIP rows: --hold PR, every
# PR in the campaign's hold file (<state dir>/holds, kept by hold.sh: its holds need no --hold),
# every PR whose latest internal review verdict (review-ledger.sh) is not ship (`review:fix-first`,
# `review:rethink`, `review:fixing`, until a newer ship verdict; #206), and every PR whose ship
# verdict was recorded --head another commit that its head does not extend by GitHub-made
# update-branch merges alone (`review:stale`, #210; local git in ORCHESTRATE_GIT_DIR, default .),
# --hold-label (default hold), --exclude-label (repeatable; e.g. `dependencies` when dependabot
# PRs have their own lane) and --head-match REGEX (a jq regex the head branch must match;
# discouraged). A skipped PR that is otherwise READY is counted on the summary line, so a filter
# that hides ready work is seen every pass.
# Check identity is (provider type, workflow, name), with the Actions run and job ids taken from
# the details URL. Only a proven replacement supersedes an earlier result: within one run, a newer
# job id (a rerun attempt); across runs of the same workflow and check, only a CANCELLED result,
# by a newer run; a legacy status context, by its own newer status. Without a run id nothing is
# superseded, so every instance counts. A cancelled check otherwise counts as failed.
# A repository mek judges (<state dir>/ci-judge, mek-check.sh; #755): mek's own `mek` check on the head
# is the CI answer. Of the other checks only those GitHub requires on the base still count (it refuses
# the merge without them); every other one is dropped, red or not. A head mek has not answered on is
# WAIT pending:mek, a `mek` that ended in anything but success is fail:mek, one that can't be read is
# checks=unknown, and a check named `mek` by anyone but mek's App is no answer. --min-pass is then at
# most 1. One read per candidate PR, PR_READY_REST_JOBS at a time. Without the setting nothing changes;
# with one that is not understood there are no verdicts (exit 3).
# --author defaults to the authenticated gh user; repeat it to add e.g. app/dependabot.
# --ignore-check drops an advisory check from every count (repeatable); --advisory-file adds the
# names in <state dir>/advisory-checks the same way (#412). Only callers that pass it are affected. --min-pass (default 1)
# guards against a PR whose checks have not been reported yet. --pr limits the output to one PR.
# Review threads of every READY or BLOCK PR are read in one batched GraphQL call (50 PRs per call), following every further page.
# Required checks come from rulesets and classic branch protection; a failed or malformed read of
# either blocks every otherwise READY PR. Read problems are written to
# <state dir>/diagnostics/pr-ready-<time>.log, named on the summary line.
# --delta prints only rows that differ from this invocation's previous run (same arguments; kept
# under <state dir>/snapshots/), a "<n> GONE" row for a PR no longer listed, or one "no-change"
# line. Everything is still fetched fresh; the delta only trims output. A snapshot is never
# authority to merge: pr-merge.sh re-checks the live PR.
# Every GitHub read goes through gh-read.sh (bounded retries, typed errors; read failures are
# recorded in the diagnostics file). The open-PR list (with statusCheckRollup) is heavy: when a
# page of 300 times out or returns a 5xx, it is retried with limits 120, 60 and 30, each fallback
# logged to stderr. Only when every limit fails, or on a non-transient error (auth, forbidden,
# not found), does it exit 3 with no verdicts.
# PR_READY_EXTRA="<n> <n>..." (and the --pr number) name PRs that must be classified even when a
# full page left them out, e.g. an old PR at the front of a serialized merge line: each one
# missing from a full page is read with `gh pr view` and classified like the rest.
# Last line on stderr: "open=<n> ready=<n>" (+ " behind=<n>" when a row is BEHIND, + " ready-but-skipped=<n> skipped-by=<reason>:<n>,..."
# when a skipped PR is otherwise READY, + " changed=<n>" with --delta, + " truncated=yes"
# when the PR list hit its row limit, + " page=<limit>" when a smaller page was used,
# + " extra-unreadable=<n,...>", + " policy=unknown", + " api=rest", + " diagnostics=<path>").
# GraphQL refused (Claude Code cloud sessions answer it with HTTP 403): ORCHESTRATE_GH_API=auto
# (default) reads the PR list over GraphQL and, on a 403 that names GraphQL, does the whole pass
# over REST through gh-rest-pr.sh (summary " api=rest"); =rest skips the GraphQL attempt, =graphql
# never falls back. The refusal is remembered 12 hours for every script on this state root
# (<state root>/gh-no-graphql, orch_gh_api in _lib.sh): later passes start over REST. REST reads: the open list in pages of 100, then only for candidates (author
# and base match, not draft or fork, hold/label skips included) pulls/<n> for mergeable, the head's
# check-runs and status, actions/runs for workflow names when a check names an Actions run, and
# gh-rest-pr.sh thread-nodes for each READY or BLOCK PR, PR_READY_REST_JOBS (default 4) PRs at a time. Draft and fork rows are not read: they show
# mergeable UNKNOWN and 0 passed. Verdicts are otherwise the same as over GraphQL.
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_threads.sh
source "$here/_threads.sh"
orch_gh_priority normal

repo="" base="" hold_label="hold" head_match="" min_pass=1 threads=yes delta=no only_pr="" advisory=no judged=no answered=no
all_args=("$@")
authors=() ignores=() holds=() excludes=()
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --author) authors+=("$2"); shift 2 ;;
    --base) base=$2; shift 2 ;;
    --ignore-check) ignores+=("$2"); shift 2 ;;
    --advisory-file) advisory=yes; shift ;;
    --hold) holds+=("$2"); shift 2 ;;
    --hold-label) hold_label=$2; shift 2 ;;
    --exclude-label) excludes+=("$2"); shift 2 ;;
    --head-match) head_match=$2; shift 2 ;;
    --min-pass) min_pass=$2; shift 2 ;;
    --no-threads) threads=no; shift ;;
    --delta) delta=yes; shift ;;
    --pr) only_pr=$2; shift 2 ;;
    --judged) judged=yes; shift ;;
    --answered-threads) answered=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "pr-ready.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
api=$(orch_gh_api pr-ready.sh) || exit 2
repo=$(orch_repo "$repo")
((${#authors[@]})) || authors=("$(orch_author)")
# No --base: the default branch is the base and must be readable (gh's own error is kept). With
# --base the default is not read up front (#510): the stacked-base check learns it from data this
# pass fetches anyway (the REST rows, the review-thread query) and reads it only as a last resort.
default=""
if [[ -z "$base" ]]; then
  derr=$(mktemp); trap 'rm -f "$derr"' EXIT
  default=$(orch_default_branch "$repo" 2>"$derr") && [[ -n "$default" && "$default" != null ]] ||
    { echo "pr-ready: the default branch of $repo could not be read; no verdicts: $(head -c 300 "$derr")" >&2; exit 3; }
  rm -f "$derr"; trap - EXIT
  base=$default
fi
# --advisory-file: the campaign's advisory checks (<state dir>/advisory-checks, #412) as --ignore-check.
if [[ "$advisory" == yes ]]; then
  while IFS= read -r c; do [[ -z "$c" ]] || ignores+=("$c"); done < <(orch_advisory_checks "$repo")
fi
judge_rc=0; judge=$(orch_ci_judge "$repo") || judge_rc=$?
((judge_rc != 2)) || { echo "pr-ready: the ci-judge setting of $repo is not understood; no verdicts (mek-check.sh -h)" >&2; exit 3; }
[[ -z "$judge" ]] || ((min_pass <= 1)) || min_pass=1
# The hold file (hold.sh) is the merge loop's list of holds: each one is skipped like --hold (#196).
while IFS= read -r h; do [[ -z "$h" ]] || holds+=("$h"); done < <("$here/hold.sh" prs --repo "$repo" 2>/dev/null || true)
# The latest internal review verdict gates selection too (#206): {"<pr>": "<verdict>"} for non-ship.
reviews_tsv=$("$here/review-ledger.sh" blocked --repo "$repo" 2>/dev/null) || reviews_tsv=""
# The verdicts and the four argument lists as JSON, one per line, from one jq (#112).
lists=$(jq -nc --arg rv "$reviews_tsv" --argjson na "${#authors[@]}" --argjson ni "${#ignores[@]}" \
  --argjson nh "${#holds[@]}" '($rv | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: .[1]}) | from_entries),
    ($ARGS.positional | .[:$na], .[$na:$na + $ni], .[$na + $ni:$na + $ni + $nh], .[$na + $ni + $nh:])' \
  --args "${authors[@]}" ${ignores[@]+"${ignores[@]}"} ${holds[@]+"${holds[@]}"} ${excludes[@]+"${excludes[@]}"})
{ IFS= read -r reviews_json; IFS= read -r authors_json; IFS= read -r ignores_json; IFS= read -r holds_json
  IFS= read -r excludes_json; } <<<"$lists"
if [[ -n "$head_match" ]] && ! jq -en --arg re "$head_match" '"x" | test($re) | . or true' >/dev/null 2>&1; then
  echo "pr-ready.sh: --head-match is not a valid regex: $head_match" >&2; exit 2
fi

diag_dir="$(orch_state_dir "$repo")/diagnostics"
diag_at=$(orch_iso "$(orch_now)")
diag="$diag_dir/pr-ready-${diag_at//:/}-$$.log"
[[ -d "$diag_dir" ]] || mkdir -p "$diag_dir"
note() { # record a read problem in a diagnostics file; the verdicts carry only its category
  mkdir -p "$diag_dir"
  printf '%s\n' "$*" >>"$diag"
}

# Required check names from both protection mechanisms: repository rulesets and classic branch
# protection (the branch endpoint shows it to anyone with read access). A read that fails or
# returns something malformed is "unknown", never "none": the PR cannot be judged READY.
# Strict protection ("require branches to be up to date", #251) comes from the same two places:
# a ruleset's strict_required_status_checks_policy, or classic protection's
# required_status_checks.strict. That classic endpoint needs admin rights and may answer 404:
# unknown counts as not strict, so BEHIND is then reported as READY and GitHub has the last word.
# "Require conversation resolution" (a ruleset's required_review_thread_resolution, or classic
# protection's required_conversation_resolution, readable by admins only) is read the same way.
policy=known required='[]' strict=no conv=no protected=no
ghr() { "$here/gh-read.sh" --json -- "$@"; }   # bounded, typed, read-only
# One jq per read (#112): the required checks, a tab, then whether the read says strict.
if out=$(ghr api "repos/$repo/rules/branches/$base" 2>>"$diag") &&
  r=$(jq -re 'if type == "array" then ([.[] | select(.type == "required_status_checks")
              | .parameters.required_status_checks[].context] | tojson) + "\t"
              + (try any(.[]; .type == "required_status_checks"
                  and .parameters.strict_required_status_checks_policy == true) catch false | tostring)
              + "\t" + (try any(.[]; .type == "pull_request"
                  and .parameters.required_review_thread_resolution == true) catch false | tostring)
              else error("not an array") end' <<<"$out" 2>/dev/null); then
  required=${r%%$'\t'*}
  r=${r#*$'\t'}
  [[ "${r%%$'\t'*}" != true ]] || strict=yes
  [[ "${r#*$'\t'}" != true ]] || conv=yes
else
  policy=unknown; note "rulesets read failed for $base: ${out:0:500}"
fi
if out=$(ghr api "repos/$repo/branches/$base" 2>>"$diag") &&
  r=$(jq -re --argjson a "$required" 'if type == "object" and has("protected") then
                ($a + ((.protection.required_status_checks // {}) | [(.contexts // [])[], ((.checks // [])[] | .context)])
                 | unique | tojson) + "\t" + (.protected == true | tostring)
              else error("no protected field") end' <<<"$out" 2>/dev/null); then
  required=${r%%$'\t'*}
  [[ "${r#*$'\t'}" != true ]] || protected=yes
  if [[ "$strict" == no && "${r#*$'\t'}" == true ]] &&
    out=$(ghr api "repos/$repo/branches/$base/protection/required_status_checks" 2>/dev/null) &&
    [[ "$(jq -r 'type == "object" and .strict == true' <<<"$out" 2>/dev/null)" == true ]]; then
    strict=yes
  fi
else
  policy=unknown; note "branch protection read failed for $base: ${out:0:500}"
fi

fields=number,author,isDraft,isCrossRepository,baseRefName,headRefName,headRefOid,mergeable,mergeStateStatus,labels,statusCheckRollup
# Large pages of statusCheckRollup time out (HTTP 502/504) on busy repositories; smaller pages
# usually succeed. Only a transient (7) or malformed (8) read falls back; anything else is final.
limits=(300 120 60 30)
prs="" list_limit=""
for ((li = 0; li < ${#limits[@]}; li++)); do
  [[ "$api" != rest ]] || break
  lim=${limits[li]}
  tries=2; ((li < ${#limits[@]} - 1)) || tries=4   # the same size rarely recovers; the last gets more
  rc=0
  prs=$("$here/gh-read.sh" --json --tries "$tries" -- pr list --repo "$repo" --state open --limit "$lim" \
    --json "$fields" 2>"$diag_dir/.prlist-$$") || rc=$?
  err=""; [[ ! -r "$diag_dir/.prlist-$$" ]] || err=$(<"$diag_dir/.prlist-$$"); rm -f "$diag_dir/.prlist-$$"
  if ((rc == 0)); then list_limit=$lim; break; fi
  if orch_gh_refused "$rc" "$err"; then api=rest; break; fi
  note "PR list at limit $lim unreadable (exit $rc): ${err:0:500}"
  if ((rc != 7 && rc != 8)) || ((li == ${#limits[@]} - 1)); then
    echo "pr-ready: the open PR list could not be read; no verdicts (diagnostics: $diag)" >&2
    exit 3
  fi
  echo "pr-ready: open PR list at limit $lim failed (exit $rc); retrying with limit ${limits[li + 1]}" >&2
done
rest="$here/gh-rest-pr.sh"
if [[ "$api" == rest ]]; then
  list_limit=300
  prs=$("$rest" list --repo "$repo" --limit "$list_limit" 2>"$diag_dir/.prlist-$$") || {
    note "REST PR list unreadable: $(awk 'NR<=3' "$diag_dir/.prlist-$$" 2>/dev/null)"; rm -f "$diag_dir/.prlist-$$"
    echo "pr-ready: the open PR list could not be read; no verdicts (diagnostics: $diag)" >&2
    exit 3
  }
  rm -f "$diag_dir/.prlist-$$"
fi
truncated=no
[[ "$(jq length <<<"$prs")" -lt "$list_limit" ]] || truncated=yes

# Named PRs a full page may have left out: read each one on its own and add it to the list.
extra_bad=""
if [[ "$truncated" == yes ]]; then
  for n in ${PR_READY_EXTRA:-} $only_pr; do
    [[ "$n" =~ ^[0-9]+$ ]] || { note "PR_READY_EXTRA: not a PR number: $n"; continue; }
    [[ "$(jq --argjson n "$n" 'any(.[]; .number == $n)' <<<"$prs")" == false ]] || continue
    if if [[ "$api" == rest ]]; then one=$("$rest" view --repo "$repo" --pr "$n" 2>"$diag_dir/.prview-$$")
       else one=$(ghr pr view "$n" --repo "$repo" --json "$fields,state" 2>"$diag_dir/.prview-$$"); fi &&
      # One jq both checks the PR object and adds it to the list when it is open.
      added=$(jq -c --slurpfile one <(printf '%s\n' "$one") '$one[0] as $one
        | if ($one | type == "object" and has("number")) | not then error("not a PR")
          elif $one.state == "OPEN" then . + [$one | del(.state)] else . end' <<<"$prs" 2>/dev/null); then
      prs=$added
    else
      note "PR $n (extra): unreadable: $(cat "$diag_dir/.prview-$$" 2>/dev/null | awk 'NR<=3')"
      extra_bad+="${extra_bad:+,}$n"
    fi
    rm -f "$diag_dir/.prview-$$"
  done
fi
# REST: the list carries neither checks nor mergeable. Read both for each candidate only (the PRs
# the verdict loop judges); a candidate whose reads fail becomes a BLOCK row "checks=unknown".
# rest_each SUBCOMMAND NUMBERS...: run `gh-rest-pr.sh SUBCOMMAND --pr N` for each number,
# PR_READY_REST_JOBS (default 4) at a time, into $restdir/<subcommand>-<n>.out|.err|.bad.
rest_each() {
  local sub=$1
  shift
  (($#)) || return 0
  printf '%s\n' "$@" | xargs -P "${PR_READY_REST_JOBS:-4}" -I{} sh -c \
    '"$1" "$2" --repo "$3" --pr "$4" $5 >"$6/$2-$4.out" 2>"$6/$2-$4.err" || : >"$6/$2-$4.bad"' \
    sh "$rest" "$sub" "$repo" {} "$( [[ "$sub" == view ]] && echo --checks)" "$restdir"
}
unread=""
cands=()
if [[ "$api" == rest || -n "$judge" ]]; then
  while IFS= read -r n; do [[ -z "$n" ]] || cands+=("$n"); done < <(jq -r --argjson authors "$authors_json" \
    --arg base "$base" --arg only_pr "$only_pr" '.[] | select($only_pr == "" or (.number | tostring) == $only_pr)
      | select((.author.login as $a | $authors | index($a)) and .baseRefName == $base
               and (.isDraft | not) and (.isCrossRepository | not)) | .number' <<<"$prs")
fi
if [[ "$api" == rest ]]; then
  restdir="$diag_dir/.rest-$$"; mkdir -p "$restdir"
  trap 'rm -rf "$restdir" "${tfile:-}" "${tfile:-}.in"' EXIT
  rest_each view ${cands[@]+"${cands[@]}"}
  for n in ${cands[@]+"${cands[@]}"}; do
    [[ -f "$restdir/view-$n.bad" ]] || continue
    note "PR $n: REST checks or mergeable unreadable: $(awk 'NR<=3' "$restdir/view-$n.err")"
    unread+="$n "
  done
  # No candidate (no open PR, or only drafts, forks and other authors): no view-*.out exists.
  prs=$({ cat "$restdir"/view-*.out 2>/dev/null || true; } | jq -sc --slurpfile prs <(printf '%s\n' "$prs") '
    $prs[0] as $prs | (map(select(type == "object" and has("number")) | {key: (.number | tostring), value: del(.state)}) | from_entries) as $by
    | $prs | map($by[.number | tostring] // .)')
fi
# mek judges (#755): each candidate's roll-up becomes mek's own answer on its head plus the checks
# GitHub requires. The roll-up names no App, so mek's check is read on its own (mek-check.sh state).
if [[ -n "$judge" ]] && ((${#cands[@]})); then
  # shellcheck disable=SC2016  # expanded by the sh that xargs starts
  mek_said=$(jq -r --args '.[] | select(.number | tostring | IN($ARGS.positional[])) | "\(.number) \(.headRefOid)"' "${cands[@]}" <<<"$prs" |
    xargs -P "${PR_READY_REST_JOBS:-4}" -L 1 sh -c \
      's=$("$1" state --repo "$2" --sha "$4" 2>/dev/null </dev/null) || s=unreadable; printf "%s\t%s\n" "$3" "${s%% *}"' \
      sh "$(orch_script_path mek-check.sh)" "$repo") || mek_said=""
  for n in "${cands[@]}"; do
    case "$(awk -F'\t' -v n="$n" '$1 == n { print $2 }' <<<"$mek_said")" in
      success | failure | pending | none) ;;
      *) note "PR $n: mek's check could not be read"; [[ " $unread" == *" $n "* ]] || unread+="$n " ;;
    esac
  done
  prs=$(jq -c --arg said "$mek_said" --argjson required "$required" '
    ($said | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: .[1]}) | from_entries) as $mek
    | map(if $mek[.number | tostring] == null then . else
        $mek[.number | tostring] as $s
        | .statusCheckRollup = [(.statusCheckRollup // [])[] | select((.name // .context) as $n | $n != "mek" and ($required | index($n)) != null)]
          + [{__typename: "CheckRun", name: "mek", status: (if $s == "success" or $s == "failure" then "COMPLETED" else "IN_PROGRESS" end),
              conclusion: (if $s == "success" then "SUCCESS" elif $s == "failure" then "FAILURE" else "" end)}] end)' <<<"$prs")
fi
# A ship verdict pinned to another head than the PR's holds it as review:stale, unless only
# GitHub-made update-branch merges came after the reviewed head (orch_review_covers, #210).
while IFS=$'\t' read -r sp sh; do
  [[ -n "$sp" ]] || continue
  read -r ph pb <<<"$(jq -r --argjson n "$sp" '.[] | select(.number == $n) | "\(.headRefOid // "") \(.baseRefName // "")"' <<<"$prs")"
  [[ -n "${ph:-}" && "$ph" != "$sh"* ]] || continue
  # pr-merge.sh and merge-queue.sh print why (orch_review_hold_of); selection only skips it.
  if ! orch_review_covers "${ORCHESTRATE_GIT_DIR:-.}" "$sp" "$sh" "$ph" "${pb:-$base}" >/dev/null; then
    reviews_json=$(jq -c --arg p "$sp" '.[$p] = "stale"' <<<"$reviews_json")
  fi
done < <("$here/review-ledger.sh" shipped --repo "$repo" 2>/dev/null || true)
rows=$(jq -r --argjson authors "$authors_json" --argjson ignore "$ignores_json" --argjson holds "$holds_json" \
    --argjson reviews "$reviews_json" --argjson required "$required" --arg base "$base" --arg hold_label "$hold_label" \
    --argjson excludes "$excludes_json" --arg head_match "$head_match" \
    --argjson min_pass "$min_pass" --arg only_pr "$only_pr" --arg strict "$strict" '
    def norm: . as $c | (($c.conclusion // "") | if . == "" then ($c.state // $c.status // "") else . end) | ascii_upcase;
    def kind: if IN("SUCCESS", "SKIPPED", "NEUTRAL") then "pass"
              elif IN("", "PENDING", "QUEUED", "IN_PROGRESS", "EXPECTED", "WAITING", "REQUESTED") then "pending"
              else "fail" end;
    .[] | select($only_pr == "" or (.number | tostring) == $only_pr)
    | select(.author.login as $a | $authors | index($a)) | select(.baseRefName == $base)
    # Check identity: provider type, workflow and name, plus the Actions run and job ids from the
    # details URL. Only a proven replacement supersedes an earlier result (see the header).
    | ([(.statusCheckRollup // [])[]
        | ((.detailsUrl // .targetUrl // "") | (capture("/actions/runs/(?<r>[0-9]+)(/job/(?<j>[0-9]+))?") // {})) as $id
        | {name: (.name // .context), at: (.startedAt // .createdAt // ""),
           type: (.__typename // (if has("context") then "StatusContext" else "CheckRun" end)),
           wf: (.workflowName // ""), run: ($id.r // null | if . == null then null else tonumber end),
           job: ($id.j // null | if . == null then null else tonumber end),
           cancelled: ((.conclusion // "") == "CANCELLED"), k: (norm | kind)}]
        | map(select(.name as $n | $ignore | index($n) | not))
        # Newest Actions run per workflow, for superseding cancelled checks.
        | (map(select(.run != null)) | group_by(.wf) | map({key: .[0].wf, value: (map(.run) | max)}) | from_entries) as $newest_run
        | group_by([.type, .wf, .name])
        | map(if .[0].type == "StatusContext" then [sort_by(.at) | last]   # a status context is overwritten
              else
                # Same run: the newest job id is a rerun attempt and replaces the older ones.
                (map(select(.run != null)) | group_by(.run) | map(sort_by(.job // 0, .at) | last)) as $per_run
                | ($per_run | map(.run) | max) as $last_run
                # Across runs only a cancellation is superseded, by a newer run of the same check.
                | ($per_run | map(select((.cancelled and .run < $last_run) | not)))
                  + map(select(.run == null))   # no run identity: nothing proves a replacement
              end)
        | flatten
        # A cancelled matrix template ("job (${{ matrix.x }})") is replaced by a newer run of its workflow.
        | map(select((.cancelled and (.name | contains("${{")) and .run != null
                      and (($newest_run[.wf] // 0) > .run)) | not))) as $checks
    | ($checks | map(select(.k == "pass") | .name) | unique) as $pass
    | ($checks | map(select(.k == "pending") | .name) | unique) as $pend
    | ($checks | map(select(.k == "fail") | .name) | unique) as $fail
    | ($required - $ignore - $pass - $pend - $fail) as $missing
    # An explicit exclusion; the PR is still judged so a ready one can be reported.
    | ([.labels[].name] as $l
       | if (.number as $n | $holds | map(tonumber) | index($n)) or ($l | index($hold_label)) then "hold"
         elif $reviews[.number | tostring] != null then "review:" + $reviews[.number | tostring]
         elif ([$l[] | select(. as $x | $excludes | index($x))] | first) != null then
           "label:" + ([$l[] | select(. as $x | $excludes | index($x))] | first)
         elif $head_match != "" and ((.headRefName // "") | test($head_match) | not) then "branch"
         else null end) as $skip
    # Behind its base under strict protection: GitHub refuses the merge until the base is merged in.
    | ($strict == "yes" and ((.mergeStateStatus // "") | ascii_upcase) == "BEHIND") as $behind
    | (([ (if .mergeable == "CONFLICTING" then "conflict" else empty end),
            (if ($fail | length) > 0 then "fail:" + ($fail | join(",")) else empty end),
            (if ($missing | length) > 0 and ($pend | length) == 0 then "missing-required:" + ($missing | join(",")) else empty end),
            (if ($pass | length) < $min_pass and ($pend | length) == 0 then "few-checks=\($pass | length)" else empty end)
          ]) as $block
         | if ($block | length) > 0 then
             # Keep the other dimensions next to the blockers instead of hiding them.
             ["BLOCK", ($block + [(if ($pend | length) > 0 then "pending:" + ($pend | join(",")) else empty end),
                                   (if IN(.mergeable; "MERGEABLE", "CONFLICTING") then empty else "mergeable=" + .mergeable end),
                                   (if $behind then "behind" else empty end)]
                       | join(" "))]
           elif ($pend | length) > 0 or .mergeable != "MERGEABLE" then
             ["WAIT", ([(if ($pend | length) > 0 then "pending:" + ($pend | join(",")) else "mergeable=" + .mergeable end),
                        (if $behind then "behind" else empty end)] | join(" "))]
           elif $behind then ["BEHIND", "behind"]
           else ["READY", "-"] end) as $judged
    | (if .isDraft then ["SKIP", "draft", "-"]
       elif .isCrossRepository then ["SKIP", "fork", "-"]
       elif $skip != null then ["SKIP", $skip, ($judged[0] + (if $judged[0] == "BLOCK" then " " + $judged[1] else "" end))]
       else $judged + ["-"] end) as $v
    # Column 7 (internal): the verdict a SKIP row would have had without its exclusion, with the
    # reasons of a BLOCK (printed only with --judged).
    | [.number, $v[0], .headRefOid[0:9], .mergeable, ($pass | length), $v[1], $v[2]] | @tsv' <<<"$prs" | sort -n)
if [[ -n "$unread" ]]; then
  rows=$(awk -F'\t' -v OFS='\t' -v bad=" $unread" 'index(bad, " " $1 " ") {
      if ($2 == "SKIP") $7 = "-"; else { $2 = "BLOCK"; $6 = "checks=unknown" } } { print }' <<<"$rows")
fi

# Unresolved, current review threads per READY or BLOCK PR, in batched GraphQL calls; a PR with
# more than one page is followed page by page through its cursor. $tfile collects one JSON line per
# page, {number, threads}; a PR with a page that could not be read is in $tbad. orch_threads
# (_threads.sh) then says which threads count, the same for GraphQL and REST.
tnodes="id isResolved isOutdated starter: comments(first:1){nodes{${ORCH_COMMENT_FIELDS% body}}} latest: comments(last:1){totalCount nodes{${ORCH_COMMENT_FIELDS% body}}}"
tfile="" tbad=" "
thread_pages() { # NUMBERS...: the first page of each PR's threads, then the pages after it
  local q n out next
  # shellcheck disable=SC2016  # GraphQL variables, not shell expansions
  q='query($owner:String!,$name:String!){repository(owner:$owner,name:$name){ defaultBranchRef{name}'
  for n in "$@"; do
    q+=" p$n: pullRequest(number:$n){reviewThreads(first:100){pageInfo{hasNextPage endCursor} nodes{$tnodes}}}"
  done
  q+='}}'
  out=$(ghr api graphql -F owner="${repo%%/*}" -F name="${repo##*/}" -f query="$q" 2>>"$diag" </dev/null) || out='{}'
  n=$(jq -r '.data.repository.defaultBranchRef.name // ""' <<<"$out" 2>/dev/null) || n=""
  [[ -z "$n" ]] || default=$n
  while IFS=$'\t' read -r n next; do
    case "$next" in
      bad) note "PR $n: review threads not returned"; tbad+="$n " ;;
      -) ;;
      *) more_threads "$n" "${next#+}" ;;
    esac
  done < <(jq -r --args '(.data.repository // {}) as $r | $ARGS.positional[] as $n | $r["p" + $n].reviewThreads
      | [$n, (if (.nodes | type) != "array" then "bad" elif .pageInfo.hasNextPage then "+" + (.pageInfo.endCursor // "?") else "-" end)] | @tsv' \
    "$@" <<<"$out" 2>/dev/null || printf '%s\tbad\n' "$@")
  jq -c --args '(.data.repository // {}) as $r | $ARGS.positional[] as $n
    | {number: ($n | tonumber), threads: ($r["p" + $n].reviewThreads.nodes // empty)}' "$@" <<<"$out" >>"$tfile" 2>/dev/null || tbad+="$* "
}
more_threads() { # N CURSOR: the pages after CURSOR
  local n=$1 cursor=$2 page last=""
  while [[ -n "$cursor" ]]; do
    [[ "$cursor" != "?" && "$cursor" != "$last" ]] || { note "PR $n: thread page without a cursor"; tbad+="$n "; return; }
    last=$cursor
    # shellcheck disable=SC2016  # GraphQL variables, not shell expansions
    page=$(ghr api graphql -F owner="${repo%%/*}" -F name="${repo##*/}" -F pr="$n" -f cursor="$cursor" -f query='
      query($owner:String!,$name:String!,$pr:Int!,$cursor:String!){repository(owner:$owner,name:$name){
        pullRequest(number:$pr){reviewThreads(first:100,after:$cursor){pageInfo{hasNextPage endCursor}
        nodes{'"$tnodes"'}}}}}' 2>>"$diag" </dev/null |
      jq -ce --argjson n "$n" '.data.repository.pullRequest.reviewThreads | select((.nodes | type) == "array")
        | {number: $n, threads: .nodes, next: (if .pageInfo.hasNextPage then .pageInfo.endCursor // "?" else "" end)}' 2>/dev/null) ||
      { note "PR $n: review thread page after $cursor unreadable"; tbad+="$n "; return; }
    printf '%s\n' "$page" >>"$tfile"
    cursor=$(jq -r .next <<<"$page")
  done
}

# Bash 3.2 compatible (macOS): no associative arrays or mapfile.
tcounts="" ignored=""
if [[ "$threads" == yes ]]; then
  ready_nums=()
  while IFS= read -r n; do ready_nums+=("$n"); done < <(awk -F'\t' '$2 == "READY" || $2 == "BEHIND" || $2 == "BLOCK" || $7 == "READY" { print $1 }' <<<"$rows")
  tfile="$diag_dir/.threads-$$"
  [[ "$api" == rest ]] || trap 'rm -f "$tfile" "$tfile.in"' EXIT
  : >"$tfile"
  if [[ "$api" == rest ]]; then
    rest_each thread-nodes ${ready_nums[@]+"${ready_nums[@]}"}
    for n in ${ready_nums[@]+"${ready_nums[@]}"}; do
      if [[ -f "$restdir/thread-nodes-$n.bad" ]] ||
        ! jq -ce '{number, threads: (.reviewThreads.nodes | arrays)}' "$restdir/thread-nodes-$n.out" >>"$tfile" 2>/dev/null; then
        note "PR $n: review threads unreadable over REST: $(awk 'NR<=3' "$restdir/thread-nodes-$n.err" 2>/dev/null)"; tbad+="$n "
      fi
    done
  else
    for ((i = 0; i < ${#ready_nums[@]}; i += 50)); do thread_pages "${ready_nums[@]:i:50}"; done
  fi
  # own: the PR's author, whose branch is in this repository (forks are SKIP rows, never judged here).
  jq -sc --slurpfile prs <(printf '%s\n' "$prs") '
    ($prs[0] | map({key: (.number | tostring), value: (if .isCrossRepository then "" else .author.login // "" end)}) | from_entries) as $own
    | group_by(.number) | map({number: .[0].number, own: ($own[.[0].number | tostring] // ""), threads: (map(.threads) | add)})' "$tfile" >"$tfile.in"
  judged_threads=$(orch_threads "$repo" <"$tfile.in") || { judged_threads='[]'; tbad+="${ready_nums[*]-} "; note "review threads could not be judged"; }
  rm -f "$tfile" "$tfile.in"
  [[ "$api" == rest ]] || trap - EXIT
  ignored=$(orch_threads_ignored "$judged_threads")
  # Per PR: how many threads count and block, the newest answer (--answered-threads: a thread started by
  # someone else than the PR's author whose last counted comment is that author's reply; "-" none, "?"
  # one without a time), which travel-cycle.sh compares with the App's status, and how many don't count.
  # Only unclear ones left: "unclear", no number, so nobody starts a repair for them.
  tcounts=$(jq -r --arg bad "$tbad" --arg ans "$answered" "$ORCH_THREAD_JQ"'
    .[] | .own as $own | def answered: $ans == "yes" and $own != "" and (.strange | not) and .replied and (.lead | is($own) | not) and (.last | is($own));
    [.threads[] | select(.lead != null)] as $counted
    | [.number, (if (.number as $n | $bad | contains(" \($n) ")) or any(.threads[]; .unread or .unsure) then "unknown"
        else ($counted | map(select((answered or .doubt) | not)) | length) as $k | if $k == 0 and any($counted[]; .doubt) then "unclear" else $k end end),
       ([($counted[] | select(answered) | .last), (.threads[] | select($ans == "yes" and .answer != null and .asked) | .answer) | .createdAt // "?"] | if length == 0 then "-" elif any(.[]; . == "?" or . == "") then "?" else max end),
       ([.threads[] | select(.lead == null and (.unread | not))] | length)] | @tsv' <<<"$judged_threads")
  for n in $tbad; do tcounts="$n"$'\tunknown\t-\t0\n'"$tcounts"; done
  # Classic protection is read for conversations only when somebody's ignored thread could be in the way.
  if [[ "$conv" == no && "$protected" == yes && "$ignored" == *thread-ignored* ]]; then
    if out=$(ghr api "repos/$repo/branches/$base/protection" 2>/dev/null); then
      [[ "$(jq -r '.required_conversation_resolution.enabled == true' <<<"$out" 2>/dev/null)" != true ]] || conv=yes
    else ignored+=$'\n'"pr-ready: whether $base requires resolved conversations could not be read; if it does, GitHub refuses a merge past the ignored threads"; fi
  fi
fi

# A stacked base (--base other than the default branch, #410): when its own PR already merged or
# closed, or the branch is gone, whatever merges into it is stranded off the default branch. Run once
# per pass and only when a PR is judged against it; the default branch comes from the REST rows or
# the thread query above, else one read. An unreadable default or lookup BLOCKs: stacked-base=unknown.
stacked="" stacked_to="" stacked_note=""
if [[ -z "$default" && "$api" == rest ]]; then
  default=$(jq -r '[.[] | .baseDefaultBranch // empty][0] // ""' <<<"$prs" 2>/dev/null) || default=""
fi
# A held or excluded row that would be READY counts too: on a finished base it must not print
# ready-but-skipped (#511).
if awk -F'\t' '$2 ~ /^(READY|BEHIND|WAIT|BLOCK)$/ || ($2 == "SKIP" && $7 == "READY") { f = 1 } END { exit !f }' <<<"$rows"; then
  [[ -n "$default" ]] || default=$(orch_default_branch "$repo" 2>/dev/null) || default=""
  if [[ -z "$default" ]]; then
    stacked="stacked-base=unknown"; note "default branch of $repo unreadable: stacked base $base unchecked"
  elif [[ "$base" != "$default" ]]; then
    src=0
    stacked=$(orch_stacked_base_problem "$repo" "$base") || src=$?
    case "$src" in
      0) # "<token> [<target>]": the finished base PR's own base is where to retarget; unknown: the default
        stacked_to=$default
        if [[ "$stacked" == *" "* ]]; then stacked_to=${stacked#* }; stacked=${stacked%% *}
        else stacked_note=" (or the branch $base was merged into)"; fi
        stacked+=" base=$base" ;;
      1) stacked="" ;;
      *) stacked="stacked-base=unknown"; note "stacked base $base: its PRs or branch could not be read" ;;
    esac
  fi
fi

open=0 ready=0 behind=0 skipped_ready=0 skipped_by=""
out=""
# Each row gains its review-thread count (column 8, "unknown" when not read), its newest answer
# (column 9, "-" when none) and its count of ignored threads (column 10) in one awk pass, so the loop below starts no process per PR. Neither is
# ever empty: read collapses adjacent tabs, which would shift column 9 into 8. No rows stays empty.
rows=$(awk -F'\t' -v OFS='\t' 'FNR == NR { if ($1 != "" && !($1 in c)) { c[$1] = $2; a[$1] = ($3 == "" ? "-" : $3); g[$1] = $4 + 0 }; next }
  NF { print $0, (c[$1] == "" ? "unknown" : c[$1]), (a[$1] == "" ? "-" : a[$1]), g[$1] + 0 }' <(printf '%s\n' "$tcounts") <(printf '%s\n' "$rows"))
while IFS=$'\t' read -r num verdict head mergeable passed detail inner tcount tans tign; do
  [[ -n "$num" ]] || continue
  open=$((open + 1))
  if [[ "$inner" == READY ]]; then   # excluded, but would be READY: same thread and policy rules
    n=0
    [[ "$threads" == no ]] || n=$tcount
    [[ "$conv" == no || "$tign" == 0 ]] || n=conversations
    if [[ "$policy" == known && "${n:-unknown}" == 0 && -z "$stacked" ]]; then
      detail+=" ready-but-skipped"
      skipped_ready=$((skipped_ready + 1))
      reason=${detail%% *}; skipped_by+="${reason%%:*}"$'\n'
    fi
  fi
  was_wait=no; [[ "$verdict" != WAIT ]] || was_wait=yes   # WAIT rows are not in the thread query
  if [[ -n "$stacked" && "$verdict" =~ ^(READY|BEHIND|WAIT|BLOCK)$ ]]; then
    s=$stacked
    [[ "$s" == stacked-base=unknown ]] || s+=" retarget: gh pr edit $num --base $stacked_to$stacked_note"
    if [[ "$verdict" == READY ]]; then detail=$s; else detail="$s $detail"; fi
    verdict=BLOCK
  fi
  if [[ "$verdict" == READY || "$verdict" == BEHIND || "$verdict" == BLOCK ]]; then
    extra=""
    [[ "$policy" == known ]] || extra+=" policy=unknown"
    if [[ "$threads" == yes && "$was_wait" == no ]]; then
      n=${tcount:-unknown}
      [[ "$n" == 0 ]] || extra+=" threads=$n"
      [[ "$conv" == no || "$tign" == 0 ]] || extra+=" conversations=$tign"
    fi
    if [[ -n "$extra" ]]; then
      if [[ "$verdict" == READY ]]; then detail=${extra# }; else detail+=$extra; fi
      verdict=BLOCK
    fi
  fi
  [[ "$verdict" == READY ]] && ready=$((ready + 1))
  [[ "$verdict" != BEHIND ]] || behind=$((behind + 1))
  printf -v line '%s\t%s\t%s\t%s\t%s\t%s' "$num" "$verdict" "$head" "$mergeable" "$passed" "$detail"
  if [[ "$judged" == yes || "$answered" == yes ]]; then
    c7=-; [[ "$judged" == no || "$verdict" != SKIP || -z "$inner" ]] || c7=$inner
    # --answered-threads: the newest answering reply, on a row whose readiness counted it.
    if [[ "$answered" == yes && -n "$tans" && "$tans" != - ]]; then
      if [[ "$c7" == - ]]; then c7="answered:$tans"; else c7+=" answered:$tans"; fi
    fi
    line+=$'\t'$c7
  fi
  out+=$line$'\n'
done <<<"$rows"

summary="open=$open ready=$ready"
((behind == 0)) || summary+=" behind=$behind"
if ((skipped_ready)); then
  by=$(printf '%s' "$skipped_by" | sort | uniq -c | awk '{ printf "%s%s:%s", (NR > 1 ? "," : ""), $2, $1 }')
  summary+=" ready-but-skipped=$skipped_ready skipped-by=$by"
fi
if [[ "$delta" == yes ]]; then
  snaps="$(orch_state_dir "$repo")/snapshots"
  mkdir -p "$snaps"
  key=$(printf '%s\0' "$base" ${all_args[@]+"${all_args[@]}"} | git hash-object --stdin)
  snap="$snaps/pr-ready-${key:0:12}.tsv"
  [[ -f "$snap" ]] || : >"$snap"
  # Rows that are new or changed, then PRs that left the list.
  changes=$(awk -F'\t' 'FILENAME == ARGV[1] { old[$1] = $0; next }
    { seen[$1] = 1; if (old[$1] != $0) print }
    END { for (n in old) if (!(n in seen)) print n "\tGONE\t-\t-\t-\t-" }' "$snap" - <<<"${out%$'\n'}" | sort -n)
  printf '%s' "$out" >"$snap.tmp" && mv "$snap.tmp" "$snap"
  if [[ -n "$changes" ]]; then
    printf '%s\n' "$changes"
    summary+=" changed=$(wc -l <<<"$changes" | tr -d ' ')"
  else
    echo "no-change"
    summary+=" changed=0"
  fi
else
  printf '%s' "$out"
fi
[[ "$truncated" == no ]] || summary+=" truncated=yes"
[[ "$list_limit" == "${limits[0]}" ]] || summary+=" page=$list_limit"
[[ -z "$extra_bad" ]] || summary+=" extra-unreadable=$extra_bad"
[[ "$policy" == known ]] || summary+=" policy=unknown"
[[ "$api" != rest ]] || summary+=" api=rest"
if [[ -s "$diag" ]]; then summary+=" diagnostics=$diag"; elif [[ -e "$diag" ]]; then rm -f "$diag"; fi
[[ -z "$ignored" ]] || printf '%s\n' "$ignored" >&2
echo "$summary" >&2
