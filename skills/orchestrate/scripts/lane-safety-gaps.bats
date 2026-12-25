#!/usr/bin/env bats
# lane-safety-gaps.bats, part 1 of 8 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-gaps-common.bash.

load lane-safety-gaps-common

@test "\$HOME, \${HOME}, \$PWD and \${PWD} spellings expand before the deletion and write checks" {
  expect deny  'rm -rf $HOME' "$MAIN" "protected path $HOME"
  expect deny  'rm -rf ${HOME}' "$MAIN" "protected path $HOME"
  expect deny  'rm -rf ${HOME}/Library' "$MAIN" "protected path $HOME/Library"
  expect deny  'rm -rf $HOME/Library' "$MAIN" "protected path $HOME/Library"
  expect allow 'rm -rf ${HOME}/src/x' "$MAIN"
  expect deny  'rm -rf $PWD' "$HOME" "protected path $HOME"
  expect deny  'rm -rf ${PWD}' "$HOME" "protected path $HOME"
  expect deny  'rm -rf $PWD/Library' "$HOME" "protected path $HOME/Library"
  expect deny  'rm -rf ${PWD}/Library' "$HOME" "protected path $HOME/Library"
  # In a lane: $PWD is the lane itself; below it is fine; climbing out is not.
  expect deny  'rm -rf $PWD' "$LANE" "lane worktree itself"
  expect deny  'rm -rf ${PWD}' "$LANE" "lane worktree itself"
  expect allow 'rm -rf $PWD/build' "$LANE"
  expect allow 'rm -rf ${PWD}/build' "$LANE"
  expect deny  'rm -rf ${PWD}/../main/build' "$LANE" "outside the lane worktree"
  # Writes.
  expect deny  'echo x > $HOME/notes' "$LANE" "writes outside the lane worktree"
  expect deny  'echo x > ${HOME}/notes' "$LANE" "writes outside"
  expect allow 'echo x > $PWD/notes' "$LANE"
  expect allow 'echo x > ${PWD}/notes' "$LANE"
  expect deny  'echo x >> ${PWD}/../main/notes' "$LANE" "writes outside"
  done_
}

@test "\$TMPDIR spellings expand only when TMPDIR is set" {
  export TMPDIR="$T/scratch"
  expect allow 'rm -rf $TMPDIR/x' "$LANE"
  expect allow 'rm -rf ${TMPDIR}/x' "$LANE"
  expect deny  'rm -rf $TMPDIR' "$LANE" "outside the lane worktree"
  expect deny  'rm -rf ${TMPDIR}' "$LANE" "outside the lane worktree"
  expect allow 'echo x > $TMPDIR/out' "$LANE"
  expect allow 'echo x > ${TMPDIR}/out' "$LANE"
  # A TMPDIR pointing at a protected root is judged by where it points.
  TMPDIR=$HOME expect deny 'rm -rf $TMPDIR' "$MAIN" "protected path $HOME"
  TMPDIR=$HOME expect deny 'rm -rf ${TMPDIR}/Library' "$MAIN" "protected path $HOME/Library"
  # Unset: the hook cannot expand it, so a lane refuses it and a non-lane lets it through.
  unset TMPDIR
  expect deny  'rm -rf $TMPDIR/x' "$LANE" "path built from a variable"
  expect deny  'rm -rf ${TMPDIR}/x' "$LANE" "path built from a variable"
  expect allow 'rm -rf $TMPDIR/x' "$MAIN"
  done_
}

@test "dot, empty and doubled-slash path parts normalise away; empty targets are skipped" {
  expect deny  "rm -rf $HOME/./Library" "$MAIN" "protected path $HOME/Library"
  expect deny  "rm -rf $T//home//Library/" "$MAIN" "protected path $HOME/Library"
  expect deny  "rm -rf ./Library" "$HOME" "protected path $HOME/Library"
  expect deny  "rm -rf ." "$HOME" "protected path $HOME"
  expect deny  "rm -rf ." "$LANE" "lane worktree itself"
  expect deny  "rm -rf ./" "$LANE" "lane worktree itself"
  expect allow "rm -rf ./build/./out" "$LANE"
  expect allow 'rm -rf ""' "$LANE"
  expect allow "rm -rf ''" "$HOME"
  expect allow 'echo x > ""' "$LANE"
  # find with no start path deletes under "."; -name '*.o' keeps "." itself out (#566).
  expect deny  "find -delete" "$LANE" "lane worktree itself"
  expect allow "find -name '*.o' -delete" "$LANE"
  expect deny  "find -delete" "$HOME" "protected path $HOME"
  expect allow "find ./build -delete" "$LANE"
  done_
}

