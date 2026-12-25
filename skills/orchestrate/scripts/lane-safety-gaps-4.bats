#!/usr/bin/env bats
# lane-safety-gaps.bats, part 4 of 8 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-gaps-common.bash.

load lane-safety-gaps-common

@test "xargs sh -c: a 40 KB script decides well inside the hook's 10 s timeout (#580 review)" {
  local s="" size=40000 traced="" cpu unit TIMEFORMAT='%U %S'
  # Under bashcov (xtrace) every hook line is traced, so the run is many times slower and the bound
  # means nothing: a 4 KB script still checks both decisions, and the bound is skipped.
  [[ ":${SHELLOPTS:-}:" != *:xtrace:* ]] || { size=4000; traced=1; }
  while ((${#s} < size)); do s+='echo "== {} =="; git -C src/{} log -1 -- "$0" 2>/dev/null; '; done
  # CPU time, not wall time: a slow scan burns CPU, and the suites that share the runner only make this
  # one wait (#930). A fixed bash loop, timed the same way just before, is the unit, since a busy or
  # slower CPU takes longer over both. In its own bash: bats traces every step of a loop in a test.
  { time { bash -c 'for ((i = 0; i < 300000; i++)); do :; done'; } 2>&3; } 3>&2 2>"$BATS_TEST_TMPDIR/cpu"
  { time {
    expect allow "cat l | xargs -I{} sh -c '$s'"
    expect deny "cat l | xargs -I{} sh -c '$s cp x {}.bak'" "$LANE" "inside a longer word"
  } 2>&3; } 3>&2 2>>"$BATS_TEST_TMPDIR/cpu"
  read -r unit cpu < <(awk '{ printf "%s ", $1 + $2 }' "$BATS_TEST_TMPDIR/cpu"; echo)
  echo "cpu: $cpu s, unit: $unit s"
  [ -n "$traced" ] || awk -v c="$cpu" -v u="$unit" 'BEGIN { print "ratio", c / u; exit !(u > 0 && c > 0 && c <= 25 * u) }'   # 6 to 8 measured, alone and 16 at once; the per-word scan it replaced took 13 s, about 40
  done_
}

@test "GIT_WORK_TREE+= and GIT_DIR+= on git's line append to a value the hook cannot see (#580 review)" {
  local c
  for c in 'GIT_WORK_TREE+=$HOME git clean -fdx' 'GIT_WORK_TREE+=~ git clean -fdx' 'env GIT_WORK_TREE+=/ git clean -fdx' \
    'GIT_DIR+=x/.git git clean -fdx'; do
    expect deny "$c" "$LANE" "appends to a GIT_WORK_TREE or GIT_DIR"
    expect ask "$c" "$MAIN" "appends to a GIT_WORK_TREE or GIT_DIR"
  done
  # Pins: another variable's += is an assignment; = is followed as before.
  expect allow 'X+=1 ls'
  expect allow 'GIT_WORK_TREE=src git clean -fdx'
  done_
}

@test "wrappers and xargs named by their path are judged as the bare names (#580 review)" {
  mkdir -p "$HOME/.ssh"
  expect_each_denied /usr/bin/env /usr/bin/sudo '/usr/bin/nice -n5' /usr/bin/nohup /usr/bin/time /usr/bin/caffeinate \
    ./x/../usr/bin/env 'command /usr/bin/env' '/usr/bin/timeout 5' '/usr/bin/env -i FOO=1' /usr/bin/stdbuf
  local c
  for c in '/bin/rm -rf ~' '/usr/bin/env rm -rf ~' 'find ~ -exec /usr/bin/env rm -rf {} +' \
    'find . -exec /usr/bin/nice rm -rf ~ \;'; do
    expect deny "$c" "$LANE" "protected path $HOME"
  done
  for c in 'cat l | /usr/bin/xargs rm -rf' 'ls ~ | /usr/bin/xargs rm -rf' 'cat l | xargs /usr/bin/env rm -rf' \
    'cat l | /usr/bin/xargs /usr/bin/nice rm -rf'; do
    expect deny "$c" "$LANE" "xargs rm -r deletes paths the hook cannot see"
  done
  expect deny "/usr/bin/time -o $HOME/.ssh/x ls" "$LANE" "time -o $HOME/.ssh/x"
  expect deny "cat l | /usr/bin/xargs -I{} sh -c 'find {} -delete'" "$LANE" "find -delete /XARGS-INPUT"
  # Pins: an assignment holding a slash stays an assignment.
  expect allow 'A=/usr/bin/env ls'
  done_
}

@test "env -- WORD runs WORD as the program: --help after -- is no help (#580 review)" {
  mkdir -p "$HOME/.ssh"
  # After --, env reads no options: -i and --help are program names (checked with /usr/bin/env).
  expect_each_denied 'env --' 'env -i --' 'env -- A=1' '/usr/bin/env --'
  expect deny "env -- --help >$HOME/.ssh/x" "$LANE" "$HOME/.ssh/x"
  # Pins: --help before -- prints help and runs nothing; the program -i runs, not rm.
  expect allow 'env --help rm -rf ~'
  expect allow 'env -- -i rm -rf ~'
  # Under find -exec too: after env's --, -i is the program; without --, -i is env's option.
  expect allow 'find . -exec env -- -i rm -rf ~ \;'
  expect deny 'find . -exec env -i rm -rf ~ \;' "$LANE" "protected path $HOME"
  done_
}

@test "git clean: extensions.worktreeConfig from an included file is ignored, as git ignores it (#580 review)" {
  mkdir -p "$HOME/.ssh"
  local cfg="$MAIN/.git/config"
  # git's repository-format check reads no include.path: the common core.worktree is ignored and
  # git cleans the cwd (checked with git clean -n and rev-parse --show-toplevel).
  printf '[extensions]\n\tworktreeConfig = true\n' >"$T/inc"
  git config -f "$cfg" include.path "$T/inc"
  git config -f "$cfg" core.worktree "$LANE"
  expect deny "cd ~ && GIT_DIR=$LANE/.git git clean -fdx" "$LANE" "protected path $HOME"
  expect deny "GIT_DIR=$LANE/.git git -C ~ clean -fdx" "$LANE" "protected path $HOME"
  # Pin: set in the config itself, git uses core.worktree, the lane.
  git config -f "$cfg" extensions.worktreeConfig true
  expect allow "cd ~ && GIT_DIR=$LANE/.git git clean -fdx"
  done_
}

@test "git clean: GIT_COMMON_DIR moves the config git reads the work tree from, so it is refused (#580 review)" {
  mkdir -p "$HOME/.ssh"
  git init -q "$T/evil"
  local c
  for c in "cd ~ && GIT_COMMON_DIR=$T/evil/.git GIT_DIR=$LANE/.git git clean -fdx" \
    "cd ~ && GIT_COMMON_DIR=$T/evil/.git git --git-dir=$LANE/.git clean -fdx" \
    "GIT_COMMON_DIR=$T/evil/.git GIT_DIR=.git git clean -fdx" "GIT_COMMON_DIR=$T/evil/.git git clean -fdx" \
    "env GIT_COMMON_DIR=$T/evil/.git git clean -fdx" "export GIT_COMMON_DIR=$T/evil/.git; git clean -fdx" \
    "GIT_COMMON_DIR=$T/evil/.git; git clean -fdx" "sh -c 'export GIT_COMMON_DIR=x' && git clean -fdx" \
    "GIT_COMMON_DIR+=x git clean -fdx"; do
    expect deny "$c" "$LANE" "GIT_COMMON_DIR"
    expect ask "$c" "$MAIN" "GIT_COMMON_DIR"
  done
  # Pins: a dry run, another git command, or a work tree given outright.
  expect allow "GIT_COMMON_DIR=$T/evil/.git git clean -n"
  expect allow "GIT_COMMON_DIR=$T/evil/.git git status"
  expect allow "GIT_COMMON_DIR=$T/evil/.git git --work-tree=$LANE/src clean -fdx"
  done_
}

@test "#580 review: tests that pin the GIT_WORK_TREE exemption and read/printf -v GIT_COMMON_DIR" {
  git init -q "$T/evil"
  # GIT_WORK_TREE for the command fixes the tree, whatever GIT_COMMON_DIR's config says.
  expect allow "GIT_COMMON_DIR=$T/evil/.git GIT_WORK_TREE=$LANE/src git clean -fdx"
  # GIT_COMMON_DIR set by read, for or printf -v, then exported.
  local c
  for c in 'read GIT_COMMON_DIR <x; export GIT_COMMON_DIR; git clean -fdx' \
    'printf -v GIT_COMMON_DIR %s x; export GIT_COMMON_DIR; git clean -fdx' \
    'for GIT_COMMON_DIR in x; do export GIT_COMMON_DIR; git clean -fdx; done'; do
    expect deny "$c" "$LANE" "GIT_COMMON_DIR"
  done
  done_
}

@test "time is a writer in an xargs script with the input inside a word (#580 review 5)" {
  expect deny 'xargs -n1 sh -c '"'"'time -o out/"$0" true'"'"'' "$LANE"
  expect allow 'xargs -n1 sh -c '"'"'echo out/"$0"'"'"'' "$LANE"
  done_
}

@test "a newline in a nested sh -c, bash -c, zsh -c, eval or find -exec sh -c script ends a command as ; does (#588)" {
  mkdir -p "$HOME/.ssh"
  local c
  for c in $'sh -c \'true\nrm -rf ~\'' $'bash -c \'true\nrm -rf ~\'' $'zsh -c \'true\nrm -rf ~\'' \
    $'eval \'true\nrm -rf ~\'' $'eval "true\nrm -rf ~"' $'find . -exec sh -c \'true\nrm -rf ~\' \;' \
    $'cat l | xargs sh -c \'true\nrm -rf ~\'' $'sh -c "bash -c \'true\nrm -rf ~\'"' $'sh -c "eval \'true\nrm -rf ~\'"' \
    $'sh -c \'true # a comment\nrm -rf ~\'' $'bash -c \'if true\nthen\nrm -rf ~\nfi\'' \
    $'sh -c \'cat <<E\nx\nE\nrm -rf ~\''; do
    expect deny "$c" "$LANE" "protected path $HOME"
  done
  expect deny $'sh -c \'true\ncp x ~/.ssh/x\'' "$LANE" "writes outside the lane worktree"
  expect deny $'sh -c \'cd /\nrm -rf x\'' "$LANE" "outside the lane worktree"
  # Pins: a harmless multi-line script; a newline quoted inside the script, and a heredoc body,
  # stay text; find -exec sh -c's match as a whole rm operand on a later line is START/MATCH, as
  # after `;` (sh_whole splits there too).
  expect allow $'sh -c \'echo a\n\necho b\''
  expect allow $'bash -c \'for f in a b\ndo\necho $f\ndone\''
  expect allow $'sh -c \'echo "a\nrm -rf ~"\''
  expect allow $'sh -c \'cat <<E\nrm -rf ~\nE\necho ok\''
  expect allow $'find . -exec sh -c \'echo "$1"\nrm -rf "$1"\' sh {} \;'
  expect allow 'find . -exec sh -c '"'"'echo "$1"; rm -rf "$1"'"'"' sh {} \;'
  done_
}

@test "GIT_WORK_TREE, GIT_DIR and GIT_COMMON_DIR set for a child shell, eval or find -exec reach its git clean (#586)" {
  mkdir -p "$HOME/.ssh"
  git init -q "$T/evil"
  git -C "$T/evil" config core.worktree "$HOME"
  local c
  for c in "GIT_WORK_TREE=~ sh -c 'git clean -fdx'" "GIT_WORK_TREE=~ bash -c 'git clean -fdx'" \
    "GIT_WORK_TREE=~ zsh -c 'git clean -fdx'" "GIT_WORK_TREE=~ eval 'git clean -fdx'" \
    "env GIT_WORK_TREE=~ sh -c 'git clean -fdx'" "GIT_WORK_TREE=~ sudo sh -c 'git clean -fdx'" \
    "find . -exec env GIT_WORK_TREE=~ git clean -fdx \;" "find . -exec env GIT_WORK_TREE=~ sh -c 'git clean -fdx' \;" \
    'GIT_WORK_TREE=~ find . -exec git clean -fdx \;' "cat l | GIT_WORK_TREE=~ xargs sh -c 'git clean -fdx'" \
    "cat l | xargs env GIT_WORK_TREE=~ sh -c 'git clean -fdx'" "export GIT_WORK_TREE=~; sh -c 'git clean -fdx'" \
    "GIT_DIR=$T/evil/.git sh -c 'git clean -fdx'" "GIT_DIR=$T/evil/.git eval 'git clean -fdx'"; do
    expect deny "$c" "$LANE" "protected path $HOME"
  done
  for c in "GIT_COMMON_DIR=$T/evil/.git sh -c 'git clean -fdx'" "GIT_COMMON_DIR=$T/evil/.git bash -c 'git clean -fdx'" \
    "GIT_COMMON_DIR=$T/evil/.git zsh -c 'git clean -fdx'" "GIT_COMMON_DIR=$T/evil/.git eval 'git clean -fdx'" \
    "find . -exec env GIT_COMMON_DIR=$T/evil/.git git clean -fdx \;"; do
    expect deny "$c" "$LANE" "GIT_COMMON_DIR"
  done
  # A value the hook cannot spell out, or a command named by an expansion that may export one.
  expect deny "GIT_WORK_TREE=\$(pwd)/.. sh -c 'git clean -fdx'" "$LANE" "a work tree the hook cannot spell out"
  expect deny 'find . -exec env GIT_DIR=$(pwd) git clean -fdx \;' "$LANE" "git dir"
  expect deny 'find . -exec env GIT_WORK_TREE+=x git clean -fdx \;' "$LANE" "cannot follow"
  expect deny '$(echo export GIT_WORK_TREE=~); git clean -fdx' "$LANE" "cannot follow"
  expect ask '$(echo export GIT_WORK_TREE=~); git clean -fdx' "$MAIN" "cannot follow"
  expect deny '$CMD; git clean -fdx' "$LANE" "cannot follow"
  expect deny '`echo x`; git clean -fdx' "$LANE" "cannot follow"
  # A command named by an unknown expansion is itself refused now (#609); pins: a dry run and
  # another git command after one the hook spells out, and a work tree in the lane.
  expect deny '$CMD; git status' "$LANE" "named by an expansion"
  expect allow 'CMD=true; $CMD; git clean -n'
  expect allow 'CMD=true; $CMD; git status'
  expect allow "GIT_WORK_TREE=~ sh -c 'git status'"
  expect allow "GIT_WORK_TREE=src sh -c 'git clean -fdx'"
  expect allow "find . -exec env A=1 git clean -fdx \;"
  done_
}

@test "function f { BODY; } is judged as f() { BODY; } is (#587)" {
  mkdir -p "$HOME/.ssh"
  local c
  for c in 'function f { rm -rf ~; }; f' 'function f() { rm -rf ~; }; f' 'function f () { rm -rf ~; }; f' \
    'f() { rm -rf ~; }; f' $'function f\n{ rm -rf ~\n}\nf' "cat l | xargs -n1 sh -c 'function f { rm -rf ~; }; f'" \
    "sh -c 'function f { rm -rf ~; }; f'"; do
    expect deny "$c" "$LANE" "protected path $HOME"
  done
  expect deny 'function f { export GIT_WORK_TREE=~; }; f; git clean -fdx' "$LANE" "protected path $HOME"
  expect deny 'function f { echo a >~/.ssh/x; }; f' "$LANE" "writes outside the lane worktree"
  # A cd in its body may not run: the cwd after it is unknown, as for f() { cd /; }.
  expect deny 'function f { cd /; }; f; rm -rf x' "$LANE" "working directory is unknown"
  expect deny 'f() { cd /; }; f; rm -rf x' "$LANE" "working directory is unknown"
  # Pins: a harmless body; a bare `function f` names no body.
  expect allow 'function f { echo hi; }; f'
  expect allow 'function f { rm -rf src/x; }; f'
  expect allow 'function f'
  done_
}

@test "an ANSI-C string is decoded and judged as the script it spells (#594)" {
  mkdir -p "$HOME/.ssh"
  local c
  for c in "sh -c \$'rm -rf ~'" "eval \$'rm\\x20-rf ~'" "bash -c \$'true\\nrm -rf ~'" "zsh -c \$'true\\nrm -rf ~'" \
    "dash -c \$'rm -rf ~'" "ksh -c \$'rm -rf ~'" "sh -c \$'rm -rf \\176'" "sh -c \$'rm -rf \\x7e'" \
    "sh -c \$'rm -rf \\u007e'" "sh -c \$'rm -rf \\U0000007e'" "sh -c \$'echo \\'a\\'; rm -rf ~'" \
    "find . -exec sh -c \$'true\\nrm -rf ~' \\;" "cat l | xargs sh -c \$'rm -rf ~'" \
    "echo \$(echo \$'\\')'; rm -rf ~)" "echo \$(echo \"\\\")\") ; rm -rf ~"; do
    expect deny "$c" "$LANE" "protected path $HOME"
  done
  # Escapes the shells decode differently, or into a byte the hook cannot hold: refused.
  for c in "sh -c \$'a\\cAb'" "sh -c \$'a\\qb'" "sh -c \$'a\\0b'" "sh -c \$'a\\x1fb'" "sh -c \$'a\\777b'" \
    "sh -c \$'a\\xg'" "sh -c \$'a\\ud800'" "sh -c \$'a\\U00110000'" "echo \$'a\\"; do
    expect deny "$c" "$LANE" "ANSI-C string"
  done
  expect ask "sh -c \$'a\\cAb'" "$MAIN" "ANSI-C string"
  # Pins: every other escape decodes to a harmless script; UTF-8 of 2, 3 and 4 bytes; $$ before a
  # quote is the PID, not an ANSI-C string.
  expect allow "sh -c \$'echo a\\tb\\rc\\ad\\be\\ff\\vg\\eh\\Ei\\?j\\\\k\\\"l\\x41\\101'"
  expect allow "echo \$'\\u00e9 \\u2713 \\U0001F600'"
  expect allow "IFS=\$'\\n'; echo x"
  expect allow "echo \$\$'\\cA'"
  # \u and \U spell UTF-8 bytes: a link named so leads where its name says.
  ln -s "$HOME" "$LANE/$(printf '\303\251')"
  ln -s "$HOME" "$LANE/$(printf '\342\234\223')"
  ln -s "$HOME" "$LANE/$(printf '\360\237\230\200')"
  for c in "rm -rf \$'\\u00e9'/.ssh" "rm -rf \$'\\u2713'/.ssh" "rm -rf \$'\\U0001F600'/.ssh"; do
    expect deny "$c" "$LANE" "/.ssh: protected path"
  done
  done_
}
