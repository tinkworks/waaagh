# Shared by merge-sensitive.bats and its parts merge-sensitive-2.bats: the suite was split so
# CI can deal its tests to several shards (#112); each part loads this and keeps its own tests.
# Self-test for merge-sensitive.sh and its use by pr-merge.sh and merge-queue.sh: stubbed gh, real
# git for the merge-result check.
# Run: bats scripts/merge-sensitive.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_AUTHOR=me ORCHESTRATE_NOW=1790510400 ORCHESTRATE_READ_SLEEP=0
  unset ORCHESTRATE_MERGE_SENSITIVE ORCHESTRATE_DIRECT_MERGE ORCHESTRATE_SENSITIVE_LOCK_TTL
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  STATE="$ORCHESTRATE_STATE_DIR/o__r"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  HEAD=abcdef1234567890abcdef1234567890abcdef12
  echo "$HEAD" >"$FX/head"
  echo 0 >"$FX/behind"
  printf 'src/app.ts\n' >"$FX/files"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
all="$*"
echo "$all" >>"$FX/calls"
case "$all" in
  # Version constants (#449): each PR's added lines from $FX/added-N, the open PRs ($FX/open.json
  # through the call's own --jq), the file on main and at the head.
  "api --paginate repos/o/r/pulls/"*"/files"*".patch"*) n=${3#repos/o/r/pulls/}; n=${n%%/*}
    [ ! -f "$FX/patch-fail-$n" ] || { echo "HTTP 502" >&2; exit 1; }; cat "$FX/added-$n" 2>/dev/null ;;
  "pr list"*) q=""; while (($#)); do [ "$1" != --jq ] || q=$2; shift; done; jq -r "$q" "$FX/open.json" ;;
  "api repos/o/r/contents/src/cache.ts?ref=main "*) cat "$FX/main-file" ;;
  "api repos/o/r/contents/src/cache.ts?ref="*) r=${2#*ref=} # $FX/file-<ref> (default: head-file)
    [ ! -f "$FX/file-fail-$r" ] || { echo "HTTP 502" >&2; exit 1; }; cat "$FX/file-$r" 2>/dev/null || cat "$FX/head-file" ;;
  # The PR's commits, "SHA PARENT..." rows from $FX/commits (#554; default: none).
  "api --paginate repos/o/r/pulls/5/commits"*) [ ! -f "$FX/commits-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/commits" 2>/dev/null || true ;;
  # The rivals' states (#555): the call's own --jq over $FX/graphql.json.
  "api graphql"*) [ ! -f "$FX/graphql-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    q=""; while (($#)); do [ "$1" != --jq ] || q=$2; shift; done; jq -r "$q" "$FX/graphql.json" ;;
  "api --paginate repos/o/r/pulls/5/files"*) [ ! -f "$FX/files-fail" ] || { echo "HTTP 404" >&2; exit 1; }; cat "$FX/files" ;;
  "api repos/o/r/pulls/5 "*) [ ! -f "$FX/base-fail" ] || { echo "HTTP 502" >&2; exit 1; }; echo main ;;
  # All of a 250+ commit PR's commits from its head (#575): "SHA PARENT..." rows.
  "api --paginate repos/o/r/compare/main..."*) [ ! -f "$FX/compare-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/compare-commits" 2>/dev/null || true ;;
  "api repos/o/r/compare/main..."*) cat "$FX/behind" ;;
  "api repos/o/r/compare/"*"...main "*) [ ! -f "$FX/drift-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/drift" 2>/dev/null || cat "$FX/files" ;; # the base's drift (default: the PR's files)
  "pr view"*) if [ -f "$FX/merged" ]; then echo '{"state":"MERGED","mergeCommit":{"oid":"feedface"}}';
    else jq -n --arg h "$(cat "$FX/head")" '{state: "OPEN", isDraft: false, isCrossRepository: false,
      headRefOid: $h, author: {login: "me"}, mergeable: "MERGEABLE", autoMergeRequest: null}'; fi ;;
  "pr merge"*) echo MERGED >"$FX/merged" ;;
  *) echo "unexpected gh call: $all" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

