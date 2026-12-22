#!/usr/bin/env bash
# Build folders of finished lanes (#812): lists, and with --apply deletes, the rebuildable output in
# lane worktrees that stay. wt-cleanup.sh removes whole worktrees and needs them clean and pushed;
# campaign-gc.sh cleans campaign state. This one deletes no worktree and no source, so it may also take
# the build folders of a lane with uncommitted work: they come back with the next build.
#
# Usage: worktree-gc.sh targets [--worktree-root DIR | --all] [--older-than-hours N]
#                               [--keep DIR]... [--skip-repo NAME]... [--apply]
#   --worktree-root  look at DIR/<lane> and DIR/<repo>/<lane> (default this repository's root,
#                    orch_worktree_root in _lib.sh)
#   --all            every repository: ${WAAAGH_WORKTREE_HOME:-~/worktrees.noindex}
#   --older-than-hours  nothing in the folder changed for N hours (default 6)
#   --keep           leave the worktree DIR alone
#   --skip-repo      leave a repository another orchestrator owns alone: a glob matched against
#                    owner/repo and repo; also the words of $ORCHESTRATE_GC_SKIP_REPOS
#   --apply          delete; without it nothing changes
# Folders, and what goes from them (_build_outputs.pl knows the layouts). Anything else in one stays,
# the folder with it, and its row names it:
#   - a cargo target/ at most 3 levels below the worktree, beside a Cargo.toml and holding cargo's
#     CACHEDIR.TAG or .rustc_info.json: from each profile directory (debug, release, a custom one, also
#     below a target triple or in a target directory nested in it) cargo's own directories, locks and
#     compiled files; doc/ and tmp/ (CARGO_TARGET_TMPDIR); cargo's own files once nothing else is left
#   - a target.quarantine-*/ there (cargo-seed.sh), likewise
#   - the lane's build dir (_build_dirs.sh, build-dirs.tsv), when its .worktree marker names this
#     worktree: xdg-cache/, Xcode's DerivedData, Gradle's project cache, a cargo target/. Its tmp/ stays
#   - in all of them, what a sweep that was stopped had moved aside (.waaagh-gc-*)
#   An entry with a .git, a *.git or a .jj anywhere below it stays.
# A folder is listed only when ALL of this holds; the reason of a keep row names what did not:
#   - the worktree is a linked git worktree, reached through no symlink, not locked
#   - it is not the orchestrator's checkout: the one this runs in or from, --keep, $WAAAGH_LANE_FORBID
#     (colon list) and <state root>/lane-forbidden; nor the one $ORCHESTRATE_WAAAGH was built in
#   - no lanes.tsv row for its path, or for its branch in its repository, is active: every such row
#     says done, merged, closed or abandoned
#   - its branch is not main, master, develop or release*, and its pull requests are all merged or
#     closed, or it has none, in origin's repository, the one that was forked from and every other
#     GitHub remote's; an unreadable answer or a detached HEAD keeps it
#   - no process works in it (spectra owner --under), names it in its command line (ps: a compiler
#     started elsewhere, a program running from target/), or holds a cargo lock in the folder. An
#     answer that is not whole, as on a full disk, counts as a yes
#   - nothing in the folder was modified, nor its metadata changed (a fresh copy keeps old
#     modification times), in the last N hours
#   - the folder is a real directory and holds no mount; one in the worktree is ignored by git, has no
#     tracked file, and is in no other checkout nested in the lane
#   - no control character (a newline, a tab) is in its path: the listings above are read by line
# --apply asks all of this but the pull request again right before each deletion, takes cargo's locks,
# moves what goes to <folder>/.waaagh-gc-<epoch>-<pid>, asks for processes once more, and only then
# deletes. A build that started in between gets it back; one that starts later makes its own. A sweep
# that is stopped leaves that directory for the next one.
# Output (TSV): remove|removed|keep  <size or ->  <path>  <reason>; last a row
#   total  <size>  <n> folders  <mode>[; free disk before and after]
#   Sizes are du's: an upper bound, since cloned blocks (cargo-seed.sh) are freed with their last copy.
#   A path with a control character is printed quoted (bash %q). Worktrees with no build folder have no row.
# Env: ORCHESTRATE_NOW (clock, tests).
# Exit: 0 | 1 a deletion failed | 2 usage | 5 --apply refused: processes cannot be read
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_build_dirs.sh
source "$here/_build_dirs.sh"
# shellcheck source=_disk.sh
source "$here/_disk.sh"

