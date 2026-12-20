#!/usr/bin/env bats
# merge-sensitive.bats, part 2 of 2 (split for CI shards, #112; every test keeps its name). Helpers: merge-sensitive-common.bash.

load merge-sensitive-common

@test "merge-result check: a clean merge that passes the check is clear" {
  catalog_repos y
  run ms check --head "$HEAD" --worktree "$BATS_TEST_TMPDIR/checkout" --check-cmd "$DUPCHECK"
  [ "$status" -eq 0 ]
  [[ "$output" == *"but the merge-result check passed"* ]]
  [ -z "$(git -C "$BATS_TEST_TMPDIR/checkout" worktree list | awk 'NR > 1')" ]
  [ "$(git -C "$BATS_TEST_TMPDIR/checkout" status --porcelain)" = "" ]
}

@test "merge-result check: a clean merge with a duplicate key is stale" {
  catalog_repos x
  run ms check --head "$HEAD" --worktree "$BATS_TEST_TMPDIR/checkout" --check-cmd "$DUPCHECK"
  [ "$status" -eq 3 ]
  [[ "$output" == *"and the merge-result check failed"* ]]
  [ -z "$(git -C "$BATS_TEST_TMPDIR/checkout" worktree list | awk 'NR > 1')" ]
}

@test "merge-result check: --worktree without --check-cmd is a usage error" {
  run ms check --head "$HEAD" --worktree "$BATS_TEST_TMPDIR"
  [ "$status" -eq 2 ]
}

@test "pr-merge: no patterns, the merge goes ahead and nothing extra is read" {
  run merge
  [ "$status" -eq 0 ]
  [[ "$output" == "merged 5 feedface" ]]
  ! grep -q "pulls/5/files" "$FX/calls"
}

@test "pr-merge: stale on a sensitive path refuses with exit 11, merges nothing, frees the lock" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  echo 3 >"$FX/behind"
  run merge
  [ "$status" -eq 11 ]
  [[ "$output" == stale:* ]]
  run ! grep -q "pr merge" "$FX/calls"
  [ -z "$(ls "$STATE/locks")" ]
  grep -q "refused stale: PR 5 touches merge-sensitive src/" "$STATE/merges.log"
}

@test "pr-merge: up to date on a sensitive path merges and frees the lock" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  run merge
  [ "$status" -eq 0 ]
  grep -q "pr merge" "$FX/calls"
  [ -z "$(ls "$STATE/locks")" ]
  grep -q "sensitive clear: PR 5 touches src/" "$STATE/merges.log"
}

@test "pr-merge: another PR holding the path lock is busy (exit 12); an expired lock is taken over" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"; echo $((ORCHESTRATE_NOW - 60)) >"$d/at"
  run merge
  [ "$status" -eq 12 ]
  [[ "$output" == "busy: PR 7 is merging over merge-sensitive path src/"* ]]
  run ! grep -q "pr merge" "$FX/calls"
  [ "$(cat "$d/pr")" = 7 ]
  echo $((ORCHESTRATE_NOW - 901)) >"$d/at"
  run merge
  [ "$status" -eq 0 ]
  [ ! -d "$d" ]
}

@test "pr-merge: a lock caught mid-write (no at) is busy, never expired; a TTL-old one is reclaimed (#525)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"   # pr written, at not yet
  run merge
  [ "$status" -eq 12 ]
  [[ "$output" == "busy: PR 7 is merging over merge-sensitive path src/ (lock being written)"* ]]
  run ! grep -q "pr merge" "$FX/calls"
  [ "$(cat "$d/pr")" = 7 ]
  [ ! -e "$d/at" ]
  # The same dir, its writer long gone: older than the TTL by its own mtime, so it is broken.
  touch -t 200001010000 "$d"
  run merge
  [ "$status" -eq 0 ]
  grep -q "pr merge" "$FX/calls"
  [ ! -d "$d" ]
}

