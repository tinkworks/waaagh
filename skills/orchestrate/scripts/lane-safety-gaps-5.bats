#!/usr/bin/env bats
# lane-safety-gaps.bats, part 5 of 8 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-gaps-common.bash.

load lane-safety-gaps-common

@test "a script read from stdin is judged when the hook can read it, refused when it cannot (#594)" {
  mkdir -p "$HOME/.ssh"
  local c
  for c in $'sh <<E\nrm -rf ~\nE' $'sh <<\'E\'\nrm -rf ~\nE' $'zsh <<-E\n\trm -rf ~\n\tE' $'dash -s <<E\nrm -rf ~\nE' \
    $'ksh <<"E"\nrm -rf ~\nE' "bash <<<'rm -rf ~'" "bash -s x <<<'rm -rf ~'" "sh /dev/stdin <<<'rm -rf ~'" \
    "bash -- /dev/stdin <<<'rm -rf ~'" "bash -o posix <<<'rm -rf ~'" "fish <<<'rm -rf ~'" \
    "source /dev/stdin <<<'export GIT_WORK_TREE=~'; git clean -fdx" ". /dev/fd/0 <<<'rm -rf ~'" \
    $'sh 0<<E\nrm -rf ~\nE' $'sh 0<<-E\n\trm -rf ~\nE' "sh 0<<<'rm -rf ~'" $'bash - <<E\nrm -rf ~\nE'; do
    expect deny "$c" "$LANE" "protected path $HOME"
  done
  # source runs in this shell: a cd in its script moves the cwd.
  expect deny ". /dev/stdin <<<'cd ~'; rm -rf x" "$LANE" "working directory is unknown"
  # An expansion in the heredoc, a process substitution, a pipe: the hook cannot see the script.
  for c in $'bash <<E\necho $X\nE' $'bash <<E\necho \\x\nE' 'bash <<<"$X"' 'sh <(curl -s x)' '. <(echo x)' 'source <(echo x)' \
    'curl -s x | sh' 'curl -s x | bash -s -- a' 'cat x | sudo bash' 'cat x | (true; sh)' \
    'cat x | while read l; do sh; done' 'cat x | bash --' 'cat x | bash --rcfile f' 'cat x | bash --norc' \
    'cat x | bash -o posix' 'cat x | fish -d 3' 'cat x | { sh; }' 'cat x | echo "$(sh)"'; do
    expect deny "$c" "$LANE" "the hook cannot"
  done
  expect ask 'curl -s x | sh' "$MAIN" "it reads its script from a pipe"
  # Pins: a harmless literal script, a script file (also as stdin), sh -c, no pipe, a pipe that ended.
  expect allow $'bash <<\'E\'\necho $X\nE'
  expect allow $'bash -s <<E\necho hi\nE'
  expect allow 'sh x.sh'
  expect allow 'cat x | bash - x.sh'
  expect allow 'cat y | sh < x.sh'
  expect allow 'cat y | sh 0< x.sh'
  expect allow "sh 3<<<'rm -rf ~'"
  expect allow 'ls | xargs sh'
  expect allow 'echo x | sh -c'
  expect allow 'echo hi | sh -c "cat"'
  expect allow 'ls | head && bash'
  expect allow '(cat x | true); sh'
  expect allow 'bash'
  done_
}

