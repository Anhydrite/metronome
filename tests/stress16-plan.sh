#!/usr/bin/env bash
# Contract check for the 16-task loss stress scenario (T-20261128-0009).
#
# `tests/stress16/plan.json` is the shared data contract between the loss
# verifier (`tests/loss_verify.py`) and the real-run driver. This script proves
# the contract is sound AND that a mutated plan is refused:
#
#   1. the delivered plan satisfies the contract:
#        - a base ref pinned to a concrete name (never the checked-out HEAD,
#          which would make the union diff empty);
#        - exactly 16 tasks, ids T01..T16, all distinct;
#        - one non-empty marker per task, `METRONOME_STRESS_<id>`, all distinct;
#        - every added line of every file carries its task's marker;
#        - every task owns `exclusive/<id>.txt` and no two share one;
#        - at least 3 shared files are each touched by >= 3 different tasks.
#   2. `loss_verify.py` accepts the plan against a throwaway fixture tree that
#      materialises the base (also published under the plan's declared base ref),
#      one branch per task and the union as the final ref. No `--base` override is
#      passed: the verifier must resolve the plan's own base (`markers` and
#      `check` both PASS).
#   3. three mutated plans are refused, each for its precise reason:
#        - a marker erased from every line of a task (the verifier also refuses
#          a fixture built from it, proving the integration is really wired);
#        - a whole task entry duplicated (self-consistent, so only the id
#          uniqueness guard can reject it);
#        - a task with zero files.
#   4. the T0 gate: `check` (the union-of-diffs comparator) really DETECTS the
#      two remaining loss kinds the intent requires, so it cannot silently
#      always PASS. Two copies of the correct fixture are corrupted on purpose:
#        - a shared file replaced by a single task's version  -> overwritten;
#        - a file created by a task removed without `deletes`  -> file-deleted.
#      The plan's own `deletes` field is exercised too: T16 legitimately asks
#      for `shared/obsolete.txt` to disappear, and the correct fixture must
#      still PASS with that file gone.
#
# Everything runs in `mktemp -d`. No protected path (review-rules.md, AGENTS.md,
# .metronome/, config.toml, deploy.md) is read for writing or modified.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLAN="$ROOT/tests/stress16/plan.json"
VERIFY="$ROOT/tests/loss_verify.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

OUTPUT=""
RC=0

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -f "$PLAN" ]] || fail "plan missing at $PLAN"
[[ -f "$VERIFY" ]] || fail "verifier missing at $VERIFY"
command -v python3 >/dev/null || fail "python3 is required"

run_verify() {
  set +e
  OUTPUT="$(python3 "$VERIFY" "$@" 2>&1)"
  RC=$?
  set -e
}

expect_pass() {
  local label="$1"
  shift
  run_verify "$@"
  [[ $RC -eq 0 ]] || fail "$label: expected exit 0, got $RC; output: $OUTPUT"
  grep -qx 'PASS' <<<"$OUTPUT" || fail "$label: expected PASS line; output: $OUTPUT"
}

expect_loss() {
  local label="$1"
  local pattern="$2"
  shift 2
  run_verify "$@"
  [[ $RC -eq 1 ]] || fail "$label: expected exit 1, got $RC; output: $OUTPUT"
  grep -Eq "$pattern" <<<"$OUTPUT" ||
    fail "$label: no line matching /$pattern/; output: $OUTPUT"
  local line
  local shape='^LOSS task=[^ ]+ file=[^ ]+ hunk=[^ ]+:[^ ]+ reason=(absent|overwritten|file-deleted)$'
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    [[ "$line" =~ $shape ]] ||
      fail "$label: malformed LOSS line: $line"
  done <<<"$(grep '^LOSS ' <<<"$OUTPUT" || true)"
}

# ---------------------------------------------------------------------------
# Contract validator (shared by the delivered plan and the mutations)
# ---------------------------------------------------------------------------
cat >"$TMP/validate.py" <<'PY'
import json
import sys
from collections import defaultdict


def die(msg: str) -> None:
    print(f"plan contract violated: {msg}", file=sys.stderr)
    sys.exit(1)


