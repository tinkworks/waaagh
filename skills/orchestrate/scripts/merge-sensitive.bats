#!/usr/bin/env bats
# merge-sensitive.bats, part 1 of 2 (split for CI shards, #112; every test keeps its name). Helpers: merge-sensitive-common.bash.

load merge-sensitive-common

@test "no patterns configured: clear, and GitHub is not read" {
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == "clear: no merge-sensitive paths configured" ]]
  [ ! -f "$FX/calls" ]
  run ms paths
  [ "$status" -eq 0 ] && [ -z "$output" ]
}

@test "paths: globs, directory prefixes and renamed-from names match; comments ignored" {
  mkdir -p "$STATE"
  printf '# catalogs\ngradle/libs.versions.toml\n\nweb/budget*.test.ts  # size\ncontracts/\nnever/*\n' >"$STATE/merge-sensitive"
  printf 'src/a.ts\nweb/budget.size.test.ts\ncontracts/v1/api.json\nold/libs.toml\ngradle/libs.versions.toml\n' >"$FX/files"
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'gradle/libs.versions.toml\nweb/budget*.test.ts\ncontracts/')" ]
}

@test "paths: patterns also come from ORCHESTRATE_MERGE_SENSITIVE, comma-separated" {
  export ORCHESTRATE_MERGE_SENSITIVE="docs/,src/*.ts"
  run ms paths
  [ "$status" -eq 0 ] && [ "$output" = "src/*.ts" ]
}

@test "check: a PR that touches no sensitive path is clear without comparing" {
  export ORCHESTRATE_MERGE_SENSITIVE="gradle/libs.versions.toml"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == "clear: PR 5 touches no merge-sensitive path" ]]
  ! grep -q compare "$FX/calls"
}

@test "check: touching a sensitive path with the base contained is clear; behind is stale" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == "clear: PR 5 touches src/ and its head contains main" ]]
  echo 2 >"$FX/behind"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 touches merge-sensitive src/ and is 2 commit(s) behind main, which touch src/; merge main in"* ]]
}

@test "check: an unreadable file list is unverified, never clear" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  touch "$FX/files-fail"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [[ "$output" == unverified:* ]]
}

