#!/usr/bin/env bats
# approval-refresh.bats, part 2 of 2 (split for CI shards, #112; every test keeps its name). Helpers: approval-refresh-common.bash.

load approval-refresh-common

@test "a SIGKILLed holder's lock is free at once, though its approve command still runs" {
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  rewind
  "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" --cmd "echo \$\$ >$T/started; exec sleep 30" >"$T/one.out" 2>&1 3>&- &
  p=$!
  for _ in $(seq 100); do [ -s "$T/started" ] && break; sleep 0.05; done
  [ -s "$T/started" ]
  kill -9 "$p"; wait "$p" || true
  cmdpid=$(cat "$T/started")
  kill -0 "$cmdpid"   # the approve command outlived its run
  rewind
  ar
  kill "$cmdpid" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "unchanged #7: empty list" ]
}

@test "the approve command, and a child it leaves running, never hold the lock" {
  printf '[]\n' >"$T/out.json"
  # fd 9 holds the flock in approval-refresh.sh: the approve command must not have it open.
  ar --cmd "if { : >&9; } 2>/dev/null; then echo open >$T/fd9; fi; sleep 30 >/dev/null 2>&1 3>&- & echo \$! >$T/orphan; echo '[]'"
  [ "$status" -eq 0 ]
  [ ! -e "$T/fd9" ]
  orphan=$(cat "$T/orphan")
  kill -0 "$orphan"   # still running
  if command -v lsof >/dev/null; then
    run lsof -t "$T/clone/$GD_REL/approval-refresh.flock"
    [ -z "$output" ]
  fi
  rewind
  ar
  kill "$orphan" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "unchanged #7: empty list" ]
}

