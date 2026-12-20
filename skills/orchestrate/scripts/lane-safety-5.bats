#!/usr/bin/env bats
# lane-safety.bats, part 5 of 5 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-common.bash.

load lane-safety-common

@test "rsync --remove-source-files judges its sources as mv does (#467)" {
  local src want
  mkdir -p "$HOME/.ssh" "$HOME/.gradle" "$T/plain/d"
  : >"$HOME/.gradle/gradle.properties"; : >"$T/plain/f"
  # Parity with mv, source by source, from the main checkout and a known lane.
  for cwd in "$MAIN" "$LANE"; do
    for src in "$HOME/.ssh" "$HOME/.gradle" "$HOME/.gradle/gradle.properties" "$T/plain/d" "$T/plain/f" \
      "$LANE/x" "$T/scratch/y"; do
      decide "mv $src $T/scratch/x" "$cwd"; want=$(verdict)
      decide "rsync -a --remove-source-files $src $T/scratch/x" "$cwd"
      [ "$(verdict)" = "$want" ] || { echo "$cwd: rsync $src is '$(verdict)', mv is '$want'"; return 1; }
    done
  done
  decide "rsync -a --remove-source-files $HOME/.gradle /tmp/x" "$MAIN"; denied "rsync --remove-source-files source $HOME/.gradle: protected path"
  decide "rsync -av --remove-source-files $T/plain/d/ $LANE/x"; denied "rsync --remove-source-files source $T/plain/d/: outside the lane worktree"
  # Pins: without the flag only the destination is judged; a remote source is not this machine's.
  decide "rsync -a $HOME/.gradle /tmp/x" "$MAIN"; allowed
  decide "rsync -a $T/plain/d $LANE/x"; allowed
  decide "rsync -a --remove-source-files host:$HOME/.ssh $LANE/x"; allowed
  decide "rsync -a --remove-source-files $LANE/out/ $T/scratch/x"; allowed
}

@test "protected and forbidden roots fold case on a case-insensitive filesystem; lane bounds do not (#467)" {
  mkdir -p "$HOME/.gradle" "$HOME/.ssh" "$T/forb/src"
  printf '%s\n' "$T/forb" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  local UP_LANE UP_FORB
  UP_LANE="${LANE%/*}/LANE" UP_FORB="${T}/FORB"
  export WAAAGH_LANE_CASEFOLD=yes
  decide "rm -r $HOME/.GRADLE" "$MAIN"; denied "protected path $HOME/.gradle"
  decide "mv $HOME/.SSH /tmp/x" "$MAIN"; denied "protected path $HOME/.ssh"
  decide "rm $HOME/.Ssh" "$MAIN"; denied "protected path $HOME/.ssh"
  decide "find $HOME/.Gradle -name x -delete" "$MAIN"; denied "protected path $HOME/.gradle"
  decide_as agent-1 "echo x > $UP_FORB/src/f"; denied "orchestrator's checkout $T/forb"
  decide_as agent-1 "rm -rf $UP_FORB/src"; denied "orchestrator's checkout $T/forb"
  # The lane's own bounds stay exact: another case of its name is no lane path.
  decide "echo x > $UP_LANE/x"; denied "writes outside the lane worktree"
  decide "rm -rf $UP_LANE/build"; denied "outside the lane worktree"
  # Correctly-cased and unrelated paths are unaffected.
  decide "rm -rf $HOME/.gradle/caches/x/y" "$MAIN"; denied "protected path"
  decide "rm -rf $HOME/.GRADLEX/y" "$MAIN"; allowed
  decide "rm -f $HOME/.SSH/known_hosts.old" "$MAIN"; allowed
  decide "echo x > $LANE/x"; allowed
  # Off: the other case is another path, as before.
  export WAAAGH_LANE_CASEFOLD=no
  decide "rm -r $HOME/.GRADLE" "$MAIN"; allowed
  decide "mv $HOME/.SSH /tmp/x" "$MAIN"; allowed
  decide_as agent-1 "echo x > $UP_FORB/src/f"; denied "writes outside the lane worktree"
  decide "rm -r $HOME/.gradle" "$MAIN"; denied "protected path $HOME/.gradle"
}

