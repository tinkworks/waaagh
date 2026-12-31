#!/usr/bin/env bats
# models/check-all.sh and models/stale-guard.sh (#487): the model checker as a CI gate and the
# stale-model guard; models/parse-all.sh (#840); models/tlala.sh and mkdir-lock/check.sh, which run the
# checker. Temp git repos and stubs stand in for tlala.
# Run: bats models.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  load test_helper
  hermetic_git
  unset TLALA TLALA_WORKERS
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  REPO="$(cd "$SCRIPTS/../../.." && pwd)"
  T=$BATS_TEST_TMPDIR
}

# --- stale-guard -------------------------------------------------------------------------------

# A repo with a covered script, its model dir and an uncovered file, all on main; branch `feat` is
# checked out for the test to change and commit with `change`.
guard_repo() {
  G=$T/g
  mkdir -p "$G/models/lock" "$G/scripts"
  printf 'v1\n' >"$G/scripts/lock.sh"
  printf 'v1\n' >"$G/models/lock/Lock.tla"
  printf 'v1\n' >"$G/README.md"
  printf 'models/lock\tscripts/lock.sh\n' >"$G/models/coverage.tsv"
  git -C "$G" init -q
  git -C "$G" add -A
  git -C "$G" commit -q -m base
  git -C "$G" checkout -q -b feat
}

change() { # change FILE...: edit each file and commit
  local f
  for f in "$@"; do printf 'v2\n' >>"$G/$f"; done
  git -C "$G" add -A
  git -C "$G" commit -q -m change
}

guard() { # guard [extra args]: the guard over main...feat
  run "$REPO/models/stale-guard.sh" --root "$G" --base main --head feat "$@"
}

@test "stale-guard: a covered script changes without its model: fails naming both" {
  guard_repo; change scripts/lock.sh
  guard
  [ "$status" -eq 1 ]
  [[ "$output" == *"stale-model: scripts/lock.sh changed, models/lock/ did not"* ]]
}

@test "stale-guard: the model directory changes too: passes" {
  guard_repo; change scripts/lock.sh models/lock/Lock.tla
  guard
  [ "$status" -eq 0 ]
}

@test "stale-guard: model-unaffected with a reason in the body file: passes" {
  guard_repo; change scripts/lock.sh
  printf 'Fix a typo.\n\nmodel-unaffected: only a comment changed\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 0 ]
  [[ "$output" == *"only a comment changed"* ]]
}

@test "stale-guard: model-unaffected from PR_BODY works too (CRLF body)" {
  guard_repo; change scripts/lock.sh
  PR_BODY=$'text\r\nmodel-unaffected: usage text only\r\n' guard
  [ "$status" -eq 0 ]
}

@test "stale-guard: model-unaffected with an empty reason: fails and says why" {
  guard_repo; change scripts/lock.sh
  printf 'model-unaffected:   \n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
  [[ "$output" == *"stale-model: scripts/lock.sh"* ]]
  [[ "$output" == *"has no reason"* ]]
}

@test "stale-guard: the marker must start a line" {
  guard_repo; change scripts/lock.sh
  printf 'see model-unaffected: because\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
}

@test "stale-guard: the marker may follow whitespace or a list bullet" {
  guard_repo; change scripts/lock.sh
  local line
  for line in '  model-unaffected: usage only' '- model-unaffected: usage only' '* model-unaffected: usage only' $'\t- model-unaffected: usage only'; do
    printf 'text\n%s\n' "$line" >"$T/body"
    guard --body-file "$T/body"
    [ "$status" -eq 0 ]
  done
}

@test "stale-guard: the key is case-sensitive and a quote marker does not count" {
  guard_repo; change scripts/lock.sh
  printf 'Model-Unaffected: usage only\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
  printf '> model-unaffected: usage only\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
}

@test "stale-guard: the placeholder <reason> and an empty bullet reason fail" {
  guard_repo; change scripts/lock.sh
  printf 'model-unaffected: <reason>\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no reason"* ]]
  printf -- '- model-unaffected:  \n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
  printf 'model-unaffected: <reason>\n- model-unaffected: real one\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 0 ]
  [[ "$output" == *"real one"* ]]
}

@test "stale-guard: a CRLF bullet line works" {
  guard_repo; change scripts/lock.sh
  printf -- '- model-unaffected: usage only\r\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 0 ]
  [[ "$output" != *$'\r'* ]]
}

