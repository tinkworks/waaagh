#!/usr/bin/env bats
# worktree-gc.sh targets (#812): the build folders of finished lanes. One test per reason to keep a
# folder, a build that starts between the checks, odd names, and what is never touched.
# Run: bats worktree-gc.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)   # macOS: /var is a link to /private/var
  T=$BATS_TEST_TMPDIR
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export FX="$T/fx" PATH="$T/bin:$PATH" ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_BUILD_ROOT="$T/build"
  unset ORCHESTRATE_GC_SKIP_REPOS WAAAGH_LANE_FORBID
  mkdir -p "$T/bin" "$FX" "$T/state/acme__widget"
  stub_spectra
  : >"$T/spectra-cwds"   # nobody works in any tree
  # Folders made now are old at a clock 10 hours ahead. Metadata times cannot be set back, so the
  # clock moves, not the files.
  export ORCHESTRATE_NOW=$(($(date +%s) + 36000))
  # gh pr list --head B prints $FX/pr-<B, / as _> (default: no pull request); $FX/gh-fails fails it.
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/gh-calls"
[ ! -e "$FX/gh-fails" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
if [ "$1" = api ]; then cat "$FX/repo-${2##*/}" 2>/dev/null || echo '{"fork":false}'; exit; fi
h="" r=""; while (($#)); do [ "$1" = --head ] && h=$2; [ "$1" = --repo ] && r=$2; shift; done
cat "$FX/pr-${r//\//_}-${h//\//_}" 2>/dev/null || cat "$FX/pr-${h//\//_}" 2>/dev/null || echo '[]'
STUB
  # One mount, plus the lines of $FX/mounts.
  cat >"$T/bin/mount" <<'STUB'
#!/usr/bin/env bash
[ ! -e "$FX/mount-fails" ] || exit 1
echo "root on / (stub)"; cat "$FX/mounts" 2>/dev/null || true
STUB
  chmod +x "$T/bin/gh" "$T/bin/mount"
  # A name of its own: a command line names a folder by its last two parts, and ps is the host's.
  M="$T/main" R="$T/wt/widget-$$-$BATS_TEST_NUMBER"
  mkdir -p "$R"
  git init -q -b main "$M"
  git -C "$M" remote add origin https://github.com/acme/widget.git
  printf 'target/\n' >"$M/.gitignore"; echo '[package]' >"$M/Cargo.toml"
  git -C "$M" add -A; git -C "$M" commit -qm init
  pid=""
  cd "$T"
}
teardown() { [ -z "$pid" ] || { kill "$pid"; wait "$pid"; } 2>/dev/null || true; }

# built DIR: a cargo build folder at DIR.
built() { mkdir -p "$1/debug/deps"; echo '# This file is a cache directory tag created by cargo.' >"$1/CACHEDIR.TAG"; : >"$1/debug/.cargo-lock"; head -c 40960 /dev/zero >"$1/debug/deps/out"; }
# tree DIR BRANCH: a worktree with a build folder.
tree() { git -C "$M" worktree add -q -b "$2" "$1" main; built "$1/target"; }
# lane NAME: a tree on branch work/NAME with a merged pull request.
lane() { tree "$R/$1" "work/$1"; echo '[{"state":"MERGED"}]' >"$FX/pr-work_$1"; }
gc() { run "$SCRIPTS/worktree-gc.sh" targets --worktree-root "$T/wt" "$@"; }
# why PATH: the verdict and the reason of PATH's row.
why() { printf '%s\n' "$output" | P=$1 awk -F'\t' '$3 == ENVIRON["P"] { print $1 ": " $4 }'; }
# kept NAME REASON [ROW]: --apply keeps lane NAME's folder, for REASON, on the row of ROW (default the worktree).
kept() {
  gc --apply
  [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
  [[ "$(why "${3:-$R/$1}")" == "keep: $2"* ]] || { echo "want: $2, got: $output"; return 1; }
  [ -e "$R/$1/target/debug/deps/out" ] || { echo "deleted"; return 1; }
  [[ "$output" == *$'total\t0.0 GB\t0 folders'* ]]
}
# listed NAME: a dry run would delete lane NAME's folder.
listed() { gc; [[ "$(why "$R/$1/target")" == remove:* ]] || { echo "$output"; return 1; }; }
# compiler DIR: a process whose command line names DIR, its PID in $pid.
compiler() {
  bash -c 'exec -a "rustc --out-dir=$1/debug/deps" sleep 300' x "$1" 3>&- &
  pid=$!
  local i
  for ((i = 0; i < 200; i++)); do
    [[ "$(ps -axww -o args=)" != *"rustc --out-dir=$1/debug"* ]] || return 0
    sleep 0.05
  done
  return 1
}
stamp() { jq -rn --argjson t "$1" '$t | strftime("%Y%m%d%H%M.%S")'; }

@test "a dry run lists a finished lane's target/ and changes nothing; --apply deletes only it" {
  lane a
  echo work >"$R/a/uncommitted"; echo more >>"$R/a/Cargo.toml"
  before=$(cd "$R/a" && find . | sort)
  gc
  [ "$status" -eq 0 ]
  [[ "$(why "$R/a/target")" == "remove: idle 6h, merged pull request (dry run"* ]]
  [[ "$output" == *$'total\t0.0 GB\t1 folders\tdry run: nothing deleted'* ]]
  [ "$(cd "$R/a" && find . | sort)" = "$before" ]
  gc --apply
  [ "$status" -eq 0 ]
  [ "$(why "$R/a/target")" = "removed: idle 6h, merged pull request" ]
  [ ! -e "$R/a/target" ]
  [ "$(cat "$R/a/uncommitted")" = work ]
  [ "$(git -C "$R/a" status --porcelain)" = $' M Cargo.toml\n?? uncommitted' ]
  gc --apply
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]   # nothing left to say but the total
}

@test "a closed or missing pull request counts as finished; a lane that ended in lanes.tsv too" {
  lane closed; echo '[{"state":"CLOSED"}]' >"$FX/pr-work_closed"
  lane none; rm "$FX/pr-work_none"
  printf '%s\twork/none\t1\tx\t-\tmerged\n' "$R/none" >"$T/state/acme__widget/lanes.tsv"
  gc --apply
  [ "$(why "$R/closed/target")" = "removed: idle 6h, closed pull request" ]
  [ "$(why "$R/none/target")" = "removed: idle 6h, no pull request" ]
}

@test "kept: an open pull request, by the branch's name or the name it is pushed to; one that cannot be read" {
  lane a; echo '[{"state":"CLOSED"},{"state":"OPEN"}]' >"$FX/pr-work_a"
  kept a "its pull request is open"
  echo '[]' >"$FX/pr-work_a"; echo '[{"state":"OPEN"}]' >"$FX/pr-other"
  git -C "$M" config branch.work/a.merge refs/heads/other
  kept a "its pull request is open"
  : >"$FX/gh-fails"
  kept a "its pull request cannot be read"
}

@test "kept: an active lane, by its path or its branch; not another repository's branch of that name" {
  lane a
  printf '# note\n%s\tx\t1\tf\t-\tactive\n' "$R/a" >"$T/state/acme__widget/lanes.tsv"
  kept a "an active lane (lanes.tsv: active)"
  printf 'old/path\twork/a\t1\tf\t-\trunning; stacked\n' >"$T/state/acme__widget/lanes.tsv"
  kept a "an active lane (lanes.tsv: running; stacked)"
  [ ! -e "$FX/gh-calls" ]   # told without GitHub
  mkdir -p "$T/state/acme__other"; mv "$T/state/acme__widget/lanes.tsv" "$T/state/acme__other/"
  listed a
}

@test "kept: the orchestrator's checkout (working directory, --keep, the two forbidden lists, the daemon's binary)" {
  lane a; mkdir "$R/a/sub"
  cd "$R/a/sub"; kept a "the orchestrator's checkout"; cd "$T"
  gc --apply --keep "$R/a"
  [[ "$(why "$R/a")" == "keep: the orchestrator's checkout"* ]]
  export WAAAGH_LANE_FORBID="/none:$R/a"; kept a "the orchestrator's checkout"; unset WAAAGH_LANE_FORBID
  ORCHESTRATE_WAAAGH="$R/a/target/debug/deps/out"; kept a "the orchestrator's checkout"
  ORCHESTRATE_WAAAGH="$T/bin/waaagh"; listed a
  printf '# mine\n%s\n' "$R/a" >"$T/state/lane-forbidden"
  kept a "the orchestrator's checkout"
}

@test "kept: a repository another orchestrator owns, by flag or setting" {
  lane a
  gc --apply --skip-repo 'acme/*'
  [ "$(why "$R/a")" = "keep: another orchestrator's repository (acme/*)" ]
  export ORCHESTRATE_GC_SKIP_REPOS="x widget"
  kept a "another orchestrator's repository (widget)"
}

@test "kept: locked, a protected branch, a detached HEAD, an origin outside GitHub, a main checkout, a broken .git" {
  lane a
  git -C "$M" worktree lock "$R/a"; kept a "locked"; git -C "$M" worktree unlock "$R/a"
  git -C "$R/a" checkout -q -b release/1; kept a "protected branch release/1"
  git -C "$R/a" checkout -q --detach; kept a "detached HEAD"
  git -C "$R/a" checkout -q work/a
  git -C "$M" remote set-url origin /srv/widget.git; kept a "its origin is not on GitHub"
  git -C "$M" remote set-url origin git@github.com:acme/widget.git
  mv "$R/a/.git" "$T/dotgit"
  echo "gitdir: $T/gone" >"$R/a/.git"; kept a "git cannot read this worktree"
  rm "$R/a/.git"; git init -q "$R/a"; kept a "not a linked worktree"
  rm -rf "$R/a/.git"; mv "$T/dotgit" "$R/a/.git"
  listed a   # and each was the only reason
}

@test "kept: a process working inside it, or one naming it in its command line" {
  lane a
  printf '77\t%s\n' "$R/a/crates" >"$T/spectra-cwds"
  kept a "a process is working inside it (pid 77)"
  : >"$T/spectra-cwds"
  compiler "$R/a/target"   # started elsewhere, writing here
  kept a "a process names it in its command line (pid $pid)"
}

@test "kept: a cargo build that holds the folder's lock, also below a target triple" {
  lane a; mkdir -p "$R/a/target/wasm32/debug"; : >"$R/a/target/wasm32/debug/.cargo-lock"
  mkdir -p "$R/a/target/wasm32/debug/deps"
  for l in debug wasm32/debug; do
    rm -f "$T/held" "$T/go"; mkfifo "$T/held" "$T/go"
    perl -MFcntl=:flock -e 'open(my $f, "<", $ARGV[0]) or die; flock($f, LOCK_EX) or die;
      open(my $h, ">", $ARGV[1]) or die; close $h; open(my $g, "<", $ARGV[2]) or die; <$g>' \
      /dev/fd/9 "$T/held" "$T/go" 9<"$R/a/target/$l/.cargo-lock" 3>&- &
    pid=$!
    cat "$T/held"
    kept a "a cargo build holds its lock" "$R/a/target"
    echo >"$T/go"; wait "$pid" || true; pid=""
  done
  listed a
}

@test "an entry with a git checkout or repository below it stays; the rest goes" {
  lane a; mkdir -p "$R/a/target/tmp/case/clone/.git" "$R/a/target/debug/build/x/origin.git"
  gc --apply
  [[ "$(why "$R/a/target")" == "removed: "*"; stays: debug/build, tmp" ]]
  [ -d "$R/a/target/tmp/case/clone/.git" ]
  [ -d "$R/a/target/debug/build/x/origin.git" ]
  [ ! -e "$R/a/target/debug/deps" ]
}

@test "a longer name that starts alike is another worktree" {
  lane a; lane a-2
  compiler "$R/a-2/target"
  gc
  [[ "$(why "$R/a-2")" == "keep: a process names it"* ]]
  [[ "$(why "$R/a/target")" == remove:* ]]
  # Nor is a lane of the same name in another repository, whose target/ is also .../a/target.
  kill "$pid"; wait "$pid" || true
  mkdir -p "$T/other/a/target"; compiler "$T/other/a/target"
  gc --apply
  [[ "$(why "$R/a/target")" == removed:* ]]
}

@test "spectra or ps unreadable: a dry run keeps everything, --apply without spectra refuses with exit 5" {
  lane a
  export SPECTRA_STUB_FAIL_OWNER=1
  gc
  [ "$status" -eq 0 ]
  [ "$(why "$R/a")" = "keep: cannot check processes: spectra owner --under failed" ]
  gc --apply
  [ "$status" -eq 5 ]
  [ -d "$R/a/target" ]
  unset SPECTRA_STUB_FAIL_OWNER
  printf '#!/bin/sh\nexit 1\n' >"$T/bin/ps"
  gc; [ "$(why "$R/a")" = "keep: cannot check processes: ps failed" ]
}

@test "kept: changed in the last N hours, by modification time or, for a copy that keeps old times, by metadata" {
  lane a
  TZ=UTC touch -t "$(stamp $((ORCHESTRATE_NOW - 3600)))" "$R/a/target/debug/deps/out"
  kept a "changed in the last 6h" "$R/a/target"
  gc --older-than-hours 0
  [[ "$(why "$R/a/target")" == "remove: idle 0h"* ]]
  find "$R/a/target" -exec touch -t 202601010000 {} +   # old files, copied here just now
  ORCHESTRATE_NOW=$(date +%s)
  kept a "changed in the last 6h" "$R/a/target"
}

@test "kept: a target/ that is a symlink, and what it points at" {
  lane a
  mv "$R/a/target" "$T/shared"; ln -s "$T/shared" "$R/a/target"
  printf 'target\n' >>"$M/.git/info/exclude"
  kept a "a symlink" "$R/a/target"
  [ -L "$R/a/target" ]
}

@test "kept: a worktree or a repository folder reached through a symlink" {
  lane a
  mkdir -p "$T/wt2/plain"; ln -s "$R" "$T/wt2/repo"; ln -s "$R/a" "$T/wt2/plain/l"
  run "$SCRIPTS/worktree-gc.sh" targets --worktree-root "$T/wt2" --apply
  [ "$status" -eq 0 ]
  [ "$(why "$T/wt2/repo")" = "keep: a symlink" ]
  [ "$(why "$T/wt2/plain/l")" = "keep: a symlink" ]
  [ -d "$R/a/target" ]
}

@test "kept: a mount at the folder or inside it, and mounts that cannot be read" {
  lane a
  echo "disk on $R/a/target (apfs, local)" >"$FX/mounts"; kept a "a mount" "$R/a/target"
  echo "disk on $R/a/target/debug type ext4 (rw)" >"$FX/mounts"; kept a "a mount" "$R/a/target"
  echo "disk on $R/a/target-2 (apfs, local)" >"$FX/mounts"; listed a
  : >"$FX/mount-fails"; kept a "cannot read the mounts" "$R/a/target"
}

@test "kept: checked in, not ignored, not cargo's, partly unreadable" {
  lane a
  git -C "$R/a" add -f target/CACHEDIR.TAG; kept a "checked in" "$R/a/target"
  git -C "$R/a" rm -q --cached target/CACHEDIR.TAG
  : >"$R/a/.gitignore"; kept a "not ignored by git" "$R/a/target"
  git -C "$R/a" checkout -q .gitignore
  rm "$R/a/target/CACHEDIR.TAG"; kept a "not a cargo build folder" "$R/a/target"
  : >"$R/a/target/.rustc_info.json"
  mv "$R/a/Cargo.toml" "$T/"; kept a "not a cargo build folder" "$R/a/target"; mv "$T/Cargo.toml" "$R/a/"
  if [ "$(id -u)" -ne 0 ]; then   # root reads everything
    mkdir "$R/a/target/debug/deps/shut"; chmod 000 "$R/a/target/debug/deps/shut"
    run kept a "part of it cannot be read" "$R/a/target"
    chmod 755 "$R/a/target/debug/deps/shut"
    [ "$status" -eq 0 ]
  fi
  listed a
}

@test "a build that starts between the listing and the deletion keeps its folder" {
  lane a
  # The process shows up at the 2nd reading: 1 is the listing, 2 right before anything moves.
  printf '88\t%s\n' "$R/a" >"$T/spectra-late-cwds"; echo 2 >"$T/spectra-late-at"
  kept a "a process is working inside it (pid 88)" "$R/a/target"
  [ "$(cat "$T/spectra-owner-n")" -eq 2 ]
  rm "$T/spectra-late-cwds" "$T/spectra-late-at"
  # A build that came and went while the folder was sized leaves a changed file.
  export R SOON; SOON=$(stamp "$ORCHESTRATE_NOW")
  printf '#!/bin/sh\nTZ=UTC touch -t "$SOON" "$R/a/target/debug/deps/out"\necho "40 total"\n' >"$T/bin/du"; chmod +x "$T/bin/du"
  kept a "changed in the last 6h" "$R/a/target"
}

@test "the folder is swapped for a symlink, or its lane claimed, while it is sized: kept" {
  lane a
  export R T
  printf '#!/bin/sh\nmv "$R/a/target" "$T/moved"; ln -s "$T/moved" "$R/a/target"; echo "40 total"\n' >"$T/bin/du"; chmod +x "$T/bin/du"
  kept a "a symlink" "$R/a/target"
  rm "$R/a/target"; mv "$T/moved" "$R/a/target"
  printf '#!/bin/sh\nprintf "%%s\\tb\\t1\\tf\\t-\\tactive\\n" "$R/a" >"$T/state/acme__widget/lanes.tsv"; echo "40 $2"\n' >"$T/bin/du"
  kept a "an active lane" "$R/a/target"
}

@test "a build that starts as the folder is renamed gets it back" {
  lane a
  printf '88\t%s\n' "$R/a" >"$T/spectra-late-cwds"; echo 3 >"$T/spectra-late-at"   # after the rename
  kept a "a process is working inside it (pid 88); put back" "$R/a/target"
  [ -z "$(find "$R/a" -name '.waaagh-gc-*')" ]
}

@test "a build that made new output right after the move keeps both; the next sweep takes the old one" {
  lane a; mkdir "$R/a/target/doc"; : >"$R/a/target/doc/help.html"
  printf '88\t%s\n' "$R/a" >"$T/spectra-late-cwds"; echo 3 >"$T/spectra-late-at"
  export R
  # ps runs after each spectra call: at the third, the build has its own debug/deps.
  printf '#!/bin/sh\n[ "$(cat "%s/spectra-owner-n")" != 3 ] || { mkdir -p "$R/a/target/debug/deps"; echo new >"$R/a/target/debug/deps/new"; }\nexec /bin/ps "$@"\n' "$T" >"$T/bin/ps"
  gc --apply
  rm "$T/spectra-late-cwds" "$T/spectra-late-at"
  printf '#!/bin/sh\nexec /bin/ps "$@"\n' >"$T/bin/ps"
  [[ "$(why "$R/a/target")" == "keep: a process is working inside it (pid 88); new files were made, the old ones are in .waaagh-gc-$ORCHESTRATE_NOW-"* ]]
  [ "$(cat "$R/a/target/debug/deps/new")" = new ]
  [ -e "$R/a/target/doc/help.html" ]   # put back: nothing new stood there
  [ -e "$(echo "$R/a/target"/.waaagh-gc-*/debug/deps/out)" ]
  [ -z "$(git -C "$R/a" status --porcelain)" ]
  gc --apply
  [ "$(why "$R/a/target")" = "removed: idle 6h, merged pull request" ]
  [ ! -e "$R/a/target" ]
}

@test "a sweep killed halfway leaves its directory in the folder, and the next one takes it; not while it runs" {
  lane a; id=a-$(printf '%s' "$R/a" | cksum | awk '{ print $1 }')
  mkdir -p "$T/build/$id/xdg-cache/x"; echo "$R/a" >"$T/build/$id/.worktree"
  export T   # rm kills the sweep in the middle of its first and second deletion
  printf '#!/bin/sh\ncase "$*" in *.waaagh-gc-*) for p; do :; done; /bin/rm -rf "$p/debug"; kill -9 "$PPID"; exit 1 ;; esac\nexec /bin/rm "$@"\n' >"$T/bin/rm"; chmod +x "$T/bin/rm"
  gc --apply
  [ "$status" -eq 137 ]
  left=$(echo "$R/a/target"/.waaagh-gc-*); [ -d "$left" ]
  [ ! -e "$R/a/target/CACHEDIR.TAG" ]   # all of it was aside
  # A live sweep's directory is that sweep's.
  sleep 300 3>&- & pid=$!
  mv "$left" "$R/a/target/.waaagh-gc-1-$pid"
  /bin/rm "$T/bin/rm"
  gc --apply
  [ "$(why "$R/a/target")" = "keep: another sweep is working on it (pid $pid)" ]
  [ -d "$R/a/target/.waaagh-gc-1-$pid" ]
  kill "$pid"; wait "$pid" || true; pid=""
  mkdir -p "$T/build/$id/.waaagh-gc-1-999999/xdg-cache"; : >"$T/build/$id/.waaagh-gc-1-999999/xdg-cache/y"
  gc --apply
  [ "$status" -eq 0 ]
  [ ! -e "$R/a/target" ]
  [ "$(ls -A "$T/build/$id" 2>/dev/null)" = .worktree ]
}

@test "files people wrote stay, wherever they are in target/, and are named; cargo's own go" {
  lane a; t=$R/a/target
  echo sh >"$t/gates.sh"; echo py >"$t/lints.py"; mkdir -p "$t/trees/src" "$t/none"; echo rs >"$t/trees/src/main.rs"
  echo note >"$t/debug/notes.md"; echo sh >"$t/debug/b.sh"; echo 'b: x' >"$t/debug/b.d"
  mkdir -p "$t/release/build/w/0123456789abcdef/out" "$t/release/.fingerprint" "$t/aarch64-apple-darwin/ci/deps" "$t/aarch64-apple-darwin/doc" "$t/doc" "$t/tmp"
  : >"$t/aarch64-apple-darwin/ci/.cargo-lock"; : >"$t/aarch64-apple-darwin/doc/notes.md"; : >"$t/doc/help.html"; : >"$t/tmp/x"
  elf() { printf '\177ELF' >"$1"; }
  elf "$t/release/w"; elf "$t/release/build/w/0123456789abcdef/out/w-0123456789abcdef"   # cargo's newer layout
  elf "$t/debug/old-tool"                                                                # a copy somebody kept
  elf "$t/debug/two"; echo "$R/a/debug/two: src/main.rs" >"$t/debug/two.d"
  built "$t/clippy"; echo mine >"$t/clippy/list.txt"
  gc
  [[ "$(why "$t")" == "remove: idle 6h, merged pull request; stays: "*"debug/b.d, "*" more (dry run"* ]]
  gc --apply
  [ "$status" -eq 0 ]
  [[ "$(why "$t")" == "removed: "*"; stays: "* ]]
  [ "$(cd "$t" && find . ! -type d | sort | tr '\n' ' ')" = "./CACHEDIR.TAG ./aarch64-apple-darwin/doc/notes.md ./clippy/CACHEDIR.TAG ./clippy/list.txt ./debug/b.d ./debug/b.sh ./debug/notes.md ./debug/old-tool ./gates.sh ./lints.py ./trees/src/main.rs " ]
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 36000))
  gc
  [[ "$(why "$t")" == "keep: nothing in it that a build tool made: "* ]]
  [[ "$output" == *"gates.sh"* ]]
}

