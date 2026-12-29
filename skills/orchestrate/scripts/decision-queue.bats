#!/usr/bin/env bats
# decision-queue.sh (#823): the queue of owner decisions nobody has asked yet. Dedupe across
# pending, asked, answered and dropped, and against decisions.md; the order by what each unblocks;
# a malformed line refused, never dropped; one at a time; writers under one lock; a model test of
# random add, ask and mark runs. Asking through the decision session goes through the real
# decision.sh and relay.sh, with a gh that refuses every call. Run: bats scripts/decision-queue.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_READ_SLEEP=0
  export ORCHESTRATE_NOW=1794096000 # 2026-11-08T00:00:00Z
  export ORCHESTRATE_LEDGER_LOCK_WAIT=300 # a cap for a busy machine
  Q="$BATS_TEST_TMPDIR/triage/o__r/decisions-queue.md"
  ST="$ORCHESTRATE_STATE_DIR/o__r"
  export FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$FX"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  printf '#!/usr/bin/env bash\necho "$*" >>"$FX/calls"\necho "unexpected gh call: $*" >&2\nexit 9\n' >"$BATS_TEST_TMPDIR/bin/gh"
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

dq() { "$SCRIPTS/decision-queue.sh" "$1" --file "$Q" "${@:2}"; }
# qadd QUESTION BLOCKS [ARGS...]: a decision of o/r with two options.
qadd() { dq add --repo o/r --question "$1" --option "three: slower recovery" --option "five: more load" --blocks "$2" "${@:3}"; }
name_it() { "$SCRIPTS/tick.sh" set decisions-go-to "Owner questions" --quote "send all decisions to Owner questions" --repo o/r >/dev/null; }
items() { grep -c '^- \[' "$Q"; }

@test "add writes one documented line, and list puts the one that unblocks most first" {
  run qadd "which retry cap?" "#31"
  [ "$status" -eq 0 ]
  [ "$output" = "queued q1: o/r#31 which retry cap? (blocks #31)" ]
  run qadd "which port?" "#4, #5 o/x#9 o/r#5 #4" --meanwhile "8080"
  [ "$output" = "queued q2: o/r#4 which port? (blocks #4 #5 o/x#9)" ]
  qadd "which log level?" "o/x#2 #7" >/dev/null
  [ "$(sed -n 2p "$Q")" = "- [ ] q2 o/r#4 — which port? — options: three: slower recovery | five: more load — blocks: #4 #5 o/x#9 — meanwhile: 8080" ]
  [ "$(sed -n 1p "$Q")" = "# Owner decisions nobody has asked yet, best first: decision-queue.sh (its header has the format)." ]
  [ "$(dq list | cut -f1-4 | tr '\t\n' '  ')" = "q2 pending 3 o/r#4 q3 pending 2 o/r#7 q1 pending 1 o/r#31 " ]
  [ "$(sed -n 4p "$Q")" = "- [ ] q1 o/r#31 — which retry cap? — options: three: slower recovery | five: more load — blocks: #31 — meanwhile: what waits on it does not start" ]
  [ ! -e "$FX/calls" ]
}

