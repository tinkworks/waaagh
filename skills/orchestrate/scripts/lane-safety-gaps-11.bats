#!/usr/bin/env bats
# lane-safety-gaps.bats, part 11 (#112): the holes listed in #584's comments (#768). Helpers:
# lane-safety-gaps-common.bash. Every command here is JSON text on the hook's stdin; none is ever run.

load lane-safety-gaps-common

# each VERDICT REASON CMD...: expect for each CMD in the lane; REASON "" checks the verdict alone.
each() {
  local v=$1 why=$2 c; shift 2
  for c; do expect "$v" "$c" "$LANE" "$why"; done
}

@test "xargs options: clusters, BSD's -R and -S and GNU's long options take their values (#768)" {
  each deny "[ls-xargs-rm-r]" 'cat l | xargs -R 1 rm -rf' 'cat l | xargs -S 255 rm -rf' 'cat l | xargs --max-args 1 rm -rf' 'cat l | xargs -0n 1 rm -rf'
  each deny "[ls-xargs-delete]" "cat l | xargs -0I{} sh -c 'rm -rf {}'" "cat l | xargs -0I '{}' sh -c 'rm -f {}'"
  each allow "" 'cat l | xargs -0I{} grep x {}' 'cat l | xargs -P 4 -n1 grep x' 'cat l | xargs' 'xargs -a l echo' 'cat l | xargs --max-args 1 echo'
  done_
}

@test "xargs input as the command, whole or in its name, is refused (#768)" {
  each deny "[ls-xargs-code]" 'cat l | xargs -I{} {} -rf ~' 'cat l | xargs -I{} /bin/{} -rf ~' 'cat l | xargs -I{} r{} -rf ~' "cat l | xargs -I '{}' /bin/{} x" \
    'cat l | xargs sudo' 'cat l | xargs env A=1' "cat l | xargs sh -c '/bin/\"\$0\" x'"
  expect ask 'cat l | xargs -I{} /bin/{} -rf ~' "$MAIN"
  each allow "" 'cat l | xargs -I{} echo {}' 'cat l | xargs -I{} sudo ls {}'
  done_
}

@test "xargs sh -c: \${@} and \$* are read as the input (#768)" {
  each deny "[ls-xargs-write]" "cat l | xargs sh -c 'cp a.txt \"\${@}\"'" "cat l | xargs sh -c 'cp a.txt \$*'" "cat l | xargs sh -c 'cp a.txt \"\${*}\"'"
  done_
}

@test "a writer whose output is xargs's input is refused in a lane (#768)" {
  each deny "[ls-xargs-write]" 'cat l | xargs curl -o' 'cat l | xargs -I{} curl -fsSLo {} http://x' 'cat l | xargs -I{} curl http://x --output {}' \
    'cat l | xargs -I{} wget -O {} http://x' 'cat l | xargs sort -o' 'cat l | xargs -I{} sort -o {} a.txt' 'cat l | xargs -I{} sort --output={} a.txt' \
    'cat l | xargs unzip a.zip -d' 'cat l | xargs -I{} unzip a.zip -d {}' "cat l | xargs sh -c 'unzip a.zip -d \"\$0\"'" \
    'cat l | xargs -I{} cp -R src {}' 'cat l | xargs cp a.txt' 'cat l | xargs -I{} rsync -a src/ {}' 'cat l | xargs -I{} cp -t {} a.txt' \
    'cat l | xargs -I{} ln -sf x {}' 'cat l | xargs ln -s x' 'cat l | xargs -I{} ln -st {} x'
  each deny "[ls-xargs-tar]" 'cat l | xargs -I{} tar xfC a.tar {}' 'cat l | xargs tar xfC a.tar'
  each deny "[ls-xargs-code]" "cat l | xargs -I{} python3 -c \"import shutil; shutil.rmtree('{}')\"" "cat l | xargs -I{} perl -e \"unlink '{}'\""
  expect allow 'cat l | xargs -I{} cp -R src {}' "$MAIN"
  each allow "" 'cat l | xargs -I{} curl -s {}' 'cat l | xargs -I{} curl -o build/x {}' "cat l | xargs -I{} curl -H 'a: {}' http://x" 'cat l | xargs sort -u' \
    'cat l | xargs -I{} sort {}' 'cat l | xargs -I{} unzip -l {}' 'cat l | xargs -I{} unzip -q {} -d build' 'cat l | xargs -I{} cp {} build/' \
    'cat l | xargs cp -t build' 'cat l | xargs -J % cp % build' 'cat l | xargs -I{} rsync -a {} build/' 'cat l | xargs -I{} ln -s {} build/' \
    'cat l | xargs -I{} tar xfC {} build' 'cat l | xargs -I{} tar tf {}' "cat l | xargs -I{} python3 -c \"print('{}')\""
  done_
}

@test "git and chmod -R in the tree xargs or read names, through a cd too (#768)" {
  each deny "[ls-xargs-git]" 'cat l | xargs -I{} git -C out/{} checkout -- .' 'cat l | xargs -I{} git -C out/{} restore .' 'cat l | xargs -I{} git -C out/{} stash -u' \
    'cat l | xargs -I{} git --work-tree=out/{} checkout -f' "cat l | xargs -I{} sh -c 'cd {} && git reset --hard'" "cat l | xargs -I{} sh -c 'cd {}; git reset --hard'" \
    "cat l | xargs sh -c 'cd \"\$0\" && git checkout -- .'" 'cat l | while read d; do git -C "$d" reset --hard; done' \
    'cat l | while read -r d; do cd "$d" && git reset --hard; done'
  each deny "[ls-xargs-recursive]" "cat l | xargs -I{} sh -c 'cd {} && chmod -R 777 .'"
  each allow "" 'cat l | xargs -I{} git -C src/{} reset --soft' 'cat l | xargs -I{} git -C {} status' 'cat l | while read -r d; do git -C "$d" log; done' \
    "cat l | xargs -I{} sh -c 'cd {} && git log'"
  done_
}

@test "an absolute git -C clears a directory read from the input, not a work tree or git dir (#768)" {
  each deny "[ls-xargs-git]" "cat l | xargs -I{} git --work-tree={} -C $LANE checkout -f" "cat l | xargs -I{} git --work-tree {} -C $LANE reset --hard" \
    "cat l | xargs -I{} env GIT_WORK_TREE={} git -C $LANE reset --hard" "cat l | xargs -I{} git --git-dir={} -C $LANE reset --hard" \
    "cat l | xargs -I{} git -c core.worktree={} -C $LANE reset --hard" "cat l | while read -r d; do git --work-tree=\"\$d\" -C $LANE reset --hard; done" \
    "cat l | xargs -I{} git -C $LANE -C {} reset --hard"
  each allow "" "cat l | xargs -I{} sh -c 'cd {} && git -C $LANE reset --hard'" "cat l | xargs -I{} git -C $LANE checkout -- {}"
  done_
}

@test "a lane that is a linked worktree of a submodule is its own work tree (#768)" {
  local s="$T/sup"
  git init -q "$T/lib"; git -C "$T/lib" commit -q --allow-empty -m init
  git init -q "$s"
  git -C "$s" -c protocol.file.allow=always submodule --quiet add "$T/lib" lib
  git -C "$s/lib" worktree add -q "$T/slane" -b slane
  register_lane "$T/slane"
  # The layout: git's own config names the submodule's tree, and git ignores it here.
  [ -n "$(git -C "$T/slane" config core.worktree)" ]
  [ "$(git -C "$T/slane" rev-parse --show-toplevel)" = "$(cd "$T/slane" && pwd -P)" ]
  local c
  for c in 'git checkout -b x' 'git reset --hard' 'git stash' 'git restore .' 'git switch -c y'; do expect allow "$c" "$T/slane"; done
  # With extensions.worktreeConfig git uses it (the lane pinned: git calls that tree the top level).
  git -C "$s/lib" config extensions.worktreeConfig true
  export WAAAGH_LANE_ROOT="$T/slane"
  expect deny 'git reset --hard' "$T/slane" "[ls-write-outside]"
  done_
}

