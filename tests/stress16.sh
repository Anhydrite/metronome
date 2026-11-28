#!/usr/bin/env bash
# Real 16-task run + simulated-loss control (T-20261128-000a).
#
# Usage:
#   bash tests/stress16.sh [--keep] [--inject-loss <task>]
#
# Order matters: T0 (prove the verifier DETECTS a simulated loss) runs BEFORE
# T1 (the real 16-task run), so the detection premise is established before the
# verifier is applied to the real base.
#
# T0 — negative control, delegated to the verifier's own self-test
#   (`tests/loss-verifier-selftest.sh`, which owns the fixtures and covers every
#   loss kind, including the T16 `deletes` case). It builds a throwaway base,
#   checks the verifier PASSES on it, then injects each loss kind and demands
#   exit 1 with a `LOSS task=... file=... hunk=... reason=...` line. Reusing it
#   keeps a single copy of the detection contract: the two cannot drift.
#   A negative control that PASSES is a harness failure.
#
# T1 — the real 16-task run, on a throwaway environment (`mktemp -d`):
#   1. creates a git repo, a bare remote and a fake `gh` (same conventions as
#      scripts/e2e.sh), with an initial base holding the shared files and their
#      stable anchors, published as `main` and as the plan's `stress16-base`;
#   2. runs tests/e2e/stress_driver.lua through `maki index` with
#      METRONOME_E2E_DRIVER: the driver cuts 16 worktrees/branches from the
#      SAME base through `implement.run`, writes the plan's marked lines,
#      commits, goes through the production merge path (`merge.run`: real
#      rebase onto `origin/main`, real squash merge, real post-merge check) and
#      repairs every conflict with the PRODUCTION repair (`git.reset_hard` onto
#      the fresh base + a new `implement.run` turn), never `--ours`/`--theirs`;
#   3. verifies the FRESH final base — the remote's `main`, never a task branch
#      or a worktree — with tests/loss_verify.py `check`: all 16 markers and the
#      union of every declared branch diff must be present. The branches the
#      verifier diffs are exactly the 16 the driver declared (`BRANCH` lines).
#
# With --inject-loss <task>, a loss is injected on a clone of the real merged
# base and the run exits 1 once the verifier names it. WITHOUT it, the default
# run still injects a loss for a real plan task on a clone of the real base and
# must see it detected: the real-base path is exercised by every run, not only
# by the optional flag.
#
# Exit codes:
#   0  the real run is PASS and every negative control (T0 self-test and the
#      real-base injection) was detected;
#   1  a loss is present (or a negative control was NOT detected, which is a
#      harness failure), or the real run/verification failed.
#
# No protected path (review-rules.md, AGENTS.md, .metronome/, config.toml,
# deploy.md) is created, modified or deleted: everything happens under $TMP.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLAN="$ROOT/tests/stress16/plan.json"
VERIFY="$ROOT/tests/loss_verify.py"
DRIVER="$ROOT/tests/e2e/stress_driver.lua"

KEEP=false
INJECT=""