@test "add refuses what it can't queue: no option pair, no blocked issue, a field with a dash or a pipe" {
  run dq add --repo o/r --question "q?" --option "a: x" --blocks "#1"
  [ "$status" -eq 2 ]
  run dq add --repo o/r --question "q?" --option "a: x" --option "b" --blocks "#1"
  [ "$status" -eq 2 ]
  run dq add --repo o/r --question "q?" --option "a: x | y" --option "b: z" --blocks "#1"
  [ "$status" -eq 2 ]
  run qadd "a — b?" "#1"
  [ "$status" -eq 2 ]
  run dq add --repo o/r --bogus x
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown argument: --bogus"* ]]
  run dq list --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: decision-queue.sh add"* ]]
  # What the parser would split wrongly: a field ending in " —" (it makes " — — " with the
  # separator) or starting with "— " (with "meanwhile: "), an option ending in " |", a ":" in an
  # option's NAME, an empty NAME. Nothing is written.
  qadd "kept?" "#2" >/dev/null
  cp "$Q" "$BATS_TEST_TMPDIR/before"
  for a in "--question|which one —" "--option|five: more load —" "--option|five: more load |" "--option|fi:ve: more load" "--option|: : more load" \
    "--meanwhile|wait —" "--meanwhile|— wait" "--meanwhile|—"; do
    run dq add --repo o/r --question "q?" --option "three: x" --blocks "#1" --option "five: y" "${a%%|*}" "${a#*|}"
    [ "$status" -eq 2 ] || { echo "accepted: $a"; false; }
    cmp -s "$Q" "$BATS_TEST_TMPDIR/before"
  done
  rm "$Q"
  run qadd "q?" ""
  [ "$status" -eq 2 ]
  [[ "$output" == *'"decision:" issue'* ]]
  run qadd "q?" "#1 1"
  [ "$status" -eq 2 ]
  run qadd "q?" "o/x#3"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--issue N"* ]]
  run qadd "q?" "o/x#3" --issue 8
  [ "$status" -eq 0 ]
  [ "$(dq list | cut -f4)" = "o/r#8" ]
  [ "$(items)" -eq 1 ]
}

# What the property test below drew with DQ_SEED=10778 when it failed (#866). The fields, not the
# seed: a change to that test changes what a seed draws.
@test "add refuses an option whose NAME is empty, which ask would refuse with the whole queue" {
  qadd "first?" "#1" >/dev/null
  cp "$Q" "$BATS_TEST_TMPDIR/before"
  run dq add --repo o/r --question 'q18 a"$(x)aa' --option ": : b" --option "m18: ebex y" --meanwhile " | b" --blocks "#2 #3"
  [ "$status" -eq 2 ]
  [[ "$output" == *"NAME"*": : b" ]]
  cmp "$Q" "$BATS_TEST_TMPDIR/before"
  run dq ask --here
  [ "$status" -eq 0 ]
  [[ "$output" == "q1 asked here"* ]]
}

@test "a decision is never queued twice: pending, asked, answered, dropped, or in decisions.md" {
  qadd "which retry cap?" "#31" >/dev/null
  qadd "which port?" "#4" >/dev/null
  qadd "which log level?" "#5" >/dev/null
  qadd "drop the old flag?" "#6" >/dev/null
  run qadd "Which  retry CAP" "#99"
  [ "$output" = "already pending: q1 o/r which retry cap?" ]
  dq ask --here >/dev/null # q1, first by id among equals
  dq mark --id q1 --answered >/dev/null
  dq ask --here >/dev/null
  dq mark --id q2 --dropped --why "settled in #4" >/dev/null
  dq ask --here >/dev/null
  run qadd "which retry cap" "#31"
  [ "$output" = "already answered: q1 o/r which retry cap?" ]
  run qadd "WHICH PORT?" "#4"
  [ "$output" = "already dropped: q2 o/r which port?" ]
  run qadd "which log level!" "#5"
  [ "$output" = "already asked: q3 o/r which log level?" ]
  # The same words for another repository are another decision.
  run dq add --repo o/x --question "which port?" --option "a: x" --option "b: y" --blocks "#4"
  [ "$output" = "queued q5: o/x#4 which port? (blocks #4)" ]
  mkdir -p "$ST"
  echo "- [x] #12 Which timeout? — 5s / 10s — recommend: 5s — blocks #40 — answered (2026-11-01, relayed)" >"$ST/decisions.md"
  run qadd "which timeout" "#40"
  [ "$output" = "already in decisions.md: - [x] #12 Which timeout? — 5s / 10s — recommend: 5s — blocks #40 — answered (2026-11-01, relayed)" ]
  [ "$(items)" -eq 5 ]
}

