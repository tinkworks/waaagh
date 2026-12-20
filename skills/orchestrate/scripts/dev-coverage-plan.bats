#!/usr/bin/env bats
# dev/coverage-plan.sh (#112): how coverage.yml splits every suite into shards. A run is never
# partial: a change can lower a script it calls, and only a whole run judges that script.
# Copies of the scripts run in a git repo of their own.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  R="$BATS_TEST_TMPDIR/root"
  S="$R/skills/orchestrate/scripts"
  mkdir -p "$R/dev" "$S"
  for f in coverage-plan.sh shard.sh; do cp "$ROOT/dev/$f" "$R/dev/$f"; done
  for n in a b c d; do printf '@test "%s" { true; }\n' "$n" >"$S/$n.bats"; done
  printf 'a.bats\t1\nb.bats\t1\nc.bats\t1\nd.bats\t1\n' >"$R/dev/w.tsv"
  unset GITHUB_OUTPUT
  cd "$R"
}

suites() { jq -r '.include[].suites' <<<"$1" | tr ' ' '\n' | sort | tr '\n' ' '; }

@test "every suite is planned, in as many shards as the seconds need" {
  run dev/coverage-plan.sh --timings dev/w.tsv --target 2
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  m=$(sed -n 's/^matrix=//p' <<<"$output")
  [ "$(jq '.include | length' <<<"$m")" = 2 ]
  [ "$(suites "$m")" = "a.bats b.bats c.bats d.bats " ]
}

# The case a partial run misses: a.sh stops calling helper.sh's deep path, so helper.sh drops below
# its floor while only a.sh changed. helper's own suite (and every other) must be in the plan.
@test "a change to a script still plans every suite, including those of the scripts it calls" {
  printf '#!/usr/bin/env bash\nhelper.sh deep\n' >"$S/a.sh"
  printf '#!/usr/bin/env bash\n' >"$S/helper.sh"
  printf '@test "helper" { run "$BATS_TEST_DIRNAME/helper.sh" deep; }\n' >"$S/helper.bats"
  git init -q . && git add -A && git commit -qm base
  echo 'true' >"$S/a.sh"
  git commit -qam 'a stops calling helper deep'
  run dev/coverage-plan.sh --timings dev/w.tsv
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(suites "$(sed -n 's/^matrix=//p' <<<"$output")")" = "a.bats b.bats c.bats d.bats helper.bats " ]
}

@test "there is no partial output and no --rev" {
  run dev/coverage-plan.sh --timings dev/w.tsv
  [[ "$output" != *partial=* && "$output" != *changed=* ]]
  run dev/coverage-plan.sh --rev HEAD^
  [ "$status" -eq 2 ]
}

@test "the outputs go to GITHUB_OUTPUT too" {
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out"
  run dev/coverage-plan.sh --timings dev/w.tsv
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c . "$GITHUB_OUTPUT")" -eq 1 ]
  grep -q '^matrix={' "$GITHUB_OUTPUT"
}

@test "usage errors exit 2" {
  run dev/coverage-plan.sh --bogus
  [ "$status" -eq 2 ]
  run dev/coverage-plan.sh --timings nope.tsv
  [ "$status" -eq 2 ]
}
