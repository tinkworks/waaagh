#!/usr/bin/env bats
# lane-safety.bats, part 1 of 5 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-common.bash.

load lane-safety-common

@test "the SDK deletion from the incident is denied, backgrounded and silenced or not" {
  decide 'rm -rf $HOME/Library/Android/sdk >/dev/null 2>&1 & true'
  denied "protected path $HOME/Library"
  decide "rm -rf ~/Library/Android/sdk" "$MAIN"
  denied "protected path"
  decide "rm -r -f -- $HOME/Library" /
  denied "protected path"
}

@test "protected roots, their ancestors and the Android SDK are denied outside a lane too" {
  decide "rm -rf ~" "$MAIN"; denied "protected path $HOME"
  decide "rm -rf /" "$MAIN"; denied "protected path /"
  decide "rm -rf ~/.gradle/caches" "$MAIN"; denied ".gradle"
  decide "rm -fr ~/*" "$MAIN"; denied "protected path $HOME"
  decide "cd ~ && rm -rf Library" "$MAIN"; denied "protected path"
  ANDROID_HOME="$T/sdk" decide "rm -rf $T/sdk/platforms" "$MAIN"; denied "protected path $T/sdk"
  WAAAGH_PROTECTED_PATHS="$T/shared" decide "rm -rf $T/shared/x" "$MAIN"; denied "$T/shared"
  decide "find ~/Library -name '*.lock' -delete" "$MAIN"; denied "protected path"
}

@test "a deletion through a symlink in the lane is judged by the path it reaches (#380)" {
  mkdir -p "$HOME/.ssh" "$LANE/src"
  ln -s "$HOME" "$LANE/hm"
  ln -s / "$LANE/root"
  decide "rm -rf $LANE/hm/.ssh"; denied "protected path"
  decide "rm -rf hm/.ssh"; denied "protected path"
  decide "rm -rf $LANE/hm/Library"; denied "protected path"
  decide "rm -rf $LANE/root/Users/x"; denied "outside the lane worktree"
  decide "rm -rf $LANE/root/"; denied "protected path /"
  decide "rm -rf $LANE/hm/*"; denied "protected path"
  # The link itself, and paths through a link that stays in the lane, delete as before.
  ln -s src "$LANE/s2"
  decide "rm -rf $LANE/root"; allowed
  decide "rm -rf $LANE/hm"; allowed
  decide "rm -rf $LANE/s2/x"; allowed
}

@test "an allowed root that is a symlink widens no write or deletion beyond it (#380)" {
  mkdir -p "$T/target" "$LANE/src"
  ln -s /Users "$T/toUsers"
  ln -s "$T" "$T/up"
  ln -s "$HOME" "$T/homelink"
  ln -s "$T/target" "$T/allowlink"
  ln -s "$T/target" "$LANE/al"
  WAAAGH_LANE_ALLOW="$T/toUsers" decide "rm -rf /Users/Shared/x"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/toUsers" decide "echo x > /Users/Shared/x"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/up" decide "echo x > $HOME/.zshrc"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/up" decide "rm -rf $HOME/x"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/homelink" decide "rm -rf $HOME/x"; denied "outside the lane worktree"
  # $HOME itself spelled through a link.
  HOME="$T/homelink" WAAAGH_LANE_ALLOW="$T/up" decide "rm -rf $T/home/x"; denied "outside the lane worktree"
  HOME="$T/homelink" WAAAGH_LANE_ALLOW="$T/homelink" decide "echo x > $T/home/.zshrc"; denied "outside the lane worktree"
  # A root's physical path judges only the path a deletion reaches, never a write.
  WAAAGH_LANE_ALLOW="$T/allowlink" decide "echo x > $T/target/f"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/allowlink" decide "rm -rf $LANE/al/x"; allowed
  WAAAGH_LANE_ALLOW="$T/allowlink" decide "rm -rf $T/allowlink/x"; allowed
  WAAAGH_LANE_ALLOW="$T/allowlink" decide "echo x > $T/allowlink/f"; allowed
}