@test "an active lane's worktree, or a repository, nested in a finished lane is not judged by it" {
  lane a; printf '.claude/\nvendor/\n' >>"$M/.git/info/exclude"
  in=$R/a/.claude/worktrees; mkdir -p "$in"
  tree "$in/x" work/x; echo '[{"state":"OPEN"}]' >"$FX/pr-work_x"
  git init -q "$R/a/vendor"; echo '[package]' >"$R/a/vendor/Cargo.toml"; built "$R/a/vendor/target"
  git -C "$R/a/vendor" add -A; git -C "$R/a/vendor" commit -qm x
  mkdir -p "$R/a/bare/objects" "$R/a/bare/refs"; echo '[package]' >"$R/a/bare/Cargo.toml"; built "$R/a/bare/target"
  gc --apply
  [ "$status" -eq 0 ]
  [ "$(why "$in/x/target")" = "keep: in another checkout: .claude/worktrees/x" ]
  [ "$(why "$R/a/vendor/target")" = "keep: in another checkout: vendor" ]
  [ "$(why "$R/a/bare/target")" = "keep: in another checkout: bare" ]
  [ -z "$(git -C "$R/a/vendor" status --porcelain)" ]
  [ -e "$in/x/target/debug/deps/out" ]; [ -e "$R/a/bare/target/debug/deps/out" ]
  [ ! -e "$R/a/target" ]
}