@test "version constants: two open PRs bumping the same constant flag the later one stale (#449)" {
  version_constants
  printf 'src/cache.ts\t// a comment\nsrc/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-4"
  printf 'src/other.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-3"
  jq -s . <(open_pr 3 false src/other.ts src/cache.ts) <(open_pr 4 false src/cache.ts) <(open_pr 5 false src/cache.ts) <(open_pr 6 false src/cache.ts) >"$FX/open.json"
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 (export const CACHE_SCHEMA_VERSION = 8;), which earlier open PR #4 sets to 8; after #4 merges, take the next value" ]
  grep -q -- "pr list --repo o/r --state open --base main --limit 1000" "$FX/calls"
  # The rival goes to the sidecar; the stale file keeps three fields for older readers (#573),
  # then the line that ends the entries a sidecar line may name (#582).
  [ "$(cat "$STATE/version-constants.stale")" = "$(printf '5 src/cache.ts 8\n#rivals-end')" ]
  [ "$(cat "$STATE/version-constants.rivals")" = "5 src/cache.ts 8 4" ]
  # pr-merge.sh reaches the same verdict through the recorded entry: refused stale, nothing merged.
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  run merge
  [ "$status" -eq 11 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to"* ]]
  run ! grep -q "pr merge" "$FX/calls"
  # Only a later PR (6) bumps it too: PR 5 is the first, and clear.
  rm "$STATE/version-constants.stale"
  jq -s . <(open_pr 5 false src/cache.ts) <(open_pr 6 false src/cache.ts) >"$FX/open.json"
  cp "$FX/added-5" "$FX/added-6"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
}

@test "version constants: an earlier PR that is a draft, or sets a lower value, does not hold the later one (#449)" {
  version_constants
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-3"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-4"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/added-5"
  jq -s . <(open_pr 3 true src/cache.ts) <(open_pr 4 false src/cache.ts) <(open_pr 5 false src/cache.ts) >"$FX/open.json"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  # The draft's patch is never read; #4's is, and its 8 is below 9.
  run ! grep -q "pulls/3/files" "$FX/calls"
  grep -q "pulls/4/files" "$FX/calls"
  [ ! -f "$STATE/version-constants.stale" ]
}

@test "version constants: after main is merged in the diff no longer shows the bump, and it stays stale; the next value clears it (#449)" {
  version_constants
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/main-file"
  echo 1 >"$FX/behind"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 (export const CACHE_SCHEMA_VERSION = 8;) and main already has 8; take the next value, merge main in and wait for a green run" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 8" ]
  # Main merged in: both sides made the same edit, so the PR's files and patch no longer show it.
  echo 0 >"$FX/behind"
  printf 'src/app.ts\n' >"$FX/files"
  printf 'src/app.ts\tconst x = 1;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  run ms paths
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 at abcdef123, recorded stale at 8 (main has 8); take a value above both and wait for a green run (to drop the bump instead, delete the PR's line from $STATE/version-constants.stale by hand)" ]
  run merge
  [ "$status" -eq 11 ]
  run ! grep -q "pr merge" "$FX/calls"
  # The lane takes the next value: above the record and main, the entry goes and it is clear.
  printf 'src/cache.ts\n' >"$FX/files"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "version constants: a recorded verdict holds a lower value than main's; another PR's entry is kept (#449)" {
  version_constants
  printf '4 src/cache.ts 8\n5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/main-file"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 9 at abcdef123, recorded stale at 8 (main has 10)"* ]]
  printf 'export const CACHE_SCHEMA_VERSION = 11;\n' >"$FX/head-file"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 11;\n' >"$FX/added-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/version-constants.stale")" = "4 src/cache.ts 8" ]
}

@test "version constants: a regex grep -E rejects is unverified, naming its line (#449)" {
  version_constants
  printf 'src/cache.ts CACHE_SCHEMA_VERSION = ([0-9]+\n' >>"$STATE/version-constants"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: $STATE/version-constants line 4: grep -E rejects the regex CACHE_SCHEMA_VERSION = ([0-9]+" ]
}

@test "version constants: an unreadable patch, file or open-PR list is unverified, never clear (#449)" {
  version_constants
  jq -s . <(open_pr 4 false src/cache.ts) <(open_pr 5 false src/cache.ts) >"$FX/open.json"
  cp "$FX/added-5" "$FX/added-4"
  touch "$FX/patch-fail-4"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the patch of PR 4 could not be read" ]
  rm "$FX/open.json"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the open PRs could not be read" ]
  rm "$FX/main-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read on main" ]
  touch "$FX/patch-fail-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the patch of PR 5 could not be read" ]
  echo "5 src/cache.ts 8" >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at abcdef123" ]
}

@test "version constants: no constants file, check reads and says exactly what it did before (#449)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  printf 'src/cache.ts\n' >"$FX/files"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/ and its head contains main" ]
  [ "$(sed 's/ --jq.*//' "$FX/calls")" = "$(printf 'api --paginate repos/o/r/pulls/5/files?per_page=100\napi repos/o/r/pulls/5\napi repos/o/r/compare/main...%s' "$HEAD")" ]
  run ms paths
  [ "$output" = "src/" ]
}

