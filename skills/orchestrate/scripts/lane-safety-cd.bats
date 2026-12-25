#!/usr/bin/env bats
# lane-safety.sh after a `cd` to a known path that may have failed (#699): the next commands are
# judged where it leads and where the shell was, and refused when either refuses them.
# Helpers: lane-safety-common.bash. Run: bats lane-safety-cd.bats

load lane-safety-common

# In a subagent's call with the checkout forbidden, git add and commit are judged too.
each() { # VERDICT CWD CMD...
  local want=$1 cwd=$2 c got; shift 2
  for c; do
    decide_as agent-1 "$c" "$cwd"
    got=allow; [ -z "$output" ] || got=$(verdict)
    [ "$got" = "$want" ] || { echo "[$c] from $cwd: expected $want, got $got: $output"; return 1; }
  done
}
setup_dirs() {
  export WAAAGH_LANE_FORBID=$MAIN
  mkdir -p "$LANE/sub" "$LANE/d" "$MAIN/src" "$T/out"
  git -C "$MAIN" worktree add -q "$T/lane2" -b lane2
}

@test "the shapes of #699 pass inside a lane" {
  setup_dirs
  each allow "$LANE" "cd $LANE && make test; git add -A && git commit -m x" \
    "cd $LANE"$'\n'"git add -A && git commit -m x" "make; cd $LANE; git add -A && git commit -m x" \
    "make; cd $LANE && make test; git add -A; rm -rf build" "make; cd $LANE/gone; rm -rf build; echo x > f" \
    "P=$LANE; cd \"\$P\" || exit 1"$'\n'"git add -A && git commit -m x" "P=$LANE; cd \"\$P\"; rm -rf build" \
    "P=$LANE; make; cd \$P/sub; echo x > f" "make; cd $LANE || echo no; rm -rf build" \
    "make; cd $LANE; echo x > f; cd $T/lane2; rm -rf build" "make; cd $LANE; git commit -m \"\$(rm -rf build)\"" \
    "make; cd $LANE; mkdir a; cd $LANE/a; rm -rf x"
}

@test "refused when the directory before the cd is protected, and when the target is (#699)" {
  setup_dirs
  each deny "$MAIN" "make; cd $LANE; git add -A" "make; cd $LANE && make test; git commit -m x" \
    "make; cd $LANE; rm -rf build" "make; cd $LANE; echo x > f" "make; cd $LANE || echo no; git reset --hard" \
    "make; P=$LANE; cd \"\$P\"; git add -A" "make; cd $LANE; echo \"\$(rm -rf src)\"" "make && cd $LANE; git add -A"
  # The refusal says where, and why the shell may be there.
  decide_as agent-1 "make; cd $LANE; git add -A" "$MAIN"
  denied "git add: $MAIN is in the orchestrator's checkout"
  denied "judged where the shell also may be, as \`cd $LANE\` (it may not have run"
  each deny "$LANE" "make; cd $T/out; rm -rf build" "make; cd $T/out; echo x > f" "make; cd $MAIN; git add -A" \
    "make; cd $HOME; rm -rf .ssh" "make; cd ~; rm -rf .ssh" "P=$T/out; cd \"\$P\"; rm -rf build" \
    "P=$MAIN; cd \"\$P\" && git add -A" "make; cd $LANE; cd $T/out; cd $LANE; rm -rf build" \
    "make; cd $T/out && cd $LANE; rm -rf build" "make; cd $T/out || cd $LANE; rm -rf build"
}

@test "cd DIR || exit leaves only DIR; set -e does not, as eval in a && list ignores it (#699)" {
  setup_dirs
  each allow "$MAIN" "make; cd $LANE || exit 1; git add -A; rm -rf build" "P=$LANE; make; cd \"\$P\" || exit 1; git add -A"
  each deny "$MAIN" "set -e; make; cd $LANE; git add -A" "set -euo pipefail"$'\n'"make"$'\n'"cd $LANE"$'\n'"rm -rf build"
  # The Bash tool's wrapping: the line goes on after a failure.
  run bash -c "eval 'set -e; false; echo went on' && true"
  [ "$output" = "went on" ]
}

