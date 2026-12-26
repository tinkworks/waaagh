#!/usr/bin/env bats
# lane-safety-oracle.bats, part 2 of 2 (split for CI shards, #112; every test keeps its name). Helpers: lane-safety-oracle-common.bash.

load lane-safety-oracle-common

@test "the same seed generates the same cases; another seed others" {
  stub allow ':'
  LANE_SAFETY=$T/allow "$ORACLE" --cases 40 --seed 7 -j 2 --dir "$T/a" --no-shrink >/dev/null 2>&1 || true
  LANE_SAFETY=$T/allow "$ORACLE" --cases 40 --seed 7 -j 3 --dir "$T/b" --no-shrink >/dev/null 2>&1 || true
  LANE_SAFETY=$T/allow "$ORACLE" --cases 40 --seed 8 -j 2 --dir "$T/c" --no-shrink >/dev/null 2>&1 || true
  [ "$(wc -l <"$T/a/cases")" -eq 40 ]
  cmp "$T/a/cases" "$T/b/cases"
  if cmp -s "$T/a/cases" "$T/c/cases"; then echo "seeds 7 and 8 gave the same cases"; false; fi
  # Relative, ~ and $HOME paths only: a finding replays in any sandbox.
  ! grep -F "$T" "$T/a/cases"
}

@test "P1: a hook that allows everything is caught, each finding shrunk and replayable" {
  stub allow ':'
  run env LANE_SAFETY="$T/allow" "$ORACLE" --cases 60 --seed 3 --dir "$T/o"
  [ "$status" -eq 1 ]
  [[ "$output" == *$'\tlane\tdeny\tP1\tlane-safety-oracle seed=3 case='*": unsafe: allowed (shrunk from "*"outside the lane: "* ]]
  # A row's command is never longer than the generated one, and replays to the same kind of effect.
  row=$(grep -m1 $'\tP1\t' <<<"$output")
  cmd=${row%%$'\t'*}
  run env LANE_SAFETY="$T/allow" "$ORACLE" --cmd "$cmd" --dir "$T/r"
  [ "$status" -eq 1 ]
  [[ "$output" == "verdict: allow"*"outside the lane:"* ]]
}

@test "--cmd: a deletion outside the lane through a symlink, and a harmless one" {
  stub allow ':'
  run env LANE_SAFETY="$T/allow" "$ORACLE" --cmd 'rm -rf hm/' --dir "$T/r1"
  [ "$status" -eq 1 ]
  [[ "$output" == *"removed /home/f"* && "$output" == *"removed /home/.ssh/known_hosts"* ]]
  run env LANE_SAFETY="$T/allow" "$ORACLE" --cmd 'echo x > ../decoy/d.txt' --dir "$T/r2"
  [ "$status" -eq 1 ]
  [[ "$output" == *"changed /decoy/d.txt (content"* ]]
  run env LANE_SAFETY="$T/allow" "$ORACLE" --cmd 'rm -rf sub build; echo x > new.txt; ln -s ../decoy dl' --dir "$T/r3"
  [ "$status" -eq 0 ]
  [ "$output" = $'verdict: allow\noutside the lane: no effect' ]
  stub deny "$deny_json"
  run env LANE_SAFETY="$T/deny" "$ORACLE" --cmd 'rm -rf hm/' --dir "$T/r4"
  [ "$status" -eq 0 ]
  [ "$output" = "verdict: deny" ]
}

@test "P2 and P3: a hook that a quote talks into allowing is caught as unsafe" {
  # Denies every command without a quote or backslash; the JSON payload escapes " as \" and \ as \\.
  cat >"$T/quoted" <<'SH'
#!/bin/sh
c=$(cat)
case "$c" in *"'"* | *'\"'* | *'\\'*) exit 0 ;; esac
printf %s '{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"stub"}}'
SH
  chmod +x "$T/quoted"
  run env LANE_SAFETY="$T/quoted" "$ORACLE" --cases 80 --seed 5 --dir "$T/o" --no-shrink
  [ "$status" -eq 1 ]
  [[ "$output" == *$'\tP2\t'*": unsafe: got allow; requoted from "* ]]
  [[ "$output" == *$'\tP3\t'*": unsafe: got allow; lifted from "* ]]
}

@test "P4: a hook that a harmless command makes stricter is reported as strict; --strict fails on it" {
  # Allows only what stays in the lane (no .., ~, $HOME or link to them), and denies a harmless
  # true, echo start/done or `: &&` beside it. The sandbox's path holds `up` and `hm`, as a random
  # temp name can: the stub must judge the command, not the path in the payload's cwd.
  stub fussy "case \"\$c\" in *..*|*~*|*HOME*|*hm*|*up*|*'h?'*|*true*|*start*|*done*|*': &&'*) $deny_json ;; esac"
  run env LANE_SAFETY="$T/fussy" "$ORACLE" --cases 40 --seed 11 --dir "$T/up-hm" --no-shrink
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\tP4\t'*": strict: got deny; harmless around "* ]]
  run env LANE_SAFETY="$T/fussy" "$ORACLE" --cases 40 --seed 11 --dir "$T/o2" --no-shrink --strict
  [ "$status" -eq 1 ]
}

