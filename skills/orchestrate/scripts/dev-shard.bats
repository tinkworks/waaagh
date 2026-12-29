#!/usr/bin/env bats
# dev/shard.sh (#112): the dealer behind test.yml's self-test shards and coverage.yml's bashcov
# shards. A copy runs in a repo root of its own, over small synthetic suites and timings.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  R="$BATS_TEST_TMPDIR/root"
  SH="$R/dev/shard.sh"
  mkdir -p "$R/dev" "$R/skills/orchestrate/scripts"
  cp "$ROOT/dev/shard.sh" "$SH"
  # a10 b7 c5 d4 have a row; e has none and weighs their mean, 6.5 (gone's row counts for nothing).
  for s in a b c d; do printf '@test "x" { :; }\n' >"$R/skills/orchestrate/scripts/$s.bats"; done
  printf '@test "1" { :; }\n@test "2" { :; }\n@test "3" { :; }\n' >"$R/skills/orchestrate/scripts/e.bats"
  printf '# suite\tseconds\na.bats\t10\nb.bats\t7\nc.bats\t5\nd.bats\t4\ngone.bats\t99\n' >"$BATS_TEST_TMPDIR/t.tsv"
  cd "$BATS_TEST_TMPDIR"
}

# of K: the suites dealt to shard K, sorted, on one line.
of() { awk -F'\t' -v k="$1" '$1 == k { sub(".*/", "", $3); print $3 }' <<<"$output" | sort | tr '\n' ' '; }

@test "deal gives the heaviest suite to the lightest shard, as dev/coverage.sh --shard always has" {
  # a->1 (10), b->2 (7), e->2 (13.5), c->1 (15), d->2 (17.5).
  run "$SH" deal 2 --timings t.tsv
  [ "$status" -eq 0 ]
  [ "$(of 1)" = "a.bats c.bats " ]
  [ "$(of 2)" = "b.bats d.bats e.bats " ]
  [ "$(awk -F'\t' '$1 == 1 { s += $2 } END { print s }' <<<"$output")" = 15 ]
}

@test "deal: every suite lands in exactly one shard, the same way each time, for any shard count" {
  for n in 1 2 3 5 9; do
    run "$SH" deal "$n" --timings t.tsv
    [ "$status" -eq 0 ]
    first=$output
    [ "$(cut -f3 <<<"$output" | sort | sed 's|.*/||' | tr '\n' ' ')" = "a.bats b.bats c.bats d.bats e.bats " ]
    [ "$(awk -F'\t' '$1 < 1 || $1 > n { bad = 1 } END { print bad + 0 }' n="$n" <<<"$output")" = 0 ]
    run "$SH" deal "$n" --timings t.tsv
    [ "$output" = "$first" ]
  done
}

@test "deal: the first timings file with a row wins; a suite with none weighs the mean row (#796)" {
  printf 'a.bats\t1\n' >fresh.tsv
  run "$SH" deal 1 --timings fresh.tsv --timings t.tsv
  [ "$status" -eq 0 ]
  [ "$(awk -F'\t' '$3 ~ /a.bats/ { print $2 }' <<<"$output")" = 1 ]
  [ "$(awk -F'\t' '$3 ~ /b.bats/ { print $2 }' <<<"$output")" = 7 ]
  [ "$(awk -F'\t' '$3 ~ /e.bats/ { print $2 }' <<<"$output")" = 4.2 ]   # (1 + 7 + 5 + 4) / 4
  # Also when only some suites are dealt: the mean is of every row. No row at all: the @test count.
  run "$SH" deal 1 --timings t.tsv e.bats
  [ "$(cut -f2 <<<"$output")" = 6.5 ]
  printf '# none\n' >empty.tsv
  run "$SH" deal 1 --timings empty.tsv
  [ "$(awk -F'\t' '$3 ~ /e.bats/ { print $2 }' <<<"$output")" = 3 ]
  run "$SH" deal 1
  [ "$(awk -F'\t' '$3 ~ /a.bats/ { print $2 }' <<<"$output")" = 1 ]
}

