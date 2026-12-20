#!/usr/bin/env bats
# worktree-create.bats, part 1 of 2 (split for CI shards, #112; every test keeps its name). Helpers: worktree-create-common.bash.

load worktree-create-common

@test "create: prints only the path under the .noindex root, on a new branch from origin/HEAD" {
  run --separate-stderr create bold-oak-a3f2
  [ "$status" -eq 0 ]
  [ "$output" = "$R/bold-oak-a3f2" ]
  [ "$(git -C "$R/bold-oak-a3f2" symbolic-ref --short HEAD)" = worktree-bold-oak-a3f2 ]
  [ "$(git -C "$R/bold-oak-a3f2" rev-parse HEAD)" = "$(git -C "$M" rev-parse origin/HEAD)" ]
  list=$(git -C "$M" worktree list --porcelain)
  [[ $'\n'"$list"$'\n' == *$'\n'"worktree $R/bold-oak-a3f2"$'\n'* ]]
  # From a subdirectory or another worktree of the same repository: the same root.
  mkdir -p "$M/sub"
  run --separate-stderr create two "$M/sub"
  [ "$output" = "$R/two" ]
  run --separate-stderr create three "$R/two"
  [ "$output" = "$R/three" ]
}

@test "create: worktree.baseRef head branches from cwd's HEAD; no origin/HEAD falls back to HEAD" {
  mkdir -p "$M/.claude"
  printf '{"worktree":{"baseRef":"head"}}' >"$M/.claude/settings.local.json"
  run --separate-stderr create h
  [ "$status" -eq 0 ]
  [ "$(git -C "$R/h" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
  rm "$M/.claude/settings.local.json"
  mkdir -p "$HOME/.claude"; printf '{"worktree":{"baseRef":"head"}}' >"$HOME/.claude/settings.json"
  run --separate-stderr create u
  [ "$(git -C "$R/u" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
  rm "$HOME/.claude/settings.json"
  git -C "$M" remote set-head origin -d
  run --separate-stderr create n
  [ "$status" -eq 0 ]
  [ "$(git -C "$R/n" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
}

@test "create: copies the gitignored files .worktreeinclude names, nothing else untracked" {
  printf '.env\n' >"$M/.gitignore"; printf '.env\n' >"$M/.worktreeinclude"
  git -C "$M" add .gitignore .worktreeinclude; git -C "$M" commit -q -m ignore
  echo secret >"$M/.env"; echo scratch >"$M/notes.txt"
  run --separate-stderr create inc
  [ "$status" -eq 0 ]
  [ "$(cat "$R/inc/.env")" = secret ]
  [ ! -e "$R/inc/notes.txt" ]
}

@test "create: ORCHESTRATE_CARGO_SEED=1 seeds the new tree (#451); a failed seed is only a note" {
  mkdir -p "$M/.claude" "$M/scripts"
  printf '{"worktree":{"baseRef":"head"}}' >"$M/.claude/settings.local.json"
  printf '#!/bin/sh\npwd -P >"%s/init-cwd"\nexit "${INIT_RC:-0}"\n' "$T" >"$M/scripts/worktree-init.sh"
  chmod +x "$M/scripts/worktree-init.sh"
  git -C "$M" add scripts && git -C "$M" commit -q -m init-script
  run --separate-stderr create plain
  [ "$status" -eq 0 ]
  [ ! -e "$T/init-cwd" ]
  ORCHESTRATE_CARGO_SEED=1 run --separate-stderr create seeded
  [ "$status" -eq 0 ]
  [ "$output" = "$R/seeded" ]
  [ "$(cat "$T/init-cwd")" = "$R/seeded" ]
  [[ "$stderr" == *"cargo-seed	delegated	$R/seeded	scripts/worktree-init.sh exit 0"* ]]
  INIT_RC=1 ORCHESTRATE_CARGO_SEED=1 run --separate-stderr create failing
  [ "$status" -eq 0 ]
  [ "$output" = "$R/failing" ]
  [[ "$stderr" == *"cargo seed failed (cargo builds cold)"* ]]
}

@test "create: bad names are refused before anything is made" {
  for n in .. a/../b /a a/ a//b ./a -rf . "" 'a\u0007b'; do
    run --separate-stderr create "$n"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"refusing worktree name"* || "$stderr" == *"has no name"* ]]
    [ -z "$output" ]
  done
  run --separate-stderr create 'a b'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not a valid branch name"* ]]
  [ ! -e "$R" ]
  [ "$(git -C "$M" worktree list | wc -l | tr -d ' ')" = 1 ]
}

@test "create: a name with / is stored as + in the directory, the branch keeps the /; remove finds it" {
  run --separate-stderr create feature/auth
  [ "$status" -eq 0 ]
  [ "$output" = "$R/feature+auth" ]
  [ "$(git -C "$R/feature+auth" symbolic-ref --short HEAD)" = worktree-feature/auth ]
  run --separate-stderr remove "$R/feature+auth"
  [ "$status" -eq 0 ]
  [ ! -e "$R/feature+auth" ]
  run git -C "$M" show-ref --verify --quiet refs/heads/worktree-feature/auth
  [ "$status" -ne 0 ]
}

@test "create: its own worktree-<name> tree is reused; a path taken by anything else gets -N, untouched" {
  create again >/dev/null
  echo wip >"$R/again/wip.txt"
  run --separate-stderr create again
  [ "$status" -eq 0 ]
  [ "$output" = "$R/again" ]
  [ "$(cat "$R/again/wip.txt")" = wip ]
  mkdir -p "$R/taken"; echo keep >"$R/taken/file"
  run --separate-stderr create taken
  [ "$status" -eq 0 ]
  [ "$output" = "$R/taken-2" ]
  [ "$(git -C "$R/taken-2" symbolic-ref --short HEAD)" = worktree-taken ]
  [ "$(cat "$R/taken/file")" = keep ]
  # Its -N tree is still its own: reused, and removed by remove.
  run --separate-stderr create taken
  [ "$output" = "$R/taken-2" ]
  run --separate-stderr remove "$R/taken-2"
  [ "$status" -eq 0 ]
  [ ! -e "$R/taken-2" ]
  ln -s /nowhere "$R/dangling"
  run --separate-stderr create dangling
  [ "$status" -eq 0 ]
  [ "$output" = "$R/dangling-2" ]
  [ -L "$R/dangling" ]
  # An orchestrator lane of this repository in the shared root, on its own branch: never adopted,
  # never removed.
  git -C "$M" worktree add -q -b lane-x "$R/lanex"
  run --separate-stderr create lanex
  [ "$status" -eq 0 ]
  [ "$output" = "$R/lanex-2" ]
  [ "$(git -C "$R/lanex" symbolic-ref --short HEAD)" = lane-x ]
  run --separate-stderr remove "$R/lanex"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"it is on lane-x"* ]]
  [ -d "$R/lanex" ]
  # Another repository's worktree at that path is not this one's either.
  git init -q "$T/other"; git -C "$T/other" commit -q --allow-empty -m o
  git -C "$T/other" worktree add -q -b o "$R/foreign"
  run --separate-stderr create foreign
  [ "$status" -eq 0 ]
  [ "$output" = "$R/foreign-2" ]
  # A kept branch with no worktree is checked out again at its tip.
  git -C "$M" branch worktree-kept HEAD
  run --separate-stderr create kept
  [ "$status" -eq 0 ]
  [ "$(git -C "$R/kept" symbolic-ref --short HEAD)" = worktree-kept ]
  [ "$(git -C "$R/kept" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
}

