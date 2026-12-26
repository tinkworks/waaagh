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
  [[ "$s" == *"name: timings-\${{ matrix.shard }}"* ]]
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
  [[ "$s" == *'[ "${#rows[@]}" != "$SHARDS" ]'* ]]
  [[ "$s" == *"if: \${{ github.event_name == 'push' && needs.plan.outputs.scripts != 'false' }}"* ]]
  # Saved after the checks above (a failed step ends the job before it).
  save=$(grep -n 'name: Save the timings for the next run' "$WF" | cut -d: -f1)
  rows=$(grep -n 'name: Every suite has a passing row' "$WF" | cut -d: -f1)
  [ "$save" -gt "$rows" ]
  # No pull request writes a cache a later run reads.
  [ "$(grep -c "actions/cache/save" "$WF")" -eq 1 ]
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
