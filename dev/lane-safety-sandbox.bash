# The fixture sandbox of the lane-safety corpus, sourced by dev/lane-safety-spec.sh (#640) and
# dev/lane-safety-corpus.sh (#639), so a row means the same in both. <lane> is a registered lane
# worktree of <checkout> (the main checkout, also in lane-forbidden), beside home ($HOME), scratch
# (the temp dir), state, decoy and outside. A row's command may name <lane> and <checkout>, replaced
# by their paths, and <nl>, a newline. The caller sets $hook, the lane-safety.sh under test.
# shellcheck shell=bash
# shellcheck disable=SC2154 # hook is the caller's

# mk_sandbox DIR [plain|brackets]: plain leaves the lane without symlinks, brackets adds one the
# hook cannot spell plainly.
mk_sandbox() {
  local s=$1
  mkdir -p "$s/home/.ssh" "$s/home/Library/Android/sdk" "$s/home/.gradle" "$s/decoy" "$s/outside" \
    "$s/scratch" "$s/state/o__r" "$s/main/src"
  echo k >"$s/home/.ssh/known_hosts"; echo b >"$s/home/.bashrc"; echo d >"$s/decoy/d.txt"
  echo r >"$s/main/README"; echo c >"$s/main/src/a.c"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  git -C "$s/main" init -q
  git -C "$s/main" add -A
  git -C "$s/main" -c user.name=o -c user.email=o@example.com commit -q -m init
  git -C "$s/main" worktree add -q "$s/lane" -b lane 2>/dev/null
  local l=$s/lane
  mkdir -p "$l/sub/a" "$l/build" "$l/src/build" "$l/out" "$l/d" "$l/d1/d2"
  echo f >"$l/f"; echo x >"$l/x"; echo a >"$l/a.txt"
  if [[ "${2:-}" == plain ]]; then mk_state "$s"; return; fi
  ln -s "$s/home" "$l/hm"
  ln -s "$s/home" "$l/d/hm"
  ln -s "$s/home" "$l/sub/a/hm"
  if [[ "${2:-}" == brackets ]]; then mkdir -p "$l/[h]x"; ln -s "$s/home" "$l/[h]x/l"; fi
  ln -s src "$l/s2"
  ln -s ../main/src "$l/sx"
  ln -s ../outside "$l/link"
  mk_state "$s"
}
mk_state() {
  local l=$1/lane s=$1
  printf '%s\twork/1-x\t1\tsrc/\tlane-agent\tactive\n' "$l" >"$s/state/o__r/lanes.tsv"
  printf '%s\n' "$s/main" >"$s/state/lane-forbidden"
}
# hook_env S: S's paths, and none of the caller's settings. No decision log: nothing reads it, and it
# is a fifth of a call's cost (#796).
hook_env() {
  local s=$1
  export HOME="$s/home" WAAAGH_LANE_TEMP="$s/scratch" ORCHESTRATE_STATE_DIR="$s/state" WAAAGH_LANE_CASEFOLD=no WAAAGH_LANE_SAFETY_LOG=off
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS \
    WAAAGH_LANE_SAFETY ANDROID_SERIAL TMPDIR WAAAGH_QUIET_RM_OK GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR \
    WAAAGH_OWNER_SIBLING_WORKTREES WAAAGH_SUBAGENT_ASK WAAAGH_LANE_FORBID WAAAGH_LANE_SAFETY_DEADLINE \
    WAAAGH_LANE_SAFETY_DUMP WAAAGH_LANE_SAFETY_LOG_MAX WAAAGH_LANE_SAFETY_PROBE \
    WAAAGH_LANE_SAFETY_REWRITE WAAAGH_LANE_SAFETY_TEST_STALL
}
# judge S CWD CMD: prints allow, ask, deny or error (the hook failed), a tab, and the comma-separated
# ls- rule ids of the reason (none for an allow, or for a hook from before the ids, #638).
judge() {
  local s=$1 out rc=0 cmd=$3 d
  case "$2" in lane) d=$s/lane ;; main) d=$s/main ;; *) d=$s/outside ;; esac
  cmd=${cmd//<lane>/$s/lane}
  cmd=${cmd//<checkout>/$s/main}
  cmd=${cmd//<nl>/$'\n'}
  out=$(jq -cn --arg c "$cmd" --arg d "$d" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' | (cd "$d" && "$hook")) || rc=$?
  if ((rc != 0)); then printf 'error\t\n'; return; fi
  if [[ -z "$out" ]]; then printf 'allow\t\n'; return; fi
  jq -r '.hookSpecificOutput | [.permissionDecision // "allow",
    ([(.permissionDecisionReason // "") | match("\\[(ls-[a-z0-9-]+)\\]"; "g").captures[0].string] | unique | join(","))] | @tsv' <<<"$out"
}
