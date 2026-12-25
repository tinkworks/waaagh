#!/usr/bin/env bash
# Measure permission requests (#701): which commands make Claude Code ask the owner, ranked, with
# allow rules suggested for the ones that only read. It only logs and never decides a request.
#
# Usage: permission-log.sh hook               (the PermissionRequest hook, hooks/hooks.json; stdin JSON)
#        permission-log.sh report [--top N]   (shapes ranked by count, read-only ones marked `ro`)
#        permission-log.sh suggest            (allow rules for the read-only shapes, as advice)
#
# hook: off unless WAAAGH_PERMISSION_LOG=on. Then it appends one line per request to
#   <state root>/permission-log/requests.tsv (<state root>: $ORCHESTRATE_STATE_DIR, else
#   ~/.claude/orchestrate; never the repository, nothing leaves the machine):
#     <ISO time, UTC> TAB <tool> TAB <shape>
#   For Bash the shape is each part's program, plus a subcommand for programs that take one (git,
#   gh, xcrun simctl, waaagh build and fly machine with two levels, cargo, npm, jj, docker, kubectl, ...), parts joined by " ; ". Only what is
#   provably a name is logged: a program only if it is on this script's fixed list (`known`), a
#   subcommand only if it is on that program's fixed list (`subs_of`), anything else `?`. So no
#   argument, path, value, comment or secret can reach the log, however the command is split. The
#   program is the basename of the first word after leading shell keywords, redirections and NAME=value
#   assignments; options before a subcommand are skipped with their values (git -C DIR, -c K=V,
#   --git-dir DIR, ...; gh -R REPO). Parts are split by a small quote-aware scan of the first 4096
#   characters (at most 16 parts) at unquoted ; & | ( ) and newlines; a word-initial # starts a
#   comment to the end of the line; $(...), `...`, $'...', ${...}, <(...) and >(...) are opaque
#   (never split; a part that starts with one logs `?`); with a heredoc (<<) only the first line is
#   read. Not lane-safety.sh's tokenizer (that is a whole hook, not a library). Other tools log
#   their tool name only. Without jq it logs nothing. It always exits 0 and prints nothing, so
#   Claude Code asks the owner as before. The log rotates to requests.tsv.1 past 1 MB, under a
#   flock so two hooks cannot rotate twice, however long one of them is paused (needs perl).
# report: requests counted, then count TAB auto|ro|- TAB tool TAB shape, most frequent first; a
#   compound Bash request counts once per part. `auto` marks shapes Claude Code allows by itself
#   (read in 2.1.329): what asked was another part, a redirection, or a hook, whose ask no allow rule
#   can stop (lane-safety.sh's decision log names those), so a rule for the shape changes nothing.
#   `ro` marks the other read-only shapes: Bash ones on this script's list, and MCP tools whose name
#   has a word like get, list, read or search.
# suggest: count TAB rule for the `ro` shapes seen, most frequent first: Bash(<shape>:*), or the MCP
#   tool's name. Advice only: it writes no settings; add what you want to permissions.allow yourself.
#   Never an interpreter, shell, task runner, env, xargs, sudo or gh api, whatever the list says.
#   Built-in tools are left out: a Read rule would read any path. Programs that read but have a flag
#   that runs a command or writes a file (rg --pre, jj --config, kubectl --kubeconfig, cargo tree
#   --config, tree -o, file -C, actionlint -shellcheck, typos -w, sysctl name=value, memory_pressure -l,
#   xcrun simctl list --json-output=FILE), that run what the checkout names (cargo fmt: an alias or a
#   toolchain path), or that can print secrets (fly logs, fly machine status --display-config) are not
#   on the read-only list.
# Env: WAAAGH_PERMISSION_LOG=on (the hook's opt-in), ORCHESTRATE_STATE_DIR, ORCHESTRATE_NOW (clock, tests).
# Exit: 0; the hook always 0; 2 a usage error.
# shellcheck disable=SC2034 # the subs_*, ghsubs_* and grp_* lists are read by name (${!v}) in subs_of, gh_group and group
set -uo pipefail

usage() { echo "Usage: permission-log.sh hook|report [--top N]|suggest" >&2; exit 2; }