@test "ask goes one at a time from the top, and nothing is asked twice" {
  qadd "which retry cap?" "#31" >/dev/null
  qadd "which port?" "#4 #5" >/dev/null
  run dq ask --here
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "q2 asked here; ask the owner this, then record their words with:" ]
  [ "${lines[1]}" = 'decision.sh record --repo o/r --issue 4 --question which\ port\? --queue '"$Q"' --text "<the owner'"'"'s words>"' ]
  # Its decisions.md line, which that record command ticks (decision-unblock.bats runs it).
  [ "$(cat "$ST/decisions.md")" = "- [ ] #4 which port? — three / five — recommend: three — blocks #4 #5 — meanwhile: what waits on it does not start — asked here (2026-11-08)" ]
  [[ "$output" == *$'Question: which port?\n\nOptions:\n1. three (recommended): slower recovery\n2. five: more load\n\nBlocks: #4 #5'* ]]
  [ "$(sed -n 2p "$Q")" = "- [>] q2 o/r#4 — which port? — options: three: slower recovery | five: more load — blocks: #4 #5 — meanwhile: what waits on it does not start — asked (2026-11-08, here)" ]
  run dq ask --here
  [ "$status" -eq 3 ]
  [[ "$output" == *"one at a time: q2 o/r#4 which port? is asked"* ]]
  run dq mark --id q2 --answered --date 2026-11-09
  [ "$output" = "q2 answered" ]
  run dq mark --id q2 --dropped --why x
  [ "$status" -eq 3 ]
  run dq ask --here
  [[ "${lines[0]}" == "q1 asked here;"* ]]
  dq mark --id q1 --answered >/dev/null
  run dq ask --here
  [ "$output" = "nothing to ask" ]
  [ "$(dq list | cut -f1,2 | tr '\t\n' '  ')" = "q1 answered q2 answered " ]
  [ "$(sed -n 3p "$Q")" = "- [x] q2 o/r#4 — which port? — options: three: slower recovery | five: more load — blocks: #4 #5 — meanwhile: what waits on it does not start — asked (2026-11-08, here) — answered (2026-11-09)" ]
  run dq mark --id q9 --answered
  [ "$status" -eq 3 ]
  [ ! -e "$FX/calls" ]
}

@test "ask sends through decision.sh to the named session and keeps its relay id" {
  run dq ask
  [ "$output" = "nothing to ask" ]
  qadd "which retry cap?" "#31 #32" --meanwhile "three, easy to change" >/dev/null
  # No session named: decision.sh refuses, and the queue marks nothing.
  run dq ask
  [ "$status" -eq 3 ]
  [[ "$output" == *"tick.sh set decisions-go-to"*"q1 not marked"*"--here"* ]]
  [ "$(dq list | cut -f2)" = pending ]
  name_it
  run dq ask
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "q1 asked as r1" ]
  [[ "$output" == *"Question: which retry cap?"*"1. three (recommended): slower recovery"*"Blocks: #31 #32"*"Meanwhile: three, easy to change"* ]]
  [[ "$(cat "$Q")" == *" — asked (2026-11-08, r1)" ]]
  [ "$(cat "$ST/decisions.md")" = "- [ ] #31 which retry cap? — three / five — recommend: three — blocks #31 #32 — meanwhile: three, easy to change — sent (2026-11-08, r1)" ]
  [ ! -e "$FX/calls" ]
}

@test "a question asked another way since it was queued is not asked again, on any issue" {
  qadd "Which port?" "#4" >/dev/null
  # The audit path asks the same question for #5 through the decision session.
  name_it
  "$SCRIPTS/decision.sh" send --repo o/r --issue 5 --question "which port" --option "a: x" --option "b: y" \
    --blocks "#5" --meanwhile "m" >/dev/null
  for how in "" --here; do
    # shellcheck disable=SC2086
    run dq ask $how
    [ "$status" -eq 3 ]
    [[ "$output" == *"q1 is not asked: decisions.md has its question already: - [ ] #5 which port — "*"mark --id q1 --dropped"* ]]
    [ "$(dq list | cut -f2)" = pending ]
  done
  [ "$("$SCRIPTS/decision.sh" sent --repo o/r | cut -f1)" = r1 ]
  # Dropped as the refusal says, the next one is asked; and one asked here is not sent or asked
  # here again.
  dq mark --id q1 --dropped --why "asked in decisions.md" >/dev/null
  qadd "Which log level?" "#6" >/dev/null
  run dq ask --here
  [ "$status" -eq 0 ]
  for how in "" --here; do
    # shellcheck disable=SC2086
    run "$SCRIPTS/decision.sh" send --repo o/r --issue 6 --question "which log level?" --option "a: x" --option "b: y" --blocks "#6" --meanwhile "m" $how
    [ "$status" -eq 3 ]
    [[ "$output" == *"already asked here: #6 Which log level?"* ]]
  done
  [ ! -e "$FX/calls" ]
}