@test "a relative write or deletion after popd or another unknown cd is denied; an absolute one is judged (#383)" {
  mkdir -p "$LANE/d1/d2" "$LANE/src/build"
  decide "popd && rm -rf ../../x"; denied "the working directory is unknown after \`popd\`"
  decide "pushd d1/d2 && popd && rm -rf ../../x"; denied "outside the lane worktree"
  decide "pushd d1/d2 && pushd && echo x > ../../f"; denied "unknown after \`pushd\`"
  decide "cd -P -L d1 && rm -rf x"; denied "unknown after \`cd -P -L\`"
  decide "pushd src && rm -rf build && popd"; allowed
  decide "pushd d1 && popd && rm -rf $LANE/src/build"; allowed
  decide "popd && cd $LANE && rm -rf src/build && echo x > f"; allowed
}

@test "ordinary deletions are allowed outside a lane" {
  decide "rm -rf build" "$MAIN"; allowed
  decide 'rm -rf "$X"' "$MAIN"; allowed
  decide "rm -f ~/notes.txt" "$MAIN"; allowed
  decide "rm -rf /tmp/build-*" "$MAIN"; allowed
  decide "rm -rf ~/src-*" "$MAIN"; allowed
  decide "rm -rf ~/L*" "$MAIN"; denied "protected path $HOME/Library"
  decide "rm -rf /tmp/*" "$MAIN"; denied "protected path /tmp"
}

@test "in a lane, deletions stay inside the worktree or scratch dirs" {
  decide "rm -rf build out/*"; allowed
  decide "rm -rf $T/scratch/run1"; allowed
  decide "rm -rf $MAIN/src"; denied "outside the lane worktree $LANE"
  decide "cd .. && rm -rf main"; denied "outside the lane worktree"
  decide "rm -rf ."; denied "lane worktree itself; use git worktree remove"
  decide "find $MAIN -name x -delete"; denied "outside the lane worktree"
  WAAAGH_LANE_ALLOW="$T/extra" decide "rm -rf $T/extra/cache"; allowed
}

@test "in a lane, a deletion path built from a variable is denied" {
  decide 'rm -rf "$BUILD_DIR"/'; denied "path built from a variable; expand and echo"
  decide 'rm -rf $(cat dirs.txt)'; denied "path built from a variable"
  decide 'cat dirs.txt | xargs rm -rf'; denied "xargs rm -r"
  WAAAGH_LANE_ROOT="$T/lane" decide 'rm -rf "$X"' "$MAIN"; denied "path built from a variable"
}

@test "pattern kills are denied; killing a recorded PID is allowed" {
  decide "pkill -f xcodebuild"; denied "pkill kills by name or pattern"
  decide "killall node" "$MAIN"; denied "killall"
  decide "pgrep xcodebuild | xargs kill"; denied "xargs kill"
  decide 'kill $(pgrep -f gradle)'; denied "kill fed by a process search"
  decide 'ps aux | grep emu | awk "{print \$2}" | xargs kill -9'; denied "kill"
  decide 'kill $(lsof -t -i :8080)'; denied "process search"
  decide 'sudo pkill java'; denied "pkill"
  decide 'bash -c "killall Simulator"'; denied "never quit Simulator.app"
  decide 'kill -1'; denied "kill -1"
  decide 'kill "$(cat "$T/scratch/emu.pid")"'; allowed
  decide 'kill 12345 && wait 12345'; allowed
}

@test "Simulator.app is never quit or opened; simctl on all devices is denied" {
  decide "osascript -e 'quit app \"Simulator\"'"; denied "never quit Simulator.app"
  decide "osascript -e 'tell application \"Simulator\" to quit'"; denied "never quit Simulator.app"
  decide "open -a Simulator"; denied "never open Simulator.app"
  decide "xcrun simctl shutdown all"; denied "simctl shutdown all"
  decide "xcrun simctl erase all"; denied "simctl erase all"
  decide "xcrun simctl delete 0F1E2D3C-AAAA-BBBB-CCCC-123456789ABC"; allowed
  decide "xcrun simctl boot 0F1E2D3C-AAAA-BBBB-CCCC-123456789ABC"; allowed
}

