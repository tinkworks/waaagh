#!/usr/bin/env bats
# lane-safety.bats, part 3 of 5 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-common.bash.

load lane-safety-common

@test "find -exec: truncate, tee, dd, shred, rsync, git clean, an inner find and wrappers are judged as run alone (#566)" {
  mkdir -p "$HOME/.ssh" "$LANE/src" "$LANE/out"
  decide "find $HOME -exec truncate -s0 {} \;"; denied "truncate $HOME: writes outside the lane worktree"
  decide "find $HOME/.ssh -mindepth 1 -exec gtee {} \;"; denied "tee $HOME/.ssh/MATCH: writes outside the lane worktree"
  decide "find $HOME -exec dd if=/dev/zero of={} \;"; denied "dd $HOME: writes outside the lane worktree"
  decide "find $HOME -exec shred -u {} \;" "$MAIN"; denied "shred -u $HOME: protected path"
  decide "find src -maxdepth 0 -exec rsync -a --delete {}/ $HOME/ \;" "$MAIN"; denied "rsync --delete $HOME/*: protected path"
  decide "find $HOME -maxdepth 0 -exec git -C {} clean -fdx \;" "$MAIN"; denied "git clean $HOME/*: protected path"
  decide "find $LANE -name .git -execdir git clean -fdx \;"; denied "it cleans each match's directory"
  decide "find $HOME -exec perl -pi -e s/a/b/ {} \;"; denied "perl -i $HOME: writes outside the lane worktree"
  # A wrapper before the command, in any order: find -exec rm all the same.
  local w
  for w in 'nice' 'nice -n 5' 'nice -5' 'timeout 5' 'timeout -k 1 5' 'sudo' 'sudo -u root' 'doas -u root' \
    'command' 'nohup' 'time' 'caffeinate' 'stdbuf -o0' 'stdbuf -o 0' 'ionice -c 3' 'ionice -c3 env nice' 'env A=1 nohup' \
    'timeout --signal KILL 5' 'timeout -s KILL -k 1 5' 'nice --adjustment 5' 'nice --adjustment=5' 'sudo --user x' \
    'caffeinate -w 1' 'caffeinate -i' 'busybox' 'toybox' 'command -p' 'time -p' 'env -i FOO=x' 'arch -arm64' \
    'sandbox-exec -n no-network' 'chronic' 'sudo -- nice --' 'sudo -Eu x' 'time -o f' 'time -po f' 'arch -arch arm64' \
    'stdbuf --output L' 'ionice --class 3' 'nohup --' 'env -u X --' 'env A=1 -i' 'env --unset X B=2'; do
    decide "find $HOME/.ssh -exec $w rm {} +" "$MAIN"; denied "find -exec rm $HOME/.ssh/*: protected path"
  done
  decide "find $HOME -exec env -S 'nice rm' {} \;" "$MAIN"; asked "env -S"
  decide "find $HOME -exec env --split-string='nice rm' {} \;" "$MAIN"; asked "env --split-string="
  decide "find $HOME -exec nice env -C / rm {} \;" "$MAIN"; asked "env -C"
  # An option the hook does not know: asked outside a lane, denied in one (#566 review 2).
  decide "find $HOME/.ssh -exec sudo -X x rm {} +" "$MAIN"; asked "find -exec sudo -X: an option the hook does not know"
  decide "find $HOME/.ssh -exec nice --frob 5 rm {} +"; denied "find -exec nice --frob: an option the hook does not know"
  # A find run directly: its own starts and -delete, through a link among the matches too.
  decide "find src -maxdepth 0 -exec find ../home -delete \;"; denied "find -delete ../home: protected path $HOME"
  ln -s "$HOME" "$LANE/src/hm"
  decide "find src -name hm -exec find {}/ -delete \;"; denied "find -delete src/hm/: protected path"
  decide "find src -name hm -exec find {} -name x -exec rm -rf {}/x + \;"; denied "rm -r src/hm/x: outside the lane worktree"
  # Pins: the writers inside the lane, read-only commands, the link itself, and an inner -delete that
  # is not this find's (its start $HOME is no deletion).
  decide "find src -name hm -exec find {} -delete \;"; allowed
  decide "find $HOME -maxdepth 0 -exec find $LANE/out -name x -delete \;"; allowed
  rm "$LANE/src/hm"
  decide "find $LANE/src -exec truncate -s0 {} \;"; allowed
  decide "find $LANE/src -exec sudo rm -rf {}/build \;"; allowed
  decide "find $LANE/src -exec sed -n 1p {} \;"; allowed
  decide "find $LANE -maxdepth 0 -exec git -C {} clean -fdx \;"; allowed
  decide "find $LANE -name .git -execdir git status \;"; allowed
  decide "find src -execdir sed -n 1p {} \;"; allowed
  decide "find src -execdir tee ../../x {} \;"; denied "find -execdir tee ../../x: it runs in each match's directory"
  decide "find src -exec find {} -name x -print \;"; allowed
}

