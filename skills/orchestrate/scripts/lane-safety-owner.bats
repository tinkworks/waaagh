#!/usr/bin/env bats
# lane-safety.sh in the owner's own session (a linked worktree that is no registered lane): a shell
# write outside the worktree is judged by what is at the path (owner_place), so a worklog or a notes
# folder is left to the permission mode, and configuration, secrets, protected roots and this
# repository's other checkouts still ask. A known lane and a subagent are denied as before.
# Run: bats lane-safety-owner.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export HOME="$T/home" WAAAGH_LANE_TEMP="$T/scratch" ORCHESTRATE_STATE_DIR="$T/state" WAAAGH_LANE_SAFETY_LOG=off
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS \
    WAAAGH_LANE_SAFETY ANDROID_SERIAL WAAAGH_LANE_SAFETY_REWRITE WAAAGH_SUBAGENT_ASK WAAAGH_OWNER_SIBLING_WORKTREES
  mkdir -p "$HOME/notes/sub" "$HOME/.claude/triage" "$HOME/.ssh" "$HOME/src" "$T/scratch"
  MAIN="$HOME/src/main" OWN="$HOME/src/own" SIB="$HOME/src/sib"
  git init -q "$MAIN"
  git -C "$MAIN" commit -q --allow-empty -m init
  git -C "$MAIN" worktree add -q "$OWN" -b own
  git -C "$MAIN" worktree add -q "$SIB" -b sib
}

# judge CMD [AGENT]: prints allow, or the decision and its reason.
judge() {
  local out
  out=$(jq -cn --arg c "$1" --arg a "${2:-}" --arg d "$OWN" \
    '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d} + (if $a == "" then {} else {agent_id: $a} end)' |
    "$SCRIPTS/lane-safety.sh") || { echo "error"; return; }
  if [[ -z "$out" ]]; then echo allow
  else jq -r '.hookSpecificOutput | "\(.permissionDecision) \(.permissionDecisionReason)"' <<<"$out"; fi
}
# each WANT AGENT CMD...: every CMD gets a decision that starts with WANT.
each() {
  local want=$1 agent=$2 c got bad=0; shift 2
  for c in "$@"; do
    got=$(judge "$c" "$agent")
    [[ "$got" == "$want"* ]] || { echo "want $want: $c"; echo "  got: $got"; bad=1; }
  done
  return "$bad"
}

@test "a write to a plain folder of the owner's is no question" {
  # shellcheck disable=SC2016 # the commands hold their own expansions
  each allow "" \
    "echo x >> $HOME/notes/log.md" "echo x > ~/notes/new/log.md" 'echo x >> "$HOME/notes/log.md"' \
    "cat > ~/.claude/triage/state.md <<'EOF'
body
EOF" \
    "sed -i '' 's/a/b/' ~/notes/log.md" "cp a.txt ~/notes/a.txt" "cp -R x ~/notes/new" "tee ~/notes/sub/x < f" \
    'D=~/notes; echo x > $D/pairs.txt' "cd ~/notes && echo x > log.md" "echo x > ~/.cache/qa/x" \
    "echo x > ~/Library/Caches/tool/x" "echo x > ~/Library/Logs/x.log" \
    "echo x > '$HOME/Library/Application Support/Claude/side-session-notes/s/n.md'"
}