@test "Simulator.app is matched as an application, not as a substring (#452)" {
  decide "open /x/auto-mobile-simulator/build/simee.app"; allowed
  decide "open -a Safari /x/simulator/index.html"; allowed
  decide "open -b com.apple.Safari"; allowed
  decide "open /Applications/Xcode.app/Contents/Developer/Applications/Simulator.app"; denied "never open Simulator.app"
  decide "open /x/Simulator.app/"; denied "never open Simulator.app"
  decide "open -a Simulator.app"; denied "never open Simulator.app"
  decide "open -a /Applications/Xcode.app/Contents/Developer/Applications/simulator.app"; denied "never open Simulator.app"
  decide "open -b com.apple.iphonesimulator"; denied "never open Simulator.app"
  decide "open /x/Simulator.app/."; denied "never open Simulator.app"
  decide "open /x/Simulator.app/Contents/.."; denied "never open Simulator.app"
  decide "open /x/Simulator.app/Contents/MacOS/Simulator"; denied "never open Simulator.app"
  mkdir -p "$BATS_TEST_TMPDIR/xc/Simulator.app" "$BATS_TEST_TMPDIR/build/simee.app"
  decide "open $BATS_TEST_TMPDIR/xc/Simulator.ap?"; denied "never open Simulator.app"
  decide "open $BATS_TEST_TMPDIR/xc/Simulat*"; denied "never open Simulator.app"
  decide "open -a $BATS_TEST_TMPDIR/xc/Simulat*"; denied "never open Simulator.app"
  decide "open $BATS_TEST_TMPDIR/build/*.app"; allowed
  decide "open $BATS_TEST_TMPDIR/build/*"; allowed
  decide "open /x/(S|s)imulator.app"; [[ "$(reason)" == *"zsh glob syntax"* ]]
  decide "open -a /x/Simulator.app/."; denied "never open Simulator.app"
  decide "osascript -e 'tell application id \"com.apple.iphonesimulator\" to quit'"; denied "never quit Simulator.app"
  decide "osascript -e 'tell application \"Finder\" to close window of folder \"/x/simulator\"'"; allowed
  decide "osascript -e 'tell application \"Simulator\" to activate'"; allowed
  decide "osascript -e 'do shell script \"killall Simulator\"'"; denied "never quit Simulator.app"
  decide "osascript -e 'tell application \"System Events\" to tell process \"Simulator\" to quit'"; denied "never quit Simulator.app"
  decide "osascript -e 'tell application \"Finder\" to close window \"my-simulator-notes\"'"; allowed
  decide "killall simulator"; denied "never quit Simulator.app"
  decide "killall my-simulator-helper"; denied "killall kills by name"
  [[ "$(reason)" != *Simulator.app* ]]
}

@test "adb: kill-server and an emulator kill without a serial are denied" {
  decide "adb kill-server"; denied "adb kill-server"
  decide "adb emu kill"; denied "without -s"
  decide "adb -s emulator-5556 emu kill"; allowed
}

@test "adb: a private server is stopped by its recorded PID, not with kill-server -P (#669)" {
  decide "adb -P 5038 kill-server"; denied "adb kill-server"
  decide 'adb -P 5038 nodaemon server >adb.log 2>&1 & echo $! >adb.pid'; allowed
  decide "kill 4242"; allowed
}

@test "an AVD is deleted with delete-avd.sh, never with rm; a path restore is for the lane, not the checkout (#669)" {
  decide "$SCRIPTS/delete-avd.sh --record cs-r2"; allowed
  decide "$SCRIPTS/delete-avd.sh cs-r2"; allowed
  decide "rm -r ~/.android/avd/cs-r2.avd"; denied "protected path"
  echo "$MAIN" >>"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  decide "git checkout -- src/gen.txt"; allowed
  decide "git -C $MAIN checkout -- src/gen.txt"; denied "orchestrator's checkout"
}

@test "gradle --stop stops every lane's daemons: denied in a lane, asked in the owner's worktree" {
  decide "./gradlew --stop"; denied "stops every lane's Gradle daemons"
  decide "cd android && gradle --stop"; denied "stops every lane's Gradle daemons"
  decide "./gradlew assembleDebug --no-daemon"; allowed
  decide "./gradlew --status"; allowed
  decide "echo ./gradlew --stop"; allowed
  decide "./gradlew --stop" "$MAIN"; allowed
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  decide "./gradlew --stop" "$T/owner"; asked "approve only if you are the owner"
}

