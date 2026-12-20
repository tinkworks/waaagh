#!/usr/bin/env bats
# lane-forbidden.bats, part 2 of 2 (split for CI shards, #112; every test keeps its name). Helpers: lane-forbidden-common.bash.

load lane-forbidden-common

@test "the hook follows a cd only where the shell is sure to run it in this shell (#385)" {
  forbid "$MAIN"
  mkdir -p "$MAIN/src" "$NEST/d1/d2/d3" "$NEST/l1" "$NEST/src/build"
  # Each payload of #385 and its variants: the shell stays in (or returns to) the lane, where
  # ../../../ is the checkout, while a hook that trusted the cd would judge from d1/d2/d3.
  # A subshell's cd is undone at its `)`, so the deletion is judged from the lane (#385).
  for c in "( cd d1/d2/d3 ); rm -rf ../../../src" "(cd d1/d2/d3) && rm -rf ../../../src" \
    "( cd d1 && cd d2/d3 ) ; echo x > ../../../README" "echo \$(rm -rf ../../../src); cd d1/d2/d3"; do
    expect deny Bash "$c" "$NEST" agent-3 "orchestrator's checkout"
  done
  for c in "cd l1 .. && rm -rf ../src" "cd nonexist/a/b || rm -rf ../../../src" \
    "cd nonexist/a/b; rm -rf ../../../src" "cd nonexist/a/b && true; rm -rf ../../../src" \
    "cd nonexist/a/b && true || rm -rf ../../../src" "cd nonexist/a/b && (true) || rm -rf ../../../src" \
    "rm -rf d1/x; cd d1/d2/d3; rm -rf ../../../src" "./build.sh; cd d1/d2/d3; rm -rf ../../../src" \
    "if false; then cd d1/d2/d3; fi; rm -rf ../../../src" "for x in 1; do cd d1/d2/d3; done; echo x > ../../../README" \
    "case x in y) cd d1/d2/d3;; esac; rm -rf ../../../src" "f() { cd d1/d2/d3; }; f; rm -rf ../../../src" \
    "cd d1/d2/d3 | cat; rm -rf ../../../src" "echo | cd d1/d2/d3; rm -rf ../../../src" \
    "cd d1/d2/d3 & rm -rf ../../../src" "cd d1/d2/d3 && true & rm -rf ../../../src" \
    "eval cd d1/d2/d3; rm -rf ../../../src" "eval 'cd ../../..'; rm -rf src" \
    "touch nf; mkdir -p nf/a/b; cd nf/a/b; rm -rf ../../../src" "mkdir n1/n2; cd n1/n2; rm -rf ../../../src" \
    "pushd d1 && cd d2 && popd && rm -rf ../../../src" "cd d1/d2/d3 && pushd -n d1 && popd && rm -rf x"; do
    expect deny Bash "$c" "$NEST" agent-3 "the working directory is unknown after"
  done
  # CDPATH (from the environment or the command) can send a relative cd elsewhere: bash looks there
  # before the current directory. A ./ or ../ or absolute target is not searched.
  for c in "CDPATH=$MAIN cd src && rm -rf build" "export CDPATH=$MAIN; cd src && rm -rf build" \
    "cdpath=($MAIN); cd src && rm -rf build"; do
    expect deny Bash "$c" "$NEST" agent-3 "CDPATH"
  done
  export CDPATH=$MAIN
  expect deny Bash "cd src && rm -rf build" "$NEST" agent-3 "CDPATH"
  expect allow Bash "cd ./src && rm -rf build" "$NEST" agent-3
  expect allow Bash "cd $NEST/src && rm -rf build" "$NEST" agent-3
  unset CDPATH
  # The friction #383 added and #385's review asked to lift: a subshell's pushd/popd or cd -, and
  # the directory stack within one command.
  for c in "(pushd d1 && popd) && rm -rf src/build" "(cd d1 && cd -) && rm -rf src/build" \
    "pushd d1 && ./build.sh; popd; echo ok > out.txt" "pushd d1 && popd && rm -rf src/build" \
    "pushd d1 && pushd d2 && popd && popd && rm -rf src/build" "pushd nonexist && ./b.sh; popd; rm -rf src/build" \
    "cd nonexist || exit 1; rm -rf x" "cd d1/d2/d3 || return; echo x > f" "cd d1/d2/d3; rm -rf x" \
    "cd d1/d2/d3 && ./build.sh || rm -rf x" "if [ -d d1 ]; then cd d1 && rm -rf x; fi" \
    "cd d1 && cd d2 && cd d3 && rm -rf x" "( cd d1/d2/d3 && rm -rf x ); rm -rf src/build" \
    "cd src && echo \$(rm -rf build) && rm -rf x" "mkdir -p out/a; cd out/a; echo x > f" \
    "mkdir -p $NEST/scratch; cd $NEST/scratch; echo x > f" "mkdir new; cd new; rm -rf x" "mkdir -pm 755 o2/b; cd o2; rm -rf x"; do
    expect allow Bash "$c" "$NEST" agent-3
  done
  done_
}

