#!/usr/bin/env bash
# engine-skill.sh — the skill must be executable truth, not prose.
#
# Every command the skill tells an agent to run is run here, against a throwaway
# state directory and the example plan: a skill that names a subcommand the
# binary does not have, or an option it refuses, fails the gate instead of
# failing an agent.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SKILL="$ROOT/engine/skill/SKILL.md"
BIN="$ROOT/engine/target/debug/metronome"

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok[$*]"; }

[[ -f "$SKILL" ]] || fail "engine/skill/SKILL.md is missing"
head -1 "$SKILL" | grep -qx -- '---' || fail "the skill has no frontmatter"
grep -q '^name: metronome-engine$' "$SKILL" || fail "the skill does not name itself"
grep -q '^description: ' "$SKILL" || fail "the skill has no description"

if [[ ! -x "$BIN" ]]; then
  ( cd "$ROOT/engine" && cargo build --quiet ) || fail "cannot build the engine"
fi
ok skill-document

# Every subcommand the skill names exists and answers its usage.
for sub in "init" "doctor" "plan check" "board" "tick" "daemon" "annex report" "config show" "checks run" "converge check" "serve" "send" "deliver" "ask" "answer" "review" "deploy" "prompt"; do
  # shellcheck disable=SC2086
  "$BIN" $sub --help >/dev/null 2>&1 || "$BIN" $sub 2>&1 | grep -qi 'usage' \
    || fail "the skill names '$sub', which the binary does not accept"
done
ok named-subcommands

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Dispatch, then stop: the skill forbids waiting, and the binary refuses to help
# an agent wait. A turn that sleeps on the pipeline is the defect this gate
# names, because it makes the human wait for a machine.
for ban in 'Dispatch, then stop' 'Never wait for a task' 'for i in $(seq' 'status --watch'; do
  grep -qF "$ban" "$SKILL" || fail "the skill does not forbid waiting: '$ban' is missing"
done
WATCH_REFUSAL="$("$BIN" status --watch --plan "$ROOT/engine/examples/plan.json" --state-dir "$TMP/state" 2>&1 || true)"
printf '%s' "$WATCH_REFUSAL" | grep -q 'it holds the turn open' \
  || fail "status --watch let a non-terminal caller wait on the pipeline"
printf '%s' "$WATCH_REFUSAL" | grep -q 'reads .metronome board. once' \
  || fail "status --watch did not tell the caller what to do instead"
ok dispatch-then-stop

# The commands the skill tells an agent to run, run for real.
"$BIN" plan check "$ROOT/engine/examples/plan.json" >/dev/null || fail "plan check refused the example plan"
"$BIN" board --plan "$ROOT/engine/examples/plan.json" --state-dir "$TMP/state" >/dev/null \
  || fail "board failed on the example plan"
"$BIN" board --plan "$ROOT/engine/examples/plan.json" --state-dir "$TMP/state" --json \
  | python3 -c 'import json,sys; json.load(sys.stdin)' || fail "board --json is not valid JSON"
"$BIN" tick --plan "$ROOT/engine/examples/plan.json" --state-dir "$TMP/state" --dry-run \
  | grep -q 'would start' || fail "tick --dry-run started nothing"
"$BIN" annex report --task T-20261202-bbbb --phase blocked --progress "waiting for a human" \
  --state-dir "$TMP/state" >/dev/null || fail "annex report refused a documented phase"
"$BIN" annex report --task T-20261202-bbbb --phase finished --state-dir "$TMP/state" >/dev/null 2>&1 \
  && fail "annex report accepted a phase the skill never documents"
# The configuration the skill tells an agent to read: the repository file wins, a
# flag wins over it, and an absent file is not an error.
CONFIG="$ROOT/engine/examples/config.toml"
"$BIN" config show --config "$CONFIG" | grep -q "project.max_parallel = 2 ($CONFIG)" \
  || fail "config show did not read project.max_parallel from the example config"
"$BIN" config show --cwd "$TMP" | grep -q 'config = .*absent: defaults apply' \
  || fail "config show did not report an absent configuration"
# A fresh state dir: the annexes written above parked a task on purpose, and a
# parked task is exactly what a pass must not start.
"$BIN" tick --plan "$ROOT/engine/examples/plan.json" --state-dir "$TMP/state-config" --config "$CONFIG" --dry-run \
  | grep -q 'would start' || fail "tick did not read the plan with a repository config"
