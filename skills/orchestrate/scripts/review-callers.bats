#!/usr/bin/env bats
# Callers of changed functions (#211): when a PR changes what an input means, the reviewer's
# verdict must list every caller. review-ledger.sh record --findings checks a ship verdict's
# findings file for the `input-meaning:` line and, for `changed`, the callers section; an
# incomplete ship is recorded as `incomplete`, holds the PR, and exits 6. The review brief and
# SKILL.md carry the rule. No gh calls. Run: bats scripts/review-callers.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ORCH="$(cd "$SCRIPTS/.." && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400
  ST="$ORCHESTRATE_STATE_DIR/o__r"; mkdir -p "$ST"
  F="$BATS_TEST_TMPDIR/findings.md"
}

rl() { "$SCRIPTS/review-ledger.sh" "$1" --repo o/r "${@:2}"; }
verdict_of() { rl latest --pr "$1" | cut -f3; }

@test "a ship with input-meaning unchanged is recorded as ship" {
  printf 'input-meaning: unchanged\ninvariant-changed: no\n\nNo findings.\n' >"$F"
  run rl record --pr 5 --verdict ship --head abc --findings "$F"
  [ "$status" -eq 0 ]
  [ "$(verdict_of 5)" = ship ]
  [ ! -s "$ST/holds" ]
}

@test "a ship with input-meaning changed and a callers section listing callers is recorded as ship" {
  cat >"$F" <<'EOF'
- Input-Meaning: Changed
- Invariant-Changed: No

## Callers of changed functions
- `explore.ts:88` -> `tapAt`: passes screenshot pixels — correct

## Findings
No findings.
EOF
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 0 ]
  [ "$(verdict_of 5)" = ship ]
}

@test "a ship whose findings declare no input-meaning line is incomplete: recorded, held, exit 6" {
  printf 'No findings.\n' >"$F"
  run rl record --pr 5 --verdict ship --head abc --note looks-good --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"incomplete ship: no input-meaning: changed|unchanged line; looks-good"* ]]
  [ "$(verdict_of 5)" = incomplete ]
  run grep -c '^5 until:review-ship .*review incomplete: incomplete ship' "$ST/holds"
  [ "$output" -eq 1 ]
  run rl blocked
  [ "$output" = $'5\tincomplete' ]
  # A complete ship afterwards releases the hold.
  printf 'input-meaning: unchanged\ninvariant-changed: no\n' >"$F"
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 0 ]
  [ ! -s "$ST/holds" ]
}

@test "input-meaning changed without the callers section is incomplete" {
  printf 'input-meaning: changed\ninvariant-changed: no\n\n## Findings\nNo findings.\n' >"$F"
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"input meaning changed but no Callers of changed functions section"* ]]
  [ "$(verdict_of 5)" = incomplete ]
}

@test "input-meaning changed with an empty callers section is incomplete" {
  printf 'input-meaning: changed\ninvariant-changed: no\n\n## Callers of changed functions\n\n## Findings\nNone.\n' >"$F"
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"the Callers of changed functions section lists no caller"* ]]
}

@test "the callers section is accepted as a heading or as an inline label (#443)" {
  local start n=0
  for start in '## Callers of changed functions' 'Callers of changed functions:' '**Callers of changed functions:**' \
    '**Callers of changed functions**:' '- callers of changed functions:'; do
    n=$((n + 1))
    printf 'input-meaning: changed\ninvariant-changed: no\n\n%s\n- `a.sh:12`: passes ms\n- foo.sh:12: passes ms\n\n## Findings\nNone.\n' "$start" >"$F"
    run rl record --pr "$n" --verdict ship --findings "$F"
    [ "$status" -eq 0 ]
    [ "$(verdict_of "$n")" = ship ]
  done
}

@test "an inline callers label followed directly by another label or heading lists no caller (#443)" {
  printf 'input-meaning: changed\ninvariant-changed: no\n\nCallers of changed functions:\n**Findings:**\nNone.\n' >"$F"
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"the Callers of changed functions section lists no caller"* ]]
  printf 'input-meaning: changed\ninvariant-changed: no\n\n**Callers of changed functions:**\n\n## Findings\nNone.\n' >"$F"
  run rl record --pr 6 --verdict ship --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"the Callers of changed functions section lists no caller"* ]]
  printf 'input-meaning: changed\ninvariant-changed: no\n\nCallers of changed functions:\nFindings:\n- a.sh:1: x\n' >"$F"
  run rl record --pr 7 --verdict ship --findings "$F"
  [ "$status" -eq 6 ]
  [ "$(verdict_of 7)" = incomplete ]
}

@test "with no callers section the note names the expected heading (#443)" {
  printf 'input-meaning: changed\ninvariant-changed: no\n\n## Findings\nNone.\n' >"$F"
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *'expected a "## Callers of changed functions" heading followed by at least one caller'* ]]
  [[ "$(rl latest --pr 5)" == *'expected a "## Callers of changed functions" heading followed by at least one caller'* ]]
}

@test "an incomplete ship on a PR held already keeps the hold and still exits 6" {
  rl record --pr 5 --verdict fix-first >/dev/null
  printf 'input-meaning: maybe\n' >"$F"
  run rl record --pr 5 --verdict ship --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"already held:"* ]]
  [ "$(verdict_of 5)" = incomplete ]
}

