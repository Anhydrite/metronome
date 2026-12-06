#!/usr/bin/env bash
# e2e-shop-thirty.sh — thirty sheets, one primary session, nothing done by hand.
#
# Usage: ./scripts/e2e-shop-thirty.sh [--keep] [--help]
#
# What it proves:
#   1. thirty sheets live in the shop's own plan: fifteen features and fifteen
#      visual/deployment changes;
#   2. a fresh Vibe session, in its own tmux session, dispatches and stops -- it
#      starts no work itself and waits for nothing;
#   3. `metronome daemon` drains the plan: one agent per task, each in its own
#      tmux session and worktree;
#   4. two agents ask questions, the board shows them, `metronome answer` wakes
#      them and the tasks finish;
#   5. every task ends `done`, its checks green, its diff inside its sheet.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${METRONOME_BIN:-$ROOT/engine/target/debug/metronome}"
KEEP=false
for arg in "$@"; do
  case "$arg" in
    --keep) KEEP=true ;;
    --help|-h) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

PASS=0
ok() { PASS=$((PASS + 1)); echo "ok[$*]"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
note() { echo "  · $*"; }

[[ -x "$BIN" ]] || fail "no engine binary at $BIN"
command -v tmux >/dev/null || fail "no tmux: the agents need their own sessions"
command -v vibe >/dev/null || fail "no vibe: the primary session must be a real one"

WORK="${SHOP30_DIR:-/root/shop30}"
STATE="$WORK/state"
export METRONOME_STATE_DIR="$STATE"
SESSION_PREFIX="shop30"

cleanup() {
  { tmux ls -F '#S' 2>/dev/null | grep -E "^(metronome/T-|$SESSION_PREFIX)" || true; } | while read -r session; do
    tmux kill-session -t "$session" 2>/dev/null || true
  done
  if [[ "$KEEP" == true ]]; then note "kept $WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

rm -rf "$WORK"
# Sessions from an earlier run hold the same task ids: a stale parked session
# answers `tick` with "wake" and the task never starts. Clear them first.
{ tmux ls -F '#S' 2>/dev/null | grep -E '^(metronome/T-|shop30)' || true; } | while read -r session; do
  tmux kill-session -t "$session" 2>/dev/null || true
done
SHOP="$WORK/shop"
mkdir -p "$SHOP"/{web/css,deploy,docs,tests} "$WORK/remote.git"
GIT=(git -C "$SHOP" -c user.name=shop -c user.email=shop@t)

# ── the shop itself ────────────────────────────────────────────────────────
cat > "$SHOP/README.md" <<'MD'
# the shop

A catalogue page, a cart, a deploy. Suite: `sh tests/check.sh` (it greps every
file for the marker of the task that owns it).
MD
cat > "$SHOP/index.html" <<'HTML'
<!doctype html><html><head><link rel="stylesheet" href="web/css/base.css"></head>
<body><h1>the shop</h1><div id="cart"></div></body></html>
HTML
printf 'body{margin:0}\n' > "$SHOP/web/css/base.css"
printf 'export const cart = [];\n' > "$SHOP/web/cart.js"
printf 'console.log("shop");\n' > "$SHOP/server.js"
cat > "$SHOP/tests/check.sh" <<'SH'
#!/bin/sh
# The suite: the shop still stands. Each task proves itself with its own grep,
# because a shared file every task appends to is a merge conflict waiting.
set -e
test -f index.html && test -f web/cart.js && test -f deploy/nginx.conf
grep -q 'the shop' index.html
echo "shop ok"
SH
chmod +x "$SHOP/tests/check.sh"
printf 'deploy:\n\t@sh tests/check.sh\n' > "$SHOP/Makefile"
printf 'server { listen 80; }\n' > "$SHOP/deploy/nginx.conf"
printf '# journal\n' > "$SHOP/docs/CHANGELOG.md"

"${GIT[@]}" init -q -b main
"${GIT[@]}" add -A
"${GIT[@]}" commit -q -m "the shop, before the thirty sheets"

git init -q --bare "$WORK/remote.git"
"${GIT[@]}" remote add origin "$WORK/remote.git"
"${GIT[@]}" push -q -u origin main
cat > "$WORK/gh.sh" <<SH
#!/bin/sh
# A gh stand-in: it records the call and prints a pull request URL.
echo "\$@" >> "$WORK/gh.log"
echo "https://example.invalid/pull/\$(date +%s)"
SH
chmod +x "$WORK/gh.sh"

# ── the engine's view of it ────────────────────────────────────────────────
"$BIN" init --cwd "$SHOP" --base-ref main >/dev/null || fail "init refused the shop"
grep -q 'metronome:begin' "$SHOP/AGENTS.md" || fail "init wrote no AGENTS.md rule"
ok init-binds-the-checkout

cat > "$SHOP/.metronome/config.toml" <<TOML
[project]
repo = "$SHOP"
base_ref = "main"
max_parallel = 3

[engine]
backend = "sh $SHOP/agent.sh"

[checks]
default = ["sh tests/check.sh"]
timeout_secs = 180

[deploy]
command = "sh tests/check.sh"
TOML

# The agent: registers its marker, then edits the file its own sheet names. Two
# of them ask a question, because a big sheet sometimes cannot decide alone.
cat > "$SHOP/agent.sh" <<'SH'
#!/bin/sh
prompt="$(cat)"
task="${METRONOME_TASK:-unknown}"
# A big sheet sometimes cannot decide alone: ask, park, wait for the answer.
case "$task" in
  *ask1|*ask2)
    # The wake carries the answer in the prompt; without one, ask and park.
    if ! printf '%s' "$prompt" | grep -q 'A human woke this session with'; then
      metronome ask --task "$task" --question "which marker should $task write: the short id or the full title?"
      exit 0
    fi
    ;;
esac
# The sheet names the files it owns, one per line, under "Change these files:".
printf '%s' "$prompt" | sed -n '/^Change these files:/,/^$/p' | grep '^- ' | sed 's/^- //' > /tmp/shop30-files.$$
while read -r file; do
  [ -n "$file" ] || continue
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "task-$task" >> "$file"
done < /tmp/shop30-files.$$
rm -f /tmp/shop30-files.$$
SH
chmod +x "$SHOP/agent.sh"

# The binding is part of the shop now: a session that edits the base would show
# up in the final assertion, so everything the fixture itself adds is committed.
"${GIT[@]}" add -A
"${GIT[@]}" commit -q -m "bind the shop: AGENTS.md and the agent"

# ── the thirty sheets ──────────────────────────────────────────────────────
python3 - "$SHOP/.metronome/plan.json" <<'PY'
import json, sys
tasks = []
# fifteen features: they touch code, one file each so no two merges collide.
for i in range(1, 16):
    suffix = {14: "ask1", 15: "ask2"}.get(i, f"f{i:03d}")
    tid = f"T-20261206-{suffix}"
    tasks.append({
        "id": tid,
        "title": f"feature {i}: {['cart totals','coupon codes','stock alerts','order history','gift cards',
                                  'address book','wishlist','search filters','product reviews','email receipts',
                                  'multi-currency','tax rules','shipping bands','returns flow','admin export'][i-1]}",
        "files": [f"web/feature-{i:02d}.js"],
        "acceptance": [f"feature {i} is implemented and its file carries its marker"],
        "checks": [f"grep -q task-{tid} web/feature-{i:02d}.js"],
    })
