#!/usr/bin/env bats
# .github/workflows/test.yml (#112): the self-test runs in shards, each its own job on its own runner,
# dealt once by a plan job from the measured seconds of the last run on main; the `scripts` job, the
# check branch protection requires, passes only when every job passed and every suite has a passing row.

setup() {
  load test_helper
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
  WF="$ROOT/.github/workflows/test.yml"
  Y=$(cat "$WF")
}

# job NAME: the lines of one top-level job.
job() { awk -v j="  $1:" '$0 == j { f = 1; next } f && /^  [a-z]/ { exit } f' "$WF"; }

@test "test.yml has a plan, the self-test shards, the checks and the required scripts job" {
  for j in plan selftest checks scripts; do [ -n "$(job "$j")" ] || { echo "no job $j"; false; }; done
  [[ "$(job scripts)" == *"needs: [plan, selftest, checks]"* ]]
  [[ "$(job selftest)" == *"needs: plan"* ]]
  [[ "$(job selftest)" == *'matrix: ${{ fromJSON(needs.plan.outputs.matrix) }}'* ]]
  [[ "$(job selftest)" == *"fail-fast: false"* ]]
}

@test "the plan deals once, by measured seconds: the last run's, else the committed file" {
  p=$(job plan)
  [[ "$p" == *"dev/shard.sh plan "* ]]
  [[ "$p" == *"--timings dev/test-timings.tsv"* ]]
  [[ "$p" == *"restore-keys: test-timings-"* ]]
  [[ "$p" == *"scripts/ci/changes.sh"* ]]
  [ -f "$ROOT/dev/test-timings.tsv" ]
}

@test "a shard runs the suites it was dealt, with bashcov's SHELLOPTS, and hands its timings back" {
  s=$(job selftest)
  [[ "$s" == *'run: dev/test.sh -j "$(nproc)" --bashcov-shellopts --timings "$RUNNER_TEMP/timings-${{ matrix.shard }}.tsv" ${{ matrix.suites }}'* ]]
  [[ "$s" == *"name: timings-\${{ matrix.shard }}-\${{ github.run_attempt }}"* ]]
  # One test run line in the file: spectra-contract.bats finds bash 3.2's build before it.
  [ "$(grep -c 'run: dev/test.sh' "$WF")" -eq 1 ]
}

@test "a pull request that needs no suites skips the shards and the checks and still passes scripts" {
  [[ "$(job selftest)" == *"if: \${{ needs.plan.outputs.scripts != 'false' }}"* ]]
  [[ "$(job checks)" == *"if: \${{ needs.plan.outputs.scripts != 'false' }}"* ]]
  s=$(job scripts)
  [[ "$s" == *"if: \${{ !cancelled() }}"* ]]
  [[ "$s" == *'if [ "$SELFTEST" != skipped ] || [ "$CHECKS" != skipped ]'* ]]
}

@test "scripts fails on a suite with no passing row, and only main saves the timings" {
  s=$(job scripts)
  [[ "$s" == *'dev/shard.sh missing "${rows[@]}"'* ]]
  [[ "$s" == *'dev/shard.sh newest "$SHARDS" timings'* ]]
  [[ "$s" == *"if: \${{ github.event_name == 'push' && needs.plan.outputs.scripts != 'false' }}"* ]]
  # Saved after the checks above (a failed step ends the job before it).
  save=$(grep -n 'name: Save the timings for the next run' "$WF" | cut -d: -f1)
  rows=$(grep -n 'name: Every suite has a passing row' "$WF" | cut -d: -f1)
  [ "$save" -gt "$rows" ]
  # No pull request writes a cache a later run reads.
  [ "$(grep -c "actions/cache/save" "$WF")" -eq 1 ]
}

# step NAME: the script of one step's `run: |` block.
step() {
  awk -v n="      - name: $1" '
    $0 == n { f = 1; next }
    f && /^      [-#]/ { exit }
    r { sub(/^          /, ""); print }
    f && /^        run: \|$/ { r = 1 }' "$WF"
}

@test "after a re-run of a failed shard, scripts reads its new timings and the other shards' old ones (#916)" {
  R="$BATS_TEST_TMPDIR/root"
  mkdir -p "$R/dev" "$R/skills/orchestrate/scripts" "$BATS_TEST_TMPDIR/tmp"
  cp "$ROOT/dev/shard.sh" "$R/dev/"
  for s in a b c; do printf '@test "x" { :; }\n' >"$R/skills/orchestrate/scripts/$s.bats"; done
  printf 'a.bats\t1\n' >"$R/dev/test-timings.tsv"
  cd "$R"
  export SHARDS=2 RUNNER_TEMP="$BATS_TEST_TMPDIR/tmp" GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary.md"
  step "Every suite has a passing row" >"$BATS_TEST_TMPDIR/rows.sh"
  step "Merge the timings" >"$BATS_TEST_TMPDIR/merge.sh"
  [ -s "$BATS_TEST_TMPDIR/rows.sh" ] && [ -s "$BATS_TEST_TMPDIR/merge.sh" ]
  # Attempt 1: b.bats failed in shard 2, so it has no row.
  mkdir -p timings/timings-1-1 timings/timings-2-1
  printf 'a.bats\t10\n' >timings/timings-1-1/timings-1.tsv
  printf 'c.bats\t5\n' >timings/timings-2-1/timings-2.tsv
  run bash -eo pipefail "$BATS_TEST_TMPDIR/rows.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"b.bats"*"the suites above have no passing row"* ]]
  # Attempt 2 runs shard 2 only, and it passes.
  mkdir -p timings/timings-2-2
  printf 'b.bats\t7\nc.bats\t6\n' >timings/timings-2-2/timings-2.tsv
  run bash -eo pipefail "$BATS_TEST_TMPDIR/rows.sh"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run bash -eo pipefail "$BATS_TEST_TMPDIR/merge.sh"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(cat "$RUNNER_TEMP/timings.tsv")" = "$(printf 'a.bats\t10\nb.bats\t7\nc.bats\t6')" ]
  # One row per shard in the summary, the new attempt's for shard 2.
  [ "$(grep -c '^| [0-9]' "$GITHUB_STEP_SUMMARY")" -eq 2 ]
  grep -qxF '| 2 | 2 | 13 |' "$GITHUB_STEP_SUMMARY"
  # A shard that wrote no timings in any attempt still fails it.
  rm -r timings/timings-1-1
  run bash -eo pipefail "$BATS_TEST_TMPDIR/rows.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"shard 1 has no timings file"*"a shard wrote no timings"* ]]
}

@test "both workflows average the new timings with the last ones main saved (#796)" {
  for w in "test:scripts:dev/test-timings.tsv" "coverage:coverage:dev/coverage-weights.tsv"; do
    IFS=: read -r y j base <<<"$w"
    WF="$ROOT/.github/workflows/$y.yml"
    b=$(job "$j")
    [[ "$b" == *"restore-keys: $y-timings-"*'last=(--last "$RUNNER_TEMP/last.tsv")'*'dev/shard.sh merge "${last[@]}" '"$base"*"key: $y-timings-\${{ github.run_id }}"* ]] || { echo "$y.yml"; false; }
  done
}

@test "every shard job has a timeout, and no job but the plan decides the split" {
  [ "$(grep -c 'timeout-minutes:' "$WF")" -ge 4 ]
  [ "$(grep -c 'dev/shard.sh plan' "$WF")" -eq 1 ]
}
