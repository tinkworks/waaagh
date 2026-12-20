#!/usr/bin/env bats
# lane-safety.bats, part 2 of 5 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-common.bash.

load lane-safety-common

@test "find -exec cp/ln/install judges the command as run alone, a {} destination as each start (#468)" {
  mkdir -p "$HOME/.ssh" "$LANE/build" "$LANE/out" "$LANE/a/b/c"
  : >"$LANE/f"
  # Denied in a lane: the destination outside it, as the command alone is.
  decide "cp $LANE/build/x $HOME/.ssh/"; denied "cp $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE/build -exec cp {} $HOME/.ssh/ \;"; denied "cp $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE/build -exec ln -s {} $HOME/.ssh/x \;"; denied "outside the lane worktree"
  decide "find $LANE/build -exec gln -s {} $HOME/.ssh/x \;"; denied "outside the lane worktree"
  decide "find $LANE/build -exec install -t $HOME/.ssh {} +"; denied "install $HOME/.ssh: writes outside the lane worktree"
  # A {} destination writes into the matches: each start point is judged as the destination.
  decide "find $HOME/.ssh -exec cp $LANE/f {} \;"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "find $HOME/.ssh -exec cp -t {} $LANE/f \;"; denied "cp $HOME/.ssh: writes outside the lane worktree"
  decide "find $HOME/.ssh -name x -exec ln -sf $LANE/f {} \;"; denied "outside the lane worktree"
  # Under -execdir a relative destination runs from each match's directory (#467's rule).
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir cp {} ../../../home/.ssh/ \;" "$LANE/a/b/c"; denied "find -execdir cp ../../../home/.ssh/: it runs in each match's directory"
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir install -t../../../home/.ssh {} \;" "$LANE/a/b/c"; denied "it runs in each match's directory"
  # ln with one operand links into each match's directory under -execdir (review of #468).
  decide "find $HOME/.ssh/known_hosts -execdir ln -s $LANE/x/authorized_keys \;"; denied "ln with one operand links into each match's directory"
  decide "find $HOME/.ssh/known_hosts -execdir gln -sf -- $LANE/x/authorized_keys \;"; denied "ln with one operand links into each match's directory"
  decide "find $LANE/build -exec ln -s $LANE/x \;"; allowed
  decide "find $LANE/build -execdir ln -s $LANE/x $LANE/out/x \;"; allowed
  # The same decision as run alone: asked, not denied, outside a lane.
  decide "find $HOME/x -execdir cp {} ../.ssh/ \;" "$MAIN"; asked "find -execdir cp ../.ssh/: it runs in each match's directory"
  decide "find $LANE/build -exec cp {} $HOME/.ssh/ \;" "$MAIN"; allowed
  # Pins: destinations inside the lane.
  decide "find $LANE/build -exec cp {} $LANE/out/ \;"; allowed
  decide "find $LANE/build -exec ln -s {} $LANE/out/x \;"; allowed
  decide "find $LANE/build -exec install -t $LANE/out {} +"; allowed
  decide "find $LANE -name local.properties -exec cp /etc/hosts {} \;"; allowed
  decide "find $LANE/build -execdir install -m 644 {} $LANE/out/dest \;"; allowed
  decide "find $LANE/build -execdir install --mode 644 --target-directory $LANE/out {} +"; allowed
  decide "find $LANE/build -execdir cp --target-directory ../x {} +"; denied "it runs in each match's directory"
  decide "find $HOME/.ssh -exec cp --target-directory={} $LANE/f \;"; denied "writes outside the lane worktree"
  decide "find $LANE/build -execdir install -o root -g wheel -m644 -t$LANE/out {} \;"; allowed
  decide "find $LANE/build -execdir cp {} ./{}.bak \;"; allowed
  # Pin: find -exec rm/mv unchanged.
  decide "find $LANE -name x -exec mv {} $HOME/.ssh/ \;"; denied "mv $HOME/.ssh/: writes outside the lane worktree"
  decide "find $HOME/.ssh -exec rm {} +" "$MAIN"; denied "find -exec rm $HOME/.ssh/*: protected path $HOME/.ssh"
  decide "find $LANE -name x -exec rm {} \;"; allowed
}