@test "commands behind assignments, wrappers and keywords are still judged" {
  expect_each_denied 'FOO=1' 'A=1 B_2=x' 'command' 'builtin' 'exec' 'nohup' 'time' 'noglob' '!' \
    'caffeinate' 'FOO=1 command' 'nohup time'
  expect deny  'FOO=1 rm -rf ~' "$MAIN" "protected path $HOME"
  expect deny  '{ rm -rf ~; }' "$MAIN" "protected path $HOME"
  expect deny  'if true; then rm -rf ~; fi' "$MAIN" "protected path $HOME"
  expect deny  'if false; then :; else rm -rf ~; fi' "$MAIN" "protected path $HOME"
  expect deny  'if false; then :; elif rm -rf ~; then :; fi' "$MAIN" "protected path $HOME"
  expect deny  'while rm -rf ~; do :; done' "$MAIN" "protected path $HOME"
  expect deny  'until false; do rm -rf ~; done' "$MAIN" "protected path $HOME"
  expect deny  'FOO=1 pkill java' "$MAIN" "pkill"
  expect deny  'FOO=1 tee ../main/x' "$LANE" "writes outside"
  # Not an assignment (bad name): it is the command word, and nothing destructive runs.
  expect allow 'a-b=1 rm -rf ~' "$MAIN"
  done_
}

@test "sudo/doas, env, nice, timeout, stdbuf, ionice, command, time, caffeinate, arch and sandbox-exec options are skipped to find the command (#566)" {
  expect_each_denied 'sudo' 'sudo -u root' 'sudo -g wheel' 'sudo -C 5' 'sudo -h host' 'sudo -p pw:' 'sudo -E -H' \
    'sudo -n -u root -g wheel' 'doas -u root' \
    'env' 'env FOO=1' 'env -i' 'env -u FOO' 'env -i -u FOO BAR=1' \
    'nice' 'nice -n 5' 'nice -5' 'nice -n 5 nohup' \
    'timeout 5' 'timeout -s KILL 5' 'timeout -k 1 5' 'timeout --preserve-status 5' 'timeout -s TERM -k 2 10' \
    'gtimeout 5' 'sudo -u root env -u X timeout -k 1 5 nice -n 2' \
    'stdbuf -o0' 'stdbuf -i 0 -e L' 'gstdbuf -oL' 'ionice -c 3 -n 7' 'ionice -c3 -t' \
    'command -p' 'time -p' 'caffeinate -i' 'caffeinate -w 1' 'caffeinate -t 5 -i' \
    'nice --adjustment=5' 'nice --adjustment 5' 'nice -n 5' 'nice -n5' \
    'timeout --signal KILL 5' 'timeout --signal=KILL 5' 'timeout -s KILL 5' 'timeout -k 3 5' 'timeout --kill-after 3 5' \
    'sudo --user x' 'sudo -u x' 'sudo --group g -u x' 'sudo -- ' 'env -i' 'env VAR=x' 'env -i VAR=x' 'env --unset X' \
    'busybox' 'toybox' 'arch -arm64' 'sandbox-exec -n no-network' 'chronic'
  expect deny  'sudo -u root rm -rf ~' "$MAIN" "protected path $HOME"
  expect deny  'sudo -u root killall Simulator' "$MAIN" "never quit Simulator.app"
  expect deny  'env -u X sed -i s/a/b/ ../main/f' "$LANE" "sed -i ../main/f"
  # A wrapper with nothing after it: nothing to judge.
  expect allow 'sudo -u root' "$MAIN"
  expect allow 'timeout 5' "$MAIN"
  done_
}