@test "a question asked here and withdrawn no longer blocks the same question on another issue" {
  qadd "Which port?" "#4" >/dev/null
  dq ask --here >/dev/null
  run "$SCRIPTS/decision.sh" withdraw --repo o/r --issue 4 --question "which port" --why "settled in the code"
  [ "$status" -eq 0 ]
  [[ "$output" == *"decision-queue.sh mark --id qN --dropped"* ]]
  dq mark --id q1 --dropped --why "settled in the code" >/dev/null
  run "$SCRIPTS/decision.sh" send --here --repo o/r --issue 5 --question "which port?" --option "a: x" --option "b: y" --blocks "#5" --meanwhile "m"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^- \[ \] #5 which port? ' "$ST/decisions.md")" -eq 1 ]
  [ ! -e "$FX/calls" ]
}

@test "the other order: one the queue asked is not sent again for another issue" {
  name_it
  qadd "Which port?" "#4" >/dev/null
  run dq ask
  [ "${lines[0]}" = "q1 asked as r1" ]
  run "$SCRIPTS/decision.sh" send --repo o/r --issue 5 --question "which  PORT" --option "a: x" --option "b: y" --blocks "#5" --meanwhile "m"
  [ "$status" -eq 3 ]
  [[ "$output" == *"already asked on #4 (sent): r1 Which port?"* ]]
  [ "$("$SCRIPTS/decision.sh" sent --repo o/r | cut -f1 | tr '\n' ' ')" = "r1 " ]
  [ "$(grep -c '^- ' "$ST/decisions.md")" -eq 1 ]
  [ ! -e "$FX/calls" ]
}

@test "a malformed line is refused with its number, and nothing is written" {
  qadd "which retry cap?" "#31" >/dev/null
  qadd "which port?" "#4" >/dev/null
  for bad in "which port? #4" \
    "- [ ] q3 o/r#9 — q? — options: a: x — blocks: #1 — meanwhile: m" \
    "- [ ] q3 o/r#9 — q? — options: a: x | b: y — blocks: — meanwhile: m" \
    "- [ ] q3 o/r#9 — q? — options: a: x | b: y — blocks: #1 — meanwhile: m — asked (2026-11-08, r3)" \
    "- [x] q3 o/r#9 — q? — options: a: x | b: y — blocks: #1 — meanwhile: m" \
    "- [ ] q3 o/r#9 — q? — options: a: x | b: y — blocks: #1 — meanwhile: m — maybe later" \
    "- [ ] q1 o/r#9 — q? — options: a: x | b: y — blocks: #1 — meanwhile: m" \
    "- [ ] q3 o/r#9 — Which port — options: a: x | b: y — blocks: #1 — meanwhile: m" \
    "- [ ] q3 o/r#9 — q? — options: a: x | b: y — blocks: 1 — meanwhile: m"; do
    cp "$Q" "$BATS_TEST_TMPDIR/good"
    printf '%s\n' "$bad" >>"$Q"
    cp "$Q" "$BATS_TEST_TMPDIR/before"
    for c in "list" "ask --here" "mark --id q1 --answered"; do
      # shellcheck disable=SC2086
      run dq $c
      [ "$status" -eq 4 ] || { echo "$c accepted: $bad"; false; }
      [[ "$output" == *"line 4 is not a decision"* ]]
      cmp -s "$Q" "$BATS_TEST_TMPDIR/before"
    done
    run qadd "a new one?" "#8"
    [ "$status" -eq 4 ]
    cmp -s "$Q" "$BATS_TEST_TMPDIR/before"
    cp "$BATS_TEST_TMPDIR/good" "$Q"
  done
  # Comments and blank lines are not decisions, and a CRLF file reads the same.
  printf '\n# a note\n' >>"$Q"
  sed 's/$/\r/' "$Q" >"$Q.crlf" && mv "$Q.crlf" "$Q"
  [ "$(dq list | cut -f1 | tr '\n' ' ')" = "q1 q2 " ]
}

