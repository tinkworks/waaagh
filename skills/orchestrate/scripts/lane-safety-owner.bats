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
    "sed -i '' 's/a/b/' ~/notes/log.md" "cp a.txt ~/notes/" "tee ~/notes/sub/x < f" \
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
    "echo x > /etc/hosts" "echo x > /opt/x" "echo x > $T/elsewhere" "cp a.txt ~" "echo x > ~/notes/../.zshrc"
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
  each "ask " "" "echo x > ~/notes/keep/f" "echo x > ~/notes/KEEP/../keep/f" "echo x > ~/tools/sdk/f"
  each allow "" "echo x > ~/notes/f"
}

@test "deletions outside the worktree still ask, a protected root is still denied" {
  each "ask " "" "rm -rf ~/notes/sub" "rm ~/notes/log.md" "mv ~/notes/log.md ~/notes/b.md"
  each "deny " "" "rm -rf ~/.ssh" "rm -rf ~" "rm -rf ~/notes/.."
}

@test "a subagent and a registered lane are denied as before" {
  each "deny " agent-1 "echo x >> ~/notes/log.md" "echo x > ~/.claude/triage/state.md" "echo x > ~/.cache/x"
  mkdir -p "$T/state/o__r"
  printf '%s\twork/1-x\t1\tsrc/\ta1\tactive\n' "$OWN" >"$T/state/o__r/lanes.tsv"
  each "deny " "" "echo x >> ~/notes/log.md" "echo x > ~/.claude/triage/state.md" "echo x > ~/.cache/x"
}