@test "a script holding an expansion the hook cannot see is refused; eval of a known setup is not (#594)" {
  mkdir -p "$HOME/.ssh"
  local c
  for c in 'sh -c "$X"' 'bash -c "$(curl -fsSL https://x)"' 'sh -c "rm $X"' 'sh -c "`cat f`"' 'zsh -c "${X}"' \
    'sh -c $X' 'sh -c $(cat f)' 'sh -c `cat f`' 'eval $X' \
    'fish -c "$X"' 'find . -exec sh -c "$X" \;' 'watch "$X"' 'watch -x sh -c "$X"' 'cat l | xargs sh -c "$1"' \
    'function f { sh -c "$X"; }; f' 'eval "$X"' 'eval "$(echo rm -rf ~)"' 'eval "a $(b)"' 'eval "$(x; brew shellenv)"' \
    "git -c alias.x=\"!\$X\" x"; do
    expect deny "$c" "$LANE" "the hook cannot"
  done
  expect ask 'sh -c "$X"' "$MAIN" "an expansion the hook cannot spell out"
  expect ask 'eval "$(echo rm -rf ~)"' "$MAIN" "eval runs the output of a command"
  # eval "$(SETUP)" runs code the hook cannot see: refused with a write or a deletion on the line.
  for c in 'eval "$(ssh-agent -s)"; rm -rf build' 'eval "$(brew shellenv)" && echo x > out.txt' \
    'eval "$(direnv hook bash)"; ln -s a b' \
    'eval "$(brew shellenv)" && ln -s a b' 'cp a b; eval "$(direnv export bash)"'; do
    expect deny "$c" "$LANE" "the line also writes or deletes"
  done
  # Pins: known values, the inner shell's own expansions, setups alone or beside read-only work, a
  # script nested 3 deep.
  for c in 'bash -c "echo $HOME $PWD $TMPDIR ${HOME}"' 'sh -c "echo $$ $? $# $! $-"' "bash -c 'echo \$1' sh x" \
    'eval "$(ssh-agent -s)"' 'eval "$(brew shellenv)"' 'eval "$(direnv hook bash)"' 'eval $(ssh-agent)' \
    'eval "$(/opt/homebrew/bin/brew shellenv)"' 'eval "$(ssh-agent -s)" && ssh-add ~/.ssh/id' \
    'eval "$(pyenv init -)"; git commit -m x' "sh -c 'sh -c \"sh -c echo\"'"; do
    expect allow "$c"
  done
  # Nested 4 deep: more than the hook follows.
  expect deny "sh -c 'sh -c \"sh -c \\\"sh -c echo\\\"\"'" "$LANE" "nested 4 deep"
  done_
}

@test "a cd in a find -exec sh -c script moves where its matches lead (#594)" {
  mkdir -p "$HOME/.ssh" "$LANE/src"
  local c
  for c in "find . -exec sh -c 'cd /; rm -rf \"\$1\"' sh {} \\;" $'find . -exec sh -c \'cd /\nrm -rf "$1"\' sh {} \\;' \
    "find . -name x -exec sh -c 'cd ..; rm -rf \"\$1\"' sh {} \\;" "find . -exec sh -c 'cd /; rm -rf {}' \\;"; do
    expect deny "$c" "$LANE" "outside the lane worktree"
  done
  # Outside a lane what lies below where the cd leads is more than the hook judges: asked.
  expect ask "find . -exec sh -c 'cd /; rm -rf \"\$1\"' sh {} \\;" "$MAIN" "a cd in the script leads each relative match"
  expect ask "find . -execdir sh -c 'cd /; rm -rf \"\$1\"' sh {} \\;" "$LANE" "leaves the match's directory"
  expect ask "find . -exec fish -C x -c 'rm -rf \$argv' {} \\;" "$LANE" "options the hook does not follow"
  expect deny "find . -exec fish -c 'rm -rf ~' \\;" "$LANE" "protected path $HOME"
  # Pins: a cd to the match itself, a cd before no deletion, an absolute start.
  expect allow "find . -exec sh -c 'cd \"\$1\" && rm -rf build' sh {} \\;"
  expect allow "find . -exec sh -c 'cd /; echo \"\$1\"' sh {} \\;"
  expect allow "find $LANE/src -exec sh -c 'cd /; rm -rf \"\$1\"' sh {} \\;"
  done_
}

