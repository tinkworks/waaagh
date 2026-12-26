#!/usr/bin/env bash
# Owner decisions: record one on its issue, ask the open ones as one batched question, take a
# stated default instead of a blocking question, and list the steps only the owner can take.
# Format and rules: owner-decisions.md.
#
# Usage: decision.sh record --issue N --text TEXT [--step TEXT]... [--date YYYY-MM-DD]
#                           [--id rN | --question Q | --all | --none] [--blocks REFS]
#                           [--label L] [--repo OWNER/REPO] [--dry-run] [--kind scope]
#        decision.sh batch [--here] [--file PATH] [--repo OWNER/REPO]
#        decision.sh default [--issue N] --question Q --default D [--date YYYY-MM-DD] [--file PATH]
#        decision.sh defaults [--file PATH]
#        decision.sh steps --issues N[,M] [--repo OWNER/REPO]
#        decision.sh send --issue N --question Q --option "NAME: COST" --option "NAME: COST"...
#                         --blocks TEXT --meanwhile TEXT [--irreversible] [--another] [--here]
#        decision.sh sent
#        decision.sh answer --id rN --from SESSION (--said WORDS | --chose NAME) --covers SCOPE
#                           [--open TEXT] [--date YYYY-MM-DD] [--step TEXT]... [--label L] [--dry-run]
#        decision.sh withdraw (--id rN | --issue N --question Q) --why TEXT
#        decision.sh gone
#        decision.sh ack --id N --item prompts|hooks|memory [--unchanged] [--note TEXT] [--repo OWNER/REPO]
#        decision.sh apply --id N [--date YYYY-MM-DD] [--repo OWNER/REPO]
#        decision.sh status [--id N] [--repo OWNER/REPO]
#   record  posts "Owner decision (DATE): TEXT" on issue N (DATE defaults to today, UTC), with an
#           "Owner steps:" checklist when --step is given, then removes label L (default
#           needs-decision) and ticks the "- [ ] #N ..." line in <state dir>/decisions.md. The
#           comment carries a hidden marker, so a rerun after a partial failure never posts it twice.
#           A rerun on a later day finds it too: without --date it keeps the date of the issue's last
#           decision when that says the same (not when that one was recorded in full and a question
#           is still open: then the same words answer another question).
#           Appends one line to <state dir>/decisions.log.
#           With more than one open line on the issue, say which one the owner decided: --id rN, or
#           --question Q for a line without an id, or --all. Without that it is refused (exit 3).
#           Only that line is ticked, and label L stays while another one is open. --none: the
#           decision answers none of the open questions; no line is ticked and label L stays.
#           Then, as answer does, it lists the issues that wait on the decision with the unblock to
#           propose (below); --blocks REFS ("#N" or "OWNER/REPO#N") adds to its line's "blocks".
#   batch   prints ONE question for every open "- [ ]" line of decisions.md (default <state
#           dir>/decisions.md): option 1 applies every recommendation and lists each, option 2 goes
#           one at a time, option 3 leaves them. A line names its recommendation in a
#           "— recommend: X —" field; lines without one are listed apart, for one at a time.
#           When the owner named a decision session (below) it lists what is not sent yet and what
#           waits there instead, and what was asked in this chat (send --here) and still waits;
#           --here asks in this chat anyway. The decision session asks from
#           the messages it got, which have the ids, options and costs that this list leaves out.
#   default records a question whose safe default you are taking now instead of asking and
#           waiting: appends "- [ ] [#N ]Q — default taken (DATE): D — recommend: D — overridable"
#           to decisions.md (default <state dir>/decisions.md) unless an open line for Q is already
#           there, and one line to decisions.log. No GitHub call. Q and D must not contain " — ".
#           The line stays open until the owner answers (record ticks it; an issue-less line is
#           ticked by hand); batch offers it with D as the recommendation.
#   defaults prints one "- [#N ]Q → D (taken DATE)" line per open stated default, for the report,
#           or "no stated defaults".
#   steps   prints one "- [ ] #N STEP" line per unchecked owner step in the decisions recorded on
#           the issues, or "no owner steps". Only comments by an OWNER or MEMBER count
#           (author_association); others that claim to be a decision are named on stderr.
#   record --kind scope  an owner scope change ("only land issues, no verification runs"): records as
#           above, then prints the checklist of three items that must change together: (a) prompts:
#           every recurring prompt (the loops installed with loops.sh, listed, and scheduled ticks),
#           (b) hooks: post-merge hooks, updated or replaced (a rebuild/relaunch becomes a
#           fast-forward-only sync of the main checkout), (c) memory: campaign state and memory.
#           The decision's id is its issue number. Other kinds are unaffected.
#   ack     marks one item of a scope decision done: "changed" by default, "unchanged" with
#           --unchanged (looked at, nothing to change); --note says what was done.
#   apply   marks a scope decision applied (date defaults to today, UTC). It REFUSES (exit 6,
#           "unacknowledged: ITEM,...") until all three items are acknowledged.
#   status  prints one line per scope decision (or the one --id):
#           "scope #N applied|pending prompts=changed|unchanged|- hooks=.. memory=.. changed: LIST"
#           and, while pending, "scope #N unacknowledged: ITEM,...". LIST goes in the next tick
#           report (reporting.md).
# The decision session: a second local session that only collects and asks. The owner names it, and
# the name is the owner setting decisions-go-to (tick.sh set decisions-go-to NAME --quote WORDS).
#   send    prints ONE self-contained message for that session (the recommended option first) and
#           marks the question's decisions.md line "— sent (DATE, rN)"; rN is its relay.sh id. No
#           GitHub call. Refused (exit 3): no session named or it is gone, a question already sent,
#           asked here or answered, on this issue or another (case, spacing and the end mark aside),
#           and another open question on the issue unless --another. --irreversible:
#           the step can't be undone or reaches outsiders, so no relayed answer can allow it. A
#           question sent again after "gone" keeps it. --here asks in this chat instead, with no
#           decision session (decision-queue.sh ask --here): the line gets "— asked here (DATE)" in
#           place of "sent", the message is printed for this chat, and `record --question Q`
#           records the answer; refused like send, and when it was asked here already.
#   sent    lists the questions: "rN #ISSUE sent|answered|withdrawn|unsent QUESTION", tabs between
#   answer  records a relayed answer on the issue, "Owner decision (DATE), relayed: ...": the
#           owner's words (--said), or an offered option (--chose, marked as not the owner's words),
#           its scope and what is still open. issue-close.sh does not take it as the yes to close.
#           Label L stays while something on the issue is open. --from is the session the answer
#           came from. Refused (exit 3): an unknown or withdrawn question, an id on more than one
#           line, a session the question was not sent to, an --irreversible question, a --chose
#           that can't be checked against the message sent, and an answer unlike the recorded one
#           (both are printed, for the owner). The same answer again changes nothing.
#           A question sent again after "gone" has two ids: an answer to either one answers it, and
#           closes both messages.
#   unblock (after record and answer, #823): every #N or OWNER/REPO#N in the "blocks" field of the
#           lines it ticked, read once each, as "- #N: PROPOSAL": remove `blocked` (once nothing else
#           blocks it), or add the blocked_by link the answer implies; closed, or could not be read.
#           It changes no link and no `blocked`: the owner's yes applies it (issue-triage's plan).
#           It does add one label to each open one, `from-decision` (#847): its work implements a
#           recorded decision. A repository's own name for it is the line "from-decision<TAB>NAME" of
#           labels.tsv in that repository's state dir. "labelled" and "not labelled" lines say which;
#           a label that can't be added (the repository lacks it) is no failure of the decision.
#   the line "Decision: <id>" (after record and answer, #849; its form: _decision_line.sh): the comment that
#           records the decision ends with it, and each open issue that waited gets a comment that is
#           only this line, once: rN when the question has an id, else #N, the issue it is recorded on.
#           Several decisions give several lines. In another repository it is OWNER/REPO#N, and only
#           when this repository is public: the line must not name a private one. "Decision line on"
#           and "no Decision line on" lines say which; one that is missing is no failure either.
#   withdraw  closes a question nobody needs answered and prints the message that says so. One asked
#           here has no id: name it by --issue and --question. Until it is answered or withdrawn,
#           send refuses the same question on every issue. Refused (exit 3): no such open question
#   gone    the named session no longer exists: its open questions become "unsent" and stay in
#           decisions.md, batch asks here again, and send refuses until the owner names a session.
# Exit: 0 ok | 2 usage (also an unknown scope --id) | 6 apply refused: items not acknowledged | 4 an issue could not be read (steps: the others are still printed)
#       | 3 refused (the decision session's commands; record: which question?)
#       | 7 no lock on decisions.md and relay.tsv, nothing written: another run holds it (try again), or
#         the state folder can't be written (stderr says which)
#       | 5 a write failed (rerun finishes it) | 9 outcome unknown (record: no readback; rerun)
#       | record, answer, send: 11 erk found a secret in the text (give it again without the secret),
#         12 not scanned (no erk): nothing was sent or written
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_ledger_lock.sh
source "$here/_ledger_lock.sh"
# shellcheck source=_outgoing.sh
source "$here/_outgoing.sh"
# shellcheck source=_decision_line.sh
source "$here/_decision_line.sh"
orch_gh_priority normal

