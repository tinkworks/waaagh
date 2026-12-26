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
  expect allow 'ls | tail && bash'
  expect allow '(cat x | true); sh'
  expect allow 'bash'
  done_
}

@test "code from a program's output is refused through < <(), xargs and a bare interpreter; data is not (#890)" {
  local c
  for c in 'sh < <(gh api x)' 'bash -s 0< <(gh api x)' 'python3 < <(gh api x)' 'python3 <(gh api x)'; do
    expect ask "$c" "$MAIN" "a script made by a process substitution"
    expect deny "$c" "$LANE" "a script made by a process substitution"
  done
  for c in 'gh api x | xargs -0 sh -c' 'gh api x | xargs bash -lc' "gh api x | xargs -I{} sh -c '{}'" "gh api x | xargs sh -c '\$0'" \
    "gh api x | xargs sh -c '\"\$@\"' _" "gh api x | xargs -I{} sh -c 'eval \"{}\"'" 'gh api x | xargs python3 -c' \
    'gh api x | xargs -0 node -e' 'gh api x | xargs perl -ne' 'gh api x | xargs php -r' \
    "gh api x | xargs -I{} python3 -c '{}'" "gh api x | xargs -I{} python3 -Ic'{}'" "gh api x | xargs -I{} node -e '{}'" \
    "gh api x | xargs -I{} node --eval='{}'" "gh api x | xargs -I% perl -ne '%'" "gh api x | xargs -I{} php -r '{}'" \
    "gh api x | xargs -I{} sh -c 'python3 -c \"{}\"'" "gh api x | xargs sh -c 'ruby -e \"\$0\"'" \
    "gh api x | xargs bash -c 'a=(\"\$@\"); \"\$@\"' _" "gh api x | xargs sh -c 'case x in a) ;; esac; \"\$0\"'" \
    "gh api x | xargs sh -c 'case x in a) ;; esac | \"\$0\"'" "gh api x | xargs sh -c '(case x in a) ;; esac || \"\$0\")'" \
    "gh api x | xargs sh -c '(echo \";;\" | \"\$0\")'"; do
    expect ask "$c" "$MAIN" "read from"
    expect deny "$c" "$LANE" "read from"
  done
  for c in 'gh api x | python3' 'gh api x | python3 -' 'gh api x | python3 -I -W ignore -' 'gh api x | python3.12' 'gh api x | /usr/bin/python3' \
    'gh api x | env python3' 'gh api x | (true; python3)' 'gh api x | node' 'gh api x | node --input-type=module' 'gh api x | node -r m -' \
    'gh api x | perl' 'gh api x | perl -w /dev/stdin' 'gh api x | ruby -' 'gh api x | php' 'gh api x | python3 --'; do
    expect ask "$c" "$MAIN" "reads its script from a pipe"
    expect deny "$c" "$LANE" "reads its script from a pipe"
  done
  # parallel's commands are on the line: judged as such.
  expect deny "parallel {} ::: 'rm -rf $MAIN'" "$LANE"
  expect deny 'gh api x | parallel {}' "$LANE" "read from"
  # perl -i's own write check stays beside the stdin one.
  expect deny "perl -pi -e s/a/b/ $MAIN/f" "$LANE" "perl -i"
  # Pins: a script, a module or code on the line makes the pipe data; a file and a heredoc as before.
  for c in "gh api x | python3 -c 'print(1)'" "gh api x | python3 -Ic 'print(1)'" 'gh api x | python3 x.py' 'gh api x | python3 -W ignore x.py' \
    'gh api x | python3 -m json.tool' "gh api x | node -e '1'" "gh api x | node -pe '1'" 'gh api x | node x.js' \
    "gh api x | perl -lane 'print'" "gh api x | perl -0777 -ne 'print'" "gh api x | perl -MJSON -e '1'" "gh api x | ruby -rjson -e '1'" \
    "gh api x | php -r '1;'" "python3 -c 'print(1)' < <(gh api x)" 'python3 - < x.py' 'cat y | python3 < x.py' 'python3 --version | cat' 'python3' \
    $'gh api x | python3 - <<\'E\'\nprint(1)\nE' 'gh api x | xargs python3 x.py' "ls | xargs python3 -c 'print(1)'" \
    "ls | xargs bash -c 'a=(\"\$@\"); echo \"\${#a[@]}\"' _" "ls | xargs bash -c 'a+=( \$@ ); echo' _" \
    "ls | xargs sh -c 'case x in a) echo a ;; \"\$0\") echo b ;; y | \"\$1\") echo c ;; esac'" \
    'parallel {} ::: ./a.sh ./b.sh' 'parallel ::: ./a.sh' "ls | xargs -I{} python3 -c 'print(1)' {}" \
    "gh api x | xargs -I{} sh -c 'echo {}'" "gh api x | xargs -n1 sh -c 'echo \"\$0\"'" 'bash x.sh < <(gh api x)' 'ls | tail && python3'; do
    expect allow "$c"
  done
  done_
}