dir=${ORCHESTRATE_STATE_DIR:-${HOME:-/nonexistent}/.claude/orchestrate}/permission-log
log=$dir/requests.tsv
max_bytes=1048576

# Shapes Claude Code allows by itself, with the flags it knows only read.
auto_shapes=" ls pwd cat head tail wc grep which stat du df diff cmp date whoami uname basename dirname realpath readlink "
auto_shapes+=" git_status git_log git_diff git_show git_rev-parse git_ls-files git_blame git_describe git_merge-base git_cat-file git_shortlog "
auto_shapes+=" gh_pr_view gh_pr_list gh_pr_diff gh_pr_checks gh_pr_status gh_issue_view gh_issue_list gh_issue_status gh_run_view gh_run_list "
auto_shapes+=" gh_repo_view gh_release_view gh_release_list gh_search_issues gh_search_prs gh_search_repos gh_search_code gh_search_commits "
auto_shapes+=" gh_label_list gh_workflow_list gh_workflow_view gh_auth_status docker_ps docker_images docker_logs docker_inspect "

# Read-only shapes it asks about: a whole program, or "program subcommand".
ro_shapes=" gh_run_watch gh_repo_list gh_variable_list npm_ls npm_view brew_list brew_info "
ro_shapes+=" adb_devices waaagh_build_queue waaagh_build_status vm_stat "

# Words in an MCP tool's name (its last part, split at _ and -) that say it reads; a word that says it changes
# something wins over them.
mcp_read=" get list read search find view status describe follow show "
mcp_write=" set create delete update add remove write send post launch run start stop cancel merge resume execute mark install edit "
mcp_write+=" replace exec eval archive close reset approve clear move rename save upload publish apply put post open click type clipboard "

# Never suggested, whatever ro_shapes says: each would allow running anything.
never=" bash sh zsh dash fish ksh csh tcsh python python3 node deno ruby perl php lua osascript awk "
never+=" env xargs sudo doas exec eval command nohup time nice timeout watch make just rake task npx bunx gradle gradlew mvn "
never+=" gh_api "

# Programs logged by name: every other program logs as `?`. A fixed list, never the host's PATH.
known=" ls pwd cat head tail wc grep rg which file stat du df diff cmp tree date whoami uname basename dirname realpath readlink "
known+=" git gh cargo npm pnpm yarn bun jj docker kubectl brew go rustup pip pip3 uv gem bundle gcloud aws terraform swift "
known+=" bash sh zsh dash fish ksh csh tcsh python python3 node deno ruby perl php lua osascript awk "
known+=" env xargs sudo doas exec eval command nohup time nice timeout watch make just rake task npx bunx gradle gradlew mvn "
known+=" echo printf cd pushd popd mkdir rmdir rm mv cp ln touch chmod chown find fd sed sort uniq cut tr tee test true false "
known+=" export unset set source read sleep wait kill pkill pgrep ps top lsof curl wget jq yq ssh scp rsync tar gzip gunzip zip unzip xz "
known+=" open pbcopy pbpaste shellcheck shfmt bats sqlite3 psql rustc gcc clang cc xcrun xcodebuild java javac kotlinc adb "
known+=" base64 shasum sha256sum md5 md5sum od xxd hexdump less man mktemp type hash trap exit return for case select "
known+=" fly flyctl waaagh "
known+=" sysctl vm_stat memory_pressure launchctl bazel bazelisk actionlint typos "

# Shell keywords skipped before a part's program; a part of keywords only has no shape.
keywords=" if then else elif fi do done while until esac ! { } "

