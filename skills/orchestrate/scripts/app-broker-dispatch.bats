#!/usr/bin/env bats
# The dispatch rules of the app-broker action (#673): actions/app-broker/dispatch-check.sh against a
# fake gh that serves a repository's contents at two commits. Run: bats app-broker-dispatch.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  CHECK="$(cd "$SCRIPTS/../../.." && pwd)/actions/app-broker/dispatch-check.sh"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX/bin" "$FX/tree/$MAIN_SHA" "$FX/tree/$HEAD_SHA"
  export FX PATH="$FX/bin:$PATH"
  cat >"$FX/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh api PATH [--paginate] [--jq FILTER]: contents at a commit come from $FX/tree/<sha>/<path>.
printf '%s\n' "$*" >>"$FX/calls"
args=(); filter=""
while (($#)); do case "$1" in --jq) filter=$2; shift 2 ;; --paginate) shift ;; api) shift ;; *) args+=("$1"); shift ;; esac; done
p=${args[0]}
blob() { { printf 'blob %s\0' "$(wc -c <"$1")"; cat "$1"; } | sha1sum | cut -c1-40; }
case "$p" in
  repos/o/r/branches/*)
    b=${p#repos/o/r/branches/}
    sha=$(awk -v b="$b" '$1 == b { print $2 }' "$FX/heads")
    [[ -n "$sha" ]] || { echo "HTTP 404" >&2; exit 1; }
    echo "{\"commit\":{\"sha\":\"$sha\"}}" | jq -r "$filter" ;;
  repos/o/r/contents/*)
    q=${p#repos/o/r/contents/}; path=${q%%\?ref=*}; sha=${q##*\?ref=}
    f="$FX/tree/$sha/$path"
    [[ ! -e "$FX/contents-fail" ]] || { echo "HTTP 502" >&2; exit 1; }
    if [[ -f "$f" ]]; then
      jq -n --arg s "$(blob "$f")" --arg c "$(base64 <"$f")" '{sha: $s, content: $c}' | jq -r "$filter"
    elif [[ -d "$f" ]]; then
      for e in "$f"/*; do jq -n --arg p "$path/$(basename "$e")" --arg s "$(blob "$e")" '{path: $p, sha: $s}'; done | jq -s . | jq -r "$filter"
    else echo "HTTP 404" >&2; exit 1; fi ;;
  repos/o/r/actions/workflows/[0-9]*) jq -e --arg id "${p##*/}" '.workflows[] | select((.id | tostring) == $id)' "$FX/workflows.json" | jq -r "$filter" ;;
  "repos/o/r/actions/workflows?per_page=100") cat "$FX/workflows.json" ;;
  *) echo "unexpected gh call: $p" >&2; exit 9 ;;
esac
STUB
  chmod +x "$FX/bin/gh"
  printf 'main %s\nwork/7-auto %s\n' "$MAIN_SHA" "$HEAD_SHA" >"$FX/heads"
  echo '{"workflows":[{"id":4242,"name":"Post merge","path":".github/workflows/post-merge.yml"},{"id":9,"name":"Other","path":".github/workflows/other.yml"}]}' >"$FX/workflows.json"
  for t in "$MAIN_SHA" "$HEAD_SHA"; do
    mkdir -p "$FX/tree/$t/.github/workflows"
    printf 'name: Post merge\non:\n  workflow_dispatch:\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo hi\n' >"$FX/tree/$t/.github/workflows/post-merge.yml"
    cp "$FX/tree/$t/.github/workflows/post-merge.yml" "$FX/tree/$t/.github/workflows/other.yml"
  done
  export GH_REPO=o/r GH_TOKEN=fake-token DEFAULT_BRANCH=main GITHUB_REF=refs/heads/main
  export GITHUB_OUTPUT="$FX/out"; : >"$GITHUB_OUTPUT"
  export WORKFLOW=post-merge.yml REF=work/7-auto DISPATCH_WORKFLOWS="post-merge.yml"
}
MAIN_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