@test "writers wait for one lock: parallel adds keep every decision, with distinct ids" {
  local i pids=()
  for i in 1 2 3 4 5 6 7 8; do
    qadd "question $i?" "#$i" >/dev/null 3>&- &
    pids+=($!)
  done
  for i in "${pids[@]}"; do wait "$i"; done
  [ "$(items)" -eq 8 ]
  [ "$(dq list | cut -f1 | sort -u | wc -l | tr -d ' ')" -eq 8 ]
  [ "$(dq list | cut -f5 | sort | tr '\n' ' ')" = "question 1? question 2? question 3? question 4? question 5? question 6? question 7? question 8? " ]
  # The same question from parallel runs is queued once.
  for i in 1 2 3 4; do qadd "the same one?" "#9" >/dev/null 3>&- & done
  wait
  [ "$(grep -c 'the same one' "$Q")" -eq 1 ]
  # A run that can't get the lock writes nothing.
  mkdir -p "${Q%/*}/ledger-lock/.lock"
  echo $$ >"${Q%/*}/ledger-lock/.lock/pid"
  ps -o lstart= -p $$ | sed 's/^ *//; s/ *$//; s/  */ /g' >"${Q%/*}/ledger-lock/.lock/start"
  cp "$Q" "$BATS_TEST_TMPDIR/before"
  ORCHESTRATE_LEDGER_LOCK_WAIT=0 run qadd "locked out?" "#1"
  [ "$status" -eq 7 ]
  cmp -s "$Q" "$BATS_TEST_TMPDIR/before"
}

# The model: a list of (question, rank, state) the test keeps itself, against the script after
# every step of a random run of add (new and repeated questions), ask --here and mark.
@test "model: random add, ask and mark runs keep the queue's order, states and dedupe" {
  local seed=${DQ_SEED:-$RANDOM} step k n r want got mq=() mr=() ms=() asked=""
  RANDOM=$seed
  echo "seed $seed (DQ_SEED=$seed to repeat)"
  for step in $(seq 40); do
    case $((RANDOM % 3)) in
      0) k=$((RANDOM % 8)) n=$((1 + RANDOM % 4)) r=""
        for ((i = 0; i < n; i++)); do r+=" #$((100 + RANDOM % 6))"; done
        qadd "question $k?" "$r" >/dev/null
        if [[ " ${mq[*]-} " != *" $k "* ]]; then
          mq+=("$k") ms+=(pending)
          mr+=("$(tr ' ' '\n' <<<"$r" | awk 'NF && !s[$0]++ { c++ } END { print c }')")
        fi ;;
      1) run dq ask --here
        if [[ -n "$asked" ]]; then [ "$status" -eq 3 ]; continue; fi
        [ "$status" -eq 0 ]
        # The model's top: the pending one with the highest rank, the first added among equals.
        want="" best=-1
        for i in "${!mq[@]}"; do
          if [[ "${ms[$i]}" == pending ]] && ((mr[i] > best)); then best=${mr[$i]} want=$i; fi
        done
        if [[ -z "$want" ]]; then [ "$output" = "nothing to ask" ]; continue; fi
        [[ "${lines[0]}" == "q$((want + 1)) asked here;"* ]] || { echo "step $step: asked ${lines[0]}, model q$((want + 1))"; false; }
        ms[want]=asked asked=$want ;;
      2) [[ -n "$asked" ]] || continue
        if ((RANDOM % 2)); then dq mark --id "q$((asked + 1))" --answered >/dev/null; ms[asked]=answered
        else dq mark --id "q$((asked + 1))" --dropped --why "not needed" >/dev/null; ms[asked]=dropped; fi
        asked="" ;;
    esac
    want=""
    for i in "${!mq[@]}"; do want+="q$((i + 1)) ${ms[$i]} question ${mq[$i]}?"$'\n'; done
    got=$(dq list 2>&1 | awk -F'\t' '$1 ~ /^q/ { print $1, $2, $5 }' | sort)
    [ "$got" = "$(printf '%s' "$want" | sort)" ] || { echo "step $step"; echo "got: $got"; echo "want: $want"; false; }
  done
}

