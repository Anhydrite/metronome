#!/usr/bin/env bash
# retry-proof.sh — Fail when a task ends `failed` without any automatic retry.
#
# Usage:
#   tests/retry-proof.sh <state.jsonl>
#   tests/retry-proof.sh --self-test
#   tests/retry-proof.sh --help
#
# The guard reads a journal (one JSON event per line) and, for every task whose
# last recorded status is `failed`, requires at least one trace of an automatic
# retry for that task written after its first failure. A task that finishes
# failed with no retry attempted is exactly the "stuck on a human" incident this
# proof exists to catch, so it is named together with its last cause and the
# run is turned red.
#
# A retry is proven by either of the two shapes the production code emits:
#   * the `automatic retry:` note `pipeline.tick`/`runtime` append before
#     scheduling the attempt; or
#   * a `failed -> running` status transition, which is the runtime's own
#     resume: the scheduled retry job moves the task back to `running` through
#     the legal edge. Keying only on the note would report a real production
#     retry as a silent failure whenever the note shape drifts or the note
#     could not be written.
# Reading both means the guard stays honest on a real journal, whatever the
# dispatch authority that carried the retry.
#
# A task that exhausted its bounded retries is *not* a violation: it did have a
# retry attempted, and that trace proves it. Only the silent failure is a
# violation.
#
# `--self-test` proves both verdicts on synthetic journals, in a temporary
# directory, without touching the repository's own state.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

usage() {
  cat <<EOF
Usage: $0 <state.jsonl>
       $0 --self-test

  <state.jsonl>  Verify a journal: every task ending 'failed' must carry an
                 automatic-retry trace written after its first failure (an
                 'automatic retry:' note, or a 'failed -> running' move).
  --self-test    Prove the passing and failing verdicts on synthetic journals.
  --help         Show this help.
EOF
}

# Verify one journal. Prints the verdict; exits non-zero naming every violation
# (task id and last cause) on stderr. Exit 3 means the journal itself is missing
# — a caller mistake, not a retry violation.
verify() {
  local journal="$1"
  if [[ ! -f "$journal" ]]; then
    echo "retry-proof: journal not found: $journal" >&2
    return 3
  fi
  python3 - "$journal" <<'PY'
import json
import sys

path = sys.argv[1]

status = {}          # task id -> last recorded status
last_cause = {}      # task id -> last typed cause or failure reason seen
first_failed = {}    # task id -> line index of the first `failed` status
retries = {}         # task id -> line indices proving a retry was attempted

with open(path, encoding="utf-8") as fh:
    for index, line in enumerate(fh):
        line = line.strip()
        if not line:
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            # A torn tail is dropped by the journal's own replay; do the same.
            continue
        if not isinstance(event, dict):
            continue
        task_id = event.get("task_id")
        if not isinstance(task_id, str) or not task_id:
            continue
        kind = event.get("kind")

        if kind == "status":
            new_status = event.get("status")
            if isinstance(new_status, str):
                # The runtime's own retry resumes a failed task through the
                # legal `failed -> running` edge. The move is the proof the
                # retry really ran, whether or not the accompanying note was
                # written, so it counts beside the note shape below.
                if new_status == "running" and status.get(task_id) == "failed":
                    retries.setdefault(task_id, []).append(index)
                status[task_id] = new_status
                if new_status == "failed":
                    first_failed.setdefault(task_id, index)
                    reason = event.get("reason")
                    if isinstance(reason, str) and reason.strip():
                        last_cause[task_id] = reason.strip()
        elif kind == "field":
            fields = event.get("fields")
            if isinstance(fields, dict):
                failure = fields.get("failure")
                if isinstance(failure, dict):
                    cause = failure.get("cause")
                    message = failure.get("message")
                    if isinstance(cause, str) and cause.strip():
                        last_cause[task_id] = cause.strip()
                    elif isinstance(message, str) and message.strip():
                        last_cause[task_id] = message.strip()
        elif kind == "note":
            text = event.get("text")
            if isinstance(text, str) and text.startswith("automatic retry:"):
                retries.setdefault(task_id, []).append(index)

violations = []
for task_id, final_status in sorted(status.items()):
    if final_status != "failed":
        continue
    failed_at = first_failed.get(task_id)
    retried = bool(retries.get(task_id)) and (
        any(index > failed_at for index in retries[task_id])
        if failed_at is not None
        else True
    )
    if not retried:
        violations.append((task_id, last_cause.get(task_id, "unknown")))

if violations:
    for task_id, cause in violations:
        print(
            f"retry-proof: task {task_id} ended failed without an automatic retry "
            f"(last cause: {cause})",
            file=sys.stderr,
        )
    sys.exit(1)

print(f"retry-proof: ok ({len(status)} task(s) checked)")
PY
}

# --self-test ----------------------------------------------------------------