@test "stale-guard: a path that only contains the model directory is not a model change" {
  guard_repo; mkdir -p "$G/docs/models/lock"; printf 'x\n' >"$G/docs/models/lock/f.md"
  change scripts/lock.sh docs/models/lock/f.md
  guard
  [ "$status" -eq 1 ]
}

@test "stale-guard: no covered script changed: passes" {
  guard_repo; change README.md
  guard
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "stale-guard: a model sibling dir with the same prefix does not count as the model" {
  guard_repo; mkdir -p "$G/models/lock-other"; printf 'x\n' >"$G/models/lock-other/f.tla"
  change scripts/lock.sh models/lock-other/f.tla
  guard
  [ "$status" -eq 1 ]
}

# invariant TEXT: a body that says invariant-changed: yes, then TEXT.
invariant() { printf 'invariant-changed: yes\n\n%s\n' "$1" >"$T/body"; guard --body-file "$T/body"; }
ENTRY='## Changed invariants
- `models/lock/Lock.tla` `Mutex`: at most one holder at a time'

@test "stale-guard: invariant-changed: yes with its listed model changed: passes (#496)" {
  guard_repo; change scripts/lock.sh models/lock/Lock.tla
  invariant "$ENTRY"
  [ "$status" -eq 0 ]
  invariant "**Changed invariants:**"$'\n'"${ENTRY#*$'\n'}"
  [ "$status" -eq 0 ]
}

@test "stale-guard: invariant-changed: yes without the model change fails, whatever model-unaffected says (#496)" {
  guard_repo; change scripts/lock.sh
  invariant "$ENTRY"$'\n\nmodel-unaffected: only a comment changed'
  [ "$status" -eq 1 ]
  [[ "$output" == *"models/lock/Lock.tla holds a changed invariant, but did not change"* ]]
}

@test "stale-guard: invariant-changed: yes is checked when no covered script changed (#496)" {
  guard_repo; change README.md
  invariant "$ENTRY"
  [ "$status" -eq 1 ]
}

@test "stale-guard: invariant-changed: yes that lists no invariant, or only the placeholder, fails (#496)" {
  guard_repo; change scripts/lock.sh models/lock/Lock.tla
  local s
  for s in 'No list.' '## Changed invariants' $'## Changed invariants\n- `models/<dir>/<file>` `<Invariant>`: <what it says>' \
    $'## Changed invariants\n- `models/lock/Lock.tla` `Mutex`:' $'## Findings\n- `models/lock/Lock.tla` `Mutex`: x' \
    $'## Changed invariants\n## Findings\n- `models/lock/Lock.tla` `Mutex`: x'; do
    invariant "$s"
    [ "$status" -eq 1 ] || { printf '%s\n%s\n' "$s" "$output"; false; }
    [[ "$output" == *"no invariant is listed"* ]]
  done
}

@test "stale-guard: a listed file outside the coverage map's models fails (#496)" {
  guard_repo; change scripts/lock.sh models/lock/Lock.tla
  invariant "$ENTRY"$'\n- `scripts/lock.sh` `Other`: x'
  [ "$status" -eq 1 ]
  [[ "$output" == *"scripts/lock.sh is not under a model directory"* ]]
}

@test "stale-guard: invariant-changed: no leaves the guard as it was (#496)" {
  guard_repo; change scripts/lock.sh
  printf 'invariant-changed: no\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
  [[ "$output" == *"stale-model: scripts/lock.sh"* ]]
  printf 'invariant-changed: no\nmodel-unaffected: a comment\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 0 ]
}

@test "stale-guard: usage errors exit 2" {
  guard_repo
  run "$REPO/models/stale-guard.sh" --root "$G" --base main
  [ "$status" -eq 2 ]
  run "$REPO/models/stale-guard.sh" --root "$G" --base main --head nope-ref
  [ "$status" -eq 2 ]
  run "$REPO/models/stale-guard.sh" --bogus
  [ "$status" -eq 2 ]
}

@test "coverage.tsv: every model directory and covered script exists" {
  local model script n=0
  while IFS=$'\t' read -r model script; do
    [[ -z "$model" || "$model" == \#* ]] && continue
    n=$((n + 1))
    [ -d "$REPO/$model" ]
    [ -f "$REPO/$script" ]
  done <"$REPO/models/coverage.tsv"
  [ "$n" -ge 3 ]
}

# --- check-all ---------------------------------------------------------------------------------

# A models/ tree with two cfgs, a table for both, and a stub checker: exit code from the first line
# of the cfg file (the cfg's text is the code the stub returns; `sleep` makes it hang); the rest of
# the file is what the stub prints, as check.sh would.
all_repo() {
  A=$T/a
  mkdir -p "$A/models/m"
  printf '0\n' >"$A/models/m/Good.cfg"
  printf '1\nError: Invariant MutualExclusion is violated.\n' >"$A/models/m/Bad.cfg"
  printf '# header\nmodels/m/Bad.cfg\tviolation\tci\tMutualExclusion\t5\tfinds it\nmodels/m/Good.cfg\tpass\tci\t-\t5\tholds\n' >"$A/models/expected.tsv"
  cat >"$T/stub" <<'STUB'
#!/usr/bin/env bash
code=$(head -n 1 "$1")
if [[ "$code" == sleep ]]; then sleep 30; fi
tail -n +2 "$1"
exit "$code"
STUB
  chmod +x "$T/stub"
  export MODELS_CHECK_CMD=$T/stub
}

all() { run "$REPO/models/check-all.sh" --root "$A" "$@"; }

@test "check-all: a cfg under docs/spec-review needs a row, and its row is run" {
  all_repo; mkdir -p "$A/docs/spec-review/s"
  printf '0\n' >"$A/docs/spec-review/s/Base.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"docs/spec-review/s/Base.cfg has no row"* ]]
  printf 'docs/spec-review/s/Base.cfg\tpass\tci\t-\t5\tx\n' >>"$A/models/expected.tsv"
  all
  [ "$status" -eq 0 ]
  [[ "$output" == *"docs/spec-review/s/Base.cfg"* && "$output" == *"3 run, 3 ok"* ]]
}

@test "check-all: every run matches its expectation: passes and prints a summary" {
  all_repo
  all
  [ "$status" -eq 0 ]
  [[ "$output" == *"models/m/Bad.cfg"* && "$output" == *"models/m/Good.cfg"* ]]
  [[ "$output" == *"PASS: 2 run, 2 ok, 0 failed"* ]]
}

@test "check-all: a cfg with no row fails and runs nothing" {
  all_repo; printf '0\n' >"$A/models/m/Extra.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"models/m/Extra.cfg has no row"* ]]
  [[ "$output" != *"PASS"* ]]
}

@test "check-all: a row with no cfg fails" {
  all_repo; printf 'models/m/Gone.cfg\tpass\tci\t-\t5\tx\n' >>"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"names models/m/Gone.cfg, which does not exist"* ]]
}

@test "check-all: a repeated or malformed row fails" {
  all_repo; printf 'models/m/Good.cfg\tpass\tci\t-\t5\tagain\n' >>"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"two rows"* ]]
  all_repo; printf 'models/m/Good.cfg\tmaybe\tci\t-\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"need path"* ]]
}

@test "check-all: a checker that returns the wrong code is a mismatch" {
  all_repo; printf '1\n' >"$A/models/m/Good.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected pass, checker exited 1"* ]]
  [[ "$output" == *"FAIL: 2 run, 1 ok, 1 failed"* ]]
  all_repo; printf '0\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected violation, checker exited 0"* ]]
}

@test "check-all: a violation of a different invariant is a mismatch (TypeOK included)" {
  all_repo; printf '1\nError: Invariant NoForeignRelease is violated.\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected MutualExclusion to be violated, got: Error: Invariant NoForeignRelease is violated."* ]]
  all_repo; printf '1\nError: Invariant TypeOK is violated.\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"got: Error: Invariant TypeOK is violated."* ]]
  all_repo; printf '1\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"got: no violated line"* ]]
}

@test "check-all: the expected invariant, or a property of that name, is ok; a name that only contains it is not" {
  all_repo; printf '1\nError: Action property MutualExclusion is violated.\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 0 ]
  all_repo; printf '1\nError: Invariant MutualExclusionX is violated.\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
}

@test "check-all: the invariant column: - for pass, a name (not TypeOK) for violation" {
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\t-\t5\tx\nmodels/m/Good.cfg\tpass\tci\t-\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the invariant column"* ]]
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\tTypeOK\t5\tx\nmodels/m/Good.cfg\tpass\tci\t-\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the invariant column"* ]]
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\tMutualExclusion\t5\tx\nmodels/m/Good.cfg\tpass\tci\tMutualExclusion\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the invariant column"* ]]
}

@test "check-all: exit 2 from the checker (it could not run) fails even when 2 is not expected" {
  all_repo; printf '2\n' >"$A/models/m/Good.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the check could not run"* ]]
}

