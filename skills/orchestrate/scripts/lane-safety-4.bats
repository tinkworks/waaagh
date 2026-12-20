#!/usr/bin/env bats
# lane-safety.bats, part 4 of 5 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-common.bash.

load lane-safety-common

@test "git clean: a gitfile is followed one hop; GIT_DIR=.git in a lane worktree cleans the lane (#580)" {
  mkdir -p "$T/other/repo" "$LANE/src"
  git -C "$T/other/repo" init -q
  git -C "$T/other/repo" config core.worktree "$T/other"
  printf 'gitdir: %s\n' "$T/other/repo/.git" >"$T/gitfile"
  decide "GIT_DIR=$T/gitfile git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  # A relative gitdir: line, from the gitfile's directory.
  mkdir -p "$T/g2"; printf 'gitdir: ../other/repo/.git\n' >"$T/g2/gf"
  decide "git --git-dir=$T/g2/gf clean -fd"; denied "git clean $T/other/*"
  # A gitfile to a gitfile, one that is no gitfile, an unreadable one, a commondir's config that
  # cannot be read: refused.
  printf 'gitdir: %s\n' "$T/gitfile" >"$T/gf2"
  decide "GIT_DIR=$T/gf2 git clean -fdx"; denied "git clean (git dir $T/gf2): a git dir the hook cannot spell out or read"
  printf 'nonsense\n' >"$T/gf3"
  decide "GIT_DIR=$T/gf3 git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  : >"$T/gf4"; chmod 000 "$T/gf4"
  decide "GIT_DIR=$T/gf4 git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  chmod 644 "$T/gf4"
  mkdir -p "$T/wt1"; printf 'gone\n' >"$T/wt1/commondir"
  decide "GIT_DIR=$T/wt1 git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  : >"$T/wt2"; mkdir -p "$T/wt3"
  chmod 000 "$T/wt2"
  printf '%s\n' "$T/wt2" >"$T/wt3/commondir"
  decide "GIT_DIR=$T/wt3 git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  chmod 644 "$T/wt2"
  # A linked worktree's git dir: its commondir's config, and config.worktree too.
  local wg="$MAIN/.git/worktrees/lane"
  git -C "$T/other/repo" config core.worktree "$T/other"
  printf '[core]\n\tworktree = %s\n' "$T/other" >"$wg/config.worktree"
  decide "GIT_DIR=.git git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  rm "$wg/config.worktree"
  git -C "$MAIN" config core.worktree "$T/other"
  decide "GIT_DIR=$LANE/.git git -C src clean -fdx"; denied "git clean $T/other/*"
  git -C "$MAIN" config --unset core.worktree
  # Pins: the lane's own gitfile, from the lane or below it, names no core.worktree: the cwd.
  decide "GIT_DIR=.git git clean -fdx"; allowed
  decide "GIT_DIR=../.git git -C src clean -fdx"; allowed
  decide "git --git-dir=$LANE/.git clean -fd"; allowed
}

@test "wrappers: --help and --version run nothing; time -o F writes F (#580)" {
  mkdir -p "$HOME/.ssh" "$LANE/out"
  # Pins: help and version, at the top level, after xargs and under find -exec.
  local w
  for w in 'timeout --help' 'nice --version' 'env --help' 'sudo --help' 'time --version' 'stdbuf --help rm -rf ~'; do
    decide "$w"; allowed
  done
  decide "cat l | xargs nice --help"; allowed
  decide "find $HOME/.ssh -exec timeout --help rm {} +"; allowed
  # time -o F, -oF, a cluster, --output=F and --output F: F is a write.
  for w in "time -o $HOME/t" "time -o$HOME/t" "time -po $HOME/t" "time --output=$HOME/t" "time --output $HOME/t"; do
    decide "$w ls"; denied "time -o $HOME/t: writes outside the lane worktree"
  done
  decide "cat l | xargs time -o $HOME/t ls"; denied "time -o $HOME/t"
  decide "find . -exec time -o $HOME/t ls \;"; denied "find -exec time -o $HOME/t: writes outside the lane worktree"
  decide "find . -exec time -o {}.t ls \;"; denied "find -exec time -o {}.t: it writes a file named from each match"
  decide "find . -execdir time -o t ls \;" "$MAIN"; asked "find -execdir time -o t"
  # Pins: inside the lane, outside a lane, and an unknown option still fails closed.
  decide "time -o out/t ls"; allowed
  decide "time -o $HOME/t ls" "$MAIN"; allowed
  decide "find . -exec time -o out/t ls \;"; allowed
  decide "timeout --frob 5 ls"; denied "timeout --frob: an option the hook does not know"
}