@test "configuration, secrets, protected roots and other places still ask" {
  each "ask " "" \
    "echo x > ~/.zshrc" "echo x >> ~/.ssh/config" "echo x > ~/.config/gh/hosts.yml" "echo x > ~/.SSH/config" \
    "echo x > ~/.claude/settings.json" "echo x > ~/.claude/CLAUDE.md" "echo x > ~/.claude/plugins/p/hook.sh" \
    "echo x > ~/.claude/Plugins/p/hook.sh" "echo x > ~/.claude/rules/r.md" "echo x > ~/.claude/projects/p/s.jsonl" \
    "echo x > ~/.CLAUDE/settings.json" "echo x > ~/.claude.json" \
    "echo x > ~/Library/LaunchAgents/a.plist" "echo x > ~/library/LaunchAgents/a.plist" \
    "echo x > ~/Library/Android/sdk/x" "echo x > ~/Android/sdk/x" "echo x > ~/.gradle/init.gradle" \
    "echo x > '$HOME/Library/Application Support/Claude/claude_desktop_config.json'" \
    "echo x > /etc/hosts" "echo x > /opt/x" "echo x > $T/elsewhere" "cp a.txt $T" "echo x > ~/notes/../.zshrc"
}

@test "this repository's other checkouts, and any git directory, still ask" {
  git init -q "$HOME/notes/clone"
  mkdir -p "$MAIN/vendor"; git init -q "$MAIN/vendor/clone"
  each "ask " "" \
    "echo x > $MAIN/f" "echo x > $MAIN/new/dir/f" "echo x > $MAIN/vendor/clone/f" "echo x > $SIB/f" \
    "echo x > $MAIN/.git/hooks/pre-commit" "echo x > ~/notes/clone/.git/hooks/pre-commit" \
    "echo x > ~/notes/clone/.GIT/config"
  each allow "" "echo x > ~/notes/clone/f"
}

@test "a link in a plain folder is judged by where it leads" {
  ln -s "$HOME/.ssh" "$HOME/notes/keys"
  ln -s "$MAIN" "$HOME/notes/main"
  ln -s "$HOME/notes/sub" "$HOME/notes/ok"
  ln -s "$HOME/.zshrc" "$HOME/notes/rc.md"
  each "ask " "" "echo x > ~/notes/keys/config" "echo x > ~/notes/main/f" "echo x > ~/notes/rc.md" \
    "ln -s ~/.ssh ~/notes/k2 && echo x > ~/notes/k2/config" "ln -s $MAIN ~/notes/m2"
  each allow "" "echo x > ~/notes/ok/f"
}

@test "WAAAGH_PROTECTED_PATHS and a protected root anywhere below home still ask" {
  export WAAAGH_PROTECTED_PATHS="$HOME/notes/keep" ANDROID_HOME="$HOME/tools/sdk"
  each "ask " "" "echo x > ~/notes/keep/f" "echo x > ~/tools/sdk/f"
  WAAAGH_LANE_CASEFOLD=yes each "ask " "" "echo x > ~/notes/KEEP/f" "echo x > ~/tools/SDK/f"
  each allow "" "echo x > ~/notes/f"
}

@test "a folder that exists is asked about, whatever it holds and however it is spelled" {
  export ANDROID_HOME="$HOME/tools/sdk"
  mkdir -p "$HOME/tools/sdk" "$HOME/lanes" "$HOME/plain/deep"
  git -C "$MAIN" worktree add -q "$HOME/lanes/two" -b two
  git init -q "$HOME/clones/c1"
  ln -s "$HOME/plain" "$HOME/notes/ok"
  each "ask " "" "cp -R x/. ~/src/" "rsync -a x/ ~/src/" "cp -R sdk ~/tools/" "cp x/* ~/plain/" "cp --parents a/b ~/plain" \
    "find ~/src -name '*.md' -exec sed -i '' s/a/b/ {} +" \
    "rsync -a x/ ~/notes" "cp -R x/ ~/notes/ok" "cp -R two ~/lanes" "cp -T a ~/plain" \
    "cp -R x/.git ~/clones/c1" "mv x/.git ~/clones/c1/" "find ~/clones/c1 -type f -exec tee {} \\;" \
    "find ~/clones -name config -exec sed -i '' s/a/b/ {} +"
  [[ ! "$HOME/SRC" -ef "$HOME/src" ]] || each "ask " "" "cp -R x/. ~/SRC/" "rsync -a x/ ~/Src"
  each allow "" "echo x > ~/src/new/f" "cp a ~/plain/deep/a" "cp -R x/. ~/plain/new/"
}

