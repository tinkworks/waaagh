#!/usr/bin/env bats
# lane-safety-gaps.bats, part 3 of 8 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-gaps-common.bash.

load lane-safety-gaps-common

@test "cp/mv/install -tDIR and value options, rsync -t, zsh <x-y> ranges and ~user are judged as the shell runs them (#389)" {
  mkdir -p "$LANE/out"
  local rh
  rh=$(bash -c 'echo ~root')
  # -tDIR (attached), -t inside a cluster, and value options before or after the operands.
  for c in "cp -t$MAIN f" "mv -t$MAIN f" "install -t$MAIN f" "cp -ft $MAIN f" "cp -vt$MAIN f" "mv -ft$MAIN f" \
    "cp f $MAIN/x -S .bak" "cp -S .bak f $MAIN/x" "mv --suffix .bak f $MAIN/x" "install -m 644 f $MAIN/x" \
    "install -m644 -o root f $MAIN/x" "install f $MAIN/x -g wheel" "install -Dm644 f $MAIN/x" \
    "rsync -t out/a $MAIN/README" "rsync -avt out/ $MAIN/x"; do
    expect deny "$c" "$LANE" "outside the lane worktree"
  done
  for c in 'cp -tout f' 'cp -ft out f' 'cp f out/x -S .bak' 'install -m 644 f out/x' 'rsync -t f out/x'; do
    expect allow "$c" "$LANE"
  done
  # zsh numeric ranges are globs, not redirections; bash rejects them. Refused as zsh glob syntax in a
  # write, delete, ln or cd operand; plain words when quoted; reading them is no write.
  for c in 'echo x > <1-10>' 'echo x > out/<->' 'rm -rf <1->' 'rm -f out/f<2-9>' 'ln -s <1-3> l' 'touch d<-5>/x'; do
    expect deny "$c" "$LANE" "zsh glob syntax"
  done
  expect deny 'cd <1-3> && rm -rf x' "$LANE" "unknown after"
  expect ask  'rm -rf <1-10>' "$MAIN" "zsh glob syntax"
  expect allow 'cat <1-10>' "$LANE"
  expect allow "echo x > 'out/<1-10>'" "$LANE"
  expect allow 'echo x > out/a<b' "$LANE"
  expect allow 'cat <out/f' "$LANE"
  # ~user is that user's home, as both shells spell it: judged there, not refused or read as a
  # relative path.
  expect deny  'rm -rf ~root/x' "$LANE" "outside the lane worktree"
  expect deny  'echo x > ~root/.profile' "$LANE" "writes outside"
  expect deny  'D=~root/x; rm -rf "$D"' "$LANE" "outside the lane worktree"
  expect allow 'rm -rf ~root/x' "$MAIN"
  WAAAGH_PROTECTED_PATHS=$rh expect deny 'rm -rf ~root' "$MAIN" "protected path $rh"
  WAAAGH_PROTECTED_PATHS=$rh expect deny 'D=~root/.cache; rm -rf "$D"' "$MAIN" "protected path $rh"
  # zsh reads ~NAME as a parameter's value when one is set (`root=/tmp; echo ~root` is /tmp): a name
  # the command sets or the environment holds, a hash -d, an unknown user and a quoted ~ stay refused.
  for c in 'root=/; rm -rf ~root/x' 'for root in /; do rm -rf ~root; done' 'hash -d w=/; rm -rf ~w' \
    'rm -rf ~nosuchuserzz/x' 'rm -rf ~1/x'; do
    expect ask "$c" "$MAIN" "zsh glob syntax"
  done
  root=/ expect ask 'rm -rf ~root/x' "$MAIN" "zsh glob syntax"
  expect allow "echo x > '~root'/f" "$LANE"
  expect allow "rm -rf './~root'" "$LANE"
  done_
}