@test "lanes.tsv rows: lane-claim's own rows, live statuses, CRLF, relative, ~, nested and top-level files" {
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner" W="echo x > $HOME/.claude/notes.md" L="$ORCHESTRATE_STATE_DIR/o__r/lanes.tsv"
  rm -f "$L"
  # Relative rows resolve against the main checkout, where lane-claim.sh add runs.
  printf '.claude/x\tb\t1\tf\ta\tactive\n' >"$L"; decide "$W" "$OWN"; asked "no registered lane"
  printf '%s\tb\t1\tf\ta\tactive\n' "../owner" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  # Any status lane-claim.sh still counts live is a known lane; only the ended ones are not.
  for st in pr-open running active; do
    printf '%s\tb\t1\tf\ta\t%s\n' "$OWN" "$st" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  done
  for st in done merged closed abandoned; do
    printf '%s\tb\t1\tf\ta\t%s\n' "$OWN" "$st" >"$L"; decide "$W" "$OWN"; asked "no registered lane"
  done
  # Hand-edited rows: CRLF, trailing blanks, a trailing slash, a comment line.
  printf '# lanes\n%s\tb\t1\tf\ta\tactive\r\n' "$OWN" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  printf '%s/\tb\t1\tf\ta\tactive  \n' "$OWN" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  printf '# %s\tb\t1\tf\ta\tactive\n' "$OWN" >"$L"; decide "$W" "$OWN"; asked "no registered lane"
  # A ~ row, and a row for the worktree's parent or a directory inside it, err toward deny.
  mkdir -p "$HOME/wt"; git -C "$MAIN" worktree add -q "$HOME/wt/h" -b h
  printf '~/wt/h\tb\t1\tf\ta\tactive\n' >"$L"; decide "$W" "$HOME/wt/h"; denied "writes outside"
  printf '%s/sub\tb\t1\tf\ta\tactive\n' "$OWN" >"$L"; decide "$W" "$OWN"; denied "writes outside"
  # The state root's own lanes.tsv counts too.
  rm -f "$L"; printf '%s\tb\t1\tf\ta\tactive\n' "$OWN" >"$ORCHESTRATE_STATE_DIR/lanes.tsv"
  decide "$W" "$OWN"; denied "writes outside"
}

@test "the owner's worktree session: deleting its own worktree and globs ask; forbidden roots stay denied" {
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner"
  decide "rm -rf $OWN" "$OWN"; asked "that is the lane worktree itself"
  decide "rm -rf $HOME/.claude/old*" "$OWN"; asked "outside the lane worktree"
  printf '%s\n' "$MAIN" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  decide "echo x > $MAIN/README.md" "$OWN"; denied "orchestrator's checkout"
  decide "rm -rf $MAIN/src" "$OWN"; denied "orchestrator's checkout"
}

@test "destructive commands that are backgrounded or silenced are flagged for review" {
  decide "rm -rf build >/dev/null 2>&1"; asked "silenced destructive command"
  decide "rm -rf build &"; asked "backgrounded destructive command"
  decide 'kill $P 2>/dev/null'; asked "silenced"
  decide "rm -rf build"; allowed
  decide "ls >/dev/null 2>&1 &"; allowed
}

