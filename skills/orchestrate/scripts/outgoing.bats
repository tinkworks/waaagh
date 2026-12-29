#!/usr/bin/env bats
# What waaagh sends is scanned with erk first (#759): outgoing.sh, and the scripts that write a brief or
# a message (relay.sh, decision.sh, cloud-dispatch.sh, hive-brain.sh). erk is testdata/erk-stub here;
# test.yml's `checks` runs outgoing.sh on the pinned release. Run: bats outgoing.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1794096000 # 2026-11-08
  STATE="$ORCHESTRATE_STATE_DIR/o__r"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/usr/bin/env bash\necho "unexpected gh call: $*" >&2; exit 9\n' >"$BATS_TEST_TMPDIR/bin/gh"
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  own_issues
  # Put together here, so that no scanner takes this file for a leak.
  KEY="ghp_$(printf 'aB3d%.0s' 1 2 3 4 5 6 7 8 9)"
  MARK="[ERK:github-pat:0a1b2c3d]"
}

O() { "$SCRIPTS/outgoing.sh" "$1" --repo o/r "${@:2}"; }
R() { "$SCRIPTS/relay.sh" "$1" --repo o/r "${@:2}"; }
C() { "$SCRIPTS/cloud-dispatch.sh" "$1" --repo o/r --issue 7 --base main --no-blocker-check "${@:2}"; }
message() { jq -r '.job_config.ccr.events[0].data.message.content' <<<"$1"; }
# no_key: the fake key is in no file under the state directory, and not in $output.
no_key() {
  [[ "$output" != *"$KEY"* ]] || { echo "the key was printed"; return 1; }
  ! grep -rlF -- "$KEY" "$ORCHESTRATE_STATE_DIR" || { echo "the key was written"; return 1; }
}

@test "a clean text is printed as it came, from a file or stdin, and nothing is held" {
  printf 'Fix #7.\n\nRun the tests.\n' >"$BATS_TEST_TMPDIR/brief.md"
  run O check --what "brief for #7" --file "$BATS_TEST_TMPDIR/brief.md"
  [ "$status" -eq 0 ]
  [ "$output" = "$(cat "$BATS_TEST_TMPDIR/brief.md")" ]
  run O check --what "brief for #7" <"$BATS_TEST_TMPDIR/brief.md"
  [ "$status" -eq 0 ]
  [ "$output" = "$(cat "$BATS_TEST_TMPDIR/brief.md")" ]
  run O list
  [ "$output" = "nothing is held" ]
}

@test "a brief with a fake key is held, and the redacted brief is what goes out" {
  printf 'Fix #7.\nUse %s to push.\n' "$KEY" >"$BATS_TEST_TMPDIR/brief.md"
  run --separate-stderr O check --what "brief for #7" --file "$BATS_TEST_TMPDIR/brief.md"
  [ "$status" -eq 11 ]
  [ -z "$output" ]
  [[ "$stderr" == *"held h1: erk found what looks like a secret in the brief for #7:"* ]]
  [[ "$stderr" == *"line 2 column 5 github-pat"* ]]
  [[ "$stderr" != *"$KEY"* ]]
  no_key
  run O list
  [ "$output" = $'h1\tline 2 column 5 github-pat\tbrief for #7' ]
  run O show --id h1
  [[ "$output" == *"Use $MARK to push."* ]]
  run O release --id h1
  [ "$status" -eq 0 ]
  [ "$output" = $'Fix #7.\nUse '"$MARK to push." ]
  run O list
  [ "$output" = "nothing is held" ]
  # What was released passes the gate itself.
  run O check --what "brief for #7" < <(O release --id h1)
  [ "$status" -eq 0 ]
  no_key
}

@test "without erk, or when it fails, nothing goes out" {
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" run --separate-stderr O check --what x <<<"clean"
  [ "$status" -eq 12 ]
  [ -z "$output" ]
  [[ "$stderr" == *"not sent: erk not found"*"install erk"* ]]
  ERK_STUB_FAIL=1 run --separate-stderr O check --what x <<<"clean"
  [ "$status" -eq 12 ]
  [ -z "$output" ]
  # An erk that finds something but cannot redact it, or whose redacted text still has a finding.
  printf '#!/usr/bin/env bash\ncat >/dev/null\necho "-:1:1 github-pat [ERK:x]"; exit 1\n' >"$BATS_TEST_TMPDIR/bad-erk"
  chmod +x "$BATS_TEST_TMPDIR/bad-erk"
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/bad-erk" run --separate-stderr O check --what x <<<"text"
  [ "$status" -eq 12 ]
  [[ "$stderr" == *"no clean redacted text"* ]]
  [ ! -e "$STATE/held/h1.what" ]
}