@test "git clean: a linked worktree's git dir ignores the common core.worktree unless extensions.worktreeConfig is set (#580 review)" {
  mkdir -p "$LANE/src" "$HOME/.ssh"
  local cfg="$MAIN/.git/config" wcfg="$MAIN/.git/worktrees/lane/config.worktree"
  # git ignores the common config's core.worktree for a linked worktree and cleans the cwd.
  git config -f "$cfg" core.worktree "$LANE/src"
  expect deny "cd ~ && GIT_DIR=$LANE/.git git clean -fdx" "$LANE" "protected path $HOME"
  expect deny "GIT_DIR=$LANE/.git git -C ~ clean -fdx" "$LANE" "protected path $HOME"
  expect deny "cd ~ && GIT_DIR=$LANE/.git git clean -fdx" "$MAIN" "protected path $HOME"
  # config.worktree without the extension: ignored too.
  git config -f "$cfg" --unset core.worktree
  printf '[core]\n\tworktree = %s\n' "$LANE/src" >"$wcfg"
  expect deny "cd ~ && GIT_DIR=$LANE/.git git clean -fdx" "$LANE" "protected path $HOME"
  # With extensions.worktreeConfig git uses config.worktree's, else the common one: the lane.
  git config -f "$cfg" extensions.worktreeConfig true
  printf '[core]\n\tworktree = %s\n' "$LANE" >"$wcfg"
  expect allow "cd ~ && GIT_DIR=$LANE/.git git clean -fdx"
  rm "$wcfg"
  git config -f "$cfg" core.worktree "$LANE"
  expect allow "cd ~ && GIT_DIR=$LANE/.git git clean -fdx"
  # Either one outside the lane is judged.
  printf '[core]\n\tworktree = %s\n' "$HOME" >"$wcfg"
  expect deny "GIT_DIR=$LANE/.git git clean -fdx" "$LANE" "protected path $HOME"
  done_
}

@test "xargs sh -c: the input anywhere but as a whole word refuses a script that may write (#580 review)" {
  local s p
  # A path built from the input (input ../../x makes out/../../x), in any position: refused.
  for s in 'find out/"$0" -delete' 'find "src/$0" -delete' 'find src/${0} -delete' 'find src/$@ -delete' \
    'find "$1"/x -delete' 'cd out/"$0" && git clean -fdx' 'cd out/"$0" && find . -delete' \
    'git -C src/"$0" clean -fdx' 'GIT_WORK_TREE=src/$0 git clean -fdx' 'git --work-tree=src/"$0" clean -fdx' \
    'find src/"$0" -exec rm {} +' 'rm -rf out/"$0"' 'GIT_DIR="$0"/.git git clean -fdx' 'find A=out/"$0" -delete' \
    'find of=../"$0" -delete' 'git -C A=out/"$0" clean -fdx' 'cd -P X=x/"$0" && git clean -fdx' 'cp x A=out/"$0"' \
    'cp -- x --x=out/"$0"' 'echo hi > A=out/"$0"' 'tee A=out/"$0" </dev/null' 'sed -i s/a/b/ A=out/"$0"' \
    'cp -tout/"$0" x' 'sudo GIT_WORK_TREE=out/"$0" git clean -fdx' 'dd if=x of=A=out/"$0"' \
    'export GIT_WORK_TREE=out/"$0"; git clean -fdx' '{ GIT_WORK_TREE=out/"$0" git clean -fdx; }'; do
    expect deny "cat l | xargs -n1 sh -c '$s'" "$LANE" "xargs's input inside a longer word"
    expect ask "cat l | xargs -n1 sh -c '$s'" "$MAIN" "xargs's input inside a longer word"
  done
  # Round 4's M1: a NAME= word the old in-word scan took for no assignment laundered the command.
  for p in 'env -u X' 'env -P /bin' 'env --unset X' 'env -iu X' 'sudo' 'sudo -u root' 'sudo -E' 'command env' \
    'nice env' 'timeout 5 env' 'exec env' 'sudo env' 'xargs env' 'stdbuf -o0 env' '"env"' '\env' 'e""nv' 'time -p' \
    '2>/dev/null' '2>&1' 'A=1 2>/dev/null'; do
    expect deny "cat l | xargs -n1 sh -c '$p A=x\"\$0\" GIT_WORK_TREE=~ git clean -fdx'" "$LANE" "inside a longer word"
    expect deny "cat l | xargs -n1 sh -c '$p A=x\"\$0\" cp x ~/.bashrc'" "$LANE" "inside a longer word"
  done
  expect deny "cat l | xargs -n1 sh -c 'GIT_WORK_TREE=~ \\
A=x\"\$0\" git clean -fdx'" "$LANE" "inside a longer word"
  # Round 4's M2 and M3: an option before --opt=, and a quoted or escaped nested shell.
  for s in 'git --no-pager --work-tree=out/"$0" clean -fdx' '\bash -c "find out/$0 -delete"' 'ba\sh -c "find out/$0 -delete"' \
    'b""ash -c "find out/$0 -delete"' '/bin/b"a"sh -c "find out/$0 -delete"' '"/bin/bash" -c "find out/$0 -delete"' \
    '\eval "find out/$0 -delete"'; do
    expect deny "cat l | xargs -n1 sh -c '$s'" "$LANE" "inside a longer word"
  done
  for s in 'git --no-pager --git-dir=out/{}/.git clean -fdx' 'git --bare --git-dir=out/{} clean -fdx' \
    '"bash" -c "find out/{} -delete"' '\bash -c "find out/{} -delete"' 'b""ash -c "find out/{} -delete"' \
    '"bash" -c "cd out/{} && git clean -fdx"' '\sh -c "cd out/{} && git clean -fdx"' '\eval "cd out/{} && git clean -fdx"' \
    '"eval" "cd out/{} && git clean -fdx"' 'e""val "cd out/{} && git clean -fdx"' 'cp --target-directory=out/{} x' \
    'cp -f --target-directory=out/{} x' 'cp 2>/dev/null --target-directory=out/{} x' 'cp x {}.bak' 'cp x x{}y' 'mv x out/{}' \
    'ln -s x {}/../y' 'install x out/{}' 'install -tout/{} x' 'echo > out/{}' 'cat {} > out/{}.bak' 'tee out/{} </dev/null' \
    'truncate -s0 out/{}' 'dd if=x of=out/{}' 'cp x of=../{}' 'git -C src/{} reset --hard' 'git -C out/{} checkout -- .' \
    'git -C out/{} restore .' 'git -C out/{} stash -u' 'cd out/{} && git reset --hard' 'chmod -R 000 out/{}' \
    'curl -o out/{} https://example.invalid' 'tar -C out/{} -xf a.tar' 'unzip -d out/{} a.zip' 'sort -o out/{} x' \
    'python3 -c "import shutil; shutil.rmtree(\"out/{}\")"'; do
    expect deny "cat l | xargs -I{} sh -c '$s'" "$LANE" "inside a longer word"
  done
  # A nested shell or interpreter whose script holds the input: refused whatever it does.
  for s in 'bash -c "find \"\$0\" -delete" "$0"' 'sh -c "find \$0 -delete" "$0"/..' 'perl -e "system q(rm -rf $0/..)"' \
    'eval "rm $0/x"' 'bash -c "cp x out/\$0" "$0"' 'perl -e "unlink q($0/x)"' 'bash -c "cat src/\$0" "$0" 2>&1' \
    'bash -c "git log -1 -- src/\$0" "$0"' 'bash -c "git -C out/\$0 reset --hard" "$0"'; do
    expect deny "cat l | xargs -n1 sh -c '$s'" "$LANE" "inside a longer word"
  done
  done_
}

