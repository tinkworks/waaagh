#!/usr/bin/env bats
# lane-safety-gaps.bats, part 6 of 8 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-gaps-common.bash.

load lane-safety-gaps-common

@test "GIT_WORK_TREE=~ is home after git -C, and dash and ksh children reach their git clean (#594)" {
  mkdir -p "$HOME/.ssh"
  expect deny "GIT_WORK_TREE=~ sh -c 'git -C . clean -fdx'" "$LANE" "git clean ~/*: protected path $HOME"
  expect deny 'GIT_WORK_TREE=$HOME git -C src clean -fdx' "$LANE" "git clean \$HOME/*: protected path $HOME"
  expect deny "GIT_WORK_TREE=~ dash -c 'git clean -fdx'" "$LANE" "protected path $HOME"
  expect deny "GIT_WORK_TREE=~ ksh -c 'git clean -fdx'" "$LANE" "protected path $HOME"
  expect allow "GIT_WORK_TREE=src dash -c 'git clean -fdx'"
  done_
}

@test "\$\"...\" is read as zsh reads it, \$ then a double-quoted string, and refused for bash (#594)" {
  local c d
  # zsh (the shell the Bash tool runs) reads $"HOME" as the text $HOME, which eval expands.
  for d in "$LANE" "$MAIN"; do
    for c in "eval 'rm -rf '\$\"HOME\"" "sh -c 'rm -rf '\$\"HOME\"" "eval rm -rf \$\"{HOME}\"" "bash -c 'rm -rf '\$\"HOME\""; do
      expect deny "$c" "$d" "protected path $HOME"
    done
  done
  # bash reads $"rm -rf ~" as "rm -rf ~": refused, denied in a lane and asked outside.
  for c in "sh -c \$\"rm -rf ~\"" "echo \$\"hi\"" "sh -c 'echo \$\"hi\"'"; do
    expect deny "$c" "$LANE" "bash reads"
  done
  expect ask "echo \$\"hi\"" "$MAIN" "bash reads"
  # Pins: a $ that ends a double-quoted string, $$ before a quote, $'...' and a quoted $" stay allowed.
  for c in "echo \"a\$\"b" "echo \$\$\"x\"" "echo \$'a\\tb'" "grep '\$\"' f" "echo \"cost: \$\""; do
    expect allow "$c"
  done
  done_
}

@test "a git ! alias is judged where git runs it: after -C, and in a work tree given (#594)" {
  mkdir -p "$HOME/.ssh" "$LANE/src"
  local c
  for c in "git -C ~ -c alias.x='!rm -rf .ssh' x" "git --work-tree ~ -c alias.x='!rm -rf .ssh' x" \
    "git --work-tree=\$HOME -c alias.x='!rm -rf .ssh' x" "GIT_WORK_TREE=~ git -c alias.x='!rm -rf .ssh' x" \
    "export GIT_WORK_TREE=~; git -c alias.x='!rm -rf .ssh' x" "git -C src -C ~ -c alias.x='!rm -rf .ssh' x"; do
    expect deny "$c" "$LANE" "protected path $HOME/.ssh"
  done
  expect deny "git -C ~ -c alias.x='!git clean -fdx' x" "$LANE" "protected path $HOME"
  expect deny "git -C .. -c alias.x='!rm -rf main' x" "$LANE" "outside the lane worktree"
  # A git dir moves the work tree; a -C or work tree the hook cannot spell out: refused.
  for c in "git --git-dir=.git -c alias.x='!ls' x" "git --git-dir .git -c alias.x='!ls' x" \
    "GIT_DIR=.git git -c alias.x='!ls' x" "git -C \"\$X\" -c alias.x='!ls' x" "git --work-tree \"\$X\" -c alias.x='!ls' x"; do
    expect deny "$c" "$LANE" "cannot tell which directory git runs it in"
  done
  expect ask "git --git-dir=.git -c alias.x='!ls' x" "$MAIN" "cannot tell which directory"
  # Pins: an alias that stays inside the lane, from it or below it, is allowed.
  for c in "git -c alias.x='!git status' x" "git -C src -c alias.x='!git status' x" \
    "git -C src -c alias.x='!rm -rf build' x" "git --work-tree . -c alias.x='!git status' x" \
    "git -C src -c alias.st=status st"; do
    expect allow "$c"
  done
  expect allow "git -C ~ -c alias.x='!git status' x" "$MAIN"
  done_
}

