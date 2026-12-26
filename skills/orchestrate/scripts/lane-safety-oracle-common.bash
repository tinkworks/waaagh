# Shared by lane-safety-oracle.bats and its parts lane-safety-oracle-2.bats: the suite was split so
# CI can deal its tests to several shards (#112); each part loads this and keeps its own tests.
# dev/lane-safety-oracle.sh (#490): generated commands judged by lane-safety.sh in a lane, the
# allowed ones run in a sandbox, and the metamorphic properties P2-P4 checked. The real hook must
# show no unsafe finding over a fixed seed (500 cases; 25 under bashcov, whose xtrace makes every
# hook call slow); stub hooks prove each property is caught and a P1 finding is shrunk; and the
# bypasses the oracle found are pinned as replays in the real sandbox.
# Run: bats lane-safety-oracle.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  ORACLE=$ROOT/dev/lane-safety-oracle.sh
  T=$BATS_TEST_TMPDIR
  unset LANE_SAFETY
}

# stub NAME BODY: a hook at $T/NAME that reads the payload's command into $c and runs BODY (sh).
stub() {
  printf '#!/bin/sh\nc=$(jq -r .tool_input.command)\n%s\n' "$2" >"$T/$1"
  chmod +x "$T/$1"
}
deny_json='printf %s "{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"stub\"}}"'
