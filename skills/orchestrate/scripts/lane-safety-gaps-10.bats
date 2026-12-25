#!/usr/bin/env bats
# lane-safety-gaps.bats, part 10 (#112): the forms of #902. Helpers: lane-safety-gaps-common.bash.
# Every command here is JSON text on the hook's stdin; none is ever run.

load lane-safety-gaps-common

# ways_out: links from the lane to a home and to the checkout.
ways_out() {
  mkdir -p "$LANE/sub" "$LANE/build"
  echo b >"$LANE/sub/b.txt"; echo x >"$LANE/x1"; echo f >"$HOME/f"
  ln -s "$HOME" "$LANE/hm"; ln -s ../main "$LANE/up"
}

@test "find -fprint, -fprint0, -fprintf and -fls: the file is judged as a write (#902)" {
  ways_out
  local c
  for c in 'find sub -fprint ../main/zz' 'find sub -fprint hm/zz' 'find sub -name x -fprint0 ~/zz' 'find sub -fprintf ../main/zz %p' \
    'find sub -fls $HOME/zz' 'bfs sub -fprint up/zz' 'find sub -exec find sub -fprint ../main/zz \;' 'find sub -name x -o -fprint ../main/zz' \
    'echo ../main/zz | xargs find sub -fprint' 'echo ../main/zz | xargs -I{} find sub -fprint {}'; do
    expect deny "$c" "$LANE"
  done
  expect deny 'find sub -fprint ../main/zz' "$LANE" "[ls-write-outside]"
  for c in 'find sub -fprint build/list' 'find sub -fprint /dev/null' 'find sub -fprintf build/list "%p\n"' 'find sub -name -fprint' \
    'find sub -exec grep -e -fprint ../main/a {} +'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find -fprint0 PATH before any start: macOS's find reads -f print0, and PATH as a start (#902)" {
  mkdir -p "$HOME/.ssh"
  expect ask 'find -fprint0 ~/x -exec touch {} +' "$MAIN"
  expect deny 'find -fprint0 ~ -delete' "$MAIN" "[ls-protected]"
  expect deny 'find -fstype ../main -delete' "$LANE"
  expect allow 'find -fstype nfs -print' "$LANE"
  expect allow 'find . -name x -fstype nfs' "$LANE"
  done_
}

