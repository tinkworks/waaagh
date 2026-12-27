#!/usr/bin/env bash
# Splits the suites over CI jobs, balanced by measured seconds (#112, tinkworks/rust-build#325).
# Used by test.yml (the self-test shards) and coverage.yml (the bashcov shards).
#
# Usage: dev/shard.sh deal N [--timings FILE]... [SUITE.bats...]
#        dev/shard.sh plan TARGET [--max N] [--timings FILE]... [SUITE.bats...]
#        dev/shard.sh merge [--last FILE] BASE.tsv [NEW.tsv...]
#        dev/shard.sh missing TIMINGS.tsv...
#        dev/shard.sh newest N DIR
#   deal   one line per suite, "K<TAB>seconds<TAB>suite" (suite repo-relative), dealt heaviest
#          first to the lightest of N shards (ties: by name, then the lower shard), as dev/coverage.sh
#          --shard has always done. Every suite lands in exactly one shard, a new one included.
#   plan   JSON for a workflow matrix: {"include":[{"shard":K,"suites":"a.bats b.bats"},...]}, with
#          as many shards as the suites' total seconds need for TARGET seconds each (at least 1, at
#          most --max, default 32), and the line "shards=N" on stderr. Run it once, in a job of its
#          own, and hand each shard its suites: shards that each dealt for themselves from a file
#          that changed between their starts could skip or repeat a suite.
#   merge  BASE.tsv with the rows of each NEW.tsv laid over it (a later file wins), for the suites
#          that still exist, sorted by name: how a run refreshes the timings it saves for the next.
#          --last FILE: what the run before saved. Its rows win over BASE's, and a suite in both FILE
#          and a NEW.tsv gets the mean of the two. Run after run that is a moving average, as steady as
#          the mean of the last three: one run's seconds vary by about 25% between runners (#796).
#   missing  the suites with no row in any of the files, one per line; exit 1 when there is one. A
#          run's last step: a shard that did not run, or whose suite failed, leaves its suites without a
#          row, so a skipped suite is never counted as run.
#   newest   the timings file of each shard 1 to N, one path per line, from the artifacts a run's jobs
#          uploaded, DIR/timings-K-ATTEMPT/timings-K.tsv: the one of its highest attempt, since a re-run
#          of the failed shards leaves the others with an older attempt's file (#916). A shard with no
#          file is named on stderr; exit 1 when there is one.
#   SUITE  the suites to deal (a path, or a name in skills/orchestrate/scripts/); default: all of them.
#   --timings FILE  suite<TAB>seconds rows (# comments and blank lines allowed); the first file with
#          a row for a suite wins. A suite with no row weighs the mean of the rows of the suites
#          that exist (its @test count when there are none): a count is not seconds (#796).
# Exit: 0 | 1 missing, newest: something has no row or no file | 2 usage, or a missing file
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
sdir=skills/orchestrate/scripts

usage() { awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; }
die() { echo "dev/shard.sh: $*" >&2; exit 2; }