usage() { orch_usage >&2; exit 2; }
case "${1:-}" in -h | --help) orch_usage; exit 0 ;; -*) echo "decision.sh: unknown argument: $1" >&2; exit 2 ;; esac
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
repo="" issue="" issues="" text="" date="" label=needs-decision file="" dry=no question="" dflt=""
kind="" id="" item="" note="" unchanged=no
blocks="" meanwhile="" irreversible=no another=no said="" chose="" covers="" still_open="" why="" ask_here=no
from="" all=no none=no undated=no
steps=() options=()
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --issue) issue=$2; shift 2 ;;
    --issues) issues=$2; shift 2 ;;
    --text) text=$2; shift 2 ;;
    --question) question=$2; shift 2 ;;
    --default) dflt=$2; shift 2 ;;
    --step) steps+=("$2"); shift 2 ;;
    --date) date=$2; shift 2 ;;
    --label) label=$2; shift 2 ;;
    --file) file=$2; shift 2 ;;
    --dry-run) dry=yes; shift ;;
    --kind) kind=$2; shift 2 ;;
    --id) id=$2; shift 2 ;;
    --item) item=$2; shift 2 ;;
    --note) note=$2; shift 2 ;;
    --unchanged) unchanged=yes; shift ;;
    --option) options+=("$2"); shift 2 ;;
    --blocks) blocks=$2; shift 2 ;;
    --meanwhile) meanwhile=$2; shift 2 ;;
    --irreversible) irreversible=yes; shift ;;
    --another) another=yes; shift ;;
    --said) said=$2; shift 2 ;;
    --chose) chose=$2; shift 2 ;;
    --covers) covers=$2; shift 2 ;;
    --open) still_open=$2; shift 2 ;;
    --why) why=$2; shift 2 ;;
    --here) ask_here=yes; shift ;;
    --from) from=$2; shift 2 ;;
    --all) all=yes; shift ;;
    --none) none=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "decision.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
