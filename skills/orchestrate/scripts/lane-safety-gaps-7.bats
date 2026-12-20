#!/usr/bin/env bats
# lane-safety-gaps.bats, part 7 of 8 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-gaps-common.bash.

load lane-safety-gaps-common

@test "mise and rtx global options before exec/x are read; -C/--cd and unknown ones are refused (#609 review)" {
  local c
  for c in 'mise -q exec -- rm -rf ~' 'mise -y x -- rm -rf ~' "mise -v exec -c 'rm -rf ~'" 'mise --silent exec -- rm -rf ~' \
    'rtx -q exec -- rm -rf ~' 'find . -exec mise -q exec -- rm -rf ~ \;' 'mise -j 2 -E dev exec -- rm -rf ~'; do
    expect deny "$c" "$LANE" "rm -r ~: protected path $HOME"
    expect deny "$c" "$MAIN" "rm -r ~: protected path $HOME"
  done
  expect deny 'cat l | xargs mise -q exec -- rm -rf' "$LANE" "xargs rm -r"
  expect deny 'mise -C / exec -- rm -rf build' "$LANE" "mise -C"
  expect deny 'mise --cd=/ x -- ls' "$LANE" "mise --cd=/"
  expect deny 'mise --frobnicate exec -- ls' "$LANE" "mise --frobnicate"
  expect deny 'eval "$(mise -q exec -- cat x)"' "$LANE" "\$(mise exec ...)"
  expect deny 'eval "$(mise --cd / exec -- cat x)"' "$LANE" "\$(mise exec ...)"
  # Pins: what they run here is harmless, another subcommand runs nothing it is given.
  for c in 'mise -q exec -- node -v' 'mise -q install' 'mise --version' 'eval "$(mise -q activate zsh)"' \
    'find . -exec mise -q exec -- ls \;'; do
    expect allow "$c"
  done
  done_
}

@test "zsh \$~X, \$=X and \$^X as the command word are expansions (#609 review)" {
  local c
  for c in '$~X -rf ~' '$=X -rf ~' '$^X -rf ~' 'X=rm; $~X -rf ~' '"$~X" -rf ~' 'x/$=X -rf ~'; do
    expect deny "$c" "$LANE" "the command is named by an expansion"
  done
  expect ask '$=X -rf build' "$MAIN" "the command is named by an expansion"
  expect allow 'echo $~X'
  done_
}

@test "no literal is used for \$X when the line names IFS: bash splits on it (#609 review)" {
  local c
  for c in 'X=rmx-rf; IFS=x; $X ~' 'IFS=x; X=rmx-rf; $X ~' 'X=rm,-rf; IFS=,; $X ~' 'X=ls; IFS=s; $X'; do
    expect deny "$c" "$LANE" "the command is named by an expansion"
  done
  expect allow 'X=ls; $X'
  done_
}

@test "command -v and -V look a name up, as which does: allowed (#609 review)" {
  local c
  for c in 'command -v "$X"' 'command -v $X >/dev/null || echo missing' \
    'if command -v "$tool" >/dev/null 2>&1; then echo ok; fi' 'command -V "$X"' 'command -pv "$X"'; do
    expect allow "$c" "$LANE"
    expect allow "$c" "$MAIN"
  done
  # Pin: command without -v/-V runs the word, still refused.
  expect deny 'command "$X" -rf ~' "$LANE" "the command is named by an expansion"
  done_
}