@test "git -c core.worktree= names a work tree: git clean, reset --hard and checkout are judged there (#609)" {
  mkdir -p "$HOME/.ssh" "$LANE/src"
  # git 2.54 reads core.worktree from the config file only, so it cleans the cwd: both are judged.
  expect deny 'git -c core.worktree=~ clean -fdx' "$LANE" "git clean ~/*: protected path $HOME"
  expect deny "git -c core.worktree=$HOME clean -fdx" "$MAIN" "protected path $HOME"
  expect deny "git -c CORE.WORKTREE=$MAIN clean -fd" "$LANE" "git clean $MAIN/*: outside the lane worktree"
  expect deny "git -c core.bare=false -c core.worktree=$HOME/.ssh clean -fdx" "$LANE" "protected path $HOME"
  expect deny "git -C src -c core.worktree=$MAIN clean -fdx" "$LANE" "outside the lane worktree"
  # A forbidden root as the work tree of reset --hard and checkout, as --work-tree already is.
  export WAAAGH_LANE_FORBID="$MAIN"
  expect deny "git -c core.worktree=$MAIN reset --hard" "$LANE" "orchestrator's checkout $MAIN"
  expect deny "git -c core.worktree=$MAIN checkout -- ." "$LANE" "orchestrator's checkout $MAIN"
  expect deny "git --work-tree=$MAIN reset --hard" "$LANE" "orchestrator's checkout $MAIN"
  unset WAAAGH_LANE_FORBID
  # The owner's own worktree session: asked.
  unregister_lane
  expect ask "git -c core.worktree=$MAIN clean -fd" "$LANE" "outside the lane worktree"
  register_lane "$LANE"
  # Pins: read-only commands, other -c keys, core.bare alone (it moves no work tree), the lane itself.
  expect allow 'git -c core.worktree=. status'
  expect allow 'git -c core.bare=false status'
  expect allow 'git -c core.bare=true clean -fdx'
  expect allow 'git -c user.name=x -c color.ui=never clean -fdx'
  expect allow "git -c core.worktree=$LANE/src clean -fdx"
  expect allow 'git -c core.worktree=. reset --hard'
  done_
}

@test "a .git git finds itself, in a cd target or the cwd, is followed to its work tree (#609)" {
  mkdir -p "$HOME/.ssh" "$LANE/x/sub" "$LANE/m" "$LANE/src"
  # x/.git is a gitfile to a git dir whose core.worktree is ~; y is a repository whose own is ~.
  git init -q --bare "$T/evil.git"
  git -C "$T/evil.git" config core.bare false
  git -C "$T/evil.git" config core.worktree "$HOME"
  printf 'gitdir: %s\n' "$T/evil.git" >"$LANE/x/.git"
  git init -q "$LANE/y"
  git -C "$LANE/y" config core.worktree "$HOME"
  expect deny 'cd x && git clean -fdx' "$LANE" "git clean $HOME/*: protected path $HOME"
  expect deny 'cd x/sub && git clean -fdx' "$LANE" "protected path $HOME"
  expect deny 'git -C x clean -fdx' "$LANE" "protected path $HOME"
  expect deny 'git -C x/sub clean -fd' "$LANE" "protected path $HOME"
  expect deny 'git clean -fdx' "$LANE/x" "protected path $HOME"
  expect deny 'cd y && git clean -fdx' "$LANE" "protected path $HOME"
  expect deny "cd $LANE/x && git clean -fdx" "$MAIN" "protected path $HOME"
  # A work tree outside the lane: denied in the lane, asked in the owner's own worktree session;
  # reset --hard and checkout through a forbidden root too.
  git init -q --bare "$T/orch.git"
  git -C "$T/orch.git" config core.bare false
  git -C "$T/orch.git" config core.worktree "$MAIN"
  printf 'gitdir: %s\n' "$T/orch.git" >"$LANE/m/.git"
  expect deny 'cd m && git clean -fdx' "$LANE" "git clean $MAIN/*: outside the lane worktree"
  export WAAAGH_LANE_FORBID="$MAIN"
  expect deny 'cd m && git reset --hard' "$LANE" "orchestrator's checkout $MAIN"
  expect deny 'git -C m checkout -- .' "$LANE" "orchestrator's checkout $MAIN"
  unset WAAAGH_LANE_FORBID
  unregister_lane
  expect ask 'cd m && git clean -fdx' "$LANE" "outside the lane worktree"
  register_lane "$LANE"
  # A gitfile the hook cannot follow (to another gitfile) is refused.
  printf 'gitdir: %s\n' "$LANE/x/.git" >"$LANE/src/.git"
  expect deny 'cd src && git clean -fdx' "$LANE" "git dir $LANE/src/.git"
  rm "$LANE/src/.git"
  # Pins: the lane's own gitfile, below it, a repository of its own in the lane, the main checkout.
  git init -q "$LANE/z"
  expect allow 'git clean -fdx'
  expect allow 'cd src && git clean -fdx'
  expect allow 'cd z && git clean -fdx'
  expect allow 'cd x && git status'
  expect allow 'cd x && git clean -n'
  expect allow 'git clean -fdx' "$MAIN"
  done_
}

