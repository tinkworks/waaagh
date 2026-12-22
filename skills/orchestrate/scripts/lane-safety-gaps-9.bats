#!/usr/bin/env bats
# lane-safety-gaps.bats, part 9 of 9 (#112): text the shells read differently, and the plain forms
# they all read alike (#780). Helpers: lane-safety-gaps-common.bash.
# Every command here is JSON text on the hook's stdin; none is ever run.
load lane-safety-gaps-common

# The deletion the hook must not lose sight of, and a first command with a ) in its heredoc.
D='rm -rf ~/.ssh'
P=$': $(cat <<\'E\'\n)\nE\n)\n'
K="case x in y) :;; x) $D;; esac"
# refused CMD...: each is denied in a lane.
refused() { local c; for c in "$@"; do expect deny "$c" "$LANE"; done; }
# unsure CMD...: each is refused as text not every shell reads alike: denied in a lane, and not
# allowed in the main checkout either.
unsure() { local c; for c in "$@"; do expect deny "$c" "$LANE" "[ls-subst]"; done; }
allowed() { local c; for c in "$@"; do expect allow "$c" "$LANE"; done; }

@test "a comment inside \$(...) is refused where it holds more than words (#780)" {
  unsure $'cat <<E\n$(echo a #)\n'"$D"$'\n)\nE' $'x=$(echo a #)\'\n'"$D"$'\n) #\'' $'x="$(echo a #)\'\n'"$D"$'\n)" #\'' \
    $'x=$(#)\'\n'"$D"$'\n) #\'' $'x=$(echo a;#)\'\n'"$D"$'\n) #\'' $'x="$(echo a # "\n)"; '"$D #\"" \
    $'x=$(echo a # it\'s\n); '"$D #'" $'cat <(ls # it\'s\n); '"$D #'" $'cat <(cat <<\'E\'\n)\nE\n)' \
    "${P}echo \$((echo a); # ) ; $D; : '"$'\n) #\'' $'x="$((ls)\n#)"; '"$D; : '"$'\n) #\'' $'echo $((echo $(echo a #)\n) ); # ) ; '"$D; : '"$'\n) #\''
  expect ask $'x=$(echo a #)\'\n'"$D"$'\n) #\'' "$MAIN" "[ls-subst]"
  allowed $'x=$(\n  # count these (not all) yet\n  ls | wc -l   # ok; done\n); echo "$x"' $'cat <(\n  # all (of) them\n  ls)' \
    'echo $(echo a#b) ${#x} $#' "S=\$(cat <<'E'
a) b # it's
E
); D=$LANE/z; echo ok"
  done_
}

@test "a case inside \$(...) is refused, wherever a shell may start it (#780)" {
  local b
  for b in "$K" "2>/dev/null $K" ">/dev/null $K" "if true; then 2>&1 $K; fi" "{ :; } always { $K; }" "if [[ -n a ]] { $K; }" "if [[ -n a ]] $K" \
    "while [[ -n a ]] { $K; }" "if { true } { $K; }" "echo =($K)" "if [[ -n a ]] ($K)" "repeat 1 $K" "time $K" "{$K}" \
    "case x { x) $D;; }" $'ca\\\nse x in x) '"$D;; esac" $'case x in x) :;; es\\\nac' $'case x in x) [[ a &&\nesac ]];; y) :;; esac; '"$D"; do
    unsure "echo \"\$($b)\"" "echo \$($b)" "$P: \"\$($b)\"; $D; : \"; esac)\""
  done
  expect ask "echo \"\$($K)\"" "$MAIN" "[ls-subst]"
  allowed 'v=x; case $v in -h | --help) echo help;; *) echo "no (such) arg";; esac' 'echo "$(grep -c case f)"; echo ok' \
    "git commit -m \"\$(cat <<'E'
In this case (rare) we use {x}, and esac.
E
)\""
  done_
}

@test "a # that only some shells read as a comment is refused (#780)" {
  unsure "ls *(#qN); $D" "ls (#i)readme; $D" "echo \${x/ #/}; $D" "echo \${x:-\$(ls) #}; $D" "(( x = 1 #2 )); $D" "echo \$[ 16 #1 ]; $D" \
    "cat <(ls)#; $D" "ls a=(b c)#; $D" $'ls &!# it\'s\n'"$D #'" $'{# it\'s\n'"$D;} #'" $'echo $[ # ] it\'s\n'"$D #'" \
    "${P}x=\$(cat <(ls)#); $D; : '"$'\n) #\'' "${P}x=\$(a=(b)#); $D; : '"$'\n) #\''
  expect ask "cat <(ls)#; $D" "$MAIN" "[ls-subst]"
  allowed "echo \${x/a/b} # it's" "echo \$[1+1] \${#x} # don't (y" "(( n = 1 )); echo \$n # it's" $'(cd a && ls) # it\'s\necho ok' \
    "cat <(ls) # it's" "a=(b c) # it's" $'a=(x # it\'s (one)\n y); echo ok' 'for ((i=0;i<3;i++)); do echo $i; done # (x' 'diff <(sort a) <(sort b) # (x' 'ls *(N)'
  done_
}

