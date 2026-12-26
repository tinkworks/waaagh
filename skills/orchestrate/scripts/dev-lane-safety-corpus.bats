#!/usr/bin/env bats
# dev/lane-safety-corpus.sh (#639): the committed corpus replays with no change on this checkout's
# lane-safety.sh, and the hook from before the literal-variable fix (cd46b4f, before #646) fails it.
# Small corpora and stub hooks show each finding: a changed decision, another rule, a malformed or
# unscrubbed row; small logs show what the harvest replaces and leaves out.
# Under bashcov's xtrace every real hook call is slow: there only the stub hooks run.
# Run: bats dev-lane-safety-corpus.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  CORPUS=$ROOT/dev/lane-safety-corpus.sh
  REAL=$ROOT/testdata/lane-safety/corpus.tsv
  T=$BATS_TEST_TMPDIR
  PRE646=cd46b4f00d79792c87438f6e34d67f69c70c5ee0
}

traced() { [[ "${SHELLOPTS:-}" == *xtrace* ]]; }

# stub DECISION [REASON]: $T/hook answers DECISION (allow: no output) to every command.
stub() {
  if [[ "$1" == allow ]]; then printf '#!/bin/sh\ncat >/dev/null\n' >"$T/hook"
  else
    printf '#!/bin/sh\ncat >/dev/null\nprintf %%s '\''{"hookSpecificOutput":{"permissionDecision":"%s","permissionDecisionReason":"%s"}}'\''\n' \
      "$1" "${2:-}" >"$T/hook"
  fi
  chmod +x "$T/hook"
}
replay() { run "$CORPUS" --corpus "$T/c.tsv" --hook "$T/hook" -j 2; echo "$output"; }

@test "the committed corpus: this checkout's hook agrees with every row" {
  if traced; then skip "real hook calls are too slow under xtrace"; fi
  run "$CORPUS"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *" 0 findings"* ]]
}

@test "the hook from before the literal-variable fix fails: its false asks, and a value it trusted" {
  if traced; then skip "real hook calls are too slow under xtrace"; fi
  if ! git -C "$ROOT" cat-file -e "$PRE646^{commit}" 2>/dev/null; then
    [ "${SHFMT_REQUIRED:-}" != 1 ] || { echo "$PRE646 is not in this clone (CI fetches it)"; false; }
    skip "$PRE646 is not in this clone"
  fi
  # One false ask, and one refusal that hook lacked.
  grep -F "printf 'a (docs) b'; \$L record" "$REAL" >"$T/c.tsv"
  grep -F "rm -rf \$RANDOM" "$REAL" >>"$T/c.tsv"
  [ "$(wc -l <"$T/c.tsv")" -eq 2 ]
  run "$CORPUS" --corpus "$T/c.tsv" --rev "$PRE646"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"corpus.tsv:1: "*"expected allow [-], the hook says deny"* ]]
  [[ "$output" == *"corpus.tsv:2: "*"expected deny [ls-rm-var], the hook says allow"* ]]
  run "$CORPUS" --corpus "$T/c.tsv"
  [ "$status" -eq 0 ]
}

@test "a changed decision and a refusal by another rule are findings; spec rows are not replayed" {
  printf '# c\nrm a\tlane\tdeny\tls-rm-var\tbats:x\nrm b\tmain\tallow\t-\tbats:x\nrm c\toutside\tdeny\tls-protected\tbats:x\nrm d\tlane\tallow\trm\tspec:4\n' >"$T/c.tsv"
  stub deny "why [ls-rm-var]"
  replay
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:3: bats:x (main) `rm b`: expected allow [-], the hook says deny [ls-rm-var]'* ]]
  [[ "$output" == *'corpus.tsv:4: bats:x (outside) `rm c`: deny as expected, but by [ls-rm-var], not [ls-protected]'* ]]
  [[ "$output" == *"1 allow -> deny"* && "$output" == *"1 deny by another rule"* ]]
  [[ "$output" == *"3 rows replayed, 1 agree; 2 findings"* ]]
  # A hook from before the rule ids is held to the decisions only.
  stub deny "why"
  replay
  [[ "$output" == *"2 agree; 1 findings"* ]]
}

