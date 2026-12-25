#!/usr/bin/env bats
# worktree-guard.sh, the PreToolUse(Bash) hook (#394): `git worktree add` and `jj workspace add`
# only below a .noindex directory, the lane root or a temp dir. Run: bats worktree-guard.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  unset ORCHESTRATE_WORKTREE_ROOT WAAAGH_LANE_TEMP
  export WAAAGH_WORKTREE_GUARD=on WAAAGH_WORKTREE_HOME="$T/home/worktrees.noindex" HOME="$T/home" TMPDIR="$T/tmp"
  mkdir -p "$T/home" "$T/tmp"
  # Temp dirs as the hook knows them, without the real /tmp (bats' own tmpdir lives there).
  export WAAAGH_LANE_TEMP="$T/tmp"
  git init -q "$T/widget"
}

# guard COMMAND [CWD]: the hook's answer to a Bash call.
guard() { jq -n --arg c "$1" --arg d "${2:-$T/widget}" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' | "${WG_SCRIPT:-$SCRIPTS/worktree-guard.sh}"; }
denied() { [ "$status" -eq 0 ] && [[ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$output")" == deny ]]; }
reason() { jq -r .hookSpecificOutput.permissionDecisionReason <<<"$output"; }
allowed() { [ "$status" -eq 0 ] && [ -z "$output" ]; }

@test "a worktree outside any .noindex directory is denied, naming the lane root path to use" {
  run guard "git worktree add ../widget-lane -b lane"
  denied
  [[ "$(reason)" == "worktree-guard: git worktree add $T/widget-lane is outside a .noindex directory, so Spotlight indexes it (#394): create it under the lane root instead, $T/home/worktrees.noindex/widget/widget-lane (wt-root.sh path widget-lane), or in a temp dir; move existing trees with wt-root.sh migrate. WAAAGH_WORKTREE_GUARD=off turns this check off." ]]
  run guard "jj workspace add --name lane ../widget-lane"
  denied
  [[ "$(reason)" == "worktree-guard: jj workspace add $T/widget-lane is outside"* ]]
}

@test "below a .noindex directory, the lane root, \$HOME's root or a temp dir is allowed" {
  run guard "git worktree add $T/home/worktrees.noindex/widget/a -b a"; allowed
  run guard "git worktree add ~/worktrees.noindex/widget/b"; allowed
  run guard 'git worktree add "$HOME/worktrees.noindex/widget/c"'; allowed
  run guard "git worktree add /Volumes/x/lanes.noindex/d"; allowed
  run guard "git worktree add --detach $T/tmp/scratch HEAD"; allowed
  run guard 'git worktree add "$TMPDIR/scratch" HEAD'; allowed
  run guard 'git worktree add "$("$SCRIPTS/wt-root.sh" path e)" -b e'; allowed
  run guard 'jj workspace add "$(wt-root.sh path f)"'; allowed
  run guard '"$SCRIPTS/wt-root.sh" add f2 -b f2 origin/main'; allowed   # SKILL.md's recipe (#670)
  ORCHESTRATE_WORKTREE_ROOT="$T/lanes" run guard "git worktree add $T/lanes/g"; allowed   # an override root, .noindex or not
}

@test "a relative path is read from the cwd, a literal cd before it and git -C" {
  mkdir -p "$T/home/worktrees.noindex/widget"
  run guard "git worktree add a" "$T/home/worktrees.noindex/widget"; allowed
  run guard "cd $T/home/worktrees.noindex/widget && git worktree add b"; allowed
  run guard "git -C $T/home/worktrees.noindex/widget worktree add ./c"; allowed
  run guard "git -C $T/widget worktree add ../../home/worktrees.noindex/widget/d" "$T"; allowed
  run guard "cd $T && git worktree add widget-e"; denied
  [[ "$(reason)" == *"git worktree add $T/widget-e is outside"* ]]
}

@test "a path through a symlink counts where it lands: .claude/worktrees linked to worktrees.noindex" {
  mkdir -p "$T/widget/.claude/worktrees.noindex"; ln -s worktrees.noindex "$T/widget/.claude/worktrees"
  run guard "git worktree add .claude/worktrees/lane -b lane"; allowed
  mkdir -p "$T/widget/.claude/plain"
  run guard "git worktree add .claude/plain/lane"; denied
}

@test "options, quotes and several commands are read as the shell would" {
  run guard "git worktree add -f --lock --reason 'held by me' -b x 'my lanes/x' HEAD"; denied
  [[ "$(reason)" == *"git worktree add $T/widget/my lanes/x is outside"* ]]
  run guard "git worktree add -- ~/worktrees.noindex/widget/y"; allowed
  run guard "git worktree add ~/worktrees.noindex/widget/z && git worktree add ../bad; echo done"; denied
  [[ "$(reason)" == *"$T/bad is outside"* && "$(reason)" != *"/z is"* ]]
  run guard $'git status\ngit worktree add ../nl'; denied
  run guard $'git worktree\tadd ../tab'; denied
  run guard $'git worktree \\\n  add ../cont'; denied
  run guard "env GIT_DIR=x git -c core.x=1 --no-pager worktree add ../env"; denied
  run guard "jj -R . workspace add -r @- --sparse-patterns full ../jj"; denied
  [[ "$(reason)" == *"jj workspace add $T/jj is outside"* ]]
}

@test "a path built from another variable or substitution is denied: the hook cannot tell where it lands" {
  run guard 'git worktree add "$WT/lane" -b lane'; denied
  [[ "$(reason)" == *'git worktree add $WT/lane: the hook cannot tell where a path built from a variable lands; spell it out under the lane root ('"$T"'/home/worktrees.noindex/widget/lane, from "$(wt-root.sh path lane)") or a temp dir'* ]]
  run guard 'git worktree add "$(pwd)/../x"'; denied
  # No HOME: ~ is unknown too, never read as /.
  HOME="" run guard "git worktree add ~/worktrees.noindex/../x"; denied
  [[ "$(reason)" == *"cannot tell where"* ]]
}

@test "a variable the same command sets to a literal is read as that literal (#700)" {
  L=$T/home/worktrees.noindex/widget
  run guard "W=$L/fix-12; git -C \"\$R\" worktree add -q \"\$W\" -b work/fix-12 origin/main"
  allowed
  run guard "W='$L'"$'\n'"git worktree add \"\${W}/a\" && echo done"
  allowed
  run guard "W=$T/elsewhere/fix-12; git -C \"\$R\" worktree add -q \"\$W\" -b work/fix-12 origin/main"
  denied
  [[ "$(reason)" == "worktree-guard: git worktree add $T/elsewhere/fix-12 is outside a .noindex directory, so Spotlight indexes it (#394): create it under the lane root instead, "* ]]
  run guard "W=$L/a; W=$T/elsewhere/b; git worktree add \"\$W\""
  denied
  [[ "$(reason)" == *"git worktree add $T/elsewhere/b is outside"* ]]
}

@test "a variable is not resolved when it may hold something else: reassigned, shell-set, not run here, quoted" {
  L=$T/home/worktrees.noindex/widget
  for c in "W=$L/a; W=\$(pwd)/x; git worktree add \"\$W\"" "W=$L/a; read -r W; git worktree add \"\$W\"" \
    "W=$L/a; W+=/b; git worktree add \"\$W\"" "W=$L/a; eval \"\$X\"; git worktree add \"\$W\"" \
    "REPLY=$L/a; git worktree add \"\$REPLY\"" "PWD=$L/a; git worktree add \"\$PWD\"" "OPTARG=$L/a; git worktree add \"\$OPTARG\"" \
    "W=$L/a git worktree add \"\$W\"" "W=$L/a | true; git worktree add \"\$W\"" "(W=$L/a); git worktree add \"\$W\"" \
    "false && W=$L/a; git worktree add \"\$W\"" "if x; then W=$L/a; fi; git worktree add \"\$W\"" \
    "\"W=$L/a\"; git worktree add \"\$W\"" "W=$L/a # x"$'\n'"git worktree add \"\$W\"" "W=~/worktrees.noindex/widget/a; git worktree add \"\$W\"" \
    "W=$L/a; git worktree add \"\$W-2\""; do
    run guard "$c"
    denied
    [[ "$(reason)" == *"cannot tell where"* ]]
  done
  # A $ that expands nothing is never read as $W: the path is the literal $W.
  run guard "W=$L/a; git worktree add '\$W'"
  denied
  run guard "W=$L/a; git worktree add \\\$W"
  denied
}

@test "a continuation line after && || or | does not run in sequence: its assignment is not trusted (#700)" {
  L=$T/home/worktrees.noindex/widget
  for op in '&&' '||' '|'; do
    run guard "W=$T/elsewhere/x; false $op"$'\n'"W=$L/a; git worktree add \"\$W\""
    denied
    [[ "$(reason)" == *"cannot tell where"* ]]
  done
  # A blank line after a plain line is still a sequence: the issue's example over several lines.
  run guard "W=$L/a"$'\n\n'"git worktree add \"\$W\" -b a"
  allowed
}

@test "a value with a redirection or any other shell character is not a literal (#700)" {
  L=$T/home/worktrees.noindex/widget
  for v in "$T/elsewhere/x>$T/z.noindex" "$T/elsewhere/x<$L" "$T/elsewhere/x>>$T/z.noindex" "$T/elsewhere/x&>$T/z.noindex" \
    "$T/elsewhere/x!$L" "$T/elsewhere/x{a,b}$L" "$T/elsewhere/x^$L"; do
    run guard "W=$v; git worktree add \"\$W\""
    denied
  done
  run guard "W=$L/a-1.2_b@c%d+e=f:g,h; git worktree add \"\$W\""
  allowed
}

@test "a command that can set a variable by a computed name, or run code later, turns resolution off (#700)" {
  L=$T/home/worktrees.noindex/widget
  E=$T/elsewhere/x
  printf 'x\n' >"$T/f"
  for c in "N=W; W=$L/a; printf -v \"\$N\" %s $E; git worktree add \"\$W\"" "N=W; W=$L/a; export \"\$N=$E\"; git worktree add \"\$W\"" \
    "N=W; W=$L/a; read -r \"\$N\" < $T/f; git worktree add \"\$W\"" "N=W; W=$L/a; : \$((\$N=1)); git worktree add \"\$W\"" \
    "N=W; W=$L/a; : \$[\$N=1]; git worktree add \"\$W\"" "N=W; W=$L/a; ((\$N=1)); git worktree add \"\$W\"" \
    "N=W; W=$L/a; let \"\$N=1\"; git worktree add \"\$W\"" "N=W; W=$L/a; declare \"\$N=$E\"; git worktree add \"\$W\"" \
    "N=W; W=$L/a; typeset \"\$N=$E\"; git worktree add \"\$W\"" "N=W; W=$L/a; readonly \"\$N=$E\"; git worktree add \"\$W\"" \
    "N=W; W=$L/a; mapfile -t \"\$N\" < $T/f; git worktree add \"\$W\"" "N=W; W=$L/a; getopts a \"\$N\"; git worktree add \"\$W\"" \
    "N=W; W=$L/a; eval \"\$N=$E\"; git worktree add \"\$W\"" "W=$L/a; source $T/f; git worktree add \"\$W\"" \
    "W=$L/a; . $T/f; git worktree add \"\$W\"" "N=W; W=$L/a; A[\$N=1]=x; git worktree add \"\$W\"" \
    "N=W; W=$L/a; [[ \$N=1 -eq 1 ]]; git worktree add \"\$W\""; do
    run guard "$c"
    denied
    [[ "$(reason)" == *"cannot tell where"* ]]
  done
}

@test "a trap, alias, function, shell option or hook before the git command turns resolution off (#700)" {
  # Not a one-letter name: bats' temp dir has a random suffix, and one ending in W before a / reads as
  # naming W, which the guard then stops trusting.
  L=$T/home/worktrees.noindex/widget
  E=$T/elsewhere/x
  for c in "trap 'WT_PATH=$E' DEBUG; WT_PATH=$L/a; git worktree add \"\$WT_PATH\"" "WT_PATH=$L/a; trap 'WT_PATH=$E' DEBUG; git worktree add \"\$WT_PATH\"" \
    "alias x='WT_PATH=$E'"$'\n'"WT_PATH=$L/a; x; git worktree add \"\$WT_PATH\"" "WT_PATH=$L/a; alias x='WT_PATH=$E'"$'\n'"x; git worktree add \"\$WT_PATH\"" \
    "f() { :; }; WT_PATH=$L/a; f; git worktree add \"\$WT_PATH\"" "WT_PATH=$L/a; f() { :; }; f; git worktree add \"\$WT_PATH\"" \
    "function f { :; }; WT_PATH=$L/a; f; git worktree add \"\$WT_PATH\"" "set -o functrace; WT_PATH=$L/a; git worktree add \"\$WT_PATH\"" \
    "WT_PATH=$L/a; setopt aliases; git worktree add \"\$WT_PATH\"" "WT_PATH=$L/a; enable -n cd; git worktree add \"\$WT_PATH\"" \
    "WT_PATH=$L/a; builtin cd .; git worktree add \"\$WT_PATH\"" "WT_PATH=$L/a; command_not_found_handler=1; git worktree add \"\$WT_PATH\"" \
    "WT_PATH=$L/a; precmd_functions=x; git worktree add \"\$WT_PATH\"" "WT_PATH=$L/a; preexec_functions=x; git worktree add \"\$WT_PATH\""; do
    run guard "$c"
    denied
    [[ "$(reason)" == *"cannot tell where"* ]]
  done
  # What runs after the git command does not matter, and plain commands between are fine.
  run guard "WT_PATH=$L/a; mkdir -p $L; git worktree add \"\$WT_PATH\" -b a && trap 'x' EXIT"
  allowed
}

@test "only known commands may run before the git command: any other turns resolution off (#700)" {
  # Not a one-letter name: bats' temp dir has a random suffix, and one ending in W before a / reads as
  # naming W, which the guard then stops trusting.
  L=$T/home/worktrees.noindex/widget
  E=$T/elsewhere/x
  for c in "{ eval \"\$N=$E\"; }" "! eval \"\$N=$E\"" "time eval \"\$N=$E\"" "if true; then eval \"\$N=$E\"; fi" \
    "while true; do eval \"\$N=$E\"; break; done" ">/dev/null eval \"\$N=$E\"" "</dev/null printf -v \"\$N\" %s $E" \
    "X=eval; \$X \"\$N=$E\"" "X=eval; \"\$X\" \"\$N=$E\"" "\$(echo eval) \"\$N=$E\"" "! export \"\$N=$E\"" \
    "{ trap \"\$N=$E\" DEBUG; }" "{ declare -n R=\"\$N\"; R=$E; }" "noglob eval \"\$N=$E\"" "nocorrect eval \"\$N=$E\"" \
    "- eval \"\$N=$E\"" "repeat 1 eval \"\$N=$E\"" "printf -v WT_PATH %s $E" "git status" "ls"; do
    run guard "WT_PATH=$L/a; N=WT_PATH; $c; git worktree add \"\$WT_PATH\""
    denied
    [[ "$(reason)" == *"cannot tell where"* ]]
  done
  run guard "WT_PATH=$L/a; N=WT_PATH; { eval \"\$N=$E\"; }; jj workspace add \"\$WT_PATH\""
  denied
  [[ "$(reason)" == *"cannot tell where"* ]]
  # Plain commands that set nothing keep it on: the issue's example, after a fetch and the like.
  for c in "git fetch -q origin" "git -C $T/widget fetch origin main" "mkdir -p $L" "true" ":" "echo start" "printf %s x" "cd $T/widget"; do
    run guard "WT_PATH=$L/fix-12; $c; git -C \"\$R\" worktree add -q \"\$WT_PATH\" -b x origin/main"
    allowed
  done
}

# Each command below puts a worktree add outside the lane root (E) in a form the hook used to miss.
@test "a redirection, keyword or modifier before git does not hide the worktree add (#782)" {
  E=$T/elsewhere/x
  for c in ">/dev/null git worktree add $E" "2>&1 git worktree add $E" "</dev/null git worktree add $E" "> $T/f git worktree add $E" \
    "&>/dev/null git worktree add $E" ">&2 git worktree add $E" "3>f 2>&1 </dev/null >>g git worktree add $E" \
    "FOO=1 >/dev/null git worktree add $E" ">/dev/null env -i git worktree add $E" "env -u X FOO=1 git worktree add $E" \
    "command -p git worktree add $E" "nohup git worktree add $E" "exec -a g git worktree add $E" \
    "if true; then git worktree add $E; fi" "! git worktree add $E" "{ git worktree add $E; }" "time -p git worktree add $E" \
    "git worktree add $E >/dev/null 2>&1" "git worktree add >/dev/null $E" "git worktree add $E &>/dev/null" "git worktree add $E 2>&1 | tail -1" \
    ">/dev/null jj workspace add $E" "git --exec-path worktree add $E"; do
    run guard "$c"
    denied
    [[ "$(reason)" == *"$E is outside"* ]]
  done
  # The redirection target is not the path, and a redirection before a good path is still fine.
  run guard ">/dev/null git worktree add ~/worktrees.noindex/widget/ok 2>&1"; allowed
  run guard "git worktree add >$T/f ~/worktrees.noindex/widget/ok"; allowed
}

@test "CDPATH, a cd or pushd the hook cannot follow, and a cd that does not move this shell (#783)" {
  mkdir -p "$T/home/worktrees.noindex/widget"
  for c in "CDPATH=$T/elsewhere; cd x; git worktree add y" "export CDPATH=$T/elsewhere; cd x && git worktree add y" \
    "env CDPATH=$T/e cd x; git worktree add y" "cdpath=($T/e); cd x; git worktree add y" "setopt cdablevars; cd x; git worktree add y" \
    'cd "$D" && git worktree add y' 'cd $D; git worktree add y' 'pushd $D >/dev/null; git worktree add y' 'cd ~root; git worktree add y' \
    'cd -; git worktree add y' 'cd; cd -; git worktree add y' 'popd; git worktree add y' 'pushd; git worktree add y' 'cd a b; git worktree add y' \
    'git -C "$D" worktree add y' "cd $T/home/worktrees.noindex/widget; cd \"\$D\"; git worktree add y"; do
    run guard "$c" "$T/home/worktrees.noindex/widget"
    denied
    [[ "$(reason)" == *"cannot tell where a relative path lands"* ]]
  done
  # An absolute path is still judged when the cwd is lost, and a ./ or ../ cd ignores CDPATH.
  run guard 'cd "$D"; git worktree add /elsewhere/z' "$T/home/worktrees.noindex/widget"; denied
  [[ "$(reason)" == *"/elsewhere/z is outside"* ]]
  run guard 'cd "$D"; git worktree add ~/worktrees.noindex/widget/z' "$T/widget"; allowed
  CDPATH=$T/elsewhere run guard "cd ./sub && git worktree add y" "$T/home/worktrees.noindex/widget"; allowed
  # A cd in a subshell, a pipeline or the background does not move the shell that runs the add.
  for c in "(cd $T/home/worktrees.noindex/widget); git worktree add y" "cd $T/home/worktrees.noindex/widget | cat; git worktree add y" \
    "cd $T/home/worktrees.noindex/widget & git worktree add y"; do
    run guard "$c" "$T/widget"
    denied
    [[ "$(reason)" == *"$T/widget/y is outside"* ]]
  done
  run guard "(cd $T/home/worktrees.noindex/widget && git worktree add y)" "$T/widget"; allowed
  run guard "cd ~/worktrees.noindex/widget && git worktree add y" "$T/widget"; allowed
  CDPATH=$T/elsewhere run guard "cd $T/home/worktrees.noindex && git worktree add widget/y" "$T/widget"; allowed
}

@test "printf %n sets a variable: it turns resolution off, like printf -v (#783)" {
  L=$T/home/worktrees.noindex/widget
  for c in "W=$L/a; printf %s%n abcdef W; git worktree add \"\$W\"" "W=$L/a; printf '%5n' W; git worktree add \"\$W\"" "W=$L/a; printf %s%ln x W; git worktree add \"\$W\""; do
    run guard "$c"
    denied
    [[ "$(reason)" == *"cannot tell where"* ]]
  done
  run guard "W=$L/a; printf %s%s x y; git worktree add \"\$W\""; allowed
}

@test "a worktree add in an eval, a shell -c body, a pipe into a shell, a substitution or a wrapper is refused with how to write it (#783)" {
  E=$T/elsewhere/x
  for c in "eval 'git worktree add $E'" "eval git worktree add $E" "bash -c 'git worktree add $E'" "sh -c \"git worktree add $E\"" "zsh -fc 'git worktree add $E'" \
    "env FOO=1 bash -c 'git worktree add $E'" "sudo sh -c 'git worktree add $E'" "echo 'git worktree add $E' | sh" "echo 'git worktree add $E' | bash -s" \
    "bash <<<'git worktree add $E'" $'bash <<EOF\ngit worktree add '"$E"$'\nEOF' $'cat <<EOF | sh\ngit worktree add '"$E"$'\nEOF' \
    "source /dev/stdin <<<'git worktree add $E'" "echo \$(git worktree add $E)" "echo \"\$(git worktree add $E)\"" "echo \`git worktree add $E\`" \
    $'cat <<EOF\n$(git worktree add '"$E"$')\nEOF' "xargs git worktree add $E" "find . -exec git worktree add $E \;" "sudo git worktree add $E" \
    "\$G worktree add $E" "\"\$(command -v git)\" worktree add $E" "git \$X worktree add $E" 'git worktree $SUB y' 'jj workspace $SUB y' \
    "git worktree add $E" ; do
    run guard "$c"
    denied
    [[ "$(reason)" == *"$E is outside"* || "$(reason)" == *"cannot read"*"write it as a plain command of its own"* ]]
  done
  run guard "trap 'git worktree add $E' EXIT"
  [[ "$(reason)" == "worktree-guard: a worktree add the hook cannot read (the body of trap): write it as a plain command of its own, git worktree add PATH (or jj workspace add PATH), with PATH spelled out under the lane root ($T/home/worktrees.noindex/widget/NAME, from \"\$(wt-root.sh path NAME)\") or a temp dir. WAAAGH_WORKTREE_GUARD=off turns this check off." ]]
}

@test "a reassigned TMPDIR, or a .. in the path, is no longer the hook's temp dir (#783)" {
  for c in 'TMPDIR=/elsewhere; git worktree add "$TMPDIR/x"' 'export TMPDIR=/elsewhere && git worktree add ${TMPDIR}/x' 'read TMPDIR <f; git worktree add $TMPDIR/x' \
    'git worktree add "${TMPDIR:=/elsewhere}/x"' 'git worktree add $TMPDIR/../x' 'git worktree add "$TMPDIR/../../x"' 'unset TMPDIR; git worktree add $TMPDIR/x' \
    'TMPDIR=/elsewhere git worktree add "$TMPDIR/x"'; do
    run guard "$c"
    denied
    [[ "$(reason)" == *"cannot tell where"* ]]
  done
  run guard 'echo "$TMPDIR" && git worktree add "$TMPDIR/ok" && git worktree add ${TMPDIR}/ok2'; allowed
}

@test "commands with no worktree add of their own stay allowed, however they mention one (#782, #783)" {
  for c in "echo 'git worktree add ../x'" "echo git worktree add ../x" "grep -rn 'worktree add' ." "grep worktree add notes.md" "git commit -m 'docs: git worktree add ../x'" \
    'git commit -m "docs: say git worktree add ../x, not git worktree add"' "printf '%s\n' 'jj workspace add ../x'" "git log --grep='worktree add'" \
    $'cat > notes.md <<EOF\ngit worktree add ../x\njj workspace add ../y\nEOF' $'cat > notes.md <<\'EOF\'\ngit worktree add ../x\n$(git worktree add ../y)\nEOF' \
    $'cat <<-EOF >notes.md\n\tgit worktree add ../x\n\tEOF' $'cat <<A <<B\ngit worktree add ../x\nA\ngit worktree add ../y\nB' \
    $'git commit -m "$(cat <<\'EOF\'\nfix: git worktree add ../x\n\nUse git worktree add under the lane root.\nEOF\n)"' \
    $'gh pr create --body "$(cat <<\'EOF\'\nRefuse git worktree add (in eval) too\nEOF\n)"' \
    "bash scripts/run.sh && git worktree list" "bash -c 'make test' && git worktree list" "sh script.sh; echo 'git worktree add ../x'" \
    "ls | grep worktree" "echo 'run \$(git worktree add ../x)'" "git worktree list | sh -c 'wc -l'" "git worktree prune" \
    "cat plan.md | grep 'worktree add'" "diff <(git worktree list) <(echo x)" "echo \"worktree add\" > notes.md" "xargs echo worktree add"; do
    run guard "$c"
    allowed
  done
}

# The table. Rows cross each way of running a command (WRAP: plain, bash -c, a subshell, a group, each
# compound, a wrapper ...) with each path (good and bad, absolute and relative, a variable) and with a
# mention that adds nothing. A good path (under the lane root or a temp dir) must be allowed wherever
# main's script allowed it; a bad one must be refused wherever main refused it. WG_REPORT=1 prints
# "verdict<TAB>expected<TAB>command" for every row instead of failing, to compare with another script
# (WG_SCRIPT=...), as the pull request did against main's.
# Rows are queued by check EXPECT CWD COMMAND and run together, eight at a time, by run_checks.
ROWS=0
check() {
  ROWS=$((ROWS + 1))
  mkdir -p "$T/rows"
  printf '%s' "$1" >"$T/rows/$ROWS.exp"; printf '%s' "$2" >"$T/rows/$ROWS.cwd"; printf '%s' "$3" >"$T/rows/$ROWS.cmd"
}
run_checks() {
  local n got bad="" cmd
  cat >"$T/row.sh" <<ROW
#!/usr/bin/env bash
jq -n --arg c "\$(cat "\$1.cmd")" --arg d "\$(cat "\$1.cwd")" '{tool_name: "Bash", tool_input: {command: \$c}, cwd: \$d}' | "${WG_SCRIPT:-$SCRIPTS/worktree-guard.sh}" >"\$1.out"
ROW
  seq 1 "$ROWS" | xargs -P 8 -I{} bash "$T/row.sh" "$T/rows/{}"
  for ((n = 1; n <= ROWS; n++)); do
    got=$(<"$T/rows/$n.out") cmd=$(<"$T/rows/$n.cmd")
    case "$got" in "") got=allow ;; *'"permissionDecision":"deny"'*) got=deny ;; *) got=weird ;; esac
    if [[ -n "${WG_REPORT:-}" ]]; then printf '%s\t%s\t%s\n' "$got" "$(<"$T/rows/$n.exp")" "$cmd" >&3
    elif [[ "$got" != "$(<"$T/rows/$n.exp")" ]]; then bad+="want $(<"$T/rows/$n.exp"), got $got: $cmd"$'\n'; fi
  done
  rm -rf "$T/rows"; ROWS=0
  [[ -z "$bad" ]] || { printf '%s' "$bad"; false; }
}
# wrap TEMPLATE COMMAND: TEMPLATE with its @ replaced by COMMAND.
wrap() { printf '%s' "${1//@/$2}"; }

