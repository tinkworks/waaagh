#!/usr/bin/env bats
# orch_git_net (_lib.sh, #809): an SSH agent that stops answering is named at once, before a push,
# fetch or signed commit hangs on it. The agents are fakes on sockets of their own; the user's real
# agent, keys and ssh configuration are never read (every ssh here is a stub).

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  command -v ssh-add >/dev/null || skip "no ssh-add"
  T=$BATS_TEST_TMPDIR
  S=$(mktemp -d /tmp/oga.XXXXXX) # a socket path has room for about 100 characters
  mkdir -p "$T/bin" "$T/home" "$T/state"
  export HOME="$T/home" PATH="$T/bin:$PATH" ORCHESTRATE_STATE_DIR="$T/state"
  export ORCHESTRATE_SSH_AGENT_TIMEOUT=2
  unset GIT_SSH_COMMAND GIT_SSH ORCHESTRATE_REPO ORCHESTRATE_GIT_NET_TIMEOUT ORCHESTRATE_GIT_NET_HOOK_TIMEOUT SSH_AUTH_SOCK
  # ssh: -G prints the identityagent in $T/identityagent; anything else is a connection, refused.
  cat >"$T/bin/ssh" <<STUB
#!/usr/bin/env bash
case " \$* " in *" -G "*) echo "hostname x"; cat "$T/identityagent" 2>/dev/null; exit 0 ;; esac
echo "\$*" >>"$T/ssh-calls"
echo "git@github.com: Permission denied (publickey)." >&2
exit 255
STUB
  # The signer git runs for gpg.format=ssh: records the call, waits for \$T/approved if \$T/slow is there.
  cat >"$T/bin/ssh-keygen" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$T/sign-calls"
[ ! -e "$T/no-key" ] || { echo "Couldn't get agent socket?" >&2; exit 255; }
if [ -e "$T/slow" ]; then for _ in \$(seq 300); do [ -e "$T/approved" ] && break; sleep 0.1; done; fi
for f; do :; done
echo "-----BEGIN SSH SIGNATURE-----" >"\$f.sig"
STUB
  chmod +x "$T/bin/ssh" "$T/bin/ssh-keygen"
  CO="$T/checkout"
  git init -q "$CO"
  git -C "$CO" remote add origin git@github.com:o/r.git
  git -C "$CO" commit -q --allow-empty -m base
}

teardown() {
  local f
  for f in "${T:-/nonexistent}"/agent-pid.*; do [ ! -e "$f" ] || kill "$(cat "$f")" 2>/dev/null || true; done
  [ -z "${S:-}" ] || rm -rf "$S"
}

# agent NAME MODE: a fake agent at $S/NAME. keys: one ed25519 key | empty: no keys | refuse: the
# protocol's failure answer | close: takes the request, closes | hang: never answers. Each request's
# type byte goes to $T/requests (11 = list the keys; 13, a signature, must never be asked for).
agent() {
  perl -MIO::Socket::UNIX -e '
    my ($path, $mode, $log) = @ARGV;
    my $l = IO::Socket::UNIX->new(Local => $path, Listen => 5) or die "listen: $!";
    my $blob = pack("N/a* N/a*", "ssh-ed25519", "k" x 32);
    my %answer = (keys => pack("C N N/a* N/a*", 12, 1, $blob, "test"), empty => pack("C N", 12, 0), refuse => pack("C", 5));
    my @held;
    while (my $c = $l->accept) {
      if ($mode eq "hang") { push @held, $c; next }
      while (sysread($c, my $len, 4)) {
        sysread($c, my $msg, unpack("N", $len));
        open(my $f, ">>", $log); print $f ord($msg), "\n"; close $f;
        last if $mode eq "close";
        syswrite($c, pack("N/a*", $answer{$mode}));
      }
      close $c;
    }' "$S/$1" "$2" "$T/requests" </dev/null >/dev/null 2>&1 3>&- &
  echo $! >"$T/agent-pid.$1"
  for _ in $(seq 100); do [ -S "$S/$1" ] && return 0; sleep 0.1; done
  return 1
}

net() { bash -c 'source "$1/_lib.sh"; shift; orch_git_net "$@"' _ "$SCRIPTS" "$@"; }
sign_with_ssh() {
  git -C "$CO" config gpg.format ssh
  git -C "$CO" config commit.gpgsign true
  git -C "$CO" config user.signingkey "ssh-ed25519 AAAA"
}
subject() { git -C "$CO" log -1 --format=%s; }