@test "in a lane, shell writes outside the worktree are denied" {
  decide "echo x > $MAIN/README.md"; denied "redirect $MAIN/README.md: writes outside the lane worktree"
  decide "printf x >> ../main/f"; denied "writes outside"
  decide "echo x | tee -a $MAIN/f"; denied "tee $MAIN/f"
  decide "sed -i 's/a/b/' $MAIN/f.sh"; denied "sed -i"
  decide "sed -i '' -e 's/a/b/' $MAIN/f.sh"; denied "sed -i"
  decide "perl -pi -e 's/a/b/' $MAIN/f"; denied "perl -i"
  decide "cp notes.md $MAIN/notes.md"; denied "cp $MAIN/notes.md"
  decide "dd if=/dev/zero of=$MAIN/blob bs=1 count=1"; denied "dd"
  decide "cd $MAIN && cat > f.txt <<'EOF'
body
EOF"; denied "writes outside"
  decide "echo x > f.txt; sed -i 's/a/b/' f.txt; cp a b"; allowed
  decide "echo x > $T/scratch/log 2>/dev/null"; allowed
  decide "echo x > $T/state/note"; allowed
  decide "make 2>&1 | tee build.log"; allowed
  decide "echo x > $MAIN/f" "$MAIN"; allowed
}

@test "an unregistered worktree is the owner's session: lane rules ask; subagents and known lanes deny" {
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner"
  decide "rm -rf $HOME/.claude/skills/old" "$OWN"; asked "no registered lane: approve only if you are the owner"
  decide "echo x > $HOME/.claude/notes.md" "$OWN"; asked "writes outside the lane worktree"
  decide 'rm -rf "$X"' "$OWN"; asked "path built from a variable"
  decide "rm -rf build; echo x > f.txt" "$OWN"; allowed
  # Protected roots and pattern kills stay denied for the owner too.
  decide "rm -rf $HOME/Library/Android/sdk" "$OWN"; denied "protected path"
  decide "pkill -f xcodebuild" "$OWN"; denied
  # A subagent's call, WAAAGH_LANE_ROOT and an active lanes.tsv row each make it a known lane.
  decide_as agent-1 "rm -rf $HOME/.claude/skills/old" "$OWN"; denied "outside the lane worktree"
  WAAAGH_LANE_ROOT="$OWN" decide "echo x > $HOME/.claude/notes.md" "$OWN"; denied "writes outside"
  decide "echo x > $MAIN/f"; denied "writes outside"
  # A lane whose row is no longer active is not a known lane.
  printf '%s\twork/2-y\t2\tsrc/\ta2\tmerged\n' "$OWN" >>"$ORCHESTRATE_STATE_DIR/o__r/lanes.tsv"
  decide "echo x > $HOME/.claude/notes.md" "$OWN"; asked "no registered lane"
  register_lane "$OWN"
  decide "echo x > $HOME/.claude/notes.md" "$OWN"; denied "writes outside"
}

