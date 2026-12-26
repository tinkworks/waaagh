#!/usr/bin/env bats
# lane-safety-gaps.bats, part 2 of 8 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-gaps-common.bash.

load lane-safety-gaps-common

@test "a check slower than 6 seconds still gets its real answer (#702)" {
  local out
  mkdir -p "$LANE/out" && touch "$LANE/out/a.o"
  unset WAAAGH_LANE_SAFETY_DEADLINE
  export WAAAGH_LANE_SAFETY_TEST_STALL=8
  # A glob too: what is left to expand after half the deadline is refused.
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload 'rm -rf out/*.o' "$LANE")")
  [ -z "$out" ] || { echo "$out"; return 1; }
  # Out of range falls back to the default, and a longer deadline than 6 is kept.
  out=$(WAAAGH_LANE_SAFETY_DEADLINE=531 "$SCRIPTS/lane-safety.sh" <<<"$(payload 'rm -rf ~' "$LANE")")
  [[ "$out" == *"protected path"* ]]
  out=$(WAAAGH_LANE_SAFETY_TEST_STALL=14 WAAAGH_LANE_SAFETY_DEADLINE=7 "$SCRIPTS/lane-safety.sh" <<<"$(payload 'ls' "$LANE")")
  [[ "$out" == *"the check took too long"* ]]
}

@test "the deadline exits 0 every time, and holds with an unwritable TMPDIR (#387 review)" {
  local out rc i
  export WAAAGH_LANE_SAFETY_TEST_STALL=4 WAAAGH_LANE_SAFETY_DEADLINE=1
  for i in 1 2 3 4 5 6 7 8 9 10; do
    rc=0; out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload 'ls' "$LANE")") || rc=$?
    [ "$rc" -eq 0 ] || { echo "run $i exited $rc"; return 1; }
    [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = deny ]
  done
  rc=0; out=$(TMPDIR=/nonexistent "$SCRIPTS/lane-safety.sh" <<<"$(payload 'ls' "$LANE")") || rc=$?
  [ "$rc" -eq 0 ]
  [[ "$out" == *"the check took too long"* ]]
}

@test "a command nothing refuses never looks the lane up, however many lanes.tsv rows (#707)" {
  local out n1 n1000
  many_rows 1000
  probed uptime "$LANE"
  [ -z "$out" ]
  [ "$(count lane_lookup)" -eq 0 ]
  unregister_lane
  probed uptime "$LANE"
  [ -z "$out" ]
  [ "$(count lane_lookup)" -eq 0 ]
  # A refusal looks it up once, and resolves (pwd -P) no row whose path no symlink can change: none
  # with 1,000 rows, as with one.
  probed "rm -rf $MAIN/x" "$LANE"
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = ask ]
  [ "$(count '^lane_lookup$')" -eq 1 ]
  n1000=$(count '^resolve ')
  many_rows 1
  probed "rm -rf $MAIN/x" "$LANE"
  n1=$(count '^resolve ')
  [ "$n1000" -eq 0 ]
  [ "$n1" -eq 0 ]
  # A row below a symlink is resolved, and only that one.
  ln -s /nonexistent-707 "$T/sym"
  many_rows 1000
  printf '%s\tb\t1\tf\ta\tactive\n' "$T/sym/w" >>"$ORCHESTRATE_STATE_DIR/many/lanes.tsv"
  probed "rm -rf $MAIN/x" "$LANE"
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = ask ]
  [ "$(count '^resolve ')" -eq 1 ]
  [ "$(count "^resolve $T/sym/w\$")" -eq 1 ]
  register_lane "$LANE"
  many_rows 1000
  probed "rm -rf $MAIN/x" "$LANE"
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = deny ]
}