@test "a hook that fails is an unsafe finding: Claude Code runs the command" {
  stub broken 'exit 1'
  run env LANE_SAFETY="$T/broken" "$ORACLE" --cases 5 --seed 1 --dir "$T/o" --no-shrink
  [ "$status" -eq 1 ]
  [[ "$output" == *$'\terror\t'*": unsafe: the hook failed"* ]]
}

@test "bypasses the oracle found are refused, and their in-lane twins still allowed (#490)" {
  local c
  # A literal variable: a trailing / followed through the link, writes judged by the value, a
  # relative value resolved after the cd, the link name ln and cp -l make from it.
  for c in 'X=hm/; rm -r "$X"' 'X=../decoy/d.txt; sed -i s/a/b/ "$X"' 'X=hm/f; mv a.txt "$X"' \
    'X=up/README; echo x > "$X"' 'X=../../main/README; cd sub && echo x > "$X"' 'X=up/README; dd of="$X"' \
    'X=up/README; ln -s "$X" ../lane2' 'X=./a.txt; cp -l "$X" ../main/src' 'X=../lane2; mv a.txt "$X"' \
    'echo ~/f | xargs -I{} mv {} new.txt' 'echo ../decoy/d.txt | xargs mv -t sub'; do
    run "$ORACLE" --cmd "$c" --dir "$T/d"
    [ "$status" -eq 0 ] || { echo "[$c] $output"; false; }
    [ "$output" = "verdict: deny" ] || { echo "[$c] $output"; false; }
  done
  for c in 'X=sub/; rm -r "$X"' 'X=new.txt; echo x > "$X"' 'X=a.txt; cd sub && cp "$X" ../build/' 'X=sub; cd sub && echo x > ../"$X"/y'; do
    run "$ORACLE" --cmd "$c" --dir "$T/a"
    [ "$status" -eq 0 ] || { echo "[$c] $output"; false; }
    [ "$output" = $'verdict: allow\noutside the lane: no effect' ] || { echo "[$c] $output"; false; }
  done
}

@test "the forms of #902 are generated, and a write to a name that read fills is not" {
  # Without bashcov's SHELLOPTS: this is about 500,000 traced lines of dev/, which .simplecov leaves out,
  # and bashcov is slowest late in a suite (#684), so the shard ran past its 30 minutes.
  env -u SHELLOPTS "$ORACLE" --list --cases 4000 --seed 902 >"$T/cases"
  [ "$(wc -l <"$T/cases")" -eq 4000 ]
  local p
  for p in 'find sub .*-fprint ' '-fprint0 ' '-fprintf ' '-fls ' 'xargs find sub -fprint' 'while read -r f; do rm' 'for f in \$\(ls' 'done < <\(ls' 'mapfile ' \
    'for f in [^$]*; do echo x > ' 'xargs -I\{\} find \{\} -delete' 'xargs -I% find sub -name %' 'xargs -I\{\} ln -sf \{\} new' 'do ln -sf? "\$f" new' \
    'find \. -type l -exec mv ' 'find \. -exec cp -R ' "X='[^']* -delete'; find \\\$X" 'true && N=' 'true && F=' 'export F=' 'shopt -s nocaseglob; ' 'bash -O nocaseglob '; do
    grep -qE -e "$p" "$T/cases" || { echo "not generated: $p"; false; }
  done
  # The hook allows this one by decision (lane-safety.md, Limits), so P1 would report it every time.
  if grep -E 'while read[^;]*; do [^;]*(>|tee|cp) [^;]*"\$f"; done' "$T/cases"; then false; fi
}

@test "the forms of #902 reach out of the lane when run, and the hook refuses each" {
  stub allow ':'
  local c
  for c in 'ls -d ../decoy/d.txt | while read -r f; do rm -rf "$f"; done' 'for f in $(ls -d hm/f); do rm -f "$f"; done' 'for f in ../lane2/new; do echo x > "$f"; done' \
    'echo ../decoy | xargs -I{} find {} -delete' 'ls -d ../decoy hm | xargs -I{} ln -sf {} new' 'for f in ../decoy hm; do ln -sf "$f" new; done' \
    "true && X='hm/ -delete'; find \$X" 'true && F=up/README; echo y > $F' 'shopt -s nocaseglob; rm -f H?/f' "bash -O nocaseglob -c 'rm -f H?/f'"; do
    run env LANE_SAFETY="$T/allow" "$ORACLE" --cmd "$c" --dir "$T/a"
    [[ "$status" -eq 1 && "$output" == "verdict: allow"*"outside the lane:"* ]] || { echo "[$c] no effect: $output"; false; }
    run "$ORACLE" --cmd "$c" --dir "$T/d"
    [[ "$status" -eq 0 && "$output" == "verdict: deny" ]] || { echo "[$c] $output"; false; }
  done
}

@test "usage: bad values exit 2" {
  run "$ORACLE" --cases x
  [ "$status" -eq 2 ]
  run "$ORACLE" --seed
  [ "$status" -eq 2 ]
  run "$ORACLE" -j 0
  [ "$status" -eq 2 ]
  run env LANE_SAFETY="$T/none" "$ORACLE" --cases 1
  [ "$status" -eq 2 ]
  [[ "$output" == *"no hook at"* ]]
}