@test "kept: a process list that is cut short or cannot be written, as on a full disk" {
  lane a
  # ps that stops before this sweep's own row; then awk that dies, as a here-string did.
  printf '#!/bin/sh\necho "1 init"\n' >"$T/bin/ps"; chmod +x "$T/bin/ps"
  gc; [ "$(why "$R/a")" = "keep: cannot check processes: ps failed" ]
  run "$SCRIPTS/worktree-gc.sh" targets --worktree-root "$T/wt" --apply
  [ "$status" -eq 5 ]
  [ -e "$R/a/target/debug/deps/out" ]
  rm "$T/bin/ps"
  # The listing holds, and the reading right before the move fails.
  printf '#!/bin/sh\n[ "$(cat "%s/spectra-owner-n")" -lt 2 ] || exit 1\nexec /bin/ps "$@"\n' "$T" >"$T/bin/ps"; chmod +x "$T/bin/ps"
  rm -f "$T/spectra-owner-n"
  kept a "cannot check processes: ps failed" "$R/a/target"
}

@test "no check reads through a here-string: bash needs a temporary file for one (#812)" {
  run grep -nE '<<<|<<-?[A-Z]' "$SCRIPTS/worktree-gc.sh" "$SCRIPTS/_disk.sh"
  [ "$status" -eq 1 ]
}