@test "xargs sh -c: the accepted fail-closed refusals, and read-only scripts with the input in a word (#580 review)" {
  local s
  # Refused, accepted: the input in a word of a script that writes elsewhere or runs an interpreter.
  for s in 'python3 check.py src/{} >> report.txt' 'echo "== {} =="; cat src/{}/x >> report.txt' \
    'echo "== {} ==" >> report.txt; git log -1 -- src/{} >> report.txt' 'printf "%s\n" "{}: done"; echo x >> report.txt' \
    'echo "== {} =="; find src/{} -type f -exec grep -l x {} +' 'node build.js src/{} > out.txt' 'sed -n 1p src/{}'; do
    expect deny "cat l | xargs -I{} sh -c '$s'" "$LANE" "inside a longer word"
  done
  expect deny "cat l | xargs -I{} sh -c 'echo \"{} \$(date)\" >> log'" "$LANE" "xargs"
  # Allowed: nothing in the script writes, so the word is judged as written.
  for s in 'echo "{}:"; git log -1 -- {}' 'git log -1 --format="{}: %h" -- {}' 'git diff main...{}' \
    'git show {}:README.md' 'git log origin/{}..HEAD' 'git rev-parse {}^{commit}' 'git ls-files -- "src/{}"' \
    'cat {}/x 2>&1' 'cat {}/x.txt 2>/dev/null' 'echo "== {} =="; cat {}/README.md 2>/dev/null' 'find src/{} -type f' \
    'find src/{} -name x -print' 'echo {}.bak' 'diff {} {}.orig' 'mkdir -p out/{}' 'git -C src/{} status' \
    'echo "== {} =="; git -C src/{} log -1' 'echo "== {} =="; git -C {}/sub status' 'echo "== {} =="; git -C ../wt-{} status' \
    'echo "{}: $(git log -1 -- {})"' 'echo "PR {}: $(git log -1 --format=%s pr-{})"' 'cd {} && echo "$(pwd): $(git rev-parse HEAD)"' \
    'A=src/{} cat x' 'grep --include=*.{} -r x src' 'git --git-dir=src/{}/.git log -1' 'echo A=out/{}' 'cat {}/x >&2' \
    'cat {}/x 2>&-' 'cat {}/x &>/dev/null' 'cat {}/x >/dev/null 2>&1' 'cat {}/x > "/dev/null"' 'git log -1 -- src/{} | wc -l' \
    'ls . src/{}' 'cat src/{} | grep -c .' 'echo -delete; cat src/{}' 'echo checkout; cat src/{}'; do
    expect allow "cat l | xargs -I{} sh -c '$s'"
  done
  for s in 'echo out/"$0"' 'grep x "$0"' 'grep -c x "$0" 2>/dev/null || echo "$0: none"' 'echo "$0:"; git log -1 -- "$0"' \
    'git blame src/"$0"' 'echo "--- $0 ---"; git -C "$0"/sub log -1' 'echo "== $0 =="; git --git-dir="$0"/.git log -1'; do
    expect allow "cat l | xargs -n1 sh -c '$s'"
  done
  expect allow "git branch --format='%(refname:short)' | xargs -I{} sh -c 'echo \"{}: \$(git log -1 --format=%cr {})\"'"
  # A whole word is the input itself, judged where it stands.
  expect deny "cat l | xargs -n1 sh -c 'find \"\$0\" -delete'" "$LANE" "find -delete /XARGS-INPUT"
  expect deny "cat l | xargs -I{} sh -c 'cp x {}'" "$LANE" "cp /XARGS-INPUT: it writes the paths read"
  expect deny "cat l | xargs -I{} sh -c 'cp x \"{}\"'" "$LANE" "cp /XARGS-INPUT: it writes the paths read"
  expect deny "cat l | xargs -I{} sh -c \"cp x '{}'\"" "$LANE" "cp /XARGS-INPUT: it writes the paths read"
  # Another expansion passing the input on is refused only in a script that may write.
  expect allow "cat l | xargs sh -c 'for f in \"\$@\"; do git log -1 -- \"\$f\"; done' _"
  expect deny "cat l | xargs sh -c 'for f in \"\$@\"; do chmod 600 \"\$f\"; done' _" "$LANE" "through an expansion"
  done_
}

