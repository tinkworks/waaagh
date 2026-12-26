#!/usr/bin/env bats
# approval-refresh.bats, part 1 of 2 (split for CI shards, #112; every test keeps its name). Helpers: approval-refresh-common.bash.

load approval-refresh-common

@test "a truncated list: the complete entries are used and truncated is reported" {
  printf '[{"name":"a","status":"approved"},{"name":"b","status":"unchanged"},{"name":"c","stat' >"$T/out.json"
  ar --cmd "cat $T/out.json; echo x >>approvals/list.json"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "refreshed truncated #7: 1 of 2 entries rewritten" ]
  [[ "${lines[1]}" == "next: git --literal-pathspecs -C $WT add -- approvals/list.json && $SCRIPTS/git-net.sh -C $WT --literal-pathspecs commit -m "* ]]
  [ -f "$WT/approvals/list.json" ]
}

@test "a truncated list of unchanged entries keeps the approvals file" {
  printf '[{"name":"a","status":"unchanged"},{"name":"b","status":"unchanged"},{"na' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [[ "$output" == "unchanged truncated #7: all 2 complete entries unchanged"* ]]
  [ -f "$WT/approvals/list.json" ]
}

@test "a list cut before its first entry completes fails" {
  printf '[{"name":"a","sta' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed truncated #7: the list was cut"* ]]
}

@test "all entries unchanged: the approvals file is removed and stale-removed is reported" {
  printf 'log noise\n[{"name":"a","status":"unchanged"},{"name":"b","status":"unchanged"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stale-removed #7: all 2 entries unchanged: removed approvals/list.json" ]
  [[ "${lines[1]}" == "next: git --literal-pathspecs -C $WT add -- approvals/list.json && $SCRIPTS/git-net.sh -C $WT --literal-pathspecs commit -m 'Remove stale approvals"* ]]
  [ ! -e "$WT/approvals/list.json" ]
  [ -f "$WT/b.txt" ]
}

@test "a changed entry: refreshed, the approvals file stays, nothing is committed" {
  printf '[{"name":"a","status":"changed"},{"name":"b","status":"unchanged"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "refreshed #7: 1 of 2 entries rewritten" ]
  [ -f "$WT/approvals/list.json" ]
  [ "$(git -C "$WT" log -1 --format=%s)" != "Refresh approvals after merging main" ]
}

@test "--cmd wins over the config" {
  printf '[{"name":"a","status":"approved"}]\n' >"$T/other.json"
  ar --cmd "cat $T/other.json"
  [ "${lines[0]}" = "refreshed #7: 1 of 1 entries rewritten" ]
}

@test "with no worktree for the branch, one is created at the wt-root path" {
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [ "$(git -C "$WT" rev-parse --abbrev-ref HEAD)" = feat ]
  [ -f "$WT/a.txt" ]
  [ ! -e "$T/clone/.git/worktrees/approval-refresh-7/approval-refresh.lock" ]
}

@test "an existing worktree for the branch is reused, not recreated" {
  mkdir -p "$T/mine"
  git -C "$T/clone" worktree add -q "$T/mine/feat-tree" feat
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = "next: $SCRIPTS/push-verify.sh --repo-dir $T/mine/feat-tree --branch feat" ]
  [ ! -e "$WT" ]
  [ -f "$T/mine/feat-tree/b.txt" ]
  [ "$(git -C "$T/clone" worktree list --porcelain | grep -c 'branch refs/heads/feat$')" -eq 1 ]
}

@test "a base-merge conflict aborts the merge, leaves the tree clean and fails" {
  git -C "$T/clone" checkout -q feat
  printf 'feat side\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "feat b"
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse feat >"$T/sha"
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: merge of origin/main conflicts (merge aborted, tree clean)"* ]]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  [ ! -e "$WT/.git/MERGE_HEAD" ]
  run git -C "$WT" rev-parse -q --verify MERGE_HEAD
  [ "$status" -ne 0 ]
}

@test "a failing approve command fails with its exit code" {
  ar --cmd 'echo boom >&2; exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3: boom"* ]]
}

@test "no approve command, a fork head, and a missing --pr are refused" {
  rm "$STATE/approval-refresh.env"
  ar
  [ "$status" -eq 1 ]
  [[ "$output" == "failed #7: no approve command"* ]]
  run "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 8 --repo-dir "$T/clone" --cmd true
  [ "$status" -eq 1 ]
  [[ "$output" == *"the head branch is in other/fork"* ]]
  run "$SCRIPTS/approval-refresh.sh" --repo o/r
  [ "$status" -eq 2 ]
}

@test "--dry-run says what it would do and changes nothing" {
  ar --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == "dry-run #7: worktree: create $WT; merge origin/main into feat; run: cat "* ]]
  [ ! -e "$WT" ]
}