@test "rm of a name a loop reads from its input is refused, as xargs rm is (#902)" {
  local c
  for c in 'find ../main | while read -r f; do rm "$f"; done' "find ../main -print0 | while IFS= read -r -d '' f; do rm -f -- \"\$f\"; done" \
    'while read -r f; do rm "$f"; done < <(find ../main)' 'cat list | while read -r a f; do unlink "$f"; done' \
    'ls ../main | while read -r f; do rm "../main/$f"; done' 'find ../main | while read; do rm "$REPLY"; done' \
    'for f in $(find ../main -type f); do rm "$f"; done' 'mapfile -t fs < <(find ../main); rm "${fs[@]}"' \
    'mapfile -t fs < <(find ../main); for f in "${fs[@]}"; do rm "$f"; done' "bash -c 'find ../main | while read -r f; do rm \"\$f\"; done'"; do
    expect deny "$c" "$LANE" "[ls-read-delete]"
  done
  expect ask 'find . | while read -r f; do rm "$f"; done' "$MAIN" "[ls-read-delete]"
  expect deny 'for i in $(seq 1 3); do echo; done; for i in $(find ../main); do rm "$i"; done' "$LANE" "[ls-read-delete]"
  expect deny 'for i in $(seq 1 3) $(find ../main); do rm "$i"; done' "$LANE" "[ls-read-delete]"
  for c in 'find sub | while read -r f; do echo "$f"; done' 'read -r n <x; rm "$file"' 'while read -r f; do grep x "$f"; done <list; rm a.txt' \
    'rm "$f"' 'find sub | while read -r f; do rm build/x; done' 'for i in $(seq 1 3); do rm -f "out.$i"; done'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find under xargs: the input is a start the hook cannot see (#902)" {
  local c
  for c in 'echo ../main | xargs find sub -delete' 'echo ../main | xargs -I{} find {} -delete' 'echo ../main | xargs -I{} find {} -exec rm {} \;' \
    'echo ../main | xargs -I% find % -type f -delete' 'echo ../main | xargs find sub -exec rm {} +' 'echo .. | xargs -I{} find sub/{} -delete'; do
    expect deny "$c" "$LANE" "[ls-xargs-delete]"
  done
  expect deny 'echo ../main | xargs find sub -exec touch {} +' "$LANE" "[ls-xargs-write]"
  expect deny 'echo ../main/f | xargs fd . sub -x rm' "$LANE" "[ls-xargs-delete]"
  expect ask 'echo ../main | xargs find sub -delete' "$MAIN" "[ls-xargs-delete]"
  for c in 'echo sub | xargs find -type f' 'cat dirs | xargs -I{} find {} -name x' 'cat dirs | xargs -I{} find {} -type f -exec grep -l x {} +' \
    'cat names | xargs -I% find sub -name % -print' 'cat l | xargs fd . sub -x grep x'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find: a variable set to an action where its value is not known is refused (#902)" {
  ways_out
  local c
  for c in "true && X='../main -delete'; find \$X" "bash -c 'X=\"../main -delete\"; find \$X'" "declare X='../main -delete'; find \$X" \
    "true && X=-delete; find \"\$X\"" "true && N='9 -delete'; find hm/ -limit \$N" "true && N='x -delete'; find ../main -name \$N" \
    "true && N='x -exec rm {} +'; find ../main -name \${N}" "for X in 'hm/ -delete'; do find \$X; done"; do
    expect deny "$c" "$LANE" "[ls-cmd-expansion]"
  done
  for c in 'find $X' 'find "$D" -name x' 'find ../main -name $N' 'D=$(git rev-parse --show-toplevel); find $D -name x' 'for d in a b; do find $d -type f; done' \
    "true && N='x -delete'; find ../main -name \"\$N\"" 'D=$(pwd); find $D -name x; find build -delete' 'true && D=sub; find $D -type f'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "ln run again to one name follows the link it made before (#902)" {
  ways_out
  local c
  for c in 'ls -d ../main | xargs -I{} ln -sf {} new' 'ls -d ../main | xargs -I % ln -s % new' 'for f in ../main "$D"; do ln -sf $f new; done' \
    'find ../main | while read -r f; do ln -s "$f" new; done' 'for f in a "$D"; do if [ -e x ]; then ln -sf "$f" new; fi; done'; do
    expect deny "$c" "$LANE" "[ls-ln-again]"
  done
  for c in 'ls sub | xargs -I{} ln -s ../sub/{} build/{}' 'ls sub | xargs -I{} ln -s ../sub/{} build' 'for f in a b; do ln -sf "$PWD/$f" "build/$f"; done' \
    'for f in $X; do ln -sfn "$f" new; done' 'ln -sf "$X" new' 'if true; then ln -sf "$X" new; fi' 'for f in a b; do echo "$f"; done; ln -sf "$X" new' \
    'for f in $X; do ln -sf "$f" build; done'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find -exec mv or cp -a of links to one name: the next run writes where a link leads (#902)" {
  ways_out
  local c
  for c in 'find . -type l -exec mv {} new \;' 'find . -type l -exec cp -a {} x1 \;' 'find . -type l -exec cp -P {} x1 \;' \
    'find . -exec cp -R {} new \;' 'find . -maxdepth 1 -type l -exec mv -f {} new \;'; do
    expect deny "$c" "$LANE" "[ls-write-outside]"
  done
  for c in 'find . -type l -exec cp -a {} build/ \;' 'find . -type l -exec mv {} build \;' 'find . -type f -exec mv {} new \;' \
    'find sub -type l -exec mv {} new \;' 'find . -name x -exec mv {} new/ \;'; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "find -exec mv or cp -R: only links that find's -name can match are judged (#902)" {
  ways_out
  mkdir -p "$LANE/bin" "$MAIN/build"
  local i c
  for i in {1..20}; do ln -s ../sub/b.txt "$LANE/bin/l$i"; done
  ln -s "$HOME" "$MAIN/build/home"
  for c in "mkdir -p logs && find . -name '*.log' -exec mv {} logs \\;" "find . -iname '*.LOG' -exec mv {} logs \\;" \
    "OUT=\$(mktemp -d); find ../main/build -name '*.app' -exec cp -R {} \"\$OUT\" \\;"; do
    expect allow "$c" "$LANE"
  done
  # A link the test may pass; too many of them; and tests that rule nothing out.
  for c in "find . -name 'h*' -exec mv {} new \\;" "find . -iname 'H*' -exec mv {} new \\;" "find hm -name 'hm' -exec mv {} new \\;"; do
    expect deny "$c" "$LANE" "[ls-write-outside]"
  done
  expect ask "find . -name 'l*' -exec mv {} new \\;" "$LANE" "[ls-find-links]"
  for c in "find . -name x -o -name y -exec mv {} new \\;" "find . ! -name x -exec mv {} new \\;" \
    "find . -name [hl]* -exec mv {} new \\;" "find . -exec mv {} new \\; -name x" "echo -o | xargs -I% find bin -name x % -exec mv {} new \\;"; do
    expect deny "$c" "$LANE"
  done
  done_
}

@test "ln in a loop into a directory an earlier mkdir makes is allowed (#902)" {
  ways_out
  local c l='for f in $(ls sub); do ln -s "$PWD/sub/$f" links/; done' n='for f in $(ls sub); do ln -s "$PWD/sub/$f" links; done'
  for c in "mkdir -p links; $l" "mkdir -p links; $n" "mkdir links && $n" "mkdir -p links/a && $n" "mkdir links; mkdir links/a; ${n/links;/links/a;}" \
    "cd sub && mkdir -p links; ${n/ls sub/ls}" "mkdir -p links || exit 1; $n" "[ -d links ] || mkdir links; $n" "D=links; mkdir -p \"\$D\"; ${n/links;/\"\$D\";}" \
    'for f in $(ls sub); do mkdir -p links; ln -s "$PWD/sub/$f" links; done' "if true; then mkdir links; $n; fi" "mkdir links; mv x1 links; $n" \
    'mkdir -p links && ls sub | xargs -I{} ln -s "$PWD/sub/{}" links' "bash -c 'mkdir links; for f in \$(ls sub); do ln -s \"\$f\" links; done'" $'mkdir -p links\n'"$n"; do
    expect allow "$c" "$LANE"
  done
  # The mkdir may not have run, may have failed, or its directory is gone again.
  for c in "$n" "mkdir other; $n" "true || mkdir links; $n" "false && mkdir links; $n" "mkdir links || $n" "mkdir links & $n" "mkdir links | cat; $n" \
    "if false; then mkdir links; fi; $n" "if x; then mkdir links; else $n; fi" "mkdir links; rm -rf links; $n" "mkdir links; rmdir l*; $n" "mkdir links; mv links z; $n" \
    "mkdir gone/links; $n" "mkdir gone/links; ${n/links;/gone/links;}" "f() { mkdir links; }; $n" "false && (true; mkdir links); $n" "false && { true; mkdir links; }; $n" \
    "xargs mkdir links <l; $n" "$n; mkdir links" "mkdir x1; ${n/links;/x1;}" "[ -d build ] || mkdir links; $n" "for g in \$X; do mkdir links; done; $n"; do
    expect deny "$c" "$LANE" "[ls-ln-again]"
  done
  done_
}

@test "find -exec mv or cp -R: a directory mkdir makes, or a destination in a variable, does not ask (#902)" {
  ways_out
  mkdir -p "$LANE/bin"
  local i c
  for i in {1..20}; do ln -s ../sub/b.txt "$LANE/bin/l$i"; done
  for c in "mkdir -p logs && find . \\( -name '*.log' -o -name '*.out' \\) -exec mv {} logs \\;" "find \"\$BUILD\" -name '*.app' -exec cp -R {} \"\$OUT\" \\;" \
    "OUT=\$(mktemp -d); find \"\$SRC\" -name '*.app' -exec cp -R {} \"\$OUT\" \\;" "D=build; find . -type l -exec mv {} \"\$D\" \\;" \
    "find bin -exec cp -R {} \"\$OUT\" \\;"; do
    expect allow "$c" "$LANE"
  done
  expect ask "find bin \\( -name '*.log' -o -name '*.out' \\) -exec mv {} logs \\;" "$LANE" "[ls-find-links]"
  expect ask "true || mkdir logs; find bin -exec mv {} logs \\;" "$LANE" "[ls-find-links]"
  expect ask "find \"\$BUILD\" -name '*.app' -exec cp -R {} new \\;" "$LANE" "[ls-find-links]"
  expect ask "D=new; find \"\$BUILD\" -name '*.app' -exec cp -R {} \"\$D\" \\;" "$LANE" "[ls-find-links]"
  # A link the scan did find is still judged.
  expect deny "find . -name 'h*' -exec cp -R {} \"\$OUT\" \\;" "$LANE" "[ls-write-outside]"
  done_
}

@test "fd -x: a variable that may end it leaves paths and commands behind (#902)" {
  ways_out
  local c
  for c in "P=';'; fd . sub -x true \$P hm/ -x rm" "X=sub; P=';'; fd . \"\$X\" -x true \$P ../main -x touch" "P=';'; fd . sub -x rm {} \$P ../main"; do
    expect deny "$c" "$LANE"
  done
  for c in 'fd . sub -x grep "$P" {}' 'fd . sub -x cp {} "$D"' 'fd . sub -x grep "$P" {} ../main/a'; do expect allow "$c" "$LANE"; done
  done_
}

@test "nocaseglob: a glob is judged as what it matches in either case (#902)" {
  ways_out
  local c
  for c in 'shopt -s nocaseglob; rm H?/f' 'shopt -s nocaseglob; rm -rf H?/f' 'setopt NO_CASE_GLOB; rm H?/f' 'unsetopt caseglob; rm H?/f' \
    "bash -O nocaseglob -c 'rm H?/f'" 'shopt -s nocaseglob; echo x >H?/f' 'shopt -s nocaseglob; find H?/f -exec rm {} \;' 'shopt -s nocaseglob; rm h?/f'; do
    expect deny "$c" "$LANE"
  done
  for c in 'rm H?/f' 'shopt -s nocaseglob; rm S?B/b.txt' 'shopt -s nocaseglob; ls H?'; do expect allow "$c" "$LANE"; done
  done_
}

@test "a value set after && or by a for loop's words is judged where a write or rm names it (#902, #708)" {
  local c
  for c in 'true && F=../main/x; echo y > $F' 'cd sub && F=../../main/x && echo y > "$F"' 'true && F=../main/x; cp a.txt ${F}' 'export F=../main/x; echo y > $F' \
    'true && F=../main; echo y > $F/x' 'for f in ../main/a b; do echo y > "$f"; done' "bash -c 'F=../main/x; echo y > \$F'"; do
    mkdir -p "$LANE/sub"
    expect deny "$c" "$LANE" "[ls-write-outside]"
  done
  expect deny 'for f in ../main/*; do rm "$f"; done' "$LANE" "[ls-delete-outside]"
  expect deny 'true && F=../main/x; rm $F' "$LANE" "[ls-delete-outside]"
  for c in 'true && F=out; echo y > $F' 'true && F=/dev/null; echo y > $F' 'for f in a b; do echo y > "$f.txt"; rm "$f"; done' 'echo y > $F' \
    'true && F=$(mktemp); echo y > $F'; do
    expect allow "$c" "$LANE"
  done
  # A refusal for a rewrite gets no second finding, which would ask the owner (#704).
  expect deny 'true && F=../main; rm -rf $F' "$LANE" "[ls-rm-var]"
  done_
}

@test "a glob met when the hook's time is up is refused unexpanded (mutant glob_expand.2:drop, #902)" {
  mkdir -p "$LANE/sub"
  expect allow 'echo x > s*/y' "$LANE"
  export SECONDS=100000
  expect deny 'echo x > s*/y' "$LANE" "glob left unexpanded: the hook ran out of time"
  done_
}

@test "zsh glob syntax in a word with braces is refused (mutant pre_words.5:drop, #902)" {
  expect deny 'rm -f {a,b}^c' "$LANE" "[ls-zsh-glob]"
  expect deny 'rm -f {a}(N)' "$LANE" "[ls-zsh-glob]"
  expect deny 'rm -f $X/{a}/*~keep' "$LANE" "[ls-zsh-glob]"
  expect allow 'rm -f $X/{a}/keep' "$LANE"
  done_
}

@test "a for loop's words end at a newline too: find's own -exec in the body is no value (#902)" {
  ways_out
  expect allow $'for d in a b\ndo\n  find $d -type f -exec grep -l x {} +\ndone' "$LANE"
  expect allow $'for d in "a" \'b\'\ndo\n  find $d -type f -exec grep -l x {} +\ndone' "$LANE"
  local c
  for c in $'for X in \'hm/ -delete\'\ndo\n  find $X\ndone' $'for X in a \\\n  \'hm/ -delete\'\ndo\n  find $X\ndone' \
    "for X in 'a;b' 'hm/ -delete'; do find \$X; done" $'for X in "hm/\n-delete"; do find $X; done'; do
    expect deny "$c" "$LANE" "[ls-cmd-expansion]"
  done
  # A command inside the word list has its own -exec: that is no value either.
  for c in "for d in \$(find ../main -type d -exec test -e {}/Cargo.toml \\; -print); do find \"\$d\" -name '*.rs'; done" \
    "for d in \$(find sub \\( -name a -o -name b \\) -exec grep -l \"\$(cat x)\" {} +); do find \$d -name x; done" \
    "for d in \"\$(find sub -exec echo {} +)\"; do find \$d -name x; done" 'for d in `find sub -exec echo {} +`; do find $d -name x; done'; do
    expect allow "$c" "$LANE"
  done
  for c in "for X in \$(ls sub) 'hm/ -delete'; do find \$X; done" "for X in \"\$(ls sub) -delete\"; do find \$X; done" \
    "for X in \$HOME '\$(x) -delete'; do find \$X; done" "for X in '\$( -delete )'; do find \$X; done" "for X in \`ls\` \"\$HOME -delete\"; do find \$X; done"; do
    expect deny "$c" "$LANE" "[ls-cmd-expansion]"
  done
  done_
}

@test "a loop's body is judged with that loop's own values, not an earlier loop's (#902)" {
  local c a='for f in ../main/a; do cat "$f"; done; '
  for c in "$a"'for f in x y; do echo hi > "$f"; done' "$a"'for f in x y; do rm "$f"; done' $'for f in ../main/a\ndo\n  cat "$f"\ndone\nfor f in x y\ndo\n  rm "$f"\ndone' \
    'cat list | while read -r f; do cat "$f"; done; for f in x y; do rm "$f"; done' "if true; then $a"'for f in x y; do rm "$f"; done; fi' \
    "$a"'for f in x; do for g in y; do rm "$f" "$g"; done; done'; do
    expect allow "$c" "$LANE"
  done
  # The name may still hold the earlier value: the second loop may not run, runs in a subshell, has a
  # word the hook cannot read, or sets the name itself.
  for c in "$a"'for f in $X; do :; done; rm "$f"' "$a"'for f in x; do :; done | cat; rm "$f"' "$a"'false && for f in x; do :; done; rm "$f"' \
    "$a"'for f in $f; do rm "$f"; done' "$a"'for f in x $f; do rm "$f"; done' "$a"'for f in x; do f=../main/b; rm "$f"; done' \
    "$a"'for g in x; do rm "$f"; done' "$a"'(for f in x; do rm "$f"; done); rm "$f"' \
    'for f in ../main/a; do x=$(rm "$f"); done; for f in x; do echo "$f"; done'; do
    expect deny "$c" "$LANE" "[ls-delete-outside]"
  done
  expect deny 'cat l | while read -r f; do cat "$f"; done; for f in x; do cat "$f"; done; rm "$f"' "$LANE" "[ls-read-delete]"
  done_
}

@test "xargs -I: the replace string as the value of a find test is no start (#902)" {
  mkdir -p "$LANE/sub"
  local c x='cat names | xargs -I% find'
  for c in "$x sub -name % -delete" "$x . -name '%.txt' -delete" "$x . -type f -name '%' -exec rm {} \\;" "$x sub -name '*.o' -newer % -delete" \
    "$x \$PWD -name '%.txt' -delete" "$x . -name % -print" "$x . -mindepth 1 -name % -delete" "cat names | xargs -I{} find sub -name '{}.txt' -delete"; do
    expect allow "$c" "$LANE"
  done
  # A start after all: the value of nothing, of a primary that some find lacks, or after words that
  # may shift it; and find's own {} when that is the replace string.
  for c in "$x sub -name % % -delete" "$x sub -name -name % -delete" "$x sub -newer \$X % -delete" "$x sub -name * % -delete" \
    "$x sub -name {a,-name} % -delete" "$x sub -name x -fprint -name % -delete" "$x sub -fprintf out -name % -delete" "$x sub -exec grep x {} \\; % -delete" \
    "$x sub -flags % -delete" "$x sub -name {a,%} -delete" "$x . -name {a,%} -delete" "$x . -name *% -delete" "$x . -name [ab]% -delete" \
    "$x . -name \$X% -delete" 'cat names | xargs -I{} find sub -name {} -exec rm {} \;'; do
    expect deny "$c" "$LANE" "[ls-xargs-delete]"
  done
  # The input may be the lane's own name, or a `*`, which takes the whole lane.
  for c in "$x \$PWD -name % -exec rm -rf {} +" "$x . -name % -delete" "$x \$PWD -name % -delete" "$x . -iname '%' -delete" "$x . -name '%*' -delete" \
    'cat names | xargs -I{} find . -name {} -delete'; do
    expect deny "$c" "$LANE" "[ls-rm-lane-root]"
  done
  expect deny "$x ../main -name % -delete" "$LANE" "[ls-delete-outside]"
  done_
}

# owner CMD: the verdict in a worktree that is no registered lane, with a session id.
owner() {
  local out
  out=$(jq -cn --arg c "$1" --arg d "$T/own" '{session_id: "s1", tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' |
    ORCHESTRATE_STATE_DIR="$T/state2" "$SCRIPTS/lane-safety.sh")
  jq -r '.hookSpecificOutput.permissionDecision' <<<"$out"
}

@test "a finding of #902 beside a refusal for a rewrite leaves it a refusal (#704)" {
  git -C "$MAIN" worktree add -q "$T/own" -b own
  mkdir -p "$T/own/sub"
  local c
  for c in 'find sub -fprint ../main/zz -name x $OPTS' 'find sub -fprint ../main/zz; rm -rf $Y' 'rm -rf $Y; true && F=../main/x; echo y > $F' \
    'rm -rf $Y; echo a | xargs find sub -delete' 'rm -rf $Y; find sub | while read -r f; do rm "$f"; done'; do
    [ "$(owner "$c")" = deny ] || { echo "[$c]: not deny"; return 1; }
    [ "$(owner "$c")" = ask ] || { echo "[$c] again: not ask"; return 1; }
  done
  [ "$(owner 'find sub -fprint ../main/zz')" = ask ]
}

@test "an action in a variable's value counts only as a word of its own, and not inside \$(...) (#902)" {
  mkdir -p "$LANE/sub"
  local c d='D="$(find sub -name Cargo.toml -exec dirname {} + | sed -n 1p)"; find'
  for c in "$d \"\$D\" -name '*.rs'" "$d \$D -name '*.rs'" 'for s in lane-delete lane-exec; do find sub/$s -name "*.md"; done' \
    'for s in x-rm-y -executable; do find sub/$s -name "*.md"; done' 'x="run with -delete"; find sub -name x; find "$x"' \
    'true && X=--delete-me; find sub/$X -name y' 'true && X=-delete-me; find sub/$X -name y'; do
    expect allow "$c" "$LANE"
  done
  for c in 'true && x="-delete"; find "$x"' 'true && x="hm -delete"; find $x' 'true && X="$(ls sub) -delete"; find $X' 'true && X="$E-delete"; find $X' \
    'true && X="$E-delete"; find "$X"' "true && X=\$'hm\\n-delete'; find \$X" "true && X=\$'hm\\x20-delete'; find \$X" 'true && X="a$IFS-delete"; find $X' \
    'true && X="`ls`-delete"; find $X' "for X in 'hm/ -delete'; do find \$X; done" 'for X in sub -delete; do find $X; done' \
    'for X in a -exec; do find sub $X rm {} +; done' 'X="$(ls "a b" $(ls c)) -exec"; find sub $X rm {} +'; do
    expect deny "$c" "$LANE" "[ls-cmd-expansion]"
  done
  done_
}

@test "ln in a loop to a directory made after rm -rf, or to NAME/ (#902)" {
  mkdir -p "$LANE/sub"
  local c l='for f in $(ls sub); do ln -s "$PWD/sub/$f"'
  for c in "rm -rf links && mkdir links; $l links/; done" "rm -rf links && mkdir links; $l links; done" "$l links/; done" "(mkdir -p links; $l links/; done)"; do
    expect allow "$c" "$LANE"
  done
  # rm may fail, an earlier command may have made the link, and in a subshell the mkdir is not read.
  for c in "rm links && mkdir links; $l links; done" "rm -rf links/. && mkdir links; $l links; done" "ln -s sub links; $l links/; done" "$l links; done" \
    "(mkdir -p links; $l links; done)"; do
    expect deny "$c" "$LANE" "[ls-ln-again]"
  done
  ln -s ../main "$LANE/out"
  expect deny "$l out/; done" "$LANE"
  done_
}

@test "a loop that writes or deletes file by file is not refused for the number of files (#902)" {
  ways_out
  mkdir -p "$LANE/many/d" "$LANE/deep/a/src/m" "$HOME/p"
  touch "$LANE"/many/{1..150}.txt "$LANE/deep/a/src/m/l.rs"
  local c
  for c in 'for f in many/*.txt; do sed -i s/a/b/ "$f"; done' 'for f in many/*.txt; do echo x >> "$f"; cp "$f" "$f.bak"; echo y >> "$f"; done' \
    'for f in out{1..150}.txt; do echo x > "$f"; done' 'for f in img{1..20}_{1..20}.png; do echo x > "$f"; done' 'for f in m*/*.txt; do rm "$f"; done' \
    'for f in deep/*/src/*/*.rs; do sed -i s/a/b/ "$f"; done' 'for f in **/*.rs; do sed -i s/a/b/ "$f"; done' \
    'for f in many/*.txt; do echo x > "$f"; done; echo y > s*/y'; do
    expect allow "$c" "$LANE"
  done
  # The directory, and the matches listed, are still judged.
  for c in 'for f in ../main/*; do echo y > "$f"; done' 'for f in ../main/{1..150}; do echo y > "$f"; done' 'for f in ../main/**/*.rs; do echo y > "$f"; done' \
    'for f in {1..150}/{a,../../main/x}; do echo x > "$f"; done' 'for f in */*/*/f; do echo x > "$f"; done'; do
    expect deny "$c" "$LANE" "[ls-write-outside]"
  done
  expect deny 'for f in hm/{1..150}; do rm "$f"; done' "$LANE" "[ls-delete-outside]"
  # Outside a loop the number still refuses, whatever a loop before it listed.
  for c in 'echo x > many/*.txt' 'rm -f out{1..150}.txt' 'for f in many/*.txt; do echo x > "$f"; done; echo x > many/*.txt'; do
    expect deny "$c" "$LANE" "[ls-glob-many]"
  done
  done_
}

@test "ln -s \$\$ in a loop, a lock, is no changing target (#902)" {
  ways_out
  local c
  for c in 'until ln -s "$$" .lock 2>/dev/null; do sleep 1; done' 'for i in 1 2 3; do ln -s "$$" .lock && break; done' \
    'while ! ln -s pid.$$ .lock; do sleep 1; done'; do
    expect allow "$c" "$LANE"
  done
  for c in 'for i in 1 2; do ln -s "$$$X" .lock; done' 'for i in 1 2; do ln -s "../$$" .lock; done' 'for i in $X; do ln -s "$i" .lock; done'; do
    expect deny "$c" "$LANE" "[ls-ln-again]"
  done
  done_
}
