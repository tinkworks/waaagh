#!/usr/bin/env bash
# The queue of owner decisions nobody has asked yet (#823): what issue-triage's decision-finder
# found, best first, asked one at a time, and kept once asked, answered or dropped, so that no
# decision is queued or asked twice.
#
# Usage: decision-queue.sh add --file PATH --repo OWNER/REPO --question Q --option "NAME: COST"
#                              --option "NAME: COST"... --blocks REFS [--issue N] [--meanwhile TEXT]
#        decision-queue.sh list --file PATH
#        decision-queue.sh waits --file PATH
#        decision-queue.sh ask --file PATH [--here]
#        decision-queue.sh mark --file PATH --id qN (--answered | --dropped --why TEXT) [--date YYYY-MM-DD]
#   add   queues one decision. The first --option is the recommended default. REFS are the issues
#         that wait on it: "#N" (this repository) or "OWNER/REPO#N", spaces or commas between. The
#         question is asked on issue N, by default the first "#N" of REFS. Nothing is added when the
#         queue has the same question for the repository in any state (case, spacing and the end
#         mark aside), or the repository's decisions.md (<state root>/OWNER__REPO/decisions.md) has
#         it: "already STATE: ..." and exit 0.
#   list  one line per decision in queue order: "qN<TAB>STATE<TAB>RANK<TAB>OWNER/REPO#N<TAB>QUESTION".
#   waits one line per issue that a pending or asked decision blocks: "OWNER/REPO#N<TAB>OWNER/REPO#M<TAB>qN",
#         M the issue the question goes on. Not for one that decisions.md has as answered or withdrawn.
#         decision.sh record and answer read it, so that such an issue keeps `blocked`.
#   ask   asks the top pending decision: through `decision.sh send` to the decision session the
#         owner named, and marks it asked with the relay id; with --here through `decision.sh send
#         --here`, which writes its decisions.md line and prints the question for this chat, and
#         prints the `decision.sh record` command that records the answer. Refused (exit 3) while
#         another one is asked and not answered (one at a time), and when the repository's
#         decisions.md has the question already, on any issue: it was asked another way. A send
#         that is refused marks nothing and passes its output and exit code on.
#   mark  records the answer (--answered: after decision.sh record or answer put it on the issue) or
#         drops a decision nobody needs to ask (--dropped). Either is final.
# The file (PATH; issue-triage keeps it as STATE/decisions-queue.md): lines starting with "#" and
# blank lines are comments; every other line is one decision, and a line that is not one is refused
# (exit 4), never skipped. A decision is
#   - [S] qN OWNER/REPO#N — QUESTION — options: NAME: COST | NAME: COST — blocks: REFS — meanwhile: TEXT[ — STATUS]...
# S is " " pending, ">" asked, "x" answered, "-" dropped. STATUS is "asked (DATE, rN)" or
# "asked (DATE, here)", then "answered (DATE)" or "dropped (DATE): WHY". No field holds " — ",
# ends in " —" or starts with "— " (or is "—"); no option holds " | " or ends in " |", and an
# option's NAME is not empty and holds no ":". RANK is the number of issues in REFS: how much work the answer
# unblocks. Every write puts the open decisions first (asked, then pending by RANK, most first,
# then by id), then the closed ones by id.
# Exit: 0 ok | 2 usage | 3 refused | 4 malformed queue (nothing written) | 7 another run holds the
#       queue's lock, or its folder can't be written (nothing written; stderr says which) | 5 ask: decision.sh send printed no id | other: decision.sh send's
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_ledger_lock.sh
source "$here/_ledger_lock.sh"