# field_ok TEXT...: each is one field of a decisions.md line: not empty, no newline, no " — ".
field_ok() {
  local v
  for v in "$@"; do [[ -n "$v" && "$v" != *" — "* && "$v" != *$'\n'* ]] || return 1; done
}
case "$cmd" in
  record) [[ "$issue" =~ ^[0-9]+$ && -n "$text" ]] || usage
    [[ -z "$date" || "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage
    [[ -z "$kind" || "$kind" == scope ]] || usage
    case "${id:+i}${question:+q}${all%no}${none%no}" in "" | i | q | yes) ;; *) usage ;; esac
    [[ -z "$id" || "$id" =~ ^r[0-9]+$ ]] || usage ;;
  ack) [[ "$id" =~ ^[0-9]+$ && "$item" =~ ^(prompts|hooks|memory)$ ]] || usage ;;
  apply) [[ "$id" =~ ^[0-9]+$ ]] || usage
    [[ -z "$date" || "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage ;;
  status) [[ -z "$id" || "$id" =~ ^[0-9]+$ ]] || usage ;;
  batch | defaults | sent | gone) ;;
  send) [[ "$issue" =~ ^[0-9]+$ ]] && ((${#options[@]} >= 2)) || usage
    field_ok "$question" "$blocks" "$meanwhile" "${options[@]}" || usage
    for o in "${options[@]}"; do [[ "$o" == ?*": "?* ]] || { echo "decision.sh: --option is \"NAME: what it costs\": $o" >&2; exit 2; }; done ;;
  answer) [[ "$id" =~ ^r[0-9]+$ && -n "$covers" && -n "$from" ]] || usage
    for s in ${steps[@]+"${steps[@]}"}; do [[ "$s" != *[$'\n\r']* ]] || usage; done
    [[ -n "$said$chose" && ( -z "$said" || -z "$chose" ) ]] || usage
    [[ -z "$date" || "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage ;;
  withdraw) field_ok "$why" || usage
    if [[ -n "$id" ]]; then [[ "$id" =~ ^r[0-9]+$ && -z "$issue$question" ]] || usage
    else [[ "$issue" =~ ^[0-9]+$ && -n "$question" ]] || usage; fi ;;
  default) [[ -z "$issue" || "$issue" =~ ^[0-9]+$ ]] || usage
    [[ -n "$question" && -n "$dflt" && "$question$dflt" != *" — "* && "$question$dflt" != *$'\n'* ]] || usage
    [[ -z "$date" || "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage ;;
  steps) [[ -n "$issues" ]] || usage ;;
  *) usage ;;
esac
repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")

today() { orch_iso "$(orch_now)" | cut -c1-10; }

# first_date REST: the date of the issue's last decision (in info) when that is "Owner decision (DATE)REST"
# as post_comment writes it, else nothing. Only the last one: words the owner came back to after another
# decision are a new decision.
first_date() {
  jq -r --arg n "$issue" --arg r "$1" '[.comments[]?.body | select(test("^Owner decision \\([0-9]{4}-[0-9]{2}-[0-9]{2}\\)"))] | last // ""
    | select(.[27:] | startswith($r + "\n\n<!-- waaagh:decision issue=" + $n + " ")) | .[16:26]' <<<"$info"
}

# recorded_since DATE: decisions.log has this decision as recorded in full, on DATE or later.
recorded_since() {
  [[ -f "$state/decisions.log" ]] || return 1
  T="${text%%[$'\t\n']*}" awk -F'\t' -v n="issue=$issue" -v d="$1" '
    $2 == "decision" && $3 == n && $5 == ENVIRON["T"] && substr($1, 1, 10) >= d { f = 1 } END { exit !f }' "$state/decisions.log"
}

# post_comment BODY: BODY as one comment on the issue, never twice; leaves the issue in info. Exits
# on a failure (5, 9); a --dry-run prints it and returns 1. note_answer runs as soon as the comment
# may be there, before anything else can fail. The Decision lines (decision_refs) go after the marker:
# a rerun, which may no longer know the question's id, still finds its comment by the same key.
keep_label=no info="" decision_refs=()
post_comment() {
  local body=$1 key marker rc=0 s first
  if ((${#steps[@]})); then
    body+=$'\n\nOwner steps:'
    for s in "${steps[@]}"; do body+=$'\n'"- [ ] $s"; done
  fi
  outgoing_refuse "decision for #$issue" "$body" "give the decision again without the secret" || exit $?
  key=$(printf '%s' "$body" | cksum | cut -d' ' -f1)
  marker="<!-- waaagh:decision issue=$issue key=$key -->"
  if [[ "$dry" == yes ]]; then
    s=" (and remove $label)"
    [[ "$keep_label" == no ]] || s=""
    printf 'would record on %s%s:\n%s\n\n%s\n' "$issue" "$s" "$body" "$(decision_lines "${decision_refs[@]}")"
    return 1
  fi
  info=$(exec 8>&-; orch_read_retry 3 gh issue view "$issue" --repo "$repo" --json labels,comments) ||
    { echo "unverified: issue $issue could not be read"; exit 9; }
  if [[ "$undated" == yes ]]; then
    first=$(first_date "${body:27}")
    # Recorded in full, and a question is open: the same words are the answer to that one.
    if [[ -n "$first" && "$first" != "$date" ]] && ! { [[ -n "$picked" ]] && recorded_since "$first"; }; then
      date=$first body="Owner decision ($first)${body:27}"
      key=$(printf '%s' "$body" | cksum | cut -d' ' -f1)
      marker="<!-- waaagh:decision issue=$issue key=$key -->"
    fi
  fi
  if ! jq -e --arg m "$marker" '[.comments[]?.body | select(contains($m))] | length > 0' <<<"$info" >/dev/null; then
    gh issue comment "$issue" --repo "$repo" --body "$body

$marker

$(decision_lines "${decision_refs[@]}")" >/dev/null 2>&1 8>&- || rc=$?
    info=$(exec 8>&-; orch_read_retry 3 gh issue view "$issue" --repo "$repo" --json labels,comments) ||
      { note_answer; echo "unverified: decision comment on $issue sent (exit $rc) but not read back; rerun to reconcile"; exit 9; }
    jq -e --arg m "$marker" '[.comments[]?.body | select(contains($m))] | length > 0' <<<"$info" >/dev/null ||
      { echo "decision comment on $issue failed (exit $rc)"; exit 5; }
  fi
  note_answer
}

# drop_label: label L off the issue that post_comment read, unless keep_label=yes.
drop_label() {
  if [[ "$keep_label" == no ]] && jq -e --arg l "$label" '[.labels[]?.name] | index($l)' <<<"$info" >/dev/null; then
    gh issue edit "$issue" --repo "$repo" --remove-label "$label" >/dev/null 2>&1 8>&- ||
      { echo "decision recorded on $issue but removing $label failed; rerun to finish"; exit 5; }
  fi
}

# note_answer: one "relayed" line in decisions.log for the answer being recorded (entry, set by
# answer_question), once. With its date, so that a rerun on a later day finds its own comment.
entry="" noted=no
note_answer() {
  [[ -n "$entry" && "$noted" == no ]] || return 0
  printf '%s\trelayed\tissue=%s\tid=%s\t%s\t%s\n' "$(orch_iso "$(orch_now)")" "$issue" "$id" "$entry" "$date" >>"$state/decisions.log"
  noted=yes
}

# record_pick: sets picked to the open decisions.md lines that this decision answers, and
# keep_label=yes when others on the issue stay open, or with --none. Exit 3 when it can't tell which ones.
record_pick() {
  local l want="" this hits=0 open=0 ticks=0 list="" nl=$'\n'
  picked=""
  if [[ "$none" == yes ]]; then keep_label=yes; return 0; fi
  [[ -z "$question" ]] || want=$(same_question "$question")
  if [[ -f "$state/decisions.md" ]]; then
    while IFS= read -r l || [[ -n "$l" ]]; do
      [[ "$l" == "- [ ] #$issue "* || "$l" == "- [x] #$issue "* ]] || continue
      this=no
      if [[ -n "$id" ]]; then
        if grep -qE -- "$(id_field "$id")" <<<"$l"; then this=yes; fi
      elif [[ -n "$want" ]]; then
        line_question "$l"
        if [[ "$(same_question "$q_text")" == "$want" ]]; then this=yes; fi
      else
        this=yes
      fi
      if [[ "$this" == yes ]]; then hits=$((hits + 1)); fi
      [[ "$l" == "- [ ] "* ]] || continue
      open=$((open + 1)) list+="$nl  ${l:6}"
      if [[ "$this" == yes ]]; then ticks=$((ticks + 1)) picked+="$l$nl"; fi
    done <"$state/decisions.md"
  fi
  if [[ -n "$id" ]] && ((hits != 1)); then
    refuse "$id is on $hits lines for #$issue in decisions.md, not on one; nothing recorded (--question Q names a question by its text)"
  elif [[ -n "$want" ]] && ((hits == 0)); then
    refuse "#$issue has no question \"$question\" in decisions.md; nothing recorded"
  elif [[ -z "$id$want" && "$all" == no ]] && ((open > 1)); then
    refuse "#$issue has $open open questions; say which one the owner decided: --id rN, --question Q for one without an id, --all, or --none$list"
  fi
  if ((open > ticks)); then keep_label=yes; fi
}

# record_refs: sets decision_refs to the id of each question that record_pick picked: its rN, the last
# one when it was sent again, or the issue for one that was never sent, and when there is no question.
record_refs() {
  local l r
  decision_refs=()
  while IFS= read -r l; do
    [[ -n "$l" ]] || continue
    r=$(line_ids "$l" | tail -n 1)
    add_ref "${r:-#$issue}"
  done <<<"$picked"
  ((${#decision_refs[@]})) || decision_refs=("#$issue")
}
add_ref() { [[ " ${decision_refs[*]-} " == *" $1 "* ]] || decision_refs+=("$1"); }

record() {
  local l r picked
  [[ -n "$date" ]] || { undated=yes date=$(today); }
  record_pick
  record_refs
  post_comment "Owner decision ($date): $text" || return 0
  drop_label
  if [[ -n "$picked" ]]; then
    # The owner answered here what the decision session was still to ask.
    while IFS= read -r l; do
      r=$(waiting_id "$l")
      [[ -n "$r" ]] || continue
      line_question "$l"
      relay_done "$r" "answered here: #$issue"
      echo "$r was sent to the decision session; tell it: \"ANSWERED $r: the owner decided this here (#$issue, $q_text). Do not ask it.\""
    done <<<"$picked"
    tick_lines "$picked" ""
  fi
  printf '%s\tdecision\tissue=%s\tsteps=%s\t%s\n' "$(orch_iso "$(orch_now)")" "$issue" "${#steps[@]}" "$text" >>"$state/decisions.log"
  echo "recorded decision on $issue"
  unblock_proposal "$picked"
  if [[ "$kind" == scope ]]; then scope_checklist; fi
}

# ---- the decision session (#803) ----------------------------------------------------------------
# A question's state is its decisions.md line: "- [ ]" with " — sent (DATE, rN)" is sent, without it
# (or once "gone" made it " — not delivered (DATE, rN)") unsent; "- [x]" is withdrawn with
# " — withdrawn (", else answered. rN is the message's id in relay.tsv, which names the session.
refuse() { echo "decision.sh: $*" >&2; exit 3; }
put_decisions() { cat >"$state/decisions.md.tmp.$$" && mv "$state/decisions.md.tmp.$$" "$state/decisions.md"; }
# tick_lines LINES FIELD: tick the open lines of decisions.md that are in LINES and end each with FIELD.
tick_lines() {
  L="$1" ADD="$2" awk 'BEGIN { n = split(ENVIRON["L"], a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") want[a[i]] = 1 }
    ($0 in want) { $0 = "- [x] " substr($0, 7) ENVIRON["ADD"] } { print }' "$state/decisions.md" | put_decisions
}
# id_field ID: the regex of ID's field in a decisions.md line.
id_field() { printf ' — (sent|not delivered) \\([0-9-]+, %s\\)' "$1"; }
# line_ids LINE: every id the question of a decisions.md line was sent under, one per line: more than one
# when it was sent again after "gone". waiting_id LINE: the one the decision session still has, if any.
line_ids() { { grep -oE ' — (sent|not delivered) \([0-9-]+, r[0-9]+\)' <<<"$1" || true; } | sed 's/.*, //; s/)$//'; }
waiting_id() { { grep -oE ' — sent \([0-9-]+, r[0-9]+\)' <<<"$1" || true; } | tail -n 1 | sed 's/.*, //; s/)$//'; }
# line_question LINE: sets q_text to the question of a decisions.md line, without its issue.
line_question() { q_text=${1:6} q_text=${q_text%% — *} q_text=${q_text#\#* }; }
# relay CMD ARGS...: relay.sh under the lock this run holds.
relay() { ORCHESTRATE_LEDGER_LOCK_PID=${slot_me:-} orch_run relay.sh "$@" 8>&-; }
# peer_of NAME: a session's name as relay.tsv has it (a peer is one word there).
peer_of() {
  local p
  p=$(printf '%s' "$1" | tr -cs 'A-Za-z0-9._:-' '-')
  p=${p#"${p%%[A-Za-z0-9]*}"} p=${p%-}
  echo "${p:-decisions}"
}
relay_done() { relay mark --repo "$repo" --id "$1" --state "done" --evidence "$2" >/dev/null 2>&1 || true; }

# questions: "ID<TAB>#ISSUE<TAB>STATE<TAB>QUESTION" per line of decisions.md ("-" for no id or issue).
questions() {
  [[ -f "$state/decisions.md" ]] || return 0
  awk '
    /^- \[[ x]\] / {
      state = index($0, " — sent (") ? "sent" : index($0, " — asked here (") ? "here" : "unsent"
      if ($0 ~ /^- \[x\]/) state = index($0, " — withdrawn (") ? "withdrawn" : "answered"
      id = "-"; rest = $0
      while (match(rest, / — (sent|not delivered) \([0-9-]+, r[0-9]+\)/)) {
        id = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH)
        sub(/^.*, /, "", id); sub(/\)$/, "", id)
      }
      split(substr($0, 7), part, " — "); q = part[1]; n = "-"
      if (match(q, /^#[0-9]+ /)) { n = substr(q, 1, RLENGTH - 1); q = substr(q, RLENGTH + 1) }
      print id "\t" n "\t" state "\t" q
    }' "$state/decisions.md"
}

# session_read: sets session to the name in the owner setting, setting to its whole line, and
# is_gone to yes when that very line was marked gone (naming a session again writes a new line).
session_read() {
  is_gone=no
  session=$(orch_run tick.sh get decisions-go-to --repo "$repo" 2>/dev/null) || session=""
  setting=$(orch_run tick.sh list --repo "$repo" | grep -i '^decisions-go-to:' || true)
  if [[ -n "$session" && -f "$state/decision-session-gone" && "$(<"$state/decision-session-gone")" == "$setting" ]]; then is_gone=yes; fi
}

# same_question TEXT: TEXT in lower case, one space between words, without its end mark.
same_question() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | awk '{ $1 = $1; sub(/ ?[?.!]+$/, ""); print }'; }

# here_hint N: how a question asked here on issue N is closed.
here_hint() { echo "decision.sh record --issue $1 --question Q records the answer; withdraw --issue $1 --question Q --why TEXT closes it without one"; }

send_question() {
  local want r n st q queued="" out msg o i=0 names="" line=""
  if [[ "$ask_here" == no ]]; then
    session_read
    [[ -n "$session" ]] || refuse "the owner named no decision session; once they do: tick.sh set decisions-go-to NAME --quote \"OWNER WORDS\""
    [[ "$is_gone" == no ]] || refuse "the decision session \"$session\" is gone; queue the question in decisions.md (decision.sh default) and ask the owner to name a session"
  fi
  want=$(same_question "$question")
  while IFS=$'\t' read -r r n st q; do
    if [[ "$n" != "#$issue" ]]; then
      # The same question asked on another issue is the same decision: the owner is not asked twice.
      case "$st" in
        sent | answered) [[ "$(same_question "$q")" != "$want" ]] || refuse "already asked on $n ($st): $r $q" ;;
        here) [[ "$(same_question "$q")" != "$want" ]] || refuse "already asked on $n ($st): $q ($(here_hint "${n#\#}"))" ;;
      esac
      continue
    fi
    if [[ "$(same_question "$q")" == "$want" ]]; then
      case "$st" in
        sent | answered) refuse "already $st: $r $n $q" ;;
        here) refuse "already asked here: $n $q ($(here_hint "$issue"))" ;;
        unsent) queued=$q ;;
      esac
    elif [[ "$st" == sent && "$another" == no ]]; then
      refuse "$n has an open question already: $r $q (--another if this one is a different decision)"
    fi
  done < <(questions)
  if [[ -n "$queued" ]] && P="- [ ] #$issue $queued — " awk '
    index($0, ENVIRON["P"]) == 1 { f = index($0, " — can\047t be undone — "); exit } END { exit !f }' "$state/decisions.md"; then
    irreversible=yes # its line says so since it was first sent
  elif [[ "$irreversible" == yes ]]; then
    line=" — can't be undone"
  fi
  msg="Owner decision needed: https://github.com/$repo/issues/$issue"$'\n'"Question: $question"$'\n\nOptions:'
  for o in "${options[@]}"; do
    i=$((i + 1))
    names+="${names:+ / }${o%%: *}"
    if ((i == 1)); then o="${o%%: *} (recommended): ${o#*: }"; fi
    msg+=$'\n'"$i. $o"
  done
  msg+=$'\n\n'"Blocks: $blocks"$'\n'"Meanwhile: $meanwhile"
  if [[ "$irreversible" == yes && "$ask_here" == no ]]; then
    msg+=$'\n\n'"This step can't be undone or reaches outsiders, so a relayed answer is not enough: do it yourself after the owner's yes, at a commit you name, or ask the owner to say it in the working session."
  fi
  if [[ "$ask_here" == yes ]]; then
    # relay.sh scans a question it sends; this one goes to decisions.md and the screen (#759).
    outgoing_refuse "decision question" "$msg" "ask again without the secret (decision.sh send)" || exit $?
    out=$'here\n'"$msg"
    line+=" — asked here ($(today))"
  else
    out=$(exec 8>&-; relay send --repo "$repo" --to "$(peer_of "$session")" --intent decision --ref "$issue" --text "$msg")
    id=${out%%$'\n'*}
    line+=" — sent ($(today), $id)"
  fi
  if [[ -n "$queued" ]]; then
    P="- [ ] #$issue $queued" ADD="$line" awk '
      !done && ($0 == ENVIRON["P"] || index($0, ENVIRON["P"] " — ") == 1) { $0 = $0 ENVIRON["ADD"]; done = 1 }
      { print }' "$state/decisions.md" | put_decisions
  else
    o=${options[0]}
    end_line "$state/decisions.md"
    printf -- '- [ ] #%s %s — %s — recommend: %s — blocks %s — meanwhile: %s%s\n' \
      "$issue" "$question" "$names" "${o%%: *}" "$blocks" "$meanwhile" "$line" >>"$state/decisions.md"
  fi
  if [[ "$ask_here" == yes ]]; then
    echo "asked here; ask the owner this, then record their words with decision.sh record --issue $issue --question Q:"
  else
    echo "$id to session \"$session\"; pass it this message unchanged:"
  fi
  printf '%s\n' "${out#*$'\n'}"
}

# question_read ID: sets q_line, q_state, q_text and issue; exit 3 when no such question was sent,
# and when the id is on more than one line: then nobody can tell which question an answer is for.
question_read() {
  local n
  q_line=""
  [[ ! -f "$state/decisions.md" ]] || q_line=$(grep -E -- "$(id_field "$1")" "$state/decisions.md" || true)
  [[ -n "$q_line" ]] || refuse "no question $1 was sent (decision.sh sent lists them)"
  [[ "$q_line" != *$'\n'* ]] || refuse "$1 is on more than one line of decisions.md, so an answer to it could belong to any of them. Ask the owner here which question it was, then decision.sh record --issue N --question Q:"$'\n'"$q_line"
  line_question "$q_line"
  n=${q_line:6} n=${n%% *}
  issue=${n#\#}
  case "$q_line" in
    "- [x]"*" — withdrawn ("*) q_state=withdrawn ;;
    "- [x]"*) q_state=answered ;;
    *) q_state=open ;;
  esac
}

# quoted TEXT: TEXT for the comment, each line after the first as a quote, so that no line of an
# answer reads as a decision or an owner step of its own.
quoted() { printf '%s' "$1" | awk '{ gsub(/\r/, " ") } NR > 1 { printf "\n> " } { printf "%s", $0 }'; }

answer_question() {
  local words now_said earlier="" earlier_date="" body peer log=$state/decisions.log ids r
  question_read "$id"
  ids=" $(line_ids "$q_line" | tr '\n' ' ')"
  peer=$(awk -F'\t' -v i="$id" '$1 == i { print $2; exit }' "$state/relay.tsv" 2>/dev/null || true)
  # A copied state may have no relay.tsv: then the session that is named now.
  if [[ -z "$peer" ]]; then session_read; [[ -z "$session" ]] || peer=$(peer_of "$session"); fi
  [[ "$(peer_of "$from")" == "$peer" ]] ||
    refuse "$id was sent to ${peer:-no known session}, not to $from: only the session the owner named relays answers"
  words="\"$said\""
  [[ -z "$chose" ]] || words="chose $chose (wording theirs, choice the owner's)"
  now_said=$(printf '%s; covers: %s' "$words" "$covers" | tr '\t\r\n' '   ')
  touch "$log"
  # Logged as soon as its comment was sent, so also when a later step failed and the line is open.
  IFS=$'\t' read -r earlier_date earlier < <(awk -F'\t' -v ids="$ids" '
    $2 == "relayed" && index(ids, " " substr($4, 4) " ") { l = ($6 == "" ? "-" : $6) "\t" $5 } END { print l }' "$log") || true
  if [[ "$q_state" == answered && -z "$earlier" ]]; then earlier="answered without the decision session, see #$issue"; fi
  if [[ "$q_state" != withdrawn && -n "$earlier" && "$earlier" != "$now_said" ]]; then
    printf 'earlier: %s\nnow: %s\n' "$earlier" "$now_said"
    refuse "$id has another answer already; show the owner both"
  fi
  case "$q_state" in
    withdrawn) refuse "$id was withdrawn; if the answer still matters, send the question again" ;;
    answered) echo "already recorded: $id"; return 0 ;;
  esac
  if [[ "$q_line" == *" — can't be undone — "* ]]; then
    refuse "$id can't be undone or reaches outsiders: a relayed answer is no permission for it. The decision session does it itself, or the owner says it here (decision.sh record)"
  fi
  if [[ -n "$chose" && ! -f "$state/relay/$id.txt" ]]; then
    refuse "the message of $id is not in this state directory, so \"$chose\" can't be checked against its options; give the owner's own words with --said"
  fi
  if [[ -n "$chose" ]] &&
    ! C="$chose: " awk '/^[0-9]+\. / { sub(/^[0-9]+\. /, ""); sub(/ \(recommended\): /, ": "); if (index($0, ENVIRON["C"]) == 1) f = 1 } END { exit !f }' "$state/relay/$id.txt"; then
    refuse "\"$chose\" is not an option of $id; give the owner's own words with --said"
  fi
  if [[ -z "$date" && "$earlier_date" == 2* ]]; then date=$earlier_date; fi
  [[ -n "$date" ]] || date=$(today)
  body="Owner decision ($date), relayed: $(quoted "$words")"$'\n\n'"Question: $q_text"$'\n'"Covers: $(quoted "$covers")"
  [[ -z "$still_open" ]] || body+=$'\n'"Still open: $(quoted "$still_open")"
  body+=$'\n\n'"The owner said this to another session, which passed it on. It allows no step that can't be undone or that reaches outsiders, and stands for no permission prompt."
  if [[ -n "$still_open" ]] || L="$q_line" awk -v n="- [ ] #$issue " 'index($0, n) == 1 && $0 != ENVIRON["L"] { f = 1 } END { exit !f }' "$state/decisions.md"; then keep_label=yes; fi
  [[ -z "$earlier" ]] || noted=yes
  entry=$now_said
  decision_refs=("$id")
  post_comment "$body" || return 0
  awk -F'\t' -v n="issue=$issue" -v ids="$ids" '($2 == "decision" || $2 == "relayed" && !index(ids, " " substr($4, 4) " ")) && $3 == n {
    print "earlier on #" substr(n, 7) ": " substr($1, 1, 10) " " $5 " (if they disagree, show the owner both)" }' "$log"
  drop_label
  tick_lines "$q_line" " — answered ($date, relayed)"
  relay_done "$id" "recorded on #$issue"
  echo "recorded relayed decision $id on $issue"
  r=$(waiting_id "$q_line")
  if [[ -n "$r" && "$r" != "$id" ]]; then
    relay_done "$r" "answered as $id: #$issue"
    echo "$r is the same question, sent again; tell the decision session: \"ANSWERED $r: the owner answered this as $id (#$issue, $q_text). Do not ask it.\""
  fi
  blocks="" unblock_proposal "$q_line"
}

# from_decision_label OWNER/REPO: what that repository calls `from-decision`. It reads the mapping in
# place: orch_state_dir would make a state dir for a repository that only an issue reference names.
from_decision_label() {
  local root name="" f
  orch_state_root_into root
  f="$root/${1//\//__}/labels.tsv"
  [[ ! -f "$f" ]] || name=$(awk -F'\t' '$1 == "from-decision" && $2 != "" { sub(/\r$/, "", $2); print $2; exit }' "$f")
  echo "${name:-from-decision}"
}

# unblock_proposal LINES: the issues that wait on the decision just recorded, from the "blocks"
# field of LINES (decisions.md lines) and --blocks, each with the unblock to propose. Reads each one
# once; its only writes are the from-decision label and the Decision line on the open ones. Nothing is
# printed when nothing waits.
unblock_proposal() {
  local refs="" r rp n info out="" l done_="" failed="" lined="" unlined="" public=""
  for r in $( (printf '%s\n' "$1" | awk '{ n = split($0, f, " — "); for (i = 2; i <= n; i++) if (f[i] ~ /^blocks /) print substr(f[i], 8) }'
    printf '%s\n' "$blocks") | grep -oE '([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)?#[0-9]+' || true); do
    [[ "$r" != "$repo#"* ]] || r=${r#"$repo"}
    [[ " $refs " == *" $r "* ]] || refs+="${refs:+ }$r"
  done
  [[ -n "$refs" ]] || return 0
  for r in $refs; do
    rp=${r%%#*} n=${r#*#}
    [[ -n "$rp" ]] || rp=$repo
    if ! info=$(exec 8>&-; orch_read_retry 3 gh issue view "$n" --repo "$rp" --json state,labels,comments 2>/dev/null); then
      out+=$'\n'"- $r: could not be read; check it by hand"
      continue
    elif [[ "$(jq -r '.state // "OPEN"' <<<"$info")" == CLOSED ]]; then
      out+=$'\n'"- $r: closed; nothing to unblock"
      continue
    elif jq -e '[.labels[]?.name] | index("blocked")' <<<"$info" >/dev/null; then
      out+=$'\n'"- $r: remove \`blocked\` if nothing else blocks it (open-blockers.sh --repo $rp $n)"
    else
      out+=$'\n'"- $r: no \`blocked\` label; add the blocked_by link the answer implies, if it makes $r wait on other work"
    fi
    l=$(from_decision_label "$rp")
    if jq -e --arg l "$l" '[.labels[]?.name] | index($l)' <<<"$info" >/dev/null ||
      gh issue edit "$n" --repo "$rp" --add-label "$l" >/dev/null 2>&1 8>&-; then
      done_+=$'\n'"labelled \`$l\`: $r"
    else
      failed+=$'\n'"not labelled \`$l\`: $r (does $rp have the label? issue-triage's plan makes it; then: gh issue edit $n --repo $rp --add-label '$l')"
    fi
    if [[ "$rp#$n" != "$repo#$issue" ]]; then waiting_line; fi # that one has it in the decision's comment
  done
  printf 'waiting on this decision (propose; apply only with the owner'"'"'s yes):%s\n' "$out$done_$failed$lined$unlined"
}

# waiting_line: unblock_proposal's step for one open issue (r, rp, n, info): the comment with the Decision
# lines that no comment of ours, an owner or a member has there yet.
waiting_line() {
  local want=("${decision_refs[@]}") new=() has i text
  if [[ "$rp" != "$repo" ]]; then
    # An rN means nothing there, and the reference names this repository.
    want=("$repo#$issue")
    [[ -n "$public" ]] || public=$(exec 8>&-; orch_read_retry 3 gh api "repos/$repo" 2>/dev/null | jq -r '.private == false' 2>/dev/null) || public=""
    if [[ "$public" != true ]]; then
      public=no unlined+=$'\n'"no Decision line on $r: $repo is not known to be public, and the line would name it"
      return 0
    fi
  fi
  has=" $(jq -r "$ORCH_BY_OWNER_JQ$ORCH_DECISION_JQ"'[.comments[]? | select(by_owner or .viewerDidAuthor == true) | .body | decision_ids[]] | join(" ")' <<<"$info") "
  for i in "${want[@]}"; do [[ "$has" == *" $i "* ]] || new+=("$i"); done
  if ((${#new[@]})); then
    text=$(decision_lines "${new[@]}")
    gh issue comment "$n" --repo "$rp" --body "$text" >/dev/null 2>&1 8>&- || {
      unlined+=$'\n'"no Decision line on $r: the comment failed; if it is not there, comment on $rp#$n: ${text//$'\n'/, }"
      return 0
    }
  fi
  lined+=$'\n'"Decision line on $r: ${want[*]}"
}

# withdraw_here: withdraws the question asked in this chat, which has no relay id.
withdraw_here() {
  local l want picked="" nl=$'\n'
  want=$(same_question "$question")
  if [[ -f "$state/decisions.md" ]]; then
    while IFS= read -r l || [[ -n "$l" ]]; do
      [[ "$l" == "- [ ] #$issue "*" — asked here ("* ]] || continue
      line_question "$l"
      [[ "$(same_question "$q_text")" != "$want" ]] || picked+="$l$nl"
    done <"$state/decisions.md"
  fi
  [[ -n "$picked" ]] || refuse "#$issue has no open question \"$question\" that was asked here; one that was sent is withdrawn by its id (decision.sh sent lists them)"
  tick_lines "$picked" " — withdrawn ($(today)): $why"
  echo "withdrew #$issue $question; do not ask the owner. If decision-queue.sh asked it: decision-queue.sh mark --id qN --dropped --why TEXT"
}

withdraw_question() {
  local r
  if [[ -z "$id" ]]; then withdraw_here; return 0; fi
  question_read "$id"
  [[ "$q_state" == open ]] || refuse "$id is $q_state already"
  r=$(waiting_id "$q_line") # sent again after "gone": the message to take back is the new one
  id=${r:-$id}
  tick_lines "$q_line" " — withdrawn ($(today)): $why"
  relay_done "$id" "withdrawn: $why"
  echo "withdrew $id; tell the decision session:"
  echo "WITHDRAWN $id (#$issue, \"$q_text\"): do not ask the owner. Reason: $why. No reply needed."
}

sent_list() {
  local out
  out=$(questions | awk -F'\t' '$1 != "-"')
  printf '%s\n' "${out:-no questions sent}"
}

session_gone() {
  local lost r n q c
  session_read
  [[ -n "$session" ]] || refuse "the owner named no decision session"
  lost=$(questions | awk -F'\t' '$3 == "sent"')
  c=$(awk 'NF { c++ } END { print c + 0 }' <<<"$lost")
  echo "The decision session \"$session\" is gone. Tell the owner; $c question$( ((c == 1)) || echo s) kept in decisions.md, without an answer:"
  while IFS=$'\t' read -r r n _ q; do
    [[ -n "$r" ]] || continue
    relay mark --repo "$repo" --id "$r" --state failed --note "the decision session is gone" >/dev/null 2>&1 || true
    echo "   - $n $q"
  done <<<"$lost"
  if [[ -n "$lost" ]]; then
    awk '/^- \[ \] / { gsub(/ — sent \(/, " — not delivered (") } { print }' "$state/decisions.md" | put_decisions
  fi
  printf '%s\n' "$setting" >"$state/decision-session-gone"
  echo "The owner names a session again (tick.sh set decisions-go-to NAME --quote WORDS) or answers here (decision.sh batch)."
}

# ---- scope change: one decision, three places that must change together (#448) ------------------
# State: <state dir>/scope/N, one TSV line per event: recorded, ack ITEM changed|unchanged NOTE, applied.
scope_checklist() {
  local l
  mkdir -p "$state/scope"
  [[ -f "$state/scope/$issue" ]] || printf 'recorded\t%s\t%s\n' "$(orch_iso "$(orch_now)" | cut -c1-10)" "$text" >"$state/scope/$issue"
  echo "scope change #$issue: change all three, then ack each (decision.sh ack --id $issue --item ITEM [--unchanged] [--note T]):"
  echo "- [ ] prompts: update every recurring prompt: the loops installed with loops.sh, and scheduled ticks"
  while IFS= read -r l; do
    case "$l" in "loop "*) echo "      $l" ;; *) : ;; esac
  done < <(orch_run loops.sh status --repo "$repo" 2>/dev/null || true)
  echo "- [ ] hooks: update or replace post-merge hooks (a rebuild/relaunch becomes a fast-forward-only sync of the main checkout)"
  echo "- [ ] memory: record the decision in campaign state and memory"
  echo "then: decision.sh apply --id $issue (refused until all three are acknowledged)"
}

scope_file() { f="$state/scope/$1"; [[ -f "$f" ]] || { echo "decision.sh: no scope decision $1" >&2; exit 2; }; }

# scope_read ID: sets st, p, h, m (changed|unchanged|-), changed (list) and missing (list).
scope_read() {
  local kd rest it v
  scope_file "$1"
  st=pending p=- h=- m=- changed="" missing=""
  while IFS=$'\t' read -r kd rest; do
    case "$kd" in
      applied) st=applied ;;
      ack) it=${rest%%$'\t'*} v=${rest#*$'\t'} v=${v%%$'\t'*}
        case "$it" in prompts) p=$v ;; hooks) h=$v ;; *) m=$v ;; esac
        [[ "$v" != changed ]] || changed+="${changed:+,}$it" ;;
      *) : ;;
    esac
  done <"$f"
  [[ "$p" != - ]] || missing+="${missing:+,}prompts"
  [[ "$h" != - ]] || missing+="${missing:+,}hooks"
  [[ "$m" != - ]] || missing+="${missing:+,}memory"
}