@test "a silenced kill from a pidfile the hook has read is not asked; a missing or malformed one is" {
  mkdir -p "$LANE/scratch/sub"
  echo 4242 >"$LANE/scratch/logpid.txt"; printf '11\n22\n' >"$LANE/scratch/two.pid"
  echo "pid 4242" >"$LANE/scratch/bad.pid"; : >"$LANE/scratch/empty.pid"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null'; allowed
  decide 'kill -9 "$(<scratch/two.pid)" 2>/dev/null; ls'; allowed
  decide 'kill -s TERM `cat scratch/logpid.txt` $(cat scratch/two.pid) 2>/dev/null'; allowed
  decide 'kill $(cat scratch/logpid.txt 2>/dev/null) 2>/dev/null'; allowed
  decide "cd $LANE/scratch; kill \$(cat logpid.txt) 2>/dev/null; P=x; find . -name '*.log' | head"; allowed
  # The incident shape (2026-11-19): cd to the lane, kill the recorded log PID, then only reads.
  # The pipe is in the command the hook judges, not in this test's own shell; $rd keeps the early-exit
  # lint (#140), which reads this file since the suite was split, from taking it for one.
  rd="head -30"
  decide "cd $LANE; kill \$(cat scratch/logpid.txt) 2>/dev/null; ls scratch 2>/dev/null | $rd" "$MAIN"; allowed
  # A mistyped or missing pidfile is caught before the command runs, with the path it resolved to.
  decide 'kill $(cat scratch/logpdi.txt) 2>/dev/null'; asked "pidfile scratch/logpdi.txt not found ($LANE/scratch/logpdi.txt)"
  decide 'cd scratch/sub; kill $(cat logpid.txt) 2>/dev/null'; asked "not found ($LANE/scratch/sub/logpid.txt)"
  decide 'kill $(cat scratch/logpid.txt) $(cat scratch/nope.pid) 2>/dev/null'; asked "pidfile scratch/nope.pid not found"
  decide 'kill $(cat scratch/bad.pid) 2>/dev/null'; asked "does not hold only PIDs above 1"
  decide 'kill $(cat scratch/empty.pid) 2>/dev/null'; asked "does not hold only PIDs above 1"
  decide 'kill $(cat "$PIDFILE") 2>/dev/null'; asked "so a failure shows"
  # Anything the hook cannot verify keeps the plain ask.
  decide 'kill $(cat scratch/logpid.txt) >/dev/null 2>&1'; asked "silenced destructive command"
  decide 'kill $(cat scratch/logpid.txt) &>/dev/null'; asked "silenced destructive command"
  decide 'kill 4242 $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'kill $PID 2>/dev/null'; asked "so a failure shows"
  decide 'kill $(cat scratch/logpid.txt; echo 1) 2>/dev/null'; asked "so a failure shows"
  decide 'kill $(head -1 scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'kill $(cat scratch/logpid.txt scratch/two.pid) 2>/dev/null'; asked "so a failure shows"
  decide 'kill -s $(echo TERM) $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null &'; asked "backgrounded destructive command"
  # The file the hook read must be the file the shell reads: nothing before the kill may write
  # it or move the cwd, and no wrapper may run the kill somewhere the hook did not follow.
  decide 'echo -1 > scratch/logpid.txt; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'ln -sf ../x scratch/logpid.txt; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'true; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'cd "$OTHER"; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'cd scratch >/dev/null; kill $(cat logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'pushd scratch; kill $(cat logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'cd $(echo scratch); kill $(cat logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'sudo kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'timeout 5 kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'X=1 kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide "bash -c 'kill \$(cat scratch/logpid.txt) 2>/dev/null'"; asked "so a failure shows"
  decide "eval 'kill \$(cat scratch/logpid.txt) 2>/dev/null'"; asked "so a failure shows"
  decide 'echo $(kill $(cat scratch/logpid.txt) 2>/dev/null)'; asked "so a failure shows"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null >&2'; asked "so a failure shows"
  decide 'kill $(cat scratch/logpid.txt) 2>|/dev/null'; asked "so a failure shows"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null | true'; asked "so a failure shows"
  decide 'kill -- -$(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  # PIDs 0 (the caller's process group), 1 (init) and -1 never pass as a pidfile's content.
  for v in 0 1 -1 "4242 0" 00; do
    echo "$v" >"$LANE/scratch/v.pid"
    decide 'kill $(cat scratch/v.pid) 2>/dev/null'; asked "does not hold only PIDs above 1"
  done
  # Still quiet: several quiet kills in a row, || true, -n, a pidfile with no trailing newline.
  printf 4242 >"$LANE/scratch/nonl.pid"
  decide 'kill $(cat scratch/logpid.txt) 2>/dev/null; kill -n 9 $(cat scratch/nonl.pid) 2>/dev/null || true'; allowed
  decide "cd $LANE && cd scratch
kill \$(cat two.pid) 2>/dev/null"; allowed
  decide 'rm -rf $(cat scratch/logpid.txt) 2>/dev/null'; denied
  decide 'kill $(pgrep -f xcodebuild) 2>/dev/null'; denied "kill fed by a process search"
  decide 'cat scratch/logpid.txt | xargs kill 2>/dev/null'; denied "xargs kill"
}