# The two commands a new checkout needs: init makes the files, doctor judges the
# surface. The install is faked here -- placement is tests/install.sh's job.
SREPO="$TMP/setup/repo"
mkdir -p "$SREPO"
git -C "$SREPO" init -q -b main
git -C "$SREPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
"$BIN" init --cwd "$SREPO" | grep -q "wrote $SREPO/.metronome/plan.json" \
  || fail "init did not report the plan it wrote"
"$BIN" init --cwd "$SREPO" | grep -q "kept $SREPO/.metronome/plan.json" \
  || fail "init overwrote a plan it should have kept"
mkdir -p "$TMP/setup/maki/lua/metronome" "$TMP/setup/maki/skills/metronome-engine" "$TMP/setup/vibe/skills/metronome-engine"
: > "$TMP/setup/maki/lua/metronome/engine.lua"
: > "$TMP/setup/maki/skills/metronome-engine/SKILL.md"
: > "$TMP/setup/vibe/skills/metronome-engine/SKILL.md"
"$BIN" doctor --cwd "$SREPO" --maki-dir "$TMP/setup/maki" --vibe-dir "$TMP/setup/vibe" \
  | grep -q 'PASS this checkout is usable from a fresh maki or vibe session' \
  || fail "doctor refused a checkout that is ready"
ok setup-commands

# The backend `init` writes must be one this machine can actually run: a checkout
# on a host with only Vibe must not be handed a configuration that names maki.
if command -v vibe >/dev/null; then
  VPATH="$TMP/vibebin"
  mkdir -p "$VPATH"
  ln -sf "$(command -v vibe)" "$VPATH/vibe"
  VREPO="$TMP/vibeonly"
  mkdir -p "$VREPO"
  git -C "$VREPO" init -q -b main
  git -C "$VREPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
  PATH="$VPATH:/usr/bin:/bin" "$BIN" init --cwd "$VREPO" --base-ref main >/dev/null \
    || fail "init refused a checkout on a Vibe-only host"
  grep -q 'backend = "vibe -p' "$VREPO/.metronome/config.toml" \
    || fail "init wrote a backend this host cannot run"
  ok backend-choice
fi

# The convergence the skill tells an agent to run: the diff against the plan, in
# a throwaway repository, in both directions -- inside the plan and outside it.
CVERSE="$TMP/converge"
mkdir -p "$CVERSE/repo"
git -C "$CVERSE/repo" init -q -b main
git -C "$CVERSE/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
echo one > "$CVERSE/repo/a.txt"
git -C "$CVERSE/repo" add -A
git -C "$CVERSE/repo" -c user.name=t -c user.email=t@t commit -q -m "the base"
python3 -c 'import json,sys; json.dump({"version":1,"base_ref":"main","epics":[],"tasks":[{"id":"T-skill-converge","title":"stay inside","files":["a.txt"],"unchanged_files":["b.txt"],"acceptance":["it works"],"checks":["true"],"role":"implementer"}]}, open(sys.argv[1],"w"))' "$CVERSE/plan.json"
git -C "$CVERSE/repo" checkout -q -b metronome/T-skill-converge
echo two > "$CVERSE/repo/a.txt"
git -C "$CVERSE/repo" -c user.name=t -c user.email=t@t commit -q -am work
"$BIN" converge check --plan "$CVERSE/plan.json" --task T-skill-converge --repo "$CVERSE/repo" --base-ref main \
  | grep -q '^converged' || fail "converge check refused a diff that matches the plan"
echo three > "$CVERSE/repo/b.txt"
git -C "$CVERSE/repo" add -A
git -C "$CVERSE/repo" -c user.name=t -c user.email=t@t commit -q -m drift
"$BIN" converge check --plan "$CVERSE/plan.json" --task T-skill-converge --repo "$CVERSE/repo" --base-ref main \
  >"$CVERSE/out" 2>&1 && fail "converge check accepted a file the plan says must not change"
grep -q 'must not change but did: b.txt' "$CVERSE/out" || fail "converge check did not name the file that drifted"
ok converge-check