@test "table: every way of running a command, crossed with good, bad, relative and variable paths and mentions (#782, #783)" {
  L=$T/home/worktrees.noindex/widget E=$T/elsewhere/x
  mkdir -p "$L"
  # Work with any command, quotes and $ included.
  ALL=('@' '(@)' '{ @; }' '{ { @; }; }' 'if true; then @; fi' 'for i in 1; do @; done' 'while true; do @; break; done' 'case x in x) @;; esac'
    '@ | cat' '@ &' 'f() { @; }; f' '2>&1 </dev/null @' 'env A=1 @' 'sudo @' 'timeout 5 @' 'xargs @'
    "bash -c '@'" "sh -c '@'" "eval '@'" "sudo bash -c '@'" "{ bash -c '@'; }")
  # Only for a command with no quote and no $.
  NOQ=('sh -c "@"' "bash -c \"bash -c '@'\"" 'eval "@"')
  local t c
  for t in "${ALL[@]}" "${NOQ[@]}"; do
    check allow "$T/widget" "$(wrap "$t" "git worktree add $L/a -b a")"
    check deny "$T/widget" "$(wrap "$t" "git worktree add $E")"
    check allow "$L" "$(wrap "$t" "git worktree add a")"
    check deny "$T/widget" "$(wrap "$t" "git worktree add y")"
    check allow "$T/widget" "$(wrap "$t" "jj workspace add $L/c")"
    check deny "$T/widget" "$(wrap "$t" "jj workspace add $E")"
    check allow "$T/widget" "$(wrap "$t" "grep -rn worktree\ add .")"
  done
  for t in "${ALL[@]}"; do
    check deny "$T/widget" "$(wrap "$t" 'git worktree add "$X/a"')"
    check deny "$T/widget" "$(wrap "$t" 'git worktree add $X')"
    check allow "$T/widget" "$(wrap "$t" 'rg "worktree add" f')"
    check allow "$T/widget" "$(wrap "$t" 'git commit -m "docs: git worktree add"')"
  done
  # A literal assignment in the same body or list is read as its value.
  for t in '@' "bash -c '@'" "sh -c '@'" "eval '@'"; do
    check allow "$T/widget" "$(wrap "$t" "W=$L/d; git -C $T/widget worktree add \$W -b d")"
    check deny "$T/widget" "$(wrap "$t" "W=$E; git -C $T/widget worktree add \$W -b d")"
  done
  run_checks
}

