#!/usr/bin/env bash
# e2e-stress.sh — Deterministic 16-task parallel stress harness.
#
# Usage:
#   ./scripts/e2e-stress.sh [--tasks N] [--timeout SECS] [--keep] [--help]
#
# What it does:
#   1. creates a throwaway git repository whose green base comes from
#      tests/e2e/stress_fixture.lua, a bare remote and a fake `gh` that journals
#      every `pr create` / `pr merge`, records the real pushed state and pushes
#      the branch to `main`;
#   2. generates a config with project.max_parallel = 16,
#      max_parallel_qualifiers = 4, auto_merge = true, auto_deploy = true and
#      [deploy] confirm = false;
#   3. runs tests/e2e/stress_driver.lua inside maki's Lua host: N intentions
#      (20 to 60 files each, at least four sharing the same files), scheduled
#      under the bound, driven to merged/deployed, conflicts repaired without a
#      human, then judged by tests/e2e/stress_assert.lua;
#   4. exits non-zero with `FAIL: TASK <id>: <cause>` when anything deviates.
#
# Model turns are scripted: no model is called and the run costs nothing (q1);
# a real model run is a separate, manually budgeted proof.
#
# `--keep` leaves the temporary directory in place for inspection.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEEP=false
TASKS=16
TIMEOUT=300

usage() {
  cat <<EOF
Usage: $0 [--tasks N] [--timeout SECS] [--keep] [--help]

  --tasks N       Number of intentions to run (1..16, default 16).
  --timeout SECS  Bound for the WHOLE harness, base phase and run
                  phase together (default 300).
  --keep          Keep the temporary repository for inspection.
  --help          Show this help.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tasks)
      [[ $# -ge 2 ]] || { echo "error: --tasks needs a value" >&2; exit 2; }
      TASKS="$2"
      shift 2
      ;;
    --timeout)
      [[ $# -ge 2 ]] || { echo "error: --timeout needs a value" >&2; exit 2; }
      TIMEOUT="$2"
      shift 2
      ;;
    --keep) KEEP=true; shift ;;
    --help|-h) usage; exit 0 ;;
    *)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[[ "$TASKS" =~ ^[0-9]+$ ]] && (( TASKS >= 1 && TASKS <= 16 )) || {
  echo "error: --tasks must be an integer between 1 and 16" >&2
  exit 2
}
[[ "$TIMEOUT" =~ ^[0-9]+$ ]] && (( TIMEOUT >= 1 )) || {
  echo "error: --timeout must be a positive integer" >&2
  exit 2
}

# The single wall clock the whole harness shares: `run_driver` draws each phase's
# bound from what is left of it.
DEADLINE=$(( SECONDS + TIMEOUT ))