@test "a local branch ahead of the PR head fails and changes nothing" {
  git -C "$T/clone" checkout -q feat
  printf 'wip\n' >"$T/clone/wip.txt"
  git -C "$T/clone" add wip.txt; git -C "$T/clone" commit -q -m "unpushed wip"
  git -C "$T/clone" checkout -q main
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: local branch has commits not on the PR"* ]]
  [ ! -e "$WT" ]
}

@test "a reused worktree ahead of the PR head fails" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf 'wip\n' >"$T/mine/wip.txt"
  git -C "$T/mine" add wip.txt; git -C "$T/mine" commit -q -m "unpushed wip"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: local branch has commits not on the PR"* ]]
  [ "$(git -C "$T/mine" log -1 --format=%s)" = "unpushed wip" ]
}

@test "entries that are not {name, status} objects fail and delete nothing" {
  printf '["x","y"]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: unexpected entry shape"* ]]
  [ -f "$WT/approvals/list.json" ]
  printf '[{"name":"a"}]\n' >"$T/out.json"
  rewind
  ar
  [[ "${lines[0]}" == "failed #7: unexpected entry shape"* ]]
  [ -f "$WT/approvals/list.json" ]
}

@test "an active lane row does not block an idle lane (clean worktree, nothing running in it)" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf '%s\tfeat\t5\ta.txt\tlane-x\tactive\n' "$T/mine" >"$STATE/lanes.tsv"
  printf '[{"name":"a","status":"changed"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "refreshed #7: "* ]]
  [ -f "$T/mine/b.txt" ]
}

@test "an active lane with a process working under its worktree is busy and refused" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf '%s\tfeat\t5\ta.txt\tlane-x\tactive\n' "$T/mine" >"$STATE/lanes.tsv"
  printf '9\t%s/sub\n' "$T/mine" >"$T/spectra-cwds"
  mkdir "$T/mine/sub"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [ "${lines[0]}" = "failed #7: lane $T/mine is busy: a process is working under it" ]
  [ ! -f "$T/mine/b.txt" ]
}

@test "an idle lane with uncommitted changes is refused" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf '%s\tfeat\t5\ta.txt\tlane-x\tactive\n' "$T/mine" >"$STATE/lanes.tsv"
  printf 'dirty\n' >"$T/mine/a.txt"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"has uncommitted changes: M a.txt" ]]
}

@test "a worktree that only trails the PR head is fast-forwarded on the next run" {
  printf '[{"name":"a","status":"changed"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  git -C "$WT" reset -q --hard "$(cat "$T/sha")"
  git -C "$T/clone" checkout -q --detach origin/feat
  printf 'more\n' >"$T/clone/more.txt"
  git -C "$T/clone" add more.txt; git -C "$T/clone" commit -q -m "pr moves"
  git -C "$T/clone" push -q origin HEAD:feat
  git -C "$T/clone" rev-parse HEAD >"$T/sha"
  git -C "$T/clone" checkout -q main
  ar
  [ "$status" -eq 0 ]
  [ -f "$WT/more.txt" ]
}

@test "two concurrent runs, default (no wait): exactly one runs the approve command; the lock never shows in git status" {
  printf '[]\n' >"$T/out.json"
  slow="echo ran >>$T/ran; sleep 4; echo '[]'"
  "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" --cmd "$slow" >"$T/one.out" 2>&1 &
  p1=$!
  sleep 2
  "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" --cmd "$slow" >"$T/two.out" 2>&1 &
  p2=$!
  rc1=0; rc2=0
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?
  [ "$(wc -l <"$T/ran" | tr -d ' ')" -eq 1 ]
  [ "$rc1" -eq 0 ]
  [ "$rc2" -eq 1 ]
  [ "$(cat "$T/two.out")" = "failed #7: another approval-refresh run is working in $WT" ]
  [ -f "$T/clone/$GD_REL/approval-refresh.flock" ]
  [ ! -e "$T/clone/$GD_REL/approval-refresh.lock" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  run env ORCHESTRATE_APPROVAL_REFRESH_WAIT=x "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone"
  [ "$status" -eq 2 ]
}

@test "three concurrent runs, 15 rounds: the approve commands never overlap" {
  printf '[]\n' >"$T/out.json"
  ar   # creates the worktree, so the rounds below all reuse it
  [ "$status" -eq 0 ]
  rewind
  # Each run fails after its approve command, so its rollback puts the worktree back at the PR head
  # and every run of every round gets as far as the approve command.
  stub="echo B >>$T/seq; sleep 0.2; echo E >>$T/seq; exit 3"
  export ORCHESTRATE_APPROVAL_REFRESH_WAIT=10   # opt in: each run waits for the others
  for round in $(seq 15); do
    : >"$T/seq"
    for n in 1 2 3; do "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" --cmd "$stub" >"$T/out$n" 2>&1 & done
    wait
    q=$(tr -d '\n' <"$T/seq")
    [ "$q" = BEBEBE ] || { echo "round $round: seq $q"; cat "$T"/out[123]; false; }
    for n in 1 2 3; do grep -q '^failed #7: approve command exit 3' "$T/out$n" || { cat "$T/out$n"; false; }; done
    [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  done
}
