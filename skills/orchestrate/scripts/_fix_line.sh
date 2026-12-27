#!/usr/bin/env bash
# The line that names the earlier pull request a piece of work fixes or reverts (#850). This is the one
# place that says what it looks like. Source, do not execute (after _decision_line.sh, whose reader it
# uses); fix-line.sh is the command.
#
#   Fixes-PR: OWNER/REPO#N
#   Reverts: OWNER/REPO#N
#
# It stands alone, as the Decision line does: the word starts the line, one reference ends it (spaces,
# tabs or a CR may follow), and nothing else is on it. Several pull requests are several lines. N is the
# earlier pull request, from 1 and with no leading zero, and its repository is always written out, so
# that the line means the same wherever it is copied. A line inside a fenced code block or an HTML
# comment, a quoted one and an indented one don't count.
# GitHub's Revert button writes "Reverts OWNER/REPO#N" (no colon) alone on a line of the body: that is
# read as the second form, and never written by a script.
# Who writes it: ../forward-fix.md. It goes in the body of a pull request that fixes or reverts merged work, in an issue filed from a
# review of a pull request, and in the report that names the change that turned main red. Anyone can
# write the same words, so in a comment it counts only when its author does (ORCH_BY_OWNER_JQ).

# fix_refs: a text -> [{kind: "fixes" or "reverts", ref: "OWNER/REPO#N"}], each once, in order.
# shellcheck disable=SC2034,SC2154  # read by the scripts that source this file; set in _decision_line.sh
ORCH_FIX_JQ=$ORCH_BODY_LINES_JQ'def fix_refs: reduce (body_lines
      | capture("^(?<w>Fixes-PR:|Reverts:?) (?<ref>[A-Za-z0-9][A-Za-z0-9_-]*/[A-Za-z0-9._-]+#[1-9][0-9]*)$")
      | {kind: (if .w == "Fixes-PR:" then "fixes" else "reverts" end), ref}) as $r
    ([]; if index([$r]) then . else . + [$r] end);'

# fix_lines fixes|reverts REF...: one line per reference. Exit 2 for something that is none: it is never written.
fix_lines() {
  local i word
  case "${1:-}" in
    fixes) word=Fixes-PR ;;
    reverts) word=Reverts ;;
    *) echo "${0##*/}: not fixes or reverts: ${1:-}" >&2; return 2 ;;
  esac
  shift
  for i in "$@"; do
    [[ "$i" != *$'\n'* && "$i" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*/[A-Za-z0-9._-]+#[1-9][0-9]*$ ]] ||
      { echo "${0##*/}: not a pull request (OWNER/REPO#N): $i" >&2; return 2; }
  done
  printf '%s\n' "${@/#/$word: }"
}
