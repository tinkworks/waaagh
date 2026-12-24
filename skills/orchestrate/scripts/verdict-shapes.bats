#!/usr/bin/env bats
# issue-candidates.sh sweep recognises every markdown shape of a device verdict line (#282).
# Run: bats verdict-shapes.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export ORCHESTRATE_NOW=1790510400   # 2026-09-27T12:00:00Z
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
label=""; prev=""
for a in "$@"; do [ "$prev" = --label ] && label=$a; prev=$a; done
case "$1 $2" in
  "issue list")
    if [ -n "$label" ]; then jq --arg l "$label" '[.[] | select(any(.labels[]; .name == $l))]' "$FX/issues.json"
    else jq '[.[] | {number, labels}]' "$FX/issues.json"; fi ;;
  "pr list") cat "$FX/prs.json" ;;
  "api repos/o/r/issues/1/comments?per_page=100") cat "$FX/page-1" ;;
  "api repos/o/r/issues/1/comments?per_page=100&page=2") cat "$FX/page-2" ;;
  *) echo "HTTP 404: Not Found: $*" >&2; exit 1 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  printf '[{"number":90,"title":"Fix","mergedAt":"2026-09-26T00:00:00Z","body":"","closingIssuesReferences":[{"number":1}]}]' >"$FX/prs.json"
  git init -q "$BATS_TEST_TMPDIR/repo"
}

# bucket_for BODY [ASSOCIATION]: the sweep bucket of a fixed issue whose only comment is BODY
bucket_for() {
  jq -n --arg b "$1" --arg a "${2:-MEMBER}" '[{number: 1, title: "t", labels: [{name: "needs-local:android-emulator"}],
    comments: [{body: $b, authorAssociation: $a, createdAt: "2026-09-27T10:00:00Z"}]}]' >"$FX/issues.json"
  run "$SCRIPTS/issue-candidates.sh" sweep --repo o/r --checkout "$BATS_TEST_TMPDIR/repo"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | awk -F'\t' '$2 == 1 {print $1}'
}

@test "PASS verdicts in plain and bold/italic shapes all close the issue" {
  [ "$(bucket_for 'Device verification: PASS on android')" = A ]
  [ "$(bucket_for '**Device verification:** PASS on android')" = A ]
  [ "$(bucket_for '**Device verification: PASS** on android')" = A ]
  [ "$(bucket_for '_Device verification_: pass on android')" = A ]
  [ "$(bucket_for '> **Device evidence:**   PASS on android')" = A ]
}

@test "a verdict or a loose device note by anyone but an OWNER or MEMBER is no evidence" {
  for who in NONE CONTRIBUTOR COLLABORATOR; do
    [ "$(bucket_for 'Device verification: PASS on android' "$who")" = B ]
    [ "$(bucket_for 'Device verification: FAIL on android' "$who")" = B ]
    [ "$(bucket_for 'Verified on the Pixel emulator' "$who")" = B ]
  done
  [ "$(bucket_for 'Verified on the Pixel emulator')" = D ]
}

@test "a verdict after the first 100 comments counts, and comments not all read are never bucket A" {
  jq -n '[{author_association: "MEMBER", body: "Device verification: PASS on android", created_at: "2026-09-27T10:00:00Z", user: {login: "o"}},
    (range(99) | {author_association: "NONE", body: "hi", created_at: "2026-09-27T10:30:00Z", user: {login: "s"}})]' >"$FX/page-1"
  jq '[{number: 1, title: "t", labels: [{name: "needs-local:android-emulator"}],
    comments: map({body, createdAt: .created_at, authorAssociation: .author_association, author: .user})}]' "$FX/page-1" >"$FX/issues.json"
  sweep() { run "$SCRIPTS/issue-candidates.sh" sweep --repo o/r --checkout "$BATS_TEST_TMPDIR/repo"; }
  sweep   # page 2 can't be read
  [[ "$output" == *"#1: its comments could not all be read"* ]]
  [[ "$output" == *$'D\t1\t'*"PASS, but the comments could not all be read: confirm"* ]]
  echo '[]' >"$FX/page-2"; sweep
  [[ "$output" == *$'A\t1\t'* ]]
  echo '[{"author_association":"MEMBER","body":"Device verification: FAIL on android","created_at":"2026-09-27T11:00:00Z","user":{"login":"o"}}]' >"$FX/page-2"; sweep
  [[ "$output" == *$'C\t1\t'* ]]
  # A later FAIL by an author who may be a member: not counted, named, and not bucket A.
  jq '.[0].author_association = "CONTRIBUTOR"' "$FX/page-2" >"$FX/p" && mv "$FX/p" "$FX/page-2"; sweep
  [[ "$output" == *$'D\t1\t'*"a later FAIL by an author who may be a member: confirm"* ]]
  [[ "$output" == *"ignored on #1: 1 device verdict(s) whose author is not an OWNER or MEMBER: o (CONTRIBUTOR)"* ]]
}

@test "FAIL verdicts in plain and bold/italic shapes all keep the issue open" {
  [ "$(bucket_for 'Device verification: FAIL on android')" = C ]
  [ "$(bucket_for '**Device verification:** FAIL on android')" = C ]
  [ "$(bucket_for '**Device verification: FAIL** on android')" = C ]
  [ "$(bucket_for '_Device verification_: fail on android')" = C ]
}
