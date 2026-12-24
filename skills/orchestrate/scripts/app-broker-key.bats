#!/usr/bin/env bats
# app-broker-key.sh (#673), the owner's step that puts the App's key into each repository's app-broker
# environment. gh is a fake that records its arguments and stdin, and the key is generated for this
# run and belongs to nothing.
# Run: bats app-broker-key.bats

# The throwaway key, in the form GitHub gives (BEGIN RSA PRIVATE KEY; OpenSSL 3 writes the other form).
setup_file() {
  local k="$BATS_FILE_TMPDIR/k"
  openssl genrsa -out "$k.any" 2048 2>/dev/null
  openssl rsa -in "$k.any" -traditional -out "$k" 2>/dev/null || cp "$k.any" "$k"
  openssl pkcs8 -topk8 -nocrypt -in "$k.any" -out "$k.pkcs8"
  openssl ecparam -name prime256v1 -genkey -noout -out "$k.ec"
}

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" GH_READ_JITTER=0 GH_READ_FAKE_SLEEP=1
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  unset CLAUDECODE ORCHESTRATE_APP_LOGIN GH_DEBUG
  # Repositories: a and b are main-only, open allows a second branch, none has no environment,
  # hidden cannot be listed; a write to b fails while $FX/b-fails exists, and one
  # named in $FX/end ends as that file says.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FX/calls"
r=$(sed -nE 's#.*(tinkworks/[a-z]+).*#\1#p' <<<"$*") q="${*: -1}"
case "$*" in
  "api apps/tinkworks-bot --jq .id"*) echo 4242 ;;
  "api apps/"*) echo "HTTP 404: Not Found" >&2; exit 1 ;;
  "api repos/tinkworks/gone --jq "*) echo "HTTP 404: Not Found" >&2; exit 1 ;;
  "api repos/tinkworks/"*" --jq .default_branch"*) echo main ;;
  "api --paginate repos/tinkworks/hidden/environments?"*) echo "HTTP 403: Forbidden" >&2; exit 1 ;;
  "api --paginate repos/tinkworks/none/environments?"*) jq -r "$q" <<<'{"environments": []}' ;;
  "api --paginate repos/tinkworks/"*"/environments?"*)
    jq -r "$q" <<<'{"environments": [{"name": "app-broker", "deployment_branch_policy": {"custom_branch_policies": true, "protected_branches": false}}]}' ;;
  "api --paginate repos/tinkworks/open/environments/app-broker/deployment-branch-policies?"*)
    jq -r "$q" <<<'{"branch_policies": [{"type": "branch", "name": "main"}, {"type": "branch", "name": "work/*"}]}' ;;
  "api --paginate repos/tinkworks/"*"/environments/app-broker/deployment-branch-policies?"*)
    jq -r "$q" <<<'{"branch_policies": [{"type": "branch", "name": "main"}]}' ;;
  "secret set "*" --env app-broker -R tinkworks/"*)
    [[ -z "${GH_DEBUG:-}" ]] || echo "debug on" >>"$FX/debug"
    cat >"$FX/stdin.$3.${r#*/}"
    # A gh that repeats its input, which the script must not pass on.
    cat "$FX/stdin.$3.${r#*/}"; cat "$FX/stdin.$3.${r#*/}" >&2
    [[ ! -e "$FX/end.$3" ]] || . "$FX/end.$3"
    [[ "$r" != tinkworks/b || ! -e "$FX/b-fails" ]] || { echo "HTTP 422: no" >&2; exit 1; } ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  umask 077
  PEM="$BATS_TEST_TMPDIR/made up.pem"
  cp "$BATS_FILE_TMPDIR/k" "$PEM"
  NEEDLE=$(sed -n 5p "$PEM")   # a line of the key
  # The system's python3 first: a pyenv shim is a bash script that fails under bashcov's nounset.
  PY=/usr/bin/python3; [ -x "$PY" ] || PY=python3
}
# In a terminal: stdin is a pseudo-terminal, every other descriptor stays as it is (bashcov's trace
# has one: closed, the trace would land in the output).
tty() { "$PY" -c 'import os, subprocess, sys; m, s = os.openpty(); sys.exit(subprocess.run(sys.argv[1:], stdin=s, close_fds=False).returncode)' "$@"; }
key() { run tty "$SCRIPTS/app-broker-key.sh" --pem "$PEM" "$@"; }
writes() { grep -c '^secret ' "$FX/calls" || true; }
# The made-up key is in no output, no argument and no file but the pem and what gh got on stdin.
no_leak() {
  [[ -n "$NEEDLE" && "$output" != *"$NEEDLE"* && "$output" != *"BEGIN RSA"* && "$output" != *MADEUPTEXT* ]]
  [ -z "$(grep -F -e "$NEEDLE" "$FX/calls" 2>/dev/null || true)" ]
  [ -z "$(grep -rlF -e "$NEEDLE" "$BATS_TEST_TMPDIR" | grep -v -e '/made up.pem$' -e '/fx/stdin.GH_APP_PRIVATE_KEY.')" ]
}

