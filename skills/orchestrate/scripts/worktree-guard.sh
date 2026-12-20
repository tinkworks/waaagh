#!/usr/bin/env bash
# PreToolUse(Bash) hook (#394): keep new worktrees out of Spotlight. Denies `git worktree add PATH`
# and `jj workspace add PATH` when PATH is not below a directory whose name ends in .noindex (which
# Spotlight skips), nor below the lane root (wt-root.sh path), nor in a temp dir, and names the
# path to use instead, as the lane-safety hook names the lane root. Wired by hooks/hooks.json.
#
# Usage: worktree-guard.sh < payload.json      (payload: {"tool_input":{"command"},"cwd"})
#
# The rule, in full (#782, #783). Every case is one reading of it, not a special case; the table
# test in worktree-guard.bats crosses it with every way of running a command.
#  1. Words. The command is split into simple commands and words as the shell would for this
#     purpose (quotes and \ removed; ; & | ( ) and newlines end a command; a comment and a
#     here-document body are text). Leading assignments, redirections (>f 2>&1 <f &>f, also glued to
#     a word), keywords (then do { !) and modifiers (env command time nohup exec builtin) are
#     dropped. What is left is judged by its command word:
#       read    git [options] worktree add [options] PATH and jj [options] workspace add PATH, also
#               after a wrapper (sudo doas nice ionice timeout gtimeout xargs stdbuf setsid chroot
#               find caffeinate arch flock script coproc), and inside a LITERAL body: sh/bash/zsh
#               ... -c BODY and eval WORDS are read by a run of this script on the body, with the
#               same cwd and the variables known so far, so its paths are judged like any other;
#       refused a worktree add in a form it cannot fully read, with a message that says how to write
#               it: as a plain command, with the path spelled out under the lane root. The forms: a
#               body that is itself unreadable (built from a variable or substitution, nested more
#               than 3 deep); the body of trap, watch and env -S; the text a shell reads from a
#               pipe (the pipeline before it), a here-document or here-string, or source
#               /dev/stdin; a command substitution ($( ) or backticks) or an unquoted here-document
#               that substitutes; a $ in the command name or subcommand next to the words worktree
#               add (git $X worktree add, git worktree $X ..., $G worktree add);
#       passed  everything else, however it names a worktree add: a comment, a commit message, echo,
#               grep, rg, find or git grep arguments, a script's arguments (bash t.sh 'worktree
#               add', "$S/x.sh" --note 'git worktree add'), a quoted or non-shell here-document.
#     Out of reach, and passed: git aliases (git -c alias.w='worktree add' w), brace expansion (git
#     worktree {add,PATH}), a function or script that runs git later, and any interpreter that runs
#     git itself (python -c, make).
#  2. Where PATH lands. The directory is KNOWN from the start (the payload's cwd), after `cd`/`pushd`
#     to a literal absolute or relative directory (~ and $HOME too) run by this shell, and by git's
#     -C DIR. It is UNKNOWN from a cd to a $ path, ~user, - or a bare name while CDPATH may be set,
#     after popd, from a cd inside if, for, while, until, case or select (it may not run, or run
#     many times), and for git -C "$DIR". A cd in a ( ) subshell, a function body, a pipeline, the
#     background, or a { } group that is piped or run in the background, is undone at its end. A
#     relative PATH with an unknown directory is refused; an absolute PATH is judged as ever.
#     PATH is read through quotes, ~, $HOME, a path through a symlink counts where it lands (a
#     .claude/worktrees linked to .claude/worktrees.noindex is fine), and `for NAME in LITERAL...`
#     judges PATH for each value. Allowed: below a .noindex directory, the lane root (wt-root.sh
#     path), a temp dir, "$(wt-root.sh path NAME)" and $TMPDIR/... (not when the command touches
#     TMPDIR, nor with a .. in it).
#  3. $NAME or ${NAME} (alone or before /...) is read as the literal an earlier `NAME=literal; ...`
#     in the same command set it to (#700), when the command is a plain list (no subshell, pipe into
#     it, compound, comment, here-document, substitution or arithmetic), NAME is not one the shell
#     sets itself, nothing in between names it, and every other simple command in it is one the hook
#     knows sets no variable: only assignments, true, :, mkdir, echo, printf (no -v, no %n), cd DIR,
#     git [-C DIR] fetch, each with plain literal words, and the worktree command itself. Anything
#     else (eval, a keyword, a redirection or $ before the command name ...) turns this off. A path
#     built from any other variable or substitution is denied: the hook cannot tell where it lands.
#  Temp dirs: $WAAAGH_LANE_TEMP (colon list), default /tmp:/private/tmp:/var/folders:$TMPDIR.
#  Active on macOS (Spotlight's host) unless WAAAGH_WORKTREE_GUARD=off; =on makes it active
#  everywhere. A payload without `worktree` or `workspace` followed by whitespace and, later, `add`
#  or a `$` (git worktree $SUB ...) is passed at once, without reading JSON (the hook runs before
#  every Bash call).
# Output: nothing (allow; the normal permission flow continues) or one hookSpecificOutput JSON
#   object with permissionDecision deny and the reason.
# Exit: 0 always (a malformed payload is allowed: lane-safety.sh judges it), 2 an unknown argument.
set -uo pipefail
case "${1:-}" in -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;; esac
(($# == 0)) || { echo "worktree-guard.sh: unknown argument: $1 (usage: worktree-guard.sh < payload.json)" >&2; exit 2; }
# Read the payload first, whatever is decided: a hook that exits unread breaks its writer's pipe.
payload=""
IFS= read -r -d '' payload || true
# This script's directory with no subshell or dirname process (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# Inner run (WAAAGH_GUARD_INNER=depth): this script judging the literal body of a `bash -c` or eval
# that the outer run found, as text on stdin, with the outer cwd and facts in WAAAGH_GUARD_*. It
# prints the denials, no JSON.
inner=${WAAAGH_GUARD_INNER:-}
cwd="" cmd=""
if [[ -n "$inner" ]]; then
  cmd=$payload cwd=${WAAAGH_GUARD_CWD:-$PWD}
else
  case "${WAAAGH_WORKTREE_GUARD:-auto}" in
    off) exit 0 ;;
    on) ;;
    *) case "${OSTYPE:-}" in darwin*) ;; *) exit 0 ;; esac ;;
  esac
  # Only "worktree"/"workspace" then a space or a JSON escape (\t, \n) and later "add": a cwd such as
  # ~/workspaces/app does not cost a jq call.
  case "$payload" in *worktree[\ \\]*add* | *workspace[\ \\]*add* | *worktree[\ \\]*'$'* | *workspace[\ \\]*'$'*) ;; *) exit 0 ;; esac
  command -v jq >/dev/null 2>&1 || exit 0
  # One jq: the cwd and the command, each ended by a NUL (a command may hold newlines).
  { IFS= read -r -d '' cwd && IFS= read -r -d '' cmd; } < <(jq -j '((.cwd // "") | strings) + "\u0000" + ((.tool_input.command // "") | strings) + "\u0000"' <<<"$payload" 2>/dev/null)
  [[ -n "$cmd" ]] || exit 0
  [[ -n "$cwd" && -d "$cwd" ]] || cwd=$PWD