@test "table: a cd inside a compound, group, subshell or pipe is not believed; shapes of real commands; corpus commands before an add (#782, #783)" {
  L=$T/home/worktrees.noindex/widget E=$T/elsewhere/x
  mkdir -p "$L"
  local c
  # A cd inside a compound command, a group or a subshell, or behind a pipe or &, is not believed: a
  # relative path is refused, an absolute one is judged. D is a temp dir, where a believed cd would allow.
  D=$T/tmp
  for c in "if true; then cd $D; fi" "if [ -d $D ]; then cd $D; fi" "for i in 1; do cd $D; done" "for i in 1; do cd $D; done | cat" "for i in 1; do cd $D; done &" \
    "while true; do cd $D; break; done" "until false; do cd $D; break; done" "case x in x) cd $D;; esac" "{ { cd $D; }; } | cat" "{ cd $D; } 2>/dev/null | cat" \
    "{ cd $D; echo; } &" "(cd $D)" "(cd $D; true)" "cd $D | cat" "cd $D &" "f() { cd $D; }" "{ cd $D; } 2>/dev/null | cat" "echo | { cd $D; }"; do
    check deny "$T/widget" "$c; git worktree add y"
    check deny "$T/widget" "$c; git worktree add $E"
    check allow "$T/widget" "$c; git worktree add $L/e"
  done
  # A cd that does run here is believed, also at the start of a group that is not piped.
  check allow "$T/widget" "cd $L && git worktree add a"
  check allow "$T/widget" "{ cd $L; git worktree add a; }"
  check allow "$T/widget" "cd $T && cd $L && bash -c 'git worktree add a'"
  check deny "$T/widget" "cd $T && bash -c 'git worktree add widget-x'"
  check deny "$T/widget" "cd \"\$D\" && bash -c 'git worktree add x'"
  # Shapes of the commands sessions run, and a loop over literal words.
  check allow "$T/widget" "bash -c 'cd $T/widget && git worktree add $L/x -b x origin/main'"
  check allow "$T/widget" "bash -c 'W=$L/x; git -C $T/widget worktree add \"\$W\" -b x'"
  check allow "$T/widget" "git fetch -q origin; git worktree add $L/x -b x origin/main"
  check allow "$T/widget" "mkdir -p $L && git -C $T/widget worktree add $L/y 2>&1 | tail -3"
  check allow "$T/widget" "for l in a b; do git -C $T/widget worktree add ~/worktrees.noindex/widget/\$l; done"
  check deny "$T/widget" "for l in a b; do git -C $T/widget worktree add $T/elsewhere/\$l; done"
  check deny "$T/widget" 'for l in $LIST; do git worktree add ~/worktrees.noindex/widget/$l; done'
  check allow "$T/widget" '"$SCRIPTS/x.sh" --note "git worktree add"'
  check allow "$T/widget" "\$SCRIPTS/x.sh --note 'git worktree add'"
  check deny "$T/widget" "\$G worktree add y"
  for c in flock gtimeout arch script coproc caffeinate; do
    check allow "$T/widget" "$c git worktree add $L/w"
    check deny "$T/widget" "$c git worktree add $E"
  done
  # Everyday commands of the lane-safety corpus, run before an add under the lane root.
  CORPUS="$SCRIPTS/../../../testdata/lane-safety/corpus.tsv"
  while IFS= read -r c; do
    check allow "$T/widget" "$c; git worktree add $L/z"
  done < <(grep -v '^#' "$CORPUS" | cut -f1 | sort -u)
  run_checks
}