@test "wrapper option clusters, value options and a -- stop are skipped; an unknown option fails closed (#566 review 2)" {
  # A cluster ending in a value option takes the next word; value options of time, arch, stdbuf,
  # ionice, exec, sudo, sandbox-exec; long options given as two words; the -- stop.
  expect_each_denied 'sudo -Eu x' 'sudo -nu x' 'sudo -nEg wheel' 'time -o f' 'time -po f' 'time --output f' \
    'time -f %e' 'time --format %e' 'arch -arch arm64' 'arch -e A=b' 'arch -d A' 'arch -x86_64 -arch arm64' \
    'stdbuf --output L' 'stdbuf --input 0 --error L' 'stdbuf --output=L' 'ionice --class 3' 'ionice --classdata 7 -c 2' \
    'exec -a name' 'exec -c' 'exec -cl' 'exec -la name' 'nohup --' 'nice --' 'nice -n 5 --' 'timeout -- 5' \
    'caffeinate -i --' 'chronic -e --' 'command -p --' 'env -i --' 'env -- A=b' 'env --unset=X' \
    'sudo -D /tmp' 'sudo -R /' 'sudo -T 5' 'sudo -r role' 'sudo -t type' 'sudo -U u' 'sudo -h host' \
    'sudo --host h' 'sudo --prompt p' 'sudo --chdir /' 'sudo --chroot /' 'sudo --close-from 3' 'sudo --role r' \
    'sudo --type t' 'sudo --other-user u' 'sudo --command-timeout 5' 'sudo --preserve-env=PATH' 'sudo --login' \
    'sandbox-exec -f p.sb' 'sandbox-exec -p x' 'sandbox-exec -D K=V -f p.sb' 'doas -n -u root' 'doas -u root --'
  # An option the hook does not know: its value could be read as the command. Asked outside a lane,
  # denied in one, at the top level and after xargs.
  expect ask   'sudo -X x rm -rf ~/.ssh' "$MAIN" "sudo -X: an option the hook does not know"
  expect ask   'sudo -Ez x rm -rf ~/.ssh' "$MAIN" "sudo -Ez: an option the hook does not know"
  expect ask   'nice --frob 5 rm -rf ~/.ssh' "$MAIN" "nice --frob: an option the hook does not know"
  expect ask   'timeout --frob 5 rm -rf ~/.ssh' "$MAIN" "timeout --frob"
  expect ask   'nice --frob=5 rm -rf ~/.ssh' "$MAIN" "nice --frob=5: an option the hook does not know"
  expect ask   'time -Q x rm -rf ~/.ssh' "$MAIN" "time -Q"
  expect ask   'env -Z x rm -rf ~/.ssh' "$MAIN" "env -Z"
  expect ask   'ls | xargs -0 sudo -X x rm -rf' "$MAIN" "sudo -X"
  expect deny  'sudo -X x rm -rf build' "$LANE" "sudo -X: an option the hook does not know"
  expect deny  'ls | xargs -0 nice --frob 5 rm -rf' "$LANE" "nice --frob"
  # Decoded under xargs: the command is still xargs rm -r.
  expect deny  'ls | xargs -0 sudo -Eu x rm -rf' "$MAIN" "xargs rm -r"
  expect deny  'ls | xargs time -o f rm -rf' "$MAIN" "xargs rm -r"
  # env -S/--split-string runs a command line from a string, -C/--chdir in another directory: asked
  # outside a lane, denied in one.
  expect ask   "env -S 'rm -rf ~/.ssh'" "$MAIN" "env -S: the hook cannot judge the command env runs"
  expect ask   "env -S'rm -rf ~/.ssh'" "$MAIN" "env -Srm"
  expect ask   "env --split-string='rm -rf ~/.ssh'" "$MAIN" "env --split-string="
  expect ask   "env --split-string 'rm -rf ~/.ssh'" "$MAIN" "env --split-string"
  expect ask   'env -iS x' "$MAIN" "env -iS"
  expect ask   'env -C / rm -rf ~/.ssh' "$MAIN" "env -C"
  expect ask   'env --chdir / rm -rf x' "$MAIN" "env --chdir"
  expect deny  'env --chdir=.. rm -rf lane' "$LANE" "env --chdir=.."
  expect deny  "nice env -S 'rm -rf x'" "$LANE" "env -S"
  # Pins: known options and nothing destructive.
  expect allow 'nice -n 10 make' "$LANE"
  expect allow 'timeout 60 bats x.bats' "$LANE"
  expect allow 'sudo -Eu x ls ~' "$MAIN"
  expect allow 'time -o out/t.txt make' "$LANE"
  expect allow 'env -i PATH=/usr/bin make' "$LANE"
  done_
}