@test "pr-merge: a live lock whose time cannot be formatted is still busy, never broken (#525)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"; echo 99999999999999999 >"$d/at"
  run merge
  [ "$status" -eq 12 ]
  [ "$output" = "busy: PR 7 is merging over merge-sensitive path src/ (lock since epoch 99999999999999999); try again after it" ]
  run ! grep -q "pr merge" "$FX/calls"
  [ "$(cat "$d/pr")" = 7 ]
}

@test "pr-merge: an expired lock is judged only under the guard; a run that cannot take it is busy (#525)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/" ORCHESTRATE_SENSITIVE_LOCK_WAIT=1
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"; echo $((ORCHESTRATE_NOW - 901)) >"$d/at"
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die;
    open(my $h, ">", $ARGV[1]) or die; close $h; sleep 30' "$STATE/sensitive.flock" "$FX/held" 3>&- &
  holder=$!
  for _ in $(seq 1 50); do [ -e "$FX/held" ] && break; sleep 0.1; done
  [ -e "$FX/held" ]
  run merge
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  [ "$status" -eq 12 ]
  [[ "$output" == "busy: another run is taking or releasing a merge-sensitive lock"* ]]
  [[ "$output" != *"left to expire"* ]] # it took no lock: no second wait, no release warning
  run ! grep -q "pr merge" "$FX/calls"
  [ "$(cat "$d/pr")" = 7 ]
  # The guard free again (its holder gone): the dead run's expired lock is reclaimed.
  run merge
  [ "$status" -eq 0 ]
  [ ! -d "$d" ]
}

@test "pr-merge: two runs that both find the same expired lock: exactly one takes it (#525)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"; echo $((ORCHESTRATE_NOW - 901)) >"$d/at"
  # gh for PRs 5 and 6; PR 5's merge waits for $FX/go, so it still holds the lock when 6 tries.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
all="$*"
echo "$all" >>"$FX/calls"
case "$all" in
  "api --paginate repos/o/r/pulls/"*"/files"*) cat "$FX/files" ;;
  "api repos/o/r/pulls/"*) echo main ;;
  "api repos/o/r/compare/main..."*) cat "$FX/behind" ;;
  "pr view"*) if [ -f "$FX/merged-$3" ]; then echo '{"state":"MERGED","mergeCommit":{"oid":"feedface"}}';
    else jq -n --arg h "$(cat "$FX/head")" '{state: "OPEN", isDraft: false, isCrossRepository: false,
      headRefOid: $h, author: {login: "me"}, mergeable: "MERGEABLE", autoMergeRequest: null}'; fi ;;
  "pr merge"*) if [ "$3" = 5 ]; then for _ in $(seq 1 200); do [ -e "$FX/go" ] && break; sleep 0.1; done; fi
    echo MERGED >"$FX/merged-$3" ;;
  *) echo "unexpected gh call: $all" >&2; exit 9 ;;
esac
STUB
  # rm of a lock: the first caller (PR 5, having judged the lock expired) waits up to 2 s for a
  # second caller, so both judge the same expired lock before either removes it.
  cat >"$BATS_TEST_TMPDIR/bin/rm" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"/locks/sensitive-"*)
    if mkdir "$FX/rm-first" 2>/dev/null; then
      for _ in $(seq 1 20); do [ -e "$FX/rm-second" ] && break; sleep 0.1; done
    else : >"$FX/rm-second"; fi ;;
esac
exec /bin/rm "$@"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh" "$BATS_TEST_TMPDIR/bin/rm"
  merge >"$FX/out5" 2>&1 3>&- &
  first=$!
  for _ in $(seq 1 50); do [ -d "$FX/rm-first" ] && break; sleep 0.1; done
  [ -d "$FX/rm-first" ]
  run env ORCHESTRATE_DIRECT_MERGE=1 "$SCRIPTS/pr-merge.sh" --repo o/r --pr 6 --head "${HEAD:0:9}" --evidence test
  touch "$FX/go"
  rc5=0; wait "$first" || rc5=$?
  [ "$status" -eq 12 ] || { echo "PR 6: exit $status: $output"; return 1; }
  [[ "$output" == "busy: PR 5 is merging over merge-sensitive path src/"* ]]
  [ "$rc5" -eq 0 ] || { echo "PR 5: exit $rc5: $(cat "$FX/out5")"; return 1; }
  [ "$(grep -c "^pr merge" "$FX/calls")" -eq 1 ]
  grep -q "^pr merge 5" "$FX/calls"
  [ ! -d "$d" ]
}