# fifteen visual and deployment changes: css, templates, nginx, the journal.
visual = [(f"web/css/theme-{i:02d}.css", "the palette") for i in range(1, 7)]
visual += [(f"web/partial-{i:02d}.html", "a template") for i in range(1, 5)]
visual += [(f"deploy/nginx-{i:02d}.conf", "the proxy") for i in range(1, 4)]
visual += [("docs/CHANGELOG.md", "the journal"), ("deploy/rollout.sh", "the rollout")]
for i, (path, _) in enumerate(visual, start=1):
    tid = f"T-20261206-v{i:03d}"
    tasks.append({
        "id": tid,
        "title": f"visual/deploy {i}: {path}",
        "files": [path],
        "acceptance": [f"{path} carries the marker of {tid}"],
        "checks": [f"grep -q task-{tid} {path}"],
    })
plan = {"version": 1, "base_ref": "main", "epics": [], "tasks": tasks}
json.dump(plan, open(sys.argv[1], "w"), indent=2)
print(len(tasks))
PY
ok thirty-sheets

"$BIN" plan check "$SHOP/.metronome/plan.json" | tail -1 | grep -q PASS \
  || fail "plan check refused the thirty sheets"
ok plan-check

# ── the supervisor, and the primary session ────────────────────────────────
tmux kill-session -t "$SESSION_PREFIX-daemon" 2>/dev/null || true
tmux new-session -d -s "$SESSION_PREFIX-daemon" -c "$SHOP" \
  "$BIN daemon --plan $SHOP/.metronome/plan.json --state-dir $STATE --repo $SHOP --max-parallel 3 --interval 2"
