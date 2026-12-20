#!/usr/bin/env bats
# lane-safety-oracle.bats, part 1 of 2 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-oracle-common.bash.

load lane-safety-oracle-common

@test "the real hook: no unsafe finding over a fixed seed" {
  n=500
  [[ "${SHELLOPTS:-}" != *xtrace* ]] || n=25
  run "$ORACLE" --cases "$n" --seed 490 --dir "$T/o"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"lane-safety-oracle: $n cases (seed 490"* ]]
  # Every case judged: no hook failure.
  [[ "$output" == *", error 0;"* ]]
  [[ "$output" != *$'\tP1\t'* ]]
}