@test "a copy into a folder is judged by the file it makes there" {
  ln -s "$HOME/.zshrc" "$HOME/notes/rc.md"
  mkdir -p "$HOME/notes/tree"
  each "ask " "" "cp rc.md ~/notes/" "cp -t ~/notes rc.md" "install rc.md ~/notes" "cp a.txt x/rc.md ~/notes" \
    "cp -R x/tree ~/notes" "cp rm ~/.claude/triage/" "cp x/.zshrc ~/" "cp .zshrc ~" "cp a.txt $MAIN/" "cp \"\$X\" ~/notes/"
  each allow "" "cp a.txt ~/notes/" "cp -t ~/notes x/a.txt" "cp a.txt b.md ~/notes" "install a.txt ~/notes" \
    "cp -R x/new ~/notes" "cp a.md ~/.claude/triage/" 'S=/x; cp $S/a.md ~/notes/'
}

@test "a file with a second name still asks" {
  echo a >"$HOME/.zshrc"; echo a >"$HOME/notes/one.md"
  ln "$HOME/.zshrc" "$HOME/notes/rc.md"
  each "ask " "" "echo x >> ~/notes/rc.md"
  each allow "" "echo x >> ~/notes/one.md"
}

@test "a git directory of any name, a relative gitfile and a jj workspace of this repository still ask" {
  git init -q --bare "$HOME/bare"
  mkdir -p "$HOME/rel" "$HOME/jjws/.jj" "$HOME/jjother/.jj/repo" "$MAIN/.jj/repo"
  echo "gitdir: ../src/main/.git/worktrees/own" >"$HOME/rel/.git"
  echo "../../src/main/.jj/repo" >"$HOME/jjws/.jj/repo"
  each "ask " "" "echo x > ~/bare/hooks/pre-commit" "echo x > ~/rel/f" "echo x > ~/jjws/src/f"
  each allow "" "echo x > ~/jjother/f"
  # A session in a worktree of a bare repository, whose common git directory is not named .git.
  git -C "$HOME/bare" worktree add -q --orphan -b x "$HOME/barewt" 2>/dev/null || skip "git without worktree add --orphan"
  OWN="$HOME/barewt"
  each "ask " "" "echo x > ~/bare/hooks/pre-commit" "echo x > ~/bare/config"
}

@test "a path with a part from xargs's input still asks" {
  # shellcheck disable=SC2016 # the commands hold their own expansions
  each "ask " "" "echo ../.zshrc | xargs -I{} cp x ~/notes/{}" "echo ../.zshrc | xargs -I% cp x ~/notes/%" \
    "cat l | xargs -I{} sh -c 'cp x ~/notes/{}'" "cd ~/notes && echo ../.zshrc | xargs -J% cp a.txt %" \
    "cd ~/notes && echo ../.zshrc | xargs cp a.txt"
}

@test "a folder of ~/.claude that Claude Code keeps still asks, in any spelling" {
  local d cmds=()
  for d in plugins hooks rules output-styles workflows scheduled-tasks routines mods themes projects sessions \
    file-history shell-snapshots session-env todos tasks teams ide .hidden agent-memory plans cache backups local \
    chrome rm-guard state; do
    cmds+=("echo x > ~/.claude/$d/f.md")
  done
  each "ask " "" "${cmds[@]}" "echo x > ~/.claude/hoo"$'\xe2\x84\xaa'"s/x.sh" "echo x > ~/.claude/"$'\xc5\xbf'"kills/x.md"
}

@test "a program in any other folder of ~/.claude still asks" {
  mkdir -p "$HOME/.claude/newguard/ab"
  echo a >"$HOME/.claude/newguard/run.sh"; chmod +x "$HOME/.claude/newguard/run.sh"
  each "ask " "" "cp a.txt ~/.claude/newguard/ab/rm" "echo x > ~/.claude/newguard/run.sh" "echo x > ~/.claude/newguard/.env"
  each allow "" "echo x > ~/.claude/triage/notes.md" "echo x > ~/.claude/triage/scratch/count.py"
}