fi

temps=${WAAAGH_LANE_TEMP:-/tmp:/private/tmp:/var/folders${TMPDIR:+:$TMPDIR}}
denies=""
# Where the command has got to: cwd is only believed while cwd_ok is yes (a cd the hook cannot follow
# makes it no), cdpath_maybe is yes when a relative `cd NAME` may land elsewhere (CDPATH, zsh's cdablevars).
cwd0=$cwd cwd_ok=${WAAAGH_GUARD_CWD_OK:-yes} cdpath_maybe=${WAAAGH_GUARD_CDPATH:-no} tmp_reset=${WAAAGH_GUARD_TMP:-no} unread_done=no pipe_start=0 hd_shell=no fn_pending=no
cd_stack_cwd=() cd_stack_ok=() cd_stack_kind=() cd_stack_sub=() kw_depth=0 loop_name="" loop_vals=() loop_off=no
[[ -z "${CDPATH:-}" ]] || cdpath_maybe=yes
case "$cmd" in *[Cc][Dd][Pp][Aa][Tt][Hh]* | *[Cc][Dd][Aa][Bb][Ll][Ee]*) cdpath_maybe=yes ;; esac
# TMPDIR is trusted as the hook's own while the command only reads it; any other word that names it
# (TMPDIR=, export, read, ${TMPDIR:=...) may reassign it.
trest=$cmd
while [[ "$trest" == *TMPDIR* ]]; do
  tpre=${trest%%TMPDIR*}; trest=${trest#*TMPDIR}
  case "$tpre" in *[A-Za-z0-9_]) continue ;; esac
  case "$trest" in [A-Za-z0-9_]*) continue ;; esac
  case "$tpre" in
    *'${') [[ "$trest" == '}'* ]] || { tmp_reset=yes; break; } ;;
    *'$') ;;
    *) tmp_reset=yes; break ;;
  esac
done

