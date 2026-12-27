#!/usr/bin/env bash
# Source, do not execute: the build daemon behind a flag (docs/build-scheduler.md, section 7,
# milestone 1). The sourcing script has sourced _slots.sh and _build_dirs.sh and set `here`.
# With ORCHESTRATE_BUILD_DAEMON=1, gate-slot.sh, heavy-build-slot.sh (cargo), trial-slot.sh --alone and
# boot-slot.sh run their command through `waaagh build run` (ORCHESTRATE_WAAAGH names the binary,
# default `waaagh` on PATH) instead of taking their own slots. When the daemon is unavailable (exit
# 69 with its --unavailable-file written, or no binary) they fall back to their slots, as without
# the flag: never no limit. A command that ran is never run again, whatever it exited with: the grant's
# launcher makes a link (the claim) before the command, and these scripts make the same link before
# they give a grant up, so exactly one of the two runs it.
# A client that ends without the claim, having answered none of 75 (not granted in time), 129, 130 or
# 143 (a signal meant for it), ran nothing, and the slots are taken: no daemon, a daemon or binary that
# answers nonsense, a crash. A client that is still waiting after ORCHESTRATE_BUILD_DAEMON_CHECK
# seconds (default 5, whole) is checked on: `waaagh build queue` must end with 0 within that time, asked
# again every 6 times as long. Three failures in a row, that time apart (a daemon on a busy host
# can miss one), or a client that outlives its --wait by 15 s, and the client is stopped and the slots
# are taken. So a hung daemon costs under half a minute at the defaults, and one that dies while a build
# waits in its queue about a minute at most, not the whole --wait.
# What the attempt took comes off the caller's wait_s.
# Inside a daemon grant (WAAAGH_BUILD_GRANT) a call nests in it through `waaagh build run`; inside one
# of the scripts' own slots it stays on the slots.
# The command runs under _build_grant.sh, the grant's process-group leader, which mirrors the grant
# into the scripts' cargo pool (try-only), so a lane on the fallback sees the daemon's builds.
# Each build that goes to the slots with the flag on is an `ungranted` line in the daemon's log
# (build_daemon_note), which `waaagh build summary` counts (#856).

# A gate that already fell back and hands its cargo command to heavy-build-slot.sh says so here, so the
# daemon isn't tried twice. The mark goes no further.
build_daemon_down=${ORCHESTRATE_BUILD_DAEMON_SKIP:-}
unset ORCHESTRATE_BUILD_DAEMON_SKIP

# build_daemon_note WHY: one line in the daemon's events.jsonl, for a build that goes to the slots with the
# flag on. WHY is a plain word (it isn't escaped): no-binary, no-temp, unavailable, silent, late, no-run or no-adapter. The
# daemon renames the file when it is long, so an append at that moment lands in the older one, which is
# read too. A log that can't be written never holds up the build.
build_daemon_note() {
  local dir="${ORCHESTRATE_STATE_DIR:-$HOME/.claude/orchestrate}/build-daemon"
  (
    umask 077
    mkdir -p "$dir" && printf '{"at":%s,"event":"ungranted","by":"%s","why":"%s"}\n' "$(date +%s)" "${0##*/}" "$1" >>"$dir/events.jsonl"
  ) 2>/dev/null || true
}

# build_daemon_client: the text of `perl -e "$build_daemon_client" CLAIM CHECK MAX CLIENT ARGS...`: becomes
# CLIENT (same PID, terminal and signals), with a child that checks on it as above until the claim is made or
# the client ends. The child holds none of its caller's files open.
# shellcheck disable=SC2016  # perl's variables
build_daemon_client='
my ($claim, $check, $max, @client) = @ARGV;
my $me = $$;
my $kid = fork();
if (defined $kid && !$kid) {
  for my $fd (3 .. 63) { if (open(my $h, "<&=", $fd)) { close $h } }
  open(STDIN, "<", "/dev/null"); open(STDOUT, ">", "/dev/null"); open(STDERR, ">", "/dev/null");
  my $nap = sub { select(undef, undef, undef, $_[0]) };
  my $answers = sub {
    my $pid = fork();
    return 1 unless defined $pid;
    if (!$pid) { exec { $client[0] } $client[0], "build", "queue" or exit 127 }
    my $end = time + $check;
    while (1) {
      return $? == 0 if waitpid($pid, 1) == $pid;
      if (time > $end) { kill 9, $pid; waitpid($pid, 0); return 0 }
      $nap->(0.05);
    }
  };
  my ($start, $bad, $why) = (time, 0, "");
  my $next = $start + $check;
  while (getppid() == $me) {
    exit 0 if -l $claim;
    if (time >= $start + $max) { $why = "late" }
    elsif (time >= $next) {
      if ($answers->()) { $bad = 0; $next = time + 6 * $check }
      elsif (++$bad >= 3) { $why = "silent" }
      else { $next = time + $check }
    }
    if ($why) {
      exit 0 unless getppid() == $me && symlink($why, $claim);
      kill "TERM", $me;
      for (1 .. 20) { exit 0 if getppid() != $me; $nap->(0.05) }
      kill "KILL", $me;
      exit 0;
    }
    $nap->(0.25);
  }
  exit 0;
}
exec { $client[0] } @client or exit 127;
'