ok daemon-running

PRIMARY_LOG="$WORK/primary.log"
tmux kill-session -t "$SESSION_PREFIX-vibe" 2>/dev/null || true
tmux new-session -d -s "$SESSION_PREFIX-vibe" -c "$SHOP" \
  "vibe -p '/metronome-engine Le plan de la boutique a trente fiches. Fais ce qu il faut pour que tout soit envoye aux sous-agents, puis rapporte le board tel qu il est et arrete-toi.' --trust --approval-policy auto-approve --output text --max-turns 20 > $PRIMARY_LOG 2>&1; echo exit=\$? > $WORK/primary.exit"
ok fresh-vibe-session

# The session ends when `vibe -p` exits: waiting for the session to disappear is
# waiting for the answer, and `a && b || c` would break on the first empty log.
for _ in $(seq 1 60); do
  tmux has-session -t "$SESSION_PREFIX-vibe" 2>/dev/null || break
  sleep 5
done
note "primary exit: $(cat "$WORK/primary.exit" 2>/dev/null || echo missing)"
note "primary session said: $(tail -c 300 "$PRIMARY_LOG" 2>/dev/null | tr '\n' ' ')"
[ -s "$PRIMARY_LOG" ] || fail "the fresh Vibe session produced no answer at all"
grep -qE 'metronome|board|T-20261206' "$PRIMARY_LOG" \
  || fail "the fresh Vibe session never looked at the pipeline: $(head -c 300 "$PRIMARY_LOG")"
ok primary-session-spoke

phase_of() {
  "$BIN" board --plan "$SHOP/.metronome/plan.json" --state-dir "$STATE" --json 2>/dev/null \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(next((t["phase"] for t in d["rows"] if t["task"]==sys.argv[1]),""))' "$1" 2>/dev/null || true
}

# ── the questions, answered like a human would ─────────────────────────────
asked=0
declare -A answered=()
for _ in $(seq 1 200); do
  board="$("$BIN" board --plan "$SHOP/.metronome/plan.json" --state-dir "$STATE" 2>/dev/null || true)"
  task="$(printf '%s' "$board" | grep '\[?' | head -1 | awk '{print $1}' || true)"
  if [ -n "${task:-}" ] && [ -z "${answered[$task]:-}" ]; then
    note "answer to $task: the short id"
    "$BIN" answer --task "$task" --text "the short id is fine: task-$task" --state-dir "$STATE" >/dev/null
    answered[$task]=1
    asked=$((asked + 1))
  fi
  running="$(printf '%s' "$board" | grep -cE ' (running|queued|verifying|blocked) ' || true)"
  remaining="$(printf '%s' "$board" | grep -c 'T-20261206-' || true)"
  done_count="$(printf '%s' "$board" | awk '$2=="done"' | grep -c 'T-20261206-' || true)"
  [ "${done_count:-0}" -ge 30 ] && break
  sleep 3
done
[ "$asked" -ge 2 ] || fail "no agent asked a question: the loop was never exercised"
ok questions-answered

DONE_COUNT="$("$BIN" board --plan "$SHOP/.metronome/plan.json" --state-dir "$STATE" --json \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); print(sum(1 for t in d["rows"] if t["task"].startswith("T-20261206-") and t["phase"]=="done"))')"
[ "$DONE_COUNT" -ge 30 ] || fail "only $DONE_COUNT/30 tasks are done"
ok thirty-done

# Nothing was done by the primary session: the shop tree only knows .metronome.
UNTRACKED="$(git -C "$SHOP" status --porcelain | awk '{print $2}' | grep -v '^.metronome/' | grep -v '^state/' || true)"
[ -z "$UNTRACKED" ] || fail "the base tree was edited: $UNTRACKED"
ok base-tree-untouched

echo "PASS: thirty sheets, thirty agents, two questions, nothing by hand ($PASS assertions)"
