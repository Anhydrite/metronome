#!/usr/bin/env bash
# test-engine.sh — Build and test the portable engine (engine/).
#
# The engine is Rust, so it has its own compiler and its own suite: the Lua host
# is not needed and not used. The tmux integration test starts a real session and
# skips itself with a note on a machine without tmux.
#
# Usage: scripts/test-engine.sh [--help]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

if ! command -v cargo >/dev/null 2>&1; then
  echo "FAIL: cargo is not installed, the engine cannot be built" >&2
  exit 1
fi

cd "$ROOT/engine"
echo "RUN: $(cargo --version) in $ROOT/engine"
cargo test --quiet -- --nocapture

# The skill documents commands; this proves every one of them is accepted by the
# binary, so a skill cannot drift from the tool it drives.
cd "$ROOT"
bash "$ROOT/tests/engine-skill.sh"
echo "PASS: the engine suite is green"