usage() {
  cat <<EOF
Usage: $0 [--keep] [--inject-loss <task>]

  --keep                 Keep the temporary environment for inspection.
  --inject-loss <task>   After the real pass, inject a loss for <task> on a
                         clone of the remote main and expect the verifier to
                         detect it; exits 1 (a loss is present).
  --help                 Show this help.

Every run injects a loss for a real task on a clone of the real merged base
(T01 unless --inject-loss names another) and requires the verifier to name it.
Without --inject-loss the real run must PASS and the T0 self-test must detect
every simulated loss; then the script exits 0.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --keep) KEEP=true; shift ;;
    --inject-loss)
      [[ $# -ge 2 ]] || { echo "error: --inject-loss needs a task id" >&2; exit 2; }
      INJECT="$2"
      shift 2
      ;;
    --help|-h) usage; exit 0 ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

ok() {
  echo "ok[$*]"
}

[[ -f "$PLAN" ]] || fail "plan missing at $PLAN"
[[ -f "$VERIFY" ]] || fail "verifier missing at $VERIFY"
[[ -f "$DRIVER" ]] || fail "driver missing at $DRIVER"
command -v python3 >/dev/null || fail "python3 is required"
command -v git >/dev/null || fail "git is required"

TMP="$(mktemp -d)"
cleanup() {
  if [[ "$KEEP" == true ]]; then
    echo "kept: $TMP"
  else
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

# A stable, parsable LOSS line. The reason token is not enumerated here: any
# correctly reported cause (absent, overwritten, file-deleted, or a future one)
# is accepted by the shape; the T0 controls assert the exact reason they target.
LOSS_SHAPE='^LOSS task=[^ ]+ file=[^ ]+ hunk=[^ ]+:[^ ]+ reason=[a-z][a-z-]*$'

# Run the verifier and expose its output in $OUT / exit code in $RC.
run_verify() {
  local plan="$1"
  local repo="$2"
  local final="${3:-main}"
  set +e
  OUT="$(python3 "$VERIFY" check --plan "$plan" --repo "$repo" --final "$final" 2>&1)"
  RC=$?
  set -e
}

# ---------------------------------------------------------------------------
# T0 FIRST: prove the verifier detects a simulated loss before it is applied to
# the real run. The fixtures and the loss kinds live in ONE place --
# tests/loss-verifier-selftest.sh -- which covers more loss kinds than this
# harness needs (including the T16 `deletes` case), so two copies of the
# detection contract cannot drift apart.
# ---------------------------------------------------------------------------
SELFTEST="$ROOT/tests/loss-verifier-selftest.sh"
[[ -f "$SELFTEST" ]] || fail "T0: verifier self-test missing at $SELFTEST"
bash "$SELFTEST" || fail "T0: the verifier self-test did not prove loss detection"
ok "T0: verifier self-test detects every simulated loss"

# ---------------------------------------------------------------------------
# T1: the real 16-task run.
# ---------------------------------------------------------------------------
STRESS_DIR="$TMP/stress16"
STRESS_REPO="$STRESS_DIR/repo"
STRESS_REMOTE="$STRESS_DIR/remote.git"
STRESS_STATE="$STRESS_DIR/state"
STRESS_TASKS="$STRESS_DIR/tasks"
STRESS_WORKTREES="$STRESS_DIR/worktrees"
STRESS_RESULT="$STRESS_DIR/result.txt"
STRESS_BIN="$STRESS_DIR/bin"
STRESS_GH_DIR="$STRESS_DIR/gh-state"

mkdir -p "$STRESS_DIR" "$STRESS_STATE" "$STRESS_TASKS" \
  "$STRESS_WORKTREES" "$STRESS_BIN" "$STRESS_GH_DIR"

# Paths relative to the throwaway environment only: no protected path is touched.
SHARED_FILES=(shared/a.txt shared/b.txt shared/c.txt shared/obsolete.txt)

# Fake `gh`: create prints a fresh PR URL, view reports the live state, merge
# really pushes HEAD:main (real merge into the remote base) and marks the PR
# merged. Per-PR markers, so 16 successive merges each see their own state.
cat >"$STRESS_BIN/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-} ${2:-}"
ref="${3:-}"
number="${ref##*/}"
number="${number%%[!0-9]*}"
case "$cmd" in
  "pr create")
    n=0
    [[ -f "${STRESS_GH_DIR:?}/counter" ]] && n="$(cat "$STRESS_GH_DIR/counter")"
    n=$((n + 1))
    printf '%s\n' "$n" >"$STRESS_GH_DIR/counter"
    echo "https://github.com/example/stress16/pull/$n"
    ;;
  "pr view")
    [[ -z "$number" ]] && number="0"
    merged="OPEN"
    [[ -f "$STRESS_GH_DIR/merged-$number" ]] && merged="MERGED"
    echo "{\"number\":$number,\"url\":\"https://github.com/example/stress16/pull/$number\",\"state\":\"$merged\",\"mergeable\":\"MERGEABLE\",\"baseRefName\":\"main\"}"
    ;;
  "pr merge")
    git push origin HEAD:main >/dev/null
    touch "$STRESS_GH_DIR/merged-$number"
    ;;
  *)
    exit 0
    ;;
esac
GH
chmod +x "$STRESS_BIN/gh"

