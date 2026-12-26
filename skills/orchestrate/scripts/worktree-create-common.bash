# Shared by worktree-create.bats and its parts worktree-create-2.bats: the suite was split so
# CI can deal its tests to several shards (#112); each part loads this and keeps its own tests.
# worktree-create.sh (#406): the WorktreeCreate / WorktreeRemove hook that puts Claude Code's own
# isolated worktrees under the .noindex lane root (wt-root.sh path NAME) and removes only those.
# Against temp repositories and a temp root. Run: bats worktree-create.bats

bats_require_minimum_version 1.5.0

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  unset ORCHESTRATE_WORKTREE_ROOT
  export HOME="$T/home" WAAAGH_WORKTREE_HOME="$T/home/worktrees.noindex"
  mkdir -p "$HOME"
  # A remote whose default branch is one commit behind the local checkout's HEAD.
  git init -q "$T/src"; git -C "$T/src" commit -q --allow-empty -m init
  git clone -q --bare "$T/src" "$T/origin.git"
  git clone -q "$T/origin.git" "$T/widget"
  M=$T/widget R=$T/home/worktrees.noindex/widget
  git -C "$M" commit -q --allow-empty -m local
}
create() { printf '{"hook_event_name":"WorktreeCreate","cwd":"%s","name":"%s"}' "${2:-$M}" "$1" | "$SCRIPTS/worktree-create.sh" create; }
# nojq_path: $T/nojq, a PATH directory with every command on PATH except jq and python.
nojq_path() {
  local d f n
  mkdir -p "$T/nojq"
  for d in ${PATH//:/ }; do
    for f in "$d"/*; do
      n=${f##*/}
      case "$n" in jq | python3* | python) continue ;; esac
      if [ -x "$f" ] && [ ! -e "$T/nojq/$n" ]; then ln -s "$f" "$T/nojq/$n"; fi
    done
  done
}
remove() { printf '{"hook_event_name":"WorktreeRemove","cwd":"%s","worktree_path":"%s"}' "$M" "$1" | "$SCRIPTS/worktree-create.sh" remove; }

# hold_branch COND: $T/xp/git, a `git` first on PATH whose `git branch` (the hook's own, via PATH)
# first marks its arrival as a file in $T/at and then waits until COND, a bash condition, holds: the
# event a test needs, not a guessed time (#796). After 20 s it gives up, leaves $T/gave-up and goes
# on. $T/xp/sleep marks $T/waiting: the hook sleeps only while another create holds its lock.
hold_branch() {
  local real slp
  real=$(git --exec-path) slp=$(command -v sleep)
  mkdir -p "$T/xp" "$T/at"
  cat >"$T/xp/git" <<EOF
#!/bin/bash
export GIT_EXEC_PATH=$real
arrived() { local f=("$T/at"/*); [[ -e "\${f[0]}" ]] && ((\${#f[@]} >= \$1)); }
if [[ "\$1" == branch || "\$3" == branch ]]; then
  : >"$T/at/\$\$"
  end=\$((SECONDS + 20))
  while :; do
    if $1; then break; fi
    if ((SECONDS >= end)); then : >"$T/gave-up"; break; fi
    "$slp" 0.05
  done
fi
exec "\$GIT_EXEC_PATH/git" "\$@"
EOF
  printf '#!/bin/bash\n: >%q\nexec %q "$@"\n' "$T/waiting" "$slp" >"$T/xp/sleep"
  chmod +x "$T/xp/git" "$T/xp/sleep"
}
# until_true CMD...: wait until CMD succeeds, for at most 20 s.
until_true() {
  local end=$((SECONDS + 20))
  while ((SECONDS < end)); do if "$@"; then return 0; fi; sleep 0.05; done
  echo "never true: $*" >&2
  return 1
}
# reached: a create is held in its `git branch`.
reached() { [ -n "$(ls -A "$T/at")" ]; }

# take_a2 MODE: $T/xp/git, a `git` first on PATH that, once, lets another actor take
# $R/a-2 (a stray file in it, so the add there fails). MODE worktree: just before the hook's
# `worktree add` of a-2. MODE branch: just before its `git branch`, and that actor also makes
# worktree-a at the base with a description config.
take_a2() {
  local real
  real=$(git --exec-path)
  mkdir -p "$T/xp"
  cat >"$T/xp/git" <<EOF
#!/bin/bash
export GIT_EXEC_PATH=$real
take() { : >"$T/xp/done"; mkdir -p "$R/a-2"; echo other >"$R/a-2/file"; }
if [[ ! -e "$T/xp/done" && "$1" == worktree && "\$3" == worktree && "\$4" == add && "\$5" == "$R/a-2" ]]; then take; fi
if [[ ! -e "$T/xp/done" && "$1" == branch && "\$3" == branch ]]; then
  take
  "\$GIT_EXEC_PATH/git" -C "$M" branch worktree-a "$(git -C "$M" rev-parse origin/HEAD)"
  "\$GIT_EXEC_PATH/git" -C "$M" config branch.worktree-a.description kept
fi
exec "\$GIT_EXEC_PATH/git" "\$@"
EOF
  chmod +x "$T/xp/git"
}

# stop_rebase DIR: leave DIR detached in a stopped rebase of its branch.
stop_rebase() {
  echo x >"$1/x"; git -C "$1" add x; git -C "$1" commit -q -m x
  run git -C "$1" rebase -x false HEAD~1
  [ "$status" -ne 0 ]
  [ -f "$(git -C "$1" rev-parse --absolute-git-dir)/rebase-merge/head-name" ]
}