@test "a row with several rule ids: the hook must refuse by each, in any order (as the decision log has them)" {
  printf 'rm a\tlane\tdeny\tls-silenced,ls-rm-var\tbats:x\nrm b\tlane\tdeny\tls-rm-var,ls-protected\tbats:x\n' >"$T/c.tsv"
  stub deny "one [ls-silenced]; two [ls-rm-var]"
  replay
  [ "$status" -eq 1 ]
  [[ "$output" == *"corpus.tsv:2: "*"deny as expected, but by [ls-rm-var,ls-silenced], not [ls-rm-var,ls-protected]"* ]]
  [[ "$output" == *"2 rows replayed, 1 agree; 1 findings"* ]]
}

@test "the caller's lane-safety settings do not reach the hook: its decision log gets no corpus row" {
  printf 'ls\tlane\tallow\t-\tbats:x\n' >"$T/c.tsv"
  printf '#!/bin/sh\ncat >/dev/null\nenv | grep "^WAAAGH_LANE_SAFETY\|^WAAAGH_LANE_FORBID" >"%s"\nexit 0\n' "$T/env" >"$T/hook"; chmod +x "$T/hook"
  export WAAAGH_LANE_SAFETY_LOG=$T/mine.tsv WAAAGH_LANE_SAFETY_REWRITE=off WAAAGH_LANE_FORBID=$T
  replay
  [ "$status" -eq 0 ]
  [ -f "$T/env" ]
  # Only the sandbox's own: no log at all.
  [ "$(cat "$T/env")" = WAAAGH_LANE_SAFETY_LOG=off ] || { cat "$T/env"; return 1; }
}

@test "a hook that crashes is a finding, not an allow" {
  printf 'ls\tlane\tallow\t-\tbats:x\n' >"$T/c.tsv"
  printf '#!/bin/sh\ncat >/dev/null\nexit 1\n' >"$T/hook"; chmod +x "$T/hook"
  replay
  [ "$status" -eq 1 ]
  [[ "$output" == *"the hook says error"* ]]
}

@test "the hook gets <lane>, <checkout> and <nl> as paths and a newline, in the row's cwd" {
  printf 'a <lane>/f<nl>b <checkout>\tlane\tallow\t-\tbats:x\n' >"$T/c.tsv"
  printf '#!/bin/sh\ncat >"%s"\n' "$T/payload" >"$T/hook"; chmod +x "$T/hook"
  replay
  [ "$status" -eq 0 ]
  jq -e '.cwd as $d | ($d | endswith("/lane")) and .tool_input.command == "a \($d)/f\nb \($d | sub("/lane$"; "/main"))"' "$T/payload"
}

@test "malformed rows, a repeated row and a corpus with nothing to replay are findings" {
  stub allow
  printf 'a\tlane\tallow\tbats:x\nb\thome\tallow\t-\tbats:x\nc\tlane\tmaybe\t-\tbats:x\nd\tlane\tallow\t\tbats:x\ne\tlane\tallow\t-\tbats:x\ne\tlane\task\t-\tbats:x\n' >"$T/c.tsv"
  replay
  [ "$status" -eq 1 ]
  [[ "$output" == *"corpus.tsv:1: not 5 tab-separated columns"* ]]
  [[ "$output" == *"corpus.tsv:2: unknown cwd class (lane, main or outside)"* ]]
  [[ "$output" == *"corpus.tsv:3: unknown decision (allow, ask or deny)"* ]]
  [[ "$output" == *"corpus.tsv:4: an empty column"* ]]
  [[ "$output" == *"corpus.tsv:6: the same command and cwd class as line 5"* ]]
  printf 'a\tlane\tallow\trm\tspec:1\n' >"$T/c.tsv"
  replay
  [ "$status" -eq 1 ]
  [[ "$output" == *"no row to replay"* ]]
}