@test "a dry run is the default: it checks every repository and writes nothing" {
  key tinkworks/a tinkworks/b
  [ "$status" -eq 0 ]
  [ "$output" = "App: tinkworks-bot (ID 4242); environment: app-broker; dry run, nothing is written
tinkworks/a: would set GH_APP_ID and GH_APP_PRIVATE_KEY (the environment allows only main)
tinkworks/b: would set GH_APP_ID and GH_APP_PRIVATE_KEY (the environment allows only main)
would set: 2 of 2 (tinkworks/a tinkworks/b)
Run it again with --apply to write." ]
  [ "$(writes)" -eq 0 ]
  no_leak
}

@test "--apply feeds the key to gh secret set on stdin only, and never shows it" {
  export GH_DEBUG=api
  key --apply tinkworks/a
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\n''tinkworks/a: set GH_APP_ID and GH_APP_PRIVATE_KEY'$'\n''set: 1 of 1 (tinkworks/a)' ]]
  [ "$(grep '^secret ' "$FX/calls")" = "secret set GH_APP_ID --env app-broker -R tinkworks/a
secret set GH_APP_PRIVATE_KEY --env app-broker -R tinkworks/a" ]
  [ "$(cat "$FX/stdin.GH_APP_ID.a")" = 4242 ]
  cmp "$PEM" "$FX/stdin.GH_APP_PRIVATE_KEY.a"
  [ ! -e "$FX/debug" ]   # gh's debug log would hold the request
  no_leak
  # Traced, too: the key is never in a variable or an argument.
  run tty bash -x "$SCRIPTS/app-broker-key.sh" --pem "$PEM" --app-id 7 --apply tinkworks/a
  [ "$status" -eq 0 ]
  no_leak
  [ "$(cat "$FX/stdin.GH_APP_ID.a")" = 7 ]
}

@test "a repository whose environment is not main-only, absent or unreadable is refused; the others are set" {
  key --apply tinkworks/open tinkworks/none tinkworks/hidden tinkworks/gone tinkworks/a
  [ "$status" -eq 1 ]
  [[ "$output" == *"tinkworks/open: refused: environment app-broker: exists, but does not allow only branch main (it allows: branch main, branch work/*)"* ]]
  [[ "$output" == *"tinkworks/none: refused: environment app-broker: absent"* ]]
  [[ "$output" == *"tinkworks/hidden: refused: environment app-broker: unknown"* ]]
  [[ "$output" == *"tinkworks/gone: refused: the repository cannot be read"* ]]
  [[ "$output" == *"set: 1 of 5 (tinkworks/a)"* ]]
  [[ "$output" == *"not done: tinkworks/open tinkworks/none tinkworks/hidden tinkworks/gone: fix and run it again" ]]
  [ "$(writes)" -eq 2 ]
  # Every one refused: still a report, and a dry run refuses the same.
  key tinkworks/open
  [ "$status" -eq 1 ]
  [[ "$output" == *"would set: 0 of 1"* ]]
}

@test "a failed write is reported by its status alone, and a second run finishes" {
  touch "$FX/b-fails"
  key --apply tinkworks/a tinkworks/b
  [ "$status" -eq 1 ]
  [[ "$output" == *"tinkworks/b: failed: GH_APP_ID (HTTP 422, gh exit 1): the ID may not be written, and the key was not sent. To finish: app-broker-key.sh --pem FILE --app-id 4242 --apply tinkworks/b"* && "$output" == *"set: 1 of 2 (tinkworks/a)"* ]]
  [ ! -e "$FX/stdin.GH_APP_PRIVATE_KEY.b" ]
  no_leak
  rm "$FX/b-fails"
  key --apply tinkworks/a tinkworks/b
  [ "$status" -eq 0 ]
  [[ "$output" == *"set: 2 of 2 (tinkworks/a tinkworks/b)"* ]]
}

@test "outside a terminal, or inside Claude Code, it refuses before any GitHub call" {
  run "$SCRIPTS/app-broker-key.sh" --pem "$PEM" --apply tinkworks/a </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"the owner runs this in a terminal"* ]]
  run "$SCRIPTS/app-broker-key.sh" --pem "$PEM" --apply tinkworks/a <"$PEM"
  [ "$status" -eq 2 ]
  CLAUDECODE=1 key --apply tinkworks/a
  [ "$status" -eq 2 ]
  [ ! -e "$FX/calls" ]
}