subs_git=" add am annotate apply archive bisect blame branch bundle cat-file check-ignore checkout cherry cherry-pick clean "
subs_git+=" clone commit config count-objects describe diff difftool fetch for-each-ref format-patch fsck gc grep hash-object help "
subs_git+=" init lfs log ls-files ls-remote ls-tree maintenance merge merge-base mv name-rev notes pull push range-diff rebase reflog "
subs_git+=" remote repack replace reset restore rev-list rev-parse revert rm shortlog show show-ref sparse-checkout stash status "
subs_git+=" submodule switch symbolic-ref tag update-ref var verify-commit version whatchanged worktree "
subs_gh=" alias api attestation auth browse cache codespace completion config extension gist gpg-key issue label org pr "
subs_gh+=" project release repo ruleset run search secret ssh-key status variable workflow "
subs_cargo=" add audit b bench build c check clean clippy d deny doc fetch fix fmt generate-lockfile help init insta install "
subs_cargo+=" lint llvm-cov locate-project login logout machete metadata new nextest owner package pkgid publish r remove report run "
subs_cargo+=" rustc rustdoc search t test tree udeps uninstall update vendor verify-project version watch yank "
subs_npm=" access add adduser audit bugs cache ci completion config dedupe deprecate diff dist-tag docs doctor edit exec "
subs_npm+=" explain explore find-dupes fund help hook i init install install-ci-test install-test link login logout ls org outdated "
subs_npm+=" owner pack ping pkg prefix profile prune publish query rebuild repo restart rm root run run-script sbom search shrinkwrap "
subs_npm+=" star stars start stop t team test token un uninstall unpublish unstar up update version view whoami x "
subs_pnpm=" add audit build create dlx exec i info init install link list ls outdated pack publish remove run "
subs_pnpm+=" start test update upgrade why x "
subs_yarn=$subs_pnpm
subs_bun=$subs_pnpm
subs_jj=" abandon absorb backout bookmark commit config describe diff diffedit duplicate edit evolog file fix git help "
subs_jj+=" interdiff log new next obslog op operation parallelize prev rebase resolve restore revert root show sign "
subs_jj+=" simplify-parents sparse split squash st status tag undo unsign util version workspace "
subs_docker=" attach build builder buildx commit compose config container context cp create diff events exec export history "
subs_docker+=" image images import info init inspect kill load login logout logs manifest network node pause plugin port ps pull push "
subs_docker+=" rename restart rm rmi run save scout search secret service stack start stats stop swarm system tag top trust unpause "
subs_docker+=" update version volume wait "
subs_kubectl=" annotate api-resources api-versions apply attach auth autoscale certificate cluster-info completion config "
subs_kubectl+=" cordon cp create debug delete describe diff drain edit events exec explain expose get kustomize label logs patch plugin "
subs_kubectl+=" port-forward proxy replace rollout run scale set taint top uncordon version wait "
subs_brew=" audit autoremove bundle cleanup commands config deps desc doctor fetch home info install leaves link list ls "
subs_brew+=" livecheck outdated pin reinstall search services shellenv tap uninstall unlink unpin untap update upgrade uses "
subs_go=" build clean doc env fix fmt generate get install list mod run test tool version vet work "
subs_rustup=" component default doc install override run self show target toolchain uninstall update which "
subs_pip=" check config download freeze hash index inspect install list show uninstall wheel "
subs_pip3=$subs_pip
subs_uv=" add build cache export init lock pip publish python remove run sync tool tree venv version "
subs_gem=" build cleanup contents dependency env fetch help info install list outdated owner pristine push query search "
subs_gem+=" sources specification uninstall unpack update which yank "
subs_bundle=" add binstubs check clean config console doctor exec info init install list lock open outdated platform plugin "
subs_bundle+=" pristine remove show update "
subs_gcloud=" alpha app auth beta builds components compute config container functions iam info init logging projects run "
subs_gcloud+=" secrets services sql storage version "
subs_aws=" cloudformation cloudwatch configure dynamodb ec2 ecr ecs eks iam kms lambda logs rds route53 s3 s3api "
subs_aws+=" secretsmanager sns sqs ssm sts "
subs_terraform=" apply console destroy fmt force-unlock get graph import init login logout output plan providers refresh "
subs_terraform+=" show state taint test untaint validate version workspace "
subs_swift=" build format package run test "
subs_adb=" connect devices disconnect emu exec-out forward install kill-server logcat pull push reboot reverse root shell "
subs_adb+=" start-server uninstall version wait-for-device "
subs_xcrun=" altool devicectl lipo notarytool otool simctl stapler swift xcodebuild xctrace "
subs_waaagh=" build "
subs_fly=" apps auth certs config deploy ips logs machine machines proxy releases scale secrets ssh status volumes "
subs_flyctl=$subs_fly
subs_bazel=" aquery build clean cquery fetch help info mod query run shutdown sync test version "
subs_bazelisk=$subs_bazel
subs_launchctl=" bootout bootstrap disable enable kickstart kill list load print unload "