try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        plan = json.load(fh)
except (OSError, ValueError) as exc:
    die(f"unreadable plan: {exc}")

base = plan.get("base")
if not isinstance(base, str) or not base:
    die("plan must pin a non-empty base ref")
if base in {"HEAD", "@"}:
    die(f"base {base!r} is the checked-out tip: the union diff would be empty")

tasks = plan.get("tasks")
if not isinstance(tasks, list):
    die("no tasks list")
if len(tasks) != 16:
    die(f"expected exactly 16 tasks, got {len(tasks)}")

expected_ids = {f"T{i:02d}" for i in range(1, 17)}
ids: list[str] = []
markers: list[str] = []
exclusive_paths: list[str] = []
touches: dict[str, set[str]] = defaultdict(set)

for task in tasks:
    tid = task.get("id")
    if not isinstance(tid, str) or not tid:
        die("task without a non-empty id")
    ids.append(tid)
    if not isinstance(task.get("branch"), str) or not task.get("branch"):
        die(f"{tid}: missing branch")

    marker = task.get("marker")
    if not isinstance(marker, str) or not marker:
        die(f"{tid}: missing non-empty marker")
    if marker != f"METRONOME_STRESS_{tid}":
        die(f"{tid}: marker {marker!r} must be METRONOME_STRESS_{tid}")
    markers.append(marker)

    # `markers` is redundant with `marker`: the verifier reads this list, so it
    # must stay exactly in sync instead of allowing extra undeclared entries.
    declared = task.get("markers")
    if declared != [marker]:
        die(f"{tid}: markers must be exactly [{marker!r}], got {declared!r}")

    files = task.get("files")
    if not isinstance(files, dict) or not files:
        die(f"{tid}: task declares no files")
    for path, lines in files.items():
        if not isinstance(lines, list) or not lines:
            die(f"{tid}: file {path} has no lines")
        for line in lines:
            if not isinstance(line, str) or not line:
                die(f"{tid}: empty line in {path}")
            if marker not in line:
                die(f"{tid}: line without marker in {path}: {line!r}")
        if path.startswith("exclusive/"):
            exclusive_paths.append(path)
        else:
            touches[path].add(tid)

    own_exclusive = f"exclusive/{tid}.txt"
    if own_exclusive not in files:
        die(f"{tid}: missing exclusive file {own_exclusive}")

    deletes = task.get("deletes", [])
    if not isinstance(deletes, list):
        die(f"{tid}: deletes must be a list")
    for path in deletes:
        if not isinstance(path, str) or not path:
            die(f"{tid}: empty path in deletes")
        if path in files:
            die(f"{tid}: {path} is both added and deleted")

if len(set(ids)) != len(ids):
    die(f"duplicate ids: {sorted(ids)}")
if set(ids) != expected_ids:
    die(f"ids must be T01..T16, got {sorted(ids)}")
if len(set(markers)) != len(markers):
    die("duplicate markers")
if len(exclusive_paths) != len(set(exclusive_paths)):
    die("two tasks share the same exclusive file")

shared = {p: ts for p, ts in touches.items() if len(ts) >= 3}
if len(shared) < 3:
    die(
        "need at least 3 shared files touched by >= 3 different tasks, "
        f"got {len(shared)}: {sorted(shared)}"
    )

print(f"contract OK: {len(tasks)} tasks, {len(shared)} shared files")
PY

# ---------------------------------------------------------------------------
# Fixture builder: materialise base + one branch per task + the union as final.
# Prints the base commit sha so the verifier can be pinned to it.
# ---------------------------------------------------------------------------
cat >"$TMP/fixture.py" <<'PY'
import json
import os
import subprocess
import sys

plan_path, repo = sys.argv[1], sys.argv[2]


