# Shared by travel-cycle.bats and its parts travel-cycle-2.bats to travel-cycle-3.bats: the suite was split so
# CI can deal its tests to several shards (#112); each part loads this and keeps its own tests.
# travel-cycle.sh (traveling-mode.md, "Hourly cycle"): one orchestrator pass. The store is real git
# (a local bare repository); the sibling scripts the pass composes are stubs in
# ORCHESTRATE_SCRIPTS_DIR (orch_run), answering from fixture files; gh (the writes) is a stub that
# logs. Run: bats travel-cycle.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR FX="$T/fx" S="$T/stubs"
  mkdir -p "$FX" "$S" "$T/bin"
  git init -q --bare -b main "$T/store.git"
  git clone -q "$T/store.git" "$T/store" 2>/dev/null
  git -C "$T/store" commit -q --allow-empty -m init && git -C "$T/store" push -q origin HEAD:main
  "$SCRIPTS/travel-store.sh" set-mode traveling --store "$T/store" --repo o/r >/dev/null
  export FX ORCHESTRATE_SCRIPTS_DIR="$S" PATH="$T/bin:$PATH" ORCHESTRATE_NOW=1795200000 ORCHESTRATE_AUTHOR=me
  H40=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa B40=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb C40=cccccccccccccccccccccccccccccccccccccccc
  stub() { printf '#!/usr/bin/env bash\necho "%s $*" >>"$FX/calls"\n%s\n' "$1" "$2" >"$S/$1"; chmod +x "$S/$1"; }
  stub main-health.sh 'cat "$FX/health" 2>/dev/null || true; exit "$(cat "$FX/main-rc" 2>/dev/null || echo 0)"'
  stub schedule-health.sh 'echo "schedules green checked=1"'
  stub pr-ready.sh 'cat "$FX/rows" 2>/dev/null || true'
  stub hold.sh 'case "$1" in list) cat "$FX/holds" 2>/dev/null || true ;; *) cat "$FX/held" 2>/dev/null || true ;; esac'
  stub open-blockers.sh 'n=${@: -1}; [ ! -f "$FX/blocked-$n" ] || { echo "$n BLOCKED by #1"; exit 3; }; echo "$n clear"'
  stub app-broker.sh 'echo dispatched'
  # review-ledger: latest from $FX/ledger-<pr> (a ledger row), inflight from $FX/inflight-<pr>.
  stub review-ledger.sh 'op=$1; shift; pr=""; while (($#)); do [ "$1" = --pr ] && pr=$2; shift; done
case "$op" in latest) cat "$FX/ledger-$pr" 2>/dev/null || exit 3 ;; inflight) cat "$FX/inflight-$pr" 2>/dev/null || true ;; *) ;; esac'
  # gh-issues: issues filtered by --label, as GitHub does; open PRs with the real judgement of whose
  # stop work (orch_pr_counts). A fixture PR is by the owner from this repository unless by() says else.
  export LIB="$SCRIPTS/_lib.sh"
  stub gh-issues.sh 'l=""; a=("$@"); for ((i = 0; i < ${#a[@]}; i++)); do [ "${a[i]}" != --label ] || l=${a[i+1]}; done
