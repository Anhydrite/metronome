#!/usr/bin/env bash
# e2e-engine.sh — One end-to-end delivery on a throwaway repository.
#
# Usage:
#   ./scripts/e2e-engine.sh [--keep] [--help]
#
# What it does, in order, with the real `metronome` binary:
#   1. creates a throwaway repo, a bare remote and a fake `gh`;
#   2. plans two tasks in `.metronome/plan.json` and runs one turn for each with
#      a scripted backend standing in for the model -- one stays inside its
#      declared file, one drifts;
#   3. judges the annexes: the conforming task is `done`, the drifting one is
#      `blocked` and its progress names the file it was told not to touch;
#   4. delivers the green task: push, pull request, merge, and the remote's base
#      branch must carry the change;
#   5. proves one agent gets one tmux session, through `tick`.
#
# Nothing here needs a model, a network or a provider quota: the backend is a
# shell script, which is exactly what a scripted turn is. What is real is the
# plan, the worktree, the checks, the convergence, the diff and the push.
#
# `--keep` leaves the temporary directory in place for inspection.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/engine/target/debug/metronome"
KEEP=false

for arg in "$@"; do
  case "$arg" in
    --keep) KEEP=true ;;
    --help|-h) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

PASS=0
ok() { PASS=$((PASS + 1)); echo "ok[$*]"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

if [[ ! -x "$BIN" ]]; then
  ( cd "$ROOT/engine" && cargo build --quiet ) || fail "cannot build the engine"
fi

TMP="$(mktemp -d)"
cleanup() {
  if [[ "$KEEP" == true ]]; then echo "kept: $TMP"; else rm -rf "$TMP"; fi
}
trap cleanup EXIT

GIT=(git -c user.name=e2e -c user.email=e2e@example.com)
REMOTE="$TMP/remote.git"
REPO="$TMP/repo"
STATE="$TMP/state"
PLAN="$REPO/.metronome/plan.json"
GHLOG="$TMP/gh.log"

git init -q --bare -b main "$REMOTE"
mkdir -p "$REPO/.metronome"
git -C "$REPO" init -q -b main
printf 'one\n' > "$REPO/a.txt"
printf 'one\n' > "$REPO/b.txt"
"${GIT[@]}" -C "$REPO" add -A
"${GIT[@]}" -C "$REPO" commit -q -m "the base"
git -C "$REPO" remote add origin "$REMOTE"
git -C "$REPO" push -q origin main
mkdir -p "$STATE"

# The fake `gh`: it logs every call, prints a URL for `pr create`, and its
# `pr merge` is an honest squash -- the task branch becomes the remote's base.
cat > "$TMP/gh.sh" <<'GH'
#!/bin/sh
set -eu
echo "gh $*" >> "$GHLOG"
case "$2" in
  create) echo "https://example.invalid/pull/$(date +%s)" ;;
  merge) git push -q origin HEAD:main ;;
esac
GH
chmod +x "$TMP/gh.sh"
export GHLOG

# Two tasks: one that stays inside its file, one that wanders out of it.
cat > "$PLAN" <<'JSON'
{
  "version": 1,
  "base_ref": "main",
  "epics": [{"id": "E-e2e-0001", "title": "a delivery that never needs a model"}],
  "tasks": [
    {
      "id": "T-e2e-0001",
      "title": "the conforming turn",
      "epic": "E-e2e-0001",
      "files": ["a.txt"],
      "acceptance": ["a.txt says two"],
      "checks": ["grep -qx two a.txt"],
      "role": "implementer"
    },
    {
      "id": "T-e2e-0002",
      "title": "the turn that drifts",
      "epic": "E-e2e-0001",
      "files": ["b.txt"],
      "unchanged_files": ["a.txt"],
      "acceptance": ["b.txt says two"],
      "checks": ["grep -qx two b.txt"],
      "role": "implementer"
    }
  ]
}
JSON

"$BIN" plan check "$PLAN" >/dev/null || fail "plan check refused the e2e plan"
ok plan-check

# The scripted backend: reads the prompt, answers the task it is given, and
# commits -- which is the contract `run` gives any backend, model or not.
cat > "$TMP/agent.sh" <<'AGENT'
#!/bin/sh
set -eu
prompt="$(cat)"
if printf '%s' "$prompt" | grep -q 'T-e2e-0002'; then
  # A green check, a clean exit, and a file the plan forbids.
  echo two > b.txt
  echo two >> a.txt
else
  echo two > a.txt
fi
git -c user.name=agent -c user.email=agent@example.com commit -q -am "the turn"
AGENT
chmod +x "$TMP/agent.sh"

"$BIN" run --plan "$PLAN" --state-dir "$STATE" --task T-e2e-0001 --role implementer \
  --command "$TMP/agent.sh" --repo "$REPO" --base-ref main >/dev/null 2>&1 \
  || fail "run failed on the conforming task"
"$BIN" run --plan "$PLAN" --state-dir "$STATE" --task T-e2e-0002 --role implementer \
  --command "$TMP/agent.sh" --repo "$REPO" --base-ref main >/dev/null 2>&1 \
  || fail "run failed on the drifting task"
ok turns-ran