ms() { "$SCRIPTS/merge-sensitive.sh" "$1" --repo o/r --pr 5 "${@:2}"; }
# pr-merge.sh in direct mode with evidence: only the identity, head and sensitive-path gates run.
merge() { ORCHESTRATE_DIRECT_MERGE=1 "$SCRIPTS/pr-merge.sh" --repo o/r --pr 5 --head "${HEAD:0:9}" --evidence test "$@"; }

# version_constants: CACHE_SCHEMA_VERSION in src/cache.ts is configured; main has 7, PR 5 sets 8.
version_constants() {
  mkdir -p "$STATE"
  printf '# schema versions\n\nsrc/cache.ts export const CACHE_SCHEMA_VERSION = ([0-9]+);\n' >"$STATE/version-constants"
  printf 'src/cache.ts\n' >"$FX/files"
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/main-file"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-5"
  echo '[{"number":5,"isDraft":false,"files":[{"path":"src/cache.ts"}]}]' >"$FX/open.json"
}
# open_pr N DRAFT FILE...: one open PR row for $FX/open.json.
open_pr() { jq -nc --argjson n "$1" --argjson d "$2" '{number: $n, isDraft: $d, files: [$ARGS.positional[] | {path: .}]}' --args "${@:3}"; }

# hidden_chain OWN: PR 5's head ($HEAD) merges main (parent B) into its own commit C1, cut from
# main at F. cache.ts is 7 at F, OWN at C1 (7: C1 never set it) and 8 at the head and on main;
# the PR's files and patch no longer show it (#554).
hidden_chain() {
  version_constants
  F=f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0 C1=c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1 B=b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0
  printf '%s %s %s\n%s %s\n' "$HEAD" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/file-$F"
  printf 'export const CACHE_SCHEMA_VERSION = %s;\n' "$1" >"$FX/file-$C1"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/main-file"
  printf 'src/app.ts\n' >"$FX/files"
  printf 'src/app.ts\tconst x = 1;\n' >"$FX/added-5"
}

# two_merges OWN2: PR 5's head ($HEAD) merges main (B2) into its own C2, whose parent M1 merges
# main (B) into its own C1, cut from main at F. cache.ts is 7 at F, 8 at C1 and M1, OWN2 at C2,
# and 8 at the head and on main (#554).
two_merges() {
  hidden_chain 8
  C2=c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2 M1=e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1 B2=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
  printf '%s %s %s\n%s %s\n%s %s %s\n%s %s\n' "$HEAD" "$C2" "$B2" "$C2" "$M1" "$M1" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/file-$M1"
  printf 'export const CACHE_SCHEMA_VERSION = %s;\n' "$1" >"$FX/file-$C2"
}

# at REF N: cache.ts holds N at REF.
at() { printf 'export const CACHE_SCHEMA_VERSION = %s;\n' "$2" >"$FX/file-$1"; }

# A local origin where main and the PR branch each add a key to the same catalog, in different
# places: git merges them cleanly; the check command decides.
catalog_repos() {
  git init -q --bare -b main "$BATS_TEST_TMPDIR/origin.git"
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/seed" 2>/dev/null
  printf '[versions]\na = "1"\nb = "1"\nc = "1"\nd = "1"\n' >"$BATS_TEST_TMPDIR/seed/libs.toml"
  git -C "$BATS_TEST_TMPDIR/seed" add libs.toml
  git -C "$BATS_TEST_TMPDIR/seed" commit -qm init
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/seed" switch -q -c pr
  sed -i.bak 's/^a = "1"/a = "1"\nx = "2"/' "$BATS_TEST_TMPDIR/seed/libs.toml"
  git -C "$BATS_TEST_TMPDIR/seed" commit -qam "pr adds x"
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin pr
  git -C "$BATS_TEST_TMPDIR/seed" rev-parse HEAD >"$FX/head"
  git -C "$BATS_TEST_TMPDIR/seed" switch -q main
  sed -i.bak "s/^d = \"1\"/d = \"1\"\n${1:-y} = \"3\"/" "$BATS_TEST_TMPDIR/seed/libs.toml"
  git -C "$BATS_TEST_TMPDIR/seed" commit -qam "main adds a key"
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin main
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/checkout" 2>/dev/null
  HEAD=$(cat "$FX/head")
  echo 1 >"$FX/behind"
  printf 'libs.toml\n' >"$FX/files"
  export ORCHESTRATE_MERGE_SENSITIVE="libs.toml"
}
# Fails when a key is declared twice, as Gradle does for a duplicate TOML key.
DUPCHECK='! sed -n "s/ =.*//p" libs.toml | sort | uniq -d | grep .'