@test "a .. inside a symlink's target in the nested lane resolves as the OS does (#380)" {
  forbid "$MAIN"
  mkdir -p "$MAIN/sub"
  printf 'x\n' >"$MAIN/README"
  ln -s "$MAIN/sub" "$NEST/sl"
  ln -s sl/../README "$NEST/rel"
  expect deny Bash "echo x > $NEST/rel" "$NEST" agent-3 "orchestrator's checkout"
  expect deny Bash "echo x >> rel" "$NEST" agent-3 "orchestrator's checkout"
  expect deny Write "$NEST/rel" "$NEST" agent-3 "orchestrator's checkout"
  done_
}

@test "a symlink in the nested lane to outside every forbidden root follows the lane rules (#380)" {
  forbid "$MAIN"
  mkdir -p "$T/scratch/b" "$NEST/scratch/b" "$T/elsewhere"
  ln -s "$T/scratch" "$NEST/tmpl"
  ln -s scratch/b "$NEST/build"
  ln -s "$T/elsewhere" "$NEST/out"
  for c in "echo x > $NEST/tmpl/f" "rm -rf $NEST/tmpl/x" "rm -rf $NEST/tmpl" "echo x > tmpl/f" \
    "echo x > $NEST/build/f" "rm -rf $NEST/build/x" "rm -rf build"; do
    expect allow Bash "$c" "$NEST" agent-3
  done
  expect allow Write "$NEST/tmpl/f" "$NEST" agent-3
  expect allow Write "$NEST/build/f" "$NEST" agent-3
  # Outside the lane and the temp dirs: refused as outside the lane, never as the checkout.
  expect deny Bash "rm -rf $NEST/out/x" "$NEST" agent-3 "outside the lane worktree"
  for c in "rm -rf $NEST/tmpl/x" "echo x > $NEST/build/f" "rm -rf $NEST/out/x"; do
    run "$SCRIPTS/lane-safety.sh" <<<"$(jq -cn --arg x "$c" --arg d "$NEST" '{tool_name: "Bash", cwd: $d, agent_id: "agent-3", tool_input: {command: $x}}')"
    [[ "$output" != *"orchestrator's checkout"* ]] || FAILS="$FAILS
[$c]: names the checkout: $output"
  done
  done_
}

@test "edit tools: Edit, Write, MultiEdit and NotebookEdit; relative paths resolve against cwd" {
  forbid "$MAIN"
  for t in Edit Write MultiEdit NotebookEdit; do
    expect deny "$t" "src/a.kt" "$MAIN" agent-4 "$t src/a.kt"
    expect allow "$t" "$T/scratch/a.kt" "$MAIN" agent-4
  done
  expect allow Edit "src/a.kt" "$MAIN" ""
  expect allow Read "$MAIN/a.kt" "$MAIN" agent-4
  done_
}

@test "sources: the env list, the state file with comments, blank lines and ~; none means no change" {
  expect allow Bash "echo x > f" "$MAIN" agent-5
  expect allow Edit "$MAIN/a.kt" "$MAIN" agent-5
  printf '# orchestrator checkout\n\n~/repo\nrelative/ignored\n/\n' >"$T/state/lane-forbidden"
  mkdir -p "$HOME/repo"
  expect deny Bash "echo x > $HOME/repo/f" "$T/scratch" agent-5 "orchestrator's checkout $HOME/repo"
  expect allow Bash "echo x > $T/scratch/f" "$T/scratch" agent-5
  expect allow Bash "echo x > $MAIN/f" "$T/scratch" agent-5
  rm "$T/state/lane-forbidden"
  export WAAAGH_LANE_FORBID="$T/nowhere:$MAIN"
  expect deny Bash "git commit -m x" "$MAIN" agent-5
  expect allow Bash "git commit -m x" "$MAIN" ""
  done_
}

@test "the physical path of a forbidden root is forbidden too" {
  ln -s "$MAIN" "$T/link"
  forbid "$T/link"
  expect deny Bash "echo x > $MAIN/f" "$T/scratch" agent-6
  expect deny Bash "echo x > $T/link/f" "$T/scratch" agent-6
  done_
}