# `checks run` is the proof a task is done: green exits 0, red exits non-zero and
# names the failing command with its last line. The plans are written here so the
# test does not depend on a task in the example plan agreeing with a shell.
GREEN="$TMP/green.json"
RED="$TMP/red.json"
python3 -c 'import json,sys; json.dump({"version":1,"base_ref":"main","epics":[],"tasks":[{"id":"T-skill-0001","title":"prove it","files":["x"],"acceptance":["it works"],"checks":sys.argv[2:],"role":"implementer"}]}, open(sys.argv[1],"w"))' "$GREEN" true
python3 -c 'import json,sys; json.dump({"version":1,"base_ref":"main","epics":[],"tasks":[{"id":"T-skill-0001","title":"prove it","files":["x"],"acceptance":["it works"],"checks":sys.argv[2:],"role":"implementer"}]}, open(sys.argv[1],"w"))' "$RED" "echo 'ASSERT the proof failed'; exit 5"
"$BIN" checks run --plan "$GREEN" --task T-skill-0001 --cwd "$TMP" --state-dir "$TMP/state-green" >/dev/null \
  || fail "checks run refused a green check"
"$BIN" checks run --plan "$RED" --task T-skill-0001 --cwd "$TMP" --state-dir "$TMP/state-red" >"$TMP/red.out" 2>&1 \
  && fail "checks run reported a red check as green"
grep -q 'ASSERT the proof failed' "$TMP/red.out" || fail "the red check did not name its failing assertion"
python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["ok"] is False else 1)' \
  "$TMP/state-red/checks/T-skill-0001.json" || fail "the red report did not record ok=false"
ok documented-commands
# `send` queues before it announces, and says so when nobody is listening: a
# message that no session will read must never look delivered.
"$BIN" send --task T-skill-0002 --message "wake up" --state-dir "$TMP/state-send" >/dev/null 2>&1 \
  && fail "send reported success with no session listening"
grep -q 'wake up' "$TMP/state-send/inbox/T-skill-0002.jsonl" \
  || fail "send did not queue the message before failing"
ok parked-sessions
# Delivery refuses before it acts: no worktree, no push, no gh call.
"$BIN" deliver --task T-skill-0001 --plan "$GREEN" --state-dir "$TMP/state-deliver" --repo "$TMP" >/dev/null 2>&1 \
  && fail "deliver pushed a task that has no worktree"
ok delivery-refusals

# A question is a state, not a failure: it parks the task, the board shows it, and
# an answer clears it and reaches the next turn.
ASKPLAN="$TMP/ask/plan.json"
mkdir -p "$TMP/ask"
python3 -c 'import json,sys; json.dump({"version":1,"base_ref":"main","epics":[],"tasks":[{"id":"T-skill-ask","title":"decide","files":["x"],"acceptance":["it works"],"checks":["true"],"role":"implementer"}]}, open(sys.argv[1],"w"))' "$ASKPLAN"
"$BIN" ask --task T-skill-ask --question "EUR or USD?" --state-dir "$TMP/state-ask" >/dev/null \
  || fail "ask refused a question"
"$BIN" board --plan "$ASKPLAN" --state-dir "$TMP/state-ask" --json \
  | python3 -c 'import json,sys; rows=json.load(sys.stdin)["rows"]; sys.exit(0 if rows[0]["question"] == "EUR or USD?" else 1)' \
  || fail "the board did not show the question"
"$BIN" board --plan "$ASKPLAN" --state-dir "$TMP/state-ask" | grep -q '\[? EUR or USD?\]' \
  || fail "the board row does not name the question"
"$BIN" answer --task T-skill-ask --text "EUR" --state-dir "$TMP/state-ask" >/dev/null \
  || fail "answer refused an answer"
"$BIN" board --plan "$ASKPLAN" --state-dir "$TMP/state-ask" --json \
  | python3 -c 'import json,sys; rows=json.load(sys.stdin)["rows"]; sys.exit(0 if not rows[0].get("question") else 1)' \
  || fail "the board still shows an answered question"
ok questions
# The repository frames a turn without replacing the contract.
FRAMED="$TMP/framed"
mkdir -p "$FRAMED/.metronome"
cp "$ASKPLAN" "$FRAMED/.metronome/plan.json"
cat > "$FRAMED/.metronome/prompts.json" <<'JSON'
{"prefix": "You are working in the shop.", "roles": {"reviewer": {"suffix": "A review needs nothing more."}}}
JSON
"$BIN" prompt --task T-skill-ask --cwd "$FRAMED" | head -1 | grep -qx 'You are working in the shop.' \
  || fail "the repository prefix did not frame the turn"
"$BIN" prompt --task T-skill-ask --cwd "$FRAMED" | grep -q 'Change these files:' \
  || fail "the framing replaced the contract instead of wrapping it"