@test "bad arguments are refused without repeating them, before any GitHub call" {
  key; [ "$status" -eq 2 ]
  key "$(cat "$PEM")" tinkworks/a
  [ "$status" -eq 2 ]; no_leak
  key "MADEUPTEXT"
  [ "$status" -eq 2 ]; no_leak
  key --app-id x tinkworks/a; [ "$status" -eq 2 ]
  run tty "$SCRIPTS/app-broker-key.sh" tinkworks/a; [ "$status" -eq 2 ]
  run tty "$SCRIPTS/app-broker-key.sh" --pem "$FX/nothing" tinkworks/a; [ "$status" -eq 2 ]
  # Not exactly OWNER/REPO: these would go into API paths.
  for r in ../.. a/.. a/. ./a a/b/c a/ /a -a/b .a/b 'a/b?x' a/b.git "a/b c" $'a/b\n'; do
    key "$r"
    [ "$status" -eq 2 ] || { echo "$r: $output"; false; }
  done
  # Not one plain private key.
  k="$BATS_FILE_TMPDIR/k"
  cat "$PEM" "$PEM" >"$FX/two"; echo hello >"$FX/text"
  sed 's/RSA/ENCRYPTED/' "$PEM" >"$FX/encrypted"
  # Right BEGIN and END lines, but not a key: not base64, cut short, changed, out of order, empty.
  { head -1 "$PEM"; echo 'not base64!!'; tail -1 "$PEM"; } >"$FX/garbage"
  { head -1 "$PEM"; echo bm90IGEga2V5; tail -1 "$PEM"; } >"$FX/notkey"
  sed '9,12d' "$PEM" >"$FX/cut"; sed 5d "$PEM" >"$FX/line-lost"
  awk 'NR == 8 { c = substr($0, 20, 1); $0 = substr($0, 1, 19) (c == "A" ? "B" : "A") substr($0, 21) } { print }' "$PEM" >"$FX/flipped"
  { tail -1 "$PEM"; sed -e 1d -e '$d' "$PEM"; head -1 "$PEM"; } >"$FX/reversed"
  { head -1 "$PEM"; tail -1 "$PEM"; } >"$FX/hollow"
  # Another kind of key, under its own name and under the general one.
  cp "$k.ec" "$FX/ec"; openssl pkcs8 -topk8 -nocrypt -in "$k.ec" -out "$FX/ec8"
  # Anything around the key: a line before or after, a header, a CR, a NUL.
  { echo "note"; cat "$PEM"; } >"$FX/before"; { cat "$PEM"; echo "note"; } >"$FX/after"; { cat "$PEM"; echo; } >"$FX/blank"
  { head -1 "$PEM"; echo "Proc-Type: 4,ENCRYPTED"; echo; sed 1d "$PEM"; } >"$FX/header"
  sed $'s/$/\r/' "$PEM" >"$FX/cr"; { cat "$PEM"; printf '\0'; } >"$FX/nul"
  { sed '$d' "$PEM"; head -c 50000 /dev/zero | tr '\0' x; echo; tail -1 "$PEM"; } >"$FX/big"
  for f in two text encrypted big garbage notkey cut line-lost flipped reversed hollow ec ec8 before after blank header cr nul; do
    run tty "$SCRIPTS/app-broker-key.sh" --pem "$FX/$f" tinkworks/a
    [ "$status" -eq 2 ] || { echo "$f: $output"; false; }
    [[ "$output" != *"$NEEDLE"* && "$output" == *"app-broker-key.sh: --pem is "* ]]
  done
  # Two owners are two Apps, and one key belongs to one.
  key tinkworks/a someone/x
  [ "$status" -eq 2 ]
  [[ "$output" == *"two Apps"* ]]
  [ ! -e "$FX/calls" ]
  # A private App's ID cannot be looked up.
  key someone/x
  [ "$status" -eq 3 ]
  [[ "$output" == *"give --app-id"* ]]
}