@test "find -exec: a {} word with a suffix or prefix is read as each start and judged as a literal path (#527)" {
  mkdir -p "$HOME/.ssh" "$LANE/build" "$LANE/src/a" "$T/out"
  # hm stands in for a link to $HOME (the test's own temp $HOME, never the real one).
  ln -s "$HOME" "$LANE/hm"
  decide "find . -maxdepth 0 -exec rm -rf {}/hm/.ssh \;"; denied "rm -r ./hm/.ssh: protected path"
  decide "find . -maxdepth 0 -exec grm -rf ./{}/hm/.ssh {} +"; denied "rm -r ./hm/.ssh: protected path"
  decide "find . -maxdepth 0 -execdir rm -rf {}/hm/.ssh \;"; denied "protected path"
  decide "find . -maxdepth 0 -exec mv {}/hm/.ssh $LANE/build/ \;"; denied "mv source ./hm/.ssh: protected path"
  decide "find $LANE -maxdepth 0 -exec cp $LANE/build/x {}/hm/.ssh/ \;"; denied "writes outside the lane worktree"
  # Under -mindepth N >= 1 the start itself is no match: a name below it (START/MATCH) is read.
  decide "find . -mindepth 1 -exec rm -rf $T/out/{} \;"; denied "rm -r $T/out/./MATCH: outside the lane worktree"
  decide "find $LANE/src -mindepth 1 -exec rm -rf {}/build \;"; allowed
  # The match hm is that link itself (#541): {}/build through it is $HOME/build.
  decide "find $LANE -exec rm -rf {}/build \;"; denied "rm -r $LANE/hm/build: outside the lane worktree"
  # Pins: paths that stay in the lane; START itself is taken only by a {} or ./{} word.
  rm "$LANE/hm"
  decide "find $LANE -exec rm -rf {}/build \;"; allowed
  decide "find $LANE/src -exec mv {} {}.bak \;"; allowed
  decide "find $LANE/src -name '*.c' -exec cp {} {}.bak \;"; allowed
  decide "find $LANE/src -execdir rm -rf ./{}/build {} +"; allowed
  decide "find $LANE -exec rm -rf {}/build {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -exec rm -rf build \;"; denied "that is the lane worktree itself"
  # At default depth a {} word is a match below the start too (START/MATCH): ../MATCH.bak.
  decide "find .. -exec cp x {}.bak \;"; denied "cp ../MATCH.bak: writes outside the lane worktree"
  decide "find .. -exec sh -c 'cp x \"\$1.bak\"' _ {} \;"; denied "cp $LANE/../MATCH.bak: writes outside the lane worktree"
  decide "find $LANE/src -exec sh -c 'cp x \"\$1.bak\"' _ {} \;"; allowed
  # {}/, {}// and {}/. are the match itself: rmdir and rm -d take the start as a bare {} does.
  decide "find $LANE -maxdepth 0 -exec rmdir {}/ \;"; denied "find -exec rmdir $LANE: that is the lane worktree itself"
  decide "find $LANE -maxdepth 0 -exec rm -d {}// \;"; denied "that is the lane worktree itself"
  decide "find $LANE -maxdepth 0 -exec rm --dir ./{}/. \;"; denied "that is the lane worktree itself"
  decide "find $LANE -exec rm --recursive {} +"; denied "find -exec rm $LANE: that is the lane worktree itself"
}