case "$1" in prs-open) ( source "$LIB"; orch_pr_counts o/r <"$FX/prs.json" ) ;; issues) { cat "$FX/issues.json" 2>/dev/null || echo "[]"; } |
  jq -c --arg l "$l" "map(select(\$l == \"\" or any(.labels[]?; .name == \$l)) | if has(\"author\") then . else .author = {login: \"o\"} end)" ;; esac'
  # An issue is by the owner unless its fixture says else; $FX/trusted is .github/trusted-authors.
  # gh-read: statuses at a head from $FX/statuses-<sha>.json, a PR from $FX/pull-<n>.json.
  stub gh-read.sh 'r=${@: -1}; case "$r" in */contents/.github/trusted-authors) [ ! -f "$FX/no-trusted" ] || exit 5; [ -f "$FX/trusted" ] || exit 3
    jq -Rs "{content: @base64}" "$FX/trusted" ;;
  *"/statuses"*) s=${r#*commits/}; s=${s%%/*}; cat "$FX/statuses-$s.json" 2>/dev/null || echo "[]" ;;
  *"/pulls/"*) cat "$FX/pull-${r##*/}.json" 2>/dev/null || echo "{}" ;;
  *"/pulls?state=closed&head=o:work/"*) h=${r#*head=o:work/}; cat "$FX/closed-${h%%-auto*}.json" 2>/dev/null || echo "[]" ;;
  *"/issues/"*"/comments?"*) i=${r#*issues/}; i=${i%%/*}; [ ! -f "$FX/no-comments-$i" ] || exit 5; cat "$FX/comments-$i.json" 2>/dev/null || echo "[]" ;;
  *"/events"*) i=${r#*issues/}; cat "$FX/events-${i%%/*}.json" 2>/dev/null || echo "[]" ;; *) echo "[]" ;; esac'
  # gh: logs every call; creating an issue answers its number (--jq .number).
  printf '#!/usr/bin/env bash\necho "gh $*" >>"$FX/calls"\ncase "$*" in *"repos/o/r/issues -f title="*) echo 77 ;; esac\n' >"$T/bin/gh"; chmod +x "$T/bin/gh"
  echo '[]' >"$FX/prs.json"
}
cyc() { "$SCRIPTS/travel-cycle.sh" run --repo o/r --store "$T/store" --holder cloud-run:1 "$@"; }
app_status() { # SHA STATE [CREATOR]
  jq -n --arg s "$2" --arg c "${3:-waaagh-bot[bot]}" '[{context: "orchestrate/review", state: $s, creator: {login: $c}, updated_at: "2026-11-21T01:00:00Z"}]' >"$FX/statuses-$1.json"
}
pr() { # N [LABEL] [BRANCH] [BODY]
  jq -c --argjson n "$1" --arg l "${2:-}" --arg b "${3:-work/$1-x}" --arg body "${4:-}" \
    '. + [{number: $n, headRefName: $b, labels: (if $l == "" then [] else [{name: $l}] end), updatedAt: "2026-11-21T00:00:00Z", body: $body, closingIssuesReferences: [], isDraft: false}]' \
    "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
}
by() { # N LOGIN ASSOCIATION [fork]: PR N is by LOGIN, from a fork or a branch of this repository
  jq -c --argjson n "$1" --arg l "$2" --arg a "$3" --arg f "${4:-}" \
    'map(if .number == $n then . + {author: {login: $l}, authorAssociation: $a, isCrossRepository: ($f == "fork")} else . end)' "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
}
calls() { [ -f "$FX/calls" ] || { echo 0; return; }; grep -cF -- "$1" "$FX/calls" || true; }

ready_issues() { # FIRST LAST: cloud-ready issues FIRST..LAST, appended to the issue list
  [ -f "$FX/issues.json" ] || echo '[]' >"$FX/issues.json"
  jq --argjson a "$1" --argjson b "$2" '. + [range($a; $b + 1) | {number: ., labels: [{name: "cloud-ready"}]}]' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
}
unrouted() { # N [LABEL]...: an open issue with these labels and no route
  local n=$1; shift
  [ -f "$FX/issues.json" ] || echo '[]' >"$FX/issues.json"
  jq --argjson n "$n" '. + [{number: $n, author: {login: "me"}, assignees: [], labels: ($ARGS.positional | map({name: .}))}]' --args "$@" <"$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
}

# forget_starts: drop the journaled labels, so a fixture passed again and again never meets the cap on starts.
forget_starts() {
  local j="$T/store/o__r/journal.tsv"
  awk -F'\t' '$3 != "label"' "$j" >"$FX/j" && cp "$FX/j" "$j"
  git -C "$T/store" commit -qam "forget starts" && git -C "$T/store" push -q origin HEAD:main
}

set_issue() { jq "(.[] | select(.number == $1)) |= ($2)" "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"; }
