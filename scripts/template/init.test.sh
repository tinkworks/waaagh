#!/usr/bin/env bash
# Runs init.py's tests (scripts/lint.sh `scripts`). -B: no __pycache__ in the checkout.
set -euo pipefail
exec python3 -B "$(cd "$(dirname "$0")" && pwd)/init_run_test.py"