@test "only gh's exit status 0 is a success, however its output ends (#673)" {
  # No final newline, a NUL in the line, a partial line, a signal, a line that looks like a result, silence.
  i=0
  for end in 'printf "HTTP 500: boom" >&2; exit 1' 'printf "HTTP 500\0boom\n" >&2; exit 1' 'printf "par" >&2; exit 2' \
    'printf x >&2; kill -9 $$' 'printf "gh exit 0" >&2; exit 4' 'exit 1'; do
    for name in GH_APP_ID GH_APP_PRIVATE_KEY; do
      rm -f "$FX"/end.* "$FX"/stdin.*; echo "$end" >"$FX/end.$name"
      key --apply tinkworks/a tinkworks/open
      [ "$status" -eq 1 ] || { echo "$name, $end: $output"; false; }
      [[ "$output" == *"tinkworks/a: failed: $name ("*"gh exit "[1-9]*"): "* && "$output" != *": set "* ]]
      [[ "$output" == *$'\n''set: 0 of 2'$'\n''not done: tinkworks/a tinkworks/open: fix and run it again' ]]
      no_leak
      i=$((i + 1))
    done
  done
  [ "$i" -eq 12 ]
  # The other way round: noise with exit 0 is a success.
  rm -f "$FX"/end.*; echo 'printf "HTTP 500 gh exit 1" >&2; exit 0' >"$FX/end.GH_APP_PRIVATE_KEY"
  key --apply tinkworks/a
  [ "$status" -eq 0 ]
  [[ "$output" == *"tinkworks/a: set GH_APP_ID and GH_APP_PRIVATE_KEY"* ]]
}

@test "a key that fails after its ID says so, and how to finish (#673)" {
  echo 'echo "HTTP 502: no" >&2; exit 1' >"$FX/end.GH_APP_PRIVATE_KEY"
  key --app-id 7 --apply tinkworks/a
  [ "$status" -eq 1 ]
  [[ "$output" == *"tinkworks/a: failed: GH_APP_PRIVATE_KEY (HTTP 502, gh exit 1): GH_APP_ID is written (7), the key may not be, so an older key may now stand beside this ID. To finish: app-broker-key.sh --pem FILE --app-id 7 --apply tinkworks/a"* ]]
  rm "$FX/end.GH_APP_PRIVATE_KEY"
  key --app-id 7 --apply tinkworks/a
  [ "$status" -eq 0 ]
}

@test "a key file that others can open, or a symbolic link, is refused before any GitHub call (#673)" {
  for m in 640 604 620 602 644; do
    chmod "$m" "$PEM"; key --apply tinkworks/a
    [ "$status" -eq 2 ] || { echo "$m: $output"; false; }
    [[ "$output" == *"open to its group or to others: run chmod 600"* ]]
  done
  chmod 600 "$PEM"; ln -s "$PEM" "$BATS_TEST_TMPDIR/link"
  run tty "$SCRIPTS/app-broker-key.sh" --pem "$BATS_TEST_TMPDIR/link" --apply tinkworks/a
  [ "$status" -eq 2 ]
  [[ "$output" == *"symbolic link: name the file itself"* ]]
  [ ! -e "$FX/calls" ]
  for m in 400 600; do chmod "$m" "$PEM"; key tinkworks/a; [ "$status" -eq 0 ]; done
}

@test "the key's other unencrypted form is accepted, and the checks show and copy nothing (#673)" {
  cp "$BATS_FILE_TMPDIR/k.pkcs8" "$PEM"; NEEDLE=$(sed -n 5p "$PEM")
  # An openssl that records its arguments.
  real=$(command -v openssl)
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$FX/calls"\nexec "%s" "$@"\n' "$real" >"$BATS_TEST_TMPDIR/bin/openssl"
  chmod +x "$BATS_TEST_TMPDIR/bin/openssl"
  key --apply tinkworks/a
  [ "$status" -eq 0 ]
  cmp "$PEM" "$FX/stdin.GH_APP_PRIVATE_KEY.a"
  grep -q '^rsa ' "$FX/calls"
  no_leak
}