TMP="$(mktemp -d)"
cleanup() {
  if [[ "$KEEP" == true ]]; then
    echo "kept: $TMP"
  else
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

E2E_DIR="$TMP/e2e"
E2E_REPO="$E2E_DIR/repo"
E2E_REMOTE="$E2E_DIR/remote.git"
E2E_STATE="$E2E_DIR/state"
E2E_TASKS="$E2E_DIR/tasks"
E2E_WORKTREES="$E2E_DIR/worktrees"
E2E_RUNS="$E2E_DIR/runs"
E2E_CONFIG="$E2E_DIR/config.toml"
E2E_RESULT="$E2E_DIR/result.txt"
E2E_GH_STATE="$E2E_DIR/gh-state"
E2E_GH_PR_LOG="$E2E_DIR/gh-prs.log"
E2E_GH_CALL_LOG="$E2E_DIR/gh-calls.log"
# The driver reports load/compile failures through maki's state dir. Pin
# XDG_STATE_HOME inside the throwaway dir so two concurrent runs (or a stale
# error from another harness) can never read or delete each other's file.
XDG_STATE_HOME="$E2E_DIR/state-home"
E2E_ERRFILE="$XDG_STATE_HOME/maki/metronome-e2e-error.txt"

mkdir -p "$E2E_DIR/bin" "$E2E_STATE" "$E2E_TASKS" "$E2E_WORKTREES" "$E2E_RUNS" \
  "$E2E_GH_STATE" "$XDG_STATE_HOME/maki"
: >"$E2E_GH_PR_LOG"
: >"$E2E_GH_CALL_LOG"

# Fake `gh`: the task id is the worktree directory name; every PR gets a real
# number, its state is persisted and `pr merge` really pushes HEAD to main.
cat >"$E2E_DIR/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-} ${2:-}"
state_dir="${E2E_GH_STATE:?}"
pr_log="${E2E_GH_PR_LOG:?}"
call_log="${E2E_GH_CALL_LOG:?}"
mkdir -p "$state_dir"

# `pr create` is called concurrently by every task, so the PR number and the
# task id it is bound to must be allocated under one lock. Without it two
# processes read the same `next`, reuse a number and overwrite `$n.task`, which
# mis-attributes the merge journal and makes the run fail nondeterministically.
lock=""
release_lock() {
  if [[ -n "$lock" ]]; then
    rmdir "$lock" 2>/dev/null || true
    lock=""
  fi
}
trap release_lock EXIT

case "$cmd" in
  "pr create")
    task="$(basename "$PWD")"
    tries=0
    while ! mkdir "$state_dir/lock" 2>/dev/null; do
      tries=$((tries + 1))
      if (( tries > 5000 )); then
        echo "fake gh: timed out waiting for the PR number lock" >&2
        exit 1
      fi
      sleep 0.01
    done
    lock="$state_dir/lock"
    n="$(cat "$state_dir/next" 2>/dev/null || echo 1)"
    echo $((n + 1)) >"$state_dir/next"
    # Persist number and owner together, atomically, before releasing the lock.
    printf '%s' "$task" >"$state_dir/$n.task.tmp"
    printf 'OPEN' >"$state_dir/$n.state"
    mv -f "$state_dir/$n.task.tmp" "$state_dir/$n.task"
    release_lock
    echo "pr create $task #$n" >>"$call_log"
    echo "https://github.com/example/stress/pull/$n"
    ;;
  "pr view")
    ref="${3:-}"
    n="$(printf '%s' "$ref" | grep -oE '[0-9]+$' || true)"
    [[ -n "$n" ]] || { echo "cannot read a PR number from '$ref'" >&2; exit 1; }
    st="$(cat "$state_dir/$n.state" 2>/dev/null || echo OPEN)"
    if [[ "$st" == "MERGED" ]]; then state=MERGED; else state=OPEN; fi
    printf '{"number":%s,"url":"https://github.com/example/stress/pull/%s","state":"%s","mergeable":"MERGEABLE","baseRefName":"main"}\n' \
      "$n" "$n" "$state"
    ;;
  "pr merge")
    ref="${3:-}"
    n="$(printf '%s' "$ref" | grep -oE '[0-9]+$' || true)"
    [[ -n "$n" ]] || { echo "cannot read a PR number from '$ref'" >&2; exit 1; }
    task="$(cat "$state_dir/$n.task" 2>/dev/null || basename "$PWD")"
    git push origin HEAD:main >/dev/null
    printf 'MERGED' >"$state_dir/$n.state"
    echo "pr merge $task #$n MERGED" >>"$call_log"
    echo "pr #$n $task MERGED" >>"$pr_log"
    ;;
  *)
    exit 0
    ;;
esac
GH
chmod +x "$E2E_DIR/bin/gh"

# Repository skeleton: `git init` here, the fixture writes the green base.
git init -q -b main "$E2E_REPO"
git -C "$E2E_REPO" config user.email "stress@example.com"
git -C "$E2E_REPO" config user.name "Stress"

export E2E_DIR E2E_REPO E2E_STATE E2E_TASKS E2E_WORKTREES E2E_RUNS
export E2E_CONFIG E2E_RESULT E2E_GH_STATE E2E_GH_PR_LOG E2E_GH_CALL_LOG
export XDG_STATE_HOME
export E2E_STRESS_ROOT="$ROOT"
export E2E_STRESS_TASKS="$TASKS"
export METRONOME_E2E_DRIVER="$ROOT/tests/e2e/stress_driver.lua"
export PATH="$E2E_DIR/bin:$PATH"

