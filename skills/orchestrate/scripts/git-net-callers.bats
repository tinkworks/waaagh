#!/usr/bin/env bats
# The scripts that make commits, and git-net.sh for a commit run by hand (#809): with an SSH agent that
# stopped answering, or a signature nobody gives, each one says so soon and leaves nothing half done.
# Run: bats git-net-callers.bats

load git-net-agent-common.bash

# hung: from here on commits are signed with SSH, everywhere, and the agent never answers.
hung() {
  agent a hang
  export SSH_AUTH_SOCK="$S/a"
  sign_everywhere
}
sign_everywhere() {
  git config --global gpg.format ssh
  git config --global commit.gpgsign true
  git config --global user.signingkey "ssh-ed25519 AAAA"
}
# two DIR: DIR/up.git (bare), DIR/w (a checkout of branch lane) and DIR/m (of main), diverged.
two() {
  git init -q --bare -b main "$1/up.git"
  git clone -q "$1/up.git" "$1/m" 2>/dev/null
  echo one >"$1/m/a"; git -C "$1/m" add a; git -C "$1/m" commit -qm init; git -C "$1/m" push -q origin HEAD:main
  git clone -q "$1/up.git" "$1/w" 2>/dev/null
  git -C "$1/w" switch -q -c lane
  echo lane >"$1/w/b"; git -C "$1/w" add b; git -C "$1/w" commit -qm lane
  echo main >"$1/m/c"; git -C "$1/m" add c; git -C "$1/m" commit -qm main; git -C "$1/m" push -q origin HEAD:main
  git -C "$1/w" fetch -q origin
}
clean_at() { [ "$(git -C "$1" rev-parse HEAD)" = "$2" ] && [ -z "$(git -C "$1" status --porcelain)" ] && [ ! -e "$1/.git/MERGE_HEAD" ]; }

@test "a merge or rebase that will sign asks the agent first; one that makes no commit does not" {
  two "$T"
  head=$(git -C "$T/w" rev-parse HEAD)
  hung
  for op in "merge -q --no-edit -m x origin/main" "merge -q --no-edit -s ort -X ours origin/main" "rebase -q origin/main"; do
    # shellcheck disable=SC2086  # words
    run net -C "$T/w" $op
    [ "$status" -eq 124 ]
    [[ "$output" == "orch_git_net: agent-not-answering: "*"git ${op%% *} was not run."* ]]
    clean_at "$T/w" "$head"
  done
  [ ! -e "$T/sign-calls" ]
  # Up to date, a fast-forward, no commit asked for, signing off: git runs.
  run net -C "$T/w" merge -q HEAD~1
  [ "$status" -eq 0 ]
  run net -C "$T/w" merge -q --no-commit origin/main
  [ "$status" -eq 0 ]
  run net -C "$T/w" merge --abort
  [ "$status" -eq 0 ]
  clean_at "$T/w" "$head"
  git -C "$T/w" switch -q -c behind HEAD~1
  run net -C "$T/w" merge -q --no-ff --no-edit origin/main
  [ "$status" -eq 124 ]
  run net -C "$T/w" merge -q --no-edit origin/main
  [ "$status" -eq 0 ]
  [ "$(git -C "$T/w" rev-parse HEAD)" = "$(git -C "$T/w" rev-parse origin/main)" ]
  git -C "$T/w" switch -q lane
  run net -C "$T/w" merge -q --no-edit --no-gpg-sign origin/main
  [ "$status" -eq 0 ]
  [ ! -e "$T/sign-calls" ]
}

@test "a signed merge nobody approves ends at the limit; one that landed before its post-merge hook says so" {
  two "$T"
  sign_everywhere
  agent a keys
  export SSH_AUTH_SOCK="$S/a" ORCHESTRATE_GIT_NET_TIMEOUT=2
  touch "$T/slow"
  run net -C "$T/w" merge -q --no-edit origin/main
  [ "$status" -eq 124 ]
  [[ "$output" == *"timed-out after 2s"*"approval-pending: "* ]]
  git -C "$T/w" merge --abort
  rm "$T/slow"
  mkdir "$T/hooks"
  printf '#!/bin/sh\nexec sleep 30\n' >"$T/hooks/post-merge"; chmod +x "$T/hooks/post-merge"
  git -C "$T/w" config core.hooksPath "$T/hooks"
  run net -C "$T/w" merge -q --no-edit origin/main
  [ "$status" -eq 0 ]
  [[ "$output" == "orch_git_net: commit-landed: "*"(a post-merge hook)"* ]]
  git -C "$T/w" rev-parse -q --verify HEAD^2
}