git init -q -b main "$STRESS_REPO"
git -C "$STRESS_REPO" config user.email "stress16@example.invalid"
git -C "$STRESS_REPO" config user.name "Stress16"
git -C "$STRESS_REPO" config commit.gpgsign false
for path in "${SHARED_FILES[@]}"; do
  mkdir -p "$STRESS_REPO/$(dirname "$path")"
  printf 'base %s\n' "$path" >"$STRESS_REPO/$path"
done
git -C "$STRESS_REPO" add -A
git -C "$STRESS_REPO" commit -q -m "chore: stress16 base"
# The plan pins this exact ref: every task branch is cut from the same base.
git -C "$STRESS_REPO" branch stress16-base

git init -q --bare "$STRESS_REMOTE"
git -C "$STRESS_REMOTE" symbolic-ref HEAD refs/heads/main
git -C "$STRESS_REPO" remote add origin "$STRESS_REMOTE"
git -C "$STRESS_REPO" push -q -u origin main
git -C "$STRESS_REPO" push -q origin stress16-base

export STRESS_PLAN="$PLAN"
export STRESS_REPO STRESS_REMOTE STRESS_STATE STRESS_TASKS STRESS_WORKTREES
export STRESS_RESULT STRESS_GH_DIR
export STRESS_BASE="stress16-base"
export STRESS_REMOTE_NAME="origin"
export PATH="$STRESS_BIN:$PATH"
export METRONOME_E2E_DRIVER="$DRIVER"
# Keep the driver's error file out of the user's real state directory.
export XDG_STATE_HOME="$STRESS_DIR/xdg"
STRESS_ERRFILE="$XDG_STATE_HOME/maki/metronome-e2e-error.txt"
rm -f "$STRESS_ERRFILE" "$STRESS_RESULT"

echo "Metronome stress16"
echo "  repo:   $STRESS_REPO"
echo "  remote: $STRESS_REMOTE"
echo ""

(cd "$ROOT" && maki --trust index "$ROOT/README.md" >/dev/null 2>&1) || true

if [[ -f "$STRESS_ERRFILE" ]]; then
  echo "FAIL: the stress16 driver could not run:" >&2
  cat "$STRESS_ERRFILE" >&2
  exit 1
fi

if [[ ! -f "$STRESS_RESULT" ]]; then
  fail "the stress16 driver produced no result at $STRESS_RESULT"
fi

cat "$STRESS_RESULT"

if grep -q '^FAIL' "$STRESS_RESULT"; then
  fail "at least one stress16 driver step failed"
fi
grep -qx 'PASS' "$STRESS_RESULT" || fail "the stress16 driver did not finish with PASS"

# The driver declares the branch of every task (`BRANCH <id> <branch>`). Those
# declarations must be EXACTLY the plan's branches: the verifier diffs the
# plan's branches against the fresh base, so a drift between what the driver
# did and what the plan says would audit the wrong set. tests/loss_verify.py
# takes no branch-list flag, so the check is the declaration equality, and the
# verifier then reads the plan itself.
python3 - "$PLAN" "$STRESS_RESULT" <<'PY' \
  || fail "BRANCH declarations do not match the plan"
import json
import sys

plan_path, result_path = sys.argv[1:3]
plan = json.load(open(plan_path, encoding="utf-8"))
expected = {t["id"]: t["branch"] for t in plan["tasks"]}
seen = {}
with open(result_path, encoding="utf-8") as fh:
    for line in fh:
        if line.startswith("BRANCH "):
            _, tid, branch = line.split()
            seen[tid] = branch
if seen != expected:
    print(f"BRANCH mismatch: {seen} != {expected}", file=sys.stderr)
    sys.exit(1)
PY
ok "driver: 16 declared worktrees/branches, 16 real merges, 16 real post-merge checks"

# Verify the FRESH final base: the remote's main, not a branch or worktree, and
# the union of the 16 declared branches (declared == plan, just proven).
OUT=""
RC=0
run_verify "$PLAN" "$STRESS_REMOTE" main
[[ $RC -eq 0 ]] || fail "verifier rejected the real merged base: $OUT"
grep -qx 'PASS' <<<"$OUT" || fail "verifier printed no PASS: $OUT"
ok "verifier: remote main holds all 16 markers and the union of the 16 declared branches"