@test "create: worktree-<name> checked out elsewhere (.claude/worktrees from before) is reused there" {
  WAAAGH_WORKTREE_HOOK=off create old >/dev/null
  echo wip >"$M/.claude/worktrees/old/wip.txt"
  run --separate-stderr create old
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/old" ]
  [ ! -e "$R/old" ]
}

@test "create: worktree-<name> held by a tree that is not there fails as the default does, dropping nothing" {
  create stale >/dev/null
  rm -rf "$R/stale"
  run --separate-stderr create stale
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"git worktree add"*"failed"* ]]
  list=$(git -C "$M" worktree list --porcelain)
  [[ "$list" == *"worktree $R/stale"$'\n'* ]]
}

@test "create: a directory without its .git is not reused" {
  create nogit >/dev/null
  rm "$R/nogit/.git"
  run --separate-stderr create nogit
  [ "$output" != "$R/nogit" ]
  [[ "$stderr" != *"reusing"* ]]
  [ -d "$R/nogit" ]
}

@test "create: .worktreeinclude sorts in C, copies links as links, and a copy failure is only a note" {
  printf '*.env\nlink\n' >"$M/.gitignore"; printf '*.env\nlink\n' >"$M/.worktreeinclude"
  echo b >"$M/B.env"; echo a >"$M/a.env"; echo SECRET >"$T/outside"; ln -s "$T/outside" "$M/link"
  LC_ALL=en_US.UTF-8 run --separate-stderr create inc
  [ "$status" -eq 0 ]
  [ "$(cat "$R/inc/B.env")" = b ]
  [ "$(cat "$R/inc/a.env")" = a ]
  [ -L "$R/inc/link" ]
  [ "$(readlink "$R/inc/link")" = "$T/outside" ]
  # comm failing (GNU comm in a UTF-8 locale did): the worktree is still made and printed.
  mkdir -p "$T/bin"; printf '#!/bin/sh\necho "comm: input is not in sorted order" >&2\nexit 1\n' >"$T/bin/comm"
  chmod +x "$T/bin/comm"
  PATH="$T/bin:$PATH" run --separate-stderr create inc2
  [ "$status" -eq 0 ]
  [ "$output" = "$R/inc2" ]
  [[ "$stderr" == *"not all copied"* ]]
}