# Property: whatever add accepts, from fields made of the separators' characters, reads back the
# same (ask --here prints each field as it was given) and leaves a queue every command still
# reads; whatever it refuses leaves the file as it was.
@test "property: anything add accepts is read back unchanged, through ask and mark" {
  local seed=${DQ_SEED:-$RANDOM} step edge parts=("a" "b" "c d" "e" "x y" " " "—" "|" ":" ": " "?" " — " " | " "\"\$(x)") f=() i j accepted=0
  RANDOM=$seed
  echo "seed $seed (DQ_SEED=$seed to repeat)"
  for step in $(seq 30); do
    f=()
    for i in 0 1 2 3; do
      f[i]=""
      # Plain words twice as often as the characters of the separators.
      for ((j = RANDOM % 4; j >= 0; j--)); do f[i]+=${parts[RANDOM % (RANDOM % 2 ? 5 : ${#parts[@]})]}; done
    done
    # Most options keep the NAME: COST shape, so that some get through.
    if ((RANDOM % 4)); then f[1]="n$step: ${f[1]}"; fi
    if ((RANDOM % 4)); then f[2]="m$step: ${f[2]}"; fi
    f[0]="q$step ${f[0]}"
    # Every other step breaks one rule of add's on purpose, each rule in turn: random words
    # seldom put a dash at the edge of a field, and never a tab or a line end in one. The other
    # fields are plain then, so that nothing else gets the decision refused.
    if ((step % 2)); then
      f=("q$step a" "n$step: b" "m$step: c d" "e")
      i=$((RANDOM % 4))
      edge=$((step / 2 % 8))
      case "$edge" in
        0) f[i]="— ${f[i]}" ;;
        1) f[i]+=" —" ;;
        2) i=$((RANDOM % 2 * 3)) f[i]="—" ;; # an option is never a dash alone: it has a ": "
        3) f[i]+=" — b" ;;
        4) f[i]+=$'\tb' ;;
        5) f[i]+=$'\nb' ;;
        6) f[3]+=$'\r' ;; # the end of the line, where the parser drops it
        7) i=$((1 + RANDOM % 2)) f[i]=": ${f[i]}" ;; # an option with an empty NAME (#866)
      esac
    fi
    Q="$BATS_TEST_TMPDIR/p$step/o__r/decisions-queue.md"
    export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/p$step/state"
    qadd "first?" "#1" >/dev/null
    cp "$Q" "$BATS_TEST_TMPDIR/before"
    run dq add --repo o/r --question "${f[0]}" --option "${f[1]}" --option "${f[2]}" --meanwhile "${f[3]}" --blocks "#2 #3"
    if ((status != 0)); then
      [ "$status" -eq 2 ] || { echo "step $step: exit $status: ${f[*]}"; false; }
      cmp -s "$Q" "$BATS_TEST_TMPDIR/before"
      continue
    fi
    accepted=$((accepted + 1))
    run dq ask --here
    [ "$status" -eq 0 ] || { echo "step $step: ask: $output"; false; }
    [[ "$output" == *$'\nQuestion: '"${f[0]}"$'\n\nOptions:\n1. '"${f[1]%%: *} (recommended): ${f[1]#*: }"$'\n2. '"${f[2]}"$'\n\nBlocks: #2 #3\nMeanwhile: '"${f[3]}" ]] ||
      { echo "step $step: fields [${f[0]}] [${f[1]}] [${f[2]}] [${f[3]}]"; echo "$output"; false; }
    dq mark --id q2 --dropped --why "not needed" >/dev/null || { echo "step $step: mark"; false; }
    [ "$(dq list | cut -f1,2 | tr '\t\n' '  ')" = "q1 pending q2 dropped " ] || { echo "step $step: list"; false; }
  done
  echo "accepted $accepted of 30"
}
