#!/usr/bin/env bash
# T0 — task JSON contract (REQ-20261114-24).
#
# The qualifier's answer is constrained by schemas/task.schema.json, and
# tools/validate-task.py is the single authority the Lua side calls. This
# validates a real task JSON plus the cases the schema must refuse.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VALIDATE="$ROOT/tools/validate-task.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [[ ! -x "$VALIDATE" ]]; then
  echo "FAIL: validator missing or not executable at $VALIDATE" >&2
  exit 1
fi

[[ -f "$ROOT/schemas/task.schema.json" ]] || { echo "FAIL: missing schemas/task.schema.json" >&2; exit 1; }

accept() {
  local name="$1" file="$2"
  if ! "$VALIDATE" "$file" >/dev/null 2>&1; then
    echo "FAIL[$name]: valid task rejected:" >&2
    "$VALIDATE" "$file" >&2 || true
    return 1
  fi
  echo "ok[$name]: accepted"
}

reject() {
  local name="$1" file="$2" needle="$3"
  local out
  if out="$("$VALIDATE" "$file" 2>&1)"; then
    echo "FAIL[$name]: invalid task accepted" >&2
    return 1
  fi
  if [[ -n "$needle" ]] && ! grep -q "$needle" <<<"$out"; then
    echo "FAIL[$name]: error did not mention '$needle': $out" >&2
    return 1
  fi
  echo "ok[$name]: rejected"
}

# A task shaped exactly like the qualifier projects one.
cat >"$TMP/valid.json" <<'JSON'
{"id":"T-20261114-a3f2","title":"export CSV","intent":"export the invoices","status":"draft","files":["src/export.ts"],"checks":["npm test -- export"],"depends_on":["T-20261113-0001"],"questions":[{"id":"q1","text":"which format?"}]}
JSON
accept valid-task "$TMP/valid.json"

# A quarantined task keeps its status and carries why it is set aside. The
# analyzer writes this object, so the schema must accept it rather than fail a
# task the pipeline deliberately parked.
cat >"$TMP/quarantine.json" <<'JSON'
{"id":"T-20261122-b4c1","title":"wire the importer","status":"qualifying","quarantine":{"reason":"analysis_blocked","rules":["missing_dependency"],"findings":[{"severity":"blocking","rule":"missing_dependency","message":"task T-20261122-b4c1 depends on an unknown task","tasks":["T-20261122-b4c1"]}],"since":"2026-11-22T11:00:00Z"}}
JSON
accept quarantine "$TMP/quarantine.json"

# The quarantine object is closed: a key the runtime does not write inside it is
# a typo, not an extension the panel should silently carry.
cat >"$TMP/quarantine-extra.json" <<'JSON'
{"id":"T-20261122-b4c1","title":"x","status":"qualifying","quarantine":{"reason":"analysis_blocked","blocked_by":"someone"}}
JSON
reject quarantine-extra "$TMP/quarantine-extra.json" "blocked_by"

# acceptance IS a task field: #107 kept it on the task record so the sheet can be
# re-rendered from the task alone, and the schema types it as an array of
# non-empty strings. This case used to demand its rejection — the stale half of
# the drift #107 left behind (« acceptance is not a task field »).
cat >"$TMP/acceptance.json" <<'JSON'
{"id":"T-20261114-a3f2","title":"x","status":"draft","files":["f"],"checks":["c"],"acceptance":["the export matches the CSV spec","the command exits 0"]}
JSON
accept acceptance "$TMP/acceptance.json"

# The task object stays closed at the root: a key the runtime never writes is a
# typo, and the schema must name it rather than reject with a vague error.
cat >"$TMP/acceptance-extra.json" <<'JSON'
{"id":"T-20261114-a3f2","title":"x","status":"draft","files":["f"],"checks":["c"],"acceptance":["works"],"acceptance_rows":3}
JSON
reject acceptance-extra "$TMP/acceptance-extra.json" "acceptance_rows"

# Every acceptance item is a non-empty string: a number is drift on the schema
# and the error must point at the offending index.
cat >"$TMP/acceptance-nonstring.json" <<'JSON'
{"id":"T-20261114-a3f2","title":"x","status":"draft","files":["f"],"checks":["c"],"acceptance":["ok",42]}
JSON
reject acceptance-nonstring "$TMP/acceptance-nonstring.json" "acceptance"

# unchanged_files is the counterpart of files: the files a task touches
# conceptually but must NOT modify. A task carrying it is a valid task.
cat >"$TMP/unchanged.json" <<'JSON'
{"id":"T-20261114-a3f2","title":"x","status":"draft","files":["src/export.ts"],"unchanged_files":["tests/checks_test.lua"],"checks":["c"]}
JSON
accept unchanged-files "$TMP/unchanged.json"

# Every unchanged_files entry is a non-empty string: a number is drift on the
# schema and the error must name the field.
cat >"$TMP/unchanged-nonstring.json" <<'JSON'
{"id":"T-20261114-a3f2","title":"x","status":"draft","files":["f"],"unchanged_files":["ok",42]}
JSON
reject unchanged-files-nonstring "$TMP/unchanged-nonstring.json" "unchanged_files"

# may_change is the third list: the files the branch MAY touch as a
# repercussion (the module's existing test suite, a direct consumer). A task
# carrying it is a valid task.
cat >"$TMP/may-change.json" <<'JSON'
{"id":"T-20261114-a3f2","title":"x","status":"draft","files":["src/export.ts"],"may_change":["tests/export_test.ts"],"checks":["c"]}
JSON
accept may-change "$TMP/may-change.json"

# Every may_change entry is a non-empty string: a number is drift on the schema
# and the error must name the field.
cat >"$TMP/may-change-nonstring.json" <<'JSON'
{"id":"T-20261114-a3f2","title":"x","status":"draft","files":["f"],"may_change":["ok",42]}
JSON
reject may-change-nonstring "$TMP/may-change-nonstring.json" "may_change"

# An id that does not match the pattern is refused.
cat >"$TMP/bad-id.json" <<'JSON'
{"id":"bad","title":"x","status":"draft"}
JSON
reject bad-id "$TMP/bad-id.json" "id"

# A required field is missing.
cat >"$TMP/no-title.json" <<'JSON'
{"id":"T-20261114-a3f2","status":"draft"}
JSON
reject missing-title "$TMP/no-title.json" "title"

# Broken JSON is refused with the parse error.
printf '{"id":' >"$TMP/broken.json"
reject broken-json "$TMP/broken.json" "invalid task JSON"

echo "PASS"
