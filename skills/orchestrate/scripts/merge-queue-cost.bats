#!/usr/bin/env bats
# What a merge-queue pass and a GitHub read must not spend (#796), and what the cheaper forms must
# still get right. Run: bats scripts/merge-queue-cost.bats

load merge_queue_setup

# count_calls NAME...: each NAME, first on PATH, appends its name to $FX/started and runs the real one.
count_calls() {
  local c
  mkdir -p "$BATS_TEST_TMPDIR/count"
  for c in "$@"; do
    printf '#!/bin/sh\necho %s >>"%s"\nexec "%s" "$@"\n' "$c" "$FX/started" "$(command -v "$c")" >"$BATS_TEST_TMPDIR/count/$c"
    chmod +x "$BATS_TEST_TMPDIR/count/$c"
  done
  : >"$FX/started"
}

@test "a plain read is printed byte for byte, by one process that also removes the temp dir" {
  # A NUL, a CR, a blank line, a body longer than one block and no newline at the end.
  { printf 'a\0b\r\n\r\n'; head -c 200000 /dev/zero | tr '\0' x; printf '\nend'; } >"$FX/body"
  { printf 'HTTP/2.0 200 OK\r\nX-A: b\r\n\r\n'; cat "$FX/body"; } >"$FX/answer"
  { stub_shebang; echo 'cat "$FX/answer"'; } >"$BATS_TEST_TMPDIR/bin/gh"
  mkdir "$BATS_TEST_TMPDIR/tmp"
  count_calls awk cat jq mktemp perl rm sed
  TMPDIR="$BATS_TEST_TMPDIR/tmp" PATH="$BATS_TEST_TMPDIR/count:$PATH" "$SCRIPTS/gh-read.sh" -- api repos/o/r >"$FX/got"
  cmp "$FX/got" "$FX/body"
  # mktemp, perl for the time limit, the stub's own cat, perl for the answer.
  [ "$(tr '\n' ' ' <"$FX/started")" = "mktemp perl cat perl " ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/tmp")" ]
  # Not `gh api`: nothing is split off, even from an answer that looks like headers.
  TMPDIR="$BATS_TEST_TMPDIR/tmp" "$SCRIPTS/gh-read.sh" -- pr diff 5 >"$FX/got"
  cmp "$FX/got" "$FX/answer"
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/tmp")" ]
}

@test "a read whose output cannot be written fails, and leaves no temp dir" {
  [ -e /dev/full ] || skip "no /dev/full here"
  { stub_shebang; echo 'echo answer'; } >"$BATS_TEST_TMPDIR/bin/gh"
  mkdir "$BATS_TEST_TMPDIR/tmp"
  local rc=0
  TMPDIR="$BATS_TEST_TMPDIR/tmp" "$SCRIPTS/gh-read.sh" -- pr diff 5 >/dev/full 2>/dev/null || rc=$?
  [ "$rc" -ne 0 ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/tmp")" ]
}

@test "a worktree with any change, on another branch or detached is an error; nothing is pushed" {
  local w how
  wt a
  enqueue a
  w=$BATS_TEST_TMPDIR/a
  for how in untracked modified staged deleted other detached gone; do
    case "$how" in
      untracked) echo x >"$w/#new" ;;
      modified) echo x >>"$w/a.txt" ;;
      staged) echo x >>"$w/a.txt"; git -C "$w" add a.txt ;;
      deleted) rm "$w/a.txt" ;;
      other) git -C "$w" switch -q -c a-other ;;
      detached) git -C "$w" switch -q --detach ;;
      gone) mv "$w" "$w.away" ;;
    esac
    run mqr run-once
    [ "$(outcome a)" = error ] || { echo "$how: $output"; false; }
    [[ "$output" == *"a: error (worktree dirty or not on a)"* ]] || { echo "$how: $output"; false; }
    [ "$how" != gone ] || mv "$w.away" "$w"
    git -C "$w" reset -q --hard; git -C "$w" clean -qfd; git -C "$w" switch -q a
    mqr retry a
  done
  run ! git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse -q --verify refs/heads/a
  run mqr run-once
  [ "$(outcome a)" = merged ]
}

@test "a pass over a queue that is set up makes no directory or queue file again" {
  wt a
  enqueue a
  echo '[]' >"$FX/checks.json"
  run mqr run-once
  [ "$(outcome a)" = waiting ]
  count_calls mkdir touch
  PATH="$BATS_TEST_TMPDIR/count:$PATH" run mqr run-once
  [ "$(outcome a)" = waiting ]
  [ ! -s "$FX/started" ] || { cat "$FX/started"; false; }
}