@test "xargs sh -c: each rule of the word scan and the may-write token scan (#580 review)" {
  local s
  # Word scan: an escaped blank, a double- or single-quoted string, a comment's quote (skipped, as
  # the shell skips it), a heredoc's body keep the input in a word.
  for s in 'cp x a\ {}' 'cp x "a {} b"' 'cp x "a {}"' $'# a"b\ncp x " {} "' $'cat <<E >/dev/null\na"b\nE\ncp x " {} "'; do
    expect deny "cat l | xargs -I{} sh -c '$s'" "$LANE" "inside a longer word"
  done
  expect deny "cat l | xargs -I{} sh -c \"cp x 'a {} b'\"" "$LANE" "inside a longer word"
  # A quoted newline (\035 from the tokenizer) ends a word: the input before it is a whole word.
  expect allow $'cat l | xargs -I{} sh -c \'cat {}\nchmod 600 x\''
  # Token scan: a definition, function, source, a redirect to a file (also >&FILE, /dev/nullx), a
  # GIT_* word, a tool by path, quoted, escaped or g-prefixed, in a brace expansion, find with an
  # action, git with a subcommand that writes, any sed, python or awk.
  for s in 'f() { :; }; f; cat src/{}' 'function f { :; }; cat src/{}' '. ./env.sh; cat src/{}' 'cat src/{} > out.txt' \
    'cat src/{} >&out.txt' 'cat src/{} >/dev/nullx' 'GIT_PAGER=cat git log src/{}' '/bin/chmod 600 src/{}' \
    'ch"mod" 600 src/{}' '\chmod 600 src/{}' 'gchmod 600 src/{}' '{chmod,600,src/{}}' 'find src/{} -delete' \
    'git -C src/{} checkout .' 'python3 x.py src/{}' 'awk 1 src/{}'; do
    expect deny "cat l | xargs -I{} sh -c '$s'" "$LANE" "inside a longer word"
  done
  # A raw \001 never reaches the scans: the mark-byte guard refuses it first (#580 review 5).
  expect deny $'cat l | xargs -I{} sh -c \'chmod 600 "a\001 {} b"\'' "$LANE" "control characters"
  done_
}