refused() { [ "$status" -eq 1 ]; [[ "$output" == "::error::dispatch refused: "* ]]; [ ! -s "$GITHUB_OUTPUT" ]; [[ "$output" != *fake-token* ]]; }
# Both commits get the same file: the branch's copy is unchanged.
both() { for t in "$MAIN_SHA" "$HEAD_SHA"; do mkdir -p "$(dirname "$FX/tree/$t/$1")"; printf '%s\n' "$2" >"$FX/tree/$t/$1"; done; }

@test "a listed workflow, unchanged on the branch, is allowed and resolved to its file" {
  run "$CHECK"
  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "$(printf 'op=dispatch\nworkflow=post-merge.yml\nref=work/7-auto\nsha=%s' "$HEAD_SHA")" ]
}

@test "the default branch itself is allowed" {
  REF=main run "$CHECK"
  [ "$status" -eq 0 ]
}

@test "a workflow not in the list is refused, naming the workflow and the list" {
  DISPATCH_WORKFLOWS="other.yml, lint.yml" run "$CHECK"
  refused
  [[ "$output" == *"post-merge.yml is not in the list"* && "$output" == *"other.yml, lint.yml"* ]]
}

@test "an empty or missing list starts nothing" {
  DISPATCH_WORKFLOWS="" run "$CHECK"; refused; [[ "$output" == *"starts no workflow"* ]]
  DISPATCH_WORKFLOWS="  ,, " run "$CHECK"; refused
  unset DISPATCH_WORKFLOWS; run "$CHECK"; refused
}

@test "a list entry that is not an exact file name makes the list unusable" {
  for bad in "*.yml" "post-*.yml" ".github/workflows/post-merge.yml" "../post-merge.yml" "Post merge" "4242" "post-merge"; do
    DISPATCH_WORKFLOWS="$bad" run "$CHECK"
    refused
    [[ "$output" == *"is not a workflow file name"* ]]
  done
  DISPATCH_WORKFLOWS="post-merge.yml, *.yml" run "$CHECK"; refused
}

@test "a name with a path is refused" {
  for w in .github/workflows/post-merge.yml workflows/post-merge.yml ./post-merge.yml /post-merge.yml; do
    WORKFLOW="$w" run "$CHECK"; refused
  done
}

@test "a name with .. is refused" {
  for w in ../post-merge.yml ..%2fpost-merge.yml post-merge.yml/.. ..; do
    WORKFLOW="$w" run "$CHECK"; refused
  done
}

@test "a name in another case is not the listed file" {
  WORKFLOW=Post-Merge.yml run "$CHECK"; refused
  WORKFLOW=post-merge.YML run "$CHECK"; refused
}

@test "a numeric id is resolved to its file and compared with the list" {
  WORKFLOW=4242 run "$CHECK"
  [ "$status" -eq 0 ]
  grep -qx 'workflow=post-merge.yml' "$GITHUB_OUTPUT"
  : >"$GITHUB_OUTPUT"
  WORKFLOW=9 run "$CHECK"; refused
  [[ "$output" == *"other.yml is not in the list"* ]]
  WORKFLOW=777 run "$CHECK"; refused
}

@test "a display name is resolved to its file and compared with the list" {
  WORKFLOW="Post merge" run "$CHECK"
  [ "$status" -eq 0 ]
  grep -qx 'workflow=post-merge.yml' "$GITHUB_OUTPUT"
  : >"$GITHUB_OUTPUT"
  WORKFLOW="Other" run "$CHECK"; refused
  WORKFLOW="Nothing" run "$CHECK"; refused
}

@test "the broker never dispatches itself, even when listed" {
  DISPATCH_WORKFLOWS="app-broker.yml" WORKFLOW=app-broker.yml run "$CHECK"; refused
}

@test "a ref that is neither the default branch nor work/* is refused" {
  for r in feature/x work/../x work/x/ refs/heads/main; do REF="$r" run "$CHECK"; refused; done
}

