#!/usr/bin/env bats
# lane-forbidden.bats, part 1 of 2 (split for CI shards, #112; every test keeps its name). Helpers: lane-forbidden-common.bash.

load lane-forbidden-common

@test "a lane subagent started in the orchestrator's main checkout cannot change it" {
  forbid "$MAIN"
  for c in "echo x > f" "echo x >> $MAIN/src/a.kt" "tee notes.txt" "sed -i s/a/b/ build.gradle" \
    "cp /etc/hosts ." "rm -rf src" "find . -name '*.o' -delete" "git commit -m wip" \
    "git checkout -b mine" "git switch other" "git pull" "git stash" "git reset --hard" \
    "git add -A" "git -c user.name=x merge origin/main" "cd $MAIN && git rebase origin/main" \
    "git -C $MAIN restore ." "git --work-tree=$MAIN clean -fd" \
    "git checkout pr-5" "git checkout --detach" "git branch -D pr-5" "git branch --delete pr-5" \
    "git branch -m old new" "git branch -f main origin/main" "git branch -rd origin/x"; do
    expect deny Bash "$c" "$MAIN" agent-1 "orchestrator's checkout $MAIN"
  done
  # The reviewer's read-only ways to see another ref, and its own detached worktree (#317).
  for c in "git status" "git log -1" "git diff" "git fetch origin" "git worktree add $T/new -b new" \
    "git show origin/pr-5:src/a.kt" "git diff origin/main...origin/pr-5" "git branch --list 'pr-*'" \
    "git branch -vv" "git branch --contains HEAD" "git worktree add --detach $T/scratch/review abc123" \
    "git branch -a" "cat f" "echo x > $T/scratch/out" "git -C $LANE commit -m wip" \
    "cd $LANE && echo x > f" "echo ok"; do
    expect allow Bash "$c" "$MAIN" agent-1
  done
  done_
}

@test "the orchestrator's own calls stay free, in its main checkout and in its linked worktree" {
  forbid "$MAIN" "$ORCH"
  for c in "echo x > f" "git commit -m wip" "git pull" "rm -rf build"; do
    expect allow Bash "$c" "$MAIN" ""
    expect allow Bash "$c" "$ORCH" ""
  done
  expect allow Edit "$ORCH/a.kt" "$ORCH" ""
  # the same calls from a subagent in that linked worktree are refused
  expect deny Bash "echo x > f" "$ORCH" agent-2 "orchestrator's checkout $ORCH"
  expect deny Bash "git checkout main" "$ORCH" agent-2
  expect deny Edit "$ORCH/a.kt" "$ORCH" agent-2
  done_
}

@test "a lane in its own worktree may not reach into the orchestrator's checkout" {
  forbid "$ORCH"
  expect deny Bash "git -C $ORCH reset --hard" "$LANE" "" "orchestrator's checkout $ORCH"
  expect deny Bash "echo x > $ORCH/f" "$LANE" "" "orchestrator's checkout $ORCH"
  expect deny Bash "rm -rf $ORCH/build" "$LANE" ""
  expect deny Bash "git worktree remove --force $ORCH" "$LANE" ""
  expect deny Edit "$ORCH/src/a.kt" "$LANE" ""
  expect allow Bash "git commit -m wip" "$LANE" ""
  expect allow Bash "echo x > f" "$LANE" ""
  expect allow Bash "git -C $ORCH status" "$LANE" ""
  expect allow Edit "$LANE/src/a.kt" "$LANE" ""
  done_
}

@test "a lane worktree nested in the forbidden checkout keeps its own tree, not its siblings'" {
  forbid "$MAIN"
  expect allow Bash "echo x > f" "$NEST" agent-3
  expect allow Bash "git commit -m wip" "$NEST" agent-3
  expect allow Bash "rm -rf build" "$NEST" agent-3
  expect allow Write "$NEST/a.kt" "$NEST" agent-3
  expect allow Write "src/a.kt" "$NEST" agent-3
  expect deny Write "$MAIN/a.kt" "$NEST" agent-3
  expect deny Write "../l2/a.kt" "$NEST" agent-3
  expect deny Bash "echo x > $SIB/f" "$NEST" agent-3
  expect deny Bash "git -C $MAIN checkout main" "$NEST" agent-3
  expect deny Bash "rm -rf $T/main" "$NEST" agent-3
  expect deny Bash "rm -rf $T/*" "$NEST" agent-3
  done_
}