@test "deletions outside the worktree still ask, a protected root is still denied" {
  each "ask " "" "rm -rf ~/notes/sub" "rm ~/notes/log.md" "mv ~/notes/log.md ~/notes/b.md"
  each "deny " "" "rm -rf ~/.ssh" "rm -rf ~" "rm -rf ~/notes/.."
}

@test "a subagent and a registered lane are denied as before" {
  ln -s "$HOME/notes" "$OWN/n"
  each "deny " agent-1 "echo x >> ~/notes/log.md" "echo x > n/log.md" "echo x > ~/.claude/triage/state.md" "echo x > ~/.cache/x"
  mkdir -p "$T/state/o__r"
  printf '%s\twork/1-x\t1\tsrc/\ta1\tactive\n' "$OWN" >"$T/state/o__r/lanes.tsv"
  each "deny " "" "echo x >> ~/notes/log.md" "echo x > n/log.md" "echo x > ~/.claude/triage/state.md" "echo x > ~/.cache/x"
}

# The review of cace053: each of these wrote an asked place without a question.
@test "a copy with a name in doubt asks for the folder" {
  mkdir -p "$OWN/x"
  # shellcheck disable=SC2016 # the commands hold their own expansions
  each "ask " "" \
    "cp -S x/.zshrc a.txt ~/" "cp -fS x/.zshrc a.txt ~/" "install -S x/.zshrc a.txt ~/" "install -D x/.zshrc a.txt ~/" \
    'cp $(echo .zshrc x)/a.md ~/' 'cp `echo .zshrc x`/a.md ~/' 'cp "${F[@]}"/a.md ~/' 'cp $X/a.md ~/' \
    "bash -c 'S=\".zshrc x\"; cp \$S/a.md ~/'" "rsync -aR .ssh/config ~/"
  each allow "" "cp -Rp x/a.md b.md ~/notes" "cp -t ~/notes x/a.md" 'S=x; cp "$S/a.md" ~/notes'
}

@test "a relative path asks when the directory it is in is not sure" {
  # shellcheck disable=SC2016 # the commands hold their own expansions
  each "ask " "" \
    "cd ~/.claude; [ -d triage ] && cd triage; echo x > settings.json" "cd ~; test -f q && cd notes; echo x > .zshrc" \
    "cd ~; true || cd notes; echo x > .zshrc" "cd ~/.ssh; test -f q && cd ~/notes; echo x > config" \
    "cd ~/src/main; test -f q && cd ~/notes; echo x > f" \
    "cd ~/notes; for i in 1 2; do echo x > .zshrc; cd ..; done" "cd ~/notes; while read -r i; do echo x > .zshrc; cd ..; done" \
    "cd ~/notes/sub; for d in 1 2; do echo x > config; cd ../../.ssh; done" \
    "cd ~/notes; f() { echo x > .zshrc; }; f; cd ..; f" \
    'cd ~/.claude; [ -d triage ] && cd triage; echo x > "$PWD/settings.json"' \
    'cd ~/.claude; [ -d triage ] && cd triage; cp x/settings.json "$PWD"' \
    'cd ~; test -f q && cd notes; D=$PWD; echo x > $D/.zshrc' 'cd ~; test -f q && cd notes; echo x > ~+/.zshrc' \
    'cd ~/notes; for i in 1 2; do echo x > "$PWD/.zshrc"; cd ..; done' \
    'cd ~; test -f q && cd notes; echo x | tee "$PWD"/{.zshrc,b}'
  mkdir -p "$OWN/x"
  each allow "" "cd ~/notes && echo x > log.md && cat log.md" "cd ~/notes; for i in 1 2; do echo x > ~/notes/log.md; done" \
    "cd x; echo x > log.md" 'cd ~/notes && echo x > "$PWD/log.md"'
}

