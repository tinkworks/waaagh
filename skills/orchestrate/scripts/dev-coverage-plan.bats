#!/usr/bin/env bats
# dev/coverage-plan.sh (#112): whether coverage.yml can judge a change on the suites that reach it
# (a partial run, sound because those suites' lines are a lower bound on the whole run's) or must run
# every suite. Copies of the scripts run in a git repo of their own, with one commit per change.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  R="$BATS_TEST_TMPDIR/root"
  S="$R/skills/orchestrate/scripts"
  mkdir -p "$R/dev" "$S"
  for f in coverage.sh coverage-plan.sh shard.sh; do cp "$ROOT/dev/$f" "$R/dev/$f"; done
  # Four scripts, each named by a suite of its own; weights make every suite 1 s, and the plan only
  # reads them through dev/shard.sh.
  for n in a b c d; do
    printf '#!/usr/bin/env bash\necho %s\n' "$n" >"$S/$n.sh"
    printf '@test "%s" { run "$BATS_TEST_DIRNAME/%s.sh"; }\n' "$n" "$n" >"$S/$n.bats"
  done
  printf 'a.bats\t1\nb.bats\t1\nc.bats\t1\nd.bats\t1\n' >"$R/dev/w.tsv"
  git -C "$R" init -q
  git -C "$R" add -A
  git -C "$R" commit -qm base
  unset GITHUB_OUTPUT
  cd "$R"
}

# change FILE...: append a line to each, and commit.
change() {
  local f
  for f in "$@"; do echo "# edit" >>"$f"; done
  git add -A
  git commit -qm change
}
plan() { run dev/coverage-plan.sh --timings dev/w.tsv "$@"; [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }
field() { sed -n "s/^$1=//p" <<<"$output"; }

@test "a change to scripts only, each named by a suite, runs just those suites and judges just those scripts" {
  change skills/orchestrate/scripts/a.sh
  plan --rev HEAD^
  [ "$(field partial)" = true ]
  [ "$(field changed)" = "skills/orchestrate/scripts/a.sh" ]
  [ "$(field matrix | jq -r '.include[].suites')" = "a.bats" ]
  # The second stage is every suite, whatever the first.
  [ "$(field full | jq -r '.include[].suites' | tr ' ' '\n' | sort | tr '\n' ' ')" = "a.bats b.bats c.bats d.bats " ]
  [[ "$output" == *"a partial run: 1 suite(s)"* ]]
}

@test "prose beside the script does not make it whole" {
  echo more >>"$R/README.md"
  change skills/orchestrate/scripts/b.sh
  plan --rev HEAD^
  [ "$(field partial)" = true ]
  [ "$(field changed)" = "skills/orchestrate/scripts/b.sh" ]
}

@test "a changed suite, helper, fixture or workflow makes it a whole run: they can lower a script they do not name" {
  for f in skills/orchestrate/scripts/a.bats skills/orchestrate/scripts/test_helper.bash dev/w.tsv .github/workflows/x.yml; do
    mkdir -p "$(dirname "$f")"
    change skills/orchestrate/scripts/a.sh "$f"
    plan --rev HEAD^
    [ "$(field partial)" = false ] || { echo "partial for $f"; false; }
    [[ "$output" == *"$f is not a covered script"* ]] || { echo "$output"; false; }
    [ "$(field matrix)" = "$(field full)" ]
  done
}

@test "a changed script no suite names makes it a whole run, never an unjudged pass" {
  printf '#!/usr/bin/env bash\n' >skills/orchestrate/scripts/lonely.sh
  git add -A
  git commit -qm lonely
  change skills/orchestrate/scripts/lonely.sh
  plan --rev HEAD^
  [ "$(field partial)" = false ]
  [[ "$output" == *"no suite names skills/orchestrate/scripts/lonely.sh"* ]]
}

@test "a change that only touches prose, or nothing, is a whole run" {
  change README.md
  plan --rev HEAD^
  [ "$(field partial)" = false ]
  [[ "$output" == *"only prose changed"* ]]
  git commit -q --allow-empty -m empty
  plan --rev HEAD^
  [ "$(field partial)" = false ]
  [[ "$output" == *"no changed file"* ]]
}

@test "suites that weigh over half of the whole run are not worth a first stage" {
  # a.sh is named by two more suites: 4 of 7 seconds.
  printf '@test "also" { run "$BATS_TEST_DIRNAME/a.sh"; }\n' >"$S/a2.bats"
  printf '@test "also" { run "$BATS_TEST_DIRNAME/a.sh"; }\n' >"$S/a3.bats"
  printf 'a.bats\t2\nb.bats\t1\nc.bats\t1\nd.bats\t1\na2.bats\t1\na3.bats\t1\n' >dev/w.tsv
  git add -A
  git commit -qm more
  change skills/orchestrate/scripts/a.sh
  plan --rev HEAD^
  [ "$(field partial)" = false ]
  [[ "$output" == *"weigh 4s of 7s"* ]]
}

@test "a push or a dispatch has no base: every suite, in as many shards as the seconds need" {
  plan --target 2
  [ "$(field partial)" = false ]
  [ "$(field changed)" = "" ]
  [ "$(field matrix | jq '.include | length')" = 2 ]
  [ "$(field matrix)" = "$(field full)" ]
}

@test "the outputs go to GITHUB_OUTPUT too" {
  change skills/orchestrate/scripts/c.sh
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out"
  plan --rev HEAD^
  [ "$(sed -n 's/^partial=//p' "$GITHUB_OUTPUT")" = true ]
  [ "$(grep -c . "$GITHUB_OUTPUT")" -eq 4 ]
}

@test "usage errors exit 2" {
  run dev/coverage-plan.sh --bogus
  [ "$status" -eq 2 ]
  run dev/coverage-plan.sh --timings nope.tsv
  [ "$status" -eq 2 ]
}
