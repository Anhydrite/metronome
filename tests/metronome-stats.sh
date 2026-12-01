#!/usr/bin/env bash
# Tests for tools/metronome-stats.py (C16 of docs/agent-trust-criteria.md).
#
# The report is a projection of the journal, so it is judged against a journal
# whose answer is known: three tasks, one delivered after a rescue, one failed
# with a reason, one still running, one torn line. A report that cannot count
# that is not a report.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOL="$ROOT/tools/metronome-stats.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

ok() {
  echo "ok[$*]"
}

[[ -f "$TOOL" ]] || fail "tools/metronome-stats.py is missing"

STATE="$TMP/state"
mkdir -p "$STATE"
cat >"$STATE/state.jsonl" <<'JSONL'
{"kind":"task_created","task_id":"T-1","at":"2026-01-01T10:00:00Z"}
{"kind":"status","task_id":"T-1","status":"running","at":"2026-01-01T10:01:00Z"}
{"kind":"status","task_id":"T-1","status":"review","at":"2026-01-01T10:02:00Z"}
{"kind":"status","task_id":"T-1","status":"review","at":"2026-01-01T10:03:00Z"}
{"kind":"fields","task_id":"T-1","fields":{"pr":{"number":42}},"at":"2026-01-01T10:04:00Z"}
{"kind":"status","task_id":"T-1","status":"merged","at":"2026-01-01T10:05:00Z"}
{"kind":"task_created","task_id":"T-2","at":"2026-01-01T11:00:00Z"}
{"kind":"status","task_id":"T-2","status":"running","at":"2026-01-01T11:01:00Z"}
{"kind":"status","task_id":"T-2","status":"failed","reason":"check_red","at":"2026-01-01T11:02:00Z"}
{"kind":"status","task_id":"T-2","status":"running","at":"2026-01-01T11:03:00Z"}
{"kind":"status","task_id":"T-2","status":"merged","at":"2026-01-01T11:04:00Z"}
{"kind":"task_created","task_id":"T-3","at":"2026-01-01T12:00:00Z"}
{"kind":"status","task_id":"T-3","status":"running","at":"2026-01-01T12:01:00Z"}
{"kind":"status","task_id":"T-3","status":"failed","reason":"check_red","at":"2026-01-01T12:02:00Z"}
{"kind":"sta
JSONL

report="$("$TOOL" --root "$STATE" --json)"
python3 - "$report" <<'PY' || fail "the report does not match the fixture"
import json, sys
r = json.loads(sys.argv[1])
assert r["tasks"] == 3, r
assert r["delivered"] == 2, r
assert r["failed"] == 1, r
assert r["pulled_requests"] == 1, r
assert r["rescued_tasks"] == 1, r
assert r["rescue_attempts"] == 1, r
assert r["reviews_beyond_first_round"] == 1, r
assert r["failure_reasons"] == {"check_red": 2}, r
assert r["unreadable_journal_lines"] == 1, r
assert r["by_status"]["merged"] == 2, r
assert r["by_status"]["failed"] == 1, r
assert r["median_cycle_seconds"] == 270, r  # median of 300s and 240s
PY
ok counts

# The text report names the numbers an operator acts on.
text="$("$TOOL" --root "$STATE")"
for needle in "tasks:            3" "delivered:        2" "rescued:" "check_red"; do
  grep -qF -- "$needle" <<<"$text" || fail "the text report lacks '$needle'"
done
ok text

# A missing journal is an error, not an empty report.
if "$TOOL" --root "$TMP/nothing" >/dev/null 2>&1; then
  fail "a missing journal was accepted"
fi
ok missing-journal

# An empty journal reports zero tasks rather than crashing.
mkdir -p "$TMP/empty"
: >"$TMP/empty/state.jsonl"
"$TOOL" --root "$TMP/empty" --json | grep -q '"tasks": 0' || fail "an empty journal did not report zero tasks"
ok empty-journal

echo "PASS"