"$BIN" prompt --task T-skill-ask --cwd "$FRAMED" --role reviewer | grep -q 'A review needs nothing more.' \
  || fail "the role suffix did not apply"
ok prompts-json
# One review cycle, then a deployment on the merged base.
WORK="$TMP/reviewed"
mkdir -p "$WORK/.metronome"
git -C "$WORK" init -q -b main
printf 'deployed\n' > "$WORK/marker"
git -C "$WORK" -c user.name=t -c user.email=t@t add -A
git -C "$WORK" -c user.name=t -c user.email=t@t commit -q -m base
cat > "$WORK/.metronome/config.toml" <<'TOML'
[deploy]
command = "cat marker"
TOML
cp "$ASKPLAN" "$WORK/.metronome/plan.json"
# The turn that implemented the task keeps what it spent, and the sheet keeps its
# role: a review is one more turn of the same task, not a new one.
"$BIN" annex report --task T-skill-ask --phase done --role implementer --tokens 12345 \
  --state-dir "$TMP/state-review" >/dev/null || fail "annex report refused the implementer's turn"
"$BIN" review --task T-skill-ask --repo "$WORK" --state-dir "$TMP/state-review" \
  --plan "$WORK/.metronome/plan.json" --command "echo 'REVIEW: pass the diff stays inside the plan'" >/dev/null \
  || fail "review refused a first cycle"
python3 - "$TMP/state-review/agents/T-skill-ask.json" <<'PY' || fail "the review erased the implementer's role or its tokens"
import json, sys
annex = json.load(open(sys.argv[1]))
assert annex["role"] == "implementer", annex
assert annex["tokens"]["input"] >= 12345, annex
PY
"$BIN" review --task T-skill-ask --repo "$WORK" --state-dir "$TMP/state-review" \
  --plan "$WORK/.metronome/plan.json" --command "echo 'REVIEW: pass'" >/dev/null 2>&1 \
  && fail "a second review cycle was accepted"
"$BIN" deploy --task T-skill-ask --repo "$WORK" --state-dir "$TMP/state-review" --plan "$WORK/.metronome/plan.json" >/dev/null \
  || fail "deploy refused a configured repository"
"$BIN" board --plan "$WORK/.metronome/plan.json" --state-dir "$TMP/state-review" | grep -q '\[deploy: ok\]' \
  || fail "the board does not show the deployment"
printf 'dirty\n' >> "$WORK/marker"
"$BIN" deploy --task T-skill-ask --repo "$WORK" --state-dir "$TMP/state-review" --plan "$WORK/.metronome/plan.json" >/dev/null 2>&1 \
  && fail "deploy shipped a dirty tracked tree"
# Deploying is a whole-project act: standing in the checkout is enough, and the
# record lands under a reserved name, so nobody has to invent a task id to ship.
git -C "$WORK" -c user.name=t -c user.email=t@t commit -q -am deployed
(cd "$WORK" && "$BIN" deploy --state-dir "$TMP/state-review" >/dev/null) \
  || fail "deploy refused to run from inside the checkout with no flags"
python3 - "$TMP/state-review/agents/deploy.json" <<'PY' || fail "a bare deploy did not record itself"
import json, sys
assert json.load(open(sys.argv[1]))["deployed"] == "ok"
PY
ok deploy-no-flags
# A verdict wrapped in a transcript line still counts, and `[review] command` in
# the configuration names the reviewer without a flag on every call.
cat > "$WORK/reviewer.sh" <<'SH'
#!/bin/sh
echo '{"type":"text","text":"one sentence, then REVIEW: pass the config named the reviewer"}'
SH
chmod +x "$WORK/reviewer.sh"
python3 - "$WORK/.metronome/config.toml" "$WORK/reviewer.sh" <<'PY'
import sys
path, reviewer = sys.argv[1], sys.argv[2]
text = open(path).read()
if "[review]" not in text:
    text += f'\n[review]\ncommand = "sh {reviewer}"\n'
    open(path, "w").write(text)
PY
"$BIN" annex report --task T-skill-ask --phase done --state-dir "$TMP/state-cfgreview" >/dev/null \
  || fail "annex report refused the configured reviewer's task"
"$BIN" review --task T-skill-ask --repo "$WORK" --state-dir "$TMP/state-cfgreview" \
  --plan "$WORK/.metronome/plan.json" >/dev/null \
  || fail "review did not use the configured [review] command, or missed a wrapped verdict"
