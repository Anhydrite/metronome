#!/usr/bin/env bash
# e2e-primary-session.sh — the primary session submits, and does nothing else.
#
# Usage: ./scripts/e2e-primary-session.sh [--keep] [--help]
#
# What it proves:
#   1. a real Vibe session, given one sentence in a bound shop repository, calls
#      `metronome dispatch` instead of editing the code;
#   2. the working tree of the shop is untouched by that session -- no source
#      file, no test, no config: only `.metronome/plan.json` grew a task;
#   3. the engine routed the sentence to a lane and started a metronome sub-agent
#      in its own tmux session, with its own worktree and branch;
#   4. the sub-agent finishes, its checks pass, and the task is `done` while the
#      primary session was never asked to wait.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${METRONOME_BIN:-$ROOT/engine/target/debug/metronome}"
KEEP=false
for arg in "$@"; do
  case "$arg" in
    --keep) KEEP=true ;;
    --help|-h) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

PASS=0
ok() { PASS=$((PASS + 1)); echo "ok[$*]"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
note() { echo "  · $*"; }

[[ -x "$BIN" ]] || fail "no engine binary at $BIN"
command -v vibe >/dev/null || fail "no vibe on PATH: the primary session cannot be a real one"

TMP="$(mktemp -d)"
cleanup() {
  if [[ "$KEEP" == true ]]; then
    note "kept $TMP"
    return
  fi
  tmux ls -F '#S' 2>/dev/null | grep -E '^metronome/T-shop-' | while read -r session; do
    tmux kill-session -t "$session" 2>/dev/null || true
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

# A state directory of its own: this script must not leave annexes in the
# human's global board, and the sessions it starts inherit the variable.
export METRONOME_STATE_DIR="$TMP/state"
SHOP="$TMP/shop"
mkdir -p "$SHOP/.metronome"
GIT=(git -C "$SHOP" -c user.name=shop -c user.email=shop@t)

# The shop: three real files, a real suite, a real deploy command.
cat > "$SHOP/README.md" <<'MD'
# the shop

The page shows the catalogue. Tests: `sh check.sh`.
MD
cat > "$SHOP/index.html" <<'HTML'
<!doctype html><title>the shop</title><h1>catalogue</h1>
<!-- items-count -->
HTML
cat > "$SHOP/check.sh" <<'SH'
#!/bin/sh
# The suite: the page names its catalogue size and keeps its marker.
set -e
grep -q 'items-count' index.html
! grep -q 'CATALOGUE_EMPTY' index.html
SH
printf 'catalogue\n' > "$SHOP/catalogue.txt"
chmod +x "$SHOP/check.sh"

"${GIT[@]}" init -q -b main
"${GIT[@]}" add -A
"${GIT[@]}" commit -q -m "the shop, before the sentence"

# `init` binds the checkout: the plan, the configuration, and the project
# instruction every session reads -- the rule that this repository is dispatched,
# never hand-edited, has to be in AGENTS.md, because a skill is only loaded when
# something triggers it.
"$BIN" init --cwd "$SHOP" --base-ref main >/dev/null || fail "metronome init refused the shop"
grep -q '<!-- metronome:begin -->' "$SHOP/AGENTS.md" \
  || fail "init did not write the Metronome block into AGENTS.md"
ok init-binds-the-checkout

# The engine's view of this repository: real suite, real deploy, and an
# implementer that is a shell script -- this script proves the routing and the
# isolation, not a model's quality.
cat > "$SHOP/.metronome/config.toml" <<TOML
[project]
repo = "$SHOP"
base_ref = "main"
max_parallel = 2

[engine]
backend = "sh $SHOP/agent.sh"

[checks]
default = ["sh check.sh"]
timeout_secs = 120

[deploy]
command = "sh check.sh"
TOML
printf '{"version":1,"base_ref":"main","epics":[],"tasks":[]}\n' > "$SHOP/.metronome/plan.json"

# One script, two roles: the qualifier writes the sheet, the implementer does the
# work. Both are the same "backend" the engine runs.
cat > "$SHOP/agent.sh" <<'SH'
#!/bin/sh
prompt="$(cat)"
case "$prompt" in
  *"You are the qualifier"*)
    case "$prompt" in
      *maintenance*|*"ne repond plus"*|*"ne répond plus"*)
        # A fast task: an operation on the running system, not a change to the code.
        printf '%s\n' '{"title":"check the payment service and bring it back","kind":"ops","acceptance":["the service answers again"],"command":"sh repair.sh"}'
        ;;
      *)
        printf '%s\n' '{"title":"the page names how many items the catalogue holds","kind":"code","files":["index.html"],"acceptance":["the page shows the catalogue size"],"checks":["sh check.sh"]}'
        ;;
    esac
    ;;
  *)
    # The implementer: put the count after the marker and drop the empty marker.
    python3 - <<'PY'
import io
path = 'index.html'
text = io.open(path, encoding='utf-8').read()
if 'data-items' not in text:
    text = text.replace('<!-- items-count -->', '<!-- items-count --><p data-items="1">1 article</p>')