@test "find -delete and -exec rm judge a start find does not yield by what is below it; a cd through a link is followed (#566)" {
  mkdir -p "$HOME/.ssh" "$LANE/d"
  ln -s "$HOME" "$LANE/d/hm"
  decide "find . -name '*.orig' -delete"; allowed
  decide "find . -iname '*.ORIG' -type f -delete"; allowed
  decide "find . -type f,l -delete"; allowed
  decide "find . -mindepth 1 -delete"; allowed
  decide "find $LANE -name '*.orig' -exec rm -rf {} +"; allowed
  decide "find $LANE -name x -a -name y -exec mv {} $LANE/out/ \;"; allowed
  # The start may match: itself, as before.
  decide "find . -delete"; denied "find -delete .: that is the lane worktree itself"
  decide "find . -name '*' -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -iname LANE -delete"; denied "that is the lane worktree itself"
  decide "find . -name '[.]' -delete"; denied "that is the lane worktree itself"
  decide "find . -name x -o -name y -delete"; denied "that is the lane worktree itself"
  decide "find . \\( -name x \\) -delete"; denied "that is the lane worktree itself"
  decide "find . -delete -name x"; denied "that is the lane worktree itself"
  decide "find . -type d -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -exec rm -rf {} +"; denied "that is the lane worktree itself"
  # The shell's cwd after a cd through a link is the link's target.
  decide "cd d/hm && find . -name id -delete"; denied "find -delete ./*: protected path"
  decide "cd d/hm && find . -delete"; denied "find -delete .: protected path"
  decide "cd d/hm/.ssh && find .. -name id -delete"; denied "protected path"
  decide "cd d && find . -name id -delete"; allowed
}

@test "find's start relaxation: an operator after the first action, or a -name built from an expansion, judges the start itself (#566 review)" {
  # An -o, -or, comma, ! or parenthesis anywhere in find's own expression: a later branch can match
  # the start, and -delete empties it first and then removes it.
  decide "find $LANE -name '*.orig' -delete -o -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name x -exec rm -rf {} + -o -exec rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -name x -delete , -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -type f -delete -or -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name x -delete -o ! -name y -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name x -delete -o \( -type d \) -delete"; denied "that is the lane worktree itself"
  decide "find ../lane -name x -delete -o -delete"; denied "find -delete ../lane: that is the lane worktree itself"
  mkdir -p "$LANE/src"
  decide "find src/.. -name x -delete -o -delete"; denied "find -delete src/..: that is the lane worktree itself"
  decide "find \$WAAAGH_LANE_TEMP -name x -delete -o -delete"; denied "find -delete"
  # A -name pattern holding $ or a backtick is an expansion the hook cannot read: it may be `*`.
  decide "find $LANE -name \"\$PAT\" -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name \"\${PAT}\" -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name \$(echo '*') -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name \`echo '*'\` -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -iname \"x\$PAT\" -exec rm -rf {} +"; denied "that is the lane worktree itself"
  # -empty can match the start only when the lane is empty, but the hook does not prove it: still
  # the lane worktree itself (a known false denial; write -mindepth 1).
  decide "find . -empty -delete"; denied "that is the lane worktree itself"
  decide "find . -type d -empty -delete"; denied "that is the lane worktree itself"
  # Pins: a plain chain, an operator only inside an -exec'd command, and -mindepth 1.
  decide "find $LANE -name '*.orig' -delete"; allowed
  decide "find $LANE -name x -exec sh -c 'test -f \"\$1\" || true' _ {} \\; -delete"; allowed
  decide "find . -mindepth 1 -name x -delete -o -delete"; allowed
  decide "find . -mindepth 1 -type d -empty -delete"; allowed
}

