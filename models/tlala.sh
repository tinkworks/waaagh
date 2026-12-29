#!/usr/bin/env bash
# Print the absolute path of the tlala that checks the models: $TLALA (a path or a name on PATH), else
# the pinned one (ci/tools.txt, SHA-256 in ci/tools.sha256), downloaded once (scripts/ci/pinned-binary.sh).
# Exit: 0 | 1 $TLALA names no program, or the pin or its checksum is wrong | 2 no prebuilt binary for this
#   platform | 3 the download failed
set -euo pipefail
if [[ -n "${TLALA:-}" ]]; then
  bin=$(command -v "$TLALA") && [[ -f "$bin" ]] || { echo "tlala.sh: tlala not found (TLALA=$TLALA)" >&2; exit 1; }
else
  cd "$(dirname "$0")/.."
  bin=$(scripts/ci/pinned-binary.sh tinkworks/tlala)
fi
[[ "$bin" == /* ]] || bin=$PWD/$bin
echo "$bin"