@test "version constants: a PR that bumped 7->8, then merged a main that also bumped to 8 outside the queue, is still stale (#554)" {
  hidden_chain 8
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123; a merge of main hides it from the diff) and main already has 8; take the next value, merge main in and wait for a green run" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 8" ]
  grep -q "pulls/5/commits" "$FX/calls"
  run merge
  [ "$status" -eq 11 ]
  run ! grep -q "pr merge" "$FX/calls"
  # The lane takes 9: above the record and main, the diff shows it again, and it is clear.
  printf 'src/cache.ts\n' >"$FX/files"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "version constants: a PR whose own commits never set the constant is clear after a main merge that bumped it; no base merge reads no file (#554)" {
  hidden_chain 7
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches no merge-sensitive path" ]
  [ ! -f "$STATE/version-constants.stale" ]
  # The head equal to the fork point: nothing past those two reads.
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/head-file"
  : >"$FX/calls"
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(grep -c "contents/src/cache.ts" "$FX/calls")" -eq 2 ]
  # A chain with no merge of main: the diff shows every bump, so no file is read.
  printf '%s %s\n%s %s\n' "$HEAD" "$C1" "$C1" "$F" >"$FX/commits"
  : >"$FX/calls"
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run ! grep -q "contents/" "$FX/calls"
}

@test "version constants: unreadable commits, a head not among them, or an unreadable file is unverified, never clear (#554)" {
  hidden_chain 8
  touch "$FX/commits-fail"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the commits of PR 5 could not be read" ]
  rm "$FX/commits-fail"
  printf '%s %s\n' "$C1" "$F" >"$FX/commits"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the head abcdef123 of PR 5 is not among its commits (250+ commits, or the head moved)" ]
  printf '%s %s %s\n%s %s\n' "$HEAD" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  for r in "$HEAD" "$F" "$C1"; do
    touch "$FX/file-fail-$r"
    run ms check --head "$HEAD"
    [ "$status" -eq 9 ]
    [ "$output" = "unverified: src/cache.ts could not be read at ${r:0:9}" ]
    rm "$FX/file-fail-$r"
  done
}

@test "version constants: a hidden bump is still stale when the constant's regex has a backslash (#554)" {
  hidden_chain 8
  printf 'src/cache.ts export const CACHE_SCHEMA_VERSION = ([0-9]+)\\.?;\n' >"$STATE/version-constants"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123; a merge of main hides it from the diff) and main already has 8; take the next value, merge main in and wait for a green run" ]
}

@test "version constants: a bump the PR's own commits reverted is not its own; one below two merges of main still is (#554)" {
  two_merges 7
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches no merge-sensitive path" ]
  [ ! -f "$STATE/version-constants.stale" ]
  two_merges 8
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123;"* ]]
  # The stretch below the head starts at the merge M1, whose value is read on its own.
  rm "$STATE/version-constants.stale"
  touch "$FX/file-fail-$M1"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at e1e1e1e1e" ]
}

@test "version constants: paths with a capped commit list and no --head, two tips, an octopus that changes it or a merge onto main is unverified, never clear (#554, #575)" {
  hidden_chain 8
  # 250 commits, the most GitHub lists: the head may be past them, so pr-merge attempts nothing.
  for i in $(seq 1 250); do printf '%040d %040d\n' "$i" "$((i - 1))"; done >"$FX/commits"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 5 has 250+ commits (GitHub lists no more) and no --head was given, so a version bump hidden by a merge of the base cannot be ruled out" ]
  # pr-merge.sh passes its head (#575): the walk reads the compare, and a failed one attempts nothing.
  touch "$FX/compare-fail"
  run ms paths --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the commits of PR 5 (250+) could not be read from abcdef123" ]
  run merge
  [ "$status" -eq 9 ]
  run ! grep -q "pr merge" "$FX/calls"
  grep -q -- "api --paginate repos/o/r/compare/main...$HEAD?per_page=100" "$FX/calls"
  sed -i.bak '$d' "$FX/commits"
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  printf '%s %s\n%s %s\n' "$C1" "$F" "$HEAD" "$F" >"$FX/commits"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the head of PR 5 is not among its commits (250+ commits, or the head moved)" ]
  # An octopus in which the constant changes (7 at its first parent C1, 8 at it): which parent
  # brought the 8 cannot be told (#575).
  printf '%s %s %s %s\n%s %s\n' "$HEAD" "$C1" "$B" b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3 "$C1" "$F" >"$FX/commits"
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/file-$C1"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 5 has an octopus merge abcdef123 that changes src/cache.ts on its first-parent chain, so whether its own commits set a version constant cannot be judged" ]
  for r in "$HEAD" "$C1"; do
    touch "$FX/file-fail-$r"
    run ms check --head "$HEAD"
    [ "$status" -eq 9 ]
    [ "$output" = "unverified: src/cache.ts could not be read at ${r:0:9}" ]
    rm "$FX/file-fail-$r"
  done
  # `git merge <the PR's branch>` on top of main, pushed to the branch: main is the first parent.
  printf '%s %s %s\n%s %s\n' "$HEAD" "$B" "$C1" "$C1" "$F" >"$FX/commits"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 5 has a merge abcdef123 whose first parent is not one of its commits on its first-parent chain, so whether its own commits set a version constant cannot be judged" ]
  # A first commit that merges a sibling branch (or main, --no-ff) onto the fork point: neither
  # parent is the PR's, so it is a merge like any other, never unverified.
  printf '%s %s\n%s %s %s\n' "$HEAD" "$C1" "$C1" "$F" b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3 >"$FX/commits"
  run ms paths
  [ "$status" -eq 0 ]
}

