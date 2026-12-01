#!/usr/bin/env bash
# Tests for the prompt evals (C14 of docs/agent-trust-criteria.md).
#
# The scoring is the mechanism, so it is what gets the negative controls: an
# answer that drops a criterion must fail, a score below the recorded baseline
# must be named as a regression, and an unknown check must refuse rather than
# silently score 100.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/evals/lib.py"
CASES="$ROOT/evals/cases.json"
BASELINE="$ROOT/evals/baseline.json"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok[$*]"; }

# 1. The recorded answers pass, and the run is reproducible.
bash "$ROOT/evals/run.sh" >/dev/null || fail "the recorded answers do not pass"
ok repository

# 2. A degraded answer fails, and the criterion that failed is named.
python3 - "$CASES" "$TMP/degraded.json" <<'PY'
import json, sys
cases = json.loads(open(sys.argv[1], encoding="utf-8").read())
answers = {}
for case in cases:
    answer = json.loads(json.dumps(case["answer"]))
    for task in answer["tasks"]:
        task.pop("acceptance", None)
    answers[case["id"]] = answer
open(sys.argv[2], "w", encoding="utf-8").write(json.dumps(answers))
PY
if python3 "$LIB" --cases "$CASES" --mode stdin --answers "$TMP/degraded.json" >"$TMP/out" 2>&1; then
  fail "an answer without acceptance criteria passed"
fi
grep -q "acceptance failed" "$TMP/out" || fail "the failure does not name the criterion"
ok degraded

# 3. A score below the recorded baseline is a regression, even at threshold.
echo '{"csv-export": 100.0, "vague-report": 100.0}' >"$TMP/strict.json"
python3 - "$CASES" "$TMP/dropped.json" <<'PY'
import json, sys
cases = json.loads(open(sys.argv[1], encoding="utf-8").read())
answers = {case["id"]: json.loads(json.dumps(case["answer"])) for case in cases}
answers["vague-report"]["questions"] = []
open(sys.argv[2], "w", encoding="utf-8").write(json.dumps(answers))
PY
if python3 "$LIB" --cases "$CASES" --mode stdin --answers "$TMP/dropped.json" --baseline "$TMP/strict.json" >"$TMP/out2" 2>&1; then
  fail "a dropped criterion with a baseline passed"
fi
grep -q "regression" "$TMP/out2" || fail "the baseline breach is not named a regression"
ok regression

# 4. An unknown check refuses instead of scoring.
python3 - "$CASES" "$TMP/unknown.json" <<'PY'
import json, sys
cases = json.loads(open(sys.argv[1], encoding="utf-8").read())
cases[0]["rubric"].append({"id": "invented", "check": "no_such_check", "weight": 1})
open(sys.argv[2], "w", encoding="utf-8").write(json.dumps(cases))
PY
if python3 "$LIB" --cases "$TMP/unknown.json" --mode scripted >/dev/null 2>&1; then
  fail "an unknown check was accepted"
fi
ok unknown-check

# 5. A case with no answer refuses.
echo '{}' >"$TMP/empty.json"
if python3 "$LIB" --cases "$CASES" --mode stdin --answers "$TMP/empty.json" >/dev/null 2>&1; then
  fail "a case with no answer was accepted"
fi
ok missing-answer

echo "PASS"