@test "round 3: a group, function or conditional cd is not believed; a loop variable set again is not its list; known variables in -C; mentions pass (#782, #783)" {
  L=$T/home/worktrees.noindex/widget E=$T/elsewhere/x
  mkdir -p "$L"
  local c
  for c in 'time { cd D; } | cat' 'time { cd D; } &' 'time if false; then cd D; fi' 'time for i in 1; do cd D; done | cat' '! { cd D; } | cat' \
    'function f() { cd D; }' 'function f { cd D; }' 'f() { cd D; }' 'function f () { cd D; }' 'false && { cd D; }' 'true && { cd D; }' 'false || { cd D; }' \
    '[[ -d /q ]] && { cd D; } || true' '[ -d D ] && cd D' 'false || cd D' 'true && cd D' 'false && cd D || true' 'time cd D | cat'; do
    check deny "$T/widget" "${c//D/$T/tmp}; git worktree add y"
    check deny "$T/widget" "${c//D/$T/tmp}; git worktree add $E"
    check allow "$T/widget" "${c//D/$T/tmp}; git worktree add $L/ok"
  done
  # A cd that certainly runs is believed.
  check allow "$T/widget" "cd $L && git worktree add a"
  check allow "$T/widget" "true; cd $L; git worktree add a"
  check allow "$T/widget" "true && cd $T && cd $L && git worktree add a"
  check allow "$T/widget" "time cd $L; git worktree add a"
  # A loop variable named in the loop's body, or set by a command the hook does not know, is not its list.
  for c in 'x=/elsewhere' 'read x' 'eval x=/elsewhere' 'export x=/elsewhere' 'unset x' 'printf -v x %s /elsewhere' 'declare x=/elsewhere' 'source f' 'x+=/y' 'read -r x < f'; do
    check deny "$T/widget" "for x in $L/a; do $c; git worktree add \$x; done"
    check deny "$T/widget" "for x in $L/a $L/b; do git worktree add \$x/ok; $c; git worktree add \$x/ok; done"
  done
  check allow "$T/widget" "for x in $L/a $L/b; do echo \$x; mkdir -p \$x; git worktree add \$x; done"
  check deny "$T/widget" "for x in $E; do git worktree add \$x; done"
  # A known $NAME in git -C does not turn the known variables off.
  check allow "$T/widget" "R=$T/widget; git -C \$R fetch -q origin; for l in a b; do git -C \$R worktree add $L/work-\$l -b w; done"
  check allow "$T/widget" "R=$T/widget; W=$L/w; git -C \$R fetch -q origin; git -C \$R worktree add \$W"
  check deny "$T/widget" "R=$T/widget; W=$E; git -C \$R fetch -q origin; git -C \$R worktree add \$W"
  check allow "$T/widget" "bash -c 'R=$T/widget; W=$L/w; git -C \$R fetch -q origin; git worktree add \$W'"
  check deny "$T/widget" "bash -c 'R=$T/widget; W=$E; git -C \$R fetch -q origin; git worktree add \$W'"
  check allow "$T/widget" "R=$L; git -C \$R worktree add a"
  check deny "$T/widget" "R=$T; git -C \$R worktree add widget-y"
  check deny "$T/widget" 'git -C "$UNKNOWN" worktree add y'
  # A variable that is not exported is not in a bash -c body.
  check deny "$T/widget" "W=$L; bash -c 'git worktree add \$W/x'"
  # Only mentions of an add: these pass.
  check allow "$T/widget" $'git commit -F - <<X\nworktree add: ${v} and $HOME\nX'
  check allow "$T/widget" $'cat <<X\nworktree add: $(date) done\nX'
  check allow "$T/widget" 'git $OPTS log -S"worktree add"'
  check allow "$T/widget" "git \$A commit -m 'worktree add'"
  check allow "$T/widget" 'git show "$S:worktree add"'
  check allow "$T/widget" "bash ./x.sh -c 'git worktree add ../x'"
  check allow "$T/widget" "bash x.sh --flag -c 'git worktree add ../x'"
  check allow "$T/widget" "diff <(git worktree list) <(echo worktree add)"
  check allow "$T/widget" 'echo x >|f; git worktree list'
  check allow "$T/widget" "env -i FOO=1 git log --grep='worktree add'"
  # A worktree add in a form the hook can read is judged; one it cannot is refused.
  for c in "bash -c 'git worktree add $E' _ -c x" "bash -o pipefail -c 'git worktree add $E'" "bash -lc 'git worktree add $E'" "\$SHELL -c 'git worktree add $E'" \
    "flock f -c 'git worktree add $E'" "script -qc 'git worktree add $E' /dev/null" "eval git 'worktree' add $E" "eval git \"worktree\" add $E" \
    "git worktree add>|f $E" "git worktree add >| f $E" "env -iS 'git worktree add $E'" "env -S 'git worktree add $E'" "env --chdir=/tmp git worktree add y" \
    "env -C /tmp git worktree add y" "env --chdir /tmp git worktree add y" "bash <(echo 'git worktree add $E')" "source <(echo 'git worktree add $E')" \
    ". <(echo 'git worktree add $E')" "cat <(git worktree add $E)"; do
    check deny "$T/widget" "$c"
  done
  check allow "$T/widget" "env --chdir=$L git worktree add $L/ok"
  run_checks
}