@test "an agent that never answers stops a fetch and a push before git runs, and tells the owner what to do" {
  agent a hang
  export SSH_AUTH_SOCK="$S/a"
  for op in "fetch -q origin main" "push -q origin HEAD:refs/heads/x" "ls-remote ssh://git@example.test:2222/r.git"; do
    start=$SECONDS
    # shellcheck disable=SC2086  # words
    run net -C "$CO" $op
    [ "$status" -eq 124 ]
    [ $((SECONDS - start)) -lt 15 ]
    [[ "$output" == "orch_git_net: agent-not-answering: the SSH agent at $S/a gave no answer (limit 2s); git ${op%% *} was not run. Owner: unlock "*"1Password"*"restart"* ]]
  done
  [ ! -e "$T/ssh-calls" ]
}

@test "an agent that answers passes, with keys, with none and when it refuses to list (locked), and no signature is asked for" {
  for mode in keys empty refuse; do
    agent "$mode" "$mode"
    SSH_AUTH_SOCK="$S/$mode" run net -C "$CO" fetch -q origin
    [ "$status" -eq 128 ]
    [[ "$output" == *"prompt-refused: "* ]]
    [[ "$output" != *agent-not-answering* ]]
  done
  [ "$(wc -l <"$T/ssh-calls")" -eq 3 ]
  [ "$(sort -u "$T/requests")" = 11 ]
}

@test "an agent that refuses the connection or closes it lets git run, and is named when git has no key" {
  agent b close
  for sock in "$S/b" "$S/missing"; do
    SSH_AUTH_SOCK="$sock" run net -C "$CO" fetch -q origin
    [ "$status" -eq 128 ]
    [[ "${lines[${#lines[@]}-1]}" == "orch_git_net: agent-not-answering: the SSH agent at $sock "*"git fetch failed."* ]]
  done
  # A key file makes up for the agent: nothing is reported.
  sign_with_ssh
  SSH_AUTH_SOCK="$S/missing" run net -C "$CO" commit -q --allow-empty -m by-file
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  touch "$T/no-key"
  SSH_AUTH_SOCK="$S/missing" run net -C "$CO" commit -q --allow-empty -m none
  [ "$status" -eq 128 ]
  [[ "$output" == *"agent-not-answering: "*"git commit failed."* ]]
  [ "$(subject)" = by-file ]
}

@test "the agent asked is the one ssh would use: IdentityAgent over SSH_AUTH_SOCK, none for none" {
  agent good keys
  agent bad hang
  echo "identityagent $S/bad" >"$T/identityagent"
  SSH_AUTH_SOCK="$S/good" run net -C "$CO" fetch -q origin
  [ "$status" -eq 124 ]
  echo "identityagent \${OTHER_SOCK}" >"$T/identityagent"
  OTHER_SOCK="$S/bad" SSH_AUTH_SOCK="$S/good" run net -C "$CO" fetch -q origin
  [ "$status" -eq 124 ]
  echo "identityagent none" >"$T/identityagent"
  SSH_AUTH_SOCK="$S/bad" run net -C "$CO" fetch -q origin
  [ "$status" -eq 128 ]
  echo "identityagent SSH_AUTH_SOCK" >"$T/identityagent"
  SSH_AUTH_SOCK="$S/bad" run net -C "$CO" fetch -q origin
  [ "$status" -eq 124 ]
}

@test "no check where SSH is not in use: a file or HTTPS remote, an insteadOf rewrite, an unsigned commit, limit 0" {
  agent a hang
  export SSH_AUTH_SOCK="$S/a"
  git init -q --bare "$T/up.git"
  start=$SECONDS
  run net -C "$CO" push -q "file://$T/up.git" HEAD:refs/heads/main
  [ "$status" -eq 0 ]
  run net -C "$CO" ls-remote "$T/up.git"
  [ "$status" -eq 0 ]
  git -C "$CO" config "url.file://$T/up.git.insteadOf" git@github.com:o/r.git
  run net -C "$CO" fetch -q origin
  [ "$status" -eq 0 ]
  run net -C "$CO" -c gpg.format=ssh commit -q --allow-empty -m plain
  [ "$status" -eq 0 ]
  sign_with_ssh
  run net -C "$CO" commit -q --allow-empty --no-gpg-sign -m off
  [ "$status" -eq 0 ]
  run net -C "$CO" -c commit.gpgsign=false commit -q --allow-empty -m off2
  [ "$status" -eq 0 ]
  [ ! -e "$T/sign-calls" ]
  ORCHESTRATE_SSH_AGENT_TIMEOUT=0 run net -C "$CO" commit -q --allow-empty -m unchecked
  [ "$status" -eq 0 ]
  [ "$(subject)" = unchecked ]
  [ $((SECONDS - start)) -lt 15 ]
}

