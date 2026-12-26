#!/usr/bin/env bats
# Lint the suites for pipes into a reader that can exit before its input ends (#140): `| grep -q`,
# `| grep -l`, `| grep -m N`, `| head`. The reader quits at its first match; a slow producer (as
# under bashcov) then writes into a closed pipe and dies of SIGPIPE, and under pipefail the test
# fails on timing alone. Write `[[ "$(cmd)" == *x* ]]`, `run cmd` and match "$output",
# `grep -c x >/dev/null` (reads to the end), `sed -n 1,7p` or "${out%%$'\n'*}" instead.
# The companion lint for `! cmd` mid-test is negative-assertions.bats (#134).
# Run: bats early-exit-pipes.bats

setup() {
  load test_helper
  DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
}

# Print FILE:LINE: text for every early-exit reader on a pipe, whether on the same line as the `|`
# or at the start of the line after one that ends in `|`. Comments and heredoc bodies are skipped.
# A `<<` opens a heredoc only where the shell reads one: not in quotes, a comment or arithmetic (#796).
# A heredoc still open when its file ends is printed too: nothing after it was read.
lint_pipes() {
  awk '
    function reader(s) {
      # an early-exit flag among the options that follow grep (before its pattern)
      return s ~ /^[ \t]*(e|f)?grep([ \t]+-[^ \t]+)*[ \t]+(-[A-Za-z]*[qlLm]|--quiet|--silent|--max-count|--files-with)/ \
        || s ~ /^[ \t]*head([ \t]|$)/
    }
    # scan LINE: queue the heredocs it opens in tag[]/dash[]. The stack st[1..d] is what the text is
    # inside of, and is kept from line to line: s single quotes, a $\047..\047, q double quotes,
    # v ${..} where a single quote is a plain character, w ${..} where it quotes, p (..) or $(..),
    # m ((..)), ( a parenthesis in m. Empty: plain commands.
    function scan(line,    i, n, c, t, r) {
      n = length(line)
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1); t = d ? st[d] : ""
        if (t == "s") { if (c == "\047") d--; continue }
        if (c == "\\") { i++; continue }
        if (t == "a") { if (c == "\047") d--; continue }
        if (c == "\"") { if (t == "q") d--; else st[++d] = "q"; continue }
        if (c == "$") {
          r = substr(line, i + 1, 2)
          if (r == "((") { st[++d] = "m"; i += 2 }
          else if (r ~ /^\(/) { st[++d] = "p"; i++ }
          else if (r ~ /^\{/) {
            # quotes in the pattern of ${x%..}, ${x#..} and ${x/..} quote, even inside double quotes
            i++; st[++d] = (t != "q" || substr(line, i + 1) ~ /^!?[A-Za-z_0-9@*]+(\[[^]]*\])?[%#\/]/) ? "w" : "v"
          }
          else if (r ~ /^\047/ && t != "q") { st[++d] = "a"; i++ }
          else if (r ~ /^#/) i++
          continue
        }
        if (t == "q") continue
        if (t == "v" || t == "w") {
          if (c == "}") d--
          else if (c == "\047" && t == "w") st[++d] = "s"
          continue
        }
        if (c == "\047") { st[++d] = "s"; continue }
        if (t == "m") {
          if (c == "(") st[++d] = "(" ; else if (c == ")") { d--; i++ }
          continue
        }
        if (t == "(") { if (c == "(") st[++d] = "("; else if (c == ")") d--; continue }
        if (c == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t;&|(]/)) return
        if (c == "(") { if (substr(line, i + 1, 1) == "(") { st[++d] = "m"; i++ } else st[++d] = "p"; continue }
        if (c == ")") { if (t == "p") d--; continue }
        if (c == "<" && substr(line, i, 3) == "<<<") { i += 2; continue }
        if (c == "<" && match(substr(line, i), /^<<-?[ \t]*["\047\\]?[A-Za-z_][A-Za-z_0-9]*["\047]?/)) {
          r = substr(line, i, RLENGTH); i += RLENGTH - 1
          dash[++last] = (r ~ /^<<-/)
          sub(/^<<-?[ \t]*["\047\\]?/, "", r); sub(/["\047]$/, "", r); tag[last] = r; at[last] = FNR
        }
      }
    }
    function unclosed() { if (first <= last) print file ":" at[first] ": heredoc " tag[first] " is never closed" }
    BEGIN { first = 1 }
    FNR == 1 { unclosed(); file = FILENAME; d = 0; first = 1; last = 0; piped = 0 }
    first <= last { body = $0; if (dash[first]) sub(/^\t+/, "", body); if (body == tag[first]) first++; next }
    {
      line = $0
      scan(line)
      if (line ~ /^[ \t]*(#|$)/) next
      bad = piped && reader(line)
      rest = line
      while (!bad && (i = index(rest, "|")) > 0) {
        nxt = substr(rest, i + 1, 1)
        if (nxt == "|") { rest = substr(rest, i + 2); continue }
        rest = substr(rest, i + 1)
        if (reader(rest)) bad = 1
      }
      if (bad) print FILENAME ":" FNR ": " line
      piped = (line ~ /[^|]\|[ \t]*\\?[ \t]*$/)
    }
    END { unclosed() }
  ' "$@"
}

@test "no suite or helper pipes into grep -q, grep -l, grep -m or head (#140)" {
  run lint_pipes "$DIR"/*.bats "$DIR"/*.bash
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "rewrite so the reader consumes all its input (see this file's header):"; echo "$output"; false; }
}

@test "the lint flags each early-exit reader on a pipe, and spares readers that read to the end" {
  f="$BATS_TEST_TMPDIR/sample.bats"
  cat >"$f.in" <<'SAMPLE'
%test "flagged" {
  cmd -h | grep -q x
  cmd | grep -qE 'a|b'
  cmd | grep -E -m1 x
  cmd | grep -l x
  cmd|head -1
  cmd | egrep --quiet x
  cmd |
    grep -q x
}
%test "spared" {
  cmd | grep -c x >/dev/null
  grep -q x file
  cmd || grep -q x file
  [ "$(cmd | sed -n 1p)" = a ]
  cmd | grep -v x | wc -l
  echo "a|b" >f
  # cmd | grep -q x
  cat <<EOF
cmd | grep -q x
EOF
  cat <<<"$x"
  true
}
SAMPLE
  sed 's/^%test /@test /' "$f.in" >"$f"  # bats rewrites @test lines even inside a heredoc
  run lint_pipes "$f"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 7 ]
  for n in 2 3 4 5 6 7 9; do [[ "$output" == *"$f:$n: "* ]]; done
}

@test "a << that opens no heredoc hides nothing after it: quoted, commented, arithmetic, a pattern (#796)" {
  f="$BATS_TEST_TMPDIR/sample.bats"
  cat >"$f" <<'SAMPLE'
expect deny "bash <<'EOF'
rm -rf ~
EOF
x"
cmd | grep -q a
expect deny 'bash <<EOF'
cmd | grep -q b
n=$((1 << EOF_BITS))
cmd | grep -q c
true  # as in cat <<EOF
cmd | grep -q d
[[ "${p%%'D="$(mktemp)'*}" != *'<<EOF'* ]]
cmd | grep -q e
SAMPLE
  run lint_pipes "$f"
  [ "$status" -eq 0 ]
  [ "$(cut -d: -f2 <<<"$output" | tr '\n' ' ')" = "5 7 9 11 13 " ]
}

@test "the lint skips each real heredoc's body, and only that: two on a line, <<-, inside \"\$(..)\" (#796)" {
  f="$BATS_TEST_TMPDIR/sample.bats"
  cat >"$f" <<'SAMPLE'
paste /dev/fd/3 - 3<<A <<\B
cmd | head
A
cmd | head
 B
cmd | head
B
cat <<-"C"
cmd | head
	C
x="$(cat <<'D'
it's | head
D
)"
cmd | head -1
SAMPLE
  run lint_pipes "$f"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "$output" == "$f:15: "* ]]
}

@test "the lint names a heredoc that is never closed: what follows it was not read (#796)" {
  printf 'cat <<EOF\ncmd |%s\n' ' head' >"$BATS_TEST_TMPDIR/a.bats"
  printf 'cmd |%s\n' ' head' >"$BATS_TEST_TMPDIR/b.bats"
  run lint_pipes "$BATS_TEST_TMPDIR/a.bats" "$BATS_TEST_TMPDIR/b.bats" "$BATS_TEST_TMPDIR/a.bats"
  [ "$status" -eq 0 ]
  open="$BATS_TEST_TMPDIR/a.bats:1: heredoc EOF is never closed"
  [ "${#lines[@]}" -eq 3 ]
  [ "${lines[0]}" = "$open" ]
  [[ "${lines[1]}" == "$BATS_TEST_TMPDIR/b.bats:1: "* ]]
  [ "${lines[2]}" = "$open" ]
}
