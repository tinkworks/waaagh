#!/usr/bin/env bats
# What a lane-safety.sh call must not spend (#796): every Bash call pays for each process it starts.
# Run: bats scripts/lane-safety-cost.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
}

# fn NAME...: defines these functions of lane-safety.sh in this shell, from its own text.
fn() {
  local f
  for f in "$@"; do eval "$(awk -v f="$f() {" 'index($0, f) == 1 { on = 1 } on { print } on && (/^}/ || (index($0, f) == 1 && /}$/)) { exit }' "$SCRIPTS/lane-safety.sh")"; done
}

@test "normal says yes only to a path norm prints as it is" {
  fn norm normal
  for p in / /a /a/b /a.b/..c/d.. '/a b/*' /...; do
    normal "$p"
    [ "$(norm "$p")" = "$p" ]
  done
  for p in "" a ./a // /a/ /a//b /. /.. /a/. /a/.. /a/./b /a/../b $'/a\n'; do
    if normal "$p"; then echo "normal: $p" >&2; false; fi
  done
}

@test "judging a deletion runs norm only for a protected root that is not normal" {
  fn inside reaches normal norm phys phys_roots protected
  eval "real_$(declare -f norm)"
  norm() { echo "$1" >>"$T/norms"; real_norm "$1"; }
  fold_on() { :; }
  phys() { printf '%s\n' "$1"; }
  phys_roots=no exacts=(/ /h) trees=(/h/Library /usr) exacts_p=() trees_p=()
  phys_roots
  : >"$T/norms"
  for g in no self yes; do
    run protected /h/src/x "$g" ""
    [ "$status" -eq 1 ]
    run protected /h/src/x "$g" "" phys
    [ "$status" -eq 1 ]
  done
  run protected /h/Library/x no ""
  [ "$output" = /h/Library ]
  [ ! -s "$T/norms" ]
  # One spelled another way still counts, by its normal path; a single entry names it as spelled.
  trees=(/h/x/../keep/)
  run protected /h/keep/x no ""
  [ "$output" = /h/keep ]
  run protected /h/keep self ""
  [ "$output" = /h/x/../keep/ ]
  [ -s "$T/norms" ]
}

@test "the decision log scrubs a command of many lines with one process" {
  export HOME="$T/home" ORCHESTRATE_STATE_DIR="$T/state"
  unset WAAAGH_LANE_SAFETY WAAAGH_LANE_SAFETY_LOG WAAAGH_LANE_SAFETY_LOG_MAX WAAAGH_LANE_ROOT
  mkdir -p "$HOME" "$T/bin"
  for c in tr sed; do
    printf '#!/bin/sh\necho %s >>"%s"\nexec "%s" "$@"\n' "$c" "$T/calls" "$(command -v "$c")" >"$T/bin/$c"
    chmod +x "$T/bin/$c"
  done
  cmd=$'echo a\tb\r\necho \\\n  --token abc123 c\n\necho d'
  PATH="$T/bin:$PATH" "$SCRIPTS/lane-safety.sh" <<<"$(jq -cn --arg c "$cmd" --arg d "$T" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}')"
  [ "$(cat "$T/calls")" = sed ]
  [ "$(cut -f 6 "$T/state/lane-safety/decisions.tsv")" = 'echo a b  echo \   --token [REDACTED] c  echo d' ]
}
