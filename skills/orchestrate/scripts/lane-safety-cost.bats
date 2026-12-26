#!/usr/bin/env bats
# What a lane-safety.sh call must not spend (#796): every Bash call pays for each process it starts.
# Run: bats scripts/lane-safety-cost.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
}

# fn NAME...: defines these functions of lane-safety.sh in this shell, from its own text.
fn() {
  local f
  for f in "$@"; do eval "$(awk -v f="$f() {" 'index($0, f) == 1 { on = 1 } on { print } on && (/^}/ || (index($0, f) == 1 && /}$/)) { exit }' "$SCRIPTS/lane-safety.sh")"; done
}

@test "normal says yes only to a path norm prints as it is" {
  fn norm normal
  for p in / /a /a/b /a.b/..c/d.. '/a b/*' /...; do
    normal "$p"
    [ "$(norm "$p")" = "$p" ]
  done
  for p in "" a ./a // /a/ /a//b /. /.. /a/. /a/.. /a/./b /a/../b $'/a\n'; do
    if normal "$p"; then echo "normal: $p" >&2; false; fi
  done
}

@test "judging a deletion runs norm only for a protected root that is not normal" {
  fn inside reaches normal norm phys phys_roots protected
  eval "real_$(declare -f norm)"
  norm() { echo "$1" >>"$T/norms"; real_norm "$1"; }
  fold_on() { :; }
  phys() { printf '%s\n' "$1"; }
  phys_roots=no exacts=(/ /h) trees=(/h/Library /usr) exacts_p=() trees_p=()
  phys_roots
  : >"$T/norms"
  for g in no self yes; do
    run protected /h/src/x "$g" ""
    [ "$status" -eq 1 ]
    run protected /h/src/x "$g" "" phys
    [ "$status" -eq 1 ]
  done
  run protected /h/Library/x no ""
  [ "$output" = /h/Library ]
  [ ! -s "$T/norms" ]
  # One spelled another way still counts, by its normal path; a single entry names it as spelled.
  trees=(/h/x/../keep/)
  run protected /h/keep/x no ""
  [ "$output" = /h/keep ]
  run protected /h/keep self ""
  [ "$output" = /h/x/../keep/ ]
  [ -s "$T/norms" ]
}

@test "the decision log scrubs a command of many lines with one process" {
  export HOME="$T/home" ORCHESTRATE_STATE_DIR="$T/state"
  unset WAAAGH_LANE_SAFETY WAAAGH_LANE_SAFETY_LOG WAAAGH_LANE_SAFETY_LOG_MAX WAAAGH_LANE_ROOT
  mkdir -p "$HOME" "$T/bin"
  for c in tr sed; do
    printf '#!/bin/sh\necho %s >>"%s"\nexec "%s" "$@"\n' "$c" "$T/calls" "$(command -v "$c")" >"$T/bin/$c"
    chmod +x "$T/bin/$c"
  done
  cmd=$'echo a\tb\r\necho \\\n  --token abc123 c\n\necho d'
  PATH="$T/bin:$PATH" "$SCRIPTS/lane-safety.sh" <<<"$(jq -cn --arg c "$cmd" --arg d "$T" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}')"
  [ "$(cat "$T/calls")" = sed ]
  [ "$(cut -f 6 "$T/state/lane-safety/decisions.tsv")" = 'echo a b  echo \   --token [REDACTED] c  echo d' ]
}

@test "a command with nothing to redact is logged without a sed, and as sed would write it" {
  export HOME="$T/home" ORCHESTRATE_STATE_DIR="$T/state"
  unset WAAAGH_LANE_SAFETY WAAAGH_LANE_SAFETY_LOG WAAAGH_LANE_SAFETY_LOG_MAX WAAAGH_LANE_ROOT
  mkdir -p "$HOME" "$T/bin"
  printf '#!/bin/sh\necho sed >>"%s"\nexec "%s" "$@"\n' "$T/calls" "$(command -v sed)" >"$T/bin/sed"
  chmod +x "$T/bin/sed"
  : >"$T/calls"
  PATH="$T/bin:$PATH" "$SCRIPTS/lane-safety.sh" <<<"$(jq -cn --arg c $'ls -la\t"é b"\r\n\nuptime\n' --arg d "$T" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}')"
  [ ! -s "$T/calls" ]
  [ "$(cut -f 6 "$T/state/lane-safety/decisions.tsv")" = 'ls -la "é b"   uptime' ]
}

@test "plain_cmd is no for every command the scrub changes" {
  eval "$(grep '^secret_\(hdr_\)\{0,1\}re=' "$SCRIPTS/lane-safety.sh")"
  fn scrub_cmd plain_cmd
  local c n=0
  # One or more per expression of scrub_cmd, in each case it takes, and none that relies on another's word.
  while IFS= read -r c; do
    n=$((n + 1))
    [ "$(printf '%s' "$c" | scrub_cmd)" != "$c" ] || { echo "not scrubbed: $c"; false; }
    if plain_cmd "$c"; then echo "plain: $c"; false; fi
    if plain_cmd "ls"$'\n\xff'"; $c"; then echo "plain after a byte that is no text: $c"; false; fi
  done <<'EOF'
echo ghp_a1
echo gho_a1
echo ghu_a1
echo ghs_a1
echo ghr_a1
echo github_pat_a1
echo glpat-a1
echo xoxa-a1
echo xoxb-a1
echo xoxp-a1
echo xoxr-a1
echo xoxs-a1
echo sk-a1
echo AKIAA1
x 'Cookie: a1'
x 'authorization: a1'
x 'Private-Auth: a1'
curl -u a:b1
curl --user=a:b1
docker login -p a1
sshpass -p a1 ssh h
mysql -pa1 db
mysqldump -p a1 db
mariadb -pa1 db
x Bearer a1
x bearer a1
x Basic a1
x basic a1
git clone x://u:p1@h/r
MY_TOKEN=a1 x
x --Secret=a1
PASSWORD=a1 x
PGPASSWD=a1 x
API_KEY=a1 x
apikey=a1 x
Access_Key=a1 x
x --token a1
x --client-secret a1
x --db-password a1
x -passwd a1
x --api_key a1
x --accesskey a1
EOF
  [ "$n" -eq 42 ]
  for c in 'ls -la' 'git push -u origin main' 'cargo t -p x && rm -rf build/out'; do plain_cmd "$c"; done
  if plain_cmd "$(printf '%2001s' x)"; then false; fi
}
