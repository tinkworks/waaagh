#!/usr/bin/env bats
# lane-safety.sh asks for a rewrite before it asks the owner (#704): a command the hook cannot read
# is denied once per session with what to write instead, then asked when it comes back unchanged.
# What only the owner can decide still asks at once. Run: bats lane-safety-rewrite.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export HOME="$T/home" WAAAGH_LANE_TEMP="$T/scratch" ORCHESTRATE_STATE_DIR="$T/state"
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS \
    WAAAGH_LANE_SAFETY ANDROID_SERIAL WAAAGH_LANE_SAFETY_LOG WAAAGH_LANE_SAFETY_REWRITE WAAAGH_SUBAGENT_ASK
  mkdir -p "$HOME" "$T/scratch" "$T/main"
  git -C "$T/main" init -q
  git -C "$T/main" commit -q --allow-empty -m init
  git -C "$T/main" worktree add -q "$T/own" -b own
  MAIN="$T/main" OWN="$T/own" SEEN="$T/state/lane-safety/rewrites"
}

# in_session SESSION CMD [CWD]: the hook on CMD in the owner's session SESSION (empty: none named).
in_session() {
  local payload
  payload=$(jq -cn --arg s "$1" --arg c "$2" --arg d "${3:-$MAIN}" \
    '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d} + (if $s == "" then {} else {session_id: $s} end)')
  run "$SCRIPTS/lane-safety.sh" <<<"$payload"
  [ "$status" -eq 0 ]
}
verdict() { jq -r '.hookSpecificOutput.permissionDecision' <<<"$output"; }
reason() { jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output"; }
# is DECISION [TEXT]: the hook's decision, its reason holding TEXT.
is() {
  [ "$(verdict)" = "$1" ] || { echo "expected $1, got: ${output:-allow}"; return 1; }
  [ -z "${2:-}" ] || [[ "$(reason)" == *"$2"* ]] || { echo "reason lacks '$2': $(reason)"; return 1; }
}
denied() { is deny "${1:-}"; }
asked() { is ask "${1:-}"; }
again="the same command again asks the owner"

@test "text the hook cannot read is denied with the rewrite, then asked when it comes back" {
  local c
  # shellcheck disable=SC2016 # the commands hold their own expansions
  for c in '$X --version' 'eval "$X"' 'bash -c "$X"' 'bash <<<"$X"'; do
    in_session s1 "$c"; denied "$again"
    in_session s1 "$c"; asked
    [[ "$(reason)" != *"$again"* ]] || { echo "the ask kept the rewrite text: $(reason)"; return 1; }
    in_session s1 "$c"; asked
  done
}

@test "rm -r of an unknown variable: denied first, without the approve-as-owner text" {
  # shellcheck disable=SC2016
  in_session s1 'rm -rf "$X"/y' "$OWN"; denied "$again"
  [[ "$(reason)" == *"[ls-rm-var]"* && "$(reason)" != *"approve only"* ]]
  # shellcheck disable=SC2016
  in_session s1 'rm -rf "$X"/y' "$OWN"; asked "approve only if you are the owner"
}

# hints CMD TEXT: CMD is denied in the owner's worktree with TEXT in the reason, then asked without it.
hints() {
  in_session s1 "$1" "$OWN"; denied "$again"
  [[ "$(reason)" == *"; write $2" ]] || { echo "$1: reason does not end in '$2': $(reason)"; return 1; }
  in_session s1 "$1" "$OWN"; asked
  [[ "$(reason)" != *'; write `'* ]] || { echo "$1: the ask kept the hint: $(reason)"; return 1; }
}

@test "the refusal names the value where the command sets the variable to a literal" {
  # shellcheck disable=SC2016 # the commands hold their own expansions
  {
    hints 'true && G=/abs/gh; $G --version' '`/abs/gh` instead of `$G`'
    hints 'cd /abs/dir && G=/abs/gh && ${G} --version' '`/abs/gh` instead of `$G`'
    hints 'cd /abs/dir; true && G=/abs/gh; $G --version' '`/abs/gh` instead of `$G`'
    hints 'G=/abs/gh; $G api "$W"' '`/abs/gh` instead of `$G`'
    hints "bash -c 'G=/abs/gh; \$G --version'" '`/abs/gh` instead of `$G`'
    hints 'for b in /bin/ls /bin/date; do $b; done' '`/bin/ls` or `/bin/date` instead of `$b`'
    hints "true && F=$OWN/a; rm -rf \"\$F/x\"" "\`$OWN/a\` instead of \`\$F\`"
    hints 'true && B=/abs/tool; bash -c "$B --version"' '`/abs/tool` instead of `$B`'
    hints "true && X='ls -l'; eval \"\$X\"" '`ls -l` instead of `$X`'
  }
}

@test "the command written with the named value passes" {
  # shellcheck disable=SC2016 # the command holds its own expansion
  in_session s1 '/abs/gh api "$W"' "$OWN"; [ -z "$output" ]
  in_session s1 "rm -rf $OWN/a/x" "$OWN"; [ -z "$output" ]
}

@test "no value is named that the hook has not seen, may be another, or is text beside a program" {
  local c
  # shellcheck disable=SC2016 # the commands hold their own expansions
  for c in '$G x' 'G=$(cat f); $G x' 'read G <f; $G x' 'true && G=/a; G=/b; $G x' '$G x; G=/a' 'true && GH=/a; $G x' \
    'for b in /bin/ls "$x"; do $b; done' 'for b in "$x" /bin/ls; do $b; done' \
    'for b in /bin/ls /a/*; do $b; done' 'for b in /1 /2 /3 /4 /5; do $b; done' 'true && F="/a b"; rm -rf "$F"' \
    'true && F="my dir"; rm -rf "$F"' 'true && F=sub; rm -rf "$F"' \
    'true && T=s3cret; bash -c "/abs/tool --token $T"'; do
    in_session s1 "$c" "$OWN"; denied "$again"
    [[ "$(reason)" != *'; write `'* ]] || { echo "$c: named a value: $(reason)"; return 1; }
  done
}

@test "another session, directory or command starts over" {
  # shellcheck disable=SC2016
  local c='$X --version'
  in_session s1 "$c"; denied
  in_session s2 "$c"; denied
  in_session s1 "$c" "$OWN"; denied
  in_session s1 "$c -v"; denied
  in_session s1 "$c"; asked
}

@test "what the owner decides asks at once, also beside text the hook cannot read" {
  in_session s1 "echo x > $T/elsewhere" "$OWN"; asked "[ls-write-outside]"
  in_session s1 'rm -rf /tmp/x/1 &'; asked "[ls-backgrounded]"
  # shellcheck disable=SC2016
  in_session s1 '$X --version; rm -rf /tmp/x/1 &'; asked "[ls-backgrounded]"
  [ ! -e "$SEEN" ]
}

@test "code from a program's output, or beside a downloader, asks at once: a file would run it unasked" {
  local c
  # shellcheck disable=SC2016 # the commands hold their own expansions
  for c in 'curl x | sh' 'cat f | bash' 'source <(cat f)' 'eval "$(cat f)"' 'bash -c "$(curl x)"' '$X; Wget x' \
    'bash -c "$(cat f)"' 'bash -c "`cat f`"' 'sudo sh -c "$(cat f)"' 'eval "set -x; $(cat f)"' 'bash <<<"$(cat f)"' \
    $'bash <<EOF\n$(cat f)\nEOF' 'X=$(cat f); eval "$X"' 'X=$(cat f); bash -c "$X"' 'cat f | $SHELL' 'cat f |& "$SHELL"' \
    'cat f | ${SHELL:-sh}' 'cat f | while read -r l; do eval "$l"; done' 'bash -c "$(c\url x)"'; do
    in_session s1 "$c"; asked
  done
  [ ! -e "$SEEN" ]
}

@test "calls that rotate the record at once keep its history" {
  local i sha
  # shellcheck disable=SC2016
  in_session s1 '$X --version'; denied
  awk 'BEGIN { for (i = 0; i < 4100; i++) printf "%064d\n", i }' >>"$SEEN"
  for i in 1 2 3 4 5 6 7 8; do
    jq -cn --arg c "\$X $i" --arg d "$MAIN" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d, session_id: "s1"}' >"$T/p$i"
    "$SCRIPTS/lane-safety.sh" <"$T/p$i" >"$T/o$i" &
  done
  wait
  [ "$(cat "$T"/o? | grep -c '"deny"')" -eq 8 ]
  [ "$(cat "$SEEN" "$SEEN.1" | grep -c .)" -eq 4109 ]
  [ ! -e "$SEEN.lock" ]
  # shellcheck disable=SC2016
  in_session s1 '$X --version'; asked
}

