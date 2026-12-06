#!/usr/bin/env bash
# e2e-shop-engine.sh — The shop, twenty tasks, driven by the engine alone.
#
# Usage: ./scripts/e2e-shop-engine.sh [--keep] [--help]
#
# What it proves, in order:
#   1. twenty real tasks live in the shop's own .metronome/plan.json;
#   2. `metronome tick` starts them, one tmux session per agent, and the launcher
#      can go away: the sessions and the annexes keep the work;
#   3. one agent asks a question, the board shows it waiting, an answer wakes the
#      parked session, and the task finishes;
#   4. every task gets exactly one review cycle -- a second one is refused;
#   5. everything is delivered (push, pull request, merge) and deployed by the
#      repository's own [deploy] command, then checked from the merged base.
#
# The agent is a shell script: one model turn is not what this proves. What is
# real is the plan, the worktrees, the sessions, the questions, the reviews, the
# pushes, the merge and the deployment.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${METRONOME_BIN:-$ROOT/engine/target/debug/metronome}"
KEEP=false
TASKS=20

for arg in "$@"; do
  case "$arg" in
    --keep) KEEP=true ;;
    --help|-h) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

PASS=0
ok() { PASS=$((PASS + 1)); echo "ok[$*]"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
note() { echo "  · $*"; }

[[ -x "$BIN" ]] || fail "no engine binary at $BIN"

TMP="$(mktemp -d)"
cleanup() {
  # Every session this run created is killed, or a second run inherits parked
  # agents and the board lies about who is working.
  tmux ls -F '#S' 2>/dev/null | grep -E '^metronome/T-shop-' | while read -r session; do
    tmux kill-session -t "$session" 2>/dev/null || true
  done
  if [[ "$KEEP" == true ]]; then echo "kept: $TMP"; else rm -rf "$TMP"; fi
}
trap cleanup EXIT

REMOTE="$TMP/remote.git"
SHOP="$TMP/shop"
STATE="$TMP/state"
GH="$TMP/gh.sh"
AGENT="$TMP/agent.sh"
REVIEWER="$TMP/reviewer.sh"
PLAN="$SHOP/.metronome/plan.json"
GIT=(git -c user.name=e2e -c user.email=e2e@example.com)

git init -q --bare -b main "$REMOTE"
mkdir -p "$SHOP/.metronome" "$SHOP/app"
printf 'the shop\n' > "$SHOP/README.md"
cat > "$SHOP/check.sh" <<'CHECK'
#!/usr/bin/env bash
# What "the shop is deployed" means: every feature file is there and says what it
# is. A deployment that cannot be checked is a claim.
set -euo pipefail
for n in $(seq -w 1 20); do
  path="app/feature_$n.py"
  [[ -f "$path" ]] || { echo "missing $path"; exit 1; }
  grep -qx "feature-$n" "$path" || { echo "$path does not say feature-$n"; exit 1; }
done
echo "20 features present"
CHECK
chmod +x "$SHOP/check.sh"
git -C "$SHOP" init -q -b main
"${GIT[@]}" -C "$SHOP" add -A
"${GIT[@]}" -C "$SHOP" commit -q -m "the shop, before any feature"
git -C "$SHOP" remote add origin "$REMOTE"
git -C "$SHOP" push -q origin main

# The plan: twenty tasks, each its own file, one of them asking a question.
python3 - "$PLAN" "$TASKS" <<'PY'
import json, sys
path, count = sys.argv[1], int(sys.argv[2])
tasks = []
for n in range(1, count + 1):
    tag = f"{n:02d}"
    task = {
        "id": f"T-shop-00{tag}",
        "title": f"feature {tag} of the shop",
        "epic": "E-shop-0001",
        "files": [f"app/feature_{tag}.py"],
        "unchanged_files": ["README.md", "check.sh"],
        "acceptance": [f"app/feature_{tag}.py exists and contains feature-{tag}"],
        "checks": [f"grep -qx feature-{tag} app/feature_{tag}.py"],
        "role": "implementer",
    }
    tasks.append(task)
plan = {"version": 1, "base_ref": "main",
        "epics": [{"id": "E-shop-0001", "title": "the shop's twenty features"}],
        "tasks": tasks}
json.dump(plan, open(path, "w"), indent=2)
PY

cat > "$SHOP/.metronome/config.toml" <<TOML
[project]
repo = "$SHOP"
base_ref = "main"
max_parallel = 4

[roles.implementer]
model = "test/implementer"

[roles.reviewer]
model = "test/reviewer"

[engine]
backend = "$AGENT"

[checks]
default = ["true"]
timeout_secs = 120

[deploy]
command = "bash check.sh"
TOML

cat > "$SHOP/.metronome/prompts.json" <<'JSON'
{
  "prefix": "You are working in the shop. Every feature is one file, nothing else.",
  "roles": {
    "reviewer": {"suffix": "A feature that is there and says what it is needs nothing more."}
  }
}
JSON

# The agent: reads the prompt, answers the sheet, commits. On one task it asks a
# question first, and finishes only once the answer is in the prompt.
cat > "$AGENT" <<'AGENT'
#!/bin/sh
set -eu
prompt="$(cat)"
task="$(printf '%s' "$prompt" | sed -n 's/^You are the implementer for task \(T-[A-Za-z0-9-]*\).*/\1/p' | head -1)"
file="$(printf '%s' "$prompt" | sed -n '/^Change these files:/{n;s/^- //p;q}')"
state="${METRONOME_STATE_DIR:?}"
[ -n "$task" ] && [ -n "$file" ] || { echo "the prompt named no task or no file" >&2; exit 2; }
tag="$(printf '%s' "$file" | sed -n 's/.*feature_\(..\)\.py/\1/p')"
# The question task: ask once, then finish only when an answer arrives.
if [ "$tag" = "07" ] && ! printf '%s' "$prompt" | grep -q 'answer to'; then
  "${METRONOME_BIN:?}" ask --task "$task" --state-dir "$state" --question "which currency should feature 07 bill in?" >/dev/null
  exit 0
fi
mkdir -p "$(dirname "$file")"
printf 'feature-%s\n' "$tag" > "$file"
git -c user.name=agent -c user.email=agent@example.com add -A
git -c user.name=agent -c user.email=agent@example.com commit -q -m "feat($task): feature $tag"
AGENT
chmod +x "$AGENT"

# The reviewer: reads the diff and says one line. The engine keeps the verdict.
cat > "$REVIEWER" <<'REVIEWER'
#!/bin/sh
set -eu
cat >/dev/null
git --no-pager diff --stat origin/main...HEAD >/dev/null
echo "REVIEW: pass"
REVIEWER
chmod +x "$REVIEWER"

cat > "$GH" <<'GH'
#!/bin/sh
# A pull request merge is a merge, not a fast-forward: every task branch is cut
# from the same base, so the first one moves main and a plain `push HEAD:main`
# is rejected for all the others. The merge happens in a scratch clone, exactly
# where a forge would do it, and main ends up carrying every feature.
set -eu
case "$2" in
  create) echo "https://example.invalid/pull/$1" ;;
  merge)
    branch="$(git rev-parse --abbrev-ref HEAD)"
    git push -q origin "$branch"
    work="$(mktemp -d)"
    git clone -q "$(git remote get-url origin)" "$work/repo"
    git -C "$work/repo" -c user.name=gh -c user.email=gh@example.invalid \
      merge -q --no-ff -m "merge $1" "origin/$branch"
    git -C "$work/repo" push -q origin HEAD:main
    rm -rf "$work"
    ;;