@test "--findings: unreadable file is exit 4 and records nothing; non-ship verdicts skip the check" {
  run rl record --pr 5 --verdict ship --findings "$BATS_TEST_TMPDIR/missing.md"
  [ "$status" -eq 4 ]
  [[ "$output" == *"could not read findings"* ]]
  [ ! -e "$ST/reviews.tsv" ]
  printf 'nothing\n' >"$F"
  run rl record --pr 5 --verdict fix-first --findings "$F"
  [ "$status" -eq 0 ]
  [ "$(verdict_of 5)" = fix-first ]
  run rl fix --pr 5 --findings "$F"
  [ "$status" -eq 2 ]
}

@test "the review brief requires the input-meaning line and the callers section; SKILL.md points to it" {
  b=$(cat "$ORCH/roles/review.md")
  [[ "$b" == *"## Callers of changed functions"* ]]
  [[ "$b" == *"input-meaning: changed"* ]]
  [[ "$b" == *"input-meaning: unchanged"* ]]
  [[ "$b" == *"internal ones included"* ]]
  [[ "$b" == *"record --findings"* ]]
  [[ "$b" == *'records it as `incomplete`'* ]]
  s=$(cat "$ORCH/SKILL.md")
  [[ "$s" == *"Callers of changed functions"* ]]
  [[ "$s" == *"--findings <file>"* ]]
}

# callers TEXT: check a ship whose callers section (a heading, then TEXT) is given; sets status.
callers() {
  printf 'input-meaning: changed\ninvariant-changed: no\n\n## Callers of changed functions\n\n%s\n' "$1" >"$F"
  run rl check --findings "$F"
}

@test "a prose line or a callers label that ends in a colon introduces the callers after it (#834)" {
  local s
  for s in \
    $'`decision.sh send` changed in two ways:\n- It now also refuses an empty answer.\n- `skills/orchestrate/scripts/decision-queue.sh` `ask` (:252): passes the right meaning.' \
    $'Same as the last review, with these changes:\n- cargo-seed.sh:333 baseline: as before.' \
    $'The limit is now in seconds, and these callers pass it:\n\n1. `a.sh:12` -> `wait_for`: seconds, correct' \
    $'The limit is now in seconds, so I grepped for it:\n\n```\n# every caller\na.sh:12: wait_for 30\n```' \
    $'- `boot-slot.sh:116` caller -> changed `device-lock.sh`\n  with a memory-named path:\n  correct' \
    $'- `f`, two callers:\n  - a.sh:3: ok\n\n**Findings:**\nNone.' \
    $'Callers checked:\n- `a.sh:3`: ok' \
    $'Callers I found:\n- `a.sh:3`: ok' \
    $'Two callers, both fine:\n- `a.sh:3`: ok' \
    $'All callers pass seconds:\n- `a.sh:3`: ok' \
    $'**Direct callers:**\n- `a.sh:3`: ok; no other callers' \
    $'Callers checked:\n- `ask` in `decision-queue.sh`: passes seconds' \
    $'Callers checked:\n- `a.sh` -> `f`: ok' \
    $'Callers checked:\n- worker.rs, line 40: ok' \
    $'Callers checked:\n- bin/tool:40 passes seconds'; do
    callers "$s"
    [ "$status" -eq 0 ] || { printf '%s\n%s\n' "$s" "$output"; false; }
  done
}

@test "a section that lists no caller is still caught after a prose line, label, code block or heading (#834)" {
  local s
  for s in \
    '`decision.sh send` changed in two ways:' \
    $'`decision.sh send` changed in two ways:\n\n## Findings\n- `a.sh:3`: a bug' \
    $'`decision.sh send` changed in two ways:\n- It now refuses an empty answer.\n- It now waits.' \
    $'`decision.sh send` changed in two ways:\n- `send` now refuses an empty answer.' \
    $'`decision.sh send` changed in two ways:\n- `decision.sh send` now refuses an empty answer.' \
    $'`decision.sh send` changed in two ways:\n- `send` in `decision.sh` now passes the answer on.' \
    $'`decision.sh send` changed in two ways:\n- `send()` waits.' \
    $'`decision.sh send` changed in two ways:\n\nFindings:\n- `a.sh:3`: a bug' \
    $'`decision.sh send` changed in two ways:\n\n**Findings:**\n- `a.sh:3`: a bug' \
    $'`decision.sh send` changed in two ways:\n\n**Findings**:\n- `a.sh:3`: a bug' \
    $'`decision.sh send` changed in two ways:\n\nThings I could not verify in this run on macOS:\n- `a.sh:3`: a bug' \
    $'I searched the whole tree for callers of the function:\nNo caller of `parse` was found.' \
    $'I searched the whole tree for callers of the function:\nNo caller of `parse` in `a.sh:3` or elsewhere.' \
    $'I searched the whole tree for callers of the function:\nNone, i.e. it is new.' \
    $'I searched the whole tree for callers of the function:\n\nNone found.' \
    $'I searched the whole tree for callers of the function:\n- none (`a.sh:3` is a comment)' \
    $'I searched the whole tree for callers of the function:\nThere are no other callers; `a.sh:3` is a comment.' \
    $'`a.sh` findings:\n- `a.sh`: bug' \
    $'`a.sh` findings:\n- `a.sh:3`: bug' \
    $'1. Findings:\n   `a.sh:3` is wrong' \
    $'1. Findings:\n   something is wrong' \
    $'No callers:\n- `a.sh:3` is a comment' \
    $'What I could not check:\n- `a.sh:3` on Linux' \
    $'Findings checked:\n- `a.sh:3`: fine' \
    $'```\n```' \
    $'```\n\n## Findings\n- `a.sh:3`: a bug'; do
    callers "$s"
    [ "$status" -eq 6 ] || { printf '%s\n%s\n' "$s" "$output"; false; }
    [[ "$output" == *"the Callers of changed functions section lists no caller"* ]]
  done
}
