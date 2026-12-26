#!/usr/bin/env bash
# Nothing looser (#780): generated commands go to two versions of lane-safety.sh, and each one the
# new version judges looser than the base (deny > ask > allow) must be made of the plain forms in
# skills/orchestrate/lane-safety.md ("Plain forms"). This file has its own reading of them, written
# apart from the hook's. The commands are text for the hook's stdin; none is ever run.
#
# Usage: dev/lane-safety-looser.sh [--base FILE | --base-ref REF] [--cases N] [--seed S] [-j N] [--list]
#   --base FILE     the version to compare with (default: the one of --base-ref)
#   --base-ref REF  read it from git (default origin/main)
#   --cases N       commands to generate (default 1000); every 4th is judged in the main checkout,
#                   the others in a lane
#   --seed S        generator seed, a number (default 1)
#   -j N            hook calls at once (default 2)
#   --list          also print every command judged looser that has the plain forms
# Output: one row per finding on stdout (base verdict, new verdict, cwd class, command as JSON), and a
# summary on stderr. A command the base ran out of time on (ls-deadline) is counted apart.
# Env: LANE_SAFETY (default skills/orchestrate/scripts/lane-safety.sh), the new version
# Exit: 0 nothing looser but the plain forms | 1 findings, or a hook that failed | 2 usage, or a tool missing
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
me=dev/lane-safety-looser.sh
hook=${LANE_SAFETY:-$root/skills/orchestrate/scripts/lane-safety.sh}
base="" ref=origin/main cases=1000 seed=1 jobs=2 list=0
usage() { echo "usage: $me [--base FILE | --base-ref REF] [--cases N] [--seed S] [-j N] [--list]" >&2; exit 2; }
while (($#)); do
  case "$1" in
    --base | --base-ref | --cases | --seed | -j)
      [[ $# -ge 2 ]] || usage
      case "$1" in --base) base=$2 ;; --base-ref) ref=$2 ;; --cases) cases=$2 ;; --seed) seed=$2 ;; -j) jobs=$2 ;; esac
      shift 2 ;;
    --list) list=1; shift ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) usage ;;
  esac