@test "pr-merge: the merge-result check lets a behind PR merge without a refresh" {
  catalog_repos y
  run merge --worktree "$BATS_TEST_TMPDIR/checkout" --merge-check "$DUPCHECK"
  [ "$status" -eq 0 ]
  grep -q "pr merge" "$FX/calls"
  rm -f "$FX/merged"; : >"$FX/calls"
  run merge
  [ "$status" -eq 11 ]
}

@test "merge-queue: a stale refusal leaves the item waiting; the next pass merges main in and pushes again" {
  # The real merge-queue.sh, with a pr-merge.sh stub (ORCHESTRATE_SCRIPTS_DIR, #233) that answers
  # with the exit code in $FX/pm-rc.
  S="$BATS_TEST_TMPDIR/s"; mkdir -p "$S"
  export ORCHESTRATE_SCRIPTS_DIR="$S"
  printf '#!/usr/bin/env bash\necho "$*" >>"$FX/pm-calls"\nexit "$(cat "$FX/pm-rc")"\n' >"$S/pr-merge.sh"
  chmod +x "$S/pr-merge.sh"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  "pr list"*"--state open"*) jq -n --arg h "$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/pr)" '[{number: 5, headRefOid: $h}]' ;;
  "pr view"*) echo '{"state":"OPEN"}' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  catalog_repos y
  git -C "$BATS_TEST_TMPDIR/checkout" switch -q pr
  export ORCHESTRATE_DIRECT_MERGE=1
  echo body >"$BATS_TEST_TMPDIR/body.md"
  "$SCRIPTS/merge-queue.sh" add --repo o/r --id q1 --worktree "$BATS_TEST_TMPDIR/checkout" --branch pr \
    --title t --body-file "$BATS_TEST_TMPDIR/body.md"
  echo 11 >"$FX/pm-rc"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"q1: waiting (base moved past a merge-sensitive path"* ]]
  first=$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/pr)
  # main moves again; the next pass must not resume at the stale head.
  git -C "$BATS_TEST_TMPDIR/seed" switch -q main
  echo more >"$BATS_TEST_TMPDIR/seed/other.txt"
  git -C "$BATS_TEST_TMPDIR/seed" add other.txt
  git -C "$BATS_TEST_TMPDIR/seed" commit -qm "main moves"
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin main
  echo 0 >"$FX/pm-rc"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"q1: merged"* ]]
  second=$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/pr)
  [ "$first" != "$second" ]
  git -C "$BATS_TEST_TMPDIR/origin.git" merge-base --is-ancestor refs/heads/main refs/heads/pr
  [ "$(wc -l <"$FX/pm-calls")" -eq 2 ]
}

@test "merge-queue: a busy refusal leaves the item waiting" {
  grep -q '12) set_outcome "$qid" waiting "another merge holds a merge-sensitive path lock"' "$SCRIPTS/merge-queue.sh"
}

