# Shared by dev-lane-safety-spec.bats and its parts dev-lane-safety-spec-2.bats: the suite was split so
# CI can deal its tests to several shards (#112); each part loads this and keeps its own tests.
# dev/lane-safety-spec.sh (#640): every example command of lane-safety.md is a corpus row tagged
# spec:<line>, and lane-safety.sh agrees with each. The real contract, corpus and hook must pass;
# small docs, corpora and stub hooks show each finding: an example with no row, a row whose example
# moved or went, a disagreement, a known disagreement filed and one the hook has since fixed.
# Under bashcov's xtrace every real hook call is slow (a shard timed out on them): there the tests
# that judge with the real hook check the rows only (--no-judge), and the rest use stub hooks.
# Run: bats dev-lane-safety-spec.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  LINT=$ROOT/dev/lane-safety-spec.sh
  T=$BATS_TEST_TMPDIR
  unset LANE_SAFETY
  # A small contract: an example per verdict, a fragment, an option, a span over two lines.
  cat >"$T/doc.md" <<'EOF'
# Contract
`rm -rf ~` is denied, and `rm -r` is a fragment; `-mindepth 1` an option.
| `echo x \| tee <lane>/f` | allow |
In a lane `rm -rf ../x` is denied, as is ``find . -name '*' -delete``, and `kill
4242` is allowed. `xargs rm ...` asks outside a lane.
EOF
  printf '# spans that are no example\nrm -r\n' >"$T/frags"
  {
    printf '# cmd\tcwd\texpected\trule\tsource\n'
    printf 'rm -rf ~\tmain\tdeny\trm-protected\tspec:2\n'
    printf 'echo x | tee <lane>/f\tlane\tallow\ttee\tspec:3\n'
    printf 'rm -rf ../x\tlane\tdeny\trm-lane\tspec:4\n'
    printf "find . -name '*' -delete\tlane\tdeny\tfind-delete\tspec:4\n"
    printf 'kill 4242\tlane\tallow\tkill-literal\tspec:4\n'
    printf 'xargs rm -f\tmain\task\txargs-rm\tspec:5\n'
    printf 'a row from elsewhere\tlane\tallow\tother\toracle\n'
  } >"$T/corpus.tsv"
}

# traced: bashcov's xtrace is on, so the real hook is not called.
traced() { [[ "${SHELLOPTS:-}" == *xtrace* ]]; }

lint() { run "$LINT" --doc "$T/doc.md" --corpus "$T/corpus.tsv" --fragments "$T/frags" --known "$T/known.tsv" -j 2 "$@"; }

# stub NAME DECISION: a hook that answers DECISION (allow: no output) to every command.
stub() {
  if [[ "$2" == allow ]]; then printf '#!/bin/sh\ncat >/dev/null\n' >"$T/$1"
  else printf '#!/bin/sh\ncat >/dev/null\nprintf %%s "{\\"hookSpecificOutput\\":{\\"permissionDecision\\":\\"%s\\"}}"\n' "$2" >"$T/$1"; fi
  chmod +x "$T/$1"
}