@test "find -exec: a symlink among the matches is judged as the path it is, through its target (#541)" {
  mkdir -p "$HOME/.ssh" "$LANE/d" "$LANE/src" "$LANE/many" "$T/bin"
  : >"$LANE/f"
  # hm, two levels down, stands in for a link to $HOME (the test's own temp $HOME).
  ln -s "$HOME" "$LANE/d/hm"
  decide "find . -name hm -exec rm -rf {}/.ssh \;"; denied "rm -r ./d/hm/.ssh: protected path"
  decide "find . -mindepth 1 -exec rm -rf {}/.ssh \;"; denied "protected path"
  decide "find $LANE -name hm -execdir rm -rf ./{}/.ssh \;"; denied "protected path"
  decide "find . -exec rm -rf {}/ \;"; denied "rm -r ./d/hm/: protected path"
  decide "find . -maxdepth 2 -exec rm -rf {}/x \;"; denied "rm -r ./d/hm/x: outside the lane worktree"
  decide "find . -name hm -exec mv {}/.ssh $LANE/src/ \;"; denied "mv source ./d/hm/.ssh: protected path"
  decide "find . -name hm -exec mv f {} \;"; denied "mv ./d/hm: writes outside the lane worktree"
  decide "find . -name hm -exec cp f {} \;"; denied "cp ./d/hm: writes outside the lane worktree"
  decide "find . -exec sh -c 'rm -rf \"\$1\"/.ssh' _ {} \;"; denied "rm -r ./d/hm/.ssh: protected path"
  # Under -L (or -follow) find walks into the link: any match may lie below its target.
  decide "find -L . -name id_rsa -exec rm {} \;"; denied "rm ./d/hm/MATCH: outside the lane worktree"
  decide "find . -follow -name id_rsa -delete"; denied "find -L -delete ./d/hm/*: protected path"
  decide "find -L . -exec sh -c 'rm \"\$1\"' _ {} \;"; denied "rm ./d/hm/MATCH: outside the lane worktree"
  # Pins: removing the link itself, the last of -L/-P, a scan bounded by -maxdepth/-mindepth, a
  # script that writes nothing, and the same commands once no link leads out.
  decide "find . -name hm -exec rm -f {} \;"; allowed
  decide "find -L -P . -name hm -exec rm {} \;"; allowed
  decide "find . -maxdepth 1 -exec rm -rf {}/.ssh \;"; allowed
  decide "find . -mindepth 3 -exec rm -rf {}/.ssh \;"; allowed
  decide "find . -exec sh -c 'grep x \"\$1\"' _ {} \;"; allowed
  # More links than the hook judges, a link it cannot spell, or a listing that fails: asked.
  for i in $(seq 17); do ln -s ../src "$LANE/many/l$i"; done
  decide "find many -exec rm -rf {}/x \;"; asked "more than 16 symlinks among the matches"
  decide "find many -exec sh -c 'rm -rf \"\$1\"/x' _ {} \;"; asked "more than 16 symlinks among the matches"
  decide "find -L many -name x -delete"; asked "find -L -delete: more than 16 symlinks"
  decide "find \$X -exec rm -rf {}/x \;" "$MAIN"; asked "cannot spell out the start \$X"
  rm -r "$LANE/many"
  ln -s ../src "$LANE/src/a b"
  decide "find src -exec rm -rf {}/x \;"; asked "cannot spell out the symlink src/a b plainly"
  rm "$LANE/src/a b"
  printf '#!/bin/sh\nexit 1\n' >"$T/bin/perl"
  chmod +x "$T/bin/perl"
  PATH="$T/bin:$PATH" decide "find src -exec rm -rf {}/x \;"; asked "could not list the symlinks below src in time"
  rm "$LANE/d/hm"
  ln -s ../src "$LANE/d/in"
  decide "find . -name hm -exec rm -rf {}/.ssh \;"; allowed
  decide "find $LANE -exec rm -rf {}/build \;"; allowed
  decide "find . -exec cp f {} \;"; allowed
}