@test "a comment in a ( ) is a comment: the lines after it are judged (#780)" {
  refused $'for f (\n  # don\'t\n  a b\n) echo $f\n'"$D"$'\necho \'done\'' $'foreach f (\n# don\'t\na) echo; end\n'"$D"$'\necho \'' \
    $'repeat 1 (ls # it\'s\n); '"$D" $'repeat 1 (ls # "\n); '"$D" $'repeat 1 (ls # <<E\n); '"$D" $'if [[ -n a ]] (ls # it\'s\n)\n'"$D"$'\n: \'' \
    $'>/dev/null (ls # it\'s\n); '"$D" $'[[ ( -n a # don\'t\n) ]]; '"$D; : '" $'b=1 a[1]=(x # it\'s\n); '"$D; : '" \
    $'coproc W (ls # it\'s\n); '"$D; : '" $'function g (ls # it\'s\n); '"$D; : '" $'time -p (ls # it\'s\n); '"$D; : '"
  done_
}

@test "arithmetic a shell may run as commands is judged as commands (#780)" {
  refused "echo \$((ls *.[ch; $D))" "echo \$((: ]; $D))" "echo \$((\"]\"; $D))" "echo \$((\\]; $D))" "echo \$((\\(; $D))" "echo \"\$((: ]; $D))\"" \
    "echo \${x:-\$((: ]; $D))}" $'cat <<E\n$((: ]; '"$D"$'))\nE' "echo \`echo \$((: ]; $D))\`" "echo \$((1+\$((: ]; $D))))" "echo \$((1 a[ \${x:-]} &$D))" \
    "echo \$((1 + \`echo \\\"a; $D; \\\"\`))" "echo \$((1 + \`echo \\\"'\\\"; $D; echo \\\"'\\\"\`))" $'echo $((1<<E\n+$('"$D"$')\n))' $'echo $((echo ")" in\n'"$D"$'\n))'
  done_
}

@test "\${ CMD; }, quotes in \"\${...}\", split operators and quoted backquotes hide no command (#780)" {
  unsure "echo \${ $D; }" "echo \"\${ $D; }\"" "echo \${| $D; }" $'cat <<E\n${ '"$D"$'; }\nE' $'echo ${\\\n '"$D; }" $'echo "$\\\n('"$D"')"' $'echo $\\\n('"$D"')' \
    $'echo "$(cat <\\\n<\'E\'\n"\nE\n)"\n'"$D"$'\n: \'' "echo \"\${y%'\"'}\"; $D; echo \"'\"" $'echo "kill $${"\n'"$D"$'\necho "} done"' "echo \"\$\${x:-\"; $D; \"}\""
  unsure "echo \${x:-{}; $D; echo }"
  refused "echo \`echo \\\`$D\\\`\`" "echo \"\`echo \\\`$D\\\`\`\""
  allowed 'echo "${x:-(none)}" "$(echo "${x:-none}")" "$(basename "${f%.*}")"' "echo \"\${x}don't\" \${x:-a b}"
  done_
}

@test "a { or } with no blank beside it is refused where a shell takes it as a word (#780)" {
  unsure "{$D}" "{$D;}" "{ls;$D}" ":;{$D}" ">/dev/null {$D}" "{ $D}" "{a,b;$D}" "\"\$({$K})\""
  allowed 'mkdir -p {a,b}/{c,d}; echo f{1..3} {x,{y,z}}' 'echo HEAD@{1} HEAD^{tree} {}' '{ ls; } | cat' 'f() { ls; }; f' '[[ a ]] && { ls; }'
  done_
}

@test "a name the command may set again, spelled or not, is not trusted (#780)" {
  local c
  for c in 'export {X,}Y=/' 'read {X,}Y <<<"/"' 'export X?=/' 'export X{Y..Y}=/' "export X{';',Y}=/" "export X{'(',Y}=/" "export X{' ',Y}=/" 'export X{\ ,Y}=/' \
    'export X\Y=/' 'unset X{Y,Y}' 'printf -vXY %s /' 'typeset -n r=X\Y; r=/'; do
    expect deny "XY=$LANE/x; $c; rm -rf \$XY/etc" "$LANE" "[ls-vars-moved]"
    expect deny "XY=$LANE/x; $c; echo a > \$XY" "$LANE" "[ls-vars-moved]"
  done
  refused "XY=$LANE/x; export {Q=1,XY=/}; rm -rf \$XY/etc" "XY=$LANE/x; typeset -n r=XY; r=/; rm -rf \$XY/etc"
  # A stricter reading takes no verdict away.
  expect deny "XY=$LANE/x; export X\\Y=/etc; rm -rf \$XY/etc" "$MAIN"
  for c in 'export {PWD=/,X}' 'export {X=1,PWD=/}' "eval 'export P{W,}D=/'" "trap 'export P{W,}D=/' DEBUG" "export P{W,'}'}D=/" 'printf -vPW{D..D} %s /usr'; do
    expect deny "$c; rm -rf \$PWD/etc" "$LANE" "[ls-vars-moved]"
  done
  expect deny "XY=$LANE/x; export XY=/etc/x; echo a > \$XY" "$LANE" "[ls-write-outside]"
  expect deny "XY=/etc/x; XY=$LANE/x; cp f \$XY" "$LANE" "[ls-write-outside]"
  allowed "XY=$LANE/a; XY=$LANE/b; echo a > \$XY" "D=$LANE/x; export A=1; echo \"{ \\\"a\\\": 1 }\"; rm -rf \$D" \
    "D=$LANE/x; export A=1; ls f{1..3}; rm -rf \$D" "D=$LANE/x; export A=1; echo '{\"a\": 1}'; rm -rf \$D"
  done_
}