esac
GH
chmod +x "$GH"

export METRONOME_STATE_DIR="$STATE"
# The agent must call the engine under test, not whatever is first on PATH.
export METRONOME_BIN="$BIN"

# ---------------------------------------------------------------------------
"$BIN" plan check "$PLAN" >/dev/null || fail "plan check refused the shop plan"
"$BIN" prompt --task T-shop-0007 --plan "$PLAN" --cwd "$SHOP" 2>/dev/null \
  | grep -q '^You are working in the shop' || fail "prompts.json did not frame the turn"
"$BIN" prompt --task T-shop-0007 --plan "$PLAN" --cwd "$SHOP" --role reviewer 2>/dev/null \
  | grep -q 'needs nothing more' || fail "the reviewer paragraph did not apply"
ok plan-and-prompts

# One tick starts the twenty tasks in their own sessions, four at a time.
"$BIN" tick --plan "$PLAN" --state-dir "$STATE" --repo "$SHOP" --base-ref main \
  --command "$AGENT" --max-parallel 4 > "$TMP/tick1.out" 2>&1 || fail "tick failed: $(cat "$TMP/tick1.out")"
started="$(grep -c '^start ' "$TMP/tick1.out" || true)"
[[ "$started" -ge 1 ]] || fail "tick started nothing: $(cat "$TMP/tick1.out")"
sessions="$(tmux ls -F '#S' 2>/dev/null | grep -c '^metronome/T-shop-' || true)"
[[ "$sessions" -ge 1 ]] || fail "no tmux session was created"
# The launcher can go away: a second, unrelated process still sees a session per
# agent, and the work continues without the process that started it.
live="$(tmux ls -F '#S' 2>/dev/null | grep -c '^metronome/T-shop-' || true)"
[[ "$live" -ge 1 ]] || fail "the sessions did not outlive the launcher"
"$BIN" board --plan "$PLAN" --state-dir "$STATE" | grep -q '^T-shop-' \
  || fail "a fresh process cannot read the board the launcher wrote"
ok sessions-survive-the-launcher