scope_ack() {
  local v=changed
  scope_file "$id"
  [[ "$unchanged" == no ]] || v=unchanged
  printf 'ack\t%s\t%s\t%s\n' "$item" "$v" "${note//$'\t'/ }" >>"$f"
  echo "acknowledged $item on scope decision $id: $v"
}

scope_apply() {
  local f
  scope_read "$id"
  if [[ -n "$missing" ]]; then echo "scope #$id not applied; unacknowledged: $missing"; exit 6; fi
  [[ -n "$date" ]] || date=$(orch_iso "$(orch_now)" | cut -c1-10)
  printf 'applied\t%s\n' "$date" >>"$f"
  echo "scope #$id applied ($date) changed: ${changed:-none}"
}

scope_status() {
  local f n ids=""
  if [[ -n "$id" ]]; then ids=$id
  elif [[ -d "$state/scope" ]]; then
    for f in "$state/scope"/*; do [[ ! -f "$f" ]] || ids+="${ids:+ }${f##*/}"; done
  fi
  [[ -n "$ids" ]] || { echo "no scope decisions"; return 0; }
  for n in $ids; do
    scope_read "$n"
    echo "scope #$n $st prompts=$p hooks=$h memory=$m changed: ${changed:-none}"
    [[ "$st" == applied || -z "$missing" ]] || echo "scope #$n unacknowledged: $missing"
  done
}