@test "a plain command's arithmetic, strings and loop words are data (#780)" {
  local c
  for c in "awk '{a[i]=1} END {print a[1]}' f" "awk '{s+=\$1; n=2} END {print s}' f" "awk '{n[\$1]++}' f" "cargo build; awk '{a[i]=1; b=2}' f" \
    "python3 -c 'd={k:1 for k in x}; e=2' f" "jq '{a: 1, b: [.x[] | {c: .d}]}' f" 'for i in f{1..3}.txt; do echo $i; done'; do
    expect allow "$c; rm -rf \$PWD/build" "$LANE"
    expect allow "$c; rm -rf \$PWD/build" "$MAIN"
    expect allow "D=$LANE/x; $c; rm -rf \$D" "$LANE"
  done
  for c in 'echo $(( $(date +%s) - 5 )) $((16#ff)) $(( (1+2) * 3 ))' 'S=$(date +%s); echo "took $(( $(date +%s) - $S ))s"' \
    'for i in 1 2; do echo $(( $i * 2 )); done' 'echo $(( $(wc -l < f) / 2 + ${#x} ))'; do
    expect allow "$c" "$LANE"
    expect allow "$c" "$MAIN"
  done
  done_
}

@test "one other form in the command, and none of it is plain (#780)" {
  local c
  for c in 'export P{W,}D=/' '[[ a ]] { export P{W,}D=/ }' '[[ a ]] export P{W,}D=/ ' '{ export P{W,}D=/; }' 'printf -v P{W,}D %s /' "printf '-v' P{W,}D %s /" \
    "eval 'export P{W,}D=/'" 'f() { export P{W,}D=/; }; f' $'cat <<E\ntrue \'\nE\nexport P{W,}D=/\ntrue # \'\ntrue'; do
    expect deny "awk '{a[i]=1; n=2}' f; $c; rm -rf \$PWD/etc" "$LANE" "[ls-vars-moved]"
  done
  # A number the hook cannot be sure of keeps the arithmetic judged as commands.
  for c in 'S=$(cat f)' "S='a[1]'" 'read S' 'S=1; S=$x' 'export S=1' 'for S in $(ls); do :; done' 'S=1; (S=x)' 'S=1; unset S' true; do
    expect deny "$c; echo \$(( \$S * 2 ))" "$LANE" "[ls-cmd-expansion]"
  done
  expect deny 'PATH=x; path=1; echo $(( $path * 2 ))' "$LANE" "[ls-cmd-expansion]"
  done_
}

@test "zsh gives one body to every name before (): it is judged as commands (#780)" {
  # Never run one of these, whatever its body: zsh names a function after each word, so a body that
  # uses echo calls itself, and in a \$(...) forks without end. Here they are text for the hook.
  refused $'echo $(echo $(cat <<-E\nE\necho a >&2 f() { cat <<-E | cat\n$('"$D"$')\nit\'s\nE\necho b; }; f))' \
    $'echo $(echo a >&2 f() { x=(a ")"\n b)\necho $('"$D"$'; :); }; f; (echo b))' "echo \$(echo a f() $K)"
  done_
}

@test "each reading of a heredoc in \$(...) is judged once per state, and none is dropped (#780)" {
  # The end bash 3.2 finds leaves the rest of the text to be read again: with the cwd moved in
  # between, the same lines are judged from both places.
  refused "${P}cd sub"$'\n'"$P$D" "x=\"\$(cat <<'E'
a) b
E
)\"
${P}cat <<E
\$($D)
E"
  # Only one of the two readings moves the cwd before the last line.
  expect deny $': $(cat <<\'E\'\n)\ncd /etc\nE\n)\n'"$P"'rm -rf x' "$LANE"
  expect deny "$P"$': $(cat <<\'E\'\n)\ncd /etc\nE\n)\nrm -rf x' "$LANE"
  expect allow "$P${P}rm -rf x" "$LANE"
  # Doubling per heredoc, this took over 120 seconds; 10 leaves room for a loaded host.
  local c="" k
  for ((k = 0; k < 16; k++)); do c+=$P; done
  export WAAAGH_LANE_SAFETY_DEADLINE=10
  expect allow "${c}echo done" "$LANE"
  expect deny "$c$D" "$LANE" "protected path $HOME/.ssh"
  done_
}