@test "check-all: a checker over the timeout is killed and fails" {
  all_repo; printf 'sleep\n' >"$A/models/m/Good.cfg"
  local start=$SECONDS
  all --timeout 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"timeout after 1s"* ]]
  [[ "$output" == *"Bad.cfg"* ]]
  [ $((SECONDS - start)) -lt 15 ]
}

@test "check-all: tier ci skips slow rows, tier all runs them" {
  all_repo
  printf 'models/m/Slow.cfg\tviolation\tslow\tMutualExclusion\t5\tlong\n' >>"$A/models/expected.tsv"
  printf '1\nError: Invariant MutualExclusion is violated.\n' >"$A/models/m/Slow.cfg"
  all
  [ "$status" -eq 0 ]
  [[ "$output" != *"Slow.cfg"* ]]
  [[ "$output" == *"2 run"* ]]
  all --tier all
  [ "$status" -eq 0 ]
  [[ "$output" == *"Slow.cfg"* && "$output" == *"3 run"* ]]
}

@test "check-all: usage errors exit 2" {
  all_repo
  all --tier nope
  [ "$status" -eq 2 ]
  all --timeout 0
  [ "$status" -eq 2 ]
  all --bogus
  [ "$status" -eq 2 ]
}

@test "check-all: the seconds column must be a whole number" {
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\tMutualExclusion\tfast\tx\nmodels/m/Good.cfg\tpass\tci\t-\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the seconds column"*"models/m/Bad.cfg"* ]]
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\tMutualExclusion\nmodels/m/Good.cfg\tpass\tci\t-\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the seconds column"* ]]
}