@test "round 4: a function header after time or !, and cd that only prints or cannot run, do not move the directory (#782, #783)" {
  L=$T/home/worktrees.noindex/widget
  mkdir -p "$L"
  local c
  for c in 'time f() { cd D; }' 'time -p f () { cd D; }' 'time -- f() { cd D; }' '! f() { cd D; }' 'time ! f() { cd D; }' $'time f()\n{ cd D; }' $'time f ()\n{ cd D; }' $'! f()\n{ cd D; }' \
    'time function f { cd D; }' 'command -v cd D' 'command -V cd D' 'command -pv cd D' 'env cd D' 'nohup cd D' 'exec cd D'; do
    check deny "$T/widget" "${c//D/$L}; git worktree add y"
    check allow "$T/widget" "${c//D/$T/tmp}; git worktree add $L/ok"
  done
  # A cd that does move the shell is still believed.
  check allow "$T/widget" "time cd $L; git worktree add a"
  # zsh does not move the shell for these: the directory is unknown.
  for c in 'command cd' 'command -p cd' 'builtin cd' 'builtin -- cd' 'time -p cd' 'time -- cd'; do
    check deny "$T/widget" "$c $L; git worktree add a"
    check allow "$T/widget" "$c $L; git worktree add $L/a"
  done
  # A function defined right after { is not a group.
  for c in '{ f() { cd D; }; git worktree add y; }' '{ f() { cd D; }; }; git worktree add y' '{ f () { cd D; }; }; git worktree add y' '{ time f() { cd D; }; }; git worktree add y' \
    '{ ! f() { cd D; }; }; git worktree add y' '{ { f() { cd D; }; }; }; git worktree add y' '{ f() { cd D; }; git worktree add y; } | cat' $'{ f()\n{ cd D; }; }; git worktree add y' '{ function f { cd D; }; }; git worktree add y'; do
    check deny "$T/widget" "${c//D/$L}"
  done
  run_checks
}