@test "kept: an open pull request upstream of a fork, or in another remote's repository" {
  lane a
  echo '{"fork":true,"parent":{"full_name":"up/widget"}}' >"$FX/repo-widget"
  echo '[{"state":"OPEN"}]' >"$FX/pr-up_widget-work_a"
  kept a "its pull request is open"
  echo '{"message":"odd"}' >"$FX/repo-widget"
  kept a "its pull request cannot be read"
  rm "$FX/repo-widget" "$FX/pr-up_widget-work_a"
  git -C "$M" remote add mirror https://github.com/other/widget.git
  echo '[{"state":"OPEN"}]' >"$FX/pr-other_widget-work_a"
  kept a "its pull request is open"
}

@test "names with spaces and other odd characters are deleted; one with a newline or tab is kept, and nothing beside it" {
  i=0
  for n in "a b" "it's \$(x) *" "-rf" "[a]"; do i=$((i + 1)); tree "$R/$n" "w$i"; done
  # Read by line, the first name would be $R/x and then the victim's path.
  mkdir -p "$R/victim"; built "$R/victim/target"
  nl=$R/x$'\n'victim tab=$R/x$'\t'y
  tree "$nl" nl; tree "$tab" tab
  sub="$R/a b/sub"$'\n'"dir"; mkdir -p "$sub"; echo '[package]' >"$sub/Cargo.toml"; built "$sub/target"
  gc --apply
  [ "$status" -eq 0 ]
  for n in "a b" "it's \$(x) *" "-rf" "[a]"; do
    [ "$(why "$R/$n/target")" = "removed: idle 6h, no pull request" ]
    [ ! -e "$R/$n/target" ]
    [ -f "$R/$n/Cargo.toml" ]
  done
  [ -d "$R/victim/target" ]
  [ -d "$nl/target" ]
  [ -d "$tab/target" ]
  [ -d "$sub/target" ]
  [ "$(grep -c 'a control character in its name' <<<"$output")" -eq 3 ]
  [ -z "$(awk -F'\t' 'NF != 4' <<<"$output")" ]   # still one row a line
}

