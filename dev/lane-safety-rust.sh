#!/usr/bin/env bash
# Where `waaagh lane hook` decides otherwise than the lane-safety corpus expects of lane-safety.sh.
# Replays the corpus (lane-safety-corpus.sh) through the binary and compares the rows it decides
# otherwise with testdata/lane-safety/rust-differs.txt: a new one, or one that is gone, fails. A
# guarded run counts as an ask, which it is where there is no sandbox-exec. Runs no row's command.
#
# Usage: dev/lane-safety-rust.sh [--update] BIN
#   BIN       the waaagh binary, such as target/debug/waaagh
#   --update  write the file instead; read its diff before you commit it
# Exit: 0 as the file says | 1 it differs | 2 usage, or the replay did not finish
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
case "${1:-}" in
  -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
esac
update=no
[[ "${1:-}" != --update ]] || { update=yes; shift; }
[[ $# == 1 && -x "$1" ]] || { echo "Usage: dev/lane-safety-rust.sh [--update] BIN" >&2; exit 2; }
bin=$(cd "$(dirname "$1")" && pwd)/${1##*/}
known=testdata/lane-safety/rust-differs.txt
# Not in a temp dir the rules know, or a row about one would depend on which this machine uses.
work=$(mktemp -d /var/tmp/lane-rust.XXXXXX) || exit 2
trap 'rm -rf "$work"' EXIT
cat >"$work/hook" <<EOF
#!/usr/bin/env bash
set -o pipefail
WAAAGH_LANE_EXPLAIN=full WAAAGH_LANE_GUARD=off WAAAGH_LANE_SAFETY_LOG=off "$bin" lane hook
EOF
chmod +x "$work/hook"
WAAAGH_CORPUS_DIR=$work dev/lane-safety-corpus.sh --hook "$work/hook" >"$work/out" 2>"$work/err"
grep -q ' rows replayed, ' "$work/err" || { cat "$work/err" >&2; exit 2; }
# shellcheck disable=SC2016 # the backquotes are the report's
# corpus.tsv:N: SOURCE (CWD) `CMD`: expected D [RULE], the hook says D [RULES]
sed -nE 's/^corpus\.tsv:[0-9]+: [^ ]+ (\([a-z]+\) `.*`: expected (allow|ask|deny)) \[[^]]*\], the hook says (allow|ask|deny).*$/\1, got \3/p' "$work/out" |
  LC_ALL=C sort >"$work/now"
if [[ $update == yes ]]; then cp "$work/now" "$known"; echo "$known: $(wc -l <"$known") rows"; exit 0; fi
if diff "$known" "$work/now" >"$work/diff"; then
  echo "lane-safety-rust: $(cat "$work/err")"
else
  echo "lane-safety-rust: < only in $known, > only now. If each is right: dev/lane-safety-rust.sh --update BIN" >&2
  cat "$work/diff" >&2
  exit 1
fi