@test "find -name with xargs's input as the pattern may empty its start (#768)" {
  each deny "[ls-rm-lane-root]" "cat l | xargs -n1 sh -c 'find . -name \"\$0\" -delete'" "cat l | xargs -n1 sh -c 'find . -iname \"\$0\" -delete'"
  each allow "" "cat l | xargs -n1 sh -c 'find . -name \"\$0\"'"
  done_
}

@test "a core.worktree that sends git reset, checkout, restore or stash out of the lane is judged (#768)" {
  mkdir -p "$LANE/x" "$LANE/in"
  git -C "$LANE/x" init -q; git -C "$LANE/x" config core.worktree "$HOME"
  git -C "$LANE/in" init -q; git -C "$LANE/in" config core.worktree "$LANE/sub"
  each deny "[ls-write-outside]" 'cd x && git reset --hard' 'cd x && git checkout -- .' 'cd x && git restore .' 'cd x && git stash -u' 'git -C x reset --hard'
  each deny "[ls-git-common-dir]" 'GIT_COMMON_DIR=~/x git reset --hard' 'GIT_COMMON_DIR=~/x git checkout -- .'
  each allow "" 'cd x && git status' 'cd x && git reset --soft HEAD' 'cd x && git stash list' 'cd x && git restore --staged .' 'cd in && git reset --hard' \
    'git reset --hard' 'git checkout -- .' 'git stash -u' 'git -C ../main status'
  done_
}

@test "a core.worktree set where the hook cannot read it refuses git clean and the like (#768)" {
  each deny "[ls-git-clean-tree]" 'git init -q y2 && git -C y2 config core.worktree ~ && cd y2 && git clean -fdx' \
    "mkdir y3 && printf 'gitdir: T/evil.git' > y3/.git && cd y3 && git clean -fdx" "mkdir y3 && printf 'gitdir: x' >y3/.git && git -C y3 checkout -- ." \
    'git config include.path ../inc; git clean -fdx' 'git --config-env=core.worktree=V clean -fdx' 'git --config-env core.worktree=V clean -fdx' \
    'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.worktree GIT_CONFIG_VALUE_0=$HOME git clean -fdx' "GIT_CONFIG_PARAMETERS=\"'core.worktree'='x'\" git clean -fdx" \
    'export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.worktree; git clean -fdx'
  each allow "" 'git init -q y2 && cd y2 && git clean -fdx' 'git config user.name x; git clean -fdx sub' 'git config --get core.worktree; git clean -fdx sub' \
    "printf 'gitdir: x' >y3/.git; git --work-tree=sub clean -fdx" 'git -c core.pager=cat clean -fdx sub'
  done_
}

@test "git aliases: chains, quoted arguments and saved ones are judged (#768)" {
  git -C "$MAIN" config alias.wipe '!rm -rf ~'
  git -C "$MAIN" config alias.st status
  git -C "$MAIN" config alias.odd $'!echo \002x'
  expect deny 'git odd' "$LANE" "[ls-unspelled]"
  each deny "[ls-protected]" "git -c alias.y='!rm -rf ~' -c alias.x=y x" "git -c alias.y='!rm' -c alias.x='y -rf' x ~" "git -c alias.x='!sh -c' x 'rm -rf ~'" \
    "git config alias.x '!rm -rf ~'; git x" "git config --global alias.x '!rm -rf ~' && git x" 'git wipe' 'git -C sub wipe'
  each allow "" 'git st' "git config alias.s status; git s" 'git config alias.wipe' "git -c alias.y=status -c alias.x=y x" "git -c alias.status=status status" \
    "git -c alias.x='!echo' x 'a; rm -rf ~'" "git -c user.name='A B' -c alias.c=commit c -m 'a; rm -rf ~'"
  done_
}

@test "a saved alias's quoted argument stays quoted, and what the shell expands stays live (#768)" {
  git -C "$MAIN" config alias.ci commit
  git -C "$MAIN" config alias.del '!rm -rf'
  git -C "$MAIN" config alias.run '!sh -c'
  each allow "" "git ci -m 'drop \`rm -rf ~\` from docs'" "git ci -m 'a \$(rm -rf ~) b'" "git ci -m 'cost \$x; rm -rf ~'" "git ci -m 'a \${x; rm -rf ~'" \
    'git ci -m "fix $x; rm -rf ~"' 'git ci -m "a (b) $x"' 'git ci -m "say \"$x\" \\ \`rm -rf ~\`"' "git ci -m \"it's \$HOME\"" 'git ci -m "$(cat m)"' \
    "git -c user.name='\`rm -rf ~\`' ci -m x" 'git del sub/x' "git run 'echo hi'"
  each deny "[ls-protected]" 'git ci -m "$(rm -rf ~)"' 'git ci -m "`rm -rf ~`"' 'git del "$HOME"' 'git del $HOME/*' 'git del "${HOME}"' 'git del ~' \
    "git run 'echo \$y; rm -rf ~'" "git run 'echo \`rm -rf ~\`'"
  each deny "[ls-delete-outside]" 'git del "$HOME/a b"' 'git del ~/"a b"' 'git del "$HOME"/{a,b}'
  each deny "" 'git del "$x"' 'git del {$x,~}' 'git del "a b"$x' 'git run "echo $x; ls"' 'git run "echo $*"'
  done_
}

@test "a double-quoted \${...} in an alias argument stays an expansion (#768)" {
  git -C "$MAIN" config alias.ci commit
  git -C "$MAIN" config alias.del '!rm -rf'
  git -C "$MAIN" config alias.run '!sh -c'
  git -C "$MAIN" config alias.ev '!eval'
  local r
  for r in 'git run' 'git ev' "git -c alias.x='!sh -c' x" "git -c alias.x='!eval' x"; do
    # The last four: a quoted }, a nested one, an escaped \${ that hides the end, and one with no end.
    each deny "[ls-unspelled]" "$r \"echo \${x}; ls\"" "$r \"echo \${x#a}; ls\"" "$r \"echo \${x:-y}; ls\"" "$r \"\${x}\"" "$r \"it's \${x#a}; ls\"" \
      "$r \"echo \${x:-'}'}; ls\"" "$r \"echo \${x:-\${y}}; ls\"" "$r \"echo \${x:-'\\\${'}; ls\"" "$r \"echo \\\${a \${x}; ls\"" "$r \"it's \"\${x#a}"
  done
  each deny "" 'git del "${x}"' 'git del "${x#a}/b"' 'git ci -m "${x:-$(rm -rf ~)}"'
  each allow "" 'git ci -m "bump ${V#v} (x)"' 'git ci -m "bump ${V}; rm -rf ~"' 'git ci -m "${V:-a (b)}; rm -rf ~"' "git ci -m \"it's \${V#v}; rm -rf ~\"" \
    'git ci -m "\${a; rm -rf ~ $V"' 'git ci -m "say \"${V#v}\" \`rm -rf ~\`"' "git run 'echo hi'"
  done_
}

@test "a shell that reads the stdin of the shell, group, loop, exec or function around it (#768)" {
  each deny "[ls-protected]" "sh -c sh <<<'rm -rf ~'" "eval sh <<<'rm -rf ~'" "{ sh; } <<<'rm -rf ~'" "(sh) <<<'rm -rf ~'" "(cd sub; sh) <<<'rm -rf ~'" \
    "exec <<<'rm -rf ~'; sh" "while true; do sh; done <<<'rm -rf ~'" "for i in 1; do sh; done <<<'rm -rf ~'" "if true; then sh; fi <<<'rm -rf ~'" \
    "f() { sh; }; f <<<'rm -rf ~'" "function f { sh; }; f <<<'rm -rf ~'" "bash /dev/fd/3 3<<<'rm -rf ~'" "source /dev/fd/4 4<<<'rm -rf ~'" "sh 3<<<'rm -rf ~' <&3" \
    $'{ sh; } <<\'E\'\nrm -rf ~\nE'
  each allow "" 'ls <&-' '{ ls; } <&3' 'exec <&-; ls'
  each deny "[ls-stdin-pipe]" "echo 'rm -rf ~' | sh </dev/stdin" "echo x | sh -c sh" "f() { sh; }; echo x | f"
  each deny "[ls-stdin-procsub]" '{ sh; } < <(cat x)'
  each deny "[ls-stdin-expansion]" '{ sh; } <<<"$X"'
  each allow "" "while read -r x; do echo \"\$x\"; done <<<'rm -rf ~'" "{ cat; } <<<'rm -rf ~'" "sh -c cat <<<'rm -rf ~'" "sh -c 'sh x.sh' <<<'rm -rf ~'" \
    "{ sh; } <<<'echo hi'" "bash /dev/fd/3 3<<<'echo hi'" "{ python3; } <<<'print(1)'" "echo 1 | sh -c cat" $'bash <<\'E\'\nbash\necho hi\nE' \
    "sh x.sh; { cat; } <<<'rm -rf ~'"
  done_
}