die() { echo "worktree-gc.sh: $1" >&2; exit 2; }
root="" all=no hours=6 apply=no cmd="" keeps=() skips=()
while (($#)); do
  case "$1" in
    -h | --help) orch_usage; exit 0 ;;
    --worktree-root | --older-than-hours | --keep | --skip-repo)
      [[ -n "${2:-}" ]] || die "$1 needs a value"
      case "$1" in --worktree-root) root=$2 ;; --older-than-hours) hours=$2 ;; --keep) keeps+=("$2") ;; *) skips+=("$2") ;; esac
      shift 2 ;;
    --all) all=yes; shift ;;
    --apply) apply=yes; shift ;;
    targets) cmd=targets; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done
[[ -n "$cmd" ]] || die "usage: worktree-gc.sh targets [--worktree-root DIR | --all] [--older-than-hours N] [--keep DIR]... [--skip-repo NAME]... [--apply]"
[[ "$hours" =~ ^[0-9]{1,6}$ ]] || die "--older-than-hours needs a number of hours"
hours=$((10#$hours))
[[ -z "$root" || "$all" == no ]] || die "--worktree-root or --all, not both"
# Set by a hook or a caller's lane, these would answer for another worktree than the one asked about.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR ORCHESTRATE_LANE_ID
if [[ "$all" == yes ]]; then
  root=${WAAAGH_WORKTREE_HOME:-${HOME:+$HOME/worktrees.noindex}}
elif [[ -z "$root" ]]; then
  root=$(orch_worktree_root) || die "no worktree root here; pass --worktree-root or --all"
fi
[[ -n "$root" && -d "$root" ]] || die "no worktree root: ${root:-HOME is not set}"
root=$(cd "$root" && pwd -P)
set -f   # words of a setting, never file names
# shellcheck disable=SC2206
skips+=(${ORCHESTRATE_GC_SKIP_REPOS:-})
set +f
orch_gh_priority low

real() { [[ -z "$1" ]] || (cd "$1" 2>/dev/null && pwd -P) || true; }   # `cd ""` stays where it is
# checkout DIR: the top of the checkout DIR is in, resolved.
checkout() { real "$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || true)"; }
# The orchestrator's checkouts, resolved, one per line.
own_checkouts() {
  local d
  checkout "$PWD"
  checkout "$here"
  case "${ORCHESTRATE_WAAAGH:-}" in /*/*) checkout "${ORCHESTRATE_WAAAGH%/*}" ;; esac
  for d in ${keeps[@]+"${keeps[@]}"}; do real "$d"; done
  { printf '%s\n' "${WAAAGH_LANE_FORBID:-}" | tr ':' '\n'; [[ ! -e "$forbidden" ]] || cat "$forbidden"; } |
    while IFS= read -r d; do [[ "$d" != /* ]] || real "$d"; done
}
forbidden=$(orch_state_root)/lane-forbidden
[[ ! -e "$forbidden" || -r "$forbidden" ]] || die "cannot read $forbidden"
mine=$(own_checkouts) || die "cannot tell the orchestrator's checkouts"

work=$(mktemp -d "${TMPDIR:-/tmp}/worktree-gc.XXXXXX")
trap 'rm -rf "$work"' EXIT
now=$(orch_now)
# The cutoff as a reference file: -newer (modified) and -newercm (metadata) read it on BSD and GNU find.
TZ=UTC touch -t "$(jq -rn --argjson t "$((now - hours * 3600))" '$t | strftime("%Y%m%d%H%M.%S")')" "$work/cutoff"

human() { awk -v k="$1" 'BEGIN { printf "%.1f GB", k / 1048576 }'; }
row() { # VERDICT SIZE PATH REASON
  local p=$3
  [[ "$p" != *[[:cntrl:]]* ]] || p=$(printf '%q' "$p")
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$p" "$4"
}
device() { stat -c %d "$1" 2>/dev/null || stat -f %d "$1" 2>/dev/null || true; }   # GNU first

# Every check below sets WHY and returns 0 when the folder must be kept.
WHY=""
because() { WHY=$1; }

# Processes, as lines: `C<TAB>pid<TAB>cwd` for those working under DIR..., `A<TAB>pid<TAB>command line`
# for all, then END; or `F<TAB>reason`. Read through pipes only: a here-string needs a temporary file,
# and on a full disk that failed in a way that looked like "nobody". No END, no answer.
proc_lines() {
  local cwds
  cwds=$(proc_cwds "$@") || { printf 'F\tspectra owner --under failed\n'; return 0; }
  [[ -z "$cwds" ]] || printf '%s\n' "$cwds" | LC_ALL=C awk '{ print "C\t" $0 }' || return 1
  # This shell must be in ps's answer, else the answer is not whole.
  ps -axww -o pid=,args= 2>/dev/null | LC_ALL=C awk -v me="$$" '
    { pid = $1; if (pid == me) ok = 1; sub(/^ *[0-9]+ /, ""); if (!seen[$0]++) print "A\t" pid "\t" $0 }
    END { exit !ok }' || { printf 'F\tps failed\n'; return 0; }
  echo END
}
# judge PATH...: reads proc_lines; prints `free`, or why the paths are in use. A command line names a
# path by its last two parts (of the worktree, for a folder in it), so that a link to the worktree root (wt-root.sh migrate) counts too.
judge() {
  local p
  p=$(printf '%s\n' "$@")
  P=$p LC_ALL=C awk -F'\t' '
    BEGIN {
      n = split(ENVIRON["P"], path, "\n")
      for (i = 1; i <= n; i++) {
        if (i > 1 && index(path[i], path[1] "/") == 1) continue   # the first, the worktree, names it already
        w++; m = split(path[i], part, "/"); up = part[m - 1]; need[w] = "/" up "/" part[m]
        sub(/\.noindex$/, "", up); link[w] = "/" up "/" part[m]
      }
    }
    function named(s, t,   k) {
      while ((k = index(s, t)) > 0) { s = substr(s, k + length(t)); if (s !~ /^[A-Za-z0-9._-]/) return 1 }
      return 0
    }
    { last = $0 }
    hit != "" { next }
    $1 == "F" { hit = "cannot check processes: " $2 }
    $1 == "C" { for (i = 1; i <= n; i++) if ($3 == path[i] || index($3, path[i] "/") == 1) hit = "a process is working inside it (pid " $2 ")" }
    $1 == "A" { for (i = 1; i <= w; i++) if (named($0, need[i]) || named($0, link[i])) hit = "a process names it in its command line (pid " $2 ")" }
    END { print (hit != "" ? hit : last == "END" ? "free" : "cannot check processes: the list is not whole") }'
}
# in_use HOW PATH...: a process works in a PATH or names one. HOW: `listed` asks the listing taken at
# the start, `now` the system. Anything but a clear "free" keeps the folder.
in_use() {
  local how=$1 v
  shift
  if [[ "$how" == now ]]; then v=$(proc_lines "$@" | judge "$@") || v=""
  else v=$(judge "$@" <"$work/procs") || v=""; fi
  [[ "$v" != free ]] || return 1
  because "${v:-cannot check processes}"
}

# lane_active WT BRANCH REPO: a lanes.tsv row for the path, or for the branch in a state directory of
# a repository of that name, has not ended.
lane_active() {
  local f st
  for f in "$(orch_state_root)"/*/lanes.tsv; do
    [[ -f "$f" ]] || continue
    st=${f%/lanes.tsv}; st=${st##*__}
    [[ "$st" == "$3" ]] && st=$2 || st=""
    st=$(W=$1 B=$st awk -F'\t' '/^#/ { next }
      ($1 == ENVIRON["W"] || (ENVIRON["B"] != "" && $2 == ENVIRON["B"])) && $NF !~ /^(done|merged|closed|abandoned)$/ && !s { s = ($NF == "" ? "-" : $NF) }
      END { print s }' "$f") || { because "cannot read $f"; return 0; }
    [[ -z "$st" ]] || { because "an active lane (lanes.tsv: ${st:0:40})"; return 0; }
  done
  return 1
}

# slug_of URL: owner/repo of a GitHub URL, else nothing.
slug_of() { printf '%s\n' "$1" | sed -nE -e 's#/$##' -e 's#\.git$##' -e 's#^.*github\.com[:/]+([^/]+/[^/]+)$#\1#p'; }

# wt_kept WT: what keeps the whole worktree, all but its processes and its pull request; sets
# BRANCH (empty when detached) and SLUG.
wt_kept() {
  local wt=$1 g url name
  BRANCH="" SLUG=""
  [[ "$wt" != *[[:cntrl:]]* ]] || { because "a control character in its name: it cannot be checked safely"; return 0; }
  [[ -d "$wt" && ! -L "$wt" && "$(real "$wt")" == "$wt" ]] || { because "reached through a symlink"; return 0; }
  [[ -f "$wt/.git" && ! -L "$wt/.git" ]] || { because "not a linked worktree (a main checkout)"; return 0; }
  [[ "$(real "$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null || true)")" == "$wt" ]] || { because "git cannot read this worktree"; return 0; }
  g=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || { because "git cannot read this worktree"; return 0; }
  [[ ! -e "$g/locked" ]] || { because "locked (git worktree lock)"; return 0; }
  [[ $'\n'"$mine"$'\n' != *$'\n'"$wt"$'\n'* ]] || { because "the orchestrator's checkout, or --keep"; return 0; }
  url=$(git -C "$wt" remote get-url origin 2>/dev/null) || url=""
  SLUG=$(slug_of "$url")
  [[ -n "$SLUG" ]] || { because "its origin is not on GitHub: no pull request to ask about"; return 0; }
  name=${SLUG#*/}
  for g in ${skips[@]+"${skips[@]}"}; do
    # shellcheck disable=SC2053  # glob match intended
    if [[ "$SLUG" == $g || "$name" == $g ]]; then because "another orchestrator's repository ($g)"; return 0; fi
  done
  BRANCH=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null) || BRANCH=""
  if lane_active "$wt" "$BRANCH" "$name"; then return 0; fi
  [[ -n "$BRANCH" ]] || { because "detached HEAD: no branch to match a pull request"; return 0; }
  case "$BRANCH" in main | master | develop | release/* | release-*) because "protected branch $BRANCH"; return 0 ;; esac
  return 1
}

# pr_repos WT: the repositories a pull request of this worktree may be in, into REPOS: origin's, every
# other GitHub remote's, and the one origin was forked from (one read a repository and sweep).
PARENTS=$'\n'
pr_repos() {
  local r s parent
  REPOS=("$SLUG")
  while IFS= read -r r; do
    s=$(slug_of "$(git -C "$1" remote get-url "$r" 2>/dev/null || true)")
    [[ -z "$s" || "$s" == "$SLUG" ]] || REPOS+=("$s")
  done < <(git -C "$1" remote 2>/dev/null)
  if [[ "$PARENTS" != *$'\n'"$SLUG "* ]]; then
    parent=$(orch_run gh-read.sh --json -- api "repos/$SLUG" 2>/dev/null </dev/null |
      jq -er 'if (.fork | type) != "boolean" then error("no repository") elif .fork then .parent.full_name // error("no parent") else "-" end' 2>/dev/null) || return 1
    PARENTS+="$SLUG $parent"$'\n'
  fi
  parent=${PARENTS#*$'\n'"$SLUG "}; parent=${parent%%$'\n'*}
  [[ "$parent" == - ]] || REPOS+=("$parent")
}

# pr_open WT: an open pull request of BRANCH, by its local name and by the name it is pushed to, in
# any of REPOS. Else sets PR to what was found.
pr_open() {
  local up states b r seen=""
  up=$(git -C "$1" config "branch.$BRANCH.merge" 2>/dev/null) || up=""
  up=${up#refs/heads/}
  case "$up" in main | master | develop | "$BRANCH") up="" ;; esac   # what it was cut from, not its own
  pr_repos "$1" || { because "its pull request cannot be read"; return 0; }
  for r in "${REPOS[@]}"; do
    for b in "$BRANCH" ${up:+"$up"}; do
      states=$(orch_run gh-read.sh --json -- pr list --repo "$r" --head "$b" --state all --limit 20 --json state 2>/dev/null </dev/null |
        jq -er 'if type == "array" then [.[].state] | join(",") else error("no list") end' 2>/dev/null) || { because "its pull request cannot be read"; return 0; }
      [[ ",$states," != *,OPEN,* ]] || { because "its pull request is open"; return 0; }
      seen=$seen${states:+,$states}
    done
  done
  PR=no; case "$seen," in *,MERGED,*) PR=merged ;; *,CLOSED,*) PR=closed ;; esac
  return 1
}

# dir_kept WT DIR: what keeps the whole folder DIR of WT, all but processes. Else DEL has the entries a
# build tool made, LEFT the names of anything else, and MODE whose layout it is.
dir_kept() {
  local wt=$1 d=$2 rel mounts hit up key val whole=no
  DEL=() LEFT=() MODE=""
  [[ "$d" != *[[:cntrl:]]* ]] || { because "a control character in its name: it cannot be checked safely"; return 0; }
  [[ ! -L "$d" ]] || { because "a symlink"; return 0; }
  [[ -d "$d" ]] || { because "not a directory"; return 0; }
  [[ "$(real "$d")" == "$d" ]] || { because "reached through a symlink"; return 0; }
  mounts=$(mount 2>/dev/null) && [[ -n "$mounts" ]] || { because "cannot read the mounts"; return 0; }
  [[ "$mounts"$'\n' != *" on $d "* && "$mounts" != *" on $d/"* && -n "$(device "$d")" && "$(device "$d")" == "$(device "${d%/*}")" ]] ||
    { because "a mount"; return 0; }
  case "$d" in
    "$wt"/*)
      MODE=cargo rel=${d#"$wt"/} up=${d%/*}
      # A checkout nested in the lane is another lane's, or somebody's: not judged by this one.
      while [[ "$up" != "$wt" ]]; do
        if [[ -e "$up/.git" || -L "$up/.git" || -e "$up/.jj" || ( -d "$up/objects" && -d "$up/refs" ) ]]; then
          because "in another checkout: ${up#"$wt"/}"; return 0
        fi
        up=${up%/*}
      done
      hit=$(git -C "$wt" ls-files -- ":(top,literal)$rel" 2>/dev/null) || { because "git cannot list its files"; return 0; }
      [[ -z "$hit" ]] || { because "checked in: git tracks files in it"; return 0; }
      git -C "$wt" check-ignore -q -- "$rel" 2>/dev/null || { because "not ignored by git"; return 0; }
      hit=$(printf '%s' "$d"/.waaagh-gc-*)
      [[ -f "${d%/*}/Cargo.toml" && ( -f "$d/CACHEDIR.TAG" || -f "$d/.rustc_info.json" || -n "$hit" ) ]] ||
        { because "not a cargo build folder"; return 0; } ;;
    *)
      MODE=lane
      [[ "$(sed -n 1p "$d/.worktree" 2>/dev/null || true)" == "$wt" ]] || { because "its .worktree marker does not name this worktree"; return 0; } ;;
  esac
  while IFS= read -r -d '' key; do
    [[ "$key" != E ]] || { whole=yes; break; }
    IFS= read -r -d '' val || break
    case "$key" in
      D) DEL+=("$val") ;;
      K) [[ "$val" != *[[:cntrl:]]* ]] || val=$(printf '%q' "$val"); LEFT+=("$val") ;;
      W) [[ "$val" != changed ]] || val="changed in the last ${hours}h"; because "$val"; return 0 ;;
    esac
  done < <(perl "$here/_build_outputs.pl" scan "$MODE" "$d" "$work/cutoff" "$$" 2>/dev/null)
  [[ "$whole" == yes ]] || { because "its contents cannot be listed"; return 0; }
  ((${#DEL[@]})) || { because "nothing in it that a build tool made$(left_names)"; return 0; }
  return 1
}
# left_names: `: a, b, c and 4 more` for LEFT.
left_names() {
  local i s=""
  for ((i = 0; i < ${#LEFT[@]} && i < 5; i++)); do s+="${s:+, }${LEFT[i]}"; done
  ((${#LEFT[@]} <= 5)) || s+=" and $((${#LEFT[@]} - 5)) more"
  printf '%s' "${s:+: $s}"
}

# outputs CMD ARGS...: the helper, with DEL on its stdin.
outputs() { printf '%s\0' "${DEL[@]}" | perl "$here/_build_outputs.pl" "$@" 2>/dev/null; }

# drop WT DIR: the checks again, the longest first; then what the tool made is moved aside under cargo's
# locks, processes are asked for once more, and only then is it deleted. Returns 1 with WHY when the
# folder was kept, 2 when part of it is left. A run stopped anywhere in here leaves
# DIR/.waaagh-gc-<epoch>-<pid>, which the next sweep takes under the same rules.
drop() {
  local wt=$1 d=$2 q=.waaagh-gc-$now-$$ rc=0
  if wt_kept "$wt" || dir_kept "$wt" "$d" || in_use now "$wt" "$d"; then return 1; fi
  outputs move "$d" "$q" || rc=$?
  case "$rc" in
    0) ;;
    1) because "a cargo build holds its lock"; return 1 ;;
    *) because "could not move its contents aside"; return 1 ;;
  esac
  if in_use now "$wt" "$d"; then
    if outputs back "$d" "$q"; then WHY="$WHY; put back"
    else WHY="$WHY; new files were made, the old ones are in $q"; fi
    return 1
  fi
  rm -rf -- "${d:?}/${q:?}" 2>/dev/null || true
  [[ ! -e "$d/$q" ]] || { because "part of it could not be deleted: $q"; return 2; }
  outputs tidy "$MODE" "$d" || true
}

n=0 total=0 failed=0
# folders WT: its candidate folders into the array DIRS.
folders() {
  local p
  DIRS=()
  while IFS= read -r -d '' p; do DIRS+=("$p"); done < <(find "$1" -mindepth 1 -maxdepth 4 \
    \( \( -name .git -o -name node_modules \) -prune \) -o \( \( -name target -o -name 'target.quarantine-*' \) \( -type d -o -type l \) -prune -print0 \) 2>/dev/null)
  p=$(lane_build_dir "$1")
  [[ ! -d "$p" ]] || DIRS+=("$(real "${p%/*}")/${p##*/}")
}
one() { # WT: every row of one worktree
  local wt=$1 d e kb rc size left paths
  folders "$wt"
  ((${#DIRS[@]})) || return 0
  if wt_kept "$wt" || in_use listed "$wt" "${DIRS[@]}"; then row keep - "$wt" "$WHY"; return 0; fi
  local PR=""
  for d in "${DIRS[@]}"; do
    if dir_kept "$wt" "$d"; then
      # Most lane build dirs are empty: nothing to say about those.
      [[ "$MODE" == lane && "$WHY" == "nothing in it that a build tool made" ]] || row keep - "$d" "$WHY"
      continue
    fi
    # One read a worktree, and only when nothing else keeps the folder.
    if [[ -z "$PR" ]] && pr_open "$wt"; then row keep - "$wt" "$WHY"; return 0; fi
    paths=()
    for e in "${DEL[@]}"; do paths+=("$d/$e"); done
    kb=$(du -skc "${paths[@]}" 2>/dev/null | awk '{ k = $1 } END { print k }') || true
    left=$(left_names); left=${left:+; stays$left}
    [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
    size=$(human "$kb")
    if [[ "$apply" == yes ]]; then
      rc=0; drop "$wt" "$d" || rc=$?
      if ((rc)); then
        row keep "$size" "$d" "$WHY"
        ((rc == 1)) || failed=1
        continue
      fi
      row removed "$size" "$d" "idle ${hours}h, $PR pull request$left"
    else
      row remove "$size" "$d" "idle ${hours}h, $PR pull request$left (dry run: --apply deletes it)"
    fi
    n=$((n + 1)) total=$((total + kb))
  done
}

# One listing of the processes for the whole sweep; --apply asks again before each deletion.
{ proc_lines "$root" "$(build_root)" >"$work/procs"; } 2>/dev/null || true
if [[ "$apply" == yes ]]; then
  v=$(judge "$work/nobody" <"$work/procs") || v=""
  [[ "$v" == free ]] || { echo "worktree-gc.sh: who works in the worktrees cannot be told (${v:-no answer}); nothing was deleted" >&2; exit 5; }
fi
disk_read "$root" || true
before=$DISK_FREE_GB
# DIR/<lane>, and DIR/<repo>/<lane> where DIR/<repo> is no checkout itself. Hidden names too.
shopt -s nullglob dotglob
for a in "$root"/*; do
  [[ -d "$a" ]] || continue
  if [[ -L "$a" || -e "$a/.git" ]]; then
    if [[ -L "$a" ]]; then row keep - "$a" "a symlink"; else one "$a"; fi
    continue
  fi
  for b in "$a"/*; do
    [[ -d "$b" ]] || continue
    if [[ -L "$b" ]]; then row keep - "$b" "a symlink"; elif [[ -e "$b/.git" ]]; then one "$b"; fi
  done
done
mode="dry run: nothing deleted; $before GB free"
if [[ "$apply" == yes ]]; then
  disk_read "$root" || true
  mode="deleted; $before GB free before, $DISK_FREE_GB GB after"
fi
printf 'total\t%s\t%s folders\t%s\n' "$(human "$total")" "$n" "$mode"
exit "$failed"