@test "version constants: an octopus that leaves the constant as its first parent had it is read like a merge (#575)" {
  hidden_chain 8
  # C1 bumped 7->8; the octopus merges main (8) and another branch, still 8: C1's bump is its own.
  printf '%s %s %s %s\n%s %s\n' "$HEAD" "$C1" "$B" b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3 "$C1" "$F" >"$FX/commits"
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123; a merge of main hides it from the diff) and main already has 8;"* ]]
  # C1 never set it: the octopus is a merge like any other, and the PR is clear.
  rm "$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/file-$F"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches no merge-sensitive path" ]
}

@test "version constants: paths --head walks a PR of 250+ commits from its head through the compare (#575)" {
  hidden_chain 8
  for i in $(seq 1 250); do printf '%040d %040d\n' "$i" "$((i - 1))"; done >"$FX/commits"
  # The full list, newest first as git would walk it: the hidden chain on top of 250 own commits.
  { printf '%s %s %s\n%s %040d\n' "$HEAD" "$C1" "$B" "$C1" 250; cat "$FX/commits"; } >"$FX/compare-commits"
  F=$(printf '%040d' 0)
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/file-$F"
  run ms paths --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  grep -q "^api repos/o/r/pulls/5 " "$FX/calls"
  : >"$FX/calls"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123;"* ]]
  # The base branch the walk read is the one check judges against: read once (#582).
  [ "$(grep -c "^api repos/o/r/pulls/5 " "$FX/calls")" -eq 1 ]
  # A read failing after the walk prints its one unverified line, not the base it read.
  touch "$FX/file-fail-$HEAD"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at abcdef123" ]
  rm "$FX/file-fail-$HEAD"
  run merge
  [ "$status" -eq 11 ]
  run ! grep -q "pr merge" "$FX/calls"
  # An unreadable base branch is unverified too; a short --head is a usage error.
  touch "$FX/base-fail"
  run ms paths --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the base branch of PR 5 could not be read" ]
  run ms paths --head abc
  [ "$status" -eq 2 ]
}

@test "dropped bump: a PR held stale that reverts its bump, or no longer sets it at the recorded value, is judged afresh; still setting it stays stale (#575)" {
  version_constants
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/main-file"
  # Its diff still sets the constant (to 9, main's): stale, take a value above both.
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 9 at abcdef123, recorded stale at 8 (main has 9)"* ]]
  touch "$FX/patch-fail-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the patch of PR 5 could not be read" ]
  rm "$FX/patch-fail-5"
  # Reverted to the fork point's 7: no line of the diff sets it, so the entry goes, and it is clear.
  printf 'src/cache.ts\tconst x = 1;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  [ ! -s "$STATE/version-constants.stale" ]
  # At the recorded value with main's (a bump a rebase dropped looks just like it): stays stale.
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/main-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 8" ]
}