@test "find -exec: a symlink start, a chain of links under -L, mv -t {} and an inner find are judged (#541)" {
  mkdir -p "$HOME/.ssh" "$LANE/src2" "$LANE/sub" "$LANE/d" "$T/scratch/tdir"
  : >"$LANE/f"
  # A start that is a symlink: find follows it under -H and -L, or spelled s2/ or s2/.
  ln -s src2 "$LANE/s2"
  ln -s "$HOME" "$LANE/src2/hm2"
  decide "find s2/ -name hm2 -exec rm -rf {}/.ssh \;"; denied "rm -r s2/hm2/.ssh: protected path"
  decide "find s2/. -name hm2 -exec rm -rf {}/.ssh \;"; denied "protected path"
  decide "find -H s2 -name hm2 -exec rm -rf {}/.ssh \;"; denied "rm -r s2/hm2/.ssh: protected path"
  decide "find -L s2 -name .ssh -exec rm -rf {} \;"; denied "rm -r s2/hm2/MATCH: outside the lane worktree"
  decide "find -H -P s2/ -exec mv f {} \;"; denied "mv s2/hm2: writes outside the lane worktree"
  # The start link itself is a match: {} is that link.
  ln -s "$HOME" "$LANE/hm"
  decide "find hm -exec mv f {} \;"; denied "mv hm: writes outside the lane worktree"
  rm "$LANE/hm"
  # Under -L find follows a chain: lane/sub/t -> a temp dir, whose hx -> $HOME.
  ln -s "$T/scratch/tdir" "$LANE/sub/t"
  ln -s "$HOME" "$T/scratch/tdir/hx"
  decide "find -L sub -name .ssh -exec rm -rf {} \;"; denied "rm -r sub/t/hx/MATCH: outside the lane worktree"
  decide "find -L sub -name .ssh -delete"; denied "find -L -delete sub/t/hx/*: protected path"
  decide "find -L sub -exec rm -rf {}/.ssh \;"; denied "rm -r sub/t/hx/.ssh: protected path"
  decide "find sub -follow -maxdepth 2 -exec rm -rf {}/.ssh \;"; denied "rm -r sub/t/hx/.ssh: protected path"
  # -maxdepth bounds the chain as find's depth does; a loop of links is asked.
  decide "find -L sub -maxdepth 1 -exec rm -rf {}/.ssh \;"; allowed
  rm "$T/scratch/tdir/hx"
  ln -s .. "$T/scratch/tdir/up"
  decide "find -L sub -exec rm -rf {}/x \;"; asked "more than 16 symlinks among the matches"
  rm "$T/scratch/tdir/up"
  # mv -t {} / --target-directory {} writes into each match, a symlink match included.
  ln -s "$HOME" "$LANE/d/hm"
  decide "find d -name hm -exec mv -t {} .bashrc \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv --target-directory {} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv --target-directory={} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec gmv -ft{} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec cp -t {} f \;"; denied "cp d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec install --target-directory {} f \;"; denied "install d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec ln -s -t {} f \;"; denied "outside the lane worktree"
  # A find inside sh -c deletes through the link too.
  decide "find d -name hm -exec sh -c 'find \"\$1\"/.ssh -delete' _ {} \;"; denied "find -delete d/hm/.ssh: protected path"
  decide "find d -name hm -exec sh -c 'find \"\$1\"/.ssh -exec rm {} +' _ {} \;"; denied "protected path"
  # The scan is listed once per find: a second -exec, or -delete after -L -exec, reuses it.
  decide "find d -exec cp f {}.bak \; -exec rm -rf {}/.ssh \;"; denied "rm -r d/hm/.ssh: protected path"
  decide "find -L d -name x -exec echo {} \; -exec rm {} \; -delete"; denied "d/hm"
  # Pins: a start link find does not follow (-P, no slash), links that stay in the lane, a read-only find.
  decide "find s2 -name hm2 -exec rm -rf {}/.ssh \;"; allowed
  decide "find d -name hm -exec sh -c 'find \"\$1\" -name x' _ {} \;"; allowed
  rm "$LANE/d/hm" "$LANE/src2/hm2"
  ln -s ../src2 "$LANE/d/in"
  decide "find d -name in -exec mv -t {} f \;"; allowed
  decide "find -L s2 sub -name x -exec rm -rf {} \;"; allowed
}