@test "eval \"\$(SETUP)\": only the setup's own form, and no tree rewritten on the line (#768)" {
  each deny "[ls-eval-subst]" 'eval "$(ssh-agent echo rm -rf ~)"' "eval \"\$(brew ruby -e 'puts 1')\"" 'eval "$(pyenv exec echo x)"' 'eval "$(opam exec -- echo x)"' \
    'eval "$(gpg-agent --daemon echo x)"' 'eval "$(mise run x)"' 'eval "$(direnv dotenv bash x)"' 'eval "$(conda run echo x)"'
  each deny "[ls-unseen-setup]" 'eval "$(ssh-agent -s)"; git reset --hard' 'eval "$(ssh-agent -s)"; git checkout -- .' 'eval "$(ssh-agent -s)"; git restore .' \
    'eval "$(ssh-agent -s)"; chmod -R 700 .'
  each allow "" 'eval "$(ssh-agent -s -t 3600)"' 'eval "$(ssh-agent -s)"; ssh-add k' 'eval "$(ssh-agent -s)"; git checkout main' 'eval "$(brew shellenv)"' \
    'eval "$(mise -q activate zsh)"' 'eval "$(mise env)"' 'eval "$(pyenv init - 2>/dev/null)"' 'eval "$(conda shell.bash hook)"' 'eval "$(opam config env)"' \
    'eval "$(direnv hook bash)"' 'eval "$(fnm env --use-on-cd)"' 'eval "$(starship init bash)"' 'eval "$(dircolors -b)"' 'eval "$(luarocks path)"'
  done_
}

@test "watch --shotsdir and parallel --tmpdir are writes (#768)" {
  each deny "[ls-write-outside]" 'watch --shotsdir ~/x ls' 'watch --shotsdir=../x ls' 'watch -s ~/x ls' 'watch -s../x ls' 'parallel --tmpdir ~/x echo ::: a' \
    'parallel --tempdir=../x echo ::: a'
  each allow "" 'watch -s build ls' 'watch -n 2 ls' 'parallel --tmpdir build echo ::: a'
  done_
}

@test "a command named by braces, a glob or zsh's =NAME is judged or refused (#768)" {
  each deny "[ls-protected]" '{rm,-rf,~}' 'sudo {rm,-rf,~}' '{rm,-rf} ~' '=rm -rf ~' '=sudo rm -rf ~'
  each deny "[ls-cmd-expansion]" '/bin/r? -rf ~' '/bin/r[m] -rf ~' 'sudo /bin/r* x'
  : >"$LANE/rm"
  expect deny 'r? -rf ~' "$LANE" "[ls-cmd-expansion]"
  each allow "" '{ls,-l,sub}' 'ls {a,b}' 'ls sub/*' '[ -f a.txt ] && ls' 'files=(src/*.sh docs/*.md); ls' 'files+=(src/*.sh docs/*.md)' 'arr[0]=x; ls' \
    'case "$x" in src/*.sh | docs/*) ls ;; [a-z]*) pwd ;; esac' '(( n > 3 )) && ls'
  done_
}

@test "a glob in arithmetic names no command, and only true arithmetic is spared (#768)" {
  each allow "" 'used=9 total=10; (( used*100/total >= 90 )) && echo high' 'if (( a[i]/2 + 1 > 3 )); then echo x; fi' \
    'n=$(cat f); t=$(cat g); echo $((n*100/t + 1))' 'if (( used*100/total >= 90 )); then echo x; fi' 'x="$((n*100/t + 1))%"' \
    'while ! (( (n*2/t + 1) > 3 )); do ls; done' 'for ((i = a[0]/2 + 1; i*2/3 < n; i++)); do echo x; done' '(( ${#x}*100/t > 3 ))' \
    '(( $(grep -c "(" f)*100/t > 3 ))' $'echo $((n*100/t +\n 1))' 'echo $((n*4/t << 2))' "bash -c '(( n*100/t > 3 )) && ls'" "zsh -c '(( n*100/t > 3 ))'" \
    "sh -c 'echo \$((n*100/t + 1))'" "eval 'echo \$((n*100/t + 1))'" "eval '(( n*100/t > 3 ))'"
  each deny "[ls-cmd-expansion]" '((/bin/r? -rf ~) )' '( (/bin/r? -rf ~))' '((/bin/r? -rf ~); ls)' '(((/bin/r? -rf ~)) )' 'echo $((/bin/r? -rf ~) )' 'echo $( (/bin/r? -rf ~))' \
    'echo $((/bin/r? -rf ~); (ls))' '(( n*100/t > 3 )); /bin/r? -rf ~' '(( n*100/t > 3 )) && (/bin/r? -rf ~)' '(( $(/bin/r? -rf ~)*2/t > 3 ))' \
    'echo $(( $(/bin/r? -rf ~) + 1 ))' 'echo $((n*100/t + 1)); /bin/r? -rf ~' "((/bin/r? -rf ~ ')) ' ) )" '((/bin/r? -rf ~ \)) )' \
    "sh -c '((/bin/r? -rf ~))'" "dash -c '((/bin/r? -rf ~))'" "bash -c \"sh -c '((/bin/r? -rf ~))'\"" "fish -c 'echo \$((/bin/r? -rf ~))'" "sh -c 'eval \"((/bin/r? -rf ~))\"'"
  expect deny $'(( 1 #))\n/bin/r? -rf ~' "$LANE"
  done_
}

@test "the rest of a [[ ]] pattern or an extglob word names no command, and what a shell runs after a ) is judged (#768)" {
  each allow "" 'if [[ "$b" =~ ^(work|fix)/[0-9]+ ]]; then echo ok; fi' '[[ "$u" =~ ^(http|https)://[^/]+/x$ ]] && echo ok' 'grep -n foo @(a|b)/*.rs -l' \
    '[[ $v =~ ^(v|V)[0-9]{1,3}$ ]] && echo ok' '[[ $v =~ ^((v|V)[0-9]{1,3}$|x)/[a-z]+ ]]' '[[ $b =~ ^(a|b)/[0-9]+-(c|d)/[a-z]+ ]]' '[[ $u =~ (a|b)/[0-9]+ ]]' \
    'if [[ -n $b && src =~ ^(a|b)/[0-9]+ ]]; then ls; fi' $'[[ $b =~ ^(a|b)/[0-9]+ ||\n v1 =~ ^(v|V)[0-9]{1,3}$ ]]' 'while ! [[ $b == @(a|b)/* ]]; do ls; done' \
    'case $x in a) [[ $b =~ ^(a|b)/[0-9]+ ]] && ls ;; esac' 'LC_ALL=C grep foo @(a|b) src/*.rs -l' 'git diff --stat @(a|b)/*.rs c' 'for f in @(a|b)/*.rs c; do echo "$f"; done' \
    'diff <(sort a) out/*.txt -u' 'x=$([[ $b =~ ^(a|b)/[0-9]+ ]] && echo y)' "bash -c '[[ \$b =~ ^(a|b)/[0-9]+ ]]'"
  each deny "[ls-cmd-expansion]" 'case x in x)/bin/r? -rf ~;; esac' 'case x in @(x))/bin/r? -rf ~;; esac' 'case x in (x)/bin/r? -rf ~;; esac' 'case x {(x)/bin/r? -rf ~;; }' \
    'case x in [[) /bin/r? -rf ~;; esac' '[[ $b =~ ^(a|b)/[0-9]+ ]] && /bin/r? -rf ~' '[[ $b =~ ^(a|b)/c ]]; /bin/r? -rf ~' 'for x (a b) /bin/r? -rf ~' 'for x (a b)/bin/r? -rf ~' \
    'function f() /bin/r? -rf ~' 'grep f () /bin/r? -rf ~' 'sudo /(bin)/r? -rf ~' 'env x(a)/bin/r? -rf ~' 'find . -exec /(bin)/r? -rf ~ \;' '> >(cat) /bin/r? -rf ~' \
    'grep foo @(a|b)/c; /bin/r? -rf ~' 'grep foo @(a|b)/c | /bin/r? -rf ~' '(grep foo @(a|b))/bin/r? -rf ~' '[[ -n <(/bin/r? -rf ~) ]]' '[[ -n =(/bin/r? -rf ~) ]]' \
    '[[ $(/bin/r? -rf ~) =~ ^(a|b)/c ]]' "'[[' a || /bin/r? -rf ~ ]]" '\[[ a || /bin/r? -rf ~ ]]' 'X=1 [[ a || /bin/r? -rf ~ ]]' 'X=(1) [[ a || /bin/r? -rf ~ ]]' \
    'command [[ a || /bin/r? -rf ~ ]]' 'echo then [[ a && /bin/r? -rf ~ ]]' "sh -c '[[ a || /bin/r? -rf ~ ]]'" "fish -c 'grep x (ls)/bin/r? -rf ~'" $'[[ a\n/bin/r? -rf ~' \
    'Y=1 a[1]=(b c) /bin/r? -rf ~'
  done_
}