# norm PATH: an absolute PATH with . and .. resolved lexically and no trailing /.
norm() {
  local IFS=/ part out=""
  # shellcheck disable=SC2086  # split on / on purpose
  set -f; set -- $1; set +f
  for part in "$@"; do
    case "$part" in "" | .) ;; ..) out=${out%/*} ;; *) out="$out/$part" ;; esac
  done
  printf '%s\n' "${out:-/}"
}
# physical PATH: PATH with its deepest existing ancestor resolved through symlinks.
physical() {
  local p=$1 rest=""
  while [[ "$p" != / && ! -d "$p" ]]; do rest="/${p##*/}$rest"; p=${p%/*}; [[ -n "$p" ]] || p=/; done
  p=$(cd "$p" 2>/dev/null && pwd -P) || p=$1
  printf '%s\n' "${p%/}$rest"
}
under() { [[ "$1" == "$2" || "$1" == "$2"/* ]]; }
noindexed() { case "/$1/" in */*.noindex/*) return 0 ;; esac; return 1; }
# allowed PATH: below a .noindex directory, the lane root or a temp dir, lexically or physically.
allowed() {
  local p=$1 ph t
  ph=$(physical "$p")
  noindexed "$p" || noindexed "$ph" && return 0
  [[ -n "$root" ]] && { under "$p" "$root" || under "$ph" "$root"; } && return 0
  local IFS=:
  for t in $temps; do
    [[ -n "$t" ]] || continue
    t=${t%/}
    under "$p" "$t" || under "$ph" "$t" && return 0
  done
  return 1
}
# lane_root DIR: set root to the lane root of DIR's repository (orch_worktree_home), once.
root="" root_done=no
lane_root() {
  [[ "$root_done" == no ]] || return 0
  root_done=yes
  # shellcheck source=_lib.sh
  root=$(source "$here/_lib.sh" >/dev/null 2>&1 && orch_worktree_home "$1" 2>/dev/null) || root=""
  [[ -z "$root" ]] || root=$(norm "$root")
}

# Variables this command sets to a plain literal (#700): var_names[k] holds var_vals[k]; an empty
# value is one no longer known. straight=no once the command holds anything the splitter below does
# not model; from then on no assignment is trusted.
var_names=() var_vals=() straight=yes prev_sep=""
re_name='^[A-Za-z_][A-Za-z0-9_]*$'
re_assign='^[A-Za-z_][A-Za-z0-9_]*\+?='
re_redir='^(([0-9]*|\{[A-Za-z_][A-Za-z0-9_]*\})[<>]|&>)'
re_redir_only='^(([0-9]*|\{[A-Za-z_][A-Za-z0-9_]*\})(<|>|>>|>&|<&|<>|>\||<<|<<-|<<<)|&>|&>>)$'
re_brace='^[A-Za-z_][A-Za-z0-9_]*\}'
# shell_set NAME: a name bash or zsh sets, reads specially or ties to something else.
shell_set() {
  case "$1" in
    REPLY | reply | MATCH | match | MBEGIN | MEND | mbegin | mend | OPTARG | OPTIND | OPTERR | PWD | OLDPWD | HOME | TMPDIR | IFS | _) return 0 ;;
    RANDOM | SRANDOM | SECONDS | EPOCHSECONDS | EPOCHREALTIME | LINENO | BASHPID | PPID | UID | EUID | GROUPS | HISTCMD | SHLVL) return 0 ;;
    BASH | BASH_* | FUNCNAME | DIRSTACK | PIPESTATUS | MAPFILE | COPROC* | READLINE_* | COMP_* | COLUMNS | LINES) return 0 ;;
    HOSTNAME | HOSTTYPE | OSTYPE | MACHTYPE | SHELLOPTS | BASHOPTS | ERRNO | TTYIDLE | TTY | ZSH_* | zsh_*) return 0 ;;
    argv | status | pipestatus | path | cdpath | fpath | manpath | psvar | mailpath) return 0 ;;
  esac
  return 1
}
# literal VALUE: a value that means the same quoted or not: no expansion, splitting, globbing or
# redirection. Only a plain path charset; letters spelled out, so no locale widens a range.
literal() {
  case "$1" in "" | =* | *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/@%+=:,-]*) return 1 ;; esac
  return 0
}
# off: forget every known value and trust no later assignment.
off() { var_names=() var_vals=(); straight=no; }
# remember NAME VALUE: NAME now holds VALUE ("" for unknown).
remember() {
  local k
  for ((k = 0; k < ${#var_names[@]}; k++)); do
    [[ "${var_names[k]}" == "$1" ]] && { var_vals[k]=$2; return 0; }
  done
  [[ -n "$2" ]] || return 0
  var_names+=("$1"); var_vals+=("$2")
}
# known RAW: RAW is $NAME or ${NAME}, alone or before /..., and NAME's literal is known; kval is
# RAW with it put in.
kval=""
known() {
  local raw=$1 name rest k
  case "$raw" in
    '${'*) name=${raw#??}; [[ "$name" =~ $re_brace ]] || return 1; rest=${name#*\}}; name=${name%%\}*} ;;
    '$'*) name=${raw#?}; name=${name%%/*}; rest=${raw#?"$name"} ;;
    *) return 1 ;;
  esac
  [[ "$name" =~ $re_name ]] || return 1
  case "$rest" in "" | /*) ;; *) return 1 ;; esac
  for ((k = 0; k < ${#var_names[@]}; k++)); do
    [[ "${var_names[k]}" == "$name" && -n "${var_vals[k]}" ]] && { kval=${var_vals[k]}$rest; return 0; }
  done
  return 1
}
# is_assign K: word K is an assignment with its NAME= unquoted; sets aname and aval.
aname="" aval=""
is_assign() {
  local w=${words[$1]} q=${wqs[$1]}
  [[ "$w" =~ $re_assign ]] || return 1
  aname=${w%%=*}; aval=${w#*=}
  ((q < 0 || q > ${#aname}))
}
# mentioned NAME: a word of this command names NAME other than to read it as $NAME or ${NAME...:
# it may set it (NAME=, read NAME, for NAME, printf -vNAME, unset NAME ...).
mentioned() {
  local k rest pre
  for ((k = 0; k < ${#words[@]}; k++)); do
    rest=${words[k]}
    while [[ "$rest" == *"$1"* ]]; do
      pre=${rest%%"$1"*}; rest=${rest#*"$1"}
      case "$rest" in [A-Za-z0-9_]*) continue ;; esac
      case "$pre" in *'$' | *'${') continue ;; esac
      return 0
    done
  done
  return 1
}
# safe K: the simple command whose name is word K is one known to set no variable (#700): a plain,
# unquoted name from a short list with plain literal words, or the worktree command analyze just
# judged. Anything else (a keyword, a precommand modifier, a redirection or $ as the name, eval,
# printf -v ...) is not: the list fails closed.
safe() {
  local k=$1 a
  local -a args=("${words[@]:k+1}")
  ((wqs[k] < 0)) || return 1
  if [[ "$wt_cmd" == yes ]]; then case "${words[k]}" in git | jj) return 0 ;; esac; fi
  for a in ${args[@]+"${args[@]}"}; do literal "$a" || return 1; done
  case "${words[k]}" in
    true | : | mkdir | echo) return 0 ;;
    # %n stores the count of characters written into the variable named by the next argument.
    printf) [[ "${args[0]:-}" != -* && "${args[*]}" != *%*n* ]] ;;
    cd) ((${#args[@]} == 1)) ;;
    git) [[ "${args[0]:-}" == fetch || ("${args[0]:-}" == -C && "${args[2]:-}" == fetch) ]] ;;
    *) return 1 ;;
  esac
}
# track SEP: what one simple command (words, wqs), ended by SEP, does to the known variables. Only
# a command of nothing but assignments, run in this shell in sequence (after the start, ; & or a
# newline, before ; && a newline or the end), records them; one that is not safe forgets them all.
track() {
  local sep=$1 k all=yes seq=no
  case "$prev_sep" in "" | ';' | '&' | nl) case "$sep" in ';' | '&&' | nl | end) seq=yes ;; esac ;; esac
  for ((k = 0; k < ${#words[@]}; k++)); do
    is_assign "$k" && continue
    all=no
    safe "$k" || off
    break
  done
  for ((k = 0; k < ${#words[@]}; k++)); do
    case "${words[k]}" in
      *IFS* | *'['* | *']'* | command_not_found_handl* | precmd* | preexec* | chpwd* | periodic* | zshexit* | TRAP*) off ;;
    esac
  done
  if [[ "$all" == yes && "$straight" == yes && "$seq" == yes ]]; then
    for ((k = 0; k < ${#words[@]}; k++)); do
      is_assign "$k"
      if [[ "$aname" == *+ ]]; then remember "${aname%+}" ""
      elif shell_set "$aname"; then :
      elif literal "$aval"; then remember "$aname" "$aval"
      else remember "$aname" ""; fi
    done
    return 0
  fi
  for ((k = 0; k < ${#var_names[@]}; k++)); do
    [[ -n "${var_vals[k]}" ]] && mentioned "${var_names[k]}" && var_vals[k]=""
  done
  return 0
}

# judge KIND RAW BASE: one worktree path as written (RAW, with its quoting removed but $ kept)
# relative to BASE.
judge() {
  local kind=$1 raw=$2 base=$3 p name suggestion
  case "$raw" in
    *'$('*wt-root.sh*' path '*) return 0 ;;
    '$TMPDIR'/* | '${TMPDIR}'/*) [[ "$tmp_reset" == no && "/$raw/" != */../* ]] && return 0; p=$raw ;;
    # With no HOME, ~ and $HOME stay unknown (judged as a variable below), never /.
    \~ | \~/*) p=${HOME:-'$HOME'}${raw#\~} ;;
    '$HOME'/* | '${HOME}'/*) p=${HOME:-'$HOME'}/${raw#*/} ;;
    *) p=$raw ;;
  esac
  name=${raw%/}
  known "$raw" && { p=$kval; name=${p%/}; }
  name=${name##*/}
  case "$name" in *'$'* | *'`'* | "" | . | ..) name="<lane>" ;; esac
  lane_root "${base:-$cwd0}"
  suggestion="${root:-~/worktrees.noindex/<repo>}/$name"
  case "$p" in
    *'$'* | *'`'*)
      denies="${denies:+$denies; }$kind $raw: the hook cannot tell where a path built from a variable lands; spell it out under the lane root ($suggestion, from \"\$(wt-root.sh path $name)\") or a temp dir"
      return ;;
  esac
  if [[ "$p" != /* ]]; then
    if [[ -z "$base" ]]; then
      denies="${denies:+$denies; }$kind $raw: an earlier cd, pushd or -C went somewhere the hook cannot tell (a \$ path, ~user, -, popd, a bare name while CDPATH may be set), so it cannot tell where a relative path lands; give the worktree an absolute path under the lane root ($suggestion, from \"\$(wt-root.sh path $name)\") or a temp dir"
      return
    fi
    p=$base/$p
  fi
  p=$(norm "$p")
  allowed "$p" && return 0
  denies="${denies:+$denies; }$kind $p is outside a .noindex directory, so Spotlight indexes it (#394): create it under the lane root instead, $suggestion (wt-root.sh path $name), or in a temp dir; move existing trees with wt-root.sh migrate"
}

# has_add TEXT: TEXT names a worktree add (worktree or workspace, then add, with anything but a name
# character between), however it is quoted or joined.
re_add='(worktree|workspace)[^[:alnum:]_-]+add([^[:alnum:]_-]|$)'
has_add() { [[ "$1" == *work* && "$1" =~ $re_add ]]; }
# strip_hd TEXT: stripped is TEXT without the bodies of its quoted here-documents (inert text).
re_hd1="<<-?[[:space:]]*'([^']+)'" re_hd2='<<-?[[:space:]]*"([^"]+)"'
stripped=""
strip_hd() {
  local line delim="" out=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -n "$delim" ]]; then
      [[ "${line#"${line%%[!$'\t']*}"}" == "$delim" ]] && delim=""
      continue
    fi
    out+=$line$'\n'
    if [[ "$line" =~ $re_hd1 || "$line" =~ $re_hd2 ]]; then delim=${BASH_REMATCH[1]}; fi
  done <<<"$1"
  stripped=$out
}
# unread WHAT: refuse a worktree add in a form the hook cannot fully read, once.
unread() {
  [[ "$unread_done" == no ]] || return 0
  unread_done=yes
  lane_root "$cwd0"
  denies="${denies:+$denies; }a worktree add the hook cannot read ($1): write it as a plain command of its own, git worktree add PATH (or jj workspace add PATH), with PATH spelled out under the lane root (${root:-~/worktrees.noindex/<repo>}/NAME, from \"\$(wt-root.sh path NAME)\") or a temp dir"
}
# check_text WHAT TEXT: TEXT, run by the shell (a substitution), holds a worktree add: unreadable,
# unless the only mention is in the body of a quoted here-document.
check_text() {
  has_add "$2" || return 0
  strip_hd "$2"
  has_add "$stripped" && unread "$1"
  return 0
}
# sub_check POS: the $( ) or backtick substitution that starts at POS of the command.
sub_check() {
  local j=$1 d=0 ch reg=""
  has_add "${cmd:j}" || return 0
  if [[ "${cmd:j:1}" == '`' ]]; then
    reg=${cmd:j+1}; reg=${reg%%\`*}
  else
    for ((; j < n; j++)); do
      ch=${cmd:j:1}; reg+=$ch
      [[ "$ch" == '(' ]] && d=$((d + 1))
      [[ "$ch" == ')' ]] && { d=$((d - 1)); ((d == 0)) && break; }
    done
  fi
  check_text "a command substitution" "$reg"
}

# cwd_move CMD DIR...: cd, pushd or popd (CMD with its arguments) moves the working directory.
cwd_move() {
  local c=${1##*/} d
  shift
  while [[ "${1:-}" == -[LPe@] || "${1:-}" == -- ]]; do shift; done
  # A cd inside if, for, while, until, case or select may not run, or run many times: not believed.
  ((kw_depth == 0)) || { cwd_ok=no; return 0; }
  [[ "$c" != popd ]] || { cwd_ok=no; return 0; }
  (($# <= 1)) || { cwd_ok=no; return 0; }
  if (($# == 0)); then [[ "$c" == cd ]] && d=${HOME:-} || d=""; else d=$1; fi
  case "$d" in
    "" | -* | +[0-9]* | *'$'* | *'`'* | '~'[!/]*) cwd_ok=no; return 0 ;;
    \~ | \~/*) [[ -n "${HOME:-}" ]] || { cwd_ok=no; return 0; }; d=$HOME${d#\~} ;;
  esac
  case "$d" in
    /*) ;;
    . | .. | ./* | ../*) [[ "$cwd_ok" == yes ]] || return 0; d=$cwd/$d ;;
    *) [[ "$cwd_ok" == yes && "$cdpath_maybe" == no ]] || { cwd_ok=no; return 0; }; d=$cwd/$d ;;
  esac
  cwd=$(norm "$d"); cwd_ok=yes
}

# feed_shell: a shell reads its script from stdin. What the pipeline so far, and the here-document or
# here-string of this line, feed it is a body: a worktree add in it is unreadable.
feed_shell() {
  check_text "text fed to a shell by a pipe, here-document or here-string" "${cmd:pipe_start:i-pipe_start}"
  ((${#hd_delim[@]})) && hd_shell=yes
  return 0
}
# read_body WHAT TEXT: TEXT is a literal body that a shell runs (a -c argument, eval's words): judge it
# with a run of this script on it, same cwd and the variables known so far. A body that cannot be read
# (built from a variable, a substitution ...) is refused by that run like any other command.
read_body() {
  local body=${2//'$\'/'$'} d=${WAAAGH_GUARD_INNER:-0} out="" k vars=""
  has_add "$body" || return 0
  if ((d >= 3)); then unread "$1, nested too deep"; return 0; fi
  if [[ "$straight" == yes ]]; then
    for ((k = 0; k < ${#var_names[@]}; k++)); do [[ -n "${var_vals[k]}" ]] && vars+="${var_names[k]}=${var_vals[k]}; "; done
  fi
  out=$(WAAAGH_GUARD_INNER=$((d + 1)) WAAAGH_GUARD_CWD=$cwd WAAAGH_GUARD_CWD_OK=$cwd_ok WAAAGH_GUARD_CDPATH=$cdpath_maybe \
    WAAAGH_GUARD_TMP=$tmp_reset "${BASH:-bash}" "$0" <<<"$vars$body")
  [[ -z "$out" ]] || denies="${denies:+$denies; }$out"
  return 0
}
# pair_in WORD...: two of the words in a row are worktree add (or workspace add).
pair_in() {
  while (($# > 1)); do
    case "$1" in worktree | workspace) [[ "$2" == add ]] && return 0 ;; esac
    shift
  done
  return 1
}
# scan_other WORD...: a simple command that is not git or jj itself (its prefix already dropped):
# a worktree add inside it that the hook cannot read is refused (the fail-closed rule). Only the
# command word counts, and, after a wrapper (sudo, timeout, xargs, find ...), the words after it.
scan_other() {
  local -a a=("$@")
  local k m b wrap=no c_opt nargs cidx=0
  # Cheap exit: a command with no "work" in it and no shell, eval, trap or watch in its words cannot hide one.
  case " $* " in *work* | *sh* | *eval* | *trap* | *watch* | *' source '* | *' . '*) ;; *) return 0 ;; esac
  case "${a[0]##*/}" in echo | printf | grep | egrep | fgrep | rg | ag | cat | man | which | type | whereis | help) return 0 ;; esac
  case "${a[0]}" in *'$'* | *'`'*) pair_in "${a[@]}" && unread "a command name built with \$ or a substitution"; return 0 ;; esac
  case "${a[0]##*/}" in sudo | doas | nice | ionice | timeout | gtimeout | xargs | stdbuf | setsid | chroot | find | caffeinate | arch | flock | script | coproc) wrap=yes ;; esac
  for ((k = 0; k < ${#a[@]}; k++)); do
    if ((k > 0)) && [[ "$wrap" == no ]]; then break; fi
    b=${a[k]##*/}
    case "$b" in
      eval) read_body "the body of eval" "${a[*]:k+1}" ;;
      trap | watch) has_add "${a[*]:k+1}" && unread "the body of $b" ;;
      sh | bash | zsh | dash | ksh | ash | csh | tcsh | fish)
        c_opt=no nargs=0
        for ((m = k + 1; m < ${#a[@]}; m++)); do
          case "${a[m]}" in --*) ;; -*c*) c_opt=yes cidx=$m ;; -*) ;; *) nargs=$((nargs + 1)) ;; esac
        done
        if [[ "$c_opt" == yes ]]; then
          for ((m = cidx + 1; m < ${#a[@]}; m++)); do
            case "${a[m]}" in -*) ;; *) break ;; esac
          done
          read_body "the body of $b" "${a[m]:-}"
        elif ((nargs == 0)); then feed_shell; fi ;;
      source | .)
        ((k == 0)) && case "${a[1]:-}" in /dev/* | /proc/*) feed_shell ;; esac ;;
      git | jj) ((k)) && run_cmd "${a[@]:k}" ;;
    esac
  done
  return 0
}

# analyze: one simple command (the globals words and wqs).
analyze() {
  local k a nm
  local -a cl=()
  # Redirections are not words of the command: >f 2>&1 <f &>f, and > f with its target next.
  for ((k = 0; k < ${#words[@]}; k++)); do
    a=${words[k]}
    case "$a" in *[\<\>]*)
      # The operator must be unquoted; a quote may start in the target (<<<'x').
      if [[ "$a" =~ $re_redir_only ]] && ((wqs[k] < 0)); then k=$((k + 1)); continue; fi
      if [[ "$a" =~ $re_redir ]] && ((wqs[k] < 0 || wqs[k] >= ${#BASH_REMATCH[0]})); then continue; fi ;; esac
    cl+=("$a")
  done
  set -- ${cl[@]+"${cl[@]}"}
  # What comes before the command name: assignments, keywords, precommand modifiers and their options.
  while (($#)); do
    case "$1" in *=*) if [[ "$1" =~ $re_assign ]]; then shift; continue; fi ;; esac
    case "$1" in
      '!' | '{' | then | do | else | elif | if | while | until | noglob | nocorrect | -) shift ;;
      env | exec | command | builtin | nohup | time)
        nm=$1; shift
        while [[ "${1:-}" == -* ]]; do
          case "$nm$1" in env-S* | env--split-string*) has_add "$*" && unread "env -S" ;; esac
          case "$nm$1" in env-u | env-C | env-S | exec-a) shift ;; esac
          shift
        done ;;
      *) break ;;
    esac
  done
  (($#)) || return 0
  run_cmd "$@"
}
# run_cmd WORD...: one simple command, its prefix dropped, the first word its name.
run_cmd() {
  local base=""
  [[ "$cwd_ok" == no ]] || base=$cwd
  case "${1##*/}" in
    cd | pushd | popd) cwd_move "$@"; return 0 ;;
    git)
      shift
      while (($#)); do
        case "$1" in
          -C)
            [[ $# -ge 2 ]] || return 0
            case "$2" in
              *'$'* | *'`'*) base="" ;;
              /*) base=$(norm "$2") ;;
              *) [[ -z "$base" ]] || base=$(norm "$base/$2") ;;
            esac
            shift 2 ;;
          -c | --git-dir | --work-tree | --namespace | --super-prefix | --config-env) shift 2 ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      if [[ "${1:-}" != worktree || "${2:-}" != add ]]; then
        case "${1:-}${2:-}" in *'$'* | *'`'*) has_add "$*" || [[ "${1:-}" == worktree ]] && unread "a git subcommand built with \$ or a substitution" ;; esac
        return 0
      fi
      wt_cmd=yes
      shift 2
      while (($#)); do
        case "$1" in
          --) shift; break ;;
          -b | -B | --reason) shift 2 ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      (($#)) && judge_each "git worktree add" "$1" "$base"
      ;;
    jj)
      shift
      while (($#)); do
        case "$1" in
          -R | --repository | --config | --config-toml | --config-file | --at-op | --at-operation | --color) shift 2 ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      if [[ "${1:-}" != workspace || "${2:-}" != add ]]; then
        case "${1:-}${2:-}" in *'$'* | *'`'*) has_add "$*" || [[ "${1:-}" == workspace ]] && unread "a jj subcommand built with \$ or a substitution" ;; esac
        return 0
      fi
      wt_cmd=yes
      shift 2
      while (($#)); do
        case "$1" in
          --) shift; break ;;
          --name | -r | --revision | --sparse-patterns | -m | --message) shift 2 ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      (($#)) && judge_each "jj workspace add" "$1" "$base"
      ;;
    *) scan_other "$@" ;;
  esac
  return 0
}

# Split the command into simple commands and words, as the shell would for these purposes: quotes
# removed (a quoted $ stays a $, so it is never mistaken for a literal path; one that expands nothing,
# quoted or escaped, becomes $\ so it is never read as $NAME either), separators ; & | ( ) and
# newlines end a command. Expansions are not performed. wqs[k] is where word k's first quote or
# escape starts (-1: none), so a quoted "NAME=..." is not taken for an assignment.
wt_cmd=no words=() wqs=() w="" inword=no i=0 n=${#cmd} q="" qstart=-1
# What the splitter does not model hides where an assignment runs: trust none (#700).
# $(( )) and $[ ] can assign by a computed name, and $( ), <( ) and >( ) run commands (#700).
case "$cmd" in *'#'* | *'<<'* | *'`'* | *"\$'"* | *'$('* | *'<('* | *'>('* | *'$['*) straight=no ;; esac
rest=$cmd
while [[ "$straight" == yes && "$rest" == *'${'* ]]; do
  rest=${rest#*'${'}
  [[ "$rest" =~ $re_brace ]] || straight=no
done
flush_word() { if [[ "$inword" == yes ]]; then words+=("$w"); wqs+=("$qstart"); w="" inword=no qstart=-1; fi; }
# open_frames: the words of this command that open a group or compound command: each { (one in a
# pipeline, or a function body, runs in a subshell: its end restores the directory) and an if, for,
# while, until, case or select (a cd inside it makes the directory unknown). A for over literal words
# names its variable's values (loop_name, loop_vals) while it runs.
open_frames() {
  local k=0
  while ((k < ${#words[@]})); do
    ((wqs[k] < 0)) || break
    case "${words[k]}" in
      '{')
        cd_stack_cwd+=("$cwd"); cd_stack_ok+=("$cwd_ok"); cd_stack_kind+=(brace)
        if [[ "$prev_sep" == '|' || "$fn_pending" == yes ]]; then cd_stack_sub+=(yes); else cd_stack_sub+=(no); fi ;;
      then | do | else | elif | '!') ;;
      if | for | while | until | case | select)
        cd_stack_cwd+=("$cwd"); cd_stack_ok+=("$cwd_ok"); cd_stack_kind+=(kw); cd_stack_sub+=(no)
        kw_depth=$((kw_depth + 1))
        if [[ "${words[k]}" == for ]]; then for_vars "$k"; fi
        break ;;
      *) break ;;
    esac
    k=$((k + 1))
  done
}
# for_vars K: word K is for. `for NAME in LITERAL...` in a plain list names NAME's values; any other
# for, or one inside another, leaves no variable known.
for_vars() {
  local k=$(($1 + 1)) v
  if [[ -n "$loop_name" ]] || ((kw_depth > 1)); then loop_name="" loop_off=yes; return 0; fi
  [[ "$loop_off" == no && "$straight" == yes && "${words[k]:-}" =~ $re_name && "${words[k+1]:-}" == in ]] || return 0
  loop_vals=()
  for ((k += 2; k < ${#words[@]}; k++)); do
    v=${words[k]}
    literal "$v" || { loop_vals=(); return 0; }
    loop_vals+=("$v")
  done
  ((${#loop_vals[@]})) && loop_name=${words[$1+1]}
  return 0
}
# judge_each KIND RAW BASE: judge, once for each value of a loop variable RAW uses.
judge_each() {
  local v r
  if [[ -n "$loop_name" && "$2" == *'$'* ]]; then
    for v in "${loop_vals[@]}"; do
      r=$(subst "$2" "$loop_name" "$v")
      judge "$1" "$r" "$3"
    done
  else judge "$1" "$2" "$3"; fi
}
# subst RAW NAME VALUE: RAW with $NAME and ${NAME} replaced by VALUE.
subst() {
  local rest=$1 out="" pat='$'$2
  while [[ "$rest" == *"$pat"* ]]; do
    out+=${rest%%"$pat"*}; rest=${rest#*"$pat"}
    case "$rest" in [A-Za-z0-9_]*) out+=$pat ;; *) out+=$3 ;; esac
  done
  rest=$out$rest out="" pat='${'$2'}'
  while [[ "$rest" == *"$pat"* ]]; do out+=${rest%%"$pat"*}$3; rest=${rest#*"$pat"}; done
  printf '%s' "$out$rest"
}
flush_cmd() {
  flush_word
  local top
  if ((${#words[@]})); then
    wt_cmd=no
    before_cwd=$cwd before_ok=$cwd_ok
    # { opens a group: one in a pipeline, or a function body, runs in a subshell. Its end restores.
    open_frames
    analyze
    # A cd in a pipeline or in the background runs in a subshell: it does not move this shell.
    if [[ "$1" == '|' || "$1" == '&' || "$prev_sep" == '|' ]]; then cwd=$before_cwd cwd_ok=$before_ok; fi
    track "$1"
    if ((${#cd_stack_cwd[@]})) && ((wqs[0] < 0)); then
      top=$((${#cd_stack_cwd[@]} - 1))
      case "${words[0]}:${cd_stack_kind[top]}" in
        '}:brace')
          if [[ "${cd_stack_sub[top]}" == yes || "$1" == '|' || "$1" == '&' ]]; then cwd=${cd_stack_cwd[top]} cwd_ok=${cd_stack_ok[top]}; fi
          unset "cd_stack_cwd[$top]" "cd_stack_ok[$top]" "cd_stack_kind[$top]" "cd_stack_sub[$top]" ;;
        fi:kw | done:kw | esac:kw)
          kw_depth=$((kw_depth - 1))
          unset "cd_stack_cwd[$top]" "cd_stack_ok[$top]" "cd_stack_kind[$top]" "cd_stack_sub[$top]"
          ((kw_depth > 0)) || loop_name="" ;;
      esac
    fi
    fn_pending=no
  fi
  case "$1" in
    '(') ((${#words[@]} == 1)) && fn_pending=yes
      cd_stack_cwd+=("$cwd"); cd_stack_ok+=("$cwd_ok"); cd_stack_kind+=(paren); cd_stack_sub+=(yes) ;;
    ')') if ((${#cd_stack_cwd[@]})); then
        top=$((${#cd_stack_cwd[@]} - 1))
        if [[ "${cd_stack_kind[top]}" == paren ]]; then
          cwd=${cd_stack_cwd[top]} cwd_ok=${cd_stack_ok[top]}
          unset "cd_stack_cwd[$top]" "cd_stack_ok[$top]" "cd_stack_kind[$top]" "cd_stack_sub[$top]"
        fi
      fi ;;
  esac
  # A subshell, (( )) or a function definition: what it runs is not modelled (#700).
  case "$1" in '(' | ')') off ;; esac
  # A line that ends in && || or | continues on the next: it keeps that separator (#700).
  if ((${#words[@]})) || [[ "$1" != nl ]]; then prev_sep=$1; fi
  # The next pipeline starts after this separator, unless this one pipes on.
  [[ "$1" == '|' ]] || pipe_start=$((i + 1))
  words=() wqs=()
}
# Here-documents: heredoc_peek POS records the delimiter that starts at POS (after <<); at the end of
# the line heredoc_bodies skips each body, up to a line that is the delimiter alone. A body with no
# end is not skipped (its lines are read as commands). A body that substitutes ($( ) or backticks, an
# unquoted delimiter) with a worktree add in it is unreadable.
hd_delim=() hd_quoted=() hd_tabs=()
heredoc_peek() {
  local j=$1 ch d="" quoted=no tabs=no qq=""
  [[ "${cmd:j:1}" == - ]] && { tabs=yes; j=$((j + 1)); }
  while [[ "${cmd:j:1}" == ' ' || "${cmd:j:1}" == $'\t' ]]; do j=$((j + 1)); done
  while ((j < n)); do
    ch=${cmd:j:1}
    if [[ -n "$qq" ]]; then [[ "$ch" == "$qq" ]] && qq="" || d+=$ch
    else
      case "$ch" in
        ' ' | $'\t' | $'\n' | ';' | '&' | '|' | '(' | ')' | '<' | '>') break ;;
        "'" | '"') qq=$ch quoted=yes ;;
        \\) quoted=yes; j=$((j + 1)); d+=${cmd:j:1} ;;
        *) d+=$ch ;;
      esac
    fi
    j=$((j + 1))
  done
  [[ -n "$d" ]] || return 0
  hd_delim+=("$d"); hd_quoted+=("$quoted"); hd_tabs+=("$tabs")
}
heredoc_bodies() {
  local h j start=$((i + 1)) rest line body e len
  for ((h = 0; h < ${#hd_delim[@]}; h++)); do
    body="" e=-1
    for ((j = start; j < n; )); do
      rest=${cmd:j}; line=${rest%%$'\n'*}; len=${#line}
      [[ "${hd_tabs[h]}" == yes ]] && line=${line#"${line%%[!$'\t']*}"}
      if [[ "$line" == "${hd_delim[h]}" ]]; then e=$((j + len)); break; fi
      body+=${rest%%$'\n'*}$'\n'
      [[ "$rest" == *$'\n'* ]] || break
      j=$((j + len + 1))
    done
    ((e >= 0)) || break
    if [[ "$hd_shell" == yes ]]; then check_text "a here-document fed to a shell" "$body"
    elif [[ "${hd_quoted[h]}" == no && "$body" == *['$`']* ]]; then check_text "an unquoted here-document that substitutes" "$body"; fi
    i=$((e - 1)) start=$((e + 1))
  done
  hd_delim=() hd_quoted=() hd_tabs=() hd_shell=no
}
# redir_break: a redirection operator starts here, so a word glued to it ends (git worktree add>f x),
# unless the word is only a file descriptor number or the operator so far (2>&1, >>f).
redir_break() { [[ "$w" =~ ^[0-9]*$ || "$w" =~ ^[\<\>\&]+$ ]] || flush_word; }
quoted() { ((qstart >= 0)) || qstart=${#w}; }
# dollar: append the $ at i, as $ when a name, { or ( follows it, else as $\.
dollar() { case "${cmd:i+1:1}" in [A-Za-z_\{\(]) w+='$' ;; *) w+='$\' ;; esac; }
while ((i < n)); do
  c=${cmd:i:1}
  if [[ -n "$q" ]]; then
    if [[ "$c" == "$q" ]]; then q=""
    elif [[ "$q" == '"' && "$c" == \\ ]] && ((i + 1 < n)); then
      i=$((i + 1))
      if [[ "${cmd:i:1}" == '$' ]]; then w+='$\'; else w+=${cmd:i:1}; fi
    elif [[ "$q" == "'" && "$c" == '$' ]]; then w+='$\'
    elif [[ "$c" == '$' ]]; then
      [[ "${cmd:i+1:1}" == '(' ]] && { straight=no; sub_check "$i"; }
      dollar
    elif [[ "$c" == '`' && "$q" == '"' ]]; then
      # A backtick substitution inside double quotes: its region ends at the next backtick.
      sub_check "$i"
      rest=${cmd:i+1}
      case "$rest" in *'`'*) rest=${rest%%\`*}; w+=${cmd:i:${#rest}+2}; i=$((i + ${#rest} + 1)) ;; *) w+=$c ;; esac
    else w+=$c; fi
    i=$((i + 1)); continue
  fi
  case "$c" in
    "'" | '"') quoted; q=$c inword=yes ;;
    \\) i=$((i + 1))
      if [[ "${cmd:i:1}" != $'\n' ]]; then
        quoted
        if [[ "${cmd:i:1}" == '$' ]]; then w+='$\'; else w+=${cmd:i:1}; fi
        inword=yes
      fi ;;   # \<newline> continues the line
    ' ' | $'\t') flush_word ;;
    '#')
      # An unquoted # that starts a word is a comment to the end of the line.
      if [[ "$inword" == yes ]]; then w+=$c
      else
        rest=${cmd:i}
        case "$rest" in *$'\n'*) rest=${rest%%$'\n'*}; i=$((i + ${#rest} - 1)) ;; *) i=$((n - 1)) ;; esac
      fi ;;
    '>') redir_break; w+=$c; inword=yes ;;
    '&')
      # >&2, 2>&1 and &>f are redirections, not a separator (an unquoted > or < just before, or a > after).
      if { ((qstart < 0)) && [[ "$w" == *[\<\>] ]]; } || [[ "${cmd:i+1:1}" == '>' ]]; then
        { ((qstart < 0)) && [[ "$w" == *[\<\>] ]]; } || redir_break
        w+=$c; inword=yes
      elif [[ "${cmd:i+1:1}" == '&' ]]; then i=$((i + 1)); flush_cmd '&&'
      else flush_cmd '&'; fi ;;
    ';' | '|' | '(' | ')' | $'\n')
      sep=$c
      [[ "$c" == $'\n' ]] && sep='nl'
      case "$c${cmd:i+1:1}" in '||' | ';;') sep=$c$c; i=$((i + 1)) ;; '|&') i=$((i + 1)) ;; esac
      flush_cmd "$sep"
      if [[ "$c" == $'\n' ]] && ((${#hd_delim[@]})); then heredoc_bodies; fi ;;
    '<')
      # << starts a here-document (its body is text up to the delimiter line); <<< a here-string.
      redir_break
      if [[ "${cmd:i+1:1}" == '<' ]]; then
        if [[ "${cmd:i+2:1}" == '<' ]]; then w+='<<<'; i=$((i + 2))
        else heredoc_peek $((i + 2)); w+='<<'; i=$((i + 1)); fi
      else w+=$c; fi
      inword=yes ;;
    '`')
      # A backtick substitution stays whole, like $( ).
      j=$i
      rest=${cmd:i+1}
      case "$rest" in *'`'*) rest=${rest%%\`*}; i=$((i + ${#rest} + 1)); w+=${cmd:j:i-j+1} ;; *) w+=$c ;; esac
      check_text "a command substitution" "${cmd:j:i-j+1}"
      inword=yes ;;
    '$')
      # Keep a substitution whole: $( ... ) up to its matching ), so its words are not commands here.
      if [[ "${cmd:i+1:1}" == '(' ]]; then
        depth=0 sub=""
        while ((i < n)); do
          c=${cmd:i:1}; sub+=$c
          [[ "$c" == '(' ]] && depth=$((depth + 1))
          [[ "$c" == ')' ]] && { depth=$((depth - 1)); ((depth == 0)) && break; }
          i=$((i + 1))
        done
        w+=$sub
        check_text "a command substitution" "$sub"
        # Quotes or a case inside may end it elsewhere than this count does.
        case "$sub" in *[\'\"\\]* | *case*) straight=no ;; esac
      else dollar; fi
      inword=yes ;;
    *) w+=$c; inword=yes ;;
  esac
  i=$((i + 1))
done
flush_cmd end

if [[ -n "$inner" ]]; then printf '%s' "$denies"; exit 0; fi
[[ -n "$denies" ]] || exit 0
reason="worktree-guard: $denies. WAAAGH_WORKTREE_GUARD=off turns this check off."
reason=${reason//\\/\\\\}; reason=${reason//\"/\\\"}; reason=${reason//$'\n'/ }
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$reason"
exit 0
