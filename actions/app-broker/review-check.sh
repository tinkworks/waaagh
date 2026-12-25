#!/usr/bin/env bash
# The proof behind op=status of the app-broker action (tinkworks/waaagh#675): the broker posts
# `orchestrate/review` only when a review of that very commit is on the pull request. The proof is a
# comment on PR with a line of its own, written by worker-review with its findings:
#   <!-- waaagh:review <head SHA, 40 hex characters> <ship|fix-first|rethink> -->
#   1. Its author is one of ALLOWED, the logins that may call the broker: anyone can comment on a
#      public repository, so nobody else's counts.
#   2. Its SHA is SHA, whole. A review of an earlier head proves nothing about this one.
#   3. The newest such line decides, and STATE must say the same: success needs ship, failure needs
#      fix-first or rethink. pending and error are no verdict, and need only a review to be there.
# Comments that cannot all be read are a refusal.
# Not covered: a session with the same login as the reviewer can write the line itself. Only a
# separate reviewer account would stop that (option (a) of #675).
# Environment: GH_TOKEN (read), GH_REPO, PR, SHA, STATE, ALLOWED (comma-separated logins).
# Exit: 0 proven, 1 refused.
set -euo pipefail

comments=$(gh api --paginate "repos/$GH_REPO/issues/$PR/comments?per_page=100") ||
  { echo "::error::cannot read the comments of PR $PR: no proof of a review, nothing done"; exit 1; }
verdict=$(jq -rs --arg sha "$SHA" --arg allowed "$ALLOWED" '
  ($allowed | ascii_downcase | split(",")) as $who
  | [.[][] | select((.user.login // "" | ascii_downcase) as $l | $l != "" and any($who[]; . == $l))
     | .created_at as $at | .id as $id | (.body // "") | split("\n")[]
     | capture("^<!-- waaagh:review (?<sha>[0-9a-f]{40}) (?<verdict>ship|fix-first|rethink) -->[ \t\r]*$")
     | select(.sha == $sha) | {at: $at, id: $id, verdict}]
  | sort_by(.at, .id) | last | .verdict // ""' <<<"$comments") ||
  { echo "::error::cannot parse the comments of PR $PR: no proof of a review, nothing done"; exit 1; }
[[ -n "$verdict" ]] ||
  { echo "::error::no review of $SHA on PR $PR: orchestrate/review needs a comment by a broker caller ($ALLOWED) with the line <!-- waaagh:review $SHA VERDICT --> (VERDICT: ship, fix-first or rethink). Nothing done"; exit 1; }
case "$STATE $verdict" in
  "success ship" | "failure fix-first" | "failure rethink" | "pending "* | "error "*) ;;
  *) echo "::error::the newest review of $SHA on PR $PR says $verdict, not state $STATE: nothing done"; exit 1 ;;
esac
echo "review of $SHA on PR $PR: $verdict"