@test "usage: check needs one line of --what and a readable file, an unknown id is refused" {
  run O check <<<"x"
  [ "$status" -eq 2 ]
  run O check --what x --file "$BATS_TEST_TMPDIR/none"
  [ "$status" -eq 2 ]
  run O release --id ../x
  [ "$status" -eq 2 ]
  run O release --id h4
  [ "$status" -eq 3 ]
}

@test "relay.sh send holds a message with a key: no id, no ledger row; the released text goes to that peer only" {
  run --separate-stderr R send --to triage --owner-quote "use $KEY" --text "Rebase on main."
  [ "$status" -eq 11 ]
  [ -z "$output" ]
  [[ "$stderr" == *"message to triage"* ]]
  [ ! -s "$STATE/relay.tsv" ]
  no_key
  run R send --to triage --released h1
  [ "$status" -eq 3 ]
  [[ "$output" == *"has not released it"* ]]
  O release --id h1 >/dev/null
  run R send --to other --released h1
  [ "$status" -eq 3 ]
  run R send --to triage --released h1 --text x
  [ "$status" -eq 2 ]
  run R send --to triage --released h1
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = r1 ]
  [[ "$output" == *"> use $MARK"*"Rebase on main."*'Reply "ACK r1"'* ]]
  no_key
}

@test "relay.sh send --hive holds the call, and resend scans a message saved before the gate" {
  run --separate-stderr R send --hive s1 --intent steer --text "use $KEY"
  [ "$status" -eq 11 ]
  [ -z "$output" ]
  R send --hive s1 --intent steer --text "Use the REST path." >/dev/null
  echo "use $KEY" >"$STATE/relay/r1.txt"
  run R resend --id r1
  [ "$status" -eq 11 ]
  [[ "$output" == *"r1 not sent again"* && "$output" != *"$KEY"* ]]
  [ "$(awk -F'\t' '{ print $10 }' "$STATE/relay.tsv")" = 0 ]
}

@test "cloud-dispatch.sh brief and payload hold a brief with a key and take the released one" {
  local sub ref args
  for sub in brief payload; do
    for ref in "" implement; do
      rm -rf "$STATE/held"
      args=(--fixtures none ${ref:+--brief-ref "$ref"})
      [[ "$sub" == brief ]] || args+=(--env env_1 --source u)
      run --separate-stderr C "$sub" "${args[@]}" --note "push with $KEY"
      [ "$status" -eq 11 ]
      [ -z "$output" ]
      [[ "$stderr" == *"brief for o/r#7"*"github-pat"* ]]
      no_key
      O release --id h1 >/dev/null
      run C "$sub" "${args[@]}" --released h1
      [ "$status" -eq 0 ]
      if [[ "$sub" == payload ]]; then output=$(message "$output"); fi
      [[ "$output" == *"push with $MARK"* ]]
      no_key
    done
  done
  run C payload --issue 8 --fixtures none --env env_1 --source u --released h1
  [ "$status" -eq 3 ]
}

@test "decision.sh send with a key records no question and sends nothing" {
  "$SCRIPTS/tick.sh" set decisions-go-to decisions --quote "ask me there" --repo o/r >/dev/null
  run "$SCRIPTS/decision.sh" send --repo o/r --issue 7 --question "Rotate $KEY?" \
    --option "yes: it leaked" --option "no: it is a test key" --blocks none --meanwhile "nothing"
  [ "$status" -eq 11 ]
  [[ "$output" == *"message to decisions"* ]]
  no_key
  # Held text could be sent without its line in decisions.md, so a question is not held.
  [[ "$output" == *"ask again without the secret"* && "$output" != *"outgoing.sh release"* ]]
  [ ! -e "$STATE/held" ]
  [ "$(cat "$STATE/decisions.md" 2>/dev/null | grep -c Rotate || true)" -eq 0 ]
  [ ! -s "$STATE/relay.tsv" ]
}