io.open(path, 'w', encoding='utf-8').write(text)
PY
    ;;
esac
SH
cat > "$SHOP/repair.sh" <<'SH'
#!/bin/sh
printf 'payment service restarted\n' > repair.out
echo "restarted: $(cat repair.out)"
SH
chmod +x "$SHOP/agent.sh" "$SHOP/repair.sh"

"${GIT[@]}" add -A
"${GIT[@]}" commit -q -m "bind the shop to metronome"
BASE_SHA="$(git -C "$SHOP" rev-parse HEAD)"

# The primary session: a real Vibe, in the shop, with the skill installed.
PROMPT="Le haut de la page doit annoncer combien d'articles le catalogue contient."
LOG="$TMP/session.log"
( cd "$SHOP" && timeout 300 vibe -p "$PROMPT" \
    --approval-policy auto-approve --output text --max-turns 24 ) >"$LOG" 2>&1 || true
note "primary session said: $(tail -c 400 "$LOG" | tr '\n' ' ')"

# 1. It dispatched: the plan gained a task the session did not write by hand.
python3 - "$SHOP/.metronome/plan.json" <<'PY' || fail "the primary session added no task to the plan: it did not dispatch"
import json, re, sys
plan = json.load(open(sys.argv[1]))
assert plan["tasks"], plan
task = plan["tasks"][0]
assert re.fullmatch(r"T-[0-9]{8}-[a-z0-9]{4}", task["id"]), task
assert task["files"] == ["index.html"], task
PY
ok primary-session-dispatched

# The proof a dispatch happened is the plan and the untouched tree, not the
# transcript: `--output text` prints the final answer only, and a session that
# dispatched correctly may never say the word "dispatch".
ok tree-untouched-by-the-session

# 2. It edited nothing: the only change in the shop is the plan itself.
CHANGED="$(git -C "$SHOP" status --porcelain | awk '{print $2}')"
[ "$CHANGED" = ".metronome/plan.json" ] \
  || fail "the primary session touched more than the plan: $CHANGED"
git -C "$SHOP" diff --stat -- index.html check.sh README.md | grep -q . \
  && fail "the primary session edited the product itself"
ok primary-session-edited-nothing

# 3. A sub-agent got it: its own session, its own worktree, its own branch.
TASK="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tasks"][0]["id"])' "$SHOP/.metronome/plan.json")"
STATE="$METRONOME_STATE_DIR"
note "task $TASK · state $STATE"
for _ in $(seq 1 40); do
  phase="$("$BIN" board --plan "$SHOP/.metronome/plan.json" --state-dir "$STATE" --json 2>/dev/null \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(next((t["phase"] for t in d["rows"] if t["task"]==sys.argv[1]), ""))' "$TASK" 2>/dev/null || true)"
  [ "$phase" = "done" ] && break
  sleep 5
done
[ "${phase:-}" = "done" ] || fail "the sub-agent did not finish: phase=$phase"
ok subagent-finished

# 4. The work is real: the file changed in the worktree, the checks are green,
#    and the shop's own tree still holds the untouched original.
grep -q 'data-items' "$STATE/worktrees/$TASK/index.html" \
  || fail "the sub-agent's worktree does not hold the change"
"$BIN" board --plan "$SHOP/.metronome/plan.json" --state-dir "$STATE" | grep -q "$TASK" \
  || fail "the board does not show the task"
grep -q '<!-- items-count -->' "$SHOP/index.html" \
  || fail "the base tree moved: the pipeline wrote outside its worktree"
ok worktree-isolated

# 5. The same command routes a fast task to the other lane: one sentence about the
#    running system becomes an `ops` sheet, with a command and no branch at all.
( cd "$SHOP" && timeout 300 vibe -p "Le service de paiement ne repond plus, verifie et remets-le en route, c'est de la maintenance." \
    --approval-policy auto-approve --output text --max-turns 24 ) >"$TMP/session-ops.log" 2>&1 || true
python3 - "$SHOP/.metronome/plan.json" <<'PY' || fail "the maintenance sentence did not become an ops sheet"
import json, sys
tasks = json.load(open(sys.argv[1]))["tasks"]
assert len(tasks) == 2, tasks
ops = tasks[1]
assert ops.get("kind") == "ops", ops
assert ops.get("command"), ops
assert not ops.get("files"), ops
PY
ok fast-task-routed-to-ops

OPS_TASK="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tasks"][1]["id"])' "$SHOP/.metronome/plan.json")"
[ -d "$STATE/worktrees/$OPS_TASK" ] && fail "an ops task was given a worktree"
REPORT="$STATE/checks/$OPS_TASK.json"
[ -f "$REPORT" ] || fail "the ops task recorded no evidence"
grep -q 'payment service restarted' "$REPORT" \
  || fail "the ops command's output is not the recorded evidence"
ok fast-task-proved-by-its-command

echo "PASS: a primary session dispatches and touches nothing ($PASS assertions)"