@test "constants: judged on the worktree before any base merge; recorded with a PR, not without (#449)" {
  const_repos
  # A value above main's with no rival: clear. A diff that does not touch the file reads nothing.
  run msc --worktree "$BATS_TEST_TMPDIR/a" --pr 4
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 4 sets no version constant that main or an earlier open PR has" ]
  grep -q -- "pr list --repo o/r --state open --base main" "$FX/calls"
  rm "$FX/calls"
  git -C "$BATS_TEST_TMPDIR/seed" switch -q -c other
  run msc --worktree "$BATS_TEST_TMPDIR/seed"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: the branch of $BATS_TEST_TMPDIR/seed touches no version constant's file" ]
  [ ! -f "$FX/calls" ]
  # main takes 8 (a merged): b, not yet merged with main, is stale; with no PR nothing is recorded.
  git -C "$BATS_TEST_TMPDIR/a" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/b" fetch -q origin
  run msc --worktree "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: the branch of $BATS_TEST_TMPDIR/b sets version constant c.txt to 8 (V=8) and main already has 8; take the next value, merge main in and wait for a green run" ]
  [ ! -f "$STATE/version-constants.stale" ]
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant c.txt to 8 (V=8) and main already has 8;"* ]]
  [ "$(cat "$STATE/version-constants.stale")" = "5 c.txt 8" ]
  # Main merged in by hand: the diff no longer shows c.txt, the recorded entry still holds it.
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t merge -q --no-edit origin/main
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant c.txt to 8 at "*", recorded stale at 8 (main has 8);"* ]]
  # The lane takes 10, above the record and main: clear, and the entry goes.
  printf 'x\nV=10\n' >"$BATS_TEST_TMPDIR/b/c.txt"
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t commit -qam "b takes 10"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 0 ]
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "constants: an earlier open PR with the same value holds it; no worktree diff is unverified (#449)" {
  const_repos
  printf 'c.txt\tV=8\n' >"$FX/added-4"
  echo '[{"number":4,"isDraft":false,"files":[{"path":"c.txt"}]},{"number":6,"isDraft":false,"files":[{"path":"c.txt"}]}]' >"$FX/open.json"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant c.txt to 8 (V=8), which earlier open PR #4 sets to 8; after #4 merges, take the next value" ]
  run grep -c "pulls/6/files" "$FX/calls"
  [ "$output" = 0 ]
  # No PR yet: every open PR counts as earlier.
  printf 'c.txt\tV=9\n' >"$FX/added-6"
  run msc --worktree "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 3 ]
  [[ "$output" == *"which earlier open PR #4 sets to 8;"* ]]
  run msc --worktree "$BATS_TEST_TMPDIR/nowhere"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: could not diff HEAD against its merge-base with origin/main in $BATS_TEST_TMPDIR/nowhere" ]
  run msc --worktree "$BATS_TEST_TMPDIR/b" --head abcdef1
  [ "$status" -eq 2 ]
}

@test "constants: the branch's own open PR is not a rival, another PR's equal value still is (#449)" {
  const_repos
  printf 'c.txt\tV=8\n' >"$FX/added-5"
  echo '[{"number":5,"isDraft":false,"headRefName":"b","files":[{"path":"c.txt"}]}]' >"$FX/open.json"
  run msc --worktree "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: the branch of $BATS_TEST_TMPDIR/b sets no version constant that main or an earlier open PR has" ]
  echo '[{"number":5,"isDraft":false,"headRefName":"b","files":[{"path":"c.txt"}]},{"number":6,"isDraft":false,"headRefName":"x","files":[{"path":"c.txt"}]}]' >"$FX/open.json"
  printf 'c.txt\tV=8\n' >"$FX/added-6"
  run msc --worktree "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 3 ]
  [[ "$output" == *"which earlier open PR #6 sets to 8;"* ]]
}