@test "create and remove work with neither jq nor python3 on PATH, and with python3 alone" {
  nojq_path
  PATH="$T/nojq" run --separate-stderr bash -c 'command -v jq || command -v python3'
  [ "$status" -ne 0 ]
  mkdir -p "$M/.claude"; printf '{\n  "worktree": { "baseRef": "head" }\n}\n' >"$M/.claude/settings.json"
  PATH="$T/nojq" run --separate-stderr create 'plain/x'
  [ "$status" -eq 0 ]
  [ "$output" = "$R/plain+x" ]
  [ "$(git -C "$R/plain+x" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
  PATH="$T/nojq" run --separate-stderr remove "$R/plain+x"
  [ "$status" -eq 0 ]
  [ ! -e "$R/plain+x" ]
  PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<'not json'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not a JSON object"* ]]
  # python3 without jq reads it as well.
  if py=$(command -v python3); then
    ln -s "$py" "$T/nojq/python3"
    PATH="$T/nojq" run --separate-stderr create 'py/y'
    [ "$status" -eq 0 ]
    [ "$output" = "$R/py+y" ]
    PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<'[1]'
    [ "$status" -eq 1 ]
  fi
}

@test "create: a colocated jj checkout gets a git worktree; outside git or a malformed payload fails clearly" {
  mkdir "$M/.jj"
  run --separate-stderr create jj
  [ "$status" -eq 0 ]
  [ "$output" = "$R/jj" ]
  mkdir -p "$T/plain/.jj"
  run --separate-stderr create x "$T/plain"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not in a git checkout"* ]]
  run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<'not json'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not a JSON object"* ]]
  [ -z "$output" ]
  run --separate-stderr "$SCRIPTS/worktree-create.sh" remove <<<'[1]'
  [ "$status" -eq 1 ]
  run --separate-stderr "$SCRIPTS/worktree-create.sh" remove <<<'{}'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"no worktree_path"* ]]
  run "$SCRIPTS/worktree-create.sh" </dev/null
  [ "$status" -eq 2 ]
}

@test "create: WAAAGH_WORKTREE_HOOK=off, or no lane root, uses <repo>/.claude/worktrees; remove takes those too" {
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create off
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/off" ]
  [[ "$stderr" == *"WAAAGH_WORKTREE_HOOK=off"* ]]
  [ "$(git -C "$M/.claude/worktrees/off" symbolic-ref --short HEAD)" = worktree-off ]
  [ "$(git -C "$M/.claude/worktrees/off" rev-parse HEAD)" = "$(git -C "$M" rev-parse origin/HEAD)" ]
  [ ! -e "$R" ]
  # No HOME and no WAAAGH_WORKTREE_HOME: wt-root.sh has no root; fall back, never fail.
  run --separate-stderr env -u HOME -u WAAAGH_WORKTREE_HOME bash -c \
    'printf "{\"cwd\":\"%s\",\"name\":\"nohome\"}" "$1" | "$2/worktree-create.sh" create' _ "$M" "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/nohome" ]
  [[ "$stderr" == *"found no lane root"* ]]
  # A .claude/worktrees linked to .claude/worktrees.noindex (wt-root.sh migrate --dir): the
  # symlink-free path is printed.
  mv "$M/.claude/worktrees" "$M/.claude/worktrees.noindex"; ln -s worktrees.noindex "$M/.claude/worktrees"
  git -C "$M" worktree repair "$M/.claude/worktrees.noindex/off" "$M/.claude/worktrees.noindex/nohome"
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create linked
  [ "$output" = "$M/.claude/worktrees.noindex/linked" ]
  run --separate-stderr remove "$M/.claude/worktrees/off"
  [ "$status" -eq 0 ]
  [ ! -e "$M/.claude/worktrees.noindex/off" ]
}

