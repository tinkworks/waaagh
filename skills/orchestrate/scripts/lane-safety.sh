#!/usr/bin/env bash
# PreToolUse hook enforcing the lane safety contract (skills/orchestrate/lane-safety.md) on Bash
# tool calls. Wired by hooks/hooks.json; reads the hook's JSON payload on stdin.
#
# Usage: lane-safety.sh < payload.json        (payload: {"tool_name","tool_input":{"command"},"cwd"})
# Denied everywhere: rm -r / find -delete on a protected root (/, $HOME, ~/Library, ~/.gradle,
#   ~/.android, the Android SDK, system dirs, $WAAAGH_PROTECTED_PATHS) or on an ancestor of one; rm
#   without -r and unlink on a protected root itself (a file below one is judged as a write); find
#   -exec/-execdir/-ok/-okdir running rm, unlink, mv or rmdir judges each start point (after find's
#   own options) as rm -r START/*, and START itself too when the command can take a directory (rm
#   -r/-d, rmdir, mv) through a {} word ({}, ./{}, {}/, {}/.) and no -mindepth N>=1 is given; the
#   rest of that command, those words left out, as run alone, any other {} word ({}/x, {}.bak) read
#   as START/MATCH and (without -mindepth >= 1) each start, judged as a literal path (#527); cp, ln and
#   install run that way are judged as run alone too, a {} destination read as each start (#468); under -execdir/-okdir a relative path (operand, --opt=VALUE,
#   glued -tDIR) and a {} word not starting with {} or ./{} are refused (#389, #467), an option's
#   separate value (BSD install -B/-f/-h/-N/-T..., a GNU long option or any unique prefix of one,
#   `--suf .bak`) being no path (#515). `env [-i] [-u N] [--] [V=x] CMD` there is CMD (env -S/-C
#   asked); `sh -c SCRIPT` (bash, zsh, dash, ksh; SCRIPT after the shell's options, as alone) is
#   SCRIPT judged as alone, {} and the $N/$@ holding {} read as each start (START/MATCH under
#   -mindepth >= 1; a start of . or .. as itself, but as START/MATCH where it is a whole rm, rmdir,
#   mv or unlink operand, which those refuse), and as rm -r
#   START/* when it deletes or moves; a match passed on through another expansion, shift or set, or
#   too many starts times commands to judge in time, is asked (#515). install -d makes every operand
#   a directory, each judged; a prefix of --target-directory (`--target`) is it; GNU install's -D
#   and -T are flags before an option word (`-D -t DIR`, `-Dt DIR`) (#515).
#   A symlink find can yield as a match (below a start, within -mindepth/-maxdepth; listed by a
#   bounded find -P scan) is judged as that link's path wherever a {} word leads through the match
#   ({}/x, {}/), is a cp/ln/install destination, mv's last operand or -t value, or an sh -c script
#   deletes, moves, writes or runs find; a symlink start is one, and is followed where find follows
#   it (-H, -L, s2/, s2/.); under -L/-follow below each link too, following chains of links; over
#   16 links, an unspellable link or a failed scan (no perl, which bounds its time) is asked (#541);
#   ln's source, and cp -s/-l's, is judged that way too, as START, START/MATCH and each such symlink:
#   the next run follows the link the first one made. A start holding a glob or a brace expansion is
#   also read as each path it makes. A word of find's that the hook cannot read counts as a possible
#   action and is refused, but as the first start, a path below a variable ($D/src), a quoted absolute path
#   or a test's value. A variable may hold an option of find's own, so each word after it up to the
#   expression is a start (find_starts); $NAME alone is known when NAME was set once, to a literal, and nothing since could have set a
#   variable. fd -x and -X CMD are judged as find -exec CMD.
#   A scan is asked too after a command earlier in the line that can bring in symlinks (ln, mv, cp
#   -R/-r/-a/-P/-d, rsync, tar, unzip, ditto, cpio, pax, a mutating git) (#566).
#   find -exec ... running truncate, tee, dd, shred, rsync, git, touch, sed, perl or find itself
#   (#566) is judged as run alone, each {} word read as each start and as START/MATCH, and through
#   each symlink among the matches when it writes or deletes (sed/perl -i, git clean, an inner find's
#   -delete or -exec); under -execdir/-okdir such a command's relative words, and git clean, are
#   refused. A wrapper before the -exec'd command (nice, timeout, sudo, doas, command, nohup, time,
#   caffeinate, stdbuf, ionice, arch, sandbox-exec, chronic, busybox, toybox, env; exec and nohup at
#   the top level), with its options and their values (--adjustment N, --signal X, --user X, -w PID,
#   a cluster ending in one: sudo -Eu X, time -o F, arch -arch X) and a `--`, is skipped, at the top
#   level and after xargs too; an option the hook does not list fails closed (asked, denied in a
#   lane), and env -S/-C (a command line in one string, another directory) is asked (denied in a
#   lane at the top level). A wrapper or xargs named by its path (/usr/bin/env, ./x/../usr/bin/nice)
#   is the bare name (#580 review). A wrapper's --help or --version runs nothing: allowed (#580);
#   after env's `--` no word is an option (`env -- --help` runs a program named --help). time's
#   -o F (-oF, --output[=]F) is judged as a write of F; under -exec a {} in F, or a relative F
#   under -execdir, is refused (#580).
#   Only find's own expression counts for -delete. A start find surely does not yield itself
#   (-mindepth >= 1; or, with no -o, -or, comma, !, -not or parenthesis anywhere in find's own
#   expression, a -name/-iname before the first action whose pattern holds no [, \, $, backtick,
#   unquoted * or ? (the shell expands those against the cwd first) and cannot match its last part,
#   or a -type without d on a directory) is judged by its contents
#   (START/*) for -delete and -exec rm/mv, not as itself (`find . -name '*.orig' -delete`;
#   `find . -empty -delete`, and -type d -empty, are still the start itself, #580: the hook cannot
#   prove nothing is below it). A deletion of . or .. is judged through the
#   cwd's symlinks, as the shell's cwd is physical (`cd LINK && find . -delete`).
#   rmdir (each parent too with -p) and shred -u are judged as rm without -r, shred's files also as
#   writes; rsync --delete as rm -r DEST/* (a local DEST); git clean (not -n) as rm -r DIR/* (the
#   cwd, -C, --work-tree or GIT_WORK_TREE set for the command, a git dir's core.worktree, else the
#   cwd; a gitfile followed one hop; a linked worktree's git dir ignores its commondir config's
#   core.worktree, and its config.worktree, unless extensions.worktreeConfig is set (in that config,
#   not an included one, which git ignores; git cleans the
#   cwd then: each found is judged as well), so GIT_DIR=.git in a lane worktree cleans the lane and
#   `cd ~ && GIT_DIR=LANE/.git git clean` cleans ~, #580; a git dir the hook
#   cannot spell out or read is refused) and each pathspec as rm -r, one naming the lane root as
#   ROOT/* (`git -C src clean -- ..`, #580). GIT_WORK_TREE / GIT_DIR exported or assigned earlier on
#   the same line (export, declare -x, an assignment alone; in sh -c or eval too), or set for a
#   child sh/bash/zsh -c, eval or find (an assignment or env before it; env under find -exec), are
#   judged as well as the command without them, for the rest of the line (#586); one the hook
#   cannot spell out or follow (+=, read, for, $(...)) is refused, as is GIT_WORK_TREE+= / GIT_DIR+=
#   for a command, and any git clean after a command named by an expansion (`$(echo export
#   GIT_WORK_TREE=~); git clean`, #586); one exported before the command is not visible to the
#   hook (#580). GIT_COMMON_DIR for the command, a child or earlier on the line (git reads
#   the work tree's config from it) is refused without --work-tree / GIT_WORK_TREE (#580 review). Under xargs,
#   rmdir, shred and rsync --delete are asked (denied in a lane), as xargs rm is; tee, truncate and
#   dd are refused in a lane; sh -c whose script deletes or moves (rm, unlink, rmdir, mv, rsync,
#   shred) and refers to its input ($..., the -I/-i/--replace string) is asked (denied in a lane),
#   and any other write or deletion in it reaching the input (find {} -delete, truncate "$1", cp x
#   {}) is judged with the input read as a path the hook cannot know: deletions asked, writes
#   refused in a lane. A script holding the input anywhere but as a whole word (out/"$0", "src/$1",
#   {}.bak, \$0, a nested string, beside $(...), ${...}, a heredoc or $'...') that may write (any
#   writing tool, interpreter, shell, eval, find -delete/-exec, a git that rewrites a tree, GIT_*,
#   a redirect to a file, a function; a token scan of the whole script) is refused (#580 review);
#   one that may not is judged as written (`echo "== {} =="; git -C src/{} log`). A script that may
#   write and passes the input on through another expansion, or a replace string that could be part
#   of its words (-I f), is refused (#580).
# #609: with no git dir given, git clean (and, for forbidden roots, a mutating git) is judged in the
#   core.worktree of the git dir git finds itself, from the cwd or -C dir upward (DIR/.git, a gitfile
#   followed one hop, or DIR itself a git dir), as for GIT_DIR above; `-c core.worktree=X` (any
#   case; relative to that git dir) is judged as well as the cwd (git 2.54 reads it from the config
#   file only; older git used it). -c core.bare moves no work tree: nothing more is judged for it.
#   `direnv exec DIR CMD...` and `mise exec [opts] [TOOL@VER...] -- CMD...` (mise x, rtx exec) are
#   judged as CMD, at the top level, after xargs and under find -exec; mise's -c STRING as sh -c
#   STRING; --cd, an option the hook does not list, or words with no `--` are refused; eval "$(direnv
#   exec ...)" / "$(mise exec ...)" is no environment setup: refused. A command named by an expansion
#   the hook cannot spell out ($X, "$X", ${X}, $(...), a backquote; the name after the last / holding
#   one) is refused, `$EDITOR file` too (an editor writes); $NAME / ${NAME} holding a plain literal
#   set earlier on the line (subst_var's terms) is judged as the words it splits into (`X=ls; $X`).
#   Under xargs (or on an xargs sh -c script's input): chmod/chown/chgrp/chflags -R, tar -C DIR
#   holding the input (the -I string, or left last), and git whose -C, --work-tree, --git-dir, -c
#   core.worktree, GIT_WORK_TREE or GIT_DIR holds the input with a subcommand that rewrites a tree
#   (reset, checkout, restore, clean, ...) are refused in a lane, as xargs tee is.
#   #609 review: a wrapper whose words run out (`direnv exec`, `mise exec -j`, `timeout`, `xargs
#   -I`) is refused, not a crash. `direnv exec WORD CMD...` runs WORD itself when it is no
#   directory: both readings are judged (`.`, `..`, `~` and a word ending in / are only a
#   directory), one the hook cannot spell out is refused; under find -exec the directory on disk
#   decides, and a missing one is refused. mise/rtx global options before exec/x are read (-q, -v,
#   -y, --silent, -j N, -E ENV, ...); -C/--cd and an unknown one are refused, in eval "$(...)" too.
#   zsh's $~X, $=X, $^X (${~X}, ...) as the command word are expansions; no literal is used for $X
#   when the line names IFS (bash splits on it). command -v/-V only looks a name up, as which does.
#   stdbuf and ionice are skipped as wrappers.
#   On a case-insensitive filesystem the protected and forbidden roots match in any case
#   (`rm -r ~/.GRADLE`, #467): WAAAGH_LANE_CASEFOLD=yes|no, default yes when $OSTYPE is macOS or a
#   Windows shell; lane, temp and allowed-root bounds stay exact;
#   pkill, killall, xargs kill, kill fed by pgrep/pidof/lsof/ps; adb kill-server, adb emu kill
#   without -s; quitting, killing or opening Simulator.app; simctl shutdown/erase/delete all.
# Also denied in a lane (cwd in a linked git worktree, or $WAAAGH_LANE_ROOT set): gradle --stop
#   (it stops every lane's daemons), rm -r targets
#   outside the lane root and temp dirs (or the lane root itself), rm -r targets built from a
#   variable the hook cannot expand, and shell writes (>, >>, tee, cp, mv, sed -i, dd of=, ...; mv
#   sources, and local rsync --remove-source-files sources (#467), are judged as deletions: like rm -r
#   for a directory, like rm for a file, a symlink or a path not yet there, #465)
#   that resolve outside the lane root, temp dirs, the state dir and $WAAAGH_LANE_ALLOW (temp dirs:
#   $WAAAGH_LANE_TEMP, default /tmp:/private/tmp:/var/folders:$TMPDIR; lists are colon-separated),
#   or whose real target through a symlink does (anything under /dev aside); rm without -r and
#   unlink of an entry out of those bounds, and xargs rm/unlink, whose paths come from its input (#389;
#   asked outside a lane); ln (also gln,
#   busybox/toybox ln, cp -s/-l, #389) whose link or target (a symlink's relative target
#   from the link's directory) is out of them (#384). A glob in any path part is expanded and every
#   match judged (`.?` and `.[.]` match `..`, as bash 3.2 globs them, #515); over 100 matches in one
#   command is too many to judge (#384), but in a for loop's words, which a write or rm in its body
#   names, the first 100 are judged and the number refuses nothing (#902); a deletion's glob word is
#   judged as its literal path too, as the shell passes it when it matches nothing or is quoted (#542). A brace expansion
#   ({a,b}, {1..3}) is judged word by word, a glob in a cd target by its one match; a glob with
#   more than 2 globbed path parts, unquoted zsh glob syntax (( ), ^, **/, # after a glob character,
#   ~ past the start), a brace around an unknown variable or beside a quoted brace or comma, and a
#   word over 4096 characters or 64 braces are refused unexpanded (#387; asked outside a lane).
#   A check undecided after 120 seconds fails closed (#388): denied in a known lane or for a
#   subagent's call, asked elsewhere, well before the hook's 30-second timeout, which blocks it (#570).
#   Denied only in a known lane (payload agent_id, $WAAAGH_LANE_ROOT, or an active lanes.tsv row
#   under the state root); in any other linked worktree, the owner's own session, they ask.
# Forbidden roots (#218): the orchestrator's own checkout, from $WAAAGH_LANE_FORBID (colon list) and
#   <state root>/lane-forbidden (one absolute path per line; # comments; state root:
#   $ORCHESTRATE_STATE_DIR, default ~/.claude/orchestrate). They bind a subagent's calls (payload
#   agent_id) and a lane session whose worktree is not itself forbidden, never the orchestrator's
#   own calls. Bound: denied are shell writes and ln targets, rm, unlink, find -delete, mutating git (checkout, switch,
#   reset, pull, merge, rebase, commit, stash, restore, apply, am, cherry-pick, revert, clean, add,
#   rm, mv, branch -d/-m/-c/-f, worktree remove/move) and Edit/Write/MultiEdit/NotebookEdit under a forbidden root,
#   except inside the caller's own lane worktree nested below it.
# Asked (flagged for review): a destructive command that is backgrounded (&) or silenced
#   (output to /dev/null), even when its path looks safe. Not asked: `kill $(cat PIDFILE)
#   2>/dev/null` (stderr only; no wrapper; only resolved `cd DIR`s and read-only commands such as
#   grep, tail or ls before it) when the hook has read PIDFILE and it holds only PIDs above 1 (a
#   missing or malformed pidfile is asked, naming the path); a silenced kill whose PIDs are all
#   literal numbers above 1; a silenced stop of one named device (`adb -s SERIAL emu kill`,
#   `simctl shutdown UDID`), which loses nothing; `rm [-rf] PATH... 2>/dev/null` (#569: stderr its
#   only redirect; the rm itself top level, with no wrapper, xargs, pipe or nested shell around it;
#   no `&` anywhere on the line) when every PATH is literal and absolute or starts with ~/ (no
#   variable, other ~ form or brace, a glob only in its last component) and
#   lies physically strictly below /tmp, /private/tmp, /var/folders, $TMPDIR, the state root or a
#   $WAAAGH_QUIET_RM_OK entry (colon list; none at or above $HOME counts for a path in $HOME), or
#   a level or more below a lane worktree root (the lane, ~/worktrees.noindex/<repo>/<lane>,
#   ~/worktrees/<repo>/<lane>); the deletion checks still judge it. Never a kill: signal 0 (kill
#   -0, -s 0, -n 0) and kill -l. A literal-PID kill is not "fed by a search", and ps -p/-q PID is
#   a check, not one.
# A subagent (payload agent_id) has no one to answer an ask: every ask above, and every "asked"
#   elsewhere in this header, is a deny for it, its reason prefixed "a subagent has no one to ask,
#   so this is denied" (#568). WAAAGH_SUBAGENT_ASK=ask keeps the ask. The main session still asks.
# Text the hook cannot read (a command named by a variable, an eval or -c script with an expansion,
#   rm -r of an unknown "$VAR", ...; rewrite_ids) is refused once per session with a call to rewrite
#   it, naming a variable's value where the command sets it to a literal (known_value), and asked
#   when the same command comes back (#704). A payload with no session_id asks.
#   WAAAGH_LANE_SAFETY_REWRITE=ask asks at once.
# A newline in a nested sh/bash/zsh -c or eval script (any depth; under find -exec and xargs too) ends
#   a command as `;` does; one quoted inside that script stays text (#588). `function f { BODY; }`
#   is judged by BODY, as `f() { BODY; }` is (#587).
# Scripts the hook could not see (#594): an ANSI-C string ($'...') is decoded as bash and zsh decode
#   it (\n \t \\ \' \" \xHH \NNN, \uHHHH \UHHHHHHHH as UTF-8, \e \E \a \b \f \r \v \?); $"..." is
#   read as zsh reads it, $ then "...", and refused, as bash reads "..."; an escape they decode
#   differently or the hook cannot hold (\cX, an unknown escape, NUL, a byte it uses as a mark,
#   over \377) is refused (asked; denied in a lane, as every refusal here). A script a shell (sh,
#   bash, zsh, dash, ksh, fish; source and . as eval) reads from stdin is judged when it is a
#   heredoc or here-string holding nothing the shell expands where the hook cannot see; from such
#   an expansion, a pipe or a process substitution it is refused. A -c or eval script holding an
#   expansion the hook cannot spell out ($X, ${X}, $N, $(...), a backquote; not $HOME, $PWD, $TMPDIR, $$, $?, $#, $!, $-) is refused, but eval "$(SETUP)" of a known
#   environment setup (ssh-agent, brew shellenv, direnv, pyenv, ...) only when the line also writes
#   or deletes. A script nested over 3 deep is refused. find -exec sh -c with a cd: a relative start
#   is spelled as typed, so its matches resolve after the cd; a cd elsewhere than a match before a
#   deletion is asked, as is any cd under -execdir. watch (its words as sh -c; -x as a command), GNU
#   parallel (as xargs sh -c, its replacement strings the input), fish -c/-C/--command and git -c
#   alias.NAME=VALUE NAME (!SCRIPT as sh -c where git runs it: the top of the work tree after -C,
#   else the -C dir, and any --work-tree / GIT_WORK_TREE; else git VALUE) are followed; options the
#   hook does not list, aliases from the environment, and a ! alias with a git dir (--git-dir,
#   GIT_DIR) or a -C or work tree it cannot spell out are refused.
#   GIT_WORK_TREE=~ (or $...) is not read after git -C.
# The cwd is followed only where the shell is sure to move (#385): a subshell's cd ends at its `)`,
#   pushd/popd are tracked as a stack, and after a cd that may fail or not run (past `||`, at the
#   end of its list), in a pipeline, a backgrounded list or eval, zsh's `cd OLD NEW`, or a relative
#   cd with CDPATH set, the cwd is unknown: relative writes and deletes are denied (see analyze).
#   After a top-level `cd ABS` that may have failed, the shell is in ABS or where it was: what
#   follows is judged in each, and refused when either refuses it (may, #699).
# A resolved `cd` into another linked worktree of the same repository makes that worktree
#   writable too: a lane subagent starts in the orchestrator's working directory and reaches its
#   own worktree by cd.
# Quieter writes: ~/.claude/projects/<project>/memory is writable from every session; in the
#   owner's session `cp .../android/local.properties <linked worktree>/android/` is allowed, and
#   ~/.claude/skills, commands and agents (user-level skills, commands, agents; the dir or anything
#   under it) are writable in the owner's session only, denied in a known lane (#453);
#   WAAAGH_OWNER_SIBLING_WORKTREES=allow (default ask) allows writes and rm -r below another linked
#   worktree of the same repository without a cd into it. `rm -r "$VAR"` is judged by VAR's value
#   when a top-level literal assignment (VAR=..., export VAR=...) that runs unconditionally set it
#   and VAR appears nowhere else but in data (quotes, a quoted heredoc body or a comment given to a
#   plain command). A write through such a "$VAR" is judged by the value too, a relative value where
#   it is used (after any cd), a trailing / kept, so VAR=link/ deletes through the link (#490).
# Output: nothing (allow; the normal permission flow continues) or one hookSpecificOutput JSON
#   object with permissionDecision deny|ask and the reason. WAAAGH_LANE_SAFETY=off disables it.
#   Each part of the reason ends with its stable rule id, [ls-...] (#638; the table in
#   lane-safety.md). A silenced destructive command's ask names the rewrite: drop 2>/dev/null,
#   >/dev/null or || true so a failure shows.
# Decision log (#638): WAAAGH_LANE_SAFETY_LOG=on (default) appends one TSV line per judged call to
#   <state root>/lane-safety/decisions.tsv (ts, decision, rule ids, lane root or outside or - for an
#   allow that never looked the lane up (#707), sha256 of
#   the command, the command scrubbed); off writes none; an absolute path writes there. Over
#   WAAAGH_LANE_SAFETY_LOG_MAX bytes (default 1048576) it rotates to decisions.tsv.1.
#   WAAAGH_LANE_SAFETY_DUMP=tokens prints, instead, the words, quoting, assignments and command
#   positions it judged (lane-safety-dump.sh), for dev/lane-safety-ast-diff.sh (#641).
# Exit: 0 decided (or not a Bash or edit call); 1 cannot run (no jq, unreadable payload; non-blocking);
#   2 bad usage: any argument but -h (the hook takes none; exit 2 blocks the call, so a mis-wired
#   hook is loud rather than silently off).
set -euo pipefail

case "${1:-}" in
  -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
  "") ;;
  *) echo "lane-safety.sh: reads a hook payload on stdin; no arguments" >&2
    echo "Usage: lane-safety.sh < payload.json" >&2; exit 2 ;;
esac
[[ "${WAAAGH_LANE_SAFETY:-on}" != off ]] || exit 0
command -v jq >/dev/null 2>&1 || { echo "lane-safety.sh: jq not found; lane safety not enforced" >&2; exit 1; }

payload=$(cat)
[[ "$payload" == *[![:space:]]* ]] || exit 0
fields=() x=""
# One jq for the four fields, each ended by a NUL, and a fifth only when jq read all of the payload;
# $(...) takes the trailing newlines off: ${x%...} in a loop is slow over a long command.
while IFS= read -r -d '' x; do
  [[ "$x" != *$'\n' ]] || x=$(printf '%s' "$x")
  fields+=("$x")
done < <(jq -j 'def f: (. // "") | tostring | gsub("\u0000"; "");
  [.tool_name, (if .tool_name == "Bash" then .tool_input.command else .tool_input.file_path // .tool_input.notebook_path end), .cwd, .agent_id]
  | map(f + "\u0000") | add' <<<"$payload" 2>/dev/null && printf 'end\0')
((${#fields[@]} == 5)) || { echo "lane-safety.sh: unreadable payload" >&2; exit 1; }
tool=${fields[0]} cmd=${fields[1]} cwd=${fields[2]} agent=${fields[3]}
whole_cmd=$cmd # analyze and what it calls have a cmd of their own
case "$tool" in Bash | Edit | Write | MultiEdit | NotebookEdit) ;; *) exit 0 ;; esac
[[ -n "$cwd" ]] || cwd=$PWD
[[ -n "$cmd" ]] || exit 0

# --- decision log (#638) --------------------------------------------------------------------------
# WAAAGH_LANE_SAFETY_LOG: on (the default), off, or an absolute file path; on (or any other value)
# writes <state root>/lane-safety/decisions.tsv, made 0600 in a 0700 directory. log_decision DECISION IDS WHERE appends one line:
#   ts (UTC)  decision (allow|ask|deny)  rule ids (comma list, - for none)  lane root or outside (-:
#   an allow in a linked worktree, not looked up, #707)
#   sha256 of the command  the command scrubbed (tokens and secret-named values redacted, tabs and
#   newlines as spaces, cut to 500 characters)
# Over WAAAGH_LANE_SAFETY_LOG_MAX bytes (default 1048576) the file moves to decisions.tsv.1 (one old
# file kept) before the line is written. Logging never changes or fails a decision.
# Any other value (a relative path, a typo) logs to the default file, so a mistake never turns the
# log off unseen; only off does.
log_file=""
case "${WAAAGH_LANE_SAFETY_LOG:-on}" in
  off) ;;
  /*) log_file=$WAAAGH_LANE_SAFETY_LOG ;;
  *) log_file=${ORCHESTRATE_STATE_DIR:-${HOME:-/nonexistent}/.claude/orchestrate}/lane-safety/decisions.tsv ;;
esac
log_max=${WAAAGH_LANE_SAFETY_LOG_MAX:-1048576}
[[ "$log_max" =~ ^[1-9][0-9]*$ ]] || log_max=1048576
# A name holding token, secret, passw(or)d, api_key/apikey or access_key, in any case.
secret_re='([Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww]([Oo][Rr])?[Dd]|([Aa][Pp][Ii]|[Aa][Cc][Cc][Ee][Ss][Ss])_?[Kk][Ee][Yy])'
# A credential header's name: Authorization, Proxy-Authorization, Cookie, or one ending -Key, -Token,
# -Secret or -Auth (X-Api-Key, Private-Token), in any case.
secret_hdr_re='(([Pp][Rr][Oo][Xx][Yy]-)?[Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]|[Cc][Oo][Oo][Kk][Ii][Ee]|[-A-Za-z0-9_]*-([Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Aa][Uu][Tt][Hh]))'
# scrub_cmd: stdin's command, one line, with GitHub/API tokens, bearer and basic credentials, URL
# passwords, credential header values (through the closing quote, or the rest of the line when
# unquoted), the password of -u/--user USER:PASS, the -p value after login, sshpass or mysql/mariadb,
# and the values of secret-named assignments (NAME=x) and options (--name x, --name=x) redacted.
scrub_cmd() {
  # The first lines join the command's lines and turn tabs and returns into spaces: one process, not
  # a tr before it (every call pays for the log, #796).
  sed -E -e ':a' -e '$!{' -e 'N' -e 'ba' -e '}' -e 'y/\n/ /' -e $'y/\t\r/  /' \
    -e 's/(gh[pousr]_|github_pat_|glpat-|xox[abprs]-|sk-|AKIA)[A-Za-z0-9_-]+/[REDACTED]/g' \
    -e 's/(^|[^-A-Za-z0-9_])('"$secret_hdr_re"' *: *)[^"'"'"']+/\1\2[REDACTED]/g' \
    -e 's/((^|[ ;&|(])(-u *|--user[ =] *)["'"'"']?[^ :;&|)"'"'"']*:)("[^"]*"|'"'"'[^'"'"']*'"'"'|[^ ;&|)"'"'"']+)/\1[REDACTED]/g' \
    -e 's/((^|[ ;&|(/])(login|sshpass|mysql[a-z]*|mariadb[a-z]*)( [^;&|]*)? -p( +|=)?)("[^"]*"|'"'"'[^'"'"']*'"'"'|[^ ;&|)]+)/\1[REDACTED]/g' \
    -e 's/([Bb]earer|[Bb]asic) +[A-Za-z0-9._~+\/=-]+/\1 [REDACTED]/g' \
    -e 's#(://[^/:@ ]+:)[^@ ]+@#\1[REDACTED]@#g' \
    -e 's/((^|[ ;&|(])-?-?[A-Za-z0-9_]*'"$secret_re"'[-A-Za-z0-9_]*=)("[^"]*"|'"'"'[^'"'"']*'"'"'|[^ ;&|)]+)/\1[REDACTED]/g' \
    -e 's/((^|[ ;&|(])--?[-A-Za-z0-9_]*'"$secret_re"'[-A-Za-z0-9_]* +)("[^"]*"|'"'"'[^'"'"']*'"'"'|[^ ;&|)]+)/\1[REDACTED]/g'
}
# plain_cmd CMD: CMD holds nothing scrub_cmd could redact, so its log line needs no sed (#796). Wider
# than the expressions above, never narrower: every one of them needs a colon or one of these words, so
# a new expression needs its word here. Patterns, not a regex: a regex may fail on bytes that are no
# text in the locale, and that must not read as plain. A long command is sed's: replacing in it is slow
# in bash 3.2.
plain_cmd() {
  ((${#1} <= 2000)) || return 1
  case "$1" in
    *:* | *gh[pousr]_* | *github_pat_* | *glpat-* | *xox[abprs]-* | *sk-* | *AKIA*) return 1 ;;
    *[Bb]earer* | *[Bb]asic* | *login* | *sshpass* | *mysql* | *mariadb*) return 1 ;;
    *[Tt][Oo][Kk][Ee][Nn]* | *[Ss][Ee][Cc][Rr][Ee][Tt]* | *[Pp][Aa][Ss][Ss]* | *[Kk][Ee][Yy]*) return 1 ;;
  esac
}
log_decision() {
  [[ -n "$log_file" ]] || return 0
  (
    umask 077
    local dir=${log_file%/*} sz sha line now
    [[ -n "$dir" ]] || dir=/
    [[ -d "$dir" ]] || mkdir -p "$dir"
    if [[ -f "$log_file" ]]; then
      sz=$(exec wc -c <"$log_file")
      if ((sz >= log_max)); then mv -f "$log_file" "$log_file.1"; fi
    fi
    if command -v sha256sum >/dev/null; then sha=$(printf '%s' "$cmd" | sha256sum)
    else sha=$(printf '%s' "$cmd" | shasum -a 256); fi
    sha=${sha%% *}
    if plain_cmd "$cmd"; then line=${cmd//[$'\t\r\n']/ }
    else line=$(printf '%s' "$cmd" | scrub_cmd); fi
    line=${line:0:500}
    # printf's %(...)T needs bash 4.2; macOS /bin/bash is 3.2.
    if ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2))); then
      TZ=UTC0 printf -v now '%(%Y-%m-%dT%H:%M:%SZ)T' -1
    else now=$(date -u +%Y-%m-%dT%H:%M:%SZ); fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$now" "$1" "${2:--}" "${3:-outside}" "$sha" "$line" >>"$log_file"
  ) 2>/dev/null || true
}
# rule_ids ID...: the distinct ids, comma-separated, in first-seen order.
rule_ids() {
  local i out=","
  for i in "$@"; do [[ "$out" == *",$i,"* ]] || out+="$i,"; done
  out=${out#,}; printf '%s' "${out%,}"
}

# rewritable IDS: every id of the comma list IDS is a refusal of text the hook cannot read, so the
# session can settle it by writing the command another way (#704). Never a rule about what the
# command does where the hook can read it (a write or deletion outside, a silenced or backgrounded
# destructive command), nor code that comes from a program's output (a pipe into sh, source <(...),
# eval "$(CMD)", an unread -c script, eval or here-string on a line with a command substitution, a
# pipe into $SHELL) or a line that names a downloader: saved to a file, the same code would run with
# nobody asked, so a refusal must not steer there. Those are the owner's to approve.
rewrite_ids=" ls-cmd-expansion ls-rm-var ls-vars-blind ls-vars-moved ls-unspelled ls-unseen-setup "
rewrite_ids+=" ls-stdin-expansion ls-xargs-sh-inword ls-xargs-sh-pass ls-xargs-repl "
rewrite_ids+=" ls-read-delete ls-ln-again ls-heredoc ls-subst ls-ansi-c ls-dollar-quote ls-brace-var ls-brace-quoted ls-zsh-glob "
rewritable() {
  local i list
  [[ "$cmd" != *[Cc][Uu][Rr][Ll]* && "$cmd" != *[Ww][Gg][Ee][Tt]* ]] || return 1
  # A script the hook cannot spell out beside any command's output, or a pipe into $SHELL.
  if [[ ",$1," == *,ls-unspelled,* || ",$1," == *,ls-stdin-expansion,* ]] && [[ "$cmd" == *'$('* || "$cmd" == *'`'* || "$cmd" == *'<('* || "$cmd" == *'| '*read* ]]; then return 1; fi
  [[ ! "$cmd" =~ \|\&?[[:space:]]*[\"\']?\$ ]] || return 1
  IFS=, read -r -a list <<<"$1"
  ((${#list[@]})) || return 1
  for i in "${list[@]}"; do [[ "$rewrite_ids" == *" $i "* ]] || return 1; done
}
# rewrite_first: this command was not refused for a rewrite before in this session, and that is now
# recorded, as a sha256 of session, cwd and command in <state root>/lane-safety/rewrites (rotated to
# rewrites.1 past 256 KiB). 1, so the owner is asked as before, when it was, when the payload names
# no session, or when the record cannot be written or read back: a refusal is never repeated for a
# command that cannot be rewritten.
rewrite_first() {
  local session dir f sha
  session=$(jq -r '.session_id // empty | tostring' <<<"$payload" 2>/dev/null) || return 1
  [[ -n "$session" ]] || return 1
  dir=${ORCHESTRATE_STATE_DIR:-${HOME:-/nonexistent}/.claude/orchestrate}/lane-safety f=$dir/rewrites
  if command -v sha256sum >/dev/null; then sha=$(printf '%s\n%s\n%s' "$session" "$cwd" "$cmd" | sha256sum) || return 1
  else sha=$(printf '%s\n%s\n%s' "$session" "$cwd" "$cmd" | shasum -a 256) || return 1; fi
  sha=${sha%% *}
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || return 1
  if grep -Fqxs -e "$sha" "$f" "$f.1"; then return 1; fi
  (
    umask 077
    mkdir -p "$dir" || exit 1
    # One rotation at a time, the size read again under the lock: two at once would move the fresh
    # file over the old one. A lock left by a killed hook is cleared after a minute.
    if [[ -f "$f" ]] && (($(wc -c <"$f") >= 262144)); then
      if mkdir "$f.lock"; then
        if (($(wc -c <"$f") >= 262144)); then mv -f "$f" "$f.1"; fi
        rmdir "$f.lock"
      elif [[ -n "$(find "$f.lock" -maxdepth 0 -mmin +1)" ]]; then rmdir "$f.lock" || true; fi
    fi
    printf '%s\n' "$sha" >>"$f"
  ) 2>/dev/null || return 1
  grep -Fqxs -e "$sha" "$f" "$f.1"
}

# lane_lookup LANE COMMON_DIR STATE_ROOT HOME: LANE, a linked worktree's root, has a live row in a
# lanes.tsv under STATE_ROOT (the rule is at known_lane in lane_main). Run only when a refusal needs
# deny or ask, or when the deadline's answer does (#707): a command nothing refuses never pays for
# it. One awk pass reads every row, normalises its path lexically and matches it as text against
# LANE and LANE's physical path; a row that matches nothing could still match through a symlink,
# so one find lists the symlinks among those rows' paths and their parents, and only a row below
# one is resolved (cd, pwd -P) and matched again. Comparisons are exact (no nocasematch: awk), and
# an awk that cannot read the rows counts as a known lane (errs toward deny).
# WAAAGH_LANE_SAFETY_PROBE=FILE (tests only; unset by default, then it costs one test) appends a
# line to FILE per lookup ("lane_lookup") and per row resolved ("resolve PATH"): xtrace cannot count
# them under bashcov, which takes the trace for itself.
# shellcheck disable=SC2016 # the awk programs are single-quoted on purpose
lane_lookup() {
  local lane=$1 main_co="" lane_p rows links r l f files=() resolved="" probe=${WAAAGH_LANE_SAFETY_PROBE:-}
  [[ -z "$probe" ]] || echo lane_lookup >>"$probe"
  [[ -z "$2" ]] || main_co=$(dirname "$2")
  for f in "$3/lanes.tsv" "$3"/*/lanes.tsv; do [[ ! -r "$f" ]] || files+=("$f"); done
  ((${#files[@]})) || return 1
  lane_p=$(cd "$lane" 2>/dev/null && pwd -P || printf '%s' "$lane")
  # Prints = when a row matches as text; otherwise each distinct normalised live row path.
  rows=$(LS_LANE=$lane LS_LANE_P=$lane_p LS_HOME=$4 LS_MAIN=$main_co LC_ALL=C awk '
    function norm(p,   n, a, i, out) {
      n = split(p, a, "/"); out = ""
      for (i = 1; i <= n; i++) {
        if (a[i] == "" || a[i] == ".") continue
        if (a[i] == "..") { sub(/\/[^\/]*$/, "", out); continue }
        out = out "/" a[i]
      }
      return out == "" ? "/" : out
    }
    function inside(a, b) { return a == b || b == "/" || index(a, b "/") == 1 }
    BEGIN { lane = ENVIRON["LS_LANE"]; lp = ENVIRON["LS_LANE_P"]; home = ENVIRON["LS_HOME"]; main = ENVIRON["LS_MAIN"] }
    {
      r = $0; sub(/\r$/, "", r)
      if (r == "" || substr(r, 1, 1) == "#" || index(r, "\t") == 0) next
      wt = substr(r, 1, index(r, "\t") - 1)
      st = r; sub(/.*\t/, "", st); sub(/[[:space:]]+$/, "", st)
      if (st == "done" || st == "merged" || st == "closed" || st == "abandoned") next
      if (substr(wt, 1, 1) == "/") { }
      else if (wt == "~" || substr(wt, 1, 2) == "~/") wt = home substr(wt, 2)
      else if (main == "") next
      else wt = main "/" wt
      wt = norm(wt)
      if (inside(lane, wt) || inside(lp, wt) || inside(wt, lane) || inside(wt, lp)) { found = 1; exit }
      if (!(wt in seen)) { seen[wt] = 1; out[++n] = wt }
    }
    END { if (found) print "="; else for (i = 1; i <= n; i++) print out[i] }' "${files[@]}") || return 0
  [[ "$rows" != "=" ]] || return 0
  [[ -n "$rows" ]] || return 1
  # The symlinks among the rows' paths and all their ancestors, each asked once.
  links=$(printf '%s\n' "$rows" | LC_ALL=C awk '{ p = $0; while (index(p, "/")) { if (!(p in s)) { s[p] = 1; print p }; sub(/\/[^\/]*$/, "", p) } }' |
    tr '\n' '\000' | xargs -0 sh -c 'find "$@" -prune -type l 2>/dev/null' sh || true)
  [[ -n "$links" ]] || return 1
  while IFS= read -r r; do
    while IFS= read -r l; do
      [[ "$r" == "$l" || "$r" == "$l"/* ]] || continue
      [[ -z "$probe" ]] || echo "resolve $r" >>"$probe"
      resolved+="$(cd "$r" 2>/dev/null && pwd -P || printf '%s' "$r")"$'\n'
      break
    done <<<"$links"
  done <<<"$rows"
  [[ -n "$resolved" ]] || return 1
  # The resolved paths, matched as they are (pwd -P prints them normalised).
  printf '%s' "$resolved" | LS_LANE=$lane LS_LANE_P=$lane_p LC_ALL=C awk '
    function inside(a, b) { return a == b || b == "/" || index(a, b "/") == 1 }
    BEGIN { lane = ENVIRON["LS_LANE"]; lp = ENVIRON["LS_LANE_P"] }
    inside(lane, $0) || inside(lp, $0) || inside($0, lane) || inside($0, lp) { f = 1; exit }
    END { exit !f }'
}

# lane_main: every check below, run in a worker process under the deadline at the end of this file.
lane_main() {
home=${HOME:-/nonexistent}
state_root=${ORCHESTRATE_STATE_DIR:-$home/.claude/orchestrate}
# Raw forbidden roots; an edit tool call has nothing else to check, so it stops here without any.
forbid_raw=()
if [[ -n "${WAAAGH_LANE_FORBID:-}" ]]; then
  IFS=: read -r -a extra <<<"$WAAAGH_LANE_FORBID"
  ((${#extra[@]} == 0)) || forbid_raw+=("${extra[@]}")
fi
if [[ -r "$state_root/lane-forbidden" ]]; then
  while IFS= read -r v || [[ -n "$v" ]]; do forbid_raw+=("$v"); done <"$state_root/lane-forbidden"
fi
[[ "$tool" == Bash || ${#forbid_raw[@]} -gt 0 ]] || exit 0
US=$'\037' OP=$'\002'
# Quote marks (#387 review): the tokenizer strips quotes, and spells each quoted or escaped
# { } , ( ) # ^ ~ * as its own control byte (MK, in that order), so brace and zsh glob checks see
# only the characters the shell would expand. unmark S sets um to S spelled back; a path is unmarked
# before it is resolved (subst_word), a bash -c or eval body before it is tokenized again (analyze),
# and the decision's reason before it is printed.
# RG is the reverse: an unquoted zsh numeric range's `<` (`<1-10>`, `<->`), which the tokenizer keeps
# in its word instead of reading a redirection, so zsh_glob refuses it (#389).
# MKBR, BR: a quoted {} as marked, and plain. Bash 3.2 keeps the quotes of "${x//.../'{}'}", so both are variables.
MKBR=$'\021\022' BR='{}'
MK=$'\021\022\023\024\025\026\027\030\031' MKB=$'\021\022\023' RG=$'\032'
um=""
unmark() {
  local s=$1 c='{' d='}' e=',' f='(' g=')' h='#' i='^' j='~' k='*' l='<'
  case "$s" in *[$MK$RG]*) ;; *) um=$s; return 0 ;; esac
  s=${s//$'\021'/$c} s=${s//$'\022'/$d} s=${s//$'\023'/$e} s=${s//$'\024'/$f} s=${s//$'\025'/$g}
  s=${s//$'\026'/$h} s=${s//$'\027'/$i} s=${s//$'\030'/$j} s=${s//$'\031'/$k} s=${s//$'\032'/$l}
  um=$s
}

# --- path helpers -------------------------------------------------------------------------------
# norm ABS: lexical normalisation (., .., //, trailing /).
norm() {
  local p=$1 out="" part
  local IFS=/
  # shellcheck disable=SC2086
  set -f; set -- $p; set +f
  for part in "$@"; do
    case "$part" in
      "" | .) ;;
      ..) out=${out%/*} ;;
      *) out="$out/$part" ;;
    esac
  done
  printf '%s\n' "${out:-/}"
}
# normal ABS: norm would print ABS as it is, so the caller needs no $(norm ...), a process each: the
# protected roots alone are 25, asked for every deletion (#796).
normal() {
  case "$1" in
    /) return 0 ;;
    *//* | */ | */. | */.. | */./* | */../* | *$'\n') return 1 ;;
    /*) return 0 ;;
  esac
  return 1
}
# resolve ABS: ABS normalised the way the OS walks it, left to right (#380): a `..` after a
# directory that is or runs through a symlink climbs from that directory's physical path (with
# `<lane>/sl -> <checkout>/sub`, `<lane>/sl/../f` is `<checkout>/f`, not `<lane>/f`). The spelling
# stays lexical wherever both walks reach the same directory (/var vs /private/var on macOS).
resolve() {
  case "$1" in *..*) ;; *) norm "$1"; return 0 ;; esac
  local p=$1 out="" part lex q linked=no
  local IFS=/
  # shellcheck disable=SC2086
  set -f; set -- $p; set +f
  for part in "$@"; do
    case "$part" in
      "" | .) ;;
      ..)
        lex=${out%/*}
        # No symlink along OUT: its physical parent is its lexical one, no need to ask the OS.
        if [[ $linked == yes && -n "$out" && -d "$out" ]] && q=$(cd -P "$out/.." 2>/dev/null && pwd -P) &&
          [[ "$q" != "$(phys "${lex:-/}")" ]]; then out=${q%/} linked=no
        else out=$lex; fi ;;
      *) out="$out/$part"; [[ ! -L "$out" ]] || linked=yes ;;
    esac
  done
  printf '%s\n' "${out:-/}"
}
# expand WORD BASE [lex]: prints an absolute path, or returns 1 when the word holds a variable or a
# command substitution the hook cannot expand. A file operand resolves as the OS walks it (resolve);
# with lex, a `cd` target normalises lexically, as the shell's logical cd applies `..` to its
# logical cwd (with `<lane>/esc -> /tmp/a/b`, `cd esc/../..` lands above the lane, not in /tmp).
expand() {
  local mode=${3:-} w
  subst_word "$1" "$2" || return 1
  w=$sw
  [[ "$w" == /* ]] || w="$2/$w"
  if [[ "$mode" == lex ]]; then norm "$w"; else resolve "$w"; fi
}
# subst_word WORD BASE: sets sw to WORD with ~, ~user (user_home), $HOME, $PWD (BASE) and $TMPDIR
# spelled out, still relative when WORD is; returns 1 when another variable, a command substitution
# or a ~NAME the hook cannot spell out remains. vars_moved starts empty here: subst_word also runs
# before the command is read (the state file, the env list), and set -u must not crash it open.
sw="" vars_moved=" "
subst_word() {
  local w base=$2 n
  unmark "$1"; w=$um
  # A HOME, PWD or TMPDIR the command may set itself is not the hook's (vars_moved, #645).
  case "$1" in "~" | \~/*) [[ "$vars_moved" != *" HOME "* ]] || return 1 ;; esac
  case "$w" in
    '$HOME' | '${HOME}' | '$HOME/'* | '${HOME}/'*) [[ "$vars_moved" != *" HOME "* ]] || return 1 ;;
    '$PWD' | '${PWD}' | '$PWD/'* | '${PWD}/'*) [[ "$vars_moved" != *" PWD "* ]] || return 1 ;;
    '$TMPDIR' | '${TMPDIR}' | '$TMPDIR/'* | '${TMPDIR}/'*) [[ "$vars_moved" != *" TMPDIR "* ]] || return 1 ;;
  esac
  # Only an unquoted leading ~ expands: a quoted one ($1 holds its mark) is a plain character (#389).
  case "$1" in
    "~") w=$home ;;
    \~/*) w="$home/${w#\~/}" ;;
    \~?*) n=${1#\~} n=${n%%/*}; user_home "$n" || return 1; w="$uh${w#\~"$n"}" ;;
    # Spelled ./~… so that judging the result again (expand) cannot expand it either.
    $'\030'*) w="./$w" ;;
  esac
  case "$w" in
    '$HOME' | '${HOME}') w=$home ;;
    '$HOME/'*) w="$home/${w#\$HOME/}" ;;
    '${HOME}/'*) w="$home/${w#\$\{HOME\}/}" ;;
    '$PWD' | '${PWD}') w=$base ;;
    '$PWD/'*) w="$base/${w#\$PWD/}" ;;
    '${PWD}/'*) w="$base/${w#\$\{PWD\}/}" ;;
  esac
  if [[ -n "${TMPDIR:-}" ]]; then
    case "$w" in
      '$TMPDIR' | '${TMPDIR}') w=$TMPDIR ;;
      '$TMPDIR/'*) w="$TMPDIR/${w#\$TMPDIR/}" ;;
      '${TMPDIR}/'*) w="$TMPDIR/${w#\$\{TMPDIR\}/}" ;;
    esac
  fi
  case "$w" in *'$'* | *'`'*) return 1 ;; esac
  sw=$w
}
# user_home NAME: sets uh to the home directory ~NAME names (#389), by bash's own tilde expansion of
# the checked name (nothing else is evaluated). zsh reads ~NAME first as a named directory, which a
# parameter holding an absolute path also is (`root=/tmp; echo ~root` is /tmp), so it returns 1 for
# a name the hook cannot be sure of: no such user, a directory stack number (~1), a name that
# appears anywhere else in the command (an assignment, read, for) or as an environment variable, or
# a command using hash -d. A named directory the user's own startup files define is not visible.
uh=""
user_home() {
  local n=$1 h t
  [[ "$n" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ && ! "$n" =~ ^[0-9]+$ ]] || return 1
  case "$cmd" in *hash*-d*) return 1 ;; esac
  t=${cmd//"~$n"/}
  t=${t//[!A-Za-z0-9._-]/ }
  [[ " $t " != *" $n "* ]] || return 1
  [[ -z "$(printenv -- "$n" 2>/dev/null)" ]] || return 1
  eval "h=~$n"
  [[ "$h" == /* ]] || return 1
  uh=$h
}
# Globs (#384). The shell expands a glob before the command runs, so a glob in a middle path part
# (`rm -rf <lane>/*/.ssh`, `echo x > <nest>/s*/../README`) reaches whatever it matches through, not
# the literal text. globbed WORD: WORD holds a glob character. deep_glob WORD: one sits before a
# later `/` (a final part's glob is judged by the directory it lists, check_delete). At most
# glob_max matches (and brace words) are judged in the whole command (each costs a few forks): more
# is too many. A timed-out hook must not decide (hooks.json gives it 600 seconds and blocks on a timeout), so the
# expansion is bounded before it runs (#387 review): the literal word is judged first and a word
# already refused is never expanded; a word with more than glob_parts_max globbed path parts is
# refused unexpanded (`/System/*/*/*/*/*/*/*/x` walks the disk for minutes); and once the hook has
# run hook_budget seconds ($SECONDS; half the deadline, at least 3), what is left to expand or judge
# is refused.
glob_max=100 glob_left=100 glob_parts_max=2 hook_budget=$((deadline / 2))
((hook_budget >= 3)) || hook_budget=3
globbed() { [[ "$1" == *[*?[]* ]]; }
deep_glob() { local x=${1#*[*?[]}; [[ "$1" != "$x" && "$x" == */* ]]; }
over_time() { ((SECONDS >= hook_budget)); }
# glob_refuse ID LABEL WHY: a word the hook cannot judge path by path: denied in a lane, asked
# elsewhere. ID is the stable rule id (#638), as for deny and ask.
glob_refuse() {
  if [[ -n "$lane" ]]; then lane_deny "$1" "$2: $3"; else ask "$1" "$2: $3"; fi
}
# glob_parts WORD: sets gp to the number of WORD's path parts holding a glob character.
gp=0
glob_parts() {
  local part IFS=/
  gp=0
  set -f
  # shellcheck disable=SC2086
  for part in $1; do [[ "$part" != *[*?[]* ]] || gp=$((gp + 1)); done
  set +f
}
# glob_expand WORD BASE LABEL: glob_words WORD BASE within the bounds above; returns 1 after refusing
# LABEL (too many globbed parts, out of time, too many matches). For a value a loop's name may hold
# (loop_v, may_words) neither number refuses: gw is then the matches of the first glob_parts_max
# globbed parts, each with the rest of WORD as written, as many as glob_left lets through.
glob_expand() {
  local w=$1 tail="" m l=()
  glob_parts "$w"
  if [[ ${loop_v:-no} == yes ]]; then
    while ((gp > glob_parts_max)); do tail="/${w##*/}$tail"; w=${w%/*}; glob_parts "$w"; done
    if over_time; then glob_refuse ls-out-of-time "$3" "glob left unexpanded: the hook ran out of time; name the paths"; return 1; fi
    gw=()
    ((glob_left > 0)) || return 0
    glob_words "$w" "$2"
    for m in ${gw[@]+"${gw[@]}"}; do ((${#l[@]} >= glob_max)) || l+=("$m$tail"); done
    gw=(${l[@]+"${l[@]}"})
    return 0
  fi
  if ((gp > glob_parts_max)); then
    glob_refuse ls-glob-deep "$3" "glob too deep to check ($gp globbed path parts, over $glob_parts_max); name the paths"; return 1
  fi
  if over_time; then glob_refuse ls-out-of-time "$3" "glob left unexpanded: the hook ran out of time; name the paths"; return 1; fi
  glob_words "$1" "$2"
  if ((glob_left < 0)); then too_many "$3"; return 1; fi
  return 0
}
# zsh_glob WORD [braces]: WORD (a write, delete, ln or cd operand) holds unquoted glob syntax bash
# does not expand the way the user's zsh does (#387 review): a ( ) group (`h(m|x)`, `(hm)`,
# qualifiers, extglob; the tokenizer keeps a `(` that continues an argument word), `^`, a recursive
# `**/`, a `#` after a glob character (`*#`, extended_glob), a numeric range (`<1-10>`, `<->`, #389),
# or a `~` anywhere but a leading `~`, `~/` or `~user` the hook can spell out (`*~*.c`, `~1`). Quoted characters are marked (MK), so they never count (`'out/a (1).txt'`).
# A lone `#` is literal (extended_glob is off by default: `out/b#1`), and so is one in `${...}`
# (`${HOME#/}`); `**` not before a `/` is `*` in both shells (`out/**` is judged as `out/*`); a
# trailing `~` (a backup file, `rm -f *~`) is no glob. With braces, the `~` test waits for each
# brace word (`{~,zz}` is `~` and `zz`).
zsh_glob() {
  local w=${1//'$(...)'/} r p
  while [[ "$w" == *'${'*'}'* ]]; do p=${w%%'${'*} r=${w#*'${'} r=${r#*\}} w=$p$r; done
  case "$w" in *'('* | *')'* | *'^'* | *'**/'* | *[]*?]'#'* | *"$RG"*) return 0 ;; esac
  [[ "${2:-}" != braces ]] || return 1
  r=$w
  case "$r" in
    "~" | \~/*) r=${r#\~} ;;
    # ~user, when the hook can spell it out (user_home, #389).
    \~[A-Za-z0-9._]*) p=${r#\~} p=${p%%/*}; ! user_home "$p" || r=${r#\~"$p"} ;;
  esac
  [[ "$r" == *'~'?* ]]
}
# Brace expansion (#387 review). The shell expands `{a,b}` and `{x..y[..step]}` before globbing and
# tilde expansion, so `rm -rf {~,zz}` removes $HOME. brace_words WORD: sets bw to WORD's brace
# expansion, done here by the same rule as bash (the leftmost `{` whose matching `}` holds a
# top-level comma or a sequence, repeated until none is left), so nothing is executed; returns 1
# when WORD has none, 2 when it makes more than glob_max words, 3 when the hook runs out of time.
# pre_words bounds the work first: a word over word_max characters or with over brace_max `{` is
# refused unexpanded (`{{{...` thousands deep made the split quadratic past the hook's timeout).
# seq_max: a sequence makes at most seq_max + 1 words (pre_words lowers it for a loop's value).
word_max=4096 brace_max=64 seq_max=$glob_max
bw=() bs_pre="" bs_post="" bs_alts=()
brace_words() {
  local q=("$1") k=0 w a found=no rc
  bw=()
  while ((k < ${#q[@]})); do
    if over_time; then return 3; fi
    w=${q[k]}; k=$((k + 1))
    rc=0
    brace_split "$w" || rc=$?
    if ((rc == 0)); then
      found=yes
      for a in "${bs_alts[@]}"; do q+=("$bs_pre$a$bs_post"); done
      ((${#q[@]} - k + ${#bw[@]} <= glob_max)) || return 2
    elif ((rc == 3)); then return 3
    else bw+=("$w"); fi
  done
  [[ $found == yes ]] || return 1
}
# brace_split WORD: sets bs_pre, bs_alts and bs_post for WORD's leftmost brace expression; returns 1
# when it has none, 3 when the hook runs out of time. One pass pairs each `{` with its `}` on a stack
# and keeps the leftmost pair holding a top-level comma or a sequence, so a deep or unmatched nest
# costs one walk of the word, not one per `{`.
brace_split() {
  local w=$1 n=${#1} j c top=0 op=() cm=() i p start best=-1 alts=()
  for ((j = 0; j < n; j++)); do
    if ((!(j & 1023))) && over_time; then return 3; fi
    c=${w:j:1}
    if [[ "$c" == "{" ]]; then op[top]=$j cm[top]=""; top=$((top + 1))
    elif [[ "$c" == , ]]; then ((top == 0)) || cm[top - 1]="${cm[top - 1]} $j"
    elif [[ "$c" == "}" ]] && ((top)); then
      top=$((top - 1)) i=${op[top]}
      ((best < 0 || i < best)) || continue
      if [[ -n "${cm[top]}" ]]; then
        alts=() start=$((i + 1))
        for p in ${cm[top]}; do alts+=("${w:start:p-start}"); start=$((p + 1)); done
        alts+=("${w:start:j-start}")
      else
        bs_alts=()
        brace_seq "${w:i+1:j-i-1}" || continue
        alts=("${bs_alts[@]}")
      fi
      best=$i bs_pre=${w:0:i} bs_post=${w:j+1}
    fi
  done
  ((best >= 0)) || return 1
  bs_alts=("${alts[@]}")
}
# brace_seq BODY: sets bs_alts to the sequence {BODY} makes (integers, zero-padded when either end
# is, or single letters; an optional step), at most seq_max + 1 of them; returns 1 when BODY is no
# sequence. No subshells: printf -v, so a long sequence costs no forks.
brace_seq() {
  local x y s=1 width=0 v cx cy pv
  if [[ "$1" =~ ^(-?[0-9]+)\.\.(-?[0-9]+)(\.\.(-?[0-9]+))?$ ]]; then
    x=${BASH_REMATCH[1]} y=${BASH_REMATCH[2]}
    [[ -z "${BASH_REMATCH[4]}" ]] || s=${BASH_REMATCH[4]#-}
    # Ends too long for shell arithmetic make more words than the hook judges.
    if ((${#x} > 9 || ${#y} > 9 || ${#s} > 9)); then
      for ((v = 0; v <= seq_max; v++)); do bs_alts+=("$v"); done
      return 0
    fi
    [[ "$x" != 0?* && "$x" != -0?* && "$y" != 0?* && "$y" != -0?* ]] || width=$((${#x} > ${#y} ? ${#x} : ${#y}))
    dec x "$x"; dec y "$y"; s=$((10#$s)); ((s > 0)) || s=1
    v=$x
    while ((${#bs_alts[@]} <= seq_max)); do
      if ((width)); then printf -v pv '%0*d' "$width" "$v"; bs_alts+=("$pv"); else bs_alts+=("$v"); fi
      if ((x <= y)); then v=$((v + s)); ((v <= y)) || break
      else v=$((v - s)); ((v >= y)) || break; fi
    done
    return 0
  fi
  if [[ "$1" =~ ^([A-Za-z])\.\.([A-Za-z])(\.\.(-?[0-9]+))?$ ]]; then
    printf -v cx '%d' "'${BASH_REMATCH[1]}"
    printf -v cy '%d' "'${BASH_REMATCH[2]}"
    [[ -z "${BASH_REMATCH[4]}" ]] || s=${BASH_REMATCH[4]#-}
    ((${#s} <= 9)) || s=1
    s=$((10#$s)); ((s > 0)) || s=1
    v=$cx
    while ((${#bs_alts[@]} <= seq_max)); do
      printf -v pv '%03o' "$v"
      # shellcheck disable=SC2059
      printf -v pv "\\$pv"
      bs_alts+=("$pv")
      if ((cx <= cy)); then v=$((v + s)); ((v <= cy)) || break
      else v=$((v - s)); ((v >= cy)) || break; fi
    done
    return 0
  fi
  return 1
}
# dec VAR N: sets VAR to the signed decimal N, leading zeros read as decimal.
dec() { local n=$2 sg=""; [[ "$n" != -* ]] || { sg=-; n=${n#-}; }; printf -v "$1" '%s' "$sg$((10#$n))"; }
# pre_words WORD BASE LABEL: the shell's own expansions judged before WORD's path (#387 review): a
# zsh glob is refused; a brace expansion sets bw to its words, taken from glob_left (returns 0: judge
# each word instead of WORD); one around a variable the hook cannot spell out, making too many
# words, beside a quoted or escaped brace or comma (`{hm/.ssh,'{'}`: bash keeps the quoted `{`
# literal, so the hook's own split would differ), or in a word over word_max characters or brace_max
# braces, is refused. Returns 1 to go on with WORD itself, 2 after refusing. In a value a loop's name
# may hold (loop_v), sequences that make too many words are cut short instead ({1..150} to its first
# 10 or 1): the words of one differ in a number or a letter, never in the directory they name.
pre_words() {
  local w=$1 rc=0 zsh="zsh glob syntax the hook cannot expand faithfully; name the paths" lb=$3 t
  ((${#lb} <= 200)) || lb="${lb:0:200}..."
  if ((${#w} > word_max)); then glob_refuse ls-word-long "$lb" "word too long to check (over $word_max characters); name the paths"; return 2; fi
  if [[ "$w" != *'{'*'}'* ]]; then
    if zsh_glob "$w"; then glob_refuse ls-zsh-glob "$lb" "$zsh"; return 2; fi
    return 1
  fi
  t=${w//[!\{]/}
  if ((${#t} > brace_max)); then glob_refuse ls-brace-many "$lb" "too many braces to check (over $brace_max in one word); name the paths"; return 2; fi
  if [[ "$w" == *[$MKB]* ]]; then glob_refuse ls-brace-quoted "$lb" "quoted brace in a brace expansion; name the paths"; return 2; fi
  if zsh_glob "$w" braces; then glob_refuse ls-zsh-glob "$lb" "$zsh"; return 2; fi
  case "$w" in
    *'$'* | *'`'*)
      if subst_word "$w" "$2"; then w=$sw
      else
        brace_words "$w" || rc=$?
        if ((rc == 1)); then
          if zsh_glob "$w"; then glob_refuse ls-zsh-glob "$lb" "$zsh"; return 2; fi
          return 1
        fi
        glob_refuse ls-brace-var "$lb" "brace expansion around a variable or command substitution; expand it and name the paths"; return 2
      fi ;;
  esac
  brace_words "$w" || rc=$?
  if ((rc == 1)); then
    if zsh_glob "$1"; then glob_refuse ls-zsh-glob "$lb" "$zsh"; return 2; fi
    return 1
  fi
  if ((rc == 3)); then glob_refuse ls-out-of-time "$lb" "brace expansion left unexpanded: the hook ran out of time; name the paths"; return 2; fi
  if [[ ${loop_v:-no} == yes ]]; then
    local seq_max
    for seq_max in 9 0; do
      ((rc == 2)) || break
      rc=0; brace_words "$w" || rc=$?
    done
    if ((rc == 3)); then glob_refuse ls-out-of-time "$lb" "brace expansion left unexpanded: the hook ran out of time; name the paths"; return 2; fi
  elif ((rc == 0)); then glob_left=$((glob_left - ${#bw[@]})); fi
  if ((rc != 0 || glob_left < 0)); then glob_refuse ls-glob-many "$lb" "brace expansion makes too many paths (over $glob_max); name them"; return 2; fi
  return 0
}
# glob_words WORD BASE: sets gw to the words the shell's own globbing makes of WORD (variables
# already spelled out) from the logical cwd BASE (nullglob), at most glob_max + 1 of them, and
# takes them from glob_left; below zero, the command's globs match too many paths.
gw=()
glob_words() {
  local m
  gw=()
  while IFS= read -r -d '' m; do gw+=("$m"); done < <(glob_list "$1" "$2")
  glob_left=$((glob_left - ${#gw[@]}))
}
glob_list() {
  (
    if [[ "$1" != /* ]]; then cd "$2" 2>/dev/null || exit 0; fi
    shopt -s nullglob; set +f
    # bash 3.2 (macOS /bin/sh, which find -exec sh runs) globs `.?` and `.[.]` to `..`; bash 5.2
    # skips . and .. unless told not to (#515 review).
    shopt -u globskipdots 2>/dev/null || :
    local o seen=/ m n=0 opts=(-u)
    # The command names nocaseglob, or zsh's NO_CASE_GLOB or caseglob: matched both ways (#902).
    o=$(tr -d '_\\"'"'" <<<"${vars_text:-}" | tr '[:upper:]' '[:lower:]')
    [[ "$o" != *caseglob* ]] || opts=(-u -s)
    IFS=""
    for o in "${opts[@]}"; do
      shopt "$o" nocaseglob
      # shellcheck disable=SC2086
      for m in $1; do
        [[ "$seen" != *"//$m//"* ]] || continue
        [[ ${#opts[@]} == 1 ]] || seen+="/$m//"
        printf '%s\0' "$m"; n=$((n + 1)); ((n <= glob_max)) || break 2
      done
    done
  )
}
# too_many LABEL: a glob matched more paths than the hook judges.
too_many() { glob_refuse ls-glob-many "$1" "glob matches too many paths (over $glob_max); name them"; }
# cwd_lost: set (to the command, e.g. `popd`, and why: lose) once the hook cannot know the shell's
# directory for the rest of the command line (popd past the pushes, pushd other than `pushd DIR`,
# cd -, cd given both -L and -P, and the cases analyze lists, #385); a later `cd ABS` clears it. While set, a relative write, delete or git work tree is denied: the
# hook cannot say where it lands.
cwd_lost=""
# lost_rel WORD: cwd_lost is set and WORD names a path relative to the cwd ($PWD counts; ~, $HOME
# and $TMPDIR do not; $NAME counts as its recorded value, and any other is left to the usual checks).
lost_rel() {
  [[ -n "$cwd_lost" ]] || return 1
  case "$1" in
    "~" | \~/* | '$HOME' | '${HOME}' | '$HOME/'* | '${HOME}/'*) return 1 ;;
    '$PWD' | '${PWD}' | '$PWD/'* | '${PWD}/'*) return 0 ;;
    \~[A-Za-z0-9._]*) local n=${1#\~}; n=${n%%/*}; ! user_home "$n" || return 1 ;;
  esac
  if [[ -n "${TMPDIR:-}" ]]; then
    case "$1" in '$TMPDIR' | '${TMPDIR}' | '$TMPDIR/'* | '${TMPDIR}/'*) return 1 ;; esac
  fi
  # $NAME holding a recorded relative value lies below the unknown cwd too (`X=.; cd -; find $X`).
  if [[ "$1" == *'$'* ]]; then
    local v; unmark "$1"
    v=$(subst_var "$um") && [[ "$v" != *'$'* ]] && lost_rel "$v"; return
  fi
  case "$1" in *'`'* | /*) return 1 ;; esac
  return 0
}
lost_why() { printf '%s' "the working directory is unknown after $cwd_lost; use an absolute path (git -C /abs/dir ..., or cd /abs/dir && ..., the path written out)"; }
# cdpath_word WORD: WORD is a cd target bash looks up in CDPATH (not /, ./, ../, . or ..).
cdpath_word() { case "$1" in /* | ./* | ../* | . | .. | "") return 1 ;; esac; return 0; }
# inside A B: A is B or below it.
inside() { [[ "$1" == "$2" || "$2" == / || "$1" == "$2"/* ]]; }
# phys ABS: ABS with its nearest existing directory resolved to its physical path (pwd -P), so a
# path spelled through a symlink (/var/... vs /private/var/... on macOS) compares with one git or
# pwd -P printed; ABS itself when nothing along it resolves.
phys() {
  local d=$1 rest="" p
  while [[ ! -d "$d" && "$d" == /*/* ]]; do rest="/${d##*/}$rest"; d=${d%/*}; done
  if p=$(cd "$d" 2>/dev/null && pwd -P); then norm "$p$rest"; else printf '%s\n' "$1"; fi
}
# real ABS: phys ABS with a symlink at ABS itself followed too, dangling or not (a write through
# `<lane>/f -> <checkout>/f` lands at its target), up to 40 links deep; a `..` in a link's target
# resolves as the OS walks it (resolve).
real() {
  local t=$1 l n=0
  while [[ -L "$t" ]] && ((n++ < 40)); do
    l=$(readlink "$t") || break
    [[ "$l" == /* ]] || l="$(phys "${t%/*}")/$l"
    t=$(resolve "$l")
  done
  phys "$t"
}
# reaches T R GLOB PREFIX: R lies strictly below T, and deleting T (with GLOB: T's entries whose
# names start with PREFIX) takes R with it. Under fold_on the comparisons ignore case, so R's rest
# is cut by length, not by T's spelling.
reaches() {
  local rest t=${1%/}
  [[ "$2" != "$1" ]] && inside "$2" "$1" || return 1
  [[ $3 == yes ]] || return 0
  rest=${2:${#t}+1}
  [[ "${rest%%/*}" == "$4"* ]]
}
# Case folding (#467). On a case-insensitive filesystem (macOS APFS by default) `rm -r ~/.GRADLE`
# removes ~/.gradle, so a path is compared with the protected and forbidden roots without regard to
# case. WAAAGH_LANE_CASEFOLD=yes|no decides; by default it is on for macOS and Windows shells
# ($OSTYPE, no fork) and off elsewhere. It only ever adds denials: the in-bounds checks (lane, temp
# dirs, allowed roots, the own lane below a forbidden root) stay exact, so another case of the lane's
# name is no lane path. fold_on / fold_off toggle bash's nocasematch around those comparisons.
case "${WAAAGH_LANE_CASEFOLD:-}" in
  yes | no) fold=$WAAAGH_LANE_CASEFOLD ;;
  *) case "${OSTYPE:-}" in darwin* | msys* | cygwin* | win*) fold=yes ;; *) fold=no ;; esac ;;
esac
fold_on() { [[ $fold == no ]] || shopt -s nocasematch; }
fold_off() { shopt -u nocasematch; }

# Roots a deletion may never reach. Trees: no deleting them, anything in them, or an ancestor.
# Exact: no deleting them or an ancestor (their contents are fine, e.g. /tmp/x, ~/src/x).
trees=("$home/Library" "$home/.gradle" "$home/.android" "$home/.m2" "$home/.ssh" "$home/Android"
  /Applications /System /Library /usr /bin /sbin /etc /opt /private/etc)
for v in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}"; do [[ -z "$v" ]] || trees+=("$v"); done
if [[ -n "${WAAAGH_PROTECTED_PATHS:-}" ]]; then
  IFS=: read -r -a extra <<<"$WAAAGH_PROTECTED_PATHS"
  for v in "${extra[@]}"; do [[ -z "$v" ]] || trees+=("$v"); done
fi
exacts=(/ "$home" "$home/.claude" "$home/.config" /var /private /tmp /private/tmp /Users /home /Volumes)

# logical_top TOP DIR: TOP, a physical path git printed, as spelled along DIR, a path at or below
# it that may run through a symlink (macOS: /var/... is /private/var/..., /tmp is /private/tmp),
# so it compares with the paths the command and cwd spell; TOP itself when DIR does not reach it.
logical_top() {
  local top d=$2 p
  top=$(norm "$1")
  while [[ "$d" == /* ]]; do
    p=$(cd "$d" 2>/dev/null && pwd -P) || break
    if [[ "$p" == "$top" ]]; then printf '%s\n' "$d"; return 0; fi
    [[ "$p" == "$top"/* && "$d" == /*/* ]] || break
    d=${d%/*}
  done
  printf '%s\n' "$top"
}
# Lane mode: the lane root is the linked worktree holding cwd (or $WAAAGH_LANE_ROOT), spelled as
# cwd spells it; lane_phys is its physical path (what git prints), allowed as well.
lane=${WAAAGH_LANE_ROOT:-} lane_phys=""
if [[ -z "$lane" ]] && command -v git >/dev/null 2>&1; then
  gd=$(git -C "$cwd" rev-parse --path-format=absolute --git-dir --git-common-dir --show-toplevel 2>/dev/null || true)
  if [[ -n "$gd" ]]; then
    { IFS= read -r g1; IFS= read -r g2; IFS= read -r top; } <<<"$gd" || true
    if [[ "$g1" != "$g2" && -n "$top" ]]; then
      lane_phys=$(norm "$top")
      lane=$(logical_top "$top" "$(norm "$cwd")")
    fi
  fi
fi
[[ -z "$lane" ]] || lane=$(norm "$lane")
[[ -n "$lane_phys" ]] || lane_phys=$lane
allowed=()
if [[ -n "$lane" ]]; then
  allowed=("$lane" "${ORCHESTRATE_STATE_DIR:-$home/.claude/orchestrate}")
  [[ "$lane_phys" == "$lane" ]] || allowed+=("$lane_phys")
  temps=${WAAAGH_LANE_TEMP-/tmp:/private/tmp:/var/folders${TMPDIR:+:$TMPDIR}}
  if [[ -n "$temps${WAAAGH_LANE_ALLOW:-}" ]]; then
    IFS=: read -r -a extra <<<"$temps:${WAAAGH_LANE_ALLOW:-}"
    for v in "${extra[@]}"; do [[ -z "$v" ]] || allowed+=("$(norm "$v")"); done
  fi
fi
in_allowed() { local a; for a in "${allowed[@]}"; do inside "$1" "$a" && return 0; done; return 1; }
# allowed_p: each configured root (state, temp, WAAAGH_LANE_ALLOW) by its physical path, used only to
# judge the physical path a deletion reaches (del_ok, #380), never writes. A root whose physical path
# is /, $HOME or a system root (exacts), or holds one, is left out: a link to /Users must not let
# `rm -rf /Users/Shared/x` through.
allowed_p=() exacts_pp=()
if ((${#allowed[@]} > 1)); then
  for v in "${allowed[@]:1}"; do
    [[ "$v" != "$lane_phys" ]] || continue
    p=$(phys "$v")
    [[ "$p" != "$v" && "$p" != / ]] || continue
    if ((${#exacts_pp[@]} == 0)); then
      for r in "${exacts[@]}"; do exacts_pp+=("$r" "$(phys "$r")"); done
    fi
    for r in "${exacts_pp[@]}"; do inside "$r" "$p" && continue 2; done
    allowed_p+=("$p")
  done
fi
# The lane's own physical root ($WAAAGH_LANE_ROOT may spell it through /var or another link).
if [[ -n "$lane" ]]; then
  p=$(phys "$lane_phys")
  [[ "$p" == "$lane" || "$p" == "$lane_phys" || "$p" == / ]] || allowed_p+=("$p")
fi
# enter_worktree DIR: a resolved `cd` into another linked worktree of this repository makes that
# worktree writable too. A lane subagent starts in the orchestrator's working directory (rule 7),
# itself a linked worktree in the desktop app, and reaches its own worktree by cd: without this its
# every shell write there is "outside the lane". The main checkout is no linked worktree, and a
# forbidden root stays denied (check_write and check_delete test it first).
enter_worktree() {
  local d=$1 o t1 t2 top
  [[ -n "$lane" && -n "${g2:-}" ]] || return 0
  ! in_allowed "$d" || return 0
  # `mkdir -p WT/scratch; cd WT/scratch`: the directory may not exist yet, so ask its nearest parent.
  while [[ ! -d "$d" && "$d" == /*/* ]]; do d=${d%/*}; done
  o=$(git -C "$d" rev-parse --path-format=absolute --git-dir --git-common-dir --show-toplevel 2>/dev/null) || return 0
  { IFS= read -r t1; IFS= read -r t2; IFS= read -r top; } <<<"$o" || true
  [[ -n "$top" && "$t1" != "$t2" && "$t2" == "$g2" ]] || return 0
  allowed+=("$(norm "$top")")
  # git prints the physical path; the command goes on to spell the one it cd'd through.
  o=$(logical_top "$top" "$d")
  [[ "$o" == "$(norm "$top")" ]] || allowed+=("$o")
}
# A known lane gets lane-mode denials: a subagent's call (payload agent_id), $WAAAGH_LANE_ROOT, or
# a worktree with a live row in a lanes.tsv under the state root (lane-claim.sh add; live = any
# status but done, merged, closed or abandoned, as lane-claim.sh counts it). A row matches when its
# worktree holds this lane or sits inside it (either way errs toward deny); a relative row resolves
# against the repository's main checkout, where lane-claim.sh runs. Any other linked worktree is the
# owner's own session (the desktop app runs every session in one): there the same rules ask instead,
# so the owner approves or declines in the permission prompt.
# The lookup (lane_lookup) waits for its first use, is_known (#707): most commands refuse nothing and
# never need it. known_lane is yes, no, or empty until then. The deadline's fail-closed decision is a
# deny in a known lane (see the end of this file): $wd/root tells it the lane, so it can look up
# what the worker did not; $wd/lane (the lane root, for the decision log's line) marks a known lane
# and $wd/looked a finished lookup, written in that order.
known_lane=""
if [[ -z "$lane" ]]; then known_lane=no
elif [[ -n "$agent" || -n "${WAAAGH_LANE_ROOT:-}" ]]; then known_lane=yes; fi
if [[ -n "${wd:-}" ]]; then
  if [[ $known_lane == yes ]]; then printf '%s' "$lane" >"$wd/lane"; : >"$wd/looked"
  elif [[ -n "$lane" ]]; then printf '%s\n%s\n' "$lane" "${g2:-}" >"$wd/root"; fi
fi
# is_known: this session is a known lane; looks it up once, with exact matching and globbing on
# whatever the caller had set (nocasematch, set -f, IFS).
is_known() {
  if [[ -z "$known_lane" ]]; then
    local nc=no nf=no IFS=$' \t\n'
    ! shopt -q nocasematch || nc=yes
    [[ $- != *f* ]] || nf=yes
    shopt -u nocasematch; set +f
    known_lane=no
    if lane_lookup "$lane" "${g2:-}" "$state_root" "$home"; then known_lane=yes; fi
    [[ $nc == no ]] || shopt -s nocasematch
    [[ $nf == no ]] || set -f
    if [[ -n "${wd:-}" ]]; then
      [[ $known_lane == no ]] || printf '%s' "$lane" >"$wd/lane"
      : >"$wd/looked"
    fi
  fi
  [[ $known_lane == yes ]]
}

# Forbidden roots (#218), each also by its physical path (/tmp vs /private/tmp). A lane's own
# worktree nested below one (.claude/worktrees/<lane>) stays writable: own.
forbid=() own="" own_phys="" lane_forbidden=no
for v in "${forbid_raw[@]:-}"; do
  case "$v" in /* | "~" | \~/*) ;; *) continue ;; esac
  # A root the hook cannot spell out is skipped; a crash in expand (set -u) is not: it fails the
  # assignment, so set -e ends the check and the wrapper asks, rather than dropping the root.
  v=$(expand "$v" / || printf '\001')
  [[ "$v" != $'\001' ]] || continue
  [[ "$v" != / ]] || continue
  forbid+=("$v")
  if p=$(cd "$v" 2>/dev/null && pwd -P) && [[ "$p" != "$v" ]]; then forbid+=("$p"); fi
done
if ((${#forbid[@]})); then
  own=$lane
  for v in "${forbid[@]}"; do
    [[ "$lane" != "$v" && "$lane_phys" != "$v" ]] || lane_forbidden=yes
    [[ -z "$own" ]] || ! { inside "$v" "$own" || inside "$v" "$lane_phys"; } || own=""
  done
  # The lane's own physical root: only a path physically inside it is the lane's own (#380).
  [[ -z "$own" ]] || own_phys=$(phys "$lane_phys")
  # Unbound: the orchestrator's own call (no subagent, and its cwd is no lane or a forbidden root).
  if [[ -z "$agent" && ( -z "$lane" || $lane_forbidden == yes ) ]]; then forbid=(); fi
fi
# forbidden PATH: prints the bound forbidden root holding PATH's resolved target (real), or, when
# PATH is not spelled inside the caller's own lane, holding PATH as spelled. A target physically
# inside the own lane is never forbidden; a symlink in the lane into the checkout is no exemption,
# and one in the lane to anywhere else is judged by the lane rules, not here (#380).
forbidden() {
  local f p hit=""
  ((${#forbid[@]})) || return 1
  p=$(real "$1")
  # The own-lane exemptions compare exactly; the forbidden roots fold case (fold_on, #467).
  [[ -z "$own" ]] || ! inside "$p" "$own_phys" || return 1
  fold_on
  for f in "${forbid[@]}"; do
    if inside "$p" "$f"; then hit=$f; break; fi
  done
  if [[ -n "$hit" ]]; then
    # Named as PATH spells it when it can be, so the message matches the command.
    for f in "${forbid[@]}"; do
      if inside "$1" "$f"; then hit=$f; break; fi
    done
    fold_off; printf '%s\n' "$hit"; return 0
  fi
  fold_off
  [[ -z "$own" ]] || ! { inside "$1" "$own" || inside "$1" "$lane_phys" || inside "$1" "$own_phys"; } || return 1
  fold_on
  for f in "${forbid[@]}"; do
    if inside "$1" "$f"; then fold_off; printf '%s\n' "$f"; return 0; fi
  done
  fold_off
  return 1
}
forbid_why() { printf '%s' "$1 is in the orchestrator's checkout $2 ($state_root/lane-forbidden): never edit, check out, pull, commit or build there; work in your own worktree"; }

# deny ID MSG, ask ID MSG: record a decision. ID is the rule's stable id (#638; the table in
# lane-safety.md): it ends MSG in the reason as [ID] and goes to the decision log.
# more (dynamic scope): yes while a finding is one more on a line that may be refused for a rewrite
# anyway (#704): it does not turn that refusal into a question (own_ids: the ask_ids without it).
# unread (dynamic scope): the text a finding could not read, whose known values go to value_hint.
# may_note: where a command is judged when an earlier cd may have failed (analyze, #699), else empty.
may_note=""
denies="" asks="" line_bg=no deny_ids=() ask_ids=() own_ids=()
deny() { denies="${denies:+$denies; }$2$may_note [$1]"; deny_ids+=("$1"); }
ask() { asks="${asks:+$asks; }$2$may_note [$1]"; ask_ids+=("$1"); [[ "${more:-no}" == yes ]] || own_ids+=("$1"); [[ -z "${unread:-}" ]] || known_value "$unread"; }
# lane_deny ID MSG: a lane-mode rule; denied in a known lane, asked in the owner's own worktree session.
lane_deny() {
  if is_known; then deny "$1" "$2"
  else ask "$1" "$2 (this worktree is no registered lane: approve only if you are the owner)"; fi
}
# claude_memory PATH [HOME]: PATH is inside a Claude project's auto-memory dir
# (~/.claude/projects/<project>/memory, below HOME, default $HOME), which every session may write.
claude_memory() {
  local rest=${1#"${2:-$home}/.claude/projects/"}
  [[ "$rest" != "$1" && "$rest" == ?*/memory* && "${rest#*/}" =~ ^memory(/|$) ]]
}
# claude_memory_p PATH: claude_memory, PATH being physical ($HOME spelled either way).
claude_memory_p() { claude_memory "$1" || claude_memory "$1" "$(phys "$home")"; }
# claude_user_dir PATH [HOME]: PATH is ~/.claude/skills, commands or agents (below HOME, default
# $HOME) or anything under one: user-level skills, commands and agents (#453). Only the owner's
# session may write there (judge_write and real_ok check known_lane). Its other shell writes are
# judged by what is at the path (owner_place).
claude_user_dir() {
  local rest=${1#"${2:-$home}/.claude/"}
  [[ "$rest" != "$1" && "$rest" =~ ^(skills|commands|agents)(/|$) ]]
}
# claude_user_dir_p PATH: claude_user_dir, PATH being physical ($HOME spelled either way).
claude_user_dir_p() { claude_user_dir "$1" || claude_user_dir "$1" "$(phys "$home")"; }
# sibling_worktree PATH: prints the linked worktree (not the main checkout, not this session's own
# worktree) of this repository that holds PATH, spelled as PATH spells it when PATH reaches it
# through a symlink git resolved. Listed once, lazily, from git worktree list.
siblings_listed=no siblings=()
sibling_worktree() {
  local w p rest
  if [[ $siblings_listed == no ]]; then
    siblings_listed=yes
    while IFS= read -r w; do
      [[ -n "$w" ]] || continue
      w=$(norm "$w")
      [[ "$w" != "$lane" && "$w" != "$lane_phys" ]] || continue
      siblings+=("$w")
      if p=$(cd "$w" 2>/dev/null && pwd -P) && [[ "$p" != "$w" ]]; then siblings+=("$p"); fi
    done < <(git -C "$cwd" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | sed 1d)
  fi
  for w in "${siblings[@]:-}"; do
    if [[ -n "$w" ]] && inside "$1" "$w"; then printf '%s\n' "$w"; return 0; fi
  done
  # By the physical path only when PATH itself is no symlink: removing a link that sits outside every
  # worktree removes the link, not the sibling it points into (#380).
  [[ ! -L "$1" ]] || return 1
  p=$(phys "$1")
  [[ "$p" != "$1" ]] || return 1
  for w in "${siblings[@]:-}"; do
    if [[ -n "$w" ]] && inside "$p" "$w"; then
      rest=${p#"$w"}
      if [[ "$1" == *"$rest" ]]; then printf '%s\n' "${1%"$rest"}"; else printf '%s\n' "$w"; fi
      return 0
    fi
  done
  return 1
}
# owner_sibling PATH: in the owner's own session (no known lane), WAAAGH_OWNER_SIBLING_WORKTREES=allow
# lets writes and deletions below another linked worktree of the same repository through (the
# orchestrator driving its lanes' scratch dirs); default ask.
owner_sibling() {
  local w
  [[ "${WAAAGH_OWNER_SIBLING_WORKTREES:-ask}" == allow ]] && ! is_known || return 1
  w=$(sibling_worktree "$1") && [[ "$1" != "$w" ]]
}
# owner_place PATH: PATH, absolute and normalized, is a place the owner's own session may write from a
# shell without a question: not where configuration, secrets and this repository's checkouts are
# kept. A session in the main checkout was never asked about any write; the desktop app puts
# every session in a linked worktree, and there each line added to a worklog was asked about: 1,032
# of 1,548 asks in a week, too many to read. No decision here leaves the call to the permission mode the
# owner chose. False, so still asked, for:
#   - anything not below $HOME;
#   - a hidden entry of $HOME (~/.ssh, ~/.zshrc, ~/.config), but ~/.cache and the folders of ~/.claude
#     that Claude Code does not read as settings (owner_claude);
#   - ~/Library but Caches, Logs and the notes the app's side sessions share;
#   - every other protected root (trees: the SDK, $WAAAGH_PROTECTED_PATHS), in any case;
#   - a git directory (a hook or config there runs code), in any case;
#   - this repository's other checkouts: the main one, or another lane's worktree (own_repo);
#   - a folder that exists: what a copy into it, or a find below it, writes is not named. 57 of the
#     week's 1,049 write questions were one, too few to look for what each holds (#999 review);
#   - a file with a second name (a hard link), which can be a dotfile;
#   - anything under xargs, whose input can be the path, or `..` in it.
# A deletion is never judged here. HOME is matched exactly: another spelling is asked.
#   - a relative path when the command changes directory more than once, or in a loop or a function
#     (own_there): which of them it is written in is not sure.
owner_place() {
  local p=$1 h r rest="" seg
  [[ -n "${g2:-}" ]] || return 1
  for h in "$home" "$(phys "$home")"; do
    if [[ "$h" != / && "$p" == "$h"/?* ]]; then rest=${p#"$h"/}; break; fi
  done
  [[ -n "$rest" && "$p" != *"$xin"* && "$p" != *'{}'* && "$p" != *$'\021\022'* ]] || return 1
  [[ "${via_xargs:-no}" == no && ! -d "$p" ]] || return 1
  [[ ! -f "$p" || -z "$(find "$p" -maxdepth 0 -links +1 2>/dev/null)" ]] || return 1
  seg=/$rest/
  case "$seg" in */.[Gg][Ii][Tt]/*) return 1 ;; esac
  case "$rest" in
    .cache/?* | Library/Caches/?* | Library/Logs/?*) ;;
    "Library/Application Support/Claude/side-session-notes/"?*) ;;
    .claude/?*) owner_claude "${rest#.claude/}" "$p" || return 1 ;;
    .*) return 1 ;;
    [Ll][Ii][Bb][Rr][Aa][Rr][Yy] | [Ll][Ii][Bb][Rr][Aa][Rr][Yy]/*) return 1 ;;
  esac
  phys_roots
  fold_on
  for r in "${trees_p[@]}"; do
    case "$r" in "$home/Library" | "$h/Library") continue ;; esac
    if inside "$p" "$r"; then fold_off; return 1; fi
  done
  fold_off
  # The same folder in a spelling the folding does not know (Unicode case, composed letters).
  r=$p
  while [[ "$r" == "$h"/?* ]]; do
    for seg in "${trees_p[@]}"; do
      [[ ! "$r" -ef "$seg" ]] || case "$seg" in "$home/Library" | "$h/Library") ;; *) return 1 ;; esac
    done
    r=${r%/*}
  done
  ! own_repo "$p"
}
# own_there WORD: WORD, a path to write, is where the hook takes it to be: it is absolute, or the
# directory it is relative to is sure. A cd after && or ||, in a loop or in a function may not have
# run, or run again after WORD is written (`cd ~/.claude; [ -d t ] && cd t; echo x >settings.json`);
# the cd tracking follows one path through these. So a relative word counts with at most one cd in the
# whole command, and with one, no loop, function or trap in it. Counted in the text, once per call: a cd
# in a string counts too. A word spelled out from a variable (own_pwd, check_write) is relative when the
# command names the working directory (`"$PWD/x"`, `D=$PWD`, `D=$(pwd)`), and so is `~+/x`.
own_cds=""
own_there() {
  local w=$1 rest n=0
  [[ "${own_pwd:-no}" == yes || "$w" != /* && "$w" != \~ && "$w" != \~/* && "$w" != '$HOME'* && "$w" != '${HOME}'* ]] || return 0
  if [[ -z "$own_cds" ]]; then
    own_cds=sure rest=$whole_cmd
    while ((n < 2)) && [[ "$rest" =~ (^|[^A-Za-z0-9_./=-])(cd|chdir|pushd|popd)([^A-Za-z0-9_./=-](.*))?$ ]]; do
      n=$((n + 1)) rest=${BASH_REMATCH[4]}
    done
    if ((n > 0)) && [[ "$whole_cmd" =~ (^|[^A-Za-z0-9_./-])(for|while|until|repeat|function|foreach|trap)[[:space:]] || "$whole_cmd" == *'()'* ]]; then own_cds=no; fi
    ((n < 2)) || own_cds=no
  fi
  [[ $own_cds == sure ]]
}
# owner_claude REST PATH: REST, PATH below ~/.claude, is a file in a folder of the owner's own (a
# triage or campaign folder): not a file directly there, nor in a folder Claude Code reads or keeps
# its records and programs in. Its names are not all known, so a program is told by the file too:
# one that is executable, or has no extension (rm-guard/*/direct/rm, chrome/chrome-native-host).
owner_claude() {
  local top=${1%%/*} f=${1##*/}
  [[ "$1" == */?* && "$f" == ?*.?* && ! -x "$2" ]] || return 1
  # A letter outside ASCII can name one of these folders to the filesystem.
  [[ -z "$(LC_ALL=C tr -d '[:alnum:]._ -' <<<"$top")" ]] || return 1
  case "$(LC_ALL=C tr '[:upper:]' '[:lower:]' <<<"$top")" in
    .* | agent-memory* | agents | backups | cache | chrome | commands | debug | downloads | file-history | hooks | \
      ide | local | mods | output-styles | paste-cache | plans | plugins | projects | rm-guard | routines | \
      rules | scheduled-tasks | session-env | sessions | shell-snapshots | skills | state | statsig | tasks | \
      teams | telemetry | themes | todos | uploads | workflows) return 1 ;;
  esac
}
# own_repo PATH: PATH is inside a checkout of this session's repository, or inside any git directory:
# a directory above it (or itself) that is the common git dir or looks like one (a bare repository,
# whose hooks run code), whose .git is the common git dir or a gitfile naming a git dir of it (a
# linked worktree, a submodule), or that is a jj workspace of it. Every directory up is looked at, so
# a clone inside the checkout counts. No process.
own_repo() {
  local d=$1 l
  while [[ "$d" == /?* ]]; do
    [[ ! "$d" -ef "$g2" ]] || return 0
    [[ ! -f "$d/HEAD" || ! -d "$d/objects" || ! -d "$d/refs" ]] || return 0
    if [[ -d "$d/.git" ]]; then [[ ! "$d/.git" -ef "$g2" ]] || return 0
    elif [[ -f "$d/.git" ]]; then
      l=""; IFS= read -r l 2>/dev/null <"$d/.git" || true
      l=${l#gitdir: }
      [[ "$l" == /* ]] || l=$d/$l
      while [[ "$l" == /?* ]]; do [[ ! "$l" -ef "$g2" ]] || return 0; l=${l%/*}; done
    fi
    if [[ -d "$d/.jj" && -e "${g2%/*}/.jj/repo" ]]; then
      l=$d/.jj/repo
      if [[ -f "$l" ]]; then
        IFS= read -r l 2>/dev/null <"$d/.jj/repo" || true
        [[ "$l" == /* ]] || l=$d/.jj/$l
      fi
      [[ ! "$l" -ef "${g2%/*}/.jj/repo" ]] || return 0
    fi
    d=${d%/*}
  done
  return 1
}
# local_props TARGET BASE SRC...: the documented Android worktree setup step in the owner's session,
# `cp <checkout>/android/local.properties <worktree>/android/` (the file is gitignored and every
# new worktree needs it): every source is an android/local.properties and the target is the
# android dir (or android/local.properties) of a linked worktree of this repository.
local_props() {
  local target=$1 base=$2 src t w; shift 2
  [[ -n "$lane" && $# -gt 0 ]] && ! is_known || return 1
  ! lost_rel "$target" || return 1
  for src in "$@"; do
    [[ "$src" == android/local.properties || "$src" == */android/local.properties ]] || return 1
  done
  t=$(expand "$target" "$base") || return 1
  w=$(sibling_worktree "$t") || return 1
  [[ "$t" == "$w/android" || "$t" == "$w/android/local.properties" ]]
}
# Literal assignments (NAME=WORD, export NAME=WORD) the hook can expand, so `B=$PWD/scratch/x;
# rm -rf "$B"` is judged by its real path. Recorded in a straight-line top-level prefix (only `;`
# or newlines before it, no pipe, subshell, loop, conditional, repeat or failed cd; a ( or ) counts
# only where the shell reads it, not in quotes, a comment or a heredoc body), or, past it, when the
# assignment starts a list after a closed one, outside every compound command, subshell, brace
# group and function, its value is absolute (/..., ~, $HOME or a recorded $NAME) and nothing in the
# text can make data code (record_vars). Used only when NAME appears nowhere else in the command but
# as $NAME / ${NAME} (no read, for, second assignment, ${NAME:=}...), and nothing is sourced. Text
# the shell never runs as code is data, where NAME is no use: a comment, and a single-quoted string,
# a quoted heredoc body or a -X option word given to a plain command (SAFE in tokenize: not a shell,
# wrapper, builtin that takes names, or function), and only while every command word in the text is
# a plain command of a fixed allowlist or a path, with no arithmetic on an expansion (bare_count). A setter of NAME anywhere else, in
# code this shell runs or in a child shell's script, keeps NAME unknowable. A setter whose name word
# the hook cannot spell out (`declare "$n=/"`, `read "$n"`, `printf -v "$n"`, arithmetic on an
# expansion: the "blind" line of `tokenize ct`, bcheck) may set any variable, so it keeps every one
# unknowable (vars_blind, #637), and a deletion through ~, $HOME, $PWD or $TMPDIR asks too. The
# names the shell itself sets or reads specially (RANDOM, _, SECONDS, HOME...) are never recorded.
# vars_moved: " HOME PWD " and so on, the names of those three the command may set itself
# (analyze): subst_word does not spell them out, and a bare cd loses the cwd (#645).
var_names=() var_vals=() var_raw=() vars_dollar="" vars_text="" vars_mask="" vars_blind=no vars_moved=" " vars_plain=no vars_code=""
# bare_count NAME: occurrences of NAME in vars_text other than $NAME and ${NAME}. In a data span of
# vars_mask (`tokenize ct`: a comment, or a quoted string, quoted heredoc body or -X option word
# given to a SAFE command, when nothing in the text can make data code or a name) NAME counts only
# where arithmetic or an expansion could still set it: after { or ++/--, or before an assignment
# operator, ++/-- or [.
bare_count() {
  VM=$vars_mask LC_ALL=C awk -v n="$1" 'BEGIN { RS = "\001"; k = split(ENVIRON["VM"], r, "\n"); g = r[1]; nr = 0
      for (j = 2; j <= k; j++) if (split(r[j], p, " ") == 2) { lo[++nr] = p[1] + 1; hi[nr] = p[2] + 1 } }
    function data(i,   j) { if (g != "0") return 0; for (j = 1; j <= nr; j++) if (i >= lo[j] && i <= hi[j]) return 1; return 0 }
    { s = " " $0 " "; c = 0; L = length(n)
    for (i = 2; i <= length(s) - L; i++) if (substr(s, i, L) == n) {
      b = substr(s, i - 1, 1); a = substr(s, i + L, 1)
      if (b ~ /[A-Za-z0-9_]/ || a ~ /[A-Za-z0-9_]/ || b == "$") continue
      if (data(i)) {
        if (b == "{" || substr(s, i + L) ~ /^[ \t]*([-+*\/%&^|<>]?=|\+\+|--|\[)/ || substr(s, 1, i - 1) ~ /(\+\+|--)[ \t]*$/) c++
        continue
      }
      if (b == "{" && substr(s, i - 2, 1) == "$") { if (a == "=" || a == ":" || a == "-" || a == "+") c += 2; continue }
      c++
    }
    print c }' <<<"$vars_text"
}
# split_name TEXT NAME: TEXT may spell NAME so that only the shell's quote removal or decoding
# shows it (#645 review): its letters split by quotes, backslashes, a line continuation, $'' or $""
# or ${...} (`export P""WD=/`, `read P\WD`, `eval "P""WD=/"`), or, where TEXT holds an ANSI-C
# string, NAME in the tokenizer's decoded words other than as $NAME or ${NAME} (`export
# $'P\x57D'=/`). Every plain NAME is taken out first, so a match had a gap; false matches only refuse.
sn_text="" sn_words=""
split_name() {
  local x=${1//"$2"/} g='(["'"'"'\'$'\n'']|\$["'"'"']|\$\{[^}]*\})*' p="" k
  for ((k = 0; k < ${#2}; k++)); do p+=${2:k:1}; ((k + 1 == ${#2})) || p+=$g; done
  [[ "$x" =~ $p ]] && return 0
  [[ "$1" == *"\$'"* ]] || return 1
  if [[ "$1" != "$sn_text" ]]; then x=$(tokenize <<<"$1") || return 0; unmark "$x"; sn_text=$1 sn_words=$um; fi
  x=${sn_words//"\$$2"/} x=${x//"\${$2}"/}
  [[ "$x" =~ (^|[^A-Za-z0-9_])$2([^A-Za-z0-9_]|$) ]]
}
# glob_moved TEXT [NAMES]: sets gmv to those of HOME, PWD and TMPDIR a word of TEXT may spell through a brace
# expansion or a glob, which every shell runs before export, read and the like see the name
# (`export P{W,}D=~`, `export {P,}WD=/`, `read P?D`, `for P[W]D in /`; #645 review 2): the part of a
# word before its first =, or, when TEXT names a setter, the whole word. Quotes and backslashes are
# dropped first (a quoted brace counts too) and a word with a $ is left to vars_blind (#637); a
# range, an unclosed brace or a bracket the hook cannot read counts as all three: false matches
# only refuse. With NAMES, for those (vars_set), read more widely.
gmv=""
# re_match WORD RX: [[ =~ ]] as a command, so its status (2 for a bad regex) is a command's.
re_match() { [[ "$1" =~ $2 ]]; }
glob_moved() {
  local w re c o k b n m rc rng setter=no IFS=$' \t\n;|&()<>' brk='^[!^]?]?[^]]*]'
  gmv=""
  [[ "$1" == *[\{*?[]* ]] || return 0
  # Patterns in variables: bash 3.2 reads some written inline as literal text.
  local range='^(.*)\{[^{},]*\.\.[^{},]*\}(.*)$' names=${2:-HOME PWD TMPDIR}
  local rs='(^|[^A-Za-z0-9_-])(read|readarray|mapfile|printf|for|select|getopts|vared|export|declare|typeset|local|readonly|eval)([^A-Za-z0-9_-]|$)' rx
  if [[ -n "${2:-}" || "$1" =~ $rs ]]; then setter=yes; fi
  set -f
  for w in $1; do
    [[ "$w" == *[\{*?[]* ]] || continue
    if [[ "$w" == *=* ]]; then w=${w%%=*}; elif [[ $setter == no ]]; then continue; fi
    w=${w//\"/} w=${w//\'/} w=${w//\\/}
    rng=no
    if [[ -n "${2:-}" ]]; then
      [[ ! "$w" =~ $range ]] || rng=yes
      while [[ "$w" =~ $range ]]; do w="${BASH_REMATCH[1]}*${BASH_REMATCH[2]}"; done
      o=${w//[^\{]/} c=${w//[^\}]/}
      if ((${#o} > ${#c})); then w="${w%%\{*}*"; elif ((${#o} < ${#c})); then w="*${w##*\}}"; fi
    fi
    # A range that is the whole word (`export {W..Y}=/`) is only a * by now.
    [[ "$w" == *[\{*?[]* && "$w" != *'$'* && ( "$w" == *[A-Za-z]* || $rng == yes ) ]] || continue
    if [[ "$w" == *"{"* && "$w" == *..* ]]; then gmv=$names; break; fi
    re="" b=0 k=0
    while ((k < ${#w})); do
      c=${w:k:1} k=$((k + 1))
      case "$c" in
        [A-Za-z0-9_]) re+=$c ;;
        '*') re+='.*' ;;
        '?') re+='.' ;;
        '{') re+='(' b=$((b + 1)) ;;
        # An empty alternative is no valid ERE: Q{0} matches nothing as one.
        ',') if ((b > 0)); then [[ "$re" != *[\(\|] ]] || re+='Q{0}'; re+='|'; else re+=','; fi ;;
        '}') if ((b > 0)); then [[ "$re" != *[\(\|] ]] || re+='Q{0}'; re+=')' b=$((b - 1)); else re+='[}]'; fi ;;
        '[')
          if [[ "${w:k}" =~ $brk ]]; then
            m=${BASH_REMATCH[0]} k=$((k + ${#BASH_REMATCH[0]}))
            [[ "$m" != '!'* ]] || m="^${m#!}"
            re+="[$m"
          else re+='[[]'; fi
          ;;
        '^') re+='\^' ;;
        ']') re+='[]]' ;;
        *) re+="[$c]" ;;
      esac
    done
    if ((b != 0)); then gmv=$names; break; fi
    for n in $names; do
      rc=0 rx="^($re)\$"
      re_match "$n" "$rx" 2>/dev/null || rc=$?
      ((rc == 1)) || [[ " $gmv " == *" $n "* ]] || gmv+="${gmv:+ }$n"
    done
  done
  set +f
}
# code_text: vars_text with an x for each data span of vars_mask and each heredoc body that a SAFE
# command reads, whatever else the text holds: neither is a command of this shell. The whole text where
# it defines a function or an alias.
code_text() {
  VM=$vars_mask LC_ALL=C awk 'BEGIN { RS = "\001"; k = split(ENVIRON["VM"], r, "\n")
      for (j = 2; j <= k; j++) { n = split(r[j], p, " "); if (n == 3) hi[p[2] + 0] = p[3] + 0; else if (n == 2) hi[p[1] + 0] = p[2] + 0 } }
    { s = $0; o = ""; q = 1; L = length(s)
    for (i = 1; i <= L; i++) if (i in hi) { o = o substr(s, q, i - q) "x"; if (hi[i] > i) i = hi[i]; q = i + 1 }
    o = o substr(s, q)
    print o ~ /[A-Za-z0-9_.-][ \t]*[(][ \t]*[)]|(^|[^A-Za-z0-9_-])(function|functions|alias|aliases)([^A-Za-z0-9_-]|$)/ ? s : o }' <<<"$vars_text"
}
# vars_set NAME...: sets vset to those the text may set in a way the hook does not follow (#780). No
# value of one is known.
vset=" "
vars_set() {
  local n sp rs='(^|[^A-Za-z0-9_-])((read|readarray|mapfile|getopts|vared|export|declare|typeset|local|readonly|unset|integer|float|eval)([^A-Za-z0-9_-]|$)|(printf|print)[[:space:]]+-)'
  vset=" "
  [[ $vars_plain == no && $# != 0 && "$vars_text" =~ $rs ]] || return 0
  [[ -n "$vars_code" ]] || vars_code=$(code_text)
  [[ "$vars_code" =~ $rs ]] || return 0
  glob_moved "$vars_code" "$*"
  gmv=" $gmv"
  # split_name for every name at once (bash 3.2 takes seconds for 60), and the name after a -v.
  sp=$(LC_ALL=C awk -v names="$*" 'BEGIN { RS = "\001"; n = split(names, a, " "); g = "([\"\047\\\\\n]|[$][\"\047]|[$][{][^}]*[}])*" }
    { for (k = 1; k <= n; k++) {
        x = $0; gsub(a[k], "", x); p = substr(a[k], 1, 1); for (j = 2; j <= length(a[k]); j++) p = p g substr(a[k], j, 1)
        if (x ~ p || $0 ~ ("-[A-Za-z]*v[\"\047\\\\]*" a[k] "([^A-Za-z0-9_]|$)")) printf " %s", a[k]
    } }' <<<"$vars_code")
  for n in "$@"; do
    if [[ "$gmv$sp " == *" $n "* ]] || { [[ "$vars_code" == *"\$'"* ]] && split_name "$vars_code" "$n"; }; then vset+="$n "; fi
  done
}
# subst_var WORD: WORD with a leading $NAME or ${NAME} replaced by its recorded literal value. An
# unbraced $NAME may be followed by /, . or - (`$F.new`), which neither bash nor zsh reads as part of
# the expansion (zsh does read :h, [1] and the like).
subst_var() {
  local w=$1 name rest k
  # Only the top-level shell holds them: bash -c and eval bodies run where they may be unset.
  [[ "${depth:-0}" == 0 && $vars_blind == no ]] || return 1
  if [[ "$w" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)\}(.*)$ || "$w" =~ ^\$([A-Za-z_][A-Za-z0-9_]*)([/.-].*)?$ ]]; then
    name=${BASH_REMATCH[1]} rest=${BASH_REMATCH[2]}
  else return 1; fi
  for ((k = ${#var_names[@]} - 1; k >= 0; k--)); do
    [[ "${var_names[k]}" == "$name" ]] || continue
    [[ "$(bare_count "$name")" == 1 ]] || return 1
    printf '%s\n' "${var_vals[k]}$rest"; return 0
  done
  return 1
}
# cmd_lit WORD: WORD is $NAME or ${NAME} and NAME holds a recorded literal (subst_var's terms) of
# plain characters only (no quote, glob, $, backquote or backslash): prints it as written (#609).
# Not when the line names IFS, or IFS is not the default: bash splits $X on IFS, so `X=rmx-rf;
# IFS=x; $X ~` runs rm -rf ~ (#609 review). bash and zsh reset an IFS inherited from the
# environment, so the hook's own (the default) is what the command's shell starts with.
cmd_lit() {
  local name k
  [[ "${depth:-0}" == 0 && $vars_blind == no && "$vars_text" != *IFS* && "$IFS" == $' \t\n' ]] || return 1
  if [[ "$1" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)\}$ || "$1" =~ ^\$([A-Za-z_][A-Za-z0-9_]*)$ ]]; then name=${BASH_REMATCH[1]}; else return 1; fi
  for ((k = ${#var_names[@]} - 1; k >= 0; k--)); do
    [[ "${var_names[k]}" == "$name" ]] || continue
    [[ "$(bare_count "$name")" == 1 && "${var_raw[k]}" =~ ^[A-Za-z0-9_./~@%+=:,\ -]*$ ]] || return 1
    printf '%s\n' "${var_raw[k]}"; return 0
  done
  return 1
}

tilde="~"
# moved_word WORD: WORD starts with ~, $HOME, $PWD or $TMPDIR (braced or not) and the command sets
# that name itself (vars_moved); sets mvn to the name (#645).
mvn=""
moved_word() {
  mvn=""
  [[ "$vars_moved" != " " ]] || return 1
  case "$1" in "~" | \~/*) [[ "$vars_moved" != *" HOME "* ]] || mvn=HOME ;; esac
  unmark "$1"
  if [[ -z "$mvn" && "$um" =~ ^\$\{?(HOME|PWD|TMPDIR)([}/]|$) && "$vars_moved" == *" ${BASH_REMATCH[1]} "* ]]; then mvn=${BASH_REMATCH[1]}; fi
  [[ -n "$mvn" ]]
}
# tied_moved WORD: WORD starts with $NAME or ${NAME}, NAME one of zsh's tied pairs (re_special),
# and the command names its twin anywhere, or NAME other than as $NAME/${NAME} more than once or
# split (split_name): zsh may have rewritten NAME through its twin (#645 review 2). Sets tdn to NAME.
tdn=""
tied_moved() {
  local t
  unmark "$1"
  [[ "$um" =~ ^\$\{?(CDPATH|FIGNORE|FPATH|MAILPATH|MANPATH|MODULE_PATH|PATH|PSVAR|cdpath|fignore|fpath|mailpath|manpath|module_path|path|psvar)([^A-Za-z0-9_]|$) ]] || return 1
  tdn=${BASH_REMATCH[1]}
  # Not ${tdn~~}: bash 3.2 (macOS /bin/bash) stops on it, and the command goes unjudged.
  t=$(tr '[:upper:][:lower:]' '[:lower:][:upper:]' <<<"$tdn")
  [[ "$vars_text" == *"$t"* ]] || split_name "$vars_text" "$t" || split_name "$vars_text" "$tdn" || (($(bare_count "$tdn") > 1))
}
var_why="path built from a variable; expand and echo the literal path first"
blind_why="a setter in the command names a variable the hook cannot read (declare \"\$n=...\", read \"\$n\", printf -v \"\$n\", arithmetic on an expansion), so no variable's value is known"
# note_loop WORD...: a command's words (analyze). read_vars: the names read, mapfile or a for loop fills
# from what the hook cannot see (a pipe, a file, $(...)), as xargs reads its input. may_n, may_v: the
# values a name may hold where subst_var does not know it for certain: a for loop's literal words, and
# (may_set) an assignment after && or in a compound command, or one of export, declare and the like.
# may_part: the names with a value left out of may_n, so what is there is not all they may hold.
read_vars=" " may_n=() may_v=() may_part=" "
note_loop() {
  local w nm
  while (($#)); do
    case "$1" in
      if | then | elif | else | while | until | do | '!' | '{' | command | builtin) shift ;;
      *) [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]] || break; shift ;;
    esac
  done
  case "${1:-}" in
    read | mapfile | readarray)
      shift; nm=0
      for w in "$@"; do
        [[ "$w" != "$OP"* ]] || break
        w=${w%%'?'*}
        [[ ! "$w" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { read_vars+="$w "; nm=1; }
      done
      ((nm)) || read_vars+="REPLY MAPFILE reply " ;;
    for | select)
      nm=${2:-}
      [[ "${3:-}" == in && "$nm" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
      shift 3
      # `for i in $(seq 1 9)` makes numbers only, when every loop over the name does.
      w=$vars_text
      while [[ "$w" =~ (^|[^A-Za-z0-9_])for[[:space:]]+${nm}[[:space:]]+in[[:space:]]+[\$]\(seq[[:space:]][0-9[:space:]]*\)[[:space:]]*[\;$'\n'] ]]; do w=${w/"${BASH_REMATCH[0]}"/ }; done
      [[ "$w" =~ (^|[^A-Za-z0-9_])for[[:space:]]+${nm}[[:space:]] ]] || return 0
      for w in "$@"; do
        if [[ "$w" == *'$('* || "$w" == *'`'* ]] || from_read "$w"; then read_vars+="$nm "; else may_set "$nm=$w"; fi
      done ;;
    export | declare | typeset | local | readonly) shift; may_set "$@" ;;
  esac
}
# may_set WORD...: each NAME=VALUE among WORDs whose value the hook can spell out goes to may_n, may_v;
# the NAME of one it cannot goes to may_part.
may_set() {
  local w
  for w in "$@"; do
    # HOME, PWD and TMPDIR: vars_moved.
    [[ "$w" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.+)$ && ! "${BASH_REMATCH[1]}" =~ ^(HOME|PWD|TMPDIR)$ ]] || continue
    [[ "$w" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.+)$ ]]
    may_n+=("${BASH_REMATCH[1]}") may_v+=("${BASH_REMATCH[2]}")
    ! subst_word "${BASH_REMATCH[2]}" "$cur" || may_v[${#may_v[@]}-1]=$sw
    [[ "${may_v[${#may_v[@]}-1]}" != *['$`']* ]] || { may_part+="${may_n[${#may_n[@]}-1]} "; unset "may_n[${#may_n[@]}-1]" "may_v[${#may_v[@]}-1]"; }
  done
}
# loop_only: a loop's body starts (its `do`) whose name lo_nm holds only the loop's words, the entries
# of may_n from lo_n on: the values it had before are set aside (lo_kn, lo_kv, lo_rd) until loop_end.
# They come back then: a loop in a pipeline or after a false && leaves the name as it was.
loop_only() {
  local k n=() v=()
  lo_kn=() lo_kv=() lo_rd=no
  for ((k = 0; k < ${#may_n[@]}; k++)); do
    if ((k < lo_n)) && [[ "${may_n[k]}" == "$lo_nm" ]]; then lo_kn+=("$lo_nm") lo_kv+=("${may_v[k]}")
    else n+=("${may_n[k]}") v+=("${may_v[k]}"); fi
  done
  may_n=(${n[@]+"${n[@]}"}) may_v=(${v[@]+"${v[@]}"})
  while [[ "$read_vars" == *" $lo_nm "* ]]; do read_vars=${read_vars/" $lo_nm "/ } lo_rd=yes; done
  lo_on=yes
}
loop_end() {
  [[ $lo_on == yes ]] || return 0
  may_n+=(${lo_kn[@]+"${lo_kn[@]}"}) may_v+=(${lo_kv[@]+"${lo_kv[@]}"})
  [[ $lo_rd == no ]] || read_vars+="$lo_nm "
  lo_on=no
}
# from_read WORD: WORD holds a name of read_vars.
from_read() {
  local v
  [[ "$read_vars" != " " && "$1" == *'$'* ]] || return 1
  unmark "$1"
  for v in $read_vars; do [[ ! "$um" =~ \$\{?[#!]?$v([^A-Za-z0-9_]|$) ]] || return 0; done
  return 1
}
# known_value TEXT: adds to value_hint what to write for each $NAME or ${NAME} in TEXT, text the hook
# refused as unread though the command itself sets NAME to one or a few literals (#704). Advice only:
# the rewritten command is judged afresh. So NAME need not be known for certain (after &&, in a loop
# or a nested script), but nothing for one set in another place too, filled by read or $(...),
# with a value the hook cannot spell out (may_part: the ones named would pass for all of them), or
# with one of other than plain characters. A value that is no absolute path is named only where
# NAME is the whole of TEXT (a program's name, a script): elsewhere it may be any text, a token too.
# Never for a path to delete (unread_path, dynamic scope): unquoted, `my dir` would be two.
value_hint=""
known_value() {
  local text k n v vals count re seen=" "
  unmark "$1"; text=$um
  local names=(${var_names[@]+"${var_names[@]}"} ${may_n[@]+"${may_n[@]}"})
  local values=(${var_vals[@]+"${var_vals[@]}"} ${may_v[@]+"${may_v[@]}"})
  for n in ${names[@]+"${names[@]}"}; do
    [[ "$seen" != *" $n "* && "$may_part" != *" $n "* ]] || continue
    seen+="$n "
    re="\\\$($n([^A-Za-z0-9_]|\$)|[{]${n}[}])"
    [[ "$text" =~ $re ]] && ! from_read "\$$n" && [[ "$(bare_count "$n")" == 1 ]] || continue
    vals="" count=0
    for ((k = 0; k < ${#names[@]}; k++)); do
      [[ "${names[k]}" == "$n" ]] || continue
      v=${values[k]}
      # Once each: a command judged in two directories (#699) sets it twice.
      [[ " or $vals or " != *" or \`$v\` or "* ]] || continue
      count=$((count + 1))
      if [[ "$v" == /* ]]; then [[ "$v" =~ ^[A-Za-z0-9_./@%+=:,-]+$ ]] || count=99
      else [[ "${unread_path:-no}" == no && "$v" =~ ^[A-Za-z0-9_./@%+=:,\ -]+$ && ( "$text" == "\$$n" || "$text" == "\${$n}" ) ]] || count=99; fi
      ((count <= 4)) || break
      vals+="${vals:+ or }\`$v\`"
    done
    ((count <= 4)) || continue
    v="write $vals instead of \`\$$n\`"
    [[ "; $value_hint; " == *"; $v; "* ]] || value_hint+="${value_hint:+; }$v"
  done
}
# may_words WORD: sets maw to WORD ($NAME or ${NAME}, then a path) with each value NAME may hold (may_n).
# `**/` is read as `*/`: a loop over `**/*.c` is no reason to refuse. Its callers judge each with
# loop_v=yes and a glob_left of its own: a loop writes file by file, so it isn't refused for the number
# of files; the directory and the matches listed are judged.
maw=()
may_words() {
  local k nm rest
  maw=()
  ((${#may_n[@]})) || return 0
  unmark "$1"
  [[ "$um" =~ ^\$(\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))([/.-].*)?$ ]] || return 0
  nm=${BASH_REMATCH[2]}${BASH_REMATCH[3]} rest=${BASH_REMATCH[4]}
  for ((k = 0; k < ${#may_n[@]}; k++)); do
    [[ "${may_n[k]}" == "$nm" ]] && ! lost_rel "${may_v[k]}" || continue
    maw+=("${may_v[k]//'**/'/*/}$rest")
  done
}
# check_delete WORD BASE WHAT [REC]: a deletion target; REC (default yes) is recursive (rm -r, find
# -delete), no a single entry (rm without -r, unlink, #384). A brace expansion is judged word by
# word, a zsh glob refused (pre_words). The literal word is judged first; when it passes, a glob
# before a later `/` is expanded within bounds and every match judged too (#384).
check_delete() {
  local w=$1 base=$2 what=$3 rec=${4:-yes} s ww m mk rc=0 tied=no
  line_dw=yes
  if lost_rel "$w"; then deny ls-cwd-lost "$what $w: $(lost_why)"; return 0; fi
  pre_words "$w" "$base" "$what $w" || rc=$?
  if ((rc == 2)); then return 0; fi
  if ((rc == 0)); then
    local bl=("${bw[@]}")
    mk="${#denies}.${#asks}"
    for m in "${bl[@]}"; do
      if over_time; then glob_refuse ls-out-of-time "$what $w" "brace words left unjudged: the hook ran out of time; name the paths"; break; fi
      [[ -z "$m" ]] || check_delete "$m" "$base" "$what" "$rec"
      [[ ${loop_v:-no} == no || "${#denies}.${#asks}" == "$mk" ]] || break
    done
    return 0
  fi
  # HOME, PWD or TMPDIR set by the command itself (vars_moved, #645): refused, and still judged as
  # the hook spells it, so a protected path still denies.
  if moved_word "$w"; then
    glob_refuse ls-vars-moved "$what $w" "the command sets $mvn itself, so the hook cannot tell where it leads; spell the path out"
    local vars_moved=" "
  fi
  # A zsh tied scalar or array whose twin the command names too (tied_moved): refused, and a
  # recorded literal still judged, so a protected path still denies.
  if tied_moved "$w"; then
    tied=yes
    glob_refuse ls-rm-var "$what $w" "$var_why (zsh ties $tdn to a twin the command also names)"
  fi
  if subst_word "$w" "$base"; then ww=$sw
    # A setter the hook cannot read may have moved HOME, PWD or TMPDIR (#637): still judged as spelled
    # out above, so a protected path still denies, and asked.
    unmark "$w"
    if [[ $vars_blind == yes && $rec == yes && -n "$lane" && ( "$w" == "$tilde" || "$w" == "$tilde"/* || "$um" =~ ^\$\{?(HOME|PWD|TMPDIR)([}/]|$) ) ]]; then
      lane_deny ls-vars-blind "$what $w: HOME, PWD or TMPDIR may have moved: $blind_why; spell the path out"
    fi
  elif s=$(subst_var "$w"); then ww=$s
  else
    # A single entry built from a variable is judged like a write (check_write), which cannot see it.
    local why=$var_why
    [[ $vars_blind == no ]] || why="$var_why ($blind_why)"
    # Refused already: no second finding, which could turn a refusal for a rewrite into a question (#704).
    if [[ $rec == yes && -n "$lane" ]]; then [[ $tied == yes ]] || unread=$w unread_path=yes lane_deny ls-rm-var "$what $w: $why"; return 0; fi
    if from_read "$w"; then
      glob_refuse ls-read-delete "$what $w" "it deletes the paths a loop reads from its input, which the hook cannot see; list them and delete literal paths"; return 0
    fi
    may_words "$w"
    local loop_v=yes glob_left
    for m in ${maw[@]+"${maw[@]}"}; do glob_left=$glob_max; more=yes check_delete "$m" "$base" "$what $w, which may be" "$rec"; done
    return 0
  fi
  mk="${#denies}.${#asks}"
  judge_delete "$ww" "$base" "$what $w" "$rec"
  [[ "${#denies}.${#asks}" == "$mk" ]] || return 0
  if deep_glob "$ww" && glob_expand "$ww" "$base" "$what $w"; then
    for m in ${gw[@]+"${gw[@]}"}; do
      if over_time; then glob_refuse ls-out-of-time "$what $w" "glob matches left unjudged: the hook ran out of time; name the paths"; break; fi
      judge_delete "$m" "$base" "$what $w (glob match $m)" "$rec"
    done
  fi
  # The shell passes a glob that matches nothing as written (nullglob and failglob off), and a quoted
  # one always (the hook cannot tell `"[h]x"` from `[h]x`): judged as that literal path too, through
  # its symlinks as any literal is (#542).
  [[ "${#denies}.${#asks}" == "$mk" ]] || return 0
  if globbed "$ww"; then judge_delete "$ww" "$base" "$what $w (as the literal path)" "$rec" lit; fi
}
# quiet_ok WORD: an rm target whose `2>/dev/null` hides only "No such file" (#569): a literal absolute
# path (no variable, brace, or glob above its last component) that lies, by the physical path rm
# acts on (`..` and symlinks resolved as judge_delete resolves them), strictly below /tmp,
# /private/tmp, /var/folders, $TMPDIR, the state root or a $WAAAGH_QUIET_RM_OK entry (for a path in
# $HOME, a root at or above $HOME never counts), or a level or more below a lane worktree root (the lane, or
# ~/worktrees.noindex/<repo>/<lane>, ~/worktrees/<repo>/<lane>). A glob in the last component is
# judged by the directory it lists. The deletion checks run apart from this, and a deny still wins.
quiet_ok() {
  local w t d r r2 h hp rest th=no roots=() ok=()
  unmark "$1"; w=$um
  # A leading ~/ is as literal as an absolute path: the shell expands it to $HOME, nothing else (#569).
  # shellcheck disable=SC2088 # the word's own text, compared, not a path to expand
  [[ "$w" != '~/'* ]] || w=$home/${w#'~/'}
  [[ "$w" == /* && "$w" != *[\$\`{}]* && "${w%/*}" != *[*?[]* ]] || return 1
  t=$(resolve "$w")
  if [[ "${w##*/}" == *[*?[]* ]]; then d=${t%/*}; t=$(real "${d:-/}")
  elif [[ "$w" == */ || "$w" == */. || "$w" == */.. ]]; then t=$(real "$t")
  elif [[ "$t" != / ]]; then d=${t%/*}; t=$(norm "$(phys "${d:-/}")/${t##*/}"); fi
  [[ "$t" != / ]] || return 1
  hp=$(phys "$home")
  if inside "$t" "$home" || inside "$t" "$hp"; then th=yes; fi
  IFS=: read -r -a ok <<<"${WAAAGH_QUIET_RM_OK:-}"
  # /var/folders holds every user's caches: only a user's temp dir there, X/Y/T (#768).
  for r in /var/folders /private/var/folders; do
    if [[ $th == no && "$t" =~ ^"$r"/[^/]+/[^/]+/T/. ]]; then return 0; fi
  done
  roots=(/tmp /private/tmp "${TMPDIR:-}" "$state_root" "$lane" "$lane_phys" ${ok[@]+"${ok[@]}"})
  for r in "${roots[@]}"; do
    [[ "$r" == /* ]] || continue
    for r2 in "$(norm "$r")" "$(phys "$(norm "$r")")"; do
      if [[ $th == yes ]] && { inside "$home" "$r2" || inside "$hp" "$r2"; }; then continue; fi
      if [[ "$r2" != / && "$t" == "$r2"/?* ]]; then return 0; fi
    done
  done
  for h in "$home" "$hp"; do
    for r in worktrees.noindex worktrees; do
      rest=${t#"$h/$r/"}
      # A registered lane's worktree, never its .git (#768).
      if [[ "$rest" != "$t" && "$rest" == ?*/?*/?* ]]; then
        w=${rest#*/*/} rest=${rest%"/$w"}
        if [[ "$w" != .git && "$w" != .git/* ]] && lane_lookup "$h/$r/$rest" "" "$state_root" "$home"; then return 0; fi
      fi
    done
  done
  return 1
}
# take_source WORD BASE WHAT: a source a command takes away (mv #465, rsync --remove-source-files
# #467), judged as a deletion: like rm -r for a directory, like rm for anything else: a file, a
# symlink (mv moves the link) or a path that does not exist yet (it can hold only what the same
# command creates); a glob, brace, variable or trailing-slash word cannot be told, so it is rm -r.
take_source() {
  local rec=yes p
  if subst_word "$1" "$2"; then
    p=$sw
    case "$p" in
      *[\*?\[\{\}\$\`]* | */) ;;
      *)
        [[ "$p" == /* ]] || p="$2/$p"
        if [[ -L "$p" || ! -d "$p" ]]; then rec=no; fi ;;
    esac
  fi
  check_delete "$1" "$2" "$3" "$rec"
}
# judge_delete WORD BASE LABEL REC [lit]: WORD (no variables left) judged as one deletion target;
# with lit, a glob character in it is a plain one (#542).
judge_delete() {
  local w=$1 base=$2 what=$3 rec=$4 t glob=no prefix="" r
  t=$(expand "$w" "$base") || return 0
  # A path read from xargs's input (xargs_sh, #580).
  if [[ "$t" == "$xin"* ]]; then more=${xmore:-no} glob_refuse ls-xargs-delete "$what" "it deletes the paths read from xargs's input, which the hook cannot see; list them and delete literal paths"; return 0; fi
  # A glob is judged by the directory it lists (t) and the literal start of the globbed name
  # (prefix): "dir/*" empties dir, "dir/x*" reaches only the entries starting with x.
  case "${5:-}:$t" in
    lit:*) glob=no ;;
    *[*?[]*) glob=yes; t=${t%%[*?[]*}; prefix=${t##*/}; t=${t%/*}; t=${t:-/} ;;
  esac
  # rt: the entry the deletion acts on, physically (#380): T's directory resolved and T's own name
  # kept (rm -r removes a link, not its target), or all of T followed when it is a glob's directory
  # or the word ends in / (rm -r link/ walks into the target), or is . or .. (find . -delete after a
  # cd through a link deletes in its target: the shell's cwd is physical, #566).
  local rt d
  if [[ $glob == yes || "$w" == */ || "$w" == */. || "$w" == . || "$w" == .. || "$w" == */.. ]]; then rt=$(real "$t")
  elif [[ "$t" == / ]]; then rt=/
  else d=${t%/*}; rt=$(norm "$(phys "${d:-/}")/${t##*/}"); fi
  # A single entry (REC no) takes nothing below it: only a protected root itself is denied here, and
  # a file below one is judged like a write (#384).
  local pg=$glob
  [[ $rec == yes ]] || pg=self
  if [[ $rec == yes || $glob == no ]]; then
    if r=$(protected "$t" "$pg" "$prefix"); then deny ls-protected "$what: protected path $r"; return 0; fi
    # A root reached through a symlink ($HOME behind a link) counts by its physical path too, though the
    # deletion is spelled physically (#768).
    [[ -n "$home_p" ]] || home_p=$(phys "$home")
    [[ "$rt" == "$t" && "$home_p" == "$home" ]] || phys_roots
    if [[ "$rt" != "$t" || "$home_p" != "$home" ]] && r=$(protected "$rt" "$pg" "$prefix" phys); then
      deny ls-protected "$what: protected path $r (through a symlink: $rt)"; return 0
    fi
  fi
  if r=$(forbidden "$t"); then deny ls-forbidden "$what: $(forbid_why "$t" "$r")"; return 0; fi
  if [[ "$rt" != "$t" ]] && r=$(forbidden "$rt"); then deny ls-forbidden "$what: $(forbid_why "$rt" "$r")"; return 0; fi
  if [[ $rec == yes ]]; then
    for r in "${forbid[@]:-}"; do
      fold_on
      if [[ -n "$r" ]] && reaches "$t" "$r" "$glob" "$prefix"; then fold_off; deny ls-forbidden "$what: $(forbid_why "$t" "$r")"; return 0; fi
      fold_off
    done
  fi
  [[ -n "$lane" ]] || return 0
  if [[ $rec == yes && $glob == no && "$t" == "$lane" ]]; then lane_deny ls-rm-lane-root "$what: that is the lane worktree itself; use git worktree remove"; return 0; fi
  # A single entry is in bounds at or below an allowed root, as a write is (and in Claude memory).
  local g=$glob
  [[ $rec == yes ]] || g=yes
  if { del_ok "$t" "$g" || { [[ $rec == no ]] && claude_memory "$t"; }; } &&
    { [[ "$rt" == "$t" ]] || del_ok "$rt" "$g" || { [[ $rec == no ]] && claude_memory_p "$rt"; }; }; then return 0; fi
  if [[ "$rt" != "$t" ]] && { del_ok "$t" "$g" || { [[ $rec == no ]] && claude_memory "$t"; }; }; then
    lane_deny ls-delete-outside "$what: outside the lane worktree $lane and temp dirs (through a symlink: $rt)"
  else lane_deny ls-delete-outside "$what: outside the lane worktree $lane and temp dirs"; fi
}
# protected T GLOB PREFIX [phys]: prints the protected root a deletion of T (GLOB, PREFIX: as in
# check_delete; GLOB self: a single entry, which takes only a root it is itself) would take; with
# phys, T is a physical path and each root counts by its physical
# path as well. The comparisons fold case when fold is on (#467).
# phys_roots: fills exacts_p and trees_p (each root and its physical path) once, in this shell.
home_p="" phys_roots=no exacts_p=() trees_p=()
phys_roots() {
  local r
  [[ $phys_roots == no ]] || return 0
  phys_roots=yes
  for r in "${exacts[@]}"; do exacts_p+=("$r"); r=$(phys "$r"); exacts_p+=("$r"); done
  for r in "${trees[@]}"; do normal "$r" || r=$(norm "$r"); trees_p+=("$r"); r=$(phys "$r"); trees_p+=("$r"); done
}
protected() {
  local t=$1 glob=$2 prefix=$3 r n ex tr
  # Run in a command substitution only, so the folding (#467) ends with it.
  fold_on
  if [[ "${4:-}" == phys ]]; then ex=("${exacts_p[@]}") tr=("${trees_p[@]}")
  else ex=("${exacts[@]}") tr=("${trees[@]}"); fi
  if [[ $glob == self ]]; then
    for r in "${ex[@]}" "${tr[@]}"; do
      n=$r; normal "$n" || n=$(norm "$n")
      [[ "$n" != "$t" ]] || { printf '%s\n' "$r"; return 0; }
    done
    return 1
  fi
  for r in "${ex[@]}"; do
    if [[ "$r" == "$t" ]]; then
      [[ $glob == yes && -n "$prefix" ]] || { printf '%s\n' "$r"; return 0; }
    elif reaches "$t" "$r" "$glob" "$prefix"; then printf '%s\n' "$r"; return 0; fi
  done
  for r in "${tr[@]}"; do
    normal "$r" || r=$(norm "$r")
    if inside "$t" "$r" || reaches "$t" "$r" "$glob" "$prefix"; then printf '%s\n' "$r"; return 0; fi
  done
  return 1
}
# del_ok PATH GLOB: in a lane, deleting PATH stays in bounds: strictly below an allowed root or its
# physical path (allowed_p) (with GLOB, at or below one), or below a sibling worktree the owner's
# session opened.
del_ok() {
  local a
  ! owner_sibling "$1" || return 0
  for a in "${allowed[@]}" ${allowed_p[@]+"${allowed_p[@]}"}; do
    if [[ $2 == yes ]]; then ! inside "$1" "$a" || return 0
    else [[ "$1" != "$a"/* ]] || return 0; fi
  done
  return 1
}
# check_write WORD BASE WHAT: a file a shell command writes (lane mode only). A brace expansion is
# judged word by word, a zsh glob refused (pre_words); the literal word is judged first and, when it
# passes, a glob anywhere in it is expanded within bounds and every match judged as well (#384).
own_seen=""
# by_pwd WORD: WORD is spelled out from a variable that may hold the working directory (own_there).
by_pwd() { [[ "$1" == *'$'* && "$1" != '$HOME'* && "$1" != '${HOME}'* && "$whole_cmd" == *[Pp][Ww][Dd]* ]]; }
check_write() {
  [[ "$1" == /dev/* || -z "$1" ]] || line_dw=yes
  case "$1" in .git | */.git | .git/config | */.git/config | .git/config.worktree | */.git/config.worktree | */commondir) git_made="earlier write of $1" ;; esac
  [[ -n "$lane" || ${#forbid[@]} -gt 0 ]] || return 0
  local w=$1 base=$2 what=$3 m mk rc=0 own_pwd=${own_pwd:-no}
  ! by_pwd "$w" || own_pwd=yes
  case "$w" in /dev/null | /dev/stdout | /dev/stderr | /dev/tty | /dev/fd/* | "") return 0 ;; esac
  if lost_rel "$w"; then deny ls-cwd-lost "$what $w: $(lost_why)"; return 0; fi
  pre_words "$w" "$base" "$what $w" || rc=$?
  if ((rc == 2)); then return 0; fi
  if ((rc == 0)); then
    local bl=("${bw[@]}")
    mk="${#denies}.${#asks}"
    for m in "${bl[@]}"; do
      if over_time; then glob_refuse ls-out-of-time "$what $w" "brace words left unjudged: the hook ran out of time; name the paths"; break; fi
      check_write "$m" "$base" "$what"
      [[ ${loop_v:-no} == no || "${#denies}.${#asks}" == "$mk" ]] || break
    done
    return 0
  fi
  # A variable the hook cannot spell out is no path it can judge; one a literal assignment set is
  # judged by its value, as check_delete judges it (`X=../x; echo y > "$X"`, #490).
  local ww s
  if subst_word "$w" "$base"; then ww=$sw
  elif s=$(subst_var "$w"); then ww=$s
  else
    # A value it may hold (may_words): judged by each.
    may_words "$w"
    local loop_v=yes glob_left
    for m in ${maw[@]+"${maw[@]}"}; do glob_left=$glob_max; more=yes check_write "$m" "$base" "$what $w, which may be"; done
    # Given more than one literal value: judged by each.
    # `"${F}"`: quoted braces are marked; in a lane that form stays unjudged, as it was.
    um=$w; is_known || unmark "$w"
    [[ "${depth:-0}" == 0 && "$um" =~ ^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?([/.-].*)?$ ]] || return 0
    local name=${BASH_REMATCH[1]} rest=${BASH_REMATCH[2]} k
    local vals=()
    for ((k = 0; k < ${#var_names[@]}; k++)); do [[ "${var_names[k]}" != "$name" ]] || vals+=("${var_vals[k]}"); done
    ((${#vals[@]} < 2)) || for k in "${vals[@]}"; do judge_write "$k$rest" "$base" "$what $w"; done
    # In the owner's session every value the text gives it, also one a condition may skip: up to the
    # first quote or blank, and with its quoted parts whole (a quote may also end a sh -c script). One
    # that names a variable is judged by that one's value (`F=$B/x`), one step deep. Each once. One
    # with a command's output in it cannot be read (`T="$(mktemp -d)"`), nor its first part alone.
    if [[ -n "$lane" && "${own_deep:-no}" == no ]] && ! is_known; then
      local own_deep=yes plain="[^][:space:];&|()\"'\`]"
      mk="${#denies}.${#asks}"
      while IFS= read -r k; do
        k=${k#*=}; k=${k//[\"\'\\]/}
        case "$k" in *'$' | *'$('* | *'`'*) continue ;; esac
        [[ -n "$k" && "$own_seen" != *$'\n'"$base $k$rest"$'\n'* ]] || continue
        own_seen+=$'\n'"$base $k$rest"$'\n' glob_left=$glob_max
        more=yes check_write "$k$rest" "$base" "$what $w, which may be"
        [[ "${#denies}.${#asks}" == "$mk" ]] || break
      done < <(grep -oE "(^|[^A-Za-z0-9_])$name=(\"[^\"]*\"|'[^']*'|$plain)+" <<<"$whole_cmd" || true
        grep -oE "(^|[^A-Za-z0-9_])$name=[\\\"']*$plain+" <<<"$whole_cmd" || true)
    fi
    return 0
  fi
  mk="${#denies}.${#asks}"
  judge_write "$ww" "$base" "$what $w"
  [[ "${#denies}.${#asks}" == "$mk" ]] || return 0
  if globbed "$ww" && glob_expand "$ww" "$base" "$what $w"; then
    for m in ${gw[@]+"${gw[@]}"}; do
      if over_time; then glob_refuse ls-out-of-time "$what $w" "glob matches left unjudged: the hook ran out of time; name the paths"; break; fi
      judge_write "$m" "$base" "$what $w (glob match $m)"
    done
  fi
}
# judge_write WORD BASE LABEL [OUTSIDE]: WORD (no variables left) judged as a written path: a
# forbidden root (by its resolved target, forbidden), then in a lane the path as spelled, then the
# file it really lands on through a symlink (#384), which must also be in bounds: an allowed root or
# its physical path, Claude memory, an opened sibling worktree, or anything under /dev. OUTSIDE is
# the reason's text for a path out of bounds.
judge_write() {
  local t f rt why=${4:-"writes outside the lane worktree $lane; enter the worktree (EnterWorktree) and use the edit tools"}
  t=$(expand "$1" "$2") || return 0
  # A path read from xargs's input (xargs_sh, #580): in a lane, refused, as `xargs tee` is.
  if [[ "$t" == "$xin"* ]]; then [[ -z "$lane" ]] || more=${xmore:-no} lane_deny ls-xargs-write "$3: it writes the paths read from xargs's input, which the hook cannot see; name literal paths"; return 0; fi
  if f=$(forbidden "$t"); then deny ls-forbidden "$3: $(forbid_why "$t" "$f")"; return 0; fi
  [[ -n "$lane" ]] || return 0
  if ! { in_allowed "$t" || claude_memory "$t" || owner_sibling "$t" || { claude_user_dir "$t" && ! is_known; } || { own_there "$1" && owner_place "$t" && ! is_known; }; }; then lane_deny ls-write-outside "$3: $why"; return 0; fi
  rt=$(real "$t")
  [[ "$rt" != "$t" ]] || return 0
  case "$rt" in /dev | /dev/*) return 0 ;; esac
  real_ok "$rt" || lane_deny ls-write-outside "$3: $why (through a symlink: $rt)"
}
# real_ok PATH: PATH, a physical path a write reaches through a symlink, is in bounds.
real_ok() {
  local a
  ! in_allowed "$1" || return 0
  for a in ${allowed_p[@]+"${allowed_p[@]}"}; do ! inside "$1" "$a" || return 0; done
  claude_memory_p "$1" || owner_sibling "$1" || { claude_user_dir_p "$1" && ! is_known; } || { owner_place "$1" && ! is_known; }
}
# lname SRC: the name a link to SRC gets in a directory, SRC's last part; a literal variable's value
# (`X=up/README; ln -s "$X" ../d` makes ../d/README, #490).
lname() {
  local t=$1 v
  if v=$(subst_var "$t"); then t=$v; fi
  t=${t%/}
  printf '%s' "${t##*/}"
}
# check_ln BASE ARG...: ln (#384). Each link is a write at the link path; its target (a relative
# symlink target resolves against the link's directory, a hard link's or ln -r's against BASE) is
# judged as a write too, so a link created and used in one command (`ln -s <checkout> nl && echo x
# > nl/f`) cannot lead out of bounds.
# copy_names DEST BASE CMD NOTDIR PARENTS SRC...: sets cpn to the paths a cp, mv or install writes: DEST, or,
# when the owner's own session copies into a folder that exists outside the worktree, DEST/NAME for
# each source, so that owner_place judges the files and not the folder. DEST alone when one name is
# not known (a variable, a glob, a trailing slash, `.`), for rsync, and with any option (NOTDIR) but
# the plain flags of copy_flags. An expansion before the last / counts: `$X/a` is two words when X
# holds a blank.
cpn=()
copy_names() {
  local dest=$1 base=$2 d s names=(); cpn=("$1")
  [[ -n "$lane" && $3 != rsync && $4 == no && $5 == no && "${via_xargs:-no}" == no ]] && ! is_known || return 0
  shift 5
  (($#)) && ! lost_rel "$dest" && subst_word "$dest" "$base" && d=$(expand "$sw" "$base") && [[ -d "$d" ]] && ! in_allowed "$d" || return 0
  for s in "$@"; do
    if subst_word "$s" "$base"; then s=$sw; elif d=$(subst_var "$s"); then s=$d; fi
    [[ "$s" != *[\$\`[:space:]]* ]] || return 0
    s=${s##*/}
    [[ -n "$s" && "$s" =~ ^[A-Za-z0-9._+=@,-]+$ && "$s" != . && "$s" != .. ]] || return 0
    names+=("${dest%/}/$s")
  done
  cpn=("${names[@]}")
}
# long_opt TOOL WORD: sets lo to WORD with a GNU long option of cp, mv, ln or install spelled out
# (#515): getopt_long takes any prefix of one option (`--targ` is --target-directory, `--mo` is
# --mode), an exact name first. A word that is no such option, or a prefix of several, stays as it
# is (the tool refuses the ambiguous one and runs nothing).
lo=""
long_opt() {
  local nm=${2#--} v="" o hit="" nhit=0 names
  lo=$2
  [[ "$2" == --?* ]] || return 0
  if [[ "$nm" == *=* ]]; then v="=${nm#*=}" nm=${nm%%=*}; fi
  case "$1" in
    cp) names="archive attributes-only backup copy-contents debug dereference force interactive link no-clobber
      no-dereference no-preserve no-target-directory one-file-system parents preserve recursive reflink
      remove-destination sparse strip-trailing-slashes suffix symbolic-link target-directory update verbose
      context keep-directory-symlink help version" ;;
    mv) names="backup context debug exchange force interactive no-clobber no-copy no-target-directory
      strip-trailing-slashes suffix target-directory update verbose help version" ;;
    ln) names="backup directory force interactive logical no-dereference no-target-directory physical relative
      symbolic suffix target-directory verbose help version" ;;
    install) names="backup compare debug directory group mode owner preserve-timestamps preserve-context context
      strip strip-program suffix target-directory no-target-directory verbose help version" ;;
    *) return 0 ;;
  esac
  for o in $names; do
    if [[ "$o" == "$nm" ]]; then lo="--$o$v"; return 0; fi
    [[ "$o" != "$nm"* ]] || { hit=$o; nhit=$((nhit + 1)); }
  done
  ((nhit != 1)) || lo="--$hit$v"
}
check_ln() {
  local base=$1 sym=no rel=no tdir="" notdir=no ends=no ops=() t srcs=() links=() k L ld tw s o ch v x rc
  shift
  while (($#)); do
    t=$1; shift
    if [[ $ends == no ]]; then
      long_opt ln "$t"; t=$lo
      case "$t" in
        --) ends=yes; continue ;;
        --symbolic) sym=yes; continue ;;
        --relative) rel=yes; continue ;;
        --no-target-directory) notdir=yes; continue ;;
        --target-directory=*) tdir=${t#*=}; continue ;;
        --target-directory | --suffix) [[ "$t" == --suffix ]] || tdir=${1:-}; (($# == 0)) || shift; continue ;;
        --*) continue ;;
        -?*)
          # A cluster: -t DIR and -S SUFFIX take the rest of the word, or the next one (-tDIR, -sfTt DIR).
          o=${t#-}
          while [[ -n "$o" ]]; do
            ch=${o:0:1} o=${o:1}
            case "$ch" in
              s) sym=yes ;;
              r) rel=yes ;;
              T) notdir=yes ;;
              t | S)
                if [[ -n "$o" ]]; then v=$o; else v=${1:-}; (($# == 0)) || shift; fi
                [[ "$ch" == S ]] || tdir=$v
                o="" ;;
            esac
          done
          continue ;;
      esac
    fi
    [[ -z "$t" ]] || ops+=("$t")
  done
  ((${#ops[@]})) || return 0
  # Operand words as the shell globbed them, from BASE.
  local words=()
  for t in "${ops[@]}"; do
    rc=0
    pre_words "$t" "$base" "ln $t" || rc=$?
    if ((rc == 2)); then return 0; fi
    local bl=("$t")
    if ((rc == 0)); then bl=("${bw[@]}"); fi
    for x in "${bl[@]}"; do
      [[ -n "$x" ]] || continue
      if subst_word "$x" "$base" && globbed "$sw"; then
        glob_expand "$sw" "$base" "ln $x" || return 0
        if ((${#gw[@]})); then words+=("${gw[@]}"); else words+=("$x"); fi
      else words+=("$x"); fi
    done
  done
  ((${#words[@]})) || return 0
  if [[ -n "$tdir" ]]; then
    srcs=("${words[@]}")
    for t in "${srcs[@]}"; do links+=("$tdir/$(lname "$t")"); done
  elif ((${#words[@]} == 1)); then
    srcs=("${words[0]}") links=("$(lname "${words[0]}")")
  else
    L=${words[${#words[@]} - 1]} srcs=("${words[@]:0:${#words[@]}-1}")
    if [[ $notdir == no ]] && t=$(expand "$L" "$base") && [[ -d "$t" ]]; then
      for t in "${srcs[@]}"; do links+=("$L/$(lname "$t")"); done
    else
      for t in "${srcs[@]}"; do links+=("$L"); done
    fi
  fi
  for ((k = 0; k < ${#srcs[@]}; k++)); do
    check_write "${links[k]}" "$base" "ln"
    s=${srcs[k]}
    if subst_word "$s" "$base"; then tw=$sw
    elif tw=$(subst_var "$s"); then :
    else
      # What the link leads to is not known, and a later command can write through it.
      if [[ -n "$lane" ]] && ! is_known && L=$(expand "${links[k]}" "$base") && ! in_allowed "$L"; then
        lane_deny ls-write-outside "ln $s: a link outside the worktree to a path the hook cannot spell out"
      fi
      continue
    fi
    ld=$base
    if [[ $sym == yes && $rel == no && "$tw" != /* ]]; then
      # resolve (via expand) walks a `..` in the target from the link directory's physical path.
      L=$(expand "${links[k]}" "$base") || continue
      ld=${L%/*}
      ld=${ld:-/}
    fi
    case "$tw" in /dev | /dev/*) continue ;; esac
    local own_pwd=no
    ! by_pwd "$s" || own_pwd=yes
    judge_write "$tw" "$ld" "ln $s (target of the link ${links[k]})" \
      "links outside the lane worktree $lane and temp dirs; a link created and used in one command is not checked when used"
  done
}
# ln_again WORD...: this ln runs once per word of a loop or per line of xargs -I, to one link name, with
# a target that changes and that the hook cannot read: from the second run on, ln follows the link the
# run before made when that leads to a directory, and writes there. Not with -n, -h or -T, which do not
# follow it, nor with a name that is a directory now, or that an earlier mkdir makes one (mk_dir), nor
# with one that ends in / and is no link now, nor may be one by an earlier command (link_maker):
# `ln -s x new/` fails, so it makes no link to follow. Nor with a target of only $$ and name characters
# (`until ln -s "$$" .lock`, a lock): the same on every run, and no path out of the link's directory.
ln_again() {
  local t ops=() ends=no
  [[ $via_xargs == yes && -n "$xrepl" ]] || { [[ $via_xargs == no ]] && ((${loops:-0} > 0)); } || return 1
  for t; do
    if [[ $ends == no && "$t" == -- ]]; then ends=yes
    elif [[ $ends == no && "$t" == -?* ]]; then
      case "$t" in --no-d* | --no-t* | --t*) return 1 ;; --*) ;; *[nhTt]*) return 1 ;; esac
    else ops+=("$t"); fi
  done
  ((${#ops[@]} == 2)) || return 1
  if [[ $via_xargs == no ]]; then
    unmark "${ops[0]}"; t=${um//'$$'/}
    [[ "$um" == "$t" || "$t" == *[!A-Za-z0-9_.-]* ]] || return 1
  fi
  ln_varies "${ops[0]}" && ! ln_varies "${ops[1]}" || return 1
  if [[ "${ops[1]}" == */ ]] && [[ -z "$link_maker" ]] && t=$(expand "${ops[1]%/}" "$base") && [[ ! -L "$t" ]]; then return 1; fi
  ! dir_then "${ops[1]}"
}
# dir_then WORD: WORD, a destination, is a directory and no link when its command runs: it is one now,
# or an earlier mkdir makes it (mk_dir). A name the line set is read as its value (subst_var).
dir_then() {
  local d
  d=$(dir_word "$1") || return 1
  [[ ! -L "$d" ]] && { [[ -d "$d" ]] || mk_dir "$d"; }
}
dir_word() { expand "$1" "$base" || { d=$(subst_var "$1") && expand "$d" "$base"; }; }
ln_varies() {
  if [[ $via_xargs == yes ]]; then [[ "${1//$MKBR/$BR}" == *"${xrepl//$MKBR/$BR}"* ]]; return; fi
  [[ "$1" == *['$`']* ]] && ! subst_word "$1" "$base" && ! subst_var "$1" >/dev/null
}
# xargs_refuse TOOL: `xargs rm` (without -r) or `xargs unlink` deletes the paths it reads from its
# input, which the hook cannot see (#389): denied in a lane, asked elsewhere.
xargs_refuse() {
  glob_refuse ls-xargs-delete "xargs $1" "it deletes the paths read from its input, which the hook cannot see; list them and $1 literal paths"
}
# xin_holds WORD: WORD comes from xargs's input (#609): it holds the -I replace string under xargs,
# or xin (an xargs sh -c script's input, xargs_sh). Dynamic scope: via_xargs xrepl.
# Quoted braces arrive marked, so `-I {}` and '{}' are compared spelled back.
xin_holds() { [[ "$1" == *"$xin"* ]] || [[ $via_xargs == yes && -n "$xrepl" && "${1//$MKBR/$BR}" == *"${xrepl//$MKBR/$BR}"* ]]; }
# xin_leads WORD: WORD starts with xargs's input, so the input decides where it leads (#768). One with
# a literal directory first (`build/{}`) does not count.
xin_leads() { [[ "$1" == "$xin"* ]] || [[ $via_xargs == yes && -n "$xrepl" && "${1//$MKBR/$BR}" == "${xrepl//$MKBR/$BR}"* ]]; }
# xin_out LETTERS OTHERS LONGS WORD...: an option that names an output (a letter of LETTERS, a word
# of LONGS) has its value from xargs's input: it starts with it, or is missing at the end, where xargs
# appends the input. OTHERS: the other letters that take a value, which end a cluster (#768).
xin_out() {
  local s=$1 v=$2 l=" $3 " t o ch; shift 3
  while (($#)); do
    t=$1 o=""; shift
    case "$t" in
      --) return 1 ;;
      --*=*) if [[ "$l" == *" ${t%%=*} "* ]] && xin_leads "${t#*=}"; then return 0; fi; continue ;;
      --*) [[ "$l" == *" $t "* ]] || continue ;;
      -?*)
        o=${t#-} ch=""
        while [[ -n "$o" ]]; do
          ch=${o:0:1} o=${o:1}
          [[ "$s$v" != *"$ch"* ]] || break
        done
        if [[ "$s" != *"$ch"* ]]; then
          if [[ "$v" == *"$ch"* && -z "$o" ]] && (($#)); then shift; fi
          continue
        fi
        if [[ -n "$o" ]]; then if xin_leads "$o"; then return 0; fi; continue; fi ;;
      *) continue ;;
    esac
    if (($# == 0)); then [[ $via_xargs == yes && -z "$xrepl" ]]; return; fi
    if xin_leads "$1"; then return 0; fi
    shift
  done
  return 1
}
# xin_link WORD...: ln's link name or -t directory comes from xargs's input: it starts with the replace
# string, or with none xargs appends it as the last operand (#768).
xin_link() {
  local t lop="" nop=0 dir="" td=no
  [[ $via_xargs == yes ]] || return 1
  while (($#)); do
    t=$1; shift
    case "$t" in
      --target-directory=*) td=yes dir=${t#*=} ;;
      --target-directory | -t | -[A-Za-z]*t) td=yes dir=${1:-}; (($# == 0)) || shift ;;
      -t?*) td=yes dir=${t#-t} ;;
      -S | --suffix) (($# == 0)) || shift ;;
      -?*) ;;
      *) lop=$t nop=$((nop + 1)) ;;
    esac
  done
  if [[ $td == yes ]]; then xin_leads "$dir"; return; fi
  if [[ -z "$xrepl" ]]; then return 0; fi
  ((nop > 1)) && xin_leads "$lop"
}
# xin_rec WORD...: chmod/chown/chgrp/chflags with -R (--recursive) whose operands come from xargs's
# input: under xargs (appended, or the replace string), or xin in a word (#609).
xin_rec() {
  local t r=no ends=no fin=no
  for t in "$@"; do
    if [[ $ends == no && "$t" == -- ]]; then ends=yes
    elif [[ $ends == no && ( "$t" == --recursive || "$t" =~ ^-[A-Za-z]*R ) ]]; then r=yes
    elif xin_holds "$t"; then fin=yes; fi
  done
  [[ $r == yes ]] && [[ $via_xargs == yes || $fin == yes || "$base" == "$xin"* || "$cwd_lost" == *"$xin"* ]]
}
# xin_tar WORD...: tar's -C DIR (-CDIR, a cluster ending in C, --directory[=]DIR) comes from xargs's
# input: holds it (xin_holds), or is the last word under xargs, which appends the input (#609).
# So does tar's old style, a first word of letters with no dash, whose values follow in order (`tar
# xfC a.tar {}`, #768).
xin_tar() {
  local t v k=0
  if [[ "${1:-}" =~ ^[A-Za-z]*C ]]; then
    t=${1%%C*}; shift
    while [[ -n "$t" ]]; do [[ "${t:0:1}" != [bfFgHIKLNTVX] ]] || k=$((k + 1)); t=${t:1}; done
    if ((k < $#)); then v=${*:k+1:1}; if xin_holds "$v"; then return 0; fi
    elif [[ $via_xargs == yes && -z "$xrepl" ]]; then return 0; fi
  fi
  while (($#)); do
    t=$1; shift
    case "$t" in
      --directory=*) v=${t#*=} ;;
      --directory | -C | -[A-Za-z]*C) if (($#)); then v=$1; shift; else [[ $via_xargs == no ]] || return 0; continue; fi ;;
      -C?*) v=${t#-C} ;;
      *) continue ;;
    esac
    if xin_holds "$v"; then return 0; fi
  done
  return 1
}
# git_reads SUB ARG...: a form of a subcommand on xin_git's list that changes nothing: a listing, or a
# dry run (#768). A word the input starts could be an option that undoes that (--no-dry-run, --apply),
# but after a `--`; so could what xargs appends. Any option not known to be harmless is not read-only.
git_reads() {
  local sub=$1 t o ch dry=no; shift
  [[ $via_xargs == no || -n "$xrepl" ]] || return 1
  case "$sub:${1:-}" in
    worktree:list | sparse-checkout:list) return 0 ;;
    rebase:--show-current-patch | am:--show-current-patch | am:--show-current-patch=*) (($# == 1)); return ;;
    submodule:*) # Alone it is submodule status.
      while [[ "${1:-}" == --quiet || "${1:-}" == -q || "${1:-}" == --cached ]]; do shift; done
      case "${1:-}" in '' | status | summary) return 0 ;; *) return 1 ;; esac ;;
    # They take git log's and git diff's options: --output=F writes F, and any start of the name will do.
    stash:list | stash:show) dry=yes; shift ;;
    clean:* | rm:* | mv:* | apply:*) ;;
    *) return 1 ;;
  esac
  while (($#)); do
    t=$1; shift
    [[ "$t" != -- ]] || break
    if xin_leads "$t" || { [[ "$t" == '$'* ]] && from_read "$t"; }; then return 1; fi
    [[ "$t" == -?* ]] || continue
    case "$sub:$t" in
      stash:--o*) return 1 ;;
      stash:*) ;;
      apply:--check | apply:--stat | apply:--numstat | apply:--summary | clean:--dry-run | rm:--dry-run | mv:--dry-run) dry=yes ;;
      apply:--index | apply:--cached | apply:--reverse | apply:--verbose | apply:-[Rvqz3] | apply:--3way | apply:-[pC][0-9]*) ;;
      apply:--quiet | apply:--recount | apply:--unidiff-zero | apply:--allow-empty | apply:--ignore-whitespace | apply:--ignore-space-change) ;;
      apply:-[pC]) [[ "${1:-}" =~ ^[0-9]+$ ]] || return 1; shift ;;
      apply:--whitespace=* | apply:--directory=* | apply:--include=* | apply:--exclude=*) if [[ "$t" == *'$'* ]] || xin_holds "$t"; then return 1; fi ;;
      clean:--exclude) (($# == 0)) || shift ;;
      clean:--exclude=* | clean:--force | clean:--quiet | rm:--force | rm:--quiet | rm:--cached | rm:--ignore-unmatch | mv:--force | mv:--verbose) ;;
      apply:* | *:--*) return 1 ;;
      *)
        o=${t#-}
        while [[ -n "$o" ]]; do
          ch=${o:0:1} o=${o:1}
          case "$sub$ch" in
            *n) dry=yes ;;
            cleane) [[ -n "$o" ]] || { (($# == 0)) || shift; }; o="" ;;
          esac
        done ;;
    esac
  done
  [[ $dry == yes ]]
}
# xin_git WORD...: git's -C, --work-tree, --git-dir or -c core.worktree (or GIT_WORK_TREE / GIT_DIR
# for the command: gwt, gdir) comes from xargs's input (xin_holds, or an option left last under
# xargs) and its subcommand rewrites a tree or the index (xg_sub; xin_mayw's list) (#609).
# So does the directory it runs in, after a `cd` to the input (`xargs sh -c 'cd "$0" && git reset
# --hard'`), and a name a loop reads from its input (`while read d; do git -C "$d" reset --hard`; xg_how);
# an absolute -C after it leads elsewhere, but for a work tree or git dir from the input (fwt, apart from
# the directory's fdir), which no -C overrides. reset --soft moves the branch only, and git_reads's forms change nothing (#768).
xg_sub="" xg_how=""
xin_git() {
  local t v fdir="" fwt=""
  xg_sub="" xg_how=""
  if [[ "$base$cwd_lost" == *"$xin"* ]]; then fdir="xargs"
  elif from_read "$cwd_lost"; then fdir="read"; fi
  if xin_holds "${gwt:-}" || xin_holds "${gdir:-}"; then fwt="xargs"; fi
  while (($#)); do
    t=$1; shift
    case "$t" in
      -C | --work-tree | --git-dir | -c)
        if (($# == 0)); then [[ $via_xargs == no ]] || fwt="xargs"; break; fi
        if [[ "$t" != -c ]] || git_cwt "$1"; then
          v=""
          if xin_holds "$1"; then v="xargs"; elif from_read "$1"; then v="read"; fi
          if [[ "$t" != -C ]]; then fwt=${v:-$fwt}
          elif [[ -n "$v" || "$1" == /* ]]; then fdir=$v; fi
        fi
        shift ;;
      --work-tree=* | --git-dir=*) if xin_holds "${t#*=}"; then fwt="xargs"; elif from_read "$t"; then fwt="read"; fi ;;
      --namespace | --config-env) (($# == 0)) || shift ;;
      -*) ;;
      *) xg_sub=$t; break ;;
    esac
  done
  xg_how=${fwt:-$fdir}
  [[ -n "$xg_how" ]] || return 1
  if [[ "$xg_sub" == reset && " $* " == *" --soft "* ]]; then return 1; fi
  if git_reads "$xg_sub" "$@"; then return 1; fi
  case "$xg_sub" in clean | reset | checkout | restore | stash | switch | rm | mv | apply | am | rebase | merge | pull | read-tree | checkout-index | update-index | cherry-pick | revert | submodule | sparse-checkout | worktree) return 0 ;; esac
  return 1
}
# check_git BASE ARG...: a mutating git command whose work tree (BASE, -C, --work-tree) lies under a
# bound forbidden root. Read-only commands, fetch and worktree add stay allowed there.
check_git() {
  local dir=$1 sub="" f lost=no wt=no cwt=() v t dirs=(); shift
  ((${#forbid[@]})) || return 0
  # lost: the work tree is the unknown cwd, or relative to it (cwd_lost).
  [[ -z "$cwd_lost" ]] || lost=yes
  while (($#)); do
    case "$1" in
      -C | --work-tree) (($# >= 2)) || return 0; [[ "$1" == -C ]] || wt=yes; lost_rel "$2" || lost=no; dir=$(expand "$2" "$dir") || return 0; shift 2 ;;
      --work-tree=*) wt=yes; lost_rel "${1#*=}" || lost=no; dir=$(expand "${1#*=}" "$dir") || return 0; shift ;;
      -c) if git_cwt "${2:-}"; then cwt+=("${2#*=}"); fi; shift; if (($#)); then shift; fi ;;
      --git-dir | --namespace) shift; if (($#)); then shift; fi ;;
      -*) shift ;;
      *) sub=$1; shift; break ;;
    esac
  done
  case "$sub" in
    checkout | switch | reset | pull | merge | rebase | commit | stash | restore | apply | am | cherry-pick | revert | clean | add | rm | mv) ;;
    branch)
      # Deleting, moving, copying or forcing a branch: a reviewer deleted the branch it had checked
      # out there and left the checkout on a detached HEAD (#317). Listing stays allowed.
      local b mut=no
      for b in "$@"; do
        case "$b" in --delete | --move | --copy | --force | -[dDmMcCf]* | -[!-]*[dDmMcCf]*) mut=yes ;; esac
      done
      [[ $mut == yes ]] || return 0
      sub="branch -d/-m/-c/-f" ;;
    worktree)
      case "${1:-}" in remove | move) ;; *) return 0 ;; esac
      shift
      while (($#)) && [[ "$1" == -* ]]; do shift; done
      (($#)) || return 0
      [[ $lost == yes ]] || ! lost_rel "$1" || lost=yes
      [[ "$1" != /* ]] || lost=no
      dir=$(expand "$1" "$dir") || return 0
      sub="worktree remove/move" ;;
    *) return 0 ;;
  esac
  if [[ $lost == yes ]]; then deny ls-cwd-lost "git $sub: $(lost_why)"; return 0; fi
  dirs=("$dir")
  # Without --work-tree: the core.worktree of the git dir git finds itself (a gitfile followed), and
  # each -c core.worktree, a relative one read from that git dir (#609).
  if [[ $wt == no ]]; then
    local w=$dir base=$dir
    gc_dirs=()
    if gc_tree ""; then dirs+=(${gcts[@]+"${gcts[@]}"}); fi
    for v in ${cwt[@]+"${cwt[@]}"}; do
      if [[ "$v" == /* || "$v" == '~'* ]]; then dirs+=("$v"); continue; fi
      for t in ${gc_dirs[@]+"${gc_dirs[@]}"}; do dirs+=("$t/$v"); done
    done
  fi
  for v in "${dirs[@]}"; do
    t=$(expand "$v" "$dir") || continue
    if f=$(forbidden "$t"); then deny ls-forbidden "git $sub: $(forbid_why "$t" "$f")"; return 0; fi
  done
}
# git_clean BASE ARG...: git clean deletes the untracked files below its directory (BASE, -C DIR,
# --work-tree): judged as rm -r DIR/*, and each pathspec as rm -r of it (#566). -n (--dry-run) deletes
# nothing; -e (--exclude) takes a value. git clean refuses paths outside its work tree, so pathspecs
# fed by xargs or find stay below DIR; one that resolves to the lane root itself (`git -C src clean
# -- ..`) cleans the lane's untracked files, never the root: judged as rm -r ROOT/* (#580).
# GIT_WORK_TREE set for the command (gwt, from an assignment or env) acts as --work-tree when none is
# given; a git dir (GIT_DIR, gdir, or --git-dir) without a work tree cleans its core.worktree when its
# config sets one (#566), else the cwd (gc_tree). GIT_WORK_TREE / GIT_DIR exported or assigned earlier
# on the same command line (env_gwt, env_gdir; git_env_note) may be in effect or not: each is judged
# as well as the command without it (#580). A git dir the hook cannot spell out or read, or such an
# earlier value it cannot spell out (env_gbad), is refused (denied in a lane, asked elsewhere).
git_clean() {
  local base=$1 w="" t o ch dry=no ends=no ps=() sub="" wt=no gd=${gdir:-} v wts=() gbad="" gds=() cwt=() made=$git_made; shift
  gc_dirs=() gc_found=""
  while (($#)); do
    case "$1" in
      -C) (($# >= 2)) || return 0; t=$2; shift 2 ;;
      --work-tree) (($# >= 2)) || return 0; t=$2 wt=yes; shift 2 ;;
      --work-tree=*) t=${1#*=} wt=yes; shift ;;
      --git-dir) (($# >= 2)) || return 0; gd=$2; shift 2; continue ;;
      --git-dir=*) gd=${1#*=}; shift; continue ;;
      # -c core.worktree=X names a work tree too (#609; git 2.54 reads it from the config file only).
      -c) if git_cwt "${2:-}"; then cwt+=("${2#*=}"); fi; shift; if (($#)); then shift; fi; continue ;;
      --config-env | --config-env=*)
        t=${1#--config-env=}
        if [[ "$1" == --config-env ]]; then t=${2:-}; shift; fi
        if git_cwt "$t"; then made="--config-env $t"; fi
        if (($#)); then shift; fi; continue ;;
      --namespace) shift; if (($#)); then shift; fi; continue ;;
      -*) shift; continue ;;
      clean) sub=clean; shift; break ;;
      reset | checkout | restore | switch | stash) sub=$1; shift; break ;;
      *) return 0 ;;
    esac
    if [[ "$t" == /* || -z "$w" ]]; then w=$t; else w="$w/$t"; fi
  done
  [[ -n "$sub" ]] || return 0
  if [[ $sub == reset || $sub == restore ]] || [[ $sub == checkout && " $* " =~ \ (--|-f|--force|\.)\  ]]; then if git_rewrites "$sub" "$@"; then line_tree=yes; fi; fi
  if [[ $sub != clean ]]; then git_rewrites "$sub" "$@" && [[ -n "$lane" && $wt == no && -z "${gwt:-}" ]] || return 0; fi
  while [[ $sub == clean ]] && (($#)); do
    t=$1; shift
    if [[ $ends == no && "$t" == -?* ]]; then
      case "$t" in
        --) ends=yes ;;
        --dry-run) dry=yes ;;
        --exclude) (($# == 0)) || shift ;;
        --*) : ;;
        *)
          o=${t#-}
          while [[ -n "$o" ]]; do
            ch=${o:0:1} o=${o:1}
            case "$ch" in
              n) dry=yes ;;
              e) [[ -n "$o" ]] || { (($# == 0)) || shift; }; o="" ;;
            esac
          done ;;
      esac
      continue
    fi
    [[ -z "$t" ]] || ps+=("$t")
  done
  [[ $dry == no ]] || return 0
  # GIT_COMMON_DIR (for the command, or set earlier on the line) makes git read the common config,
  # its extensions.worktreeConfig and core.worktree, from another directory (#580 review).
  # A work tree given outright still decides (--work-tree, GIT_WORK_TREE for the command).
  v=${gcom:-$env_gcom}
  if [[ -n "$v" && $wt == no && -z "${gwt:-}" ]]; then glob_refuse ls-git-common-dir "git $sub ($v)" "GIT_COMMON_DIR moves the config that names the work tree git changes; unset it, or give --work-tree a literal path"; return 0; fi
  # core.worktree set where the hook cannot read it: earlier on the line, whose files are not there yet
  # (git_made), or for the command through --config-env or GIT_CONFIG_* (#768).
  for v in ${gpre[@]+"${gpre[@]}"}; do
    case "$v" in GIT_CONFIG_KEY_*=* | GIT_CONFIG_PARAMETERS=*) if names_cwt "$v"; then made=${v%%=*}; fi ;; esac
  done
  local why="it may set the work tree git changes, which the hook cannot read yet"
  if [[ $sub != clean ]]; then
    if [[ -n "$made" ]]; then glob_refuse ls-git-clean-tree "git $sub ($made)" "$why; run that step on its own first, or give --work-tree a literal path"; else git_moved; fi
    return 0
  fi
  # The work wts it may clean: --work-tree; else GIT_WORK_TREE for the command; else each earlier
  # GIT_WORK_TREE on the line and the git dir's (each git dir: for the command, or each earlier one
  # and none). A relative work tree is read after -C, as git does.
  local madewhy=$why
  why="a git dir the hook cannot spell out or read"
  if [[ $wt == yes ]]; then wts=("$w")
  elif [[ -n "${gwt:-}" ]]; then wts=("$(gc_rel "$gwt")")
  else
    if [[ -n "$env_gbad" ]]; then gbad="earlier $env_gbad" why="a GIT_WORK_TREE or GIT_DIR the hook cannot follow"; fi
    for v in ${env_gwt[@]+"${env_gwt[@]}"}; do
      if subst_word "$v" "$base"; then wts+=("$(gc_rel "$v")"); else gbad="earlier GIT_WORK_TREE=$v" why="a work tree the hook cannot spell out"; fi
    done
    if [[ -n "$gd" ]]; then gds=("$gd"); else gds=("" ${env_gdir[@]+"${env_gdir[@]}"}); fi
    for v in "${gds[@]}"; do
      if gc_tree "$v"; then wts+=("${gcts[@]}"); else gbad="git dir ${v:-$gc_found}"; fi
    done
    if [[ -z "$gbad" && -n "$made" ]]; then gbad=$made why=$madewhy; fi
    # Each -c core.worktree as well, a relative one read from each git dir (#609).
    for v in ${cwt[@]+"${cwt[@]}"}; do
      if [[ "$v" == /* || "$v" == '~'* || "$v" == '$'* ]]; then wts+=("$v"); continue; fi
      for t in ${gc_dirs[@]+"${gc_dirs[@]}"}; do wts+=("$t/$v"); done
    done
  fi
  if [[ -n "$gbad" ]]; then glob_refuse ls-git-clean-tree "git clean ($gbad)" "$why, so it cannot tell which work tree git cleans; give --work-tree a literal path"; return 0; fi
  for v in "${wts[@]}"; do
    t=${v:-.}
    check_delete "${t%/}/*" "$base" "git clean"
    for t in ${ps[@]+"${ps[@]}"}; do
      [[ -z "$v" || "$t" == /* ]] || t="${v%/}/$t"
      # A pathspec naming the lane root cleans what is below it (#580).
      if [[ -n "$lane" ]] && o=$(expand "$t" "$base") && [[ "$o" == "$lane" || "$o" == "$lane_phys" ]]; then t="${t%/}/*"; fi
      check_delete "$t" "$base" "git clean"
    done
  done
}
# git_rewrites SUB ARG...: git SUB ARG... overwrites or deletes files of its work tree (#768).
git_rewrites() {
  local sub=$1 a; shift
  a=" $* "
  case "$sub" in
    reset) [[ "$a" == *" --hard "* || "$a" == *" --merge "* || "$a" == *" --keep "* ]] ;;
    restore) [[ ! "$a" =~ \ (--staged|-S)\  || "$a" =~ \ (--worktree|-W|-SW|-WS)\  ]] ;;
    stash) case "${1:-}" in list | show | create | store | drop | clear | branch) return 1 ;; esac ;;
    checkout | switch) ;;
    *) return 1 ;;
  esac
}
# git_moved: from git_clean (dynamic scope), for a git command that rewrites its work tree in a lane:
# a core.worktree in the config git reads (or given with -c) sends it to another tree than the one it
# seems to run in. That tree is judged as a write (#768). The directory itself is not: `git -C DIR reset
# --hard` names it, and only a forbidden root refuses it (check_git). Nor is a core.worktree git ignores
# (gc_sure): a submodule's config sets one, and a lane that is a linked worktree of it is its own tree.
git_moved() {
  local v t top
  if ! gc_tree "$gd"; then return 0; fi
  wts=()
  [[ $gc_sure == no ]] || wts=("${gcts[@]}")
  # A relative -c core.worktree is left out: git 2.54 ignores a command-line one.
  for v in ${cwt[@]+"${cwt[@]}"}; do
    if [[ "$v" == /* || "$v" == '~'* || "$v" == '$'* ]]; then wts+=("$v"); fi
  done
  top=""
  [[ "$gc_found" != */.git ]] || top=$(phys "${gc_found%/.git}")
  for v in ${wts[@]+"${wts[@]}"}; do
    [[ -n "$v" && "$v" != "$w" ]] || continue
    t=$(expand "$v" "$base") || continue
    [[ "$(phys "$t")" != "$top" ]] || continue
    judge_write "$t" "$base" "git $sub (core.worktree $v)"
  done
}
# git_made: what earlier on the line may set a core.worktree the hook cannot read yet: a `.git` or its
# config written (check_write), or git config naming core.worktree, an include or worktreeConfig (#768).
git_made=""
names_cwt() { [[ "$(tr '[:upper:]' '[:lower:]' <<<"$1")" =~ core\.worktree|include(if)?\.|extensions\.worktreeconfig ]]; }
# git_al: the aliases given to this git command, or saved earlier on the line with git config
# (alias.NAME=VALUE); git_alx: their flags (tokenize). git_note WORD...: a git command's own words.
git_al=() git_alx=()
git_note() {
  local k=0 v nw=("$@")
  while ((k < ${#nw[@]})); do
    case "${nw[k]}" in
      -C | -c | --git-dir | --work-tree | --namespace | --config-env) k=$((k + 2)) ;;
      -*) k=$((k + 1)) ;;
      config) break ;;
      *) return 0 ;;
    esac
  done
  ((k < ${#nw[@]})) || return 0
  v=" ${nw[*]:k+1} "
  if [[ "$v" =~ \ (--get[a-z-]*|--list|-l|--unset|--unset-all|get|list|unset)\  ]]; then return 0; fi
  for ((k = k + 1; k + 1 < ${#nw[@]}; k++)); do
    case "${nw[k]}" in
      [Aa][Ll][Ii][Aa][Ss].?*) git_al+=("${nw[k]}=${nw[k+1]}") git_alx+=("${ax[k+1]:-0}"); return 0 ;;
    esac
    if names_cwt "${nw[k]}"; then git_made="git config ${nw[k]}"; return 0; fi
  done
}
# git_cwt WORD: WORD (a git -c value) sets core.worktree, its key in any case (#609).
git_cwt() { local k=${1%%=*}; [[ "$1" == *=* && "$(tr '[:upper:]' '[:lower:]' <<<"$k")" == core.worktree ]]; }
# gc_rel P: P read after git's -C directory (w, dynamic scope), as git reads a relative path.
# A value the shell expanded before git saw it (a leading ~ or $: ~ is HOME in an assignment) is
# not read after -C (#594: `GIT_WORK_TREE=~ git -C . clean` cleans ~, not ./~).
gc_rel() { if [[ "$1" == /* || "$1" == '~'* || "$1" == '$'* || -z "$w" ]]; then printf '%s\n' "$1"; else printf '%s\n' "$w/$1"; fi; }
# gc_tree GD: sets gcts to the work trees git clean cleans with git dir GD (relative to w, the -C
# dir; none: the cwd) and no work tree given: its core.worktree (relative to the git dir), else w.
# A gitfile (`gitdir: PATH`, as a linked worktree's .git) is followed one hop (#580). A linked
# worktree's git dir (one with a commondir) ignores the common config's core.worktree unless that
# config sets extensions.worktreeConfig, which also lets its config.worktree set one; checked with
# git 2.54. Each core.worktree found is judged, and w as well unless git surely uses one: the
# main git dir's config, or with extensions.worktreeConfig. Returns 1 when GD cannot be spelled
# out or read: a variable, no config yet (one written earlier on the same line), an unreadable or
# unparsable config, a gitfile to another gitfile.
# With no GD, the git dir git finds itself (#609): the first .git (a directory or a gitfile) from w
# (or the cwd) upward, or a directory that is itself a git dir (gc_found); none: w alone. gc_dirs:
# each git dir read, its gitfile followed, for a relative core.worktree given with -c. gc_sure: yes when
# git surely uses a core.worktree of gcts; no: it ignores each one there.
gcts=() gc_found="" gc_dirs=() gc_sure=no
gc_tree() {
  local gd=$1 cw l cm f rc v ext=no linked=no found=no
  gcts=("$w") gc_sure=no
  if [[ -z "$gd" ]]; then gd=$(git_find) || return 0; gc_found=$gd; fi
  gcts=()
  [[ "$gd" == /* || -z "$w" ]] || gd="$w/$gd"
  cw=$(expand "$gd" "$base") || return 1
  if [[ -f "$cw" ]]; then
    l=""
    IFS= read -r l 2>/dev/null <"$cw" || [[ -n "$l" ]] || return 1
    [[ "$l" == "gitdir: "?* ]] || return 1
    l=${l#gitdir: }
    [[ "$l" == /* ]] || l="${cw%/*}/$l"
    cw=$(resolve "$l") gd=$cw
  fi
  [[ -d "$cw" ]] || return 1
  gc_dirs+=("$cw")
  f="$cw/config"
  if [[ -f "$cw/commondir" ]]; then
    cm="" linked=yes
    IFS= read -r cm 2>/dev/null <"$cw/commondir" || [[ -n "$cm" ]] || return 1
    [[ "$cm" == /* ]] || cm="$cw/$cm"
    f="$cm/config"
  fi
  [[ -f "$f" && -r "$f" ]] || return 1
  rc=0
  # Without --includes: git's repository-format check reads no include.path (#580 review).
  v=$(git config -f "$f" --type=bool extensions.worktreeConfig 2>/dev/null) || rc=$?
  ((rc <= 1)) || return 1
  [[ "$v" != true ]] || ext=yes
  for f in "$f" "$cw/config.worktree"; do
    [[ "$f" != */config.worktree || -e "$f" ]] || continue
    [[ -f "$f" && -r "$f" ]] || return 1
    rc=0
    v=$(git config -f "$f" core.worktree 2>/dev/null) || rc=$?
    ((rc <= 1)) || return 1
    if ((rc == 0)) && [[ -n "$v" ]]; then
      [[ "$v" == /* ]] || v="$gd/$v"
      gcts+=("$v")
      # Git surely uses it: the main git dir's own config, or any with extensions.worktreeConfig.
      if [[ $ext == yes ]] || [[ $linked == no && "$f" != */config.worktree ]]; then found=yes; fi
    fi
  done
  gc_sure=$found
  [[ $found == yes ]] || gcts+=("$w")
}
# git_find: prints the git dir git discovers from w (dynamic scope, with base; none: the cwd),
# walking up: DIR/.git, or DIR itself when it holds HEAD, objects and refs (#609). Returns 1 for
# none, or a start the hook cannot spell out or a lost cwd (w is judged then).
git_find() {
  local d
  [[ -z "$cwd_lost" ]] || ! lost_rel "${w:-.}" || return 1
  d=$(expand "${w:-.}" "$base") || return 1
  while :; do
    if [[ -e "$d/.git" ]]; then printf '%s\n' "$d/.git"; return 0; fi
    if [[ -f "$d/HEAD" && -d "$d/objects" && -d "$d/refs" ]]; then printf '%s\n' "$d"; return 0; fi
    [[ "$d" != / && -n "$d" ]] || return 1
    d=${d%/*} d=${d:-/}
  done
}
# git_env_note CMD WORD...: GIT_WORK_TREE / GIT_DIR exported or assigned by a command earlier on the
# line (an assignment alone, export, declare, typeset, local, readonly), at any depth (sh -c, eval):
# recorded for git clean (env_gwt, env_gdir), the value as written. One the hook cannot follow (`+=`,
# read, for, getopts, printf -v...) sets env_gbad. A variable inherited from before the command is
# not visible to the hook (#580).
env_gwt=() env_gdir=() env_gbad="" env_gcom=""
git_env_note() {
  local c=$1 w; shift
  for w in "$@"; do
    case "$w" in
      GIT_WORK_TREE=*) env_gwt+=("${w#*=}") ;;
      GIT_DIR=*) env_gdir+=("${w#*=}") ;;
      GIT_WORK_TREE+=* | GIT_DIR+=*) env_gbad=$w ;;
      GIT_WORK_TREE | GIT_DIR) case "$c" in export | declare | typeset | local | readonly | unset) ;; *) env_gbad="$c $w" ;; esac ;;
      GIT_CONFIG_KEY_*=* | GIT_CONFIG_PARAMETERS=*) if names_cwt "$w"; then git_made="earlier ${w%%=*}"; fi ;;
      GIT_COMMON_DIR=* | GIT_COMMON_DIR+=*) env_gcom=$w ;;
      GIT_COMMON_DIR) case "$c" in export | declare | typeset | local | readonly | unset) ;; *) env_gcom="$c $w" ;; esac ;;
    esac
  done
}

# --- tokenizer ----------------------------------------------------------------------------------
# One line per simple command: "<terminator>\036<tok>\037<tok>...\036<ids>\036<flags>". Operator
# tokens start with \002. Command substitutions ($(...), `...`) leave "$(...)" in the word and are
# emitted as their own commands after a "subid\036<id>\036\036" line; <ids> lists (comma-separated)
# the substitutions in that command's words. <flags> holds one character per token: 1 when the
# word holds an expansion the hook cannot spell out (an unquoted or double-quoted $NAME, ${...},
# $N, $@, $(...), a backquote; not $HOME, $PWD, $TMPDIR or $#, $?, $$, $!, $-), else 0 (#594): a
# shell that reads such a word as code runs what the hook cannot see. A "paren\036(\036\036" or
# "paren\036)\036\036" line marks a ( or ) (subshell, function, array, case pattern), its last field
# a or e at the ( that opens the arithmetic of a (( )) or $(( )) (amatch), p at the ) of a case pattern
# that no ( opened; a "pat\036c\036\036" or
# "pat\036w\036\036" line, that the next command is the rest of a pattern (wkind), or a
# "pat\036p\036\036" line, that it is a case pattern spelled `done` or the like; an
# "op\036<operator>\036\036" line, an operator that ends no command (after a `)`); a
# "bad\036<why>\036\036" line, an ANSI-C string the hook cannot decode as the shells do; a
# "baddq\036<why>\036\036" line, a $"..." string; a "badhd\036<why>\036\036" line, a heredoc the
# hook cannot be sure it reads as every shell does (hdword, grab; #644); a "badsub\036<why>\036\036"
# line, text the shells read differently from there on (doubt; #780). a "toolong\036\036\036"
# line (exit 3), the rest is not read; "mark\036<n>\036\036" and
# "cont\036<n>\036\036": two readings of one text meet; the second goes on at the mark (analyze). With
# a third argument of 1 the text is plain (plain): $((...)) runs no command. Comments are skipped; a quoted newline stays in
# its word as \035, so one command is always one line.
# An ANSI-C string ($'...') is decoded as bash and zsh decode it (\n \t \\ \' \" \xHH \NNN \uHHHH
# \UHHHHHHHH as UTF-8, \e \E \a \b \f \r \v \?), its characters quoted. $"..." is read as zsh reads
# it, $ then a double-quoted string (`eval 'rm -rf '$"HOME"` is rm -rf $HOME), and refused as well,
# since bash reads it as "..." (#594 review). A heredoc's delimiter word becomes "\001H" L|X BODY,
# its body with newlines as \035: L when the body is literal (a quoted delimiter, or no backslash,
# backquote or expansion the hook cannot spell out), X when the shell expands what the hook cannot
# see (#594).
# `tokenize ct` prints instead where the text holds data, for bare_count: a first line 1 when the
# text may turn data into code or a variable name in this shell (G: a word eval, source, ., trap,
# alias, read, mapfile, select, function... where a command starts, or as an assignment's value; a
# function definition `()`; $_; a command word outside the allowlist AL, quoted, escaped or wrapped,
# or a setter option (cmdok); arithmetic on an expansion; a heredoc the hook may misread), else 0; then one "FIRST LAST" line (byte offsets in the text, from
# 1) per data span ("heredoc FIRST LAST", "plain" and "blind" lines may follow: code_text, plain, B): a comment, and, in a command whose command word is in SAFE (printf only with a
# format of %s, %b and %q alone), a single-quoted string, a quoted heredoc's body or a -X option word
# that is not part of the command word or an assignment. SAFE commands never use an argument as a
# name, an arithmetic expression or code in this shell; shells and wrappers (sh -c, env, xargs, find,
# ssh, nohup...) are left out, so their scripts stay code.
tokenize() {
  LC_ALL=C awk -v US="$US" -v OP="$OP" -v NL=$'\035' -v MK="$MK" -v RG="$RG" -v CT="${1:-}" -v QF="${2:-}" -v PL="${3:-0}" '
  BEGIN {
    split("printf echo grep egrep fgrep rg sed awk gawk jq yq cat head tail cut tr sort uniq wc git gh python3 python node perl ruby mkdir touch cp mv rm ln ls diff tee date basename dirname realpath readlink shellcheck actionlint bats curl tar base64 shasum sha256sum xxd od paste comm nl fold column seq sleep mktemp chmod du df file true false :", w, " ")
    for (k in w) SAFE[w[k]] = 1
    split("eval source . trap alias emulate sched fc autoload functions zle enable zmodload read mapfile readarray getln vared sysread zcompile function coproc select", w, " ")
    for (k in w) GW[w[k]] = 1
    split("if then else elif do while until ! { } time noglob nocorrect command builtin exec - coproc", w, " ")
    for (k in w) KW[w[k]] = 1
    split("command builtin exec noglob nocorrect - time coproc", w, " ")
    for (k in w) PM[w[k]] = 1
    # The data rule runs only when every command word is one of these (cmdok): plain external
    # commands, and builtins that set no variable in the cases cmdok lets through.
    split("printf echo print cat grep egrep fgrep sed awk jq python3 gh git ls mkdir cp mv rm ln cd test [ [[ true false head tail sort uniq wc tr cut date sleep bats shellcheck tee mktemp find xargs touch chmod diff comm basename dirname realpath readlink stat du df ps pgrep uptime open curl base64 cksum shasum kill for fi done", w, " ")
    for (k in w) AL[w[k]] = 1
    split("if then else elif do while until ! { } nohup", w, " ")
    for (k in w) TK[w[k]] = 1
    split("-eq -ne -lt -le -gt -ge", w, " ")
    for (k in w) AR[w[k]] = 1
    # Builtins that take a variable name, perhaps from an expansion (`export "$(<f)=/"`, review P1).
    split("export typeset declare local readonly unset integer float private let getopts zparseopts print", w, " ")
    for (k in w) NW[w[k]] = 1
    # Builtins whose words name the variables they set (bcheck, #637).
    split("export typeset declare local readonly unset integer float private let getopts zparseopts read mapfile readarray getln vared sysread select coproc", w, " ")
    for (k in w) SET[w[k]] = 1
    # plain: commands and keywords no argument of which this shell reads as a name or as code.
    split("awk gawk jq python3 python cargo make npm node go git gh ls cat head tail wc grep rg sed sort uniq cut tr diff date sleep mkdir touch cp mv rm ln find tee chmod curl basename dirname du bats shellcheck echo printf cd true false test : [ [[", w, " ")
    for (k in w) PC[w[k]] = 1
    split("if then elif else do while until ! {", w, " ")
    for (k in w) PK[w[k]] = 1
    # The names it takes in arithmetic: a letter with or without digits, or one of these. bash and zsh
    # give none of them a meaning of its own.
    CN = "^([a-z][0-9]*|start|stop|begin|end|now|total|count|sum|num|size|len|pass|fail)$"
    NM = "[A-Za-z_][A-Za-z0-9_]*"
    NUM = "\\$[(](date [+]%s|wc -[lcw] < ?[A-Za-z0-9_./-]+)[)]"
    AT = "([A-Za-z0-9_ +*/%<>=&|!?:,~^-]|[0-9]#[0-9A-Za-z]|\\$" NM "|\\$[{]#?" NM "[}]|" NUM ")"
    ARI = "\\$[(][(](" AT "|[(]" AT "*[)])+[)][)]"
    SUB = "\\$[(][A-Za-z0-9_ ./:,=+%@-]+[)]"
    VAR = "\\$(" NM "|[{]#?" NM "[}]|[?#@*0-9])"
    DQ = "\"([^\"\\\\`$]|\\\\[\"\\\\$nt]|" VAR "|" ARI "|" SUB ")*\""
    # Pattern words (wkind): the keywords a command may start with, and commands that run none of their
    # operands.
    split("if then else elif do while until ! { time", w, " ")
    for (k in w) SK[w[k]] = 1
    split("ls cat head tail wc grep egrep fgrep rg sed awk jq sort uniq cut tr diff cmp comm stat file du echo printf test [ cp mv rm ln mkdir touch chmod tee basename dirname realpath readlink shasum sha256sum md5sum shellcheck bats", w, " ")
    for (k in w) OPR[w[k]] = 1
    GRW = "^(if|then|elif|else|fi|for|foreach|select|while|until|repeat|do|done|case|esac|function|coproc|time|always|[!{}])$"
    FNM = "^[A-Za-z_][A-Za-z0-9_:.-]*$"
    G = 0; B = 0; nd = 0; nh = 0; psn = 0; top = 0; nmk = 0
  }
  # plain(t): every shell reads t alike, each command in it is one that sets no variable, and its
  # arithmetic holds numbers only. The one thing that makes a verdict looser (PL); the forms and the
  # reason for each are in lane-safety.md, "Plain forms". K is t with each string and expansion replaced:
  # \001 is a string that no command takes for an option, \003 any other one.
  function plain(t,   K, c, m, k, n, a, w, nw, j, o, p) {
    if (length(t) > 20000 || index(t, "<<") || index(t, "=~")) return 0
    K = "\n"; NMS = ""
    while (t != "") {
      c = substr(t, 1, 1)
      if (match(t, /^[A-Za-z0-9_ \t\n.\/:,=+%@~^?*{}!;&|<>-]+/)) K = K substr(t, 1, RLENGTH)
      else if (c == "\047" && match(t, /^\047[^\047]*\047/)) K = K (t ~ /^\047[-$\047]/ ? "\003" : "\001")
      else if (c == "\"" && match(t, "^" DQ)) {
        m = substr(t, 1, RLENGTH)
        if (m ~ /\$[A-Za-z_][A-Za-z0-9_]*\[|case/) return 0
        n = RLENGTH; nums(m, length(K)); RLENGTH = n
        K = K (m ~ /^"[-$"]/ ? "\003" : "\001")
      }
      else if (match(t, "^" ARI) || match(t, "^" NUM)) { n = RLENGTH; nums(substr(t, 1, n), length(K)); K = K "0"; RLENGTH = n }
      else if (match(t, "^" VAR)) K = K substr(t, 1, RLENGTH)
      else if (match(t, "^" SUB) && substr(t, 1, RLENGTH) !~ /case/) K = K "\003"
      else if (K ~ /(^|[ \t\n;&|])$/ && match(t, /^(#[^\n]*|\[\[?[ \t]|\]\]?([ \t\n;]|$)|\\\n)/)) { if (c != "#" && c != "\\") K = K substr(t, 1, RLENGTH) }
      else return 0
      t = substr(t, RLENGTH + 1)
    }
    K = K "\n"
    # printf with its format right after it, and no word a shell reads as a name before a redirection.
    o = K; gsub(/printf[ \t]+[\001A-Za-z%]/, "", o)
    if (index(o, "printf") || K ~ /[}][<>]/) return 0
    # Each name in its arithmetic is given a number before, and only ever a number: not after && or ||
    # at a line end, nor in a list or loop another process may run.
    while (match(K, /[&|][ \t\n]*\n/)) K = substr(K, 1, RSTART + RLENGTH - 2) " " substr(K, RSTART + RLENGTH)
    n = split(NMS, a, " ")
    if (n && K ~ /[^&<>]&([^&]|$)|(done|fi|[}])([ \t]*[0-9]?[<>]+&?[ \t]*[^ \t\n;&|<>]+)*[ \t]*[|]/) return 0
    for (k = 1; k <= n; k++) {
      p = substr(a[k], index(a[k], ":") + 1); a[k] = substr(a[k], 1, index(a[k], ":") - 1)
      if (tolower(a[k]) !~ CN) return 0
      o = substr(K, 1, p)
      if (match(o, "[;\n][ \t]*" a[k] "=[0-9]+[ \t]*([;\n]|&&)")) { if (substr(o, 1, RSTART) ~ /[;\n&| \t](if|while|until|for|[{])[ \t\n]/) return 0 }
      else {
        if (!match(o, "([;\n{]|do|then|else)[ \t]*for " a[k] " in [0-9{][0-9 .{}]*[;\n]")) return 0
        # Nor in a loop that may run no time. m: the loops still open, 0 for one over numbers.
        o = substr(o, 1, RSTART + 1); m = ""
        if (o ~ /[;\n&| \t](if|while|until|[{])[ \t\n]/) return 0
        nw = split(o, w, /[;\n&|]+/)
        for (j = 1; j <= nw; j++) {
          if (w[j] ~ /^[ \t]*done([ \t]|$)/) m = substr(m, 2)
          else if (w[j] ~ /(^|[ \t])for[ \t]/) m = (w[j] ~ /for [A-Za-z_][A-Za-z0-9_]* in [0-9{][0-9 .{}]*$/ ? 0 : 1) m
        }
        if (index(m, 1)) return 0
      }
      o = K
      gsub("[$]([{]#?)?" a[k] "[^A-Za-z0-9_]", " ", o)
      gsub("[ \t\n;&|]" a[k] "=[0-9]+[ \t\n;&|]|[ \t\n;&|]for " a[k] " in [0-9 .{}]+[;\n]", " ; ", o)
      if (o ~ ("[^A-Za-z0-9_]" a[k] "[^A-Za-z0-9_]")) return 0
    }
    # A copied descriptor (2>&1) is a word of its own, after the command word.
    gsub(/[ \t][0-9]?[<>]&[0-9-]/, " \004", K); if (K ~ /\004[^ \t\n;&|]|[\n;&|][ \t]*\004|[ \t\n;&|](if|then|elif|else|do|while|until|!|[{])[ \t]+\004/) return 0
    gsub(/\004/, "", K)
    n = split(K, a, /[;\n&|]+/)
    for (k = 1; k <= n; k++) {
      nw = split(a[k], w, /[ \t]+/)
      for (j = 1; j <= nw && (w[j] == "" || w[j] in PK || w[j] ~ /^[A-Za-z_][A-Za-z0-9_]*[+]?=/); j++) if (w[j] ~ /^(PATH|path)[+]?=/ || gsub(/[{]/, "{", w[j]) != gsub(/[}]/, "}", w[j]) && w[j] != "{") return 0
      if (j > nw) continue
      if (w[j] == "set") { if (a[k] !~ /^[ \t]*set -[eux]+(o pipefail)?[ \t]*$/) return 0; continue }
      if (w[j] ~ /^(done|fi|[}])$/) { if (a[k] !~ /^[ \t]*(done|fi|[}])([ \t]+[0-9]?[<>]+[ \t]*[^ \t<>]+)?[ \t]*$/) return 0; continue }
      if (w[j] == "for") { if (w[j + 1] !~ /^[A-Za-z_][A-Za-z0-9_]*$/ || w[j + 2] != "in") return 0 }
      else if (!(w[j] in PC)) return 0
      # A test of numbers has numbers in it.
      if (w[j] ~ /^(\[\[?|test)$/ && a[k] ~ /[ \t]-(eq|ne|lt|le|gt|ge|v)[ \t]/)
        for (p = j + 1; p <= nw; p++) if (w[p] !~ /^([0-9]*|-(eq|ne|lt|le|gt|ge)|[$][#?]|!|\]\]?)$/) return 0
      for (j++; j <= nw; j++) {
        if (gsub(/[{]/, "{", w[j]) != gsub(/[}]/, "}", w[j]) || (w[j] == "]]" && w[j + 1] != "")) return 0
      }
    }
    return 1
  }
  # nums(m, at): notes the names in each arithmetic expansion of m, as NAME:at (NMS).
  function nums(m, at,   x) {
    while (match(m, ARI)) {
      x = substr(m, RSTART, RLENGTH); m = substr(m, RSTART + RLENGTH)
      gsub(NUM, " ", x); gsub(/[$][{]#[^}]*[}]/, " ", x)
      while (match(x, /[A-Za-z0-9_#]+/)) { if (substr(x, RSTART, 1) !~ /[0-9]/) NMS = NMS " " substr(x, RSTART, RLENGTH) ":" at; x = substr(x, RSTART + RLENGTH) }
    }
  }
  # mk(c): c quoted or escaped, marked when the shell would expand it unquoted (MK above).
  function mk(c,   k) { k = index("{},()#^~*", c); return k ? substr(MK, k, 1) : c }
  function unmk(s,   k, j, o, c) { o = ""; for (k = 1; k <= length(s); k++) { c = substr(s, k, 1); j = index(MK, c); o = o (j ? substr("{},()#^~*", j, 1) : c) } return o }
  # flush: with CT, a -X option word spelled plainly is a candidate data span (cpos: the character
  # that ends it).
  function flush() {
    if (have) {
      if (word != "{" && word != "}" && ((wb > 0 && substr(word, 1, 1) == "{") || wb < 0)) doubt("a { or } that only some shells read as a word of its own; put blanks around it")
      if (CT && top && word ~ /^-[A-Za-z]+$/ && substr(cts, cpos - length(word), length(word)) == word) { ps_a[++psn] = cpos - length(word); ps_b[psn] = cpos - 1; ps_t[psn] = ntok + 1 }
      toks = toks (ntok ? US : "") word; xf = xf (wx ? "1" : "0"); qf = qf (wq ? "1" : "0"); ntok++; last = word
      if (kp || db || cn) wkind()
      word = ""; have = 0
    }
    wx = 0; wq = 0; wb = 0
  }
  function put(r) { out[++nout] = r }
  # wkind(): notes what the word just read makes of the words after it, for the pattern words the split
  # at a ( or ) hands on as commands (#768): the rest of `^(a|b)/[0-9]+` or `@(a|b)/*.rs`.
  # db: inside a [[ ]] that [[ opened as a keyword (unquoted, where a command starts), dbp the paren
  # depth it opened at. hw: this command runs none of its operands (OPR, a git file command, the words
  # of `for NAME in`). kp: 1 where a command starts, 2 after an assignment, 3 and 4 after for and its
  # name, 5 after git, 6 after function, 7 after its name, 8 and 9 after case and its subject, 10 after a
  # subshell, a (( )) or a [[ ]], where a then or a do may follow, 0 once settled.
  # fnt: the token that may name a function, if a () comes next. cn: the open cases; cst: 1 where a
  # pattern starts, 2 in one, 4 in one that began with a (, 3 in a branch; cdp: the paren depth of the case.
  # pw: this command is a case pattern spelled like a word that opens or closes a group (`done)`).
  function wkind() {
    if (ntok == 1 && cn && cst[cn] != 3 && (!cdp[cn] || gcm[cdp[cn]])) pw = word ~ GRW && !(cst[cn] == 1 && word == "esac" && !wq)
    if (cn && cst[cn] != 3) { if (cst[cn] == 1) { if (word == "esac" && !wq) cn--; else cst[cn] = 2 } kp = 0; return }
    if (db && word == "]]" && !wq) { db = 0; kp = 10; return }
    if (kp == 10) { kp = !wq && (word in SK); if (word == "esac" && !wq && cn) cn--; return }
    if (kp == 1 && !wq && (word in SK)) return
    if ((kp == 1 || kp == 6) && !wq && !db && word ~ FNM) fnt = ntok
    if (kp == 1 && !wq && word == "[[") { db = 1; dbp = pd; kp = 0 }
    else if (kp == 1 && !wq && !db && word == "function") kp = 6
    else if (kp == 6) kp = 7
    else if (kp == 7) kp = !wq && word == "{"
    else if (kp == 1 && !wq && !db && word == "case") kp = 8
    else if (kp == 8) kp = 9
    else if (kp == 9) { if (word == "in" && !wq) { cst[++cn] = 1; cdp[cn] = pd } kp = 0 }
    else if (kp == 1 && !wq && word == "esac" && cn) { cn--; kp = 0 }
    else if (kp == 1 && !wq && word ~ /^(for|foreach|select)$/) kp = 3
    else if (kp == 3) kp = 4
    else if (kp == 4) { hw = word == "in" && !wq; kp = 0 }
    else if (kp == 5) { hw = word ~ /^(add|checkout|commit|diff|grep|log|ls-files|mv|restore|rm|show|status)$/; kp = 0 }
    else if (kp && isasg(word)) kp = 2
    else if (kp && word == "git") kp = 5
    else if (kp) { hw = word in OPR; kp = 0 }
  }
  # doubt(why): from here on the shells do not all read the text alike, so what follows may be read
  # wrong: refused (#780). The first one is always seen: up to it every shell reads what the hook reads.
  function doubt(why) { put("badsub\036" why "\036\036") }
  # odd(s, i): an operator at i the shells may read differently.
  function odd(s, i) { if (substr(s, i, 3) ~ /^([$<]\\\n|[$][{][ \t\n|\\])/) doubt("an escaped newline after a $ or <, or a ${ CMD; } only some shells run") }
  # gdoubt(s, i, st): the same for a # or a case at i. Returns the last character of a comment that
  # moves no end, else i.
  function gdoubt(s, i, st,   p, r, n) {
    p = i == st ? "\n" : substr(s, i - 1, 1)
    if (p !~ /[ \t\n;|&(){}<>!`]/ || (p == "!" && substr(s, i - 2, 1) != "&") || substr(s, i - 2, 2) == "${") return i
    if (substr(s, i, 1) == "c") {
      if (match(substr(s, i, 60), /^c(\\\n)*a(\\\n)*s(\\\n)*e[ \t\n\\]/)) { r = substr(s, i + 4); gsub(/\\\n/, "", r); if (r ~ /esac|[{]/) doubt("a case inside $(...); run it before, or in a function") }
      return i
    }
    n = index(substr(s, i), "\n"); r = substr(s, i + 1, n - 2)
    while (gsub(/[(][^()]*[)]/, "", r)) ;
    if (n && index(" \t\n;|&", p) && r !~ /[\047"\\`$(){}<>[]/) return i + n - 2
    doubt("a # inside $(...); move the comment out"); return i
  }
  function isasg(t) { return t ~ /^[A-Za-z_][A-Za-z0-9_]*(\[.*\])?\+?=/ }
  # gcheck(a, n): sets G when a command (tokens a[1..n]) may turn data into code or a name: a GW
  # word or a name-taking builtin (NW; printf -v) where a command starts or as the value of an
  # assignment, or a word whose part before its first = holds an expansion (`$N=/`, `"$(<f)=/"`).
  function gcheck(a, n,   k, at, all, t, v, c, nm) {
    at = 1; all = 0; c = ""
    for (k = 1; k <= n; k++) {
      t = a[k]
      if (index(t, "=") && substr(t, 1, index(t, "=") - 1) ~ /[$`]/) G = 1
      if (isasg(t)) {
        v = t; sub(/^[^=]*=/, "", v); if ((v in GW) || (v in NW)) G = 1
        nm = t; sub(/[[+=].*$/, "", nm); nasg[nm]++
        if (substr(xf, k, 1) == "0" && substr(qf, k, 1) == "0" && v ~ /^(\/|~\/)[^[:space:]]*$/) lpath[nm] = 1
        if (at) continue
      }
      if ((at || all) && ((t in GW) || (t in NW))) G = 1
      if (at || all) c = t
      if (c == "printf" && t ~ /^-[A-Za-z]*v/) G = 1
      if (t in PM) all = 1
      if (at && (t in KW)) continue
      at = 0
    }
  }
  # cmdok(a, n): the command (tokens a[1..n]) runs nothing that may set a variable of this shell: its
  # command word (past assignments, redirections, if/then/do/!/{ and nohup) is in AL and spelled out
  # (no quote or escape), with no option that makes it a setter or a shell (printf/print -v, print -A,
  # stat -A/-H, sed w/W/e, find -exec/-ok/-delete, xargs sh), no arithmetic test on an expansion
  # (test/[/[[ -eq...); or it is a path (a word with a slash runs that file in a child), quoted or not,
  # or $NAME[/...] where NAME is assigned once, a literal path (checked at the end: cmdv).
  function cmdok(a, n,   k, j, t, nm, ex) {
    for (k = 1; k <= n; k++) {
      t = a[k]
      if (isasg(t)) continue
      if (substr(t, 1, 1) == OP) { k++; continue }
      if (t in TK) continue
      break
    }
    if (k > n) return 1
    t = a[k]
    if (substr(xf, k, 1) == "1") {
      if (!match(t, /^\$(\{[A-Za-z_][A-Za-z0-9_]*\}|[A-Za-z_][A-Za-z0-9_]*)(\/[^$`]*)?$/)) return 0
      nm = t; sub(/^\$\{?/, "", nm); sub(/[}\/].*$/, "", nm); cmdv[nm] = 1; return 1
    }
    # Quoting cannot make a word with a slash a builtin; it can make a name one (`\export`, `e""val`).
    if (index(t, "/")) return 1
    if (substr(qf, k, 1) == "1") return 0
    if (!(t in AL)) return 0
    ex = 0
    for (j = k + 1; j <= n; j++) {
      if ((t == "printf" || t == "print") && a[j] ~ /^-[A-Za-z]*v/) return 0
      if (t == "print" && a[j] ~ /^-[A-Za-z]*A/) return 0
      if (t == "stat" && a[j] ~ /^-[A-Za-z]*[AH]/) return 0
      if (t == "sed" && a[j] !~ /^-/ && a[j] ~ /(^|[;{}[:space:]\/!0-9$])[weW]([[:space:]]|;|$)/) return 0
      if (t == "find" && a[j] ~ /^-(exec|execdir|ok|okdir|delete)$/) return 0
      if (t == "xargs" && a[j] ~ /^(.*\/)?(sh|bash|zsh|dash|ksh|fish)$/) return 0
      if (t == "for" && j == k + 1 && (a[j] !~ /^[A-Za-z_][A-Za-z0-9_]*$/ || substr(qf, j, 1) == "1")) return 0
      if (a[j] in AR) ex = or1(ex, 1)
      if (substr(xf, j, 1) == "1") ex = or1(ex, 2)
    }
    return !((t == "test" || t == "[" || t == "[[") && ex == 3)
  }
  function or1(x, b) { return (int(x / b) % 2) ? x : x + b }
  # bcheck(a, n): sets B when the command (tokens a[1..n]) may set a variable whose name the hook
  # cannot spell out (#637): a setter (SET) or a command named by an expansion given a word whose
  # name part (before its first =) holds an expansion (`declare "$n=/"`, `read "$n"`); a nameref
  # (declare/typeset/local -n) or a let with any expansion; a printf/print -v or print -A name
  # that holds one; a printf or print -f format with a conversion other than %s, %b and %q (a
  # number is read as arithmetic) or one the hook cannot read, given an expansion; an arithmetic
  # test (-eq...) on an expansion. The target of a redirection is not a name.
  function bcheck(a, n,   k, j, t, c, x, nmx, nr, f, fk, ref) {
    for (k = 1; k <= n; k++) {
      t = a[k]
      if (isasg(t)) continue
      if (substr(t, 1, 1) == OP) { k++; continue }
      if ((t in TK) || (t in PM)) continue
      break
    }
    if (k > n) return
    c = a[k]; x = 0; nmx = 0; nr = 0; fk = 0; ref = 0
    for (j = k + 1; j <= n; j++) {
      t = a[j]
      if (substr(t, 1, 1) == OP) { j++; continue }
      if (substr(xf, j, 1) != "1") {
        if (t ~ /^-[A-Za-z]*n/) nr = 1
        if ((c == "printf" || c == "print") && t ~ /^-[A-Za-z]*[vA]/) { ref = j }
        if (c == "print" && t ~ /^-[A-Za-z]*f$/) fk = j + 1
        if (c == "printf" && !fk && t !~ /^-/ && j != ref + 1) fk = j
        continue
      }
      x = 1
      f = t; if (index(f, "=")) f = substr(f, 1, index(f, "=") - 1)
      if (f ~ /[$`]/) nmx = 1
      if ((c == "printf" || c == "print") && (j == ref + 1 && ref || t ~ /^-[A-Za-z]*[vA]/)) B = 1
      if (c == "printf" && !fk && t !~ /^-/ && j != ref + 1) fk = j
    }
    if (!x) return
    if ((c in SET) || substr(xf, k, 1) == "1") {
      if (nmx || c == "let" || (nr && (c == "declare" || c == "typeset" || c == "local"))) B = 1
    }
    if ((c == "printf" || c == "print") && fk && fk <= n) {
      if (substr(xf, fk, 1) == "1") { if (fk < n) B = 1 }
      else {
        f = unmk(a[fk]); gsub(/%%/, "", f); gsub(/%[-+ #0]*[0-9]*(\.[0-9]*)?[sbq]/, "", f)
        if (index(f, "%")) for (j = fk + 1; j <= n; j++) if (substr(xf, j, 1) == "1") B = 1
      }
    }
    if ((c == "test" || c == "[" || c == "[[") && !cmdok(a, n)) B = 1
  }
  # cmdsafe(a, n): the command word (a[CWI]) is in SAFE, spelled out; printf with a literal format
  # of %s, %b and %q conversions only.
  function cmdsafe(a, n,   k, t, f) {
    CWI = n + 1
    for (k = 1; k <= n && isasg(a[k]); k++) ;
    if (k > n) return 0
    CWI = k; t = a[k]
    if (!(t in SAFE) || substr(xf, k, 1) == "1") return 0
    if (t != "printf") return 1
    f = a[k + 1]
    if (k + 1 > n || f ~ /^-/ || substr(xf, k + 1, 1) == "1" || index(f, "$(...)")) return 0
    f = unmk(f); gsub(/%%/, "", f); gsub(/%[-+ #0]*[0-9]*(\.[0-9]*)?[sbq]/, "", f)
    return index(f, "%") == 0
  }
  # A list operator with no command before it (after a `)`) is still printed, as an "op" line, so
  # the cwd tracking sees how a subshell joins the list (#385).
  function emit(term,   a, n, k, sf, t) {
    flush()
    if (CT) {
      n = split(toks, a, US); gcheck(a, n); bcheck(a, n)
      if (n && !cmdok(a, n)) G = 1
      if (top) {
        sf = cmdsafe(a, n)
        for (k = 1; k <= psn; k++) { t = ps_t[k]; if (sf && t > CWI && t <= n && !isasg(a[t])) { dlo[++nd] = ps_a[k]; dhi[nd] = ps_b[k] } }
        for (k = 1; k <= nhd; k++) if (hpend[k]) { hsafe[k] = sf; hpend[k] = 0 }
      }
      psn = 0
    }
    # QF (the dump, #641): a fifth field, one character per token, 1 when any of it is quoted.
    # A "pat" line: the next command is pattern words, c in a [[ ]] (cs: it was open where they start), w
    # the operands of a command after a group or a <( ) in it (ct).
    if (ntok && !CT && !QF && (cs || ct) && toks ~ /[*?[{]/) put("pat\036" (cs ? "c" : "w") "\036\036")
    if (ntok && !CT && !QF && pw) put("pat\036p\036\036")
    pw = 0
    if (ntok) { put(term "\036" toks "\036" cmdsubs "\036" xf (QF ? "\036" qf : "")); for (k = 1; k <= nhd; k++) if (!hcm[k]) hcm[k] = nout }
    else if (term ~ /^(&&|\|\||\||&|;|nl)$/) put("op\036" term "\036\036")
    # A [[ ]] runs on past && and ||, a line end after one, and a | in its parens; never past the rest.
    if (db && term !~ /^(sub|&&|\|\|)$/ && !(term == "|" && pd > dbp) && !(term == "nl" && !ntok && lop ~ /^(&&|\|\|)$/)) db = 0
    # After a ;; (;& ;;& ;|) comes the next pattern of the case.
    if (cn && cst[cn] == 3 && !ntok && lop == ";" && term ~ /^[;&|]$/) cst[cn] = 1
    lop = term; cs = db; ct = 0; hw = 0; kp = 1; fnt = 0
    toks = ""; ntok = 0; cmdsubs = ""; last = ""; xf = ""; qf = ""
  }
  function optok(o) { flush(); kp = 0; toks = toks (ntok ? US : "") OP o; xf = xf "0"; qf = qf "0"; ntok++; last = OP o }
  # xvar(s, i): the $ at i begins an expansion the hook cannot spell out (#594).
  function xvar(s, i,   r, nm) {
    r = substr(s, i + 1)
    if (match(r, /^\{[A-Za-z_][A-Za-z0-9_]*\}/)) nm = substr(r, 2, RLENGTH - 2)
    else if (match(r, /^[A-Za-z_][A-Za-z0-9_]*/)) nm = substr(r, 1, RLENGTH)
    else return (r ~ /^[0-9@*{(]/)
    return !(nm == "HOME" || nm == "PWD" || nm == "TMPDIR")
  }
  # hasx(s): s, a heredoc body the shell expands, holds a backslash, a backquote or such a $.
  function hasx(s,   k, j) {
    if (s ~ /[\\`]/) return 1
    for (k = index(s, "$"); k; ) { if (xvar(s, k)) return 1; j = index(substr(s, k + 1), "$"); k = j ? k + j : 0 }
    return 0
  }
  # addb(v): byte v of a decoded ANSI-C string, quoted; one the shells or the hook cannot hold (NUL,
  # the hook s own marks) refuses the string.
  function addb(v,   ch) {
    if (v == 0 || v == 1 || v == 2 || (v >= 17 && v <= 26) || (v >= 29 && v <= 31)) { abad = 1; return }
    ch = sprintf("%c", v); word = word (v == 10 ? NL : mk(ch))
  }
  function hexv(ch) { return index("0123456789abcdef", tolower(ch)) - 1 }
  # ansi(s, i): decode the $'"'"'...'"'"' at i ($); returns the index of its closing quote.
  function ansi(s, i,   c, v, k, m) {
    abad = 0
    for (i += 2; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (c == "\047") break
      if (c != "\\") { word = word (c == "\n" ? NL : mk(c)); continue }
      c = substr(s, ++i, 1)
      if (c == "n") addb(10); else if (c == "t") addb(9); else if (c == "r") addb(13)
      else if (c == "a") addb(7); else if (c == "b") addb(8); else if (c == "f") addb(12)
      else if (c == "v") addb(11); else if (c == "e" || c == "E") addb(27)
      else if (c == "\\" || c == "\047" || c == "\"" || c == "?") word = word mk(c)
      else if (c ~ /[0-7]/) {
        v = 0; for (k = 0; k < 3 && substr(s, i, 1) ~ /[0-7]/; k++) v = v * 8 + substr(s, i++, 1)
        i--; if (v > 255) abad = 1; else addb(v)
      } else if (c == "x" || c == "u" || c == "U") {
        m = c == "x" ? 2 : c == "u" ? 4 : 8; v = 0
        for (k = 0; k < m && hexv(substr(s, i + 1, 1)) >= 0 && substr(s, i + 1, 1) != ""; k++) v = v * 16 + hexv(substr(s, ++i, 1))
        if (k == 0 || v > 1114111 || (v >= 55296 && v <= 57343)) abad = 1
        else if (c == "x" || v < 128) addb(v)
        else if (v < 2048) { addb(192 + int(v / 64)); addb(128 + v % 64) }
        else if (v < 65536) { addb(224 + int(v / 4096)); addb(128 + int(v / 64) % 64); addb(128 + v % 64) }
        else { addb(240 + int(v / 262144)); addb(128 + int(v / 4096) % 64); addb(128 + int(v / 64) % 64); addb(128 + v % 64) }
      } else abad = 1
    }
    if (abad) put("bad\036an ANSI-C string holds an escape the hook cannot decode as every shell does (\\c, an unknown escape, NUL, a control byte the hook uses itself, a value over \\377)\036\036")
    return i
  }
  # read a $( ... ) or ` ... ` body starting at position i (just after the opener); returns end index.
  # A backslash escapes the next character outside single quotes, and $'"'"'...'"'"' keeps its
  # escaped quotes (#594).
  # A heredoc in $(...) (#644): bash 4+ and zsh skip its body when they look for the closing ), as
  # grab does; bash 3.2 (macOS /bin/bash and /bin/sh) does not, as gscan with AW=0 does not. When
  # the two readings end the substitution at different places, both are judged (#644 review): the
  # body bash 3.2 reads, and the text after the ) it ends at, in the double quotes the substitution
  # stood in (DQ), are substitutions of this command too, so a command either reading runs is
  # judged, and a ) in a commit message is no refusal. In double quotes the text after that ) is
  # still the quoted argument for bash 3.2, which runs only its substitutions and backquotes: it is
  # judged as the argument of `:` (#644 review 2), and what follows its closing quote as commands. A heredoc the hook is unsure of (hdbad) is
  # refused (a badhd line), and judged by both readings still.
  function grab(s, i, closer, dq,   st, e, e0, why, b, b0, b1, hd) {
    st = i
    e = gscan(s, i, closer, closer == ")" && substr(s, i, 1) != "(" && index(substr(s, i), "<<"), closer == ")")
    why = GBAD; b = GBODY; hd = GHD
    if (hd) { e0 = gscan(s, st, closer, 0, 0); b1 = GBODY }
    # A heredoc whose body is still to come: a newline inside $(...) may start it, or not.
    if (why == "" && nhd && index(substr(s, st, e - st), "\n")) why = "a $(...) holding a newline before the body of a heredoc on its line"
    if (why != "") hdbad(why)
    # A heredoc in a substitution: no data spans in it (CT).
    if (index(b, "<<")) G = 1
    # Plain arithmetic (PL) runs no command.
    addsub(PL && closer == ")" && substr(b, 1, 1) == "(" ? ":" : b, 0, 0)
    # $(( )): the ( at the start of the body closes at its end.
    if (closer == ")" && !hd && substr(b, 1, 1) == "(" && e <= length(s)) sar[nsubs] = amatch(b, 2) == length(b)
    # Read with the quoting taken off as well.
    if (closer == "`" && index(b, "\\")) {
      b0 = unbq(b, "`\\$"); if (b0 != b) addsub(b0, 0, 0)
      if (index(b, "\\\"")) addsub(unbq(b, "`\\$\""), 0, 0)
    }
    if (hd && e0 != e && e0 <= length(s)) {
      G = 1
      addsub(b1, 0, 0); addsub((dq ? ": \"" : "") substr(s, e0 + 1), RT, BS + e0 - (dq ? 3 : 0))
    }
    return e
  }
  # amatch(s, i): the index of the ) that closes the ( before i, 0 when the shells or scan might not
  # all find the same one: (( and $(( are arithmetic only when the next character is a ) too, else
  # subshells (#768). A quoted string or ${ } holding a parenthesis, a backslash, a backquote and a
  # word that starts with # give 0.
  function amatch(s, i,   st, d, c, k, t) {
    st = i; d = 0
    for (; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (c == "\\" || c == "`") return 0
      if (c == "#" && substr(s, i - 1, 1) !~ /[A-Za-z0-9_$]/) return 0
      if (c == "$" && substr(s, i + 1, 1) == "(") {
        k = gscan(s, i + 2, ")", substr(s, i + 2, 1) != "(" && index(substr(s, i + 2), "<<"), 1)
        if (GHD || GBAD != "") return 0
        i = k; continue
      }
      if (c == "\047" || c == "\"" || (c == "$" && substr(s, i + 1, 1) == "{")) {
        k = index(substr(s, i + 1), c == "$" ? "}" : c); if (!k) return 0
        t = substr(s, i + 1, k); if (t ~ /[()\\`]/ || (c == "$" && t ~ /[\047"]/)) return 0
        i += k; continue
      }
      if (c == "(") d++
      else if (c == ")" && d-- == 0) { t = substr(s, st, i - st); return index(t, "\n") && (nhd || index(t, "<<")) ? 0 : i }
    }
    return 0
  }
  # unbq(b, set): b without the backslash before each character in set.
  function unbq(b, set,   k, o) { o = ""; for (k = 1; k <= length(b); k++) { if (substr(b, k, 1) == "\\" && k < length(b) && index(set, substr(b, k + 1, 1))) k++; o = o substr(b, k, 1) } return o }
  # toolong(): the text is over what the hook reads: a "toolong" line, exit 3.
  function toolong() { print CT ? "1\nblind" : "toolong\036\036\036"; exit 3 }
  # addsub(t, r, b): t is a substitution of this command. r: the text whose end t is, after its first
  # b characters (0: t is a text of its own); scan marks the places two readings of r share.
  function addsub(t, r, b) { size += length(t) + 200; if (size > 32000000 || nsubs >= 8000) toolong(); subs[++nsubs] = t; srt[nsubs] = r ? r : -nsubs; sbs[nsubs] = b; cmdsubs = cmdsubs (cmdsubs == "" ? "" : ",") nsubs }
  # gscan(s, i, closer, aw): the end index of the $( ... ) or ` ... ` body from i; GBODY its text.
  # With aw, the body of a heredoc (from the next unquoted newline to its delimiter line) is skipped as
  # bash 4+ and zsh skip it: GHD is set when one was seen, GBAD when one is unterminated, misread or
  # still open at the ). Its text stays in GBODY, which scan reads again. A << inside (( )), $(( )),
  # $[ ] or ${ } is a shift or a pattern, no heredoc (#644 review).
  function gscan(s, i, closer, aw, ck,   st, depth, c, body, q, o, np, k, p, j, line, ok, ar, ab, bd, nx) {
    st = i; depth = 1; body = ""; q = ""; GHD = 0; GBAD = ""; np = 0; ar = 0; ab = 0; bd = 0
    for (; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (c == "\\" && q != "\047") { body = body c substr(s, i + 1, 1); i++; continue }
      if (q == "a") { if (c == "\047") q = ""; body = body c; continue }
      if (q != "") { if (c == q) q = ""; body = body c; continue }
      if (closer == ")" && c == "$" && substr(s, i + 1, 1) == "\047") { q = "a"; body = body "$\047"; i++; continue }
      if (closer == ")" && (c == "\047" || c == "\"")) { q = c; body = body c; continue }
      if (ck && (c == "#" || c == "c")) { k = gdoubt(s, i, st); if (k > i) { body = body substr(s, i, k - i + 1); i = k; continue } }
      # (( and $((: arithmetic, where << is a shift, until the depth before it comes back.
      if (aw && c == "(" && substr(s, i + 1, 1) == "(") { if (!ar) ar = depth; depth += 2; body = body "(("; i++; continue }
      if (aw && c == "$" && (substr(s, i + 1, 1) == "[" || substr(s, i + 1, 1) == "{")) { if (substr(s, i + 1, 1) == "[") ab++; else bd++; body = body c substr(s, i + 1, 1); i++; continue }
      if (ab && c == "[") ab++; else if (ab && c == "]") ab--
      if (bd && c == "{") bd++; else if (bd && c == "}") bd--
      if (aw && !ar && !ab && !bd && c == "<" && substr(s, i + 1, 1) == "<") {
        if (substr(s, i + 2, 1) == "<") { body = body "<<<"; i += 2; continue }
        o = (substr(s, i + 2, 1) == "-") ? 3 : 2
        k = hdword(s, i + o - 1)
        body = body substr(s, i, k - i + 1); i = k; GHD = 1
        if (HDB != "" && GBAD == "") GBAD = HDB
        gd[++np] = HDD; gs[np] = (o == 3); gq[np] = HDQ
        continue
      }
      if (aw && c == "\n" && np) {
        body = body c; p = i + 1
        for (k = 1; k <= np; k++) {
          ok = 0
          while (p <= length(s)) {
            j = index(substr(s, p), "\n")
            if (j == 0) { line = substr(s, p); body = body line; p = length(s) + 1 } else { line = substr(s, p, j - 1); body = body line "\n"; p += j }
            # Unquoted, a line ending in an odd run of backslashes joins the next, in every shell.
            while (!gq[k] && match(line, /\\+$/) && RLENGTH % 2 && p <= length(s)) {
              j = index(substr(s, p), "\n")
              if (j == 0) { nx = substr(s, p); body = body nx; p = length(s) + 1 } else { nx = substr(s, p, j - 1); body = body nx "\n"; p += j }
              line = substr(line, 1, length(line) - 1) nx
            }
            if (gs[k]) sub(/^\t+/, "", line)
            if (line == gd[k]) { ok = 1; break }
          }
          if (!ok && GBAD == "") GBAD = "a heredoc inside $(...) with no line ending it"
        }
        np = 0; i = p - 1; continue
      }
      if (closer == ")" && c == "(") depth++
      if (c == closer) { depth--; if (depth == 0) break; if (ar && depth <= ar) ar = 0 }
      body = body c
    }
    if (np && GBAD == "") GBAD = "a heredoc inside $(...) whose body would start past its )"
    GBODY = body
    return i
  }
  # hdbad(why): the hook cannot read a heredoc as the shells do (#644): refused, no data spans (CT).
  function hdbad(why) { G = 1; put("badhd\036" why "\036\036") }
  # hdword(s, i): the heredoc delimiter word after the operator ending at i, as bash and zsh read it
  # (#644): quotes removed, a backslash outside quotes escapes the next character (a blank too:
  # `<<E\ F` is `E F`), one inside double quotes only before \ $ ` and ". Sets HDD (the delimiter),
  # HDQ (1 when any of it is quoted or escaped: the body is literal) and HDB (why the hook cannot be
  # sure: a $ or backquote that may expand, an escaped newline, an open quote, an empty word; else
  # ""); returns the index of its last character.
  function hdword(s, i,   c, d, q) {
    HDD = ""; HDQ = 0; HDB = ""; q = ""
    while (substr(s, i + 1, 1) == " " || substr(s, i + 1, 1) == "\t") i++
    for (i++; i <= length(s); i++) {
      c = substr(s, i, 1); d = substr(s, i + 1, 1)
      if (q == "\047") { if (c == "\047") q = ""; else HDD = HDD c; continue }
      if (q == "\"") {
        if (c == "\"") { q = ""; continue }
        if (c == "\\" && (d == "\\" || d == "\"" || d == "$" || d == "`")) { HDD = HDD d; i++; continue }
        if (c == "\\" && d == "\n") HDB = "an escaped newline in a heredoc delimiter"
        if (c == "$" || c == "`") HDB = "a $ or backquote in a heredoc delimiter"
        HDD = HDD c; continue
      }
      if (c == " " || c == "\t" || c == "\n" || c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "<" || c == ">") break
      if (c == "\047" || c == "\"") { q = c; HDQ = 1; continue }
      if (c == "\\") {
        HDQ = 1; if (d == "\n" || d == "") HDB = "an escaped newline in a heredoc delimiter"
        HDD = HDD d; i++; continue
      }
      if (c == "`" || (c == "$" && (d == "(" || d == "{" || d == "\047" || d == "\""))) HDB = "a $ or backquote in a heredoc delimiter"
      HDD = HDD c
    }
    if (q != "") HDB = "an unterminated quote in a heredoc delimiter"
    else if (HDD == "") HDB = "a heredoc with no delimiter"
    else if (index(HDD, "\n")) HDB = "a newline in a heredoc delimiter"
    return i - 1
  }
  # hsubs(t, x): t, an unquoted heredoc body, runs its $(...) and backquotes (#644 review): each is
  # a substitution of the command on out line x, judged as code.
  function hsubs(t, x,   j, c, sv, sn, ids, f, nf, r, rt) {
    sv = cmdsubs; cmdsubs = ""; sn = nhd; nhd = 0; rt = RT; RT = 0
    for (j = 1; j <= length(t); j++) {
      c = substr(t, j, 1)
      if (c == "\\") j++
      else if (c == "$" && substr(t, j + 1, 1) == "(") j = grab(t, j + 2, ")", 0)
      else if (c == "$") odd(t, j)
      else if (c == "`") j = grab(t, j + 1, "`", 0)
    }
    ids = cmdsubs; cmdsubs = sv; nhd = sn; RT = rt
    if (ids == "" || !x) return
    nf = split(out[x], f, "\036"); f[3] = f[3] (f[3] == "" ? "" : ",") ids
    r = f[1]; for (j = 2; j <= nf; j++) r = r "\036" f[j]
    out[x] = r
  }
  # scan(s): the commands of s. Where << is a shift or a pattern, not a heredoc (#644 review): in an
  # arithmetic command (( )) (pa: the paren depth pd it opened at), $[ ] (sb) or ${ } (sbr); a <<
  # there (sh) followed by a line end before it closes is refused, as a heredoc might start there.
  function scan(s,   i, c, n, n2, sq, dq, hd, line, k, j, delim, strip, hq, hb, rb, r, p, e, nx, pa, sb, sh, bq, bs, p0, am, g, fn, cb, gk) {
    sq = 0; dq = 0; word = ""; have = 0; toks = ""; ntok = 0; nhd = 0; wantdelim = 0; cmdsubs = ""; xf = ""; wx = 0; qf = ""; wq = 0; nout = 0
    pd = 0; pa = 0; sb = 0; sbr = 0; sh = 0; wb = 0; db = 0; dbp = 0; cs = 0; ct = 0; hw = 0; kp = 1; lop = ""; fnt = 0; cn = 0; pw = 0
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1); n = substr(s, i + 1, 1); n2 = substr(s, i + 2, 1); cpos = i
      if (sq) {
        if (c != "\047") { word = word (c == "\n" ? NL : mk(c)); continue }
        sq = 0
        if (CT && top) { ps_a[++psn] = sqa; ps_b[psn] = i; ps_t[psn] = ntok + 1 }
        continue
      }
      if (dq) {
        # bq, bs: the state of a ${ in this string.
        if (bq && c == "\"") doubt("a quote inside \"${...}\"")
        if (bq && c == "\047") bs = !bs; else if (bq && c == "}" && !bs) bq--; else if (c == "$" && n == "{") bq++
        if (c == "\"") { dq = 0; continue }
        if (c == "\\" && (n == "\"" || n == "\\" || n == "$" || n == "`")) { word = word n; i++; continue }
        if (c == "$") odd(s, i)
        if (c == "$" && n == "(") { i = grab(s, i + 2, ")", 1); word = word "$(...)"; wx = 1; continue }
        if (c == "`") { i = grab(s, i + 1, "`", 1); word = word "$(...)"; wx = 1; continue }
        if (c == "$" && xvar(s, i)) wx = 1
        word = word (c == "\n" ? NL : mk(c)); continue
      }
      if (c == "$" || c == "<") odd(s, i)
      if (c == "$" && n == "\047") { i = ansi(s, i); have = 1; wq = 1; continue }
      # $"...": zsh (the shell of the Bash tool) reads a literal $ then "...", bash reads "...". The
      # word keeps the zsh reading, the one that sees an expansion, and is refused for bash (#594).
      if (c == "$" && n == "\"") put("baddq\036bash reads $\"...\" as \"...\" and zsh as $ then \"...\"\036\036")
      if (c == "$" && n == "$") { word = word "$$"; have = 1; i++; continue }
      if (c == "\047") { sq = 1; have = 1; sqa = i; wq = 1; continue }
      if (c == "\"") { dq = 1; bq = 0; bs = 0; have = 1; wq = 1; continue }
      if (c == "\\") { if (n == "\n") { i++; continue } word = word mk(n); have = 1; wq = 1; i++; continue }
      if (c == " " || c == "\t") { flush(); if (wantdelim) { } continue }
      if (c == "#" && ((!have && (sb || sbr || (pa && pd >= pa) || (i > 1 && !index(" \t\n;|&", substr(s, i - 1, 1))))) || (have && (word == "{" || (word == "!" && substr(s, i - 2, 1) == "&"))))) doubt("a # that only some shells read as a comment; put it on a line of its own or quote it")
      if (c == "#" && !have) {
        j = i; while (i <= length(s) && substr(s, i, 1) != "\n") i++; i--
        if (CT && top) { dlo[++nd] = j; dhi[nd] = i }
        continue
      }
      if (c == "\n") {
        if (sh && (sb || sbr || (pa && pd >= pa))) hdbad("a << inside (( )), $[ ] or ${ } that runs past a line end")
        emit("nl")
        for (k = 1; k <= nhd; k++) {
          delim = hdd[k]; strip = hds[k]; hb = ""; rb = ""; line = ""; p0 = i + 1
          while (i < length(s)) {
            p = i + 1
            j = index(substr(s, i + 1), "\n"); if (j == 0) { line = substr(s, i + 1); i = length(s) } else { line = substr(s, i + 1, j - 1); i += j }
            e = length(line)
            # Unquoted, a line ending in an odd run of backslashes joins the next one, in every shell
            # (#644 review): the joined line is the one compared with the delimiter.
            while (!hdq[k] && match(line, /\\+$/) && RLENGTH % 2 && i < length(s)) {
              j = index(substr(s, i + 1), "\n"); if (j == 0) { nx = substr(s, i + 1); i = length(s) } else { nx = substr(s, i + 1, j - 1); i += j }
              line = substr(line, 1, length(line) - 1) nx
            }
            if (strip) sub(/^\t+/, "", line)
            if (line == delim) break
            if (CT && top && hdq[k] && hsafe[k] && e) { dlo[++nd] = p; dhi[nd] = p + e - 1 }
            hb = hb (hb == "" ? "" : NL) line; rb = rb line "\n"
          }
          if (CT && top && hsafe[k]) { e = line == delim ? p - 2 : i; if (e >= p0) { hlo[++nh] = p0; hhi[nh] = e } }
          hbody[hdi[k]] = hb; hlit[hdi[k]] = hdq[k] || !hasx(hb)
          # An unquoted body the shell expands: no data spans (CT), and its substitutions are judged.
          if (!hdq[k] && hasx(hb)) G = 1
          if (!hdq[k]) hsubs(rb, hcm[k])
        }
        nhd = 0
        # Nothing is open here, so the rest reads as in any other scan of the same text (RT) that came
        # by this place: "mark" names it, and a later scan ends with "cont" there (analyze goes on at
        # the mark). So many heredocs that leave the folder alone take no longer
        # than their length.
        if (RT && MK2 && !pd && !sb && !sbr && !sh) {
          k = RT SUBSEP (BS + i)
          if (k in mkn) { put("cont\036" mkn[k] "\036\036"); i = length(s) } else { mkn[k] = ++nmk; put("mark\036" nmk "\036\036") }
        }
        continue
      }
      if (c == ";") { emit(";"); continue }
      if (c == "&") {
        if (n == "&") { emit("&&"); i++; continue }
        if (n == ">") { if (n2 == ">") { optok("&>>"); i += 2 } else { optok("&>"); i++ } continue }
        emit("&"); continue
      }
      if (c == "|") { if (n == "|") { emit("||"); i++ } else { if (n == "&") i++; emit("|") } continue }
      if (c == "(" || c == ")") {
        # The same check for <( ) and >( ).
        if (c == "(" && i > 1 && index("<>", substr(s, i - 1, 1))) {
          k = gscan(s, i + 1, ")", 1, 1); if (GHD && gscan(s, i + 1, ")", 0, 0) != k) doubt("a heredoc inside <(...) that ends it in some shells")
        }
        # `name()` or `name ()`: a function, which runs its body on words it is given (CT).
        if (c == "(" && substr(s, i + 1) ~ /^[ \t]*\)/) G = 1
        # A ( inside or starting an argument word (not the command word, an assignment, a
        # redirection target or after a keyword) is zsh glob or extglob syntax (`h(m|x)`, `(hm)`):
        # it stays in the command as a word holding "(" for zsh_glob. The split below is unchanged,
        # so what follows is still judged as commands.
        # fn: the () of a function definition, whose body starts after it: `f()`, `function f()`, zsh `()`.
        fn = c == "(" && !db && !(cn && cst[cn] != 3) && substr(s, i + 1) ~ /^[ \t]*\)/ && (have ? (kp == 1 || kp == 6) && !wq && word ~ FNM : (fnt && fnt == ntok) || kp == 6 || (kp == 1 && !ntok))
        gk = !have && kp == 3
        if (c == "(" && ntok > 0) {
          if (have && word !~ /^[A-Za-z_][A-Za-z0-9_]*\+?=$/) word = word "("
          else if (!have && substr(last, 1, 1) != OP && last !~ /^(in|time|!|if|then|else|elif|do|while|until|\{|function|coproc)$/) { word = "("; have = 1 }
        }
        # `((` where a command starts: arithmetic until its parens close (am: surely so, amatch).
        am = ""
        if (c == "(" && n == "(" && !pa && !have && (ntok == 0 || last ~ /^(if|then|else|elif|do|while|until|!|\{|time|for)$/)) { pa = pd + 1; k = amatch(s, i + 2); if (k && substr(s, k + 1, 1) == ")") am = "a" }
        if (c == "(" && i == 1 && SAR) am = "e"
        # The words after a group (not an empty one, a zsh function) belong to the command that holds it
        # (wkind). A <( ), >( ) or zsh =( ) in a [[ ]] runs commands: no pattern until it closes.
        if (have) flush()
        g = (hw || ct) && n !~ /^[ \t\n)\\]?$/
        # cb: the ) that ends a case pattern: its branch starts after it. Without a ( it closes nothing.
        cb = c == ")" && cn && ((cst[cn] == 4 && pd == cdp[cn] + 1) || (cst[cn] < 3 && pd == cdp[cn]))
        # Said only where commands run (gcm): an array or a glob may hold the words `case x in y` too.
        if (cb && cst[cn] < 3 && (!pd || gcm[pd])) am = "p"
        gc = kp == 1; gk = gk || gc
        k = pd
        if (c == "(") pd++; else if (pd && !(cb && cst[cn] < 3)) pd--
        if (pa && pd < pa) { pa = 0; if (!sb && !sbr) sh = 0 }
        emit("sub"); put("paren\036" c "\036\036" am)
        if (c == "(") {
          # gcm: this ( holds commands: a subshell where a command starts, or a <( ) or >( ); not arithmetic.
          gcm[pd] = (i > 1 && index("<>", substr(s, i - 1, 1))) || (gc && !pa && am != "e" && (pd == 1 || gcm[pd - 1]))
          gct[pd] = g; gps[pd] = i > 1 && index("<>=", substr(s, i - 1, 1)); gdb[pd] = db; gdp[pd] = dbp
          if (gps[pd]) db = 0
          gfn[pd] = fn; gkp[pd] = gk
          if (cn && cst[cn] == 1) cst[cn] = 4
        } else if (cb) { cst[cn] = 3; db = 0
        } else if (k) {
          ct = gct[k]; kp = gfn[k] ? 1 : gkp[k] ? 10 : 0
          if (gps[k]) { db = gdb[k]; dbp = gdp[k] } else if (pd < dbp) db = 0
        } else db = 0
        cs = db; continue
      }
      if (c == "$" && n == "(") { i = grab(s, i + 2, ")", 0); word = word "$(...)"; have = 1; wx = 1; continue }
      if (c == "`") { i = grab(s, i + 1, "`", 0); word = word "$(...)"; have = 1; wx = 1; continue }
      # zsh numeric range glob (`<1-10>`, `<->`): part of the word, not a redirection (#389).
      if (c == "<" && match(substr(s, i), /^<[0-9]*-[0-9]*>/)) { word = word RG substr(s, i + 1, RLENGTH - 1); have = 1; i += RLENGTH - 1; continue }
      if (c == "<" && n == "<" && n2 != "<" && (sb || sbr || (pa && pd >= pa))) { word = word "<<"; have = 1; sh = 1; i++; continue }
      if (c == ">" || c == "<") {
        fd = ""; if (have && word ~ /^[0-9]+$/) { fd = word; word = ""; have = 0 }
        o = c
        if (c == ">" && (n == ">" || n == "|" || n == "&")) { o = o n; i++ }
        else if (c == "<" && n == "<") { o = "<<"; i++; if (n2 == "<") { o = "<<<"; i++ } else if (n2 == "-") { o = "<<-"; i++ } }
        else if (c == "<" && (n == ">" || n == "&")) { o = o n; i++ }
        optok(fd o)
        if (o == "<<" || o == "<<-") {
          # the next word is a heredoc delimiter, read as the shells read it (`<<E\ F` is `E F`, #644)
          i = hdword(s, i); delim = HDD; hq = HDQ
          if (HDB != "") hdbad(HDB)
          hdd[++nhd] = delim; hds[nhd] = (o == "<<-"); hdq[nhd] = hq; hdi[nhd] = ++nhid; hpend[nhd] = 1; hsafe[nhd] = 0; hcm[nhd] = 0
          hbody[nhid] = ""; hlit[nhid] = 1
          word = "\001P" nhid "\001"; have = 1; flush()
        }
        continue
      }
      # $[ ] and ${ }: arithmetic and a parameter expansion, where << is no heredoc.
      if (c == "$" && (n == "[" || n == "{")) { if (xvar(s, i)) wx = 1; if (n == "[") sb++; else sbr++; word = word c n; have = 1; i++; continue }
      if (sb && c == "[") sb++; else if (sb && c == "]") { sb--; if (!sb && !sbr && !pa) sh = 0 }
      if (c == "{") wb++; else if (c == "}" && !sbr) wb--
      if (sbr && c == "{") { sbr++; doubt("a { inside ${...}; quote it") } else if (sbr && c == "}") { sbr--; if (!sb && !sbr && !pa) sh = 0 }
      if (c == "$" && xvar(s, i)) wx = 1
      word = word c; have = 1
    }
    cpos = length(s) + 1
    emit("end")
    # Each heredoc delimiter word becomes its body (#594).
    for (k = 1; k <= nout; k++) {
      r = out[k]
      while ((p = index(r, "\001P"))) {
        e = index(substr(r, p + 2), "\001")
        j = substr(r, p + 2, e - 1)
        r = substr(r, 1, p - 1) "\001H" (hlit[j] ? "L" : "X") hbody[j] substr(r, p + 2 + e)
      }
      if (!CT) print r
    }
    nout = 0
  }
  { buf = buf (NR > 1 ? "\n" : "") $0 }
  END {
    if (length(buf) > 1000000) toolong()
    if (CT) PL = plain(buf)
    MK2 = index(buf, "<<") && index(buf, "$(")
    nsubs = 0; nhid = 0; top = 1; cts = buf; RT = "t"; BS = 0; scan(buf); top = 0; PLT = PL; PL = 0
    for (q = 1; q <= nsubs; q++) { if (!CT) print "subid\036" q "\036\036"; RT = srt[q]; BS = sbs[q]; SAR = sar[q]; scan(subs[q]) }
    if (!CT) exit
    if (buf ~ /\$_([^A-Za-z0-9_]|$)/ || buf ~ /\$\{[#!]?_[^A-Za-z0-9_]/) G = 1
    # A command word $NAME[/...]: NAME assigned once, a literal path.
    for (nm in cmdv) if (nasg[nm] != 1 || !lpath[nm]) G = 1
    # Arithmetic on an expansion may assign a name it reads from data: $[...], a ${X[...]} or $X[...]
    # subscript, a ${X:...} offset.
    if (buf ~ /\$\[[^]]*[$`]/ || buf ~ /\$\{[^}]*\[[^]]*[$`]/ || buf ~ /\$[A-Za-z_][A-Za-z0-9_]*\[[^]]*[$`]/ || buf ~ /\$\{[A-Za-z_][A-Za-z0-9_]*:([$`]|[^-=+?}$`][^}]*[$`])/) G = 1
    # An arithmetic body ((( )) or $(( ))) holding an expansion may assign a name it reads from data.
    for (r = buf; (p = index(r, "((")); r = substr(r, p + 2)) { e = index(substr(r, p + 2), "))"); if (!e || substr(r, p + 2, e - 1) ~ /[$`]/) G = 1 }
    # B (#637): arithmetic may set a name it reads from data: the forms above, a subscript holding an
    # expansion (`[[ -v X[$N] ]]`, `unset X[$N]`), a zsh flag holding one or naming indirectly
    # (`${(l:$N:)x}`, `${(P)n::=/}`), `${!n:=...}`, and an arithmetic body ((( )), $(( )), $[ ]) that
    # names any variable, whose value bash and zsh evaluate as an expression in turn (`$((N))`).
    # A plain text (plain) has none of them outside its strings, and only numbers in its arithmetic.
    if (PLT) { print G; for (k = 1; k <= nd; k++) print dlo[k] " " dhi[k]; print "plain"; if (B) print "blind"; exit }
    if (buf ~ /\$\[[^]]*[$`]/ || buf ~ /\$\{[^}]*\[[^]]*[$`]/ || buf ~ /\$[A-Za-z_][A-Za-z0-9_]*\[[^]]*[$`]/ || buf ~ /\$\{[A-Za-z_][A-Za-z0-9_]*:([$`]|[^-=+?}$`][^}]*[$`])/) B = 1
    if (buf ~ /[A-Za-z_][A-Za-z0-9_]*\[[^]]*[$`]/ || buf ~ /\$\{\([^)]*([$`]|P)/ || buf ~ /\$\{![^}]*=/ || buf ~ /\$\[[^]]*[A-Za-z_]/) B = 1
    for (r = buf; (p = index(r, "((")); r = substr(r, p + 2)) { e = index(substr(r, p + 2), "))"); if (!e || substr(r, p + 2, e - 1) ~ /[$`A-Za-z_]/) B = 1 }
    print G
    for (k = 1; k <= nd; k++) print dlo[k] " " dhi[k]
    for (k = 1; k <= nh; k++) print "heredoc " hlo[k] " " hhi[k]
    if (B) print "blind"
  }'
}

# --- analysis -----------------------------------------------------------------------------------
# analyze TEXT BASE [DEPTH]: every simple command in TEXT; a cd changes the base (cur) for the
# commands after it. saw_kill/saw_pidsrc/cur/cmd_subs/quiet_kills are read and set by
# analyze_simple (dynamic scope).
#
# The cwd is followed only where the shell is sure to have moved (#385); anywhere else it is lost
# (lose) and relative write and delete operands are denied:
# - a subshell ( ... ) restores cur, the lost state and the directory stack at its `)`; a command
#   substitution is judged from the cwd of the command holding it, not the cwd at the end;
# - pushd DIR pushes, popd pops back to the directory it left (dstack: K:DIR, a sure pushd; M:DIR, a
#   pushd that may have failed, which pops back to DIR only from the bottom, where a failed pushd
#   leaves popd nothing to pop; A, unknown: a plain cd under zsh's AUTO_PUSHD pushes too);
# - a cd that may fail (its target is no directory now and no earlier mkdir makes it, or an earlier
#   command may have changed the tree: anything but cd, mkdir and read-only commands) or may not run (inside if/while/for/case, or
#   once a function is defined) holds only for the commands it chains with &&: after a `||` (unless
#   the next command is `exit` or `return`) or at the end of its list, the cwd is lost;
# - a cd in a pipeline (zsh runs the last element in this shell, bash none), in a backgrounded list,
#   or inside an eval loses the cwd; so does zsh's two-operand `cd OLD NEW`, and a relative cd when
#   CDPATH is set (in the environment, or anywhere in the command): bash searches it first.
# Where only a top-level `cd ABS` that may have failed lost the cwd, the shell is in ABS or still
# where it was (#699). may holds those directories, the likeliest first, while cwd_lost stays set: a
# command that cannot move the shell is judged in each (may_judge), so it is refused when any of them
# refuses it, and everything else is judged with the cwd lost. `set -e` does not make such a cd sure:
# the Bash tool runs a command as `eval '...' && ...`, where bash ignores it.
destructive=no cd_count=0 cdpath=no
# unseen_ev: eval "$(CMD)" of a known environment setup (eval_sub); line_dw: something on the line
# writes or deletes (check_write, check_delete). Together: refused (#594).
# line_tree: the line rewrites a tree without naming its paths: git reset --hard, checkout -- PATH,
# restore, chmod -R (for unseen_ev; #768).
unseen_ev=() line_dw=no lit_used=no line_tree=no
analyze() {
  local text=$1 cur=$2 depth=${3:-0} line term rest toks
  # A bash -c or eval body starts where its caller stands: a lost cwd stays lost in it.
  local cwd_lost=$cwd_lost
  # sin_up: the stdin the commands here start with (analyze_simple's sin forms, or pipe); line_sil: yes
  # after `exec 2>/dev/null`; grp: KIND:RD:DS for each open group, its opening word and what rd_sh and
  # dest held when it started (grp_open); grp_rd, grp_ds: that of the group just closed (group_end); arr_at: the subshell level of an open array
  # `NAME=(`, whose words are no commands; arr_sv: LEVEL:arr_at for each open `<( )` in an array, which
  # runs commands; ari_at: that of an open (( )) or $(( )), whose words are
  # none either; pat_at: yes for a command that is the rest of a pattern (tokenize's "pat"); pat_grp: for one
  # that is a case pattern spelled `done`, `fi` or the like, which opens and closes no group;
  # last_words: the last command's (#768).
  local sin_up=${sin_up:-} line_sil=${line_sil:-no} grp=() grp_rd=0 grp_ds=0 arr_at=-1 arr_sv=() ari_at=-1 pat_at=no pat_grp=no last_words=""
  # ari_sh: what the shell that runs this text reads as arithmetic: yes, (( )) and $(( )); exp,
  # $(( )) alone, as sh may be dash, which runs (( )) as subshells; no, neither (fish). The caller of
  # a nested script says so in ari_next.
  local ari_sh=${ari_next:-yes} ari_next='exp'
  if ((depth > 0)); then
    if [[ ${via_xargs:-no} == yes ]]; then sin_up='file'
    elif [[ -n "${sin:-}" ]]; then sin_up=$sin
    elif [[ ${in_pipe:-no} == yes ]]; then sin_up=pipe; fi
  fi
  local saw_kill=no saw_pidsrc=no cmd_subs="" cursub=0 quiet_kills=() subn=() subtoks=() q
  # prefix_ok: every top-level command so far is inert (a plain `cd DIR` the hook resolved, a quiet
  # kill, or a read-only command with no file redirection), so nothing in this text can have
  # changed a pidfile or the cwd behind the hook's back. A cd counts only when the shell is sure to
  # run it in this shell: not in a pipeline or after ||, after && only when a cd precedes it (a
  # failed cd leaves no pidfile to find), and never near a parenthesis (a subshell's cd is undone).
  local prefix_ok=yes inert=no prev_term="" prev_cd=no
  # straight: every top-level command so far was plain and ended by `;` or a newline (the cumulative
  # form of prev_term), so a literal assignment now runs unconditionally in this shell (see
  # subst_var). plain: set by analyze_simple for the command it judged. loose: no ( or ) the shell
  # reads, brace group, repeat, foreach, coproc or always yet at the top level; with last_term (the
  # term of the last top-level command, not of an operator line), record_vars takes an assignment
  # that starts a list after a closed one (`a && b; X=/abs`), outside every compound command.
  local straight=no plain=yes t loose=yes last_term=""
  # lits_sure: no command at the top level so far could have set a variable: assignments, and
  # programs and builtins that set none (re_noset). A literal value is known for certain only then
  # (lit_sure).
  local lits_sure=yes
  # The cwd tracking above (#385). calm, cd_moved, cd_unsure, cd_ctx: set for and by analyze_simple
  # per command. ch_*: the current list's state (ch_cd, an unsure cd it assumed; ch_any, any cd in
  # it; ch_or, a `||` followed one; ch_exit, the `|| exit` that makes it sure; ch_pipe, the last
  # command was piped). sv_*: the state saved at each `(`.
  # loops: the for, while and until loops open here, those of the text that runs this one included.
  local loops=${loops:-0}
  # lo_*: the for loop whose name holds only its own words in its body (loop_only): lo_at, the
  # compound commands open around it, -1 when there is none; lo_on, its body is being judged.
  local lo_at=-1 lo_nm="" lo_n=0 lo_on=no lo_rd=no lo_kn=() lo_kv=()
  local dstack=() cdepth=0 cd_ctx=0 func_seen=no fs_calm=yes calm=no cd_moved="" cd_unsure="" prev_paren=""
  local ch_cd="" ch_any="" ch_or=no ch_exit=no ch_pipe=no
  local sv_cur=() sv_lost=() sv_ch=() sv_n=() sv_keep=() sv_stk=() id made=()
  # The mkdirs a later command can count on (mk_step, mk_dir): mk_d, `p:DIR` with -p, else `n:DIR`;
  # mk_l, the compound commands open around it; mk_s, its state. mk_ch[L]: the commands so far of the
  # list at level L let its next one run. mk_new: those of the command judged last (analyze_simple).
  local mk_d=() mk_l=() mk_s=() mk_ch=() mk_new=()
  # may: see above. may_from: where the shell could be before the current list's first cd; may_to,
  # where its cds lead; may_bad, one of them the hook cannot follow so. here: where the current command
  # may run. worlds: the directories it is judged in one by one. shifty: a command so far may run
  # code in this shell that the hook does not see (shifts).
  local may=() may_from=() may_to=() may_bad=no here=() worlds=() shifty=no cw=""
  # tok_x: the current command's per-token flags (tokenize); pipe_at: the nesting level (subshells
  # and compound commands) of the last `|`, -1 once its list ends there, so every command until
  # then reads the pipe (in_pipe: `... | sh`, `... | (true; sh)`), and so does a substitution in
  # one; ev_subs: eval "$(CMD)" substitutions, judged once their command is read
  # (eval_sub; #594).
  local tok_x="" pipe_at=-1 in_pipe=no ev_subs=()
  # A script nested deeper than the hook follows is one it cannot see: refused (#594).
  if ((depth >= 4)); then glob_refuse ls-nest-deep "a script nested $depth deep" "the hook follows nested shells, eval and find -exec scripts 3 levels deep; run the inner commands directly"; return 0; fi
  # A bash -c or eval body arrives with its quoted characters marked: the shell reads it afresh.
  # A newline in it arrives as \035 (tokenize): a newline again, which ends a command as `;`
  # does (#588); one quoted inside the script is \035 once more when it is tokenized here.
  unmark "$text"; text=$um
  [[ "$text" != *$'\035'* ]] || text=${text//$'\035'/$'\n'}
  if ((depth == 0)); then
    git_made="" git_al=() git_alx=() rd_sh=() dest=() line_tree=no
    vars_text=$text vars_code="" var_names=() var_vals=() var_raw=() env_gwt=() env_gdir=() env_gbad="" env_gcom=""
    straight=yes vars_blind=no
    vars_mask=$(tokenize ct <<<"$text") || vars_mask=$'1\nblind'
    [[ "$vars_mask" != *$'\n'blind ]] || vars_blind=yes
    [[ $'\n'"$vars_mask"$'\n' == *$'\n'plain$'\n'* ]] && vars_plain=yes || vars_plain=no
    # HOME, PWD or TMPDIR named anywhere but as $NAME/${NAME} (`PWD=/; rm -rf $PWD/etc`, `for PWD
    # in /`, `read HOME`): the shell's value is not the one the hook spells out (#645).
    vars_moved=" "
    for t in HOME PWD TMPDIR; do
      if [[ "$text" == *"$t"* && "$(bare_count "$t")" != 0 ]] || split_name "$text" "$t"; then vars_moved+="$t "; fi
    done
    # Spelled by a brace expansion or a glob (`export P{W,}D=~`, glob_moved).
    if [[ $vars_plain == no ]]; then
      glob_moved "$text"
      for t in $gmv; do [[ "$vars_moved" == *" $t "* ]] || vars_moved+="$t "; done
      vars_set HOME PWD TMPDIR
      for t in $vset; do [[ "$vars_moved" == *" $t "* ]] || vars_moved+="$t "; done
    fi
  fi
  # The lines are read first; at[ID] is where substitution ID starts. Each is judged once for every
  # state it is held in (todo[ID], the ones to come, and was[ID], all: piped, cwd, lost cwd). At a
  # "mark" or "cont" (tokenize), the substitution ends when the lines from there on were judged in the
  # same state before: they'd get the same verdict (#780).
  local lines=() at=() mark=() todo=() was=() seen=() next=1 end=0 pc=0 free=1 hold pl=0
  [[ $depth != 0 || $vars_plain == no ]] || pl=1
  while IFS= read -r line; do
    lines[end]=$line end=$((end + 1)) rest=${line#*$'\036'}
    case "$line" in subid*) at[${rest%%$'\036'*}]=$end ;; mark*) mark[${rest%%$'\036'*}]=$end ;; esac
  done < <(tokenize "" "" "$pl" <<<"$text")
  while :; do
    line=${lines[pc]:-subid} pc=$((pc + 1))
    term=${line%%$'\036'*} rest=${line#*$'\036'}
    tok_x=${rest##*$'\036'} rest=${rest%$'\036'*}
    cmd_subs=${rest##*$'\036'} rest=${rest%$'\036'*}
    # An ANSI-C string the hook cannot decode as the shells do (tokenize, #594).
    if [[ "$term" == bad ]]; then glob_refuse ls-ansi-c "\$'...'" "$rest; spell the characters out"; continue; fi
    if [[ "$term" == baddq ]]; then glob_refuse ls-dollar-quote "\$\"...\"" "$rest; use a plain double-quoted string"; continue; fi
    # A heredoc the hook cannot be sure it reads as every shell does (tokenize, #644).
    if [[ "$term" == badhd ]]; then glob_refuse ls-heredoc "<<" "$rest, so the hook cannot tell where its body ends; use a plain quoted delimiter (<<'EOF') and keep the heredoc out of \$(...), or write the text to a file first"; continue; fi
    if [[ "$term" == toolong ]]; then glob_refuse ls-out-of-time "the command" "too much to check; split it, or write a long text to a file first"; continue; fi
    # Text some shells read otherwise (tokenize's doubt, #780).
    if [[ "$term" == badsub ]]; then glob_refuse ls-subst "the command" "$rest: the shells do not all read what follows alike"; continue; fi
    # Pattern words: [[ ]] is a keyword in bash and zsh alone, and fish runs what a ( ) holds.
    if [[ "$term" == pat ]]; then
      case "$ari_sh:$rest" in no:*) ;; *:p) pat_grp=yes ;; yes:* | exp:w) pat_at=yes ;; esac
      continue
    fi
    if [[ "$term" == mark || "$term" == cont ]]; then
      if ((cursub > 0)); then
        hold="$pipe_at$US$cur$US$cwd_lost$US$cdepth$US$ch_cd$US$ch_any$US$ch_or$US$ch_exit$US$ch_pipe$US$func_seen$US$fs_calm$US${dstack[*]:-}$US${sv_cur[*]:-}$US${sv_lost[*]:-}$US${sv_ch[*]:-}"$'\036'
        if [[ $'\036'"${seen[rest]:-}" == *$'\036'"$hold"* ]]; then pc=$end subn[cursub]=9; continue; fi
        seen[rest]="${seen[rest]:-}$hold"
      fi
      [[ $term == mark ]] || pc=${mark[rest]}
      continue
    fi
    if [[ "$term" == subid ]]; then
      cursub=0 pipe_at=-1 ari_at=-1
      loop_end; lo_at=-1
      while ((next < ${#at[@]})) && [[ -z "${todo[next]:-}" ]]; do next=$((next + 1)); done
      [[ -z "${todo[next]:-}" ]] || cursub=$next
      if ((cursub > 0)); then
        # A substitution runs where the command holding it stands, in a subshell of its own.
        hold=${todo[cursub]%%$'\036'*} todo[cursub]=${todo[cursub]#*$'\036'}
        [[ "$hold" == no* ]] || pipe_at=${#sv_cur[@]}
        hold=${hold#*$US}; cur=${hold%%$US*} cwd_lost=${hold#*$US}
      else
        # One that no command holds is judged where the last one stood.
        while [[ -n "${was[free]:-}" ]]; do free=$((free + 1)); done
        [[ -n "${at[free]:-}" ]] || break
        cursub=$free was[free]=x
      fi
      pc=${at[cursub]} subn[cursub]=0
      grp=() dstack=() cdepth=0 fs_calm=no prev_paren="" ch_cd="" ch_any="" ch_or=no ch_exit=no ch_pipe=no
      continue
    fi
    if [[ "$term" == paren ]]; then
      # A ( or ) the shell reads (a subshell, function, array, case pattern; not one in quotes, a
      # comment or a heredoc body) ends the straight-line prefix (record_vars).
      ((cursub > 0)) || prefix_ok=no straight=no loose=no
      if [[ "$rest" == "(" ]]; then
        scope_push; prev_paren="("
        # A `<(...)` starts before the redirections after it: they are not its own.
        if [[ "$last_words" =~ ${OP}[0-9]*[\<\>]$US?$ ]]; then grp+=("(:999999:999999"); else grp_open "("; fi
        if ((arr_at >= 0)) && [[ "$last_words" =~ (${OP}[0-9]*[\<\>]$US?|(^|$US)=)$ ]]; then arr_sv+=("${#sv_cur[@]}:$arr_at") arr_at=-1; fi
        if ((arr_at < 0)) && [[ "$last_words" =~ (^|$US)[A-Za-z_][A-Za-z0-9_]*\+?=$ ]]; then arr_at=${#sv_cur[@]}; fi
        case "$ari_sh:$tok_x" in yes:[ae] | exp:e) ((ari_at >= 0)) || ari_at=${#sv_cur[@]} ;; esac
        last_words=""
      elif [[ "$tok_x" == p && $ari_sh != no ]]; then
        # The ) of a case pattern closes nothing: a branch starts. A subshell's cwd holds in it where it
        # is sure (sv_keep: it was, at an earlier pattern, so one lost since stays lost). One that was
        # never sure is taken back, or `(cd $d && case $x in a) rm -rf build;; esac)` would be refused.
        hold=$((${#sv_cur[@]} - 1))
        if ((hold >= 0)); then
          if [[ -z "$cwd_lost$ch_cd" ]]; then sv_keep[hold]=yes; elif [[ ${sv_keep[hold]} == no ]]; then scope_pop; fi
        fi
        grp_none; prev_paren=")"
      else
        if ((arr_at == ${#sv_cur[@]})); then arr_at=-1; fi
        if ((${#arr_sv[@]})); then
          hold=${arr_sv[${#arr_sv[@]} - 1]}
          if [[ "${hold%%:*}" == "${#sv_cur[@]}" ]]; then arr_at=${hold#*:}; unset "arr_sv[${#arr_sv[@]} - 1]"; fi
        fi
        if ((ari_at == ${#sv_cur[@]})); then ari_at=-1; fi
        grp_pop "("
        # `name()`: a function definition, whose body runs only when it is called.
        [[ "$prev_paren" != "(" ]] || func_seen=yes
        scope_pop; prev_paren=")"
      fi
      continue
    fi
    [[ "$prev_paren" == ")" ]] || grp_none
    prev_paren=""
    if [[ "$term" == op ]]; then
      list_end "$rest" ""
      ((cursub > 0)) || mk_step "$rest"
      ((cursub > 0)) || prev_term=$rest
      pipe_mark "$rest"
      continue
    fi
    IFS=$US read -r -a toks <<<"$rest"
    ((${#toks[@]})) || continue
    last_words=$rest
    # After a `||` that follows an unsure cd, this runs only when something failed, perhaps the cd.
    if [[ $ch_or == yes ]]; then
      ch_or=no
      if [[ "${toks[0]}" == exit || "${toks[0]}" == return ]] && ((${#toks[@]} <= 2)); then ch_exit=yes
      else lose_cd; ch_cd=""; fi
    fi
    # A body's `do` comes before its first command's own assignments and reads.
    if [[ "${toks[0]}" == "do" && $lo_on == no ]] && ((lo_at >= 0 && cdepth == lo_at + 1)); then loop_only; fi
    [[ $lo_on == yes ]] || lo_at=-1
    hold=${#may_n[@]}
    note_loop "${toks[@]}"
    ((arr_at >= 0)) || [[ $pat_at$pat_grp == *yes* ]] || grp_words "${toks[@]}"
    pat_grp=no
    # Compound commands: a cd in a body (after then, do, else, a case pattern) may not run.
    cd_ctx=$cdepth
    for t in "${toks[@]}"; do
      case "$t" in
        if | while | until) cdepth=$((cdepth + 1)); [[ $t == if ]] || loops=$((loops + 1)) ;;
        else | elif) ((cursub > 0)) || mk_drop $((cdepth - 1)) ;;
        then | do | '!') ;;
        '{' | '}') ((cursub > 0)) || loose=no ;;
        # zsh's repeat N do ... done may run its body no times: nothing after it is straight.
        repeat | foreach | coproc | always) ((cursub > 0)) || loose=no straight=no; break ;;
        fi | done | 'esac') ((cdepth == 0)) || cdepth=$((cdepth - 1)); [[ "$t" != "done" || $loops == 0 ]] || loops=$((loops - 1))
          ((cdepth > lo_at)) || loop_end ;;
        for | select | case)
          # Only a loop whose every word the hook recorded (note_loop, may_set).
          hold=$((${#may_n[@]} - hold))
          if [[ $t == for && $lo_on == no ]] && ((hold > 0 && ${#toks[@]} >= hold + 3)) && [[ "${toks[${#toks[@]}-hold-3]}" == for ]]; then
            lo_at=$cdepth lo_n=$((${#may_n[@]} - hold)) lo_nm=${may_n[${#may_n[@]}-1]}
          fi
          cdepth=$((cdepth + 1)); [[ $t == case ]] || loops=$((loops + 1)); break ;;
        *) break ;;
      esac
    done
    in_pipe=no
    ((pipe_at < 0)) || in_pipe=yes
    head_word "${toks[@]}"
    ((cursub > 0 || depth > 0)) || ! shifts "$cw" || shifty=yes
    if [[ -z "$cwd_lost" ]]; then here=("$cur"); else here=(${may[@]+"${may[@]}"}); fi
    worlds=()
    if [[ -n "$cwd_lost" ]] && ((${#may[@]})) && may_ok; then
      # An assignment is recorded once, and a cd moves the shell: both as after any lost cwd.
      case "$cw" in "" | cd | pushd | popd | export | declare | typeset | local | readonly) ;; *) worlds=("${may[@]}") ;; esac
    fi
    for id in ${cmd_subs//,/ }; do
      for q in "${worlds[@]:-}"; do
        if [[ -n "$q" ]]; then hold=$in_pipe$US$q$US$'\036'; else hold=$in_pipe$US$cur$US$cwd_lost$'\036'; fi
        [[ $'\036'"${was[id]:-}" != *$'\036'"$hold"* ]] || continue
        was[id]="${was[id]:-}$hold" todo[id]="${todo[id]:-}$hold"
        ((id >= next)) || next=$id
      done
    done
    if ((cursub > 0)); then subn[cursub]=$((${subn[cursub]:-0} + 1)); subtoks[cursub]=$rest; fi
    inert=no
    local is_cd=no
    if ((cursub == 0 && ${#toks[@]} == 2)) && [[ "${toks[0]}" == cd && "${toks[1]}" != -* && "$term" =~ ^(\;|nl|\&\&|end)$ ]] &&
      [[ "$prev_term" != "|" && "$prev_term" != "||" && ( "$prev_term" != "&&" || $prev_cd == yes ) ]] &&
      expand "${toks[1]}" "$cur" lex >/dev/null; then inert=yes is_cd=yes; fi
    plain=yes calm=no cd_moved="" cd_unsure="" mk_new=()
    if ((${#worlds[@]})); then may_judge
    else analyze_simple "$term" "$cur" "$depth" "${toks[@]}"; fi
    pat_at=no
    [[ -z "$cd_moved" ]] || may_cd
    ((cursub > 0)) || mk_step "$term" "${toks[@]}"
    if ((cursub == 0)); then
      for t in "${toks[@]}"; do
        [[ ! "$t" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue
        [[ "$t" =~ ^$re_noset$ ]] || lits_sure=no
        break
      done
    fi
    pipe_mark "$term"
    # A substitution in it runs (later in this loop) before the command: it may change the tree.
    [[ $calm == yes && -z "$cmd_subs" ]] || fs_calm=no
    [[ -z "$cd_unsure" ]] || { ch_cd=$cd_unsure; ch_exit=no; }
    list_end "$term" "$cd_moved"
    ((cursub > 0)) || [[ $inert == yes ]] || prefix_ok=no
    if ((cursub == 0)); then
      [[ $plain == yes && "$term" =~ ^(\;|nl|end)$ ]] || straight=no
      prev_term=$term prev_cd=$is_cd last_term=$term
    fi
  done
  for q in ${quiet_kills[@]+"${quiet_kills[@]}"}; do quiet_kill "${q%%$'\036'*}" "${q#*$'\036'}"; done
  for q in ${ev_subs[@]+"${ev_subs[@]}"}; do eval_sub "$q"; done
  # A recorded name the command may set again, unseen (vars_set), where the line writes, deletes or
  # names a command by one (lit_used).
  if ((depth == 0)) && [[ $line_dw$lit_used == *yes* ]]; then
    hold=" "
    for q in ${var_names[@]+"${var_names[@]}"}; do
      [[ "$hold" == *" $q "* || ("$text" != *"\$$q"* && "$text" != *"\${$q"*) ]] || hold+="$q "
    done
    # shellcheck disable=SC2086
    vars_set $hold
    for q in $vset; do glob_refuse ls-vars-moved "\$$q" "the command may set $q again, so the hook cannot tell what it holds; spell the value out"; done
  fi
  if [[ $saw_kill == yes && $saw_pidsrc == yes ]]; then
    deny ls-kill-search "kill fed by a process search (pgrep/pidof/lsof/ps): kill only PIDs you recorded at start"
  fi
}
# made_ok DIR: an earlier mkdir in this text makes DIR (it is DIR, or with -p below DIR), and can:
# its parent (with -p, its nearest existing ancestor) is a writable directory (#385).
made_ok() {
  local m p d e
  for m in ${made[@]+"${made[@]}"}; do
    p=${m%%:*} d=${m#*:}
    [[ "$1" == "$d" ]] || { [[ $p == p ]] && inside "$d" "$1"; } || continue
    if [[ $p == p ]]; then
      e=$d
      while [[ ! -e "$e" && "$e" == /*/* ]]; do e=${e%/*}; done
    else e=${d%/*} e=${e:-/}; fi
    [[ -d "$e" && -w "$e" ]] && return 0
  done
  return 1
}
# mk_step TERM [WORD...]: records what the command WORD... (none: an operator after a `)`), ended by
# TERM, means for the directories earlier mkdirs make (#902; analyze's dynamic scope). A mkdir counts
# only where the shell is sure to run it: not in a pipeline, a function, near a parenthesis or a brace
# group, or after a `||`. Its state: set, its list has ended; on, its list goes on; and, it ran only if
# an earlier command of the list succeeded, so it holds up to the list's end; off, after `||`, where
# it may have failed. All end with the compound command's body they stand in.
mk_step() {
  local t=$1 k c="" p=no d w; shift
  # In a subshell the operators belong to its own lists.
  ((${#sv_cur[@]} == 0)) || return 0
  while [[ "${1:-}" =~ ^(if|then|else|elif|do)$ ]]; do shift; done
  if (($#)); then c=$1; shift; fi
  case "$c" in
    mkdir)
      if [[ $loose == yes && $func_seen == no && $in_pipe == no && "$t" != "|" ]]; then
        for d in ${mk_new[@]+"${mk_new[@]}"}; do
          mk_d+=("$d") mk_l+=("$cdepth")
          if [[ ${mk_ch[cdepth]:-yes} == yes ]]; then mk_s+=(on); else mk_s+=(and); fi
          p=${d%%:*}
        done
      fi ;;
    cd) [[ -n "$cd_unsure$cwd_lost" ]] || p=p ;;
    # `[ -d DIR ] || mkdir DIR`: with no DIR now, the mkdir runs.
    '[' | '[[' | test) [[ "$t" != '||' || "${1:-}" != -d ]] || ! d=$(expand "${2:-}" "$cur") || [[ -d "$d" ]] || p=or ;;
    rm | rmdir | unlink | mv)
      # `rm -rf DIR && mkdir DIR`: with -f, rm fails on no DIR that is missing. It refuses `.` and `..`.
      if [[ $c == rm && "${1:-}" =~ ^-(rf|fr|f)$ ]]; then
        p=p
        for w; do [[ "$w" != *. && "$w" != */ ]] || p=no; done
      fi
      while (($#)); do
        w=$1; shift
        # mv's last word is where it moves to.
        [[ $c != mv || $# -gt 0 ]] || break
        [[ "$w" != -* ]] && d=$(expand "$w" "$cur") || continue
        for ((k = 0; k < ${#mk_d[@]}; k++)); do
          # shellcheck disable=SC2053
          [[ "${mk_d[k]#*:}" != $d && "${mk_d[k]#*:}" != $d/* ]] || mk_s[k]=gone
        done
      done ;;
  esac
  case "$t" in
    '&&') [[ $p == p ]] || mk_ch[cdepth]=no ;;
    '||') [[ $p == or ]] || mk_ch[cdepth]=no ;;
    '|') ;;
    *) mk_ch[cdepth]=yes ;;
  esac
  mk_drop "$cdepth"
  for ((k = 0; k < ${#mk_d[@]}; k++)); do
    ((mk_l[k] == cdepth)) || continue
    case "$t:${mk_s[k]}" in
      '||:on') mk_s[k]=off ;;
      '||:and' | '&:on' | '&:and' | '&:off' | ';:and' | nl:and) mk_s[k]=gone ;;
      ';:on' | ';:off' | nl:on | nl:off) mk_s[k]='set' ;;
    esac
  done
}
# mk_drop LEVEL: the mkdirs in bodies deeper than LEVEL no longer count.
mk_drop() {
  local k
  for ((k = 0; k < ${#mk_d[@]}; k++)); do ((mk_l[k] <= $1)) || mk_s[k]=gone; done
}
# mk_dir DIR: DIR is not there yet, and an earlier mkdir is sure to have made it (mk_step) and can.
mk_dir() {
  local k d e
  [[ ${cursub:-1} == 0 && ! -e "$1" && ! -L "$1" ]] || return 1
  for ((k = 0; k < ${#mk_d[@]}; k++)); do
    d=${mk_d[k]#*:}
    case "${mk_s[k]}" in gone | off) continue ;; esac
    if [[ ${mk_d[k]} == p:* ]]; then
      [[ "$1" == "$d" ]] || inside "$d" "$1" || continue
      e=$d
      while [[ ! -e "$e" && "$e" == /*/* ]]; do e=${e%/*}; done
    else
      [[ "$1" == "$d" ]] || continue
      e=${d%/*} e=${e:-/}
      ! mk_dir "$e" || return 0
    fi
    [[ ! -d "$e" || ! -w "$e" ]] || return 0
  done
  return 1
}
# grp_open KIND: a group opens (analyze's grp): KIND is (, {, if, case, or do for any loop.
grp_open() { grp+=("$1:${#rd_sh[@]}:${#dest[@]}"); }
# grp_none: no group closed just now, so a redirection here covers no earlier command (grp_rd, grp_ds).
grp_none() { grp_rd=${#rd_sh[@]} grp_ds=${#dest[@]}; }
# grp_pop KIND: the innermost open KIND closed: what it started with goes to grp_rd and grp_ds; all of
# the line when the hook lost count. Groups in it that no word closed (zsh's short forms) go with it.
# Only a ) closes a (: another closing word looks no further out than its own subshell.
grp_pop() {
  local k t
  grp_rd=0 grp_ds=0
  for ((k = ${#grp[@]} - 1; k >= 0; k--)); do
    if [[ "${grp[k]%%:*}" == "$1" ]]; then
      t=${grp[k]#*:} grp_rd=${t%%:*} grp_ds=${t#*:}
      for ((t = ${#grp[@]} - 1; t >= k; t--)); do unset "grp[t]"; done
      return 0
    fi
    [[ "${grp[k]}" != "("* ]] || return 0
  done
}
# grp_words WORD...: opens and closes the groups a command's leading keywords do.
grp_words() {
  local t
  while (($#)); do
    t=$1; shift
    case "$t" in
      if | '{') grp_open "$t" ;;
      while | until) grp_open 'do' ;;
      for | select | foreach) grp_open 'do'; return 0 ;;
      # zsh's repeat COUNT do ... done.
      repeat) grp_open 'do'; (($# == 0)) || shift ;;
      case) grp_open case; return 0 ;;
      then | do | else | elif | '!' | always) ;;
      time) [[ "${1:-}" != -p ]] || shift ;;
      function) (($# == 0)) || shift ;;
      coproc)
        # `coproc NAME {`: a name may come first.
        if [[ ! "${1:-}" =~ ^(\{|if|while|until|for|select|case)$ && "${2:-}" =~ ^(\{|if|while|until|for|select|case)$ ]]; then shift; fi ;;
      '}') grp_pop '{' ;;
      fi) grp_pop if ;;
      'done') grp_pop 'do' ;;
      'esac') grp_pop case ;;
      *) return 0 ;;
    esac
  done
}
# pipe_mark TERM: a `|` starts feeding the commands after it (pipe_at, analyze's dynamic scope); a
# list operator at or above that nesting level ends it (#594).
pipe_mark() {
  local nest=$((${#sv_cur[@]} + cdepth))
  if [[ "$1" == "|" ]]; then pipe_at=$nest
  elif ((pipe_at >= 0 && nest <= pipe_at)) && [[ "$1" =~ ^(\;|nl|\&|\&\&|\|\||end)$ ]]; then pipe_at=-1; fi
}
# lose LABEL [WHY]: the cwd is unknown from here on, after the command LABEL (lost_why).
lose() { cwd_lost="\`$1\`${2:+ ($2)}"; may=(); }
# lose_cd: the cd ch_cd may not have run. The shell is where the list's cds lead or where it was
# before them, when the hook followed each of them (may, #699), at most four directories.
lose_cd() {
  local d e
  lose "$ch_cd" "it may not have run: chain it with && or use an absolute path"
  [[ $may_bad == no && ${#may_to[@]} != 0 && ${#may_from[@]} != 0 ]] || return 0
  for d in "${may_to[@]}" "${may_from[@]}"; do
    for e in ${may[@]+"${may[@]}"}; do [[ "$d" != "$e" ]] || continue 2; done
    may+=("$d")
  done
  ((${#may[@]} <= 4)) || may=()
}
# may_ok: the hook sees all that could move the shell here: at the top level of the command, outside
# every compound command (a loop's body runs again from where its last pass ended), with no
# parenthesis, brace group, function or unseen code before it.
may_ok() { [[ $cursub == 0 && $depth == 0 && $cdepth == 0 && $cd_ctx == 0 && $loose == yes && $func_seen == no && $shifty == no ]]; }
# may_cd: the command just judged moved the shell. One that is only `cd ABS` (also ~, $HOME or a
# recorded $NAME) adds where it leads; after any other the list's directories are not known. Nor are
# they when an earlier command could have made ABS a symlink, but for git and a work tree's top.
may_cd() {
  local followed=no
  may=()
  if ((${#may_to[@]} == 0)); then may_from=(${here[@]+"${here[@]}"}); fi
  if [[ "${toks[0]}" == cd && ${#toks[@]} == 2 && -z "$cwd_lost" ]] && may_ok; then
    # shellcheck disable=SC2088 # the word's own text: an unquoted ~ (a quoted one is marked)
    case "${toks[1]}" in /* | '~' | '~/'* | '$'*) followed=yes ;; esac
  fi
  [[ -z "$link_maker" || ( $link_maker == git && -e "$cur/.git" ) ]] || followed=no
  if [[ $followed == yes ]]; then may_to=("$cur" ${may_to[@]+"${may_to[@]}"}); else may_bad=yes; fi
}
# may_judge: analyze_simple of the current command in each directory of worlds, until one denies it.
# A refusal in any but the first names the directory. A command that moved the shell all the same (a
# cd behind a wrapper) loses the cwd.
may_judge() {
  local d den wcur=$cur wlost=$cwd_lost wplain=yes wcalm=yes wmoved="" wx=$tok_x
  for d in "${worlds[@]}"; do
    cur=$d cwd_lost="" tok_x=$wx plain=yes calm=no cd_moved="" mk_new=() den=$denies
    analyze_simple "$term" "$d" "$depth" "${toks[@]}"
    [[ $plain == yes ]] || wplain=no
    [[ $calm == yes ]] || wcalm=no
    [[ -z "$cd_moved" ]] || wmoved=$cd_moved
    [[ "$denies" == "$den" ]] || break
    may_note=" (judged where the shell also may be, as $wlost)"
  done
  may_note="" cur=$wcur cwd_lost=$wlost plain=$wplain calm=$wcalm cd_moved=$wmoved cd_unsure=""
  if [[ -n "$wmoved" ]]; then lose "$wmoved"; plain=no inert=no dstack=(A); fi
  # Which directory it removed is not known, so no earlier mkdir's is sure to be there still.
  case "$cw" in rm | rmdir | unlink | mv) mk_d=() mk_l=() mk_s=() made=() ;; esac
}
# head_word WORD...: sets cw to the command word, past keywords, assignments, redirections and the
# prefixes that run a builtin in this shell; empty when there is none.
head_word() {
  cw=""
  while (($#)); do
    unmark "$1"
    case "$um" in
      "$OP"*) shift ;;
      if | then | elif | else | do | while | until | '!' | '{' | '}' | time | builtin | command | exec | noglob | nocorrect | - | -[a-zA-Z] | --) ;;
      *) [[ "$um" =~ ^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?= ]] || { cw=$um; return 0; } ;;
    esac
    (($# == 0)) || shift
  done
}
# shifts WORD: a command named WORD may move the shell with no cd the hook sees: it runs code in this
# shell, now or later, changes what a name means, is itself a directory (zsh's AUTO_CD), or is zsh's
# other name for cd.
shifts() {
  case "$1" in
    . | .. | */ | chdir | eval | source | trap | alias | autoload | emulate | enable | disable | function | functions | mapfile | readarray | \
      setopt | unsetopt | shopt | sched | zmodload | zle | add-zsh-hook | coproc | \
      *'$'* | *'`'* | *'*'* | *'?'* | *'['* | *'{'* | *'~'* | *'('*) [[ "$1" != "[" && "$1" != "[[" ]] ;;
    */*) [[ -d "$1" || ( "$1" != /* && -d "$cur/$1" ) ]] ;;
    *) return 1 ;;
  esac
}
# list_end TERM MOVED: the list operator TERM after a command (MOVED: the cd, pushd or popd it was)
# or a subshell, for analyze's cwd tracking (#385).
list_end() {
  [[ -z "$2" ]] || ch_any=$2
  if [[ -n "$2" ]] && [[ $ch_pipe == yes || "$1" == "|" ]]; then lose "$2" "in a pipeline: zsh runs its last part in this shell, bash none"; may_bad=yes; fi
  ch_pipe=no
  case "$1" in
    '&&' | sub) ;;
    '||') [[ -z "$ch_cd" ]] || ch_or=yes ;;
    '|') ch_pipe=yes ;;
    *)
      if [[ "$1" == "&" && -n "$ch_any" ]]; then lose "$ch_any" "in a backgrounded list"
      elif [[ -n "$ch_cd" && $ch_exit == no ]]; then lose_cd; fi
      ch_cd="" ch_any="" ch_or=no ch_exit=no may_to=() may_from=() may_bad=no ;;
  esac
}
# scope_push / scope_pop: a subshell's `(` saves the cwd state and the list state; its `)` restores
# them. analyze calls neither for the `)` of a case pattern, but where the cwd is unsure.
scope_push() {
  sv_cur+=("$cur") sv_lost+=("$cwd_lost") sv_ch+=("$ch_cd$US$ch_any$US$ch_or$US$ch_exit$US$ch_pipe") sv_n+=("${#dstack[@]}") sv_keep+=(no)
  sv_stk+=(${dstack[@]+"${dstack[@]}"})
  ch_cd="" ch_any="" ch_or=no ch_exit=no ch_pipe=no
}
scope_pop() {
  local k=$((${#sv_cur[@]} - 1)) n m f
  ((k >= 0)) || return 0
  cur=${sv_cur[k]} cwd_lost=${sv_lost[k]} n=${sv_n[k]}
  IFS=$US read -r ch_cd ch_any ch_or ch_exit ch_pipe <<<"${sv_ch[k]}"
  [[ -n "$ch_or" ]] || ch_or=no
  [[ -n "$ch_exit" ]] || ch_exit=no
  [[ -n "$ch_pipe" ]] || ch_pipe=no
  dstack=()
  m=$((${#sv_stk[@]} - n))
  for ((f = m; f < ${#sv_stk[@]}; f++)); do dstack+=("${sv_stk[f]}"); done
  for ((f = ${#sv_stk[@]} - 1; f >= m; f--)); do unset 'sv_stk[f]'; done
  unset 'sv_cur[k]' 'sv_lost[k]' 'sv_ch[k]' 'sv_n[k]' 'sv_keep[k]'
}

# group_silenced FROM: a group, a loop, sh -c or eval was silenced (or, after `exec 2>/dev/null`, the
# rest of the line): a destructive command in it (dest, from FROM on) is asked as one silenced itself,
# but an rm of paths a silenced rm may take (quiet_ok) (#768).
dest=()
group_silenced() {
  local k t q fs=()
  for ((k = $1; k < ${#dest[@]}; k++)); do
    q=no
    if [[ "${dest[k]}" == "rm$US"* ]]; then
      q=yes
      IFS=$US read -r -a fs <<<"${dest[k]#*"$US"}" || true
      for t in ${fs[@]+"${fs[@]}"}; do if ! quiet_ok "$t"; then q=no; break; fi; done
    fi
    [[ $q == no ]] || continue
    ask ls-silenced "silenced destructive command (${dest[k]%%"$US"*} ... in a group, a shell or a line sent to /dev/null): $quiet_fix"
    return 0
  done
}
# quiet_kill BASE IDS: a `kill $(cat PIDFILE) 2>/dev/null` (substitution IDS, cwd BASE). Silence
# hides only "no such process" when every PID comes from a pidfile the hook has read: each
# substitution is exactly `cat FILE` or `<FILE` (its own 2>/dev/null allowed), and FILE exists and
# holds only PIDs above 1 (0 is the caller's process group, 1 is init). Anything else is asked,
# naming a missing or malformed pidfile (a mistyped path is caught here, before the command runs).
# analyze_simple only sends a kill here when the file the hook reads is the file the shell will
# read: the kill is the command's first word at the top level (no sudo, env, bash -c or eval), its
# one redirection is 2>/dev/null, it is not piped, and only resolved `cd DIR` commands, other quiet
# kills and read-only commands precede it in the text (nothing that could write the pidfile or move
# the cwd).
# quiet_fix: the rewrite a silenced destructive command's ask names (#638; owner decision 2026-12-10:
# the ask stays, its reason says how to let a failure show).
quiet_fix="drop 2>/dev/null, >/dev/null or || true so a failure shows"
quiet_kill() {
  local base=$1 ids=$2 id st f path why=""
  for id in ${ids//,/ }; do
    st=()
    [[ "${subn[id]:-0}" != 1 ]] || IFS=$US read -r -a st <<<"${subtoks[id]}"
    if ((${#st[@]} == 4)) && [[ "${st[2]}" == "${OP}2>" && "${st[3]}" == /dev/null ]]; then st=("${st[0]}" "${st[1]}"); fi
    f=""
    if ((${#st[@]} == 2)) && [[ "${st[0]}" == cat || "${st[0]}" == "$OP<" ]] && [[ "${st[1]}" != -* ]]; then f=${st[1]}; fi
    if [[ -z "$f" ]] || ! path=$(expand "$f" "$base"); then why=$quiet_fix; break; fi
    if [[ ! -f "$path" || ! -r "$path" ]]; then why="pidfile $f not found ($path): fix the path, or $quiet_fix"; break; fi
    if ! awk '{ for (i = 1; i <= NF; i++) { n++; if ($i !~ /^[0-9]+$/ || $i + 0 < 2) bad = 1 } }
      END { exit (n && !bad) ? 0 : 1 }' "$path"; then
      why="pidfile $f ($path) does not hold only PIDs above 1: $quiet_fix"; break
    fi
  done
  [[ -z "$why" ]] || ask ls-silenced "silenced destructive command (kill ... >/dev/null): $why"
}

# record_vars TERM DEPTH NREDIR WORD...: record NAME=VALUE words whose value the hook can expand,
# when the command runs unconditionally in the top-level shell (straight, cursub and plain come from
# analyze by dynamic scope). Any other word, or an unexpandable value, records nothing for it.
# Past the straight prefix (loose, last_term, cdepth, in_pipe and func_seen from analyze), an
# assignment that starts a list, after `;` or a newline and outside every compound command,
# subshell, brace group and function, runs unconditionally too: recorded when nothing in the text
# can make data code (the G line of vars_mask is 0) and its value names no directory the cwd decides:
# an absolute path, ~ or $HOME (HOME never assigned), or a recorded $NAME.
# re_special: names bash or zsh sets, reads specially or keeps apart from an assignment's value
# (`RANDOM=/x; rm -rf $RANDOM` removes a number), never recorded (#637), and names a command sets
# without naming them (#645): zsh's MATCH, MBEGIN, MEND, match, mbegin, mend after [[ =~ ]] or
# pcre_match (`MATCH=<lane>/x; [[ / =~ / ]]; rm -rf $MATCH` removes /), REPLY and reply (read,
# select, zsh's glob qualifiers), OPTARG and OPTIND (getopts), MAPFILE (mapfile), COPROC, the
# window size, completion, readline and zsh's own ZSH_* and function-trace names. zsh ties each of
# CDPATH, FIGNORE, FPATH, MAILPATH, MANPATH, MODULE_PATH, PATH and PSVAR to a lowercase array
# (`zsh -fc 'print -l ${(k)parameters[(R)*tied*]}'`): setting either name rewrites the other
# (`MANPATH=<lane>/x; manpath=(~); rm -rf $MANPATH` removes ~). The array is never recorded; the
# scalar is, as any name, so `PATH=~; rm -rf $PATH` still denies, and a deletion through either
# name is refused when the command names the other too (tied_moved, #645 review 2).
re_special='(fignore|module_path|RANDOM|SRANDOM|SECONDS|EPOCHSECONDS|EPOCHREALTIME|LINENO|BASHPID|PPID|UID|EUID|GID|EGID|USERNAME|GROUPS|HISTCMD|SHLVL|BASH_[A-Z0-9_]*|BASHOPTS|SHELLOPTS|FUNCNAME|DIRSTACK|PIPESTATUS|_|HOME|PWD|OLDPWD|IFS|TMPDIR|ERRNO|TTYIDLE|argv|ARGC|status|pipestatus|path|cdpath|fpath|manpath|psvar|mailpath|MATCH|MBEGIN|MEND|match|mbegin|mend|REPLY|reply|OPTARG|OPTIND|OPTERR|MAPFILE|COPROC|COLUMNS|LINES|COMP_[A-Z0-9_]*|COMPREPLY|READLINE_[A-Z0-9_]*|ZSH_[A-Z0-9_]*|TRY_BLOCK_ERROR|TRY_BLOCK_INTERRUPT|funcstack|functrace|funcfiletrace|funcsourcetrace|zsh_eval_context|dirstack|signals|epochtime)'
record_vars() {
  local term=$1 d=$2 nr=$3 w v mode=straight; shift 3
  [[ $d == 0 && $cursub == 0 && $nr == 0 && "$term" =~ ^(\;|nl|\&\&|end)$ ]] || return 0
  if [[ $straight != yes ]]; then
    [[ $loose == yes && $func_seen == no && $cdepth == 0 && $in_pipe == no && "$last_term" =~ ^(\;|nl)?$ && "$vars_mask" == 0* ]] || return 0
    mode=loose
  fi
  for w in "$@"; do
    [[ "$w" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || return 0
  done
  for w in "$@"; do
    [[ "$w" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]
    local name=${BASH_REMATCH[1]} val=${BASH_REMATCH[2]}
    [[ -n "$val" && ! "$name" =~ ^$re_special$ ]] || continue
    if [[ $mode == loose ]]; then
      # shellcheck disable=SC2088 # the word's own text: an unquoted ~ (a quoted one is marked)
      case "$val" in
        /*) ;;
        '~' | '~/'* | '$HOME' | '$HOME/'* | '${HOME}' | '${HOME}/'*) [[ "$(bare_count HOME)" == 0 ]] || continue ;;
        '$'*) [[ "$val" =~ ^\$\{?([A-Za-z_][A-Za-z0-9_]*) && ! "${BASH_REMATCH[1]}" =~ ^(HOME|PWD|OLDPWD|TMPDIR)$ ]] || continue ;;
        *) continue ;;
      esac
    fi
    # A relative value stays relative: the shell resolves it where it is used, after any cd
    # (`X=../../m; cd sub && echo y > "$X"`). So does its spelling: `rm -r "$X"` with X=link/,
    # X=link/. or X=link/d/.. deletes what the link leads to, not the link (#490).
    if subst_word "$val" "$cur"; then v=$sw
    elif v=$(subst_var "$val"); then :
    else continue; fi
    # One written with a $ is no cd target (lit_dir, #699): it may be quoted (P='$HOME/x' names no
    # home), which its spelling does not show, or hold a $PWD from a cwd the hook lost.
    [[ "$val" != *'$'* ]] || vars_dollar+=" $name "
    # The value as written too, for a command word that names it (cmd_lit, #609).
    unmark "$val"
    var_names+=("$name") var_vals+=("$v") var_raw+=("$um")
  done
}

# sh_cidx WORD...: sets shc to the index of the script among a shell's arguments when it runs
# `-c SCRIPT`, else -1 (#515): its options come first (clusters, -o/+o OPT and -O/+O OPT taking the
# next word, --rcfile/--init-file FILE), up to `--` or `-`; the script is the first word after them.
# shmiss: yes when -c is given and no word is left to be its script (`xargs sh -c`, #890); a -c after
# a script file (`sh x.sh -c`) is the file's own argument.
shc=-1 shmiss=no
# re_take: a script runs a command that deletes or moves (rm, unlink, rmdir, mv, rsync, shred; #566).
re_take='(^|[^A-Za-z0-9_.-])g?(rm|unlink|rmdir|mv|rsync|shred)($|[^A-Za-z0-9_.-])'
# re_write: a script writes: a writing tool, sed or perl with -i, or a redirection (find_sh, xargs_sh).
re_write='(^|[^A-Za-z0-9_.-])g?(cp|ln|install|tee|touch|truncate|mkdir|dd|shred)($|[^A-Za-z0-9_.-])|(^|[^A-Za-z0-9_.-])g?(sed|perl)[[:space:]]([^;&|]*[[:space:]])?(-[A-Za-z]*i|--in-place)|>'
# re_find: a script runs find (or git), which can delete (-delete, -exec rm, git clean).
re_find='(^|[^A-Za-z0-9_.-])(g?find|bfs)($|[^A-Za-z0-9_.-])'
# xargs_sh TEXT: the script of `xargs ... sh -c TEXT` (#580), from analyze_simple (dynamic scope:
# xrepl base depth). Each reference to xargs's input (the -I/-i/--replace string; $0-$9, ${N}, $@,
# $*) is spelled xin, a path that is no path, and the script judged as sh -c alone judges it: a
# write or deletion that reaches xin (`find {} -delete`, `truncate -s0 "$1"`, `cp x {}`, `cd "$1" &&
# find . -delete`) is refused by judge_write / judge_delete. A script that may write (xin_mayw) and
# holds the input other than as a whole word (xin_inword) or passes it on through another
# expansion (a for loop's variable, ${1%.c}, $(...)), or whose replace string could be read as part
# of a command (anything but upper-case letters, digits and {}%@+:,./_), is refused unjudged:
# asked, denied in a lane (#580 review).
xin=/XARGS-INPUT
# xin_inword TEXT: TEXT (xin spelled in) holds xin other than as a whole shell word (`xin`,
# `"xin"`, `'xin'`): inside a longer word (`out/"$0"`, `{}.bak`, `x"$0"`), escaped (`\$0`, `a\ {}`),
# inside a quoted string with other words (`bash -c "find $0 -delete"`, `echo "{} $(date)"`), or
# anywhere in a script with a heredoc or here-string (<<), whose body a word scan cannot follow. A
# comment is skipped, as the shell skips it. $(, ${, $' and backquotes, whose quoting nests, are
# left to xargs_sh's expansion check. A quoted newline arrives as \035 (tokenize): a newline here.
# One awk pass over the characters: linear (#580 review).
xin_inword() {
  [[ "$1" == *"$xin"* ]] || return 1
  # awk reads it as one record: a \001 in it would split it, so it fails closed.
  [[ "$1" != *'<<'* && "$1" != *$'\001'* ]] || return 0
  LC_ALL=C awk -v X="$xin" 'BEGIN { RS = "\001"; q = sprintf("%c", 39) }
    function done_(e) { if (st) { w = substr($0, st, e - st); st = 0
        if (index(w, X) && w != X && w != "\"" X "\"" && w != q X q) { bad = 1 } } }
    { n = split($0, c, ""); st = 0; s = ""
      for (i = 1; i <= n; i++) { ch = c[i]
        if (s == q) { if (ch == q) s = ""; continue }
        if (ch == "\\") { if (!st) st = i; i++; continue }
        if (s == "\"") { if (ch == "\"") s = ""; continue }
        if (ch ~ /[ \t\n\035;&|()<>]/) { done_(i); continue }
        if (ch == "#" && !st) { while (i < n && c[i + 1] !~ /[\n\035]/) i++; continue }
        if (!st) st = i
        if (ch == q || ch == "\"") s = ch
      }
      done_(n + 1) }
    END { exit bad ? 0 : 1 }' <<<"$1"
}
# xin_mayw TEXT: the script TEXT may write or delete, by a token scan independent of command
# position (#580 review): its quotes and backslashes dropped, split at blanks, operators, =, a
# backquote, braces and commas, each token's last path part is a writing or deleting tool, an
# interpreter, a shell, eval, exec, source (or `.` as a command), xargs or function; or find with
# -delete, -exec, -ok or -fprint; or git with a subcommand that rewrites a tree or writes a file;
# or a GIT_* token; or a redirect to anything but /dev/null or an fd (`>&2`, `2>&1`); or a
# `name()` definition. Fails closed: `sed` and `awk` count whatever their script. \035 (a quoted
# newline, tokenize) is a newline.
xin_mayw() {
  [[ "$1" != *$'\001'* ]] || return 0
  LC_ALL=C awk 'BEGIN { RS = "\001"
      split("rm rmdir unlink mv cp ln install dd tee truncate shred rsync mkfifo mknod link chmod chown chgrp chflags touch tar bsdtar unzip ditto cpio pax curl wget sort patch split csplit gzip gunzip bzip2 bunzip2 xz unxz zstd zip mktemp ed ex vi vim nvim emacs scp sftp srm sed perl python python2 python3 ruby node nodejs deno bun php lua tclsh expect pwsh osascript awk mawk nawk sh bash zsh dash ksh mksh fish csh tcsh busybox toybox eval exec source xargs time function", t1, " ")
      for (k in t1) W[t1[k]] = 1
      split("-delete -rm -exec -execdir -ok -okdir -fprint -fprint0 -fprintf -fls", t2, " ")
      for (k in t2) F[t2[k]] = 1
      split("clean reset checkout restore stash switch rm mv apply am rebase merge pull worktree clone init archive format-patch bundle config notes update-ref update-index read-tree checkout-index cherry-pick revert submodule sparse-checkout filter-branch gc prune --output", t3, " ")
      for (k in t3) G[t3[k]] = 1 }
    { s = $0; gsub(/["\047\\]/, "", s)
      if (s ~ /[A-Za-z_][A-Za-z0-9_.:-]*[ \t]*\([ \t]*\)/) exit 0
      if (s ~ /(^|[;&|(){}`\n\035]|then|do|else)[ \t]*\.[ \t\n\035]/) exit 0
      r = s
      gsub(/(&|[0-9]*)>>?\|?[ \t]*\/dev\/(null|stdout|stderr)([ \t\n\035;&|)]|$)/, " ", r)
      gsub(/[0-9]*>&([0-9]+-?|-)/, " ", r)
      if (index(r, ">")) exit 0
      n = split(s, tk, /[ \t\n\035;&|()<>=`{},]+/)
      for (i = 1; i <= n; i++) { t = tk[i]; sub(/.*\//, "", t)
        if (t ~ /^GIT_/) exit 0
        if (t in W || (t ~ /^g/ && substr(t, 2) in W)) exit 0
        if (t == "find" || t == "gfind" || t == "bfs") fd = 1
        if (t in F) fa = 1
        if (t == "git") gt = 1
        if (t in G) ga = 1 }
      if ((fd && fa) || (gt && ga)) exit 0
      exit 1 }' <<<"$1"
}
xargs_sh() {
  local t=$1 k v
  [[ "$t" == *'$'* || ( -n "$xrepl" && "$t" == *"$xrepl"* ) ]] || return 1
  if [[ -n "$xrepl" && "$t" == *"$xrepl"* ]]; then
    if [[ ! "$xrepl" =~ ^[A-Z0-9{}%@+:,./_]+$ ]]; then
      glob_refuse ls-xargs-repl "xargs -I $xrepl sh -c" "the hook cannot tell the replace string from the script's own words; use -I {}"; return 0
    fi
    t=${t//"$xrepl"/$xin}
  fi
  for ((k = 9; k >= 0; k--)); do t=${t//"\${$k}"/$xin} t=${t//"\$$k"/$xin}; done
  t=${t//'${@}'/$xin} t=${t//'${*}'/$xin} t=${t//'$@'/$xin} t=${t//'$*'/$xin}
  # The input anywhere but as a whole word, in a script that may write: refused (#580 review).
  local mw=no
  if xin_mayw "$1"; then mw=yes; fi
  if [[ $mw == yes ]] && xin_inword "$t"; then
    glob_refuse ls-xargs-sh-inword "xargs sh -c" "its script holds xargs's input inside a longer word (out/\"\$0\", src/{}, an escaped \\\$0, a nested string) and may delete or write, a path the hook cannot spell out; pass the input as a whole word"; return 0
  fi
  v=$t
  for k in '$HOME' '${HOME}' '$PWD' '${PWD}' '$TMPDIR' '${TMPDIR}' '$#' '${#}' '$?' '$$' '$!' '$-'; do v=${v//"$k"/}; done
  if [[ $mw == yes ]] && [[ "$v" == *'$'* || "$v" == *'`'* ]]; then
    glob_refuse ls-xargs-sh-pass "xargs sh -c" "its script passes xargs's input on through an expansion the hook cannot follow (a for loop's variable, \${1%...}, \$(...)); list the paths and name them"; return 0
  fi
  xin_data
  analyze "$t" "$base" $((depth + 1))
}
# xin_data: in xargs_sh's script (t), a word that starts with the input where the shell reads data,
# not a command, gets a `:` before it, so analyze, which reads the word after a `(`, `&&`, `|` or
# newline as a command, judges it as an argument (#890 review). Data is what lies in an array
# (`a=( )`), `$(( ))`, a case pattern, and `(( ))` or `[[ ]]`, which sh and dash may run as commands
# and so are none there. A `$( )`, `<( )` or backquote inside one is a command again. A stack of what
# is open, one pass over the characters. As it is: a script with a heredoc, and fish's, whose
# ( ) runs a command. `((` is arithmetic only when its parens close together, as bash reads it.
xin_data() {
  local d ext=1
  case "${c:-}" in fish) return 0 ;; sh | dash) ext=0 ;; esac
  [[ "$t" == *"$xin"* && "$t" != *$'\001'* ]] || return 0
  [[ "$t" == *'('* || "$t" == *'[['* || "$t" == *case* ]] || return 0
  d=$(LC_ALL=C awk -v X="$xin" -v EXT="$ext" 'BEGIN { RS = "\001"; Q = sprintf("%c", 39); L = length(X) }
    # Frames: C commands, K case (st: w its word, p a pattern, b a body), A array, M arithmetic,
    # T [[ ]], G parens in data, P ${ }, D double quotes. cp: a command may start here.
    function push(t, closer) { sp++; ty[sp] = t; cl[sp] = closer; st[sp] = ""; inw[sp] = 0; wd[sp] = ""; cp[sp] = 1; last[sp] = ""; cnt[sp] = 0; ps[sp] = 0; op[sp] = 0 }
    function put(x) { o[++no] = x }
    function cmds() { return ty[sp] == "C" || (ty[sp] == "K" && st[sp] == "b") }
    function data() { return ty[sp] ~ /[AMTG]/ || (ty[sp] == "K" && st[sp] == "p") }
    function startw(x) {
      if (inw[sp]) return
      inw[sp] = 1; wd[sp] = ""
      if (data() && (substr(s, i, L) == X || ((c[i] == Q || c[i] == "\"") && substr(s, i + 1, L) == X))) put(": ")
    }
    function endw(   w) {
      if (!inw[sp]) return
      inw[sp] = 0; w = wd[sp]
      if (cmds()) {
        last[sp] = w
        if (!cp[sp] || w ~ /^(then|do|else|elif|if|while|until|!|[{]|time)$/) return
        cp[sp] = 0
        if (w == "case") { push("K", ""); st[sp] = "w" }
        else if (w == "esac" && ty[sp] == "K") sp--
        else if (w == "[[" && EXT) push("T", "")
      } else if (ty[sp] == "K" && st[sp] == "w") { if (++cnt[sp] > 1 && w == "in") { st[sp] = "p"; ps[sp] = 1 } }
      else if (ty[sp] == "K") { if (ps[sp] && !op[sp] && w == "esac") sp--; else ps[sp] = 0 }
      else if (ty[sp] == "T" && w == "]]") sp--
    }
    # The parens opened by (( close together: arithmetic, not a subshell in a subshell.
    function arith(k,   d, q) {
      for (; k <= n; k++) {
        if (c[k] == "\\" && q != Q) { k++; continue }
        if (q != "") { if (c[k] == q) q = ""; continue }
        if (c[k] == Q || c[k] == "\"") q = c[k]
        else if (c[k] == "(") d++
        else if (c[k] == ")" && d-- == 0) return c[k + 1] == ")"
      }
      return 0
    }
    { s = $0; n = split(s, c, ""); sp = 0; push("C", "")
      for (i = 1; i <= n; i++) {
        ch = c[i]; nx = c[i + 1]
        if (ch == "\\") { if (nx !~ /[\n\035]/) { startw(); wd[sp] = wd[sp] ch } put(ch nx); i++; continue }
        if (ch == "$" && nx == "(") {
          startw(); wd[sp] = wd[sp] ch
          if (c[i + 2] == "(" && arith(i + 3)) { push("M", ""); put("$(("); i += 2 } else { push("C", ")"); put("$("); i++ }
          continue }
        if (ch == "$" && nx == "{") { startw(); wd[sp] = wd[sp] ch; k = (ty[sp] == "D" || (ty[sp] == "P" && cl[sp] == "D")) ? "D" : ""; push("P", k); put("${"); i++; continue }
        if (ch == "`") { if (ty[sp] == "C" && cl[sp] == "`") sp--; else { startw(); wd[sp] = wd[sp] ch; push("C", "`") } put(ch); continue }
        if (ty[sp] == "D") { if (ch == "\"") sp--; put(ch); continue }
        if (ch == "\"") { startw(); wd[sp] = wd[sp] ch; push("D", ""); put(ch); continue }
        if (ch == Q && !(ty[sp] == "P" && cl[sp] == "D")) {
          startw(); k = (i > 1 && c[i - 1] == "$"); wd[sp] = wd[sp] ch; put(ch)
          for (i++; i <= n && c[i] != Q; i++) { put(c[i]); if (k && c[i] == "\\") put(c[++i]) }
          put(Q); continue }
        if (ty[sp] == "P") { if (ch == "}") sp--; put(ch); continue }
        if (ch == "#" && !inw[sp] && ty[sp] ~ /[CKA]/) { while (i < n && c[i + 1] !~ /[\n\035]/) put(c[i++]); put(c[i]); continue }
        if (ch == " " || ch == "\t") { endw(); put(ch); continue }
        if (ch ~ /[\n\035;&|]/) {
          endw(); put(ch)
          if (ch == ";" && ty[sp] == "K" && (nx == ";" || nx == "&")) {
            put(nx); i++
            if (nx == ";" && c[i + 1] == "&") { put("&"); i++ }
            st[sp] = "p"; ps[sp] = 1; op[sp] = 0
          } else if (cmds()) cp[sp] = 1
          continue }
        if (ch == "<" || ch == ">") {
          if (nx == "(" && ty[sp] !~ /[MG]/) { startw(); wd[sp] = wd[sp] ch; push("C", ")"); put(ch nx); i++; continue }
          if (ch == "<" && nx == "<" && ty[sp] !~ /[MG]/) { if (c[i + 2] != "<") { abort = 1; break } endw(); put("<<<"); i += 2; continue }
          endw(); put(ch); continue }
        if (ch == "(") {
          if (cmds()) {
            if (inw[sp] && wd[sp] ~ /^[A-Za-z_][A-Za-z0-9_]*[+]?=$/) { push("A", ""); put(ch); continue }
            if (nx == ")") { inw[sp] = 0; cp[sp] = 1; put("()"); i++; continue }
            if (EXT && nx == "(" && !inw[sp] && (cp[sp] || last[sp] == "for") && arith(i + 2)) { cp[sp] = 0; push("M", ""); put("(("); i++; continue }
            cp[sp] = 0; push("C", ")"); put(ch); continue }
          if (ty[sp] == "K" && st[sp] == "p" && ps[sp] && !inw[sp] && !op[sp]) op[sp] = 1
          else push("G", "")
          put(ch); continue }
        if (ch == ")") {
          endw(); put(ch)
          if (ty[sp] == "K" && st[sp] == "p") { st[sp] = "b"; cp[sp] = 1 }
          else if (ty[sp] == "M") { sp--; if (nx == ")") { put(nx); i++ } }
          else if (ty[sp] ~ /[AG]/ || (ty[sp] == "C" && cl[sp] == ")")) sp--
          continue }
        startw(); wd[sp] = wd[sp] ch; put(ch)
      }
      if (abort) { printf "%s", s; exit }
      for (k = 1; k <= no; k++) printf "%s", o[k] }' <<<"$t") || return 0
  [[ -z "$d" ]] || t=$d
}
# xin_refuse LABEL WHY: the input itself is run as code (#890). Where the input is on the line
# (xin_lit; parallel_seen, xargs_seen) only noted in xin_code: the words that are there are judged instead.
xin_lit=no xin_code=no
xin_refuse() {
  if [[ $xin_lit == yes ]]; then xin_code=yes; return 0; fi
  glob_refuse ls-xargs-code "$1" "$2, which the hook cannot see; write it to a file and read it first"
}
# xargs_words LABEL SCRIPT: `xargs sh -c SCRIPT WORD...` (#890 review), from analyze_simple (dynamic
# scope: a ax shc n xrepl c base depth). The WORDs are $0, $1, ... and xargs's input comes after
# them. SCRIPT is judged with every parameter read as input (xargs_script); where that runs one as
# code, it is judged again with the WORDs in their places (xin_params, xin_splice), so only a
# command xargs itself supplies is refused as unseen.
xpw=() xpx=() xpend=no
xargs_words() {
  local xpw=() xpx=() xpend=no k w t
  if xargs_seen "$1" "$2"; then return 0; fi
  for ((k = shc + 1; k < n; k++)); do
    w=${a[k]}
    if [[ -n "$xrepl" ]]; then unmark "$w"; [[ "$um" != *"$xrepl"* ]] || w=${um//"$xrepl"/$xin}; fi
    xpw+=("$w") xpx+=("${ax[k]:-0}")
  done
  [[ -n "$xrepl" ]] || xpend=yes
  unmark "$2"; t=$um
  [[ -z "$xrepl" ]] || t=${t//"$xrepl"/$xin}
  xin_params
  xin_data
  analyze "$t" "$base" $((depth + 1))
}
# xargs_seen LABEL SCRIPT: xargs_script, but a script that runs an input as code is no refusal: it
# returns 1.
xargs_seen() {
  local xin_lit=yes xin_code=no
  xargs_script "$1" "$2"
  [[ $xin_code == no ]]
}
# xin_params: in xargs_words's script (t), each parameter with a WORD on the line (xpw) becomes a
# mark xin_splice reads: xin, `.`, its digit (`a` for $@ and $*), q in double quotes or s outside
# them (where it splits), `.`. The rest become xin: one past the WORDs, "$*", and one in single
# quotes or escaped, which a nested shell reads as its own. So do $1 and up where the script may
# change them (shift, set with operands, a function's arguments), and all with a heredoc.
xin_params() {
  local d pos=1 cnt=${#xpw[@]} v b=$'[ \t\n\035]' e=$'[;&|)}\n\035]' re_set re_pos
  re_set="(^|[^A-Za-z0-9_-])set(${b}+[-+][A-Za-z]+(${b}+(pipefail|errexit|nounset|xtrace))?)+[ ]*(${e}|\$)"
  re_pos="(^|[^A-Za-z0-9_-])(shift|set|function|argv)([^A-Za-z0-9_-]|\$)|\\(${b}*\\)"
  v=$t
  while [[ "$v" =~ $re_set ]]; do v=${v/"${BASH_REMATCH[0]}"/;}; done
  [[ ! "$v" =~ $re_pos ]] || pos=0
  if [[ "${t//<<</}" == *'<<'* || "$t" == *$'\001'* ]]; then cnt=0; fi
  d=$(LC_ALL=C awk -v X="$xin" -v N="$cnt" -v POS="$pos" 'BEGIN { RS = "\001"; Q = sprintf("%c", 39) }
    # par(k): the length of the parameter at k (its name in p), 0 for none.
    function par(k) {
      if (c[k] != "$") return 0
      if (c[k + 1] ~ /^[0-9@*]$/) { p = c[k + 1]; return 2 }
      if (c[k + 1] == "{" && c[k + 2] ~ /^[0-9@*]$/ && c[k + 3] == "}") { p = c[k + 2]; return 4 }
      return 0
    }
    function mark(q) {
      if (p == "*" && q) return X
      if (p ~ /[@*]/) return (POS && N > 1) ? X ".a" (q ? "q" : "s") "." : X
      return (p + 0 < N && (p + 0 == 0 || POS)) ? X "." p (q ? "q" : "s") "." : X
    }
    # Frames: D double quotes, else what closes the commands in it (")" or a backquote).
    { n = split($0, c, ""); sp = 1; ty[1] = ""; o = ""
      for (i = 1; i <= n; i++) {
        ch = c[i]; ind = (ty[sp] == "D")
        if (ch == "\\") { if ((l = par(i + 1))) { o = o X; i += l } else { o = o ch c[i + 1]; i++ } continue }
        if (ch == Q && !ind) {
          o = o ch
          for (i++; i <= n && c[i] != Q; i++) { if ((l = par(i))) { o = o X; i += l - 1 } else o = o c[i] }
          o = o Q; continue }
        if (ch == "#" && !ind && (i == 1 || c[i - 1] ~ /[ \t\n\035;&|(]/)) { while (i <= n && c[i] !~ /[\n\035]/) o = o c[i++]; o = o c[i]; continue }
        if ((l = par(i))) { o = o mark(ind); i += l - 1; continue }
        if (ch == "\"") { if (ind) sp--; else ty[++sp] = "D" }
        else if (ch == "`") { if (ty[sp] == "`") sp--; else ty[++sp] = "`" }
        else if (ch == "(" && (!ind || c[i - 1] == "$")) ty[++sp] = ")"
        else if (ch == ")" && ty[sp] == ")") sp--
        o = o ch
      }
      printf "%s", o }' <<<"$t") || d=""
  if [[ -n "$d" ]]; then t=$d; return 0; fi
  for v in '@' '*' 0 1 2 3 4 5 6 7 8 9; do t=${t//"\${$v}"/$xin} t=${t//"\$$v"/$xin}; done
}
# xin_splice WORD...: a command's words (analyze_simple's, flags in tok_x) with xin_params's marks
# replaced by the line's words, in xsw, their flags in xsx. $@ is every WORD from $1 on, then the
# input when xargs appends it. An unquoted parameter splits at blanks.
xsw=() xsx=""
xin_splice() {
  local w f k=0 j m v p to x sp re_m="${xin}\\.([0-9a])([qs])\\."
  xsw=() xsx=""
  for w; do
    f=${tok_x:k:1} f=${f:-0} k=$((k + 1))
    if [[ "$w" =~ ^${re_m}$ ]]; then
      p=${BASH_REMATCH[1]} m=${BASH_REMATCH[2]} j=$p to=$p
      [[ $p != a ]] || j=1 to=$((${#xpw[@]} - 1))
      for ((; j <= to; j++)); do
        v=${xpw[j]}
        if [[ $m == s && ${xpx[j]} != 1 && "$v" == *[$' \t\n\035']* ]]; then
          v=${v//[$'\n\035']/ } sp=()
          read -r -a sp <<<"$v" || true
          for x in ${sp[@]+"${sp[@]}"}; do xsw+=("$x") xsx+="0"; done
        else xsw+=("$v") xsx+="${xpx[j]}"; fi
      done
      if [[ $p == a && $xpend == yes ]]; then xsw+=("$xin") xsx+="0"; fi
      continue
    fi
    # Inside a longer word: $@ there stays input.
    while [[ "$w" =~ $re_m ]]; do
      p=${BASH_REMATCH[1]} m=${BASH_REMATCH[0]} v=$xin
      if [[ $p != a ]]; then v=${xpw[p]}; [[ ${xpx[p]} != 1 ]] || f=1; fi
      w=${w//"$m"/"$v"}
    done
    xsw+=("$w") xsx+="$f"
  done
}
sh_cidx() {
  local k=0 w o ch c=no skip=0
  shc=-1 shmiss=no
  while (($#)); do
    w=$1; shift
    if ((skip > 0)); then skip=$((skip - 1)) k=$((k + 1)); continue; fi
    case "$w" in
      -- | -) k=$((k + 1)); [[ $c == no ]] || { shc=$k; (($#)) || shmiss=yes; }; return 0 ;;
      --rcfile | --init-file) skip=1 ;;
      --*) : ;;
      [-+]?*)
        o=${w#?}
        while [[ -n "$o" ]]; do
          ch=${o:0:1} o=${o:1}
          case "$ch" in
            c) [[ "$w" != +* ]] || continue; c=yes ;;
            [oO]) skip=$((skip + 1)) ;;
          esac
        done ;;
      *) [[ $c == no ]] || shc=$k; return 0 ;;
    esac
    k=$((k + 1))
  done
  shmiss=$c
}
# sh_stdin SHELL WORD...: the shell reads its script from stdin (#594): no -c, and no script file
# (none after its options, `-s` among them, or /dev/stdin, /dev/fd/0). Options taking a value
# (-o/-O, --rcfile, --init-file; fish's -d, -f, -o, -p) skip it.
sh_stdin() {
  local c=$1 w o ch; shift
  while (($#)); do
    w=$1; shift
    case "$w" in
      -- | -) break ;;
      --rcfile | --init-file | --debug | --features | --debug-output | --profile | --profile-startup) (($# == 0)) || shift ;;
      --*) : ;;
      [-+]?*)
        o=${w#?}
        while [[ -n "$o" ]]; do
          ch=${o:0:1} o=${o:1}
          case "$c$ch" in
            *c) return 1 ;;
            *s) [[ "$w" != -* ]] || return 0 ;;
            *[oO] | fish[dfp]) (($# == 0)) || shift ;;
          esac
        done ;;
      *) set -- "$w"; break ;;
    esac
  done
  if (($#)) && [[ "$1" =~ ^/(dev|proc/self)/fd/([1-9])$ ]]; then fd_text "${BASH_REMATCH[2]}"; return; fi
  (($# == 0)) || [[ "$1" == /dev/stdin || "$1" == /dev/fd/0 ]]
}
# fd_text N: fd N is a heredoc or here-string of this command (fdt): sin becomes it (#768); else 1.
fd_text() {
  local e
  for e in ${fdt[@]+"${fdt[@]}"}; do if [[ "${e%%:*}" == "$1" ]]; then sin=${e#*:}; return 0; fi; done
  return 1
}
# group_end: from analyze_simple, for each command (dynamic scope: args sin silenced base grp_rd
# grp_ds): one that ends a group, a loop, an if or a subshell with a redirection. A shell in it that
# read its script from the stdin it was given (rd_sh, from grp_rd on) reads this one, and a destructive
# command in it (from grp_ds on) is silenced. A call of a function the line defines gives its shells
# this stdin too (#768). One command may end several (`esac fi`): grp_rd and grp_ds are then the last
# one's, the outermost, as grp_words pops one group for each word (#1023).
rd_sh=()
re_ends='^((\}|done|fi|esac)( (\}|done|fi|esac))*)?$'
group_end() {
  local w=${args[*]:-} n=${#rd_sh[@]} k=$grp_rd e re
  [[ -n "$sin" || $silenced == yes || $in_pipe == yes ]] || return 0
  if [[ "$w" =~ $re_ends ]]; then
    [[ $silenced == no ]] || group_silenced "$grp_ds"
    [[ -n "$sin" ]] || return 0
  else
    ((n)) && [[ "${args[0]}" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]] || return 0
    re="(^|[^A-Za-z0-9_-])(${args[0]}[[:space:]]*\\([[:space:]]*\\)|function[[:space:]]+${args[0]}([^A-Za-z0-9_-]|\$))"
    [[ "$vars_text" =~ $re ]] || return 0
    k=0
  fi
  for ((; k < n; k++)); do
    e=${rd_sh[k]}
    base=${e#*"$US"} stdin_script "${e%%"$US"*}" no
  done
}
# stdin_script CMD SAME: the script CMD reads from stdin (sin, analyze_simple's; #594): a literal
# heredoc or here-string is judged as the script (SAME=yes: it runs in this shell, as `source`
# does, so a cd in it moves the cwd); one holding an expansion the hook cannot see, a process
# substitution, or a pipe (in_pipe: `curl ... | sh`) is refused. A file (`sh < x.sh`) is a script
# file, which the hook does not read, as `sh x.sh`.
stdin_script() {
  # With no redirection of its own, the stdin of the shell, group or exec around it (sin_up); one
  # with none is noted for the group's end (rd_sh, group_end; #768). What the script runs reads on in it.
  local cds=$cd_count from=$sin
  if [[ -z "$from" && $in_pipe == no ]]; then
    from=${sin_up:-}
    case "$1" in python* | node* | ruby | php | perl) [[ "$from" == pipe ]] || from="" ;; *) [[ -n "$from" ]] || rd_sh+=("$1$US$base") ;; esac
  fi
  local sin='file'
  case "$from" in
    $'\001'HL*)
      analyze "${from:3}" "$base" $((depth + 1))
      [[ $2 == no ]] || ((cd_count == cds)) || { lose "$1" "a cd inside it"; cd_moved=$1; } ;;
    $'\001'HX*) glob_refuse ls-stdin-expansion "$1 <<" "its script comes from a heredoc or here-string holding an expansion the hook cannot spell out (\$NAME, \$(...), a backquote or backslash); quote the delimiter (<<'E') or run the commands directly" ;;
    psub) glob_refuse ls-stdin-procsub "$1 <(...)" "it runs a script made by a process substitution, which the hook cannot see; write it to a file and read it first" ;;
    file) ;;
    *) [[ $in_pipe == no && "$from" != pipe ]] || glob_refuse ls-stdin-pipe "| $1" "it reads its script from a pipe, which the hook cannot see; write the script to a file and read it first, or run the commands directly" ;;
  esac
}
# xargs_script LABEL SCRIPT: a shell's script under xargs or parallel (dynamic scope: xrepl base
# depth): one that deletes or moves the paths it is handed (through $... or the replace string)
# deletes paths the hook cannot see (#566), as xargs rm does; its other writes and deletions
# through the input are judged by xargs_sh (#580); any other script as sh -c alone.
xargs_script() {
  unmark "$xrepl"; xrepl=$um
  unmark "$2"
  if [[ "$um" =~ $re_take ]] && [[ "$um" == *'$'* || ( -n "$xrepl" && "$um" == *"$xrepl"* ) ]]; then
    glob_refuse ls-xargs-delete "$1" "its script deletes or moves the paths read from xargs's input, which the hook cannot see; list them and delete literal paths"
  fi
  xargs_sh "$um" || analyze "$2" "$base" $((depth + 1))
}
# fish_cidx WORD...: fish's scripts (fsc) and their flags (fsx, analyze_simple's ax): the values of
# -c/--command and -C/--init-command, glued or the next word; -o/-p FILE (debug output, profile)
# are writes; -d/-f take a value (#594).
fsc=() fsx=()
fish_cidx() {
  local w o ch fw=("$@") k=0
  fsc=() fsx=()
  while ((k < ${#fw[@]})); do
    w=${fw[k]}
    case "$w" in
      --) break ;;
      --command=* | --init-command=*) fsc+=("${w#*=}") fsx+=("${ax[k]:-0}") ;;
      --command | --init-command) fsc+=("${fw[k+1]:-}") fsx+=("${ax[k+1]:-0}"); k=$((k + 1)) ;;
      --debug-output=* | --profile=* | --profile-startup=*) check_write "${w#*=}" "$base" "fish ${w%%=*}" ;;
      --debug-output | --profile | --profile-startup) check_write "${fw[k+1]:-}" "$base" "fish $w"; k=$((k + 1)) ;;
      --debug | --features) k=$((k + 1)) ;;
      --*) : ;;
      -?*)
        o=${w#-}
        while [[ -n "$o" ]]; do
          ch=${o:0:1} o=${o:1}
          case "$ch" in
            c | C)
              if [[ -n "$o" ]]; then fsc+=("$o") fsx+=("${ax[k]:-0}"); else fsc+=("${fw[k+1]:-}") fsx+=("${ax[k+1]:-0}"); k=$((k + 1)); fi
              o="" ;;
            o | p)
              if [[ -n "$o" ]]; then check_write "$o" "$base" "fish -$ch"; else check_write "${fw[k+1]:-}" "$base" "fish -$ch"; k=$((k + 1)); fi
              o="" ;;
            d | f) [[ -n "$o" ]] || k=$((k + 1)); o="" ;;
          esac
        done ;;
      *) break ;;
    esac
    k=$((k + 1))
  done
}
# setup_form TOOL WORD...: TOOL WORD... is the form that prints environment settings (eval_sub, #768).
# A tool's own option may take the next word as its value, before the subcommand: skipped by name.
setup_form() {
  local c=$1 t sub="" next=""; shift
  [[ $c != mise && $c != rtx ]] || { mise_pre "$@" || true; shift "$wn"; }
  while (($#)); do
    t=$1; shift
    case "$c:$t" in
      *:"$OP"*) (($# == 0)) || shift ;;
      ssh-agent:-*)
        # A cluster (`-st 3600`) whose last letter is the first that takes a value.
        [[ ! "$t" =~ ^-[^-atEOP]*[atEOP]$ ]] || (($# == 0)) || shift ;;
      gpg-agent:--homedir | gpg-agent:--options | gpg-agent:--log-file | gpg-agent:--*-ttl | gpg-agent:--*-ttl-ssh | gpg-agent:--debug | gpg-agent:--debug-level | \
        gpg-agent:--debug-wait | gpg-agent:--faked-system-time | gpg-agent:--pinentry-timeout | gpg-agent:--min-passphrase-* | gpg-agent:--check-*passphrase-pattern | \
        gpg-agent:--max-passphrase-days | gpg-agent:--extra-socket | gpg-agent:--browser-socket | gpg-agent:--listen-backlog | gpg-agent:--ssh-fingerprint-digest | \
        gpg-agent:--display | gpg-agent:--ttyname | gpg-agent:--ttytype | gpg-agent:--lc-ctype | gpg-agent:--lc-messages | gpg-agent:--xauthority | \
        luarocks:--lua-version | luarocks:--lua-dir | luarocks:--tree | luarocks:--to | luarocks:--project-tree | luarocks:--server | luarocks:--from | \
        luarocks:--only-server | luarocks:--only-from | luarocks:--only-sources | luarocks:--only-sources-from | luarocks:--namespace | luarocks:--timeout | \
        fnm:--log-level | fnm:--fnm-dir | fnm:--arch | fnm:--node-dist-mirror | fnm:--multishell-path | fnm:--version-file-strategy | \
        opam:--root | opam:--switch | opam:--cli | opam:--color | opam:--confirm-level) (($# == 0)) || shift ;;
      # Its value may be left out.
      fnm:--resolve-engines) [[ "${1:-}" != true && "${1:-}" != false ]] || shift ;;
      gpg-agent:--*-program*) return 1 ;;
      *:-?*) ;;
      *) sub=$t next=${1:-}; break ;;
    esac
  done
  case "$c" in
    ssh-agent | gpg-agent) [[ -z "$sub" ]] ;;
    brew) [[ "$sub" == shellenv ]] ;;
    direnv) [[ "$sub" == hook || "$sub" == export ]] ;;
    pyenv | rbenv | nodenv | goenv | jenv | plenv) [[ "$sub" == init || "$sub" == virtualenv-init ]] ;;
    fnm) [[ "$sub" == env || "$sub" == completions ]] ;;
    mise | rtx) [[ "$sub" =~ ^(activate|deactivate|env|hook-env|completion)$ ]] ;;
    zoxide) [[ "$sub" == init ]] ;;
    starship) [[ "$sub" == init || "$sub" == completions ]] ;;
    opam) [[ "$sub" == env || "$sub $next" == "config env" ]] ;;
    conda) [[ "$sub" == shell.* ]] ;;
    luarocks) [[ "$sub" == path ]] ;;
  esac
}
# eval_sub ID: eval "$(CMD ...)" (analyze's ev_subs, #594): CMD's output is code the hook cannot
# see. One simple command of a known environment setup (ssh-agent, gpg-agent, keychain, brew
# shellenv, direnv, pyenv, rbenv, nodenv, goenv, jenv, plenv, fnm, mise, rtx, zoxide, starship,
# opam, conda, dircolors, luarocks, path_helper) is noted (unseen_ev) and refused at the end only
# when the line also writes or deletes (line_dw), whose paths that code could change; any other is
# refused.
eval_sub() {
  local st=() w=""
  if [[ "${subn[$1]:-0}" == 1 ]]; then IFS=$US read -r -a st <<<"${subtoks[$1]}"; w=${st[0]:-}; w=${w##*/}; fi
  # direnv exec / mise exec run any command, whose output is no setup (#609).
  # mise's global options come first (`mise -q exec`); one it does not know or -C/--cd counts as
  # exec too (#609 review).
  local r=0
  [[ $w != mise && $w != rtx ]] || mise_pre "${st[@]:1}" || r=$?
  if [[ $w == direnv && "${st[1]:-}" == exec ]] || [[ ($w == mise || $w == rtx) && ($r == 0 || $r == 1) ]]; then w="$w exec"; fi
  # Only its setup form: `brew ruby -e`, `ssh-agent CMD` and `pyenv exec` run other code (#768).
  if [[ -n "$w" && "$w" != *" exec" ]] && ! setup_form "$w" "${st[@]:1}"; then w="$w ..."; fi
  case "$w" in
    ssh-agent | gpg-agent | keychain | brew | direnv | pyenv | rbenv | nodenv | goenv | jenv | plenv | fnm | mise | rtx | zoxide | starship | opam | conda | dircolors | gdircolors | luarocks | path_helper)
      unseen_ev+=("eval \"\$($w ...)\"") ;;
    *) glob_refuse ls-eval-subst "eval \"\$(${w:-...} ...)\"" "eval runs the output of a command, code the hook cannot see; run the commands directly" ;;
  esac
}
# watch_opts WORD...: watch's options (procps-ng): sets wch_i to the index of its command, wch_x to
# yes for -x/--exec (the command runs as words, not through sh -c), wrc to 1 for an option it does
# not know (wbad), 3 for --help/--version (it runs nothing) (#594).
wch_i=0 wch_x=no
watch_opts() {
  local wws=("$@") k=0 w o ch
  wch_i=0 wch_x=no wrc=0 wbad=""
  while ((k < ${#wws[@]})); do
    w=${wws[k]}
    case "$w" in
      --) k=$((k + 1)); break ;;
      --help | --version) wrc=3; return 0 ;;
      --exec) wch_x=yes ;;
      --interval | --equexit) k=$((k + 1)) ;;
      --shotsdir) k=$((k + 1)); check_write "${wws[k]:-}" "$base" "watch $w" ;;
      --shotsdir=*) check_write "${w#*=}" "$base" "watch --shotsdir" ;;
      --interval=* | --equexit=* | --differences | --differences=* | --beep | --color | --no-color | --errexit | --chgexit | --precise | --no-rerun | --no-title | --no-wrap | --no-linewrap) : ;;
      --*) wrc=1 wbad=$w; return 0 ;;
      -?*)
        o=${w#-}
        while [[ -n "$o" ]]; do
          ch=${o:0:1} o=${o:1}
          case "$ch" in
            s) if [[ -z "$o" ]]; then k=$((k + 1)) o=${wws[k]:-}; fi; check_write "$o" "$base" "watch -s"; o="" ;;
            [nq]) [[ -n "$o" ]] || k=$((k + 1)); o="" ;;
            d) o="" ;;
            x) wch_x=yes ;;
            [bcCegprtw]) : ;;
            [hv]) wrc=3; return 0 ;;
            *) wrc=1 wbad=$w; return 0 ;;
          esac
        done ;;
      *) break ;;
    esac
    k=$((k + 1))
  done
  wch_i=$k
}
# parallel_cmd: GNU parallel (#594), from analyze_simple (dynamic scope: a ax n base depth). Its
# command words, joined, run through a shell for each input, as `xargs sh -c` does: the input is
# read as paths the hook cannot know (xargs_script), its replacement strings ({}, {.}, {/}, {//},
# {/.}, {#}, {%}, {N}..., or -I's) read as {} and appended when there is none. With no command,
# each `:::` argument is a command, judged as eval would; commands read from stdin or `::::` files
# are refused. Options it does not list, a perl replacement string ({= =}), another directory
# (--wd) are refused; --joblog and --results are writes.
parallel_cmd() {
  local k=0 w v s ci=0 cn=0 lits=() litx=() src=no xrepl='{}' irep="" m litg=() nlit=0 pt
  while ((k < n)); do
    w=${a[k]}
    case "$w" in
      :::*) break ;;
      --) k=$((k + 1)); break ;;
      --help | --version | -h | -V) return 0 ;;
      --joblog | --results | --res | --tmpdir | --tempdir) check_write "${a[k+1]:-}" "$base" "parallel $w"; k=$((k + 1)) ;;
      --joblog=* | --results=* | --res=* | --tmpdir=* | --tempdir=*) check_write "${w#*=}" "$base" "parallel ${w%%=*}" ;;
      --wd | --workdir | --wd=* | --workdir=*)
        v=${w#*=}; [[ "$v" != "$w" ]] || { v=${a[k+1]:-}; k=$((k + 1)); }
        [[ "$v" == . ]] || { glob_refuse ls-parallel-dir "parallel $w" "it runs the commands in another directory, which the hook cannot follow; cd there first"; return 0; } ;;
      -I) irep=${a[k+1]:-}; k=$((k + 1)) ;;
      -I?*) irep=${w#-I} ;;
      -a | --arg-file) src=yes; k=$((k + 1)) ;;
      -a?* | --arg-file=*) src=yes ;;
      -[jPnNLsdCE] | --jobs | --max-procs | --max-args | --max-replace-args | --max-lines | --max-chars | --delimiter | --colsep | --arg-sep | --arg-file-sep | --timeout | --delay | --halt | --halt-on-error | --retries | --memfree | --load | --nice | --tagstring | --tag-string | --block | --block-size | --recstart | --recend | --eof | --env | --termseq | --limit | --header | --sshlogin | --sshloginfile | --slf | -S) k=$((k + 1)) ;;
      -[jPnNLsdCES]?* | --jobs=* | --max-procs=* | --max-args=* | --max-replace-args=* | --max-lines=* | --max-chars=* | --delimiter=* | --colsep=* | --arg-sep=* | --arg-file-sep=* | --timeout=* | --delay=* | --halt=* | --halt-on-error=* | --retries=* | --memfree=* | --load=* | --nice=* | --tagstring=* | --tag-string=* | --block=* | --block-size=* | --recstart=* | --recend=* | --eof=* | --env=* | --termseq=* | --limit=* | --header=* | --sshlogin=* | --sshloginfile=*) : ;;
      -[kvq0Xmutr] | --keep-order | --verbose | --quote | --null | --xargs | --ungroup | --group | --line-buffer | --lb | --tag | --dry-run | --dryrun | --bar | --eta | --progress | --pipe | --spreadstdin | --pipepart | --pipe-part | --no-run-if-empty | --will-cite | --shuf | --nonall | --onall | --tty | --fg | --bg | --keep-going | --no-notice | --silent | --linebuffer | --color | --colour | --ctag | --round-robin | --round | --cat | --fifo | --files | --files0 | --resume | --resume-failed | --retry-failed | --compress) : ;;
      *) [[ "$w" != -?* ]] || { glob_refuse ls-parallel-opt "parallel $w" "an option the hook does not know, which may change what runs or where; run the commands directly"; return 0; }
        break ;;
    esac
    k=$((k + 1))
  done
  ci=$k
  while ((k < n)) && [[ "${a[k]}" != :::* ]]; do k=$((k + 1)); done
  cn=$((k - ci))
  # The input: `:::` arguments are literal; `::::` files and stdin the hook cannot see.
  ((k < n)) || src=yes
  m=""
  for ((; k < n; k++)); do
    case "${a[k]}" in
      ::: | :::+) m=lit nlit=$((nlit + 1)) ;;
      :::: | ::::+) m=file src=yes ;;
      *) [[ $m != lit ]] || { lits+=("${a[k]}") litx+=("${ax[k]:-0}") litg+=("$nlit"); } ;;
    esac
  done
  if ((cn == 0)); then
    if [[ $src == yes ]]; then glob_refuse ls-parallel-stdin "parallel" "it runs commands read from its input, which the hook cannot see; run them directly"; return 0; fi
    for ((k = 0; k < ${#lits[@]}; k++)); do
      if [[ ${litx[k]} == 1 ]]; then glob_refuse ls-unspelled "parallel" "a command holds an expansion the hook cannot spell out, which the shell runs as code; run the commands directly"
      else analyze "${lits[k]}" "$base" $((depth + 1)); fi
    done
    return 0
  fi
  if [[ " ${ax[*]:ci:cn} " == *" 1 "* ]]; then glob_refuse ls-unspelled "parallel" "its command holds an expansion the hook cannot spell out, which the shell runs as code; put the commands in the script itself"; return 0; fi
  unmark "${a[*]:ci:cn}"; s=$um
  if [[ "$s" == *'{='* ]]; then glob_refuse ls-parallel-perl "parallel" "a perl replacement string ({= ... =}) makes paths the hook cannot spell out; name them"; return 0; fi
  [[ -z "$irep" ]] || s=${s//"$irep"/'{}'}
  for v in . / // /. '#' %; do s=${s//"{$v}"/'{}'}; done
  while [[ "$s" =~ \{([0-9]+)(\.|/|//|/\.)\} ]]; do v="{${BASH_REMATCH[1]}}" s=${s//"${BASH_REMATCH[0]}"/$v}; done
  [[ "$s" =~ \{[0-9]*\} ]] || s="$s {}"
  pt=$s
  while [[ "$s" =~ \{[0-9]+\} ]]; do s=${s//"${BASH_REMATCH[0]}"/'{}'}; done
  if [[ $src == yes ]]; then xargs_script "parallel" "$s"; else parallel_seen "$s" || parallel_codes; fi
}
# parallel_seen SCRIPT: parallel's script, whose inputs are all on the line, judged as xargs_script
# does, but one that runs an input as code is no refusal: it returns 1 (#890 review).
parallel_seen() {
  local xin_lit=yes xin_code=no
  xargs_script "parallel" "$1"
  [[ $xin_code == no ]]
}
# parallel_codes: judges what parallel runs when an input is the command or a -c script
# (`parallel {1} {2} ::: ./a.sh ::: x y`, `parallel bash -c ::: 'echo 1'`), from parallel_cmd
# (dynamic scope: pt its command with {} and {N}, lits litx litg nlit). Each `:::` word takes its
# place in turn, with all the words of the other lists in theirs: every command word is judged, with
# every argument it may get, without a run per combination. A command word is code as it stands,
# elsewhere a word is quoted, as parallel quotes it; one the hook cannot spell out stays xin.
parallel_codes() {
  local k j g from=1 to=$nlit lead=no quoted=() union=() all="" v w rest cmd m
  for ((k = 0; k < ${#lits[@]}; k++)); do
    w=$xin
    if [[ ${litx[k]} != 1 ]]; then
      unmark "${lits[k]}"; v=$um w=""
      # The line's shell has expanded ~ and $HOME by now: they stay bare, so the path is judged.
      if [[ "$v" =~ ^(~|\$[A-Za-z_][A-Za-z0-9_]*|\$\{[A-Za-z_][A-Za-z0-9_]*\})(/|$) ]]; then w=${BASH_REMATCH[1]} v=${v#"$w"}; fi
      if [[ -z "$w$v" || ! "$v" =~ ^[A-Za-z0-9_./*?@%+:,=-]*$ ]]; then
        w+="'"
        while [[ "$v" == *"'"* ]]; do w+=${v%%"'"*}"'\\''" v=${v#*"'"}; done
        w+="$v'"
      else w+=$v; fi
    fi
    quoted+=("$w") g=${litg[k]} all+="$w "
    union[g]="${union[g]:-}$w "
  done
  if [[ "$pt" =~ ^\{([0-9]*)\} ]]; then lead=yes from=${BASH_REMATCH[1]:-1}; to=$from; fi
  for ((k = 0; k < ${#lits[@]}; k++)); do
    g=${litg[k]}
    # {N} past the lists (parallel -N2 {1} {2}): any word may stand there.
    ((10#$from > nlit || (g >= 10#$from && g <= 10#$to))) || continue
    if [[ $lead == yes && ${litx[k]} == 1 ]]; then glob_refuse ls-unspelled "parallel" "a command holds an expansion the hook cannot spell out, which the shell runs as code; run the commands directly"; continue; fi
    rest=$pt cmd=""
    while [[ "$rest" =~ \{([0-9]*)\} ]]; do
      m=${BASH_REMATCH[0]} j=${BASH_REMATCH[1]}
      cmd+=${rest%%"$m"*} rest=${rest#*"$m"} w=${quoted[k]}
      if [[ $lead == yes && -z "$cmd" ]]; then unmark "${lits[k]}"; w=$um; [[ -n "$j" ]] || { v=1; while ((v < nlit)); do v=$((v + 1)) w+=" ${union[v]:-}"; done; }
      elif [[ -z "$j" ]]; then w=""; for ((v = 1; v <= nlit; v++)); do if ((v == g)); then w+="${quoted[k]} "; else w+=${union[v]:-}; fi; done
      elif ((10#$j > nlit)); then w=$all
      elif ((10#$j != g)); then w=${union[10#$j]:-}; fi
      cmd+=${w% }
    done
    analyze "$cmd$rest" "$base" $((depth + 1))
  done
}
# git_own NAME: a command of git itself, for which it ignores an alias (#768).
git_own() {
  case "$1" in
    add | am | annotate | apply | archive | bisect | blame | branch | bundle | cat-file | check-ignore | checkout | checkout-index | cherry | cherry-pick | clean | clone | commit | commit-tree | config | count-objects | describe | diff | diff-files | diff-index | diff-tree | fetch | for-each-ref | format-patch | fsck | gc | grep | hash-object | help | init | log | ls-files | ls-remote | ls-tree | maintenance | merge | merge-base | merge-tree | mv | name-rev | notes | prune | pull | push | range-diff | read-tree | rebase | reflog | remote | repack | replace | rerere | reset | restore | rev-list | rev-parse | revert | rm | shortlog | show | show-ref | sparse-checkout | stash | status | submodule | switch | symbolic-ref | tag | update-index | update-ref | var | verify-commit | version | worktree | write-tree) return 0 ;;
  esac
  return 1
}
# requote WORD FLAG: sets rq to WORD (its FLAG from tokenize) as shell text that reads as the same one word.
# What the shell took as quoted stays quoted: a message holding a backquote, a `$` or a `;` is no code. What
# it expands stays live: { } , * ^ ~ unmarked (MK), $HOME, $PWD and $TMPDIR, and with FLAG 1 every plain
# expansion. With FLAG 1 a double-quoted ${...} of any form stays live inside the quotes; one whose end
# is not found (dq_closed), or an unquoted one beside a quote or backslash, becomes a live ${_} and its
# text, so the word keeps its flag. Any other unquoted ${...} is put back as it is, and judged as code (#768).
rq=""
# dq_closed TEXT: TEXT, a word from a double-quoted ${ on, holds its }, counted as tokenize counts it (bq,
# bs). At most 64 steps: past them it is taken as open.
dq_closed() {
  local t=$1 d=0 q=no k p
  for ((k = 0; k < 64; k++)); do
    p=${t%%[$'\022'\'\$]*} t=${t:${#p}}
    case "$t" in
      "") return 1 ;;
      "'"*) if [[ $q == yes ]]; then q=no; else q=yes; fi ;;
      $'\022'*) if [[ $q == no ]]; then d=$((d - 1)); ((d > 0)) || return 0; fi ;;
      \$$'\021'*) d=$((d + 1)) ;;
    esac
    t=${t:1}
  done
  return 1
}
requote() {
  local v=$1 x=${2:-0} out='"' c p any='[\\"`${},*^~]'
  # \031: the star of a quoted "$*" (MK).
  local re_any='^\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?$!-]|'$'\031''|\{[A-Za-z0-9_@*]+\}|\(\.\.\.\))'
  local re_home='^\$(HOME|PWD|TMPDIR|\{(HOME|PWD|TMPDIR)\})($|[^A-Za-z0-9_])'
  if [[ -n "$v" && "$v" != *[$MK$RG$' \t\n\035;&|<>"\'\\`']* ]] && [[ $x == 1 || "$v" != *'$'* ]]; then rq=$v; return 0; fi
  while [[ -n "$v" ]]; do
    # shellcheck disable=SC2295 # a pattern
    p=${v%%$any*}
    out+=$p v=${v:${#p}}
    [[ -n "$v" ]] || break
    c=${v:0:1} p=$c
    case "$c" in
      "\\" | '"' | '`') p="\\$c" ;;
      '$')
        if [[ $x == 1 && "$v" =~ $re_any ]]; then c=${BASH_REMATCH[0]} p=$c
        elif [[ $x == 1 && "$v" == \$$'\021'* ]]; then
          if dq_closed "$v"; then c=$'$\021' p='${'; else p='${_}'; fi
        elif [[ $x == 1 && "$v" == '$'[\{\(]* ]]; then
          if [[ "$1" != *[\"\'\\\`]* ]]; then unmark "$1"; rq=$um; return 0; fi
          p='${_}'
        elif [[ "$v" =~ $re_home ]]; then c="\$${BASH_REMATCH[1]}" p=$c
        else p="\\$c"; fi ;;
      *) p="\"$c\"" ;;
    esac
    out+=$p v=${v:${#c}}
  done
  unmark "$out\""; rq=$um
}
# git_alias: an alias git runs (#594), from analyze_simple (dynamic scope: a ax n base depth gpre):
# `git -c alias.NAME=VALUE ... NAME ARG...` runs VALUE: `!SCRIPT` through sh -c in the directory
# git runs it in (alias_dirs), its ARGs after it; else as git's own words. Either is judged as that
# command (the words joined, as eval reads them). A value holding an expansion the hook cannot see,
# or an alias set through --config-env or GIT_CONFIG_* for the command, is refused.
# alias_dirs: sets ads to every directory git may run a ! alias in (dynamic scope: a ax k base gwt
# gdir gcom env_gwt env_gdir env_gbad env_gcom). Git runs it at the top of the work tree when its
# cwd (after each -C) lies in one, else in that cwd (#594 review: `git -C ~ -c alias.x='!rm -rf
# .ssh' x` runs in ~). A work tree given (--work-tree, GIT_WORK_TREE for the command or earlier on
# the line) is the top only when the cwd lies below it, so the work tree and the cwd are both
# judged. Returns 1 with adwhy set when a -C or work tree holds what the hook cannot spell out, or
# a git dir is given (--git-dir, GIT_DIR, GIT_COMMON_DIR), which moves the work tree.
ads=() adwhy=""
alias_dirs() {
  local j=0 w d=$base t v wts=()
  ads=() adwhy=""
  while ((j < k - 1)); do
    w=${a[j]}
    case "$w" in
      -C)
        t=${a[j+1]:-}
        if [[ ${ax[j+1]:-0} == 1 ]] || ! d=$(expand "$t" "$d"); then adwhy="git -C $t"; return 1; fi
        j=$((j + 1)) ;;
      --work-tree) wts+=("${a[j+1]:-}"); j=$((j + 1)) ;;
      --work-tree=*) wts+=("${w#*=}") ;;
      --git-dir | --git-dir=*) adwhy="git $w"; return 1 ;;
      -c | --namespace | --super-prefix | --config-env) j=$((j + 1)) ;;
    esac
    j=$((j + 1))
  done
  if [[ -n "${gdir:-}${gcom:-}$env_gcom" || ${#env_gdir[@]} -gt 0 ]]; then adwhy="GIT_DIR or GIT_COMMON_DIR"; return 1; fi
  if [[ -n "$env_gbad" ]]; then adwhy="earlier $env_gbad"; return 1; fi
  [[ -z "${gwt:-}" ]] || wts+=("$gwt")
  wts+=(${env_gwt[@]+"${env_gwt[@]}"})
  t=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null) || t=""
  ads=("${t:-$d}")
  if ((${#wts[@]})) && [[ "${t:-$d}" != "$d" ]]; then ads+=("$d"); fi
  for v in ${wts[@]+"${wts[@]}"}; do
    if ! t=$(expand "$v" "$d"); then adwhy="work tree $v"; return 1; fi
    ads+=("$t")
  done
}
# Aliases saved earlier on the line (git_al, git_note) and, for a name git does not know, in the
# config git reads now are looked up too; a chain (`-c alias.y='!CMD' -c alias.x=y x`) is followed, as
# the command an alias makes is judged with the same aliases. An ARG that was quoted stays one word
# (requote). Git ignores an alias named as one of its own commands (git_own; #768).
git_alias() {
  local k=0 w v nm sub="" al=(${git_al[@]+"${git_al[@]}"}) alx=(${git_alx[@]+"${git_alx[@]}"}) pre=() prex=() val="" vx=0 top j saved=${#git_al[@]} d=$base tail="" ptxt=""
  for w in ${gpre[@]+"${gpre[@]}"}; do
    case "$w" in
      GIT_CONFIG_KEY_*=[Aa][Ll][Ii][Aa][Ss].* | GIT_CONFIG_PARAMETERS=*[Aa][Ll][Ii][Aa][Ss].*)
        glob_refuse ls-git-alias-env "git (${w%%=*})" "an alias set in the environment runs a command the hook cannot follow; use git -c alias.NAME=VALUE"; return 0 ;;
    esac
  done
  while ((k < n)); do
    w=${a[k]}
    case "$w" in
      -c)
        v=${a[k+1]:-}
        if [[ "$v" == [Aa][Ll][Ii][Aa][Ss].* ]]; then al+=("$v") alx+=("${ax[k+1]:-0}"); else pre+=("$w" "$v") prex+=(0 "${ax[k+1]:-0}"); fi
        k=$((k + 1)) ;;
      --config-env | --config-env=*)
        v=${w#*=} j=$k; [[ "$v" != "$w" ]] || { v=${a[k+1]:-}; k=$((k + 1)) j=$k; }
        [[ "$v" != [Aa][Ll][Ii][Aa][Ss].* ]] || { glob_refuse ls-git-alias-env "git --config-env $v" "an alias set from the environment runs a command the hook cannot follow; use git -c alias.NAME=VALUE"; return 0; }
        pre+=("--config-env=$v") prex+=("${ax[j]:-0}") ;;
      -C | --git-dir | --work-tree | --namespace | --super-prefix) pre+=("$w" "${a[k+1]:-}") prex+=(0 "${ax[k+1]:-0}"); k=$((k + 1)) ;;
      -*) pre+=("$w") prex+=("${ax[k]:-0}") ;;
      *) sub=$w; k=$((k + 1)); break ;;
    esac
    k=$((k + 1))
  done
  [[ -n "$sub" ]] || return 0
  sub=$(printf '%s' "$sub" | tr '[:upper:]' '[:lower:]')
  # The last -c for the name wins, as in git; names are case-insensitive.
  j=0
  if git_own "$sub"; then j=$saved; fi
  for ((; j < ${#al[@]}; j++)); do
    nm=${al[j]%%=*} nm=${nm#*.}
    nm=$(printf '%s' "$nm" | tr '[:upper:]' '[:lower:]')
    [[ "$nm" == "$sub" && "${al[j]}" == *=* ]] || continue
    val=${al[j]#*=} vx=${alx[j]}
  done
  if [[ -z "$val" && "$sub" =~ ^[a-z0-9][a-z0-9-]*$ ]] && ! git_own "$sub"; then
    for ((j = 0; j + 1 < ${#pre[@]}; j++)); do
      if [[ "${pre[j]}" == -C ]]; then d=$(expand "${pre[j+1]}" "$d") || return 0; fi
    done
    # A directory the line makes first is not there yet: the aliases git reads here, then.
    [[ -d "$d" ]] || d=$base
    val=$(git -C "$d" config --get "alias.$sub" 2>/dev/null) || val=""
    if [[ "$val" =~ $mark_re ]]; then glob_refuse ls-unspelled "git alias $sub" "its saved value holds control characters the hook cannot judge; run the command directly"; return 0; fi
  fi
  [[ -n "$val" ]] || return 0
  local git_al=(${al[@]+"${al[@]}"}) git_alx=(${alx[@]+"${alx[@]}"})
  for ((j = k; j < n; j++)); do requote "${a[j]}" "${ax[j]:-0}"; tail+=" $rq"; done
  for ((j = 0; j < ${#pre[@]}; j++)); do requote "${pre[j]}" "${prex[j]}"; ptxt+=" $rq"; done
  if [[ $vx == 1 ]]; then glob_refuse ls-unspelled "git alias $sub" "its value holds an expansion the hook cannot spell out, which git runs as code; run the command directly"; return 0; fi
  if [[ "$val" == '!'* ]]; then
    if ! alias_dirs; then glob_refuse ls-git-alias-dir "git alias $sub ($adwhy)" "the hook cannot tell which directory git runs it in; run the command directly"; return 0; fi
    for top in "${ads[@]}"; do analyze "${val#!}$tail" "$top" $((depth + 1)); done
  else
    analyze "git$ptxt $val$tail" "$base" $((depth + 1))
  fi
}
# Symlinks among find's matches (#541). find yields a symlink below a start as a match without
# following it, so `find . -name hm -exec rm -rf {}/.ssh \;` with `hm -> $HOME` deletes ~/.ssh, and
# under -L (or -follow) a match can lie anywhere below such a link. find_links (dynamic scope:
# starts mind maxd fl fh base fl_done fl_why fls fla flx, find's locals): sets fls to the symlinks find
# can yield as matches, below each start within -mindepth/-maxdepth, listed once per find by a
# bounded scan (find_links_list), each spelled as find yields it (the start as typed, then the path
# below it: `./d/hm` for a start of `.`), so a `./{}` or `"./$1"` word reads it from the cwd as
# find's does; fla[i] is its absolute path, for -execdir/-okdir, whose {} is the link in its own
# directory. flx[i] is yes when fls[i] is itself a match, no for a link find only walks through:
# a followed start or, under -L, a link shallower than -mindepth (find still descends through it,
# so the scan lists links from depth 1 and judges what lies below them). A start that is itself a
# symlink is one (find -P yields it), and the scan follows it where find does: under -H or -L, or
# spelled `s2/` or `s2/.`. Under -L the scan follows every link it lists whose target is a
# directory, link by link, so a chain (lane/t -> /tmp/d, /tmp/d/h -> $HOME) is listed whole. Returns 1 with fl_why set (and in fls what it found) when the scan cannot be trusted whole: more than link_max links
# (a loop of links reaches it), a listing not done in time, a start it cannot spell out, an
# unreadable directory, or a link whose path it cannot spell plainly. Nothing is listed once the
# command is denied anyway.
link_max=16 link_maker="" link_named=no
find_links() {
  if [[ $fl_done == yes ]]; then [[ -z "$fl_why" ]]; return; fi
  fl_done=yes fls=() fla=() flx=()
  [[ -z "$denies" ]] || return 0
  # The scan sees the tree as it is now: a command earlier in this line may bring in links (#566).
  if [[ -n "$link_maker" ]]; then fl_why="$link_maker earlier in this command may make symlinks the hook's scan cannot see yet; run it first"; return 1; fi
  local s S h m r ok left md mx q=() qd=() qn=() qh=() i=0 d dd sp mn=$((mind > 0 ? mind : 1))
  for s in "${starts[@]}"; do
    for ((i = 0; i < ${#fvals[@]}; i += 2)); do [[ "${fvals[i]}" != "$s" ]] || { s=${fvals[i+1]}; break; }; done
    if lost_rel "$s" || ! S=$(expand "$s" "$base"); then fl_why="the hook cannot spell out the start $s to list the symlinks below it"; continue; fi
    # find's spelling of the start: as typed, or as the shell expands it (~, $HOME).
    unmark "$s"; sp=$um
    [[ "$sp" =~ ^[A-Za-z0-9_./@%+:,=-]+$ ]] || sp=$S
    q+=("$S") qd+=(0) qn+=("$sp") qh+=(-P)
    if [[ $fl == yes || $fh == yes || "$s" =~ /\.?/*$ ]]; then qh[${#qh[@]}-1]=-H; fi
    [[ -L "$S" ]] || continue
    if ((mind == 0)); then find_links_add "$sp" yes "$S" || return 1
    elif [[ ${qh[${#qh[@]}-1]} == -H ]]; then find_links_add "$sp" no "$S" || return 1; fi
  done
  i=0
  while ((i < ${#q[@]})); do
    S=${q[i]} d=${qd[i]} h=${qh[i]} sp=${qn[i]} i=$((i + 1))
    # Depth bounds below this directory: -mindepth/-maxdepth less the depth it lies at. Under -L
    # from depth 1: a link shallower than -mindepth is walked through all the same.
    md=$((mn - d)) md=$((md > 1 ? md : 1)) mx=-1
    [[ $fl == no ]] || md=1
    if ((maxd >= 0)); then mx=$((maxd - d)); fi
    if ((maxd >= 0 && mx < md)); then continue; fi
    # The hook's time left, at least a second (an alarm of 0 is none): the deadline still holds.
    left=$((hook_budget - SECONDS)) left=$((left > 0 ? left : 1))
    ok=no
    while IFS= read -r -d '' m; do
      if [[ "$m" == END ]]; then ok=yes; break; fi
      r=${m#"${S%/}"/} dd=${r//[!\/]/} dd=$((d + ${#dd} + 1))
      if ((dd >= mn)); then find_links_add "${sp%/}/$r" yes "$m" || return 1
      elif [[ -d "$m" ]]; then find_links_add "${sp%/}/$r" no "$m" || return 1
      else continue; fi
      [[ $fl == yes && -d "$m" ]] || continue
      # Under -L find walks on into the link's target: list the links there too.
      q+=("$m") qd+=("$dd") qn+=("${sp%/}/$r") qh+=(-H)
    done < <(find_links_list "$S" "$md" "$left" "$mx" "$h")
    if [[ $ok == no ]]; then fl_why="the hook could not list the symlinks below ${qn[i-1]} in time"; ! over_time || return 1; fi
  done
  [[ -z "$fl_why" ]]
}
# find_links_add LINK yes|no ABS: adds LINK to fls, whether it is a match itself to flx, and its
# absolute path ABS to fla; returns 1 with fl_why set past link_max or when it cannot be spelled
# plainly.
find_links_add() {
  [[ $link_named == no || $fl == yes || $2 == no ]] || link_fits "$1" || return 0
  if ((${#fls[@]} >= link_max)); then fl_why="more than $link_max symlinks among the matches to judge"; return 1; fi
  if [[ ! "$1$3" =~ ^[A-Za-z0-9_./@%+:,=-]+$ ]]; then fl_why="the hook cannot spell out the symlink $1 plainly"; return 1; fi
  fls+=("$1") flx+=("$2") fla+=("$3")
}
# link_fits LINK: find's own -name and -iname tests (fnm) may pass LINK. Only a plain chain of tests
# (fcx no), none of them from xargs, and a pattern find_excl would trust, rule a link out.
link_fits() {
  local b=$1 k p no=no
  [[ $fcx == no && $via_xargs == no ]] || return 0
  while [[ "$b" == */ ]]; do b=${b%/}; done
  b=${b##*/}
  case "$b" in '' | . | ..) return 0 ;; esac
  for ((k = 1; k < ${#fnm[@]}; k += 2)); do
    [[ "${fnm[k]}" != *[*?\{]* ]] || continue
    unmark "${fnm[k]}"; p=$um
    [[ "$p" != *'['* && "$p" != *\\* && "$p" != *'$'* && "$p" != *'`'* ]] || continue
    [[ "${fnm[k-1]}" != -iname ]] || shopt -s nocasematch
    # shellcheck disable=SC2053
    [[ "$b" == $p ]] || no=yes
    shopt -u nocasematch
    [[ $no == no ]] || return 1
  done
}
# find_links_list START MIN SECS MAX -H|-P: prints, NUL-separated, the symlinks below START at
# depth MIN to MAX (none: -1), then END once the listing is whole. -H follows START itself when it
# is a link, and no link below it; perl's alarm stops find after SECS seconds, and an error (unreadable
# directory, no perl) leaves END out.
find_links_list() {
  local fd=()
  (($4 < 0)) || fd=(-maxdepth "$4")
  { perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' "$3" find "$5" "$1" -mindepth "$2" ${fd[@]+"${fd[@]}"} -type l -print0 && printf 'END\0'; } 2>/dev/null
}
# find_links_again DEST: judges as written where each link leads that find can hand to mv or cp (dynamic
# scope: a j xw base and find_links's). It has its own scan, of the links find's -name tests may pass
# (link_named): a tree's other links neither count against link_max nor refuse the command. Into a
# destination in a variable the hook does not know, a write it lets pass (check_write), only the links
# the scan found are judged: what it could not list is no reason to ask.
find_links_again() {
  local link_named=yes fl_done=no fl_why="" fls=() fla=() flx=() k
  find_links || { [[ "$1" == *['$`']* ]] && ! dir_word "$1" >/dev/null; } ||
    ask ls-find-links "find ${a[j]} $xw: $fl_why; name the paths, or run the command on each match yourself"
  for ((k = 0; k < ${#fls[@]}; k++)); do
    [[ ${flx[k]} == yes ]] && link_fits "${fls[k]}" || continue
    more=yes check_write "${fla[k]}" "$base" "find ${a[j]} $xw (a link the next run follows)"
  done
}
# find_bare WORD: WORD is the match itself: {} or ./{}, then only / and . parts ({}/, {}//, {}/.;
# #527), so a command taking it takes the start point itself as a bare {} does.
find_bare() {
  local r=${1#./}
  [[ "$r" == '{}'* ]] || return 1
  r=${r#'{}'}
  [[ "$r" =~ ^(/+(\./*)?)*$ ]]
}
# find_sh I: find -exec/-execdir/-ok/-okdir running `sh -c SCRIPT [NAME [ARG...]]` (bash, zsh, dash,
# ksh; command word at a[I], #515), called from analyze_simple's find (dynamic scope: a n j starts
# mind base depth xdel xl). SCRIPT is judged as `sh -c SCRIPT` alone is (analyze), with each
# reference to a match read as each start point: {} in SCRIPT, and $N, ${N}, $@ and $* when that
# argument holds {} ({}.bak is read the same way), and in a second pass as a name below it,
# START/MATCH (#527). Under -mindepth N >= 1 find does not yield the start itself: only START/MATCH. A start of . or .. (or X/., X/..) is
# read as itself too, as find yields it (`"$1"/../x`, `"$1"/.\./x` and `"$1"/link/x` lead from it),
# except where the match is a whole operand of rm, rmdir, mv or unlink (`rm -rf "$1"`): those refuse
# . and .., so there it is START/MATCH (find -exec rm's rule judges such a start by its contents;
# sh_whole marks those operands; only $N whose argument is {} or ./{} itself). Such a start keeps
# its last part (<dir>/.), as the shell's "$1.bak" is ./..bak. A script that names a match and runs rm, unlink, rmdir, mv or rsync is judged as rm -r START/* too
# (find -exec rm's rule). Under -execdir and -okdir the cwd is lost: it is each match's directory.
# What the hook cannot follow is asked: a match passed on through another expansion ($f of a for
# loop, ${1%.c}, $(...)), shift or set, $@ over several arguments, a start it cannot spell out
# plainly, or more judging passes than sh_max: starts x (separators + 3), twice that at default depth
# (each start is judged also as START/MATCH).
sh_max=600
find_sh() {
  local k hw=() hp=() hm=() ht hs hsd hS text matchy=no anym=no why="" whs="" hlost=$cwd_lost
  local hxw=${a[$1]##*/} ren='(^|[^A-Za-z0-9_-])(shift|getopts)($|[^A-Za-z0-9_-])'
  local res='(^|[;&|({[:space:]])set[[:space:]]+(--|[^-+[:space:]])'
  local rtk=$re_take
  local htx="" hrefs="" hdot=no hl
  # A write: a writing tool, sed or perl with -i, or a redirection, but none to /dev/null or the
  # like and no fd duplication (>&2, 2>&1): those leave a read-only script read-only (#566).
  local rwr=$re_write
  local hwt=""
  # A find in the script can delete or run rm itself (-delete, -exec rm): the symlink pass too.
  local rfd=$re_find
  for ((k = $1 + 1; k < n; k++)); do
    ht=${a[k]//$MKBR/$BR}
    case "$ht" in
      ';') break ;;
      +) ((${#hw[@]} == 0)) || [[ "${hw[${#hw[@]}-1]}" != '{}' ]] || break ;;
    esac
    hw+=("$ht")
  done
  ((${#hw[@]})) || return 0
  sh_cidx "${hw[@]}"
  # fish's other script options (--command=, -C) are not followed here: asked (#594).
  if [[ $hxw == fish ]]; then
    fish_cidx "${hw[@]}"
    local fok=no
    if ((${#fsc[@]} == 1 && shc >= 0 && shc < ${#hw[@]})) && [[ "${fsc[0]}" == "${hw[shc]}" ]]; then fok=yes; fi
    if [[ $fok == no && ${#fsc[@]} -gt 0 ]]; then ask ls-find-fish "find ${a[j]} fish: options the hook does not follow under find; use fish -c SCRIPT alone"; return 0; fi
  fi
  ((shc >= 0 && shc < ${#hw[@]})) || return 0
  # A script holding an expansion the hook cannot see runs code it cannot judge (#594).
  if [[ "${ax[$1 + 1 + shc]:-0}" == 1 ]]; then
    glob_refuse ls-unspelled "find ${a[j]} $hxw -c" "its script holds an expansion the hook cannot spell out (\$NAME, \$(...), a backquote), which the shell runs as code; put the commands in the script itself"
    return 0
  fi
  # A newline in the script (\035, tokenize) ends a command, for sh_whole and the count (#588).
  unmark "${hw[shc]}"; text=${um//$'\035'/$'\n'}
  ((shc + 1 >= ${#hw[@]})) || hp=("${hw[@]:shc+1}")
  [[ "$text" != *'{}'* ]] || matchy=yes
  for ((k = 0; k < ${#hp[@]}; k++)); do
    hm[k]=no
    [[ "${hp[k]}" == *'{}'* ]] || continue
    hm[k]=yes matchy=yes
    ((k == 0)) || anym=yes
    ht="/${hp[k]%/}/"
    if [[ "$ht" == */../* ]]; then
      glob_refuse ls-find-dotdot "find ${a[j]} $hxw ${hp[k]}" "a {} word with a .. part leads from each match to where the hook cannot know; name the path"
    elif [[ "${a[j]}" == -execdir || "${a[j]}" == -okdir ]] && [[ "${hp[k]}" != '{}'* && "${hp[k]}" != './{}'* ]]; then
      glob_refuse ls-find-brace-pos "find ${a[j]} $hxw ${hp[k]}" "{} not at the start of the word means different paths to different finds; use {} or ./{}"
    fi
  done
  if [[ $matchy == yes ]]; then
    if [[ "$text" =~ $ren || "$text" =~ $res ]]; then why="shift or set renumbers the arguments that hold the matches"; fi
    [[ ! "$text" =~ $rtk ]] || { xdel=yes xl="${xl:+$xl/}$hxw -c"; }
    # Each start is a judging pass of the whole script (two for a start of . or ..), each command
    # of it costing about what two starts do.
    # One external count: a bash 3.2 pattern substitution over a long script is quadratic.
    k=$(printf '%s' "$text" | tr -cd ';&|\n' | wc -c) k=$((k + 0))
    # At default depth each start is two passes: itself and START/MATCH below it (#527).
    if ((${#starts[@]} * (k + 3) * (mind > 0 ? 1 : 2) > sh_max)); then
      why="${#starts[@]} start points times a script of $((k + 1)) commands is too much to judge in time"
    fi
  fi
  case "${a[j]}" in -execdir | -okdir) cwd_lost="find ${a[j]}" ;; esac
  if [[ $matchy == no ]]; then analyze "$text" "$base" $((depth + 1)); cwd_lost=$hlost; return 0; fi
  # A cd in the script moves the cwd a match find yields relative to its own (a relative start) is
  # read from (#594): such a start is spelled as typed, so the paths after the cd resolve from
  # where it leads. Under -execdir/-okdir a cd leaves the match's directory, which the hook
  # does not follow. hcdo: a cd to anywhere but a match ("$1", {}) in a script that deletes or
  # moves: what lies below where a relative match then leads is more than the hook judges (it
  # judges START/* from find's own cwd), so it is asked as well (hrel: a start spelled relative).
  local hcd=no hr hcdo=no hrel=no hct re_cdm='(^|[;&|({[:space:]])(cd|pushd)[[:space:]]+(--[[:space:]]+)?("\$\{?[0-9]\}?"|\$\{?[0-9]\}?|"\{\}"|\{\})($|[;&|)[:space:]])'
  [[ ! "$text" =~ (^|[^A-Za-z0-9_.-])(cd|pushd|popd)($|[^A-Za-z0-9_.-]) ]] || hcd=yes
  if [[ $hcd == yes ]]; then
    case "${a[j]}" in -execdir | -okdir) why="a cd in the script leaves the match's directory, where ${a[j]} runs it" ;; esac
    hct=$text
    while [[ "$hct" =~ $re_cdm ]]; do hct=${hct/"${BASH_REMATCH[0]}"/ }; done
    [[ ! "$hct" =~ (^|[^A-Za-z0-9_.-])(cd|pushd|popd)($|[^A-Za-z0-9_.-]) || ! "$text" =~ $rtk ]] || hcdo=yes
  fi
  for hs in "${starts[@]}"; do
    [[ -z "$why" ]] || break
    hsd=$hs
    while [[ "$hsd" == */ && "$hsd" != / ]]; do hsd=${hsd%/}; done
    hl=""
    case "$hsd" in
      . | ..) hl=$hsd hsd=. ;;
      */. | */..) hl=${hsd##*/} hsd=${hsd%/*} hsd=${hsd:-/} ;;
    esac
    cwd_lost=$hlost
    if lost_rel "$hs" || ! hS=$(expand "$hsd" "$base"); then whs="the hook cannot spell out the start $hs"; continue; fi
    # A relative start, before a cd in the script: as typed (#594).
    unmark "$hsd"; hr=$um
    if [[ $hcd == yes && "$hr" =~ ^[A-Za-z0-9_.@%+:,=-][A-Za-z0-9_./@%+:,=-]*$ ]]; then hS=$hr hrel=yes; fi
    # A start of . or .. keeps its last part: the shell's "$1.bak" is ./..bak, not <dir>.bak (#515).
    if [[ -n "$hl" ]]; then hS="${hS%/}/$hl" hsd=""; fi
    case "${a[j]}" in -execdir | -okdir) cwd_lost="find ${a[j]}" ;; esac
    if ((mind > 0)); then find_sh_pass "${hS%/}/MATCH" "$text" || break
    elif [[ -n "$hsd" ]]; then
      # A match below the start too ("$1.bak" of ../x is ../x.bak, #527).
      find_sh_pass "$hS" "$text" || break
      find_sh_pass "${hS%/}/MATCH" "$text" || break
    else
      # A start of . or ..: itself, but START/MATCH as a whole rm/rmdir/mv/unlink operand.
      if [[ $hdot == no ]]; then
        hdot=yes hrefs="{}$US\"{}\"$US'{}'"
        for ((k = 0; k < ${#hp[@]}; k++)); do
          # Only an argument that is the match itself: {}/x is judged from the start itself.
          [[ "${hp[k]}" == '{}' || "${hp[k]}" == './{}' ]] || continue
          hrefs+="$US\"\${$k}\"$US\${$k}"
          ((k > 9)) || hrefs+="$US\"\$$k\"$US\$$k"
          if [[ $anym == yes && $k == 1 && ${#hp[@]} == 2 ]]; then
            hrefs+="$US\"\$@\"$US\$@$US\"\${@}\"$US\"\$*\"$US\$*"
          fi
        done
        # It fails closed: no rewritten script, no pass.
        if ! htx=$(sh_whole "$hrefs" "$text") || [[ -z "$htx" && -n "$text" ]]; then
          why="the hook could not read the script for the start $hs"; break
        fi
      fi
      find_sh_pass "$hS" "$htx" "${hS%/}/MATCH" || break
      find_sh_pass "${hS%/}/MATCH" "$text" || break
    fi
  done
  # Symlinks among the matches (#541), for a script that deletes, moves, writes or runs find (or
  # any, under -L): each one a match too, read as the link's path, and under -L as a match below it.
  [[ "$text" != *'>'* ]] || hwt=$(printf '%s' "$text" | sed -E 's#[0-9]*&?>>?[[:space:]]*/dev/(null|stdout|stderr|tty|fd/[0-9]+)([^A-Za-z0-9_/.-]|$)#\2#g; s#[0-9]*[<>]&[0-9-]+##g')
  [[ "$text" == *'>'* ]] || hwt=$text
  if [[ -z "$why" ]] && [[ $fl == yes || "$text" =~ $rtk || "$hwt" =~ $rwr || "$text" =~ $rfd ]]; then
    find_links || whs=$fl_why
    for ((k = 0; k < ${#fls[@]}; k++)); do
      hs=${fls[k]}
      case "${a[j]}" in -execdir | -okdir) hs=${fla[k]} ;; esac
      [[ ${flx[k]} == no ]] || find_sh_pass "$hs" "$text" || break
      [[ $fl == no ]] || find_sh_pass "$hs/MATCH" "$text" || break
    done
  fi
  # A start or a scan the hook could not read whole: the rest is judged all the same.
  why=${why:-$whs}
  cwd_lost=$hlost
  if [[ $hcdo == yes && $hrel == yes && -z "$why" ]]; then why="a cd in the script leads each relative match where the hook cannot judge everything below it"; fi
  [[ -z "$why" ]] || ask ls-find-sh "find ${a[j]} $hxw -c: $why; name the paths, or run the command on each match yourself"
}
# sh_whole REFS TEXT: prints TEXT with each word that is one of REFS (US-separated) and a whole
# operand of rm, rmdir, mv or unlink (the command word first in its list, after then, do, else, {,
# !, command, exec, nohup or time) spelled XMATCHX515 (find_sh). One awk call: no bash pattern
# substitution over a long script.
sh_whole() {
  printf '%s' "$2" | awk -v refs="$1" '
    BEGIN { n = split(refs, R, "\037"); for (i = 1; i <= n; i++) isref[R[i]] = 1; RS = "\001" }
    {
      s = $0; out = ""
      while (length(s) > 0) {
        if (match(s, /[;&|\n]/)) { seg = substr(s, 1, RSTART - 1); sep = substr(s, RSTART, 1); s = substr(s, RSTART + 1) }
        else { seg = s; sep = ""; s = "" }
        if (seg ~ /^[ \t]*((then|do|else|\{|!|command|exec|nohup|time)[ \t]+)*([^ \t]*\/)?g?(rm|rmdir|mv|unlink)([ \t]|$)/) {
          r = ""; t = seg
          while (match(t, /[^ \t]+/)) {
            w = substr(t, RSTART, RLENGTH)
            r = r substr(t, 1, RSTART - 1) ((w in isref) ? "XMATCHX515" : w)
            t = substr(t, RSTART + RLENGTH)
          }
          seg = r t
        }
        out = out seg sep
      }
      printf "%s", out
    }'
}
# find_sh_pass S TEXT [M]: one judging pass of find_sh's script TEXT (dynamic scope: hp hm anym base
# depth), each match read as S, and XMATCHX515 (sh_whole) as M; returns 1 with why set when the hook
# cannot follow a match.
find_sh_pass() {
  local hS=$1 ht=$2 hv k
  [[ "$hS" =~ ^[A-Za-z0-9_./@%+:,=-]+$ ]] || { why="the hook cannot spell out the start $hs plainly"; return 1; }
  [[ -z "${3:-}" ]] || ht=${ht//XMATCHX515/$3}
  ht=${ht//'{}'/$hS}
  # ${N} first, then $N ($10 is ${1}0 to the shell too); a match argument is spelled out, any
  # other is left to analyze, as alone.
  for ((k = ${#hp[@]} - 1; k >= 0; k--)); do
    [[ ${hm[k]} == yes ]] || continue
    hv=${hp[k]}
    [[ "$hv" != './{}'* ]] || hv=${hv#./}
    unmark "${hv//'{}'/$hS}"; hv=$um
    [[ "$hv" =~ ^[A-Za-z0-9_./@%+:,=-]+$ ]] || { why="the hook cannot spell out the match $hv plainly"; return 1; }
    ht=${ht//"\${$k}"/$hv}
    ((k > 9)) || ht=${ht//"\$$k"/$hv}
    if [[ $anym == yes ]] && ((k == 1)); then
      if ((${#hp[@]} == 2)); then
        ht=${ht//'${@}'/$hv} ht=${ht//'${*}'/$hv} ht=${ht//'$@'/$hv} ht=${ht//'$*'/$hv}
      else
        case "$ht" in *'$@'* | *'$*'* | *'${@}'* | *'${*}'*) why="\$@ holds several arguments"; return 1 ;; esac
      fi
    fi
  done
  # Any other expansion may carry a match where the hook cannot follow it: what is left once the
  # ones analyze judges (or that hold no match) are taken out must hold no $ or backquote.
  hv=$ht
  for k in '$HOME' '${HOME}' '$PWD' '${PWD}' '$TMPDIR' '${TMPDIR}' '$#' '${#}' '$?' '$$' '$!' '$-'; do
    hv=${hv//"$k"/}
  done
  for ((k = 0; k < ${#hp[@]}; k++)); do
    [[ ${hm[k]} == no ]] || continue
    hv=${hv//"\${$k}"/}
    ((k > 9)) || hv=${hv//"\$$k"/}
  done
  [[ $anym == yes ]] || { hv=${hv//'$@'/} hv=${hv//'$*'/} hv=${hv//'${@}'/} hv=${hv//'${*}'/}; }
  case "$hv" in *'$'* | *'`'*) why="it passes a match on through an expansion the hook cannot follow (a for loop's variable, \${1%...}, \$(...))"; return 1 ;; esac
  analyze "$ht" "$base" $((depth + 1))
}
# find_plain: find -exec/-execdir/-ok/-okdir running truncate, tee, dd, shred, rsync, git, touch,
# sed, perl or find itself (#566), called from analyze_simple's find (dynamic scope: a j xa xc
# starts mind fl base depth). The command is judged as run alone, each {} word read as each start
# point and as a name below it, START/MATCH (only that under -mindepth N >= 1): `find ~ -exec
# truncate -s0 {} \;` truncates below ~, and an -exec'd `find ../x -delete` deletes ../x as it does
# alone. A command that writes or deletes through a {} word (sed and perl only with -i, git only
# clean, find only with -delete or -exec...) is judged once more per symlink among the matches
# (find_links), {} read as that link, and under -L as a match below it. git clean under -execdir or
# -okdir cleans each match's directory, which the hook cannot know: refused.
find_plain() {
  local pk pw=no px=no ps pm pms=()
  case "$xc" in
    truncate | tee | dd | shred | rsync | touch) pw=yes ;;
    sed | perl) [[ ! " ${xa[*]:1} " =~ [[:space:]](-[A-Za-z]*i|--in-place) ]] || pw=yes ;;
    find) [[ ! " ${xa[*]:1} " =~ [[:space:]]-(delete|rm|exec|execdir|ok|okdir|fprint0?|fprintf|fls)[[:space:]] ]] || pw=yes ;;
    git)
      if [[ " ${xa[*]:1} " == *" clean "* ]]; then
        pw=yes
        case "${a[j]}" in
          -execdir | -okdir) glob_refuse ls-find-git-clean "find ${a[j]} git clean" "it cleans each match's directory, which the hook cannot know; use git -C with an absolute path"; return 0 ;;
        esac
      fi ;;
  esac
  # Under -execdir/-okdir a relative word of a command that writes or deletes runs from each match's
  # directory (xpr, collected above as for rm or cp); a read-only one's is no concern.
  if [[ $pw == yes ]]; then
    for pm in ${xpr[@]+"${xpr[@]}"}; do
      glob_refuse ls-find-execdir-rel "find ${a[j]} $xw $pm" "it runs in each match's directory, which the hook cannot know; use an absolute path"
    done
  fi
  for pm in "${xa[@]:1}"; do [[ "$pm" != *'{}'* ]] || px=yes; done
  if [[ $px == no ]]; then analyze_simple ";" "$base" "$depth" "${xa[@]}"; return 0; fi
  for ps in "${starts[@]}"; do
    ps=${ps%/} ps=${ps:-/} pms=("$ps" "${ps%/}/MATCH")
    ((mind == 0)) || pms=("${ps%/}/MATCH")
    for pm in "${pms[@]}"; do find_plain_run "$pm" no; done
  done
  [[ $pw == yes ]] || return 0
  find_links || ask ls-find-links "find ${a[j]} $xc: $fl_why; name the paths, or run the command on each match yourself"
  for ((pk = 0; pk < ${#fls[@]}; pk++)); do
    pm=${fls[pk]}
    case "${a[j]}" in -execdir | -okdir) pm=${fla[pk]} ;; esac
    [[ ${flx[pk]} == no ]] || find_plain_run "$pm" yes
    [[ $fl == no ]] || find_plain_run "$pm/MATCH" yes
  done
}
# find_plain_run M LINK: find_plain's command judged once, every {} word read with {} as M. A ./{}
# word reads a start from the cwd (./ dropped, as for rm above), and a link as find spells it (kept,
# but under -execdir/-okdir, where M is the link's absolute path); a word with a .. part, refused
# above, is left out.
find_plain_run() {
  local pb=("${xa[@]}") pk pr
  for ((pk = ${#pb[@]} - 1; pk > 0; pk--)); do
    pr=${pb[pk]}
    [[ "$pr" == *'{}'* ]] || continue
    if [[ $2 == no ]]; then [[ "$pr" != './{}'* ]] || pr=${pr#./}
    else case "${a[j]}:$pr" in -execdir:./{}* | -okdir:./{}*) pr=${pr#./} ;; esac; fi
    if [[ "/${pr%/}/" == */../* ]]; then unset 'pb[pk]'; else pb[pk]=${pr//'{}'/$1}; fi
  done
  analyze_simple ";" "$base" "$depth" "${pb[@]}"
}
# re_noset: commands that set no variable of the shell that runs them.
re_noset='(find|gfind|bfs|fd|fdfind|rm|rmdir|unlink|ls|echo|true|false|:|cat|grep|rg|mkdir|touch|cp|mv|ln|install|rsync|truncate|chmod|cd|pwd|wc|head|tail|sort|uniq|sed|awk|jq|git|gh)'
# lit_sure WORD: sets lsv to the value of WORD, $NAME or ${NAME}, when that is known for certain: one
# literal assignment, of plain characters and spaces, in this shell, with nothing between it and
# here that could set a variable (lits_sure), outside every compound command, function and
# substitution, and no IFS in the text (it splits $NAME). Anything else is unknown.
lsv=""
lit_sure() {
  unmark "$1"
  [[ "${depth:-0}" == 0 && ${cursub:-1} == 0 && ${cd_ctx:-1} == 0 && ${func_seen:-yes} == no && ${lits_sure:-no} == yes && "$vars_text" != *IFS* ]] || return 1
  [[ "$um" =~ ^\$(\{[A-Za-z_][A-Za-z0-9_]*\}|[A-Za-z_][A-Za-z0-9_]*)$ ]] || return 1
  ! tied_moved "$um" && lsv=$(subst_var "$um") && [[ "$lsv" =~ ^[A-Za-z0-9_./@%+:,=*?\ -]+$ ]]
}
# lit_dir WORD BASE FLAG: sets lsv to the absolute path WORD, a cd target that starts with a $NAME the
# hook recorded, spells (#699): plain characters only, so no shell splits or globs an unquoted one.
# FLAG is the word's (ax): only 1 is an expansion, as '$NAME' is a directory of that name. Not in a
# substitution: they are judged last, when assignments that come after them are recorded too.
lit_dir() {
  [[ $3 == 1 && $cursub == 0 ]] || return 1
  unmark "$1"
  [[ "$um" == '$'* && "$vars_text" != *IFS* ]] && ! subst_word "$1" "$2" || return 1
  [[ "$um" =~ ^\$\{?([A-Za-z_][A-Za-z0-9_]*) && "$vars_dollar" != *" ${BASH_REMATCH[1]} "* ]] || return 1
  ! tied_moved "$1" && lsv=$(subst_var "$um") && [[ "$lsv" =~ ^/[A-Za-z0-9_./@%+:,=-]*$ ]]
}
# unread K: word K of a holds an expansion the hook cannot spell out. The flags (ax) are only this
# command's own at the top level: a command find runs is judged with its caller's.
unread() {
  [[ "${a[$1]}" == *['$`']* ]] && { ((${find_lvl:-0} > 0)) || [[ "${ax[$1]:-0}" == 1 ]]; } && ! subst_word "${a[$1]}" "$base"
}
# splice K WORD...: word K of a (and its flag in ax) replaced by WORDs, which hold no expansion.
splice() {
  local k=$1 w z=(); shift
  for w; do z+=(0); done
  a=("${a[@]:0:k}" "$@" "${a[@]:k+1}") ax=("${ax[@]:0:k}" ${z[@]+"${z[@]}"} "${ax[@]:k+1}") n=${#a[@]}
}
# find_words: find's own words that hold an expansion (`X=-delete; find hm/ $X` deletes). A start
# stays as typed, with its value in fvals when known for certain (lit_sure), for find_links. A value
# with an option or a space in it is read as the words it makes, in place (find_starts reads the
# starts as typed too). fw_wide: a value held a space, which zsh keeps as one word, or named a test:
# no test of find's then keeps a start from being taken. An unknown word that can be an action is
# refused: any but the first operand, the value of a test (-name "$P"), a path below a variable ($D/src) and a quoted absolute path
# (quoted_abs). So is an unknown command after -exec (the -exec loop). With -fprint and the like,
# whose file is not judged (#902), or an unread word inside -exec, a value is not read for
# find_links: the scan asks.
act_why="a word the hook cannot read may be an action such as -delete; write it out (a start path as \"\$NAME/\")"
find_words() {
  local k t prev="" nop=0 expr=no inx=no lw=() fpr=no xun=no
  for ((k = 0; k < n; k++)); do
    t=${a[k]}
    if [[ $inx == yes ]]; then
      if [[ "$prev" == -exec* || "$prev" == -ok* ]] && unread "$k" && lit_sure "$t"; then
        read -r -a lw <<<"$lsv"; lit_used=yes
        splice "$k" ${lw[@]+"${lw[@]}"}; t=${a[k]:-}
      fi
      # An unread word may end -exec (`P=';'`), so a literal end after it may not be one: a start
      # in a variable then asks (fpr), and an action or no end at all is refused (xun).
      [[ "$prev" == -exec* || "$prev" == -ok* ]] || ! unread "$k" || xun=yes fpr=yes
      # So may a brace expansion or a glob (`{\;,x}`, `[;]` beside a file named `;`).
      um=${t//'{}'/}
      [[ "$um" != *['*?[{']* ]] || xun=yes fpr=yes
      [[ "$t" != ';' ]] || inx=no xun=no
      [[ "$t" != + || "${prev//$MKBR/$BR}" != '{}' ]] || inx=no xun=no
      if [[ $xun == yes && "$t" =~ ^-(exec|execdir|ok|okdir|delete|rm|fprint0?|fprintf|fls)$ ]]; then glob_refuse ls-cmd-expansion "find $t" "$act_why"; fi
      prev=$t; continue
    fi
    if unread "$k"; then
      if lit_sure "$t"; then
        if [[ "$lsv" == *' '* || "$lsv" == -* ]]; then
          read -r -a lw <<<"$lsv"; lit_used=yes
          [[ ! "$lsv" =~ \ |^-(i?name|type|mindepth|maxdepth)$ ]] || fw_wide=yes
          # As typed too: quoted, a value with spaces is one test's value.
          if [[ $expr == yes && "$prev" =~ ^$re_findval$ ]]; then
            splice "$k" "$t" ${lw[@]+"${lw[@]}"}; prev=""; continue
          fi
          splice "$k" ${lw[@]+"${lw[@]}"}; k=$((k - 1)); continue
        fi
        fvals+=("$t" "$lsv")
      elif [[ "$prev" =~ ^$re_findval$ ]] || { [[ $expr == no ]] && ((nop == 0)); }; then
        # Unless the command sets it to one, where lit_sure does not read it (`true && X='hm -delete'`).
        ! holds_action "$t" || glob_refuse ls-cmd-expansion "find $um" "$act_why"
      else
        unmark "$t"
        [[ "$um" =~ ^\$(\{[^}]*\}|[A-Za-z_][A-Za-z0-9_]*|\(\.\.\.\))/ ]] || quoted_abs "$um" || glob_refuse ls-cmd-expansion "find $um" "$act_why"
      fi
    fi
    # The value of a test or an action, whatever it looks like.
    if [[ "$prev" =~ ^($re_findval|$re_findarg)$ ]]; then
      if [[ "$prev" == -fprintf ]]; then prev=-printf; else prev=""; fi
      continue
    fi
    case "$t" in
      -fprint | -fprint0 | -fprintf | -fls) fpr=yes expr=yes ;;
      -O* | -f | --) ;;
      -*[!HLPEXdsx-]*) case "$t" in -exec | -execdir | -ok | -okdir) inx=yes ;; esac; expr=yes ;;
      -[HLPEXdsx]*) ;;
      -* | '!' | '(' | ')' | $'\024'* | $'\025'*) expr=yes ;;
      *) nop=$((nop + 1)) ;;
    esac
    prev=$t
  done
  [[ $inx == no || $xun == no ]] || glob_refuse ls-cmd-expansion "find -exec" "$act_why"
  [[ $fpr == no ]] || fvals=()
}
# holds_action WORD: WORD names a variable that the command's text sets, or loops over, with an action
# of find's in the value. "$NAME" as the value of a test is one word, and no action; elsewhere it is
# one only when the value begins with it (`x="run with -delete"; find "$x"` names a path).
holds_action() {
  local r nm one=no txt act='(delete|rm|exec|execdir|ok|okdir|fprint0?|fprintf|fls)' at=$'\003'
  [[ "$vars_text" =~ -$act ]] || return 1
  # A for loop's words up to $act, which may stand inside quotes: a `;` or a newline ends them, but
  # not one that is quoted or after a backslash.
  # The text of a `$(...)` (nested up to three deep) or of backticks is no value: a command runs there.
  local sq="'[^']*" bt='`[^`]*`' sub='' dq list k
  for k in 1 2 3; do sub="\\(([^()\"'\\]|\\\\.|\"([^\"\\]|\\\\.)*\"|$sq'${sub:+|$sub})*\\)"; done
  dq="\"([^\"\\\$\`]|\\\\.|$bt|\\\$+([^\"\\\$\`(]|\\\\.|$bt|$sub))*\\\$*"
  list="([^;\"'\\\$\`"$'\n'"]|\\\\.|$bt|$dq\"|$sq'|\\\$+([^;\"'\\\$\`("$'\n'"]|\\\\.|$bt|$dq\"|$sq'|$sub))*\\\$*($dq|$sq)?"
  unmark "$1"; r=$um
  if quoted_one "$r"; then
    [[ ! "$prev" =~ ^$re_findval$ ]] || return 1
    one=yes
  fi
  # The - of each action becomes $at. `lane-delete` and `-executable` hold none; `$E-delete` does, as
  # $E may be empty, and so does what follows an escape (`$'a\n-delete'`).
  txt=$(LC_ALL=C sed -E -e 's/(\$\{?[A-Za-z0-9_]+|\\[A-Za-z0-9]+)-/\1'$'\001''/g' -e 's/([A-Za-z0-9_.\/-])-/\1'$'\002''/g' \
    -e "s/[-"$'\001'"]$act([^A-Za-z0-9_"$'\002'"]|\$)/$at\1\2/g" <<<"$vars_text") || return 0
  while [[ "$r" =~ \$\{?([A-Za-z_][A-Za-z0-9_]*) ]]; do
    nm=${BASH_REMATCH[1]} r=${r#*"${BASH_REMATCH[0]}"}
    if [[ $one == yes ]]; then
      [[ ! "$txt" =~ (^|[^A-Za-z0-9_])$nm\+?=\(?\\?\$?[\"\']?[^[:space:]\;\&\|\"\']*$at ]] || return 0
    else
      [[ ! "$txt" =~ (^|[^A-Za-z0-9_])$nm\+?=\(?\\?\$?($dq|\'[^\']*|[^[:space:]\;\&\|\"\']*)$at ]] || return 0
    fi
    [[ ! "$txt" =~ (^|[^A-Za-z0-9_])for[[:space:]]+${nm}[[:space:]]+in[[:space:]]$list$at ]] || return 0
  done
  return 1
}
# quoted_abs WORD: WORD starts with / and is quoted_one: a path, whatever its variables hold.
quoted_abs() { [[ "$1" == /* ]] && quoted_one "$1"; }
# quoted_one WORD: WORD stands in the command only as "WORD", a whole word, and holds no @ ("$@"
# makes many): the shell makes one word of it.
quoted_one() {
  [[ "$1" != *@* ]] || return 1
  local rest=" $cmd " qw="\"$1\""
  rest=${rest//$'\n'/ } rest=${rest//[;()]/ }
  [[ "$rest" == *" $qw "* ]] || return 1
  rest=${rest//" $qw"/}
  [[ "$rest" != *"$1"* ]]
}
# find_starts WORD...: adds every start path among find's WORDs to starts and reads -H, -L and -P
# (fl, fh). bfs, which is the find of Claude Code's shells, takes a start anywhere, also after the
# expression and after `\;` or `{} +` (`find src -type f ../main -delete`, #901), so each word is a
# start but an option, a primary, an operator, a command after -exec and what is certainly the
# value of an option, a test or an action (the arity in BSD find, GNU find and bfs 4.1: re_findval,
# re_findarg; -depth and -exit take a number only). An unknown primary takes nothing. `.` when no
# start comes before the expression, and beside one in a spelling that only one find reads (-fPATH, -S,
# -jN, -LO2). Options: -H -L -P, BSD -E -X -d -s -x, in one word too, -f PATH
# (also -fPATH), -D LIST, -S NAME, -OLEVEL, -jN and --.
# A variable may hold an option (`OPTS=-L; find $OPTS ~`), so what follows one is no option's value.
# After the first start or a variable, options only add: -P no longer undoes -L.
find_starts() {
  local w t take="" top=yes got=no var=no inx=no prev="" unsure=no dot=no bsdf=no
  fl=no fh=no gargs=()
  for w; do
    if [[ $inx == yes ]]; then
      [[ "$w" != ';' ]] || inx=no
      [[ "$w" != + || "${prev//$MKBR/$BR}" != '{}' ]] || inx=no
      prev=$w; continue
    fi
    if [[ $take == int ]]; then
      take=""
      [[ ! "$w" =~ ^[-+]?[0-9]+$ ]] || continue
    fi
    if [[ -n "$take" ]]; then
      [[ $bsdf == no ]] || starts+=("$w")
      [[ $take == val2 ]] || bsdf=no
      case $take in
        path) starts+=("$w") got=yes take="" ;;
        # The starts a file lists: the hook cannot read them.
        files0) starts+=("\$(cat $w)") take="" ;;
        val2) take="val"; find_arg "$w" ;;
        *) take=""; find_arg "$w" ;;
      esac
      continue
    fi
    if [[ ! "$w" =~ ^-(false|flags|fls|follow|fprint0?|fprintf|fstype|files0-from)$ && "$w" =~ ^-([HLPEXdsx]*)f(.+)$ ]]; then
      starts+=("${BASH_REMATCH[2]}")
      find_flags "${BASH_REMATCH[1]}"; dot=yes
      continue
    fi
    if [[ "$w" == *['$`']* ]] && ! subst_word "$w" "$base"; then
      var=yes
      # "${X}" stays a start the hook cannot read, as it is everywhere else (its braces are marked).
      if [[ "$w" != *[$MK]* ]] && lit_sure "$w" && [[ "$lsv" =~ ^(-[HLPEXdsx]+|-O[0-9]*|-D|-[HLPEXdsx]*f|--)$ ]]; then w=$lsv lit_used=yes
      else starts+=("$w") got=yes; continue; fi
    fi
    if [[ "$w" =~ ^-([HLPEXdsx]*)([fDS]|[Oj].*)?$ && "$w" != - ]]; then
      t=${BASH_REMATCH[2]}
      find_flags "${BASH_REMATCH[1]}"
      case "$w" in -O* | -D) ;; *[OjDS]*) dot=yes ;; esac
      case "$t" in f) take="path" ;; D | S) [[ $var == yes ]] || take="val" ;; esac
      continue
    fi
    # Before any start, macOS's find reads -fprint0 as -f print0, and what follows as a start.
    [[ $top == no || ( $got == yes && $var == no ) || "$w" != -f* ]] || bsdf=yes
    case "$w" in
      --) continue ;;
      -exec | -execdir | -ok | -okdir) inx=yes ;;
      -depth | -exit) take=int ;;
      -files0-from) take="files0" ;;
      -fprintf) take=val2 ;;
      -?*) [[ ! "$w" =~ ^($re_findval|$re_findarg)$ ]] || take="val" ;;
      '!' | '(' | ')' | $'\024'* | $'\025'*) ;;
      *)
        # A first `,` is a path to bfs, a later one an operator.
        if [[ "$w" != , && "$w" != $'\023' || $top == yes ]]; then starts+=("$w") got=yes; continue; fi ;;
    esac
    [[ $top == no || ( $got == yes && $dot == no ) ]] || starts+=(.)
    top=no
  done
  [[ $top == no || ( $got == yes && $dot == no ) ]] || starts+=(.)
}
# xin_start: xargs's input may be a start of this find (its words: a): it is appended, or the -I
# replace string stands in a word. Not as the value of a test (`-name %`): -I puts the input in as one
# word. That counts only where each word before it is certain, and for no test that some find reads as an
# option or another primary (-D, -S; -fPATH).
xin_start() {
  local k t rs=${xrepl//$MKBR/$BR} inx=no prev="" skip=0 sure=yes
  [[ -n "$rs" ]] || return 0
  [[ $fw_wide == no ]] || sure=no
  for ((k = 0; k < n; k++)); do
    t=${a[k]//$MKBR/$BR}
    if [[ "$t" == *"$rs"* ]]; then
      [[ $inx == no && $sure == yes && "$prev" =~ ^$re_findval$ && ! "$prev" =~ ^-[DSf] ]] || return 0
      # Unquoted braces, a glob or an expansion in this word may make more words of it (`{a,%}`).
      [[ "${t//'{}'/}" != *['*?[{']* ]] || return 0
      if [[ "$t" == *['$`']* ]] && ! subst_word "$t" "$base"; then unmark "$t"; quoted_one "$um" || return 0; fi
      prev=""; continue
    fi
    # An expansion, a glob or braces may make more words than one, or none.
    [[ "$t" != *['$`']* ]] || subst_word "$t" "$base" || sure=no
    [[ "$t" == *[$MK]* || "${t//'{}'/}" != *['*?[{']* ]] || sure=no
    if [[ $inx == yes ]]; then
      [[ "$t" != ';' && ( "$t" != + || "$prev" != '{}' ) ]] || inx=no
      prev=$t; [[ $inx == yes ]] || prev=""
      continue
    fi
    if ((skip > 0)); then skip=$((skip - 1)); continue; fi
    if [[ "$prev" =~ ^$re_findval$ ]]; then prev=""; continue; fi
    case "$t" in
      -exec | -execdir | -ok | -okdir) inx=yes ;;
      -fprintf) skip=2 ;;
      -fprint | -fprint0 | -fls | -files0-from) skip=1 ;;
    esac
    prev=$t
  done
  return 1
}
# find_flags LETTERS: -H, -L and -P among find's options (find_starts). -L follows every symlink
# below the starts (#541); the last of the three counts. -H follows only a start that is a symlink.
find_flags() {
  local t=$1 first=no
  [[ $got == yes || $top == no || $var == yes ]] || first=yes
  while [[ -n "$t" ]]; do
    case "$t" in
      L*) fl=yes ;;
      H*) fh=yes; [[ $first == no ]] || fl=no ;;
      P*) [[ $first == no ]] || fl=no fh=no ;;
    esac
    t=${t#?}
  done
}
# find_arg WORD: the value of one of find's tests (find_starts). An unquoted glob or brace expansion
# may make more words than the value (gargs: find_globs). A variable that is not surely one word may
# leave none, and then the next primary is the value and what follows that one a start: from there on
# a value that names something, or a path, counts as a start too (unsure).
find_arg() {
  if [[ "$1" == *['$`']* ]] && ! subst_word "$1" "$base"; then
    unmark "$1"
    quoted_one "$um" || unsure=yes
  elif [[ $unsure == yes ]] && { [[ "$1" == */* || "$1" == .. || "$1" == \~* ]] || [[ -e "$base/$1" || -L "$base/$1" ]]; }; then starts+=("$1"); fi
  if [[ "$1" != *[$MK]* && "$1" == *["*?[{"]* ]]; then gargs+=("$1"); fi
}
# find's tests and options that take a value, the word after them; re_findarg: those whose value a
# variable may not hold unread (a file find writes or reads starts from).
re_findval='(-D|-i?name|-i?path|-i?wholename|-i?regex|-i?lname|-[aBcm]?newer|-newer[aBcmt][aBcmt]|-samefile|-size|-perm|-user|-group|-uid|-gid|-[aBcm]time|-[aBcm]min|-maxdepth|-mindepth|-type|-xtype|-fstype|-inum|-links|-used|-context|-flags|-regextype|-printf|-since|-[aBcm]since|-limit|-xattrname|-S)'
re_findarg='(-fprint|-fprint0|-fprintf|-fls|-files0-from)'
# fd_exec: fd (and fdfind) with -x/--exec or -X/--exec-batch, judged as `find PATH/... -exec CMD {} \;`:
# fd follows a PATH that is a link and never yields PATH itself. {.} and {//} are read as {}, the
# last with PATH among them, {/} and {/.} as a name in the cwd. The first operand is the pattern. A
# word the hook cannot read past the pattern and one path may be -x, and is refused as find's is.
fd_exec() {
  local k t o ch nop=0 ends=no fdl=() ps=() cws=() md=(-mindepth 1) lw=() take="" pat=no wide=no bo='{' bc='}' p2='{//}' p1='{/}' p3='{/.}'
  for ((k = 0; k < n; k++)); do
    t=${a[k]}
    if [[ -n "$take" ]]; then [[ $take != path && $wide == no ]] || ps+=("$t"); take=""; continue; fi
    if [[ $ends == no ]] && unread "$k"; then
      if lit_sure "$t" && [[ "$lsv" == *' '* || "$lsv" == -* ]]; then
        read -r -a lw <<<"$lsv"; lit_used=yes
        # zsh keeps a value with spaces one word: its last option takes nothing then, so the word
        # after it counts as a path too.
        [[ "$lsv" != *' '* ]] || wide=yes
        splice "$k" ${lw[@]+"${lw[@]}"}; k=$((k - 1)); continue
      fi
      unmark "$t"
      if ((nop >= 2)) && ! lit_sure "$t" && [[ ! "$um" =~ ^\$(\{[^}]*\}|[A-Za-z_][A-Za-z0-9_]*|\(\.\.\.\))/ ]] && ! quoted_abs "$um"; then
        glob_refuse ls-cmd-expansion "fd $um" "$act_why"
      fi
    fi
    o=""
    if [[ $ends == no ]]; then
      case "$t" in
        --) ends=yes; continue ;;
        --exec | --exec-batch) o=x ;;
        --exec=* | --exec-batch=*) a[k]=${t#*=}; k=$((k - 1)) o=x ;;
        --base-directory | --search-path) take="path"; continue ;;
        --base-directory=* | --search-path=*) ps+=("${t#*=}"); continue ;;
        --follow) fdl=(-L); continue ;;
        --and | --max-depth | --min-depth | --exact-depth | --exclude | --type | --extension | --size | --changed-within | --changed-before | \
          --change-newer-than | --change-older-than | --newer | --older | --owner | --format | --batch-size | --ignore-file | --color | --threads | \
          --max-results | --path-separator | --gen-completions | --hyperlink) take="val"; continue ;;
        --*) continue ;;
        -?*)
          o=${t#-}
          while [[ -n "$o" ]]; do
            ch=${o:0:1} o=${o:1}
            case "$ch" in
              L) fdl=(-L) ;;
              x | X) if [[ -n "$o" ]]; then a[k]=${o#=}; k=$((k - 1)); fi; o=x; break ;;
              C) if [[ -n "$o" ]]; then ps+=("${o#=}"); else take="path"; fi; o="" ;;
              [deEtSojc]) [[ -n "$o" ]] || take="val"; o="" ;;
            esac
          done
          [[ "$o" == x ]] || continue ;;
      esac
    fi
    if [[ "$o" != x ]]; then
      nop=$((nop + 1))
      if [[ $pat == no ]]; then pat=yes; else ps+=("$t"); fi
      continue
    fi
    # The command: up to a `;`, else to the end. Without a placeholder fd adds {}.
    cws=() ch=no lw=()
    while ((++k < n)); do
      t=${a[k]}
      [[ "$t" != ';' ]] || break
      # After a word that may be the end (`P=';'`), the rest may be paths, and a -x another command.
      if ((${#lw[@]})) && [[ "${lw[0]}" == end ]]; then
        case "$t" in
          --exec* | -x* | -X*) glob_refuse ls-cmd-expansion "fd $t" "$act_why" ;;
          -* | *['{}']* | *$'\021'*) ;;
          *) ps+=("$t") ;;
        esac
      elif ((${#cws[@]})) && unread "$k" && ! lit_sure "$t"; then lw=(end); fi
      if ((${#cws[@]} == 0)) && unread "$k" && lit_sure "$t"; then
        read -r -a lw <<<"$lsv"; lit_used=yes
        cws+=(${lw[@]+"${lw[@]}"}); continue
      fi
      # bash 3.2 keeps quotes in a replacement and ends a pattern at a quoted /: both in variables.
      t=${t//$'\021'/$bo} t=${t//$'\022'/$bc}
      case "$t" in *'{}'* | *'{.}'* | *'{/}'* | *'{//}'* | *'{/.}'*) ch=yes ;; esac
      [[ "$t" != *'{//}'* ]] || md=()
      t=${t//'{.}'/$bo$bc} t=${t//"$p2"/$bo$bc} t=${t//"$p1"/MATCH} t=${t//"$p3"/MATCH}
      cws+=("$t")
    done
    ((${#cws[@]})) || continue
    # xargs adds its input here, or in the place of its replace string: read as a path below.
    [[ $via_xargs == no || -n "$xrepl" ]] || cws+=("$xin")
    [[ $ch == yes ]] || cws+=('{}')
    # Later words can name more paths: they are read before this is judged.
    fd_cmds+=("${#cws[@]}" "${cws[@]}")
  done
  ((${#fd_cmds[@]})) || return 0
  ((${#ps[@]})) || ps=(.)
  for ((k = 0; k < ${#ps[@]}; k++)); do ps[k]=${ps[k]%/}/; done
  k=0
  while ((k < ${#fd_cmds[@]})); do
    nop=${fd_cmds[k]} cws=("${fd_cmds[@]:k+1:nop}") k=$((k + 1 + nop))
    # Judged as a command find runs: the flags of fd's words are not these words'.
    local find_lvl=$((${find_lvl:-0} + 1))
    analyze_simple ";" "$base" "$depth" find ${fdl[@]+"${fdl[@]}"} "${ps[@]}" ${md[@]+"${md[@]}"} -exec "${cws[@]}" ';'
  done
}
# find_globs: adds to starts what the shell makes of each start holding a glob or a brace expansion,
# once per find that deletes or writes: `find h?/f -exec rm {} \;` with `hm -> $HOME` deletes ~/f,
# and h?/f/* (what lies below the start) matches nothing. The word itself stays a start, as the
# hook cannot tell a quoted glob from an unquoted one (#542). The matches of a start are judged
# apart from the command's other globs, so they leave glob_left as it was.
find_globs() {
  local s t m rc left gl=() add=() m2=()
  [[ $fg_done == no ]] || return 0
  fg_done=yes
  for s in "${starts[@]}"; do
    # A start that is a recorded literal holds what its value does.
    t=$s
    if [[ "$s" == *'$'* ]] && ! subst_word "$s" "$base"; then t=$(subst_var "$s") || t=$s; fi
    { [[ "$t" == *'{'* ]] || globbed "$t"; } && ! lost_rel "$t" || continue
    left=$glob_left rc=0
    pre_words "$t" "$base" "find $s" || rc=$?
    ((rc != 2)) || continue
    gl=("$t")
    if ((rc == 0)); then gl=("${bw[@]}"); fi
    for m in "${gl[@]}"; do
      ((rc != 0)) || add+=("$m")
      subst_word "$m" "$base" || continue
      m=$sw
      globbed "$m" || continue
      glob_expand "$m" "$base" "find $s" || break
      add+=(${gw[@]+"${gw[@]}"})
    done
    glob_left=$left
  done
  # A test's value that the shell makes more than one word of: the rest are starts (find_arg).
  for s in ${gargs[@]+"${gargs[@]}"}; do
    ! lost_rel "$s" || continue
    left=$glob_left rc=1 gl=("$s")
    if [[ "$s" == *'{'* ]]; then rc=0; pre_words "$s" "$base" "find $s" || rc=$?; fi
    ((rc != 2)) || continue
    ((rc != 0)) || gl=("${bw[@]}")
    m2=()
    for t in "${gl[@]}"; do
      if ! globbed "$t"; then m2+=("$t"); continue; fi
      subst_word "$t" "$base" || continue
      glob_expand "$sw" "$base" "find $s" || break
      m2+=(${gw[@]+"${gw[@]}"})
    done
    glob_left=$left
    ((${#m2[@]} < 2)) || add+=("${m2[@]}")
  done
  starts+=(${add[@]+"${add[@]}"})
}
# find_excl START: find surely yields no START itself as a match, so -delete or an -exec'd rm -r
# takes only what lies below it (#566): -mindepth N >= 1; or, in a plain chain of tests before the
# first action (fcx no: no -o, !, -not, comma or parenthesis anywhere in find's own expression), a
# -type without d when START is a directory and no link, or a -name or -iname whose pattern matches
# neither START's last part nor it with a slash after it (`find . -name '*.orig' -delete`). A
# pattern holding [ or \ is not trusted (the shell's matching may differ from find's), nor one
# holding $ or a backtick (an expansion: `-name "$PAT"` can be `*`), nor one holding an unquoted *
# or any ? (the shell expands an unquoted glob against the cwd before find sees it: with a file
# named `l*` there, `-name l?` is `-name 'l*'`; a quoted ? is not told from an unquoted one), nor a
# START the hook cannot spell out.
# wrap_spec WRAPPER: the options of a wrapper the hook skips to reach the command it runs (#566): ws
# the one-letter flags, wv the letters taking a value (glued or the next word; a cluster ending in
# one, `sudo -Eu x`, takes the next word), wl and wlv the long flags and long options taking a value
# (--opt=V or --opt V), wd and wdv whole words after one dash (arch -arm64, -arch X). env's -S/-C
# (--split-string/--chdir) run a command from a string or in another directory (wrap_opts: 2).
ws="" wv="" wl="" wlv="" wd="" wdv=""
wrap_spec() {
  ws="" wv="" wl="" wlv="" wd="" wdv=""
  case "${1##*/}" in
    nice) wv=n wlv=adjustment ;;
    timeout | gtimeout) ws=fpv wv=sk wl="foreground preserve-status verbose" wlv="signal kill-after" ;;
    sudo)
      ws=AbBEHiKklnNPSsVv wv=ugChpDRTrtU
      wl="askpass background bell login non-interactive preserve-env preserve-groups remove-timestamp reset-timestamp set-home shell stdin"
      wlv="user group host prompt chdir chroot close-from role type other-user command-timeout" ;;
    doas) ws=nsL wv=uC ;;
    command) ws=pvV ;;
    time) ws=plhvqa wv=of wl="portability verbose quiet append" wlv="output format" ;;
    caffeinate) ws=dimsu wv=tw ;;
    stdbuf | gstdbuf) wv=ioe wlv="input output error" ;;
    ionice) ws=t wv=cnpPu wl=ignore wlv="class classdata pid pgid uid" ;;
    arch) ws=c wv=ed wd="32 64 i386 x86_64 x86_64h arm64 arm64e" wdv=arch ;;
    sandbox-exec) wv=nfpD ;;
    chronic) ws=ev ;;
    exec) ws=cl wv=a ;;
    env)
      ws=iv0 wv=uPLUa wlv="unset argv0"
      wl="ignore-environment null debug list-signal-handling block-signal default-signal ignore-signal" ;;
  esac
}
# wrap_opts WRAPPER WORD...: WORDs are what follows WRAPPER; sets wn to the number of its options,
# their values and a `--`, so the command it runs is the next word (timeout's DURATION and env's
# NAME=VALUE words are the caller's). Returns 1 for an option wrap_spec does not list (wbad: the
# word; its value, if it takes one, could be read as the command: fails closed), 2 for env -S/-C,
# 3 for --help or --version, which make the wrapper print and exit, running nothing (#580). wout:
# the files time's -o/--output names, which it writes (#580). wdd: yes when its options end at
# `--`, after which no word is an option: `env -- --help` runs a program named --help.
wn=0 wbad="" wout=() wdd=no
wrap_opts() {
  local w=${1##*/} t o ch n=0 wo=no; shift
  wn=0 wbad="" wout=() wdd=no
  wrap_spec "$w"
  while (($#)); do
    t=$1 o=""
    case "$t" in
      --) wn=$((n + 1)) wdd=yes; return 0 ;;
      -) [[ $w == env ]] || break ;;
      --?*)
        o=${t#--}
        case "$o" in help | version) return 3 ;; esac
        if [[ $w == env ]]; then case "${o%%=*}" in chdir | split-string) wbad=$t; return 2 ;; esac; fi
        if [[ "$o" == *=* ]]; then
          [[ " $wl $wlv " == *" ${o%%=*} "* ]] || { wbad=$t; return 1; }
          [[ $w != time || "${o%%=*}" != output ]] || wout+=("${o#*=}")
          o=""
        elif [[ " $wlv " == *" $o "* ]]; then
          [[ $w != time || $o != output ]] || wo=yes
          o=v
        elif [[ " $wl " == *" $o "* ]]; then o=""
        else wbad=$t; return 1; fi ;;
      -?*)
        o=${t#-}
        if [[ " $wd " == *" $o "* ]]; then o=""
        elif [[ " $wdv " == *" $o "* ]]; then o=v
        elif [[ $w == nice && "$o" =~ ^[0-9]+$ ]]; then o=""
        else
          while [[ -n "$o" ]]; do
            ch=${o:0:1} o=${o:1}
            if [[ $w == env && ( $ch == S || $ch == C ) ]]; then wbad=$t; return 2; fi
            if [[ "$wv" == *"$ch"* ]]; then
              [[ $w != time || $ch != o ]] || wo=yes
              if [[ -n "$o" ]]; then [[ $wo == no ]] || wout+=("$o"); o=""; else o=v; fi
              break
            fi
            [[ "$ws" == *"$ch"* ]] || { wbad=$t; return 1; }
          done
        fi ;;
      *) break ;;
    esac
    shift; n=$((n + 1))
    if [[ "$o" == v ]]; then
      (($#)) || break
      [[ $wo == no ]] || wout+=("$1")
      shift; n=$((n + 1))
    fi
    wo=no
  done
  wn=$n
}
# mise_opts WORD...: the words after `mise exec` (#609): its options (-j/--jobs N, -E/--env ENV and
# the flags it lists), TOOL@VERSION words, then `--` and the command. Sets wn to the command's index
# (the end when there is none) and returns 0; 4 with wn the index of -c/--command's string; 3 for
# --help/--version; 1 (wbad) for an option it does not list, --cd/-C (another directory) or words
# with no `--` before them, which mise could read as the command.
mise_opts() {
  local n=0 pos=no
  wn=0 wbad=""
  while (($#)); do
    case "$1" in
      --) wn=$((n + 1)); return 0 ;;
      -h | --help | -V | --version) return 3 ;;
      -c | --command) wn=$((n + 1)); return 4 ;;
      -j | --jobs | -E | --env) if (($# < 2)); then wbad="$1 (no value)"; return 1; fi; shift; n=$((n + 1)) ;;
      --jobs=* | --env=* | -j[0-9]*) ;;
      --raw | --no-prepare | --fresh-env | -q | --quiet | --silent | -y | --yes | -v | -vv | -vvv | --verbose | --no-config | --offline | --locked) ;;
      -*) wbad=$1; return 1 ;;
      *) pos=yes ;;
    esac
    (($# == 0)) || shift
    n=$((n + 1))
  done
  wn=$n
  if [[ $pos == yes ]]; then wbad="(no -- before the command)"; return 1; fi
  return 0
}
# mise_pre WORD...: the words after `mise` (or rtx) up to its subcommand (#609 review): its global
# options (-q, -v, -y, --silent, --debug, ...; -j/--jobs N, -E/--env ENV, --log-level L). Sets wn
# to the subcommand's index: 0 when it is exec or x, 5 for another one or none (mise runs no
# command it is given), 3 for --help/--version, 1 (wbad) for -C/--cd (another directory), an option
# it does not list or one missing its value.
mise_pre() {
  local n=0
  wn=0 wbad=""
  while (($#)); do
    case "$1" in
      exec | x) wn=$n; return 0 ;;
      -h | --help | -V | --version) return 3 ;;
      -C* | --cd | --cd=*) wbad=$1; return 1 ;;
      -j | --jobs | -E | --env | --log-level) if (($# < 2)); then wbad="$1 (no value)"; return 1; fi; shift; n=$((n + 1)) ;;
      --jobs=* | --env=* | --log-level=* | -j[0-9]* | -E?*) ;;
      -q | --quiet | --silent | -y | --yes | -v | -vv | -vvv | --verbose | --debug | --trace | --no-config | --offline | --locked | --raw) ;;
      -*) wbad=$1; return 1 ;;
      *) wn=$n; return 5 ;;
    esac
    shift; n=$((n + 1))
  done
  wn=$n
  return 5
}
# xargs_opts WORD...: the words after `xargs`: sets wn to the number of its options and their values
# and xrepl to the replace string (-I, BSD -J, GNU -i and --replace). A cluster is read letter by
# letter, so `-0I{}` names one, and BSD's -R and -S and GNU's long options take their value (#768).
xargs_opts() {
  local t o ch n=0
  wn=0 xrepl=""
  while (($#)) && [[ "$1" == -* ]]; do
    t=$1 o=""
    shift; n=$((n + 1))
    case "$t" in
      --) break ;;
      --replace) xrepl='{}' ;;
      --replace=*) xrepl=${t#*=} ;;
      --arg-file | --delimiter | --max-args | --max-procs | --max-chars | --process-slot-var) o=v ;;
      --*) ;;
      *)
        o=${t#-}
        while [[ -n "$o" ]]; do
          ch=${o:0:1} o=${o:1}
          case "$ch" in
            I | J) if [[ -n "$o" ]]; then xrepl=$o o=""; else xrepl=${1:-} o=v; fi; break ;;
            i) xrepl=${o:-'{}'} o=""; break ;;
            e | l) o=""; break ;;
            [nPLdEsaRS]) if [[ -n "$o" ]]; then o=""; else o=v; fi; break ;;
          esac
        done ;;
    esac
    if [[ "$o" == v ]]; then n=$((n + 1)); (($# == 0)) || shift; fi
  done
  wn=$n
}
# rejudge TERM BASE DEPTH INDEX...: analyze_simple on the caller's args/argx words at INDEX..., in
# order: a second reading of a wrapper's words (direnv exec, #609 review).
rejudge() {
  local term=$1 base=$2 depth=$3 k w=() tok_x=""; shift 3
  for k; do w+=("${args[k]}"); tok_x+=${argx[k]:-0}; done
  analyze_simple "$term" "$base" "$depth" ${w[@]+"${w[@]}"}
}
find_excl() {
  local s=$1 b p k S w rs
  ((mind == 0)) || return 0
  [[ $fcx == no ]] || return 1
  if [[ -n "$ftp" && "$ftp" != *d* ]] && ! lost_rel "$s" && S=$(expand "$s" "$base") && [[ -d "$S" && ! -L "$S" ]]; then return 0; fi
  b=$s
  while [[ "$b" == */ && "$b" != / ]]; do b=${b%/}; done
  [[ "$b" == / ]] || b=${b##*/}
  for ((k = 1; k < ${#fnm[@]}; k += 2)); do
    w=${fnm[k]}
    # Under xargs -I the replace string may be any text, so it is read as a `*` (#902): with that input
    # `find . -name % -delete` empties the start.
    rs=""
    [[ ${via_xargs:-no} != yes ]] || rs=${xrepl//$MKBR/$BR}
    if [[ -n "$rs" && "${w//$MKBR/$BR}" == *"$rs"* ]]; then
      w=${w//$MKBR/$BR} w=${w//"$rs"/$'\001'}
    else rs=""; fi
    # The input in an xargs sh -c script may be any text too (#768).
    w=${w//"$xin"/$'\001'}
    # An unquoted * or { (quoted ones arrive marked, MK) or any ? is expanded by the shell first:
    # `{l..l}ane` reaches find as `lane` (#566 review 3).
    [[ "$w" != *[*?\{]* ]] || continue
    unmark "$w"; p=${um//$'\001'/'*'}
    [[ "$p" != *'['* && "$p" != *\\* && "$p" != *'$'* && "$p" != *'`'* ]] || continue
    [[ "${fnm[k-1]}" != -iname ]] || shopt -s nocasematch
    # shellcheck disable=SC2053
    if [[ "$b" != $p && "$b/" != $p ]]; then shopt -u nocasematch; return 0; fi
    shopt -u nocasematch
  done
  return 1
}

# interp_code INTERPRETER WORD...: where a script interpreter gets its program (#890), in icode:
# stdin (no script file and no code option, or `-`, /dev/stdin, /dev/fd/0), missing (a code option
# is its last word, so under xargs the input is the code), psub (its script file is a `<(...)`,
# interp_rest's word for one), or none (a script, code given on the line, a module, or an option
# that only prints).
interp_code() {
  local c=$1 w o ch; shift
  icode=none
  while (($#)); do
    w=$1; shift
    case "$c:$w" in
      *:- | *:/dev/stdin | *:/dev/fd/0) icode=stdin; return 0 ;;
      *:"$OP<(") icode=psub; return 0 ;;
      # php's words after -- are arguments, never a script file.
      php:--) icode=stdin; return 0 ;;
      *:--) break ;;
      node*:-e | node*:-p | node*:-pe | node*:--eval | node*:--print | php:-r) if (($#)); then icodew=$1; else icode=missing; fi; return 0 ;;
      node*:--eval=* | node*:--print=*) icodew=${w#*=}; return 0 ;;
      node*:--test | node*:--run | node*:--run=* | node*:-c | node*:--check) return 0 ;;
      *:--version | *:--help | *:--help-* | *:-h | node*:-v | php:-v | php:-i | php:-m | python*:-V | ruby:--copyright) return 0 ;;
      # A file, code or an address, glued or the next word.
      php:-[fSRBEF]* | php:-r?* | php:--file=* | php:--run=* | php:--process-*=* | php:--server=*) return 0 ;;
      # A syntax check runs nothing (ruby -c: below). Not perl -c, which runs BEGIN blocks.
      # php -w and -s print the source.
      php:-l | php:-nl | php:--syntax-check | php:-w | php:--strip | php:-s | php:--syntax-highlight) return 0 ;;
      # Options whose value is the next word.
      python*:-W | python*:-X | python*:--check-hash-based-pycs | node*:-r | node*:--require | node*:--import | node*:--loader | \
        node*:--experimental-loader | node*:-C | node*:--conditions | node*:--env-file | perl:-I | ruby:-I | ruby:-r | ruby:-C | ruby:-E | php:-d | php:-c)
        (($# == 0)) || shift ;;
      *:--*) : ;;
      node*:-* | php:-*) : ;;
      *:-?*)
        # A cluster (-Ic, -lane): a letter that takes the rest as its value ends it.
        o=${w#-}
        while [[ -n "$o" ]]; do
          ch=${o:0:1} o=${o:1}
          case "$c$ch" in
            # Under xargs the input then names the module, as it names the file of `xargs python3`.
            python*m) return 0 ;;
            python*c | perl[eE] | rubye) if [[ -n "$o" ]]; then icodew=$o; elif (($#)); then icodew=$1; else icode=missing; fi; return 0 ;;
            rubyc) return 0 ;;
            python*[WX] | perl[MmIFixD] | ruby[IrFixKWTCE]) break ;;
          esac
        done ;;
      *) return 0 ;;
    esac
  done
  if (($# == 0)) || [[ "$1" == - || "$1" == /dev/stdin || "$1" == /dev/fd/0 ]]; then icode=stdin
  elif [[ "$1" == "$OP<(" ]]; then icode=psub; fi
}
# interp_rest: the words (iw) and the stdin (sin, "" when nothing redirects it) of the command being
# judged that stand after a `<(...)` or `>(...)` in it. The tokenizer ends the command at the
# parenthesis, so they are in analyze's lines after the matching one (lines, pc: dynamic scope). A
# `<(...)` that is a word, not the target of `<`, goes into iw as "$OP<(". It stops where it
# cannot match the parentheses (a case inside).
interp_rest() {
  local k=$pc lv=0 l r j rt=() o g
  [[ "$term" == sub && "${lines[k]:-}" == $'paren\036('* ]] || return 0
  while ((k < end)); do
    l=${lines[k]} k=$((k + 1))
    case "$l" in
      $'paren\036('*) lv=$((lv + 1)); continue ;;
      $'paren\036)'*) lv=$((lv - 1)); ((lv >= 0)) || return 0; continue ;;
      $'mark\036'* | $'bad'*) continue ;;
      $'op\036'*) ((lv > 0)) || return 0; continue ;;
      $'subid\036'* | $'cont\036'* | $'toolong\036'*) return 0 ;;
    esac
    r=${l#*$'\036'} r=${r%%$'\036'*}
    if ((lv > 0)); then
      [[ "$US$r$US" != *"${US}case$US"* ]] || return 0
      continue
    fi
    IFS=$US read -r -a rt <<<"$r"
    for ((j = 0; j < ${#rt[@]}; j++)); do
      o=${rt[j]}
      if [[ "$o" != "$OP"* ]]; then iw+=("$o"); continue; fi
      j=$((j + 1)) g=${rt[j]:-}
      case "${o#"$OP"}" in
        '<<' | '0<<' | '<<-' | '0<<-' | '<<<' | '0<<<') sin='text' ;;
        '<' | '0<')
          if [[ "$g" == "$OP<" ]]; then sin=psub
          elif [[ -z "$g" ]]; then iw+=("$OP<(")
          else sin='file'; fi ;;
      esac
    done
    [[ "${l%%$'\036'*}" == sub && "${lines[k]:-}" == $'paren\036('* ]] || return 0
  done
}
# re_codew: code of an interpreter that may write, delete or run something (#768): whole names, so
# removesuffix, copyright, executable? and symlink? are none of them. An `open(` is judged by its mode
# instead (code_opens). re_codedyn: python that can look a name up in a string, or run one; then
# re_codeany, any part of a word, counts in its strings too.
re_codew='(^|[^A-Za-z0-9_])(rmtree|(unlink|rmdir|rename|truncate|chmod|chown|symlink|move|remove|copy|copyFile|rm|cp|write)Sync|unlink(at)?|remove(dirs|xattr|_dir|_file|_tree|_entry|_entry_secure)?|rmdirs?|renames?|f?truncate|system|popen[0-9]?|(posix_)?spawn[a-z]*|exec([vl]p?e?|File|FileSync|Sync)?|((instance|class|module)_)?eval|[A-Za-z_]*subprocess[A-Za-z_]*|make_archive|unpack_archive|([a-z_]*_)?(f|gz|sys|bin|p)?write[A-Za-z0-9_]*|createWriteStream|appendFile(Sync)?|file_put_contents|[lf]?chmod(_R)?|[lf]?chown(_R)?|symlink(_to)?|copy(2|file|fileobj|tree|mode|stat|File|_file|_stream|_entry)?|move(_uploaded_file)?|FileUtils)([^A-Za-z0-9_?]|$)|(^|[^A-Za-z0-9_])rm *\(|os\.replace|`'
re_codeany='rmtree|unlink|remove|rmdir|rename|truncate|system|popen|spawn|exec|eval|subprocess|shutil|[Ww]rite|chmod|chown|symlink|copy|move|os\.replace'
re_codedyn='getattr|__import__|import_module|__dict__|__builtins__|vars|globals|locals|attrgetter|methodcaller|runpy|FunctionType|timeit|[Pp]rofile|Interpreter|pdb|doctest'
# re_stdw: a write to stdout or stderr, which changes no file: sys.stdout.write(, process.stderr.write(.
re_stdw='(^|[^A-Za-z0-9_])((sys\.|process\.|\$)?(stdout|stderr)|STDOUT|STDERR)(\.buffer)?\.write *\('
re_open='open(Sync)?[^A-Za-z0-9_]*\('
# re_jsexec: `.exec(` on a regular expression literal, which only matches (#995): the literal starts
# where a value can (group 1) and ends right before the dot, so `cp.exec(` and `re.exec(` are none.
# Only a literal's flags stand between, so the division `i++/2/cp.exec(` is none (#1026). None starts
# after a `++` or a `}`, which can end a value: `i++/2/s.exec(` divides by s (#1030).
re_jsexec=$'(^|[(,=:!&|?{;>[]|(^|[^+])[+]|return )( *)/([^]/*\\\\[\n\r\035]|\\\\[^\n\r\035]|\\[([^]\\\\\n\r\035]|\\\\[^\n\r\035])*\\])([^]/\\\\[\n\r\035]|\\\\[^\n\r\035]|\\[([^]\\\\\n\r\035]|\\\\[^\n\r\035])*\\])*/[dgimsuvy]*\\.exec *\\('
# re_jstag: a template literal may be a command: $`rm x`, or code that names zx or execa.
re_jstag='\$`|(^|[^A-Za-z0-9_])(zx|execa)([^A-Za-z0-9_]|$)'
# re_rbkey: ruby's x['name'], a lookup by a quoted key (#995). Not ['name'], an array.
re_rbkey="([]A-Za-z0-9_)?!])\\[ *('[A-Za-z0-9_ -]+'|\"[A-Za-z0-9_ -]+\") *\\]"
# re_rbcmd: ruby's %x and its delimiter, any character but a letter or a digit: a backquote (#1026).
re_rbcmd='%x[^A-Za-z0-9]'
# re_plcmd: perl's qx, a backquote too, and its delimiter (#1030), or readpipe, the function both call,
# which without an argument runs $_ (#1034). Not a variable: $qx, @qx, $readpipe.
re_plcmd='(^|[^A-Za-z0-9_$@])(qx[^A-Za-z0-9_]|readpipe([^A-Za-z0-9_]|$))'
# re_rbdel: ruby's File.delete and Dir.delete, by name or through method(:delete) and send; re_rbdelany:
# any delete, which counts in code that names Pathname. Else a delete is a string's or a hash's.
re_rbdel=$'(^|[^A-Za-z0-9_])(File|Dir)[ \t\r\n\035]*(\\.|::)[ \t\r\n\035]*((method|send|public_send|__send__)[^A-Za-z0-9_]+)?delete([^A-Za-z0-9_?!]|$)'
re_rbdelany='[^A-Za-z0-9_]delete([^A-Za-z0-9_?!]|$)'
# re_pycopy: python's copy module where it is imported, or its copy( and deepcopy( called by its name
# (#995). Another copy keeps its name in the code: `from shutil import copy`, `import shutil as copy`.
re_pycopy=$'(^|[;:\n\r\035])([ \t]*import[ \t]+([A-Za-z0-9_., \t]*,[ \t]*)?|[ \t]*from[ \t]+)copy([^A-Za-z0-9_]|$)'
re_pycopycall='(^|[^A-Za-z0-9_.])copy\.(deep)?copy *\('
# put_match TEXT: TEXT in place of what the last =~ on s matched, in s (code_writes, dynamic scope). Not
# ${s/x/y}, where bash 5.2 reads a & in y as the match.
put_match() { local m=${BASH_REMATCH[0]}; s=${s%%"$m"*}$1${s#*"$m"}; }
# code_writes INTERPRETER CODE: CODE may write, delete or run something (re_codew, code_opens).
# At most 20 harmless uses are taken out (n), as each reads all of CODE; one past them counts.
code_writes() {
  local s=$2 n=0
  while [[ "$s" =~ $re_stdw ]]; do s=${s/"${BASH_REMATCH[0]}"/ (}; done
  if [[ "$1" == python* ]]; then
    # ast.literal_eval reads a literal and runs nothing; platform.system names the system; a copy()
    # with no argument copies a list or a dict.
    s=${s//literal_eval/} s=${s//platform.system/} s=${s//.copy()/}
    if [[ "$s" =~ $re_codedyn ]]; then [[ ! "$s" =~ $re_codeany ]] || return 0
    else
      # The input is a name to py_unquote, or `{}` would be a field of an f-string.
      if [[ $via_xargs == yes && -n "$xrepl" ]]; then unmark "$xrepl"; [[ "$um" != '{}' ]] || s=${s//"$um"/x}; fi
      py_unquote "$s"; s=$REPLY
      while ((n++ < 20)) && [[ "$s" =~ $re_pycopy ]]; do put_match "${BASH_REMATCH[1]}${BASH_REMATCH[2]} ${BASH_REMATCH[4]}"; done
      while ((n++ < 20)) && [[ "$s" =~ $re_pycopycall ]]; do put_match "${BASH_REMATCH[1]}("; done
    fi
  elif [[ "$1" == node* ]]; then
    # A backquote is a template literal, whose text and ${...} are judged as the rest; zx and execa
    # run one as a command.
    [[ "$s" != *'`'* || ! "$s" =~ $re_jstag ]] || return 0
    s=${s//'`'/ }
    # A comment could end where the literal seems to.
    if [[ "$s" != *'/*'* ]]; then
      while ((n++ < 20)) && [[ "$s" =~ $re_jsexec ]]; do put_match "${BASH_REMATCH[1]} ("; done
    fi
  elif [[ "$1" == perl* ]]; then
    [[ ! "$s" =~ $re_plcmd ]] || return 0
  elif [[ "$1" == ruby ]]; then
    # Before re_rbkey, to which %x['rm'] is a lookup by key.
    [[ ! "$s" =~ $re_rbcmd ]] || return 0
    [[ ! "$s" =~ $re_rbdel ]] || return 0
    [[ "$s" != *Pathname* || ! "$s" =~ $re_rbdelany ]] || return 0
    while ((n++ < 20)) && [[ "$s" =~ $re_rbkey ]]; do put_match "${BASH_REMATCH[1]}[]"; done
  fi
  [[ ! "$s" =~ $re_codew ]] || return 0
  [[ "$2" =~ $re_open ]] || return 1
  code_opens "$1" "$2"
}
# py_unquote CODE: python CODE without its comments and what its strings say, in REPLY: a string names
# nothing that runs (`compile(x, y, 'exec')`). Of an f-string the code in its {...} stays, in
# parentheses (#995). All of CODE when it holds a string or a field this cannot follow to its end.
py_unquote() {
  REPLY=$(LC_ALL=C awk 'BEGIN { RS = "\001"; q = "\047" }
    # isf(): the quote at p opens an f-string or a t-string.
    function isf(   i) {
      i = p; while (i > 1 && substr(code, i - 1, 1) ~ /[A-Za-z0-9_]/) i--
      return substr(code, i, p - i) ~ /^([fFtT][rR]?|[rR][fFtT])$/ }
    # str(F): the string whose quote is at p; p ends on its last quote. F: it has fields.
    function str(f,   ch, c, three) {
      ch = substr(code, p, 1); three = substr(code, p, 3) == ch ch ch; if (three) p += 2
      out = out ch
      for (p++; ; p++) { if (p > n) exit 1
        c = substr(code, p, 1)
        # A backslash does not escape the brace of a field.
        if (c == "\\") { if (!f || substr(code, p + 1, 1) !~ /[{}]/) p++; continue }
        if (!three && c ~ /[\r\n\035]/) exit 1
        if (c == ch && (!three || substr(code, p, 3) == ch ch ch)) { if (three) p += 2; break }
        if (f && c == "{") { if (substr(code, p + 1, 1) == "{") p++; else field() } }
      out = out ch }
    # field(): the {...} at p; p ends on its brace. After a colon outside brackets comes the format,
    # where a quote is text: with one there, give up.
    function field(   c, d, spec) {
      out = out "("; d = 0; spec = 0
      for (p++; ; p++) { if (p > n) exit 1
        c = substr(code, p, 1)
        if (c == "\\" || (c == "#" && !spec)) exit 1
        if (c == "\"" || c == q) { if (spec) exit 1; str(isf()); continue }
        if (spec && c == "{") { field(); continue }
        if (c == "}" && d == 0) break
        if (!spec) {
          if (c ~ /[[({]/) d++
          else if (c ~ /[])}]/) { if (d == 0) exit 1; d-- }
          else if (c == ":" && d == 0) spec = 1 }
        out = out c }
      out = out ")" }
    { code = $0; n = length(code); out = ""
      for (p = 1; p <= n; p++) { ch = substr(code, p, 1)
        if (ch == "#") { while (p < n && substr(code, p + 1, 1) !~ /[\r\n\035]/) p++; continue }
        if (ch != "\"" && ch != q) { out = out ch; continue }
        str(isf()) }
      printf "%s", out }' <<<"$1") || REPLY=$1
}
# code_opens INTERPRETER CODE: an `open(` in CODE that may write or run something: its mode writes or is
# no literal, or it is an open this does not know. Known to read, with no mode or a literal one that reads:
#   python: open, urlopen, and open of io, codecs, gzip, bz2, lzma, tarfile and Image, whose mode comes
#     second or as mode=; any other X.open(...), as Path(p).open('r'), whose mode comes first
#   ruby: File.open; not a bare open, which runs a path that starts with |
#   node: open and openSync of fs, fsp and promises; php: fopen and gzopen, with a mode
#   perl: open(F, '<', path) and open(F, '<path'); any other two-argument form takes the mode from the path
# It fails closed: only awk's exit 3 says that every open reads.
code_opens() {
  local rc=0
  LC_ALL=C awk -v lang="$1" 'BEGIN { RS = "\001"; q = "\047"; sq = "^[rRbBuU]?" q "[^" q "]*" q "$"; dq = "^[rRbBuU]?\"[^\"]*\"$" }
    function trim(x) { gsub(/^[ \t\r\n\035]+|[ \t\r\n\035]+$/, "", x); return x }
    # lit(X): X is one string literal; its text in lt.
    function lit(x) {
      if (x !~ sq && x !~ dq) return 0
      sub(/^[rRbBuU]/, "", x); lt = substr(x, 2, length(x) - 2); return 1 }
    function rmode(x) { return lit(x) && lt ~ /^(r[btU]*|[btU]+r[btU]*)([:|].*)?$/ }
    # args(P): the arguments from P, after the parenthesis, split at the commas of this call: a[1..na].
    function args(p,   ch, d, s, cur) {
      na = 0; d = 0; s = ""; cur = ""
      for (; p <= n; p++) { ch = substr(code, p, 1)
        if (s != "") { cur = cur ch
          if (ch == "\\") { p++; cur = cur substr(code, p, 1) } else if (ch == s) s = ""
          continue }
        if (ch == "\"" || ch == q) { s = ch; cur = cur ch; continue }
        if (ch ~ /[[({]/) d++
        if (ch ~ /[])}]/) { if (d == 0) { cur = trim(cur); if (cur != "") a[++na] = cur; return 1 } d-- }
        if (ch == "," && d == 0) { a[++na] = trim(cur); cur = ""; continue }
        cur = cur ch }
      return 0 }
    # reads(NAME, RECV): the call NAME(a[1..na]), RECV its receiver ("" for none, "?" for an expression).
    function reads(name, recv,   i, k, np, v, at) {
      if (lang ~ /^perl/) {
        if (name != "open" || recv != "" || na < 2 || !lit(a[2])) return 0
        return na == 2 ? lt ~ /^[ ]*<[^&]/ : lt ~ /^<(:[A-Za-z0-9_():-]+)?$/ }
      if (lang == "php") return recv == "" && (name == "fopen" || name == "gzopen") && na >= 2 && rmode(a[2])
      at = 2
      if (lang ~ /^python/) {
        if (name == "urlopen") return na == 1 && a[1] !~ /^\*/
        if (name != "open") return 0
        if (recv != "" && recv !~ /^(io|codecs|gzip|bz2|lzma|tarfile|Image|builtins)$/) at = 1
      } else if (lang == "ruby") { if (name != "open" || recv != "File") return 0 }
      else if ((name != "open" && name != "openSync") || recv !~ /^(fs|fsp|promises)$/) return 0
      np = 0
      for (i = 1; i <= na; i++) { v = a[i]
        if (v ~ /^[*&]/) return 0
        if (v ~ /^[A-Za-z_]+[ ]*=[^=~]/ || (lang == "ruby" && v ~ /^[a-z_]+:[^:]/)) {
          k = v; sub(/[ ]*[=:].*/, "", k); sub(/^[A-Za-z_]+[ ]*[=:]/, "", v); v = trim(v)
          if (k == "mode") { if (!rmode(v)) return 0 }
          else if (k !~ /^(file|name|filename|encoding|external_encoding|errors|newline|buffering|closefd)$/) return 0
          continue }
        if (++np == at && !rmode(v)) return 0 }
      return 1 }
    { code = $0; sub(/\n$/, "", code); n = length(code); p = 1
      while (match(substr(code, p), /open(Sync)?[ \t\r\n\035]*\(/)) {
        b = p + RSTART - 1; p = b + RLENGTH
        # The whole name, then the receiver before its dot.
        i = b; while (i > 1 && substr(code, i - 1, 1) ~ /[A-Za-z0-9_$]/) i--
        name = substr(code, i, b - i) (substr(code, b + 4, 4) == "Sync" ? "openSync" : "open"); recv = ""
        while (i > 1 && substr(code, i - 1, 1) ~ /[ \t\r\n\035]/) i--
        if (i > 1 && substr(code, i - 1, 1) ~ /[.:>]/ && (substr(code, i - 1, 1) == "." || lang ~ /^(ruby|perl|php)/)) {
          j = i - 1; while (j > 1 && substr(code, j - 1, 1) ~ /[A-Za-z0-9_$]/) j--
          recv = substr(code, j, i - 1 - j); if (recv == "") recv = "?" }
        if (!args(p) || !reads(name, recv)) { bad = 1; exit } } }
    END { exit bad ? 0 : 3 }' <<<"$2" || rc=$?
  ((rc != 3))
}
# interp_stdin INTERPRETER WORD...: a program that comes from another's output (#890), refused as a
# shell's script is (stdin_script). A heredoc, a here-string or a file is text on the line or a
# script file, as for `python3 x.py`: not judged, as before.
interp_stdin() {
  local icode icodew="" iw=("$@") sin=$sin
  if [[ -n "$psw" ]]; then sin=$psin iw+=("$OP<("); fi
  interp_rest
  interp_code "${iw[@]}"
  # Its code is the input itself: xargs's replace string, or what xargs_sh spelled as $xin.
  if [[ -n "$icodew" ]]; then
    unmark "$icodew"; icodew=$um
    if [[ $via_xargs == yes && -n "$xrepl" ]]; then unmark "$xrepl"; [[ "$icodew" != "$um"* ]] || icode=missing; fi
    if [[ "$icodew" == "$xin"* ]]; then icode=missing; fi
    # The input spliced into code that writes, deletes or runs something (#768).
    if [[ $icode != missing ]] && xin_holds "$icodew" && code_writes "$1" "$icodew"; then icode=missing; fi
  fi
  if [[ $via_xargs == yes || $icode == missing && -n "$icodew" ]]; then
    [[ $icode != missing ]] || xin_refuse "xargs $1" "it runs the code read from its input"
    return 0
  fi
  [[ $icode != psub ]] || sin=psub
  if [[ $icode == psub || $icode == stdin && ( -z "$sin" || $sin == psub ) ]]; then stdin_script "$1" no; fi
}
analyze_simple() {
  local term=$1 base=$2 depth=$3; shift 3
  local args=() t i v wrc gwt="" gdir="" gcom="" gplus="" gpre=() via_xargs=no xrepl="" silenced=no nredir=0 only_err=no kill_quiet=no kill_literal=no filered=no stop_named=no rm_quiet=no xwi=0 ds0=${#dest[@]}
  # argx: each word's flag (tokenize: 1, an expansion the hook cannot spell out); sin: where stdin
  # comes from, for a shell that reads its script there (#594): "\001H" L|X TEXT for a heredoc
  # or here-string (L: literal), psub for a process substitution (`<(...)`), file for `< FILE`.
  # psw: yes when that `<(...)` is a word (a file name), not the target of a `<`; psin: sin before it.
  # fdt: what `N<<<` or `N<<` gives another fd, "N:" before the same form (`bash /dev/fd/3 3<<<...`; #768).
  local argx=() ti=0 sin="" psw="" psin="" fdt=()
  # The words an xargs sh -c script takes from the line (xargs_words, #890).
  if ((${#xpw[@]})) && [[ "$*" == *"$xin."* ]]; then
    xin_splice "$@"
    local tok_x=$xsx
    set -- ${xsw[@]+"${xsw[@]}"}
  fi
  # split redirections from words
  while (($#)); do
    t=$1; shift
    if [[ "$t" == "$OP"* ]]; then
      t=${t#"$OP"}
      local target=${1:-}
      if (($#)); then shift; ti=$((ti + 2)); else ti=$((ti + 1)); fi
      ((nredir += 1))
      # Only fd 0 is stdin: `3<<E` feeds fd 3.
      case "$t" in
        '<<' | '0<<' | '<<-' | '0<<-') sin=$target ;;
        '<<<' | '0<<<') if [[ "${tok_x:ti-1:1}" == 1 ]]; then sin=$'\001'HX$target; else sin=$'\001'HL$target; fi ;;
        # `< <(CMD)` reads CMD's output: its target is the substitution's own `<` (#890).
        # By way of a variable: bash 3.2 doubles a \001 written in an array's word.
        [1-9]'<<<') if [[ "${tok_x:ti-1:1}" == 1 ]]; then v=$'\001'HX$target; else v=$'\001'HL$target; fi; fdt+=("${t%%<*}:$v") ;;
        [1-9]'<<' | [1-9]'<<-') fdt+=("${t%%<*}:$target") ;;
        '<&' | '0<&') fd_text "$target" || true ;;
        # `< /dev/stdin` is the stdin it already has (#768).
        '<' | '0<') if [[ "$target" == /dev/stdin || "$target" == /dev/fd/0 || "$target" == /proc/self/fd/0 ]]; then :; elif [[ -z "$target" ]]; then psw=yes psin=$sin sin=psub; elif [[ "$target" == "$OP<" ]]; then sin=psub; else sin='file'; fi ;;
      esac
      case "$t" in
        *'>&') [[ "$target" =~ ^[0-9-]+$ ]] || { filered=yes; check_write "$target" "$base" "redirect"; } ;;
        *'>' | *'>|')
          if [[ "$target" == /dev/null ]]; then
            silenced=yes
            [[ "$t" != '2>' ]] || only_err=yes
          else filered=yes; check_write "$target" "$base" "redirect"; fi ;;
      esac
    else
      args+=("$t") argx+=("${tok_x:ti:1}")
      ti=$((ti + 1))
    fi
  done
  group_end
  ((${#args[@]})) || return 0
  # strip prefixes: assignments, wrappers, keywords
  i=0
  while ((i < ${#args[@]})); do
    t=${args[i]}
    # zsh's =NAME is NAME's path (#768).
    [[ "$t" != =[A-Za-z_./]* ]] || { t=${t#=}; args[i]=$t; }
    # A wrapper or xargs named by its path (/usr/bin/env, ./x/../usr/bin/nice) is that wrapper.
    [[ "$t" =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= || "$t" != */* ]] || t=${t##*/}
    case "$t" in
      [A-Za-z_]*=*)
        # NAME+=VALUE appends, an assignment too (#580).
        [[ "${t%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*\+?$ ]] || break
        # GIT_WORK_TREE / GIT_DIR set for the command: git clean cleans there (#566).
        [[ "$t" != GIT_* ]] || gpre+=("$t")
        case "$t" in
          GIT_WORK_TREE=*) gwt=${t#*=} ;;
          GIT_DIR=*) gdir=${t#*=} ;;
          # += for a command appends to a value inherited from before the line, which the hook
          # cannot see (#580 review); alone, it is noted for a later git clean (git_env_note).
          GIT_WORK_TREE+=* | GIT_DIR+=*) gplus=$t ;;
          # GIT_COMMON_DIR moves the config git reads core.worktree from: git clean refuses it.
          GIT_COMMON_DIR=* | GIT_COMMON_DIR+=*) gcom=$t ;;
        esac
        ((i += 1)) ;;
      builtin | noglob) ((i += 1)) ;;
      # A wrapper's options and their values (wrap_opts, #566); an option it does not list fails
      # closed. timeout's DURATION comes before the command; env's NAME=VALUE words too.
      command | time | caffeinate | nice | sudo | doas | stdbuf | gstdbuf | ionice | timeout | gtimeout | \
        arch | sandbox-exec | chronic | exec | nohup | env)
        # env: options again after NAME=VALUE words (`env A=1 -i`: env itself runs `-i`, read as an
        # option here, which only judges more).
        # command -v / -V only looks the name up, as which and type -P do: it runs nothing (#609 review).
        if [[ $t == command ]]; then for v in "${args[@]:i+1}"; do [[ "$v" == -?* && "$v" != -- ]] || break; [[ "$v" != *[vV]* ]] || return 0; done; fi
        while :; do
          wrc=0
          wrap_opts "$t" "${args[@]:i+1}" || wrc=$?
          if ((wrc == 2)); then glob_refuse ls-env-string "env $wbad" "the hook cannot judge the command env runs from a string or in another directory; run it directly"; return 0; fi
          if ((wrc == 1)); then glob_refuse ls-wrap-opt "$t $wbad" "an option the hook does not know, whose value could be read as the command; run the command directly"; return 0; fi
          # --help / --version: it runs nothing (#580).
          if ((wrc == 3)); then return 0; fi
          for v in ${wout[@]+"${wout[@]}"}; do check_write "$v" "$base" "time -o"; done
          ((i += 1 + wn))
          [[ "$t" != *timeout ]] || ((i += 1))
          [[ "$t" == env ]] || break
          while ((i < ${#args[@]})) && [[ "${args[i]}" == *=* ]]; do
            [[ "${args[i]}" != GIT_* ]] || gpre+=("${args[i]}")
            case "${args[i]}" in
              GIT_WORK_TREE=*) gwt=${args[i]#*=} ;;
              GIT_DIR=*) gdir=${args[i]#*=} ;;
              GIT_WORK_TREE+=* | GIT_DIR+=*) glob_refuse ls-git-env-append "env ${args[i]}" "it appends to a GIT_WORK_TREE or GIT_DIR the hook cannot see, so it cannot tell which work tree git uses; set it with ="; return 0 ;;
              GIT_COMMON_DIR=* | GIT_COMMON_DIR+=*) gcom=${args[i]} ;;
            esac
            ((i += 1))
          done
          # After env's `--` a word starting with - is the command (`env -- --help`, #580 review).
          [[ $wdd == no && "${args[i]:-}" == -?* ]] || break
          ((i -= 1))
        done ;;
      # A multi-call binary runs its first argument as that tool (`busybox ln`, `toybox rm`, #389).
      busybox | toybox) ((i += 1)) ;;
      '{' | '}' | '!' | then | do | else | elif | if | while | until) plain=no; ((i += 1)) ;;
      # Exec wrappers (#609): `direnv exec DIR CMD...` and `mise exec [opts] [TOOL@VER...] -- CMD...`
      # (mise x, rtx exec) run CMD, judged here; mise's -c STRING as sh -c STRING (mise_opts).
      # direnv runs WORD itself when it is no directory (#609 review): the DIR reading is judged
      # here on its own (rejudge), then the loop goes on with WORD as the command. `.`, `..`, `~`
      # and a word ending in / are only a directory; a WORD the hook cannot spell out is refused.
      direnv)
        [[ "${args[i+1]:-}" == exec ]] || break
        if ((i + 2 >= ${#args[@]})); then glob_refuse ls-direnv "direnv exec" "it names no directory or command; run the command directly"; return 0; fi
        if [[ "${argx[i+2]:-0}" == 1 ]]; then glob_refuse ls-direnv "direnv exec ${args[i+2]}" "direnv runs this word as the command when it is no directory, and the hook cannot spell it out; run the command directly"; return 0; fi
        unmark "${args[i+2]}"
        case "$um" in
          . | .. | '~' | */) if ((i + 3 >= ${#args[@]})); then glob_refuse ls-direnv "direnv exec $um" "it names no command; run the command directly"; return 0; fi; ((i += 3)) ;;
          *) local dk ridx=(); for ((dk = 0; dk < i; dk++)); do ridx+=("$dk"); done; for ((dk = i + 3; dk < ${#args[@]}; dk++)); do ridx+=("$dk"); done; ((i + 3 >= ${#args[@]})) || rejudge "$term" "$base" "$depth" "${ridx[@]}"; ((i += 2)) ;;
        esac ;;
      mise | rtx)
        wrc=0
        mise_pre "${args[@]:i+1}" || wrc=$?
        ((wrc != 5)) || break
        if ((wrc == 3)); then return 0; fi
        if ((wrc == 1)); then glob_refuse ls-mise-opt "$t $wbad" "a global option the hook does not know, one missing its value or a run in another directory (-C/--cd); run the command directly"; return 0; fi
        local mi=$((i + 1 + wn))
        mise_opts "${args[@]:mi+1}" || wrc=$?
        if ((wrc == 3)); then return 0; fi
        if ((wrc == 1)); then glob_refuse ls-mise-opt "$t exec $wbad" "an option the hook does not know or a run in another directory (--cd), or no -- before the command; run the command directly"; return 0; fi
        if ((wrc == 4)); then
          if [[ "${argx[mi+1+wn]:-0}" == 1 ]]; then glob_refuse ls-unspelled "$t exec -c" "its command holds an expansion the hook cannot spell out, which the shell runs as code; run the commands directly"; else analyze "${args[mi+1+wn]:-}" "$base" $((depth + 1)); fi
          return 0
        fi
        i=$((mi + 1 + wn)) ;;
      xargs | gxargs)
        via_xargs=yes; ((i += 1))
        xargs_opts "${args[@]:i}"
        ((i += wn)); xwi=$i ;;
      *) break ;;
    esac
  done
  # A wrapper that skipped past the last word (`timeout`, `xargs -I`: a value or the command it
  # runs is missing) is malformed: refused, not a crash under set -u (#609 review).
  if ((i > ${#args[@]})); then glob_refuse ls-wrap-short "${args[*]}" "a wrapper is missing an option's value or the command it runs, so the hook cannot tell what runs; run the command directly"; return 0; fi
  if [[ -n "$gplus" ]] && ((i < ${#args[@]})); then
    glob_refuse ls-git-env-append "$gplus" "it appends to a GIT_WORK_TREE or GIT_DIR the hook cannot see, so it cannot tell which work tree git uses; set it with ="; return 0
  fi
  # A wrapper with no command under xargs (`xargs sudo`) runs the input as one (#768).
  if [[ $via_xargs == yes ]] && ((i == ${#args[@]} && i > xwi)); then xin_refuse "xargs ${args[*]:xwi}" "it runs a command read from its input"; return 0; fi
  if ((i == ${#args[@]})); then
    # Assignments only: record the literal ones (subst_var). They change no file (#385).
    [[ $filered == yes ]] || calm=yes
    # `exec <<<...` and `exec 2>/dev/null` alone: for the rest of this shell (#768).
    if [[ "${args[i-1]##*/}" == exec ]]; then
      [[ -z "$sin" ]] || sin_up=$sin
      [[ $silenced == no ]] || line_sil=yes
    fi
    git_env_note "" "${args[@]}"
    t=${#var_names[@]}
    [[ $plain != yes ]] || record_vars "$term" "$depth" $nredir "${args[@]}"
    ((${#var_names[@]} > t)) || may_set "${args[@]}"
    return 0
  fi
  # An xargs sh -c script whose command word is the input (`{}`, "$0", "$@") runs that input (#890).
  # So does one with the input inside it (`/bin/"$0"`), and xargs -I with its replace string there (#768).
  if [[ "${args[i]}" == *"$xin"* ]]; then xin_refuse "xargs sh -c" "it runs a command read from xargs's input"; return 0; fi
  if [[ $via_xargs == yes ]] && xin_holds "${args[i]}"; then xin_refuse "xargs ${args[i]}" "it runs a command named by its input"; return 0; fi
  local c=${args[i]##*/}
  # The GNU tools by their g-prefixed names (Homebrew coreutils and findutils on macOS, #389).
  case "$c" in grm | gunlink | gln | gcp | gmv | ginstall | gtee | gtouch | gtruncate | gdd | gfind | grmdir | gshred) c=${c#g} ;; bfs) c="find" ;; esac
  local a=("${args[@]:i+1}") ax=("${argx[@]:i+1}")
  local n=${#a[@]} low j
  # GIT_WORK_TREE / GIT_DIR set here for the rest of the line (git_env_note, #580).
  case "$c" in export | declare | typeset | local | readonly | unset | read | for | select | getopts | mapfile | readarray | printf) git_env_note "$c" "${a[@]:-}" ;; esac
  # Set for a child shell, eval or find, they reach the git clean it runs (#586): noted for the rest
  # of the line, as an export is. A command named by an expansion (`$(echo export
  # GIT_WORK_TREE=~)`, `$CMD`; a backquote arrives as $(...)) may set them, the hook cannot see how:
  # a git clean after it is refused.
  case "$c" in bash | sh | zsh | dash | ksh | fish | eval | find | watch | parallel | source | .) ((${#gpre[@]} == 0)) || git_env_note "" "${gpre[@]}" ;; esac
  [[ "$c" != *'$'* ]] || env_gbad=$c
  # A command named by an expansion the hook cannot spell out ($X, "$X", ${X}, $(...), a backquote;
  # its name after the last / still holds one) may delete or write anything (#609): refused, unless
  # the word is $NAME or ${NAME} holding a recorded literal (cmd_lit), judged as the words it splits
  # into. `$EDITOR file` is refused too: an editor writes. zsh's $~X, $=X and $^X (glob, split and
  # rc-expand flags; ${~X} and the rest arrive flagged) are expansions too (#609 review).
  unmark "${args[i]}"
  if [[ "${argx[i]:-0}" == 1 || "$um" == *'$'[~=^]* ]]; then
    local cw=$um lit lw=() k
    if [[ "${cw##*/}" == *['$`}']* ]]; then
      if ! lit=$(cmd_lit "$cw"); then unread=$cw glob_refuse ls-cmd-expansion "$cw" "the command is named by an expansion the hook cannot spell out, so it cannot tell what runs; name the command"; return 0; fi
      read -r -a lw <<<"$lit"
      lit_used=yes
      local tok_x=""
      for ((k = 0; k < i; k++)); do tok_x+=${argx[k]:-0}; done
      for k in ${lw[@]+"${lw[@]}"}; do tok_x+="0"; done
      for ((k = i + 1; k < ${#args[@]}; k++)); do tok_x+=${argx[k]:-0}; done
      analyze_simple "$term" "$base" "$depth" "${args[@]:0:i}" ${lw[@]+"${lw[@]}"} "${args[@]:i+1}"
      [[ $silenced == no ]] || group_silenced "$ds0"
      return 0
    fi
  fi
  # A brace expansion or a glob makes the command word (`{rm,-rf,~}`, `/bin/r? -rf ~`; #768), but in an
  # array, arithmetic (`(( a*100/b > 90 ))`), the rest of a pattern (`^(a|b)/[0-9]+`, pat_at) or a case
  # pattern (a word with no operand). The brace's words are judged as the command; a glob is refused
  # when it names a path, or matches a file here.
  if ((arr_at < 0 && ari_at < 0)) && [[ $pat_at == no ]]; then
    if [[ "${args[i]}" == *'{'*[,.]*'}'* ]]; then
      local prc=0
      pre_words "${args[i]}" "$base" "$um" || prc=$?
      if ((prc == 2)); then return 0; fi
      if ((prc == 0)) && { ((n > 0)) || ! globbed "${args[i]}"; }; then
        local bwc=("${bw[@]}") tok_x="" k
        for ((k = 0; k < i; k++)); do tok_x+=${argx[k]:-0}; done
        for k in "${bwc[@]}"; do tok_x+="0"; done
        for ((k = i + 1; k < ${#args[@]}; k++)); do tok_x+=${argx[k]:-0}; done
        analyze_simple "$term" "$base" "$depth" "${args[@]:0:i}" "${bwc[@]}" "${args[@]:i+1}"
        [[ $silenced == no ]] || group_silenced "$ds0"
        return 0
      fi
    fi
    if ((n > 0)) && globbed "${args[i]}" && [[ "${args[i]}" != '[' && "${args[i]}" != '[[' ]]; then
      if [[ "${args[i]}" == */* ]] || { glob_words "${args[i]}" "$base"; ((${#gw[@]})); }; then
        glob_refuse ls-cmd-expansion "${args[i]}" "the command is named by a glob, so the hook cannot tell what runs; name the command"; return 0
      fi
    fi
  fi

  case "$c" in
    cd | pushd)
      # The shell's cd is logical: it applies `..` to the logical cwd, lexically, so the target
      # normalises lexically (expand lex); cd -P walks it as the OS does (#380). The file operands
      # after it resolve from that logical cwd as the OS walks them. Given both -L and -P, bash
      # takes the last and zsh takes -P, so the hook cannot know which; nor where `cd -`, `cd ±N`,
      # a bare `pushd` (swap), `pushd ±N`, `pushd -n`, a `~-`/`~N`/`~+N` target or one the hook cannot
      # expand leave the shell: each sets cwd_lost.
      local sawp=no sawl=no lost="" why=""
      j=0
      while ((j < n)) && [[ "${a[j]}" == -[LPe@]* ]]; do
        [[ "${a[j]}" != *P* ]] || sawp=yes
        [[ "${a[j]}" != *L* ]] || sawl=yes
        ((j += 1))
      done
      if ((j < n)) && [[ "${a[j]}" == -- ]]; then ((j += 1)); fi
      [[ $c == cd ]] || plain=no
      calm=yes cd_moved="$c${a[*]:+ ${a[*]}}" cd_count=$((cd_count + 1))
      if [[ $sawp == yes && $sawl == yes ]]; then lost="$c ${a[*]:0:j}"
      # A bare cd goes to $HOME, which the command may set (#645).
      elif ((j == n)) && [[ $c == cd && "$vars_moved" == *" HOME "* ]]; then lost=cd why="the command sets HOME"
      elif ((j == n)); then [[ $c == cd ]] || lost=pushd
      # zsh's `cd OLD NEW` replaces OLD by NEW in $PWD (#385); bash refuses two operands.
      elif ((n - j > 1)); then lost="$c ${a[*]:j}" why="zsh replaces the first operand by the second in the directory's name"
      elif [[ "${a[j]}" == -* || "${a[j]}" =~ ^\+[0-9]+$ || "${a[j]}" =~ ^~[-+0-9] ]]; then lost="$c ${a[j]}"; fi
      # The target as the shell makes it (#387 review): a zsh glob is refused and loses the cwd; a
      # brace expansion or glob that makes one word is that word, any other count loses the cwd.
      local tw=${a[j]:-} rc=0
      if [[ -z "$lost" ]] && ((j < n)); then
        pre_words "$tw" "$base" "$c $tw" || rc=$?
        if ((rc == 2)); then lost="$c $tw"
        elif ((rc == 0)); then
          if ((${#bw[@]} == 1)); then tw=${bw[0]}; else lost="$c $tw"; fi
        fi
        if [[ -z "$lost" ]] && subst_word "$tw" "$base" && globbed "$sw"; then
          if glob_expand "$sw" "$base" "$c $tw" && ((${#gw[@]} == 1)); then tw=${gw[0]}; else lost="$c $tw"; fi
        fi
        # CDPATH may send a relative cd elsewhere: bash looks there before the cwd (#385).
        if [[ -z "$lost" && $cdpath == yes ]] && subst_word "$tw" "$base" && cdpath_word "$sw"; then
          lost="$c $tw" why="CDPATH may send it elsewhere; use ./$tw or an absolute path"
        fi
        # $NAME holding a recorded absolute path is that path (#699).
        if [[ -z "$lost" ]] && lit_dir "$tw" "$base" "${ax[j]:-0}"; then tw=$lsv lit_used=yes; fi
      fi
      local old=$cur old_lost=$cwd_lost
      if [[ -n "$lost" ]]; then
        lose "$lost" "$why"; plain=no inert=no
      elif ((j == n)); then cur=$home cwd_lost=""
      else
        # A relative target from a lost cwd stays lost; an absolute one the hook expands is known again.
        local known=yes
        if [[ $sawp == yes ]] && cur=$(expand "$tw" "$base"); then cur=$(phys "$cur")
        # A target the hook cannot expand ($OLDPWD, $(dirs …), `…`) may lead anywhere: lost.
        else cur=$(expand "$tw" "$base" lex) || { cur=$base; plain=no; known=no; lose "$c ${a[j]}"; }; fi
        [[ $known == no ]] || lost_rel "$tw" || cwd_lost=""
      fi
      if [[ -n "$cwd_lost" ]]; then plain=no inert=no dstack=(A)
      else
        [[ -d "$cur" ]] || plain=no
        enter_worktree "$cur"
        # It may fail (no such directory now, or an earlier command may have changed the tree) or
        # may not run (a compound command's body, a function's): see analyze.
        if { [[ ! -d "$cur" ]] && ! made_ok "$cur"; } || [[ $fs_calm == no || $cd_ctx -gt 0 || $func_seen == yes ]]; then
          cd_unsure=$cd_moved
        fi
        if [[ $c == cd || -n "$old_lost" ]]; then dstack+=(A)
        elif [[ -n "$cd_unsure" ]]; then dstack+=("M:$old")
        else dstack+=("K:$old"); fi
      fi ;;
    mkdir)
      # It removes nothing, and a later cd may enter what it makes (`mkdir -p WT/scratch; cd
      # WT/scratch`): each directory is recorded for made_ok (#385).
      [[ $filered == yes ]] || calm=yes
      local mp=n mops=()
      for ((j = 0; j < n; j++)); do
        t=${a[j]}
        case "$t" in
          --parents) mp=p ;;
          -m | --mode) ((j += 1)) ;;
          --*) ;;
          -?*) [[ "${t%%m*}" != *p* ]] || mp=p ;;
          *) mops+=("$t") ;;
        esac
      done
      for t in ${mops[@]+"${mops[@]}"}; do
        ! lost_rel "$t" || continue
        # One made in one of several directories the shell may be in (may_judge) is not sure to be there.
        [[ ${#worlds[@]} == 0 ]] || ! cwd_lost=x lost_rel "$t" || continue
        if v=$(dir_word "$t"); then mk_new+=("$mp:$v"); fi
        if t=$(expand "$t" "$base" lex); then made+=("$mp:$t"); fi
      done ;;
    popd)
      # Back to the directory the matching pushd left (#385); past the pushes, or after a cd that
      # zsh's AUTO_PUSHD may have pushed, the cwd is unknown.
      plain=no inert=no calm=yes cd_moved="popd${a[*]:+ ${a[*]}}" cd_count=$((cd_count + 1))
      local nd=${#dstack[@]} top="" pq=yes
      for t in "${a[@]:-}"; do [[ -z "$t" || "$t" == -q ]] || pq=no; done
      ((nd == 0)) || top=${dstack[nd - 1]}
      if [[ $pq == yes ]] && [[ "$top" == K:* || ( "$top" == M:* && $nd == 1 ) ]]; then
        cur=${top#?:} cwd_lost=""
        unset 'dstack[nd - 1]'
        [[ $cd_ctx == 0 && $func_seen == no ]] || cd_unsure=$cd_moved
      else lose "$cd_moved"; dstack=(A); fi ;;
    export) ((i == 0)) && record_vars "$term" "$depth" $nredir "${a[@]:-}" ;;
    for | case | select | function | source | .)
      plain=no
      [[ "$c" != function ]] || func_seen=yes
      # `function f { BODY; }`: BODY judged as written, as `f() { BODY; }` is; its `{` is skipped as
      # a keyword (#587). `function f() {` reaches here as `function f` alone: the tokenizer splits
      # it at the parenthesis and judges the body after it.
      if [[ "$c" == function ]] && ((n > 1)); then
        local tok_x="" k
        for ((k = 1; k < n; k++)); do tok_x+=${ax[k]:-0}; done
        analyze_simple "$term" "$base" "$depth" "${a[@]:1}"
      fi
      [[ "$c" != source && "$c" != . ]] || { var_names=() var_vals=() var_raw=(); }
      # A script read from stdin or made by a process substitution runs in this shell, as eval's
      # does (#594): stdin_script.
      if [[ "$c" == source || "$c" == . ]] && { [[ $n == 0 && $sin == psub ]] || [[ "${a[0]:-}" == /dev/stdin || "${a[0]:-}" == /dev/fd/0 ]] || { [[ "${a[0]:-}" =~ ^/(dev|proc/self)/fd/([1-9])$ ]] && fd_text "${BASH_REMATCH[2]}"; }; }; then stdin_script "$c" yes; fi ;;
    grep | egrep | fgrep | head | tail | cut | cat | echo | printf | ls | wc | tr | sleep | date | pwd)
      # Read-only with no file redirection, wrapper or substitution: it cannot write a pidfile or
      # move the cwd, so a quiet kill may follow it.
      if [[ $filered == no && $i == 0 && "${args[0]}" == "$c" && -z "$cmd_subs" && $cursub == 0 && $depth == 0 &&
        "$term" =~ ^(\;|nl|\&\&|\|\||\||end)$ ]]; then inert=yes; fi
      [[ $filered == yes ]] || calm=yes ;;
    true | false | : | test | '[' | exit | return) [[ $filered == yes ]] || calm=yes ;;
    gradle | gradlew)
      # --stop stops every compatible daemon on the host, other lanes' running builds included (#318).
      if [[ -n "$lane" && " ${a[*]:-} " == *" --stop "* ]]; then
        lane_deny ls-gradle-stop "$c --stop stops every lane's Gradle daemons: let an idle daemon time out"
      fi ;;
    pkill | killall)
      deny ls-kill-name "$c kills by name or pattern: kill only PIDs you recorded at start"
      # The Simulator reason is added for the application's own name only (#452), not for any
      # argument that merely contains "simulator"; killall stays denied either way.
      if [[ "$c" == killall ]]; then
        for t in "${a[@]:-}"; do
          low=$(tr '[:upper:]' '[:lower:]' <<<"$t")
          [[ "$low" != simulator ]] || deny ls-sim-quit "never quit Simulator.app: it shuts down every booted simulator"
        done
      fi ;;
    kill)
      [[ $via_xargs == no ]] || deny ls-xargs-kill "xargs kill kills whatever a search matched: kill only PIDs you recorded at start"
      for t in "${a[@]:-}"; do [[ "$t" != -1 ]] || deny ls-kill-all "kill -1 signals every process you own"; done
      # Signal 0 (kill -0, -s 0, -n 0) and kill -l only probe or list: nothing is signalled. A kill
      # whose every PID is a literal number above 1 was not fed by a search in this command, and
      # silencing it hides only "no such process".
      local probe=no literal=yes nlit=0 sk=no
      for t in "${a[@]:-}"; do
        if [[ $sk == yes ]]; then sk=no; [[ "$t" != 0 ]] || probe=yes; continue; fi
        case "$t" in
          -0 | -l | -L | -l*) probe=yes ;;
          -s | -n) sk=yes ;;
          --) ;;
          -*) ;;
          *) if [[ "$t" =~ ^[0-9]+$ ]] && ((10#$t > 1)); then ((nlit += 1)); else literal=no; fi ;;
        esac
      done
      if [[ $probe == yes && $via_xargs == no ]]; then return 0; fi
      destructive=yes
      if [[ $literal == yes && $nlit -gt 0 && $via_xargs == no ]]; then kill_literal=yes; else saw_kill=yes; fi
      # Only stderr silenced, and every PID argument is one whole substitution: quiet_kill decides.
      if [[ $nredir == 1 && $only_err == yes && $i == 0 && $depth == 0 && $cursub == 0 && $prefix_ok == yes &&
        "$term" =~ ^(\;|nl|\&\&|\|\||end)$ && -n "$cmd_subs" ]]; then
        local npid=0 nsub=0 skip=no
        for t in "${a[@]:-}"; do
          if [[ $skip == yes ]]; then skip=no; continue; fi
          case "$t" in
            -s | -n) skip=yes ;;
            -*) ;;
            '$(...)') ((npid += 1)); ((nsub += 1)) ;;
            *) ((npid += 1)) ;;
          esac
        done
        t=${cmd_subs//[^,]/}
        if ((npid > 0 && npid == nsub && nsub == ${#t} + 1)); then kill_quiet=yes inert=yes; fi
      fi ;;
    pgrep | pidof | lsof) saw_pidsrc=yes ;;
    ps)
      # ps -p/-q PID only reports on PIDs it was given (a check before a kill); any other
      # selection (-A, -a, -e, -x, -u, BSD `aux`, ...) is a process search.
      local bypid=no sel=no
      for ((j = 0; j < n; j++)); do
        t=${a[j]}
        case "$t" in
          -p | -q | --pid) bypid=yes; ((j += 1)) ;;
          -o | -O | --format) ((j += 1)) ;;
          -p[0-9]* | --pid=*) bypid=yes ;;
          -[wfjlcMmrSvhLT]*) [[ "${t#-}" != *[AaexUuGgtNdp]* ]] || sel=yes ;;
          *) sel=yes ;;
        esac
      done
      [[ $bypid == yes && $sel == no ]] || saw_pidsrc=yes ;;
    rm)
      destructive=yes
      local rec=no ends=no files=()
      for t in "${a[@]:-}"; do
        if [[ $ends == no && "$t" == -- ]]; then ends=yes
        elif [[ $ends == no && "$t" == --* ]]; then [[ "$t" != --recursive ]] || rec=yes
        elif [[ $ends == no && "$t" == -?* ]]; then [[ "$t" != *[rR]* ]] || rec=yes
        else files+=("$t"); fi
      done
      if [[ $rec == yes ]]; then
        [[ $via_xargs == no ]] || deny ls-xargs-rm-r "xargs rm -r deletes paths the hook cannot see; list and delete literal paths"
        for t in "${files[@]:-}"; do [[ -z "$t" ]] || check_delete "$t" "$base" "rm -r"; done
      else
        [[ $via_xargs == no ]] || xargs_refuse rm
        # Without -r: one entry each, judged as a write is but by the entry rm removes (#384).
        for t in "${files[@]:-}"; do [[ -z "$t" ]] || check_delete "$t" "$base" "rm" no; done
      fi
      # Only stderr silenced on a plain top-level rm of literal paths below a scratch root (#569).
      if [[ $nredir == 1 && $only_err == yes && $i == 0 && $depth == 0 && $cursub == 0 && $via_xargs == no && $line_bg == no &&
        ${#files[@]} -gt 0 && "$term" =~ ^(\;|nl|\&\&|\|\||end)$ ]]; then
        rm_quiet=yes
        for t in "${files[@]}"; do quiet_ok "$t" || rm_quiet=no; done
      fi ;;
    unlink)
      destructive=yes
      [[ $via_xargs == no ]] || xargs_refuse unlink
      for t in "${a[@]:-}"; do [[ -z "$t" || "$t" == -* ]] || check_delete "$t" "$base" "unlink" no; done ;;
    rmdir)
      # One empty directory each, judged as rm without -r; with -p (--parents) each parent the
      # word names too (`rmdir -p a/b` removes a/b, then a) (#566).
      [[ $via_xargs == no ]] || xargs_refuse rmdir
      local rp=no ends=no rw files=()
      for t in "${a[@]:-}"; do
        if [[ $ends == no && "$t" == -* ]]; then
          case "$t" in --) ends=yes ;; --parents) rp=yes ;; --*) ;; -*p*) rp=yes ;; esac
        elif [[ -n "$t" ]]; then files+=("$t"); fi
      done
      for t in ${files[@]+"${files[@]}"}; do
        check_delete "$t" "$base" "rmdir" no
        rw=$t
        while [[ $rp == yes && "$rw" == ?*/* ]]; do rw=${rw%/*}; [[ -z "$rw" || "$rw" == */ ]] || check_delete "$rw" "$base" "rmdir -p" no; done
      done ;;
    shred)
      # shred overwrites each file, through a symlink too (a write), and with -u (--remove) deletes
      # it, as rm without -r (#566). -n, -s and their long forms take a value.
      [[ $via_xargs == no ]] || xargs_refuse shred
      local su=no ends=no sk=no files=()
      for t in "${a[@]:-}"; do
        if [[ $sk == yes ]]; then sk=no
        elif [[ $ends == no && "$t" == -?* ]]; then
          case "$t" in
            --) ends=yes ;;
            -n | -s | --iterations | --size | --random-source) sk=yes ;;
            --remove*) su=yes ;;
            --*) ;;
            -*u*) su=yes ;;
          esac
        elif [[ -n "$t" ]]; then files+=("$t"); fi
      done
      for t in ${files[@]+"${files[@]}"}; do
        check_write "$t" "$base" "shred"
        [[ $su == no ]] || check_delete "$t" "$base" "shred -u" no
      done ;;
    link)
      check_ln "$base" -- ${a[@]+"${a[@]}"} ;;
    ln)
      ! ln_again ${a[@]+"${a[@]}"} || glob_refuse ls-ln-again "ln ${a[*]}" "run again, it follows the link it made before and writes where that leads; use ln -sfn, or name the links"
      if [[ -n "$lane" ]] && xin_link ${a[@]+"${a[@]}"}; then lane_deny ls-xargs-write "xargs ln: it makes a link at the path read from its input, which the hook cannot see; name literal paths"; fi
      check_ln "$base" "${a[@]:-}" ;;
    find)
      # Start paths (find_starts), wherever they stand: of the words as typed, and of those with a variable's value split.
      local fg_done=no fw_wide=no fvals=() gargs=() typed=("${a[@]}")
      find_words
      local u xmore=no starts=() del=no xdel=no fl=no fh=no maxd=-1 fl_done=no fl_why="" fls=() fla=() flx=()
      find_starts ${typed[@]+"${typed[@]}"}
      if [[ "${typed[*]:-}" != "${a[*]:-}" ]]; then
        local ty=("${starts[@]}") tfl=$fl tfh=$fh
        starts=()
        find_starts ${a[@]+"${a[@]}"}
        for t in "${ty[@]}"; do
          for u in "${starts[@]}"; do [[ "$u" != "$t" ]] || continue 2; done
          starts+=("$t")
        done
        [[ $tfl == no ]] || fl=yes
        [[ $tfh == no ]] || fh=yes
      fi
      # Under xargs its input is a start the hook cannot see, as it is in `xargs sh -c` (xin).
      if [[ $via_xargs == yes ]] && xin_start; then starts+=("$xin") xmore=yes; fi
      # Commands judged from here on run inside this find (#566): no link_maker of theirs counts.
      local find_lvl=$((${find_lvl:-0} + 1))
      # -exec, -execdir, -ok or -okdir running rm, unlink (#389), mv or rmdir (#467) deletes or moves
      # away whatever find matched below its start points ({} can be any of them). The rest of the
      # command is judged as that command run on its own, with every word that is {} or ./{} left out
      # (it names a match below a start point): rm's literal operands as rm judges them, mv's
      # destination as a write and mv's literal sources as mv's; any other {} word is read below.
      # find yields each start point itself as a {} too, unless -mindepth N (N >= 1) is given: a
      # command that can take a directory away (rm/unlink with -r, -R or -d, rmdir: xself=rec; mv:
      # xself=mv) also takes START through a word that is the match itself (find_bare; or with no {}
      # word at all), so START itself is judged as well (`find <lane> -exec rm -rf {} +` is the lane
      # worktree itself). Under -execdir/-okdir the command runs in each match's
      # directory, which the hook cannot know: a relative operand other than {} or ./{} is refused,
      # as one after a lost cwd is.
      # A {} word with a `..` part (`{}/../..`) leads from each match to where the hook cannot know: it
      # is refused; {} and ./{} name a match below a start point, judged by the starts below.
      # cp, ln and install (#468) take nothing away: their command alone is judged the same way, but
      # a {} word that is the destination (cp/install's last operand, ln's last of two or more, or
      # the -t / --target-directory value) writes into the matches, so it is judged once per start
      # point with {} read as that start (`find ~/.ssh -exec cp f {} \;` writes below ~/.ssh).
      local xw xl="" k xa xself="" mind=0 xlost xp xv xend
      local xk xc xt xno xlo xsk xgt xdi xs xr o ch xi xdir xsx xm xsc xwh xsf xmt xf xsl
      local -a xb xam xms xpr
      # -mindepth among find's own expression only, not inside an -exec'd command (`-exec echo
      # -mindepth 1 \;`): each -exec... runs to its `;`, or a `+` right after {}.
      # -delete too, so an -exec'd find's own -delete is not this find's (#566). Before the first
      # action (fact), the tests that keep the start itself from being a match (find_excl): -name,
      # -iname and -type in a plain chain of tests. fcx: an -o, !, -not, a comma or a parenthesis
      # anywhere in find's own expression, after an action too (`-name x -delete -o -delete`).
      # The value of a test is no test (av: values still to come), but a -delete there still counts.
      local inx=no fact=no fcx=no fnm=() ftp="" av=0
      for ((k = 0; k < n; k++)); do
        if ((av > 0)); then
          av=$((av - 1))
          case "${a[k]}" in -delete | -rm) del=yes fact=yes ;; esac
          continue
        fi
        if [[ $inx == yes ]]; then
          [[ "${a[k]}" != ';' ]] || inx=no
          [[ "${a[k]}" != + || "${a[k-1]//$MKBR/$BR}" != '{}' ]] || inx=no
          continue
        fi
        [[ $inx == yes || ! "${a[k]}" =~ ^($re_findval|$re_findarg)$ ]] || av=1
        [[ "${a[k]}" != -fprintf ]] || av=2
        # The file -fprint and the like write (#902).
        case "${a[k]}" in -fprint | -fprint0 | -fprintf | -fls)
          t=${a[k+1]:-}
          [[ $via_xargs == no ]] || { [[ -n "$xrepl" && "${t//$MKBR/$BR}" != *"${xrepl//$MKBR/$BR}"* ]] || [[ -z "$xrepl" && -n "$t" ]]; } || t=$xin
          more=yes check_write "$t" "$base" "find ${a[k]}" ;;
        esac
        case "${a[k]}" in -exclude | -o | -or | '!' | -not | , | '(' | ')' | $'\024'* | $'\025'*) fcx=yes ;; esac
        if [[ $fact == no ]]; then
          case "${a[k]}" in
            -name | -iname) fnm+=("${a[k]}" "${a[k+1]:-*}") ;;
            -type) ftp+="${a[k+1]:-d}" ;;
          esac
        fi
        case "${a[k]}" in
          # -rm is bfs's other name for it.
          -delete | -rm) del=yes fact=yes ;;
          -exec | -execdir | -ok | -okdir) inx=yes fact=yes ;;
          -mindepth) if [[ "${a[k+1]:-}" =~ ^[0-9]+$ ]]; then mind=$((10#${a[k+1]})); fi ;;
          # The deepest -maxdepth bounds the symlink scan (#541); none or another value: no bound.
          -maxdepth) if [[ "${a[k+1]:-}" =~ ^[0-9]+$ ]] && ((10#${a[k+1]} > maxd)); then maxd=$((10#${a[k+1]})); fi ;;
          -follow) fl=yes ;;
        esac
      done
      # These tests may be no tests (find_words): none keeps a start safe.
      [[ $fw_wide == no ]] || { mind=0 maxd=-1 fcx=yes; }
      for ((j = 0; j < n; j++)); do
        case "${a[j]}" in -exec | -execdir | -ok | -okdir) ;; *) continue ;; esac
        xi=$((j + 1)) xw=${a[j+1]:-} xw=${xw##*/}
        # A wrapper runs the command after its own options (#566; wrap_opts): nice, timeout [opts]
        # DURATION, sudo/doas, command, nohup, time, caffeinate, stdbuf, ionice, arch, sandbox-exec,
        # chronic, busybox/toybox and env [opts] [NAME=VALUE]..., in any order; that command is judged
        # as the -exec'd one. env -S/-C (a command line in one string, another directory) is asked;
        # an option the hook does not know fails closed.
        wrc=0
        while :; do
          case "$xw" in
            busybox | toybox) xi=$((xi + 1)) ;;
            # direnv exec DIR CMD and mise exec ... -- CMD run CMD (#609); mise -c and the rest refused.
            # direnv runs WORD itself when it is no directory (#609 review): the directory on disk
            # decides; one the hook cannot spell out or find (or relative under -execdir) is refused.
            direnv)
              [[ "${a[xi+1]:-}" == exec ]] || break
              unmark "${a[xi+2]:-}"
              case "$um" in
                . | .. | '~' | */) xi=$((xi + 3)) ;;
                *)
                  if [[ -z "$um" || "$um" == *['$`']* || "$um" == *'{}'* ]]; then wrc=1 wbad="exec $um"; break; fi
                  if [[ ( "${a[j]}" == -execdir || "${a[j]}" == -okdir ) && "$um" != /* ]]; then wrc=1 wbad="exec $um"; break; fi
                  if ! xv=$(expand "$um" "$base") || [[ ! -e "$xv" ]]; then wrc=1 wbad="exec $um"; break; fi
                  if [[ -d "$xv" ]]; then xi=$((xi + 3)); else xi=$((xi + 2)); fi ;;
              esac ;;
            mise | rtx)
              mise_pre "${a[@]:xi+1}" || wrc=$?
              if ((wrc == 5)); then wrc=0; break; fi
              ((wrc == 0)) || break
              xi=$((xi + 1 + wn))
              mise_opts "${a[@]:xi+1}" || wrc=$?
              if ((wrc != 0)); then wrc=1 wbad="exec ${wbad:--c}"; break; fi
              xi=$((xi + 1 + wn)) ;;
            nice | timeout | gtimeout | sudo | doas | stdbuf | gstdbuf | ionice | command | nohup | time | caffeinate | \
              arch | sandbox-exec | chronic | env)
              wrap_opts "$xw" "${a[@]:xi+1}" || wrc=$?
              ((wrc == 0)) || break
              # time -o F writes F (#580): a {} in it, or a relative F under -execdir, names a path
              # the hook cannot know.
              for xv in ${wout[@]+"${wout[@]}"}; do
                xv=${xv//$MKBR/$BR}
                if [[ "$xv" == *'{}'* ]] || { [[ "${a[j]}" == -execdir || "${a[j]}" == -okdir ]] && [[ "$xv" != /* ]]; }; then
                  glob_refuse ls-find-time-o "find ${a[j]} time -o $xv" "it writes a file named from each match, or in its directory; name an absolute literal path"
                else check_write "$xv" "$base" "find ${a[j]} time -o"; fi
              done
              xi=$((xi + 1 + wn))
              [[ "$xw" != *timeout ]] || xi=$((xi + 1))
              if [[ "$xw" == env ]]; then
                # GIT_* reach the git clean it runs, directly or in sh -c (#586): noted as above.
                while ((xi < n)) && [[ "${a[xi]}" == *=* ]]; do git_env_note "" "${a[xi]}"; xi=$((xi + 1)); done
                # Options again after NAME=VALUE words, as at the top level.
                if [[ $wdd == no && "${a[xi]:-}" == -?* ]]; then xi=$((xi - 1)) xw=env; continue; fi
              fi ;;
            *) break ;;
          esac
          xw=${a[xi]:-} xw=${xw##*/}
        done
        if ((wrc == 2)); then
          ask ls-env-string "find ${a[j]} env $wbad: the hook cannot judge the command env runs from a string or another directory; run it directly"
          continue
        fi
        # --help / --version: the wrapper runs nothing (#580).
        ((wrc != 3)) || continue
        if ((wrc == 1)); then
          glob_refuse ls-wrap-opt "find ${a[j]} $xw $wbad" "an option the hook does not know, whose value could be read as the command; run the command directly"
          continue
        fi
        if ((xi < n)) && unread "$xi"; then
          unmark "${a[xi]}"
          if [[ "${um##*/}" == *['$`}']* ]]; then
            glob_refuse ls-cmd-expansion "find ${a[j]} $um" "the command is named by an expansion the hook cannot spell out, so it cannot tell what runs; name the command"
            continue
          fi
        fi
        case "$xw" in
          rm | grm | unlink | gunlink | mv | gmv | rmdir | grmdir) xk=take ;;
          cp | gcp | ln | gln | install | ginstall) xk="write" ;;
          sh | bash | zsh | dash | ksh | fish) find_sh "$xi"; continue ;;
          # Other writers and deleters, and a find run directly (#566): judged as run alone, each
          # {} word read as each start point and START/MATCH (find_plain).
          truncate | gtruncate | tee | gtee | dd | gdd | shred | gshred | rsync | git | find | gfind | bfs | \
            touch | gtouch | sed | gsed | perl) xk=plain ;;
          *) continue ;;
        esac
        find_globs
        xa=() xpr=() xend=no xc=${xw#g} xt="" xno=0 xlo=-1 xsk="" xdir=no xam=() xsx=no xsc="" xwh=no xsf=no xmt=no xsl=no
        [[ "$xw" != git ]] || xc=git
        # ln, and cp with -s or -l, make links to the matches (xsl).
        [[ $xc != ln ]] || xsl=yes
        if [[ $xk == take ]]; then
          xdel=yes xl="${xl:+$xl/}$xc"
          case "$xw" in rmdir | grmdir) xsc=rec ;; mv | gmv) xsc="mv" ;; esac
        fi
        for ((k = xi; k < n; k++)); do
          # A quoted {} arrives marked (MK): '{}' is \021\022.
          t=${a[k]//$MKBR/$BR}
          case "$t" in
            ';') break ;;
            +) [[ "${xa[${#xa[@]}-1]:-}" != '{}' ]] || break ;;
          esac
          xa+=("$t")
          ((k > xi)) || continue
          # cp, ln, install: track the operands and the -t directory to find the destination. The
          # separate value of an option that takes one is no path (-S; install's -m -o -g and BSD's
          # -B -f -h -l -M -N; --suffix --mode --owner --group --strip-program --sparse --no-preserve
          # or a prefix of one, #515). install -d makes every operand a directory (xdir); the value of
          # its -D, -S or -T, a flag to GNU install, is one too (xam).
          xgt=""
          if [[ $xend == no ]]; then long_opt "$xc" "$t"; else lo=$t; fi
          if [[ -n "$xsk" ]]; then
            [[ $xsk != amb ]] || xam+=("$t")
            [[ $xsk == tdir ]] || { xsk=""; continue; }
            xsk="" xt=$((${#xa[@]} - 1))
          elif [[ $xk == write && $xend == no && "$t" == -?* && "$t" != -- ]]; then
            case "$lo" in
              --target-directory=*) xt=$((${#xa[@]} - 1)) ;;
              --target-directory) xsk=tdir ;;
              --suffix | --mode | --owner | --group | --strip-program | --sparse | --no-preserve) xsk="val" ;;
              --directory) [[ $xc != install ]] || xdir=yes ;;
              --symbolic-link | --link) [[ $xc != cp ]] || xsl=yes ;;
              --*) : ;;
              *)
                o=${t#-}
                while [[ -n "$o" ]]; do
                  ch=${o:0:1} o=${o:1}
                  case "$xc:$ch" in
                    *:t) if [[ -n "$o" ]]; then xgt=$o xt=$((${#xa[@]} - 1)); else xsk=tdir; fi; o="" ;;
                    install:S) if [[ -n "$o" ]]; then xam+=("$o"); else xsk=amb; fi; o="" ;;
                    # A value to BSD install, a flag to GNU's: as run alone (above).
                    install:[DT])
                      if [[ -n "$o" ]]; then xam+=("$o")
                      elif [[ "${a[k+1]:-}" != -* ]]; then xsk=amb; fi ;;
                    *:S | install:[BfghlMmNo]) [[ -n "$o" ]] || xsk="val"; o="" ;;
                    install:d) xdir=yes ;;
                    cp:[sl]) xsl=yes ;;
                  esac
                done ;;
            esac
          elif [[ $xk == write ]] && ! [[ $xend == no && "$t" == -- ]]; then
            xno=$((xno + 1)) xlo=$((${#xa[@]} - 1))
          fi
          # mv's -t / --target-directory value is its destination: a {} there writes into each
          # match, a symlink match included, as a {} last operand does (#541). The -S / --suffix
          # value is skipped (`mv -S -t -t {} f` targets {}).
          if [[ $xmt == yes ]]; then xmt=no; [[ "$t" != *'{}'* ]] || xsf=yes
          elif [[ $xmt == skip ]]; then xmt=no
          elif [[ $xc == mv && $xend == no ]]; then
            case "$lo" in
              --target-directory=*) [[ "$t" != *'{}'* ]] || xsf=yes ;;
              --target-directory) xmt=yes ;;
              --suffix) xmt=skip ;;
              --*) : ;;
              -?*)
                # The first t or S of a cluster takes the rest of it, or else the next word.
                o=${t#-} o=${o#"${o%%[tS]*}"}
                case "$o" in t) xmt=yes ;; t*) [[ "$t" != *'{}'* ]] || xsf=yes ;; S) xmt=skip ;; esac ;;
            esac
          fi
          # After the command's own `--` every word is an operand, `--a/../x` included.
          if [[ $xend == no && "$t" == -- ]]; then xend=yes; continue; fi
          if [[ $xend == no ]]; then
            case "$xw:$t" in
              *rm:--recursive | *rm:--dir | *unlink:--recursive | *unlink:--dir) xsc=rec ;;
              *rm:--* | *unlink:--*) ;;
              *rm:-*[rRd]* | *unlink:-*[rRd]*) xsc=rec ;;
            esac
          fi
          if [[ "$t" == *'{}'* ]]; then
            if find_bare "$t"; then xwh=yes; else xsx=yes; fi
            # Any {} word but the match itself leads through it, a symlink match included (#541).
            [[ "$t" == '{}' || "$t" == './{}' ]] || xsf=yes
            xp="/${t%/}/"
            if [[ "$xp" == */../* ]]; then
              glob_refuse ls-find-dotdot "find ${a[j]} $xw $t" "a {} word with a .. part leads from each match to where the hook cannot know; name the path"
            elif [[ "${a[j]}" == -execdir || "${a[j]}" == -okdir ]] && [[ "$t" != '{}'* && "$t" != './{}'* ]]; then
              # GNU find makes {} ./NAME under -execdir, so `.{}` is ../NAME; other finds pass NAME.
              glob_refuse ls-find-brace-pos "find ${a[j]} $xw $t" "{} not at the start of the word means different paths to different finds; use {} or ./{}"
            fi
            continue
          fi
          # Under -execdir/-okdir a relative path runs from each match's directory: a bare operand,
          # a --opt=VALUE, a glued -tDIR (mv, cp, ln, install), or a short option word holding a /.
          xv=""
          if [[ $xend == yes ]]; then
            case "${a[j]}" in -execdir | -okdir) xv=$t ;; esac
          else case "${a[j]}:$lo" in
            -execdir:--suffix=* | -okdir:--suffix=* | -execdir:--backup=* | -okdir:--backup=*)
              [[ "${t#*=}" != */* ]] || xv=${t#*=} ;;
            -execdir:--mode=* | -okdir:--mode=* | -execdir:--owner=* | -okdir:--owner=* | -execdir:--group=* | \
              -okdir:--group=* | -execdir:--sparse=* | -okdir:--sparse=* | -execdir:--no-preserve=* | -okdir:--no-preserve=*) : ;;
            -execdir:--*=* | -okdir:--*=*) xv=${t#*=} ;;
            -execdir:--* | -okdir:--*) ;;
            -execdir:-* | -okdir:-*)
              if [[ -n "$xgt" ]]; then xv=$xgt
              elif [[ "$xw" == *mv && "$t" == -*t?* ]]; then xv=${t#*t}
              elif [[ "$t" == */* ]]; then xv=${t#-}; fi ;;
            -execdir:* | -okdir:*) xv=$t ;;
          esac; fi
          if [[ -n "$xv" ]]; then
            xlost=$cwd_lost cwd_lost="find ${a[j]}"
            # find_plain refuses these only for a command that writes or deletes (#566).
            if lost_rel "$xv" && [[ $xk == plain ]]; then xpr+=("$t")
            elif lost_rel "$xv"; then
              glob_refuse ls-find-execdir-rel "find ${a[j]} $xw $t" "it runs in each match's directory, which the hook cannot know; use an absolute path"
            fi
            cwd_lost=$xlost
          fi
        done
        if [[ $xk == plain ]]; then find_plain; continue; fi
        # START itself is taken only through a word that is {} or ./{} itself, or by a command
        # with no {} word at all (as before #527): `rm -rf {}/build` takes START/build, not START.
        if [[ $xwh == yes || $xsx == no ]]; then
          case "$xsc" in rec) xself=rec ;; mv) [[ $xself == rec ]] || xself="mv" ;; esac
        fi
        # The destination of cp, ln or install, when a {} word (xdi in xa).
        xdi=-1
        if [[ $xk == write ]]; then
          if [[ -n "$xt" ]]; then xdi=$xt
          elif [[ $xc != ln ]] || ((xno >= 2)); then xdi=$xlo; fi
          ((xdi < 0)) || [[ "${xa[xdi]}" == *'{}'* ]] || xdi=-1
          # ln with one operand and no -t links into the current directory: under -execdir/-okdir
          # that is each match's directory, which the hook cannot know.
          if [[ $xc == ln && -z "$xt" ]] && ((xno == 1)); then
            case "${a[j]}" in
              -execdir | -okdir) glob_refuse ls-find-ln-one "find ${a[j]} $xw" "ln with one operand links into each match's directory, which the hook cannot know; name the link path" ;;
            esac
          fi
          # install -d: the -D/-S/-T value is a directory too, relative to each match's under -execdir.
          if [[ $xdir == yes ]]; then
            case "${a[j]}" in
              -execdir | -okdir)
                xlost=$cwd_lost cwd_lost="find ${a[j]}"
                for t in ${xam[@]+"${xam[@]}"}; do
                  [[ "$t" == *'{}'* || "$t" == -* ]] || ! lost_rel "$t" ||
                    glob_refuse ls-find-execdir-rel "find ${a[j]} $xw $t" "it runs in each match's directory, which the hook cannot know; use an absolute path"
                done
                cwd_lost=$xlost ;;
            esac
          fi
        fi
        # A word that is the match itself ({}, ./{}, {}/, {}/.; find_bare) is left out (the starts
        # below judge it), but a {} destination is read as each start point in turn, and so is every
        # {} word of install -d (#515). Any other {} word ({}/x, {}.bak, x{}; refused above when it
        # climbs with ..) is a path from each match (#527), judged as a literal operand: read as
        # START/MATCH (any match below the start: `find .. -exec cp x {}.bak \;` writes ../MATCH.bak)
        # and, unless -mindepth N >= 1, as each start too (`find . -maxdepth 0 -exec rm -rf
        # {}/link/x \;`). A link's target ({} as ln's source, xsl) is judged too, as it is for ln run
        # alone (check_ln): `find up/ -exec ln -sf {} x1 \;` makes x1 a link to ../main, and the next
        # run follows it and writes there. So it is read as each start and START/MATCH.
        if [[ $xdir == yes || $xsx == yes || $xsl == yes ]] || ((xdi >= 0)); then
          for xs in "${starts[@]}"; do
            xs=${xs%/} xs=${xs:-/} xms=("$xs")
            if ((mind > 0)); then xms=("${xs%/}/MATCH")
            elif [[ $xsx == yes || $xsl == yes ]]; then xms+=("${xs%/}/MATCH"); fi
            for xm in "${xms[@]}"; do
              xb=("${xa[@]}")
              for ((k = ${#xb[@]} - 1; k > 0; k--)); do
                xr=${xb[k]}
                [[ "$xr" == *'{}'* ]] || continue
                [[ "$xr" != './{}'* ]] || xr=${xr#./}
                xp="/${xr%/}/"
                if [[ "$xp" == */../* ]]; then unset 'xb[k]'
                elif ! find_bare "$xr"; then xb[k]=${xr//'{}'/$xm}
                elif [[ $xdir == yes ]] || ((k == xdi)); then xb[k]=${xr//'{}'/$xs}
                elif [[ $xsl == yes ]]; then xb[k]=${xr//'{}'/$xm}
                else unset 'xb[k]'; fi
              done
              analyze_simple ";" "$base" "$depth" "${xb[@]}"
            done
          done
        else
          xb=("${xa[@]}")
          for ((k = ${#xb[@]} - 1; k > 0; k--)); do [[ "${xb[k]}" != *'{}'* ]] || unset 'xb[k]'; done
          analyze_simple ";" "$base" "$depth" "${xb[@]}"
        fi
        # Symlinks among the matches (#541): a {} word that leads through the match ({}/x, {}/), a {}
        # destination, a link's target (xsl), mv's last operand, or any {} word under -L, is judged once more per symlink
        # find can yield (find_links), {} read as that link's path, and under -L as a match below it.
        [[ $xc != mv || "${xa[${#xa[@]}-1]}" != *'{}'* ]] || xsf=yes
        if [[ $fl == yes || $xsf == yes || $xdir == yes || $xsl == yes ]] || ((xdi >= 0)); then
          find_links || ask ls-find-links "find ${a[j]} $xw: $fl_why; name the paths, or run the command on each match yourself"
          for ((xf = 0; xf < ${#fls[@]}; xf++)); do
            xm=${fls[xf]} xms=()
            case "${a[j]}" in -execdir | -okdir) xm=${fla[xf]} ;; esac
            [[ ${flx[xf]} == no ]] || xms+=("$xm")
            [[ $fl == no ]] || xms+=("$xm/MATCH")
            for xs in ${xms[@]+"${xms[@]}"}; do
              xb=("${xa[@]}")
              # find's own spelling of the link: `./{}` and `.//{}/x` read it from the cwd. Under
              # -execdir/-okdir {} is the link in its own directory: its absolute path.
              for ((k = ${#xb[@]} - 1; k > 0; k--)); do
                xr=${xb[k]}
                [[ "$xr" == *'{}'* ]] || continue
                case "${a[j]}:$xr" in -execdir:./{}* | -okdir:./{}*) xr=${xr#./} ;; esac
                xp="/${xr%/}/"
                if [[ "$xp" == */../* ]]; then unset 'xb[k]'; else xb[k]=${xr//'{}'/$xs}; fi
              done
              analyze_simple ";" "$base" "$depth" "${xb[@]}"
            done
          done
        fi
        # mv, and cp when it keeps links, of a link to one name that is no directory: the next run
        # follows it there (#902), so where each link leads is judged as written.
        t=${xa[${#xa[@]}-1]}
        if [[ "$t" != *'{}'* && "$t" != */ && ( -z "$ftp" || "$ftp" == *l* || $fcx == yes ) ]] &&
          { [[ $xc == mv ]] || [[ $xc == cp && " ${xa[*]:1} " =~ [[:space:]](-[A-Za-z]*[aPdRr]|--archive|--no-d|--recursive|--preserve) ]]; } &&
          ! dir_then "$t"; then
          find_links_again "$t"
        fi
      done
      # -delete takes what a glob start makes too: `find -H h? -delete` empties ~ through hm.
      [[ $del == no ]] || find_globs
      # find -L -delete deletes below each symlink's target: each one judged as rm -r LINK/* (#541).
      if [[ $del == yes && $fl == yes ]]; then
        find_links || ask ls-find-links "find -L -delete: $fl_why; name the paths"
        for t in ${fls[@]+"${fls[@]}"}; do check_delete "$t/*" "$base" "find -L -delete"; done
      fi
      # A start that is a symlink and that find follows (-H, or spelled `s2/`, `s2/.`) has its
      # target's contents deleted: judged as rm -r START/* (#541).
      if [[ $del == yes && $fl == no ]]; then
        for t in "${starts[@]}"; do
          [[ $fh == yes || "$t" =~ /\.?/*$ ]] || continue
          # A start the hook cannot spell out is refused below as find -delete's own start.
          if lost_rel "$t" || ! xs=$(expand "$t" "$base"); then continue; fi
          xr=${t%/} xr=${xr%/.}
          [[ ! -L "$xs" ]] || check_delete "${xr:-/}/*" "$base" "find -H -delete"
        done
      fi
      if [[ $del == yes || $xdel == yes ]]; then
        destructive=yes
        # -delete judges each start as a recursive deletion of itself (#389); an -exec'd command as
        # one of everything below it (`START/*`, #467): {} is any match, the start among them, but a
        # start in the lane is the lane's to clean, as `rm -rf <lane>/*` is.
        for t in "${starts[@]}"; do
          # A start find surely does not yield itself (find_excl, #566) loses only what is below it.
          # A start that is a symlink find does not follow (-P, spelled without a trailing / or a
          # last . part) has nothing below it to delete; followed, it is judged above (#541).
          if [[ $del == yes ]]; then
            if ! find_excl "$t"; then check_delete "$t" "$base" "find -delete"
            elif [[ "$t" == */ || "$t" =~ (^|/)\.\.?$ ]] || lost_rel "$t" || ! xs=$(expand "$t" "$base") || [[ ! -L "$xs" ]]; then
              check_delete "${t%/}/*" "$base" "find -delete"
            fi
            continue
          fi
          local smk="${#denies}.${#asks}" sd=$t
          # rm, rmdir and mv refuse . and .., so such a start is never taken itself.
          while [[ "$sd" == */ && "$sd" != / ]]; do sd=${sd%/}; done
          case "$sd" in . | .. | */. | */..) sd="" ;; esac
          if [[ -n "$sd" ]] && ! find_excl "$t"; then
            # START itself, when the command can take it (xself above).
            case "$xself" in
              rec) check_delete "$t" "$base" "find -exec $xl" ;;
              mv) take_source "$t" "$base" "find -exec $xl" ;;
            esac
          fi
          [[ "${#denies}.${#asks}" != "$smk" ]] || check_delete "${t%/}/*" "$base" "find -exec $xl"
        done
      fi ;;
    fd | fdfind)
      local fd_cmds=()
      fd_exec ;;
    osascript)
      # Match the application a script targets (#452), not the word: a path or a name that merely
      # contains "simulator" stays allowed.
      low=$(tr '[:upper:]' '[:lower:]' <<<"${a[*]:-}")
      # "simulator" counts as a word of its own (an app or process name, a killall argument), never
      # as a path component or part of a hyphenated name; the bundle id and a Simulator.app path
      # count anywhere.
      if [[ "$low" == *quit* || "$low" == *kill* || "$low" == *close* ]] &&
        [[ "$low" =~ (^|[^[:alnum:]/_.-])simulator($|[^[:alnum:]/_-]) || "$low" == *com.apple.iphonesimulator* ||
          "$low" == */simulator.app* ]]; then
        deny ls-sim-quit "never quit Simulator.app: it shuts down every booted simulator; use xcrun simctl on your own device"
      fi ;;
    open)
      # Match the application (#452), not the word: any path component of an operand (or of the -a
      # value) that is Simulator.app (so Simulator.app/., Simulator.app/Contents/MacOS/... count), -a
      # naming Simulator, or -b com.apple.iphonesimulator. Each operand is judged as the shell makes
      # it: braces split, globs expanded on disk (Simulator.ap? counts, build/*.app is its matches),
      # and zsh-only glob syntax ((S|s)imulator.app) refused. Other paths are fine whatever their
      # directories are called.
      local ot ow ol oc oname want="" orc
      local -a ocs ows oex
      for ot in "${a[@]:-}"; do
        orc=0; pre_words "$ot" "$base" "open $ot" || orc=$?
        ((orc != 2)) || continue
        if ((orc == 0)); then ows=("${bw[@]}"); else ows=("$ot"); fi
        oex=()
        for ow in "${ows[@]}"; do
          if subst_word "$ow" "$base"; then ow=$sw; else unmark "$ow"; ow=$um; fi
          if globbed "$ow"; then
            glob_expand "$ow" "$base" "open $ot" || continue
            oex+=("${gw[@]:-}")
          else
            oex+=("$ow")
          fi
        done
        oname=""
        for ow in "${oex[@]:-}"; do
          [[ -n "$ow" ]] || continue
          ol=$(tr '[:upper:]' '[:lower:]' <<<"$ow")
          IFS=/ read -ra ocs <<<"$ol"
          for oc in "${ocs[@]:-}"; do
            [[ "$oc" != simulator.app ]] || deny ls-sim-open "never open Simulator.app; boot your own device with xcrun simctl boot <udid>"
          done
          if [[ -n "$want" ]]; then
            if [[ "$want" == b ]]; then
              [[ "$ol" != com.apple.iphonesimulator ]] || deny ls-sim-open "never open Simulator.app; boot your own device with xcrun simctl boot <udid>"
            else
              while [[ "$ol" == */ ]]; do ol=${ol%/}; done
              oname=${ol##*/}; oname=${oname%.app}
              [[ "$oname" != simulator ]] || deny ls-sim-open "never open Simulator.app; boot your own device with xcrun simctl boot <udid>"
            fi
          fi
        done
        if [[ -n "$want" ]]; then want=""; continue; fi
        # A short-option cluster holding -a or -b: the value is what follows, else the next word.
        unmark "$ot"; ol=$(tr '[:upper:]' '[:lower:]' <<<"$um")
        if [[ "$ol" =~ ^-[^ab-]*([ab])(.*)$ ]]; then
          if [[ -z "${BASH_REMATCH[2]}" ]]; then want=${BASH_REMATCH[1]}; continue; fi
          oname=${BASH_REMATCH[2]}
          if [[ "${BASH_REMATCH[1]}" == b ]]; then
            [[ "$oname" != com.apple.iphonesimulator ]] || deny ls-sim-open "never open Simulator.app; boot your own device with xcrun simctl boot <udid>"
          else
            while [[ "$oname" == */ ]]; do oname=${oname%/}; done
            oname=${oname##*/}; oname=${oname%.app}
            [[ "$oname" != simulator ]] || deny ls-sim-open "never open Simulator.app; boot your own device with xcrun simctl boot <udid>"
          fi
        fi
      done ;;
    xcrun | simctl)
      local s=("${a[@]:-}")
      [[ "$c" != xcrun ]] || { [[ "${s[0]:-}" == simctl ]] && s=("${s[@]:1}") || s=(); }
      case "${s[0]:-}" in
        shutdown | erase | delete)
          destructive=yes
          for t in "${s[@]:1}"; do [[ "$t" != all ]] || deny ls-simctl-all "simctl ${s[0]} all touches every simulator: name your own UDID"; done
          # Shutting one named device down loses nothing; silence hides only "already shut down".
          if [[ "${s[0]}" == shutdown && ${#s[@]} == 2 && "${s[1]}" != all && "${s[1]}" != booted && "${s[1]}" != -* ]]; then stop_named=yes; fi ;;
      esac ;;
    adb)
      local hasdev=no
      for ((j = 0; j < n; j++)); do
        [[ "${a[j]}" == -s || "${a[j]}" == -t ]] || continue
        hasdev=yes
      done
      [[ -z "${ANDROID_SERIAL:-}" ]] || hasdev=yes
      [[ " ${a[*]:-} " != *" kill-server "* ]] || deny ls-adb-kill-server "adb kill-server drops every lane's devices"
      if [[ " ${a[*]:-} " == *" emu kill "* ]]; then
        destructive=yes
        [[ $hasdev == yes ]] || deny ls-adb-emu-kill "adb emu kill without -s <serial> may stop another lane's emulator"
        # Stopping one named emulator loses nothing; silence hides only "OK" or "no such device".
        [[ $hasdev == no ]] || stop_named=yes
      fi ;;
    avdmanager) [[ " ${a[*]:-} " != *" delete "* ]] || destructive=yes ;;
    git)
      [[ " ${a[*]:-} " != *" worktree remove "* && " ${a[*]:-} " != *" clean "* ]] || destructive=yes
      # git_clean reads gwt / gdir, GIT_WORK_TREE / GIT_DIR set for the command (#566).
      ((n == 0)) || { git_alias; git_note "${a[@]}"; check_git "$base" "${a[@]}"; git_clean "$base" "${a[@]}"; }
      # Its work tree or git dir from xargs's input, for a subcommand that rewrites a tree (#609).
      if [[ -n "$lane" ]] && ((n > 0)) && xin_git "${a[@]}"; then lane_deny ls-xargs-git "$xg_how git $xg_sub: it runs in the work tree read from its input (-C, --work-tree, --git-dir, GIT_WORK_TREE or a cd), which the hook cannot see; name literal paths"; fi ;;
    bash | sh | zsh | dash | ksh | fish)
      # The scripts after the shell's options, `--` included (sh_cidx, #515; fish_cidx, #594).
      local scs=() scx=() k ari_next='exp'
      case "$c" in bash | zsh) ari_next=yes ;; fish) ari_next=no ;; esac
      shmiss=no
      if [[ $c == fish ]]; then fish_cidx ${a[@]+"${a[@]}"}; scs=(${fsc[@]+"${fsc[@]}"}) scx=(${fsx[@]+"${fsx[@]}"})
      else sh_cidx ${a[@]+"${a[@]}"}; ((shc < 0 || shc >= n)) || { scs=("${a[shc]}") scx=("${ax[shc]:-0}"); }; fi
      # No script word: the shell reads its script from stdin (sh_stdin, #594).
      if ((${#scs[@]} == 0)) && [[ $via_xargs == no ]] && sh_stdin "$c" ${a[@]+"${a[@]}"}; then stdin_script "$c" no; fi
      # `xargs sh -c` with nothing after it: each input is the script (#890). fish_cidx gives such a
      # -c an empty script.
      if [[ $c == fish && ${#scs[@]} != 0 && -z "${scs[*]}" ]]; then shmiss=yes; fi
      if [[ $via_xargs == yes && $shmiss == yes ]]; then xin_refuse "xargs $c -c" "it runs the script read from its input"; fi
      for ((k = 0; k < ${#scs[@]}; k++)); do
        # A script holding an expansion the hook cannot see runs code it cannot judge (#594).
        if [[ ${scx[k]} == 1 ]]; then
          unread=${scs[k]} glob_refuse ls-unspelled "$c -c" "its script holds an expansion the hook cannot spell out (\$NAME, \$(...), a backquote), which the shell runs as code; put the commands in the script itself"
          continue
        fi
        # Under xargs: xargs_script (#566, #580), or with words after the script xargs_words (#890).
        if [[ $via_xargs == yes && $c != fish ]] && ((shc + 1 < n)); then xargs_words "xargs $c -c" "${scs[k]}"
        elif [[ $via_xargs == yes ]]; then xargs_script "xargs $c -c" "${scs[k]}"; else analyze "${scs[k]}" "$base" $((depth + 1)); fi
      done ;;
    python | python[0-9]* | node | nodejs | ruby | php) interp_stdin "$c" ${a[@]+"${a[@]}"} ;;
    eval)
      # eval runs in this shell: a cd in it moves the cwd the rest of the command sees (#385).
      local cds=$cd_count ari_next=$ari_sh
      # Words holding an expansion the hook cannot see are code it cannot judge (#594), but for one
      # common form: eval "$(CMD ...)" of a known environment setup (eval_sub), whose one word is
      # judged there, not as a command named by an expansion (#609).
      if [[ " ${ax[*]:-} " == *" 1 "* ]]; then
        if ((n == 1)) && [[ "${a[0]}" == '$(...)' && "$cmd_subs" =~ ^[0-9]+$ ]]; then ev_subs+=("$cmd_subs"); return 0
        else unread="${a[*]}" glob_refuse ls-unspelled "eval" "its words hold an expansion the hook cannot spell out (\$NAME, \$(...), a backquote), which eval runs as code; run the commands directly"; fi
      fi
      analyze "${a[*]:-}" "$base" $((depth + 1))
      ((cd_count == cds)) || { lose eval "a cd inside it"; cd_moved="eval"; } ;;
    watch)
      # watch runs its words joined, as sh -c does, or with -x as a command (#594).
      watch_opts ${a[@]+"${a[@]}"}
      if ((wrc == 1)); then glob_refuse ls-wrap-opt "watch $wbad" "an option the hook does not know, whose value could be read as the command; run the command directly"
      elif ((wrc == 0 && wch_i < n)); then
        if [[ $wch_x == yes ]]; then
          local tok_x="" k
          for ((k = wch_i; k < n; k++)); do tok_x+=${ax[k]:-0}; done
          analyze_simple "$term" "$base" "$depth" "${a[@]:wch_i}"
        elif [[ " ${ax[*]:wch_i} " == *" 1 "* ]]; then
          glob_refuse ls-unspelled "watch" "its words hold an expansion the hook cannot spell out, which sh -c runs as code; run the commands directly"
        else analyze "${a[*]:wch_i}" "$base" $((depth + 1)); fi
      fi ;;
    parallel)
      # GNU parallel runs its command for each input, as xargs sh -c does (#594).
      parallel_cmd ;;
    tee | truncate | dd)
      # Under xargs the files come from its input, which the hook cannot see: in a lane, refused (#566).
      [[ $via_xargs == no || -z "$lane" ]] || lane_deny ls-xargs-write "xargs $c: it writes the paths read from its input, which the hook cannot see; name literal paths"
      if [[ $c == dd ]]; then
        for t in "${a[@]:-}"; do [[ "$t" != of=* ]] || check_write "${t#of=}" "$base" "dd"; done
      else
        for t in "${a[@]:-}"; do [[ "$t" == -* ]] || check_write "$t" "$base" "$c"; done
      fi ;;
    chmod | chown | chgrp | chflags)
      [[ ! " ${a[*]:-} " =~ \ (-[A-Za-z]*R[A-Za-z]*|--recursive)\  ]] || line_tree=yes
      # -R under xargs, or on its input in an xargs sh -c script, changes every tree that input names,
      # which the hook cannot see: in a lane, refused, as xargs tee is (#609).
      if [[ -n "$lane" ]] && xin_rec "${a[@]:-}"; then lane_deny ls-xargs-recursive "xargs $c -R: it changes the trees read from its input, which the hook cannot see; name literal paths"; fi ;;
    curl | wget | sort | gsort | unzip)
      # An output named by xargs's input, in a lane, is refused as xargs tee is (#768). The same
      # commands with a literal path are not judged.
      local xo=("" "" "")
      case "$c" in
        curl) xo=(oDc AbCdeEFHKmPQrtTuUwxXyYz "--output --output-dir --dump-header --cookie-jar") ;;
        wget) xo=(OPoa eUTtQlARDIXwBi "--output-document --directory-prefix --output-file --append-output") ;;
        sort | gsort) xo=(o ktST "--output") ;;
        unzip) xo=(d xP "") ;;
      esac
      if [[ -n "$lane" ]] && xin_out "${xo[@]}" ${a[@]+"${a[@]}"}; then lane_deny ls-xargs-write "xargs $c: it writes the path read from its input, which the hook cannot see; name literal paths"; fi ;;
    tar | bsdtar | gtar)
      # -C (--directory) from xargs's input extracts or writes where that input names (#609).
      if [[ -n "$lane" ]] && xin_tar "${a[@]:-}"; then lane_deny ls-xargs-tar "xargs $c -C: it writes in the directory read from its input, which the hook cannot see; name literal paths"; fi ;;
    touch)
      for t in "${a[@]:-}"; do [[ "$t" == -* ]] || check_write "$t" "$base" "$c"; done ;;
    cp | mv | install | rsync)
      # The destination is the last operand, or the -t directory (cp, mv, install: `-t DIR`, `-tDIR`,
      # inside a cluster as in `-ft DIR`, --target-directory or any prefix of it, `--target`, #515);
      # options that take a value (-S; install's -m -o -g and BSD's -B -D -f -h -l -M -N -T; GNU's
      # --suffix --mode --owner --group --strip-program --sparse --no-preserve, or a prefix of one)
      # are skipped wherever they stand (#389). install -d (--directory) makes every operand a
      # directory: each is judged, and so is the value of -D, -S or -T, which GNU install reads as a
      # flag (#515). rsync has no -t DIR (it keeps times). cp -s and cp -l make links instead of
      # copies: judged as ln (#389).
      local flags=yes last="" tdir="" srcs=() lk="" notdir=no ends=no w o ch rsrm=no rsdel=no idir=no parents=no amb=()
      for ((j = 0; j < n; j++)); do
        w=${a[j]}
        if [[ $ends == no && "$w" == -?* ]]; then
          if [[ $c == rsync ]]; then
            case "$w" in
              --) ends=yes ;;
              --remove-source-files | --remove-sent-files) rsrm=yes ;;
              --del | --delete | --delete-*) rsdel=yes ;;
            esac
            continue
          fi
          long_opt "$c" "$w"; w=$lo
          # The flags that surely take no value and change no name, for copy_names.
          case "$w" in
            -- | --target-directory | --target-directory=* | --recursive | --force | --verbose | --archive | --no-clobber | -t) ;;
            *) [[ "$w" =~ ^-[RrapfvnicHLPX]+$ ]] || flags=no ;;
          esac
          case "$w" in
            --) ends=yes ;;
            --target-directory=*) tdir=${w#*=} ;;
            --target-directory) tdir=${a[j+1]:-}; ((j += 1)) ;;
            --no-target-directory) notdir=yes ;;
            --parents) parents=yes ;;
            --symbolic-link) [[ $c != cp ]] || lk=sym ;;
            --link) [[ $c != cp || $lk == sym ]] || lk=hard ;;
            --directory) [[ $c != install ]] || idir=yes ;;
            --suffix | --mode | --owner | --group | --strip-program | --sparse | --no-preserve) ((j += 1)) ;;
            --*) : ;;
            *)
              o=${w#-}
              while [[ -n "$o" ]]; do
                ch=${o:0:1} o=${o:1}
                case "$c$ch" in
                  *t) if [[ -n "$o" ]]; then tdir=$o; else tdir=${a[j+1]:-}; ((j += 1)); fi; o="" ;;
                  installS)
                    if [[ -n "$o" ]]; then amb+=("$o"); else amb+=("${a[j+1]:-}"); ((j += 1)); fi; o="" ;;
                  # A value to BSD install, a flag to GNU's: the rest of the cluster is both
                  # (`install -Dt DIR` is -D -t DIR to GNU); a next word starting with - is an
                  # option (`-D -t DIR`), any other the value.
                  install[DT])
                    if [[ -n "$o" ]]; then amb+=("$o")
                    elif [[ "${a[j+1]:-}" != -* ]]; then amb+=("${a[j+1]:-}"); ((j += 1)); fi ;;
                  installl)
                    # BSD: a link instead of a copy (-l s, -l h; r a relative one, a an absolute one, m either kind).
                    [[ -n "$o" ]] || { o=${a[j+1]:-}; ((j += 1)); }
                    case "$o" in *[hm]*) lk=hard ;; *[ar]*) lk=rel ;; *) lk=sym ;; esac
                    o="" ;;
                  *S | install[BfghMmNo]) [[ -n "$o" ]] || ((j += 1)); o="" ;;
                  installd) idir=yes ;;
                  *T) notdir=yes ;;
                  cps) lk=sym ;;
                  cpl) [[ $lk == sym ]] || lk=hard ;;
                esac
              done ;;
          esac
          continue
        fi
        [[ -z "$last" ]] || srcs+=("$last")
        last=$w
      done
      # Under xargs the destination is the input: the last operand it appends, or the replace string
      # (mv is refused below; #768).
      if [[ -n "$lane" && $via_xargs == yes && $c != mv && $idir == no ]]; then
        if [[ -n "$tdir" ]]; then t=$tdir; else t=$last; fi
        if [[ -z "$xrepl" && -z "$tdir" ]] || xin_leads "$t"; then lane_deny ls-xargs-write "xargs $c: it writes to the path read from its input, which the hook cannot see; name a literal destination"; fi
      fi
      if [[ $idir == yes ]]; then
        for t in ${srcs[@]+"${srcs[@]}"} "$last" "$tdir" ${amb[@]+"${amb[@]}"}; do
          [[ -z "$t" || "$t" == -* ]] || check_write "$t" "$base" "install -d"
        done
      elif [[ -n "$lk" && -n "$last" ]]; then
        local lna=()
        case $lk in sym) lna+=(-s) ;; rel) lna+=(-s -r) ;; esac
        [[ $notdir == no ]] || lna+=(-T)
        [[ -z "$tdir" ]] || lna+=("--target-directory=$tdir")
        check_ln "$base" ${lna[@]+"${lna[@]}"} -- ${srcs[@]+"${srcs[@]}"} "$last"
      else
        if [[ -n "$tdir" ]]; then [[ -z "$last" ]] || srcs+=("$last"); last=$tdir; fi
        # mv takes its sources away (#465), and so does rsync --remove-source-files (#467; a remote
        # host:path source is not this machine's): each is judged by take_source.
        if [[ $c == mv ]]; then
          # Under xargs the input becomes sources (appended, or the -I replace string) or the
          # destination, which the hook cannot see: `echo ~/f | xargs -I{} mv {} x` takes ~/f (#490).
          [[ $via_xargs == no ]] || glob_refuse ls-xargs-move "xargs mv" "it moves the paths read from its input, which the hook cannot see; list them and mv literal paths"
          for t in ${srcs[@]+"${srcs[@]}"}; do take_source "$t" "$base" "mv source"; done
        elif [[ $c == rsync && $rsrm == yes ]]; then
          for t in ${srcs[@]+"${srcs[@]}"}; do
            case "$t" in *::* | rsync://* | [!/]*:*) [[ "${t%%:*}" == */* ]] || continue ;; esac
            take_source "$t" "$base" "rsync --remove-source-files source"
          done
        fi
        # rsync --delete (--del, --delete-*) removes what the source lacks from the destination: judged
        # as rm -r DEST/* when DEST is on this machine (#566); under xargs DEST comes from its input.
        if [[ $c == rsync && $rsdel == yes ]]; then
          [[ $via_xargs == no ]] || xargs_refuse "rsync --delete"
          case "$last" in
            "" | *::* | rsync://*) ;;
            [!/]*:*) [[ "${last%%:*}" != */* ]] || check_delete "${last%/}/*" "$base" "rsync --delete" ;;
            *) check_delete "${last%/}/*" "$base" "rsync --delete" ;;
          esac
        fi
        if [[ -n "$last" ]] && ! { [[ $c == cp ]] && local_props "$last" "$base" "${srcs[@]:-}"; }; then
          [[ $flags == yes ]] || notdir=yes
          copy_names "$last" "$base" "$c" "$notdir" "$parents" ${srcs[@]+"${srcs[@]}"}
          for t in "${cpn[@]}"; do check_write "$t" "$base" "$c"; done
        fi
      fi ;;
    sed | gsed | perl)
      local inplace=no script=no
      [[ $c != perl ]] || interp_stdin "$c" ${a[@]+"${a[@]}"}
      for t in "${a[@]:-}"; do case "$t" in -i* | -pi* | -[a-z]*i*) inplace=yes ;; esac; done
      if [[ $inplace == yes ]]; then
        for ((j = 0; j < n; j++)); do
          t=${a[j]}
          case "$t" in
            -e | -f | --expression | --file) script=yes; ((j += 1)) ;;
            # BSD sed -i '' (an empty backup suffix): the empty word is the suffix, not the script.
            -i) [[ -n "${a[j+1]-x}" ]] || ((j += 1)) ;;
            -*) ;;
            *) if [[ $script == no ]]; then script=yes; else check_write "$t" "$base" "$c -i"; fi ;;
          esac
        done
      fi ;;
  esac
  # A command that can bring symlinks into the tree (link_maker, for find_links): not one a find
  # runs, whose links that find's own scan cannot see either way.
  if [[ ${find_lvl:-0} == 0 ]]; then
    case "$c" in
      ln | mv | rsync | tar | bsdtar | gtar | unzip | ditto | cpio | pax) link_maker=$c ;;
      cp) [[ ! " ${a[*]:-} " =~ [[:space:]](-[A-Za-z]*[RraPd]|--recursive|--archive|--no-dereference) ]] || link_maker="cp ${a[*]:0:1}" ;;
      git) [[ ! " ${a[*]:-} " =~ [[:space:]](checkout|switch|reset|restore|pull|merge|rebase|stash|apply|am|cherry-pick|revert|clone|worktree|submodule)[[:space:]] ]] || link_maker=git ;;
    esac
  fi
  if [[ "$c" =~ ^(rm|unlink|kill|avdmanager|git|xcrun|simctl|adb|find)$ && $destructive == yes ]]; then
    if [[ "$term" == "&" ]]; then ask ls-backgrounded "backgrounded destructive command ($c ...): run it in the foreground and read its output"
    elif [[ $silenced == yes && $kill_literal == yes ]]; then :
    elif [[ $silenced == yes && $kill_quiet == yes ]]; then quiet_kills+=("$base"$'\036'"$cmd_subs")
    elif [[ $silenced == yes && $stop_named == yes ]]; then :
    elif [[ $silenced == yes && $rm_quiet == yes ]]; then :
    elif [[ $silenced == yes ]]; then ask ls-silenced "silenced destructive command ($c ... >/dev/null): $quiet_fix"
    elif [[ $kill_literal == no && $stop_named == no ]]; then
      # dest: noted for a group or shell around it that is silenced (#768).
      if [[ $c == rm ]]; then dest+=("$(IFS=$US; printf '%s' "rm$US${files[*]:-}")"); else dest+=("$c"); fi
      [[ ${line_sil:-no} == no ]] || group_silenced $((${#dest[@]} - 1))
    fi
  fi
  # sh -c, eval and the like, silenced: what they ran is.
  [[ $silenced == no ]] || group_silenced "$ds0"
  destructive=no
}

# Test hook: stall the checks this many seconds (since the hook started) to exercise the deadline.
if [[ "${WAAAGH_LANE_SAFETY_TEST_STALL:-}" =~ ^[0-9]{1,2}$ ]]; then
  while ((SECONDS < WAAAGH_LANE_SAFETY_TEST_STALL)); do :; done
fi
# The tokenizer marks quoted characters with the bytes \021-\031 (and a zsh range with \032), a
# quoted newline with \035, and uses \001, \002, \036 and \037 as internal separators, so a command
# that already holds one could forge a mark or a word break (an unquoted `#` read as a comment hides
# the rest of the line; a raw \035 splits `out/\035"$0"` into two words, #580 review 5). No real
# command needs them: refuse it.
mark_re=$'[\001\002\021-\032\035-\037]'
if [[ "$tool" == Bash && "$cmd" =~ $mark_re ]]; then
  deny ls-control-chars "the command holds control characters (\\001, \\002, \\021-\\032, \\035-\\037) the check cannot judge; remove them"
elif [[ "$tool" == Bash ]]; then
  # CDPATH set in the environment, or set anywhere in the command (CDPATH=, export, zsh cdpath=( )).
  [[ -z "${CDPATH:-}" ]] || cdpath=yes
  case "$cmd" in *[Cc][Dd][Pp][Aa][Tt][Hh]*) cdpath=yes ;; esac
  # line_bg: a `&` that backgrounds something anywhere on the line (#569); a quoted one counts too.
  t=${cmd//&&/} t=${t//>&/} t=${t//&>/} t=${t//<&/} t=${t//|&/}
  if [[ "$t" == *'&'* ]]; then line_bg=yes; fi
  analyze "$cmd" "$cwd"
  # WAAAGH_LANE_SAFETY_DUMP=tokens: print what the hook judged instead of a decision (#641).
  # shellcheck source=lane-safety-dump.sh
  if [[ "${WAAAGH_LANE_SAFETY_DUMP:-}" == tokens ]]; then . "$(dirname "${BASH_SOURCE[0]}")/lane-safety-dump.sh"; dump_tokens "$cmd"; exit 0; fi
  if ((${#unseen_ev[@]})) && [[ $line_dw$line_tree == *yes* ]]; then
    glob_refuse ls-unseen-setup "${unseen_ev[0]}" "it runs code the hook cannot see, and the line also writes or deletes, whose paths that code can change (cd, variables, functions); keep the setup apart from writes and deletions"
  fi
elif t=$(expand "$cmd" "$cwd") && f=$(forbidden "$t"); then
  deny ls-forbidden "$tool $cmd: $(forbid_why "$t" "$f")"
fi

decision="" reason=""
# A subagent (payload agent_id) has no one to answer an ask and would park until the owner looks:
# it gets a deny with the same reasons instead (#568); WAAAGH_SUBAGENT_ASK=ask keeps the ask.
if [[ -n "$denies" ]]; then decision=deny reason="lane safety (lane-safety.md): $denies"
elif [[ -n "$asks" && -n "$agent" && "${WAAAGH_SUBAGENT_ASK:-deny}" != ask ]]; then decision=deny reason="lane safety (lane-safety.md; a subagent has no one to ask, so this is denied): $asks"
elif [[ -n "$asks" ]]; then
  decision=ask reason="lane safety (lane-safety.md): $asks"
  # Text the hook cannot read is refused once per session, for a rewrite, before the owner is asked
  # (#704): a deny stops more than an ask. WAAAGH_LANE_SAFETY_REWRITE=ask asks at once.
  ((${#own_ids[@]})) || own_ids=("${ask_ids[@]}")
  if [[ "${WAAAGH_LANE_SAFETY_REWRITE:-deny}" != ask ]] && rewritable "$(rule_ids "${own_ids[@]}")" && rewrite_first; then
    decision=deny reason="lane safety (lane-safety.md; write the command so the hook can read it: literal absolute paths, the program named, one step per call; the same command again asks the owner): ${asks// (this worktree is no registered lane: approve only if you are the owner)/}${value_hint:+; $value_hint}"
  fi
fi
if [[ -n "$denies" ]]; then ids=$(rule_ids "${deny_ids[@]}")
elif [[ -n "$asks" ]]; then ids=$(rule_ids "${ask_ids[@]}")
else ids=""; fi
# The log's lane column: an ask or deny looks the lane up; an allow in a linked worktree that had no
# reason to look it up logs - (#707).
if [[ -n "$decision" ]]; then is_known || true; fi
case "$known_lane" in yes) where=$lane ;; no) where=outside ;; *) where=- ;; esac
log_decision "${decision:-allow}" "$ids" "$where"
[[ -n "$decision" ]] || exit 0
unmark "$reason"
jq -cn --arg d "$decision" --arg r "$um" \
  '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: $d, permissionDecisionReason: $r}}'
}

# --- deadline (#387 review, #388) ---------------------------------------------------------------
# Claude Code gives the hook 600 seconds (hooks.json, #702) and blocks a call whose hook times out,
# but an older Claude Code without onFailure lets it through. So the checks run in a worker process
# (lane_main, its output to a file) while a watchdog, which spawns nothing, waits deadline seconds (default 120) and then signals this process,
# its recorded parent ($$, never a pattern). On that signal this process kills the worker (the
# process group of its recorded PID) and prints the fail-closed decision: deny when the call is a subagent's or the
# session a known lane (lane_main marks it in the temp dir; a lane it had not looked up is looked up
# here, with 1 second to answer, and no answer is a deny), ask otherwise. Exactly one decision is
# printed, and only by this process: the normal path ignores the signal before it prints the
# worker's decision. Without a temp dir or a FIFO there is no watchdog, and the checks run inline.
# WAAAGH_LANE_SAFETY_DEADLINE (1-530) changes it; anything else is 120. It is long because a check
# that needs 0.1 s of processor time can wait 25 s for it on a busy Mac (#702).
deadline=${WAAAGH_LANE_SAFETY_DEADLINE:-120}
[[ "$deadline" =~ ^[1-9][0-9]{0,2}$ ]] && ((deadline <= 530)) || deadline=120
wd=""
# An unwritable TMPDIR falls back to /tmp, so the deadline still holds.
if ! { wd=$(mktemp -d "${TMPDIR:-/tmp}/lane-safety.XXXXXX" 2>/dev/null) || wd=$(mktemp -d /tmp/lane-safety.XXXXXX 2>/dev/null); } ||
  ! mkfifo "$wd/f" 2>/dev/null; then
  [[ -z "$wd" || ! -d "$wd" ]] || rm -rf "$wd"
  wd=""
  lane_main
  exit 0
fi
main=$$
# A caller may have closed stderr, and then the copy of it below would fail.
{ : 8>&2; } || exec 2>/dev/null
# This process alone holds the FIFO open for writing (fd 7), so the watchdog reads an end of file once
# it is gone, however it ended.
exec 7<>"$wd/f"
# The worker and the watchdog have a process group each, so one that kills this process and its group
# leaves the watchdog to end the worker.
# The fork's own stderr is dropped: with a process group bash may print a harmless "child setpgid" line.
set -m
{ lane_main >"$wd/out" 2>&8 7>&- 8>&- </dev/null & } 8>&2 2>/dev/null
worker=$!
{ (
  exec 6<"$wd/f" 7>&-
  late=0 SECONDS=0
  read -r -t "$deadline" _ <&6 || late=$?
  # bash 3.2 gives a timeout the status of an end of file.
  if ((late > 128 || SECONDS >= deadline)); then
    kill -TERM "$main" || true
    # Until the hook ends this process or is gone itself (KILL, a Mac that slept past the limit).
    read -r _ <&6 || true
  fi
  kill -KILL -- "-$worker" || true
  rm -rf "$wd"
) </dev/null >/dev/null 2>&1 & } 2>/dev/null
wdog=$!
set +m
disown "$wdog" 2>/dev/null || true
# `|| true`: the watchdog may already be gone, and a failing kill under set -e would turn the
# deadline's exit 0 into exit 1.
# Disowned first, so its end prints no job line on the hook's stderr.
stop_worker() {
  [[ -n "$worker" ]] || return 0
  disown "$worker" 2>/dev/null || true
  kill -KILL -- "-$worker" 2>/dev/null || kill -KILL "$worker" 2>/dev/null || true
  # Once only: its number may soon be another process's.
  worker=""
}
# KILL: a caller may have it ignore TERM, and then it would signal the worker's old number.
stop_wdog() { [[ -z "$wdog" ]] || kill -KILL "$wdog" 2>/dev/null || true; wdog=""; }
trap 'stop_wdog; stop_worker; rm -rf "$wd"' EXIT
timed_out() {
  trap '' TERM
  stop_wdog
  stop_worker
  local d=ask w="" r=() h=${HOME:-/nonexistent} got="" lk
  # The worker's lookup if it finished ($wd/looked, then $wd/lane), else this process's own (#707):
  # the worker may never have needed it. Without $wd/root the worker had not found its lane yet.
  # The wrapper (lane-safety-hook.sh) gives this handler 2 seconds before it kills it and asks, so
  # the lookup runs in the background with 1 second to answer; no answer (a slow lookup, a loaded
  # host, a partial $wd/root) is a deny, as in a known lane. Only an answered "no" asks.
  if [[ -e "$wd/looked" ]]; then
    [[ ! -e "$wd/lane" ]] || d=deny
  elif [[ -z "$agent" && -z "${WAAAGH_LANE_ROOT:-}" && -e "$wd/root" ]]; then
    while IFS= read -r w; do r+=("$w"); done <"$wd/root" 2>/dev/null || true
    d=deny w=${r[0]:-}
    if ((${#r[@]} == 2)) && mkfifo "$wd/k" 2>/dev/null; then
      set -m
      { (
        if lane_lookup "${r[0]}" "${r[1]}" "${ORCHESTRATE_STATE_DIR:-$h/.claude/orchestrate}" "$h"; then echo yes; else echo no; fi
      ) >"$wd/k" </dev/null 7>&- & } 2>/dev/null
      # The redirect is on the whole subshell: a child the KILL below misses holds the fifo, never the
      # hook's stdout.
      lk=$!
      set +m
      # Disowned, so its kill below prints no "Killed" job line on the hook's stderr.
      disown "$lk" 2>/dev/null || true
      # Read-write, so the open never waits for the writer; only the timeout or its line ends it.
      read -r -t 1 got <>"$wd/k" || true
      # KILL: this handler ignores TERM, and so does the lookup it started.
      kill -KILL -- "-$lk" 2>/dev/null || kill -KILL "$lk" 2>/dev/null || true
      if [[ "$got" == no ]]; then d=ask w=""; fi
    fi
  fi
  if [[ -n "$agent" || -n "${WAAAGH_LANE_ROOT:-}" ]]; then d=deny; fi
  [[ -n "$w" ]] || IFS= read -r w 2>/dev/null <"$wd/lane" || true
  [[ -n "$w" ]] || w=${WAAAGH_LANE_ROOT:-outside}
  log_decision "$d" ls-deadline "$w"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"%s","permissionDecisionReason":"%s"}}\n' \
    "$d" "lane safety: the check took too long; split the command or name the paths [ls-deadline]"
  exit 0
}
trap timed_out TERM
rc=0
wait "$worker" || rc=$?
trap '' TERM
worker=""
out=""
IFS= read -r -d '' out <"$wd/out" || true
[[ -z "$out" ]] || printf '%s' "$out"
exit "$rc"