# const_repos: a local origin whose main has c.txt `V=7`, and clones a and b, each on its own
# branch bumping V to 8 (and adding a file of its own). CACHE-style constant V is configured.
const_repos() {
  git init -q --bare -b main "$BATS_TEST_TMPDIR/origin.git"
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/seed" 2>/dev/null
  printf 'x\nV=7\n' >"$BATS_TEST_TMPDIR/seed/c.txt"
  git -C "$BATS_TEST_TMPDIR/seed" add c.txt
  git -C "$BATS_TEST_TMPDIR/seed" commit -qm init
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin HEAD:main
  for b in a b; do
    git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/$b" 2>/dev/null
    git -C "$BATS_TEST_TMPDIR/$b" switch -q -c "$b"
    printf 'x\nV=8\n' >"$BATS_TEST_TMPDIR/$b/c.txt"
    echo "$b" >"$BATS_TEST_TMPDIR/$b/$b.txt"
    git -C "$BATS_TEST_TMPDIR/$b" add -A
    git -C "$BATS_TEST_TMPDIR/$b" commit -qm "$b bumps V"
  done
  mkdir -p "$STATE"
  echo 'c.txt ^V=([0-9]+)$' >"$STATE/version-constants"
  echo '[]' >"$FX/open.json"
}
msc() { "$SCRIPTS/merge-sensitive.sh" constants --repo o/r --base main "$@"; }

# queue_stubs: the real merge-queue.sh in direct mode with a pr-merge.sh stub that answers with
# $FX/pm-rc-<pr> (default 0) after printing $FX/pm-out, and on 0 moves main to the merged head, as
# GitHub would; PR 4 is branch a, PR 5 branch b.
queue_stubs() {
  S="$BATS_TEST_TMPDIR/s"; mkdir -p "$S"
  export ORCHESTRATE_SCRIPTS_DIR="$S" ORCHESTRATE_DIRECT_MERGE=1
  cat >"$S/pr-merge.sh" <<'PM'
#!/usr/bin/env bash
echo "$*" >>"$FX/pm-calls"
[ ! -f "$FX/pm-out" ] || cat "$FX/pm-out"
rc=$(cat "$FX/pm-rc-$4" 2>/dev/null || echo 0)
[ "$rc" != 0 ] || git -C "$BATS_TEST_TMPDIR/origin.git" update-ref refs/heads/main "$6"
exit "$rc"
PM
  chmod +x "$S/pr-merge.sh"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
case "$*" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  "pr list"*"--head a "*) jq -n --arg h "$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/a)" '[{number: 4, headRefOid: $h}]' ;;
  "pr list"*"--head b "*) jq -n --arg h "$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/b)" '[{number: 5, headRefOid: $h}]' ;;
  "pr list"*"--base main"*) [ ! -f "$FX/rivals-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/open-rows" 2>/dev/null || true ;; # the open PRs' "N<TAB>FILE<TAB>BRANCH" rows (default: none)
  "api --paginate repos/o/r/pulls/"*"/files"*".patch"*) n=${3#repos/o/r/pulls/}; printf 'c.txt\tV=8\n' ;;
  "pr view"*) echo '{"state":"OPEN"}' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  echo body >"$BATS_TEST_TMPDIR/body.md"
  for b in a b; do
    "$SCRIPTS/merge-queue.sh" add --repo o/r --id "q$b" --worktree "$BATS_TEST_TMPDIR/$b" --branch "$b" \
      --title t --body-file "$BATS_TEST_TMPDIR/body.md" >/dev/null
  done
}
