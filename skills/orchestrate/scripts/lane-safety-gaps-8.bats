#!/usr/bin/env bats
# lane-safety-gaps.bats, part 8 of 9 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-gaps-common.bash.

load lane-safety-gaps-common

@test "a quoted, escaped or decoded spelling of HOME, PWD or TMPDIR still moves it (#645 review)" {
  local c
  for c in 'export P""WD=~; rm -rf $PWD/.ssh' "eval P''WD=/Users; rm -rf \$PWD/x" 'export P\WD=/; rm -rf $PWD/etc' \
    "typeset P''WD=/; rm -rf \$PWD/etc" "declare H''OME=/; rm -rf ~/etc" "local T''MPDIR=/; rm -rf \$TMPDIR/etc" \
    "readonly P''WD=/; rm -rf \$PWD/etc" "read P''WD <<<'/'; rm -rf \$PWD/etc" "printf -v P''WD /; rm -rf \$PWD/etc" \
    'eval "P""WD=/"; rm -rf $PWD/etc' "for P''WD in /; do rm -rf \$PWD/etc; done" "getopts a P''WD; rm -rf \$PWD/etc" \
    "mapfile -t P''WD; rm -rf \$PWD/etc" "export P\$'W'D=/; rm -rf \$PWD/etc" "export \$'P\\x57D'=/; rm -rf \$PWD/etc" \
    $'export P\\\nWD=/; rm -rf $PWD/etc' 'f() { rm -rf $PWD/etc; }; export P""WD=/; f'; do
    expect deny "$c" "$LANE" "[ls-vars-moved]"
    expect ask "$c" "$MAIN" "[ls-vars-moved]"
  done
  expect allow "echo \$'a\\x41'; rm -rf \$PWD/build" "$LANE"
  done_
}

@test "zsh's tied pairs: a deletion through either name is refused when the twin is set too (#645 review)" {
  local n
  for n in CDPATH:cdpath FIGNORE:fignore FPATH:fpath MAILPATH:mailpath MANPATH:manpath MODULE_PATH:module_path PATH:path PSVAR:psvar; do
    expect deny "${n%%:*}=$LANE/x; ${n#*:}=(~); rm -rf \$${n%%:*}" "$LANE" "path built from a variable"
    expect deny "${n#*:}=$LANE/x; rm -rf \$${n#*:}" "$LANE" "path built from a variable"
  done
  done_
}

@test "a tied pair's scalar set alone still names its literal; its twin set too refuses (#645 review 2)" {
  local n c
  for c in 'FPATH=~; rm -rf $FPATH' 'PATH=~; rm -rf $PATH' 'MANPATH=/; rm -rf $MANPATH' 'CDPATH=/; rm -rf ${CDPATH}/etc'; do
    expect deny "$c" "$MAIN" "protected path"
    expect deny "$c" "$LANE" "protected path"
  done
  for n in CDPATH:cdpath FIGNORE:fignore FPATH:fpath MAILPATH:mailpath MANPATH:manpath MODULE_PATH:module_path PATH:path PSVAR:psvar; do
    expect ask "${n%%:*}=$LANE/x; ${n#*:}=(~); rm -rf \$${n%%:*}" "$MAIN" "[ls-rm-var]"
    expect ask "${n%%:*}=$LANE/x; ${n#*:}''=(~); rm -rf \$${n%%:*}" "$MAIN" "[ls-rm-var]"
    expect deny "${n%%:*}=/; ${n#*:}=(x); rm -rf \$${n%%:*}" "$MAIN" "protected path /"
  done
  expect allow "PATH=$LANE/bin; rm -rf \$PATH" "$LANE"
  done_
}

@test "under bash 3.2 a deletion through a tied name is judged, and its log line has a time" {
  local old c log="$T/decisions.tsv"
  if ! old=$(old_bash); then
    [ "${BASH32_REQUIRED:-}" != 1 ] || { echo "BASH32_REQUIRED=1 but BASH32=${BASH32:-} is not a bash before 4.4"; false; }
    skip "no bash before 4.4 (set BASH32 to one)"
  fi
  for c in 'rm -rf ~; rm -rf $PATH' 'rm -rf ~; rm -rf ${cdpath}/x'; do
    : >"$log"
    WAAAGH_LANE_SAFETY_LOG="$log" run "$old" "$SCRIPTS/lane-safety.sh" <<<"$(payload "$c" "$MAIN")"
    [ "$status" -eq 0 ]
    [[ "$output" == *'"permissionDecision":"deny"'* ]]
    [[ "$output" == *"[ls-protected]"* ]]
    [[ "$(cat "$log")" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'\t'deny$'\t' ]]
  done
}

@test "bash 3.2's tail of a quoted heredoc substitution is judged as the quoted text it is (#644 review 2)" {
  local c
  for c in $'gh pr create --title "t" --body "$(cat <<\'EOF\'\n## Summary\n- handles a) and b)\n\n## Test plan\n- [x] `cargo t`\nEOF\n)"' \
    $'git commit -m "$(cat <<\'EOF\'\nFix\n\n1) run `make test`\nEOF\n)"' \
    $'git commit -m "$(cat <<\'EOF\'\nFix a) and $HOME b)\nEOF\n)"'; do
    expect allow "$c" "$LANE"
    expect allow "$c" "$MAIN"
  done
  # bash 3.2 runs the backquote in the tail, and what follows the closing quote.
  expect deny $'git commit -m "$(cat <<\'EOF\'\na) `rm -rf /`\nEOF\n)"' "$MAIN" "protected path /"
  expect deny $'git commit -m "$(cat <<\'EOF\'\na) b\nEOF\n)" && rm -rf /' "$MAIN" "protected path /"
  done_
}

@test "a brace expansion or glob that may spell HOME, PWD or TMPDIR in a setter moves it (#645 review 2)" {
  local c
  for c in "export P{W,}D=~; rm -rf \$PWD/.ssh" "export {P,}WD=/; rm -rf \$PWD/etc" "eval P{W,X}D=/; rm -rf \$PWD/etc" \
    "read P{W,}D <<<'/'; rm -rf \$PWD/etc" "export P?D=/; rm -rf \$PWD/etc" "export P[W]D=/; rm -rf \$PWD/etc" \
    "declare H*E=/; rm -rf ~/etc" "typeset T{M,}PDIR=/; rm -rf \$TMPDIR/etc" "local P{W,}D=/; rm -rf \$PWD/etc" \
    "readonly P?D=/; rm -rf \$PWD/etc" "printf -v P{W,}D /; rm -rf \$PWD/etc" "for P[W]D in /; do rm -rf \$PWD/etc; done" \
    "getopts a P?D; rm -rf \$PWD/etc" "mapfile -t P{W,}D; rm -rf \$PWD/etc" "P{W,}D=/; rm -rf \$PWD/etc" \
    "export P''{W,}D=/; rm -rf \$PWD/etc"; do
    expect deny "$c" "$LANE" "[ls-vars-moved]"
  done
  expect deny "export P{W,\$x}D=/; rm -rf \$PWD/etc" "$LANE"
  for c in 'for f in *.txt; do echo "$f"; done; rm -rf $PWD/build' 'export X{A,B}=1; rm -rf $PWD/build' \
    'read -r a[0] <<<x; rm -rf $PWD/build' 'ls src/*; rm -rf $PWD/build'; do
    expect allow "$c" "$LANE"
  done
  done_
}