# subs_of PROG: set SUBS to PROG's subcommands; 1 if it takes none we log. The lists are top-level
# one-line assignments (no multi-line case arm, which bashcov on Linux misattributes), found by name.
subs_of() {
  [[ "$1" =~ ^[a-z0-9]+$ ]] || return 1
  local v=subs_$1
  SUBS=${!v-}
  [[ -n "$SUBS" ]]
}

ghsubs_pr=" checkout checks close comment create diff edit list lock merge ready reopen review status unlock update-branch view "
ghsubs_issue=" close comment create delete develop edit list lock pin reopen status transfer unlock unpin view "
ghsubs_run=" cancel delete download list rerun view watch "
ghsubs_workflow=" disable enable list run view "
ghsubs_repo=" archive autolink clone create delete deploy-key edit fork gitignore license list rename set-default sync "
ghsubs_repo+=" unarchive view "
ghsubs_release=" create delete delete-asset download edit list upload verify verify-asset view "
ghsubs_search=" code commits issues prs repos "
ghsubs_auth=" login logout refresh setup-git status switch token "
ghsubs_gist=" clone create delete edit list rename view "
ghsubs_label=" clone create delete edit list "
ghsubs_cache=" delete list "
ghsubs_secret=" delete list set "
ghsubs_variable=" delete get list set "
ghsubs_project=" close copy create delete edit field-create field-delete field-list item-add item-archive item-create "
ghsubs_project+=" item-delete item-edit item-list link list mark-template unlink view "
ghsubs_ruleset=" check list view "
ghsubs_extension=" browse create exec install list remove search upgrade "
ghsubs_config=" clear-cache get list set "
ghsubs_alias=" delete import list set "
ghsubs_codespace=" code cp create delete edit jupyter list logs ports rebuild ssh stop view "
ghsubs_attestation=" download trusted-root verify "
ghsubs_org=" list "
ghsubs_sshgpgkey=" add delete list "

# gh_group GROUP: set SUBS to gh GROUP's commands; 1 for a gh command with no second level.
gh_group() {
  local g=$1
  [[ "$g" == ssh-key || "$g" == gpg-key ]] && g=sshgpgkey
  [[ "$g" =~ ^[a-z0-9]+$ ]] || return 1
  local v=ghsubs_$g
  SUBS=${!v-}
  [[ -n "$SUBS" ]]
}

# The second level of the programs besides gh that have one: grp_PROG_SUBCOMMAND.
grp_xcrun_simctl=" addmedia boot bootstatus clone create delete diagnose erase get_app_container getenv help install io keychain "
grp_xcrun_simctl+=" launch list listapps location logverbose openurl pbcopy pbpaste privacy push rename runtime shutdown spawn "
grp_xcrun_simctl+=" status_bar terminate ui uninstall "
grp_fly_machine=" clone cordon create destroy exec kill list restart run start status stop suspend uncordon update "
grp_flyctl_machine=$grp_fly_machine
grp_waaagh_build=" cancel history queue run serve shutdown status uninstall "

# group PROG SUB: set SUBS to the commands under PROG SUB; 1 where there is no second level.
group() {
  if [[ "$1" == gh ]]; then gh_group "$2"; return; fi
  [[ "$2" =~ ^[a-z0-9]+$ ]] || return 1
  local v=grp_$1_$2
  SUBS=${!v-}
  [[ -n "$SUBS" ]]
}