@test "find -exec: links shallower than -mindepth, find's own spelling of a link, -H -delete and mv -S (#541)" {
  mkdir -p "$HOME/.ssh" "$LANE/d" "$LANE/sub" "$LANE/ch1" "$LANE/ch2" "$LANE/rel/a/b" "$T/scratch/tdir"
  : >"$LANE/f"
  ln -s "$HOME" "$LANE/d/hm"
  # Under -L find walks through a link shallower than -mindepth: what lies below it is judged.
  ln -s "$T/scratch/tdir" "$LANE/sub/t"
  ln -s "$HOME" "$T/scratch/tdir/hx"
  decide "find -L sub -mindepth 3 -exec rm -rf {} \;"; denied "rm -r sub/t/hx/MATCH: outside the lane worktree"
  ln -s ../ch2 "$LANE/ch1/a"
  ln -s "$HOME" "$LANE/ch2/b"
  decide "find -L ch1 -mindepth 2 -maxdepth 2 -name b -exec rm -rf {}/.ssh \;"; denied "rm -r ch1/a/b/.ssh: protected path"
  ln -s ../../../d/hm "$LANE/rel/a/b/x"
  decide "find -L rel -mindepth 4 -name id -exec rm {} \;"; denied "rm rel/a/b/x/MATCH: outside the lane worktree"
  decide "find -L rel -mindepth 4 -name id -delete"; denied "find -L -delete rel/a/b/x/*: protected path"
  decide "find -P sub -mindepth 3 -exec rm -rf {} \;"; allowed
  # Each link is spelled as find yields it, so ./{} and "./\$1" read it from the cwd.
  decide "find d -name hm -exec rm -rf .//{}/.ssh \;"; denied "rm -r .//d/hm/.ssh: protected path"
  decide "find d -name hm -exec rm -rf ././{}/.ssh \;"; denied "rm -r ././d/hm/.ssh: protected path"
  decide "find d -name hm -exec sh -c 'rm -rf \"./\$1/.ssh\"' _ {} \;"; denied "rm -r ./d/hm/.ssh: protected path"
  decide "find d -name hm -exec sh -c 'rm -rf ./\"\$1\"/.ssh' _ {} \;"; denied "rm -r ./d/hm/.ssh: protected path"
  decide "find d -name hm -exec mv --target-directory=./{} f \;"; denied "mv ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv -t./{} f \;"; denied "mv ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv f --target-directory=./{} \;"; denied "mv ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec cp -t./{} f \;"; denied "cp ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec cp --target-directory=./{} f \;"; denied "cp ./d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec install -t./{} f \;"; denied "install ./d/hm: writes outside the lane worktree"
  # -delete from a start that is a symlink find follows (-H, s2/, s2/.) deletes in its target.
  ln -s d/hm "$LANE/hmstart"
  decide "find -H hmstart -name id -delete"; denied "find -H -delete hmstart/*: protected path"
  decide "find -H hmstart -delete"; denied "find -H -delete hmstart/*: protected path"
  decide "find -H d/hm -name id -delete"; denied "find -H -delete d/hm/*: protected path"
  decide "find hmstart/. -name id -delete"; denied "find -H -delete hmstart/*: protected path"
  decide "find d -name hm -exec sh -c 'find -H \"\$1\" -name id -delete' _ {} \;"; denied "find -H -delete d/hm/*: protected path"
  decide "find -L hmstart -mindepth 1 -delete"; denied "find -L -delete hmstart/*: protected path"
  decide "find hmstart -name id -delete"; allowed
  # A script that writes (a redirect, cp, touch) through the match runs the symlink pass too.
  decide "find d -name hm -exec sh -c 'echo x > \"\$1\"/.bashrc' _ {} \;"; denied "redirect d/hm/.bashrc: writes outside the lane worktree"
  decide "find d -name hm -exec sh -c 'cp f \"\$1\"/' _ {} \;"; denied "cp d/hm/: writes outside the lane worktree"
  decide "find d -name hm -exec sh -c 'touch \"\$1\"/x' _ {} \;"; denied "touch d/hm/x: writes outside the lane worktree"
  # mv's -S / --suffix value is skipped: the -t after it names the destination.
  decide "find d -name hm -exec mv --suffix -t -t {} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv -S -t -t {} f \;"; denied "mv d/hm: writes outside the lane worktree"
  decide "find d -name hm -exec mv -bS .b -t {} f \;"; denied "mv d/hm: writes outside the lane worktree"
  rm "$LANE/d/hm"
  ln -s ../sub "$LANE/d/in"
  decide "find d -name in -exec mv --suffix -t -t {} f \;"; allowed
}

@test "a glob that matches nothing, or is quoted, is judged as the literal path the shell passes (#542)" {
  mkdir -p "$HOME/.ssh" "$LANE/[h]x" "$LANE/src"
  ln -s "$HOME" "$LANE/[h]x/l"
  decide "rm -rf \"$LANE/[h]x/l/.ssh\""; denied "rm -r $LANE/[h]x/l/.ssh (as the literal path): protected path"
  decide "rm -rf $LANE/[h]x/l/.ssh"; denied "(as the literal path): protected path"
  decide "rm -rf '[h]x/l/x'"; denied "(as the literal path): outside the lane worktree"
  decide "rm -f [h]x/l/.ssh/id?rsa"; denied "outside the lane worktree"
  decide "rm -rf \"$LANE/[h]x/l/\""; denied "protected path"
  # Pins: an unmatched glob in the lane, and the link itself.
  decide "rm -rf $LANE/[q]z/x $LANE/src/*.o"; allowed
  decide "rm -rf \"$LANE/[h]x/l\""; allowed
}