grep -q '"review": "pass"' "$TMP/state-cfgreview/agents/T-skill-ask.json" \
  || fail "the wrapped verdict was not recorded as pass"
ok review-verdict-anywhere
ok review-and-deploy

# An ops task: an operation, not a change. No worktree, no branch, no review --
# the command itself does the work and prints the evidence, and `run` must treat
# the report of that command as the proof, exactly like a code task's checks.
OPS="$TMP/ops"
mkdir -p "$OPS/.metronome"
git -C "$OPS" init -q -b main
printf 'x\n' > "$OPS/marker"
git -C "$OPS" -c user.name=t -c user.email=t@t add -A
git -C "$OPS" -c user.name=t -c user.email=t@t commit -q -m base
cat > "$OPS/.metronome/plan.json" <<'JSON'
{
  "version": 1,
  "base_ref": "main",
  "tasks": [
    {"id": "T-ops-0001", "title": "rename the machine", "kind": "ops",
     "acceptance": ["the machine answers under its new name"],
     "command": "printf 'renamed to olivier\\n'"}
  ]
}
JSON
"$BIN" plan check "$OPS/.metronome/plan.json" | grep -q 'PASS' \
  || fail "plan check refused an ops task that has a command and an acceptance"
"$BIN" run --task T-ops-0001 --plan "$OPS/.metronome/plan.json" \
  --state-dir "$TMP/state-ops" --repo "$OPS" --cwd "$OPS" --command "true" >/dev/null \
  || fail "run refused an ops task"
test -d "$TMP/state-ops/worktrees/T-ops-0001" \
  && fail "an ops task was given a worktree: an operation has no branch"
grep -q '"ok": true' "$TMP/state-ops/checks/T-ops-0001.json" \
  || fail "the ops command's output was not recorded as the proof"
grep -q '"renamed to olivier' "$TMP/state-ops/checks/T-ops-0001.json" \
  || fail "the ops command's own output is missing from the evidence"
grep -q '"phase": "done"' "$TMP/state-ops/agents/T-ops-0001.json" \
  || fail "a green operation was not recorded as done"
# The three commands that read a diff refuse an operation by name, and the
# refusal is the answer: capturing it keeps `pipefail` from turning the exit code
# itself into the test.
OPS_REFUSALS="$(
  "$BIN" review --task T-ops-0001 --repo "$OPS" --plan "$OPS/.metronome/plan.json" 2>&1 || true
  "$BIN" deliver --task T-ops-0001 --repo "$OPS" --plan "$OPS/.metronome/plan.json" 2>&1 || true
  "$BIN" converge check --task T-ops-0001 --repo "$OPS" --plan "$OPS/.metronome/plan.json" 2>&1 || true
)"
for refusal in 'no diff to review' 'no branch to push' 'no convergence to check'; do
  printf '%s' "$OPS_REFUSALS" | grep -q "$refusal" \
    || fail "an ops task was not refused by name at '$refusal'"
done
"$BIN" board --plan "$OPS/.metronome/plan.json" --state-dir "$TMP/state-ops" | grep -q '\[ops\] rename the machine' \
  || fail "the board does not mark an ops row"
ok ops-one-shot

# One sentence in, one sheet out, one tick: the gesture a session must prefer to
# hand-editing. A qualifier that cannot decide asks a question instead of
# inventing a file, and a sheet the plan refuses is rolled back, never dispatched.
DISP="$TMP/dispatch"
mkdir -p "$DISP/.metronome"
git -C "$DISP" init -q -b main
printf 'a\n' > "$DISP/a.txt"
git -C "$DISP" -c user.name=t -c user.email=t@t add -A
git -C "$DISP" -c user.name=t -c user.email=t@t commit -q -m base
printf '{"version":1,"base_ref":"main","tasks":[]}\n' > "$DISP/.metronome/plan.json"
cat > "$DISP/sheet.sh" <<'SH'
#!/bin/sh
echo 'thinking about it, here is my answer:'
echo '{"title":"label a.txt","files":["a.txt"],"acceptance":["a.txt carries the label"],"checks":["grep -q label a.txt"]}'
SH
cat > "$DISP/ask.sh" <<'SH'
#!/bin/sh
echo '{"question":"which label: short or long?"}'
SH
cat > "$DISP/blank.sh" <<'SH'
#!/bin/sh
echo '{"title":"nothing to change","files":[],"acceptance":["x"],"checks":["true"]}'
SH
chmod +x "$DISP/sheet.sh" "$DISP/ask.sh" "$DISP/blank.sh"
# Captured, not piped: the engine prints twice (the sheet, then the tick), and
# `pipefail` would report the SIGPIPE of `grep -q` leaving early as a failure.
DISPATCH_OUT="$("$BIN" dispatch "label a.txt" --repo "$DISP" --plan "$DISP/.metronome/plan.json" \
  --state-dir "$TMP/state-dispatch" --command "sh $DISP/sheet.sh" --dry-run 2>&1)" \
  || fail "dispatch refused a sound sentence: $DISPATCH_OUT"