@test "find's start relaxation: an unquoted * or any ? in a -name pattern is not trusted (#566 review 2)" {
  # The shell expands an unquoted glob against the cwd first: with a file named `l*` there, `l?`
  # reaches find as `l*`, which matches the lane itself.
  decide "touch 'l*' && find $LANE -name l? -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name ? -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name l* -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -iname 'L?NE' -exec rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find . -name x?y -delete"; denied "that is the lane worktree itself"
  # Brace expansion: {l..l}ane and {,lane} reach find as `lane` (#566 review 3).
  decide "find $LANE -name {l..l}ane -delete"; denied "that is the lane worktree itself"
  decide "find $LANE -name {,lane} -delete"; denied "that is the lane worktree itself"
  # Pins: a quoted or escaped * reaches find as written, and so does a quoted brace.
  decide "find $LANE -name '*.{c,h}' -delete"; allowed
  decide "find $LANE -name '*.orig' -delete"; allowed
  decide "find $LANE -name \"*.orig\" -delete"; allowed
  decide "find $LANE -name \\*.orig -delete"; allowed
}

@test "git clean: a git dir the hook cannot spell out or read is refused; --git-dir X, -C and a relative core.worktree (#566 review 2)" {
  mkdir -p "$T/other/repo" "$LANE/src"
  git -C "$T/other/repo" init -q
  git -C "$T/other/repo" config core.worktree "$T/other"
  local G="$T/other/repo/.git"
  decide "G=$G; GIT_DIR=\$G git clean -fdx"; denied "git clean (git dir \$G): a git dir the hook cannot spell out or read"
  decide "GIT_DIR=\$G git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  decide "git --git-dir=\"\$G\" clean -fdx"; denied "a git dir the hook cannot spell out or read"
  decide "env GIT_DIR=\$G git clean -fd"; denied "a git dir the hook cannot spell out or read"
  decide "GIT_DIR=\$G git clean -fdx" "$MAIN"; asked "a git dir the hook cannot spell out or read"
  # A config written earlier on the same line does not exist yet when the hook reads it.
  decide "git init -q newr && git -C newr config core.worktree $T/other && GIT_DIR=newr/.git git clean -fdx"; denied "git clean (git dir newr/.git)"
  # --git-dir as two words; a git dir relative to -C; a core.worktree relative to the git dir.
  decide "git --git-dir $G clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "git -C $T/other --git-dir=repo/.git clean -fd"; denied "git clean $T/other/*: outside the lane worktree"
  git init -q "$LANE/src/r2"
  git -C "$LANE/src/r2" config core.worktree "$T/other"
  decide "git -C src --git-dir r2/.git clean -fd"; denied "git clean $T/other/*: outside the lane worktree"
  git -C "$T/other/repo" config core.worktree ../..
  decide "GIT_DIR=$G git clean -fd"; denied "outside the lane worktree"
  # A config git cannot parse, a gitfile instead of a git dir, an unreadable config (#566 review 3).
  mkdir -p "$T/bad"; printf '[core\n' >"$T/bad/config"
  decide "GIT_DIR=$T/bad git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  printf 'gitdir: %s\n' "$T/bad" >"$T/gitfile"
  decide "GIT_DIR=$T/gitfile git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  mkdir -p "$T/locked"; : >"$T/locked/config"; chmod 000 "$T/locked/config"
  decide "GIT_DIR=$T/locked git clean -fdx"; denied "a git dir the hook cannot spell out or read"
  chmod 644 "$T/locked/config"
  # Pins: a dry run, a git dir with no core.worktree (the cwd), and an explicit work tree.
  decide "GIT_DIR=\$G git clean -n"; allowed
  decide "GIT_DIR=$MAIN/.git git clean -fdx"; allowed
  decide "GIT_DIR=\$G git --work-tree=src clean -fdx"; allowed
}

@test "git clean with GIT_WORK_TREE or GIT_DIR set for the command cleans there (#566 review)" {
  mkdir -p "$T/other/repo" "$LANE/src"
  git -C "$T/other/repo" init -q
  git -C "$T/other/repo" config core.worktree "$T/other"
  decide "GIT_WORK_TREE=$T/other git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "env GIT_WORK_TREE=$T/other git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "env -i GIT_DIR=x GIT_WORK_TREE=$HOME git clean -fd" "$MAIN"; denied "git clean $HOME/*: protected path"
  decide "GIT_WORK_TREE=../../main git -C src clean -fdx -- x"; denied "outside the lane worktree"
  # A git dir whose config sets core.worktree cleans that work tree.
  decide "GIT_DIR=$T/other/repo/.git git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "git --git-dir=$T/other/repo/.git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  # Pins: a work tree inside the lane, --work-tree on the command line wins, and a dry run.
  decide "GIT_WORK_TREE=src git clean -fdx"; allowed
  decide "GIT_WORK_TREE=$T/other git --work-tree=src clean -fdx"; allowed
  decide "GIT_WORK_TREE=$T/other git clean -n"; allowed
}

@test "rmdir, shred, rsync --delete and git clean are judged as deletions; xargs hides their paths (#566)" {
  mkdir -p "$HOME/.ssh" "$LANE/src/a/b" "$LANE/out"
  decide "rmdir $HOME/.ssh"; denied "rmdir $HOME/.ssh: protected path"
  decide "rmdir ~" "$MAIN"; denied "rmdir ~: protected path $HOME"
  decide "rmdir -p ../home/.ssh/x"; denied "rmdir -p ../home: protected path $HOME"
  decide "grmdir -v --parents -- ../out//x"; denied "rmdir ../out//x: outside the lane worktree"
  decide "shred -u $HOME/.ssh/id"; denied "shred $HOME/.ssh/id: writes outside the lane worktree"
  decide "shred -n 3 ~ -u" "$MAIN"; denied "shred -u ~: protected path $HOME"
  decide "rsync -a --delete src/ $HOME/" "$MAIN"; denied "rsync --delete $HOME/*: protected path"
  decide "rsync -a --delete-after src/ ../main/"; denied "rsync --delete ../main/*: outside the lane worktree"
  decide "git -C $HOME clean -fdx" "$MAIN"; denied "git clean $HOME/*: protected path"
  decide "git --work-tree=$HOME clean -fd" "$MAIN"; denied "git clean $HOME/*: protected path"
  decide "cd ~ && git clean -fdx" "$MAIN"; denied "git clean ./*: protected path $HOME"
  decide "git -C src clean -fd -- $HOME/.ssh"; denied "git clean $HOME/.ssh: protected path"
  decide "git --no-pager -C .. -C main clean --force -d"; denied "git clean ../main/*: outside the lane worktree"
  # Pins: inside the lane, dry runs, remote destinations and other subcommands.
  decide "rmdir --parents src/a/b"; allowed
  decide "shred -fzu --iterations 3 src/x"; allowed
  decide "rsync -a --del src/ out/"; allowed
  decide "rsync -a --delete src/ host:/x/ && rsync -a --delete src/ rsync://h/m/ && rsync --delete src/ h::m/"; allowed
  decide "git clean -fdx -e build"; allowed
  decide "git -c core.x=y clean -fdxebuild src"; allowed
  decide "git -C $HOME clean -ndx" "$MAIN"; allowed
  decide "git -C $HOME clean --dry-run -e '*.o' --exclude x -fd" "$MAIN"; allowed
  decide "git -C $HOME status" "$MAIN"; allowed
  decide "git -C $HOME" "$MAIN"; allowed
  # Under xargs the paths come from its input.
  decide "cat l | xargs rmdir" "$MAIN"; asked "xargs rmdir: it deletes the paths read from its input"
  decide "cat l | xargs shred -u"; denied "xargs shred"
  decide "cat l | xargs rsync -a --delete src/"; denied "xargs rsync --delete"
  decide "cat l | xargs truncate -s0"; denied "xargs truncate: it writes the paths read from its input"
  decide "cat l | xargs -I{} sh -c 'rm -rf {}'"; denied "xargs sh -c: its script deletes or moves the paths"
  decide "cat l | xargs -I % bash -c 'mv % out/'" "$MAIN"; asked "xargs bash -c"
  decide "cat l | xargs -J % sh -c 'rm \$0'"; denied "xargs sh -c"
  decide "cat l | xargs -i sh -c 'rm {}'"; denied "xargs sh -c"
  decide "cat l | xargs -I{} sh -c 'rm -rf src/x; echo {}'"; denied "xargs sh -c"
  # Pins: a script that deletes nothing it is handed, writes outside a lane.
  decide "cat l | xargs sh -c 'grep x \"\$1\"' _"; allowed
  decide "cat l | xargs sh -c 'rm -rf build'"; allowed
  decide "cat l | xargs tee" "$MAIN"; allowed
}

@test "xargs sh -c: a write or deletion through xargs's input in the script is judged (#580)" {
  mkdir -p "$LANE/out"
  decide "cat l | xargs -I{} sh -c 'find {} -delete'"; denied "find -delete /XARGS-INPUT: it deletes the paths read from xargs's input"
  decide "cat l | xargs -I{} sh -c 'find {} -delete'" "$MAIN"; asked "find -delete /XARGS-INPUT"
  decide "cat l | xargs sh -c 'cd \"\$1\" && find . -delete' _"; denied "it deletes the paths read from xargs's input"
  decide "cat l | xargs sh -c 'truncate -s0 \"\$1\"' _"; denied "truncate /XARGS-INPUT: it writes the paths read from xargs's input"
  decide "cat l | xargs sh -c 'truncate -s0 \"\${1}\" \"\$@\"' _"; denied "truncate /XARGS-INPUT"
  # The input inside a longer word, in a script that may write, is refused (#580 review).
  decide "cat l | xargs -I{} sh -c 'cp x {}.bak'"; denied "xargs's input inside a longer word"
  decide "cat l | xargs --replace={} sh -c 'cp x {}'"; denied "cp /XARGS-INPUT"
  decide "cat l | xargs --replace sh -c 'cp x {}'"; denied "cp /XARGS-INPUT"
  decide "cat l | xargs -i sh -c 'cp x {}'"; denied "cp /XARGS-INPUT"
  decide "cat l | xargs -iFF sh -c 'cp x FF'"; denied "cp /XARGS-INPUT"
  decide "cat l | xargs -I '%' sh -c 'tee %'"; denied "tee /XARGS-INPUT"
  # A replace string that could be part of the script's own words, or the input passed on through
  # another expansion, is refused unjudged.
  decide "cat l | xargs -I f sh -c 'cp x f'"; denied "xargs -I f sh -c: the hook cannot tell the replace string"
  decide "cat l | xargs sh -c 'for f in \"\$@\"; do cp x \"\$f\"; done' _"; denied "passes xargs's input on through an expansion"
  decide "cat l | xargs sh -c 'cp x \"\${1%.c}\"' _" "$MAIN"; asked "passes xargs's input on through an expansion"
  # Pins: writes are allowed outside a lane (as xargs tee), the input only read, writes that do not
  # reach it, and a script that does not name it.
  decide "cat l | xargs sh -c 'truncate -s0 \"\$1\"' _" "$MAIN"; allowed
  decide "cat l | xargs -I{} sh -c 'cp {} out/'"; allowed
  decide "cat l | xargs sh -c 'echo \$HOME; cp \"\$1\" out/' _"; allowed
  decide "cat l | xargs sh -c 'echo \"\$1\" > out/list.txt' _"; allowed
  decide "cat l | xargs -I{} sh -c 'find {} -name x -print'"; allowed
  decide "cat l | xargs -I f sh -c 'echo \$1 >/dev/null' _"; allowed
  decide "cat l | xargs sh -c 'truncate -s0 out/x'"; allowed
}

@test "git clean: a pathspec naming the lane root cleans below it; exported GIT_WORK_TREE / GIT_DIR earlier on the line (#580)" {
  mkdir -p "$T/other/repo" "$LANE/src"
  git -C "$T/other/repo" init -q
  git -C "$T/other/repo" config core.worktree "$T/other"
  # `-- ..` from src is the lane root: git cleans what is below it, never the root.
  decide "git -C src clean -fdx -- .."; allowed
  decide "git clean -fdx -- ."; allowed
  decide "git clean -fdx -- $LANE"; allowed
  decide "git -C src clean -fdx -- ../../main"; denied "git clean src/../../main: outside the lane worktree"
  decide "git -C src clean -fdx -- ../.."; denied "git clean src/../..: protected path $HOME"
  # An earlier export or assignment, in sh -c or eval too: judged, and so is the command without it.
  decide "export GIT_WORK_TREE=$T/other; git clean -fdx"; denied "git clean $T/other/*: outside the lane worktree"
  decide "GIT_WORK_TREE=$T/other; git clean -fd"; denied "git clean $T/other/*"
  decide "sh -c 'export GIT_WORK_TREE=$T/other; git clean -fd'"; denied "git clean $T/other/*"
  decide "eval 'export GIT_DIR=$T/other/repo/.git'; git clean -fd"; denied "git clean $T/other/*"
  decide "declare -x GIT_DIR=$T/other/repo/.git; git -C src clean -fd"; denied "git clean $T/other/*"
  decide "export GIT_WORK_TREE=\$HOME; git clean -fdx" "$MAIN"; denied "git clean \$HOME/*: protected path $HOME"
  # A value the hook cannot spell out or follow is refused.
  decide "export GIT_WORK_TREE=\$X; git clean -fdx"; denied "git clean (earlier GIT_WORK_TREE=\$X): a work tree the hook cannot spell out"
  decide "export GIT_DIR=\$X; git clean -fdx" "$MAIN"; asked "git clean (git dir \$X): a git dir the hook cannot spell out or read"
  decide "read GIT_DIR; git clean -fdx"; denied "git clean (earlier read GIT_DIR): a GIT_WORK_TREE or GIT_DIR the hook cannot follow"
  decide "GIT_WORK_TREE+=/x; git clean -fdx"; denied "earlier GIT_WORK_TREE+=/x"
  # Pins: an earlier value inside the lane, one set for the command or --work-tree wins, a dry
  # run, an export or unset with no value, and a later export.
  decide "export GIT_WORK_TREE=src; git clean -fdx"; allowed
  decide "export GIT_WORK_TREE=$T/other; GIT_WORK_TREE=src git clean -fdx"; allowed
  decide "export GIT_WORK_TREE=$T/other; git --work-tree=src clean -fdx"; allowed
  decide "export GIT_WORK_TREE=$T/other; git clean -n"; allowed
  decide "export GIT_DIR; unset GIT_WORK_TREE; git clean -fdx"; allowed
  decide "git clean -fdx; export GIT_WORK_TREE=$T/other"; allowed
}