@test "xargs options with and without values still reveal kill and rm -r" {
  local p
  for p in 'xargs' 'xargs -0' 'xargs -I {}' 'xargs -n 1' 'xargs -P 4' 'xargs -L 1' 'xargs -d ,' \
    'xargs -E END' 'xargs -s 100' 'xargs -a list.txt' 'xargs -r -t -n 1 -P 2' 'gxargs -n 1'; do
    expect deny "cat l | $p rm -rf" "$MAIN" "xargs rm -r"
  done
  for p in 'xargs -0' 'xargs -I {}' 'xargs -d ,' 'xargs -r -t -n 1 -P 2'; do
    expect deny "cat l | $p kill -9" "$MAIN" "xargs kill"
  done
  expect allow 'cat l | xargs -n 1 echo' "$MAIN"
  # Without -r: the operands come from the input, which the hook cannot see (#389).
  expect ask   'cat l | xargs -I {} rm {}' "$MAIN" "xargs rm"
  done_
}

@test "eval and shell -c bodies are analysed; other shell forms are not" {
  expect deny  'eval rm -rf ~' "$MAIN" "protected path $HOME"
  expect deny  "eval 'rm -rf ~'" "$MAIN" "protected path $HOME"
  expect deny  'eval "cd ~ && rm -rf Library"' "$MAIN" "protected path"
  expect deny  "sh -c 'eval pkill node'" "$MAIN" "pkill"
  expect deny  "bash -xc 'rm -rf ~'" "$MAIN" "protected path $HOME"
  expect allow 'eval echo hi' "$MAIN"
  expect allow 'bash script.sh ~' "$MAIN"
  expect allow 'bash --norc -x run.sh' "$MAIN"
  done_
}

@test "arms that end without a verdict: cd, non-recursive rm, find without -delete, harmless tools" {
  # cd - leaves the cwd unknown (#383): a relative deletion after it is denied, an absolute one judged.
  expect deny  'cd - && rm -rf build' "$LANE" 'unknown after `cd -`'
  expect allow "cd - && rm -rf $LANE/build" "$LANE"
  expect allow 'cd && rm -rf src/x' "$MAIN"
  expect deny  'cd && rm -rf Library' "$MAIN" "protected path $HOME/Library"
  expect allow 'rm -f ~/x' "$MAIN"
  # A non-recursive rm is judged too (#384): a protected root itself is refused.
  expect deny  'rm ~' "$MAIN" "protected path $HOME"
  expect allow 'find ~ -name x -print' "$MAIN"
  expect allow 'find ~ -exec ls {} ;' "$MAIN"
  expect deny  'find ~/Library -exec /bin/rm {} ;' "$MAIN" "protected path"
  expect allow "osascript -e 'tell app \"Finder\" to quit'" "$MAIN"
  expect allow 'osascript -e simulator' "$MAIN"
  expect allow 'xcrun simctl list' "$MAIN"
  expect allow 'xcrun xcodebuild -version' "$MAIN"
  expect allow 'simctl shutdown ABC-123' "$MAIN"
  expect deny  'simctl erase all' "$MAIN" "simctl erase all"
  expect allow 'adb devices' "$MAIN"
  expect allow 'adb -s emulator-5554 emu kill' "$MAIN"
  ANDROID_SERIAL=emulator-5554 expect allow 'adb emu kill' "$MAIN"
  expect allow 'avdmanager list avd' "$MAIN"
  done_
}

@test "touch, truncate and sed -i targets are write-checked in a lane" {
  expect deny  'touch ../main/f' "$LANE" "touch ../main/f"
  expect deny  'touch -c $HOME/f' "$LANE" "writes outside"
  expect allow 'touch -c ./f other' "$LANE"
  expect deny  'truncate -s 0 ../main/log' "$LANE" "truncate"
  expect allow 'truncate -s 0 log' "$LANE"
  expect allow 'touch ../main/f' "$MAIN"
  expect deny  'sed -i -e s/a/b/ -E ../main/f' "$LANE" "sed -i ../main/f"
  expect deny  'sed -i.bak --expression s/a/b/ ../main/f' "$LANE" "sed -i ../main/f"
  expect deny  'gsed -i -f script.sed ../main/f' "$LANE" "gsed -i ../main/f"
  expect deny  'sed -ni s/a/b/ ../main/f' "$LANE" "sed -i ../main/f"
  expect deny  'perl -pi -e s/a/b/ ../main/f' "$LANE" "perl -i ../main/f"
  expect allow 'sed -i s/a/b/ local.txt' "$LANE"
  expect allow 'sed -n p ../main/f' "$LANE"
  expect allow 'perl -ne print ../main/f' "$LANE"
  done_
}

