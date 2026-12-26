#!/usr/bin/env bash
# Tests for changes.sh. The table: each row is one expected output line (key=value), then the changed
# paths, planned by the pinned ci-verdict from ci-verdict.toml (downloaded once into target/tools, or
# $PINNED_DIR). The events, Kani and the fail-safe run in a throwaway repository against a fake
# `curl` and a fake ci-verdict: no network.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail=0
# One line per check, as changes.sh prints them, without ci-verdict's reasons.
check() {
  local want=$1
  shift
  local got
  got=$(printf '%s\n' "$@" | "$here/changes.sh" --stdin 2>/dev/null | grep "^${want%%=*}=" || true)
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: $* -> $got, want $want" >&2
    fail=1
  fi
}
check rust=false docs/ci.md
check scripts=false docs/ci.md
check scripts=false docs/ci.md NOTES.md LICENSE
check rust=false NOTES.md LICENSE-FSL.md
check rust=true CONTRIBUTING.md
check rust=true fly.toml
check rust=true .github/workflows/deploy.yml
check scripts=true .github/workflows/deploy.yml
check rust=false skills/orchestrate/SKILL.md hooks/hooks.json models/README.md .mcp.json
check rust=true docs/example/Cargo.toml
check rust=false _typos.toml .editorconfig
check rust=false .bazelrc bazel/crate.bzl docs/bazel.md
check rust=true .github/workflows/bazel.yml
check rust=false scripts/template/init.py scripts/template/update.sh
check rust=false dev/test.sh actions/app-broker/action.yml .claude-plugin/plugin.json
check rust=true ci/tools.txt
check rust=true docs/hosting.md
check rust=true README.md
check rust=true AGENTS.md
check rust=true crates/waaagh-core/README.md
check scripts=false crates/waaagh-core/src/lib.rs Cargo.lock
check rust=true Cargo.lock
check rust=true rust-toolchain.toml
check rust=true .cargo/config.toml
check rust=true .github/workflows/ci.yml
check rust=true scripts/ci/changes.sh
check rust=true docs/ci.md crates/waaagh-core/src/lib.rs
# The plugin's suites run for the plugin's files and for what they read outside them.
check scripts=true skills/orchestrate/scripts/gh-read.sh
check scripts=true skills/hive-cloud-agent/SKILL.md
check scripts=true dev/test.sh
check scripts=true hooks/hooks.json
check scripts=true models/README.md
check scripts=true README.md
check scripts=true docs/formal-verification.md
check scripts=true docs/spec-review/new/New.tla
check scripts=true .claude/settings.json
check scripts=true .mcp.json
check scripts=true .claude-plugin/marketplace.json
check scripts=true .github/workflows/test.yml
check scripts=true testdata/lane-safety/ast-cases.tsv
check scripts=true scripts/ci/verdict.sh
# In doubt, everything runs: a file no rule covers, a change to the rules.
for c in rust scripts tla loom; do
  check "$c=true" new/thing.bin
  check "$c=true" docs/ci.md new/thing.bin
  check "$c=true" ci-verdict.toml
  # A list of no paths (scripts/prepush.sh with nothing changed) plans nothing.
  check "$c=false"
done
check tla=true docs/verification/JobLease.cfg
check tla=true scripts/verify.sh
check tla=false docs/ci.md crates/waaagh-jobs/src/mem.rs
check loom=true crates/waaagh-core/src/quota.rs
check loom=true Cargo.lock
check loom=false crates/waaagh-core/src/retry.rs docs/verification/JobLease.tla
check loom=true crates/waaagh-core/Cargo.toml
check kani= docs/ci.md

# What each event runs, in a throwaway repository. The fake ci-verdict answers every check with
# $FAKE_ANSWER and every `kani` with $FAKE_KANI, and logs each call: the rules are ci-verdict's and
# waaagh-classify's to test, this checks which question each event asks.
repo=$(mktemp -d)
trap 'rm -rf "$repo"' EXIT
mkdir -p "$repo/scripts/ci" "$repo/ci" "$repo/.fake/bin"
cp "$here/changes.sh" "$here/verdict.sh" "$here/pinned-binary.sh" "$here/tools.sh" "$repo/scripts/ci/"
cat >"$repo/.fake/ci-verdict" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
[[ -z "${FAKE_GARBLED:-}" ]] || { echo "rust=maybe"; exit 0; }
[[ -z "${FAKE_FAILS:-}" ]] || exit 2
if [[ "$1" == kani ]]; then
  [[ -z "${FAKE_KANI_FAILS:-}" ]] || [[ "$*" == *--all* ]] || exit 2
  echo "kani=${FAKE_KANI:-}"
  exit 0
