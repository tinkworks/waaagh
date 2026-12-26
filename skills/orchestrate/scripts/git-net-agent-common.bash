# Shared by git-net-agent.bats and git-net-callers.bats (#809). The agents are fakes on sockets of their
# own; the user's real agent, keys and ssh configuration are never read (every ssh here is a stub).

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