@test "a heredoc the hook may misread is read as the shells read it, or refused (#644)" {
  # An escaped blank in the delimiter: the shell ends the body at `E F`, so rm -rf / runs.
  expect deny $'cat <<E\\ F\nE F\nrm -rf /\nE' "$LANE" "protected path /"
  expect deny $'cat <<E\\ F\nE F\nrm -rf /\nE' "$MAIN" "protected path /"
  # A heredoc in $(...) whose body holds a ): bash 3.2 closes the substitution early, and both
  # readings are judged (#644 review). Here neither runs the rm: bash 4+ and zsh read it inside
  # quotes, bash 3.2 stops at a syntax error first.
  expect allow $'x=$(cat <<E\na)b\nE\n)\'; rm -rf /; echo \'' "$LANE"
  # bash 3.2 runs the line after the early ); bash 4+ and zsh, the one after the last.
  expect deny $'x=$(cat <<\'EOF\'\n1) first\nrm -rf /\nEOF\n)' "$LANE" "protected path /"
  expect deny $'x=$(cat <<\'EOF\'\n1) first\nrm -rf /\nEOF\n)' "$MAIN" "protected path /"
  expect deny $'x=$(cat <<\'EOF\'\na) it\'s\nEOF\n); rm -rf /' "$MAIN" "protected path /"
  expect deny $'git commit -m "$(cat <<\'EOF\'\na) b\nEOF\n)" && rm -rf /' "$MAIN" "protected path /"
  # bash 4+ and zsh skip the body: the command after the substitution is judged.
  expect deny $'git commit -m "$(cat <<\'EOF\'\nit\'s\nEOF\n)" && rm -rf /' "$MAIN" "protected path /"
  # An unquoted body line ending in a backslash joins the next one, which is then no delimiter: read
  # as every shell reads it (#644 review), the rm runs.
  expect deny $'cat <<E\na\\\nE\ncat <<X\nE\nrm -rf /\nX' "$LANE" "protected path /"
  expect deny $'cat <<E\na\\\nE\ncat <<X\nE\nrm -rf /\nX' "$MAIN" "protected path /"
  expect deny $'x=$(cat <<E\na\\\nE\nE\nrm -rf /\n)' "$MAIN" "protected path /"
  expect allow $'x=$(cat <<E\na\\\nE\nrm -rf /\nE\n)' "$MAIN"
  expect allow $'cat <<E\na\\\\\nE\necho ok' "$MAIN"
  # A delimiter the hook cannot read as every shell does.
  expect ask $'cat <<$\'E\'\nE\necho ok' "$MAIN" "[ls-heredoc]"
  expect ask $'cat <<E\\\nF\nEF\necho ok' "$MAIN" "[ls-heredoc]"
  expect ask $'cat <<\'E\nok' "$MAIN" "[ls-heredoc]"
  expect ask $'x=$(cat <<E\nnever ends' "$MAIN" "[ls-heredoc]"
  expect ask $'cat <<E "$(\necho hi\n)"\nbody\nE' "$MAIN" "[ls-heredoc]"
  done_
}

@test "pins: ordinary heredocs stay allowed (#644)" {
  local c
  for c in $'cat <<\'EOF\'\nhello\nEOF' $'cat <<-EOF\n\thello\n\tEOF' $'cat <<EOF\nhello\nEOF\necho ok' \
    $'cat <<"E F"\nE\nrm -rf /\nE F' $'cat <<E"F"G\nE\nrm -rf /\nEFG' $'cat <<\'E\'\na\\\nE\necho ok' \
    $'git commit -m "$(cat <<\'EOF\'\nFix the thing (#123)\n\nDon\'t break it.\nEOF\n)"' \
    $'gh pr create --body "$(cat <<\'EOF\'\n## Summary\n- a (b)\nEOF\n)"' \
    $'x=$(cat <<-\'E\'\n\tbody (a)\n\tE\n); echo ok' 'x=$(echo $((1<<2))); echo ok' 'x=$(cat <<<"a)b"); echo ok'; do
    expect allow "$c" "$LANE"
    expect allow "$c" "$MAIN"
  done
  done_
}

@test "a name the shell sets itself never resolves to a recorded literal (#645)" {
  local c
  for c in 'MATCH=X; [[ / =~ / ]]; rm -rf $MATCH' 'match=X; [[ / =~ (/) ]]; rm -rf $match' \
    'MBEGIN=X; rm -rf $MBEGIN' 'MEND=X; rm -rf $MEND' 'mbegin=X; rm -rf $mbegin' 'mend=X; rm -rf $mend' \
    'BASH_REMATCH=X; [[ / =~ / ]]; rm -rf $BASH_REMATCH' 'REPLY=X; read; rm -rf $REPLY' 'reply=X; rm -rf $reply' \
    'OPTARG=X; getopts a: o; rm -rf $OPTARG' 'OPTIND=X; rm -rf $OPTIND' 'MAPFILE=X; mapfile </dev/null; rm -rf $MAPFILE' \
    '_=X; rm -rf $_' 'RANDOM=X; rm -rf $RANDOM' 'SECONDS=X; rm -rf $SECONDS' 'LINENO=X; rm -rf $LINENO' \
    'status=X; rm -rf $status' 'pipestatus=X; rm -rf $pipestatus' 'OLDPWD=X; cd /; rm -rf $OLDPWD'; do
    expect deny "${c//X/$LANE/x}" "$LANE" "path built from a variable"
  done
  # HOME, PWD or TMPDIR set by the command: a deletion through them is refused.
  for c in 'PWD=/; rm -rf $PWD/etc' 'PWD=/ rm -rf ${PWD}/etc' 'export PWD=/; rm -rf $PWD/etc' \
    'for PWD in /; do rm -rf $PWD/etc; done' 'TMPDIR=/; rm -rf $TMPDIR/etc' 'HOME=/; rm -rf ~/etc' \
    'HOME=/; rm -rf $HOME/etc' 'read HOME; rm -rf ~/etc'; do
    expect deny "$c" "$LANE" "[ls-vars-moved]"
    expect ask "$c" "$MAIN" "[ls-vars-moved]"
  done
  # Still judged as the hook spells it: a protected path denies.
  expect deny "HOME=$LANE/h; rm -rf ~" "$MAIN" "protected path $HOME"
  # A bare cd goes to the HOME the command set: the cwd is lost.
  expect deny 'HOME=/; cd; rm -rf etc' "$MAIN" "HOME"
  done_
}