@test "the lookup finds a lane through a symlinked row among 1,000, and no other (#707)" {
  local W="echo x > $HOME/.claude/notes.md" L="$ORCHESTRATE_STATE_DIR/many/lanes.tsv"
  unregister_lane
  many_rows 1000
  ln -s "$T" "$T/alias"
  ln -s "$LANE" "$T/l2"
  mkdir -p "$T/elsewhere"
  ln -s "$T/elsewhere" "$T/l3"
  expect ask "$W" "$LANE" "no registered lane"
  printf '%s\tb\t1\tf\ta\tactive\n' "$T/l3" >>"$L"
  expect ask "$W" "$LANE" "no registered lane"
  printf '%s\tb\t1\tf\ta\tactive\n' "$T/alias/lane" >>"$L"
  expect deny "$W" "$LANE" "writes outside"
  many_rows 1000
  printf '%s\tb\t1\tf\ta\tactive\n' "$T/l2" >>"$L"
  expect deny "$W" "$LANE" "writes outside"
  done_
}

@test "a timeout the worker never looked the lane up for still denies in a known lane (#707)" {
  local out L="$ORCHESTRATE_STATE_DIR/many/lanes.tsv"
  export WAAAGH_LANE_SAFETY_TEST_STALL=4 WAAAGH_LANE_SAFETY_DEADLINE=1 WAAAGH_LANE_SAFETY_LOG=on
  many_rows 1000
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload uptime "$LANE")")
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = deny ]
  [[ "$out" == *"[ls-deadline]"* ]]
  [ "$(awk -F'\t' 'END { print $2 "|" $4 }' "$ORCHESTRATE_STATE_DIR/lane-safety/decisions.tsv")" = "deny|$LANE" ]
  unregister_lane
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload uptime "$LANE")")
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = ask ]
  ln -s "$T" "$T/alias"
  printf '%s\tb\t1\tf\ta\tactive\n' "$T/alias/lane" >>"$L"
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload uptime "$LANE")")
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = deny ]
}

@test "a command holding the tokenizer's mark bytes is refused, so it cannot forge a quote (#387 review)" {
  local c
  for c in $'echo \026; rm -rf ~' $'bash -c \'echo \026; rm -rf ~\'' $'echo x \026 > out/a; rm -rf hm/.ssh' $'ls \021' $'ls \001' $'ls \002' $'ls \036' $'ls \037' \
    $'xargs -n1 sh -c \'find out/\035"$0" -delete\'' $'xargs -n1 sh -c \'cd out/\035"$0" && git clean -fdx\''; do
    expect deny "$c" "$LANE" "control characters"
    expect deny "$c" "$MAIN" "control characters"
  done
  done_
}

@test "quoted or escaped braces cannot hide an expansion; quoted glob characters are plain (#387 review)" {
  mkdir -p "$HOME/.ssh" "$LANE/src" "$LANE/out"
  printf 'b\n' >"$HOME/.bashrc"
  touch "$LANE/src/a"
  ln -s "$HOME" "$LANE/hm"
  expect deny  "rm -rf {hm/.ssh,'{'}" "$LANE" "quoted brace"
  expect deny  'rm -rf {hm/.ssh,\{}' "$LANE" "quoted brace"
  expect deny  'rm -rf {hm/.ssh,"{"}' "$LANE" "quoted brace"
  expect deny  "rm -f {hm/.bashrc,'{'}" "$LANE" "quoted brace"
  expect deny  "echo x > {hm/.bashrc,'{'}" "$LANE" "quoted brace"
  expect deny  "ln -s {../../../README,'{'} out/" "$LANE" "quoted brace"
  expect deny  "cd {hm,'{'} && rm -f .bashrc" "$LANE" "working directory is unknown"
  expect ask   "rm -rf {hm/.ssh,'{'}" "$MAIN" "quoted brace"
  # A fully quoted brace is a literal name.
  expect allow "touch 'out/{a,b}'" "$LANE"
  expect allow 'rm -f "out/{a,b}" out/\{x,y\}' "$LANE"
  # Quoted ( ) and a lone # are plain; ${...} is no glob; out/** is out/*.
  expect allow "cp src/a 'out/a (1).txt'" "$LANE"
  expect allow 'touch "out/report (final).md"' "$LANE"
  expect allow 'rm -f "out/a (copy).txt"' "$LANE"
  expect allow 'cd out && echo x > "f(1)"' "$LANE"
  expect allow 'mv out/a out/b#1' "$LANE"
  expect allow 'tee out/a#b' "$LANE"
  expect allow 'rm -f out/**' "$LANE"
  expect allow 'rm -rf out/**' "$LANE"
  expect allow "bash -c 'touch \"out/a (1)\"'" "$LANE"
  expect deny  'rm -rf hm/**' "$LANE" "protected path"
  expect deny  'rm -f out/**/x' "$LANE" "zsh glob syntax"
  expect deny  'rm -f out/*#' "$LANE" "zsh glob syntax"
  expect deny  'rm -f out/(a)' "$LANE" "zsh glob syntax"
  expect deny  'bash -c "rm -rf {hm,zz}/.ssh"' "$LANE" "protected path"
  local out
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload 'echo x > out/${HOME#/}x' "$LANE")")
  [[ "$out" != *"zsh glob"* ]] || FAILS="$FAILS
