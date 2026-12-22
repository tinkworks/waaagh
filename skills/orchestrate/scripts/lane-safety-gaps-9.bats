#!/usr/bin/env bats
# lane-safety-gaps.bats, part 9 of 9 (#112): where a $(...) ends (#780). Helpers: lane-safety-gaps-common.bash.
# Every command here is JSON text on the hook's stdin; none is ever run.
load lane-safety-gaps-common

@test "a comment inside \$(...) hides its ): the lines after it are judged (#780)" {
  local c
  for c in $'cat <<E\n$(echo a #)\nrm -rf /\n)\nE' $'x=$(echo a #)\'\nrm -rf /\n) #\'' \
    $'x="$(echo a #)\'\nrm -rf /\n)" #\'' $'x=$(#)\'\nrm -rf /\n) #\'' $'x=$(echo a;#)\'\nrm -rf /\n) #\'' \
    $'x="$(echo a # "\n)"; rm -rf / #"' $'x=$(echo a # it\'s\n); rm -rf / #\'' \
    $'eval \'x=$(echo a #)\nrm -rf /\n)\''; do
    expect deny "$c" "$LANE" "protected path /"
    expect deny "$c" "$MAIN" "protected path /"
  done
  done_
}

@test "a case arm's ) inside \$(...) ends no substitution (#780)" {
  local c
  for c in 'echo $(case x in x) rm -rf /;; esac)' 'echo "$(case x in x) rm -rf /;; esac)"' \
    $'cat <<E\n$(case x in x) rm -rf /;; esac)\nE' 'echo $(case x in y) :;; (x) rm -rf /; esac)' \
    'echo $(if :; then case x in x) rm -rf /;; esac; fi)' 'echo $(f() case x in x) rm -rf /;; esac; f)' \
    $'echo $(case x in\n# c)\nx) rm -rf /;; esac)' 'echo $(case x in x) case y in y) rm -rf /;; esac;; esac)' \
    $'echo $(case x in x) cat <<E;; esac\nb) \'\nE\n)\nrm -rf /\n: \'' \
    "bash -c 'echo \$(case x in x) rm -rf /;; esac)'"; do
    expect deny "$c" "$LANE" "protected path /"
    expect deny "$c" "$MAIN" "protected path /"
  done
  # Only some shells read a case there, or its pattern so: refused.
  for c in 'echo $(repeat 1 case x in x) rm -rf /;; esac)' 'echo $(time case x in x) rm -rf /;; esac)' \
    'echo $(>/dev/null case x in x) rm -rf /;; esac)' 'echo $(case x { x) rm -rf /;; })' \
    'echo $(case ab in (a|b)b) rm -rf /;; esac)'; do
    expect deny "$c" "$LANE" "[ls-subst]"
    expect ask "$c" "$MAIN" "[ls-subst]"
  done
  done_
}

@test "a # in a zsh glob group is no comment: the rest of the line is judged (#780)" {
  expect deny 'ls *(#qN); rm -rf /' "$LANE" "protected path /"
  expect deny 'ls (#i)readme; rm -rf /' "$MAIN" "protected path /"
  expect allow $'a=(x # it\'s (one)\n y); echo ok' "$LANE"
  expect deny 'l*(#qN); rm -rf /' "$LANE" "protected path /"
  expect deny 'echo $(l*(#qN) x; rm -rf /)' "$LANE" "[ls-subst]"
  expect allow 'ls *(#qN.); echo ok' "$LANE"
  done_
}

@test "zsh gives one body to every name before (): it is judged as commands (#780)" {
  # Never run one of these, whatever its body: zsh names a function after each word, so a body that
  # uses echo calls itself, and in a \$(...) forks without end. Here they are text for the hook.
  local c
  for c in $'echo $(echo $(echo a >&2 f() { echo "$(rm -rf /\n:)"\necho `echo b`; }; f; \')\'))' \
    $'echo $(echo $(cat <<-E\nE\necho a >&2 f() { cat <<-E | cat\n$(rm -rf /)\nit\'s\nE\necho b; }; f))' \
    $'echo $(echo a >&2 f() { x=(a ")"\n b)\necho $(rm -rf /; :); }; f; (echo b))' \
    $'x=$(echo a >&2 f() { echo "$(echo b; rm -rf / :)"\n}; f f() { echo c; }; f)' \
    $'x=$(cat <<E # c\'\n$(echo a)\nit\'s\nE\necho b f() { echo $(rm -rf /); }; f)' \
    'echo $(echo a f() case x in x) rm -rf /;; esac)'; do
    expect deny "$c" "$LANE" "protected path /"
  done
  done_
}

