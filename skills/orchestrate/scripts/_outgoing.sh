#!/usr/bin/env bash
# What waaagh sends goes through erk (github.com/tinkworks/erk) first (#759): briefs, relayed messages,
# the Hive Brain, and the issues and comments that scripts on the host write. Source, do not execute (after _lib.sh, with the state directory made).
# A text with a finding is held: only its redacted form is kept, in <state dir>/held, and the caller
# stops with exit 11. A text that could not be scanned (no erk, or erk failed) is not sent either:
# exit 12. There is no way past the gate with the original text. outgoing.sh lists and releases.
# ORCHESTRATE_ERK: the erk binary (default `erk` on PATH; tests point it at a stub). erk also matches
# the secrets enrolled with `erk known add`. It is a best effort: a secret it does not know passes.
# ORCHESTRATE_ERK_TIMEOUT: seconds one erk run may take (default 20). One stopped there has failed.
# <state dir>/held/hN.what (what it is), hN.report (one "line L column C KIND" per finding, never the
# secret), hN.txt (the redacted text), hN.released (there once released). No file is rewritten.
OUTGOING_HELD=11 OUTGOING_UNSCANNED=12
ORCH_ERK_INSTALL="install erk 0.1.0 or newer (https://github.com/tinkworks/erk), or set ORCHESTRATE_ERK to its path"

# _outgoing_erk COMMAND TEXT: erk COMMAND on TEXT, within the time limit (exit 124 past it).
_outgoing_erk() {
  local _orch_timeout_stdin=1
  orch_timeout "${ORCHESTRATE_ERK_TIMEOUT:-20}" "${ORCHESTRATE_ERK:-erk}" "$1" - <<<"$2" 2>/dev/null
}

# outgoing_scan TEXT: sets outgoing_report ("" when clean). Returns 0 clean, 1 findings, 12 not scanned.
outgoing_scan() {
  local erk=${ORCHESTRATE_ERK:-erk} raw rc=0
  outgoing_report=""
  if ! command -v "$erk" >/dev/null 2>&1; then
    echo "${0##*/}: not sent: erk not found ($erk), so the text was not scanned for secrets; $ORCH_ERK_INSTALL" >&2
    return "$OUTGOING_UNSCANNED"
  fi
  raw=$(_outgoing_erk scan "$1") || rc=$?
  if ((rc == 0)); then return 0; fi
  # "-:LINE:COL KIND PLACEHOLDER[ label LABEL]" per finding.
  if ((rc == 1)); then outgoing_report=$(sed -nE 's/^-:([0-9]+):([0-9]+) ([^ ]+) .*$/line \1 column \2 \3/p' <<<"$raw"); fi
  if [[ -n "$outgoing_report" ]]; then return 1; fi
  if ((rc == 124)); then
    echo "${0##*/}: not sent: erk scan did not finish in ${ORCHESTRATE_ERK_TIMEOUT:-20} s, so the text was not scanned for secrets" >&2
    return "$OUTGOING_UNSCANNED"
  fi
  echo "${0##*/}: not sent: erk scan failed (exit $rc), so the text was not scanned for secrets" >&2
  return "$OUTGOING_UNSCANNED"
}

# outgoing_gate STATE_DIR WHAT TEXT: returns 0 when TEXT may go out as it is. Otherwise says why on
# stderr and returns 11 (held, with its id) or 12 (not scanned).
outgoing_gate() {
  local dir=$1/held what=$2 rc=0 report redacted n=1
  outgoing_scan "$3" || rc=$?
  if ((rc != 1)); then return "$rc"; fi
  report=$outgoing_report rc=0
  redacted=$(_outgoing_erk redact "$3") || rc=$?
  # erk redact exits 1 when it redacted something. What it wrote must itself scan clean.
  if ((rc != 1)) || [[ -z "$redacted" ]] || ! outgoing_scan "$redacted"; then
    echo "${0##*/}: not sent: erk found a secret in the $what but gave no clean redacted text" >&2
    return "$OUTGOING_UNSCANNED"
  fi
  mkdir -p "$dir"
  # noclobber makes each id one run's own, with no lock.
  until (umask 077; set -C; printf '%s\n' "$what" >"$dir/h$n.what") 2>/dev/null; do
    if [[ ! -e "$dir/h$n.what" ]]; then echo "${0##*/}: not sent: cannot write to $dir" >&2; return "$OUTGOING_UNSCANNED"; fi
    n=$((n + 1))
  done
  (umask 077; printf '%s\n' "$report" >"$dir/h$n.report"; printf '%s\n' "$redacted" >"$dir/h$n.txt")
  {
    echo "${0##*/}: held h$n: erk found what looks like a secret in the $what:"
    sed 's/^/  /' <<<"$report"
    echo "Nothing was sent. Show the owner this report; the redacted text is $dir/h$n.txt."
    echo "Once they agree: outgoing.sh release --id h$n, then send that text instead (relay.sh, cloud-dispatch.sh and review-followup.sh: --released h$n)."
  } >&2
  return "$OUTGOING_HELD"
}

# outgoing_refuse WHAT TEXT ADVICE: the gate for a text its caller can write again: returns 0 when TEXT
# may go out. On a finding it keeps nothing, says where it is and ADVICE on stderr, and returns 11.
# 12: not scanned.
outgoing_refuse() {
  local rc=0
  outgoing_scan "$2" || rc=$?
  if ((rc != 1)); then return "$rc"; fi
  {
    echo "${0##*/}: not sent: erk found what looks like a secret in the $1:"
    sed 's/^/  /' <<<"$outgoing_report"
    echo "Nothing was sent. Tell the owner, then $3."
  } >&2
  return "$OUTGOING_HELD"
}

# outgoing_refuse_cloud WHAT TEXT ADVICE: outgoing_refuse for a script that cloud sessions run too. They
# have no erk (#759): where ORCHESTRATE_GH_API=rest is set and erk is not installed, TEXT goes out
# unscanned and stderr says so. A refusal of GraphQL that _lib.sh remembered is not that setting: a
# host can have one. An erk that is there but fails still stops the text.
outgoing_refuse_cloud() {
  if [[ "${ORCHESTRATE_GH_API:-auto}" == rest ]] && ! command -v "${ORCHESTRATE_ERK:-erk}" >/dev/null 2>&1; then
    echo "${0##*/}: erk is not installed here, so the $1 was not scanned for secrets" >&2
    return 0
  fi
  outgoing_refuse "$@"
}

# outgoing_released STATE_DIR ID WHAT: prints the redacted text of ID; exit 3 unless it was released
# and was held as WHAT, so a text goes only where the owner saw it was going.
outgoing_released() {
  local f=$1/held/$2 what
  if [[ ! "$2" =~ ^h[0-9]+$ || ! -f "$f.what" || ! -f "$f.txt" ]]; then echo "${0##*/}: nothing is held as $2" >&2; return 3; fi
  what=$(<"$f.what")
  if [[ ! -e "$f.released" ]]; then echo "${0##*/}: $2 is held; the owner has not released it (outgoing.sh release --id $2)" >&2; return 3; fi
  if [[ "$what" != "$3" ]]; then echo "${0##*/}: $2 is the $what, not the $3" >&2; return 3; fi
  cat "$f.txt"
}