@test "an older copy's lock directory is waited on while its holder lives" {
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  LK="$T/clone/$GD_REL/approval-refresh.lock"
  sleep 30 &
  live=$!
  mkdir "$LK"; printf '%s\n' "$live" >"$LK/pid"
  touch -t 200001010000 "$LK"   # age does not matter while the pid lives
  rewind
  ar   # the default: refused at once
  [ "$status" -eq 1 ]
  [ "${lines[0]}" = "failed #7: another approval-refresh run (pid $live) is working in $WT" ]
  [ "$(cat "$LK/pid")" = "$live" ]
  ORCHESTRATE_APPROVAL_REFRESH_WAIT=1 ar   # opted in: waited on, then refused
  [ "$status" -eq 1 ]
  [ "${lines[0]}" = "failed #7: another approval-refresh run (pid $live) is working in $WT" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  kill "$live"; wait "$live" 2>/dev/null || true
  # No pid file yet, and young: an older copy between its mkdir and its pid write.
  rm -f "$LK/pid"; touch "$LK"
  ORCHESTRATE_APPROVAL_REFRESH_WAIT=1 ar
  [ "$status" -eq 1 ]
  [ "${lines[0]}" = "failed #7: another approval-refresh run is working in $WT (its lock $LK has no pid yet)" ]
  [ -d "$LK" ]
  # A holder that finishes during the wait: the run goes on.
  rmdir "$LK"
  sleep 1 &
  short=$!
  mkdir "$LK"; printf '%s\n' "$short" >"$LK/pid"
  ORCHESTRATE_APPROVAL_REFRESH_WAIT=10 ar
  [ "$status" -eq 0 ]
  [[ "$output" == *"unchanged #7: empty list"* ]]
  [ ! -e "$LK" ]
}

@test "an older copy's lock directory is removed when its holder is dead, its PID reused, or it is pid-less and old" {
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  LK="$T/clone/$GD_REL/approval-refresh.lock"
  sleep 0.1 & dead=$!; wait "$dead"
  mkdir "$LK"; printf '%s\n' "$dead" >"$LK/pid"
  rewind
  ar
  [ "$status" -eq 0 ]
  [[ "$output" == *"approval-refresh.sh: removing $LK, an older copy's lock whose holder is gone"* ]]
  [[ "$output" == *$'\n'"unchanged #7: empty list"$'\n'* ]]
  [ ! -e "$LK" ]
  # Alive, but a recorded start time that is not its own: the PID was reused.
  mkdir "$LK"; printf '%s\n' "$$" >"$LK/pid"; printf 'Thu Jan  1 00:00:00 2015\n' >"$LK/start"
  rewind
  ar
  [ "$status" -eq 0 ]
  [ ! -e "$LK" ]
  # No pid file and over 2 minutes old: its maker died before writing it.
  mkdir "$LK"; touch -t 200001010000 "$LK"
  rewind
  ar
  [ "$status" -eq 0 ]
  [ ! -e "$LK" ]
  run ls "$T/clone/$GD_REL"
  [[ "$output" != *stale* ]]
}

@test "a change outside the approvals paths during the run fails with no next line" {
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar --cmd "cat $T/out.json; echo x >>approvals/list.json; echo junk >stray.txt"
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: worktree changed during the run: "*"?? stray.txt"* ]]
  [ "${#lines[@]}" -eq 1 ]
}

@test "next stages only the approvals file and APPROVALS_DIR, never add -A" {
  printf 'APPROVALS_FILE=approvals/list.json\nAPPROVALS_DIR=shots\n' >"$STATE/approval-refresh.env"
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar --cmd "cat $T/out.json; mkdir -p shots; echo png >shots/a.png; echo x >>approvals/list.json"
  [ "$status" -eq 0 ]
  [[ "${lines[1]}" == "next: git --literal-pathspecs -C $WT add -- approvals/list.json shots && "* ]]
  [[ "${lines[1]}" != *"add -A"* ]]
}

@test "no APPROVALS_FILE or APPROVALS_DIR configured is refused" {
  rm "$STATE/approval-refresh.env"
  ar --cmd true
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: set APPROVALS_FILE"* ]]
}

@test "a fresh PR claim by another orchestrator refuses the refresh" {
  printf '#!/bin/sh\necho "held owner=bot age=3 fresh=yes mine=no"\n' >"$T/stubs/pr-claim.sh"
  chmod +x "$T/stubs/pr-claim.sh"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: PR 7 is claimed by another orchestrator"* ]]
  [ ! -e "$WT" ]
}

@test "an APPROVALS_FILE that is a symlink, a directory or leaves the tree deletes nothing" {
  printf '[{"name":"a","status":"unchanged"}]\n' >"$T/out.json"
  mkdir "$T/outside"; printf 'x\n' >"$T/outside/list.json"
  # A committed symlinked directory pointing outside the worktree.
  git -C "$T/clone" checkout -q feat
  ln -s "$T/outside" "$T/clone/linkdir"
  ln -s approvals/list.json "$T/clone/linkfile"
  git -C "$T/clone" add -A; git -C "$T/clone" commit -q -m links; git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse origin/feat >/dev/null
  git -C "$T/clone" fetch -q origin feat
  git -C "$T/clone" rev-parse origin/feat >"$T/sha"
  printf 'APPROVALS_FILE=linkdir/list.json\n' >"$STATE/approval-refresh.env"
  ar --cmd "cat $T/out.json"
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"resolves outside the worktree"* ]]
  [ -f "$T/outside/list.json" ]
  rewind
  printf 'APPROVALS_FILE=linkfile\n' >"$STATE/approval-refresh.env"
  ar --cmd "cat $T/out.json"
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"symlink or directory"* ]]
  [ -f "$WT/approvals/list.json" ]
  rewind
  printf 'APPROVALS_FILE=approvals\n' >"$STATE/approval-refresh.env"
  ar --cmd "cat $T/out.json"
  [ "$status" -eq 1 ]
  [ -d "$WT/approvals" ]
  rewind
  printf 'APPROVALS_FILE=../x\n' >"$STATE/approval-refresh.env"
  ar --cmd "cat $T/out.json"
  [ "$status" -eq 1 ]
}

@test "log lines before the list, even ones starting with a bracket, are skipped" {
  printf '[INFO] building\nplain noise\n[{"name":"a","status":"unchanged"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "stale-removed #7: "* ]]
}

@test "text after a complete list is not truncation" {
  printf '[{"name":"a","status":"unchanged"}]\ndone in 3s\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "stale-removed #7: "* ]]
}