@test "user-level skills, commands and agents are writable from the owner's session only (#453)" {
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner"
  mkdir -p "$T/cache/skills/x"
  local c
  # mkdir is no judged write (allowed in a lane too), so it is only checked for the owner.
  decide "mkdir -p $HOME/.claude/skills/x" "$OWN"; allowed
  for c in "cp -R $T/cache/skills/x $HOME/.claude/skills/x" \
    "echo x > $HOME/.claude/commands/c.md" "cp a.md $HOME/.claude/agents/a.md"; do
    decide "$c" "$OWN"; allowed
    decide_as agent-1 "$c" "$OWN"; denied "outside the lane worktree"
    WAAAGH_LANE_ROOT="$OWN" decide "$c" "$OWN"; denied "outside the lane worktree"
  done
  # Through a symlink in the worktree, with $HOME itself spelled through a link (real_ok).
  mkdir -p "$HOME/.claude/skills"
  ln -s "$HOME" "$T/homelink"
  ln -s "$T/home/.claude/skills" "$OWN/sk"
  HOME="$T/homelink" decide "echo x > sk/y" "$OWN"; allowed
  HOME="$T/homelink" decide_as agent-1 "echo x > sk/y" "$OWN"; denied "through a symlink"
  # Pins: deletion and other .claude files are judged as before.
  decide "rm -rf $HOME/.claude/skills" "$OWN"; asked "no registered lane"
  # A folder Claude Code doesn't read is the owner's own (lane-safety.md, "The owner's shell writes").
  decide "echo x > $HOME/.claude/skillsfoo/x" "$OWN"; allowed
  decide_as agent-1 "echo x > $HOME/.claude/skillsfoo/x" "$OWN"; denied "outside the lane worktree"
  decide "echo x > $HOME/.claude/settings.json" "$OWN"; asked "writes outside the lane worktree"
  # Pins (#464): a `..` out of skills/ is the settings.json decision, a symlink inside skills/ that
  # leaves bounds is no skills write, and a registered lane gets no user-level carve-out.
  decide "echo x > $HOME/.claude/skills/../settings.json" "$OWN"; asked "writes outside the lane worktree"
  mkdir -p "$T/elsewhere"
  ln -s "$T/elsewhere" "$HOME/.claude/skills/out"
  decide "echo x > $HOME/.claude/skills/out/f" "$OWN"; asked "writes outside the lane worktree"
  register_lane "$OWN"
  decide "echo x > $HOME/.claude/skills/x/f" "$OWN"; denied "outside the lane worktree"
}

@test "mv sources are judged as deletions: rm -r for a directory, rm for a file (#465)" {
  local src ctx cwd rmf want
  git -C "$MAIN" worktree add -q "$T/owner" -b owner
  OWN="$T/owner"
  mkdir -p "$HOME/.ssh" "$HOME/.gradle" "$T/forb/src" "$T/plain" "$LANE/d" "$LANE/real" "$HOME/.claude/projects/p/memory"
  : >"$HOME/.gradle/gradle.properties.new"; : >"$HOME/.ssh/known_hosts.new"; : >"$T/forb/src/f"
  : >"$HOME/.claude/projects/p/memory/x.tmp"
  printf '%s\n' "$T/forb" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  # Parity: the mv decision equals the rm decision on the same source (rm -r for a directory, rm for a
  # file), in the main checkout (no lane), the owner's worktree (no known lane) and a known lane.
  for ctx in main owner lane agent; do
    case $ctx in
      main) cwd=$MAIN ;;
      owner) cwd=$OWN ;;
      *) cwd=$LANE ;;
    esac
    for src in "$HOME/.gradle/gradle.properties.new" "$HOME/.ssh/known_hosts.new" "$HOME/.ssh" \
      "$HOME/.gradle" "$T/forb/src" "$T/forb/src/f" "$T/plain/missing" "$T/plain"; do
      if [ -d "$src" ] && [ ! -L "$src" ]; then rmf="rm -r"; else rmf="rm"; fi
      if [ "$ctx" = agent ]; then decide_as agent-1 "$rmf $src" "$cwd"; else decide "$rmf $src" "$cwd"; fi
      want=$(verdict)
      if [ "$ctx" = agent ]; then decide_as agent-1 "mv $src $T/scratch/x" "$cwd"; else decide "mv $src $T/scratch/x" "$cwd"; fi
      [ "$(verdict)" = "$want" ] || { echo "$ctx: mv $src is '$(verdict)', $rmf is '$want'"; return 1; }
    done
  done
  # Regression: a file renamed under a protected tree is no hard deny outside a lane.
  decide "mv $HOME/.gradle/gradle.properties.new $HOME/.gradle/gradle.properties" "$MAIN"; allowed
  decide "mv $HOME/.gradle/gradle.properties.new $HOME/.gradle/gradle.properties" "$OWN"; asked
  decide "mv $HOME/.ssh/known_hosts.new $HOME/.ssh/known_hosts" "$MAIN"; allowed
  decide "mv $HOME/.ssh/known_hosts.new $HOME/.ssh/known_hosts" "$OWN"; asked
  # A protected directory is still a deny; a forbidden root is denied in a known lane.
  decide "mv $HOME/.ssh $T/scratch/x" "$MAIN"; denied "protected path"
  decide "mv $HOME/.gradle $T/scratch/x" "$OWN"; denied "protected path"
  decide "mv $T/forb/src $T/scratch/x"; denied "mv source $T/forb/src"
  # A source that does not exist yet is judged as rm (write-then-rename): no hard deny outside a lane.
  decide "echo x > $HOME/.gradle/new.tmp && mv $HOME/.gradle/new.tmp $HOME/.gradle/new" "$MAIN"; allowed
  decide "mv $HOME/.ssh/gone $T/scratch/x" "$OWN"; asked
  decide "mv $HOME/.gradle/* $T/scratch/x" "$MAIN"; denied
  # A known lane: a source outside the lane is denied, inside the lane or temp is allowed.
  decide_as agent-1 "mv $T/plain/a $LANE/x"; denied "mv source"
  decide "mv a b"; allowed
  decide "mv $T/scratch/a $T/scratch/b"; allowed
  decide "mv $LANE/a $LANE/b"; allowed
  # -t and -- forms judge the sources too.
  decide "mv -t $LANE/d $T/plain/a $LANE/b"; denied "mv source"
  decide "mv --target-directory=$LANE/d $T/plain/a"; denied "mv source"
  decide "mv -- $T/plain/a $LANE/x"; denied "mv source"
  # A symlink source moves the link only, even when it points at a protected directory.
  ln -s "$HOME/.ssh" "$LANE/link"
  decide "mv $LANE/link $LANE/x"; allowed
  # Claude auto-memory atomic rename stays allowed in a known lane.
  decide "mv $HOME/.claude/projects/p/memory/x.tmp $HOME/.claude/projects/p/memory/x"; allowed
  decide_as agent-1 "mv $HOME/.claude/projects/p/memory/x.tmp $HOME/.claude/projects/p/memory/x"; allowed
  # Pin: cp sources are not deletions.
  decide "cp $T/plain/a $LANE/x"; allowed
}

