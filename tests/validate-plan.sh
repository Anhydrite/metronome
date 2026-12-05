#!/usr/bin/env bash
# Task-plan JSON contract: definitions and organization only, never live state.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VALIDATE="$ROOT/tools/validate-plan.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [[ ! -x "$VALIDATE" ]]; then
  echo "FAIL: validator missing or not executable at $VALIDATE" >&2
  exit 1
fi

[[ -f "$ROOT/schemas/plan.schema.json" ]] || {
  echo "FAIL: missing schemas/plan.schema.json" >&2
  exit 1
}

accept() {
  local name="$1" file="$2"
  if ! "$VALIDATE" "$file" >/dev/null 2>&1; then
    echo "FAIL[$name]: valid plan rejected:" >&2
    "$VALIDATE" "$file" >&2 || true
    return 1
  fi
  echo "ok[$name]: accepted"
}

reject() {
  local name="$1" file="$2" needle="$3"
  local out code
  if out="$("$VALIDATE" "$file" 2>&1)"; then
    echo "FAIL[$name]: invalid plan accepted" >&2
    return 1
  else
    code=$?
  fi
  if [[ "$code" -ne 1 ]]; then
    echo "FAIL[$name]: expected exit 1, got $code: $out" >&2
    return 1
  fi
  if ! grep -Fq -- "$needle" <<<"$out"; then
    echo "FAIL[$name]: error did not mention '$needle': $out" >&2
    return 1
  fi
  echo "ok[$name]: rejected"
}

# Two tasks exercise every definition field and a valid acyclic dependency.
cat >"$TMP/valid.json" <<'JSON'
{
  "version": 1,
  "intentions": [
    {
      "id": "I-20261205-0007",
      "origin": "Define the JSON task-plan contract and its validator",
      "branch": "metronome/epic/task-plans"
    }
  ],
  "tasks": [
    {
      "id": "T-20261205-0001",
      "intention": "I-20261205-0007",
      "title": "Define the plan schema",
      "intent": "Describe definitions without carrying runtime state.",
      "files": ["schemas/plan.schema.json"],
      "may_change": ["tests/validate.sh"],
      "unchanged_files": ["tools/validate-task.py"],
      "checks": ["bash tests/validate-plan.sh"],
      "acceptance": ["jsonschema.check_schema accepts the Draft-07 schema"],
      "depends_on": [],
      "questions": [
        {"id": "q1", "text": "Is the plan read-only?", "answer": "yes"}
      ]
    },
    {
      "id": "T-20261205-0002",
      "intention": "I-20261205-0007",
      "title": "Validate plan relationships",
      "intent": "Refuse duplicate ids, broken dependencies and overlapping paths.",
      "files": ["tools/validate-plan.py"],
      "may_change": [],
      "unchanged_files": [],
      "checks": ["python3 tools/validate-plan.py plan.json"],
      "acceptance": ["Every refusal names its task, key or path"],
      "depends_on": ["T-20261205-0001"],
      "questions": []
    }
  ]
}
JSON
accept valid-plan "$TMP/valid.json"

# Mutate one property at a time so each refusal is proved independently.
python3 - "$TMP/valid.json" "$TMP" <<'PY'
import copy
import json
from pathlib import Path
import sys

source = Path(sys.argv[1])
out = Path(sys.argv[2])
with source.open(encoding="utf-8") as handle:
    valid = json.load(handle)


def mutate(name, change):
    plan = copy.deepcopy(valid)
    change(plan)
    with (out / f"{name}.json").open("w", encoding="utf-8") as handle:
        json.dump(plan, handle)


mutate("empty-title", lambda plan: plan["tasks"][0].update(title=""))
mutate("no-files", lambda plan: plan["tasks"][0].update(files=[]))
mutate("no-checks", lambda plan: plan["tasks"][0].update(checks=[]))
mutate(
    "overlapping-path",
    lambda plan: plan["tasks"][0]["may_change"].append(
        plan["tasks"][0]["files"][0]
    ),
)
mutate(
    "duplicate-task-id",
    lambda plan: plan["tasks"][1].update(id=plan["tasks"][0]["id"]),
)
mutate(
    "unknown-dependency",
    lambda plan: plan["tasks"][1].update(depends_on=["T-20261205-9999"]),
)
mutate(
    "dependency-cycle",
    lambda plan: plan["tasks"][0].update(
        depends_on=[plan["tasks"][1]["id"]]
    ),
)
mutate("journal-status", lambda plan: plan["tasks"][0].update(status="ready"))
PY

reject empty-title "$TMP/empty-title.json" "tasks.0.title"
reject no-files "$TMP/no-files.json" "tasks.0.files"
reject no-checks "$TMP/no-checks.json" "tasks.0.checks"
reject overlapping-path "$TMP/overlapping-path.json" "schemas/plan.schema.json"
reject duplicate-task-id "$TMP/duplicate-task-id.json" "T-20261205-0001"
reject unknown-dependency "$TMP/unknown-dependency.json" "T-20261205-9999"
reject dependency-cycle "$TMP/dependency-cycle.json" "dependency cycle"

# Runtime and journal fields stay in state.jsonl and are refused by name.
reject journal-status "$TMP/journal-status.json" "status"

# The command-line contract matches tools/validate-task.py.
code=0
"$VALIDATE" >/dev/null 2>&1 || code=$?
if [[ "$code" -ne 2 ]]; then
  echo "FAIL[usage]: expected exit 2, got $code" >&2
  exit 1
fi
echo "ok[usage]: exit 2"

echo "PASS"
