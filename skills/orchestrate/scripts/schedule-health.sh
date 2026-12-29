#!/usr/bin/env bash
# Which scheduled workflows of a repository are red? main-health.sh reads push runs only, so a nightly
# that fails stops nothing and nobody hears of it. Read-only; every read goes through gh-read.sh.
#
# Usage: schedule-health.sh [--repo OWNER/REPO] [--branch B]
# Reads the active workflows, then the newest 10 scheduled runs of each on the default branch (one call per
# workflow: in one list, a sweep every 10 minutes would push a weekly run out). Cancelled and skipped runs count
# for nothing. A workflow is red when its newest scheduled run failed, unless
#   - the run before it was less than 6 hours older (it runs often, the next one comes soon): then its last 3 must
#     have failed;
#   - that newest run is over 35 days old: its schedule is gone;
#   - it is being re-run.
# Output: per red workflow, oldest failure first, a tab-separated line
#   red  <run id>  <conclusion>  <created at>  <workflow file>  <workflow name>
# The name is the workflow's: a run's own can differ each time (`run-name:`), and two workflows can share one.
# then one line: "schedules green checked=<n>" | "schedules red checked=<n> red=<n>" | "unknown <reason>"
# Exit: 0 green | 1 red | 2 unknown (a list could not be read: no line says "red" then) or usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

repo="" branch=""
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --branch) branch=$2; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "schedule-health.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
repo=$(orch_repo "$repo") || { echo "unknown no repository"; exit 2; }
[[ -n "$branch" ]] || branch=$(orch_default_branch "$repo") || { echo "unknown the default branch is unreadable"; exit 2; }
branch=$(jq -rn --arg b "$branch" '$b | @uri')
now=$(orch_now)

read_json() { orch_run gh-read.sh --json -- api "$1" 2>/dev/null; }
list=$(read_json "repos/$repo/actions/workflows?per_page=100" |
  jq -r '.workflows | if type == "array" then .[] else error("no list") end | select(.state == "active" and ((.path // "") | startswith(".github/"))) | "\(.id)\t\(.path | split("/") | last)\t\((.name // "") | gsub("[[:cntrl:]]+"; " ") | .[:80])"' 2>/dev/null) ||
  { echo "unknown the workflow list is unreadable"; exit 2; }
checked=0 red=""
while IFS=$'\t' read -r id file name; do
  [[ -n "$id" ]] || continue
  row=$(read_json "repos/$repo/actions/workflows/$id/runs?event=schedule&branch=$branch&per_page=10" | jq -r --argjson now "$now" --arg file "$file" --arg name "$name" '
    def bad: IN("success", "neutral") | not;
    .workflow_runs | arrays | sort_by(.created_at) | reverse as $all
    | [$all[] | select(.status == "completed" and (.conclusion | IN("cancelled", "skipped") | not)) | . + {at: (.created_at | fromdateiso8601)}] as $runs
    | if ($runs | length) == 0 then "none"
      elif ($runs[0].conclusion | bad | not) or $now - $runs[0].at > 35 * 86400
        or any($all[]; .status != "completed" and (.run_attempt // 1) > 1 and .created_at >= $runs[0].created_at)
        or (($runs | length) > 1 and $runs[0].at - $runs[1].at < 6 * 3600 and (($runs | length) < 3 or any($runs[:3][]; .conclusion | bad | not)))
      then "green"
      else ["red", $runs[0].id, $runs[0].conclusion, $runs[0].created_at, $file, $name] | map(tostring) | join("\t") end' 2>/dev/null) ||
    row=""
  case "$row" in
    none) ;;
    green) checked=$((checked + 1)) ;;
    red*) checked=$((checked + 1)); red+=$row$'\n' ;;
    *) echo "unknown the scheduled runs of workflow $id are unreadable"; exit 2 ;;
  esac
done <<<"$list"
[[ -n "$red" ]] || { echo "schedules green checked=$checked"; exit 0; }
sort -t $'\t' -k4,4 <<<"${red%$'\n'}"
echo "schedules red checked=$checked red=$(grep -c . <<<"$red")"
exit 1