run_driver() {
  local phase="$1"
  # One wall clock for the WHOLE harness: the base phase and the run phase draw
  # from the same `--timeout` budget, so no hardcoded per-phase bound can make
  # the total exceed it. Two seconds are reserved for the grace kill and the
  # post-phase assertions below.
  local left=$(( DEADLINE - SECONDS ))
  local bound=$(( left > 2 ? left - 2 : left ))
  if (( bound < 1 )); then
    echo "FAIL: TASK (global): the ${TIMEOUT}s timeout ran out before the $phase phase" >&2
    exit 1
  fi
  export E2E_STRESS_PHASE="$phase"
  export E2E_STRESS_TIMEOUT="$bound"
  # `exec` keeps the pid: the driver reads this file as its own pid, so the
  # orphan check can tell a leftover child from the harness itself.
  local pidfile="$E2E_DIR/maki.pid"
  rm -f "$pidfile"
  export E2E_STRESS_PIDFILE="$pidfile"
  rm -f "$E2E_ERRFILE" "$E2E_RESULT"
  # `maki index` exits non-zero for reasons unrelated to plugins, so the
  # driver's result file is the judge, not the exit code -- except for the hard
  # wall-clock bound below, which must never pass silently.
  local rc=0
  (cd "$ROOT" && timeout --kill-after=1 "$bound" \
    sh -c 'printf "%s" "$$" >"$1"; shift; exec "$@"' sh "$pidfile" \
    maki --trust index "$ROOT/README.md" >/dev/null 2>&1) || rc=$?
  if [[ "$rc" -eq 124 || "$rc" -eq 137 ]]; then
    echo "FAIL: TASK (global): the $phase phase exceeded its ${bound}s bound" >&2
    exit 1
  fi
  if [[ -f "$E2E_ERRFILE" ]]; then
    echo "FAIL: the stress driver could not run ($phase):" >&2
    cat "$E2E_ERRFILE" >&2
    exit 1
  fi
  if [[ ! -f "$E2E_RESULT" ]]; then
    echo "FAIL: the stress driver produced no result for phase $phase" >&2
    exit 1
  fi
}

echo "Metronome stress end-to-end"
echo "  repo:    $E2E_REPO"
echo "  remote:  $E2E_REMOTE"
echo "  state:   $E2E_STATE"
echo "  tasks:   $TASKS"
echo "  timeout: ${TIMEOUT}s"
echo ""

# 1. Green base from the fixture. The shell commits and pushes it; the green
#    check is run here, before any task exists.
run_driver base
if ! grep -q '^BASE$' "$E2E_RESULT"; then
  echo "FAIL: the base phase did not write the fixture tree" >&2
  cat "$E2E_RESULT" >&2
  exit 1
fi

cat >"$E2E_REPO/deploy.md" <<'MD'
# Deploy

1. Confirm the merged base is green.
2. Report the deployed revision.
MD
cat >"$E2E_REPO/review-rules.md" <<'MD'
# Review rules

- The base check script must stay green.
- A task only writes the files it declares.
MD

git -C "$E2E_REPO" add -A
git -C "$E2E_REPO" commit -q -m "chore: green stress base"
if ! (cd "$E2E_REPO" && sh check.sh >/dev/null); then
  echo "FAIL: the fixture base is not green before the run" >&2
  exit 1
fi
echo "ok[base]: the fixture base is green"

git init -q --bare "$E2E_REMOTE"
git -C "$E2E_REPO" remote add origin "$E2E_REMOTE"
git -C "$E2E_REPO" push -q -u origin main

# 2. Config: the shipped template, pointed at the throwaway repo, with the
#    stress bounds and unattended deploy the task sheet requires.
sed -e "s|/absolute/path/to/your/repo|$E2E_REPO|" \
  -e 's|base_ref = "master"|base_ref = "main"|' \
  -e 's|^max_parallel = 2$|max_parallel = 16|' \
  -e 's|^max_parallel_qualifiers = 4$|max_parallel_qualifiers = 4|' \
  -e 's|^auto_merge = false$|auto_merge = true|' \
  -e 's|^auto_deploy = false$|auto_deploy = true|' \
  -e 's|^confirm = true$|confirm = false|' \
  "$ROOT/templates/config.toml" >"$E2E_CONFIG"