@test "a signed commit with an agent that never answers is stopped before git runs, by configuration or by -S" {
  agent a hang
  export SSH_AUTH_SOCK="$S/a"
  sign_with_ssh
  run net -C "$CO" commit -q --allow-empty -m signed
  [ "$status" -eq 124 ]
  [[ "$output" == "orch_git_net: agent-not-answering: "*"git commit was not run."* ]]
  git -C "$CO" config commit.gpgsign false
  run net -C "$CO" commit -q --allow-empty -S -m signed
  [ "$status" -eq 124 ]
  # A message that only looks like the option is not one.
  run net -C "$CO" commit -q --allow-empty -m -S
  [ "$status" -eq 0 ]
  [ "$(subject)" = -S ]
  [ ! -e "$T/sign-calls" ]
}

@test "1Password's own signer is checked at 1Password's socket, not SSH_AUTH_SOCK" {
  agent good keys
  agent bad hang
  mkdir -p "$HOME/.1password"
  ln -s "$S/bad" "$HOME/.1password/agent.sock"
  cp "$T/bin/ssh-keygen" "$T/bin/op-ssh-sign"
  sign_with_ssh
  git -C "$CO" config gpg.ssh.program "$T/bin/op-ssh-sign"
  SSH_AUTH_SOCK="$S/good" run net -C "$CO" commit -q --allow-empty -m op
  [ "$status" -eq 124 ]
  [[ "$output" == *"agent-not-answering: the SSH agent at ~/.1password/agent.sock "* ]]
  rm "$HOME/.1password/agent.sock"
  SSH_AUTH_SOCK="$S/bad" run net -C "$CO" commit -q --allow-empty -m op
  [ "$status" -eq 0 ]
}

@test "a slow approval is not a failure: within the limit the signed commit lands, past it approval-pending is named" {
  agent a keys
  export SSH_AUTH_SOCK="$S/a"
  sign_with_ssh
  touch "$T/slow"
  # The approval comes after longer than the agent check's own limit.
  (for _ in $(seq 200); do [ -e "$T/sign-calls" ] && break; sleep 0.1; done; sleep 3; touch "$T/approved") 3>&- &
  approver=$!
  run net -C "$CO" commit -q --allow-empty -m approved
  wait "$approver"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(subject)" = approved ]
  rm "$T/approved"
  ORCHESTRATE_GIT_NET_TIMEOUT=2 run net -C "$CO" commit -q --allow-empty -m late
  [ "$status" -eq 124 ]
  [[ "$output" == *"orch_git_net: timed-out after 2s: "*"orch_git_net: approval-pending: "*"approve its prompt"* ]]
  [[ "$output" != *agent-not-answering* ]]
  [ "$(subject)" = approved ]
  [ ! -e "$CO/.git/index.lock" ]
  [ "$(sort -u "$T/requests")" = 11 ]
}

@test "a signed commit gets the network limit, the hook limit with a commit hook, and keeps its stdin" {
  sign_with_ssh
  limited() {
    bash -c 'source "$1/_lib.sh"; shift; orch_timeout() { echo "limited $1" >>"$T/limited"; shift; "$@"; }
      T=$1; shift; orch_git_net "$@"' _ "$SCRIPTS" "$T" "$@"
  }
  limited -C "$CO" commit -q --allow-empty -m one
  mkdir -p "$CO/.hooks"
  printf '#!/bin/sh\nexit 0\n' >"$CO/.hooks/pre-commit"
  chmod +x "$CO/.hooks/pre-commit"
  git -C "$CO" config core.hooksPath .hooks
  limited -C "$CO" commit -q --allow-empty -m two
  limited -C "$CO" commit -q --allow-empty --no-gpg-sign -m three
  [ "$(cat "$T/limited")" = $'limited 90\nlimited 1800' ]
  printf 'from stdin\n' | net -C "$CO" commit -q --allow-empty -F -
  [ "$(subject)" = "from stdin" ]
}
