#!/usr/bin/env bash
# T0 — proves tests/loss_verify.py DETECTS a simulated loss before any real run.
#
# The stress test is only trustworthy if the verifier that audits it has been
# proven to fail on a known loss. This self-test builds a throwaway git repo
# (one base, two task branches, one shared file, one exclusive file per branch)
# and checks five cases:
#
#   (a) correct union                         -> PASS
#   (b) a marker line removed                 -> exit 1, reason=absent
#   (c) shared file replaced by one branch    -> exit 1, reason=overwritten
#   (d) a created file deleted                -> exit 1, reason=file-deleted
#   (e) deletion explicitly declared          -> PASS
#   (f) an untouched base file deleted        -> exit 1, reason=file-deleted
#   (g) a duplicate added line lost           -> exit 1, reason=absent
#   (h) a marker that only pre-exists in base -> exit 1, reason=absent
#   (i) a PRE-EXISTING base file deleted and declared by one task -> PASS
#       (the other task never touched it and must not be blamed for the loss)
#
# Everything lives in `mktemp -d`: no protected path (review-rules.md, AGENTS.md,
# .metronome/, config.toml, deploy.md) is read for writing or modified.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERIFY="$ROOT/tests/loss_verify.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

REPO="$TMP/repo"
PLAN="$TMP/plan.json"
PLAN_GHOST="$TMP/plan-ghost.json"
OUTPUT=""
RC=0

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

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

[[ -f "$VERIFY" ]] || fail "verifier missing at $VERIFY"
command -v python3 >/dev/null || fail "python3 is required"

# ---------------------------------------------------------------------------
# Throwaway repository
# ---------------------------------------------------------------------------
git init -q "$REPO"
git -C "$REPO" config user.email "loss@example.invalid"
git -C "$REPO" config user.name "Loss Verifier"
git -C "$REPO" config commit.gpgsign false
git -C "$REPO" symbolic-ref HEAD refs/heads/main

printf 'base\n' >"$REPO/base.txt"
printf 'base shared\n' >"$REPO/shared.txt"
# A base file no task branch touches: deleting it must still be a loss (f).
printf 'only base\n' >"$REPO/only-base.txt"
# A base file that already contains the ghost marker used by case (h).
printf 'MARKER_GHOST\n' >"$REPO/trap.txt"
# A base file no task branch modifies, deleted on purpose by task A (case i).
# Because no task branch touches it, both branches still carry the base version.
printf 'legacy base\n' >"$REPO/legacy.txt"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m "base"
BASE="$(git -C "$REPO" rev-parse HEAD)"

branch_from_main() { git -C "$REPO" checkout -q main && git -C "$REPO" checkout -q -b "$1"; }
commit_all() { git -C "$REPO" add -A && git -C "$REPO" commit -q -m "$1"; }

# Task A: creates a.txt and gone.txt (a non-marker file it may later delete),
# creates dup.txt with two identical non-marker lines, adds a line to the
# shared file.
branch_from_main task-a
printf 'A created\nMARKER_A\n' >"$REPO/a.txt"
printf 'A scratch\n' >"$REPO/gone.txt"
printf 'dup\ndup\n' >"$REPO/dup.txt"
printf 'base shared\nMARKER_A_SHARED\n' >"$REPO/shared.txt"
commit_all "task a"

# Task B: creates b.txt, adds another line to the same shared file.
branch_from_main task-b
printf 'B created\nMARKER_B\n' >"$REPO/b.txt"
printf 'base shared\nMARKER_B_SHARED\n' >"$REPO/shared.txt"
commit_all "task b"

write_union() {
  printf 'A created\nMARKER_A\n' >"$REPO/a.txt"
  printf 'A scratch\n' >"$REPO/gone.txt"
  printf 'dup\ndup\n' >"$REPO/dup.txt"
  printf 'B created\nMARKER_B\n' >"$REPO/b.txt"
  printf 'base shared\nMARKER_A_SHARED\nMARKER_B_SHARED\n' >"$REPO/shared.txt"
}

# (a) final base holds the correct union.
branch_from_main final-ok
write_union
commit_all "final ok"

# (b) one marker line was dropped from an exclusive file.
branch_from_main final-absent
write_union
printf 'B created\n' >"$REPO/b.txt"
commit_all "final absent"

# (c) the shared file was replaced by task A's version only.
branch_from_main final-overwritten
write_union
printf 'base shared\nMARKER_A_SHARED\n' >"$REPO/shared.txt"
commit_all "final overwritten"

# (d) a file created by task A disappeared without being declared.
branch_from_main final-deleted
write_union
rm -f "$REPO/a.txt"
commit_all "final file deleted"

# (e) gone.txt (created by task A) is deleted, and the plan explicitly declares
# that deletion for task A.
branch_from_main final-declared
write_union
rm -f "$REPO/gone.txt"
commit_all "final declared delete"

# (f) only-base.txt exists in the base, no task branch touches it, yet the final
# base deletes it: an undeclared deletion must still be caught.
branch_from_main final-base-deleted
write_union
rm -f "$REPO/only-base.txt"
commit_all "final removes an untouched base file"

