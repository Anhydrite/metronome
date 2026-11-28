#!/usr/bin/env bash
# T-20261128-0011 — the stress harness must not be complacent.
#
# The e2e stress harness spends its whole time proving a green run. This test
# proves the other half of the contract: a real deviation makes the harness exit
# non-zero, prints no PASS, and names the exact task and the exact cause. It
# drives the real harness (scripts/e2e-stress.sh) at a reduced scale, `--tasks 4`,
# so it stays bounded in CI while exercising the very same judgement code as the
# full 16-task run.
#
# Two fault families are covered:
#   1. a task that does not reach a merged terminal status, injected through
#      E2E_STRESS_FAULT on a precise task id;
#   2. a global invariant violation, a git residue simulated by leaving a
#      REBASE_HEAD marker in the throwaway repository's .git while the run is in
#      flight.
#
# The cause reported in each case must not be generic: it names the status, the
# file and the invariant at fault. And the same harness, with no fault injected,
# must still print PASS — otherwise the failure path proves nothing.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HARNESS="$ROOT/scripts/e2e-stress.sh"
TASKS=4
BOUND=180
WORK="$(mktemp -d)"

cleanup() {
  # A watcher still polling must never outlive the test.
  local pid
  for pid in $(jobs -p 2>/dev/null); do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

ok() {
  echo "ok[$*]"
}

[[ -f "$HARNESS" ]] || fail "$HARNESS is missing"
command -v timeout >/dev/null 2>&1 || fail "timeout(1) is required to bound the harness"
command -v find >/dev/null 2>&1 || fail "find(1) is required to simulate the git residue"

# Run the real harness once. The command word is passed explicitly so a caller
# can prepend `env` (a fault) or its own TMPDIR. The harness's own `--timeout`
# bounds the run; the outer `timeout` is only a belt-and-braces guard against a
# hung process. Output goes to the log; the exit code is printed on stdout.
run_harness() {
  local log="$1"
  shift
  local rc=0
  (cd "$ROOT" && timeout 300 "$@") >"$log" 2>&1 || rc=$?
  printf '%s' "$rc"
}

# Poll until the harness has created its throwaway repository, then leave a git
# residue marker in its .git. The harness's own `git status` is not affected by
# REBASE_HEAD, so the run proceeds normally and only the final residue invariant
# sees the marker — exactly the defect this family must catch.
watch_residue() {
  local tmp="$1" flag="$2" stop="$3"
  while [[ ! -f "$stop" ]]; do
    local gitdir
    gitdir="$(find "$tmp" -maxdepth 4 -type d -path '*/e2e/repo/.git' -print -quit 2>/dev/null)"
    if [[ -n "$gitdir" ]]; then
      : >"$gitdir/REBASE_HEAD"
      : >"$flag"
      return 0
    fi
    sleep 0.02
  done
}

# --- No fault: the same path must still be green ------------------------------

green_log="$WORK/green.log"
green_rc="$(run_harness "$green_log" bash "$HARNESS" --tasks "$TASKS" --timeout "$BOUND")"
if [[ "$green_rc" -ne 0 ]]; then
  tail -n 5 "$green_log" >&2 || true
  fail "the harness exited $green_rc with no fault injected"
fi
if ! grep -qx 'PASS' "$green_log"; then
  tail -n 5 "$green_log" >&2 || true
  fail "the harness printed no PASS with no fault injected"
fi
if grep -q '^FAIL' "$green_log"; then
  fail "the harness printed a FAIL line with no fault injected"
fi
ok "no-fault: exit 0 and PASS at --tasks $TASKS"

# The task ids are deterministic per seed but belong to the harness, so read
# them from the green run instead of duplicating the fixture's hashing here.
ids=()
while IFS= read -r id; do
  [[ -n "$id" ]] && ids+=("$id")
done < <(sed -n 's/^TASK \(T-[0-9]\{8\}-[a-z0-9]\{4\}\) .*/\1/p' "$green_log" | sort -u)
(( ${#ids[@]} >= 2 )) \
  || fail "the green run named ${#ids[@]} task id(s), expected at least 2 to fault one"
ok "no-fault: $TASKS tasks reported by id (${ids[*]})"

# --- Family 1: a task does not reach a merged terminal status ------------------

fault_id="${ids[0]}"
fault_cause='task did not reach a merged terminal status: state.jsonl reports "failed"'
fault_value="$fault_id:$fault_cause"
fault_log="$WORK/fault.log"
fault_rc="$(run_harness "$fault_log" \
  env E2E_STRESS_FAULT="$fault_value" \
  bash "$HARNESS" --tasks "$TASKS" --timeout "$BOUND")"

[[ "$fault_rc" -ne 0 ]] \
  || fail "an injected fault on $fault_id exited 0 instead of non-zero"
if grep -qx 'PASS' "$fault_log"; then
  fail "an injected fault on $fault_id still printed PASS"
fi
fault_line="$(grep -m1 -F "FAIL: TASK $fault_id: " "$fault_log" || true)"
[[ -n "$fault_line" ]] \
  || fail "no 'FAIL: TASK $fault_id: <cause>' line for the injected fault"
[[ "$fault_line" == "FAIL: TASK $fault_id: "* ]] \
  || fail "the fault line does not start with 'FAIL: TASK $fault_id: ': $fault_line"
[[ "$fault_line" == *"$fault_cause"* ]] \
  || fail "the fault line does not carry the injected cause: $fault_line"
# Not generic: it must name the status, not merely "injected fault".
[[ "$fault_line" == *"status"* ]] \
  || fail "the fault cause is generic (no status named): $fault_line"
[[ "$fault_line" != "FAIL: TASK $fault_id: injected fault" ]] \
  || fail "the fault cause is the bare default: $fault_line"
ok "task-fault: exit $fault_rc, no PASS, named $fault_id and its status"

# --- Family 2: a global invariant violation (simulated git residue) ------------

residue_tmp="$WORK/residue-tmp"
residue_flag="$WORK/residue-created"
residue_stop="$WORK/residue-stop"
mkdir -p "$residue_tmp"
watch_residue "$residue_tmp" "$residue_flag" "$residue_stop" &
watcher=$!

residue_log="$WORK/residue.log"
residue_rc="$(run_harness "$residue_log" \
  env TMPDIR="$residue_tmp" \
  bash "$HARNESS" --tasks "$TASKS" --timeout "$BOUND")"

: >"$residue_stop"
kill "$watcher" 2>/dev/null || true
wait "$watcher" 2>/dev/null || true

[[ -f "$residue_flag" ]] \
  || fail "test setup failed: could not inject REBASE_HEAD into the harness repository"
[[ "$residue_rc" -ne 0 ]] \
  || fail "a simulated git residue exited 0 instead of non-zero"
if grep -qx 'PASS' "$residue_log"; then
  fail "a simulated git residue still printed PASS"
fi
residue_line="$(grep -m1 -F 'FAIL: TASK (global): ' "$residue_log" || true)"
[[ -n "$residue_line" ]] \
  || fail "no 'FAIL: TASK (global): <cause>' line for the simulated git residue"
[[ "$residue_line" == "FAIL: TASK (global): git residue present: REBASE_HEAD"* ]] \
  || fail "the residue line does not name the invariant and the file: $residue_line"
ok "git-residue: exit $residue_rc, no PASS, named the REBASE_HEAD residue"

echo "PASS"