def git(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    proc = subprocess.run(
        ["git", "-C", repo, *args], capture_output=True, text=True
    )
    if check and proc.returncode != 0:
        raise SystemExit(f"git {' '.join(args)}: {proc.stderr.strip()}")
    return proc


def write(path: str, lines: list[str], append: bool) -> None:
    full = os.path.join(repo, path)
    parent = os.path.dirname(full)
    if parent:
        os.makedirs(parent, exist_ok=True)
    mode = "a" if append and os.path.exists(full) else "w"
    with open(full, mode, encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")


def apply_task(task: dict) -> None:
    for path, lines in task["files"].items():
        write(path, lines, append=True)
    for path in task.get("deletes", []):
        full = os.path.join(repo, path)
        if os.path.exists(full):
            os.remove(full)


with open(plan_path, encoding="utf-8") as fh:
    plan = json.load(fh)

os.makedirs(repo, exist_ok=False)
git("init", "-q")
git("config", "user.email", "stress16@example.invalid")
git("config", "user.name", "Stress16 Fixture")
git("config", "commit.gpgsign", "false")

# Base holds every non-exclusive path with a shared starting line.
base_paths = sorted(
    {
        path
        for task in plan["tasks"]
        for path in task["files"]
        if not path.startswith("exclusive/")
    }
    | {path for task in plan["tasks"] for path in task.get("deletes", [])}
)
for path in base_paths:
    write(path, [f"base {path}"], append=False)
git("add", "-A")
git("commit", "-q", "-m", "base")
base = git("rev-parse", "HEAD").stdout.strip()
# Publish the base under the ref the plan declares, so the verifier resolves
# the plan's own base without any --base override.
git("branch", plan["base"], base)

for task in plan["tasks"]:
    git("checkout", "-q", "-B", task["branch"], base)
    apply_task(task)
    git("add", "-A")
    git("commit", "-q", "-m", task["id"])

git("checkout", "-q", "-B", "final", base)
for task in plan["tasks"]:
    apply_task(task)
git("add", "-A")
git("commit", "-q", "-m", "final union")

print(base)
PY

# ---------------------------------------------------------------------------
# 1. The delivered plan satisfies the contract.
# ---------------------------------------------------------------------------
python3 "$TMP/validate.py" "$PLAN" || fail "delivered plan rejected"

# ---------------------------------------------------------------------------
# 2. The verifier accepts the plan against a correct union fixture.
# ---------------------------------------------------------------------------
FIXTURE="$TMP/fixture"
BASE_REF="$(python3 "$TMP/fixture.py" "$PLAN" "$FIXTURE")"
[[ -n "$BASE_REF" ]] || fail "fixture builder printed no base sha"
# The plan carries its own base ref; it must resolve to the fixture base.
DECLARED_BASE_REF="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["base"])' "$PLAN")"
[[ -n "$DECLARED_BASE_REF" ]] || fail "plan declares no base ref"
DECLARED_BASE="$(git -C "$FIXTURE" rev-parse "$DECLARED_BASE_REF")"
[[ "$DECLARED_BASE" == "$BASE_REF" ]] ||
  fail "declared base $DECLARED_BASE_REF ($DECLARED_BASE) != fixture base ($BASE_REF)"

# No --base override: the verifier must use the plan's declared base.
expect_pass "well-formed plan (markers)" \
  markers --plan "$PLAN" --repo "$FIXTURE" --final final
expect_pass "well-formed plan (check)" \
  check --plan "$PLAN" --repo "$FIXTURE" --final final

# ---------------------------------------------------------------------------
# 3. Mutations must be refused.
# ---------------------------------------------------------------------------
MUT_MARKER="$TMP/mut-marker.json"
MUT_DUP_ID="$TMP/mut-dup-id.json"
MUT_NO_FILES="$TMP/mut-no-files.json"

python3 - "$PLAN" "$MUT_MARKER" "$MUT_DUP_ID" "$MUT_NO_FILES" <<'PY'
import copy
import json
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    plan = json.load(fh)

# (a) Erase the marker from every added line of T03, keeping it declared: the
# contract must reject it, and a fixture built from it must lose the marker.
erased = copy.deepcopy(plan)
task = erased["tasks"][2]
task["files"] = {
    path: [line.replace(task["marker"], "LOST_MARKER") for line in lines]
    for path, lines in task["files"].items()
}
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(erased, fh, indent=2)

# (b) Replace T16 with a full copy of T01's entry. Every per-task check still
# passes (id, marker, markers list, files and exclusive path are all
# self-consistent), so the ONLY reason to refuse is the uniqueness guard on ids.
# Aligning the whole entry is what lets validation reach that guard instead of
# dying earlier on a per-line marker mismatch.
dup = copy.deepcopy(plan)
dup["tasks"][15] = copy.deepcopy(dup["tasks"][0])
with open(sys.argv[3], "w", encoding="utf-8") as fh:
    json.dump(dup, fh, indent=2)

# (c) A task that declares no file at all.
empty = copy.deepcopy(plan)
empty["tasks"][2]["files"] = {}
with open(sys.argv[4], "w", encoding="utf-8") as fh:
    json.dump(empty, fh, indent=2)
PY

expect_refused() {
  local label="$1"
  local plan_file="$2"
  local pattern="$3"
  set +e
  local out
  out="$(python3 "$TMP/validate.py" "$plan_file" 2>&1)"
  local rc=$?
  set -e
  [[ $rc -ne 0 ]] || fail "$label: contract accepted the mutated plan; output: $out"
  [[ $out == *"plan contract violated"* ]] ||
    fail "$label: mutated plan rejected without a reason; output: $out"
  [[ $out == *"$pattern"* ]] ||
    fail "$label: expected refusal mentioning '$pattern'; output: $out"
}

expect_refused "erased marker" "$MUT_MARKER" "line without marker"
expect_refused "duplicate id" "$MUT_DUP_ID" "duplicate ids"
expect_refused "task without files" "$MUT_NO_FILES" "declares no files"

# The verifier itself must refuse the marker-erasure loss, proving the wiring.
FIXTURE_LOSS="$TMP/fixture-marker-loss"
python3 "$TMP/fixture.py" "$MUT_MARKER" "$FIXTURE_LOSS" >/dev/null
expect_loss "erased marker (verifier)" '^LOSS task=T03 ' \
  markers --plan "$MUT_MARKER" --repo "$FIXTURE_LOSS" --final final

# ---------------------------------------------------------------------------
# 4. T0 gate: `check` must DETECT a real loss, not merely accept a good tree.
#
# Each case copies the correct fixture and corrupts only the final base; the
# expected LOSS line proves the comparator actually compares the union of the
# 16 branch diffs to the merged tree instead of always printing PASS.
# ---------------------------------------------------------------------------
FIXTURE_OVERWRITTEN="$TMP/fixture-overwritten"
cp -a "$FIXTURE" "$FIXTURE_OVERWRITTEN"
# A conflict resolved with `--ours`-style overwrite: shared/a.txt becomes
# byte-identical to T01's version, so the hunks of every other sharer are lost.
git -C "$FIXTURE_OVERWRITTEN" checkout -q stress16/T01 -- shared/a.txt
git -C "$FIXTURE_OVERWRITTEN" commit -q -m "overwrite shared/a.txt with T01 only"
expect_loss "overwritten shared hunk (check)" \
  '^LOSS task=T02 file=shared/a\.txt hunk=[^ ]+ reason=overwritten$' \
  check --plan "$PLAN" --repo "$FIXTURE_OVERWRITTEN" --final final

FIXTURE_DELETED="$TMP/fixture-deleted"
cp -a "$FIXTURE" "$FIXTURE_DELETED"
# A file created by T05 vanishes from the merged tree without appearing in any
# task's `deletes` list: that is a loss, not a legitimate deletion.
git -C "$FIXTURE_DELETED" rm -q exclusive/T05.txt
git -C "$FIXTURE_DELETED" commit -q -m "drop T05's exclusive file"
expect_loss "undeclared file deletion (check)" \
  '^LOSS task=T05 file=exclusive/T05\.txt hunk=[^ ]+ reason=file-deleted$' \
  check --plan "$PLAN" --repo "$FIXTURE_DELETED" --final final

# A declared deletion is not a loss: T16 asks for shared/obsolete.txt to go
# away, and the correct fixture (section 2, `check`) deleted it while passing.

echo "PASS: 16-task stress plan contract holds, mutations are refused and real losses are detected"