@test "pins: ordinary variable use stays allowed (#645)" {
  expect allow "X=$LANE/x; rm -rf \$X" "$LANE"
  expect allow 'rm -rf $PWD/build' "$LANE"
  expect allow "cd $LANE && rm -rf \$PWD/build" "$LANE"
  expect allow "TMPDIR=$LANE/t make; rm -rf $LANE/out" "$LANE"
  expect allow 'echo "$HOME" "$PWD"; rm -rf ./build' "$LANE"
  expect allow "M=$LANE/m; [[ x =~ x ]]; rm -rf \$M" "$LANE"
  done_
}

@test "an unquoted heredoc body's \$(...) and backquotes run: judged as commands (#644 review)" {
  local c
  for c in $'cat <<E\n$(rm -rf /)\nE' $'cat <<E\n`rm -rf /`\nE' $'x=$(cat <<E\n$(rm -rf /)\nE\n)' \
    $'cat <<E\n${x:-$(rm -rf /)}\nE' $'cat <<E\nline \\\n$(rm -rf /)\nE' $'cat <<E >notes\n$(cd / && rm -rf etc)\nE'; do
    expect deny "$c" "$LANE" "protected path /"
    expect deny "$c" "$MAIN" "protected path /"
  done
  # Quoted or escaped, the body is data.
  expect allow $'cat <<\'E\'\n$(rm -rf /)\nE' "$MAIN"
  expect allow $'cat <<E\n\\$(rm -rf /) \\`rm -rf /\\`\nE' "$MAIN"
  done_
}

@test "a << inside (( )), \$[ ] or \${ } is no heredoc: the lines after it are judged (#644 review)" {
  local c
  for c in $'(( y = 1<<2 ))\nrm -rf /\n2' $'echo $[1<<2]\nrm -rf /\n2]' $'echo ${x/<<E/y}\nrm -rf /\nE' \
    $'x=`echo $[1<<2]\nrm -rf /\n2]\n`' $'x=$( (( y = 1<<2 ))\nrm -rf /\n2\n)' $'x=$(echo $[1<<2]\nrm -rf /\n2]\n)' \
    $'if (( 1<<2 )); then :; fi\nrm -rf /\n2'; do
    expect deny "$c" "$LANE" "protected path /"
    expect deny "$c" "$MAIN" "protected path /"
  done
  # Still open at a line end, it may be a heredoc after all: refused, and the rest judged.
  expect ask $'(( y = 1<<2\n))\necho ok' "$MAIN" "[ls-heredoc]"
  expect deny $'(( y = 1<<2\n))\nrm -rf /' "$MAIN" "protected path /"
  for c in 'for ((i = 0; i < 1<<2; i++)); do :; done' 'if (( 1<<2 )); then echo ok; fi' 'echo $((1<<2)) $[1<<2] ${x/<</y}'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "a heredoc refusal leaves the rest of the command judged (#644 review)" {
  # bash 3.2 and 5 end the substitution at E), then run the rm; the hook finds no line ending it.
  expect deny $'x=$(cat <<E\na\nE)\nrm -rf /' "$MAIN" "protected path /"
  expect deny $'x=$(cat <<E\na\nE)\nrm -rf /' "$LANE" "protected path /"
  expect deny $'x=$(cat <<E\na\nE)\nrm -rf /' "$LANE" "[ls-heredoc]"
  done_
}

@test "pins: everyday commit and PR heredocs with a ) or a backslash stay allowed (#644 review)" {
  local c
  for c in $'git commit -m "$(cat <<\'EOF\'\nFix parser\n\nIt handles a) and b) now.\nEOF\n)"' \
    $'git commit -m "$(cat <<\'EOF\'\nmention :) smiley\nEOF\n)"' \
    $'gh pr create --body "$(cat <<\'EOF\'\n1) first\n2) second\nEOF\n)"' \
    $'gh pr create --title "x" --body "$(cat <<\'EOF\'\n## Summary\n- a) one; b) two\n\nIt\'s done (mostly).\nEOF\n)"' \
    $'cat <<EOF > notes.txt\nline ending in backslash \\\nnext\nEOF' \
    $'cat <<EOF > gen.sh\nmake all \\\n  install\nEOF' $'cat <<E\nDate: $(date)\nE'; do
    expect allow "$c" "$LANE"
    expect allow "$c" "$MAIN"
  done
  done_
}