batch() {
  local f=${file:-$state/decisions.md}
  [[ -f "$f" ]] || { echo "no open decisions"; return 0; }
  if [[ "$ask_here" == no && -z "$file" ]]; then
    session_read
    if [[ -n "$session" && "$is_gone" == no ]]; then
      echo "Decisions go to session \"$session\". Do not ask the owner here."
      questions | awk -F'\t' '
        { n = ($2 == "-" ? "" : $2 " ") }
        $3 == "unsent" { u = u "   - " n $4 "\n" }
        $3 == "sent" { s = s "   - " $1 " " n $4 "\n" }
        $3 == "here" { h = h "   - " n $4 "\n" }
        END {
          if (u != "") printf "Not sent yet (decision.sh send):\n%s", u
          if (s != "") printf "Sent, waiting for the owner:\n%s", s
          if (h != "") printf "Asked in this chat, waiting for the owner (decision.sh record or withdraw, --issue N --question Q):\n%s", h
          if (u s h == "") print "no open decisions"
        }'
      return 0
    fi
  fi
  awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    index($0, "- [ ] ") == 1 {
      line = substr($0, 7); n = split(line, part, " — "); rec = ""; q = trim(part[1])
      for (i = 2; i <= n; i++) if (tolower(trim(part[i])) ~ /^recommend(ed|ation)?:/) { rec = trim(part[i]); sub(/^[^:]*:[ \t]*/, "", rec) }
      if (rec != "") { r[++nr] = q " → " rec } else { u[++nu] = q }
    }
    END {
      total = nr + nu
      if (total == 0) { print "no open decisions"; exit }
      printf "%d decision%s pending. How should I settle %s?\n", total, (total == 1 ? " is" : "s are"), (total == 1 ? "it" : "them")
      if (nr > 0) {
        printf "1. Apply all my recommendations (recommended)%s:\n", (nu > 0 ? ", for the " nr " that have one" : "")
        for (i = 1; i <= nr; i++) print "   - " r[i]
        print "2. One at a time"
        print "3. Leave them for now"
      } else {
        print "1. One at a time (no recommendation to apply)"
        print "2. Leave them for now"
      }
      if (nu > 0) {
        print "Without a recommendation (asked one at a time either way):"
        for (i = 1; i <= nu; i++) print "   - " u[i]
      }
    }' "$f"
}

