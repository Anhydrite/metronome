#!/usr/bin/env bash
# e2e.sh — One end-to-end scenario on a throwaway repository.
#
# Usage:
#   ./scripts/e2e.sh [--keep] [--help]
#
# The plugin is no longer the engine. It is a view and a set of human controls
# over the CLI: `metronome tick` decides what starts, waits, retries or is dead;
# `board --json` says where every task stands; `send` wakes a parked session;
# the newest turn log is what a reader tails. This scenario runs the real Lua
# adapter modules against a throwaway repository and a scripted `metronome`
# binary, then judges the commands each tool issued and the plan it wrote.
#
# What it does:
#   1. creates a throwaway git repository with `.metronome/config.toml`, a bare
#      remote and a scripted `metronome` that implements the CLI surface;
#   2. runs tests/e2e/driver.lua inside maki's Lua host: submit writes a plan and
#      calls `plan check` then `tick`; status reads `board --json`; logs tails a
#      turn log; proceed ticks; retry sends then ticks; answer writes the plan;
#   3. judges the driver's result, the engine call log and the plan on disk.
#
# `--keep` leaves the temporary directory in place for inspection.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KEEP=false

usage() {
  cat <<EOF
Usage: $0 [--keep] [--help]

  --keep   Keep the temporary repository for inspection.
  --help   Show this help.
EOF
}

for arg in "$@"; do
  case "$arg" in
    --keep) KEEP=true ;;
    --help|-h) usage; exit 0 ;;
    *)
      echo "error: unknown option: $arg" >&2
      usage >&2
      exit 2
      ;;
  esac
done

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
E2E_RESULT="$E2E_DIR/result.txt"
E2E_ENGINE_LOG="$E2E_DIR/engine.log"
E2E_CONFIG="$E2E_REPO/.metronome/config.toml"
E2E_ERRFILE="${XDG_STATE_HOME:-$HOME/.local/state}/maki/metronome-e2e-error.txt"

mkdir -p "$E2E_DIR/bin" "$E2E_STATE" "$E2E_REPO/.metronome"

# A scripted `metronome`: it logs every call, validates the plan, starts the
# work by writing the annexes a real tick writes, reports the board as JSON,
# and queues a `send` message. It never decides anything the plugin could
# second-guess: the adapter only forwards and reads.
cat >"$E2E_DIR/bin/metronome" <<'ENGINE'
#!/usr/bin/env python3
import json, os, sys

log = os.environ.get("E2E_ENGINE_LOG")
if log:
    with open(log, "a", encoding="utf-8") as handle:
        handle.write(" ".join(sys.argv[1:]) + "\n")

args = sys.argv[1:]
command = args[0] if args else ""

def flag(name, default=None):
    for index, value in enumerate(args):
        if value == "--" + name:
            return args[index + 1] if index + 1 < len(args) else "true"
        if value.startswith("--" + name + "="):
            return value.split("=", 1)[1]
    return default

def load_plan(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)

def agents(state, task):
    return os.path.join(state, "agents", task + ".json")

def now():
    return 1700000000

plan_path = flag("plan", ".metronome/plan.json")
state = flag("state-dir", ".metronome-state")

if command == "plan" and args[1:2] == ["check"]:
    path = args[2] if len(args) > 2 else plan_path
    plan = load_plan(path)
    assert plan.get("tasks"), "a plan needs at least one task"
    print("PASS %d task(s)" % len(plan["tasks"]))
    sys.exit(0)

if command == "tick":
    plan = load_plan(plan_path)
    dry_run = "--dry-run" in args
    for task in plan.get("tasks", []):
        tid = task["id"]
        if dry_run:
            print("would start %s" % tid)
            continue
        os.makedirs(os.path.join(state, "agents"), exist_ok=True)
        record = {
            "task": tid,
            "role": "implementer",
            "phase": "done",
            "session": "metronome/" + tid,
            "progress": "the turn finished",
            "tokens": {"input": 3, "output": 4},
            "started_at": now(),
            "updated_at": now(),
        }
        with open(agents(state, tid), "w", encoding="utf-8") as handle:
            json.dump(record, handle)
        runs = os.path.join(state, "runs", tid)
        os.makedirs(runs, exist_ok=True)
        with open(os.path.join(runs, "turn-1700000000000.log"), "w", encoding="utf-8") as handle:
            handle.write("e2e turn: %s\nchecks: green\n" % tid)
        print("start %s" % tid)
    sys.exit(0)

if command == "board":
    plan = load_plan(plan_path)
    rows = []
    for task in plan.get("tasks", []):
        tid = task["id"]
        phase = "queued"
        tokens = 0
        progress = None
        path = agents(state, tid)
        if os.path.exists(path):
            with open(path, encoding="utf-8") as handle:
                record = json.load(handle)
            phase = record.get("phase", "queued")
            tokens = sum(record.get("tokens", {}).values())
            progress = record.get("progress")
        rows.append({
            "task": tid,
            "title": task.get("title", tid),
            "phase": phase,
            "elapsed_s": 0,
            "tokens": tokens,
            "session": "metronome/" + tid,
            "progress": progress,
        })
    board = {"header": "plan: base %s · %d task(s)" % (plan.get("base_ref", "main"), len(rows)),
             "rows": rows, "notes": []}
    print(json.dumps(board))
    sys.exit(0)