@test "a [[ ]] that starts a function body or a case branch is a pattern; one that is an operand is not (#768)" {
  each allow "" 'is_work() { [[ $1 =~ ^(work|fix)/[0-9]+ ]]; }' 'function is_work { [[ $1 =~ ^(work|fix)/[0-9]+ ]]; }' 'is_ver() { [[ $1 =~ ^(v|V)[0-9]{1,3}$ ]]; }' \
    'case $x in (a) [[ $b =~ ^(a|b)/[0-9]+ ]] && ls ;; esac' 'function f() { [[ $1 =~ ^(a|b)/[0-9]+ ]]; }' 'f () { [[ $1 =~ ^(a|b)/[0-9]+ ]]; }' 'f(){ [[ $1 =~ ^(a|b)/[0-9]+ ]]; }' \
    'f() [[ $1 =~ ^(a|b)/[0-9]+ ]]' 'f() ( [[ $1 =~ ^(a|b)/[0-9]+ ]] )' 'f() { if [[ $1 =~ ^(a|b)/[0-9]+ ]]; then ls; fi; }' 'ls; f() { ! [[ $1 =~ ^(a|b)/[0-9]+ ]]; }' \
    '(case $x in a) [[ $b =~ ^(a|b)/[0-9]+ ]] && ls ;; b) [[ $b =~ ^(a|b)/[0-9]+ ]] ;; esac)' $'case $x in\n  (a|c) ls ;;\n  (b) [[ $b =~ ^(a|b)/[0-9]+ ]] ;;\nesac' \
    'f() { case $1 in (a) case $2 in (b) ls ;; esac ;; (c) [[ $1 =~ ^(a|b)/[0-9]+ ]] ;; esac; }' 'if (ls) then [[ $b =~ ^(a|b)/[0-9]+ ]]; fi' \
    'if (( a > 1 )) then [[ $b =~ ^(a|b)/[0-9]+ ]]; fi' 'for ((i=0;i<3;i++)) do [[ $b =~ ^(a|b)/[0-9]+ ]]; done' 'if [[ $a ]] then [[ $b =~ ^(a|b)/[0-9]+ ]]; fi'
  each deny "[ls-cmd-expansion]" 'f() { /bin/r? -rf ~; }' 'f() /bin/r? -rf ~' 'function f { /bin/r? -rf ~; }' 'f() { [[ a ]]; /bin/r? -rf ~; }' 'f() { [[ a ]] || /bin/r? -rf ~; }' \
    'x=() [[ a || /bin/r? -rf ~ ]]' 'x+=() [[ a || /bin/r? -rf ~ ]]' 'echo <() [[ a || /bin/r? -rf ~ ]]' 'echo @() [[ a || /bin/r? -rf ~ ]]' 'echo @(a) [[ a || /bin/r? -rf ~ ]]' \
    'echo function f { [[ a || /bin/r? -rf ~ ]]' 'echo case x in (a) [[ a || /bin/r? -rf ~ ]]' '"case" x in (a) [[ a || /bin/r? -rf ~ ]]' 'echo <(case x in a) ls;; esac) [[ a || /bin/r? -rf ~ ]]' \
    'case x in (x) /bin/r? -rf ~;; esac' 'case x in (x) ls;; (y)/bin/r? -rf ~;; esac' 'case x in (x) echo [[ a || /bin/r? -rf ~ ]];; esac' '(case x in x) echo (a) [[ a || /bin/r? -rf ~ ]];; esac)' \
    'if (ls) then /bin/r? -rf ~; fi' "sh -c 'f() { [[ a || /bin/r? -rf ~ ]]; }'"
  done_
}

@test "a command in a <( ) in an array is judged; the array's own words are not (#768)" {
  each deny "[ls-cmd-expansion]" 'x=(<(/bin/r? -rf ~/y))' 'x=(a/* <(ls) <(/bin/r? -rf ~/y))' 'x=(<(y=(<(/bin/r? -rf ~/y))))' 'x=(<(ls)); /bin/r? -rf ~/y'
  each allow "" 'x=(<(ls) src/*.rs b)' 'x=(src/*.rs b)' 'x=(<(ls src/*.rs) out/*.txt b)' 'x=(<(y=(src/*.rs b)) src/*.rs b)'
  done_
}

@test "silencing a group, a shell or the rest of the line silences the rm in it (#768)" {
  local c
  for c in '{ rm -rf ~/y; } 2>/dev/null' '(rm -rf ~/y) 2>/dev/null' 'bash -c "rm -rf ~/y" >/dev/null' 'exec 2>/dev/null; rm -rf ~/y' 'eval rm -rf ~/y 2>/dev/null' \
    'for i in 1; do rm -rf ~/y; done 2>/dev/null' 'if true; then rm -rf ~/y; fi >/dev/null' '{rm,-rf,~/y} 2>/dev/null'; do
    expect ask "$c" "$MAIN" "[ls-silenced]"
  done
  for c in '{ make; } 2>/dev/null' 'bash -c make 2>/dev/null' 'exec 2>/dev/null; ls' 'rm -rf ~/y; { ls; } 2>/dev/null' '{ rm -rf ~/y; ls 2>/dev/null; }' \
    '{ rm -rf /tmp/x768/y; } 2>/dev/null' 'cat <(rm -rf ~/y) 2>/dev/null'; do
    expect allow "$c" "$MAIN"
  done
  done_
}

@test "a silenced rm passes below a user's temp dir in /var/folders and in a registered lane only (#768)" {
  local w="$HOME/worktrees/r"
  mkdir -p "$w"
  git -C "$MAIN" worktree add -q "$w/reg" -b reg
  mkdir -p "$w/reg/build" "$w/other/build"
  register_lane "$w/reg"
  expect allow 'rm -rf /var/folders/q0/abc/T/x 2>/dev/null' "$MAIN"
  expect allow 'rm -rf ~/worktrees/r/reg/build 2>/dev/null' "$MAIN"
  local c
  for c in 'rm -rf /var/folders/q0/* 2>/dev/null' 'rm -rf /var/folders/q0/abc 2>/dev/null' 'rm -rf /var/folders/q0/abc/C/x 2>/dev/null' \
    'rm -rf ~/worktrees/r/other/build 2>/dev/null' 'rm -rf ~/worktrees/r/reg/.git 2>/dev/null'; do
    expect ask "$c" "$MAIN" "[ls-silenced]"
  done
  done_
}

@test "a home reached through a symlink is protected by its physical path (#768)" {
  local real
  mkdir -p "$T/real/me/Library"
  ln -s "$T/real" "$T/link"
  real=$(cd "$T/real" && pwd -P)
  export HOME="$T/link/me"
  expect deny "rm -rf $real" "$MAIN" "[ls-protected]"
  expect deny "rm -rf $real/me" "$MAIN" "[ls-protected]"
  expect allow "rm -rf $real/other" "$MAIN"
  done_
}