@test "read-only commands may precede a quiet kill; a conditional, piped or subshell cd may not" {
  mkdir -p "$LANE/scratch" "$T/other/scratch"
  echo 4242 >"$LANE/scratch/logpid.txt"; echo 1 >"$T/other/scratch/logpid.txt"
  # The incident shape (2026-11-19): read a log, then stop the recorded log PID.
  rd="head -10"
  decide "cd $LANE; grep -n -i 'failed\\|error' scratch/run.log | $rd | cut -c1-400; kill \"\$(cat scratch/logpid.txt)\" 2>/dev/null" "$MAIN"; allowed
  decide 'tail -5 scratch/run.log 2>&1; ls scratch 2>/dev/null; sleep 2 && kill $(cat scratch/logpid.txt) 2>/dev/null'; allowed
  decide 'echo stopping; kill $(cat scratch/logpdi.txt) 2>/dev/null'; asked "pidfile scratch/logpdi.txt not found"
  # Anything that can write the pidfile, or that the hook cannot see through, still asks.
  decide 'echo 1 > scratch/logpid.txt; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'cat scratch/x >> scratch/logpid.txt; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'echo $(date); kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide './grep x; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'env ls; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'sed -n 1p f; kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  decide 'ls & kill $(cat scratch/logpid.txt) 2>/dev/null'; asked "so a failure shows"
  # A cd the shell may not run in this shell: the hook would read another directory's pidfile.
  decide "ls nope && cd $T/other; kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "so a failure shows"
  decide "ls || cd $T/other; kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "so a failure shows"
  decide "echo | cd $T/other; kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "so a failure shows"
  decide "(cd $T/other;); kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "so a failure shows"
  decide "(cd $T/other; ls;); kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "so a failure shows"
  decide "kill \$(cat scratch/logpid.txt) 2>/dev/null || cd $T/other; kill \$(cat scratch/logpid.txt) 2>/dev/null"; asked "so a failure shows"
}

@test "kill -0 is a probe, not a kill" {
  decide 'kill -0 4242 2>/dev/null && echo alive'; allowed
  decide 'until ! kill -0 $(cat scratch/pid 2>/dev/null) 2>/dev/null; do sleep 5; done'; allowed
  decide 'kill -s 0 4242 >/dev/null 2>&1 &'; allowed
  decide 'kill -n 0 4242 2>/dev/null'; allowed
  decide 'kill -0 $(pgrep -f gradle) 2>/dev/null'; allowed
  decide 'kill -9 $P 2>/dev/null'; asked "silenced"
  decide 'kill -s 9 $P 2>/dev/null'; asked "silenced"
  decide 'kill 0 2>/dev/null'; asked "silenced"
  decide 'kill -0 4242; kill $(pgrep -f gradle)'; denied "kill fed by a process search"
}

@test "a silenced stop of one named device is not asked; erase, delete and every-device forms are" {
  decide 'adb -s emulator-5702 emu kill >/dev/null 2>&1; adb -s emulator-5700 emu kill >/dev/null 2>&1; sleep 15'; allowed
  ANDROID_SERIAL=emulator-5554 decide 'adb emu kill 2>/dev/null'; allowed
  decide 'xcrun simctl shutdown $u 2>/dev/null; xcrun simctl delete $u && echo deleted'; allowed
  decide 'simctl shutdown ABC-123 >/dev/null 2>&1'; allowed
  decide 'adb emu kill >/dev/null 2>&1'; denied "without -s"
  decide 'adb -s emulator-5702 emu kill >/dev/null 2>&1 &'; asked "backgrounded destructive command"
  decide 'xcrun simctl shutdown booted 2>/dev/null'; asked "silenced destructive command"
  decide 'xcrun simctl shutdown all 2>/dev/null'; denied "simctl shutdown all"
  decide 'xcrun simctl shutdown A B 2>/dev/null'; asked "silenced destructive command"
  decide 'xcrun simctl delete ABC-123 2>/dev/null'; asked "silenced destructive command"
  decide 'xcrun simctl erase ABC-123 >/dev/null 2>&1'; asked "silenced destructive command"
  decide 'avdmanager delete avd -n x >/dev/null'; asked "silenced destructive command"
}