@test "no patch: a constant's file GitHub lists without a patch is unverified, never read as setting nothing" {
  version_constants
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/main-file"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  # The PR sets 9 in a file whose diff is too large for a patch: not a dropped bump.
  printf '\tsrc/cache.ts\n' >"$FX/added-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: GitHub lists src/cache.ts in PR 5 with no patch (a large diff), so whether the PR still sets the constant cannot be read" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 8" ]
  # With no entry, the usual checks cannot read its value either.
  rm "$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: GitHub lists src/cache.ts in PR 5 with no patch (a large diff), so whether it sets a version constant cannot be read" ]
  # An earlier open PR whose file has no patch: its value is unknown, so not clear.
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/head-file"
  printf '[{"number":4,"isDraft":false,"headRefName":"b4","files":[{"path":"src/cache.ts"}]}]' >"$FX/open.json"
  printf '\tsrc/cache.ts\n' >"$FX/added-4"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: GitHub lists src/cache.ts in earlier open PR #4 with no patch (a large diff), so whether it sets the constant cannot be read" ]
}

@test "dropped bump: set to main's value after merging main, or a merge resolved to main's, is not its own; one main outgrew later still is (#575)" {
  hidden_chain 8
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/main-file"
  at "$B" 9
  # The merge of main (9) into C1 (8) resolved to 9: the PR took main's value.
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  [ ! -s "$STATE/version-constants.stale" ]
  run ms paths
  [ -z "$output" ]
  touch "$FX/file-fail-$B"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at b0b0b0b0b" ]
  rm "$FX/file-fail-$B"
  # The merge M1 kept C1's 8; the PR's own commit after it (the head) sets main's 9.
  M1=e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1
  printf '%s %s\n%s %s %s\n%s %s\n' "$HEAD" "$M1" "$M1" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  at "$M1" 8
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ ! -s "$STATE/version-constants.stale" ]
  touch "$FX/file-fail-$B"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at b0b0b0b0b" ]
  rm "$FX/file-fail-$B"
  # C1's 8 merged with a main at 8 (both bumped), then main went to 9 and was merged again, git
  # taking it unasked: C1's bump is still its own, held at the head's 9.
  B2=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
  printf '%s %s %s\n%s %s %s\n%s %s\n' "$HEAD" "$M1" "$B2" "$M1" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  at "$B" 8; at "$B2" 9
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 9 (its own commits at abcdef123; a merge of main hides it from the diff) and main already has 9; take the next value, merge main in and wait for a green run" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 9" ]
}