@test "what else can move the shell leaves the directory unknown, as before (#699)" {
  setup_dirs
  each deny "$LANE" "make; cd $LANE; cd sub; rm -rf x" "make; cd sub; rm -rf x" "make; cd $LANE; cd -; rm -rf x" \
    "make; cd $LANE; pushd d; rm -rf x" "make; cd $LANE | cat; rm -rf x" "make; cd $LANE & rm -rf x" \
    "make; cd $LANE; command cd /; rm -rf x" "make; cd $LANE; (true); rm -rf x" "make; { cd $LANE; }; rm -rf x" \
    "if make; then cd $LANE; fi; rm -rf x" "make; cd $LANE; for i in 1 2; do rm -rf x; cd /; done" \
    "f() { cd /; }; make; cd $LANE; f; rm -rf x" "make; cd $LANE; . ./env; rm -rf x" "make; trap 'cd /' DEBUG; cd $LANE; rm -rf x" \
    "make; alias g=cd; cd $LANE; g /; rm -rf x" "make; cd $LANE; C=cd; \$C /; rm -rf x" "make; cd $LANE; $LANE/sub; rm -rf x" \
    "ln -s $T/scratch $LANE/l; cd $LANE/l; rm -rf x" "make; cd $LANE; mkdir a; cd a; rm -rf x" \
    "make; cd $LANE; mkdir -p new; cd $LANE/new; cd k; rm -rf x" \
    "make; cd /a; cd /b; cd /c; cd $LANE; cd $LANE/d; rm -rf x"
  decide_as agent-1 "make; cd $LANE; cd sub; rm -rf x"; denied "the working directory is unknown after"
}

@test "a variable is a cd target only as a recorded literal, by #645's rules (#699)" {
  setup_dirs
  each deny "$LANE" "P=$LANE; P=/; cd \"\$P\"; rm -rf x" "P=$LANE; read P; cd \"\$P\"; rm -rf x" \
    "make && P=$LANE; cd \"\$P\"; rm -rf x" "P=sub; cd \"\$P\"; rm -rf x" "cd \"\$P\"; rm -rf x" \
    "MANPATH=$LANE; manpath=(/); cd \$MANPATH; rm -rf x" "MATCH=$LANE; [[ / =~ / ]]; cd \$MATCH; rm -rf x" \
    "IFS=a; P=$LANE; cd \$P; rm -rf x" "P=$LANE; export {P,Q}=/; cd \"\$P\"; rm -rf x"
  # A value written with a $ may be quoted, or hold a $PWD of either directory: never followed.
  mkdir -p "$HOME"; ln -s "$T" "$HOME/wt"
  each deny "$MAIN" "P='\$HOME/wt/lane'; cd \"\$P\"; rm -rf src" "P=\\\$HOME/wt/lane; cd \"\$P\"; rm -rf src" \
    "Q=$LANE; P='\$Q'; cd \"\$P\"; rm -rf src" "P='~/wt/lane'; cd \"\$P\"; rm -rf src" \
    "make; cd $LANE; B=\$PWD; cd \"\$B\" || exit 1; rm -rf src"
  each allow "$LANE" "make; cd $LANE; B=\$PWD/x; rm -rf \"\$B\""
}

@test "a quoted \$NAME, one set only later and zsh's chdir are not followed (review of #939)" {
  setup_dirs
  each deny "$MAIN" "P=$LANE; cd '\$P'; rm -rf src" "P=$LANE; cd \\\$P; rm -rf src" "P=$LANE; cd '\${P}'/sub; rm -rf src" \
    "P=$LANE; cd '\$P' && git add -A"
  each allow "$MAIN" "P=$LANE; cd \$P && rm -rf src" "P=$LANE; cd \"\${P}\"/sub && rm -rf src" "P=$LANE; builtin cd \"\$P\" && rm -rf src"
  each deny "$LANE" "echo \"\$(cd \$P && rm -rf .ssh)\"; P=$LANE" "make; cd $LANE; chdir /; rm -rf etc"
}