# What bash does to the directory (found by running each form) against what the hook believes. D is
# where the form cd's. In the first setting the shell starts outside the lane and D is the lane root:
# when the cd does not run, `git worktree add y` lands outside, and the hook must refuse. In the
# second it starts in the lane and D is outside: when the cd runs, the hook must refuse. When the hook
# cannot tell it refuses, and that is not checked here (the believed shapes are in the tables above).
@test "table: a cd in every compound form, with time, !, a pipe, &&, || and &, is believed only where bash runs it in this shell (#782, #783)" {
  L=$T/home/worktrees.noindex/widget O=$T/widget
  mkdir -p "$L"
  local -a BODY=('cd D' '{ cd D; }' '( cd D )' 'if true; then cd D; fi' 'if false; then cd D; fi' 'for i in 1; do cd D; done' 'while true; do cd D; break; done'
    'until false; do cd D; break; done' 'case x in x) cd D;; esac' 'case x in y) cd D;; esac' 'f() { cd D; }' 'f() { cd D; }; f' 'function f { cd D; }'
    'function f { cd D; }; f' 'function f() { cd D; }' 'function f() { cd D; }; f' $'function f\n{ cd D; }' $'function f\n{ cd D; }; f' $'f()\n{ cd D; }' $'f()\n{ cd D; }; f' '{ { cd D; }; }' '{ ( cd D ); }' '( { cd D; } )' 'if true; then { cd D; }; fi' 'for i in 1; do (cd D); done')
  local -a CONN=('BODY; TAIL' 'BODY | cat; TAIL' 'BODY & TAIL' 'false && BODY; TAIL' 'true && BODY; TAIL' 'false || BODY; TAIL' 'true || BODY; TAIL'
    'BODY && true; TAIL' 'BODY || true; TAIL' 'BODY && TAIL' 'time BODY; TAIL' '! BODY; TAIL' 'time -p BODY; TAIL' 'time -p BODY | cat; TAIL' 'time -- BODY; TAIL' 'time -p -- BODY & TAIL')
  local body conn form real start dir moved
  for body in "${BODY[@]}"; do
    for conn in "${CONN[@]}"; do
      for setting in out-in in-out; do
        if [[ "$setting" == out-in ]]; then start=$O dir=$L; else start=$L dir=$O; fi
        form=${conn//BODY/${body//D/$dir}}
        real=$(cd "$start" && bash -c "${form//TAIL/pwd -P}" 2>/dev/null | tail -1) || true
        moved=no; [[ "$real" == "$dir" ]] && moved=yes
        # out-in: refuse unless the cd ran here. in-out: refuse when it ran here.
        if [[ "$setting" == out-in && "$moved" == no ]] || [[ "$setting" == in-out && "$moved" == yes ]]; then
          check deny "$start" "${form//TAIL/git worktree add y}"
        fi
      done
    done
  done
  run_checks
}

@test "the hook gives the same answers under errexit, nounset and pipefail in SHELLOPTS (what the coverage run sets)" {
  L=$T/home/worktrees.noindex/widget E=$T/elsewhere/x
  mkdir -p "$L"
  for c in "bash -c 'git worktree add $E'" "W=$E; git worktree add \"\$W\"" "for l in a b; do git worktree add $T/elsewhere/\$l; done" "false || cd $L; git worktree add y"; do
    run bash -c 'jq -n --arg c "$1" --arg d "$2" "{tool_input: {command: \$c}, cwd: \$d}" | env SHELLOPTS=errexit:errtrace:functrace:nounset:pipefail "$3"' _ "$c" "$T/widget" "${WG_SCRIPT:-$SCRIPTS/worktree-guard.sh}"
    denied
  done
  run bash -c 'jq -n --arg c "$1" --arg d "$2" "{tool_input: {command: \$c}, cwd: \$d}" | env SHELLOPTS=errexit:errtrace:functrace:nounset:pipefail "$3"' _ "mkdir -p $L; for l in a; do git worktree add $L/\$l; done; bash -c 'git worktree add $L/b'; bash --version; git worktree add $L/c" "$T/widget" "${WG_SCRIPT:-$SCRIPTS/worktree-guard.sh}"
  allowed
}

@test "other commands, other worktree subcommands and quoted mentions pass untouched" {
  for c in "echo hi" "git worktree list" "git worktree remove ../x" "git worktree move a b" "git status" \
    "echo 'git worktree add ../x'" "grep -r 'worktree add' ." "jj workspace list" "ls /workspaces"; do
    run guard "$c"; allowed
  done
}

@test "off when asked, by default off the Mac, and a malformed payload is allowed" {
  WAAAGH_WORKTREE_GUARD=off run guard "git worktree add ../x"; allowed
  if [[ "$OSTYPE" == darwin* ]]; then
    WAAAGH_WORKTREE_GUARD="" run guard "git worktree add ../x"; denied
  else
    WAAAGH_WORKTREE_GUARD="" run guard "git worktree add ../x"; allowed
  fi
  run bash -c 'echo "not json worktree" | "$0"' "$SCRIPTS/worktree-guard.sh"; allowed
  run bash -c ': | "$0"' "$SCRIPTS/worktree-guard.sh"; allowed
  run "$SCRIPTS/worktree-guard.sh" --bogus </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *usage:* ]]
  run "$SCRIPTS/worktree-guard.sh" -h </dev/null
  [ "$status" -eq 0 ] && [[ "$output" == *"Spotlight skips"* ]]
}

