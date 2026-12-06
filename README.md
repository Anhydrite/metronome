# Metronome

An autonomous delivery pipeline that runs as a [maki](https://github.com/Anhydrite/maki) plugin.

> [!WARNING]
> **The `no-mistakes` review gate runs its own agent, not maki.**
> With `[review] engine = "no-mistakes"`, the gate reads `agent:` from
> `~/.no-mistakes/config.yaml`. `agent: auto` picks the first native agent it
> detects — on this machine, `pi` — so the gate's review/fix/test steps run in
> `pi`, while Metronome's own roles keep running in maki. If `pi` fails with
> `401 api_key_expired` (provider `opencode-go`), the gate fails even though
> maki is healthy. To run the gate through maki, use `agent: acp:maki` with an
> `acp_registry_overrides` entry (`maki: maki acp`); to stay in maki only,
> switch `[review] engine` to `"model"`.

You bring an intention. Metronome turns it into tasks, asks the questions that block work, and drives each task through implementation, checks, review, merge and deploy. You stay the conductor: you set the tempo, answer what only you can answer, and read the delivery report.

**Two kinds of task.** Most sheets change code: files, checks, a branch, a review, a merge. Some intentions are operations -- rename a customer's machine, rotate a secret, drain a node. Those get `"kind": "ops"` and a `command` instead of files: no worktree, no branch, no review, and the command's own output is the evidence. One lane for code, one lane for the machine.

**One engine, two ways to drive it.** The pipeline is a binary (`metronome`) plus a JSON plan (`.metronome/plan.json`), with one tmux session per agent. A Vibe or maki session drives it through the shell (the `metronome-engine` skill says which command answers which question); the maki plugin adds the panel and the natural-language surface on top. No server, no protocol, nothing to keep alive between turns: the plan is a file, the sessions are tmux, and the board is the truth.

Metronome never writes code itself. It orchestrates five roles — qualifier, analyst, implementer, reviewer, deployer — each in its own session and git worktree, and it reports what the pipeline recorded, never what a model claimed.

## Why

A model saying "done" is not done. Metronome makes the pipeline the source of truth:

- **Checks are executable.** A task is done when its declared commands exit `0`, not when a model says so.
- **Review is exact.** The reviewer gates one commit SHA; if the branch moves during the review, the answer is refused.
- **Merge is proven.** `checks.suite` — the project-wide checks — runs on the base before the PR is merged, then the merged base is proven again. A red base is refused with cause `base_red`, naming the failing command, and the task resumes once the base is green: a task's own checks prove its branch, never the union.
- **Deploy is guarded.** Deploy starts only from `merged`, with a really merged PR, green checks and an existing `deploy.md`.

## Turning a session into a Metronome session

The skill is the whole interface: install it once, then any session in the project
can drive the pipeline.

```bash
./scripts/install.sh                 # binary, skill (maki and vibe), plugin
```

In Vibe, `/` lists the skill as a command — it is user-invocable, exactly like a
slash command:

```
/metronome-engine do the whole job on this project
/metronome-engine where does the pipeline stand?
```

Typing the name alone is enough to switch the session: `/metronome-engine`. The
same over one sentence works too ("use the metronome-engine skill") — the skill's
description is what makes an agent reach for it — but the slash command is the
explicit way to say *this session is a Metronome session now*. After a reinstall,
`/reload` makes the session re-read the skill from disk.

maki reads the same file from `$MAKI_CONFIG_DIR/skills/metronome-engine/`; its
`/metronome` plugin adds the panel on top of the same binary.

## Quick start

```bash
./scripts/install.sh                    # installs what is missing, then binary, skill, plugin
metronome init                          # writes .metronome/plan.json and .metronome/config.toml
metronome doctor                        # is this checkout usable from a session? every gap is named
```

Write the tasks you want. One file per idea keeps two merges from colliding:

```json
{
  "version": 1,
  "base_ref": "main",
  "epics": [{"id": "E-shop-0001", "title": "the shop"}],
  "tasks": [
    {"id": "T-shop-0001", "title": "add a CSV export",
     "files": ["app/export.py", "tests/test_export.py"],
     "acceptance": ["the orders page can export CSV"],
     "checks": ["python3 -m pytest tests/test_export.py"]}
  ]
}
```

```bash
metronome plan check                    # a blocking finding is answered by editing the sheet
metronome tick --max-parallel 4         # one tmux session per agent, starts what is ready
metronome status --watch                # the board, refreshed, read-only
metronome tick --deliver-merge          # push, open the PR and merge what is green
metronome deploy                        # the repository's [deploy] command, on the merged base
```

A turn that cannot decide asks instead of guessing: `metronome ask --task T-… --question "…"`
parks it `blocked` with the question on the board, and `metronome answer --task T-… --text "…"`
records the decision and wakes the parked session with it. A reviewer gets exactly one
cycle (`metronome review --task T-… --repo .`), and a second call is refused by name.

Each project keeps its own state, so two boards never mix:

```bash
metronome tick --state-dir .metronome/state     # per project, next to the plan
export METRONOME_STATE_DIR="$PWD/.metronome/state"   # or once, for the session
```

The agents the engine starts inherit that variable, so an `ask` they make without
flags lands where their own pipeline reads. The default is global
(`~/.local/state/metronome`) and is fine for a single project.

The backend is the command one turn runs, with the task prompt on its stdin:

```toml
[engine]
backend = "vibe -p --approval-policy auto-approve --output text --max-turns 20"
# or: backend = "maki -p --output-format stream-json"
```

A repository frames its turns without rewriting them: `.metronome/prompts.json` takes a
global `prefix`/`suffix` and one per role (`roles.reviewer.suffix`), and
`metronome prompt --task T-… [--role reviewer]` prints the exact string an agent receives.

Leave whenever you like. The agents run in their own tmux sessions and keep going; come
back with `metronome status` — a new session, another terminal, the next day.

## Installation

Requirements: `git`, `gh` (authenticated for delivery), `tmux`, `python3` with `jsonschema`
for the validators, and `cargo` to build the engine. The installer installs whatever is
missing with the machine's own package manager (apt-get, dnf, apk, pacman, zypper, brew)
and then Rust from rustup when cargo is absent; `INSTALL_DEPS=false` only tells you what is
missing, and `--dry-run` always stops at the advice. A machine without Rust can install from
a binary instead: `./scripts/install.sh --binary PATH`.

```bash
git clone https://github.com/Anhydrite/metronome.git
cd metronome
./scripts/install.sh
```

The installer copies `maki/lua/` into `$MAKI_CONFIG_DIR` (default `$XDG_CONFIG_HOME/maki`, else `~/.config/maki`) and merges `init.lua` and `plugin.toml` without overwriting what you already have. Run `/reload` in maki, then bind a project:

```text
/metronome init
/metronome submit Add a CSV export to the orders page
```

`/metronome init` creates the project state, copies `config.toml` and the prompts, and asks for the model specs. `/metronome submit` starts qualification.

### Mandatory preflight

`/metronome init` runs a mandatory preflight before it binds the project, and refuses the binding when it fails. The preflight runs the five verifications in one pass and reports every failure, not just the first:

1. **git identity** — `user.name` and `user.email` are set and non-empty in the repository.
2. **Test commit** — a probe commit passes in a throwaway worktree cut from the base branch, so a blocked commit (identity, pre-commit hook, permissions) surfaces here instead of in the first task.
3. **Executable declared checks** — the program word of every command in `[checks]` resolves on `PATH`, so a check naming a missing program fails here rather than at exit 127 mid-task. The preflight proves the program word resolves; it does not resolve the rest of the command or its runtime dependencies (a `npm` present while `node` is absent still passes this check).
4. **Origin base branch** — the repository has an `origin`, and that `origin` has the declared base branch.
5. **Locale and toolchain** — every git and check child runs under `LC_ALL=C`, and `python3` imports `jsonschema` for `scripts/validate.sh`.

A failed verification refuses the binding with a message that names the check, the exact command that failed and the fix; nothing is written, and there is never a silent success. `/metronome config` runs the same preflight before it rewrites `config.toml`.

## Commands

The engine is the surface that always exists, from any shell:

| Command | What it does |
| --- | --- |
| `metronome init` | Write `.metronome/plan.json` and `.metronome/config.toml` for this checkout. |
| `metronome doctor` | Name every gap that would stop a session; the exit code is the verdict. |
| `metronome plan check` | Refuse a plan whose sheets are unusable, by name. |
| `metronome board` / `status [--watch]` | Every task with its phase, question, review verdict and deployment. |
| `metronome tick [--max-parallel N] [--deliver-merge]` | One launcher pass: start, reap, deliver; never sleeps. |
| `metronome ask` / `answer` | Park a task on a question; record the human's answer and wake it. |
| `metronome review` | One review cycle per task, refused on the second call. |
| `metronome deploy` | The repository's `[deploy]` command, on the fetched and fast-forwarded base. |
| `metronome prompt` | The exact prompt an agent would receive, framed by `prompts.json`. |
| `metronome checks run` / `converge check` | The task's own checks; the diff against the declared files. |
| `metronome run` / `serve` / `send` | One turn in a worktree; a parked session; the message that wakes it. |
| `metronome deliver` / `daemon` / `config show` | Push and open the PR; the loop; where every setting comes from. |

In maki, the same pipeline is reachable as subcommands of one `/metronome` dispatcher, with a
panel and natural-language routing on top.

| Command | What it does |
| --- | --- |
| `/metronome init` | Ask the config questions, run the mandatory preflight, then bind the project (state, config, prompts). Use `--defaults` to accept every default, or `key=value` to answer. |
| `/metronome submit <intention>` | Qualify an intention into tasks. `fast` / `full` / `auto` set the complexity. |
| `/metronome status [id]` | Show every task, or one task in detail. |
| `/metronome answer` | Open the pending question round. |
| `/metronome calibrate` | Generate `review-rules.md` from the repository. |
| `/metronome retry <id>` | Restart a failed task from its last stable phase; the kept branch and open PR are reused. |
| `/metronome abandon <id>` | Archive a task, then prune its PR and branches. Explicit abandonment is the only cleanup trigger. |
| `/metronome prune` | Reconcile GitHub with the journal. Only explicitly abandoned tasks, or tasks gone from the journal, are cleaned; every non-terminal task — including `failed` and `stalled` — is preserved whole with its branch, open PR and checkpoints so `metronome_retry` can resume it. The report names the reason per task: `kept (failed, retryable)`, `deleted (abandoned)` or `deleted (gone)`. |
| `/metronome stop <id>` | Cancel an in-flight task, park it as abandoned, then prune its PR and branches. |
| `/metronome delete <id>` | Remove a task from the panel and status; a snapshot is kept in the archive and its PR and branches are cleaned up in the background, since a deleted task is gone from the journal. |
| `/metronome archive` | List the snapshots kept for deleted tasks. |
| `/metronome config [key=value ...]` | Show the project configuration, or update it in place. |
| `/metronome panel` | Open, close or toggle the live panel. |
| `/metronome resume` | Restart tasks interrupted by a reload. |
| `/metronome feedback <id>` | Rate a review's findings to calibrate the reviewer. |
| `/metronome on` | Natural-language routing: a plain request calls the matching tool. |
| `/metronome off` | Turn natural-language routing off. |

The same surface is exposed to the agent as twelve tools: `metronome_submit`, `metronome_status`, `metronome_answer`, `metronome_retry`, `metronome_abandon`, `metronome_prune`, `metronome_stop`, `metronome_delete`, `metronome_archive`, `metronome_calibrate`, `metronome_config`, `metronome_panel`. `metronome_config` reads the config and, with `answers`, updates it in place — merged with the config on disk, so changing one model does not reset the checks or the merge/deploy policy.

Prune only ever removes the work of a task that was explicitly abandoned (`metronome_abandon`, `metronome_stop`, `metronome_delete`) or that has disappeared from the journal. A `failed` or `stalled` task is not dead: it keeps its branch, its open PR and its checkpoints, and `metronome_retry` resumes it and reuses the already-open PR instead of closing it and opening another. Each prune report line carries its reason, so a preserved task reads `kept (failed, retryable)` and a cleanup reads `deleted (abandoned)` or `deleted (gone)`.

### Natural-language mode

`/metronome on` makes the pipeline listen to plain requests. While it is on, a prompt hint evaluated before every run tells the agent to call the matching tool instead of answering in prose: "add a CSV export task" calls `metronome_submit`, "where is T-…" calls `metronome_status`, "abandon T-…" calls `metronome_abandon`, and so on. A message that is not a Metronome request is answered normally. The flag lives in the project state directory, is read on every run, and `/metronome off` takes effect on the next turn. While the mode is on, the main session is guarded: `write`, `edit` and `bash` are refused, so the agent cannot bypass the pipeline or touch a protected path.

## Live panel

`/metronome panel` opens a floating window ordered by what needs you:

1. **questions** — tasks blocked on an answer (`a` to answer).
2. **failures** — `failed` or `stalled` tasks (`r` to retry).
3. **review ready** — `reviewing`, `changes_requested` or `pr_open` (`Enter` to read).
4. **in progress** — everything still moving.

`Enter` focuses the selected task's transcript, `Space` peeks without attaching and offers a reply, `+`/`-` rates a finding, `j`/`k` move, `q` or `Esc` closes. The keys are bound to the panel's own buffer, so the focused window never swallows them. The panel redraws on `TaskStatusChanged` and `TurnEnd`; it does not poll.

The panel is **two columns**: one request per line on the left, a separator, and the selected request's PERT schema on the right. `j`/`k` move between requests and redraw the schema; `v` toggles quiet/verbose and `q` closes. The schema draws the request's dependency tree as an indented `├─▶`/`└─▶` tree, with terminal tasks dimmed so an edge to an already-merged prerequisite stays visible.

The panel opens in **quiet mode**: progress lines pushed by the agent are dropped, and `Space` hides the agent's notes. What needs you — a blocked question, a failure, a review to read — keeps its detail. Press `v` to switch to verbose and back; the footer shows the current choice.

## How it works

One task moves through a fixed set of states, and every move is one event in `state.jsonl`:

```text
draft -> qualifying -> awaiting_answers -> qualifying
      -> ready -> running -> verifying -> reviewing
      -> changes_requested -> running
      -> pr_open -> merging -> merged -> deploying -> deployed
```

`failed`, `stalled` and `abandoned` are reachable from the active states. Each phase is owned by a module:

1. **Qualify** — `qualify.lua` turns the intention into task sheets with declared files, checks and acceptance criteria. A task that asks a question is parked in `awaiting_answers`.
2. **Analyze** — `analyze.lua` checks the sheets against each other: duplicate titles, missing or cyclic dependencies, gate coupling (a check that runs a file another task owns, which deadlocks when the owner waits on this task), empty checks. A blocking finding keeps the task in `qualifying`. Overlapping files and identical file sets are informative (`minor`) findings only, and cross-task rules compare only tasks cut from the same `base_ref` — two epics are never compared.
3. **Implement** — `implement.lua` creates the worktree from the fresh base, checkpoints the starting SHA, runs the implementer, commits and pushes.
4. **Verify** — `checks.lua` runs the declared commands in the worktree. A red check rolls back to the checkpoint and sends the task back to `running`.
5. **Converge** — `converge.lua` compares the diff with the declared files. A missing or unexpected file gets one repair turn; the verdict is the diff, never the model's word.
6. **Review** — `review.lua` reads the exact HEAD SHA, refuses a protected path before any model call, then asks the reviewer for structured findings. The loop is bounded, then escalates to a human.
7. **PR** — `git.pr_open` creates the pull request, stores it on the task and moves it to `pr_open`.
8. **Merge** — `merge.lua` rebases on the fresh base, squash-merges through `gh`, and re-runs the checks on the merged base.
9. **Deploy** — `deploy.lua` requires a merged PR, a green checks report and an existing `deploy.md`, asks for confirmation, then runs the plan.

The scheduler (`pipeline.lua`) decides what may run, never how a step runs: dependencies must be `merged` or `deployed`, `max_parallel` is the hard cap, and a stale task is flagged and surfaced in the panel. Declared files never bound parallelism — two tasks that share a file run at the same time in separate worktrees, and any conflict is resolved at merge.

### Epic branches

One intention can qualify into several tasks. Those tasks never merge into the project base directly: qualification cuts an epic branch `metronome/epic/<slug>-<first-task-suffix>` from the fresh base, pushes it, and cuts every subtask from it. A subtask opens its PR against the epic branch, merges there, re-runs its checks on that branch and stops at `merged` — it never deploys. Once every subtask is merged, a single `epic` task opens the one PR from the epic branch to the project base, merges it, re-runs the declared checks on the merged base, and only then deploys. An intention that produces exactly one task is unchanged: it merges into the project base and deploys as before.

## Recovery

A failure is a state, not a verdict. No transient failure — git identity, network, a missing binary, a timeout, a killed process, a dead session, a quota or a 429 — permanently condemns a task.

- **Nothing is thrown away.** A failed task keeps its worktree, its branch, its checkpoints and its transcript. It restarts from the last stable state, never from scratch.
- **Bounded automatic retry.** `recover.lua` classifies the error into a closed, typed cause with an actionable remedy, then retries with exponential backoff, capped at 3 attempts, 30 s base and 900 s max (`recover.DEFAULTS`). The scheduler never stops because a task is `failed`; each run is spawned on its own, so a retry never blocks the drain.
- **Visible diagnosis.** `metronome_status` and `/metronome status <id>` expose, per task, the `checkpoint` to resume from, the typed `last_error` and the `retry_action` (`auto_retry`, `human` or `none`).
- **Manual relaunch.** `/metronome retry <id>` resumes a failed task from its last checkpoint; `/metronome resume` relaunches tasks interrupted by a `/reload`. Human escalation is the last resort, only when a retry is impossible.

## Architecture

Metronome is a set of Lua modules under `maki/lua/metronome/`, a JSONL journal, and a scheduler.

- **State** — `state.jsonl` is append-only; `state.json` is a projection for the panel and for humans. A torn last line is dropped on replay, so a crash costs at most the event being written.
- **Roles** — each role resolves to a model, a thinking level, a tool whitelist and a markdown prompt. A missing role or an unknown model fails before a session is opened.
- **Runtime** — `runtime.lua` is the table the tools and commands call; it owns the state paths and drives one submit through qualify, implement, checks, converge, review, PR, merge and deploy.
- **Security** — diffs, transcripts and command output are wrapped in `<<<METRONOME_UNTRUSTED ...>>>` sentinels and treated as data. Protected paths are blocking before a model is called. The implementer refuses to commit on the base branch: every change reaches `main` through a pull request.

See [docs/architecture.md](docs/architecture.md) for the module map, the state machine and the full lifecycle.

## Configuration

Each bound project owns a `config.toml` in its state directory (`~/.local/state/maki/metronome/<slug>/`). It names the repository, the base branch, the model and thinking level of every role, the checks, the review bound, the merge policy and the deploy plan. A typo or an unknown model fails at load time with a message that names the role.

See [docs/configuration.md](docs/configuration.md) for every key, its default and a worked example.

## Repository layout

```text
metronome/
├── maki/                  # installed into ~/.config/maki
│   ├── init.lua
│   ├── plugin.toml
│   └── lua/metronome/     # modules, tools, commands, ui/
├── agents/metronome.md    # the primary agent card
├── prompts/               # role prompts and _global.md
├── schemas/               # config, task and event contracts
├── templates/             # config.toml, deploy.md, review-rules.md
├── scripts/               # install, validate, e2e
├── tests/                 # Lua, shell, end-to-end and the 16-task stress harness
├── docs/                  # architecture, configuration, spike notes
└── system-prompt.md       # the operating manual
```

## Validation

```bash
./scripts/validate.sh   # schemas, prompts, config coherence
./scripts/e2e.sh        # full lifecycle on a throwaway repository
./scripts/e2e-shop.sh   # e-commerce scenario: products, accounts, orders, retry loop
./scripts/e2e-tmux.sh   # realistic proof: a real repo, a tmux session, a deployed task
./scripts/e2e-stress.sh # 16 parallel intentions over a throwaway repo, bounded in time
tests/stress-e2e.sh     # full-scale CI gate around scripts/e2e-stress.sh
tests/run-lua.sh        # Lua unit and integration suite
tests/stress16.sh       # real 16-task run + simulated-loss control (invoked explicitly)
tests/loss-verifier-selftest.sh  # T0: prove the loss verifier detects a simulated loss
tools/lint-structure.py # structural ratchets; --report prints new baselines
tools/metronome-stats.py # delivery report projected from state.jsonl
evals/run.sh            # prompt evals: recorded answers in CI, --live for a real run
tests/lint-structure.sh # T0: prove each ratchet refuses to be loosened
```

`docs/agent-trust-criteria.md` is the checklist this repository is held to: every criterion names the mechanism that enforces it, and `tools/lint-structure.py` parses the table, so a criterion that cites a file nobody wrote fails the gate instead of becoming a wish.

`scripts/validate.sh` refuses drift between `roles.lua`, the prompts, the config schema and the template, and runs `tools/lint-structure.py` — the static layer Lua has no compiler for: no duplicated document, `AGENTS.md` stays a symlink to `system-prompt.md`, and the comment and module-size ratchets can only go down (`--report` prints new baselines). `tests/lint-structure.sh` proves each ratchet refuses to be loosened, and `.github/workflows/ci.yml` runs these gates on every push and pull request. `scripts/e2e.sh` creates a throwaway repo, a bare remote and a fake `gh`, then drives init, submit, questions, implementation, review, merge, deploy, resume and the protected-path guard end to end.

`tests/stress16.sh` is the 16-task loss harness: it runs 16 tasks on one shared base, drives them through `tests/e2e/stress_driver.lua` and verifies the fresh final base with `tests/loss_verify.py` against `tests/stress16/plan.json`. It proves the union invariant — every change a task asked for is present in the final base, a shared file holds the union of every task's changes (never one task overwriting another at a rebase or squash), and no file or hunk disappears unless a task explicitly asked for it. Any loss fails the harness by naming the task, the file and the hunk. It is a standalone test, invoked explicitly outside `scripts/validate.sh` (like `tests/parallel-harness.sh`), so validation never runs 16 extra worktrees.

`tests/loss-verifier-selftest.sh` is the T0 that runs first: it proves the verifier detects a simulated loss — a marker line removed, a shared hunk overwritten, a created file deleted — before the verifier is trusted on the real run. A negative control that passes is treated as a harness failure.
`scripts/e2e-stress.sh` is the parallel stress proof: it generates 16 independent intentions (20 to 60 files each, at least four deliberately sharing the same files so real merge conflicts occur), runs them under `project.max_parallel = 16` with unattended merge and deploy, follows the journal until every task is terminal, and requires **16/16 merged (or deployed)** with 0 failed, 0 stalled, 0 abandoned, every PR actually merged (judged by the verified fake `gh` and the pushed remote), a green base after each merge, no orphan process, no git residue and no overrun of `max_parallel`. The whole run is bounded: `--timeout` is a hard wall-clock budget (default 300s) shared by the base phase and the run phase, and model turns are scripted so a CI run costs nothing. Any deviation exits non-zero with `FAIL: TASK <id>: <cause>`, naming the failing task and the cause. `tests/stress-e2e.sh` is the real-execution entrypoint beside the other E2E proofs: it runs `scripts/e2e-stress.sh` at full scale (16 tasks, `--keep`) and judges the harness's own `PASS` line together with the artifacts it leaves behind, so the 16/16 contract and the `--timeout` bound are exercised by the same command CI runs.