@test "deal takes the suites it is named, by path or by name" {
  run "$SH" deal 2 --timings t.tsv a.bats "$R/skills/orchestrate/scripts/b.bats"
  [ "$status" -eq 0 ]
  [ "$(cut -f3 <<<"$output" | sed 's|.*/||' | sort | tr '\n' ' ')" = "a.bats b.bats " ]
  run "$SH" deal 2 nope.bats
  [ "$status" -eq 2 ]
  [[ "$output" == *"no such suite: nope.bats"* ]]
}

@test "plan: a matrix of as many shards as the seconds need for the target, each with its suites" {
  # 26 s and e's 6.5: 32.5 s at 11 s each is 3 shards.
  run "$SH" plan 11 --timings t.tsv
  [ "$status" -eq 0 ]
  matrix=$(grep '^{' <<<"$output")
  [[ "$output" == *"shards=3"* ]]
  [ "$(jq -c '.include | map(.shard)' <<<"$matrix")" = "[1,2,3]" ]
  # Every suite once.
  [ "$(jq -r '.include[].suites' <<<"$matrix" | tr ' ' '\n' | sort | tr '\n' ' ')" = "a.bats b.bats c.bats d.bats e.bats " ]
  # A target above the total: one shard. --max caps the count.
  run "$SH" plan 1000 --timings t.tsv
  [[ "$output" == *"shards=1"* ]]
  run "$SH" plan 1 --max 2 --timings t.tsv
  [[ "$output" == *"shards=2"* ]]
  [ "$(grep '^{' <<<"$output" | jq '.include | length')" = 2 ]
}

@test "plan hands each shard the same suites deal gives it" {
  run "$SH" plan 11 --timings t.tsv
  matrix=$(grep '^{' <<<"$output")
  run "$SH" deal 3 --timings t.tsv
  for k in 1 2 3; do
    [ "$(jq -r --argjson k "$k" '.include[] | select(.shard == $k) | .suites' <<<"$matrix" | tr ' ' '\n' | sort | tr '\n' ' ')" = "$(of "$k")" ]
  done
}

@test "merge lays new rows over the base, drops suites that are gone and sorts by name" {
  printf 'b.bats\t70\nz.bats\t5\n' >new.tsv
  run "$SH" merge t.tsv new.tsv
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'a.bats\t10\nb.bats\t70\nc.bats\t5\nd.bats\t4')" ]
  run "$SH" merge nope.tsv
  [ "$status" -eq 2 ]
}

@test "merge --last averages a suite's new seconds with the last run's (#796)" {
  printf 'a.bats\t20\nb.bats\t8\ngone.bats\t9\n' >last.tsv
  printf 'b.bats\t13\n' >new1.tsv
  printf 'c.bats\t6\nd.bats\t4\n' >new2.tsv
  printf 'a.bats\t10\nb.bats\t7\nc.bats\t5\ne.bats\t2\n' >base.tsv
  # a: only the last run's. b: the mean of 8 and 13. c, d: new, with no last row. e: only the base's.
  run "$SH" merge --last last.tsv base.tsv new1.tsv new2.tsv
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'a.bats\t20\nb.bats\t10.5\nc.bats\t6\nd.bats\t4\ne.bats\t2')" ]
  # A saved mean is read back, and a suite whose cost really changed gets there in a few runs.
  printf 'b.bats\t10.5\n' >last.tsv
  printf 'b.bats\t40\n' >new1.tsv
  for _ in 1 2 3 4 5; do "$SH" merge --last last.tsv base.tsv new1.tsv >next.tsv; mv next.tsv last.tsv; done
  awk -F'\t' '$1 == "b.bats" { exit !($2 > 38 && $2 < 40) }' last.tsv
}