@test "xargs input that is data and parallel's commands on the line are allowed; the same input run is not (#890)" {
  local c
  mkdir -p "$HOME/.ssh"
  # Arithmetic, arrays, case patterns and [[ ]], on one line or several.
  for c in "ls | xargs -n1 bash -c 'echo \$(( \$0 + 1 ))'" "ls | xargs -n1 sh -c 'echo \"\$(( (\$0 + 1) * 2 ))\"'" \
    "ls | xargs -n1 bash -c '(( \$0 % 2 )) && echo odd'" "ls | xargs -n1 bash -c 'for ((i=0;\$0-i;i++)); do echo; done'" \
    $'ls | xargs bash -c \'a=(\n"$@"\n); echo "${#a[@]}"\' _' $'ls | xargs bash -c \'a=(x # c)\n  "$1"\n); echo\' _' \
    $'ls | xargs sh -c \'case x in\na) echo a ;;\n"$1") echo b ;;\nesac\' _' $'ls | xargs sh -c \'case x in ("$0" | "$1") echo ;; esac\'' \
    "ls | xargs sh -c 'case x in a) ;; \"a\"|\"\$1\") echo ;; esac' _" "ls | xargs -n1 bash -c '[[ -f x && \"\$0\" != y ]] && echo'" \
    'ls | xargs -n1 bash run.sh -c' 'ls | xargs -n1 fish run.fish -c' 'ls | xargs -n1 bash -- run.sh -c' \
    'parallel {1} {2} ::: ./a.sh ./b.sh ::: x y' 'parallel {} ::: ./a.sh ::: x y' 'parallel -I% % ::: ./a.sh' 'parallel {.} ::: ./a.sh' \
    "parallel bash -c ::: 'echo 1'" "parallel bash -c {1} _ {2} ::: \"echo 'a b'\" ::: x" "parallel python3 -c ::: 'print(1)'" \
    'parallel {2} {1.} ::: x ::: ./a.sh' 'parallel -N2 {1} {2} ::: ./a.sh x ./b.sh y'; do
    expect allow "$c"
    expect allow "$c" "$MAIN"
  done
  # The same input as a command, beside or inside such a place; sh may read (( )) as subshells.
  for c in "ls | xargs bash -c '(( 1 )) && \"\$0\"'" "ls | xargs bash -c '((\"\$0\") )'" "ls | xargs bash -c '((\"\$0\"); echo)'" \
    "ls | xargs bash -c 'echo \$((\"\$0\") )'" "ls | xargs dash -c '((\"\$0\"))'" "ls | xargs bash -c '[[ a ]] && \"\$0\"'" \
    $'ls | xargs bash -c \'case x in\na) "$0" ;;\nesac\'' $'ls | xargs bash -c \'case x in\na) ;;\nesac\n"$0"\'' \
    "ls | xargs bash -c 'case x in a) (echo; \"\$0\") ;; esac'" "ls | xargs bash -c 'echo \"\$(\"\$0\")\"'" \
    $'ls | xargs bash -c \'# a=(\n"$0"\'' "ls | xargs bash -c 'echo \"a=(\"; \"\$0\"'" $'ls | xargs bash -c \'a=(x)\n"$@"\' _' \
    "ls | xargs bash -c 'run() { \"\$@\"; }; run echo \"\$0\"'" "ls | xargs -I{} fish -c 'echo a=({})'" \
    'ls | xargs fish -c' 'ls | xargs bash -c --' 'ls | xargs bash -ec -o pipefail' 'ls | parallel bash -c' 'ls | parallel {1} x'; do
    expect ask "$c" "$MAIN" "read from"
    expect deny "$c" "$LANE" "read from"
  done
  # parallel's own words are judged, whatever place they take.
  for c in "parallel {1} {2} ::: 'rm -rf' ::: ~/.ssh" "parallel {2} {1} ::: ~/.ssh ::: 'rm -rf'" "parallel {} ::: 'rm -rf' ::: \$HOME/.ssh" \
    "parallel -I% % ::: 'rm -rf ~/.ssh'" "parallel {.} ::: 'rm -rf ~/.ssh'" "parallel bash -c ::: 'rm -rf ~/.ssh'"; do
    expect deny "$c" "$MAIN" "protected path $HOME/.ssh"
  done
  expect ask 'parallel {} ::: "$X"' "$MAIN" "cannot spell out"
  expect ask 'parallel bash -c {} ::: "$X"' "$MAIN" "read from"
  done_
}