@test "the stdin contract: no arguments, non-Bash tools, empty commands, unreadable payloads" {
  run "$SCRIPTS/lane-safety.sh" extra <<<"$(payload 'rm -rf ~' "$MAIN")"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no arguments"* ]]
  [[ "$output" == *"Usage: lane-safety.sh"* ]]
  [[ "$output" != *permissionDecision* ]]
  # With no argument (or an empty one) the payload is read from stdin.
  run "$SCRIPTS/lane-safety.sh" <<<"$(payload 'rm -rf ~' "$MAIN")"
  [ "$status" -eq 0 ]; [[ "$output" == *'"permissionDecision":"deny"'* ]]
  run "$SCRIPTS/lane-safety.sh" "" <<<"$(payload 'rm -rf ~' "$MAIN")"
  [ "$status" -eq 0 ]; [[ "$output" == *'"permissionDecision":"deny"'* ]]
  run "$SCRIPTS/lane-safety.sh" <<<'{"tool_name":"Read","tool_input":{"command":"rm -rf ~"}}'
  [ "$status" -eq 0 ]; [ -z "$output" ]
  run "$SCRIPTS/lane-safety.sh" <<<'{"tool_name":"Bash","tool_input":{"command":""}}'
  [ "$status" -eq 0 ]; [ -z "$output" ]
  run "$SCRIPTS/lane-safety.sh" <<<'{"tool_name":"Bash","tool_input":{}}'
  [ "$status" -eq 0 ]; [ -z "$output" ]
  run "$SCRIPTS/lane-safety.sh" <<<'not json {'
  [ "$status" -eq 1 ]; [[ "$output" == *"unreadable payload"* ]]
  # A payload followed by anything else, or with a tool_input that is no object, is unreadable too.
  for p in '{"tool_name":"Bash","tool_input":{"command":"ls"}} x{' '{"tool_name":"Bash","tool_input":{"command":"ls"}}{"tool_name":"Bash"}' '{"tool_name":"Bash","tool_input":"ls"}'; do
    run "$SCRIPTS/lane-safety.sh" <<<"$p"
    [ "$status" -eq 1 ]; [[ "$output" == *"unreadable payload"* ]]
  done
  # A NUL in the command is dropped, and what follows it is still judged.
  run "$SCRIPTS/lane-safety.sh" <<<'{"tool_name":"Bash","tool_input":{"command":"ls\u0000; rm -rf ~\n"}}'
  [ "$status" -eq 0 ]; [[ "$output" == *'"deny"'* ]]
  run "$SCRIPTS/lane-safety.sh" </dev/null
  [ "$status" -eq 0 ]; [ -z "$output" ]
  # No cwd in the payload: the hook's own working directory is the base.
  cd "$HOME"
  run "$SCRIPTS/lane-safety.sh" <<<'{"tool_name":"Bash","tool_input":{"command":"rm -rf Library"}}'
  [ "$status" -eq 0 ]; [[ "$output" == *"protected path $HOME/Library"* ]]
  WAAAGH_LANE_SAFETY=off run "$SCRIPTS/lane-safety.sh" <<<"$(payload 'rm -rf ~' "$MAIN")"
  [ "$status" -eq 0 ]; [ -z "$output" ]
}