@test "a variable a condition may set again is judged by every value written for it" {
  # shellcheck disable=SC2016 # the commands hold their own expansions
  each "ask " "" \
    'D=~/.ssh; test -f q && D=~/notes; echo x > $D/config' \
    'F="$HOME/.zshrc"; [ -f "$F" ] || F="$HOME/notes/zshrc.md"; echo x >> "$F"' \
    'F=${HOME}/.zshrc; [ -f "$F" ] || F=${HOME}/notes/zshrc.md; echo x | tee "$F"' \
    'F="$HOME"/.zshrc; [ -f "$F" ] || F="$HOME"/notes/zshrc.md; sed -i "" s/a/b/ "$F"' \
    'F="$HOME/.zshrc"; [ -f "$F" ] || F="$HOME/notes/a.md"; echo x > "${F}"' \
    'F="${HOME}/.zshrc"; [ -f "${F}" ] || F="${HOME}/notes/a.md"; cp a.txt "${F}"' \
    'D="${HOME}/.ssh"; [ -d "${D}" ] || D="${HOME}/notes"; echo x > "${D}/config"' \
    'R="$HOME/src/main"; [ -d "$R" ] || R="$HOME/notes"; echo x > "$R/f"' \
    'D="$HOME/.claude/hooks/x.sh"; if [ ! -d q ]; then D="$HOME/notes/x.sh"; fi; cp a.sh "$D"' \
    'B=$HOME; F=$B/.zshrc; [ -f "$F" ] || F=$B/notes/a.md; echo x > "$F"' \
    'F="$HOME/a b/../.zshrc"; [ -f "$F" ] || F="$HOME/notes/a.md"; echo x > "$F"' \
    "bash -c 'F=\"\$HOME/.zshrc\"; [ -f q ] || F=\"\$HOME/notes/a.md\"; echo x > \"\$F\"'"
  each allow "" 'D=~/notes; test -f q && D=~/notes/sub; echo x > $D/a.md' \
    'F="$HOME/notes/a.md"; [ -f "$F" ] || F="$HOME/notes/b c.md"; echo x > "$F"' \
    'T="$(mktemp -d)"; echo x > "$T/b"' 'T=$(mktemp -d); cp a.txt "${T}/b"' 'O="$(mktemp)"; echo x > "$O" 2>&1' \
    'F="$HOME/notes/$(date +%F).md"; echo x > "$F"' 'F=/tmp/out-$(date +%s).log; echo x > "$F"' \
    'D="$(cd "$(dirname "$0")" && pwd)"; echo x > "$D/a.txt"' \
    'for f in x/*.md; do out="out/$(basename "$f" .md).txt"; cat "$f" > "$out"; done'
}

@test "a link made in the command to a place that is asked, or not known, asks" {
  # shellcheck disable=SC2016 # the commands hold their own expansions
  each "ask " "" \
    'ln -s "$(echo ~/.ssh)" ~/notes/k9 && echo x > ~/notes/k9/config' 'ln -s "$X" ~/notes/k9 && echo x > ~/notes/k9/config' \
    "install -l s ~/.ssh ~/notes/k7 && echo x > ~/notes/k7/config" "install -l h ~/.zshrc ~/notes/k7 && echo x > ~/notes/k7" \
    "install -l h ../main/f ~/notes/k7" "install -l rs ../main/f ~/notes/k7" "install -lh ../main/f ~/notes/k7" \
    "install -l a ../main/f ~/notes/k7" 'cd ~; test -f q && cd notes; ln -s "$PWD/.ssh" ~/notes/k8 && echo x > ~/notes/k8/config' \
    "link ~/.zshrc ~/notes/k7 && echo x > ~/notes/k7"
  each allow "" 'ln -s "$X" sub/k' "ln -s ~/notes/a.md ~/notes/b.md"
}