for expected in \
  'max_parallel = 16' \
  'max_parallel_qualifiers = 4' \
  'auto_merge = true' \
  'auto_deploy = true' \
  'confirm = false'; do
  if ! grep -qF "$expected" "$E2E_CONFIG"; then
    echo "FAIL: generated config is missing '$expected'" >&2
    exit 1
  fi
done
echo "ok[config]: max_parallel=16, qualifiers=4, unattended merge/deploy"

# 3. Run the stress driver and judge its result file.
run_driver run
cat "$E2E_RESULT"

if grep -q '^FAIL' "$E2E_RESULT"; then
  echo "FAIL: the stress run deviated (see the FAIL line above)" >&2
  exit 1
fi
if ! grep -q '^PASS$' "$E2E_RESULT"; then
  echo "FAIL: the stress driver did not finish" >&2
  exit 1
fi

# 4. The final base must carry every task's own files AND the full union of
#    every deliberately shared file. The driver judged those facts through
#    `origin/main` and wrote one expectation per row; each row is re-checked
#    here against the bare remote, so the proof is the pushed tree itself and
#    not a driver-side claim. A repair that dropped a previously merged task's
#    bytes leaves a missing file or a missing marker, and fails by task id.
expect="$E2E_DIR/base-expect.tsv"
[[ -s "$expect" ]] || {
  echo "FAIL: the driver wrote no final-base expectations" >&2
  exit 1
}
private_rows=0
shared_rows=0
while IFS=$'\t' read -r kind id path; do
  [[ -n "${kind:-}" ]] || continue
  if ! content="$(git --git-dir="$E2E_REMOTE" show "main:$path" 2>/dev/null)"; then
    echo "FAIL: TASK $id: missing from the remote main: $path" >&2
    exit 1
  fi
  case "$kind" in
    shared)
      if ! grep -qF "written by $id" <<<"$content"; then
        echo "FAIL: TASK $id: the remote main lost this task's bytes in the shared file $path" >&2
        exit 1
      fi
      shared_rows=$((shared_rows + 1))
      ;;
    private)
      if ! grep -qF "owned by $id" <<<"$content"; then
        echo "FAIL: TASK $id: the remote main does not carry this task's bytes in $path" >&2
        exit 1
      fi
      private_rows=$((private_rows + 1))
      ;;
    *)
      echo "FAIL: TASK $id: unknown final-base expectation '$kind'" >&2
      exit 1
      ;;
  esac
done <"$expect"
if (( private_rows == 0 || shared_rows == 0 )); then
  echo "FAIL: the final-base expectations cover no private and/or no shared file" >&2
  exit 1
fi
# Count distinct merged tasks and distinct PR numbers as well as raw lines: the
# same task listed twice, or two tasks sharing one number, must not pass.
merged_prs="$(grep -c ' MERGED$' "$E2E_GH_PR_LOG" || true)"
merged_tasks="$(awk '$NF == "MERGED" { print $3 }' "$E2E_GH_PR_LOG" | sort -u | wc -l | tr -d ' ')"
merged_numbers="$(grep -oE '#[0-9]+' "$E2E_GH_PR_LOG" | sort -u | wc -l | tr -d ' ')"
if [[ "$merged_prs" -lt "$TASKS" ]]; then
  echo "FAIL: the fake gh logged $merged_prs merged PRs, expected at least $TASKS" >&2
  exit 1
fi
if [[ "$merged_tasks" -lt "$TASKS" ]]; then
  echo "FAIL: the fake gh merged $merged_tasks distinct tasks, expected at least $TASKS" >&2
  exit 1
fi
if [[ "$merged_numbers" -lt "$TASKS" ]]; then
  echo "FAIL: the fake gh merged $merged_numbers distinct PR numbers, expected at least $TASKS" >&2
  exit 1
fi
echo "ok[remote]: $private_rows private files and $shared_rows shared-file markers verified on the remote main"
echo "ok[remote]: $merged_tasks merged tasks / $merged_numbers distinct PRs landed on the remote main"

echo "PASS"
