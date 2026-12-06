# Architecture v2 — portable engine, JSON truth, tmux agents

Status: proposal (not implemented). Supersedes nothing yet; `docs/architecture.md` still
describes master (`dbf8e25`).

## The change in one sentence

Move the engine out of the harness: task definitions and their organisation become JSON in
the repository, the loop becomes a portable process driven by a **skill**, each agent runs in
its own **tmux session**, and the maki plugin shrinks to a read-only visual panel.

## Why

Today the engine *is* a maki plugin. `maki/lua/metronome/runtime.lua` (6687 lines) plus its
collaborators (30 542 lines of Lua in total) call `maki.agent.session` / `maki.session.prompt`
to run a turn, `maki.fn.jobstart` for checks, `maki.env.state_dir` for state, and
`maki.ui`/`maki.keymap` for the panel. Consequences:

- no maki, no Metronome: the orchestration is not portable to another harness;
- the loop lives in the process the user opened, so closing the session stops the engine
  (or forces a resume dance);
- task definition and runtime state share one append-only journal outside the repository, so
  a plan is not reviewable in a diff and not shareable by the repository itself;
- the panel, the scheduler and the model calls are one artefact, so the visual layer cannot
  be replaced without touching the engine.

## Target shape

```
skill (markdown)  ──►  metronome CLI (single binary)  ──►  supervisor  ──►  tmux sessions
   prompts                 plan/status/dispatch              loop             one per agent
        │                        │                            │                    │
        └────────────────────────┴──────────► state JSON in-repo / runtime JSON out-of-repo
                                                     │
                                        maki plugin (panel) reads only
```

### 1. Truth: JSON in the repository

`.metronome/` in the repository holds what a human should review in a diff:

```text
.metronome/
  config.toml            bound project configuration (unchanged shape)
  plan.json              epics, tasks, dependencies, files, acceptance, checks
  tasks/<id>.json        one task, when the plan grows large
  schemas/*.json         pinned contracts (task, plan, event)
```

`plan.json` carries the organisation the user asked for: epics, ordering, `depends_on`,
`files` / `may_change` / `unchanged_files`, `acceptance`, `checks.commands`, `base_ref`. It is
the only thing qualification writes; a plan change is a normal commit.

Runtime facts never enter the repository — they change every minute and would poison every
diff:

```text
$XDG_STATE_HOME/metronome/<slug>/
  state.json             projection, rebuilt from the journal
  events.jsonl           append-only journal (same discipline as today)
  agents/<task>.json     the annex file: tmux session, pid, model, tokens, elapsed, phase
  runs/<task>/           prompt, transcript, check logs
  checks/<task>.json     last checks report
```

### 2. Substrate: one tmux session per agent

- Naming: `metronome/<task-id>` for agents, `metronome.supervisor` for the loop. A session
  carries its own status as tmux user options, so an overview needs no file parse:

  ```
  tmux set-option -t metronome/T-0042 @metronome_task T-0042
  tmux set-option -t metronome/T-0042 @metronome_phase verifying
  tmux set-option -t metronome/T-0042 @metronome_started 1796503847
  tmux ls -F '#{session_name} #{@metronome_task} #{@metronome_phase} #{@metronome_started}'
  ```

- The agent session runs `maki -p --output-format stream-json "<rendered role prompt>"` (or
  any configured backend: the command is a template in `config.toml`, never hard-coded), and
  a small wrapper streams the JSON events into `agents/<task>.json` (tokens, model, duration,
  last tool) and into `events.jsonl`. The wrapper is the only writer of that file, so there is
  one writer per session and no lock contention.
- Done means **parked, not dead**: the agent session ends its turn, writes `phase = done` (or
  `blocked` with a question), and waits on `tmux wait-for metronome-<task-id>`. The supervisor
  — or the user reopening the primary session — sends the next step with
  `tmux wait-for -S metronome-<task-id>` and the prompt on the session's stdin FIFO. No session
  is restarted to hand it new work, and nothing is lost while the user is away.