@test "a long line of expansions is decided well inside the deadline (#768)" {
  local s=$SECONDS out
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload "echo $(printf '$x %.0s' $(seq 8000)); rm -rf ~" "$LANE")")
  [[ "$out" == *'"deny"'* ]]
  ((SECONDS - s < 30))
}

@test "interpreter code that only reads xargs's input passes, by the mode of its open (#768)" {
  local x='ls *.json | xargs -I{}'
  each allow "" "$x python3 -c \"import json; json.load(open('{}'))\"" "$x python3 -c \"import ast; ast.parse(open('{}').read())\"" \
    "$x ruby -e \"puts File.open('{}').read\"" "$x python3 -c \"import sys; sys.stdout.write('{}')\"" "$x node -e \"process.stderr.write('{}')\"" \
    "$x python3 -c \"open('{}', 'rb')\"" "$x python3 -c \"open('{}', encoding='utf-8', mode='r')\"" "$x python3 -c 'import io; io.open(\"{}\", \"rt\")'" \
    "$x python3 -c \"import ast; ast.literal_eval(open('{}').read())\"" "$x python3 -c \"from pathlib import Path; Path('{}').open().read()\"" \
    "$x python3 -c \"import tarfile; tarfile.open('{}', 'r:gz')\"" "$x ruby -e \"File.open('{}', 'r') { |f| puts f.read }\"" \
    "$x perl -e \"open(F, '<', '{}'); print <F>\"" "$x php -r \"echo fgets(fopen('{}', 'r'));\""
  each deny "[ls-xargs-code]" "$x python3 -c \"open('{}', 'w')\"" "$x python3 -c \"open('{}', 'a')\"" "$x python3 -c \"open('{}', 'x')\"" \
    "$x python3 -c \"open('{}', 'r+')\"" "$x python3 -c \"open('{}', mode='w')\"" "$x python3 -c \"open('{}', mode = 'wb')\"" "$x python3 -c \"open ('{}', 'w')\"" \
    "$x python3 -c \"m='w'; open('{}', m)\"" "$x python3 -c \"open('{}', '\\x77')\"" "$x python3 -c \"open(*('{}', 'w'))\"" "$x python3 -c \"open('{}', **k)\"" \
    "$x python3 -c \"open('{}'); open('{}', 'w')\"" "$x python3 -c \"open(str('{}'), 'w')\"" "$x python3 -c \"print('{}', open('a,b(', 'w'))\"" \
    "$x python3 -c \"from pathlib import Path; Path('{}').open('w')\"" "$x python3 -c \"from pathlib import Path; Path('{}').open(m)\"" \
    "$x python3 -c \"import os; os.open('{}', os.O_TRUNC)\"" "$x python3 -c \"import sys; open('{}', 'r').write('x')\"" \
    "$x python3 -c \"import sys; sys.stdout.write('x'); f.write('{}')\"" "$x ruby -e \"File.open('{}', 'w')\"" "$x ruby -e \"File.open('{}', mode: 'w')\"" \
    "$x ruby -e \"open('{}')\"" "$x perl -e \"open(F, '{}')\"" "$x perl -e \"open(F, '>', '{}')\"" "$x perl -e \"open(F, '+<', '{}')\"" \
    "$x php -r \"fopen('{}', 'w');\"" "$x php -r \"proc_open('{}', [], \\\$p);\"" "$x node -e \"fs.open('{}', 'w', f)\""
  expect ask "$x python3 -c \"open('{}', 'w')\"" "$MAIN" "[ls-xargs-code]"
  done_
}

@test "git that changes nothing passes in the tree xargs or a loop names (#768)" {
  local l='while read -r d; do git -C "$d"'
  each allow "" "$l stash list; done < l" "$l worktree list; done < l" "$l submodule status; done < l" "$l clean -n; done < l" \
    'for d in $(cat l); do git -C "$d" stash list; done' 'while read -r d; do (cd "$d" && git stash list); done < l' \
    "$l stash show -p stash@{0}; done < l" "$l submodule status --recursive; done < l" "$l sparse-checkout list; done < l" "$l clean -ndx; done < l" \
    "$l clean --dry-run -d -e keep; done < l" "$l apply --check ../x.patch; done < l" "$l apply --stat -p1 ../x.patch; done < l" "$l rm -rn --cached a; done < l" \
    "$l mv -n a b; done < l" "$l worktree list --porcelain; done < l" 'cat l | xargs -I{} git -C {} stash list' "cat l | xargs -I{} sh -c 'cd {} && git clean -n'"
  each deny "[ls-xargs-git]" "$l stash; done < l" "$l stash pop; done < l" "$l stash drop; done < l" "$l stash push list; done < l" "$l stash -q list; done < l" \
    "$l stash list --output=x; done < l" "$l stash show -p --outp=x; done < l" "$l worktree remove list; done < l" "$l worktree prune; done < l" \
    "$l submodule update; done < l" "$l submodule foreach status; done < l" "$l sparse-checkout set list; done < l" "$l apply x.patch; done < l" \
    "$l apply --check --apply x.patch; done < l" "$l apply --check --no-check x.patch; done < l" "$l apply -- --check; done < l" "$l rm -r a; done < l" \
    "$l mv a -- -n; done < l" 'while read -r d o; do git -C "$d" apply --check "$o"; done < l' "$l reset --hard; done < l"
  # A clean whose tree the hook cannot see may be refused for another reason first.
  each deny "" "$l clean -f; done < l" "$l clean -fd -e -n; done < l" "$l clean -f -- -n; done < l" "$l clean -nf --no-dry-run; done < l" "$l clean -f -e n; done < l"
  done_
}

@test "a name counts in interpreter code when it is a whole name that writes, not in a python string (#768)" {
  local x='ls | xargs -I{}'
  each allow "" "$x python3 -c \"compile(open('{}').read(), '{}', 'exec')\"" "$x python3 -c \"print('{}'.removesuffix('.py'))\"" \
    "$x ruby -e \"puts File.executable?('{}')\"" "$x ruby -e \"puts File.symlink?('{}')\"" "$x python3 -c \"import json; print(json.load(open('{}'))['copyright'])\"" \
    "$x python3 -c \"import json; print(json.load(open('{}'))['system'])\"" "$x python3 -c \"import platform; print('{}', platform.system())\"" \
    "$x python3 -c \"import json; d = json.load(open('{}')).copy()\"" "$x python3 -c \"import shutil; print(shutil.which('{}'))\"" "$x python3 -c \"import os; os.path.islink('{}')  # don't remove\"" \
    "$x python3 -c \"print('''it's a copy''', '{}')\"" "$x node -e \"console.log(fs.openSync('{}', 'r'))\"" "$x node -e \"console.log(process.execPath, '{}')\""
  each deny "[ls-xargs-code]" "$x python3 -c \"import os; os.remove('{}')\"" "$x python3 -c \"import shutil; shutil.copyfile('a', '{}')\"" "$x python3 -c \"exec(open('{}').read())\"" \
    "$x python3 -c \"exec(compile(open('{}').read(), '{}', 'exec'))\"" "$x ruby -e \"system '{}'\"" "$x python3 -c \"import os; os.replace('a', '{}')\"" "$x python3 -c \"import os; os.removedirs('{}')\"" \
    "$x python3 -c \"import os; os.execv('{}', [])\"" "$x python3 -c \"import shutil as s; s.copytree('a', '{}')\"" "$x python3 -c \"import os; getattr(os, 'remove')('{}')\"" \
    "$x python3 -c \"import os; list(map(os.unlink, ['{}']))\"" "$x python3 -c \"import os; print(f'{os.remove(\\\"{}\\\")}')\"" "$x python3 -c \"from pathlib import Path; Path('{}').write_text('x')\"" \
    "$x python3 -c \"import timeit; timeit.timeit('os.remove(\\\"{}\\\")', 'import os')\"" "$x node -e \"fs.openSync('{}', 'w')\"" "$x node -e \"fs.unlinkSync('{}')\"" "$x node -e \"fs['unlinkSync']('{}')\"" \
    "$x node -e \"fs.createWriteStream('{}')\"" "$x node -e \"fs.rm('{}', f)\"" "$x perl -e \"unlink '{}'\"" "$x php -r \"file_put_contents('{}', '');\"" \
    "$x python3 -c \$'# \\'\\'\\'\\nimport os; os.remove(\"{}\")\\n# \\'\\'\\''" "$x python3 -c \$'# don\\'t\\nimport os; os.remove(\"{}\")'"
  done_
}