# skip_opts PROG: advance the caller's i past options in the caller's w, with the values of the
# options of PROG that take one as a separate word (git --git-dir DIR status).
skip_opts() {
  local v=" "
  case "$1" in
    git) v=" -C -c --git-dir --work-tree --namespace --super-prefix " ;;
    gh) v=" -R --repo " ;;
    cargo) v=" -C -Z --config --color " ;;
    docker) v=" -H --host -c --context --config -l --log-level " ;;
    kubectl) v=" -n --namespace --context --kubeconfig -s --server --cluster --user " ;;
    jj) v=" -R --repository --at-op --at-operation --config --config-toml --config-file --color " ;;
    npm) v=" -C --prefix -w --workspace " ;;
    pnpm) v=" -C --dir -F --filter " ;;
    yarn) v=" --cwd " ;;
    uv) v=" --directory --project " ;;
    aws) v=" --profile --region --output --endpoint-url " ;;
    gcloud) v=" --project --account --configuration " ;;
    adb) v=" -s -t -H -P -L " ;;
    xcrun) v=" --sdk --toolchain --set " ;;
    fly | flyctl) v=" -a --app -c --config -t --access-token " ;;
    bazel | bazelisk) v=" --output_user_root --output_base --bazelrc " ;;
  esac
  while ((i < ${#w[@]})); do
    case "${w[i]}" in
      +*) [[ "$1" == cargo || "$1" == rustup ]] || return 0; i=$((i + 1)) ;;
      -*) if [[ "$v" == *" ${w[i]} "* ]]; then i=$((i + 2)); else i=$((i + 1)); fi ;;
      *) return 0 ;;
    esac
  done
}