@test "nested workspaces: a cargo target/ up to 3 levels down, none in node_modules" {
  lane a
  for d in x x/y/z x/y/z/w node_modules/p; do mkdir -p "$R/a/$d"; echo '[package]' >"$R/a/$d/Cargo.toml"; built "$R/a/$d/target"; done
  gc --apply
  [ ! -e "$R/a/target" ]
  [ ! -e "$R/a/x/target" ]
  [ ! -e "$R/a/x/y/z/target" ]
  [ -d "$R/a/x/y/z/w/target" ]
  [ -d "$R/a/node_modules/p/target" ]
}

@test "the lane's build dir goes under the same rules, only when its marker names the worktree" {
  lane a; id=a-$(printf '%s' "$R/a" | cksum | awk '{ print $1 }')
  mkdir -p "$T/build/$id/xcode/DerivedData/Build/Products" "$T/build/$id/gradle/project-cache/9.1.0" "$T/build/$id/xdg-cache/x" "$T/build/$id/tmp"
  echo keep >"$T/build/$id/tmp/plan.md"; echo keep >"$T/build/$id/xcode/DerivedData/notes.md"; : >"$T/build/$id/gradle/project-cache/9.1.0/gc.properties"
  : >"$T/build/$id/xdg-cache/x/y"; : >"$T/build/$id/xcode/DerivedData/Build/Products/App"
  echo "$R/other" >"$T/build/$id/.worktree"
  gc --apply
  [ "$(why "$T/build/$id")" = "keep: its .worktree marker does not name this worktree" ]
  [ ! -e "$R/a/target" ]
  echo "$R/a" >"$T/build/$id/.worktree"
  gc --apply
  [ "$(why "$T/build/$id")" = "removed: idle 6h, merged pull request; stays: tmp, xcode/DerivedData/notes.md" ]
  [ "$(cd "$T/build/$id" && find . -type f | sort | tr '\n' ' ')" = "./.worktree ./tmp/plan.md ./xcode/DerivedData/notes.md " ]
}