@test "remove: deletes its own clean worktree and branch; keeps one with changes" {
  create gone >/dev/null
  run --separate-stderr remove "$R/gone"
  [ "$status" -eq 0 ]
  [ ! -e "$R/gone" ]
  run git -C "$M" show-ref --verify --quiet refs/heads/worktree-gone
  [ "$status" -ne 0 ]
  create dirty >/dev/null
  echo wip >"$R/dirty/wip.txt"
  run --separate-stderr remove "$R/dirty"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *kept* ]]
  [ "$(cat "$R/dirty/wip.txt")" = wip ]
  git -C "$M" show-ref --verify --quiet refs/heads/worktree-dirty
  # A branch with commits of its own stays when its tree goes.
  create ahead >/dev/null
  git -C "$R/ahead" commit -q --allow-empty -m mine
  run --separate-stderr remove "$R/ahead"
  [ "$status" -eq 0 ]
  [ ! -e "$R/ahead" ]
  git -C "$M" show-ref --verify --quiet refs/heads/worktree-ahead
  # Already gone: nothing to do.
  run remove "$R/gone"
  [ "$status" -eq 0 ]
}

@test "remove: a path outside the root, the main checkout or a non-worktree is left alone" {
  mkdir -p "$R"; git -C "$M" worktree add -q -b outside "$T/outside"
  run --separate-stderr remove "$T/outside"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"not below the lane root"* ]]
  [ -d "$T/outside" ]
  run --separate-stderr remove "$M"
  [ "$status" -eq 0 ]
  [ -d "$M/.git" ]
  mkdir -p "$R/stray"; echo keep >"$R/stray/file"
  run --separate-stderr remove "$R/stray"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"left $R/stray in place"* ]]
  [ "$(cat "$R/stray/file")" = keep ]
  # A worktree of another repository under this root's name is not this repository's to remove.
  git init -q "$T/other"; git -C "$T/other" commit -q --allow-empty -m o
  git -C "$T/other" worktree add -q -b o "$R/foreign"
  run --separate-stderr remove "$R/foreign"
  [ "$status" -eq 0 ]
  [ -d "$R/foreign" ]
}

@test "the plugin registers both events on this script" {
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  for ev in WorktreeCreate:create WorktreeRemove:remove; do
    jq -e --arg e "${ev%%:*}" --arg c "\${CLAUDE_PLUGIN_ROOT}/skills/orchestrate/scripts/worktree-create.sh ${ev#*:}" \
      '.hooks[$e][].hooks[] | select(.type == "command" and .command == $c)' "$ROOT/hooks/hooks.json" >/dev/null
  done
}

@test "a python3 that cannot run is passed over; the bash reader takes top-level fields only" {
  nojq_path
  printf '#!/bin/sh\necho "xcrun: error: invalid active developer path" >&2\nexit 1\n' >"$T/nojq/python3"
  chmod +x "$T/nojq/python3"
  PATH="$T/nojq" run --separate-stderr create broken-py
  [ "$status" -eq 0 ]
  [ "$output" = "$R/broken-py" ]
  # A "name" nested in another field is not the name.
  j=$(printf '{"cwd":"%s","extra":{"name":"evil"},"list":["name"],"name":"n1"}' "$M")
  PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<"$j"
  [ "$status" -eq 0 ]
  [ "$output" = "$R/n1" ]
  j=$(printf '{"cwd":"%s","extra":{"name":"evil"}}' "$M")
  PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<"$j"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"has no name"* ]]
  # A \u escape: the bash reader says what it needs; jq decodes it.
  j=$(printf '{"cwd":"%s","name":"uni\\u00e9y"}' "$M")
  PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<"$j"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"needs jq or python3"* ]]
  if command -v jq >/dev/null; then
    run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<"$j"
    [ "$status" -eq 0 ]
    [ "$output" = "$R/uni$(printf '\303\251')y" ]
  fi
}
