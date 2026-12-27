#!/usr/bin/env bash
# The line that names the owner decision a piece of work follows from (#849). This is the one place
# that says what it looks like. Source, do not execute (after _lib.sh); decision-line.sh is the command.
#
#   Decision: <id>
#
# It stands alone: "Decision: " starts the line, one id ends it (spaces, tabs or a CR may follow), and
# nothing else is on it. Several decisions are several lines. An <id> is one of
#   rN             the id decision.sh gave the question (send), in the state of the repository the line is in
#   #N             the issue the decision is recorded on, in the repository the line is in
#   OWNER/REPO#N   the same, in another repository
# with N from 1 and no leading zero. rN means nothing in another repository, so there the reference is
# used. The line holds an id only: never the owner's words, a session's name, or anything else.
# A line inside a fenced code block or an HTML comment (one that starts its line) is an example, and a quoted or indented one
# somebody else's: none of them counts.
# It goes in the body of a pull request that implements the decision, in the comment that records the
# decision, and in a comment on each issue that waited for it. Anyone can write the same words, so in a
# comment it counts only when its author does (ORCH_BY_OWNER_JQ: by_owner).

# body_lines: a text -> its lines that count, without trailing blanks: none of a fenced code block or an
# HTML comment. The one reader of such lines: _fix_line.sh uses it too.
# shellcheck disable=SC2034  # read by the scripts that source this file
ORCH_BODY_LINES_JQ='def body_lines: foreach ((. // "") | split("\n")[] | sub("[ \t\r]+$"; "")) as $l ({fence: "", html: false, line: null};
      .line = null
      | if .fence != "" then
        .fence as $f | (if ($l | test("^ {0,3}(`{3,}|~{3,})$")) and ($l | ltrimstr(" ") | ltrimstr(" ") | ltrimstr(" ") | startswith($f)) then .fence = "" else . end)
      elif .html then .html = ($l | contains("-->") | not)
      elif $l | test("^ {0,3}(`{3,}[^`]*|~{3,}.*)$") then .fence = ($l | capture("^ *(?<f>`+|~+)").f)
      elif $l | test("^ {0,3}<!--") then .html = ($l | contains("-->") | not)
      else .line = $l end;
      .line // empty);'

# decision_ids: a text -> its ids, each once, in order.
# shellcheck disable=SC2034  # read by the scripts that source this file
ORCH_DECISION_JQ=$ORCH_BODY_LINES_JQ'def decision_id: test("^(r[1-9][0-9]*|([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+)?#[1-9][0-9]*)$");
  def decision_ids: reduce (body_lines | select(startswith("Decision: ")) | .[10:] | select(decision_id)) as $i
    ([]; if index([$i]) then . else . + [$i] end);'

# decision_id_ok ID: ID has one of the forms above.
decision_id_ok() { [[ "$1" != *$'\n'* && "$1" =~ ^(r[1-9][0-9]*|([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+)?#[1-9][0-9]*)$ ]]; }

# decision_lines ID...: one line per id. Exit 2 for something that is no id: it is never written.
decision_lines() {
  local i
  for i in "$@"; do
    decision_id_ok "$i" || { echo "${0##*/}: not a decision id (rN, #N or OWNER/REPO#N): $i" >&2; return 2; }
  done
  printf 'Decision: %s\n' "$@"
}