@test "a command on the line after an xargs sh -c script is judged, one from the input refused; a syntax check is allowed (#890)" {
  local c
  mkdir -p "$HOME/.ssh"
  for c in "ls | xargs -n1 sh -c '\"\$@\" || exit 255' _ ./check.sh" "ls | xargs sh -c '\"\$0\" \"\$@\" </dev/tty' vim" \
    "ls | xargs -n1 bash -c '\"\$0\" --check \"\$1\"' ./tool" "ls | xargs -I{} sh -c '\"\$1\" \"\$2\"' _ ./tool {}" \
    "ls | xargs -n1 bash -c 'set -euo pipefail; \"\$@\"' _ ./tool" "ls | xargs sh -c 'timeout 5 \"\$@\"' _ grep 'a|b;c'" \
    "ls | xargs sh -c 'shift; \"\$0\" \"\$@\"' ./tool x" "ls | xargs sh -c 'x=\$(\"\${0}\" \"\$1\"); echo \"\$x\"' ./tool" \
    "ls | xargs sh -c 'python3 -c \"\$0\" \"\$1\"' 'print(1)'" \
    'git show HEAD:x.php | php -l' 'git show HEAD:x.rb | ruby -c' 'git show HEAD:x.rb | ruby -wc -'; do
    expect allow "$c"
    expect allow "$c" "$MAIN"
  done
  # The word on the line is judged as the command it is, with its arguments; unquoted, it splits.
  for c in "ls | xargs sh -c '\"\$0\" -rf ~/.ssh' rm" "ls | xargs sh -c '\$0 ~/.ssh' 'rm -rf'" \
    "ls | xargs sh -c '\"\$@\"' _ sh -c 'rm -rf ~/.ssh'" "ls | xargs sh -c 'eval \"\$@\"' _ 'rm -rf ~/.ssh;'"; do
    expect deny "$c" "$MAIN" "protected path $HOME/.ssh"
  done
  expect ask "ls | xargs sh -c '\"\$@\"' _ rm -rf" "$MAIN" "deletes the paths read from xargs's input"
  expect ask "ls | xargs sh -c '\"\$0\" x' \"\$TOOL\"" "$MAIN" "cannot spell out"
  # The input is still the command: past the words, in their place (-I), or where the script or a
  # nested shell changes what the parameter is.
  for c in "ls | xargs sh -c '\"\$1\"' ./tool" "ls | xargs sh -c '\"\$0\" x; \"\$2\"' _ ./tool" "ls | xargs -I{} sh -c '\"\$1\"' _ {}" \
    "ls | xargs sh -c 'shift; \"\$@\"' _ ./tool" "ls | xargs sh -c 'set -- \"\$2\"; \"\$@\"' _ ./tool" \
    "ls | xargs sh -c 'run() { \"\$@\"; }; run \"\$2\"' _ ./tool" "ls | xargs sh -c '\"\$@\"' _ env" "ls | xargs sh -c '\"\$@\"' _ sh -c"; do
    expect ask "$c" "$MAIN" "read from"
    expect deny "$c" "$LANE" "read from"
  done
  # perl -c runs BEGIN blocks.
  expect ask 'gh api x | perl -c' "$MAIN" "reads its script from a pipe"
  done_
}