# (i) legacy.txt is a PRE-EXISTING base file that task A explicitly deletes and
# declares in `deletes`; task B never touches it and still carries the base
# version on its branch. The correct final base lacks the file, which must not be
# reported as a loss for task B (regression guard: this used to print
# `LOSS task=T-B file=legacy.txt ... reason=file-deleted`).
branch_from_main final-declared-base
write_union
rm -f "$REPO/legacy.txt"
commit_all "final removes a base file declared by task A"

# (g) task A added two identical non-marker lines to dup.txt; the final base
# keeps only one, so a duplicate hunk was lost.
branch_from_main final-dup
write_union
printf 'dup\n' >"$REPO/dup.txt"
commit_all "final drops a duplicate line"

cat >"$PLAN" <<JSON
{
  "base": "$BASE",
  "tasks": [
    {
      "id": "T-A",
      "branch": "task-a",
      "markers": [
        {"marker": "MARKER_A", "file": "a.txt"},
        {"marker": "MARKER_A_SHARED", "file": "shared.txt"}
      ],
      "deletes": ["gone.txt", "legacy.txt"]
    },
    {
      "id": "T-B",
      "branch": "task-b",
      "markers": [
        {"marker": "MARKER_B", "file": "b.txt"},
        {"marker": "MARKER_B_SHARED", "file": "shared.txt"}
      ],
      "deletes": []
    }
  ]
}
JSON

# (h) a plan that declares a marker living in a file the base already contains:
# the marker pre-exists in the base but is never ADDED by any task.
python3 - "$PLAN" "$PLAN_GHOST" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    plan = json.load(fh)
plan["tasks"][0]["markers"].append({"marker": "MARKER_GHOST", "file": "trap.txt"})
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(plan, fh)
PY


# ---------------------------------------------------------------------------
# (a) correct union -> PASS
# ---------------------------------------------------------------------------
expect_pass "(a) correct union" check --repo "$REPO" --plan "$PLAN" --final final-ok
expect_pass "(a) markers" markers --repo "$REPO" --plan "$PLAN" --final final-ok

# ---------------------------------------------------------------------------
# (b) marker line removed -> absent
# ---------------------------------------------------------------------------
expect_loss "(b) removed marker (check)" \
  "^LOSS task=T-B file=b\\.txt hunk=MARKER_B:b\\.txt reason=absent$" \
  check --repo "$REPO" --plan "$PLAN" --final final-absent
expect_loss "(b) removed marker (markers)" \
  "^LOSS task=T-B file=b\\.txt hunk=MARKER_B:b\\.txt reason=absent$" \
  markers --repo "$REPO" --plan "$PLAN" --final final-absent

# ---------------------------------------------------------------------------
# (c) shared file overwritten by a single task -> names the OTHER task
# ---------------------------------------------------------------------------
expect_loss "(c) overwritten shared file" \
  "^LOSS task=T-B file=shared\\.txt hunk=[^ ]+:shared\\.txt reason=overwritten$" \
  check --repo "$REPO" --plan "$PLAN" --final final-overwritten

# ---------------------------------------------------------------------------
# (d) created file deleted without declaration -> file-deleted
# ---------------------------------------------------------------------------
expect_loss "(d) created file deleted" \
  "^LOSS task=T-A file=a\\.txt hunk=[^ ]+:a\\.txt reason=file-deleted$" \
  check --repo "$REPO" --plan "$PLAN" --final final-deleted

# ---------------------------------------------------------------------------
# (e) deletion explicitly declared in `deletes` -> PASS
# ---------------------------------------------------------------------------
expect_pass "(e) declared deletion" check --repo "$REPO" --plan "$PLAN" --final final-declared

# ---------------------------------------------------------------------------
# (f) an untouched base file deleted -> file-deleted (no branch touched it)
# ---------------------------------------------------------------------------
expect_loss "(f) untouched base file deleted" \
  "^LOSS task=T-[AB] file=only-base\\.txt hunk=[^ ]+:only-base\\.txt reason=file-deleted$" \
  check --repo "$REPO" --plan "$PLAN" --final final-base-deleted

# ---------------------------------------------------------------------------
# (g) a duplicate added line lost -> absent (multiplicity, not mere presence)
# ---------------------------------------------------------------------------
expect_loss "(g) duplicate line lost" \
  "^LOSS task=T-A file=dup\\.txt hunk=dup:dup\\.txt reason=absent$" \
  check --repo "$REPO" --plan "$PLAN" --final final-dup

# ---------------------------------------------------------------------------
# (h) a marker that only pre-exists in the base cannot mask its absence
# ---------------------------------------------------------------------------
expect_loss "(h) pre-existing marker does not mask a loss" \
  "^LOSS task=T-A file=trap\\.txt hunk=MARKER_GHOST:trap\\.txt reason=absent$" \
  markers --repo "$REPO" --plan "$PLAN_GHOST" --final final-ok

# ---------------------------------------------------------------------------
# (i) a pre-existing base file deleted and declared by task A -> PASS: task B,
# which never touched it, must not be blamed for the legitimate deletion.
# ---------------------------------------------------------------------------
expect_pass "(i) declared deletion of a pre-existing base file" \
  check --repo "$REPO" --plan "$PLAN" --final final-declared-base
! grep -q '^LOSS ' <<<"$OUTPUT" ||
  fail "(i) declared base deletion reported as loss: $OUTPUT"

echo "PASS: loss verifier detects absent, overwritten and file-deleted losses"