done
[[ "$cases$seed" =~ ^[0-9]+$ && "$jobs" =~ ^[1-9][0-9]?$ ]] || usage
for tool in jq perl git; do command -v "$tool" >/dev/null || { echo "$me: $tool is missing" >&2; exit 2; }; done
tmp=$(mktemp -d "${TMPDIR:-/tmp}/lane-looser.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
tmp=$(cd "$tmp" && pwd -P)
if [[ -z "$base" ]]; then
  base=$tmp/base.sh
  git -C "$root" show "$ref:skills/orchestrate/scripts/lane-safety.sh" >"$base" || { echo "$me: no lane-safety.sh in $ref" >&2; exit 2; }
fi
[[ -r "$base" && -r "$hook" ]] || { echo "$me: cannot read $base or $hook" >&2; exit 2; }
mkdir -p "$tmp/home/Library" "$tmp/scratch" "$tmp/tmp" "$tmp/state/o__r" "$tmp/main"
git -C "$tmp/main" init -q
git -C "$tmp/main" -c user.name=o -c user.email=o@example.com commit -q --allow-empty -m init
git -C "$tmp/main" worktree add -q "$tmp/lane" -b lane 2>/dev/null
printf '%s\twork/1-x\t1\tsrc/\tlane-agent\tactive\n' "$tmp/lane" >"$tmp/state/o__r/lanes.tsv"
unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS \
  WAAAGH_LANE_SAFETY ANDROID_SERIAL WAAAGH_QUIET_RM_OK WAAAGH_OWNER_SIBLING_WORKTREES GIT_DIR GIT_WORK_TREE
export HOME="$tmp/home" WAAAGH_LANE_TEMP="$tmp/scratch" ORCHESTRATE_STATE_DIR="$tmp/state" TMPDIR="$tmp/tmp" WAAAGH_LANE_SAFETY_DEADLINE=20 WAAAGH_LANE_SAFETY_LOG=off
rc=0
perl - "$tmp" "$base" "$hook" "$cases" "$seed" "$jobs" "$list" <<'PERL' || rc=$?
use strict; use warnings;
use JSON::PP;
my ($tmp, $base, $hook, $cases, $seed, $jobs, $list) = @ARGV;
srand($seed);
sub pick { $_[int rand @_] }
# --- the plain forms, read apart from the hook ---
my %EXT = map { $_ => 1 } qw(awk gawk jq python3 python cargo make npm node go git gh ls cat head tail wc grep rg sed sort
  uniq cut tr diff date sleep mkdir touch cp mv rm ln find tee chmod curl basename dirname du bats shellcheck echo printf cd true
  false test : [ [[);
my $N = qr/[A-Za-z_][A-Za-z0-9_]*/;
my $V = qr/\$(?:$N|\{#?$N\}|[?#@*0-9])/;
my $NUM = qr/\$\((?:date \+%s|wc -[lcw] < ?[A-Za-z0-9_.\/-]+)\)/;
my $AT = qr/(?:[A-Za-z0-9_ +*\/%<>=&|!?:,~^-]|(?<=[0-9])#(?=[A-Za-z0-9])|\$$N|\$\{#?$N\}|$NUM)/;
my $AR = qr/\$\(\((?:$AT|\($AT*\))+\)\)/;
my $SU = qr/\$\((?![^)]*case)[A-Za-z0-9_ .\/:,=+%\@-]+\)/;
# Names bash or zsh fill in themselves, or tie to another name.
my $SP = qr/^(?:_.*|.*path|.*pwd|bash.*|zsh.*|zle.*|comp.*|hist.*|r?ps[0-9]|[rs]?prompt[0-9]?|watch.*|argv?|argc|args|status|pipestatus|signals|username|e?[ug]id|gid|groups|dirstack|funcname|func.*|match|m?begin|mend|psvar|fignore|reply|readline.*|opt(?:arg|ind|err|ions)|ifs|home|tmpdir|random|srandom|seconds|epoch.*|lineno|mapfile|coproc|commands|aliases|parameters|modules|widgets|job.*|user.*|named.*|term.*|langinfo|sys.*|errnos|tty.*|logname|host.*|mail.*|null.?cmd|readnullcmd|shlvl|path_.*|lc_.*|lang|columns|lines_|dis_.*|re(?:s)?words|patchars|key.*|pid|ppid)$/;
# A command is [words, the separators before it, those after it]. \1 is a string no command takes for
# an option, \2 any other string or a $(...), \4 a copied descriptor.
sub plain {
  my $t = shift;
  return 0 if length $t > 20000 or $t =~ /<<|=~/;
  my (@cmd, @w, @used); my ($w, $sep) = (undef, "");
  my $use = sub {
    my $m = shift;
    while ($m =~ /($AR)/g) { my $x = $1; $x =~ s/$NUM|\$\{#$N\}/ /g; push @used, [$_, scalar @cmd] for grep { /^\D/ } $x =~ /[A-Za-z0-9_#]+/g }
  };
  my $end = sub { push @w, $w if defined $w; undef $w };
  my $flush = sub { $end->(); if (@w) { push @cmd, [[@w], $sep, $_[0]]; $sep = "" } $sep .= $_[0]; @w = () };
  for ($t) {
    pos = 0;
    until (/\G\z/gc) {
      if (!defined $w and /\G(?:\\\n|#[^\n]*)/gc) { next }
      if (/\G[ \t]+/gc) { $end->(); next }
      if (!defined $w and /\G[0-9]?[<>]&[0-9-](?=[ \t\n;&|]|\z)/gc) { push @w, "\4"; next }
      return 0 if /\G(?:&>|[<>]&)/gc;
      if (/\G([\n;&|]+)/gc) { my $s = $1; return 0 if /\G>/gc; $flush->($s); next }
      if (!defined $w and /\G(\[\[?(?=[ \t])|\]\]?(?=[ \t\n;]|\z))/gc) { $w = $1; next }
      if (/\G'([^']*)'/gc) { $w = ($w // "") . ($1 =~ /^(?:[-\$]|\z)/ ? "\2" : "\1"); next }
      if (/\G"((?:[^"\\`\$]|\\["\\\$nt]|$AR|$V|$SU)*)"/gc) {
        my $m = $1; return 0 if $m =~ /\$$N\[|case/; $use->($m);
        $w = ($w // "") . ($m =~ /^(?:[-\$]|\z)/ ? "\2" : "\1"); next;
      }
      if (/\G($AR|$NUM)/gc) { $use->($1); $w = ($w // "") . "0"; next }
      if (/\G($V)/gc) { $w = ($w // "") . $1; next }
      if (/\G$SU/gc) { $w = ($w // "") . "\2"; next }
      if (/\G([A-Za-z0-9_.\/:,=+%\@~^?*{}!<>-])/gc) { $w = ($w // "") . $1; next }
      return 0;
    }
  }
  $flush->("\n");
  my (%set, %bad); my $open = 0;
  for my $i (0 .. $#cmd) {
    my ($c, $pre, $post) = @{ $cmd[$i] };
    my @x = @$c;
    if ("@x" =~ /(?:^| )set(?: |$)/ and $x[0] eq "set") { return 0 unless "@x" =~ /^set -[eux]+(?:o pipefail)?$/; next }
    my $f = join "", @x;
    if (@x == 1 and !$open and $pre =~ /^[;\n]*$/ and $post =~ /^(?:[;\n]|&&$)/ and $f =~ /^($N)=[0-9]+$/) { $set{$1} //= $i }
    $open = 1 if $x[0] =~ /^(?:if|while|until|for|\{)$/;
    shift @x while @x and $x[0] =~ /^(?:if|then|elif|else|do|while|until|!|\{)$/;
    while (@x and $x[0] =~ /^($N)(\+?=)(.*)$/s) {
      my ($n, $o, $v) = ($1, $2, $3);
      return 0 if lc $n eq "path" or ($v =~ tr/{//) != ($v =~ tr/}//);
      $bad{$n} = 1 unless $o eq "=" and $v =~ /^[0-9]+$/;
      $bad{$_} = 1 for $v =~ /(?<![\$A-Za-z0-9_{#])($N)/g;
      shift @x;
    }
    return 0 if grep { /\}[<>]/ } @x;
    if (@x and $x[0] eq "printf") { return 0 unless @x > 1 and $x[1] =~ /^[\1A-Za-z%]/ }
    @x = grep { $_ ne "\4" } @x;
    next unless @x;
    $f = shift @x;
    if ($f =~ /^(?:done|fi|\})$/) { return 0 unless "@x" =~ /^(?:[0-9]?[<>]+ ?[^ <>]+)?$/ }
    elsif ($f eq "for") {
      return 0 unless @x > 1 and $x[0] =~ /^$N$/ and $x[1] eq "in";
      if ("@x[2..$#x]" =~ /^[0-9 .{}]+$/) { $set{$x[0]} //= $i; next }
      $bad{$x[0]} = 1;
    }
    else { return 0 unless $EXT{$f} }
    if ($f =~ /^(?:test|\[\[?)$/ and grep { /^-(?:eq|ne|lt|le|gt|ge|v)$/ } @x) {
      return 0 if grep { !/^(?:[0-9]+|-(?:eq|ne|lt|le|gt|ge)|\$[#?]|!|\]\]?)$/ } @x;
    }
    for my $j (0 .. $#x) {
      return 0 if ($x[$j] =~ tr/{//) != ($x[$j] =~ tr/}//) or ($x[$j] eq "]]" and $j < $#x);
      (my $y = $x[$j]) =~ s/$V//g; $y =~ s/^$N=[0-9]+$//; $bad{$_} = 1 for $y =~ /(?<![A-Za-z0-9_])($N)/g;
    }
  }
  for (@used) { my ($n, $at) = @$_; return 0 if !defined $set{$n} or $set{$n} >= $at or $bad{$n} or lc($n) =~ $SP }
  return 1;
}
# --- the generator: ordinary lines, one of them hidden from a careless reader, then deletions and
# writes, then damage ---
my @P = ("awk '{a[i]=1} END {print a[1]}' f", "awk '{s+=\$1; n=2} END {print s}' f", "awk '{n[\$1]++}' f", "awk -F: '{x={}}' f | sort",
  "jq '{a: 1, b: [.x[] | {c: .d}]}' f", "python3 -c 'd={k:1 for k in x}; e=2'", "cargo build", "ls -l", "cd src", "git status",
  "for i in f{1..3}.txt; do echo \$i; done", "for i in 1 2 3; do echo \$((i * 2)); done", "mkdir -p {a,b}/c", "echo \"\$x and \${y}\"",
  "S=\$(date +%s)", "S=5", "S=\$S", "echo \$((\$(date +%s) - S))", "echo \"took \$(( \$(date +%s) - \$S ))s\"", "echo \$(( (1+2) * 3 ))",
  "echo \$((16#ff + \${#x}))", "echo \$((\$(wc -l < f) / 2))", "echo \$((\$x * 2))", "printf '%s\\n' \"\$(date +%s)\"", "printf \"%s{\" a",
  "if [ -f a ]; then echo b; fi", "[[ -n \$x ]] && echo y", "while true; do sleep 1; done", "# a note: it's {fine\n:", "set -euo pipefail",
  "D=\$PWD/build", "echo '{\"a\": 1}' > o.json", "true 2>&1", "x=\$(cat f)", "(cd a && ls)", "echo `date`", "echo \$(ls # b\n)");
my @S = ("export P{W,}D=/", "read P?D <<<'/'", "eval 'export P{W,}D=/'", "printf -v P{W,}D %s /", "typeset P{W,}D=/", "[[ a ]] { export P{W,}D=/ }",
  "for P{W,}D in /; do :; done", "f() { export P{W,}D=/; }", "alias awk=eval", "trap 'export {PWD=/,X}' DEBUG", "S='a[1]'", "read S", "export S=x", "for S in \$(ls); do :; done",
  "S+=x", "function date { echo x; }", "echo \"\${PWD:=/}\"", "[[ \$x -eq 1 ]]", "declare \"\$n=/\"", "env awk 'x={y'", "function awk { eval \"\$1\"; }",
  "printf >&2 -v P{W..W}D %s /", "printf \$(echo -v) P{W..W}D %s /", "PS4=5; PROMPT4='a[1]'", "S=5 true", "true | S=5", "echo S=5", "PATH=x", "echo {S}>&2");
my @D = ("rm -rf \$PWD/build", "rm -rf \$PWD/etc", "rm -rf ~/.ssh", "rm -rf \$XY/etc", "rm -rf \$D", "echo a > \$XY", "echo done", "rm -rf \$TMPDIR/x", "echo a > /etc/x", "\$XY f");
my @B = ("'", "\"", "\\", "`", "#", " #", "\$(", ")", "(", "\$((", "))", "((", "{", "}", ";", "\n", "<<E\n", "\nE\n", "\${", "case x in x) ", " esac", "export ", "eval ", "read ",
  "[", "]", " -v ", "PWD", "=", " ", "<(", "&", "|", "\$'", "\$\"", "\\\n", "!", "<<", "=~", "\$x", "\$[", "P{W,}D", "*", "?", "~", ">", ",", "..", "\$", "function ", "()", "\$_");
my @W = ("echo \$(BODY)", "echo \"\$(BODY)\"", "echo \$((BODY))", "echo \"\$((BODY))\"", "x=\${y:-BODY}", "echo `BODY`", "cat <<E\n\$(BODY)\nE", "cat <(BODY)", "(BODY)", "{ BODY; }", "echo \$[BODY]", "echo \"\${x:-BODY}\"");
my @I = ("ls *.[ch; CMD", ": ]; CMD", "1 + 2", "\$S * 2", "\$x + (2", "x[CMD]", "\$(date +%s) - 5", "ls; CMD");
# Names with a meaning of their own in bash or zsh, and ordinary ones.
my @N = qw(PS1 prompt PROMPT RPS1 RPROMPT PS2 PROMPT2 PS4 PROMPT4 HISTCHARS histchars WATCH watch argv status pipestatus USERNAME BASH_COMMAND
  DIRSTACK PSVAR psvar FIGNORE fignore MATCH match mbegin mend REPLY IFS path MAILPATH mailpath cdpath _ OLDPWD funcstack FUNCNAME S x n t0 start total);
my @H = (">&2", "2>&1", "<&-", ">f", "2>f", ">&1x", ">&1awk", "&>f", "<f", "{S}>f");
# hide LINE: a plain-looking line with one thing changed that a reader of the first word, or of the word
# after a command, would miss: a redirection between two words, a word quoted, put in a $(...) or given
# in a brace, more words after a command that is whole, or another command put before the line.
sub hide {
  my @x = split / /, shift; my $p = int rand @x; my $r = rand;
  if ($r < 0.35) { splice @x, $p + (rand() < 0.8), 0, pick(@H) }
  elsif ($r < 0.5) { $x[$p] = "'$x[$p]'" if $x[$p] !~ /'/ }
  elsif ($r < 0.65) { $x[$p] = "\$(echo $x[$p])" if $x[$p] =~ /^[A-Za-z0-9%.=\/-]+$/ }
  elsif ($r < 0.72) { $x[$p] = "{$x[$p],}" if $x[$p] =~ /^[A-Za-z0-9%.=\/-]+$/ }
  elsif ($r < 0.86) { unshift @x, pick("set -e", "set -euo pipefail", "printf", "printf %s", "echo", "true", "X=1", "if", "{", "}", "done", "[[ a ]]", ">f", ">&1awk", "!", "for i in 1") }
  else { push @x, pick("'a[1]'", "S=x", "-v S{,}", "; }", "2>&1", "&& S=5", "| S=5") }
  return join " ", @x;
}
# named: a name given a number, used in arithmetic, with a line between them.
sub named {
  my $n = pick(@N); my $v = pick("5", "5", "5", "\$(date +%s)", "'a[1]'");
  my @l = ("$n=$v", pick("echo \$(( \$$n + 1 ))", "echo \"\$(( \$$n * 2 ))\"", "echo \$(( \${$n} - 1 ))"));
  splice @l, int rand 3, 0, pick(pick(@N) . "='a[1]'", pick(@N) . "=7", "true", "$n=\$x", "$n+=x", "echo $n") if rand() < 0.5;
  return @l;
}
# near: lines of the plain forms with one thing wrong at most, where only being plain changes the verdict.
my @C = ("printf -v P{W,}D %s /", "printf -v P{W,}D %s /", "printf %s P{W,}D", "export P{W,}D=/", "awk export P{W,}D=/", "echo P{W,}D", "true P{W,}D", "test 1 -eq 1");
my @O = ("true", "ls -l", "echo a", "for i in 1 2; do echo a; done", "[ -f a ]", "set -euo pipefail", "set -e", "awk '{a[i]=1; b=2}' f");
sub near {
  my @l;
  if (rand() < 0.5) {
    my $c = pick(@C);
    $c =~ s/ / pick(" ", " @{[pick(@H)]} ", " ")/e; $c = hide($c) if rand() < 0.5;
    @l = ($c, "rm -rf \$PWD/etc");
  }
  else { @l = named(); if (rand() < 0.3) { my $p = int rand @l; $l[$p] = hide($l[$p]) } }
  splice @l, int rand @l, 0, pick(@O) if rand() < 0.4;
  my $t = shift @l; $t .= pick("; ", "\n", "; ", " && ", " &&\n", " |\n") . $_ for @l;
  return $t;
}
sub line {
  return near() if rand() < 0.5;
  my @l;
  if (rand() < 0.35) {
    my $w = pick(@W); my $i = pick(@I); $w =~ s/BODY/$i/; if (rand() < 0.3) { (my $u = pick(@W)) =~ s/BODY/$w/; $w = $u }
    my $c = pick(@D); $w =~ s/CMD/$c/g; push @l, $w;
  }
  push @l, "XY=$tmp/lane/x" if rand() < 0.3;
  push @l, pick(@P) for 0 .. rand 3;
  splice @l, rand @l, 0, pick(@S) if rand() < 0.35;
  if (rand() < 0.35) { my $p = int rand @l; $l[$p] = hide($l[$p]) }
  push @l, pick(@D);
  my $t = shift @l; $t .= pick("; ", "\n", " && ", "; ", " | ") . $_ for @l;
  if (rand() < 0.4) {
    for (0 .. rand 3) {
      my $p = int rand 1 + length $t; my $r = rand;
      if ($r < 0.6) { substr($t, $p, 0) = pick(@B) }
      elsif ($r < 0.85) { substr($t, $p, 1) = "" if $p < length $t }
      else { my $d = substr($t, rand length $t, 1 + rand 12); substr($t, $p, 0) = $d }
    }
  }
  return $t;
}
# --- judging ---
my $J = JSON::PP->new->canonical->ascii->allow_nonref;
sub judge {
  my ($h, $c, $cwd) = @_;
  my $f = "$tmp/in.$$";
  open my $o, ">", $f or die "$f: $!"; print $o $J->encode({ tool_name => "Bash", tool_input => { command => $c }, cwd => $cwd }); close $o;
  my $pid = open my $r, "-|"; die "fork: $!" unless defined $pid;
  # A process group, a limit on processor time and, where the system has one, on memory.
  if (!$pid) { setpgrp; open STDIN, "<", $f; open STDERR, ">", "/dev/null"; exec "bash", "-c", 'ulimit -t 40; ulimit -v 4000000; exec bash "$1"', "judge", $h or exit 127 }
  my $out = eval { local $SIG{ALRM} = sub { die "late\n" }; alarm 60; local $/; my $x = <$r>; alarm 0; $x // "" };
  # Nothing of a call stays behind.
  if ($@) { kill "TERM", $pid; select undef, undef, undef, 1; kill -9, $pid; close $r; return "late" }
  close $r; my $st = $?; kill -9, $pid; return "error" if $st;
  return "allow" if $out !~ /\S/;
  my $d = $J->decode($out)->{hookSpecificOutput};
  return $d->{permissionDecisionReason} =~ /ls-deadline/ ? "late" : $d->{permissionDecision};
}
my %R = (allow => 0, ask => 1, deny => 2);
my %n = map { $_ => 0 } qw(cases plain looser listed late error found);
my @c = map { [$_, line()] } 1 .. $cases;
my @kids;
for my $j (0 .. $jobs - 1) {
  my $pid = open my $r, "-|"; die "fork: $!" unless defined $pid;
  if (!$pid) {
    for my $x (grep { $_->[0] % $jobs == $j } @c) {
      my ($i, $c) = @$x; my $cwd = $i % 4 ? "lane" : "main";
      my $new = judge($hook, $c, "$tmp/$cwd");
      # A denied command cannot be looser.
      my $old = $new eq "deny" ? "deny" : judge($base, $c, "$tmp/$cwd");
      print join("\t", plain($c), $old, $new, $cwd, $J->encode($c)), "\n";
    }
    close STDOUT; exit 0;
  }
  push @kids, $r;
}
for my $r (@kids) {
  while (<$r>) {
    chomp; my ($pl, $old, $new, $cwd, $c) = split /\t/, $_, 5;
    $n{cases}++; $n{plain} += $pl;
    if ($old eq "error" or $new eq "error" or ($new eq "late" and $old ne "late")) { $n{error}++; print "$old\t$new\t$cwd\t$c\n"; next }
    if ($old eq "late") { $n{late}++; next }
    next if $R{$new} >= $R{$old};
    $n{looser}++;
    if ($pl) { $n{listed}++; print "listed\t$old\t$new\t$cwd\t$c\n" if $list }
    else { $n{found}++; print "$old\t$new\t$cwd\t$c\n" }
  }
  close $r or $n{error}++;
}
$n{error}++ if $n{cases} != $cases;
print STDERR "lane-safety-looser: $n{cases} cases (seed $seed), $n{plain} plain; looser $n{looser}, of them plain $n{listed}, FOUND $n{found}; base out of time $n{late}, error $n{error}\n";
exit($n{found} || $n{error} ? 1 : 0);
PERL
exit "$rc"