@test "timing: a Bash call that names no worktree costs only the shell start (no jq); a match is judged quickly" {
  # A cwd that says "workspaces" (and a command that mentions a worktree) must not cost a jq call.
  mkdir -p "$T/workspaces/app"
  printf '{"tool_name":"Bash","tool_input":{"command":"make test; git worktree list"},"cwd":"%s"}' "$T/workspaces/app" >"$T/plain.json"
  mkdir -p "$T/bin"; printf '#!/bin/sh\necho jq >>"%s/jq-calls"\nexit 1\n' "$T" >"$T/bin/jq"; chmod +x "$T/bin/jq"
  # The property is the jq stub's silence; the time bounds only catch a gross slowdown. They scale
  # with what 50 bare bash starts cost right now, so a loaded host (load 60 in #547) moves both.
  s=$SECONDS
  for _ in $(seq 1 50); do bash -c : </dev/null; done
  base=$((SECONDS - s))
  s=$SECONDS
  for _ in $(seq 1 50); do PATH="$T/bin:$PATH" "$SCRIPTS/worktree-guard.sh" <"$T/plain.json" >/dev/null; done
  (( SECONDS - s <= 3 + 3 * base ))   # 50 calls; measured about 6 ms each (a bare bash start is about 4)
  [ ! -e "$T/jq-calls" ]
  s=$SECONDS
  for _ in $(seq 1 10); do guard "git worktree add ../x -b x" >/dev/null; done
  (( SECONDS - s <= 4 + 10 * base ))   # 10 judged calls; measured 40-50 ms each
}

@test "the plugin registers it on Bash calls with a short timeout, next to lane-safety" {
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  jq -e '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[]
    | select(.type == "command" and .command == "${CLAUDE_PLUGIN_ROOT}/skills/orchestrate/scripts/worktree-guard.sh" and .timeout <= 5)' "$ROOT/hooks/hooks.json" >/dev/null
  jq -e '.hooks.PreToolUse[].hooks[] | select(.command | endswith("/lane-safety-hook.sh"))' "$ROOT/hooks/hooks.json" >/dev/null
}