@test "find -exec mv/rm/rmdir judges everything below each start point, and the rest of the command (#467)" {
  mkdir -p "$HOME/.gradle" "$T/out/d" "$LANE/build"
  # A known lane: a start outside the lane is denied whatever the -exec'd command takes away.
  decide "find $T/out -name '*.lock' -exec mv {} /tmp/x \;"; denied "find -exec mv $T/out/*: outside the lane worktree"
  decide "find $T/out -exec rm {} +"; denied "find -exec rm $T/out/*: outside the lane worktree"
  decide "find $T/out -type d -execdir rmdir {} \;"; denied "outside the lane worktree"
  decide "find -L $T/out -okdir /bin/mv {} $T/scratch/ ';'"; denied "find -exec mv $T/out"
  # The rest of the command is judged as usual: mv's destination is a write.
  decide "find $LANE -name x -exec mv {} $HOME/.ssh/ \;"; denied "mv $HOME/.ssh/: writes outside the lane worktree"
  decide "find $LANE -mindepth 1 -name x -exec mv -t $T/scratch {} +"; allowed
  # A protected root as start is denied from the main checkout too, as rm -r of it is.
  decide "find $HOME/.gradle -name '*.lock' -exec mv {} $T/scratch/ \;" "$MAIN"; denied "protected path $HOME/.gradle"
  decide "find ~ -name x -exec rm {} \;" "$MAIN"; denied "protected path $HOME"
  # Pins: the lane's own tree, and commands that take nothing away.
  decide "find $LANE -name x -exec rm {} \;"; allowed
  decide "find . -name '*.o' -exec rm -f {} +"; allowed
  decide "find build -name x -exec mv {} {}.bak \;"; allowed
  decide "find $LANE -type f -exec grep x {} +"; allowed
  decide "find $T/out -type f -exec grep x {} +"; allowed
  decide "find $HOME/.gradle -name '*.lock' -print" "$MAIN"; allowed
  decide "find $T/out -name x -exec mv {} $T/scratch/ \;" "$MAIN"; allowed
  # find yields each start point itself as {} too: a command that can take a directory away takes it,
  # so the lane worktree as a start is the lane worktree itself, unless -mindepth 1 leaves it out.
  decide "find $LANE -exec rm -rf {} +"; denied "find -exec rm $LANE: that is the lane worktree itself"
  decide "find $LANE -maxdepth 0 -exec rm -rf {} +"; denied "that is the lane worktree itself"
  decide "find $LANE -maxdepth 0 -exec mv {} $T/scratch/gone \;"; denied "that is the lane worktree itself"
  decide "find $LANE -type d -empty -exec rmdir {} \;"; denied "that is the lane worktree itself"
  decide "find $LANE -mindepth 1 -exec rm -rf {} +"; allowed
  decide "find $LANE -name x -exec rm {} \;"; allowed
  decide "find . -name '*.o' -exec rm -f {} +"; allowed
  # -execdir/-okdir run in each match's directory: a relative operand there lands where the hook
  # cannot know (`../.ssh` beside a match below $HOME); {} and ./{} are the match itself.
  mkdir -p "$HOME/x/y"
  decide "find $HOME/x/y -maxdepth 0 -execdir mv ../.ssh $T/scratch/s \;" "$MAIN"; asked "find -execdir mv ../.ssh: it runs in each match's directory"
  decide "find $LANE/build -execdir rm -rf ../.ssh \;"; denied "find -execdir rm ../.ssh: it runs in each match's directory"
  decide "find $LANE/build -okdir mv ./{} $T/scratch/ \;"; allowed
  decide "find $LANE/build -execdir rm -f {} +"; allowed
  # Only find's own expression sets -mindepth, not a word inside another -exec'd command.
  decide "find $LANE -exec echo -mindepth 1 \; -exec rm -rf {} +"; denied "that is the lane worktree itself"
  # A {} word that climbs with .. leads where the hook cannot know; other {} words are matches.
  decide "find $LANE/build -maxdepth 0 -exec rm -rf {}/../../main \;"; denied "a {} word with a .. part"
  decide "find $HOME/x -exec mv {}/.. $T/scratch/ \;" "$MAIN"; asked "a {} word with a .. part"
  decide "find $LANE/build -name x -execdir mv {} {}.bak \;"; allowed
  # rm, rmdir and mv refuse . and ..: such a start is judged by what lies below it only.
  decide "find . -type d -name __pycache__ -exec rm -rf {} +"; allowed
  decide "find ./ -exec rm -rf {} +"; allowed
  decide "find build/.. -name x -exec rm -rf {} +"; allowed
  decide "find . -exec rm -rf {} +"; allowed
  # ... but the parent of the lane and a forbidden root are still judged through START/*.
  printf '%s\n' "$MAIN" >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  decide "find $LANE/.. -name x -exec rm -rf {} +"; denied "find -exec rm $LANE/../*"
  decide_as agent-1 "find $MAIN/. -name x -exec rm -rf {} +"; denied "orchestrator's checkout"
  # Under -execdir a glued or --opt= value is a relative path too (cwd deep in the lane).
  mkdir -p "$LANE/a/b/c"
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir mv -t../../../home/.ssh {} \;" "$LANE/a/b/c"; denied "it runs in each match's directory"
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir mv --target-directory=../../../home/.ssh {} \;" "$LANE/a/b/c"; denied "it runs in each match's directory"
  decide "find $LANE/build -execdir mv -t $T/scratch {} +"; allowed
  decide "find $LANE/build -execdir mv -f --suffix=.bak {} {}.old \;"; allowed
  # GNU find makes {} ./NAME under -execdir: .{} is ../NAME. {} words must start with {} or ./{}.
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir rm -rf .{} \;"; denied "{} not at the start of the word"
  decide "find $LANE/build -execdir mv ./{}.tmp ./{} \;"; allowed
  # After the command's own --, a word starting with -- is an operand, under -execdir and -exec alike.
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir rm -rf -- --a/../../../main \;"; denied "it runs in each match's directory"
  decide "find $LANE -mindepth 1 -maxdepth 1 -name main -execdir mv -- --a/../../../main $T/scratch/ \;"; denied "it runs in each match's directory"
  decide "find $LANE/build -exec rm -rf -- --x/../../out {} +"; denied "rm -r --x/../../out: outside the lane worktree"
  decide "find $LANE/build -execdir rm -rf -- {} +"; allowed
}