@test "the printed commit is path-limited: a file staged beforehand stays out of it" {
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar --cmd "cat $T/out.json; echo x >>approvals/list.json"
  [ "$status" -eq 0 ]
  next=${lines[1]#next: }
  [[ "$next" == *"commit -m "*" -- approvals/list.json && "* ]]
  printf 'staged\n' >"$WT/staged.txt"
  git -C "$WT" add staged.txt
  run bash -c "$next"
  [ "$status" -eq 0 ]
  [ "$(git -C "$WT" show --name-only --format= HEAD)" = "approvals/list.json" ]
  [ "$(git -C "$WT" diff --cached --name-only)" = "staged.txt" ]
}

@test "a failing approve command puts the worktree back at the PR head, and a rerun works" {
  printf '[]\n' >"$T/out.json"
  ar --cmd 'echo x >>approvals/list.json; exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3"* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"changed\"}]"; echo y >>approvals/list.json'
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "refreshed #7: "* ]]
}

@test "unexpected shape, and a change outside the approvals paths, also reset the tree" {
  ar --cmd 'echo "[\"x\"]"; echo y >>approvals/list.json'
  [ "$status" -eq 1 ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  ar --cmd 'echo "[]"; echo junk >stray.txt'
  [ "$status" -eq 1 ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "success keeps the merge commit and the approvals (no reset)" {
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"changed\"}]"; echo y >>approvals/list.json'
  [ "$status" -eq 0 ]
  [ "$(git -C "$WT" rev-parse HEAD)" != "$(cat "$T/sha")" ]
  [ -n "$(git -C "$WT" status --porcelain)" ]
}

@test "APPROVALS_DIR only, every entry unchanged: unchanged with the push-only next line" {
  printf 'APPROVALS_DIR=approvals\n' >"$STATE/approval-refresh.env"
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"unchanged\"}]"'
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "unchanged #7: all 1 entries unchanged (only APPROVALS_DIR is set"* ]]
  [ "${lines[1]}" = "next: $SCRIPTS/push-verify.sh --repo-dir $WT --branch feat" ]
}

@test "APPROVALS_DIR of ., an absolute path, .. or a link to the worktree root is refused; changed names are listed" {
  for d in . ./ /abs "a/../b" ".."; do
    printf 'APPROVALS_DIR=%s\n' "$d" >"$STATE/approval-refresh.env"
    ar --cmd true
    [ "$status" -eq 1 ]
    [[ "${lines[0]}" == "failed #7: APPROVALS_FILE and APPROVALS_DIR must be paths inside the worktree"* ]]
  done
  git -C "$T/clone" checkout -q --detach origin/feat
  ln -s . "$T/clone/rootlink"
  git -C "$T/clone" add rootlink; git -C "$T/clone" commit -q -m rootlink
  git -C "$T/clone" push -q origin HEAD:feat
  git -C "$T/clone" rev-parse HEAD >"$T/sha"
  git -C "$T/clone" checkout -q main
  printf 'APPROVALS_DIR=rootlink\n' >"$STATE/approval-refresh.env"
  ar --cmd true
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"resolves to the worktree root or outside it"* ]]
  printf 'APPROVALS_DIR=shots\n' >"$STATE/approval-refresh.env"
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"approved\"}]"; mkdir -p shots; for i in 1 2 3 4 5 6 7; do echo p >shots/$i.png; done'
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == *"[shots: 7 changed: shots/1.png, shots/2.png, shots/3.png, shots/4.png, shots/5.png, ...]" ]]
}

