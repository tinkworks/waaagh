# Shared by approval-refresh.bats and its parts approval-refresh-2.bats: the suite was split so
# CI can deal its tests to several shards (#112); each part loads this and keeps its own tests.
# approval-refresh.sh (#441): refresh an approval-file gate's approvals after the base moved. Real
# temp git repos (an origin, a clone, PR head and base branches); gh is a stub that answers the one
# PR read. Run: bats approval-refresh.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  load test_helper
  hermetic_git
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_READ_SLEEP=0 WAAAGH_WORKTREE_HOME="$T/wts" PATH="$T/bin:$PATH"
  unset ORCHESTRATE_WORKTREE_ROOT
  STATE="$ORCHESTRATE_STATE_DIR/o__r"; mkdir -p "$STATE" "$T/bin"
  git init -q --bare "$T/origin.git"
  git clone -q "$T/origin.git" "$T/clone" 2>/dev/null
  git -C "$T/clone" checkout -q -b main
  printf 'one\n' >"$T/clone/a.txt"
  git -C "$T/clone" add a.txt; git -C "$T/clone" commit -q -m base
  git -C "$T/clone" push -q origin main
  git -C "$T/clone" checkout -q -b feat
  mkdir "$T/clone/approvals"; printf '{}\n' >"$T/clone/approvals/list.json"
  git -C "$T/clone" add -A; git -C "$T/clone" commit -q -m feat
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  # The base moves on after the PR was approved.
  printf 'two\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "base moves"
  git -C "$T/clone" push -q origin main
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "api repos/o/r/pulls/7 --jq "*) printf 'open\tfeat\tmain\t%s\to/r\n' "$(cat "$SHAFILE")" ;;
  "api repos/o/r/pulls/8 --jq "*) printf 'open\tfeat\tmain\t%s\tother/fork\n' "$(cat "$SHAFILE")" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$T/bin/gh"
  git -C "$T/clone" rev-parse origin/feat >"$T/sha"
  export SHAFILE="$T/sha"
  # Stub scripts (pr-claim.sh in one test) and a spectra that sees no process in any worktree.
  mkdir "$T/stubs"
  export ORCHESTRATE_SCRIPTS_DIR="$T/stubs"
  stub_spectra
  : >"$T/spectra-cwds"
  printf 'APPROVE_CMD=%s\nAPPROVALS_FILE=approvals/list.json\n' "'cat $T/out.json'" >"$STATE/approval-refresh.env"
  WT="$T/wts/clone/approval-refresh-7"
}
# A rerun reuses the worktree, which must be back at the PR head (the refresh was not pushed).
rewind() { git -C "$WT" reset -q --hard "$(cat "$T/sha")"; }
ar() { run "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" "$@"; }

# The lock (#502) is a kernel flock on <git dir>/approval-refresh.flock.
GD_REL=.git/worktrees/approval-refresh-7

# git_hook GLOB ACTION: a git first on PATH that runs the shell ACTION once, before the real git, at
# the first call whose arguments match GLOB once $T/armed exists (the approve command creates it).
git_hook() {
  local real; real=$(type -P git)
  cat >"$T/bin/git" <<EOF
#!/usr/bin/env bash
if [[ -e "$T/armed" && ! -e "$T/fired" && "\$*" == $1 ]]; then : >"$T/fired"; $2; fi
exec "$real" "\$@"
EOF
  chmod +x "$T/bin/git"
}

# #491, models/approval-refresh-rollback: a lane acting in the worktree between the run's git commands.
# These arm git_hook before the run, so it fires at the first matching git call of the script.
