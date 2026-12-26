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

@test "ordinary comments, cases, quotes and braces are still allowed (#780)" {
  allowed $'x=$(\n  # count these (not all) yet\n  ls | wc -l   # ok; done\n); echo "$x"' $'cat <(\n  # all (of) them\n  ls)' \
    'echo $(echo a#b) ${#x} $#' "S=\$(cat <<'E'
a) b # it's
E
); D=$LANE/z; echo ok"
  allowed 'v=x; case $v in -h | --help) echo help;; *) echo "no (such) arg";; esac' 'echo "$(grep -c case f)"; echo ok' \
    "git commit -m \"\$(cat <<'E'
In this case (rare) we use {x}, and esac.
E
)\""
  allowed "echo \${x/a/b} # it's" "echo \$[1+1] \${#x} # don't (y" "(( n = 1 )); echo \$n # it's" $'(cd a && ls) # it\'s\necho ok' \
    "cat <(ls) # it's" "a=(b c) # it's" 'for ((i=0;i<3;i++)); do echo $i; done # (x' 'diff <(sort a) <(sort b) # (x' 'ls *(N)'
  allowed 'echo "${x:-(none)}" "$(echo "${x:-none}")" "$(basename "${f%.*}")"' "echo \"\${x}don't\" \${x:-a b}"
  allowed 'mkdir -p {a,b}/{c,d}; echo f{1..3} {x,{y,z}}' 'echo HEAD@{1} HEAD^{tree} {}' '{ ls; } | cat' 'f() { ls; }; f' '[[ a ]] && { ls; }'
  allowed "XY=$LANE/a; XY=$LANE/b; echo a > \$XY" "D=$LANE/x; export A=1; echo \"{ \\\"a\\\": 1 }\"; rm -rf \$D" \
    "D=$LANE/x; export A=1; ls f{1..3}; rm -rf \$D" "D=$LANE/x; export A=1; echo '{\"a\": 1}'; rm -rf \$D"
  done_
}