[\${HOME#/}] judged as a zsh glob: $out"
  done_
}

@test "ln long options, clusters and operand lists are parsed to the real link path (#384, #387 coverage)" {
  mkdir -p "$LANE/out"
  expect deny  "ln --symbolic --relative --target-directory=$HOME src/x" "$LANE" "writes outside"
  expect deny  "ln --symbolic --target-directory $HOME src/x" "$LANE" "writes outside"
  expect deny  "ln -s --no-target-directory src/x $HOME/y" "$LANE" "writes outside"
  expect deny  "ln --force -s -- src/x $HOME/y" "$LANE" "writes outside"
  expect deny  "ln -sr src/x $HOME/y" "$LANE" "writes outside"
  expect allow 'ln --symbolic --suffix .bak ../src/x out/y' "$LANE"
  expect allow 'ln -s --target-directory=out ../src/x' "$LANE"
  expect allow 'ln -s ../src/x ../src/y out' "$LANE"
  done_
}

@test "brace sequences: long ends, letter ranges, steps and descending runs are expanded for the checks (#387 coverage)" {
  mkdir -p "$LANE/out"
  # Ends too long for shell arithmetic make more words than the hook judges: refused, not guessed.
  expect deny  'touch out/{1..99999999999}' "$LANE" "too many paths"
  expect allow 'touch out/{a..e..99999999999}/x' "$LANE"
  # Letter ranges, ascending, descending, with a step (and a step too long to count).
  expect deny  'touch out/{a..e}/../../../x' "$LANE" "writes outside"
  expect deny  'touch out/{e..a..2}/../../../x' "$LANE" "writes outside"
  expect deny  'touch out/{a..e..-2}/../../../x' "$LANE" "writes outside"
  # Numeric sequences with steps, padding and a descending run.
  expect deny  'touch out/{10..1..3}/../../../x' "$LANE" "writes outside"
  expect allow 'touch out/{01..10..4} out/{-3..3}' "$LANE"
  done_
}

@test "wrappers with value options are skipped to the real command (#384, #387 coverage)" {
  expect_each_denied 'sudo -u root' 'sudo -n' 'env -u FOO' 'env A=1 -i' 'timeout -s KILL 5' 'timeout -k 1 5' 'xargs -I {}' 'xargs -n 1 -P 2'
  done_
}

@test "cp and mv with -t or --target-directory judge the directory, not the sources (#387 coverage)" {
  mkdir -p "$LANE/out"
  expect deny  "cp --target-directory=$HOME src/x" "$LANE" "writes outside"
  expect deny  "mv -t $HOME src/x" "$LANE" "writes outside"
  expect allow 'cp -t out ../src/x' "$LANE"
  expect allow 'cp --target-directory=out ../src/x' "$LANE"
  done_
}

@test "deletes through xargs and find -exec, and links through gln, busybox and cp -s/-l are judged (#389)" {
  mkdir -p "$LANE/out" "$LANE/build" "$MAIN/src"
  printf 'x\n' >"$MAIN/README"
  printf 'x\n' >"$HOME/.bashrc"
  # xargs rm / unlink without -r: what they delete is read from the input, so it is unknown.
  for c in 'echo ~/.bashrc | xargs rm' 'xargs rm -f <list' 'xargs -0 unlink <list' 'find . -print0 | xargs -0 rm --' \
    'xargs -I {} rm {} <list' 'gxargs rm <list' 'xargs grm <list'; do
    expect deny "$c" "$LANE" "xargs"
  done
  expect ask 'echo ~/.bashrc | xargs rm' "$MAIN" "xargs rm"
  expect ask 'xargs unlink <list' "$MAIN" "xargs unlink"
  # Literal operands beside them are judged as rm judges them.
  expect deny "xargs rm -f $HOME/.ssh <list" "$MAIN" "protected path $HOME/.ssh"
  # find -exec/-execdir/-ok/-okdir rm or unlink is judged like -delete, from its start points, and
  # any literal operand after rm too.
  for c in 'find $HOME -name .bashrc -exec unlink {} \;' "find $HOME -name .bashrc -execdir rm {} +" \
    "find $HOME -ok /bin/rm {} \;" "find $HOME -okdir unlink {} ';'" "find $HOME -exec /usr/bin/unlink {} \;"; do
    expect deny "$c" "$MAIN" "protected path $HOME"
  done
  expect deny "find build -exec rm -f {} $MAIN/README \;" "$LANE" "outside the lane worktree"
  expect deny "find $MAIN/src -exec unlink {} +" "$LANE" "outside the lane worktree"
  expect allow 'find build -name "*.o" -exec unlink {} \;' "$LANE"
  expect allow 'find build -exec rm -f {} +' "$LANE"
  expect allow 'find build -exec grep -l x {} +' "$LANE"
  # gln, busybox ln and toybox ln are ln; busybox and toybox are wrappers for every applet, and the
  # GNU g-prefixed coreutils (Homebrew on macOS) are the tools they name.
  for c in "gln -s $MAIN nl" "busybox ln -s $MAIN nl" "toybox ln -s $MAIN nl" "gln -sfT $MAIN/README rl"; do
    expect deny "$c" "$LANE" "target of the link"
  done
  expect deny "busybox rm -rf $HOME/.ssh" "$MAIN" "protected path $HOME/.ssh"
  for c in "grm -rf $MAIN/src" "gunlink $MAIN/README" "gcp /etc/hosts $MAIN/x" "gmv f $MAIN/x" \
    "ginstall f $MAIN/x" "gtee $MAIN/x" "gtouch $MAIN/x" "gtruncate -s0 $MAIN/x" "gdd of=$MAIN/x" \
    "gfind $MAIN/src -delete" "busybox cp /etc/hosts $MAIN/x"; do
    expect deny "$c" "$LANE" "outside the lane worktree"
  done
  expect allow 'gln -s out nl' "$LANE"
  expect allow 'busybox ln -s out nl' "$LANE"
  # cp -s and cp -l make links: each source is judged as a link target.
  for c in "cp -s $MAIN/README rl && echo x > rl" "cp -l $MAIN/README hl" "cp --symbolic-link $MAIN/README rl" \
    "cp --link $MAIN/README hl" "cp -rs $MAIN/src mirror" "cp -fs $MAIN/README rl" "cp -al $MAIN/src copy" \
    "cp -s -t out $MAIN/README" "cp -sT $MAIN/src mirror"; do
    expect deny "$c" "$LANE" "target of the link"
  done
  expect allow "cp -s $LANE/out/a rl" "$LANE"
  expect allow 'cp -l out/a hl' "$LANE"
  expect allow "cp -r $MAIN/src copy" "$LANE"
  done_
}
