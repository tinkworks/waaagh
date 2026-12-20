#!/usr/bin/env bash
# Owner decisions: record one on its issue, ask the open ones as one batched question, take a
# stated default instead of a blocking question, and list the steps only the owner can take.
# Format and rules: owner-decisions.md.
#
# Usage: decision.sh record --issue N --text TEXT [--step TEXT]... [--date YYYY-MM-DD]
#                           [--label L] [--repo OWNER/REPO] [--dry-run] [--kind scope]
#        decision.sh batch [--here] [--file PATH] [--repo OWNER/REPO]
#        decision.sh default [--issue N] --question Q --default D [--date YYYY-MM-DD] [--file PATH]
#        decision.sh defaults [--file PATH]
#        decision.sh steps --issues N[,M] [--repo OWNER/REPO]
#        decision.sh send --issue N --question Q --option "NAME: COST" --option "NAME: COST"...
#                         --blocks TEXT --meanwhile TEXT [--irreversible] [--another]
#        decision.sh sent
#        decision.sh answer --id rN (--said WORDS | --chose NAME) --covers SCOPE [--open TEXT]
#                           [--date YYYY-MM-DD] [--step TEXT]... [--label L] [--dry-run]
#        decision.sh withdraw --id rN --why TEXT
#        decision.sh gone
#        decision.sh ack --id N --item prompts|hooks|memory [--unchanged] [--note TEXT] [--repo OWNER/REPO]
#        decision.sh apply --id N [--date YYYY-MM-DD] [--repo OWNER/REPO]
#        decision.sh status [--id N] [--repo OWNER/REPO]
#   record  posts "Owner decision (DATE): TEXT" on issue N (DATE defaults to today, UTC), with an
#           "Owner steps:" checklist when --step is given, then removes label L (default
#           needs-decision) and ticks the "- [ ] #N ..." line in <state dir>/decisions.md. The
#           comment carries a hidden marker, so a rerun after a partial failure never posts it twice.
#           Appends one line to <state dir>/decisions.log.
#   batch   prints ONE question for every open "- [ ]" line of decisions.md (default <state
#           dir>/decisions.md): option 1 applies every recommendation and lists each, option 2 goes
#           one at a time, option 3 leaves them. A line names its recommendation in a
#           "— recommend: X —" field; lines without one are listed apart, for one at a time.
#           When the owner named a decision session (below) it lists what is not sent yet and what
#           waits there instead; --here asks anyway (the decision session's own use).
#   default records a question whose safe default you are taking now instead of asking and
#           waiting: appends "- [ ] [#N ]Q — default taken (DATE): D — recommend: D — overridable"
#           to decisions.md (default <state dir>/decisions.md) unless an open line for Q is already
#           there, and one line to decisions.log. No GitHub call. Q and D must not contain " — ".
#           The line stays open until the owner answers (record ticks it; an issue-less line is
#           ticked by hand); batch offers it with D as the recommendation.
#   defaults prints one "- [#N ]Q → D (taken DATE)" line per open stated default, for the report,
#           or "no stated defaults".
#   steps   prints one "- [ ] #N STEP" line per unchecked owner step in the decisions recorded on
#           the issues, or "no owner steps".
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
#           GitHub call. Refused (exit 3): no session named or it is gone, a question already sent
#           or answered, and another open question on the issue unless --another. --irreversible:
#           the step can't be undone or reaches outsiders, so no relayed answer can allow it.
#   sent    lists the questions: "rN #ISSUE sent|answered|withdrawn|unsent QUESTION", tabs between
#   answer  records a relayed answer on the issue, "Owner decision (DATE), relayed: ...": the
#           owner's words (--said), or an offered option (--chose, marked as not the owner's words),
#           its scope and what is still open. issue-close.sh does not take it as the yes to close.
#           Label L stays while something on the issue is open. Refused (exit 3): an unknown or
#           withdrawn question, an --irreversible one, and an answer unlike the recorded one (both
#           are printed, for the owner). The same answer again changes nothing.
#   withdraw  closes a question nobody needs answered and prints the message that says so
#   gone    the named session no longer exists: its open questions become "unsent" and stay in
#           decisions.md, batch asks here again, and send refuses until the owner names a session.
# Exit: 0 ok | 2 usage (also an unknown scope --id) | 6 apply refused: items not acknowledged | 4 an issue could not be read (steps: the others are still printed)
#       | 3 refused (the decision session's commands)
#       | 5 a write failed (rerun finishes it) | 9 outcome unknown (record: no readback; rerun)
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