### 3. The loop outlives the primary session

`metronome daemon` runs in `metronome.supervisor`, detached from any user terminal: it drains
the plan (dependencies, `max_parallel`, slot waits, retries, stall detection — the existing
scheduler semantics, re-implemented), spawns and reaps agent sessions, and appends every
decision to the journal. Two fallbacks keep the engine usable without a daemon:

- `metronome tick` performs one drain pass and exits — so a skill alone, in a plain harness,
  can drive the whole pipeline by calling it in a loop;
- the primary session (the user's `metronome` session, open or not) is only a *view plus a
  gate*: it asks the questions, shows progress, and triggers `proceed` after a batch.

Supervision of the supervisor: `systemd --user` unit when available, otherwise `tmux
set-hook`/a respawn loop; the state projection makes a restart idempotent.

### 4. The skill is the interface, the plugin is comfort

`skills/metronome/SKILL.md` teaches the agent the vocabulary — `metronome status`, `submit`,
`answer`, `retry`, `proceed`, `logs`, `wait` — and the discipline (never poll with sleep, never
invent an answer, report the ids). Prompts move from `prompts/*.md` to `skills/metronome/
prompts/*.md` and stay plain files rendered by the CLI (`metronome prompt implementer T-0042`).

The maki plugin keeps `ui/panel.lua` + `ui/render.lua` (+ the `/metronome` dispatcher as thin
shells over the CLI) and loses every scheduling, model and git call. It reads `state.json` and
the JSONL tail; it writes nothing but UI state.

Started: `maki/lua/metronome/engine.lua` is now the only place the plugin runs the
binary — `board --json`, `plan check`, `config show`, decoded, with the engine's own
refusal sentence kept. `tests/lua/engine_test.lua` drives a fake `metronome` script,
so the argv and the parsing are proven without a Rust build. What is left is the
deletion: `pipeline.lua` still decides, and the implementation, checks,
convergence and recovery are already the engine's (`metronome run`, `checks
run`, `converge check`, the typed annex). T-20261205-lu4a in `.metronome/plan.json`
is the last cut, with its acceptance spelled out.

### Scope, decided

The Rust engine replaces the Lua pipeline for **every** project Metronome drives --
not only this checkout. The tools the plugin exposes keep their names
(`metronome_submit`, `metronome_status`, `metronome_answer`, `metronome_retry`,
`metronome_proceed`, `metronome_logs`, `metronome_wait`) and are implemented over
the CLI, so a habit and a prompt do not break when the machinery under them does.
And a sheet owns its checks: `tests/docs.sh` belongs to one task, never to a
neighbour that happens to run it.

### 5. Language

Rust, single static-ish binary (`metronome`) installed by `scripts/install.sh`: no runtime
dependency, `serde`/`serde_json` for the contracts, `clap` for the CLI, `nix`/`libc` for
process groups (the dash/`kill -- -PGID` bug of #186 is a shell artefact that disappears),
`git` and `gh` shelled out exactly as today. The Lua suite is replaced by Rust unit tests plus
the existing shell E2E harnesses (`scripts/e2e.sh`, `scripts/e2e-tmux.sh`), which keep judging
the real lifecycle in real tmux sessions.

## Open decisions

1. **Agent backend in a tmux session.** Recommendation: a command template in `config.toml`
   (`maki -p --output-format stream-json {prompt}` by default, `claude -p`, `opencode run` as
   alternatives). The wrapper parses only the fields it needs and treats an unknown event as
   opaque text.
2. **Where the plan lives.** Recommendation: in-repo `.metronome/plan.json`, runtime in the
   state dir. A repository that does not want the file tracked can `.gitignore` it; the engine
   reads both places.
3. **What runs the loop by default.** Recommendation: foreman = `metronome daemon` in
   `metronome.supervisor`, plus `metronome tick` as the skill-only path. A harness hook is
   optional sugar, never required.
4. **Migration.** Strangler, in four cuts, each one green on its own: (a) JSON plan + `status`
   /`submit` in Rust, journal still written by Lua; (b) dispatch through tmux + `agents/*.json`
   while implement/checks/review stay Lua; (c) move implement/checks/review/merge to Rust and
   delete the Lua orchestration; (d) shrink the plugin to the panel. The old repo state and
   worktrees stay readable throughout, and every cut is verified in real tmux.

## What this fixes by construction

- Closing the session no longer stops anything (`metronome.supervisor` owns the loop).
- A plan is diffable, reviewable and shareable by the repository.
- A red check can name its own failing assertion: the report is written by the CLI, which
  keeps head **and** tail of a truncated output instead of `text:sub(1, limit)`
  (`maki/lua/metronome/checks.lua:33` today).
- A turn that drifts outside its declared files is `blocked`, named by the diff, never `done`
  (`metronome converge check`: `files` / `may_change` / `unchanged_files` against
  `git diff --name-only base...HEAD`).
- No harness API in the engine path: the checklist of maki calls above becomes a checklist of
  zero.

## What already exists (cut a, partially)

The session half of this proposal is implemented and tested, not sketched:

- `schemas/plan.schema.json` + `engine/examples/plan.json` — the in-repository plan
  contract, judged by `tools/validate-plan.py` in `scripts/validate.sh`.
- `engine/` — the `metronome` binary: `plan check` (contract, dependencies,
  cycles, empty sheets), `annex report` (one file per sub-agent plus the tmux
  user options of its session), `board` (plan + annexes, text or JSON).
- `engine/tests/tmux.rs` — a real tmux session, reported through the real binary
  and read back with `tmux ls -F`.
- `scripts/test-engine.sh` and an `engine` job in `.github/workflows/ci.yml`.
- The supervisor: `metronome run` (one turn, prompt rendered from the task, log,
  tokens, annex `done`/`blocked`), `metronome tick` (one drain pass: start,
  dead, wait) and `metronome daemon`. The backend is a command template, so the
  tests drive the whole loop in real tmux with a shell script instead of a model.

- Failure policy: a failed turn is typed (`quota`, `timeout`, `network`,
  `unknown`), the announced window is parsed and the retry planned on it; a parked
  session is woken rather than duplicated. At most three attempts.
- Delivery: `metronome tick --deliver` closes the loop on its own -- a task whose
  turn is done, whose checks are green and which has no PR yet is pushed and
  opened once; `metronome deliver` pushes the task branch and opens the PR, refusing
  a task with nothing to push, no checks report, or a red one; `--gh` is a command
  so the tests run against a fake GitHub. Merge is opt-in (`--merge`).
- Worktrees: `metronome run --repo …` gives each task `<state>/worktrees/<task>`
  on `metronome/<task>`, reuses it by git's own canonical answer (no
  `worktree_exists` loop), and commits only what the turn changed.
- Parking: `metronome serve` is what a session runs -- one turn, then it waits on
  its tmux channel; `metronome send` queues an instruction and wakes it, so a
  finished agent waits instead of dying with its context.
- Checks: `metronome checks run` runs the task's declared commands in its worktree,
  writes `<state>/checks/<task>.json`, and `run` refuses to report `done` on a
  backend's claim alone -- a red check parks the task `blocked` with the failing
  assertion named (head+tail bound, the same defect fixed in Lua at `6692bea`).
- Configuration: `.metronome/config.toml` read from the repository (the same file
  the plugin validates), with `metronome config show` naming the source of every
  value, and `[engine].backend` as the template a session runs.

See `docs/agent-sessions.md` for the contract. Still missing from the proposal:
the skill that drives the loop, the prompt files under `skills/metronome/`, and
moving implement/checks/review/merge out of Lua (cut c).