@test "a symlink inside the nested lane cannot reach the forbidden checkout (#380)" {
  forbid "$MAIN"
  printf 'x\n' >"$MAIN/README"
  ln -s "$MAIN" "$NEST/flnk"
  ln -s "$MAIN/README" "$NEST/fl"
  ln -s "$MAIN/new.txt" "$NEST/dangling"
  for c in "rm -rf $NEST/flnk/README" "echo x > $NEST/flnk/f" "echo x > flnk/f" "rm -rf flnk/src" \
    "echo x > $NEST/flnk/new/dir/f" "echo x > $NEST/fl" "echo x >> fl" "echo x > dangling" \
    "rm -rf $NEST/flnk" "rm -rf $NEST/fl"; do
    expect deny Bash "$c" "$NEST" agent-3 "orchestrator's checkout $MAIN"
  done
  expect deny Write "$NEST/flnk/a.kt" "$NEST" agent-3 "orchestrator's checkout $MAIN"
  expect deny Write "fl" "$NEST" agent-3 "orchestrator's checkout $MAIN"
  done_
}

@test "a nested lane's own writes and deletions stay allowed through every spelling (#380)" {
  forbid "$MAIN"
  mkdir -p "$NEST/build" "$NEST/src"
  P=$(cd "$NEST" && pwd -P)
  spellings=("$NEST" "$P")
  # macOS: the temp dir is /var/folders/... and its physical path /private/var/folders/...
  case "$P" in /private/var/*) spellings+=("${P#/private}") ;; esac
  case "$NEST" in /var/*) spellings+=("/private$NEST") ;; esac
  for s in "${spellings[@]}"; do
    for cwd in "$NEST" "$s"; do
      for c in "echo x > $s/f" "echo x > $s/new/dir/f" "rm -rf $s/build" "rm -rf $s/src/a.kt" \
        "echo x > f" "rm -rf build"; do
        expect allow Bash "$c" "$cwd" agent-3
      done
      expect allow Write "$s/src/a.kt" "$cwd" agent-3
    done
  done
  # A symlink to the lane itself, inside the lane or in the temp dir, deletes as before.
  ln -s "$NEST" "$NEST/self"
  ln -s "$NEST" "$T/scratch/tolane"
  expect allow Bash "rm -rf $NEST/self" "$NEST" agent-3
  expect allow Bash "rm $T/scratch/tolane" "$NEST" agent-3
  expect allow Bash "echo x > $NEST/self/f" "$NEST" agent-3
  done_
}

@test "a .. after a symlink in the nested lane climbs from the link's target, as the OS does (#380)" {
  forbid "$MAIN"
  mkdir -p "$MAIN/sub/inner" "$MAIN/src"
  printf 'x\n' >"$MAIN/README"
  ln -s "$MAIN/sub" "$NEST/sl"
  for c in "echo x > $NEST/sl/../README" "rm -rf $NEST/sl/../src" "echo x > sl/../README" \
    "cd sl && echo x > ../README" "echo x > $NEST/sl/inner/../../README"; do
    expect deny Bash "$c" "$NEST" agent-3 "orchestrator's checkout"
  done
  expect deny Write "$NEST/sl/../README" "$NEST" agent-3 "orchestrator's checkout"
  # A .. through no symlink, or one that climbs back to the same place, stays lexical.
  mkdir -p "$NEST/src/a"
  expect allow Bash "echo x > $NEST/src/a/../f" "$NEST" agent-3
  expect allow Bash "echo x > $NEST/sl/../.claude/worktrees/l1/f" "$NEST" agent-3
  done_
}

@test "a cd target's .. is logical, as the shell applies it; cd -P is physical (#380)" {
  forbid "$MAIN"
  mkdir -p "$MAIN/sub" "$MAIN/src" "$T/scratch/a/b/c/d"
  printf 'x\n' >"$MAIN/README"
  ln -s "$T/scratch/a/b/c/d" "$NEST/esc"
  ln -s "$MAIN/sub" "$NEST/sl"
  # esc/.. is the lane, not $T/scratch/a/b/c: four .. from esc land in the checkout.
  for c in "cd esc/../../../.. && rm -rf src" "cd esc && cd ../../../.. && rm -rf src" \
    "cd esc && cd ../../../.. && echo x > README" "cd esc/../../../.. && echo x > README" \
    "pushd esc/../../../.. && rm -rf src" "cd -P sl/.. && echo x > README" "cd -P sl/.. && rm -rf src" \
    "cd sl && echo x > ../README"; do
    expect deny Bash "$c" "$NEST" agent-3 "orchestrator's checkout"
  done
  # sl/.. is the lane: these act inside it. A file operand still walks as the OS does.
  for c in "cd sl/.. && rm -rf src" "cd sl && cd .. && echo x > f" "cd sl/.. && echo x > f" \
    "cd -P esc && cd .. && rm -rf x" "cd esc && echo x > f" "cd esc && rm -rf ../x"; do
    expect allow Bash "$c" "$NEST" agent-3
  done
  done_
}

@test "after popd, pushd ±N/-n/swap, cd - or cd -L -P the cwd is unknown: relative writes and deletes are denied (#383)" {
  forbid "$MAIN"
  mkdir -p "$MAIN/sub" "$MAIN/src" "$T/scratch/a/b/c/d" "$NEST/d1/d2/d3" "$NEST/src/build"
  printf 'x\n' >"$MAIN/README"
  ln -s "$T/scratch/a/b/c/d" "$NEST/esc"
  ln -s "$MAIN/sub" "$NEST/sl"
  # Each leaves the shell back in the lane, where ../../../ is the checkout.
  # popd returns to the directory pushd left (#385), the lane, so these are judged from there.
  for c in "pushd d1/d2/d3 && popd && rm -rf ../../../src" "pushd d1/d2/d3; popd; echo x > ../../../README"; do
    expect deny Bash "$c" "$NEST" agent-3 "orchestrator's checkout"
  done
  for c in "pushd d1/d2/d3 && pushd && rm -rf ../../../src" "pushd d1/d2/d3 && pushd +1 && rm -rf ../../../src" \
    "pushd d1/d2/d3 && pushd -n d1 && rm -rf ../../../src" "cd d1 && cd - && rm -rf ../../../src" \
    "popd && cd d1 && rm -rf x" "popd && find . -delete" "popd && git -C . commit -m x"; do
    expect deny Bash "$c" "$NEST" agent-3 "the working directory is unknown after"
  done
  # A ~N, ~+N or ~- target, or one the hook cannot expand ($OLDPWD, $(dirs …)), is the stack again.
  for c in "pushd d1/d2/d3 && cd ~1 && rm -rf ../../../src" "pushd d1/d2/d3 && cd ~+1 && rm -rf ../../../src" \
    "pushd d1/d2/d3 && pushd ~1 && rm -rf ../../../src" "cd d1/d2/d3 && cd ~- && rm -rf ../../../src" \
    'cd d1/d2/d3 && cd $OLDPWD && rm -rf ../../../src' 'pushd d1/d2/d3 && cd "$(dirs -l +1)" && rm -rf ../../../src'; do
    expect deny Bash "$c" "$NEST" agent-3 "the working directory is unknown after"
  done
  # A plain ~ or ~/x target is known: judged as that path (outside the lane), not as lost.
  for c in "cd ~ && rm -rf x" "cd ~/x && rm -rf y"; do
    expect deny Bash "$c" "$NEST" agent-3 "outside the lane worktree"
  done
  # bash takes the last of -L/-P, zsh takes -P: the hook cannot know which the shell runs.
  for c in "cd -P -L sl/.. && rm -rf src" "cd -PL esc/../../../.. && rm -rf src" "cd -L -P sl/.. && rm -rf src"; do
    expect deny Bash "$c" "$NEST" agent-3 "the working directory is unknown after"
  done
  # A deletion before popd, an absolute path after it, or a cd to an absolute path stays allowed.
  for c in "pushd src && rm -rf build && popd" "pushd d1 && popd && rm -rf $NEST/src/build" \
    "pushd d1 && popd && cd $NEST && rm -rf src/build" "popd && echo x > $NEST/f" \
    "cd d1 && rm -rf d2/x && echo x > f" "pushd d1/d2/d3 && rm -rf x"; do
    expect allow Bash "$c" "$NEST" agent-3
  done
  done_
}