usage() { orch_usage >&2; exit 2; }
case "${1:-}" in -h | --help) orch_usage; exit 0 ;; -*) echo "decision.sh: unknown argument: $1" >&2; exit 2 ;; esac
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
repo="" issue="" issues="" text="" date="" label=needs-decision file="" dry=no question="" dflt=""
kind="" id="" item="" note="" unchanged=no
blocks="" meanwhile="" irreversible=no another=no said="" chose="" covers="" still_open="" why="" ask_here=no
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
    [[ -z "$kind" || "$kind" == scope ]] || usage ;;
  ack) [[ "$id" =~ ^[0-9]+$ && "$item" =~ ^(prompts|hooks|memory)$ ]] || usage ;;
  apply) [[ "$id" =~ ^[0-9]+$ ]] || usage
    [[ -z "$date" || "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage ;;
  status) [[ -z "$id" || "$id" =~ ^[0-9]+$ ]] || usage ;;
  batch | defaults | sent | gone) ;;
  send) [[ "$issue" =~ ^[0-9]+$ ]] && ((${#options[@]} >= 2)) || usage
    field_ok "$question" "$blocks" "$meanwhile" "${options[@]}" || usage
    for o in "${options[@]}"; do [[ "$o" == ?*": "?* ]] || { echo "decision.sh: --option is \"NAME: what it costs\": $o" >&2; exit 2; }; done ;;
  answer) [[ "$id" =~ ^r[0-9]+$ && -n "$covers" ]] || usage
    [[ -n "$said$chose" && ( -z "$said" || -z "$chose" ) ]] || usage
    [[ -z "$date" || "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage ;;
  withdraw) [[ "$id" =~ ^r[0-9]+$ ]] && field_ok "$why" || usage ;;
  default) [[ -z "$issue" || "$issue" =~ ^[0-9]+$ ]] || usage
    [[ -n "$question" && -n "$dflt" && "$question$dflt" != *" — "* && "$question$dflt" != *$'\n'* ]] || usage
    [[ -z "$date" || "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage ;;
  steps) [[ -n "$issues" ]] || usage ;;
  *) usage ;;
esac
repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")

today() { orch_iso "$(orch_now)" | cut -c1-10; }

# post_decision BODY: BODY as one comment on the issue, never twice, then label L off (kept when
# keep_label=yes). Exits on a failure (5, 9); a --dry-run prints it and returns 1.
keep_label=no
post_decision() {
  local body=$1 key marker info after rc=0 s
  if ((${#steps[@]})); then
    body+=$'\n\nOwner steps:'
    for s in "${steps[@]}"; do body+=$'\n'"- [ ] $s"; done
  fi
  key=$(printf '%s' "$body" | cksum | cut -d' ' -f1)
  marker="<!-- waaagh:decision issue=$issue key=$key -->"
  if [[ "$dry" == yes ]]; then
    s=" (and remove $label)"
    [[ "$keep_label" == no ]] || s=""
    printf 'would record on %s%s:\n%s\n' "$issue" "$s" "$body"
    return 1
  fi
  info=$(orch_read_retry 3 gh issue view "$issue" --repo "$repo" --json labels,comments) ||
    { echo "unverified: issue $issue could not be read"; exit 9; }
  if ! jq -e --arg m "$marker" '[.comments[]?.body | select(contains($m))] | length > 0' <<<"$info" >/dev/null; then
    gh issue comment "$issue" --repo "$repo" --body "$body

$marker" >/dev/null 2>&1 || rc=$?
    after=$(orch_read_retry 3 gh issue view "$issue" --repo "$repo" --json labels,comments) ||
      { echo "unverified: decision comment on $issue sent (exit $rc) but not read back; rerun to reconcile"; exit 9; }
    jq -e --arg m "$marker" '[.comments[]?.body | select(contains($m))] | length > 0' <<<"$after" >/dev/null ||
      { echo "decision comment on $issue failed (exit $rc)"; exit 5; }
    info=$after
  fi
  if [[ "$keep_label" == no ]] && jq -e --arg l "$label" '[.labels[]?.name] | index($l)' <<<"$info" >/dev/null; then
    gh issue edit "$issue" --repo "$repo" --remove-label "$label" >/dev/null 2>&1 ||
      { echo "decision recorded on $issue but removing $label failed; rerun to finish"; exit 5; }
  fi
}

record() {
  local f=$state/decisions.md r st
  [[ -n "$date" ]] || date=$(today)
  post_decision "Owner decision ($date): $text" || return 0
  if [[ -f "$f" ]]; then
    # The owner answered here what the decision session was still to ask.
    while IFS=$'\t' read -r r _ st _; do
      [[ "$st" == sent ]] || continue
      relay_done "$r" "answered here: #$issue"
      echo "$r was sent to the decision session; tell it: \"ANSWERED $r: the owner decided #$issue here. Do not ask it.\""
    done < <(questions | awk -F'\t' -v n="#$issue" '$2 == n')
    awk -v n="#$issue" 'index($0, "- [ ] " n " ") == 1 { $0 = "- [x] " substr($0, 7) } { print }' "$f" | put_decisions
  fi
  printf '%s\tdecision\tissue=%s\tsteps=%s\t%s\n' "$(orch_iso "$(orch_now)")" "$issue" "${#steps[@]}" "$text" >>"$state/decisions.log"
  echo "recorded decision on $issue"
  if [[ "$kind" == scope ]]; then scope_checklist; fi
}

# ---- the decision session (#803) ----------------------------------------------------------------
# A question's state is its decisions.md line: "- [ ]" with " — sent (DATE, rN)" is sent, without it
# (or once "gone" made it " — not delivered (DATE, rN)") unsent; "- [x]" is withdrawn with
# " — withdrawn (", else answered. rN is the message's id in relay.tsv, which names the session.
refuse() { echo "decision.sh: $*" >&2; exit 3; }
put_decisions() { cat >"$state/decisions.md.tmp" && mv "$state/decisions.md.tmp" "$state/decisions.md"; }
relay_done() { orch_run relay.sh mark --repo "$repo" --id "$1" --state "done" --evidence "$2" >/dev/null 2>&1 || true; }

# questions: "ID<TAB>#ISSUE<TAB>STATE<TAB>QUESTION" per line of decisions.md ("-" for no id or issue).
questions() {
  [[ -f "$state/decisions.md" ]] || return 0
  awk '
    /^- \[[ x]\] / {
      state = index($0, " — sent (") ? "sent" : "unsent"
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

send_question() {
  local want r n st q queued="" peer out msg o i=0 names="" line
  session_read
  [[ -n "$session" ]] || refuse "the owner named no decision session; once they do: tick.sh set decisions-go-to NAME --quote \"OWNER WORDS\""
  [[ "$is_gone" == no ]] || refuse "the decision session \"$session\" is gone; queue the question in decisions.md (decision.sh default) and ask the owner to name a session"
  want=$(same_question "$question")
  while IFS=$'\t' read -r r n st q; do
    [[ "$n" == "#$issue" ]] || continue
    if [[ "$(same_question "$q")" == "$want" ]]; then
      case "$st" in
        sent | answered) refuse "already $st: $r $n $q" ;;
        unsent) queued=$q ;;
      esac
    elif [[ "$st" == sent && "$another" == no ]]; then
      refuse "$n has an open question already: $r $q (--another if this one is a different decision)"
    fi
  done < <(questions)
  msg="Owner decision needed: https://github.com/$repo/issues/$issue"$'\n'"Question: $question"$'\n\nOptions:'
  for o in "${options[@]}"; do
    i=$((i + 1))
    names+="${names:+ / }${o%%: *}"
    if ((i == 1)); then o="${o%%: *} (recommended): ${o#*: }"; fi
    msg+=$'\n'"$i. $o"
  done
  msg+=$'\n\n'"Blocks: $blocks"$'\n'"Meanwhile: $meanwhile"
  if [[ "$irreversible" == yes ]]; then
    msg+=$'\n\n'"This step can't be undone or reaches outsiders, so a relayed answer is not enough: do it yourself after the owner's yes, at a commit you name, or ask the owner to say it in the working session."
  fi
  # A peer in the relay ledger is one word.
  peer=$(printf '%s' "$session" | tr -cs 'A-Za-z0-9._:-' '-')
  peer=${peer#"${peer%%[A-Za-z0-9]*}"} peer=${peer%-}
  out=$(orch_run relay.sh send --repo "$repo" --to "${peer:-decisions}" --intent decision --ref "$issue" --text "$msg")
  id=${out%%$'\n'*}
  line=" — sent ($(today), $id)"
  [[ "$irreversible" == no ]] || line=" — can't be undone$line"
  if [[ -n "$queued" ]]; then
    P="- [ ] #$issue $queued" ADD="$line" awk '
      !done && ($0 == ENVIRON["P"] || index($0, ENVIRON["P"] " — ") == 1) { $0 = $0 ENVIRON["ADD"]; done = 1 }
      { print }' "$state/decisions.md" | put_decisions
  else
    o=${options[0]}
    printf -- '- [ ] #%s %s — %s — recommend: %s — blocks %s — meanwhile: %s%s\n' \
      "$issue" "$question" "$names" "${o%%: *}" "$blocks" "$meanwhile" "$line" >>"$state/decisions.md"
  fi
  echo "$id to session \"$session\"; pass it this message unchanged:"
  printf '%s\n' "${out#*$'\n'}"
}

# question_read ID: sets q_line, q_state, q_text and issue; exit 3 when no such question was sent.
question_read() {
  local re=" — (sent|not delivered) \\([0-9-]+, $1\\)" n
  q_line=""
  [[ ! -f "$state/decisions.md" ]] || q_line=$(grep -E -- "$re" "$state/decisions.md" | tail -n 1 || true)
  [[ -n "$q_line" ]] || refuse "no question $1 was sent (decision.sh sent lists them)"
  q_text=${q_line:6}
  q_text=${q_text%% — *}
  n=${q_text%% *}
  issue=${n#\#} q_text=${q_text#* }
  case "$q_line" in
    "- [x]"*" — withdrawn ("*) q_state=withdrawn ;;
    "- [x]"*) q_state=answered ;;
    *) q_state=open ;;
  esac
}

# question_close FIELD: tick the line that question_read found and end it with FIELD.
question_close() {
  L="$q_line" ADD=" — $1" awk '$0 == ENVIRON["L"] { $0 = "- [x] " substr($0, 7) ENVIRON["ADD"] } { print }' \
    "$state/decisions.md" | put_decisions
}

answer_question() {
  local words entry earlier body log=$state/decisions.log
  question_read "$id"
  words="\"$said\""
  [[ -z "$chose" ]] || words="chose $chose (wording theirs, choice the owner's)"
  entry=$(printf '%s; covers: %s' "$words" "$covers" | tr '\t\r\n' '   ')
  touch "$log"
  case "$q_state" in
    withdrawn) refuse "$id was withdrawn; if the answer still matters, send the question again" ;;
    answered)
      earlier=$(awk -F'\t' -v i="id=$id" '$2 == "relayed" && $4 == i { print $5 }' "$log" | tail -n 1)
      if [[ "$earlier" == "$entry" ]]; then echo "already recorded: $id"; return 0; fi
      [[ -n "$earlier" ]] || earlier="answered without the decision session, see #$issue"
      printf 'earlier: %s\nnow: %s\n' "$earlier" "$entry"
      refuse "$id has another answer already; show the owner both" ;;
  esac
  if [[ "$q_line" == *" — can't be undone — "* ]]; then
    refuse "$id can't be undone or reaches outsiders: a relayed answer is no permission for it. The decision session does it itself, or the owner says it here (decision.sh record)"
  fi
  if [[ -n "$chose" && -f "$state/relay/$id.txt" ]] &&
    ! C="$chose: " awk '/^[0-9]+\. / { sub(/^[0-9]+\. /, ""); sub(/ \(recommended\): /, ": "); if (index($0, ENVIRON["C"]) == 1) f = 1 } END { exit !f }' "$state/relay/$id.txt"; then
    refuse "\"$chose\" is not an option of $id; give the owner's own words with --said"
  fi
  [[ -n "$date" ]] || date=$(today)
  body="Owner decision ($date), relayed: $words"$'\n\n'"Question: $q_text"$'\n'"Covers: $covers"
  [[ -z "$still_open" ]] || body+=$'\n'"Still open: $still_open"
  body+=$'\n\n'"The owner said this to another session, which passed it on. It allows no step that can't be undone or that reaches outsiders, and stands for no permission prompt."
  if [[ -n "$still_open" ]] || L="$q_line" awk -v n="- [ ] #$issue " 'index($0, n) == 1 && $0 != ENVIRON["L"] { f = 1 } END { exit !f }' "$state/decisions.md"; then keep_label=yes; fi
  post_decision "$body" || return 0
  awk -F'\t' -v n="issue=$issue" -v i="id=$id" '($2 == "decision" || $2 == "relayed") && $3 == n && $4 != i {
    print "earlier on #" substr(n, 7) ": " substr($1, 1, 10) " " $5 " (if they disagree, show the owner both)" }' "$log"
  printf '%s\trelayed\tissue=%s\tid=%s\t%s\n' "$(orch_iso "$(orch_now)")" "$issue" "$id" "$entry" >>"$log"
  question_close "answered ($date, relayed)"
  relay_done "$id" "recorded on #$issue"
  echo "recorded relayed decision $id on $issue"
}

withdraw_question() {
  question_read "$id"
  [[ "$q_state" == open ]] || refuse "$id is $q_state already"
  question_close "withdrawn ($(today)): $why"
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
    orch_run relay.sh mark --repo "$repo" --id "$r" --state failed --note "the decision session is gone" >/dev/null 2>&1 || true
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
        END {
          if (u != "") printf "Not sent yet (decision.sh send):\n%s", u
          if (s != "") printf "Sent, waiting for the owner:\n%s", s
          if (u s == "") print "no open decisions"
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
  local i info out="" rc=0
  for i in ${issues//,/ }; do
    if ! info=$(orch_read_retry 3 gh issue view "$i" --repo "$repo" --json comments); then
      echo "unverified: issue $i could not be read" >&2; rc=4; continue
    fi
    out+=$(jq -r --arg n "$i" '.comments[]?.body | select(test("^Owner decision \\([0-9]{4}-[0-9]{2}-[0-9]{2}\\)(, relayed)?: "))
      | split("\n") | map(sub("\r$"; "")) | (index("Owner steps:") // empty) as $at | .[$at + 1:]
      | (map(test("^- \\[[ x]\\] ") | not) | index(true) // length) as $end | .[:$end][]
      | select(startswith("- [ ] ")) | "- [ ] #\($n) " + .[6:]' <<<"$info")$'\n'
  done
  out=$(printf '%s' "$out" | awk 'NF && !seen[$0]++')
  if [[ -n "$out" ]]; then printf '%s\n' "$out"; else echo "no owner steps"; fi
  return "$rc"
}

case "$cmd" in
  record) record ;;
  batch) batch ;;
  default) take_default ;;
  send) send_question ;;
  sent) sent_list ;;
  answer) answer_question ;;
  withdraw) withdraw_question ;;
  gone) session_gone ;;
  defaults) defaults ;;
  steps) owner_steps ;;
  ack) scope_ack ;;
  apply) scope_apply ;;
  status) scope_status ;;
esac