@test "\${ CMD; }, quotes inside \${...} and an escaped backquote hide no command (#780)" {
  local c
  for c in 'echo ${ rm -rf /; }' 'echo "${ rm -rf /; }"' 'echo ${| rm -rf /; }' "echo \$(echo \"\${y%'}'}\"; ls)"; do
    expect deny "$c" "$LANE" "[ls-subst]"
  done
  expect deny "echo \"\${y%'\"'}\"; rm -rf /; echo \"'\"" "$LANE" "protected path /"
  expect deny 'echo `echo \`rm -rf /\``' "$LANE" "protected path /"
  expect deny $'echo $((1<<E\n+$(rm -rf /)\n))' "$LANE" "protected path /"
  done_
}

@test "a brace expansion or glob that may spell a recorded NAME makes it unknown (#780)" {
  local c
  for c in 'export {X,}Y=/' 'read {X,}Y <<<"/"' 'export X?=/' 'export {Q=1,XY=/}' 'export X{Y..Y}=/'; do
    expect deny "XY=$LANE/x; $c; rm -rf \$XY/etc" "$LANE"
  done
  for c in 'export {PWD=/,X}' 'export {X=1,PWD=/}' "eval 'export P{W,}D=/'" "trap 'export P{W,}D=/' DEBUG"; do
    expect deny "$c; rm -rf \$PWD/etc" "$LANE" "[ls-vars-moved]"
  done
  done_
}

@test "pins: braces in an awk, jq or python program, and in a loop's words, set no name (#780)" {
  local c
  for c in "awk '{a[i]=1} END {print a[1]}' f" "awk '{s+=\$1; n=2} END {print s}' f" "awk '{n[\$1]++}' f" \
    "cargo build; awk '{a[i]=1; b=2}' f" "python3 -c 'd={k:1 for k in x}; e=2' f" 'for i in f{1..3}.txt; do echo $i; done'; do
    expect allow "$c; rm -rf \$PWD/build" "$LANE"
    expect allow "D=$LANE/x; $c; rm -rf \$D" "$LANE"
  done
  for c in '{ export A=1; echo ok; }' 'f() { local a=1; echo $a; }'; do expect allow "$c; rm -rf \$PWD/build" "$LANE"; done
  for c in 'export A=1; echo "{ \"a\": 1 }"' 'printf "{\"a\": %s}" 1 >o.json'; do expect allow "D=$LANE/x; $c; rm -rf \$D" "$LANE"; done
  done_
}

@test "pins: ordinary comments, case arms and arithmetic inside \$(...) stay allowed (#780)" {
  local c
  for c in 'v=$(case $1 in -h | --help) echo help;; *) echo "no (such) arg";; esac); echo "$v"' \
    $'x=$(\n  # don\'t count these (yet)\n  ls | wc -l   # it\'s ok\n); echo "$x"' \
    'echo "$(grep -c case f)"; case x in x) echo ok;; esac' 'echo $(echo in case of); echo esac' \
    'echo $(( $(date +%s) - 5 )) $((16#ff)) $(( (1+2) * 3 ))' 'echo "${x:-"(none)"}" "$(echo "${x:-"(none)"}")"' \
    'echo "$(basename "${f%.*}")" $(echo a#b) $(ls *(#qN))' "echo \"\$(echo \"\${x:-don't}\")\"" \
    "S=\$(cat <<'E'
a) b
E
); D=$LANE/z; rm -rf \$D"; do
    expect allow "$c" "$LANE"
  done
  done_
}

@test "16 heredocs inside \$(...) are judged well inside the deadline (#780)" {
  # Doubling per heredoc, this took over 120 seconds; 10 leaves room for a loaded host.
  local c="" k
  for ((k = 0; k < 16; k++)); do c+=$'x=$(cat <<\'E\'\na) b\nE\n)\n'; done
  export WAAAGH_LANE_SAFETY_DEADLINE=10
  expect allow "${c}echo done" "$LANE"
  expect deny "${c}rm -rf /" "$LANE" "protected path /"
  done_
}