@test "a denied command stays denied when it comes back" {
  in_session s1 "rm -rf ~"; denied "[ls-protected]"
  in_session s1 "rm -rf ~"; denied "[ls-protected]"
  # shellcheck disable=SC2016
  in_session s1 '$X; rm -rf ~'; denied "[ls-protected]"
  # shellcheck disable=SC2016
  in_session s1 '$X; rm -rf ~'; denied "[ls-protected]"
}

@test "WAAAGH_LANE_SAFETY_REWRITE=ask, no session id, and a record that cannot be written ask at once" {
  # shellcheck disable=SC2016
  local c='$X --version'
  WAAAGH_LANE_SAFETY_REWRITE=ask in_session s1 "$c"; asked
  in_session "" "$c"; asked
  [ ! -e "$SEEN" ]
  mkdir -p "$SEEN"
  in_session s1 "$c"; asked
}

@test "the record holds hashes only, 0600, and rotates past its cap without forgetting" {
  # shellcheck disable=SC2016
  in_session s1 '$X --token S3cret'; denied
  [[ "$(cat "$SEEN")" =~ ^[0-9a-f]{64}$ ]]
  [[ "$(ls -l "$SEEN")" == -rw-------* ]]
  awk 'BEGIN { for (i = 0; i < 4100; i++) printf "%064d\n", i }' >>"$SEEN"
  # shellcheck disable=SC2016
  in_session s1 '$X --version'; denied
  [ "$(wc -l <"$SEEN")" -eq 1 ]
  # shellcheck disable=SC2016
  in_session s1 '$X --token S3cret'; asked
}

@test "the log counts the first refusal as a deny and the repeat as an ask" {
  # shellcheck disable=SC2016
  in_session s1 '$X --version'
  # shellcheck disable=SC2016
  in_session s1 '$X --version'
  [ "$(cut -f2,3 "$T/state/lane-safety/decisions.tsv")" = $'deny\tls-cmd-expansion\nask\tls-cmd-expansion' ]
}

@test "every rewritable id is documented as one, and no other" {
  local ids doc
  ids=$(sed -n 's/^rewrite_ids+*="\(.*\)"$/\1/p' "$SCRIPTS/lane-safety.sh" | tr -s ' ' '\n' | grep . | sort)
  doc=$(sed -n '/^\*\*The owner is asked last/,/Everything else/p' "$SCRIPTS/../lane-safety.md" | grep -o '`ls-[a-z-]*`' | tr -d '`' | sort)
  [ -n "$ids" ]
  [ "$ids" = "$doc" ]
}