@test "direnv exec and mise exec are judged as the command they run, in eval \"\$(...)\" too (#609)" {
  mkdir -p "$HOME/.ssh"
  local c
  for c in 'direnv exec / rm -rf ~' 'direnv exec . rm -rf ~/.ssh' 'mise exec -- rm -rf ~' 'mise x -- rm -rf ~' \
    'mise exec node@20 python@3 -- rm -rf ~' 'mise exec -j 2 --raw -- rm -rf ~' "mise exec -c 'rm -rf ~'" \
    'rtx exec -- rm -rf ~' 'sudo direnv exec . rm -rf ~' 'direnv exec . mise exec -- rm -rf ~' \
    'direnv exec . sh -c "rm -rf ~"' 'find . -exec direnv exec . rm -rf ~ \;' 'find . -exec mise exec -- rm -rf ~ \;' \
    'eval "$(direnv exec / rm -rf ~)"' 'eval "$(mise exec -- rm -rf ~)"' 'cat l | xargs direnv exec . rm -rf ~'; do
    expect deny "$c" "$LANE" "protected path $HOME"
    expect deny "$c" "$MAIN" "protected path $HOME"
  done
  # Their output run by eval is no environment setup: refused.
  expect deny 'eval "$(direnv exec . echo rm -rf ~)"' "$LANE" "\$(direnv exec ...)"
  expect ask 'eval "$(mise exec -- ./gen.sh)"' "$MAIN" "\$(mise exec ...)"
  # Writes they run are judged as well, and options the hook cannot follow are refused.
  expect deny 'direnv exec . cp x ~/.bashrc' "$LANE" "writes outside the lane worktree"
  expect deny 'mise exec --cd / -- ls' "$LANE" "mise exec --cd"
  expect deny 'mise exec --frobnicate -- ls' "$LANE" "mise exec --frobnicate"
  expect deny 'mise exec node@20 rm -rf ~' "$LANE" "no -- before the command"
  # Pins: what they run here is harmless, and the setups eval reads stay allowed.
  for c in 'direnv exec . make' 'direnv exec /tmp ls' 'mise exec -- node -v' 'mise exec node@20 -- node -v' \
    'mise x -- npm test' "mise exec -c 'make test'" 'mise exec --help' 'eval "$(direnv export bash)"' \
    'eval "$(mise activate bash)"' 'direnv allow' 'mise install' 'mise exec -- rm -rf build'; do
    expect allow "$c"
  done
  done_
}

@test "a command named by an expansion the hook cannot spell out is refused; a literal set on the line is judged (#609)" {
  mkdir -p "$HOME/.ssh"
  local c
  # A literal set earlier on the line: judged as the words it splits into.
  for c in 'X="rm -rf ~"; $X' 'X="rm -rf ~"; "$X"' 'X=rm; $X -rf ~' 'X=rm; "${X}" -rf ~' 'X="rm -rf"; $X ~/.ssh'; do
    expect deny "$c" "$LANE" "protected path $HOME"
  done
  # Unknown, or not a plain literal: refused (asked outside a lane). `$EDITOR file` too: an editor
  # writes, and the hook cannot prove it does not.
  for c in '$X -rf ~' '"$X" -rf ~' '${X} -rf ~' '$X' '$(echo rm) -rf ~' '`echo rm` -rf ~' 'sudo $X -rf ~' \
    'cat l | xargs $X' '${X:-/bin/rm} -rf ~' 'X=rm; Y=$X; $Y -rf ~' 'X="rm *"; $X' 'X=ls; X=rm; $X -rf ~' \
    '$EDITOR notes.txt' 'X=rm; sh -c "$X -rf ~"' 'f() { $1 -rf ~; }' 'nice "$@"' 'x/$X -rf ~'; do
    expect deny "$c" "$LANE"
  done
  expect deny '$X -rf build' "$LANE" "the command is named by an expansion the hook cannot spell out"
  expect ask '$X -rf build' "$MAIN" "the command is named by an expansion the hook cannot spell out"
  expect ask '$EDITOR notes.txt' "$MAIN" "named by an expansion"
  # Pins: a harmless literal, a known name after a path the hook cannot spell, $HOME it can.
  for c in 'X=ls; $X' 'X=ls; "$X" -la' 'X="git status"; $X' 'X=rm; $X -rf build' '$VENV/bin/python x.py' \
    '"$HOME"/bin/tool --help' 'echo $X' 'cat "$X"'; do
    expect allow "$c"
  done
  done_
}

