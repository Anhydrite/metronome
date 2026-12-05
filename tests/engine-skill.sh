#!/usr/bin/env bash
# engine-skill.sh — the skill must be executable truth, not prose.
#
# Every command the skill tells an agent to run is run here, against a throwaway
# state directory and the example plan: a skill that names a subcommand the
# binary does not have, or an option it refuses, fails the gate instead of
# failing an agent.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SKILL="$ROOT/engine/skill/SKILL.md"
BIN="$ROOT/engine/target/debug/metronome"

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok[$*]"; }

[[ -f "$SKILL" ]] || fail "engine/skill/SKILL.md is missing"
head -1 "$SKILL" | grep -qx -- '---' || fail "the skill has no frontmatter"
grep -q '^name: metronome-engine$' "$SKILL" || fail "the skill does not name itself"
grep -q '^description: ' "$SKILL" || fail "the skill has no description"

if [[ ! -x "$BIN" ]]; then
  ( cd "$ROOT/engine" && cargo build --quiet ) || fail "cannot build the engine"
fi
ok skill-document

# Every subcommand the skill names exists and answers its usage.
for sub in "plan check" "board" "tick" "daemon" "annex report" "config show"; do
  # shellcheck disable=SC2086
  "$BIN" $sub --help >/dev/null 2>&1 || "$BIN" $sub 2>&1 | grep -qi 'usage' \
    || fail "the skill names '$sub', which the binary does not accept"
done
ok named-subcommands

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# The commands the skill tells an agent to run, run for real.
"$BIN" plan check "$ROOT/engine/examples/plan.json" >/dev/null || fail "plan check refused the example plan"
"$BIN" board --plan "$ROOT/engine/examples/plan.json" --state-dir "$TMP/state" >/dev/null \
  || fail "board failed on the example plan"
"$BIN" board --plan "$ROOT/engine/examples/plan.json" --state-dir "$TMP/state" --json \
  | python3 -c 'import json,sys; json.load(sys.stdin)' || fail "board --json is not valid JSON"
"$BIN" tick --plan "$ROOT/engine/examples/plan.json" --state-dir "$TMP/state" --dry-run \
  | grep -q 'would start' || fail "tick --dry-run started nothing"
"$BIN" annex report --task T-20261202-bbbb --phase blocked --progress "waiting for a human" \
  --state-dir "$TMP/state" >/dev/null || fail "annex report refused a documented phase"
"$BIN" annex report --task T-20261202-bbbb --phase finished --state-dir "$TMP/state" >/dev/null 2>&1 \
  && fail "annex report accepted a phase the skill never documents"
# The configuration the skill tells an agent to read: the repository file wins, a
# flag wins over it, and an absent file is not an error.
CONFIG="$ROOT/engine/examples/config.toml"
"$BIN" config show --config "$CONFIG" | grep -q "project.max_parallel = 2 ($CONFIG)" \
  || fail "config show did not read project.max_parallel from the example config"
"$BIN" config show --cwd "$TMP" | grep -q 'config = .*absent: defaults apply' \
  || fail "config show did not report an absent configuration"
# A fresh state dir: the annexes written above parked a task on purpose, and a
# parked task is exactly what a pass must not start.
"$BIN" tick --plan "$ROOT/engine/examples/plan.json" --state-dir "$TMP/state-config" --config "$CONFIG" --dry-run \
  | grep -q 'would start' || fail "tick did not read the plan with a repository config"
ok documented-commands

# The phases the skill talks about are the phases the engine accepts.
for phase in running verifying done blocked dead; do
  grep -q "\`$phase\`" "$ROOT/docs/agent-sessions.md" || fail "docs/agent-sessions.md does not document the phase $phase"
done
ok phases

echo "PASS: the skill runs"
