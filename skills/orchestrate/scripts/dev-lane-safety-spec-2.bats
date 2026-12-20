#!/usr/bin/env bats
# dev-lane-safety-spec.bats, part 2 of 2 (split for CI shards, #112; every test keeps its name). Helpers: dev-lane-safety-spec-common.bash.

load dev-lane-safety-spec-common

@test "--fix-lines on the real contract: deleting any example line leaves a finding, a copy elsewhere is no anchor" {
  D=$ROOT/skills/orchestrate/lane-safety.md
  C=$ROOT/testdata/lane-safety
  silent=""
  # --fix-lines moves the rows, then lints: exit 1 is a finding.
  for l in $(awk -F'\t' '$5 ~ /^spec:[0-9]+$/ { sub(/^spec:/, "", $5); print $5 }' "$C/corpus.tsv" | sort -un); do
    sed "${l}d" "$D" >"$T/real.md"
    cp "$C/corpus.tsv" "$T/real.tsv"
    cp "$C/spec-fragments.txt" "$T/real-frags"
    rc=0
    "$LINT" --doc "$T/real.md" --corpus "$T/real.tsv" --fragments "$T/real-frags" --known "$C/spec-known.tsv" --fix-lines --no-judge >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || silent="$silent $l(rc $rc)"
  done
  echo "deletions with no finding:$silent"
  [ -z "$silent" ]
  # The xargs rm -r line: its rows stay, not on the xargs rm line above it, nor on the
  # /usr/bin/xargs rm -rf copy further down.
  r=$(awk -F'\t' '$1 == "xargs rm -r" && $2 == "lane" { print $5 }' "$C/corpus.tsv")
  sed "${r#spec:}d" "$D" >"$T/real.md"
  cp "$C/corpus.tsv" "$T/real.tsv"
  cp "$C/spec-fragments.txt" "$T/real-frags"
  run "$LINT" --doc "$T/real.md" --corpus "$T/real.tsv" --fragments "$T/real-frags" --known "$C/spec-known.tsv" --fix-lines --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *"spec:${r#spec:} left in place"* ]]
  [ "$(grep -c $'\txargs-rm-r\t'"$r"'$' "$T/real.tsv")" -eq 3 ]
}

@test "--fix-lines follows a block moved down to its own new line, not to a copy of its span nearer by" {
  D=$ROOT/skills/orchestrate/lane-safety.md
  C=$ROOT/testdata/lane-safety
  r=$(awk -F'\t' '$1 == "xargs rm -r" && $2 == "lane" { sub(/spec:/, "", $5); print $5 }' "$C/corpus.tsv")
  # Move the three lines around the xargs rm -r example 36 lines down.
  sed -n "1,$((r - 2))p" "$D" >"$T/real.md"
  sed -n "$((r + 2)),$((r + 37))p" "$D" >>"$T/real.md"
  sed -n "$((r - 1)),$((r + 1))p" "$D" >>"$T/real.md"
  sed -n "$((r + 38)),\$p" "$D" >>"$T/real.md"
  cp "$C/corpus.tsv" "$T/real.tsv"
  cp "$C/spec-fragments.txt" "$T/real-frags"
  run "$LINT" --doc "$T/real.md" --corpus "$T/real.tsv" --fragments "$T/real-frags" --known "$C/spec-known.tsv" --fix-lines --no-judge
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 rows left in place"* ]]
  grep -q $'^/usr/bin/xargs rm -rf\tmain\tdeny\txargs-rm-r\tspec:'$((r + 36))'$' "$T/real.tsv"
}

