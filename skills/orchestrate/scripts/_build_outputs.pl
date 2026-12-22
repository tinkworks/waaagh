#!/usr/bin/env perl
# worktree-gc.sh's helper (#812): which entries of a build folder a build tool made, and moving them
# aside and back. Perl for flock(2), rename(2) and names of any bytes. It deletes no file: only
# directories that are empty, below a folder it has checked (folder, entries).
#   scan cargo|lane DIR CUTOFF PID   records on stdout, each field ended by a NUL:
#       D <entry>   made by the tool, may go       K <entry>   anything else, stays
#       W <reason>  the whole folder stays         E           the end of a complete listing
#     No E means no answer: the caller keeps the folder.
#   move DIR ASIDE   the entries on stdin (NUL-ended) go to DIR/ASIDE, all of them or none, while
#     every cargo lock among them is held. Exit 0 moved | 1 a build holds a lock | 2 failed
#   back DIR ASIDE   the same entries go back where nothing new stands. Exit 0 all | 2 some stay aside
#   tidy cargo|lane DIR   the entries' parents that are now empty are removed, and an empty DIR (cargo)
use strict;
use warnings;
use Errno qw(EPERM);
use Fcntl qw(:flock);

my $GC = qr/^\.waaagh-gc-\d+-(\d+)\z/;    # what a sweep moved aside
my $LOCK = qr{(?:^|/)\.cargo-(?:[a-z]+-)?lock\z};
my %META = map { $_ => 1 } qw(CACHEDIR.TAG .rustc_info.json .rustdoc_fingerprint.json .future-incompat-report.json);
my %PROFILE = map { $_ => 1 } qw(.fingerprint build deps examples incremental);
my %XCODE = map { $_ => 1 } qw(Build CompilationCache.noindex Index.noindex Logs ModuleCache.noindex
  SDKStatCaches.noindex SourcePackages info.plist);
my %GRADLE = map { $_ => 1 } qw(buildOutputCleanup configuration-cache file-system.probe vcs-1);
my ($root, @del, @keep, @git, %outs);

sub dir_p { return !-l $_[0] && -d _ }
sub file_p { return !-l $_[0] && -f _ }
sub names { opendir(my $h, $_[0]) or exit 2; my @n = sort grep { !/^\.\.?\z/ } readdir $h; closedir $h; return @n }
sub start { open(my $f, '<', $_[0]) or return ''; binmode $f; my $s = ''; read($f, $s, 512); return $s }
sub tagged { return file_p("$_[0]/CACHEDIR.TAG") && start("$_[0]/CACHEDIR.TAG") =~ /created by cargo/ }