# all_repo plus a second model directory, n, with one cfg that would fail if it ran.
two_dirs() {
  all_repo
  mkdir -p "$A/models/n"
  printf '1\n' >"$A/models/n/Other.cfg"
  printf 'models/n/Other.cfg\tpass\tci\t-\t5\tfails if run\n' >>"$A/models/expected.tsv"
}

@test "check-all: --dir runs one model directory only, either spelling" {
  two_dirs
  all
  [ "$status" -eq 1 ]
  all --dir m
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS: 2 run, 2 ok"*"models/m)"* && "$output" != *"Other.cfg"* ]]
  all --dir models/m/
  [ "$status" -eq 0 ]
  all --dir n
  [ "$status" -eq 1 ]
  [[ "$output" == *"Other.cfg"* && "$output" != *"Good.cfg"* ]]
}

@test "check-all: --dir selects a directory under docs/spec-review/ by its path" {
  two_dirs
  mkdir -p "$A/docs/spec-review/r"
  printf '0\n' >"$A/docs/spec-review/r/Review.cfg"
  printf 'docs/spec-review/r/Review.cfg\tpass\tci\t-\t1\tholds\n' >>"$A/models/expected.tsv"
  local d
  for d in docs/spec-review/r docs/spec-review/r/; do
    all --dir "$d"
    [ "$status" -eq 0 ]
    [[ "$output" == *"docs/spec-review/r/Review.cfg"*"PASS: 1 run, 1 ok"*"docs/spec-review/r)"* ]]
  done
  # A bare name is still one under models/, and the prefix alone names no directory.
  all --dir r
  [ "$status" -eq 2 ]
  [[ "$output" == *"no configuration under models/r/"* ]]
  for d in docs/spec-review docs/spec-review/ docs/spec-review/r/x docs/other/r; do
    all --dir "$d"
    [ "$status" -eq 2 ]
    [[ "$output" == *"--dir names one model directory"* ]]
  done
}

@test "check-all: --dir with no rows, or not one directory name, exits 2; the whole table is still checked" {
  two_dirs
  all --dir none
  [ "$status" -eq 2 ]
  [[ "$output" == *"no configuration under models/none/"* ]]
  all --dir ../m
  [ "$status" -eq 2 ]
  printf '0\n' >"$A/models/n/Extra.cfg"
  all --dir m
  [ "$status" -eq 1 ]
  [[ "$output" == *"models/n/Extra.cfg has no row"* ]]
}