@test "a part span that is one row's quoted script is no other row's own span: deleting the longer script's example is a finding (#749)" {
  printf 'Refused: `echo "== {} =="; find src/{} -type f -exec grep -l x {} +`; allowed: `find src/{} -type f`.\n' >"$T/part.md"
  {
    printf "xargs -I{} sh -c 'echo \"== {} ==\"; find src/{} -type f -exec grep -l x {} +'\tlane\tdeny\txargs-sh-scan\tspec:1\n"
    printf "xargs -I{} sh -c 'find src/{} -type f'\tlane\tallow\txargs-sh-scan\tspec:1\n"
  } >"$T/part.tsv"
  run "$LINT" --doc "$T/part.md" --corpus "$T/part.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge
  [ "$status" -eq 0 ]
  printf 'Refused: nothing; allowed: `find src/{} -type f`.\n' >"$T/part.md"
  run "$LINT" --doc "$T/part.md" --corpus "$T/part.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:1: spec:1 holds no span of the row`s command `xargs -I{} sh -c '\''echo "== {} =="; find src/{} -type f -exec grep -l x {} +'\''` (the example is gone from the doc)'* ]]
  [[ "$output" != *'corpus.tsv:2:'* ]]
}

@test "the real contract: deleting the span row 121's own example is on leaves a finding, the shorter script beside it is no anchor (#749)" {
  D=$ROOT/skills/orchestrate/lane-safety.md
  C=$ROOT/testdata/lane-safety
  span='`echo "== {} =="; find src/{} -type f -exec grep -l x {} +`'
  l=$(S="$span" awk 'index($0, ENVIRON["S"]) { print NR; exit }' "$D")
  [ -n "$l" ]
  S="$span" perl -pe 's/\Q$ENV{S}\E//' "$D" >"$T/real.md"
  run "$LINT" --doc "$T/real.md" --corpus "$C/corpus.tsv" --fragments "$C/spec-fragments.txt" --known "$C/spec-known.tsv" --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *"spec:$l holds no span of the row\`s command \`xargs -I{} sh -c 'echo \"== {} ==\"; find src/{} -type f -exec grep -l x {} +'\`"* ]]
  [[ "$output" == *"1 findings"* ]]
}

@test "--fix-lines: deleting one of two adjacent lines holding the same example is a finding, not a merge (#749)" {
  printf '`rm -rf ~`\n`rm -rf ~`\n`rm -rf /x`\n`rm -rf /y`\n' >"$T/dup.md"
  {
    printf 'rm -rf ~\tlane\tdeny\trm\tspec:1\n'
    printf 'rm -rf ~\tmain\tdeny\trm\tspec:2\n'
    printf 'rm -rf /x\tlane\tdeny\trm\tspec:3\n'
    printf 'rm -rf /y\tlane\tdeny\trm\tspec:4\n'
  } >"$T/dup.tsv"
  dup() { run "$LINT" --doc "$T/dup.md" --corpus "$T/dup.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge "$@"; }
  dup
  [ "$status" -eq 0 ]
  sed -i.bak '1d' "$T/dup.md"
  dup --fix-lines
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:2: spec:2 left in place: line 1 holds `rm -rf ~` for spec:1 too'* ]]
  [[ "$output" == *'corpus.tsv:2: spec:2 holds no span'* ]]
  grep -q $'^rm -rf /x\tlane\tdeny\trm\tspec:2$' "$T/dup.tsv"
  grep -q $'^rm -rf /y\tlane\tdeny\trm\tspec:3$' "$T/dup.tsv"
}

@test "--fix-lines: a row with inserted lines on both sides of it is reported, not moved (#749)" {
  {
    printf 'rm -rf /a\tlane\tdeny\trm\tspec:1\n'
    printf 'rm -rf /b\tlane\tdeny\trm\tspec:2\n'
    printf 'rm -rf /c\tlane\tdeny\trm\tspec:3\n'
    printf 'rm -rf /d\tlane\tdeny\trm\tspec:4\n'
  } >"$T/both.tsv"
  # The doc was /a /b /c /d, one per line: a line went in above /b and one below it.
  printf '`rm -rf /a`\nA new line.\n`rm -rf /b`\nA new line.\n`rm -rf /c`\n`rm -rf /d`\n' >"$T/both.md"
  run "$LINT" --doc "$T/both.md" --corpus "$T/both.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge --fix-lines
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:2: spec:2 left in place: no line where the doc around it moved holds `rm -rf /b`'* ]]
  [[ "$output" == *'corpus.tsv:2: spec:2 holds no span of the row`s command `rm -rf /b` (it is on line 3 now'* ]]
  grep -q $'^rm -rf /c\tlane\tdeny\trm\tspec:5$' "$T/both.tsv"
}