@test "a lane edit made mid-run survives a failure; the approvals paths are restored" {
  ar --cmd 'echo LANE-WORK >>a.txt; echo x >>approvals/list.json; echo "[]"'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: worktree changed during the run: "*"nothing outside the approvals paths was touched"* ]]
  grep -q LANE-WORK "$WT/a.txt"
  [ "$(git -C "$WT" status --porcelain)" = " M a.txt" ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "a lane edit made mid-run survives an approve-command failure after the merge" {
  ar --cmd 'echo LANE-WORK >>a.txt; exit 3'
  [ "$status" -eq 1 ]
  grep -q LANE-WORK "$WT/a.txt"
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "a commit made mid-run stays on the branch after a failure" {
  ar --cmd 'git commit -q --allow-empty -m "orchestrator commit mid-run"; exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"HEAD moved during the run"*"left alone"* ]]
  [ "$(git -C "$WT" log -1 --format=%s)" = "orchestrator commit mid-run" ]
}

@test "an ordinary failure restores the approvals paths and moves HEAD back" {
  printf 'APPROVE_CMD=true\nAPPROVALS_FILE=approvals/list.json\nAPPROVALS_DIR=approvals\n' >"$STATE/approval-refresh.env"
  ar --cmd 'echo partial >approvals/list.json; echo new >approvals/new.png; exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3: "*"[worktree restored to the PR head"* ]]
  [ "$(cat "$WT/approvals/list.json")" = "{}" ]
  [ ! -e "$WT/approvals/new.png" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "an approvals edit another writer makes after the approve command survives a failure" {
  # The edit lands between the approve command's exit and the failure (at the snapshot after it).
  git_hook "*'status --porcelain -- . :(exclude'*" "echo OTHER-WRITER >>'$WT/approvals/list.json'"
  ar --cmd "touch '$T/armed'; echo partial >approvals/list.json; echo '[\"x\"]'"
  [ "$status" -eq 1 ]
  [ -e "$T/fired" ]
  [[ "${lines[0]}" == "failed #7: unexpected entry shape"* ]]
  [[ "${lines[0]}" == *"approvals paths not restored: they changed after the approve command exited (another writer?)"* ]]
  grep -q OTHER-WRITER "$WT/approvals/list.json"
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "reset --keep refused: the failure line names the merge commit and says to push or reset it" {
  # b.txt came in with the base merge; a lane edits it mid-run, so reset --keep refuses.
  ar --cmd 'echo LANE-WORK >>b.txt; echo "[]"'
  [ "$status" -eq 1 ]
  m=$(git -C "$WT" rev-parse HEAD)
  [ "$m" != "$(cat "$T/sha")" ]
  [[ "${lines[0]}" == *"the merge commit ${m:0:9} stays and every rerun fails until it is pushed (git -C $WT push origin HEAD:feat) or reset (git -C $WT reset --keep $(cat "$T/sha"), after stashing the local edits, not committing them: a commit made now would be reset away too)"* ]]
  grep -q LANE-WORK "$WT/b.txt"
}

@test "a TERM during the rollback does not stop it partway" {
  # The rollback's first restore sends TERM to the script, then is slow.
  git_hook "*'checkout -q HEAD -- '*" 'kill -TERM $PPID; sleep 0.5'
  ar --cmd "touch '$T/armed'; echo partial >approvals/list.json; exit 3"
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3: "*"[worktree restored to the PR head"* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
}

@test "glob and magic values for APPROVALS_FILE or APPROVALS_DIR are refused" {
  for v in '*' ':/' ':(top)x' 'a?b' 'dir[1]'; do
    printf 'APPROVALS_DIR=%s\n' "$v" >"$STATE/approval-refresh.env"
    ar --cmd true
    [ "$status" -eq 1 ]
    [[ "${lines[0]}" == "failed #7: APPROVALS_FILE and APPROVALS_DIR are literal paths"* ]]
    printf 'APPROVALS_FILE=%s\n' "$v" >"$STATE/approval-refresh.env"
    ar --cmd true
    [ "$status" -eq 1 ]
    [[ "${lines[0]}" == "failed #7: APPROVALS_FILE and APPROVALS_DIR are literal paths"* ]]
  done
}

@test "a refusal for uncommitted changes names the modified and untracked paths" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf 'dirty\n' >"$T/mine/a.txt"
  printf 'new\n' >"$T/mine/new.txt"
  ar --cmd true
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"has uncommitted changes: M a.txt;?? new.txt"* ]]
}

@test "a merge git refuses over a lane's staged edit changes nothing: the staged edit stays (#491)" {
  # The lane stages an edit just before the base merge: git refuses it, with no MERGE_HEAD.
  : >"$T/armed"
  git_hook "*' merge --no-edit '*" "echo LANE-WORK >>'$WT/a.txt'; git -C '$WT' add a.txt"
  ar --cmd 'exit 3'
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: merge of origin/main refused, nothing changed: "* ]]
  [ "$(git -C "$WT" diff --cached --name-only)" = "a.txt" ]
  grep -q LANE-WORK "$WT/a.txt"
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "an approvals edit another writer makes before the approve command starts is kept (#491)" {
  # The edit lands after the dirty check, at the base merge; the command (which writes nothing) never runs.
  : >"$T/armed"
  git_hook "*' merge --no-edit '*" "echo OTHER-WRITER >>'$WT/approvals/list.json'"
  ar --cmd "touch '$T/ran'; exit 3"
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: the approvals paths changed after the dirty check, before the approve command ran"* ]]
  [[ "${lines[0]}" == *"approvals paths not restored: they changed after the dirty check"* ]]
  [ ! -e "$T/ran" ]
  grep -q OTHER-WRITER "$WT/approvals/list.json"
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "an approvals edit another writer makes before a conflicting merge is kept (#491)" {
  git -C "$T/clone" checkout -q feat
  printf 'feat side\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "feat b"
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse feat >"$T/sha"
  : >"$T/armed"
  git_hook "*' merge --no-edit '*" "echo OTHER-WRITER >>'$WT/approvals/list.json'"
  ar --cmd 'exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: merge of origin/main conflicts (merge aborted, tree clean)"*"approvals paths not restored"* ]]
  grep -q OTHER-WRITER "$WT/approvals/list.json"
  run git -C "$WT" rev-parse -q --verify MERGE_HEAD
  [ "$status" -ne 0 ]
}

@test "a lane commit made just before the base merge stays after a failure (#491)" {
  : >"$T/armed"
  git_hook "*' merge --no-edit '*" "echo LANE-WORK >>'$WT/a.txt'; git -C '$WT' commit -qam 'lane commit'"
  ar --cmd 'exit 3'
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  lane=$(git -C "$WT" rev-parse HEAD)
  [[ "${lines[0]}" == *"[worktree restored to ${lane:0:9}, the commit the base merge was made on"* ]]
  [ "$(git -C "$WT" log -1 --format=%s)" = "lane commit" ]
  [ "$(git -C "$WT" rev-parse HEAD^)" = "$(cat "$T/sha")" ]
  grep -q LANE-WORK "$WT/a.txt"
  [ -z "$(git -C "$WT" status --porcelain)" ]
}

@test "a fast-forward base merge is rolled back to the PR head, not to the base's parent commit (#491)" {
  # The PR head is the base's first commit, two behind origin/main: the merge fast-forwards.
  printf 'three\n' >"$T/clone/c.txt"
  git -C "$T/clone" add c.txt; git -C "$T/clone" commit -q -m "base moves again"
  git -C "$T/clone" push -q origin main
  git -C "$T/clone" push -q -f origin main~2:refs/heads/feat
  git -C "$T/clone" branch -q -D feat
  git -C "$T/clone" rev-parse main~2 >"$T/sha"
  ar --cmd 'exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"[worktree restored to the PR head $(cut -c1-9 "$T/sha");"* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "a signal between a conflicted base merge and its abort: the rollback aborts it (#491)" {
  git -C "$T/clone" checkout -q feat
  printf 'feat side\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "feat b"
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse feat >"$T/sha"
  : >"$T/armed"
  git_hook "*'rev-parse -q --verify MERGE_HEAD'" 'kill -TERM $PPID'
  ar --cmd true
  [ -e "$T/fired" ]
  [ "$status" -eq 143 ]
  run git -C "$WT" rev-parse -q --verify MERGE_HEAD
  [ "$status" -ne 0 ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "a successful refresh's next line commits only the approvals file, on the run's merge commit (#491)" {
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"changed\"}]"; echo y >>approvals/list.json'
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "refreshed #7: 1 of 1 entries rewritten" ]]
  next=${lines[1]#next: }
  run bash -c "$next"
  [ "$status" -eq 0 ]
  [ "$(git -C "$WT" show --name-only --format= HEAD)" = "approvals/list.json" ]
  [ "$(git -C "$WT" rev-parse HEAD~1^1)" = "$(cat "$T/sha")" ]
  [ "$(git -C "$WT" rev-parse HEAD~1^2)" = "$(git -C "$T/clone" rev-parse origin/main)" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  [ "$(git -C "$T/origin.git" rev-parse feat)" = "$(git -C "$WT" rev-parse HEAD)" ]
}

@test "a lane edit of a cleanly merged file blocks merge --abort: the failure says the merge is still in progress (#491)" {
  # The base also adds c.txt, merged cleanly beside b.txt's conflict; the lane edits c.txt before the abort.
  printf 'three\n' >"$T/clone/c.txt"
  git -C "$T/clone" add c.txt; git -C "$T/clone" commit -q -m "base adds c"
  git -C "$T/clone" push -q origin main
  git -C "$T/clone" checkout -q feat
  printf 'feat side\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "feat b"
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse feat >"$T/sha"
  : >"$T/armed"
  git_hook "*'rev-parse -q --verify MERGE_HEAD'" "echo LANE-WORK >>'$WT/c.txt'"
  ar --cmd true
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: merge of origin/main conflicts ("*") and merge --abort refused (error: Entry 'c.txt' not uptodate"* ]]
  [[ "${lines[0]}" == *"the merge of origin/main is still in progress in $WT (merge --abort refused: a local edit blocks it)"*"then git -C $WT merge --abort"* ]]
  git -C "$WT" rev-parse -q --verify MERGE_HEAD
  grep -q LANE-WORK "$WT/c.txt"
}

@test "a second TERM before the rollback's own trap does not end the EXIT trap: the rollback completes (#491)" {
  # The first TERM comes as the approve command exits (topterm: to the outermost process running this
  # test's script, its own subshells run it too); cleanup's rm, before rollback's trap '', sends a second.
  real_rm=$(type -P rm)
  printf '%s\n' '#!/usr/bin/env bash' \
    "p=\$PPID top=''; while [[ \$p -gt 1 ]]; do [[ \$(ps -o command= -p \$p) != *'approval-refresh.sh --repo o/r --pr 7 --repo-dir $T/clone '* ]] || top=\$p; p=\$(ps -o ppid= -p \$p | tr -d ' '); done; kill -TERM \$top" >"$T/bin/topterm"
  printf '%s\n' '#!/usr/bin/env bash' \
    "if [[ -e '$T/fired' ]]; then :; elif [[ -e '$T/armed' && \"\$*\" == *approval-refresh.* ]]; then : >'$T/fired'; kill -TERM \$PPID; fi" \
    "exec '$real_rm' \"\$@\"" >"$T/bin/rm"
  chmod +x "$T/bin/topterm" "$T/bin/rm"
  ar --cmd "touch '$T/armed'; echo partial >approvals/list.json; topterm"
  [ -e "$T/fired" ]
  [ "$status" -eq 143 ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  run git -C "$WT" rev-parse -q --verify MERGE_HEAD
  [ "$status" -ne 0 ]
  [ "$(cat "$WT/approvals/list.json")" = "{}" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
}

@test "origin/<base> moving after the merge does not change the rollback: HEAD goes back to the PR head (#491)" {
  # Another script fetches in the shared repo just after the merge: origin/main moves to a new base commit.
  moved=$(git -C "$T/clone" commit-tree -p origin/main -m "base moves meanwhile" "origin/main^{tree}")
  real=$(type -P git)
  printf '%s\n' '#!/usr/bin/env bash' \
    "if [[ \"\$*\" == *' merge --no-edit '* ]]; then : >'$T/merging'; fi" \
    "if [[ -e '$T/fired' ]]; then :; elif [[ -e '$T/merging' && \"\$*\" == *' rev-parse HEAD' ]]; then : >'$T/fired'; '$real' -C '$T/clone' update-ref refs/remotes/origin/main $moved; fi" \
    "exec '$real' \"\$@\"" >"$T/bin/git"
  chmod +x "$T/bin/git"
  ar --cmd 'exit 3'
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [ "$(git -C "$T/clone" rev-parse origin/main)" = "$moved" ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3"*"[worktree restored to the PR head $(cut -c1-9 "$T/sha");"* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "a base merge that cannot be signed is not called a conflict, and names a hung agent whole (#809)" {
  printf '[]\n' >"$T/out.json"
  git -C "$T/clone" config commit.gpgsign true
  git -C "$T/clone" config gpg.program false
  ar
  [ "$status" -eq 1 ]
  [[ "$output" == "failed #7: merge of origin/main has no conflict but could not be committed (merge aborted, tree clean): "* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  # An agent that takes the question and never answers: ssh-add is a stub that waits.
  printf '#!/bin/sh\nexec sleep 30\n' >"$T/bin/ssh-add"; chmod +x "$T/bin/ssh-add"
  git -C "$T/clone" config gpg.format ssh
  ORCHESTRATE_SSH_AGENT_TIMEOUT=1 SSH_AUTH_SOCK="$T/agent.sock" ar
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed #7: merge of origin/main refused, nothing changed: agent-not-answering: "*"git merge was not run. Owner: "*"(see failure-triage.md)"* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
}