# word_ok W: W is a token we may compare against the lists.
word_ok() { [[ ${#1} -le 64 && "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

# part_shape TEXT: the shape of one simple command; nothing for a part of keywords and redirections only.
part_shape() {
  local -a w
  local i=0 prog sub sub2 SUBS=""
  read -r -a w <<<"$1" || true
  # Leading shell keywords and redirections (2>&1, >file) are not the program.
  while ((i < ${#w[@]})) && [[ "$keywords" == *" ${w[i]} "* || "${w[i]}" =~ ^[0-9]*[\<\>] ]]; do i=$((i + 1)); done
  ((i < ${#w[@]})) || return 0
  while ((i < ${#w[@]})) && [[ "${w[i]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
    # An assignment whose value is quoted or expanded may span words: give up rather than guess.
    [[ "${w[i]}" != *[\"\'\\\$\`]* ]] || { printf '?'; return; }
    i=$((i + 1))
  done
  ((i < ${#w[@]})) || { printf '?'; return; }
  prog=${w[i]##*/}
  word_ok "$prog" && [[ "$known" == *" $prog "* ]] || { printf '?'; return; }
  i=$((i + 1))
  subs_of "$prog" || { printf '%s' "$prog"; return; }
  skip_opts "$prog"
  sub=${w[i]:-}
  [[ -n "$sub" ]] || { printf '%s' "$prog"; return; }
  word_ok "$sub" && [[ "$SUBS" == *" $sub "* ]] || { printf '%s ?' "$prog"; return; }
  if group "$prog" "$sub"; then
    i=$((i + 1))
    skip_opts "$prog"
    sub2=${w[i]:-}
    if [[ -z "$sub2" ]]; then
      printf '%s %s' "$prog" "$sub"
    elif word_ok "$sub2" && [[ "$SUBS" == *" $sub2 "* ]]; then
      printf '%s %s %s' "$prog" "$sub" "$sub2"
    else
      printf '%s %s ?' "$prog" "$sub"
    fi
  else
    printf '%s %s' "$prog" "$sub"
  fi
}

# bash_shape CMD: the parts' shapes joined by " ; ".
bash_shape() {
  local s=${1:0:4096} out="" part="" c d qc="" qe=0 stk="" n=0 i shape rest
  # end_part: end the current part (an empty one, or one of keywords only, is skipped).
  end_part() {
    if [[ -n "${part//[[:space:]]/}" ]] && ((n < 16)); then
      shape=$(part_shape "$part")
      [[ -z "$shape" ]] || { n=$((n + 1)); out+="${out:+ ; }$shape"; }
    fi
    part=""
  }
  [[ "$s" != *"<<"* ]] || s=${s%%$'\n'*}
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1} d=${s:i+1:1}
    if [[ -n "$qc" ]]; then
      # In a quote: ' " ` or $'...' (qc is the closing character; qe: a backslash escapes).
      part+=$c
      if [[ "$c" == \\ ]] && ((qe)); then
        part+=$d; i=$((i + 1))
      elif [[ "$c" == "$qc" ]]; then
        qc=""
      fi
      continue
    fi
    case "$c" in
      \\) part+=$c$d; i=$((i + 1)); continue ;;
      \') qc=\' qe=0; part+=$c; continue ;;
      \" | \`) qc=$c qe=1; part+=$c; continue ;;
      \$)
        case "$d" in
          \') qc=\' qe=1; part+=$c$d; i=$((i + 1)); continue ;;
          \() stk+=")"; part+=$c$d; i=$((i + 1)); continue ;;
          \{) stk+="}"; part+=$c$d; i=$((i + 1)); continue ;;
        esac ;;
      \< | \>) [[ "$d" != \( ]] || { stk+=")"; part+=$c$d; i=$((i + 1)); continue; } ;;
    esac
    if [[ -n "$stk" ]]; then
      # Inside $( ), ${ }, <( ) or >( ): opaque, never a part boundary.
      if [[ "$c" == \( ]]; then
        stk+=")"
      elif [[ "$c" == "${stk:${#stk}-1}" ]]; then
        stk=${stk%?}
      fi
      part+=$c
      continue
    fi
    case "$c" in
      \#)
        if [[ -z "$part" || "${part:${#part}-1}" == [[:space:]] ]]; then
          # A comment, to the end of the line; the newline still ends the part.
          rest=${s:i}
          rest=${rest%%$'\n'*}
          i=$((i + ${#rest} - 1))
        else
          part+=$c
        fi ;;
      \&) if [[ i -gt 0 && "${s:i-1:1}" == [\<\>] || "$d" == \> ]]; then part+=$c; else end_part; fi ;;
      \; | \| | $'\n' | \( | \)) end_part ;;
      *) part+=$c ;;
    esac
  done
  end_part
  printf '%s' "${out:-?}"
}

# past_max: true when the log is there and larger than max_bytes. Another hook may move it at any
# moment, so a log that is gone counts as empty.
past_max() {
  local n
  n=$(wc -c 2>/dev/null <"$log") || n=0
  ((${n:-0} > max_bytes))
}

# rotate: move a log past max_bytes to requests.tsv.1. The size check and the move run under one flock
# on rotate.flock, held by the process that does both (perl: macOS has no flock(1)). The kernel frees
# it when that process ends, however it ends, and never while it is only paused (the Mac asleep), so
# no lock is ever judged stale and a second rotation can't move a fresh log over the archived one. A
# hook that finds the lock taken appends and leaves rotating to the holder. Without perl the log grows.
rotate() {
  past_max 2>/dev/null || return 0
  # shellcheck disable=SC2016 # perl's variables, not the shell's
  perl -e '
    use Fcntl ":flock";
    my ($lock, $log, $max) = @ARGV;
    open(my $held, ">>", $lock) or exit 0;
    flock($held, LOCK_EX | LOCK_NB) or exit 0;
    rename($log, "$log.1") if (-s $log // 0) > $max;
  ' "$dir/rotate.flock" "$log" "$max_bytes" >/dev/null 2>&1
  return 0
}

hook() {
  [[ "${WAAAGH_PERMISSION_LOG:-off}" == on ]] || return 0
  umask 077
  command -v jq >/dev/null 2>&1 || return 0
  local tool="" cmd="" shape ts=""
  {
    IFS= read -r -d '' tool
    IFS= read -r -d '' cmd
  } < <(jq -j '(.tool_name // "" | tostring), "\u0000", (.tool_input.command // "" | tostring | .[0:4096]), "\u0000"' 2>/dev/null)
  [[ -n "$tool" ]] || return 0
  if [[ "$tool" == Bash ]]; then
    shape=$(bash_shape "$cmd")
  elif word_ok "$tool"; then
    shape=$tool
  else
    tool="?" shape="?"
  fi
  # bash 3.2 has no printf %(...)T: date for the real clock, jq for the test clock.
  if [[ "${ORCHESTRATE_NOW:-}" =~ ^[0-9]{1,15}$ ]]; then
    ts=$(jq -rn --argjson t "$ORCHESTRATE_NOW" '$t | strftime("%Y-%m-%dT%H:%M:%SZ")' 2>/dev/null)
  else
    ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  fi
  mkdir -p "$dir" 2>/dev/null || return 0
  rotate
  printf '%s\t%s\t%s\n' "${ts:-?}" "$tool" "$shape" >>"$log" 2>/dev/null
  return 0
}

# ranked: count TAB tool TAB shape, one row per part, most frequent first (ties by shape).
ranked() {
  local f files=()
  for f in "$log.1" "$log"; do [[ -f "$f" ]] && files+=("$f"); done
  ((${#files[@]})) || return 0
  awk -F '\t' 'NF >= 3 { n = split($3, p, / ; /); for (i = 1; i <= n; i++) c[$2 "\t" p[i]]++ }
    END { for (k in c) print c[k] "\t" k }' "${files[@]}" | LC_ALL=C sort -t $'\t' -k1,1nr -k3,3 -k2,2
}

# is_ro TOOL SHAPE / is_auto TOOL SHAPE / is_never SHAPE
key() { local k=${1// /_}; printf '%s' "$k"; }
is_ro() {
  local w read=no
  if [[ "$1" == Bash ]]; then [[ "$ro_shapes" == *" $(key "$2") "* ]]; return; fi
  [[ "$1" == mcp__*__* ]] || return 1
  w=${1##*__} w=${w//[_-]/ }
  for w in $w; do
    [[ "$mcp_write" != *" $w "* ]] || return 1
    [[ "$mcp_read" != *" $w "* ]] || read=yes
  done
  [[ $read == yes ]]
}
is_auto() { [[ "$1" == Bash && "$auto_shapes" == *" $(key "$2") "* ]]; }
is_never() {
  local prog=${1%% *} k
  k=$(key "$1")
  [[ "$never" == *" $prog "* || "$never" == *" ${k%_*} "* || "$never" == *" $k "* ]]
}

report() {
  local top=0 total=0 count tool shape mark rows=0 f
  while (($#)); do
    case "$1" in
      --top) [[ "${2:-}" =~ ^[0-9]+$ ]] || usage; top=$2; shift 2 ;;
      *) echo "permission-log.sh: unknown argument: $1" >&2; usage ;;
    esac
  done
  for f in "$log.1" "$log"; do [[ -f "$f" ]] && total=$((total + $(wc -l <"$f"))); done
  echo "requests=$total log=$log"
  while IFS=$'\t' read -r count tool shape; do
    rows=$((rows + 1))
    ((top == 0 || rows <= top)) || break
    mark=-
    is_ro "$tool" "$shape" && mark=ro
    is_auto "$tool" "$shape" && mark=auto
    printf '%s\t%s\t%s\t%s\n' "$count" "$mark" "$tool" "$shape"
  done < <(ranked)
}

suggest() {
  (($# == 0)) || { echo "permission-log.sh: suggest takes no arguments" >&2; usage; }
  local count tool shape
  echo "# Advice only: nothing was written. Add the rules you want to permissions.allow yourself."
  echo "# A Bash rule matches any arguments. Shapes Claude Code already allows are left out (report marks them auto)."
  while IFS=$'\t' read -r count tool shape; do
    is_ro "$tool" "$shape" || continue
    is_never "$shape" && continue
    if [[ "$tool" != Bash ]]; then
      printf '%s\t%s\t# read-only by its name alone: check what the tool does\n' "$count" "$shape"
    elif [[ "$shape" == "gh "* ]]; then
      printf '%s\tBash(%s:*)\t# also permits -R for any repository\n' "$count" "$shape"
    else
      printf '%s\tBash(%s:*)\n' "$count" "$shape"
    fi
  done < <(ranked)
}

case "${1:-}" in
  -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
  # In a subshell: whatever fails inside (an unset variable, a bash without a feature), exit 0.
  hook) shift; (($# == 0)) || usage; (hook); exit 0 ;;
  report) shift; report "$@" ;;
  suggest) shift; suggest "$@" ;;
  "") usage ;;
  *) echo "permission-log.sh: unknown command: $1" >&2; usage ;;
esac
