#!/usr/bin/env bats
# dev/lane-safety-looser.sh (#780): what the hook judges looser than a stricter version of itself is
# made of the plain forms. The stricter one is this hook with plain() answering no, so the test needs
# no history. Planted mistakes prove that it notices.
# Run: bats dev-lane-safety-looser.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  LOOSER="$(cd "$SCRIPTS/../../.." && pwd)/dev/lane-safety-looser.sh"
  T=$BATS_TEST_TMPDIR
  unset LANE_SAFETY
  plant strict '    if (length(t) > 20000 ' '    return 0; if (length(t) > 20000 '
}

# plant NAME OLD NEW: the hook with its one OLD replaced by NEW, at $T/NAME.
plant() {
  O=$2 N=$3 perl -0pe 'BEGIN { $o = quotemeta $ENV{O} } $c = s/$o/$ENV{N}/g; END { $? = $c == 1 ? 0 : 3 }' \
    "$SCRIPTS/lane-safety.sh" >"$T/$1"
}
# looser N SEED: compare over N generated commands.
looser() { run "$LOOSER" --base "$T/strict" --cases "$1" --seed "$2"; echo "$output"; }

@test "what is looser is made of the plain forms (#780)" {
  # A few cases under bashcov, whose xtrace makes every hook call slow.
  n=200
  [[ "${SHELLOPTS:-}" != *xtrace* ]] || n=10
  looser "$n" 780
  [ "$status" -eq 0 ]
  [[ "$output" == *"FOUND 0;"* ]]
  [[ "$output" == *"error 0"* ]]
  [ "$n" -eq 10 ] || [[ "$output" != *"looser 0,"* ]]
}

@test "three planted mistakes are found (#780)" {
  [[ "${SHELLOPTS:-}" != *xtrace* ]] || skip "too slow under xtrace"
  plant words '!(w[j] in PC) ||' '0 ||'
  plant arith 'addsub(PL && closer' 'addsub(closer'
  plant names '      if (!gsub("[ \t\n;&|]" a[k]' '      if (0 && !gsub("[ \t\n;&|]" a[k]'
  for m in words arith names; do
    export LANE_SAFETY="$T/$m"
    looser 200 780
    [ "$status" -eq 1 ]
    [[ "$output" != *"FOUND 0;"* ]]
    [[ "$output" == *"error 0"* ]]
  done
}

@test "usage and a missing base are errors (#780)" {
  run "$LOOSER" --cases
  [ "$status" -eq 2 ]
  run "$LOOSER" --base "$T/none"
  [ "$status" -eq 2 ]
}