@test "git-net.sh: a commit, fetch or ls-remote by hand has the guard; anything else is refused" {
  sign_with_ssh
  printf 'by hand\n' | "$SCRIPTS/git-net.sh" -C "$CO" commit -q --allow-empty -F -
  [ "$(subject)" = "by hand" ]
  echo x >"$CO/x"; git -C "$CO" add x
  run "$SCRIPTS/git-net.sh" -C "$CO" --literal-pathspecs commit -qm literal -- x
  [ "$status" -eq 0 ]
  [ "$(subject)" = literal ]
  agent a hang
  export SSH_AUTH_SOCK="$S/a"
  for op in "commit -q --allow-empty -m lost" "fetch -q origin" "ls-remote origin"; do
    # shellcheck disable=SC2086  # words
    run "$SCRIPTS/git-net.sh" -C "$CO" $op
    [ "$status" -eq 124 ]
    [[ "$output" == "orch_git_net: agent-not-answering: "*"git ${op%% *} was not run."* ]]
  done
  [ "$(subject)" = literal ]
  for args in "" "commit -m x" "-C rel commit" "-C $CO" "-C $CO reset --hard" "-C $CO -c a.b=c commit" "-C $CO push origin HEAD"; do
    # shellcheck disable=SC2086  # words
    run "$SCRIPTS/git-net.sh" $args
    [ "$status" -eq 2 ]
    [[ "$output" == "git-net.sh: "* ]]
  done
  [[ "$output" == *push-verify.sh* ]]
}

# store: the state store's checkout $T/st, with one row already pushed.
store() {
  git init -q --bare -b main "$T/store.git"
  git clone -q "$T/store.git" "$T/st" 2>/dev/null
  git -C "$T/st" commit -q --allow-empty -m init; git -C "$T/st" push -q origin HEAD:main
  st journal --actor a --action first --push
}
st() { "$SCRIPTS/travel-store.sh" "$@" --store "$T/st" --repo o/r; }

@test "travel-store.sh: a lease that could not be committed is not left in the folder" {
  store
  head=$(git -C "$T/st" rev-parse HEAD)
  hung
  run st lease take --holder h1
  [ "$status" -eq 3 ]
  [[ "$output" == *"agent-not-answering: "*"git commit was not run."*"travel-store.sh: the commit failed; nothing was changed" ]]
  clean_at "$T/st" "$head"
  # The first command for a repository: its new folder goes too.
  run "$SCRIPTS/travel-store.sh" lease take --holder h1 --store "$T/st" --repo o/new
  [ "$status" -eq 3 ]
  clean_at "$T/st" "$head"
  [ ! -e "$T/st/o__new/LEASE" ]
  git config --global commit.gpgsign false
  run st lease take --holder h2
  [ "$status" -eq 0 ]
  [[ "$output" == "taken by h2 "* ]]
}

@test "travel-store.sh: what a pass wrote stays when it cannot be committed, and goes with the next command" {
  store
  hung
  echo 1 >"$T/st/o__r/state-file"
  for c in "push" "journal --actor a --action second"; do
    # shellcheck disable=SC2086  # words
    run st $c
    [ "$status" -eq 3 ]
    [[ "$output" == *"the changes under o__r stay for the next command to commit" ]]
  done
  git config --global commit.gpgsign false
  run st push
  [ "$status" -eq 0 ]
  [ "$(git -C "$T/st" show origin/main:o__r/state-file)" = 1 ]
  [ "$(git -C "$T/st" show origin/main:o__r/journal.tsv | grep -c second)" -eq 1 ]
}

@test "travel-store.sh: a rebase stopped by the agent is not called a conflict, and keeps the commits" {
  store
  st journal --actor a --action local
  git clone -q "$T/store.git" "$T/other" 2>/dev/null
  git -C "$T/other" commit -q --allow-empty -m theirs; git -C "$T/other" push -q origin HEAD:main
  head=$(git -C "$T/st" rev-parse HEAD)
  hung
  run st mode
  [ "$status" -eq 3 ]
  [[ "$output" == *"agent-not-answering: "*"git rebase was not run."*"though nothing conflicts"* ]]
  clean_at "$T/st" "$head"
  git config --global commit.gpgsign false
  run st mode
  [ "$output" = local ]
}

@test "regen-merge.sh and registry-merge.sh: a merge commit the agent stops is aborted and says why, exit 7" {
  two "$T"
  head=$(git -C "$T/w" rev-parse HEAD)
  hung
  for s in "regen-merge.sh" "registry-merge.sh --repo o/r"; do
    # shellcheck disable=SC2086  # words
    run "$SCRIPTS/"$s --worktree "$T/w" --base main
    [ "$status" -eq 7 ]
    [[ "${lines[${#lines[@]}-1]}" == "stopped: the merge commit failed: orch_git_net: agent-not-answering: "*"; merge aborted" ]]
    clean_at "$T/w" "$head"
  done
}