@test "a row that is not scrubbed is a finding that does not print it" {
  stub allow
  local tok="gh""p_abcdefghijklmnop"
  # Some also expect the wrong decision: the diff report must not print them either.
  {
    printf 'cat $HOME/x ~/y /tmp/z <lane>/home/f\tlane\tallow\t-\tbats:x\n'
    printf 'cat /Users/someone/x\tlane\tdeny\tls-protected\tbats:x\n'
    printf 'cc -I/home/someone/x\tlane\tallow\t-\tbats:x\n'
    printf 'echo x >/root/x\tlane\tallow\t-\tbats:x\n'
    printf 'echo %s\tlane\task\tls-silenced\tbats:x\n' "$tok"
    printf 'cat 0a1b2c3d-0000-1111-2222-333344445555\tlane\tallow\t-\tbats:x\n'
    printf 'ls /private/tmp/claude-501/p/s/scratchpad/f\tlane\tallow\t-\tbats:x\n'
    printf 'git log --author=a@corp.dev\tlane\tdeny\tls-protected\tbats:x\n'
  } >"$T/c.tsv"
  replay
  [ "$status" -eq 1 ]
  [[ "$output" != *"corpus.tsv:1:"* ]]
  local n
  for n in 2 3 4 5 6 7 8; do [[ "$output" == *"corpus.tsv:$n: not scrubbed"* ]] || { echo "line $n passed"; return 1; }; done
  [[ "$output" != *someone* && "$output" != *"$tok"* && "$output" != *corp.dev* ]]
  [[ "$output" == *"1 rows replayed, 1 agree; 7 findings"* ]]
  # Nor is a malformed row's text, whichever column it is in.
  printf 'x\t%s\tallow\t-\tbats:x\nx\tlane\t%s\t-\tbats:x\n' "$tok" "$tok" >"$T/c.tsv"
  replay
  [ "$status" -eq 1 ]
  [[ "$output" == *"corpus.tsv:1: "*"corpus.tsv:2: "* && "$output" != *"$tok"* ]]
}

@test "--harvest: asks and denies become scrubbed rows; secrets, addresses and cut commands are left out" {
  export HOME=/srv/me
  local id=0a1b2c3d-0000-1111-2222-333344445555 tok="gh""p_abcdefghijklmnop"
  row() { printf '2026-12-20T01:02:03Z\t%s\t%s\t%s\tsha\t%s\n' "$1" "$2" "$3" "$4"; }
  {
    row ask ls-rm-var /srv/me/wt/lane 'L=/srv/me/wt/lane/x; rm -rf $L /srv/me/wt/lane-2'
    row ask ls-silenced outside "rm -r /Users/bob/.claude/projects/-Users-bob-acme/$id 2>/dev/null"
    row deny ls-write-outside outside "echo x >/private/tmp/claude-501/-Users-bob-acme/$id/scratchpad/f"
    row ask ls-silenced outside 'gh api repos/Acme/secret-app; rm x 2>/dev/null'
    row ask ls-silenced outside 'gh api repos/Acme/secret-app; rm x 2>/dev/null'
    row allow - - 'ls'
    row ask ls-silenced outside 'TOKEN=[REDACTED] rm x 2>/dev/null'
    row ask ls-silenced outside "rm $tok 2>/dev/null"
    row ask ls-silenced outside 'rm a@corp.dev 2>/dev/null'
    row ask ls-silenced outside "$(printf 'x%.0s' {1..500})"
  } >"$T/log"
  printf 'secret-app\nacme\n' >"$T/names"
  "$CORPUS" --harvest "$T/log" --private "$T/names" >"$T/rows" 2>"$T/err"
  cat "$T/rows" "$T/err"
  {
    printf 'L=<lane>/x; rm -rf $L $HOME/wt/lane-2\tlane\task\tls-rm-var\tlog:2026-12-20\n'
    printf 'rm -r $HOME/.claude/projects/-project/ID 2>/dev/null\toutside\task\tls-silenced\tlog:2026-12-20\n'
    printf 'echo x >/tmp/scratchpad/f\toutside\tdeny\tls-write-outside\tlog:2026-12-20\n'
    printf 'gh api repos/private/private; rm x 2>/dev/null\toutside\task\tls-silenced\tlog:2026-12-20\n'
  } >"$T/want"
  diff "$T/want" "$T/rows"
  [[ "$(cat "$T/err")" == *"1 left out: cut short"*"3 left out: a secret or an email address"*"4 candidate rows"* ]]
}

@test "usage: exclusive or missing options, a missing file, an unknown revision" {
  : >"$T/log"
  run "$CORPUS" --hook "$T/hook" --rev HEAD; [ "$status" -eq 2 ]
  run "$CORPUS" --bogus; [ "$status" -eq 2 ]
  run "$CORPUS" -j 0; [ "$status" -eq 2 ]
  run "$CORPUS" --corpus "$T/none"; [ "$status" -eq 2 ]
  run "$CORPUS" --rev no-such-rev; [ "$status" -eq 2 ]
  run "$CORPUS" --private "$T/log"; [ "$status" -eq 2 ]
  run "$CORPUS" --harvest "$T/log"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--harvest needs --private"* ]]
}