# The good base must not contain a single LOSS line.
! grep -q '^LOSS ' <<<"$OUT" || fail "verifier printed LOSS on the real base: $OUT"

# ---------------------------------------------------------------------------
# Post-run control: inject a loss on a clone of the real merged base and require
# the verifier to catch it, naming the task, the file and the hunk. This runs on
# EVERY pass (T01 unless --inject-loss names another task), so the real-base
# path is never left unexercised.
# ---------------------------------------------------------------------------
inject_and_check() {
  local task="$1"
  local clone="$TMP/inject-$task"

  git clone -q "$STRESS_REMOTE" "$clone"
  # A clone does NOT inherit the source repo's local config, so the identity
  # must be set here: without it `git commit` aborts with "Author identity
  # unknown" on any machine without a global git identity, and the harness would
  # die before the verifier ever ran.
  git -C "$clone" config user.email "stress16@example.invalid"
  git -C "$clone" config user.name "Stress16"
  git -C "$clone" config commit.gpgsign false
  # A plain clone only has origin/* refs; the verifier reads the task branches
  # and the plan base by name, so materialise them locally.
  local ref
  while IFS= read -r ref; do
    [[ "$ref" == "HEAD" ]] && continue
    git -C "$clone" branch -f "$ref" "origin/$ref" >/dev/null 2>&1 || true
  done < <(git -C "$clone" for-each-ref --format='%(refname:strip=3)' refs/remotes/origin/)
  git -C "$clone" checkout -q main

  local removed
  removed="$(python3 - "$PLAN" "$clone" "$task" <<'PY'
import json
import os
import sys

plan = json.load(open(sys.argv[1], encoding="utf-8"))
repo = sys.argv[2]
wanted = sys.argv[3]
task = next((t for t in plan["tasks"] if t["id"] == wanted), None)
if task is None:
    print(f"unknown task {wanted}", file=sys.stderr)
    sys.exit(2)
marker = task["marker"]
removed = 0
for path in task["files"]:
    full = os.path.join(repo, path)
    if not os.path.exists(full):
        continue
    with open(full, encoding="utf-8") as fh:
        lines = fh.readlines()
    kept = [line for line in lines if marker not in line]
    removed += len(lines) - len(kept)
    with open(full, "w", encoding="utf-8") as fh:
        fh.writelines(kept)
if removed == 0:
    print(f"nothing removed for {wanted}", file=sys.stderr)
    sys.exit(3)
print(removed)
PY
  )"
  [[ -n "$removed" && "$removed" != "0" ]] \
    || fail "negative control for $task: no marker line could be removed"

  git -C "$clone" add -A
  git -C "$clone" commit -q -m "test: inject intentional loss for $task"

  run_verify "$PLAN" "$clone" main
  # A negative control that PASSES is a harness failure: the verifier failed to
  # see a known loss.
  [[ $RC -eq 1 ]] || fail "negative control for $task: expected exit 1, got $RC; output: $OUT"
  grep -Eq "^LOSS task=${task} file=[^ ]+ hunk=[^ ]+:[^ ]+ reason=[a-z][a-z-]*$" \
    <<<"$OUT" \
    || fail "negative control for $task: no LOSS line naming task, file and hunk; output: $OUT"

  local line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    [[ "$line" =~ $LOSS_SHAPE ]] || fail "negative control for $task: malformed LOSS line: $line"
  done <<<"$(grep '^LOSS ' <<<"$OUT" || true)"

  ok "negative-control: $task loss detected ($(grep -c '^LOSS ' <<<"$OUT") LOSS line(s))"
}

# Every pass proves the verifier sees a loss on the FRESH real base, not only on
# the synthetic T0 fixture. Without --inject-loss the probe task is T01; the run
# still exits 0 because the real base itself is loss-free and the probe is a
# private clone.
inject_and_check "${INJECT:-T01}"

if [[ -n "$INJECT" ]]; then
  echo "LOSS injected for $INJECT was detected: the verifier fails as required" >&2
  exit 1
fi

echo ""
echo "PASS: T0 self-test proven, real 16-task run is loss-free, real-base control detected"