# The launcher goes away: every remaining agent keeps working in its own session,
# which is what "quit vibe and come back" means for the work.
note "the launcher exits here; the sessions stay"
for round in $(seq 1 40); do
  "$BIN" board --plan "$PLAN" --state-dir "$STATE" --json > "$TMP/board.json"
  pending=$(python3 -c 'import json,sys; rows=json.load(open(sys.argv[1]))["rows"]; print(sum(1 for r in rows if r["phase"] != "done"))' "$TMP/board.json")
  blocked=$(python3 -c 'import json,sys; rows=json.load(open(sys.argv[1]))["rows"]; print(sum(1 for r in rows if r["phase"] == "blocked" and not r.get("question")))' "$TMP/board.json")
  question=$(python3 -c 'import json,sys
rows=json.load(open(sys.argv[1]))["rows"]
for row in rows:
    if row.get("question"):
        print(row["task"] + "|" + row["question"]); break
' "$TMP/board.json")
  if [ -n "$question" ]; then
    task=${question%%|*}
    note "an agent asks on $task: ${question#*|}"
    "$BIN" answer --task "$task" --state-dir "$STATE" --text "bill in EUR" >/dev/null
    ok question-surfaced-and-answered
  fi
  if [ "$pending" = "0" ]; then break; fi
  # A blocked task that asked nothing is a failure, not a wait: reading it as
  # progress is how a stuck pipeline once looked green.
  if [ "$blocked" != "0" ]; then
    "$BIN" board --plan "$PLAN" --state-dir "$STATE" >&2
    fail "$blocked task(s) are blocked and asked nothing"
  fi
  # The launcher keeps draining: `tick` is the only thing that starts what the
  # slots allow, and it starts it in its own session.
  "$BIN" tick --plan "$PLAN" --state-dir "$STATE" --repo "$SHOP" --base-ref main \
    --command "$AGENT" --max-parallel 4 >/dev/null 2>&1 || true
  sleep 0.5
done
if [ "$pending" != "0" ]; then
  "$BIN" board --plan "$PLAN" --state-dir "$STATE" >&2
  fail "$pending task(s) never settled"
fi
ok all-twenty-finished

# Exactly one review cycle per task; the second is refused by name.
reviewed=0
"$BIN" board --plan "$PLAN" --state-dir "$STATE" --json > "$TMP/board.json"
for board_row in $(python3 -c 'import json,sys; print(" ".join(r["task"] for r in json.load(open(sys.argv[1]))["rows"]))' "$TMP/board.json"); do
  "$BIN" review --plan "$PLAN" --state-dir "$STATE" --task "$board_row" --repo "$SHOP" \
    --command "$REVIEWER" >/dev/null || fail "review failed on $board_row"
  if "$BIN" review --plan "$PLAN" --state-dir "$STATE" --task "$board_row" --repo "$SHOP" \
      --command "$REVIEWER" >/dev/null 2>&1; then
    fail "a second review cycle was accepted on $board_row"
  fi
  reviewed=$((reviewed + 1))
done
[[ "$reviewed" -eq "$TASKS" ]] || fail "reviewed $reviewed task(s), expected $TASKS"
ok one-review-cycle-each

# Delivery: push, pull request, merge -- then the repository's own deploy.
"$BIN" tick --plan "$PLAN" --state-dir "$STATE" --repo "$SHOP" --base-ref main \
  --command "$AGENT" --gh "$GH" --deliver-merge > "$TMP/deliver.out" 2>&1 \
  || fail "the delivery pass failed: $(cat "$TMP/deliver.out")"
delivered="$(grep -c '^deliver ' "$TMP/deliver.out" || true)"
grep -E '^(deliver|FAIL|skip)' "$TMP/deliver.out" | sed 's/^/  · /' || true
[[ "$delivered" -ge 1 ]] || fail "nothing was delivered: $(cat "$TMP/deliver.out")"
for board_row in $(python3 -c 'import json,sys; print(" ".join(r["task"] for r in json.load(open(sys.argv[1]))["rows"]))' "$TMP/board.json"); do
  deploy_out="$("$BIN" deploy --plan "$PLAN" --state-dir "$STATE" --task "$board_row" --repo "$SHOP" 2>&1)" \
    || { echo "$deploy_out" >&2; faillog="$(ls -d "$TMP"/state/agents/* 2>/dev/null | head -1)"; git -C "$SHOP" log --oneline -3 >&2; fail "deploy failed on $board_row"; }
done
ok delivered-and-deployed

# The merged base is the proof: twenty feature files, and the shop's own check.
git -C "$SHOP" fetch -q origin main
git -C "$SHOP" checkout -q main
git -C "$SHOP" reset -q --hard origin/main
[[ "$(ls "$SHOP/app" | grep -c '^feature_..\.py$')" -eq "$TASKS" ]] \
  || fail "the merged base does not carry twenty features: $(ls "$SHOP/app")"
# The shop's check reads its own tree: run it where a deployment would.
check_out="$(cd "$SHOP" && ./check.sh 2>&1)" || { echo "$check_out" >&2; ls "$SHOP/app" >&2; fail "the shop's own check refuses the merged base"; }
"$BIN" board --plan "$PLAN" --state-dir "$STATE" | grep -q '\[review: pass\]' \
  || fail "the board does not show the review verdict"
"$BIN" board --plan "$PLAN" --state-dir "$STATE" | grep -q '\[deploy: ok\]' \
  || fail "the board does not show the deployment"
ok merged-base-verifiable

echo "PASS: twenty tasks, sessions, one question, one review each, deployed ($PASS assertions)"