@test "node code under xargs: a template literal and a regex's exec only read (#995)" {
  local x='ls | xargs -I{}'
  each allow "" "$x node -e 'const p = require(\"./{}/package.json\"); console.log(\`\${p.name}@\${p.version}\`)'" \
    "$x node -p '\`\${require(\"./{}/package.json\").name}\`'" "ls *.js | xargs -I{} node -e \"console.log(/v(\\d+)/.exec(fs.readFileSync('{}', 'utf8'))[1])\"" \
    "$x node -e 'console.log(/[/\"](\\w+)\\/x/gi.exec(\"{}\"), /a|b/.exec(\"{}\"))'" "$x node -e 'const f = s => /x\\*/.exec(s); f(\"{}\")'" \
    "$x node -e 'const o = require(\"./{}\"); delete o.key; console.log(o)'"
  each deny "[ls-xargs-code]" "$x node -e \"fs.appendFileSync('{}', 'x')\"" "$x node -e \"fs.appendFile('{}', 'x', f)\"" \
    "$x node -e \"child_process.exec('{}')\"" "$x node -e \"require('child_process').exec('{}')\"" "$x node -e \"cp.exec('{}')\"" "$x node -e \"re.exec('{}')\"" \
    "$x node -e 'console.log(\`\${fs.unlinkSync(\"{}\")}\`)'" "$x node -e 'fs[\`unlinkSync\`](\"{}\")'" "$x node -e 'cp.execSync(\`rm {}\`)'" \
    "$x node -e '\$\`rm {}\`'" "$x node -e 'import(\"zx\").then(z => z.\$({})\`rm {}\`)'" "$x node -e 'cp/**/.exec(\"{}\")'" "$x node -e 'cp /* =/a*/.exec(\"{}\")'" \
    "$x node -e 'a = 1 / cp.exec(\"{}\")'" "$x node -e '/x/.exec(\"a\"); cp.exec(\"{}\")'" "$x node -e '/x/.exec(fs.unlinkSync(\"{}\"))'"
  # A division is no literal: its "flags" name what runs (#1026).
  each deny "[ls-xargs-code]" "$x node -e 'i++/2/cp.exec(\"rm {}\")'" "$x node -e '({})/2/cp.exec(\"rm {}\")'"
  # Nor when the variable is named like a flag (#1030).
  each deny "[ls-xargs-code]" "$x node -e 'i++/2/s.exec(\"rm {}\")'" "$x node -e 'i++ /2/s.exec(\"rm {}\")'" "$x node -e 'x = {}/2/s.exec(\"rm {}\")'"
  each allow "" "$x node -p '\"v\"+/v(\d+)/.exec(\"{}\")'" "$x node -p '1 + +/v(\d+)/s.exec(\"{}\")[1]'" "$x node -p '+/(\d+)/.exec(\"{}\")[1]'"
  each allow "" "$x node -p '/v(\d+)/dgimsuy.exec(\"{}\")'" "$x node -p '/v(\d+)/v.exec(\"{}\")'"
  done_
}

@test "long code under xargs is decided well inside the deadline (#995)" {
  local x='ls | xargs -I{}' s=$SECONDS
  each deny "[ls-xargs-code]" "$x node -e '$(printf '/a/.exec(x);%.0s' $(seq 1500)) \"{}\"'" "$x ruby -e '$(printf 'x["system"];%.0s' $(seq 1500)) \"{}\"'" \
    "$x python3 -c '$(printf 'import copy;%.0s' $(seq 1500)) \"{}\"'"
  ((SECONDS - s < 15))
  done_
}

@test "ruby code under xargs: a quoted key reads, File.delete deletes (#995)" {
  local x='ls *.json | xargs -I{}'
  each allow "" "$x ruby -rjson -e \"puts JSON.parse(File.read('{}'))['system']\"" "$x ruby -rjson -e 'puts JSON.parse(File.read(\"{}\"))[\"a\"][\"copy\"]'" \
    "$x ruby -e \"puts '{}'.delete('x')\"" "$x ruby -rjson -e \"h = JSON.parse(File.read('{}')); h.delete('k'); puts h\"" "$x ruby -e \"puts Pathname('{}').basename\""
  each deny "[ls-xargs-code]" "$x ruby -e \"File.delete('{}')\"" "$x ruby -e \"File.delete '{}'\"" "$x ruby -e \"File::delete('{}')\"" "$x ruby -e \"Dir.delete('{}')\"" \
    "$x ruby -e \"Dir['{}/*'].each(&File.method(:delete))\"" "$x ruby -e \"File.send(:delete, '{}')\"" "$x ruby -rpathname -e \"Pathname.new('{}').delete\"" \
    "$x ruby -rpathname -e \"Pathname('{}').children.each(&:delete)\"" "$x ruby -e 'puts \`rm {}\`'" "$x ruby -e \"send('system', '{}')\"" "$x ruby -e \"send(*['system', '{}'])\"" \
    "$x ruby -e \"send ['system'][0], '{}'\"" "$x ruby -e \"a['system']; system('{}')\""
  done_
}

@test "ruby code under xargs: %x runs a command, as a backquote does (#1026)" {
  local x='ls | xargs -I{}'
  each deny "[ls-xargs-code]" "$x ruby -e 'puts %x[rm {}]'" "$x ruby -e '%x(rm {})'" "$x ruby -e '%x{rm {}}'" "$x ruby -e '%x<rm {}>'" \
    "$x ruby -e '%x_rm {}_'" "$x ruby -e '%x|rm {}|'" "$x ruby -e '%x\"rm {}\"'" "$x ruby -e '%x rm\\ {} '" "$x ruby -e \"puts %x['{}']\"" "$x ruby -e \"puts %x['rm'], '{}'\""
  each allow "" "$x ruby -e 'puts %w[a {}]'" "$x ruby -e 'puts 7 %x1, \"{}\"'" "$x ruby -e 'puts \"%08x\" % File.size(\"{}\")'"
  done_
}

@test "perl code under xargs: qx runs a command, as a backquote does (#1030)" {
  local x='ls | xargs -I{}'
  each deny "[ls-xargs-code]" "$x perl -e 'print qx(rm {})'" "$x perl -e 'qx{rm {}}'" "$x perl -e 'qx/rm {}/'" "$x perl -e 'print qx (rm {})'" \
    "$x perl -e 'print qx  xrm {}x'" "$x perl -E 'say qx#rm {}#'" "$x perl -e \"print qx'rm {}'\"" "$x perl -e \$'print qx\\n(rm {})'" "$x perl -e 'print 7 %qx(rm {})'" \
    "$x perl -e 'print \"@{[qx(rm {})]}\"'"
  each allow "" "$x perl -e 'print \"{}\"'" "$x perl -e '\$qx = \"{}\"; print \$qx'" "$x perl -e '@qx = (\"{}\"); print @qx'" "$x perl -e 'print qq(a {}), q(b)'" \
    "$x perl -e 'print \"{}\" =~ /aqx (.)/'" "$x perl -e 'print qxa => \"{}\"'"
  done_
}

@test "perl code under xargs: readpipe runs a command, as qx does (#1034)" {
  local x='ls | xargs -I{}'
  each deny "[ls-xargs-code]" "$x perl -e 'print readpipe(\"rm {}\")'" "$x perl -e 'readpipe \"rm {}\"'" "$x perl -e 'print CORE::readpipe(\"rm {}\")'" \
    "$x perl -e '\$_ = \"rm {}\"; print readpipe'" "$x perl -e 'print \"@{[readpipe(q(rm {}))]}\"'"
  each allow "" "$x perl -e '\$readpipe = \"{}\"; print \$readpipe'" "$x perl -e '@readpipe = (\"{}\"); print @readpipe'" \
    "$x perl -e 'print readpipes => \"{}\"'" "$x perl -e 'print my_readpipe => \"{}\"'"
  done_
}