@test "xargs: chmod -R, tar -C and git -C ... reset --hard through its input are judged (#609)" {
  local c
  for c in 'cat l | xargs chmod -R 000' 'cat l | xargs -I{} chmod -R 000 {}' 'cat l | xargs chown -R me' \
    'cat l | xargs chmod --recursive u+w' 'cat l | xargs -I{} tar -C {} -xf a.tar' \
    'cat l | xargs -I{} tar --directory={} -xf a.tar' 'cat l | xargs -I{} tar -xzC {} -f a.tar' 'cat l | xargs tar -xf a.tar -C' \
    'cat l | xargs -I{} git -C {} reset --hard' 'cat l | xargs -I{} git --work-tree={} checkout -- .' \
    'cat l | xargs -I{} git --git-dir={}/.git reset --hard' 'cat l | xargs -I{} env GIT_WORK_TREE={} git reset --hard' \
    'cat l | xargs -I{} git -c core.worktree={} restore .' \
    "cat l | xargs -I{} sh -c 'git -C {} reset --hard'" "cat l | xargs -n1 sh -c 'chmod -R 000 \"\$0\"'" \
    "cat l | xargs -I{} sh -c 'tar -C {} -xf a.tar'"; do
    expect deny "$c" "$LANE" "xargs"
  done
  unregister_lane
  expect ask 'cat l | xargs chmod -R 000' "$LANE" "xargs chmod -R"
  register_lane "$LANE"
  # Pins: no -R, literal directories, read-only git, and outside a lane (as xargs tee).
  for c in 'printf "%s\n" a b | xargs chmod 644' 'cat l | xargs -I{} chmod 644 {}' 'cat l | xargs tar -C out -xf' \
    'cat l | xargs -I{} git -C {} status' 'cat l | xargs -I{} git -C {} log -1' 'cat l | xargs git -C src reset --hard' \
    'cat l | xargs -I{} git checkout -- {}' 'chmod -R u+w src'; do
    expect allow "$c"
  done
  expect allow 'cat l | xargs chmod -R 000' "$MAIN"
  done_
}

@test "a wrapper whose words run out is refused, not a crash (#609 review)" {
  local c
  for c in 'direnv exec; rm -rf ~' 'rm -rf ~; direnv exec' 'direnv exec && rm -rf ~' 'sudo direnv exec; rm -rf ~' \
    'mise exec -j; rm -rf ~' 'mise exec -E; rm -rf ~' 'mise x --jobs; rm -rf ~' 'cat l | xargs mise exec -j; rm -rf ~' \
    'timeout; rm -rf ~' 'cat l | xargs -I; rm -rf ~'; do
    expect deny "$c" "$LANE" "rm -r ~: protected path $HOME"
    expect deny "$c" "$MAIN" "rm -r ~: protected path $HOME"
  done
  expect deny 'cat l | xargs direnv exec' "$LANE" "direnv exec: it names no directory or command"
  expect deny 'cat l | xargs -I' "$LANE" "a wrapper is missing an option's value or the command it runs"
  done_
}

@test "direnv exec WORD runs WORD when it is no directory: both readings are judged (#609 review)" {
  local c
  for c in 'direnv exec /bin/rm -rf ~' "direnv exec /bin/sh -c 'rm -rf ~'" 'find . -exec direnv exec /bin/rm -rf ~ \;'; do
    expect deny "$c" "$LANE" "rm -r ~: protected path $HOME"
    expect deny "$c" "$MAIN" "rm -r ~: protected path $HOME"
  done
  expect deny 'cat l | xargs direnv exec /bin/rm -rf' "$LANE" "xargs rm -r"
  expect deny 'direnv exec "$D" rm -rf build' "$LANE" "direnv runs this word as the command"
  expect deny 'find . -exec direnv exec nosuch ls \;' "$LANE" "find -exec direnv exec nosuch"
  # Pins: a directory, then a harmless command, in either reading.
  for c in 'direnv exec . make' 'direnv exec /tmp ls' 'find . -exec direnv exec /tmp ls \;' 'direnv exec /usr/bin/true x'; do
    expect allow "$c"
  done
  done_
}