@test "version-constants.stale stays three fields for older readers; the rival lives in the sidecar (#573)" {
  version_constants
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-4"
  jq -s . <(open_pr 4 false src/cache.ts) <(open_pr 5 false src/cache.ts) >"$FX/open.json"
  printf '6 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  # What a reader of three fields gets: every value is the value, nothing more; it matches its PR
  # against the first field, which the `#rivals-end` line never equals (#582).
  while read -r p f v; do [[ "$p" == \#* || "$v" =~ ^[0-9]+$ ]]; done <"$STATE/version-constants.stale"
  [ "$(cat "$STATE/version-constants.stale")" = "$(printf '6 src/cache.ts 8\n5 src/cache.ts 8\n#rivals-end')" ]
  [ "$(cat "$STATE/version-constants.rivals")" = "5 src/cache.ts 8 4" ]
  # An older writer drops PR 5's entry by its three fields and leaves the sidecar line: an orphan
  # names no entry, so it is never swept or used, and the next write drops it.
  awk '!($1 == 5)' "$STATE/version-constants.stale" >"$STATE/s.tmp"; mv "$STATE/s.tmp" "$STATE/version-constants.stale"
  [ "$(cat "$STATE/version-constants.stale")" = "$(printf '6 src/cache.ts 8\n#rivals-end')" ]
  printf '5 src/cache.ts 9\n' >>"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  : >"$FX/calls"
  run ms check --head "$HEAD"
  run ! grep -q graphql "$FX/calls"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/version-constants.stale")" = "6 src/cache.ts 8" ]
  [ ! -s "$STATE/version-constants.rivals" ]
}

@test "an orphaned sidecar line never comes back into force when an older copy re-adds its entry (#582)" {
  version_constants
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  jq -n '{data: {repository: {p4: {number: 4, state: "CLOSED"}}}}' >"$FX/graphql.json"
  # This version wrote PR 5's entry with rival #4; an older copy dropped it, then recorded the same
  # three fields again with no rival (the base had 8), appending below the `#rivals-end` line.
  printf '6 src/cache.ts 8\n#rivals-end\n5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf '5 src/cache.ts 8 4\n' >"$STATE/version-constants.rivals"
  run ms check --head "$HEAD"
  # #4 closed unmerged, but the entry the older copy wrote is not #4's: no sweep, still held.
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 at abcdef123, recorded stale at 8"* ]]
  run ! grep -q graphql "$FX/calls"
  # Above the line, the same sidecar line is the entry's rival: swept, and the PR judged afresh.
  printf '5 src/cache.ts 8\n6 src/cache.ts 8\n#rivals-end\n' >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  grep -q graphql "$FX/calls"
  [ "$(cat "$STATE/version-constants.stale")" = "6 src/cache.ts 8" ]
  [ ! -s "$STATE/version-constants.rivals" ]
  # A stale file with no `#` line (the #573 version's) attaches the sidecar to every entry.
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf '5 src/cache.ts 8 4\n' >"$STATE/version-constants.rivals"
  : >"$FX/calls"
  run ms check --head "$HEAD"
  grep -q graphql "$FX/calls"
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "sweep: an entry whose rival closed unmerged is dropped and the PR released; merged, open or unreadable keeps it (#555)" {
  version_constants
  printf '5 src/cache.ts 8 4\n5 other.ts 3 7\n6 src/cache.ts 8 4\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  kept=$(cat "$STATE/version-constants.stale")
  for s in MERGED OPEN; do
    jq -n --arg s "$s" '{data: {repository: {p4: {number: 4, state: $s}, p7: {number: 7, state: "OPEN"}}}}' >"$FX/graphql.json"
    run ms check --head "$HEAD"
    [ "$status" -eq 3 ]
    [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 at abcdef123, recorded stale at 8"* ]]
    [ "$(cat "$STATE/version-constants.stale")" = "$kept" ]
  done
  # One batched read names every rival of PR 5's entries, and only those.
  [ "$(grep -c '^api graphql' "$FX/calls")" -eq 2 ]
  grep -q 'p4: pullRequest(number: 4) { number state } p7: pullRequest(number: 7)' "$FX/calls"
  # The read fails: every entry stays (fail safe).
  jq -n '{data: {repository: {p4: {number: 4, state: "CLOSED"}, p7: {number: 7, state: "OPEN"}}}}' >"$FX/graphql.json"
  touch "$FX/graphql-fail"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$(cat "$STATE/version-constants.stale")" = "$kept" ]
  rm "$FX/graphql-fail"
  # The lock cannot be taken: a warning, every entry stays.
  mkdir "$STATE/version-constants.stale.lock"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == *"warning: could not sweep PR 5's entries in $STATE/version-constants.stale"* ]]
  rmdir "$STATE/version-constants.stale.lock"
  # #4 closed unmerged: PR 5's entry naming it goes, its others and PR 6's stay, and PR 5 is
  # judged afresh: its 8 is above main's 7 and no earlier open PR has it.
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  # The legacy 4-field lines are split on this write: three fields stay, the rivals go aside.
  [ "$(cat "$STATE/version-constants.stale")" = "$(printf '5 other.ts 3\n6 src/cache.ts 8\n#rivals-end')" ]
  [ "$(cat "$STATE/version-constants.rivals")" = "$(printf '5 other.ts 3 7\n6 src/cache.ts 8 4')" ]
  # Entries with no rival (the base had the value) are never swept and cost no read.
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  : >"$FX/calls"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  run ! grep -q graphql "$FX/calls"
}