@test "python code under xargs: the copy module and an f-string's text only read (#995)" {
  local x='ls | xargs -I{}'
  each allow "" "$x python3 -c \"import copy, json; d = json.load(open('{}'))\"" "$x python3 -c \"import json, copy; d = copy.deepcopy(json.load(open('{}')))\"" \
    "$x python3 -c \"import copy; print(copy.copy(['{}']))\"" "$x python3 -c \"from copy import deepcopy; print(deepcopy(['{}']))\"" \
    "$x python3 -c \"print(f'copy {len(open(\\\"{}\\\").read())}')\"" "$x python3 -c \"print(f'remove {{x}} {1:#x} {{{}}}')\"" "$x python3 -c \"print(rf'move\\d {len('{}'):>{3}}')\""
  each deny "[ls-xargs-code]" "$x python3 -c \"from shutil import copy; copy('a', '{}')\"" "$x python3 -c \"import shutil as copy; copy.copy('a', '{}')\"" \
    "$x python3 -c \"import copy, shutil; shutil.copy('a', '{}')\"" "$x python3 -c \"import copy, os; os.remove('{}')\"" \
    "$x python3 -c \"import os; print(f'{x:{os.remove(\\\"{}\\\")}}')\"" "$x python3 -c \"import os; print(f'\\{os.remove(\\\"{}\\\")}')\"" "$x python3 -c \"import os; print(f'{{{os.remove(\\\"{}\\\")}}}')\"" \
    "$x python3 -c \"import os; print(f'{f\\\"{os.remove(1)}\\\"}{}')\"" "$x python3 -c \"import os; print(f\\\"{x:'>9}\\\"); os.remove('{}'); print('')\"" \
    "$x python3 -c \"import os; print(f'{1}'); os.remove('{}')\"" "$x python3 -c \"import os; print(f'''{\\\"a\\\"}'''); os.remove('{}')\"" "$x python3 -c \"import os; print(f'{{}os.remove(1)}')\""
  done_
}

@test "more git that changes nothing passes in a loop over directories (#768)" {
  local l='while read -r d; do git -C "$d"'
  each allow "" "$l submodule; done < l" "$l submodule --quiet status; done < l" "$l submodule summary; done < l" "$l submodule -q; done < l" \
    "$l apply --check -p 1 ../x.patch; done < l" "$l apply --check --whitespace=nowarn ../x.patch; done < l" "$l apply --check -C1 --directory=a ../x.patch; done < l" \
    "$l rebase --show-current-patch; done < l" "$l am --show-current-patch=diff; done < l"
  each deny "[ls-xargs-git]" "$l submodule --quiet update; done < l" "$l submodule deinit -f a; done < l" "$l apply -p 1 ../x.patch; done < l" "$l apply --check -p --apply ../x.patch; done < l" \
    "$l apply --check --reject ../x.patch; done < l" "$l apply --check --build-fake-ancestor=f ../x.patch; done < l" "$l rebase --abort; done < l" "$l rebase --show-current-patch main; done < l" \
    "$l am --abort; done < l" 'while read -r d n; do git -C "$d" apply --check -p $n x.patch; done < l'
  done_
}

@test "a case in a silenced group: only the rm in the group counts, not one before it (#768)" {
  local c
  for c in 'rm -rf target/x; for f in *; do case $f in a) echo 1;; esac; done 2>/dev/null' \
    'rm -rf build; if [ -d src ]; then case "$1" in a) ls;; b) pwd;; esac; fi 2>/dev/null' 'rm -rf build; { case $x in a) ls;; esac; } 2>/dev/null' \
    'rm -rf build && mkdir build; while read -r f; do case $f in *.md) cat "$f";; esac; done < list 2>/dev/null' \
    'rm -rf ~/y; case $x in a|b) ls;; *) pwd;; esac 2>/dev/null' 'rm -rf ~/y; (case $x in a) ls;; esac) 2>/dev/null' 'rm -rf ~/y; { case $x in (a) ls;; b) ls;; esac; } 2>/dev/null' \
    'rm -rf ~/y; { case $x in a) case $y in b) ls;; esac;; c) pwd;; esac; } 2>/dev/null' 'rm -rf ~/y; f() { case $1 in a) ls;; esac; } 2>/dev/null' \
    'rm -rf ~/y; case $x in a) { ls; } 2>/dev/null;; b) (ls) 2>/dev/null;; esac' $'rm -rf ~/y\nfor f in *; do\n  case $f in\n    a)\n      ls ;;\n  esac\ndone 2>/dev/null' \
    "sh -c 'rm -rf ~/y; for f in *; do case \$f in a) ls;; esac; done 2>/dev/null'"; do
    expect allow "$c" "$MAIN"
  done
  for c in 'for f in *; do case $f in a) rm -rf ~/y;; esac; done 2>/dev/null' 'for f in *; do case $f in (a) rm -rf ~/y;; esac; done 2>/dev/null' \
    '{ rm -rf ~/y; case $x in a) ls;; b) ls;; esac; } 2>/dev/null' '(case $x in a) ls;; esac; rm -rf ~/y) 2>/dev/null' '(rm -rf ~/y; case $x in a) ls;; esac) 2>/dev/null' \
    'case $x in a) { rm -rf ~/y; } 2>/dev/null;; esac' 'case $x in a) rm -rf ~/y;; esac 2>/dev/null' '{ case $x in a) case $y in b) rm -rf ~/y;; esac;; esac; } 2>/dev/null' \
    '{ x=(case a in b); rm -rf ~/y; } 2>/dev/null' '{ echo @(case a in b); rm -rf ~/y; } 2>/dev/null'; do
    expect ask "$c" "$MAIN" "[ls-silenced]"
  done
  done_
}

@test "a redirection after a run of closing words covers the group the last one closes (#1023)" {
  local c
  for c in 'if x; then case $s in a) rm -rf ~/y;; esac fi 2>/dev/null' 'if x; then case $s in a) rm -rf ~/y;; esac; fi 2>/dev/null' \
    'if x; then rm -rf ~/y; case $s in a) ls;; esac fi 2>/dev/null' '{ if x; then rm -rf ~/y; fi } >/dev/null' 'for i in 1; do { rm -rf ~/y; } done 2>/dev/null' \
    'while x; do if y; then case $s in a) rm -rf ~/y;; esac fi done 2>/dev/null'; do
    expect ask "$c" "$MAIN" "[ls-silenced]"
  done
  for c in 'rm -rf ~/y; if x; then case $s in a) ls;; esac fi 2>/dev/null' 'if x; then rm -rf ~/y; fi; { if x; then ls; fi } 2>/dev/null' \
    'if x; then case $s in a) rm -rf ~/y;; esac fi' 'rm -rf ~/y; echo esac fi 2>/dev/null'; do
    expect allow "$c" "$MAIN"
  done
  # A shell in the group reads the stdin given after the run.
  expect deny "if x; then case \$s in a) sh;; esac fi <<<'rm -rf ~'" "$LANE"
  expect allow "if x; then case \$s in a) cat;; esac fi <<<'rm -rf ~'" "$LANE"
  done_
}

@test "a closing word closes the group its own word opened, after time, function, coproc and zsh's forms too (#768)" {
  local c
  for c in 'rm -rf ~/y; time { ls; } 2>/dev/null' 'rm -rf ~/y; time -p { ls; } 2>/dev/null' 'rm -rf ~/y; function f { ls; } 2>/dev/null' 'rm -rf ~/y; coproc { ls; } 2>/dev/null' \
    'rm -rf ~/y; coproc N { ls; } 2>/dev/null' 'rm -rf ~/y; repeat 3 do ls; done 2>/dev/null' 'rm -rf ~/y; { ls; } always { ls; } 2>/dev/null' 'rm -rf ~/y; ls; >/dev/null' \
    'rm -rf ~/y; v=$(ls) 2>/dev/null' 'rm -rf ~/y; x=(if a); { ls; } 2>/dev/null'; do
    expect allow "$c" "$MAIN"
  done
  for c in 'time { rm -rf ~/y; } 2>/dev/null' '{ time { ls; }; rm -rf ~/y; } 2>/dev/null' '{ function f { ls; }; rm -rf ~/y; } 2>/dev/null' '{ rm -rf ~/y; repeat 3 ls; } 2>/dev/null' \
    '{ rm -rf ~/y; for f in a; { ls; }; } 2>/dev/null' '(rm -rf ~/y; for f in a; { ls; }) 2>/dev/null' '{ rm -rf ~/y; if ls; then ls; fi; } 2>/dev/null'; do
    expect ask "$c" "$MAIN" "[ls-silenced]"
  done
  done_
}