@test "a <(...) beside an interpreter's heredoc or file is an argument; php's words after -- are too (#890)" {
  local c
  # The program is the heredoc or the file, on either side of the <(...), or one after a >(...).
  for c in $'python3 - <(gh api x) <<\'E\'\nprint(1)\nE' $'python3 - <<\'E\' <(gh api x)\nprint(1)\nE' \
    $'python3 - <(gh api x) <(gh api y) <<\'E\'\nprint(1)\nE' $'node - <(gh api x) <<\'E\'\n1\nE' $'ruby - <(gh api x) y <<\'E\'\n1\nE' \
    $'perl - <<\'E\' <(gh api x)\n1\nE' 'python3 - < x.py <(gh api x)' 'python3 - <(gh api x) < x.py' 'python3 x.py <(gh api x)' \
    $'gh api x | python3 - <(gh api y) <<\'E\'\nprint(1)\nE' $'python3 - < <(gh api x) <<\'E\'\nprint(1)\nE' \
    $'gh api x | python3 - 2> >(tee l) <<\'E\'\nprint(1)\nE' 'gh api x | python3 2> >(tee l) x.py' $'(python3 - <(cat x (y)) <<\'E\'\n1\nE\n)' \
    'cat x | php -fa.php -- q' 'cat x | php --file=a.php -- q' "cat x | php -r 'echo 1;' -- q" "cat x | php -R 'echo 1;' -- q" \
    'git show HEAD:x.php | php -w' 'ls | xargs python3 -m'; do
    expect allow "$c"
    expect allow "$c" "$MAIN"
  done
  # With no - before it, the <(...) is the program; so is one that < reads, wherever it stands.
  for c in 'python3 -- <(gh api x)' 'python3 < x.py <(gh api x)' $'python3 <(gh api x) <<\'E\'\nprint(1)\nE' 'python3 - < <(gh api x)' \
    'python3 - <(gh api y) < <(gh api x)' $'python3 - <<\'E\' < <(gh api x)\nprint(1)\nE'; do
    expect ask "$c" "$MAIN" "a script made by a process substitution"
    expect deny "$c" "$LANE" "a script made by a process substitution"
  done
  # The pipe is still the program: no heredoc in this command, or php's words after --.
  for c in 'gh api x | python3 - <(gh api y)' $'gh api x | python3 - <(gh api y)\ncat <<E\nx\nE' 'gh api x | python3 - <(gh api y); cat <<<x' \
    'gh api x | python3 2> >(tee l)' 'curl -sS x | php -- --install-dir=bin' 'gh api x | php -- x.php' 'gh api x | php -d a=b -- q'; do
    expect ask "$c" "$MAIN" "reads its script from a pipe"
    expect deny "$c" "$LANE" "reads its script from a pipe"
  done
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

# escapes: a home and a forbidden checkout the lane's links lead to.
escapes() {
  mkdir -p "$LANE/sub" "$HOME/Library"
  echo b >"$LANE/sub/b.txt"; echo f >"$HOME/f"
  ln -s "$HOME" "$LANE/hm"; ln -s ../main "$LANE/up"
}

@test "a recorded value keeps its spelling: a last /. or /.. leads through the link (#897 review)" {
  escapes
  local v a
  for v in '$PWD/hm/.' '$PWD/hm/Library/..' '$PWD/hm//.' '$PWD/hm/./' '$PWD/hm//' '~/../lane/hm/.' "$LANE/hm/."; do
    for a in '-name f -delete' '-mindepth 1 -delete' '-delete'; do
      expect deny "X=$v; find \"\$X\" $a" "$LANE"
    done
  done
  expect deny 'D=$PWD; X=$D/hm/.; find "$X" -name f -delete' "$LANE"
  expect deny 'D=$PWD/up; X=$D/.; find $X -mindepth 1 -delete' "$LANE"
  expect allow 'X=$PWD/sub/.; find "$X" -name b.txt -delete' "$LANE"
  done_
}

@test "a brace range alone may set a name again (#897 review)" {
  escapes
  local c
  for c in 'export {W..Y}=hm/' 'declare {A..Z}=hm/' 'read {W..Y} <<<"hm/ hm/ hm/"' 'for i in 1; do export {W..Y}=hm/; done'; do
    expect deny "X=sub; $c; rm -rf \"\$X\"/f" "$LANE" "[ls-vars-moved]"
    expect deny "X=sub; $c; find \"\$X\" -exec touch {} +" "$LANE" "[ls-vars-moved]"
  done
  expect allow 'X=sub; echo {1..3}; rm -rf "$X"/f' "$LANE"
  done_
}

@test "find knows a variable only when nothing since could have set one (#897 review)" {
  escapes
  local c
  for c in 'X=sub; find "$X" -exec touch {} +' 'X="sub"/b.txt; find "$X" -type f -exec sed -i s/a/b/ {} \;' \
    'X=sub/; find "$X" -type f -exec truncate -s 0 {} \;' 'true; X=sub; echo start; find "$X" -exec touch {} +'; do
    expect allow "$c" "$LANE"
  done
  expect deny 'X=hm/; find "$X" -exec touch {} +' "$LANE"
  for c in 'X=sub; set -f; find "$X" -exec touch {} +' 'X=sub; declare ?=hm/; find "$X" -exec touch {} +' 'X=sub; read X; find "$X" -exec touch {} +' \
    'IFS=u; X=sub; find $X -exec touch {} +' 'X=sub; for i in 1 2; do find "$X" -exec touch {} +; done' 'X=sub; . ./x; find "$X" -exec touch {} +'; do
    expect ask "$c" "$LANE"
  done
  done_
}

@test "find: a word the hook cannot read is a possible action or command (#897 review)" {
  escapes
  local c
  for c in 'X=-delete; find hm/ $X' 'X=-delete; find hm/ "${X}"' "X='-name f -delete'; find hm/ \$X" "X='sub hm/'; find \$X -exec rm -rf {} +" \
    'X=rm; find hm/f -exec $X {} \;' "X='-exec rm'; find hm/f \$X {} \\;"; do
    expect deny "$c" "$LANE"
  done
  for c in 'true && X=-delete; find hm/ $X' 'declare X=-delete; find hm/ $X' "bash -c 'X=-delete; find hm/ \$X'" 'X=delete; find hm/ -$X' \
    'X=-dele; find hm/ ${X}te' 'X=-delete; find hm/ ${X:-}' 'find hm/ $1' 'find hm/ "${X[@]}"' 'find hm/ $(echo -delete)' 'find . -name f $X' \
    'true && X=rm; find hm/f -exec $X {} \;'; do
    expect deny "$c" "$LANE" "[ls-cmd-expansion]"
  done
  # A first start, a path below a variable and a test's value are no action.
  for c in 'find "$D" -name x' 'find $D/src "$D"/tests -name "$P"' 'find sub -maxdepth "$N" -newer "$F" -print' 'find $(git rev-parse --show-toplevel) -name x' \
    'find sub -exec "$B/tool" {} \;' 'find sub -exec grep "$P" {} +' "find sub -name '\$X'"; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find -H GLOB -delete is judged as the paths the glob makes (#897 review)" {
  escapes
  local c
  for c in 'find -H h? -delete' 'find -H h? -name f -delete' 'find -H {h?,sub} -mindepth 1 -delete' "X='h*'; find \$X/f -exec rm {} \\;"; do
    expect deny "$c" "$LANE"
  done
  expect allow "find s* -name '*.txt' -delete" "$LANE"
  expect allow 'find -H h? -name f' "$LANE"
  done_
}

@test "fd -x and -X are judged as find -exec is (#897 review)" {
  escapes
  local c
  for c in 'fd . hm/ -x rm' 'fd . hm/ -X rm' 'fd . hm -xrm -f' 'fd -Hx rm -f {} \; . hm/' 'fd --exec=rm . hm/' 'fd . --search-path hm -x rm' \
    'fd --base-directory=hm f --exec-batch rm' "fd f hm/ -x sh -c 'rm \"\$1\"' _ {}" 'fdfind . ../main -x ln -sf {} x1' 'fd . hm/ -x cp a.txt {//}/zz' \
    "X='-x rm'; fd . hm/ \$X" 'X=rm; fd . hm/ -x $X' 'fd . h? -x rm'; do
    expect deny "$c" "$LANE"
  done
  expect deny 'true && X=-x; fd . hm/ $X rm' "$LANE" "[ls-cmd-expansion]"
  rm "$LANE/hm" "$LANE/up"
  for c in 'fd -e txt . sub -x rm' 'fd -x wc -l' 'fd "$P" "$D" -t f' "fd -E '*.o' -t f . sub -x rm -f {}" 'fd . sub -X touch' 'fd . /etc -x grep x'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find: an option in a variable ends no list of starts (#897 second review)" {
  escapes
  local o v
  for o in -L -H -P -E -x -Lx -O3 -D -- -f '-L -x' 'sub -L' '-D x' '-f sub'; do
    for v in '$X' '"$X"' '${X}'; do
      expect deny "X='$o'; find $v ../main -type f -exec rm {} \\;" "$LANE"
    done
    expect deny "X='$o'; find \$X ~ -name f -delete" "$LANE"
  done
  for v in 'OPTS=-L; find $OPTS $HOME -name f -exec rm {} \;' 'X=-L; find -x $X sub ../main -type f -exec mv {} sub/ \;' \
    'X=-L; find $X -x ../main -type f -delete' "X='-f ../main'; find \$X -type f -delete" 'true && X=-L; find $X ../main -type f -delete' \
    'O=(-L -x); find "${O[@]}" ../main -type f -delete' 'find -Lx ../main -type f -delete' 'find -f../main -type f -delete' \
    'X=-L; find $X hm -type f -exec touch {} +' "X='x -E'; fd \$X ../main -x rm" \
    'X=-name; find $X sub up -type f -delete' 'X=-L; find $X -D ../main -type f -delete'; do
    expect deny "$v" "$LANE"
  done
  for v in 'X=-L; find $X sub -type f -delete' "X=-E; find \$X . -name '*.o' -delete" 'X=-L; find $X "$D" -name x' 'X=-x; find $X sub -exec touch {} +'; do
    expect allow "$v" "$LANE"
  done
  done_
}

@test "a value with a space is no test that keeps a start safe (#897 second review)" {
  expect deny "N='f -mindepth 1'; find . -name \"\$N\" -o -exec rm -rf $LANE {} +" "$LANE"
  expect deny "N='f -mindepth 1'; find $LANE -name \"\$N\" -delete" "$LANE"
  done_
}

@test "a recorded relative value is unknown after a cd the hook cannot follow (#897 second review)" {
  escapes
  local c
  for c in 'X=.; cd -; find $X -mindepth 1 -delete' 'X=sub; cd -; rm -rf "$X"/b.txt' 'X=sub; cd "$(pwd)"; find ${X} -name b.txt -delete' 'X=sub; popd; echo x >$X/y'; do
    expect deny "$c" "$LANE" "[ls-cwd-lost]"
  done
  expect allow 'X=$PWD/sub; cd -; find "$X" -name b.txt -delete' "$LANE"
  expect allow 'X=b.txt; cd sub; find "$X" -delete' "$LANE"
  done_
}

@test "find: -depth excuses no word after it, a quoted absolute path is no action (#897 second review)" {
  escapes
  local c
  for c in 'true && X=-delete; find hm/ -depth $X' 'find "/x/$r" /y/$r -name x' 'find sub ""/x/$r"" -name x' 'find sub "/x/$r" -o -name /x/$r'; do
    expect deny "$c" "$LANE" "[ls-cmd-expansion]"
  done
  for c in 'find "/x/$r" "/y/$r" -name x' 'find "/x/$r" "/y/${r}" -name x' 'fd p "/x/$r" "/y/$r"'; do expect allow "$c" "$LANE"; done
  done_
}

@test "find's variables across lines: CRLF, here-docs, continuations and comments (#897 second review)" {
  escapes
  local n=$'\n' r=$'\r' c
  for c in "X=-L${n}find \$X ../main -type f -delete" "X=-L; find \$X \\$n ../main -type f \\$n -delete" "find hm/ \\$n\$X" "X=-delete$n# gone${n}find hm/ \$X" \
    "X=-L # opts$n# more${n}find \$X ../main -type f -delete" "bash <<'EOF'${n}X=-L; find \$X ../main -type f -delete${n}EOF" \
    "X=-L$r${n}find \$X ../main -type f -delete" "X=hm/$r${n}find \$X -exec touch {} +" "fd . \\$n hm/ -x rm"; do
    expect deny "$c" "$LANE"
  done
  for c in "X=sub # X=hm/${n}find \"\$X\" -exec touch {} +" "X=sub${n}read X <<EOF${n}hm/${n}EOF${n}find \"\$X\" -exec touch {} +" \
    "X=sub${n}cat <<EOF$n\${X:=hm/}${n}EOF${n}find \"\$X\" -exec touch {} +"; do
    expect ask "$c" "$LANE"
  done
  expect allow "X=sub; find \"\$X\" \\$n -exec touch {} +" "$LANE"
  done_
}

@test "fd -x reads {} the same under bash 3.2 (#897 second review)" {
  [ -x /bin/bash ] || skip "no /bin/bash"
  escapes
  local c out
  for c in 'fd f hm/ -x touch {}' 'fd f hm/ -x cp a.txt {//}/zz' "fd f hm/ -x sh -c 'echo z > \"\$1\"' _ {}"; do
    out=$(/bin/bash "$SCRIPTS/lane-safety.sh" <<<"$(payload "$c" "$LANE")")
    [[ "$out" == *'"deny"'* ]] || { echo "[$c] $out"; return 1; }
  done
  out=$(/bin/bash "$SCRIPTS/lane-safety.sh" <<<"$(payload 'fd b sub -x touch {}' "$LANE")")
  [ -z "$out" ] || { echo "$out"; return 1; }
}

@test "find and bfs: a path after the expression is a start (#901)" {
  escapes
  local c p
  for p in '-type f' '-name x -o' '! -name x' '-name x ,' '\( -name x \)' '-maxdepth 1' '-newermt 2020-01-01' '-newer a' '-regextype posix-extended' '-regex x' \
    '-S bfs' '-D search' -O2 -j4 -- '-type f -f' -depth '-depth 1' -exit '-limit 3' '-printf %p' '-samefile a' '-xattrname x' '-flags x' '-size +1k' '-perm -1' \
    '-since 1d' '-msince 1d' '-Bmin 1' -true -daystart -follow -prune -print -ls '-exclude -name x' -unique -bogus -; do
    expect deny "find sub $p ../main -delete" "$LANE"
  done
  for c in 'bfs sub -type f ../main -delete' 'bfs ../main -type f -delete' 'find sub -delete ../main' 'find sub -type f -exec rm {} \; ../main' \
    'find sub -type f -exec truncate -s 0 {} + ../main' 'find sub -type f ../main -exec touch {} +' 'find sub -type f ../main -exec cp a.txt {} \;' \
    'find ../main -rm' 'find sub ../main -type f -rm' 'X=../main; find sub -type f "$X" -delete' 'find sub -type f u?/ -delete' 'find sub -type f {b.txt,../main} -delete' \
    'find sub -type f -L hm -exec touch {} +' 'find sub -LO2 hm -delete' 'find -LO2 hm -type f -delete' 'find -files0-from list -delete' 'find sub -type f $D/x -delete' \
    'find sub -exec bfs sub -type f ../main -delete \;' "sh -c 'find sub -type f ../main -delete'"; do
    expect deny "$c" "$LANE"
  done
  # A start in a variable: newly allowed at da18615.
  for c in 'X=sub; find "$X" -type f -exec truncate -s 0 {} + ../main' "X=sub; find \"\$X\" -name '*.txt' ../decoy -exec truncate -s 0 {} +" \
    'X=sub; find "$X" -type f ../main -exec cp a.txt {} \;' 'X=sub; find "$X" -type f -print ../lane2 -exec sed -i.b s/x/y/ {} +' \
    'X=-L; find $X sub -type f ../main -exec touch {} +' 'X=sub; Y=../main; find "$X" -type f "$Y" -exec touch {} +'; do
    expect deny "$c" "$LANE"
  done
  expect deny 'X=sub; find "$X" -name b.txt -fprint hm/zz -exec touch {} +' "$LANE"
  done_
}

@test "find: what is certainly a test's value is no start, and lane paths pass anywhere (#901)" {
  mkdir -p "$LANE/sub" "$LANE/build"; echo b >"$LANE/sub/b.txt"
  local c
  for c in 'find sub -type f build -delete' 'find sub -type f "$PWD/build" -exec touch {} +' 'find sub -delete build' 'X=sub; find "$X" -type f build -exec touch {} +' \
    'find sub -newer ../main -delete' 'find sub -samefile ../main/a -delete' "find sub -path '../main/*' -delete" 'find sub -newermt 2020-01-01 -delete' \
    "find sub -name '*.o' -o -name '*.a' -delete" "find . \\( -name '*.o' -o -name '*.a' \\) -type f -exec rm {} +" "find sub -regextype posix-extended -regex '.*/(a|b)' -delete" \
    'find sub -maxdepth 1 -mindepth 1 -mtime +3 -perm -644 -size +1k -user me -delete' 'find . -type d -name node_modules -prune -exec rm -rf {} +' \
    "find . -not -path './.git/*' -type f -print0" 'find /etc -name hosts ~/x' 'find sub -depth 2 -exec touch {} +' 'find sub -name *.txt -delete' \
    'find sub -false -o -fstype nfs' "bfs . -name '*.o' -exec touch {} +" 'find sub -name "$N" -newer ../main -exec touch {} +'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find: a test's value that may be more or fewer words than one leaves starts behind (#901)" {
  escapes
  local c
  mkdir "$LANE/hn"
  for c in 'find sub -name h*/ -delete' 'find -L sub -name h* -delete' 'find sub -name {a,../main} -delete' 'find sub -name $N -newer ../main -exec touch {} +' \
    'find sub -name "$@" -newer ../main -exec touch {} +' 'find sub -name -mindepth 1 ../main -delete'; do
    expect deny "$c" "$LANE"
  done
  expect deny 'set -- x -delete; find ../main "/x/$@"' "$LANE" "[ls-cmd-expansion]"
  expect allow "find sub -name 'h*' -delete" "$LANE"
  done_
}

@test "find -fPATH in one word is a start, with a variable in it too (#897 third review)" {
  escapes
  local o
  for o in '-xf$HOME' '-f$HOME' '-Lf$HOME' '-xf"$HOME"' '-xf$HOME/.ssh' '-xf$PWD/../main' '-xf~' '-Lfhm' '-{L,x} $HOME'; do
    expect deny "find $o -type f -exec touch {} +" "$LANE"
    expect deny "find $o -type f -exec rm {} \\;" "$LANE"
  done
  done_
}

@test "find: a start the hook cannot read does not hide the links below the others (#901)" {
  escapes
  local c
  for c in 'find . $D/x -exec touch {} +' 'find . -type f $D/x -exec touch {} +' "find . -type f \$D/x -exec sh -c 'echo z >\"\$1\"' _ {} \\;" \
    'find . nosuch -exec touch {} +' 'find -fsub -type f -exec touch {} +'; do
    expect deny "$c" "$LANE"
  done
  rm "$LANE/hm" "$LANE/up"
  expect ask 'find sub $D/x -exec touch {} +' "$LANE"
  done_
}

@test "find: an -exec end in a variable is no end the hook may skip (#897 fourth review)" {
  escapes
  local c
  for c in "P=';'; find \"\$X\" -exec grep -q b {} \"\$P\" ../main -exec truncate -s 0 {} +" \
    "P=';'; find \"\$X\" -exec dd if=a.txt of={} \$P ../main" "P=';'; find \"\$X\" -exec true \"\$P\" ../main -exec touch {} +" \
    "P=';'; find \"\$X\" -exec true \$P ../main -exec cp a.txt {} \\;" "P=';'; find \"\$X\" -exec true \$P hm/ -exec truncate -s 0 {} +" \
    "P='{}'; find \"\$X\" -exec true \$P + ../main -exec touch {} +" "P=+; find \"\$X\" -exec true {} \$P ../main -exec touch {} +" \
    'find "$X" -exec truncate -s 0 {} ${P:-;} ../main' "true && P=';'; find \"\$X\" -exec true \$P ../main -exec touch {} +" \
    "P=';'; find sub -exec true \$P ../main -delete" "P=';'; find \"\$X\" -exec true \$P ../main -delete -name \\;"; do
    expect deny "X=sub; $c" "$LANE" "[ls-cmd-expansion]"
  done
  # A literal end after the variable may be a test's value, so an action before it reaches the paths
  # in between: the start in a variable asks.
  for c in "P=';'; find \"\$X\" -exec touch {} \\; -exec true \$P ../main -name \\;" \
    "P=';'; find \"\$X\" -exec truncate -s 0 {} + -exec true \"\$P\" ../main -name \\;" \
    'find "$X" -exec touch {} \; -exec grep -l "$P" {} +'; do
    expect ask "X=sub; $c" "$LANE"
  done
  for c in 'find sub -exec cp {} "$D" \;' 'find sub -exec grep -l "$P" {} + -exec touch {} +' 'X=sub; find "$X" -exec touch {} +'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find: a brace expansion or a glob may be an -exec end (#897 fifth review)" {
  escapes
  local c
  # Each may end -exec before ../main: an action after it is refused.
  for c in 'find "$X" -exec true {\;,../main} -exec touch {} +' 'find "$X" -exec true {x,\;} ../main -exec touch {} +' \
    'find "$X" -exec true {} {+,../main} -exec touch {} +' 'find "$X" -exec true {\{\},+} ../main -exec touch {} +' \
    'find "$X" -exec true {{},+} ../main -exec touch {} +' 'find "$X" -exec true {:..\;} ../main -exec touch {} +' \
    "find \"\$X\" -exec true {';',../main} -exec touch {} +" 'find "$X" -exec true ""{\;,../main} -exec touch {} +' \
    "touch ';'; find \"\$X\" -exec true [\\;] ../main -exec truncate -s 0 {} +" "touch ';'; find \"\$X\" -exec true ? ../main -exec touch {} +" \
    "touch ';'; find \"\$X\" -exec true [\";\"] ../main -exec touch {} +" 'touch +; find "$X" -exec true {} [+] ../main -exec truncate -s 0 {} +'; do
    expect deny "X=sub; $c" "$LANE"
  done
  expect ask 'X=sub; find "$X" -exec touch {} \; -exec true {\;,../main} -name \;' "$LANE"
  for c in "find sub -exec grep -l '*.c' {} +" "find sub -exec awk '{print}' {} \\;" 'X=sub; find "$X" -exec touch {} +'; do
    expect allow "$c" "$LANE"
  done
  done_
}