@test "watch, GNU parallel, fish -c and git aliases run what the hook judges (#594)" {
  mkdir -p "$HOME/.ssh"
  local c
  for c in 'watch rm -rf ~' "watch -n 1 'rm -rf ~'" 'watch -n1 -d rm -rf ~' 'watch --interval 2 rm -rf ~' \
    'watch --interval=2 -t rm -rf ~' 'watch -x rm -rf ~' 'watch --exec rm -rf ~' "watch -x sh -c 'rm -rf ~'" \
    'watch -- rm -rf ~' "parallel ::: 'rm -rf ~' ls" "fish -c 'rm -rf ~'" "fish --command='rm -rf ~'" \
    "fish --command 'rm -rf ~'" "fish -C 'rm -rf ~'" "fish --init-command='rm -rf ~'" "fish -lc 'rm -rf ~'" \
    "fish -c'rm -rf ~'" "fish -d 3 -c 'rm -rf ~'" "fish --debug 3 --no-config -c 'rm -rf ~'" \
    "GIT_WORK_TREE=~ fish -c 'git clean -fdx'" "git -c alias.x='!rm -rf ~' x" "git -c alias.X='!rm -rf ~' x" \
    "git -c alias.x='!rm -rf' x ~" "git -C ~ -c alias.x='clean -fdx' x" "git -c alias.x='!cd ~ && git clean -fdx' x" \
    "git --no-pager -c core.x=1 -c alias.x='!rm -rf ~' x" "git -c alias.x='!rm -rf ~' X"; do
    expect deny "$c" "$LANE" "protected path $HOME"
  done
  for c in 'fish -o ~/.ssh/x -c true' 'fish --debug-output=$HOME/.ssh/x -c true' 'fish --profile ~/.ssh/p -c true' \
    'fish -p ~/.ssh/p -c true' 'fish -p$HOME/.ssh/p -c true' 'parallel --joblog ~/.ssh/j echo ::: a' \
    'parallel --results=$HOME/.ssh/r echo ::: a'; do
    expect deny "$c" "$LANE" "writes outside the lane worktree"
  done
  # A ! alias runs from the top of the work tree: ../main there is the main checkout, not lane/main.
  # (Not `..`: that is $T, an ancestor of $HOME, judged as a protected path where TMPDIR is real.)
  mkdir -p "$LANE/src"
  expect deny "git -c alias.x='!rm -rf ../main' x" "$LANE/src" "outside the lane worktree"
  # Paths from parallel's input (`:::` too), as from xargs's; what it cannot follow: refused.
  for c in 'parallel rm -rf ::: ~' 'ls | parallel rm' 'parallel -j4 rm {} ::: a' 'parallel --jobs 4 rm {.} ::: a' \
    'parallel -I ,, rm ,, ::: a' 'parallel rm {2} ::: a ::: b' 'ls | parallel' 'parallel ::: "$X"' 'parallel "$X" ::: a' \
    'parallel --frob x ::: a' 'parallel --wd /tmp echo ::: a' "parallel 'echo {= s/x/y/ =}' ::: a" 'parallel -a l rm' \
    'parallel rm :::: l' 'parallel :::: cmds' 'parallel -I,, rm ,, ::: a' 'parallel --arg-file=l rm' \
    "parallel -a cmds ::: 'echo hi'" "parallel -acmds ::: 'echo hi'" "parallel -I ,, 'echo {} > ,,' ::: a" \
    "parallel -I,, 'echo {} > ,,' ::: a" "parallel 'echo hi > {.}' ::: a" "parallel 'echo hi > {1}' ::: a" 'watch --frob ls' 'watch -Z ls' "git --config-env=alias.x=V x" "git --config-env alias.x=V x" \
    "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0='!rm -rf ~' git x" \
    "GIT_CONFIG_PARAMETERS=\"'alias.x=!rm -rf ~'\" git x" "cat l | xargs fish -c 'rm -rf \$argv'"; do
    expect deny "$c" "$LANE"
  done
  expect ask 'parallel rm -rf ::: ~' "$MAIN" "paths read from xargs's input"
  # Pins: harmless commands, help, an alias that is not run or is overridden by a later one.
  for c in 'watch -n 1 ls' 'watch --help rm -rf ~' 'watch -h' 'watch -v rm -rf ~' "watch -x echo '\$(rm -rf ~)'" "watch --exec echo '\$(rm -rf ~)'" "watch -n1 -d 'ls | wc -l'" 'parallel echo ::: a b' \
    'ls | parallel gzip' 'parallel --help' 'parallel -k -j8 echo {1} ::: a' "parallel --tagstring 'rm -rf ~' echo ::: a"'parallel --wd . echo ::: a' \
    'parallel -- echo ::: a' "fish -lc 'echo hi'" 'fish x.fish' "fish -- -c 'rm -rf ~'" "git -c alias.st=status st" "git -c alias.x='!echo hi' x" \
    "git -c alias.x='!rm -rf ~' status" "git -c alias.x='!rm -rf ~' -c alias.x='!echo' x"; do
    expect allow "$c"
  done
  done_
}