# A folder to change: absolute, at least three levels deep, no `..`.
sub folder {
  my $d = shift // '';
  exit 2 unless $d =~ m{^/[^/]+/[^/]+/[^/]} && $d !~ m{(?:^|/)\.\.?(?:/|\z)|//|/\z} && dir_p($d);
  return $d;
}
sub aside { my $q = shift // ''; exit 2 unless $q =~ $GC; return $q }
# The entries on stdin: relative, no empty part, no `..`.
sub entries {
  local $/ = "\0";
  my @e = <STDIN>;
  chomp @e;
  for (@e) { exit 2 if $_ eq '' || m{^/|//|/\z|(?:^|/)\.\.?(?:/|\z)} }
  return @e;
}

# A profile directory (debug, release, a custom one): cargo's lock or fingerprints beside its output.
sub profile {
  my $d = shift;
  return dir_p("$d/.fingerprint") || (file_p("$d/.cargo-lock") && (dir_p("$d/build") || dir_p("$d/deps")));
}
# The out directories of cargo's newer layout: build/<package>/<hash>/out.
sub out_dirs {
  my $b = shift;
  $outs{$b} ||= [grep { dir_p($_) } map { my $p = "$b/$_"; dir_p($p) ? map { "$p/$_/out" } names($p) : () } names($b)];
  return @{ $outs{$b} };
}
# A final artifact in a profile directory: compiled, and named as cargo's own output there is.
sub artifact {
  my ($d, $n) = @_;
  return start("$d/$n") =~ m{^(?:/|[A-Za-z]:\\)[^\n]*:} if $n =~ /\.d\z/ && file_p("$d/$n");
  return dir_p("$d/$n/Contents") if $n =~ /\.dSYM\z/;
  return 0 unless file_p("$d/$n");
  return 0 unless start("$d/$n") =~ /^(?:\x7fELF|\xcf\xfa\xed\xfe|\xce\xfa\xed\xfe|\xca\xfe\xba\xbe|MZ|\0asm|!<arch>\n|rust\0|Microsoft C)/;
  (my $stem = $n) =~ s/\.(?:exe|wasm|rlib|rmeta|a|so|dylib|dll|pdb|dwp)\z//;
  return 1 if file_p("$d/$stem.d");
  (my $under = $stem) =~ tr/-/_/;
  for my $o (dir_p("$d/deps") ? "$d/deps" : (), dir_p("$d/build") ? out_dirs("$d/build") : ()) {
    return 1 if grep { /^(?:\Q$stem\E|\Q$under\E)(?:-[0-9a-f]{16})?(?:\.|\z)/ } names($o);
  }
  return 0;
}

# An entry the tool made goes, unless there is a checkout in it.
sub take {
  my $e = shift;
  if (grep { $_ eq $e || index($_, "$e/") == 0 } @git) { push @keep, $e }
  else { push @del, $e }
}
# walk REL: sorts what is in root/REL into @del and @keep; false when it took nothing.
sub walk {
  my ($rel, $depth) = @_;
  my $d = $rel eq '' ? $root : "$root/$rel";
  my $top = $rel eq '' || tagged($d);
  my $triple = $rel =~ m{(?:^|/)[a-z0-9_.]+-[a-z0-9_]+-[a-z0-9_.-]+\z};
  my ($del0, $keep0, @metas) = (scalar @del, scalar @keep);
  for my $n (names($d)) {
    my ($p, $r) = ("$d/$n", $rel eq '' ? $n : "$rel/$n");
    if (!dir_p($p)) {
      if ($top && $META{$n} && file_p($p)) { push @metas, $r } else { push @keep, $r }
    }
    elsif (!names($p)) { take($r) }    # an empty directory is nobody's work
    elsif ($rel eq '' && $n =~ $GC) { take($r) }
    elsif (profile($p)) {
      for my $e (names($p)) {
        my $q = "$p/$e";
        if (($PROFILE{$e} && dir_p($q)) || ($e =~ $LOCK && file_p($q)) || artifact($p, $e) || (dir_p($q) && !names($q))) { take("$r/$e") }
        else { push @keep, "$r/$e" }
      }
    }
    elsif ($top && $n eq 'tmp') { take($r) }
    elsif (($top || $triple) && $n eq 'doc' && grep { -e "$p/$_" } qw(static.files search.index search-index.js help.html)) { take($r) }
    elsif ($depth < 2 && !-e "$p/.git" && !-l "$p/.git" && !-e "$p/.jj") {
      my $k = @keep;
      if (!walk($r, $depth + 1)) { $#keep = $k - 1; push @keep, $r }    # named once, not file by file
    }
    else { push @keep, $r }
  }
  # The files that say "cargo made this" go last, and only when nothing else stays.
  take($_) for @keep == $keep0 ? @metas : ();
  return @del > $del0;
}
# The lane build dir, by the folders build-dirs.tsv names.
sub lane {
  for my $n (names($root)) {
    my $p = "$root/$n";
    next if $n eq '.worktree';
    if (!dir_p($p)) { push @keep, $n; next }
    if ($n =~ $GC || $n eq 'xdg-cache' || !names($p)) { take($n); next }
    my ($sub, $known) = $n eq 'xcode' ? ('DerivedData', \%XCODE) : $n eq 'gradle' ? ('project-cache', \%GRADLE) : $n eq 'cargo' ? ('target') : ('');
    if ($sub eq '') { push @keep, $n; next }
    for my $s (names($p)) {
      if ($s ne $sub || !dir_p("$p/$s")) { push @keep, "$n/$s"; next }
      if (!$known) { push @keep, "$n/$s" unless tagged("$p/$s") && walk("$n/$s", 1); next }
      for my $e (names("$p/$s")) {
        if ($known->{$e} || ($n eq 'gradle' && $e =~ /^\d+(?:\.\d+)+/)) { take("$n/$s/$e") } else { push @keep, "$n/$s/$e" }
      }
    }
  }
}

sub record { print map { "$_\0" } @_ }
sub why { record('W', $_[0]); close STDOUT; exit 0 }
# found FIND-ARGS...: the paths find prints, relative to root.
sub found {
  my ($each, @args) = @_;
  open(my $f, '-|', 'find', @args) or exit 2;
  local $/ = "\0";
  while (my $p = <$f>) { chomp $p; $each->($p) }
  close $f or why('part of it cannot be read');
}
# parents DIR ENTRY: the directories above ENTRY exist below DIR.
sub parents {
  my ($d, $e) = @_;
  my @p = split m{/}, $e;
  pop @p;
  for my $p (@p) { $d .= "/$p"; mkdir $d; return 0 unless dir_p($d) }
  return 1;
}
# drop_empty DIR ENTRY...: the entries' parents below DIR go when they are empty (rmdir(2) refuses others).
sub drop_empty {
  my ($d, @e) = @_;
  my %p;
  for my $e (@e) { while ($e =~ s{/[^/]*\z}{}) { $p{$e} = 1 } }
  for my $p (sort { length $b <=> length $a } keys %p) { rmdir(folder($d) . "/$p") if dir_p("$d/$p") }
}

my $cmd = shift // '';
if ($cmd eq 'scan') {
  (my $mode, $root, my $cutoff, my $self) = @ARGV;
  $root = folder($root);
  my @aside = grep { $_ =~ $GC } names($root);
  for my $n (@aside) {
    my ($pid) = $n =~ $GC;
    why("another sweep is working on it (pid $pid)") if $pid != $self && (kill(0, $pid) || $! == EPERM);
  }
  my @checkout = ('(', '-name', '*.git', '-o', '-name', '.jj', ')', '-prune', '-print0');
  # One walk: a changed entry is printed twice and ends it; a checkout is printed once.
  my $last = '';
  found(sub { why('changed') if $_[0] eq $last; $last = $_[0]; push @git, substr($last, length($root) + 1) },
    $root, '-mindepth', 1, '-name', '.waaagh-gc-*', '-prune', '-o',
    '(', '-newer', $cutoff, '-o', '-newercm', $cutoff, ')', '-print0', '-print0', '-quit', '-o', @checkout);
  # What a stopped sweep moved aside was old then: it is searched for checkouts only.
  found(sub { push @git, substr($_[0], length($root) + 1) }, "$root/$_", @checkout) for @aside;
  if ($mode eq 'cargo') { walk('', 0) } else { lane() }
  for my $l (grep { $_ =~ $LOCK } @del) {
    open(my $h, '<', "$root/$l") or why('its cargo locks cannot be read');
    flock($h, LOCK_EX | LOCK_NB) or why('a cargo build holds its lock');
  }
  record('D', $_) for @del;
  record('K', $_) for @keep;
  record('E');
  close STDOUT or exit 2;
}
elsif ($cmd eq 'move') {
  my ($d, $q, @e) = (folder($ARGV[0]), aside($ARGV[1]), entries());
  my (@locks, @done);
  # Locks last: a build that waits for one finds a folder that is gone, not half of it.
  @e = ((grep { $_ !~ $LOCK } @e), (grep { $_ =~ $LOCK } @e));
  for my $l (grep { $_ =~ $LOCK } @e) {
    open(my $h, '<', "$d/$l") or exit 2;
    flock($h, LOCK_EX | LOCK_NB) or exit 1;
    push @locks, $h;
  }
  mkdir "$d/$q", 0700 or exit 2;
  for my $e (@e) {
    if (parents("$d/$q", $e) && rename("$d/$e", "$d/$q/$e")) { push @done, $e; next }
    rename("$d/$q/$_", "$d/$_") for reverse @done;
    drop_empty("$d/$q", @e);
    rmdir(folder("$d/$q"));
    exit 2;
  }
}
elsif ($cmd eq 'back') {
  my ($d, $q, @e) = (folder($ARGV[0]), aside($ARGV[1]), entries());
  my $left = 0;
  for my $e (@e) {
    if (-e "$d/$e" || -l "$d/$e" || !parents($d, $e) || !rename("$d/$q/$e", "$d/$e")) { $left = 1 }
  }
  drop_empty("$d/$q", @e);
  rmdir(folder("$d/$q")) or $left = 1;
  exit($left ? 2 : 0);
}
elsif ($cmd eq 'tidy') {
  my ($mode, $d, @e) = ($ARGV[0], folder($ARGV[1]), entries());
  drop_empty($d, @e);
  rmdir($d) if $mode eq 'cargo';
}
else { print STDERR "_build_outputs.pl: scan, move, back or tidy\n"; exit 2 }