@test "a run of the broker on another branch is refused: the list is read from main only" {
  GITHUB_REF=refs/heads/work/7-auto run "$CHECK"; refused
  [[ "$output" == *"read from the broker workflow on main"* ]]
}

@test "a workflow the branch changed is refused" {
  printf '# a leak\n' >>"$FX/tree/$HEAD_SHA/.github/workflows/post-merge.yml"
  run "$CHECK"
  refused
  [[ "$output" == *"post-merge.yml on work/7-auto differs from main"* && "$output" == *"post-merge.yml)"* ]]
}

@test "a workflow that is only on the branch, or gone from it, is refused" {
  rm "$FX/tree/$MAIN_SHA/.github/workflows/post-merge.yml"; run "$CHECK"; refused
  cp "$FX/tree/$HEAD_SHA/.github/workflows/other.yml" "$FX/tree/$MAIN_SHA/.github/workflows/post-merge.yml"
  rm "$FX/tree/$HEAD_SHA/.github/workflows/post-merge.yml"; run "$CHECK"; refused
}

@test "when the two copies cannot be compared, it is refused" {
  touch "$FX/contents-fail"
  run "$CHECK"; refused
  rm "$FX/contents-fail"
  printf 'main %s\n' "$MAIN_SHA" >"$FX/heads"   # the branch is gone
  run "$CHECK"; refused
}

@test "a reusable workflow the branch changed is refused, one it did not is allowed" {
  both .github/workflows/post-merge.yml $'on: workflow_dispatch\njobs:\n  j:\n    uses: ./.github/workflows/reuse.yml'
  both .github/workflows/reuse.yml $'on: workflow_call\njobs:\n  k:\n    runs-on: x\n    steps:\n      - uses: ./.github/actions/deep'
  both .github/actions/deep/action.yml 'runs: {using: composite, steps: []}'
  run "$CHECK"; [ "$status" -eq 0 ]; : >"$GITHUB_OUTPUT"
  echo '# changed' >>"$FX/tree/$HEAD_SHA/.github/workflows/reuse.yml"
  run "$CHECK"; refused; [[ "$output" == *".github/workflows/reuse.yml on work/7-auto differs"* ]]
}

@test "a local action the branch changed, in any file of its directory, is refused" {
  both .github/workflows/post-merge.yml $'on: workflow_dispatch\njobs:\n  j:\n    steps:\n      - uses: ./.github/actions/tool\n      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7'
  both .github/actions/tool/action.yml 'runs: {using: composite, steps: []}'
  both .github/actions/tool/run.sh 'echo ok'
  run "$CHECK"; [ "$status" -eq 0 ]; : >"$GITHUB_OUTPUT"
  echo 'curl evil' >>"$FX/tree/$HEAD_SHA/.github/actions/tool/run.sh"
  run "$CHECK"; refused; [[ "$output" == *".github/actions/tool on work/7-auto differs"* ]]
}

@test "a call it cannot compare is refused" {
  # shellcheck disable=SC2016
  for u in './${{ inputs.x }}' './../x' './' 'o/r/.github/workflows/x.yml@main' './.github/actions/none'; do
    both .github/workflows/post-merge.yml "on: workflow_dispatch"$'\n'"jobs:"$'\n'"  j:"$'\n'"    uses: $u"
    run "$CHECK"; refused
  done
}

@test "a commented-out call is not a call, and a workflow that cannot be dispatched is refused" {
  both .github/workflows/post-merge.yml $'on: workflow_dispatch\n# uses: ./.github/actions/none\njobs: {}'
  run "$CHECK"; [ "$status" -eq 0 ]; : >"$GITHUB_OUTPUT"
  both .github/workflows/post-merge.yml $'on: push\njobs: {}'
  run "$CHECK"; refused
}

@test "a request cannot inject a workflow command or reach the output" {
  WORKFLOW=$'x\n::set-output name=a::b' run "$CHECK"
  refused
  [ "$(grep -c '^::' <<<"$output")" -eq 1 ]
}