@test "constants: a bump hidden by the lane's own merge of main before any check is still stale; a branch that never set it is clear (#554)" {
  const_repos
  git -C "$BATS_TEST_TMPDIR/a" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/b" fetch -q origin
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t merge -q --no-edit origin/main
  # Both made the same edit: the merge is clean and the diff no longer shows c.txt.
  [ "$(git -C "$BATS_TEST_TMPDIR/b" diff --name-only origin/main HEAD)" = "b.txt" ]
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant c.txt to 8 (its own commits at $(git -C "$BATS_TEST_TMPDIR/b" rev-parse --short=9 HEAD); a merge of main hides it from the diff) and main already has 8; take the next value, merge main in and wait for a green run" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 c.txt 8" ]
  # The lane takes 9 after the merge: above the record and main, clear.
  printf 'x\nV=9\n' >"$BATS_TEST_TMPDIR/b/c.txt"
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t commit -qam "b takes 9"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 0 ]
  [ ! -s "$STATE/version-constants.stale" ]
  # A branch that never touched V, with main (and its bump) merged in: clear, nothing read.
  git -C "$BATS_TEST_TMPDIR/seed" switch -q -c other
  echo o >"$BATS_TEST_TMPDIR/seed/o.txt"
  git -C "$BATS_TEST_TMPDIR/seed" add o.txt
  git -C "$BATS_TEST_TMPDIR/seed" -c user.email=t@example.com -c user.name=t commit -qm "other"
  git -C "$BATS_TEST_TMPDIR/seed" fetch -q origin
  git -C "$BATS_TEST_TMPDIR/seed" -c user.email=t@example.com -c user.name=t merge -q --no-edit origin/main
  rm -f "$FX/calls"
  run msc --worktree "$BATS_TEST_TMPDIR/seed" --pr 6
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 6 touches no version constant's file" ]
  [ ! -f "$FX/calls" ]
}

@test "constants: commits of HEAD that git cannot list are unverified, never clear (#554)" {
  const_repos
  real=$(command -v git)
  printf '#!/usr/bin/env bash\nfor a; do [ "$a" != rev-list ] || exit 128; done\nexec %q "$@"\n' "$real" >"$BATS_TEST_TMPDIR/bin/git"
  chmod +x "$BATS_TEST_TMPDIR/bin/git"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: could not list the commits of HEAD in $BATS_TEST_TMPDIR/b" ]
}

@test "stale writes: a lock that cannot be opened or taken, or a state dir that cannot be written, warns and keeps the verdict (#449)" {
  const_repos
  git -C "$BATS_TEST_TMPDIR/a" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/b" fetch -q origin
  # record: the lock path is a directory.
  mkdir "$STATE/version-constants.stale.lock"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [[ "$output" == *"warning: could not record PR 5 in $STATE/version-constants.stale"* ]]
  [ ! -f "$STATE/version-constants.stale" ]
  # forget: an entry the head's value has outgrown cannot be dropped.
  printf '5 c.txt 8\n' >"$STATE/version-constants.stale"
  printf 'x\nV=10\n' >"$BATS_TEST_TMPDIR/b/c.txt"
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t commit -qam "b takes 10"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning: could not drop PR 5 from $STATE/version-constants.stale"* ]]
  [ "$(cat "$STATE/version-constants.stale")" = "5 c.txt 8" ]
  rmdir "$STATE/version-constants.stale.lock"
  # A lock held elsewhere: given up on after MERGE_SENSITIVE_LOCK_WAIT seconds.
  printf 'x\nV=8\n' >"$BATS_TEST_TMPDIR/b/c.txt"
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t commit -qam "b back to 8"
  : >"$STATE/version-constants.stale"
  MERGE_SENSITIVE_LOCK_WAIT=1 run perl -MFcntl=:flock -e 'open(F, ">>", shift) or exit 7; flock(F, LOCK_EX) or exit 7; exit(system(@ARGV) >> 8)' \
    "$STATE/version-constants.stale.lock" "$SCRIPTS/merge-sensitive.sh" constants --repo o/r --base main --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [[ "$output" == *"warning: could not record PR 5"* ]]
  # The temp file cannot be written: nothing is replaced.
  : >"$STATE/version-constants.stale"
  chmod 500 "$STATE"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  chmod 700 "$STATE"
  [ "$status" -eq 3 ]
  [[ "$output" == *"warning: could not record PR 5"* ]]
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "version-constants.stale: ten concurrent writers lose no entry (one lock for the file, #449)" {
  const_repos
  git -C "$BATS_TEST_TMPDIR/a" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/b" fetch -q origin
  for n in 11 12 13 14 15 16 17 18 19 20; do
    msc --worktree "$BATS_TEST_TMPDIR/b" --pr "$n" >/dev/null 2>&1 &
  done
  wait
  [ "$(wc -l <"$STATE/version-constants.stale" | tr -d ' ')" -eq 10 ]
  [ "$(awk '{ print $1 }' "$STATE/version-constants.stale" | sort -n | paste -sd, -)" = "11,12,13,14,15,16,17,18,19,20" ]
  [ -f "$STATE/version-constants.stale.lock" ]
}

@test "merge-queue: two items bump V 7->8; after the first merges, the second is blocked before main is merged in (#449)" {
  const_repos
  queue_stubs
  # Pass 1: both pushed, neither ready (pr-merge exit 7): both waiting.
  echo 7 >"$FX/pm-rc-4"; echo 7 >"$FX/pm-rc-5"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: waiting"* && "$output" == *"qb: waiting"* ]]
  pushed=$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/b)
  # Pass 2: a merges; b resumes, the base moved over c.txt, and before merging main in it is
  # judged on its own diff: main already has 8. Blocked, recorded, never merged or pushed.
  rm "$FX/pm-rc-4"; rm "$FX/pm-rc-5"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: merged"* ]]
  [[ "$output" == *"qb: blocked (stale: PR 5 sets version constant c.txt to 8 (V=8) and main already has 8;"* ]]
  [ "$(grep -c -- '--pr 5' "$FX/pm-calls")" -eq 1 ]
  [ "$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/b)" = "$pushed" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 c.txt 8" ]
  run git -C "$BATS_TEST_TMPDIR/b" merge-base --is-ancestor origin/main HEAD
  [ "$status" -eq 1 ]
  # Merging main in would have been clean, the bump gone from the diff: exactly what was caught.
  t=$(git -C "$BATS_TEST_TMPDIR/b" merge-tree --write-tree HEAD origin/main)
  [ "$(git -C "$BATS_TEST_TMPDIR/b" diff --name-only origin/main "$t")" = "b.txt" ]
  # A later pass leaves it parked: only `retry` (after a new value) picks it up again.
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '--pr 5' "$FX/pm-calls")" -eq 1 ]
}

