#!/usr/bin/env bats
# worktree-create.bats, part 2 of 2 (split for CI shards, #112; every test keeps its name). Helpers: worktree-create-common.bash.

load worktree-create-common

@test "create never prunes or drops a registration; one at its path, even stale, sends it to -N" {
  mkdir -p "$T/ext"
  git -C "$M" worktree add -q -b lane-ext "$T/ext/lane"
  echo staged >"$T/ext/lane/f"; git -C "$T/ext/lane" add f
  mv "$T/ext/lane" "$T/ext/away"
  run --separate-stderr create foo
  [ "$status" -eq 0 ]
  mv "$T/ext/away" "$T/ext/lane"
  run git -C "$T/ext/lane" status --porcelain
  [ "$status" -eq 0 ]
  [[ "$output" == *"A  f"* ]]
  # A lane in the shared root whose directory is away for a moment: its registration stays, and
  # comes back whole with it.
  mkdir -p "$R"
  git -C "$M" worktree add -q -b lane-zz "$R/zz"
  echo staged >"$R/zz/g"; git -C "$R/zz" add g
  mv "$R/zz" "$T/zz-away"
  run --separate-stderr create zz
  [ "$status" -eq 0 ]
  [ "$output" = "$R/zz-2" ]
  list=$(git -C "$M" worktree list --porcelain)
  [[ "$list" == *"worktree $R/zz"$'\n'* ]]
  mv "$T/zz-away" "$R/zz"
  run git -C "$R/zz" status --porcelain
  [[ "$output" == *"A  g"* ]]
  [ "$(git -C "$R/zz" symbolic-ref --short HEAD)" = lane-zz ]
}

@test "a bare repository with linked worktrees: create and remove both work" {
  git clone -q --bare "$T/origin.git" "$T/bare.git"
  git -C "$T/bare.git" worktree add -q "$T/bw" main
  B=$T/home/worktrees.noindex/bare
  run --separate-stderr create bx "$T/bw"
  [ "$status" -eq 0 ]
  [ "$output" = "$B/bx" ]
  run --separate-stderr remove "$B/bx"
  [ "$status" -eq 0 ]
  [ ! -e "$B/bx" ]
  run git -C "$T/bare.git" show-ref --verify --quiet refs/heads/worktree-bx
  [ "$status" -ne 0 ]
  # The bare repository's own linked worktree is not ours: it is on main.
  run --separate-stderr remove "$T/bw"
  [ "$status" -eq 0 ]
  [ -d "$T/bw" ]
}

@test "the main checkout is never handed out as the worktree, even on worktree-<name>" {
  git -C "$M" checkout -q -b worktree-mm
  run --separate-stderr create mm
  [ "$output" != "$M" ]
  [ "$(git -C "$M" symbolic-ref --short HEAD)" = worktree-mm ]
}

@test "two creates of one name at once: both print the same worktree" {
  for k in 1 2 3 4; do create race >"$T/out$k" 2>/dev/null & done
  wait
  for k in 1 2 3 4; do [ "$(cat "$T/out$k")" = "$R/race" ]; done
  [ "$(git -C "$R/race" symbolic-ref --short HEAD)" = worktree-race ]
}

@test "a create that loses the branch race waits for the winner's tree and reuses it (#611)" {
  # Widen the window git leaves between making worktree-<name> and registering the tree: a `git`
  # first on PATH slows the `git branch` the hook runs to make worktree-<name>, after it succeeds.
  # Unlocked, each loser's add fails on the existing branch, finds no tree to reuse and prints nothing.
  local real
  real=$(git --exec-path)
  mkdir -p "$T/xp"
  printf '#!/bin/bash\nexport GIT_EXEC_PATH=%q\nif [[ "$1" == branch || "$3" == branch ]]; then sleep 0.5; "$GIT_EXEC_PATH/git" "$@" || exit; sleep 2; exit 0; fi\nexec "$GIT_EXEC_PATH/git" "$@"\n' "$real" >"$T/xp/git"
  chmod +x "$T/xp/git"
  for k in 1 2 3; do PATH=$T/xp:$PATH create slow >"$T/out$k" 2>/dev/null & done
  wait
  for k in 1 2 3; do [ "$(cat "$T/out$k")" = "$R/slow" ]; done
  [ "$(git -C "$R/slow" symbolic-ref --short HEAD)" = worktree-slow ]
  [ ! -L "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)/waaagh-worktree-create.slow.lock" ]
}

