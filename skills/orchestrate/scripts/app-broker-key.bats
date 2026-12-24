#!/usr/bin/env bats
# app-broker-key.sh (#673), the owner's step that puts the App's key into each repository's app-broker
# environment. gh is a fake that records its arguments and stdin, and the key is a made-up text.
# Run: bats app-broker-key.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" GH_READ_JITTER=0 GH_READ_FAKE_SLEEP=1
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  unset CLAUDECODE ORCHESTRATE_APP_LOGIN GH_DEBUG
  # Repositories: a and b are main-only, open allows a second branch, none has no environment,
  # hidden cannot be listed; a write to b fails while $FX/b-fails exists.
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
    [[ "$r" != tinkworks/b || ! -e "$FX/b-fails" ]] || { echo "HTTP 422: no" >&2; exit 1; } ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  PEM="$BATS_TEST_TMPDIR/made up.pem"
  # The system's python3 first: a pyenv shim is a bash script that fails under bashcov's nounset.
  PY=/usr/bin/python3; [ -x "$PY" ] || PY=python3
  # Built here, so no scanner takes this file for a key.
  kind="PRIVATE KEY"
  printf -- '-----BEGIN RSA %s-----\nMADEUPTEXTnotakey0123456789\n-----END RSA %s-----\n' "$kind" "$kind" >"$PEM"
}
# In a terminal: stdin is a pseudo-terminal, every other descriptor stays as it is (bashcov's trace
# has one: closed, the trace would land in the output).
tty() { "$PY" -c 'import os, subprocess, sys; m, s = os.openpty(); sys.exit(subprocess.run(sys.argv[1:], stdin=s, close_fds=False).returncode)' "$@"; }
key() { run tty "$SCRIPTS/app-broker-key.sh" --pem "$PEM" "$@"; }
writes() { grep -c '^secret ' "$FX/calls" || true; }
# The made-up key is in no output, no argument and no file but the pem and what gh got on stdin.
no_leak() {
  [[ "$output" != *MADEUPTEXT* && "$output" != *"BEGIN RSA"* ]]
  [ -z "$(grep MADEUPTEXT "$FX/calls" 2>/dev/null || true)" ]
  [ -z "$(grep -rl MADEUPTEXT "$BATS_TEST_TMPDIR" | grep -v -e '/made up.pem$' -e '/fx/stdin.GH_APP_PRIVATE_KEY.')" ]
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
  [[ "$output" == *"tinkworks/b: failed: GH_APP_ID (HTTP 422, gh exit 1); the key was not sent"* && "$output" == *"set: 1 of 2 (tinkworks/a)"* ]]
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
  # Not one plain private key.
  cat "$PEM" "$PEM" >"$FX/two"; echo hello >"$FX/text"
  sed 's/RSA/ENCRYPTED/' "$PEM" >"$FX/encrypted"
  { sed '$d' "$PEM"; head -c 50000 /dev/zero | tr '\0' x; echo; tail -1 "$PEM"; } >"$FX/big"
  for f in two text encrypted big; do
    run tty "$SCRIPTS/app-broker-key.sh" --pem "$FX/$f" tinkworks/a
    [ "$status" -eq 2 ] || { echo "$f: $output"; false; }
    [[ "$output" != *MADEUPTEXT* ]]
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