# suites_of NAME...: repo-relative paths, from names or paths; every suite when none is named.
suites_of() {
  local s
  if (($#)); then
    for s in "$@"; do
      if [[ -f "$s" ]]; then s=$(cd "$(dirname "$s")" && pwd)/${s##*/}; s=${s#"$root"/}
      elif [[ -f "$root/$sdir/$s" ]]; then s=$sdir/$s
      else die "no such suite: $s"; fi
      echo "$s"
    done
  else
    for s in "$root/$sdir"/*.bats; do [[ ! -f "$s" ]] || echo "${s#"$root"/}"; done
  fi
}

# weighed TIMINGS... < suites: "seconds<TAB>suite" per suite.
weighed() {
  local s rows=""
  # The first row of each suite that still exists.
  (($# == 0)) || rows=$(exist=$(suites_of | sed 's|.*/||') awk -F'\t' '
    BEGIN { n = split(ENVIRON["exist"], e, "\n"); for (i = 1; i <= n; i++) keep[e[i]] = 1 }
    /^[[:space:]]*(#|$)/ { next }
    ($1 in keep) && $2 ~ /^[0-9]+(\.[0-9]+)?$/ { print $1 "\t" $2; delete keep[$1] }' "$@")
  if [[ -z "$rows" ]]; then
    while IFS= read -r s; do printf '%s\t%s\n' "$(grep -c '^@test ' "$root/$s" || true)" "$s"; done
    return 0
  fi
  # In the environment: macOS's awk refuses a newline in a -v value (#882).
  rows=$rows LC_ALL=C awk '
    BEGIN {
      n = split(ENVIRON["rows"], r, "\n")
      for (i = 1; i <= n; i++) { split(r[i], f, "\t"); w[f[1]] = f[2]; sum += f[2] }
      mean = sprintf("%.1f", sum / n)
    }
    { b = $0; sub(/.*\//, "", b); print ((b in w) ? w[b] : mean) "\t" $0 }'
}

# deal N: "K<TAB>seconds<TAB>suite" from "seconds<TAB>suite" on stdin.
deal() {
  sort -t $'\t' -k1,1gr -k2,2 | awk -F'\t' -v n="$1" '
    { b = 1; for (i = 2; i <= n; i++) if (load[i] < load[b]) b = i
      load[b] += $1; print b "\t" $1 "\t" $2 }'
}

mode=${1:-}
case "$mode" in
  deal | plan) shift ;;
  merge)
    shift
    last=""
    if [[ "${1:-}" == --last ]]; then
      last=${2:-}
      [[ -f "$last" ]] || die "--last needs an existing file"
      shift 2
    fi
    (($# >= 1)) || die "merge needs BASE.tsv"
    for f in "$@"; do [[ -f "$f" ]] || die "no such file: $f"; done
    base=$1; shift
    exist=$(suites_of | sed 's|.*/||')
    # In the environment: macOS's awk refuses a newline in a -v value (#882). kind=... before a file
    # sets it for that file.
    exist=$exist LC_ALL=C awk -F'\t' '
      BEGIN { n = split(ENVIRON["exist"], e, "\n"); for (i = 1; i <= n; i++) keep[e[i]] = 1 }
      /^[[:space:]]*(#|$)/ { next }
      $2 ~ /^[0-9]+(\.[0-9]+)?$/ { w[$1] = $2; if (kind == "last") old[$1] = $2; if (kind == "new") new[$1] = $2 }
      END {
        for (s in w) if (s in keep) {
          if ((s in old) && (s in new)) { m = sprintf("%.1f", (old[s] + new[s]) / 2); sub(/\.0$/, "", m); w[s] = m }
          print s "\t" w[s]
        }
      }' kind=base "$base" ${last:+kind=last "$last"} kind=new "$@" | sort
    exit 0 ;;
  missing)
    shift
    for f in "$@"; do [[ -f "$f" ]] || die "no such file: $f"; done
    gone=$(suites_of | sed 's|.*/||' | { if (($#)); then grep -vxF -f <(awk -F'\t' '/^[[:space:]]*(#|$)/ { next } { print $1 }' "$@") || true; else cat; fi; })
    [[ -z "$gone" ]] || { echo "$gone"; exit 1; }
    exit 0 ;;
  newest)
    [[ $# -eq 3 && "$2" =~ ^[1-9][0-9]*$ ]] || die "newest needs a positive number and a directory"
    [[ -d "$3" ]] || die "no such directory: $3"
    rc=0
    for ((k = 1; k <= $2; k++)); do
      best=0 file=""
      for f in "$3/timings-$k"-*/"timings-$k.tsv"; do
        a=${f%/*}; a=${a##*-}
        [[ -f "$f" && "$a" =~ ^[1-9][0-9]*$ ]] || continue
        if ((a > best)); then best=$a file=$f; fi
      done
      if [[ -n "$file" ]]; then echo "$file"; else echo "shard $k has no timings file" >&2; rc=1; fi
    done
    exit "$rc" ;;
  -h | --help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

arg=${1:-}
[[ "$arg" =~ ^[1-9][0-9]*$ ]] || die "$mode needs a positive number"
shift
max=32 timings=() names=()
while (($#)); do
  case "$1" in
    --timings) [[ -f "${2:-}" ]] || die "--timings needs an existing file"; timings+=("$2"); shift 2 ;;
    --max) [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || die "--max needs a positive number"; max=$2; shift 2 ;;
    -*) die "unknown argument: $1" ;;
    *) names+=("$1"); shift ;;
  esac
done
list=$(suites_of ${names[@]+"${names[@]}"} | weighed ${timings[@]+"${timings[@]}"})

if [[ "$mode" == deal ]]; then
  deal "$arg" <<<"$list"
  exit 0
fi

# plan: the shard count from the total, then each shard's suites.
n=$(awk -F'\t' -v t="$arg" -v max="$max" '
  { s += $1 }
  END { n = int(s / t); if (n * t < s) n++; if (n < 1) n = 1; if (n > max) n = max; print n }' <<<"$list")
deal "$n" <<<"$list" | jq -Rn --argjson n "$n" '
  [inputs | split("\t") | {shard: (.[0] | tonumber), suite: (.[2] | split("/") | last)}]
  | group_by(.shard) | map({shard: .[0].shard, suites: (map(.suite) | sort | join(" "))})
  | {include: .}' -c
echo "shards=$n" >&2