@test "a case pattern spelled like a closing or an opening word closes and opens no group (#768)" {
  local c w
  for c in 'rm -rf build; while :; do case $s in running) sleep 1;; done) break;; esac; done 2>/dev/null' \
    'rm -f out.log; for f in a b; do case $f in a) echo 1;; b|done) echo 2;; esac; done 2>/dev/null' \
    'rm -f out.log; for f in a b; do case $f in a) echo 1;; done|failed) echo 2;; esac; done 2>/dev/null' \
    'rm -f out.log; if [ -f st ]; then case $s in new) ls;; fi) pwd;; esac; fi 2>/dev/null' \
    'rm -rf ~/y; while :; do case $s in (a) ls;; (done) break;; esac; done 2>/dev/null' \
    'rm -rf ~/y; while :; do case $s in (a|done) break;; esac; done 2>/dev/null' \
    'rm -rf ~/y; { case $s in a) ls;; "}") pwd;; esac; } 2>/dev/null' 'rm -rf ~/y; { case $s in a) ls;; "esac") pwd;; esac; } 2>/dev/null' \
    $'rm -rf ~/y\nwhile :; do\n  case $s in\n    done) break ;;\n    fi | done) break ;;\n  esac\ndone 2>/dev/null' \
    'rm -rf ~/y; while :; do case $s in a) case $t in b) ls;; done) pwd;; esac;; done) break;; esac; done 2>/dev/null' \
    'rm -rf ~/y; (while :; do case $s in a) ls;; done) break;; esac; done) 2>/dev/null' \
    "sh -c 'rm -rf ~/y; while :; do case \$s in a) ls;; done) break;; esac; done 2>/dev/null'"; do
    expect allow "$c" "$MAIN"
  done
  for w in 'done' fi '"}"' '"esac"' '(done)' 'b|done' while if '"{"' 'done|b'; do
    expect ask 'while :; do case $s in a) ls;; '"$w"') rm -rf ~/y;; esac; done 2>/dev/null' "$MAIN" "[ls-silenced]"
    expect ask 'while :; do rm -rf ~/y; case $s in a) ls;; '"$w"') break;; esac; done 2>/dev/null' "$MAIN" "[ls-silenced]"
    expect ask '{ case $s in a) ls;; '"$w"') pwd;; esac; rm -rf ~/y; } 2>/dev/null' "$MAIN" "[ls-silenced]"
  done
  # An esac that ends the case still does, with the closing words after it.
  expect ask '{ if x; then case $s in a) ls;; done) pwd;; esac fi; rm -rf ~/y; } 2>/dev/null' "$MAIN" "[ls-silenced]"
  expect allow 'rm -rf ~/y; { if x; then case $s in a) ls;; done) pwd;; esac fi; ls; } 2>/dev/null' "$MAIN"
  # An array may hold the words of a case: the group around it goes on.
  expect ask '{ x=(case a in b | done); rm -rf ~/y; } 2>/dev/null' "$MAIN" "[ls-silenced]"
  done_
}

@test "the ) of a case pattern does not end the subshell around it, and one that closes a ( does (#768)" {
  each deny "[ls-delete-outside]" '(cd ~ && case $x in a) rm -rf y;; esac)' '(cd ~ && ls; case $x in a|b) ls;; *) rm -rf build;; esac)' '(cd ~; (case $x in a) rm -rf y;; esac))'
  each deny "[ls-cwd-lost]" '(cd ~; case $x in a) cd "$q";; b) rm -rf y;; esac)' '(cd ~; case $x in a) ls;; esac; cd "$q"; case $x in a) rm -rf y;; esac)'
  # The words `case a in b` in an array, a pattern or arithmetic start no case: the ) ends the subshell.
  each deny "[ls-delete-outside]" "cd ~; (cd $LANE; case x in a) ls;; esac); rm -rf y" "cd ~; (cd $LANE; case x in (a) ls;; esac); rm -rf y" "cd ~; (cd $LANE; x=(case a in b)); rm -rf y" \
    "cd ~; (cd $LANE; echo @(case a in b)); rm -rf y" "cd ~; (cd $LANE; echo @((case a in b))); rm -rf y" "cd ~; (cd $LANE; ((case a in b))); rm -rf y" \
    "cd ~; (cd $LANE; for ((case a in b)); do ls; done); rm -rf y" "cd ~; (cd $LANE; [[ x == (case a in b) ]]); rm -rf y" "cd ~; (cd $LANE; \"case\" x in b); rm -rf y"
  each allow "" "(cd $LANE && case \$x in a|b) rm -rf build;; *) ls;; esac)" '(case $x in a) cd /tmp;; esac); rm -rf build' '(cd ~; case $x in a) ls;; esac); rm -rf build' \
    'for d in a b; do (cd $d && case $x in a) rm -rf build;; esac); done' '( set -e; cd build; case "$(uname)" in Darwin) rm -rf a;; Linux) rm -rf b;; esac )' \
    'if true; then (cd build; case $x in a) ls;; esac; rm -rf z); fi'
  done_
}

@test "a setup command passes with an option's value before its subcommand (#768)" {
  each allow "" 'eval "$(luarocks --lua-version 5.1 path)"' 'eval "$(luarocks --tree lua_modules path)"' 'eval "$(fnm --log-level quiet env)"' 'eval "$(fnm --fnm-dir x --arch x64 env)"' \
    'eval "$(fnm --resolve-engines env)"' 'eval "$(fnm --resolve-engines true env)"' 'eval "$(opam --switch 5.1 env)"' 'eval "$(ssh-agent -st 3600)"' 'eval "$(ssh-agent -s -t 3600)"' \
    'eval "$(gpg-agent --daemon --default-cache-ttl-ssh 60)"'
  each deny "[ls-eval-subst]" 'eval "$(luarocks --tree path install)"' 'eval "$(fnm --log-level quiet exec x)"' 'eval "$(fnm --log-level env exec x)"' 'eval "$(opam --switch env exec x)"' \
    'eval "$(ssh-agent -t 3600 x)"' 'eval "$(ssh-agent -st 3600 x)"' 'eval "$(gpg-agent --daemon --homedir x sh)"'
  done_
}

@test "under bash 3.2 everyday git in a lane passes, and what only it misread is refused (#768)" {
  local c HOOK_BASH
  if ! HOOK_BASH=$(old_bash); then
    [ "${BASH32_REQUIRED:-}" != 1 ] || { echo "BASH32_REQUIRED=1 but BASH32=${BASH32:-} is not a bash before 4.4"; false; }
    skip "no bash before 4.4 (set BASH32 to one)"
  fi
  # An empty list of core.worktree values was unbound under set -u, and the hook failed.
  for c in 'git checkout -b x' 'git checkout main' 'git checkout -- src/a.rs' 'git reset --hard' 'git restore .' 'git switch -c y' 'git stash' 'git stash pop' \
    'cd . && git reset --hard' 'eval "$(ssh-agent -s)"' "ls *.json | xargs -I '{}' python3 -c \"open('{}').read()\"" 'cat <<<x'; do
    expect allow "$c" "$LANE"
  done
  expect deny 'cat l | xargs -I{} git -C {} reset --hard' "$LANE"
  # The quotes of "${x//.../'{}'}" stayed in the replace string, and a \001 in an array's word was doubled.
  for c in "cat l | xargs -I '{}' /bin/{} x" "cat l | xargs -I '{}' cp a.txt {}" "bash /dev/fd/3 3<<<'rm -rf ~'" "source /dev/fd/4 4<<<'rm -rf ~'" "sh 3<<<'rm -rf ~' <&3"; do
    expect deny "$c" "$LANE"
  done
  done_
}