@test "text not every shell reads alike is refused with what to write instead (#780)" {
  unsure "echo \${x:-{}; $D; echo }"
  expect deny "echo \${x:-{}; $D; echo }" "$LANE" "a { inside \${...}; quote it"
  allowed "echo \${x:-'{'}; echo b"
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
    "echo \$((1 + \`echo \\\"a; $D; \\\"\`))" $'echo $((1<<E\n+$('"$D"$')\n))' $'echo $((echo ")" in\n'"$D"$'\n))'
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
  for c in 'export P{W,}D=/' '[[ a ]] { export P{W,}D=/ }' '[[ a ]] export P{W,}D=/ ' '{ export P{W,}D=/; }' 'printf -v P{W,}D %s /' \
    "eval 'export P{W,}D=/'" 'f() { export P{W,}D=/; }; f' $'cat <<E\ntrue \'\nE\nexport P{W,}D=/\ntrue # \'\ntrue'; do
    expect deny "awk '{a[i]=1; n=2}' f; $c; rm -rf \$PWD/etc" "$LANE" "[ls-vars-moved]"
  done
  # printf with anything between it and its format.
  for c in "printf >&2 -v P{W..W}D %s /" "printf 2>&1 -v P{W..W}D %s /" "printf >&1x -v P{W..W}D %s /" "{ printf <&- -v P{W..W}D %s /; }" \
    "X=1 printf >&2 -v P{W..W}D %s /" "printf \$(echo -v) P{W..W}D %s /" '>&1awk export P{W,W}D=/'; do
    expect deny "$c; rm -rf \$PWD/etc" "$LANE" "[ls-vars-moved]"
    expect ask "$c; rm -rf \$PWD/etc" "$MAIN" "[ls-vars-moved]"
  done
  # A number the hook cannot be sure of keeps the arithmetic judged as commands.
  for c in 'S=$(cat f)' "S='a[1]'" 'read S' 'S=1; S=$x' 'export S=1' 'for S in $(ls); do :; done' 'S=1; (S=x)' 'S=1; unset S' true \
    'echo S=5' 'S=5 true' 'S=5 | true' 'if false; then S=5; fi' "S=5; printf >&2 -v S{,} %s 'a[1]'" 'PATH=x; S=5'; do
    expect deny "$c; echo \$(( \$S * 2 ))" "$LANE" "[ls-cmd-expansion]"
  done
  expect deny 'echo $(( $S * 2 )); S=5' "$LANE" "[ls-cmd-expansion]"
  # An assignment or loop that may not have run in this shell gives none.
  for c in $'false &&\nS=5' $'true ||\n S=5' $'false |\nS=5' 'S=5 && true & true' 'false && for S in 1 2; do :; done' 'for S in  ; do :; done' \
    'for S in 1 2; do :; done | cat' 'for S in 1 2; do :; done & true' 'if false; then for S in 1 2; do :; done; fi' 'true | { for S in 1 2; do :; done; }' \
    'for S in 1 2; do :; done >f 2>&1 | cat' 'for x in $E; do for S in 1 2; do :; done; done' \
    'for x in $E; do for j in 1 2; do :; done; for S in 1 2; do :; done; done'; do
    expect deny "$c; echo \$(( \$S * 2 ))" "$LANE" "[ls-cmd-expansion]"
  done
  expect allow 'for f in a b; do echo $f; done >f; for i in 1 2; do for j in 1 2; do echo $(( $i * $j )); done; done'
  # Names bash or zsh give a meaning, or tie to another name.
  for c in PS1 prompt RPS1 PS4 HISTCHARS watch argv status USERNAME BASH_COMMAND OLDPWD REPLY; do
    expect deny "$c=5; echo \$(( \$$c + 1 ))" "$LANE" "[ls-cmd-expansion]"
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

@test "a file written by heredoc through a variable is judged by its path, whatever it holds (#780)" {
  local c="" f k body
  # Scripts that hold read, local, braces and globs of their own.
  for f in "$SCRIPTS/../../../dev/pre-push.sh" "$SCRIPTS/lane-claim.sh"; do
    body=$(<"$f")
    expect allow "D=$LANE/x; mkdir -p \$D; cat > \$D/f <<'EOF'"$'\n'"$body"$'\nEOF\n'"ls -l \$D" "$LANE"
    expect allow "D=$LANE/x; export A=1; cat > \$D/f <<'EOF'"$'\n'"$body"$'\nEOF\n'"ls -l \$D" "$LANE"
  done
  # A quoted argument of a plain command, and a loop that reads.
  expect allow "D=$LANE/x; cat > \$D/f <<'EOF'"$'\nread {x\nEOF\n'"gh api graphql -f query='query{a(b:1){c{id}}}' | while read -r t; do gh api graphql -f query='mutation(\$t:ID!){d(e:{f:\$t}){g}}' -f t=\"\$t\"; done" "$LANE"
  expect allow "D=$LANE/x; export B=1; A=(); cat > \$D/f <<'EOF'"$'\nread {x\nEOF' "$LANE"
  expect deny $'D=/etc/x; cat > $D/f <<\'EOF\'\nread x {\nEOF' "$LANE" "[ls-write-outside]"
  # Outside the body the same words count, before it and after it.
  expect deny "export P{W,}D=/; cat > f <<'EOF'"$'\n'"$body"$'\nEOF\nrm -rf $PWD/etc' "$LANE" "[ls-vars-moved]"
  expect deny $'cat > f <<\'EOF\'\nx\nEOF\nexport P{W,}D=/; rm -rf $PWD/etc' "$LANE" "[ls-vars-moved]"
  # 60 names: each one searched for by itself took over 60 seconds in bash 3.2.
  for ((k = 0; k < 60; k++)); do c+="v$k=$LANE/f$k"$'\n'; done
  c+=$'export A=1; ls {a,b}\n'
  for ((k = 0; k < 60; k++)); do c+="echo a > \$v$k"$'\n'; done
  export WAAAGH_LANE_SAFETY_DEADLINE=15
  expect allow "$c" "$LANE"
  done_
}

@test "limits: a command over them is refused, and a call leaves nothing running (#780)" {
  local pid k n out
  # On stdin: Linux takes no argument this long.
  head -c 1000100 /dev/zero | tr '\0' a | jq -Rsc --arg d "$LANE" '{tool_name: "Bash", tool_input: {command: ("echo " + .)}, cwd: $d}' >"$T/long"
  out=$("$SCRIPTS/lane-safety.sh" <"$T/long")
  [[ "$out" == *'"deny"'*"[ls-out-of-time]"* ]]
  out=$(jq -c --arg d "$MAIN" '.cwd = $d' "$T/long" | "$SCRIPTS/lane-safety.sh")
  [[ "$out" == *'"ask"'*"[ls-out-of-time]"* ]]
  # An awk that never answers: the limit of 2 seconds holds, and it ends with the call.
  mkdir -p "$T/stub"
  printf '#!/bin/bash\necho $$ >>%q\nexec sleep 60\n' "$T/pids" >"$T/stub/awk"
  chmod +x "$T/stub/awk"
  out=$(PATH="$T/stub:$PATH" WAAAGH_LANE_SAFETY_DEADLINE=2 "$SCRIPTS/lane-safety.sh" <<<"$(payload "ls" "$LANE")" 2>"$T/err")
  [[ "$out" == *'"deny"'*"[ls-deadline]"* ]]
  [ ! -s "$T/err" ]
  [ -s "$T/pids" ]
  while read -r pid; do
    for ((k = 0; k < 50; k++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    ((k < 50)) || { kill -KILL "$pid"; echo "awk $pid outlived the call"; return 1; }
  done <"$T/pids"
  # Nor does anything go on when the hook is killed, alone or with its process group.
  payload "ls" "$LANE" >"$T/in"
  for k in "" -; do
    : >"$T/pids"
    set -m
    PATH="$T/stub:$PATH" WAAAGH_LANE_SAFETY_DEADLINE=60 "$SCRIPTS/lane-safety.sh" <"$T/in" >/dev/null 2>&1 3>&- &
    pid=$!
    set +m
    for ((n = 0; n < 200; n++)); do [ ! -s "$T/pids" ] || break; sleep 0.05; done
    [ -s "$T/pids" ]
    kill -KILL -- "$k$pid"
    pid=$(head -n 1 "$T/pids")
    for ((n = 0; n < 50; n++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    ((n < 50)) || { kill -KILL "$pid"; echo "awk $pid outlived the killed hook ($k)"; return 1; }
  done
  # Nor when it is killed after its limit went by while it was stopped, as on a Mac that slept.
  : >"$T/pids"
  PATH="$T/stub:$PATH" WAAAGH_LANE_SAFETY_DEADLINE=2 "$SCRIPTS/lane-safety.sh" <"$T/in" >/dev/null 2>&1 3>&- &
  k=$!
  for ((n = 0; n < 200; n++)); do [ ! -s "$T/pids" ] || break; sleep 0.05; done
  [ -s "$T/pids" ]
  kill -STOP "$k"
  sleep 3
  kill -KILL "$k"
  pid=$(head -n 1 "$T/pids")
  for ((n = 0; n < 50; n++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  ((n < 50)) || { kill -KILL "$pid"; echo "awk $pid outlived the hook killed after its limit"; return 1; }
  # A caller that closed stderr still gets the answer.
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload "rm -rf ~/.ssh" "$LANE")" 2>&-)
  [[ "$out" == *'"deny"'* ]]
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

@test "a comment or a case arm inside \$(...) hides no command (#780)" {
  local c
  for c in $'cat <<E\n$(echo a #)\nrm -rf /\n)\nE' $'x=$(echo a #)\'\nrm -rf /\n) #\'' 'echo $(case x in x) rm -rf /;; esac)'; do
    expect deny "$c" "$LANE"
    expect ask "$c" "$MAIN"
  done
  refused $'cat <<-E\n\t$(echo a #)\n\trm -rf /\n\t)\n\tE' $'echo `echo a #)\nrm -rf /\n`' $'cat <(echo a #)\nrm -rf /\n)' \
    $'x=$(echo $(echo b #)\nrm -rf /\n))' 'echo "$(case x in x) rm -rf /;; esac)"' $'cat <<E\n$(case x in x) rm -rf /;; esac)\nE' \
    'echo $(case x in x) case y in y) rm -rf /;; esac;; esac)' $'echo $(case x in x) echo a #)\nrm -rf /;; esac)'
  done_
}

@test "a brace expansion that spells a recorded name for a setter, eval too, leaves its value unknown (#780)" {
  local c
  for c in 'export {X,}Y=/' 'declare X{Y,Z}=/' 'eval {X,}Y=/' 'eval X{Y,Z}=/' 'eval "{X,}Y=/"' 'eval -- {X,}"Y"=/' 'builtin eval {X,}Y=/' \
    'eval true\; {X,}Y=/' 'eval X{Y..Y}=/'; do
    expect deny "XY=$LANE/x; $c; rm -rf \$XY/etc" "$LANE" "[ls-vars-moved]"
    expect ask "XY=$LANE/x; $c; rm -rf \$XY/etc" "$MAIN" "[ls-vars-moved]"
  done
  # An eval whose braces and globs spell another name says nothing about this one.
  allowed "XY=$LANE/x; eval ls {a,b} *.txt; rm -rf \$XY/etc" "XY=$LANE/x; eval {A,B}=1; rm -rf \$XY/etc"
  done_
}