# build_daemon_run WAIT_SECONDS [waaagh build run options...] -- CMD...: with the flag on, runs CMD in a
# grant and exits with its code (75 when not granted within WAIT_SECONDS). Returns, having run
# nothing, when the flag is off, when this call is inside a script slot, or when the daemon is
# unavailable (build_daemon_down is then 1, and wait_s what is left of WAIT_SECONDS); the caller then
# takes its slots. Lane build dirs are applied first, so the daemon plans the command as it will run.
build_daemon_run() {
  [[ "${ORCHESTRATE_BUILD_DAEMON:-}" == 1 && -z "$build_daemon_down" ]] || return 0
  local limit=$1 bin=${ORCHESTRATE_WAAAGH:-waaagh} check=${ORCHESTRATE_BUILD_DAEMON_CHECK:-5} opts=() rc=0 tmp by why word=no-run t0=$SECONDS
  shift
  while (($#)) && [[ "$1" != -- ]]; do opts+=("$1"); shift; done
  shift
  if [[ -z "${WAAAGH_BUILD_GRANT:-}" ]] && { slot_held >/dev/null 2>&1 || trial_held 2>/dev/null; }; then return 0; fi
  [[ "$check" =~ ^[1-9][0-9]{0,3}$ ]] || check=5
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "${0##*/}: ORCHESTRATE_BUILD_DAEMON=1 but $bin is not found; using the slots" >&2
    build_daemon_note no-binary
    build_daemon_down=1
    return 0
  fi
  build_dirs_apply "$@"
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/build-daemon.XXXXXX") || { echo "${0##*/}: cannot make a temporary folder; using the slots" >&2; build_daemon_note no-temp; build_daemon_down=1; return 0; }
  # When the client is stopped, bash reports it on its own stderr with the whole command line, so that is
  # /dev/null here (#820). The client and its command write to the caller's stderr, kept on fd 7.
  # shellcheck disable=SC2154  # here: the sourcing script's directory
  { ORCHESTRATE_GRANT_CLAIM="$tmp/claim" perl -e "$build_daemon_client" "$tmp/claim" "$check" $((limit + 15)) \
    "$bin" build run --unavailable-file "$tmp/down" --wait "${limit}s" --launcher "$here/_build_grant.sh" ${opts[@]+"${opts[@]}"} -- "${BUILD_ARGV[@]}" 2>&7 7>&-; } 7>&2 2>/dev/null || rc=$?
  by=$(readlink "$tmp/claim" 2>/dev/null || true)
  if [[ -z "$by" ]] && ! ln -s script "$tmp/claim" 2>/dev/null; then
    by=$(readlink "$tmp/claim" 2>/dev/null || true) # a launcher whose client died just now
  fi
  why="$bin build run ended with $rc without running the command"
  [[ ! -s "$tmp/down" ]] || { why="the build daemon is unavailable"; word=unavailable; }
  # Without the folder no launcher can claim any more.
  rm -rf "$tmp"
  case "$by:$rc" in
    grant:* | :75 | :129 | :130 | :143) exit "$rc" ;;
    silent:*) why="the build daemon stopped answering" word=silent ;;
    late:*) why="$bin build run outlived its --wait" word=late ;;
  esac
  build_daemon_down=1
  build_daemon_note "$word"
  # shellcheck disable=SC2034  # wait_s: the sourcing script's
  wait_s=$((limit - (SECONDS - t0)))
  ((wait_s >= 0)) || wait_s=0
  echo "${0##*/}: $why; using the slots" >&2
}