"$BIN" board --plan "$PLAN" --state-dir "$STATE" --json > "$TMP/board.json"
python3 - "$TMP/board.json" <<'PY' || exit 1
import json, sys
board = json.load(open(sys.argv[1]))
rows = {row["task"]: row for row in board["rows"]}
green, drift = rows["T-e2e-0001"], rows["T-e2e-0002"]
assert green["phase"] == "done", green
assert drift["phase"] == "blocked", drift
progress = drift.get("progress") or ""
assert "must not change but did: a.txt" in progress, progress
assert "outside the plan" not in progress, progress
PY
ok board-names-the-drift

# The hand-check the same verdict on demand: converged for one, diverged for the
# other, with the file named.
"$BIN" converge check --plan "$PLAN" --state-dir "$STATE" --task T-e2e-0001 --repo "$REPO" --base-ref main \
  | grep -q '^converged' || fail "the conforming task did not converge"
"$BIN" converge check --plan "$PLAN" --state-dir "$STATE" --task T-e2e-0002 --repo "$REPO" --base-ref main \
  > "$TMP/drift.out" 2>&1 && fail "the drifting task converged"
grep -q 'must not change but did: a.txt' "$TMP/drift.out" || fail "converge check did not name the drift"
ok converge-on-demand

# Delivery: the green task goes out, the blocked one is refused.
"$BIN" tick --plan "$PLAN" --state-dir "$STATE" --repo "$REPO" --base-ref main \
  --gh "$TMP/gh.sh" --deliver-merge --dry-run >/dev/null || fail "tick refused the plan"
# A rehearsal that pushes is not a rehearsal: the dry run above must have left the
# green task undelivered, or the real pass below proves nothing.
python3 - "$STATE" <<'PY' || exit 1
import json, os, sys
path = os.path.join(sys.argv[1], "agents", "T-e2e-0001.json")
assert not json.load(open(path)).get("pr"), "a dry run delivered a task"
PY
[[ -s "$GHLOG" ]] && fail "a dry run called gh"
"$BIN" tick --plan "$PLAN" --state-dir "$STATE" --repo "$REPO" --base-ref main \
  --gh "$TMP/gh.sh" --deliver-merge > "$TMP/tick.out" 2>&1 || fail "the delivery pass failed"
grep -q 'deliver T-e2e-0001 pr=.*merged=true' "$TMP/tick.out" || fail "the green task was not delivered: $(cat "$TMP/tick.out")"
grep -q 'T-e2e-0002' "$TMP/tick.out" && grep -q 'deliver T-e2e-0002' "$TMP/tick.out" \
  && fail "the blocked task was delivered"
ok delivered-through-gh

# The delivery is real: the remote's base branch carries the turn.
git --git-dir "$REMOTE" show main:a.txt | grep -qx two \
  || fail "the remote's main does not carry a.txt from the task branch"
grep -q 'pr create' "$GHLOG" || fail "gh was never asked for a pull request"
grep -q 'pr merge' "$GHLOG" || fail "gh was never asked to merge"
ok remote-carries-the-change

# One agent, one tmux session: `tick` starts a session, and the session leaves its
# annex behind. `serve` is what the session runs, so its own turn is the same
# `run` path proven above.
if command -v tmux >/dev/null; then
  # A backend that reads its prompt and writes nothing: the session must still be
  # started, run one turn, and leave its annex -- never a nested quote, which a
  # session command string cannot survive.
  printf '#!/bin/sh\ncat >/dev/null\n' > "$TMP/quiet.sh"
  chmod +x "$TMP/quiet.sh"
  python3 - "$PLAN" <<'PY'
import json, sys
plan = json.load(open(sys.argv[1]))
plan["tasks"].append({
    "id": "T-e2e-0003",
    "title": "one agent, one session",
    "epic": "E-e2e-0001",
    "files": ["b.txt"],
    "acceptance": ["b.txt says two"],
    "checks": ["grep -qx two b.txt"],
    "role": "implementer",
})
json.dump(plan, open(sys.argv[1], "w"), indent=2)
PY
  "$BIN" tick --plan "$PLAN" --state-dir "$STATE" --repo "$REPO" --base-ref main \
    --command "$TMP/quiet.sh" > "$TMP/spawn.out" 2>&1 || fail "tick could not start a session"
  grep -q 'start T-e2e-0003 in metronome/T-e2e-0003' "$TMP/spawn.out" \
    || fail "tick did not start the task in its own session: $(cat "$TMP/spawn.out")"
  tmux ls -F '#S' | grep -qx 'metronome/T-e2e-0003' || fail "the tmux session is not there"
  # Let the session finish its turn, then read the phase it left behind.
  for _ in $(seq 1 30); do
    phase="$(python3 - "$STATE" <<'PY'
import json, os, sys
path = os.path.join(sys.argv[1], "agents", "T-e2e-0003.json")
if not os.path.exists(path):
    print("absent")
else:
    print(json.load(open(path)).get("phase", "absent"))
PY
)"
    [[ "$phase" == blocked || "$phase" == done ]] && break
    sleep 0.2
  done
  tmux kill-session -t 'metronome/T-e2e-0003' 2>/dev/null || true
  [[ "$phase" == "done" || "$phase" == "blocked" ]] \
    || fail "the session never left a verdict in its annex (phase=$phase)"
  ok one-agent-one-session
else
  echo "skip[one-agent-one-session] tmux is not installed"
fi

echo "PASS: the engine delivers end to end ($PASS assertions)"