@test "every lane brief names the forbidden checkout; the hook watches edit tools" {
  roles="$ROOT/skills/orchestrate/roles"
  grep -qF '`{{FORBIDDEN}}`' "$roles/README.md"
  grep -qF 'lane-forbidden' "$roles/README.md"
  grep -qF '{{FORBIDDEN}}' "$roles/_common.md"
  grep -qF '{{FORBIDDEN}}' "$roles/implementation-lane.md"
  # The reviewer brief: read refs without a checkout; execute only in a worktree of its own (#317).
  grep -qF 'show <ref>:<path>' "$roles/review.md"
  grep -qF 'worktree add --detach' "$roles/review.md"
  grep -qF 'rev-parse --abbrev-ref' "$ROOT/skills/orchestrate/SKILL.md"
  grep -qF 'lane-forbidden' "$ROOT/skills/orchestrate/lane-safety.md"
  grep -qF 'status --short' "$ROOT/skills/orchestrate/lane-safety.md"
  run jq -r '.hooks.PreToolUse[] | select(.hooks[].command | endswith("/lane-safety-hook.sh")) | .matcher' "$ROOT/hooks/hooks.json"
  [ "$status" -eq 0 ]
  for t in Bash Edit Write MultiEdit NotebookEdit; do [[ "|$output|" == *"|$t|"* ]] || { echo "matcher lacks $t: $output"; return 1; }; done
}

@test "ln: a link into the checkout or out of bounds is refused when made, not only when used (#384)" {
  forbid "$MAIN"
  mkdir -p "$MAIN/src" "$MAIN/sub" "$NEST/lib" "$T/elsewhere"
  printf 'x\n' >"$MAIN/README"
  ln -s "$MAIN/sub" "$NEST/sl"
  for c in "ln -s $MAIN nl && echo x > nl/f" "ln -s $MAIN nl; rm -rf nl/src" "ln -sf $MAIN/README rl" \
    "ln -s ../../../README rel" "ln -s sl/../README rel" "ln $MAIN/README hard" "ln -s $MAIN" \
    "ln -s $MAIN/README $MAIN/src lib" "ln -sfn -- $MAIN nl" "ln -s -t lib $MAIN/src"; do
    expect deny Bash "$c" "$NEST" agent-3 "orchestrator's checkout"
  done
  expect deny Bash "ln -s $T/elsewhere out" "$NEST" agent-3 "links outside the lane worktree"
  expect deny Bash "ln -s $HOME hm" "$NEST" agent-3 "links outside the lane worktree"
  # In-lane and temp targets, and /dev, stay allowed (node_modules/.bin style).
  for c in "ln -s ../lib/x node_modules/.bin/x" "ln -sf lib lib2" "ln -s $T/scratch/out out" \
    "ln -s /dev/null devnull" "ln -s $NEST/lib/x $T/scratch/x" "ln lib/a lib/b"; do
    expect allow Bash "$c" "$NEST" agent-3
  done
  # The orchestrator's own calls are unbound.
  expect allow Bash "ln -s $MAIN/README rl" "$MAIN" ""
  done_
}

@test "a glob before .. in the nested lane reaches the checkout through a link (#384)" {
  forbid "$MAIN"
  mkdir -p "$MAIN/src" "$MAIN/sub"
  printf 'x\n' >"$MAIN/README"
  ln -s "$MAIN/sub" "$NEST/sl"
  expect deny Bash "echo x > $NEST/s*/../README" "$NEST" agent-3 "orchestrator's checkout"
  expect deny Bash "rm -rf $NEST/s?/../src" "$NEST" agent-3 "orchestrator's checkout"
  expect deny Bash "rm -f s*/../README" "$NEST" agent-3 "orchestrator's checkout"
  expect deny Bash "rm -f $MAIN/README" "$NEST" agent-3 "orchestrator's checkout"
  expect deny Bash "unlink ../../../README" "$NEST" agent-3 "orchestrator's checkout"
  done_
}

@test "a brace expansion into the checkout is judged word by word (#387)" {
  forbid "$MAIN"
  printf 'x\n' >"$MAIN/README"
  for c in "touch {../../..,zz}/README" "tee {../../..,zz}/README" "rm -f {zz,../../..}/README" \
    "echo x > {zz,$MAIN}/f" "ln -s {../../..,zz}/README l"; do
    expect deny Bash "$c" "$NEST" agent-3 "orchestrator's checkout"
  done
  expect allow Bash "touch {a,b}/README" "$NEST" agent-3
  done_
}