@test "a -N fallback and a create of that literal -N name at once both succeed, apart (#614)" {
  # Path `a` is taken, so create a falls back to a-2, the path a create of the name a-2 wants.
  # Unlocked, one add fails on the other's index.lock, and the failed add removes the other's tree.
  # Whichever makes its branch first is held until the other waits for its lock, or (unlocked) is
  # there too.
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  hold_branch "[[ -e '$T/waiting' ]] || arrived 2"
  PATH=$T/xp:$PATH create a >"$T/outa" 2>"$T/erra" & local pa=$!
  PATH=$T/xp:$PATH create a-2 >"$T/outb" 2>"$T/errb" & local pb=$!
  local ra=0 rb=0
  wait "$pa" || ra=$?
  wait "$pb" || rb=$?
  [ ! -e "$T/gave-up" ]
  [ "$ra" -eq 0 ]
  [ "$rb" -eq 0 ]
  [ -n "$(cat "$T/outa")" ]
  [ "$(cat "$T/outa")" != "$(cat "$T/outb")" ]
  [ "$(git -C "$(cat "$T/outa")" symbolic-ref --short HEAD)" = worktree-a ]
  [ "$(git -C "$(cat "$T/outb")" symbolic-ref --short HEAD)" = worktree-a-2 ]
  [ "$(git -C "$M" branch --list 'worktree-*' --format='%(refname:short)' | sort | tr '\n' ' ')" = "worktree-a worktree-a-2 " ]
  [ "$(cat "$R/a/file")" = stray ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a -N fallback never deadlocks against a create of its own -N name, and leaves no lock (#614)" {
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  # a-2 holds its lock, in its `git branch`, until a waits for that lock.
  hold_branch "[[ -e '$T/waiting' ]] || arrived 2"
  PATH=$T/xp:$PATH create a-2 >"$T/outb" 2>/dev/null & local pb=$!
  until_true reached
  SECONDS=0
  PATH=$T/xp:$PATH create a >"$T/outa" 2>/dev/null & local pa=$!
  local ra=0 rb=0
  wait "$pa" || ra=$?
  wait "$pb" || rb=$?
  [ -e "$T/waiting" ]
  [ ! -e "$T/gave-up" ]
  [ "$ra" -eq 0 ]
  [ "$rb" -eq 0 ]
  [ "$SECONDS" -lt 30 ]
  [ "$(cat "$T/outb")" = "$R/a-2" ]
  [ "$(cat "$T/outa")" = "$R/a-3" ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a -N fallback whose add loses the path to another actor retries at the next -N (#614)" {
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  take_a2 worktree
  PATH=$T/xp:$PATH run --separate-stderr create a
  [ "$status" -eq 0 ]
  [ "$output" = "$R/a-3" ]
  [ "$(git -C "$R/a-3" symbolic-ref --short HEAD)" = worktree-a ]
  [ "$(cat "$R/a-2/file")" = other ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a worktree-<name> branch another actor made is kept when the -N retry runs (#614)" {
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  take_a2 branch
  PATH=$T/xp:$PATH run --separate-stderr create a
  [ "$status" -eq 0 ]
  [ "$output" = "$R/a-3" ]
  [ "$(git -C "$R/a-3" symbolic-ref --short HEAD)" = worktree-a ]
  [ "$(git -C "$M" config branch.worktree-a.description)" = kept ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a 160-character name and its -N take two different locks (#614)" {
  local name ra=0
  name=$(printf 'x%.0s' $(seq 1 160))
  mkdir -p "$R/$name"; echo stray >"$R/$name/file"
  hold_branch "[[ -e '$T/go' ]]"
  PATH=$T/xp:$PATH create "$name" >"$T/outa" 2>/dev/null & local pa=$!
  until_true reached
  local locks
  locks=$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*' | wc -l | tr -d ' ')
  : >"$T/go"
  [ "$locks" = 2 ]
  wait "$pa" || ra=$?
  [ "$ra" -eq 0 ]
  [ "$(cat "$T/outa")" = "$R/$name-2" ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a single create whose path is taken still gets -2 (#614)" {
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  run --separate-stderr create a
  [ "$status" -eq 0 ]
  [ "$output" = "$R/a-2" ]
  [ "$(git -C "$R/a-2" symbolic-ref --short HEAD)" = worktree-a ]
  [ "$(git -C "$M" branch --list 'worktree-*' --format='%(refname:short)')" = worktree-a ]
}

@test "a lock left by a create that is gone is taken over" {
  local lock
  lock=$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)/waaagh-worktree-create.stale.lock
  # A PID no process has: a child that has exited.
  sh -c 'exit 0' & local dead=$!
  wait "$dead"
  ln -s "$dead" "$lock"
  run --separate-stderr create stale
  [ "$status" -eq 0 ]
  [ "$output" = "$R/stale" ]
  [ ! -L "$lock" ]
}

@test "a live create's lock renamed mid-takeover is put back, and the create still succeeds" {
  # The window the review found: this create reads a dead owner, and before its rename another
  # create takes the stale lock over and makes its own. An mv shim makes that interleaving: on the
  # takeover rename it first swaps in a lock of a live process, as that other create would.
  local lock common realmv apid kpid
  common=$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)
  lock=$common/waaagh-worktree-create.mid.lock
  sh -c 'exit 0' & local dead=$!
  wait "$dead"
  ln -s "$dead" "$lock"
  sleep 30 & apid=$!
  realmv=$(command -v mv)
  mkdir -p "$T/mvbin"
  printf '#!/bin/bash\nif [[ "$2" == *.lock.stale.* ]] && mkdir %q 2>/dev/null; then rm -f "$1"; ln -s %q "$1"; fi\nexec %q "$@"\n' \
    "$T/swapped" "$apid" "$realmv" >"$T/mvbin/mv"
  chmod +x "$T/mvbin/mv"
  # The other create finishes a second after the swap: what holds the lock then is recorded, and
  # it ends (at most 30 s on, sleep 30 ends by itself).
  (for _ in $(seq 300); do if [ -d "$T/swapped" ]; then break; fi; sleep 0.1; done
    sleep 1; readlink "$lock" >"$T/seen" || true; kill "$apid") & kpid=$!
  PATH="$T/mvbin:$PATH" run --separate-stderr create mid
  wait "$kpid" || true
  [ "$status" -eq 0 ]
  [ "$output" = "$R/mid" ]
  [ -d "$T/swapped" ]
  [ "$(cat "$T/seen")" = "$apid" ]
  [ ! -L "$lock" ]
  [ -z "$(find "$common" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a lock that names no owner is taken over once it is a few seconds old" {
  local lock
  lock=$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)/waaagh-worktree-create.orphan.lock
  mkdir "$lock"
  touch -t 202001010000 "$lock"
  SECONDS=0
  run --separate-stderr create orphan
  [ "$status" -eq 0 ]
  [ "$output" = "$R/orphan" ]
  [ ! -e "$lock" ]
  [ "$SECONDS" -lt 30 ]
}

@test "creates of different names do not wait on each other" {
  # Each create is held in its `git branch` until all three are there: in turn, the first gives up.
  local k
  hold_branch "arrived 3"
  for k in 1 2 3; do PATH=$T/xp:$PATH create "par$k" >"$T/out$k" 2>/dev/null & done
  wait
  [ ! -e "$T/gave-up" ]
  [ ! -e "$T/waiting" ]
  for k in 1 2 3; do [ "$(cat "$T/out$k")" = "$R/par$k" ]; done
}

@test "remove takes the trees create put in .claude/worktrees for bare, submodule and separate-git-dir layouts" {
  export WAAAGH_WORKTREE_HOOK=off
  # Bare plus a linked worktree.
  git clone -q --bare "$T/origin.git" "$T/bare.git"
  git -C "$T/bare.git" worktree add -q "$T/bw" main
  run --separate-stderr create b1 "$T/bw"
  [ "$status" -eq 0 ]
  [ "$output" = "$T/bw/.claude/worktrees/b1" ]
  run --separate-stderr remove "$output"
  [ "$status" -eq 0 ]
  [ ! -e "$T/bw/.claude/worktrees/b1" ]
  # --separate-git-dir.
  git init -q --separate-git-dir "$T/sep.git" "$T/sep"; git -C "$T/sep" commit -q --allow-empty -m s
  run --separate-stderr create s1 "$T/sep"
  [ "$status" -eq 0 ]
  [ "$output" = "$T/sep/.claude/worktrees/s1" ]
  run --separate-stderr remove "$output"
  [ "$status" -eq 0 ]
  [ ! -e "$T/sep/.claude/worktrees/s1" ]
  # A submodule checkout.
  git init -q "$T/sub"; git -C "$T/sub" commit -q --allow-empty -m sub
  git -C "$M" -c protocol.file.allow=always submodule add -q "$T/sub" sm
  run --separate-stderr create m1 "$M/sm"
  [ "$status" -eq 0 ]
  [ "$output" = "$M/sm/.claude/worktrees/m1" ]
  run --separate-stderr remove "$output"
  [ "$status" -eq 0 ]
  [ ! -e "$M/sm/.claude/worktrees/m1" ]
}

@test "a tree stopped mid-rebase of worktree-<name> is reused, in the lane root and at the default location" {
  create rb >/dev/null
  stop_rebase "$R/rb"
  run --separate-stderr create rb
  [ "$status" -eq 0 ]
  [ "$output" = "$R/rb" ]
  WAAAGH_WORKTREE_HOOK=off create rd >/dev/null
  stop_rebase "$M/.claude/worktrees/rd"
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create rd
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/rd" ]
}

@test "at the default location any valid worktree at the path is reused; in the lane root a switched tree is not" {
  WAAAGH_WORKTREE_HOOK=off create db >/dev/null
  git -C "$M/.claude/worktrees/db" switch -q -c feat
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create db
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/db" ]
  git -C "$M/.claude/worktrees/db" switch -q --detach
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create db
  [ "$output" = "$M/.claude/worktrees/db" ]
  # A plain directory there (its git commands would reach the main checkout) is not a worktree.
  mkdir -p "$M/.claude/worktrees/plain"
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create plain
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/plain-2" ]
  # Known difference in the shared lane root: a switched tree may be a lane, so a fresh -2.
  create sw >/dev/null
  git -C "$R/sw" switch -q -c other
  run --separate-stderr create sw
  [ "$status" -eq 0 ]
  [ "$output" = "$R/sw-2" ]
  [ "$(git -C "$R/sw" symbolic-ref --short HEAD)" = other ]
}