@test "a folder that cannot be deleted whole is exit 1 and says what is left" {
  [ "$(id -u)" -ne 0 ] || skip "root deletes everything"
  lane a; mkdir "$R/a/target/debug/deps/sub"; : >"$R/a/target/debug/deps/sub/x"; chmod 555 "$R/a/target/debug/deps/sub"
  gc --apply
  chmod -R u+w "$R/a"
  [ "$status" -eq 1 ]
  [[ "$(why "$R/a/target")" == "keep: part of it could not be deleted: .waaagh-gc-"* ]]
}

@test "the roots: the repository's own, --all; and usage errors" {
  lane a
  export ORCHESTRATE_WORKTREE_ROOT="$R"
  run "$SCRIPTS/worktree-gc.sh" targets
  [[ "$(why "$R/a/target")" == remove:* ]]
  WAAAGH_WORKTREE_HOME="$T/wt" run "$SCRIPTS/worktree-gc.sh" targets --all
  [[ "$(why "$R/a/target")" == remove:* ]]
  for bad in "" "targets --older-than-hours x" "targets --keep" "targets --all --worktree-root /" "targets --worktree-root $T/none" "sweep"; do
    # shellcheck disable=SC2086
    run "$SCRIPTS/worktree-gc.sh" $bad
    [ "$status" -eq 2 ]
  done
  ORCHESTRATE_WORKTREE_ROOT="$T/none" run "$SCRIPTS/worktree-gc.sh" targets
  [ "$status" -eq 2 ]
}