if command == "send":
    task = flag("task")
    message = flag("message", "")
    inbox = os.path.join(state, "inbox")
    os.makedirs(inbox, exist_ok=True)
    with open(os.path.join(inbox, task + ".jsonl"), "a", encoding="utf-8") as handle:
        handle.write(json.dumps({"message": message, "at": now()}) + "\n")
    print("queued for %s" % task)
    sys.exit(0)

if command == "config":
    print("project.base_ref = main (%s)" % flag("cwd", "."))
    print("project.max_parallel = 1 (default)")
    sys.exit(0)

print("unexpected: %s" % " ".join(args), file=sys.stderr)
sys.exit(2)
ENGINE
chmod +x "$E2E_DIR/bin/metronome"

# Throwaway repository, bare remote and a repository-carried configuration.
git init -q -b main "$E2E_REPO"
git -C "$E2E_REPO" config user.email "e2e@example.com"
git -C "$E2E_REPO" config user.name "E2E"
printf '# e2e\n' >"$E2E_REPO/README.md"
printf '# Review rules\n\n- No secrets in the diff.\n' >"$E2E_REPO/review-rules.md"
sed -e "s|/absolute/path/to/your/repo|$E2E_REPO|" \
  -e 's|base_ref = "master"|base_ref = "main"|' \
  "$ROOT/templates/config.toml" >"$E2E_CONFIG"
git -C "$E2E_REPO" add -A
git -C "$E2E_REPO" commit -q -m "chore: init"
git init -q --bare "$E2E_REMOTE"
git -C "$E2E_REPO" remote add origin "$E2E_REMOTE"
git -C "$E2E_REPO" push -q -u origin main

export E2E_DIR E2E_REPO E2E_STATE E2E_CONFIG E2E_RESULT
export E2E_ENGINE_LOG
export METRONOME_ENGINE="$E2E_DIR/bin/metronome"
export METRONOME_E2E_DRIVER="$ROOT/tests/e2e/driver.lua"
export PATH="$E2E_DIR/bin:$PATH"

rm -f "$E2E_ERRFILE" "$E2E_RESULT" "$E2E_ENGINE_LOG"

echo "Metronome end-to-end (plugin over the engine CLI)"
echo "  repo:   $E2E_REPO"
echo "  remote: $E2E_REMOTE"
echo "  state:  $E2E_STATE"
echo ""

# `maki index` exits non-zero for reasons unrelated to plugins, so the driver's
# result file is the judge, not the exit code.
(cd "$ROOT" && maki --trust index "$ROOT/README.md" >/dev/null 2>&1) || true

if [[ -f "$E2E_ERRFILE" ]]; then
  echo "FAIL: the E2E driver could not run:" >&2
  cat "$E2E_ERRFILE" >&2
  exit 1
fi

if [[ ! -f "$E2E_RESULT" ]]; then
  echo "FAIL: the E2E driver produced no result at $E2E_RESULT" >&2
  exit 1
fi

cat "$E2E_RESULT"

if grep -q '^FAIL' "$E2E_RESULT"; then
  echo "FAIL: at least one E2E check failed" >&2
  exit 1
fi

if ! grep -q '^PASS$' "$E2E_RESULT"; then
  echo "FAIL: the E2E driver did not finish" >&2
  exit 1
fi

# The plan qualification wrote is a real document the engine can read.
if [[ ! -s "$E2E_REPO/.metronome/plan.json" ]]; then
  echo "FAIL: the qualified plan was not written" >&2
  exit 1
fi
python3 - "$E2E_REPO/.metronome/plan.json" <<'PY'
import json, sys
plan = json.load(open(sys.argv[1]))
assert len(plan["tasks"]) == 2, plan
assert all(task.get("checks") for task in plan["tasks"]), plan
PY
echo "ok[plan]: qualification wrote a two-task engine plan"

# Every decision is the engine's: the adapter called tick, send and board.
for shape in "plan check" "tick" "send" "board --json"; do
  grep -qF -- "$shape" "$E2E_ENGINE_LOG" \
    || { echo "FAIL: the adapter never called '$shape'" >&2; exit 1; }
done
echo "ok[engine]: the tools called tick, board --json, send and plan check"

# The plugin owns no journal any more: the plan and the annexes are the truth.
if [[ -e "$E2E_STATE/state.jsonl" ]]; then
  echo "FAIL: the plugin wrote a state.jsonl of its own" >&2
  exit 1
fi
echo "ok[journal]: no plugin journal was written"

echo "PASS"