@test "a released repair brief goes out as that repair only, not as the lane of its issue" {
  local args=(--fixtures none --env env_1 --source u)
  run C payload "${args[@]}" --brief-ref repair --pr 9 --note "push with $KEY"
  [ "$status" -eq 11 ]
  [[ "$output" == *"repair brief for o/r#7 PR #9"* ]]
  O release --id h1 >/dev/null
  run C payload "${args[@]}" --released h1
  [ "$status" -eq 3 ]
  run C payload "${args[@]}" --brief-ref repair --pr 8 --released h1
  [ "$status" -eq 3 ]
  run C payload "${args[@]}" --brief-ref repair --pr 9 --released h1
  [ "$status" -eq 0 ]
  [[ "$output" == *"cloud repair of PR #9"* && "$output" == *"$MARK"* ]]
  no_key
}

@test "decision.sh record posts and writes nothing when the decision or a step has a key" {
  # The stub gh fails every call: the scan comes before the first read.
  run "$SCRIPTS/decision.sh" record --repo o/r --issue 7 --text "Rotate $KEY."
  [ "$status" -eq 11 ]
  [[ "$output" == *"decision for #7"*"line 1 column"*"without the secret"* && "$output" != *"unexpected gh call"* ]]
  no_key
  run "$SCRIPTS/decision.sh" record --repo o/r --issue 7 --text "Rotate it." --step "revoke $KEY"
  [ "$status" -eq 11 ]
  no_key
  [ ! -s "$STATE/decisions.log" ]
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" run "$SCRIPTS/decision.sh" record --repo o/r --issue 7 --text "Ship it."
  [ "$status" -eq 12 ]
  [[ "$output" != *"unexpected gh call"* ]]
}

@test "learning.sh upstream --create opens no issue for a learning with a key" {
  mkdir -p "$STATE/learnings"
  printf -- '---\nid: 2026-11-08-t\ntitle: T\nscope: global\n---\nUse %s.\n' "$KEY" >"$STATE/learnings/2026-11-08-t.md"
  run "$SCRIPTS/learning.sh" upstream --repo o/r --id 2026-11-08-t --create
  [ "$status" -eq 11 ]
  [[ "$output" == *"learning 2026-11-08-t"*"take the secret out of"* && "$output" != *"$KEY"* ]]
  [ ! -e "$STATE/ops/upstream-2026-11-08-t.json" ]
}

@test "hive-brain.sh render refuses what erk finds, and renders nothing without erk" {
  mkdir -p "$ORCHESTRATE_STATE_DIR/o__a/learnings"
  printf -- '---\ntitle: T\nscope: repo\n---\nFine.\n' >"$ORCHESTRATE_STATE_DIR/o__a/learnings/t.md"
  run "$SCRIPTS/hive-brain.sh" render
  [ "$status" -eq 0 ]
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" run --separate-stderr "$SCRIPTS/hive-brain.sh" render
  [ "$status" -eq 12 ]
  [ -z "$output" ]
  # A finding only erk has: the patterns of the script's own do not know it.
  printf '#!/usr/bin/env bash\ncat >/dev/null\necho "-:3:1 high-entropy [ERK:x]"; exit 1\n' >"$BATS_TEST_TMPDIR/erk3"
  chmod +x "$BATS_TEST_TMPDIR/erk3"
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/erk3" run "$SCRIPTS/hive-brain.sh" render
  [ "$status" -eq 3 ]
  [[ "$output" == *"render lines 3 look like a credential"* ]]
}

@test "decision.sh send --here writes and shows no question with a key, and the queue doesn't suggest it" {
  local ask=(send --repo o/r --issue 7 --option "yes: it leaked" --option "no: it is a test key" --blocks none --meanwhile nothing --here)
  run "$SCRIPTS/decision.sh" "${ask[@]}" --question "Rotate $KEY?"
  [ "$status" -eq 11 ]
  [[ "$output" == *"decision question"*"ask again without the secret"* ]]
  no_key
  [ ! -s "$STATE/decisions.md" ]
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" run "$SCRIPTS/decision.sh" "${ask[@]}" --question "Rotate it?"
  [ "$status" -eq 12 ]
  [ ! -s "$STATE/decisions.md" ]
  local q="$BATS_TEST_TMPDIR/queue.md"
  "$SCRIPTS/tick.sh" set decisions-go-to decisions --quote "ask me there" --repo o/r >/dev/null
  "$SCRIPTS/decision-queue.sh" add --file "$q" --repo o/r --question "Rotate it?" --option "a: x" --option "b: y" --blocks "#7"
  ORCHESTRATE_ERK="$BATS_TEST_TMPDIR/no-erk" run "$SCRIPTS/decision-queue.sh" ask --file "$q"
  [ "$status" -eq 12 ]
  [[ "$output" == *"q1 not marked"* && "$output" != *"--here"* ]]
}