@test "check-all: --max-seconds skips the rows measured over it, with a skip line ending in the path" {
  all_repo
  printf '# header\nmodels/m/Bad.cfg\tviolation\tci\tMutualExclusion\t31\tslow one\nmodels/m/Good.cfg\tpass\tci\t-\t30\tholds\n' >"$A/models/expected.tsv"
  printf 'sleep\n' >"$A/models/m/Bad.cfg"
  local start=$SECONDS
  all --max-seconds 30
  [ "$status" -eq 0 ]
  [ $((SECONDS - start)) -lt 15 ]
  [[ "$output" == *"skip"*"31s"*"models/m/Bad.cfg"* ]]
  [[ "$(grep '^skip ' <<<"$output" | awk '{ print $NF }')" == models/m/Bad.cfg ]]
  [[ "$output" == *"PASS: 1 run, 1 ok, 0 failed"*"1 skipped over 30s"* ]]
  all --max-seconds x
  [ "$status" -eq 2 ]
}

@test "expected.tsv: the real table has one row per cfg under models/ and runs clean through a table-driven stub" {
  cat >"$T/stub" <<STUB
#!/usr/bin/env bash
rel=\${1#$REPO/}
want=\$(awk -F'\t' -v p="\$rel" '\$1 == p { print \$2 }' "$REPO/models/expected.tsv")
inv=\$(awk -F'\t' -v p="\$rel" '\$1 == p { print \$4 }' "$REPO/models/expected.tsv")
[[ "\$want" == violation ]] && { echo "Error: Invariant \$inv is violated."; exit 1; }
exit 0
STUB
  chmod +x "$T/stub"
  MODELS_CHECK_CMD=$T/stub run "$REPO/models/check-all.sh" --tier all
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS:"* ]]
}

# --- parse-all ---------------------------------------------------------------------------------

# A root with two specs, and a stub tlala that exits with the code in the spec's first line.
parse_root() {
  P=$T/p
  mkdir -p "$P/models/a" "$P/docs/b"
  echo 0 >"$P/models/a/A.tla"
  echo 0 >"$P/docs/b/B.tla"
  cat >"$T/tlala" <<'STUB'
#!/usr/bin/env bash
[[ $1 == parse && $# == 2 ]] || exit 2
echo "$2: stub says"
exit "$(head -n 1 "$2")"
STUB
  chmod +x "$T/tlala"
}
parse_all() { TLALA=$T/tlala run "$REPO/models/parse-all.sh" --root "$P"; }

@test "parse-all: every spec under models/ and docs/ is parsed (#840)" {
  parse_root
  parse_all
  [ "$status" -eq 0 ]
  [[ "$output" == *"exit 0 models/a/A.tla"* ]]
  [[ "$output" == *"exit 0 docs/b/B.tla"* ]]
  [[ "$output" == *"PASS: 2 specs, 0 failed"* ]]
}

@test "parse-all: any exit but 0 fails with its message, and the other specs still run (#840)" {
  parse_root
  local rc
  for rc in 1 2 3 4 101; do
    echo "$rc" >"$P/docs/b/B.tla"
    parse_all
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL exit $rc docs/b/B.tla"*"| docs/b/B.tla: stub says"*"1 failed"* ]]
    [[ "$output" == *"exit 0 models/a/A.tla"* ]]
  done
}

@test "parse-all: no tlala, no specs or a bad argument exits 2 (#840)" {
  parse_root
  TLALA=$T/none run "$REPO/models/parse-all.sh" --root "$P"
  [ "$status" -eq 2 ]
  run "$REPO/models/parse-all.sh" --root
  [ "$status" -eq 2 ]
  run "$REPO/models/parse-all.sh" --nope
  [ "$status" -eq 2 ]
  rm "$P/models/a/A.tla" "$P/docs/b/B.tla"
  parse_all
  [ "$status" -eq 2 ]
}

# --- the checker: tlala.sh and mkdir-lock/check.sh ---------------------------------------------

# A model M with one config, and a stub tlala: it logs its arguments, prints $SAY and exits $CODE.
check_root() {
  C=$T/c
  mkdir -p "$C"
  touch "$C/M.tla" "$C/M_one.cfg"
  cat >"$T/tlala" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$0.args"
printf '%b\n' "$SAY"
exit "$CODE"
STUB
  chmod +x "$T/tlala"
}
check() { SAY=$1 CODE=$2 TLALA=$T/tlala run "$REPO/models/mkdir-lock/check.sh" "$C/M_one.cfg"; }

@test "check.sh: a config not named after its spec is of the directory's only spec" {
  check_root; touch "$C/Base.cfg"
  SAY='No error has been found.' CODE=0 TLALA=$T/tlala run "$REPO/models/mkdir-lock/check.sh" "$C/Base.cfg"
  [ "$status" -eq 0 ]
  [[ "$(cat "$T/tlala.args")" == *" $C/M.tla" ]]
}

@test "check.sh: no error is 0, and tlala gets the spec, the config and no deadlock check" {
  check_root
  check 'Model checking completed. No error has been found.\n9 states generated, 5 distinct states found.' 0
  [ "$status" -eq 0 ]
  [[ "$output" == *"No error has been found"*"9 states generated"* ]]
  [ "$(cat "$T/tlala.args")" = "check --no-deadlock --config $C/M_one.cfg $C/M.tla" ]
  TLALA_WORKERS=3 check 'No error has been found.' 0
  [ "$(cat "$T/tlala.args")" = "check --no-deadlock --config $C/M_one.cfg --workers 3 $C/M.tla" ]
}

@test "check.sh: a violated invariant or property is 1, with one line for each state" {
  check_root
  check 'Error: Invariant Mutex is violated.\nState 1: <Initial predicate>\n/\\ a = 1\n/\\ b = 2\n\nState 2: <Go(p = 1)>\n/\\ a = 2\n/\\ b = 2' 12
  [ "$status" -eq 1 ]
  [[ "$output" == *"Invariant Mutex is violated."* ]]
  [[ "$output" == *$'State 1: <Initial predicate>  a = 1  b = 2\nState 2: <Go(p = 1)>  a = 2  b = 2' ]]
  check 'Error: Action property Final is violated.' 13
  [ "$status" -eq 1 ]
}

@test "check.sh: every other end is 2, never a violation or a pass, whatever it prints" {
  check_root
  local code
  for code in 1 2 3 4 5 10 11 101 137; do
    check 'Error: Invariant Mutex is violated. No error has been found.' "$code"
    [ "$status" -eq 2 ] || { echo "exit $code gave $status"; false; }
    [[ "$output" == *"tlala exited $code"* ]]
  done
  check 'nothing' 0
  [ "$status" -eq 2 ]
  check 'nothing' 12
  [ "$status" -eq 2 ]
}

@test "check.sh and check-all.sh: no tlala fails, and is no violation" {
  check_root; all_repo
  TLALA=$T/none run "$REPO/models/mkdir-lock/check.sh" "$C/M_one.cfg"
  [ "$status" -eq 2 ]
  [[ "$output" == *"tlala not found (TLALA=$T/none)"* ]]
  unset MODELS_CHECK_CMD
  TLALA=$T/none all
  [ "$status" -eq 1 ]
  [[ "$output" == *"no tlala; nothing run"* && "$output" != *PASS* ]]
}

@test "check-all: a table without a row fails" {
  all_repo; rm "$A/models/m/"*.cfg; echo '# header' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"has no row"* && "$output" != *PASS* ]]
}

@test "tlala.sh: TLALA as an absolute path, else the pinned binary" {
  check_root
  (cd "$T" && TLALA=./tlala "$REPO/models/tlala.sh") >"$T/found"
  [[ "$(cat "$T/found")" == /*/tlala ]]
  local want
  case "$(uname -sm)" in
    "Linux x86_64") want=x86_64-unknown-linux-musl ;;
    "Linux aarch64") want=aarch64-unknown-linux-musl ;;
    "Darwin arm64") want=aarch64-apple-darwin ;;
    *) skip "no prebuilt tlala" ;;
  esac
  want=$(awk -v n="tlala-$want-v$(awk '$1 == "tlala" { print $2 }' "$REPO/ci/tools.txt").tar.gz" '$2 == n { print $1 }' "$REPO/ci/tools.sha256")
  [ -n "$want" ]
  mkdir "$T/pins" && cp "$T/tlala" "$T/pins/tlala-$want"
  TLALA='' PINNED_DIR=$T/pins run "$REPO/models/tlala.sh"
  [ "$status" -eq 0 ]
  [ "$output" = "$T/pins/tlala-$want" ]
}