self_test() {
  local tmp
  tmp="$(mktemp -d)"

  local good="$tmp/good.jsonl"
  local prod="$tmp/prod.jsonl"
  local bad="$tmp/bad.jsonl"
  local stale="$tmp/stale.jsonl"

  # A task that ends failed but whose failure was followed by an automatic
  # retry attempt: the guard must pass (the retry really was tried).
  cat >"$good" <<'JSON'
{"kind":"status","task_id":"T-GOOD","status":"running","at":"2026-01-01T00:00:00Z"}
{"kind":"field","task_id":"T-GOOD","fields":{"failure":{"cause":"network","message":"connection reset"}},"at":"2026-01-01T00:00:01Z"}
{"kind":"status","task_id":"T-GOOD","status":"failed","reason":"network: connection reset","at":"2026-01-01T00:00:01Z"}
{"kind":"status","task_id":"T-OTHER","status":"deployed","at":"2026-01-01T00:00:02Z"}
{"kind":"note","task_id":"T-GOOD","text":"automatic retry: cause=network attempt=1/3 delay=30s phase=implement","at":"2026-01-01T00:00:31Z"}
JSON

  # A production-shaped journal: the runtime journaled no note here, it only
  # moved the failed task back to `running` through the legal edge. That move is
  # the retry, and the guard must accept it instead of crying wolf.
  cat >"$prod" <<'JSON'
{"kind":"status","task_id":"T-PROD","status":"running","at":"2026-01-01T00:00:00Z"}
{"kind":"status","task_id":"T-PROD","status":"failed","reason":"network: connection reset","at":"2026-01-01T00:00:01Z"}
{"kind":"status","task_id":"T-PROD","status":"running","at":"2026-01-01T00:00:31Z"}
{"kind":"status","task_id":"T-PROD","status":"failed","reason":"network: connection reset","at":"2026-01-01T00:01:01Z"}
{"kind":"status","task_id":"T-DEPLOYED","status":"deployed","at":"2026-01-01T00:01:02Z"}
JSON

  # A task that ends failed with no retry at all: the guard must fail, naming
  # the task and its last cause.
  cat >"$bad" <<'JSON'
{"kind":"status","task_id":"T-BAD","status":"running","at":"2026-01-01T00:00:00Z"}
{"kind":"field","task_id":"T-BAD","fields":{"failure":{"cause":"auth","message":"bad credentials"}},"at":"2026-01-01T00:00:01Z"}
{"kind":"status","task_id":"T-BAD","status":"failed","reason":"auth: bad credentials","at":"2026-01-01T00:00:01Z"}
{"kind":"status","task_id":"T-OK","status":"deployed","at":"2026-01-01T00:00:02Z"}
JSON

  # A retry note that predates the failure proves nothing: the guard must still
  # fail, because no retry followed the failure.
  cat >"$stale" <<'JSON'
{"kind":"note","task_id":"T-STALE","text":"automatic retry: cause=network attempt=1/3 delay=30s phase=implement","at":"2026-01-01T00:00:00Z"}
{"kind":"status","task_id":"T-STALE","status":"running","at":"2026-01-01T00:00:05Z"}
{"kind":"field","task_id":"T-STALE","fields":{"failure":{"cause":"checks_failed","message":"checks failed"}},"at":"2026-01-01T00:00:06Z"}
{"kind":"status","task_id":"T-STALE","status":"failed","reason":"checks_failed: checks failed","at":"2026-01-01T00:00:06Z"}
JSON

  local failures=0

  if verify "$good" >/dev/null 2>"$tmp/good.err"; then
    echo "ok[self-test]: a retried failure passes"
  else
    echo "FAIL[self-test]: a retried failure was rejected" >&2
    cat "$tmp/good.err" >&2
    failures=$((failures + 1))
  fi

  if verify "$prod" >/dev/null 2>"$tmp/prod.err"; then
    echo "ok[self-test]: a failed->running retry move counts as a retry"
  else
    echo "FAIL[self-test]: a runtime retry with no note was rejected" >&2
    cat "$tmp/prod.err" >&2
    failures=$((failures + 1))
  fi

  local bad_rc=0
  verify "$bad" >/dev/null 2>"$tmp/bad.err" || bad_rc=$?
  if [[ "$bad_rc" -ne 0 ]] \
    && grep -q 'T-BAD' "$tmp/bad.err" \
    && grep -q 'auth' "$tmp/bad.err"; then
    echo "ok[self-test]: an unrecovered failure names the task and its cause"
  else
    echo "FAIL[self-test]: an unrecovered failure was not reported (rc=$bad_rc)" >&2
    cat "$tmp/bad.err" >&2
    failures=$((failures + 1))
  fi

  local stale_rc=0
  verify "$stale" >/dev/null 2>"$tmp/stale.err" || stale_rc=$?
  if [[ "$stale_rc" -ne 0 ]] && grep -q 'T-STALE' "$tmp/stale.err"; then
    echo "ok[self-test]: a stale retry note does not vouch for the failure"
  else
    echo "FAIL[self-test]: a pre-failure retry note was accepted (rc=$stale_rc)" >&2
    cat "$tmp/stale.err" >&2
    failures=$((failures + 1))
  fi

  if [[ "$failures" -ne 0 ]]; then
    rm -rf "$tmp"
    echo "FAIL: $failures self-test assertion(s) failed" >&2
    return 1
  fi
  rm -rf "$tmp"
  echo "PASS: retry-proof self-test"
}

main() {
  case "${1:-}" in
    ""|-h|--help)
      usage
      [[ -n "${1:-}" ]] && exit 0 || exit 2
      ;;
    --self-test)
      self_test
      ;;
    -*)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      verify "$1"
      ;;
  esac
}

main "$@"