@test "merge-queue: an unverified constants check leaves the item waiting, unmerged and unpushed (#449)" {
  const_repos
  queue_stubs
  touch "$FX/rivals-fail"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: waiting (version constants unverified: the open PRs could not be read; will re-check)"* ]]
  [ ! -f "$FX/pm-calls" ]
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse -q --verify refs/heads/a
  [ "$status" -ne 0 ]
}

@test "merge-queue: a rival open PR with the same value blocks the item before anything is pushed; its own PR does not (#449)" {
  const_repos
  queue_stubs
  # PR 4 is qa's own (branch a) and already open; PR 9 is someone else's.
  printf '4\tc.txt\ta\n9\tc.txt\tother\n' >"$FX/open-rows"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: blocked (stale: the branch of $BATS_TEST_TMPDIR/a sets version constant c.txt to 8 (V=8), which earlier open PR #9 sets to 8;"* ]]
  [ ! -f "$FX/pm-calls" ]
  printf '4\tc.txt\ta\n' >"$FX/open-rows"
  run "$SCRIPTS/merge-queue.sh" retry qa --repo o/r
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" == *"qa: waiting"* || "$output" == *"qa: merged"* ]]
  [[ "$output" != *"qa: blocked"* ]]
}

@test "merge-queue: a constants check that exits unexpectedly is an error; no version-constants file never runs it (#449)" {
  const_repos
  queue_stubs
  printf '#!/usr/bin/env bash\nif [ "$1" = constants ]; then exit 5; fi\nexit 0\n' >"$S/merge-sensitive.sh"
  chmod +x "$S/merge-sensitive.sh"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" == *"qa: error (merge-sensitive.sh constants exit 5"* ]]
  rm "$STATE/version-constants"
  run "$SCRIPTS/merge-queue.sh" retry qa --repo o/r
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" != *"qa: error"* ]]
}

@test "merge-queue: exit 11 routes on pr-merge's last stale line even when a warning follows it (#449)" {
  const_repos
  queue_stubs
  rm -rf "$BATS_TEST_TMPDIR/b"
  sed -i.bak '/\tb\t/d' "$STATE/merge-queue/queue.tsv"
  echo 7 >"$FX/pm-rc-4"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  echo 11 >"$FX/pm-rc-4"
  printf 'stale: PR 4 sets version constant c.txt to 8 (V=8), which earlier open PR #3 sets to 8\nwarning: could not take sensitive.flock; left to expire\n' >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" == *"qa: blocked (PR 4: PR 4 sets version constant c.txt to 8"* ]]
}

@test "merge-queue: exit 11 routes on pr-merge's last line only; an older constant line is ignored (#449)" {
  const_repos
  queue_stubs
  rm -rf "$BATS_TEST_TMPDIR/b"
  sed -i.bak '/\tb\t/d' "$STATE/merge-queue/queue.tsv"
  echo 7 >"$FX/pm-rc-4"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" == *"qa: waiting"* ]]
  # An earlier pass's constant line stays in the log; this attempt's refusal is a plain stale.
  echo "stale: PR 4 sets version constant c.txt to 8 (V=8), which earlier open PR #3 sets to 8" >>"$STATE/merge-queue/logs/qa.log"
  echo 11 >"$FX/pm-rc-4"
  echo "stale: PR 4 touches merge-sensitive c.txt and is 1 commit(s) behind main, which touch c.txt" >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: waiting (base moved past a merge-sensitive path"* ]]
  [ -f "$STATE/merge-queue/qa.refresh" ]
}

@test "merge-queue: exit 9 with an unverified gate and nothing attempted is held under its reason; any other exit 9 is an unknown outcome (#575)" {
  const_repos
  queue_stubs
  rm -rf "$BATS_TEST_TMPDIR/b"
  sed -i.bak '/\tb\t/d' "$STATE/merge-queue/queue.tsv"
  echo 9 >"$FX/pm-rc-4"
  echo "unverified: PR 4 has 250+ commits (GitHub lists no more) and no --head was given, so a version bump hidden by a merge of the base cannot be ruled out; nothing was attempted" >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: held (PR 4 not merged, unverified: PR 4 has 250+ commits (GitHub lists no more) and no --head was given, so a version bump hidden by a merge of the base cannot be ruled out; pr-merge.sh attempted nothing, every pass re-checks it)"* ]]
  run "$SCRIPTS/merge-queue.sh" status --repo o/r
  [[ "$output" == *"qa"*"held"* ]]
  # Held, not parked: the next pass tries again. Its own exit 9 with no such line (the merge's
  # readback failed) is an unknown outcome, though an earlier pass's line is still in the log.
  echo "unverified: the merge of PR 4 may or may not have happened (exit 1, readback failed); run again to reconcile" >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: waiting (merge outcome unknown; will reconcile)"* ]]
  [ "$(grep -c -- '--pr 4' "$FX/pm-calls")" -eq 2 ]
}

@test "merge-queue: pr-merge's line for a paths failure that printed nothing holds the item under it, not an unknown outcome (#582)" {
  const_repos
  queue_stubs
  rm -rf "$BATS_TEST_TMPDIR/b"
  sed -i.bak '/\tb\t/d' "$STATE/merge-queue/queue.tsv"
  echo 9 >"$FX/pm-rc-4"
  echo "unverified: merge-sensitive.sh paths exited 2 with no output; nothing was attempted" >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: held (PR 4 not merged, unverified: merge-sensitive.sh paths exited 2 with no output; pr-merge.sh attempted nothing, every pass re-checks it)"* ]]
  [[ "$output" != *"merge outcome unknown"* ]]
}

@test "headers: -h prints exactly the header comment" {
  for s in merge-sensitive.sh pr-merge.sh merge-queue.sh; do
    [ "$("$SCRIPTS/$s" -h)" = "$(awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$SCRIPTS/$s")" ]
  done
}
