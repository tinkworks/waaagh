#!/usr/bin/env bats
# The page a session on a tinkworks repository reads first (#801): it exists, the skill and every
# role's rules point to it, and it keeps the statements a session gets wrong without it.
# Run: bats tinkworks-tools.bats

setup() {
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
  DIR="$ROOT/skills/orchestrate"
  PAGE="$DIR/tinkworks-tools.md"
}

has() { grep -qF -- "$2" "$1" || { echo "missing in ${1#"$ROOT"/}: $2"; return 1; }; }

@test "SKILL.md, the roles' common rules and the README point to the page (#801)" {
  [ -s "$PAGE" ]
  has "$DIR/SKILL.md" "(tinkworks-tools.md)"
  has "$DIR/roles/_common.md" "{{SCRIPTS}}/../tinkworks-tools.md"
  has "$ROOT/README.md" "\`skills/orchestrate/tinkworks-tools.md\`"
}

@test "every tool has a row with a link to its docs and the version it was checked at (#801)" {
  local tool
  for tool in ci-verdict lock-rules nagz one-unit pgmem pgmig release-plan repo-rules rust-build spectra; do
    grep -qE "^\| \[$tool\]\(https://github\.com/tinkworks/$tool\) \| .*(v[0-9]+\.[0-9]+\.[0-9]+|at [0-9a-f]{7}).* \| .+ \|$" "$PAGE" ||
      { echo "no row with a link and a version: $tool"; return 1; }
  done
  has "$PAGE" "https://github.com/tinkworks/mek"
}

@test "the page says which exit code of each checker is no answer (#801)" {
  local row
  while read -r row; do
    grep -E "^\| \[${row%% *}\]" "$PAGE" | grep -qF "Exit ${row##* } means" || { echo "no exit code: $row"; return 1; }
  done <<'ROWS'
ci-verdict 2
lock-rules 2
nagz 4
one-unit 125
release-plan 2
repo-rules 2
ROWS
}

@test "the files the page links to in this repository exist (#801)" {
  local f n=0
  while read -r f; do
    n=$((n + 1))
    [ -e "$DIR/$f" ] || { echo "no such file: $f"; return 1; }
  done < <(grep -oE '\]\([^)]+\)' "$PAGE" | sed 's/^](//; s/)$//; s/#.*//' | grep -v '^https:' | sort -u)
  [ "$n" -gt 0 ]
  [ -x "$DIR/scripts/mek-check.sh" ]
  [ -x "$DIR/scripts/host-load.sh" ]
}