take_default() {
  local f=${file:-$state/decisions.md} q
  [[ -n "$date" ]] || date=$(orch_iso "$(orch_now)" | cut -c1-10)
  q=$question
  [[ -z "$issue" ]] || q="#$issue $question"
  mkdir -p "$(dirname "$f")" "$state"
  if [[ -f "$f" ]] && awk -v p="- [ ] $q — " 'index($0, p) == 1 { found = 1 } END { exit !found }' "$f"; then
    echo "already recorded: $q"
    return 0
  fi
  end_line "$f"
  printf -- '- [ ] %s — default taken (%s): %s — recommend: %s — overridable\n' "$q" "$date" "$dflt" "$dflt" >>"$f"
  printf '%s\tdefault\tissue=%s\t%s\t%s\n' "$(orch_iso "$(orch_now)")" "${issue:--}" "$question" "$dflt" >>"$state/decisions.log"
  echo "taking default: $q → $dflt (recorded in $f; list it in the next report)"
}

defaults() {
  local f=${file:-$state/decisions.md}
  [[ -f "$f" ]] || { echo "no stated defaults"; return 0; }
  awk '
    index($0, "- [ ] ") == 1 && index($0, " — default taken (") > 0 {
      n = split(substr($0, 7), part, " — ")
      when = part[2]; sub(/^default taken \(/, "", when); sub(/\).*$/, "", when)
      d = part[2]; sub(/^default taken \([^)]*\):[ \t]*/, "", d)
      print "- " part[1] " → " d " (taken " when ")"; c++
    }
    END { if (!c) print "no stated defaults" }' "$f"
}