fi
while (($#)); do [[ "$1" != --check ]] || echo "$2=${FAKE_ANSWER:-false}"; shift; done
EOF
chmod +x "$repo/.fake/ci-verdict"
tar -czf "$repo/.fake/archive.tar.gz" -C "$repo/.fake" ci-verdict
cat >"$repo/.fake/bin/curl" <<'EOF'
#!/usr/bin/env bash
[[ -z "${FAKE_CURL_FAILS:-}" ]] || exit 22
while [[ $# -gt 0 ]]; do [[ "$1" != -o ]] || { cp "$ARCHIVE" "$2"; exit 0; }; shift; done
EOF
chmod +x "$repo/.fake/bin/curl"
echo "ci-verdict 1.2.3" >"$repo/ci/tools.txt"
sum() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
hash=$(sum "$repo/.fake/archive.tar.gz")
for t in x86_64-unknown-linux-musl aarch64-unknown-linux-musl aarch64-apple-darwin; do
  echo "${hash%% *}  ci-verdict-$t-v1.2.3.tar.gz"
done >"$repo/ci/tools.sha256"
echo 'fn main() {}' >"$repo/main.rs"
echo '.fake/' >"$repo/.gitignore"
commit() { git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm "$1"; }
# Every run downloads again (a fresh PINNED_DIR), so a failing `curl` fails the plan. Arguments: the
# event, what the script prints, the calls it makes besides `plan` (joined with |), and why.
event() {
  local got calls
  : >"$repo/.fake/calls"
  got=$(PATH="$repo/.fake/bin:$PATH" ARCHIVE="$repo/.fake/archive.tar.gz" CALLS="$repo/.fake/calls" PINNED_DIR="$(mktemp -d "$repo/.fake/tools.XXXXXX")" \
    GITHUB_OUTPUT='' EVENT=$1 "$repo/scripts/ci/changes.sh" 2>/dev/null | paste -sd' ' -)
  calls=$(grep -v '^plan ' "$repo/.fake/calls" | paste -sd'|' - || true)
  if [[ "$got" != "$2" || "$calls" != "$3" ]]; then
    echo "FAIL: $1 ($4) -> $got [$calls], want $2 [$3]" >&2
    fail=1
  fi
}
none="rust=false scripts=false tla=false loom=false"
all="rust=true scripts=true tla=true loom=true"
git -C "$repo" init -q
commit first
FAKE_KANI=proved event push "$none kani=proved" "kani --paths -" "a repository's first commit classifies every tracked file"
echo '// edit' >>"$repo/main.rs"
commit second
FAKE_KANI=proved event push "$none kani=proved" "kani --base HEAD^1 --event push" "a push asks about its last commit"
FAKE_KANI=proved event workflow_dispatch "$none kani=proved" "kani --all" "a dispatch runs every harness"
FAKE_KANI=proved event repository_dispatch "$none kani=proved" "kani --all" "a dispatch runs every harness"
FAKE_ANSWER=true FAKE_KANI=proved event pull_request "$all kani=" "" "a PR never runs Kani"
FAKE_KANI=proved event merge_group "$none kani=" "" "nor does the merge queue"
# Fails safe: whatever goes wrong with the plan, every check runs.
FAKE_CURL_FAILS=1 event pull_request "$all kani=" "" "the download failed"
FAKE_FAILS=1 event pull_request "$all kani=" "" "ci-verdict failed"
FAKE_GARBLED=1 event pull_request "$all kani=" "" "ci-verdict answered nonsense"
# A push whose Kani question fails asks again for every crate; if that fails too, it names none.
FAKE_KANI=proved FAKE_KANI_FAILS=1 event push "$none kani=proved" "kani --base HEAD^1 --event push|kani --all" "the push's Kani question failed"
FAKE_FAILS=1 event push "$all kani=" "kani --base HEAD^1 --event push|kani --all" "ci-verdict failed on a push"
rm "$repo/ci/tools.sha256"
event pull_request "$all kani=" "" "no pinned checksum"
# The answer goes to $GITHUB_OUTPUT once, kani included.
out="$repo/.fake/output"
PATH="$repo/.fake/bin:$PATH" GITHUB_OUTPUT=$out EVENT=pull_request "$repo/scripts/ci/changes.sh" >/dev/null 2>&1
if [[ "$(paste -sd' ' - <"$out")" != "$all kani=" ]]; then
  echo "FAIL: GITHUB_OUTPUT has $(paste -sd' ' - <"$out")" >&2
  fail=1
fi
[[ $fail == 0 ]] && echo "changes.sh: ok"
exit $fail
