#!/usr/bin/env bash
# git commit, fetch or ls-remote run by hand, with orch_git_net's guard (_lib.sh, #809): an SSH agent
# that does not answer is named in seconds, and a signature nobody approves ends at a time limit,
# where plain git waits without a word. To push, use push-verify.sh: it has the same guard.
#
# Usage: git-net.sh -C DIR [--literal-pathspecs] commit|fetch|ls-remote [GIT-ARGS...]
#   -C DIR  the worktree, as an absolute path. No other git option may come before the subcommand
# git's output passes through, and so does stdin (`commit -F -`). What stopped it follows on stderr as
# `orch_git_net: <reason>: ...`; `agent-not-answering` and `approval-pending` are for the owner: pass
# them on at once (failure-triage.md).
# Env: ORCHESTRATE_SSH_AGENT_TIMEOUT (default 10 s), ORCHESTRATE_GIT_NET_TIMEOUT (default 90 s)
# Exit: git's own | 124 the agent did not answer (git was not run) or the time limit passed | 2 usage
set -euo pipefail
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"

case "${1:-}" in -h | --help) orch_usage; exit 0 ;; esac
[[ "${1:-}" == -C && "${2:-}" == /* ]] || { echo "git-net.sh: usage: git-net.sh -C /abs/dir commit|fetch|ls-remote ..., not: ${*:-nothing}" >&2; exit 2; }
opts=(-C "$2"); shift 2
if [[ "${1:-}" == --literal-pathspecs ]]; then opts+=("$1"); shift; fi
case "${1:-}" in
  commit | fetch | ls-remote) ;;
  push) echo "git-net.sh: push with push-verify.sh --repo-dir DIR --branch NAME" >&2; exit 2 ;;
  *) echo "git-net.sh: only commit, fetch and ls-remote, not: ${1:-nothing}" >&2; exit 2 ;;
esac
orch_git_net "${opts[@]}" "$@"
