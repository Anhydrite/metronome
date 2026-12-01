#!/usr/bin/env bash
# Tests for tools/lint-structure.py.
#
# The tool is a ratchet, so it is only worth trusting if it refuses what it
# claims to refuse: a new duplicate, a diverging declared pair, one comment more
# than the baseline, one line more than a frozen module, a large new file. Each
# case runs the real repository once, then a throwaway copy mutated one way at a
# time, so a tool that silently always passes fails here.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LINT="$ROOT/tools/lint-structure.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

ok() {
  echo "ok[$*]"
}

[[ -f "$LINT" ]] || fail "tools/lint-structure.py is missing"

# 1. The repository passes ----------------------------------------------------

python3 "$LINT" --root "$ROOT" >/dev/null || fail "the repository does not lint"
ok repository

# 2. A fixture that passes, then drifts --------------------------------------

# The whole tree, minus the history: every contract is judged against the real
# repository, and a partial copy would make the criteria table cite paths the
# fixture does not have.
FIX="$TMP/fixture"
mkdir -p "$FIX"
tar -c --exclude=.git -C "$ROOT" . | tar -x -C "$FIX"

[[ -L "$FIX/AGENTS.md" ]] || fail "the fixture did not keep AGENTS.md a symlink"
python3 "$LINT" --root "$FIX" >/dev/null || fail "the baseline fixture does not lint"
ok baseline

# One more comment line than the baseline is refused.
printf -- '-- an extra narration line\n' >>"$FIX/maki/lua/metronome/state.lua"
if python3 "$LINT" --root "$FIX" >/dev/null 2>&1; then
  fail "one comment line over the ratchet was accepted"
fi
ok comment-ratchet
sed -i '$d' "$FIX/maki/lua/metronome/state.lua"

# One more line than a frozen module is refused.
printf '\n' >>"$FIX/maki/lua/metronome/runtime.lua"
if python3 "$LINT" --root "$FIX" >/dev/null 2>&1; then
  fail "a frozen module was allowed to grow"
fi
ok size-ratchet
sed -i '$d' "$FIX/maki/lua/metronome/runtime.lua"

# A new file born large is refused, even though it is not in the frozen list.
mkdir -p "$FIX/maki/lua/metronome"
seq 900 | sed 's/.*/-- filler/' >"$FIX/maki/lua/metronome/brand_new.lua"
if python3 "$LINT" --root "$FIX" >/dev/null 2>&1; then
  fail "a large new file was accepted"
fi
ok unlisted-size
rm "$FIX/maki/lua/metronome/brand_new.lua"

# A second copy of an existing document is refused.
cp "$FIX/docs/architecture.md" "$FIX/docs/architecture-copy.md"
if python3 "$LINT" --root "$FIX" >/dev/null 2>&1; then
  fail "a duplicated document was accepted"
fi
ok duplicates
rm "$FIX/docs/architecture-copy.md"

# A criterion that cites a file nobody wrote is refused: the table is the one
# place prose may describe the work, and it only earns that by being parsed.
CRITERIA="$FIX/docs/agent-trust-criteria.md"
cp "$CRITERIA" "$TMP/criteria.bak"
sed -i 's#| `docs/architecture.md` | gap |#| `docs/never-written.md` | gap |#' "$CRITERIA"
if python3 "$LINT" --root "$FIX" >/dev/null 2>&1; then
  fail "a criterion citing a missing path was accepted"
fi
ok criteria-path
cp "$TMP/criteria.bak" "$CRITERIA"
sed -i 's#| `docs/architecture.md` | gap |#| `docs/architecture.md` | wish |#' "$CRITERIA"
if python3 "$LINT" --root "$FIX" >/dev/null 2>&1; then
  fail "a criterion with an invented status was accepted"
fi
ok criteria-status
cp "$TMP/criteria.bak" "$CRITERIA"
python3 "$LINT" --root "$FIX" >/dev/null || fail "the restored criteria table was rejected"
ok criteria-restored

# A declared pair that stops pointing at its source is refused, whether it is a
# stale symlink or a diverging copy.
rm "$FIX/AGENTS.md"
printf '# not the system prompt\n' >"$FIX/AGENTS.md"
if python3 "$LINT" --root "$FIX" >/dev/null 2>&1; then
  fail "a diverging AGENTS.md was accepted"
fi
ok declared-pair-drift
rm "$FIX/AGENTS.md"
cp "$ROOT/system-prompt.md" "$FIX/AGENTS.md"
python3 "$LINT" --root "$FIX" >/dev/null || fail "an identical AGENTS.md copy was rejected"
ok declared-pair-copy
ln -sfn system-prompt.md "$FIX/AGENTS.md"
python3 "$LINT" --root "$FIX" >/dev/null || fail "the restored symlink was rejected"
ok declared-pair-symlink

# 3. --report prints the pastable baseline ----------------------------------

report="$(python3 "$LINT" --root "$ROOT" --report)"
grep -q '^COMMENT_LINES_MAX = [0-9]\+$' <<<"$report" || fail "--report has no comment baseline"
grep -q '^FILE_LINES_MAX = {' <<<"$report" || fail "--report has no size baseline"
grep -q 'maki/lua/metronome/runtime.lua' <<<"$report" || fail "--report misses a frozen module"
ok report

# 4. A bad invocation is refused -------------------------------------------

if python3 "$LINT" --root "$TMP/does-not-exist" >/dev/null 2>&1; then
  fail "a missing root was accepted"
fi
ok missing-root

echo "PASS"