@test "rm without -r and unlink: protected roots, forbidden roots and the lane bounds (#384)" {
  mkdir -p "$HOME/.ssh" "$LANE/src"
  printf 'k\n' >"$HOME/.ssh/id"
  printf 'b\n' >"$HOME/.bashrc"
  touch "$LANE/a.log" "$LANE/b.log"
  ln -s "$HOME" "$LANE/hm"
  # A protected root itself is refused everywhere; a file below one is judged as a write.
  expect deny  'rm -f ~/.ssh' "$MAIN" "rm ~/.ssh: protected path $HOME/.ssh"
  expect deny  'rm /' "$MAIN" "protected path /"
  expect allow 'rm -f ~/.ssh/known_hosts' "$MAIN"
  expect deny  'rm -f ~/.ssh/known_hosts' "$LANE" "outside the lane worktree"
  expect deny  "rm -f $HOME/.bashrc" "$LANE" "rm $HOME/.bashrc: outside the lane worktree"
  expect deny  "unlink $HOME/.bashrc" "$LANE" "unlink $HOME/.bashrc: outside the lane worktree"
  expect deny  "rm -f ../main/x" "$LANE" "outside the lane worktree"
  # Through a lane link: judged by the entry rm removes.
  expect deny  "rm -f $LANE/hm/.ssh/id" "$LANE" "(through a symlink: "
  expect deny  "rm hm/.bashrc" "$LANE" "(through a symlink: "
  expect deny  "unlink $LANE/hm/.bashrc" "$LANE" "(through a symlink: "
  # In the lane, temp dirs, the link itself, a variable: allowed, no prompt.
  expect allow 'rm -f a.log' "$LANE"
  expect allow 'rm a.log b.log' "$LANE"
  expect allow 'rm -f src/x' "$LANE"
  expect allow "rm -f $T/scratch/x" "$LANE"
  expect allow 'rm -f hm' "$LANE"
  expect allow 'unlink hm' "$LANE"
  expect allow 'rm -f "$X"' "$LANE"
  expect allow "rm -f $HOME/.bashrc" "$MAIN"
  # The owner's own worktree session asks instead of denying.
  unregister_lane
  expect ask   "rm -f $HOME/.bashrc" "$LANE" "no registered lane"
  done_
}

@test "a write through a link in the lane is judged by its real target, /dev and temp dirs aside (#384)" {
  mkdir -p "$T/scratch/b" "$LANE/build"
  ln -s "$HOME" "$LANE/hm"
  ln -s / "$LANE/root"
  ln -s "$T/scratch" "$LANE/tmpl"
  ln -s /dev/null "$LANE/devnull"
  ln -s "$T/scratch/b" "$LANE/build/out"
  expect deny  "echo x > $LANE/hm/.bashrc" "$LANE" "writes outside the lane worktree"
  expect deny  'echo x > hm/.bashrc' "$LANE" "(through a symlink: "
  expect deny  'echo x >> root/etc/hosts' "$LANE" "(through a symlink: "
  expect deny  'touch hm/f' "$LANE" "touch hm/f"
  expect deny  'cp x hm/' "$LANE" "cp hm/"
  expect deny  'printf x | tee hm/.zshrc' "$LANE" "tee hm/.zshrc"
  expect allow 'echo x > devnull' "$LANE"
  expect allow 'echo x > /dev/null; echo y > /dev/fd/2; echo z > /dev/stderr' "$LANE"
  expect allow 'echo x > tmpl/f' "$LANE"
  expect allow 'echo x > build/out/f' "$LANE"
  expect allow 'echo x > build/f' "$LANE"
  unregister_lane
  expect ask   'echo x > hm/.bashrc' "$LANE" "(through a symlink: "
  done_
}

@test "a glob in any path part is expanded and every match judged (#384)" {
  mkdir -p "$HOME/.ssh" "$LANE/build/o" "$LANE/many"
  printf 'b\n' >"$HOME/.bashrc"
  touch "$LANE/a.log" "$LANE/b.log" "$LANE/build/o/x"
  ln -s "$HOME" "$LANE/hm"
  expect deny  "rm -rf $LANE/*/.ssh" "$LANE" "(glob match $LANE/hm/.ssh): protected path"
  expect deny  "rm -rf $LANE/h?/.ssh" "$LANE" "protected path"
  expect deny  'rm -rf h?/' "$LANE" "protected path"
  expect deny  "rm -f $LANE/h*/.bashrc" "$LANE" "(through a symlink: "
  expect deny  'echo x > h[m]/.bashrc' "$LANE" "(glob match hm/.bashrc)"
  # Globs inside the lane, and a glob that matches nothing.
  expect allow 'rm -rf build/*' "$LANE"
  expect allow 'rm -f *.log' "$LANE"
  expect allow "rm -rf $LANE/build/*/x" "$LANE"
  expect allow 'rm -rf nomatch*/x' "$LANE"
  expect allow 'echo x > b*/o/x' "$LANE"
  # More matches than the hook judges: name them.
  local i
  for ((i = 1; i <= 101; i++)); do mkdir -p "$LANE/many/d$i"; touch "$LANE/many/d$i/x"; done
  expect deny  'rm -rf many/*/x' "$LANE" "glob matches too many paths"
  expect allow 'rm -rf many/*' "$LANE"
  expect ask   "rm -rf $LANE/many/*/x" "$MAIN" "glob matches too many paths"
  unregister_lane
  expect ask   'rm -rf many/*/x' "$LANE" "glob matches too many paths"
  done_
}

