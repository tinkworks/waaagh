#!/usr/bin/env bash
# Replay the lane-safety corpus (#639): every row of testdata/lane-safety/corpus.tsv that is not an
# example of the contract (source spec:<line>: dev/lane-safety-spec.sh judges those, #640) is judged
# by lane-safety.sh in a fixture sandbox (dev/lane-safety-sandbox.bash), from its cwd class, and the
# decision must be the row's expected one. It never runs a row's command.
#
# A row: cmd<TAB>cwd class (lane, main, outside)<TAB>expected decision<TAB>rule id<TAB>source; `#`
# lines are comments. In cmd, <lane> and <checkout> stand for the sandbox's paths and <nl> for a
# newline. When the rule id is an ls- id, or several joined by commas in any order, the hook must also
# refuse by each of them (not checked for a hook from before the ids, #638); an allow's is `-`.
#
# The corpus is public, so every row it replays must already be scrubbed: home is $HOME, and there is
# no token, email address, or session or scratchpad id. One that is not is a finding, named by its
# line number only, and not replayed.
#
# Usage: dev/lane-safety-corpus.sh [--corpus FILE] [--hook FILE | --rev REV] [-j N]
#        dev/lane-safety-corpus.sh --harvest LOG --private NAMES
#   --corpus FILE    the corpus (default testdata/lane-safety/corpus.tsv)
#   --hook FILE      the lane-safety.sh to judge with (default this checkout's)
#   --rev REV        the lane-safety.sh at git revision REV (cd46b4f, from before the literal-variable
#                    fix #646, fails)
#   -j N             hook calls at once (default the number of CPUs, at most 8)
#   --harvest LOG    print the asks and denies of a decision log (decisions.tsv, #638) as scrubbed
#                    candidate rows, and judge nothing. A command that holds a secret or an email
#                    address, or that the log cut short, is left out and counted. The log keeps a
#                    newline as a blank. Read every row, and set its expected decision, before
#                    committing it: the scrubber does not know everything that is private
#   --private NAMES  a file of private names (repositories, organizations), one per line, that the
#                    harvest replaces with `private`; it may be empty. Never commit it
# Output: the diff report on stdout, a line per finding, then the changed decisions counted; a
# summary on stderr.
# Exit: 0 the hook agrees with every row | 1 a finding | 2 usage, or a tool or file missing
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
me=dev/lane-safety-corpus.sh
die() { echo "$me: $1" >&2; exit 2; }
need_val() { [[ $# -ge 2 ]] || die "$1 needs a value"; }

corpus=$root/testdata/lane-safety/corpus.tsv
hook="" rev="" jobs="" harvest="" private=""
while (($#)); do
  case "$1" in
    --corpus) need_val "$@"; corpus=$2; shift 2 ;;
    --hook) need_val "$@"; hook=$2; shift 2 ;;
    --rev) need_val "$@"; rev=$2; shift 2 ;;
    -j) need_val "$@"; jobs=$2; shift 2 ;;
    --harvest) need_val "$@"; harvest=$2; shift 2 ;;
    --private) need_val "$@"; private=$2; shift 2 ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[[ -z "$hook" || -z "$rev" ]] || die "--hook and --rev are exclusive"
if [[ -z "$jobs" ]]; then
  jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
  ((jobs <= 8)) || jobs=8
fi
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "-j needs a positive number"
for t in jq perl git; do command -v "$t" >/dev/null 2>&1 || die "$t not found"; done