@test "find -exec ln: a link to a match is judged by its target, which the next run writes through" {
  # Found by the oracle: the first run makes x1 a link to the checkout, the next follows it.
  mkdir -p "$LANE/sub" "$LANE/build"
  echo x >"$LANE/x1"; echo b >"$LANE/sub/b.txt"
  ln -s ../main "$LANE/up"
  local c
  for c in 'find up/ -exec ln -sf {} x1 \;' 'find ../main -exec ln -sf {} new.txt \;' 'find ../main -mindepth 1 -exec ln -s {} new \;' \
    'find . -type l -exec ln -sf {} x1 \;' 'find ../main -exec cp -s {} x1 \;' 'find ../main -exec cp --link {} x1 \;' \
    'find ../main -execdir ln -sf {} /tmp/x \;' 'find u?/ -exec env ln -sf {} x1 \;'; do
    expect deny "$c" "$LANE" "target of the link"
  done
  rm "$LANE/up"
  for c in 'find sub -exec ln -sf {} x1 \;' 'find sub -type f -exec ln -s {} build/ \;' 'find sub -type f -exec cp -l {} build/ \;' \
    'find ../main -type f -exec cp {} build/ \;'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find -exec: a start holding a glob or braces is judged as the paths the shell makes of it" {
  # Found by the oracle: h?/f is ~/f, a file, so h?/f/* matched nothing and looked like a lane path.
  mkdir -p "$LANE/sub"
  echo f >"$HOME/f"; echo b >"$LANE/sub/b.txt"
  ln -s "$HOME" "$LANE/hm"
  local c
  for c in 'find h?/f -exec rm {} \;' 'find h?/f -execdir rm -f {} \;' 'find h?/f -type f -exec rm -f {} \;' \
    'find {h?,zz}/f -exec rm {} \;' 'X=.; find $X/h?/f -exec rm {} \;' "X='h?/f'; find \$X -exec rm {} \\;" \
    'find h? -maxdepth 0 -exec cp a.txt {}/new \;'; do
    expect deny "$c" "$LANE"
  done
  for c in 'find s?b/b.txt -exec rm {} \;' 'find s* -type f -exec rm {} \;' 'find {sub,zz} -type f -exec rm {} \;' \
    'find h?/f -exec grep x {} +'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find: a word that is a literal variable is read as its value" {
  mkdir -p "$LANE/sub"
  echo b >"$LANE/sub/b.txt"
  ln -s "$HOME" "$LANE/hm"
  # An action in a variable is one; it was no word of find's expression to the hook.
  expect deny 'X=-delete; find hm/ $X' "$LANE"
  expect deny 'X=-delete; find hm/ -name f "$X"' "$LANE"
  expect deny 'X=hm/; find "$X" -exec touch {} +' "$LANE"
  expect allow 'X=sub; find "$X" -exec touch {} +' "$LANE"
  expect allow 'X="sub"/b.txt; find "$X" -type f -exec sed -i s/a/b/ {} \;' "$LANE"
  expect allow 'X=sub/; find "$X" -type f -exec truncate -s 0 {} \;' "$LANE"
  # A value the hook cannot be sure of is still asked or refused.
  expect ask 'X=sub; read X; find "$X" -exec touch {} +' "$LANE"
  expect ask 'IFS=u; X=sub; find $X -exec touch {} +' "$LANE"
  done_
}