@test "a deep glob is refused before it is expanded: a timed-out hook does not block (#387)" {
  printf 'b\n' >"$HOME/.bashrc"
  # r -> /: without the bound, the glob below walks the whole disk past the hook's 10 s timeout.
  ln -s / "$LANE/r"
  # One 7-level glob decides in under 2 s (it is refused unexpanded; expanded, it took minutes).
  local s=$SECONDS
  expect deny  'echo x > */*/*/*/*/*/*/x; rm -f ~/.bashrc' "$LANE" "glob too deep to check (7 globbed path parts"
  ((SECONDS - s < 2)) || FAILS="$FAILS
[7-level glob] took $((SECONDS - s)) s"
  expect deny  'echo x > /System/*/*/*/*/*/*/*/x; rm -f ~/.bashrc' "$LANE" "rm ~/.bashrc: outside the lane worktree"
  expect deny  'rm -rf r/*/*/*/x' "$LANE" "protected path"
  expect deny  'rm -rf */*/*/x' "$LANE" "glob too deep to check"
  expect deny  'ln -s */*/*/x l' "$LANE" "glob too deep to check"
  # Outside a lane: asked, unexpanded.
  expect ask   "rm -f $LANE/*/*/*/*/*/*/*/x" "$MAIN" "glob too deep to check"
  expect allow "echo x > $LANE/*/*/*/*/*/*/*/x" "$MAIN"
  # Two globbed parts are still expanded and judged.
  mkdir -p "$LANE/build/o"
  expect allow 'rm -rf build/*/*' "$LANE"
  expect deny  'rm -f r/*/.bashrc' "$LANE" "outside the lane worktree"
  done_
}

@test "brace expansion, a glob in cd, zsh glob syntax and ln -tDIR are judged as the shell runs them (#387)" {
  mkdir -p "$HOME/.ssh" "$LANE/src" "$LANE/srcx/sub" "$LANE/out"
  printf 'b\n' >"$HOME/.bashrc"
  ln -s "$HOME" "$LANE/hm"
  # Brace expansion: every word judged, the protected root through the link included.
  expect deny  'rm -f {hm,zz}/.bashrc' "$LANE" "rm hm/.bashrc: outside the lane worktree"
  expect deny  'rm -rf {hm,zz}/.ssh' "$LANE" "rm -r hm/.ssh: protected path"
  expect deny  'echo x > {zz,hm}/.bashrc' "$LANE" "(through a symlink: "
  expect deny  'touch a{1..3} {..,zz}/x' "$LANE" "touch ../x: writes outside"
  expect deny  'rm -rf {~,zz}' "$MAIN" "rm -r ~: protected path $HOME"
  expect deny  'rm -rf {/,zz}' "$MAIN" "rm -r /: protected path /"
  expect deny  'rm -rf x{a,{b,/../..}}' "$MAIN" "protected path"
  expect deny  'touch {1..1000000}' "$LANE" "brace expansion makes too many paths"
  expect deny  'rm -f $X/{a,b}' "$LANE" "brace expansion around a variable"
  expect allow 'rm -rf $HOME/{a,b}/x' "$MAIN"
  expect allow 'cp src/{a,b}.txt out/' "$LANE"
  expect allow 'touch out/{a,b}.txt out/f{01..03} out/{x}' "$LANE"
  expect allow 'rm -f out/{a,b}.txt' "$LANE"
  # A glob in a cd target: one match is that directory, none or several lose the cwd.
  expect deny  'cd h* && rm -f .bashrc' "$LANE" "rm .bashrc: outside the lane worktree"
  expect deny  'cd h? && echo x > .bashrc' "$LANE" "redirect .bashrc: writes outside"
  expect deny  'cd {hm,zz} && rm -f .bashrc' "$LANE" "working directory is unknown"
  expect deny  'cd s* && rm -f x' "$LANE" "working directory is unknown after \`cd s*\`"
  expect deny  'cd nomatch* && rm -f x' "$LANE" "working directory is unknown"
  expect allow 'cd srcx* && make' "$LANE"
  expect allow 'cd srcx* && rm -f sub/x' "$LANE"
  # zsh glob syntax: refused unexpanded.
  expect deny  'rm -f h(m|x)/.bashrc' "$LANE" "zsh glob syntax"
  expect deny  'rm -f (hm)/.bashrc' "$LANE" "zsh glob syntax"
  expect deny  'echo x > h^x/.bashrc' "$LANE" "zsh glob syntax"
  expect deny  'rm -f h*~x/.bashrc' "$LANE" "zsh glob syntax"
  expect deny  'rm -f **/.bashrc' "$LANE" "zsh glob syntax"
  expect deny  'cd (hm) && rm -f .bashrc' "$LANE" "zsh glob syntax"
  expect ask   'rm -rf (hm)' "$MAIN" "zsh glob syntax"
  # Ordinary words stay as they were.
  expect allow 'git log HEAD^' "$LANE"
  expect allow 'echo x > out.txt' "$LANE"
  expect allow 'rm -f *.log *~' "$LANE"
  expect allow 'f() { echo x; }; arr=(a b); (cd src && make)' "$LANE"
  expect allow 'diff <(ls src) <(ls out)' "$LANE"
  expect deny  'diff <(rm -rf ~) x' "$LANE" "protected path"
  # ln with the target directory attached to -t.
  expect deny  "ln -t$HOME src/x" "$LANE" "ln $HOME/x: writes outside"
  expect deny  "ln -sfTt$HOME src/x" "$LANE" "writes outside"
  expect deny  "ln -st $HOME src/x" "$LANE" "writes outside"
  expect allow 'ln -sfTtout ../src/x' "$LANE"
  unregister_lane
  expect ask   'rm -f {hm,zz}/.bashrc' "$LANE" "no registered lane"
  expect ask   'rm -f (hm)/.bashrc' "$LANE" "no registered lane"
  done_
}