# scrub: stdin's rows with the command (the first field) scrubbed. One that no replacement makes
# public (it holds a secret or an email address) gets a leading \001. Home is $SCRUB_HOME and any
# /Users/NAME, /home/NAME or /root; $SCRUB_PRIVATE is a file of private names, or empty.
scrub() {
  perl -e '
    use strict; use warnings; my @private;
    if (length $ENV{SCRUB_PRIVATE}) {
      open my $fh, "<", $ENV{SCRUB_PRIVATE} or die "cannot read the private names\n";
      while (<$fh>) { s/^\s+|\s+$//g; push @private, $_ if length }
      @private = sort { length $b <=> length $a } @private;
    }
    my $home = $ENV{SCRUB_HOME}; my $end = qr{(?![A-Za-z0-9._-])};
    my $notin = qr{(?<!<lane>)(?<!<checkout>)};
    my $secret = qr/token|secret|passw(?:or)?d|(?:api|access)_?key/i;
    while (<STDIN>) {
      chomp; my ($c, @rest) = split /\t/, $_, -1;
      # A session temp dir goes before home and the ids: its whole path names the session.
      $c =~ s{(?:/private)?/tmp/claude-\d+(?:/[^\s\x27";|&)<>]*?/scratchpad)?$end}{/tmp/scratchpad}g;
      $c =~ s{(?:/private)?/var/folders/[^/\s]+/[^/\s]+/T$end}{/tmp}g;
      $c =~ s{\Q$home\E$end}{\$HOME}g if $home =~ m{^/.};
      $c =~ s{$notin/(?:Users|home)/(?!Shared$end)[A-Za-z0-9._-]+}{\$HOME}g;
      $c =~ s{$notin(?<![A-Za-z0-9._\$\}/-])/root$end}{\$HOME}g;
      # Claude Code names a project by its path, home included.
      $c =~ s{-(?:Users|home)-[A-Za-z0-9._-]+}{-project}g;
      $c =~ s{\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b}{ID}gi;
      $c =~ s{\b(?:session|agent)[_-](?=[A-Za-z0-9]*[0-9])[A-Za-z0-9]{8,}\b}{ID}g;
      for my $p (@private) { $c =~ s{(?<![A-Za-z0-9])\Q$p\E(?![A-Za-z0-9])}{private}gi }
      my $bad = $c =~ /\[REDACTED\]/
        || $c =~ /(?:gh[pousr]_|github_pat_|glpat-|xox[abprs]-|\bsk-|AKIA)[A-Za-z0-9_-]{8}/
        || $c =~ /\b(?:bearer|basic)\s+[A-Za-z0-9._~+\/=-]{8}/i || $c =~ m{://[^/:@\s]+:[^@\s]+@}
        || $c =~ /-----BEGIN / || $c =~ /$secret[A-Za-z0-9_-]*(?:=|:\s*|\s+)["\x27]?[A-Za-z0-9_\/+.-]{8}/i
        || $c =~ /[A-Za-z0-9._%+-]+@(?!example\.com\b)[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/;
      print join("\t", ($bad ? "\001$c" : $c), @rest), "\n";
    }'
}

if [[ -n "$harvest" ]]; then
  [[ -f "$harvest" ]] || die "no such file: $harvest"
  [[ -n "$private" ]] || die "--harvest needs --private NAMES (a file of private names, which may be empty)"
  [[ -f "$private" ]] || die "no such file: $private"
  # The log: ts, decision, ids, lane root (outside, or -), sha256, command (cut at 500 characters).
  # The lane root goes first, as it is often under home.
  perl -ne '
    chomp; my ($ts, $dec, $ids, $lane, undef, $cmd) = split /\t/, $_, 6;
    next unless defined $cmd && $dec =~ /^(?:ask|deny)$/;
    if (length $cmd >= 500) { $cut++; next }
    $cmd =~ s{\Q$lane\E(?![A-Za-z0-9._-])}{<lane>}g if $lane =~ m{^/};
    print join("\t", $cmd, ($lane =~ m{^/} ? "lane" : "outside"), $dec, $ids, "log:" . substr($ts, 0, 10)), "\n";
    END { print STDERR "lane-safety-corpus: ", $cut // 0, " left out: cut short by the log\n" }' "$harvest" |
    SCRUB_HOME=${HOME:-} SCRUB_PRIVATE=$private scrub |
    awk -F'\t' '/^\001/ { bad++; next } !seen[$1 FS $2]++ { print; n++ }
      END { printf "lane-safety-corpus: %d left out: a secret or an email address\nlane-safety-corpus: %d candidate rows; read each one before committing it\n", bad, n >"/dev/stderr" }'
  exit 0
fi
[[ -z "$private" ]] || die "--private goes with --harvest"

[[ -f "$corpus" ]] || die "no such file: $corpus"
work=$(mktemp -d "${WAAAGH_CORPUS_DIR:-${TMPDIR:-/tmp}}/lane-corpus.XXXXXX")
trap 'rm -rf "$work"' EXIT
work=$(cd "$work" && pwd)
if [[ -n "$rev" ]]; then
  hook=$work/lane-safety.sh
  git -C "$root" show "$rev:skills/orchestrate/scripts/lane-safety.sh" >"$hook" 2>/dev/null ||
    die "no lane-safety.sh at $rev (a shallow clone may need: git fetch --depth 1 origin $rev)"
  chmod +x "$hook"
fi
[[ -n "$hook" ]] || hook=$root/skills/orchestrate/scripts/lane-safety.sh
[[ -x "$hook" ]] || die "no such hook: $hook"
hook=$(cd "$(dirname "$hook")" && pwd)/${hook##*/}

findings=0
finding() { printf '%s\n' "$1"; findings=$((findings + 1)); }
# has_ids WANT GOT: every id of the comma-separated WANT is in GOT. The decision log keeps the order the
# rules were met in, judge sorts them.
has_ids() {
  local id want
  IFS=, read -ra want <<<"$1"
  for id in "${want[@]}"; do [[ ",$2," == *",$id,"* ]] || return 1; done
}

# rows: n US cmd US cwd US expected US rule US source, for the well-formed rows this replays.
: >"$work/malformed"
awk -F'\t' -v OFS='\037' -v bad="$work/malformed" '
  function no(why) { print "corpus.tsv:" NR ": " why >bad }
  /^#/ || /^$/ || $5 ~ /^spec:[0-9]+$/ { next }
  NF != 5 { no("not 5 tab-separated columns"); next }
  $1 == "" || $4 == "" || $5 == "" { no("an empty column"); next }
  $2 !~ /^(lane|main|outside)$/ { no("unknown cwd class (lane, main or outside)"); next }
  $3 !~ /^(allow|ask|deny)$/ { no("unknown decision (allow, ask or deny)"); next }
  ($1, $2) in at { no("the same command and cwd class as line " at[$1, $2]); next }
  { at[$1, $2] = NR; print NR, $1, $2, $3, $4, $5 }' "$corpus" >"$work/rows"
while IFS= read -r f; do finding "$f"; done <"$work/malformed"
n=$(wc -l <"$work/rows" | tr -d ' ')
# A corpus with nothing to replay would pass whatever the hook does.
((n > 0)) || finding "corpus.tsv: no row to replay"

awk -F'\037' -v OFS='\t' '{ print $2, $1 }' "$work/rows" >"$work/cmds"
SCRUB_HOME="" SCRUB_PRIVATE="" scrub <"$work/cmds" >"$work/scrubbed"
paste "$work/cmds" "$work/scrubbed" | awk -F'\t' '$1 != $3 { print $2 }' >"$work/unscrubbed"
while IFS= read -r l; do
  finding "corpus.tsv:$l: not scrubbed (a home path, a token, an email address, or a session or scratchpad id)"
done <"$work/unscrubbed"
# Such a row is not replayed: the diff report would print its command, and CI's log is public.
awk -F'\037' 'FILENAME == ARGV[1] { drop[$1]; next } !($1 in drop)' "$work/unscrubbed" "$work/rows" >"$work/clean"
mv "$work/clean" "$work/rows"
n=$(wc -l <"$work/rows" | tr -d ' ')

# shellcheck source=dev/lane-safety-sandbox.bash
. "$root/dev/lane-safety-sandbox.bash"
mk_sandbox "$work/s"
for ((k = 0; k < jobs; k++)); do
  (
    hook_env "$work/s"
    awk -v j="$jobs" -v k="$k" '(NR - 1) % j == k' "$work/rows" | while IFS=$'\037' read -r l cmd cwd _; do
      v=$(judge "$work/s" "$cwd" "$cmd" </dev/null)
      printf '%s\037%s\037%s\n' "$l" "${v%%$'\t'*}" "${v#*$'\t'}"
    done >"$work/verdicts.$k"
  ) &
done
wait
cat "$work"/verdicts.* | sort -n >"$work/verdicts"
[[ "$(cut -d $'\037' -f1 "$work/rows")" == "$(cut -d $'\037' -f1 "$work/verdicts")" ]] || die "a worker failed: not every row has a verdict"

# Both files are in line order. A hook that names no rule on any row predates the ids.
ids=$(awk -F'\037' '$3 != "" { f = 1 } END { if (f) print "yes" }' "$work/verdicts")
agree=0
: >"$work/changed"
while IFS=$'\037' read -r l cmd cwd exp rule src && IFS=$'\037' read -r _ got by <&3; do
  if [[ "$got" != "$exp" ]]; then
    finding "corpus.tsv:$l: $src ($cwd) \`$cmd\`: expected $exp [$rule], the hook says $got${by:+ [$by]}"
    echo "$exp -> $got" >>"$work/changed"
  elif [[ "$ids" == yes && "$rule" == ls-* ]] && ! has_ids "$rule" "$by"; then
    finding "corpus.tsv:$l: $src ($cwd) \`$cmd\`: $got as expected, but by [$by], not [$rule]"
    echo "$got by another rule" >>"$work/changed"
  else
    agree=$((agree + 1))
  fi
done <"$work/rows" 3<"$work/verdicts"
if [[ -s "$work/changed" ]]; then
  echo "changed decisions (expected -> the hook's):"
  sort "$work/changed" | uniq -c | sort -rn
fi
echo "lane-safety-corpus: $n rows replayed, $agree agree; $findings findings" >&2
((findings == 0)) || exit 1