usage() { orch_usage >&2; exit 2; }
case "${1:-}" in -h | --help) orch_usage; exit 0 ;; -*) echo "decision-queue.sh: unknown argument: $1" >&2; exit 2 ;; esac
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
file="" repo="" question="" blocks="" issue="" meanwhile="" id="" why="" date="" how="" ask_here=no
options=()
while (($#)); do
  case "$1" in
    --file) file=$2; shift 2 ;;
    --repo) repo=$2; shift 2 ;;
    --question) question=$2; shift 2 ;;
    --option) options+=("$2"); shift 2 ;;
    --blocks) blocks=$2; shift 2 ;;
    --issue) issue=$2; shift 2 ;;
    --meanwhile) meanwhile=$2; shift 2 ;;
    --id) id=$2; shift 2 ;;
    --answered) how=answered; shift ;;
    --dropped) how=dropped; shift ;;
    --why) why=$2; shift 2 ;;
    --date) date=$2; shift 2 ;;
    --here) ask_here=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "decision-queue.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
refuse() { echo "decision-queue.sh: $*" >&2; exit 3; }
# field_ok TEXT...: each fits one field of a line: not empty, no newline or tab, no " — ", and
# neither ending in " —" nor starting with "—" and a space or its end, which would make " — " with
# the separator after it or the "options: " or "meanwhile: " before it.
field_ok() {
  local v
  for v in "$@"; do
    [[ -n "$v" && "$v" != *" — "* && "$v" != *" —" && "$v" != "—" && "$v" != "— "* && "$v" != *[$'\n\r\t']* ]] || return 1
  done
}
[[ -n "$file" ]] || usage
[[ -z "$date" || "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage
case "$cmd" in
  add)
    [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] && ((${#options[@]} >= 2)) || usage
    [[ -z "$issue" || "$issue" =~ ^[0-9]+$ ]] || usage
    field_ok "$question" "${options[@]}" || usage
    [[ -z "$meanwhile" ]] || field_ok "$meanwhile" || usage
    for o in "${options[@]}"; do
      [[ "$o" == *": "?* && -n "${o%%: *}" && "${o%%: *}" != *:* && "$o" != *" | "* && "$o" != *" |" ]] ||
        { echo "decision-queue.sh: --option is \"NAME: what it costs\": NAME not empty and with no \":\", no \" | \", not ending in \" |\": $o" >&2; exit 2; }
    done
    refs=""
    for r in ${blocks//,/ }; do
      [[ "$r" =~ ^([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)?#[0-9]+$ ]] || { echo "decision-queue.sh: --blocks takes #N or OWNER/REPO#N: $r" >&2; exit 2; }
      [[ "$r" != "$repo#"* ]] || r=${r#"$repo"}
      [[ " $refs " == *" $r "* ]] || refs+="${refs:+ }$r"
    done
    [[ -n "$refs" ]] || { echo "decision-queue.sh: --blocks names no issue; a decision that blocks nothing goes in the triage plan as a \"decision:\" issue" >&2; exit 2; }
    if [[ -z "$issue" ]]; then
      for r in $refs; do [[ "$r" != \#* ]] || { issue=${r#\#}; break; }; done
      [[ -n "$issue" ]] || { echo "decision-queue.sh: no issue of $repo in --blocks; say which one the question goes on: --issue N" >&2; exit 2; }
    fi ;;
  list | waits | ask) ;;
  mark) [[ "$id" =~ ^q[0-9]+$ && -n "$how" ]] || usage
    [[ "$how" == answered || -n "$why" ]] || usage
    [[ -z "$why" ]] || field_ok "$why" || usage ;;
  *) usage ;;
esac

today() { orch_iso "$(orch_now)" | cut -c1-10; }
# same_question TEXT: TEXT in lower case, one space between words, without its end mark.
same_question() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | awk '{ $1 = $1; sub(/ ?[?.!]+$/, ""); print }'; }

# parse: the queue, one record per decision in file order, tab-separated:
#   id state repo issue question options blocks meanwhile status rank key
# (key: repo and the question as same_question has it). A line that is not a decision, an id or
# a question on two lines, or a state its status fields don't match: "line N: why" on stderr, exit 4.
parse() {
  [[ -f "$file" ]] || return 0
  awk '
    function bad(why) { printf "decision-queue.sh: %s line %d is not a decision (%s); nothing written: fix or remove it\n%s\n", FILENAME, NR, why, $0 > "/dev/stderr"; failed = 1; exit 4 }
    function norm(s) { s = tolower(s); gsub(/[ \t]+/, " ", s); sub(/^ /, "", s); sub(/ $/, "", s); sub(/ ?[?.!]+$/, "", s); return s }
    { sub(/\r$/, "") }
    /^#/ || /^[ \t]*$/ { next }
    {
      if (!match($0, /^- \[[ >x-]\] q[0-9]+ [A-Za-z0-9._-]+\/[A-Za-z0-9._-]+#[0-9]+ — /)) bad("no \"- [S] qN OWNER/REPO#N — \" at its start")
      s = substr($0, 4, 1); n = split(substr($0, 7), f, " — ")
      split(f[1], h, " "); qid = h[1]; ref = h[2]
      if (h[3] != "") bad("more than an id and an issue before the question")
      repo = ref; sub(/#.*/, "", repo); num = ref; sub(/.*#/, "", num)
      if (n < 5) bad("fewer than question, options, blocks and meanwhile")
      q = f[2]
      if (q == "") bad("no question")
      if (f[3] !~ /^options: /) bad("no \"options: \" field")
      if (f[4] !~ /^blocks: /) bad("no \"blocks: \" field")
      if (f[5] !~ /^meanwhile: ./) bad("no \"meanwhile: \" field")
      opts = substr(f[3], 10); k = split(opts, o, " \\| ")
      if (k < 2) bad("fewer than two options")
      for (i = 1; i <= k; i++) if (o[i] !~ /^[^:]+: ./) bad("an option is not \"NAME: COST\"")
      bl = substr(f[4], 9); k = split(bl, b, " "); rank = 0; delete seen
      for (i = 1; i <= k; i++) {
        if (b[i] !~ /^([A-Za-z0-9._-]+\/[A-Za-z0-9._-]+)?#[0-9]+$/) bad("a blocked issue is not #N or OWNER/REPO#N")
        if (!(b[i] in seen)) { seen[b[i]] = 1; rank++ }
      }
      if (rank == 0) bad("no blocked issue")
      asked = 0; closed = ""; status = ""
      for (i = 6; i <= n; i++) {
        if (f[i] ~ /^asked \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9], (r[0-9]+|here)\)$/ && !asked && closed == "") asked = 1
        else if (f[i] ~ /^answered \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)$/ && closed == "") closed = "answered"
        else if (f[i] ~ /^dropped \([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\): ./ && closed == "") closed = "dropped"
        else bad("an unknown or misplaced status field: " f[i])
        status = status (status == "" ? "" : " — ") f[i]
      }
      want = (closed == "answered") ? "x" : (closed == "dropped") ? "-" : asked ? ">" : " "
      if (s != want) bad("its mark [" s "] does not match its status")
      state = (s == " ") ? "pending" : (s == ">") ? "asked" : closed
      key = repo "\t" norm(q)
      if (qid in ids) bad("id " qid " is on line " ids[qid] " too")
      if (key in keys) bad("the same question is on line " keys[key] " too")
      ids[qid] = NR; keys[key] = NR
      print qid "\t" state "\t" repo "\t" num "\t" q "\t" opts "\t" bl "\t" substr(f[5], 12) "\t" status "\t" rank "\t" key
    }
    END { if (failed) exit 4 }' "$file"
}

# load: recs, the parsed queue (exit 4 on a malformed one).
load() { recs=$(parse) || exit 4; }

# store: recs back into the file, in queue order, through a temporary file and one rename.
store() {
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$recs" | awk -F'\t' 'NF {
      g = ($2 == "asked") ? 0 : ($2 == "pending") ? 1 : 2
      n = substr($1, 2) + 0
      printf "%d\t%06d\t%06d\t%s\n", g, (g == 1 ? 999999 - $10 : 0), n, $0
    }' | sort -t$'\t' -k1,1n -k2,2n -k3,3n | cut -f4- | awk -F'\t' '
    BEGIN { print "# Owner decisions nobody has asked yet, best first: decision-queue.sh (its header has the format)." }
    { m = ($2 == "pending") ? " " : ($2 == "asked") ? ">" : ($2 == "answered") ? "x" : "-"
      printf "- [%s] %s %s#%s — %s — options: %s — blocks: %s — meanwhile: %s%s\n", m, $1, $3, $4, $5, $6, $7, $8, ($9 == "" ? "" : " — " $9) }' \
    >"$file.tmp.$$"
  mv "$file.tmp.$$" "$file"
}

# in_decisions REPO Q: prints the line of REPO's decisions.md (<state root>/OWNER__REPO) that has
# the question Q, on any issue and in any state; returns 1 when none has it.
in_decisions() {
  local want l lq dfile
  want=$(same_question "$2")
  dfile="$(orch_state_root)/${1//\//__}/decisions.md"
  [[ -f "$dfile" ]] || return 1
  while IFS= read -r l || [[ -n "$l" ]]; do
    [[ "$l" == "- ["[\ x]"] "* ]] || continue
    lq=${l:6} lq=${lq%% — *} lq=${lq#\#* }
    if [[ "$(same_question "$lq")" == "$want" ]]; then printf '%s\n' "$l"; return 0; fi
  done <"$dfile"
  return 1
}

add() {
  local want r st rp q l opts="" o next
  load
  want=$(same_question "$question")
  while IFS=$'\t' read -r r st rp _ q _; do
    [[ -n "$r" ]] || continue
    if [[ "$rp" == "$repo" && "$(same_question "$q")" == "$want" ]]; then
      echo "already $st: $r $repo $q"
      return 0
    fi
  done <<<"$recs"
  if l=$(in_decisions "$repo" "$question"); then echo "already in decisions.md: $l"; return 0; fi
  for o in "${options[@]}"; do opts+="${opts:+ | }$o"; done
  next=$(printf '%s\n' "$recs" | awk -F'\t' 'NF { n = substr($1, 2) + 0; if (n > m) m = n } END { print "q" m + 1 }')
  recs+="${recs:+$'\n'}$next"$'\t'pending$'\t'"$repo"$'\t'"$issue"$'\t'"$question"$'\t'"$opts"$'\t'"$refs"$'\t'"${meanwhile:-what waits on it does not start}"$'\t\t'"$(wc -w <<<"$refs" | tr -d ' ')"$'\t'
  store
  echo "queued $next: $repo#$issue $question (blocks $refs)"
}

list() {
  load
  [[ -n "$recs" ]] || { echo "queue is empty"; return 0; }
  # The order a write gives, also for a file edited by hand.
  recs=$(printf '%s\n' "$recs" | awk -F'\t' 'NF {
      g = ($2 == "asked") ? 0 : ($2 == "pending") ? 1 : 2
      printf "%d\t%06d\t%06d\t%s\n", g, (g == 1 ? 999999 - $10 : 0), substr($1, 2) + 0, $0 }' |
    sort -t$'\t' -k1,1n -k2,2n -k3,3n | cut -f4-)
  printf '%s\n' "$recs" | awk -F'\t' '{ print $1 "\t" $2 "\t" $10 "\t" $3 "#" $4 "\t" $5 }'
}

waits() {
  local r st rp n q bl l b
  load
  while IFS=$'\t' read -r r st rp n q _ bl _; do
    case "$st" in pending | asked) ;; *) continue ;; esac
    if l=$(in_decisions "$rp" "$q") && [[ "$l" == "- [x] "* ]]; then continue; fi
    for b in $bl; do
      [[ "$b" != \#* ]] || b=$rp$b
      printf '%s\t%s#%s\t%s\n' "$b" "$rp" "$n" "$r"
    done
  done <<<"$recs"
}

# set_rec ID STATE STATUS: the record ID with that state and STATUS appended.
set_rec() {
  recs=$(printf '%s\n' "$recs" | I="$1" S="$2" A="$3" awk -F'\t' -v OFS='\t' 'NF {
    if ($1 == ENVIRON["I"]) { $2 = ENVIRON["S"]; $9 = $9 ($9 == "" ? "" : " — ") ENVIRON["A"] } print }')
}

ask() {
  local top r st rp n q opts bl mw out rc=0 rid o l qfile hint="; with no decision session, ask here: --here"
  load
  r=$(printf '%s\n' "$recs" | awk -F'\t' '$2 == "asked" { print $1 "\t" $3 "#" $4 "\t" $5; exit }')
  [[ -z "$r" ]] || refuse "one at a time: ${r//$'\t'/ } is asked and not answered yet (decision-queue.sh mark --id ${r%%$'\t'*} --answered once it is recorded)"
  top=$(printf '%s\n' "$recs" | awk -F'\t' 'NF && $2 == "pending" { printf "%06d\t%06d\t%s\n", 999999 - $10, substr($1, 2) + 0, $0 }' | sort -t$'\t' -k1,1n -k2,2n | awk 'NR == 1' | cut -f3-)
  [[ -n "$top" ]] || { echo "nothing to ask"; return 0; }
  IFS=$'\t' read -r r st rp n q opts bl mw _ <<<"$top"
  # Asked since it was queued, another way (the audit's decisions, decision.sh send or default):
  # the owner is not asked again, on this issue or another.
  if l=$(in_decisions "$rp" "$q"); then
    refuse "$r is not asked: decisions.md has its question already: $l"$'\n'"If it is the same decision: decision-queue.sh mark --id $r --dropped --why \"asked in decisions.md\""
  fi
  [[ -n "$date" ]] || date=$(today)
  local args=(send --repo "$rp" --issue "$n" --question "$q" --blocks "$bl" --meanwhile "$mw")
  while IFS= read -r o; do args+=(--option "$o"); done < <(printf '%s\n' "$opts" | awk '{ n = split($0, a, / \| /); for (i = 1; i <= n; i++) print a[i] }')
  if [[ "$ask_here" == yes ]]; then args+=(--here) hint=""; fi
  out=$(exec 8>&-; ORCHESTRATE_LEDGER_LOCK_PID=${slot_me:-} orch_run decision.sh "${args[@]}" 2>&1) || rc=$?
  rid=${out%%$'\n'*} rid=${rid%% *}
  if [[ "$ask_here" == yes && "$rc" -eq 0 ]]; then
    rid=here
  elif ((rc != 0)) || [[ ! "$rid" =~ ^r[0-9]+$ ]]; then
    printf '%s\n' "$out" >&2
    case "$rc" in 11 | 12) hint="" ;; esac # erk stopped it (#759), and stops --here too
    echo "decision-queue.sh: $r not marked: decision.sh send did not send it (exit $rc)$hint" >&2
    exit $((rc == 0 ? 5 : rc))
  fi
  set_rec "$r" asked "asked ($date, $rid)"
  store
  if [[ "$rid" == here ]]; then
    qfile=$(cd "$dir" && pwd)/${file##*/}
    printf '%s asked here; ask the owner this, then record their words with:\n' "$r"
    printf '%q ' decision.sh record --repo "$rp" --issue "$n" --question "$q" --queue "$qfile" --text
    printf '"<the owner'"'"'s words>"\n'
    echo 'When the answer holds the work back ("not yet"), add --keep-blocked.'
    printf '%s\n' "${out#*$'\n'}"
    return 0
  fi
  echo "$r asked as $rid"
  printf '%s\n' "$out"
}

mark() {
  local st status
  load
  st=$(printf '%s\n' "$recs" | awk -F'\t' -v i="$id" '$1 == i { print $2 }')
  [[ -n "$st" ]] || refuse "no decision $id in $file"
  case "$st" in answered | dropped) refuse "$id is $st already" ;; esac
  [[ -n "$date" ]] || date=$(today)
  status="answered ($date)"
  [[ "$how" == answered ]] || status="dropped ($date): $why"
  set_rec "$id" "$how" "$status"
  store
  echo "$id $how"
}

dir=$(dirname "$file")
case "$cmd" in
  add) ledger_locked "$dir" add ;;
  list) list ;;
  waits) waits ;;
  ask) ledger_locked "$dir" ask ;;
  mark) ledger_locked "$dir" mark ;;
esac