@test "a command built to outrun the hook's timeout is decided in time, fail-closed (#387 review, #388)" {
  mkdir -p "$LANE/out"
  local p1 p2 p3 i s
  p1="touch out/$(printf '{{{%.0s' $(seq 1800)); rm -rf ~"
  p2="$(for ((i = 0; i < 45; i++)); do printf 'out/{A..z}{A..z} '; done); rm -rf ~"
  p3="touch $(for ((i = 0; i < 60; i++)); do printf '{01..99}{01..99}'; done)"
  s=$SECONDS
  expect deny  "$p1" "$LANE" "word too long to check"
  expect deny  "$p2" "$LANE" "rm -r ~: protected path"
  expect deny  "$p3" "$LANE" "too many braces to check"
  expect ask   "rm -rf out/$(printf '{a}%.0s' $(seq 100))" "$MAIN" "too many braces to check"
  expect deny  "touch out/$(printf 'a%.0s' $(seq 4100))" "$LANE" "word too long to check"
  ((SECONDS - s < 8)) || FAILS="$FAILS
[timeout payloads] took $((SECONDS - s)) s"
  # A deep nest under the bounds is paired in one pass; brace words are still judged.
  expect allow "touch out/x$(printf '{%.0s' $(seq 60))a$(printf '}%.0s' $(seq 60))" "$LANE"
  expect allow 'touch out/{a,{b,c{1..3}}}' "$LANE"
  expect deny  'touch out/{a,{b,../../../c{1..3}}}' "$LANE" "writes outside"
  done_
}

@test "the deadline watchdog prints one fail-closed decision when the checks stall (#388)" {
  local out s
  export WAAAGH_LANE_SAFETY_TEST_STALL=4 WAAAGH_LANE_SAFETY_DEADLINE=1
  s=$SECONDS
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload 'ls' "$LANE")")
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ]
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = deny ]
  [[ "$out" == *"the check took too long; split the command or name the paths"* ]]
  ((SECONDS - s < 3))
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload 'ls' "$MAIN")")
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = ask ]
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(jq -cn --arg d "$MAIN" '{tool_name: "Bash", tool_input: {command: "ls"}, cwd: $d, agent_id: "a1"}')")
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$out")" = deny ]
  # Undelayed, the checks decide as before and the watchdog prints nothing.
  unset WAAAGH_LANE_SAFETY_TEST_STALL
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload 'ls' "$LANE")")
  [ -z "$out" ]
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload 'rm -rf ~' "$LANE")")
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ]
  [[ "$out" == *"protected path"* ]]
}