@test "find -empty -delete stays the start itself: the lane is empty only when nothing is below it (#580)" {
  decide "find . -empty -delete"; denied "find -delete .: that is the lane worktree itself"
  decide "find . -type d -empty -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -empty -delete" "$LANE"; denied "that is the lane worktree itself"
  # Pins: -mindepth 1 leaves the start alone.
  decide "find . -mindepth 1 -empty -delete"; allowed
  decide "find . -mindepth 1 -type d -empty -delete"; allowed
}

@test "find -exec sh -c: discarded output and sed -n are no writes; links a command earlier in the line brings in are asked (#566)" {
  mkdir -p "$LANE/many" "$LANE/src" "$LANE/d2"
  local i
  for i in $(seq 17); do ln -s ../src "$LANE/many/l$i"; done
  decide "find many -exec sh -c 'grep x \"\$1\" >/dev/null 2>&1' _ {} \;"; allowed
  decide "find many -exec sh -c 'sed -n 1p \"\$1\" >&2' _ {} \;"; allowed
  decide "find many -exec sh -c 'cat \"\$1\" 2> /dev/stderr 1>&2 &>/dev/null' _ {} \;"; allowed
  decide "find many -exec sh -c 'grep x \"\$1\"' _ {} \;"; allowed
  decide "find many -exec sh -c 'sed -i s/a/b/ \"\$1\"' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'sed -n -e p --in-place \"\$1\"' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'perl -pi -e s/a/b/ \"\$1\"' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'grep x \"\$1\" > out.txt' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'grep x \"\$1\" >/dev/null >>log.txt' _ {} \;"; asked "more than 16 symlinks"
  decide "find many -exec sh -c 'shred \"\$1\"' _ {} \;"; asked "more than 16 symlinks"
  rm -r "$LANE/many"
  # The scan lists the tree before the command runs: a link brought in earlier in the line is asked.
  decide "cp -RP $T/x d2 && find d2 -exec rm -rf {}/y \;"; asked "cp -RP earlier in this command may make symlinks"
  decide "git checkout x && find src -exec sh -c 'rm -rf \"\$1\"/y' _ {} \;"; asked "git earlier in this command"
  decide "tar xf a.tar && find src -exec truncate -s0 {} \;"; asked "tar earlier in this command"
  # Pins: a cp that copies no link, a link maker after the find or inside its own command.
  decide "cp f g && git status && find src -exec rm -rf {}/y \;"; allowed
  decide "find src -exec rm -rf {}/y \; && mv a b"; allowed
  decide "find src -exec cp -R {} {}.bak \; -exec rm -rf {}/y \;"; allowed
}