printf '%s' "$DISPATCH_OUT" | grep -q 'dispatch T-' \
  || fail "dispatch did not turn a sentence into a sheet: $DISPATCH_OUT"
python3 - "$DISP/.metronome/plan.json" <<'PY' || fail "the sheet dispatch wrote is not a task with a valid id"
import json, re, sys
plan = json.load(open(sys.argv[1]))
task = plan["tasks"][0]
assert re.fullmatch(r"T-[0-9]{8}-[a-z0-9]{4}", task["id"]), task
assert task["files"] == ["a.txt"], task
assert task["acceptance"] and task["checks"], task
PY
"$BIN" dispatch "label a.txt" --repo "$DISP" --plan "$DISP/.metronome/plan.json" \
  --state-dir "$TMP/state-dispatch" --command "sh $DISP/blank.sh" --dry-run >/dev/null 2>&1 \
  && fail "a sheet with no file to change was dispatched"
python3 - "$DISP/.metronome/plan.json" <<'PY' || fail "a refused sheet was not rolled back"
import json, sys
assert len(json.load(open(sys.argv[1]))["tasks"]) == 1, "the refused sheet stayed in the plan"
PY
ASK_OUT="$("$BIN" dispatch "label a.txt" --repo "$DISP" --plan "$DISP/.metronome/plan.json" \
  --state-dir "$TMP/state-dispatch" --command "sh $DISP/ask.sh" --dry-run 2>&1 || true)"
printf '%s' "$ASK_OUT" | grep -q 'dispatch blocked: which label' \
  || fail "a qualifier's question was not reported as one: $ASK_OUT"
# A stream-json backend puts the model's answer inside a JSON string, escaped.
# The sheet must be found there too, or every maki project would look like a
# qualifier that answered nothing.
cat > "$DISP/stream.sh" <<'SH'
#!/bin/sh
printf '%s\n' '{"type":"message","content":[{"type":"text","text":"voici la fiche : {\"title\":\"label a.txt\",\"files\":[\"a.txt\"],\"acceptance\":[\"ok\"],\"checks\":[\"true\"]}"}]}'
SH
chmod +x "$DISP/stream.sh"
printf '{"version":1,"base_ref":"main","tasks":[]}\n' > "$DISP/.metronome/plan2.json"
STREAM_OUT="$("$BIN" dispatch "label a.txt" --repo "$DISP" --plan "$DISP/.metronome/plan2.json" \
  --state-dir "$TMP/state-stream" --command "sh $DISP/stream.sh" --dry-run 2>&1)" \
  || fail "dispatch could not read a sheet from a stream-json transcript: $STREAM_OUT"
printf '%s' "$STREAM_OUT" | grep -q 'dispatch T-' \
  || fail "a stream-json sheet was not turned into a task: $STREAM_OUT"
ok dispatch-stream-json

# A per-project state directory reaches the CLI by environment too: the engine
# exports it for the agents it starts, and an agent that calls `metronome ask`
# without flags must write where its own pipeline reads.
METRONOME_STATE_DIR="$TMP/state-ask" "$BIN" board --plan "$ASKPLAN" | grep -q 'T-skill-ask' \
  || fail "METRONOME_STATE_DIR is ignored: the board read the global state instead"
METRONOME_STATE_DIR="$TMP/state-ask" "$BIN" annex report --task T-skill-ask --phase done \
  --state-dir "$TMP/state-env" >/dev/null || fail "annex report refused the env state dir"
[[ -f "$TMP/state-env/agents/T-skill-ask.json" ]] || fail "--state-dir lost to the environment"
ok state-directory

# The phases the skill talks about are the phases the engine accepts.
for phase in running verifying done blocked dead; do
  grep -q "\`$phase\`" "$ROOT/docs/agent-sessions.md" || fail "docs/agent-sessions.md does not document the phase $phase"
done
ok phases

echo "PASS: the skill runs"