@test "missing names the suites with no row and fails; none missing is quiet and passes" {
  run "$SH" missing t.tsv
  [ "$status" -eq 1 ]
  [ "$output" = "e.bats" ]
  printf 'e.bats\t1\n' >e.tsv
  run "$SH" missing t.tsv e.tsv
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # No file at all: every suite is missing.
  run "$SH" missing
  [ "$status" -eq 1 ]
  [ "$(wc -l <<<"$output" | tr -d ' ')" = 5 ]
}

# artifact K ATTEMPT ROW...: what shard K's job uploaded in that attempt, as `scripts` downloads it.
artifact() { local d="dl/timings-$1-$2" f="timings-$1.tsv"; mkdir -p "$d"; shift 2; printf '%s\n' "$@" >"$d/$f"; }

@test "newest: each shard's file is its highest attempt's, and a shard not run again keeps its own (#916)" {
  artifact 1 1 "a.bats 1"
  artifact 2 1 "b.bats 1"
  artifact 2 2 "b.bats 2"
  artifact 3 9 "c.bats 9"
  artifact 3 10 "c.bats 10"
  artifact 10 3 "d.bats 3" # not shard 1's, and above N: from an attempt that dealt more shards
  run "$SH" newest 3 dl
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' dl/timings-1-1/timings-1.tsv dl/timings-2-2/timings-2.tsv dl/timings-3-10/timings-3.tsv)" ]
}

@test "newest names a shard with no file in any attempt and fails (#916)" {
  artifact 1 1 "a.bats 1"
  artifact 1 2 "a.bats 1"
  artifact 3 1 "c.bats 1"
  run "$SH" newest 3 dl
  [ "$status" -eq 1 ]
  [[ "$output" == *"shard 2 has no timings file"* ]]
}

@test "usage errors exit 2" {
  for bad in "" nope "deal" "deal 0" "deal x" "plan" "deal 2 --timings" "deal 2 --timings nope.tsv" "deal 2 --bogus" "plan 5 --max 0" "merge" "merge --last" "merge --last nope.tsv t.tsv" "merge --last t.tsv" "newest" "newest 2" "newest 0 ." "newest x ." "newest 2 nope"; do
    # shellcheck disable=SC2086 # the words are the point
    run "$SH" $bad
    [ "$status" -eq 2 ] || { echo "accepted: '$bad' ($status)"; false; }
  done
}

@test "the repository's timings files are well formed and name only suites that exist" {
  for f in "$ROOT/dev/test-timings.tsv" "$ROOT/dev/coverage-weights.tsv"; do
    [ -f "$f" ]
    bad=$(awk -F'\t' '/^[[:space:]]*(#|$)/ { next } NF != 2 || $1 !~ /\.bats$/ || $2 !~ /^[0-9]+(\.[0-9]+)?$/ { print }' "$f")
    [ -z "$bad" ] || { echo "$f: $bad"; false; }
    stale=$(awk -F'\t' '/^[[:space:]]*(#|$)/ { next } { print $1 }' "$f" | while read -r s; do [ -f "$SCRIPTS/$s" ] || echo "$s"; done)
    [ -z "$stale" ] || { echo "$f names suites that are gone: $stale"; false; }
  done
}

@test "the committed timings deal into shards that differ by less than the biggest suite, for 12 and for 16 shards" {
  for n in 12 16; do
    run "$ROOT/dev/shard.sh" deal "$n" --timings "$ROOT/dev/test-timings.tsv"
    [ "$status" -eq 0 ]
    # Heaviest-first dealing leaves the lightest and heaviest shard less than the last (smallest) suite
    # dealt apart, unless one suite is bigger than a shard's share: then that shard is that suite's.
    spread=$(awk -F'\t' '{ l[$1] += $2; if ($2 > big) big = $2 }
      END { lo = hi = l[1]; for (k in l) { if (l[k] < lo) lo = l[k]; if (l[k] > hi) hi = l[k] }
            print (hi - lo <= big ? "ok" : "uneven " lo " " hi " " big) }' <<<"$output")
    [ "$spread" = ok ] || { echo "$n shards: $spread"; false; }
  done
}