@test "find -exec leftovers: option values, install -d, --target prefixes, env and sh -c (#515)" {
  mkdir -p "$HOME/.ssh" "$LANE/build" "$LANE/out"
  : >"$LANE/f"
  # The separate value of a BSD install option, or of a shortened GNU long option, is no path under
  # -execdir, as it is no path alone.
  decide "install -B .bak $LANE/build/x $LANE/out/"; allowed
  decide "find $LANE/build -execdir install -B .bak {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir install -f uchg -h sha256 -N db -T t -l h -M log -o root {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir cp --suf .bak {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir install --mo 644 --own root {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir install --mode=644 {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -execdir install -B ../x {} ../out/ \;"; denied "find -execdir install ../out/: it runs in each match's directory"
  # install -d (--directory, or a prefix) makes every operand a directory: each one is judged.
  decide "install -d $HOME/.ssh/x $LANE/y"; denied "install -d $HOME/.ssh/x: writes outside the lane worktree"
  decide "install -dm 755 $LANE/a $HOME/.ssh/b"; denied "install -d $HOME/.ssh/b: writes outside the lane worktree"
  decide "install --dir $HOME/.ssh/x $LANE/y"; denied "install -d $HOME/.ssh/x"
  decide "install -d -D $HOME/.ssh/x $LANE/y"; denied "install -d $HOME/.ssh/x"
  decide "install -d $LANE/a $LANE/b"; allowed
  decide "find $LANE/build -exec install -d $HOME/.ssh/x {} \;"; denied "install -d $HOME/.ssh/x"
  decide "find $HOME/.ssh -exec install -d {}/x \;"; denied "install -d $HOME/.ssh/x: writes outside the lane worktree"
  decide "find $LANE/build -execdir install -d -T ../x {} \;"; denied "find -execdir install ../x: it runs in each match's directory"
  decide "find $LANE/build -exec install -d {}/x $LANE/out/y \;"; allowed
  # A prefix of --target-directory is the target directory, alone and under find.
  decide "cp --target $HOME/.ssh $LANE/f"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "cp --targ=$HOME/.ssh $LANE/f"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "mv --target-dir $HOME/.ssh $LANE/f"; denied "mv $HOME/.ssh: writes outside the lane worktree"
  decide "ln -s --target $HOME/.ssh $LANE/f"; denied "outside the lane worktree"
  decide "find $HOME/.ssh -exec cp --target {} $LANE/f \;"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "cp --target $LANE/out $LANE/f"; allowed
  # A prefix of several options is no option: the tool refuses it and runs nothing.
  decide "cp --s $LANE/f $LANE/out/"; allowed
  # env: its options and assignments are skipped; the command it runs is the -exec'd command.
  decide "find $LANE -exec env cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE -exec /usr/bin/env -i -u X FOO=1 cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/"
  decide "find $LANE -exec env --unset X -- rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -exec env -iu X rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -exec env FOO=1 cp {} $LANE/out/ \;"; allowed
  decide "find $LANE -exec env - --unset=X --debug -uY cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/"
  decide "find $LANE -exec env -S 'cp x y' \;"; asked "find -exec env -S: the hook cannot judge"
  decide "find $LANE -exec env -iC /tmp cp {} x \;"; asked "find -exec env -iC"
  decide "find $LANE -exec env --chdir=/tmp cp {} x \;"; asked "find -exec env --chdir=/tmp"
  # sh -c SCRIPT: judged as alone, a match ({}, or $N holding {}) read as each start point.
  decide "find $LANE -exec sh -c 'cp \"\$1\" ~/.ssh/' _ {} \;"; denied "cp ~/.ssh/: writes outside the lane worktree"
  decide "find $LANE -exec bash -c 'cp {} ~/.ssh/' \;"; denied "cp ~/.ssh/"
  decide "find $LANE -exec env FOO=1 zsh -ec 'cp \"\$2\" ~/.ssh' _ x {} \;"; denied "cp ~/.ssh"
  decide "find $HOME/.ssh -exec sh -c 'cp $LANE/f \"\${1}\"' _ {} \;"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "find $HOME/.ssh -exec dash -c 'cp $LANE/f \"\$0\"' {} \;"; denied "cp $HOME/.ssh"
  decide "find $HOME/.ssh -exec sh -c 'cp $LANE/f \"\$@\"' _ {} +"; denied "cp $HOME/.ssh"
  decide "find $LANE -exec sh -c 'rm -rf \"\$1\"' _ {} \;"; denied "rm -r $LANE: that is the lane worktree itself"
  decide "find $HOME -mindepth 1 -exec sh -c 'rm -rf \"\$1\"' _ {} +" "$MAIN"; denied "find -exec sh -c $HOME/*: protected path"
  decide "find $LANE/build -execdir sh -c 'cp \"\$1\" ../../x' _ {} \;"; denied "cp ../../x: the working directory is unknown after find -execdir"
  decide "find $LANE/build -exec sh -c 'cp \"\$1\" {}/../../x' _ {} \;"; denied "outside the lane worktree"
  decide "find $LANE/build -exec sh -c 'cp \"\$1\" ~/.ssh' _ {}/../x \;"; denied "a {} word with a .. part"
  decide "find $LANE/build -execdir sh -c 'cp \"\$1\" ~/.ssh' _ .{} \;"; denied "{} not at the start of the word"
  decide "find $LANE -exec sh -c 'rm -rf ~/.ssh' \;"; denied "protected path"
  # What the hook cannot follow is asked, never allowed in silence.
  decide "find $HOME/.ssh -exec sh -c 'for f; do cp $LANE/f \"\$f\"; done' sh {} +"; asked "find -exec sh -c: it passes a match on through an expansion"
  decide "find $LANE -exec sh -c 'mv \"\$1\" \"\${1%.c}.o\"' _ {} \;"; asked "an expansion the hook cannot follow"
  decide "find $LANE -exec sh -c 'shift; cp x \"\$1\"' _ a {} \;"; asked "shift or set renumbers"
  decide "find $LANE -exec sh -c 'set -- x; cp x \"\$1\"' _ {} \;"; asked "shift or set renumbers"
  decide "find $LANE -exec sh -c 'cp \"\$@\" $LANE/out/' _ {} {}.b +"; asked "\$@ holds several arguments"
  mkdir -p "$T/a b"
  decide "find '$T/a b' -exec sh -c 'cp x {}' \;"; asked "cannot spell out the start $T/a b plainly"
  decide "find '$T/a b' -exec sh -c 'cp x \"\$1\"' _ {} \;"; asked "cannot spell out the start $T/a b plainly"
  decide "find \$X -exec sh -c 'cp x \"\$1\"' _ {} \;"; asked "cannot spell out the start \$X"
  decide "cd \$X && find . -exec sh -c 'cp x \"\$1\"' _ {} \;"; asked "cannot spell out the start ."
  decide "find $LANE -exec sh -c 'cp x \"\$1\"' _ {}\\\$x \;"; asked "cannot spell out the match"
  # Review of #515. F1: GNU install's -D and -T are flags: a -t after them is still the target.
  decide "install -D -t $HOME/.ssh $LANE/f"; denied "install $HOME/.ssh: writes outside the lane worktree"
  decide "install -Dt $HOME/.ssh $LANE/f"; denied "install $HOME/.ssh: writes outside the lane worktree"
  decide "install -T -t $HOME/.ssh $LANE/f"; denied "install $HOME/.ssh"
  decide "install -D --target-directory $HOME/.ssh $LANE/f"; denied "install $HOME/.ssh"
  decide "find $LANE -exec install -D -t $HOME/.ssh {} \;"; denied "install $HOME/.ssh"
  decide "find $LANE/build -execdir install -Dt $HOME/.ssh {} +"; denied "install $HOME/.ssh"
  decide "install -D $LANE/f $LANE/out/g"; allowed
  # F2: a malformed -exec sh never stops the hook before its decision.
  decide "find $LANE -exec sh + \; ; rm -rf ~/.ssh"; denied "rm -r ~/.ssh: protected path"
  decide "find $LANE -exec env sh + + ; rm -rf ~/.ssh"; denied "rm -r ~/.ssh: protected path"
  # F3: find yields a start of . or .. itself, and a script can climb from it.
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"/../other' _ {} \;"; denied "rm -r $LANE/./../other: outside the lane worktree"
  decide "find $LANE/build/.. -exec sh -c 'cp x \"\$1\"/../y' _ {} \;"; denied "/../y: writes outside the lane worktree"
  decide "find . -maxdepth 0 -exec sh -c 'cd \"\$1\"; cd ..; rm -rf other' _ {} \;"; denied "rm -r other"
  decide "find . -type d -name build -exec sh -c 'rm -rf \"\$1\"' _ {} +"; allowed
  # Round 2: a start of . is itself too, whatever the script spells; only a whole rm/rmdir/mv/unlink
  # operand that is the match is read below it (those refuse .).
  mkdir -p "$T/other"
  ln -s "$HOME" "$LANE/hm"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"/.\\./other' _ {} \;"; denied "rm -r $LANE/./../other: outside the lane worktree"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"/\".\"./other' _ {} \;"; denied "rm -r $LANE/./../other"
  decide "find . -maxdepth 0 -exec sh -c 'cp x \"\$1\"/.\\./y' _ {} \;"; denied "/../y: writes outside the lane worktree"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf -- \"\$1\"/.?/other' _ {} \;"; denied "glob match $LANE/./../other"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf -- \"\$1\"/.[.]/other' _ {} \;"; denied "glob match $LANE/./../other"
  decide "rm -rf ./.?/other"; denied "glob match ./../other"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"/hm/.ssh' _ {} \;"; denied "rm -r $LANE/./hm/.ssh: protected path"
  decide "find . -maxdepth 0 -exec sh -c 'cp x \"\$1\"/hm/.ssh/' _ {} \;"; denied "outside the lane worktree"
  decide "find . -exec sh -c 'rm -rf \"\${1}\"; mv {} $LANE/out; if true; then rmdir \"\$1\"; fi' _ {} \;"; allowed
  decide "find . -exec sh -c 'cd \"\$1\" && make' _ {} \;"; allowed
  # Round 3: the exemption is for an argument that is the match itself; {}/hm/.ssh is judged as is.
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"' _ {}/hm/.ssh \;"; denied "rm -r $LANE/./hm/.ssh: protected path"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$1\"' _ ./{}/hm/.ssh \;"; denied "protected path"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \"\$0\"' {}/hm/.ssh \;"; denied "protected path"
  decide "find . -maxdepth 0 -exec sh -c 'rm -rf \$@' _ {}/hm/.ssh \;"; denied "protected path"
  decide "find . -exec sh -c 'rm -rf \"\$1\"' _ ./{} +"; allowed
  rm "$LANE/hm"
  # Round 3: a start of . keeps its last part: "$1.bak" is ./..bak in the lane, not <lane>.bak.
  decide "find . -name '*.kt' -exec sh -c 'cp \"\$1\" \"\$1.bak\"' _ {} \;"; allowed
  decide "find . -name '*.kt' -exec sh -c 'wc -l \"\$1\" > \"\$1.n\"' _ {} \;"; allowed
  decide "find . -name '*.json' -exec sh -c 'jq . \"\$1\" > \"\$1.tmp\" && mv \"\$1.tmp\" \"\$1\"' _ {} \;"; allowed
  decide "find $LANE/. -name x -exec sh -c 'cp \"\$1\" \"\$1.bak\"' _ {} \;"; allowed
  # Round 2: a long script is counted without a quadratic bash 3.2 substitution: decided fast.
  # Under bashcov (xtrace) every hook line is traced, and since #527 each start is judged twice:
  # half the script and twice the bound there keep the check (a quadratic count still blows it)
  # inside the hook's own deadline on a loaded runner (#548).
  local long="" t0 i n=200 cap=4
  if [[ ":${SHELLOPTS:-}:" == *:xtrace:* ]]; then n=100 cap=8; fi
  for i in $(seq "$n"); do long+="echo \"\$1\" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; "; done
  t0=$SECONDS
  decide "find . -exec sh -c '$long' _ {} \;"; allowed
  ((SECONDS - t0 < cap)) || { echo "a ${#long}-byte script took $((SECONDS - t0))s"; return 1; }
  # F4: the script follows the shell's options, `--` and -o OPT included, alone and under find.
  decide "bash -c -- 'rm -rf ~/.ssh'"; denied "rm -r ~/.ssh: protected path"
  decide "bash -O extglob -c 'rm -rf ~/.ssh'"; denied "rm -r ~/.ssh: protected path"
  decide "find $HOME/.ssh -exec sh -c -- 'rm -rf \"\$1\"' _ {} \;"; denied "protected path $HOME/.ssh"
  decide "find $LANE -exec sh -co errexit 'cp x ~/.ssh' \;"; denied "cp ~/.ssh: writes outside the lane worktree"
  decide "bash script.sh -c 'rm -rf ~/.ssh'"; allowed
  # F5: env applies NAME=VALUE words after its --.
  decide "find $LANE -exec env -- FOO=1 cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE -exec env -i -- FOO=1 rm -rf $HOME/.ssh \;"; denied "protected path $HOME/.ssh"
  # Cost: too many start points times script commands is asked, not left to time out.
  local big="" starts="" i
  for i in $(seq 100); do big+="cp \"\$1\" $LANE/out/$i; "; done
  for i in $(seq 20); do starts+="$LANE/d$i "; done
  decide "find $starts -exec sh -c '$big' _ {} \;"; asked "20 start points times a script of 101 commands is too much to judge in time"
  # Pins: destinations inside the lane, and what sh -c alone allows.
  decide "find $LANE -exec sh -c 'cp \"\$1\" '$LANE'/out/' _ {} \;"; allowed
  decide "find $LANE/build -execdir sh -c 'set -e; cp \"\$1\" \"\$1.bak\" \"\$HOME/../lane/out\"; echo \$#' _ {} \;"; allowed
  decide "find $LANE -mindepth 1 -exec sh -c 'rm -rf \"\$1\"' _ {} \;"; allowed
  decide "find . -name x -exec bash -c 'rm -f \"\$0\"' {} \;"; allowed
  decide "find $LANE -exec sh -c 'cp \"\$1\" $LANE/out/ && echo \"\$2\"' _ {} lit \;"; allowed
  decide "find $LANE -exec sh x.sh {} \;"; allowed
  decide "find $LANE -exec sh -c 'cp \"\$1\" ~/.ssh/' _ {} \;" "$MAIN"; allowed
}