@test "a cd into another linked worktree of the same repository makes it writable" {
  git -C "$MAIN" worktree add -q "$T/lane2" -b lane2
  mkdir -p "$T/elsewhere" && git -C "$T/elsewhere" init -q && git -C "$T/elsewhere" commit -q --allow-empty -m init
  git -C "$T/elsewhere" worktree add -q "$T/foreign" -b foreign
  sub() { # a subagent's call from the orchestrator's worktree ($LANE)
    local payload
    payload=$(jq -cn --arg c "$1" --arg d "$LANE" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d, agent_id: "a1"}')
    run "$SCRIPTS/lane-safety.sh" <<<"$payload"
    [ "$status" -eq 0 ]
  }
  # The incident shape (2026-11-19): the lane starts in the orchestrator's worktree and cds to its own.
  sub "cd $T/lane2; mkdir -p scratch; (bun run build > scratch/build.log 2>&1; echo build=\$? >> scratch/build.log); tail -3 scratch/build.log"; allowed
  sub "mkdir -p $T/lane2/scratch; cd $T/lane2/scratch
nohup emulator -avd x > emu.log 2>&1 &
echo \$! > emu.pid"; allowed
  sub "cd $T/lane2 && rm -rf scratch/out"; allowed
  # Without the cd, and for anything that is not a linked worktree of this repository, as before.
  sub "echo x > $T/lane2/scratch/build.log"; denied "writes outside the lane worktree"
  sub "cd $T/lane2 && rm -rf $T/lane2"; denied "outside the lane worktree"
  sub "cd $MAIN; echo x > notes.txt"; denied "writes outside the lane worktree"
  sub "cd $T/foreign; echo x > notes.txt"; denied "writes outside the lane worktree"
  sub "cd $T/elsewhere; echo x > notes.txt"; denied "writes outside the lane worktree"
  sub "cd \$WT; echo x > $T/lane2/notes.txt"; denied "writes outside the lane worktree"
  # A forbidden root stays forbidden even when it is a linked worktree the lane cds into.
  printf '%s\n' "$T/lane2" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  sub "cd $T/lane2; echo x > notes.txt"; denied "orchestrator's checkout"
}

@test "quoted text, comments and heredoc bodies are data, not commands" {
  decide 'git commit -m "never pkill; never rm -rf ~"'; allowed
  decide "echo 'killall Simulator' # rm -rf ~"; allowed
  decide "cat <<'EOF' > notes.md
pkill -f xcodebuild
rm -rf ~/Library
EOF"; allowed
  decide 'grep -n "pkill" docs.md'; allowed
}

@test "a quoted newline stays inside its word: the rest of the command is still judged" {
  decide "rm -rf ~ 'a
b'"; denied "protected path $HOME"
  decide "rm -rf \"a
b\" ~"; denied "protected path $HOME"
  decide "kill 'a
b' -1"; denied "kill -1"
  decide "echo 'a
b' > $MAIN/f"; denied "writes outside"
  decide "echo 'rm -rf ~
pkill x'"; allowed
}

@test "other tools pass through; the hook can be switched off" {
  run "$SCRIPTS/lane-safety.sh" <<<'{"tool_name":"Edit","tool_input":{"file_path":"/etc/x"},"cwd":"/"}'
  [ "$status" -eq 0 ] && [ -z "$output" ]
  WAAAGH_LANE_SAFETY=off decide "pkill -f x"; allowed
}

@test "the plugin wires the hook and the doctrine names every rule" {
  jq -e '.hooks.PreToolUse[] | select(.matcher | split("|") | any(. == "Bash")) | .hooks[] | select(.command == "${CLAUDE_PLUGIN_ROOT}/skills/orchestrate/scripts/lane-safety-hook.sh")' "$ROOT/hooks/hooks.json" >/dev/null
  # A hook that fails or times out blocks the call instead of letting it through (#388).
  jq -e '.hooks.PreToolUse[].hooks[] | select(.command | endswith("/lane-safety-hook.sh")) | select(.onFailure == "block")' "$ROOT/hooks/hooks.json" >/dev/null
  [ -x "$SCRIPTS/lane-safety.sh" ]
  doc="$ROOT/skills/orchestrate/lane-safety.md"
  for s in "git worktree remove" "avdmanager delete avd -n" "xcrun simctl delete <udid>" \
    "Expand and echo the path first" "No \`pkill\`, \`killall\`" "Never open or quit Simulator.app" \
    "EnterWorktree" "Sonnet over Haiku" "lane-safety.sh"; do
    grep -qF -- "$s" "$doc" || { echo "missing in lane-safety.md: $s"; return 1; }
  done
  grep -qF "lane-safety.md" "$ROOT/skills/orchestrate/SKILL.md"
  grep -qF "lane-safety.sh" "$ROOT/README.md"
}