owner_steps() {
  local i info com out="" rc=0
  for i in ${issues//,/ }; do
    if ! info=$(orch_read_retry 3 gh issue view "$i" --repo "$repo" --json comments); then
      echo "unverified: issue $i could not be read" >&2; rc=4; continue
    fi
    if ! com=$(orch_decision_comments "$repo" "$i" "$info"); then
      echo "unverified: the comments of issue $i could not be read" >&2; rc=4; continue
    fi
    orch_ignored_decisions "$i" "$com" >&2
    out+=$(jq -r --arg n "$i" "$ORCH_BY_OWNER_JQ"'.[] | select(decides) | .body | select(test("^Owner decision \\([0-9]{4}-[0-9]{2}-[0-9]{2}\\)(, relayed)?: "))
      | split("\n") | map(sub("\r$"; "")) | (index("Owner steps:") // empty) as $at | .[$at + 1:]
      | (map(test("^- \\[[ x]\\] ") | not) | index(true) // length) as $end | .[:$end][]
      | select(startswith("- [ ] ")) | "- [ ] #\($n) " + .[6:]' <<<"$com")$'\n'
  done
  out=$(printf '%s' "$out" | awk 'NF && !seen[$0]++')
  if [[ -n "$out" ]]; then printf '%s\n' "$out"; else echo "no owner steps"; fi
  return "$rc"
}

case "$cmd" in
  record) ledger_locked "$state" record ;;
  batch) batch ;;
  default) ledger_locked "$state" take_default ;;
  send) ledger_locked "$state" send_question ;;
  sent) sent_list ;;
  answer) ledger_locked "$state" answer_question ;;
  withdraw) ledger_locked "$state" withdraw_question ;;
  gone) ledger_locked "$state" session_gone ;;
  defaults) defaults ;;
  steps) owner_steps ;;
  ack) scope_ack ;;
  apply) scope_apply ;;
  status) scope_status ;;
esac
