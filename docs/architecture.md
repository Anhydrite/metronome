# Architecture

Metronome is a maki plugin: a set of Lua modules loaded from `~/.config/maki/lua/metronome/`, a JSONL journal, and a scheduler. It orchestrates model sessions; it does not contain a model and it does not write code.

## Modules

Every module returns a table and never raises into maki. Fallible functions return `(value, err)`, and the pipeline steps take their collaborators as injected options so they can be tested without a model, a repository or a session.

| Module | Responsibility |
| --- | --- |
| `config.lua` | Parse and validate `config.toml` against the schema subset the host can read. |
| `state.lua` | Append-only journal, projection, task CRUD and the legal transition table. |
| `roles.lua` | Resolve a role name to its model, thinking level, tool whitelist and prompt files. |
| `runner.lua` | Open a maki subagent session for one role, with retry, timeout and logs. |
| `git.lua` | Single-flight `fetch` (one in-process registry per repository + remote + arguments), worktree, branch, commit, push, diff, the `gh` PR calls (`pr_create`, `pr_view`, `pr_close`, `pr_comment`), and `classify`, which names ref-lock contention as the transient, retryable `git_lock`. |
| `qualify.lua` | Turn an intention into task sheets, with a repair pass and a question list. |
| `questions.lua` | Deduplicate, rank and cap a question round; write answers back to every source. |
| `analyze.lua` | Cross-task structural and semantic analysis; gate `qualifying -> ready`. |
| `preflight.lua` | Prove the environment before binding: git identity, a throwaway probe commit, declared commands on `PATH`, the base branch on `origin`, and `python3` importing `jsonschema`; structured, actionable failures in one pass. |
| `engine.lua` | Run the portable engine (`metronome run`, `checks run`, `converge check`, `board`, `plan check`, `config show`, an annex failure) and expose its verdicts; the engine owns the task worktree. |
| converge (engine) | Compare the diff with the task's three declared lists — `files` (must change), `may_change` (may change), `unchanged_files` (must not change); one repair turn on a missing, unexpected, unchanged or contradictory file, and a report exposing the comparison as `missing`, `unexpected`, `unchanged` and `optional`. |
| `actions.lua` | The four commands a human drives by hand — ask, answer, review, deploy — each a thin call of the matching engine subcommand, reusing the bridge's quoting and refusal rules. Injected into the runtime like every other module, so a test can script them. |
| `review.lua` | Review one exact SHA, store findings, converge on the delta (only new gating findings re-open a round), escalate with the typed cause `review_stuck`, and mirror findings onto the PR. |
| `no_mistakes.lua` | Run the local `no-mistakes` gate as the review engine: clean, push, open the PR, then merge without a review/implement loop. |
| `merge.lua` | Rebase on the fresh base, merge the PR, re-run the checks on the merged base. |
| `deploy.lua` | Run `deploy.md` with the user in the loop, guarded by a merged PR and green checks. |
| `calibrate.lua` | Analyze the repository and generate `review-rules.md`; ingest feedback. |
| `pipeline.lua` | Scheduler: dependencies, `max_parallel` (a retry or a resume is parked `slot_wait` when no slot is free), runs-alone rule for undeclared files, stall detection, resume. A `slot_wait` task is a dispatch candidate whatever its (non-terminal) status and is not counted in flight. |
| `runtime.lua` | The production runtime the tools and commands call: paths, init, config (read and merge-update), submit, status (including the named dependency and slot wait), answer, retry, abandon, calibrate, panel, resume, feedback, mode. A turn ending while the task it piloted is still in an active status (`running`, `verifying`, `reviewing`, `merging`) is released instead of left without a pilot: a note and a `runtime.log` line name the cause, and the task is re-dispatched through the drain (`slot_wait`, phase `implement`); only a refused release (the journal refuses the ticket) marks it `stalled` with the same ticket and a note, so the existing resume machinery takes it. |
| `engine.lua` | Run the `metronome` binary: plan check, board, converge, checks, config. `engine.failure` reads the typed cause and `next_attempt_at` the engine wrote in a task's annex — the plugin displays that verdict and never classifies a message or computes a wait. |
| `mode.lua` | Persist the on/off routing flag, contribute a routing prompt hint evaluated before every run, and guard the main session from `write`/`edit`/`bash` while the mode is on. |
| `fence.lua` | Wrap untrusted output in sentinels and escape forged sentinels. |
| `tools.lua` | The twelve agent tools, as thin adapters over an injected runtime. |
| `commands.lua` | The seventeen `/metronome` subcommands, parsed and forwarded to the runtime. |
| `ui/panel.lua` | Floating panel lifecycle, key routing, peek/reply, event-driven refresh, quiet mode and its spinner loop. |
| `ui/render.lua` | Pure attention-bell ordering, intention grouping, dependency and branch rendering, and the quiet-mode spinner. |

`maki/init.lua` loads every module and registers the tools and the `/metronome` dispatcher against `runtime.lua`. The agent card is `agents/metronome.md`, and the operating manual is `system-prompt.md`.

## State

The state root lives outside the repository, under `~/.local/state/maki/metronome/<slug>/`. It holds:

```text
state.jsonl      append-only journal, one event per line
state.json       projection rebuilt from the journal on every write
state.lock       advisory lock (the journal shape is the real guarantee)
config.toml      the bound project configuration
tasks/<id>.md    the task sheet qualification wrote
checks/<id>.json the last checks report
runs/<id>/...    transcripts, prompts and logs per run
review-rules.md  the calibrated review rules
deploy.md        the deployment plan
archive/<id>.json  snapshot of a deleted task (record + sheet)
```

`state.jsonl` is the truth. A torn last line is dropped on replay, so a crash costs at most the event being written. `state.json` carries the event count it was built from and is trusted only when that count matches the journal.

Every task moves through a fixed state machine, and every move is one event:

```text
draft -> qualifying -> awaiting_answers -> qualifying
      -> ready -> running -> verifying -> reviewing
      -> changes_requested -> running
      -> pr_open -> merging -> merged -> deploying -> deployed
```

`failed`, `stalled` and `abandoned` are reachable from the active states. `state.lua` owns the legal edges; an illegal move is refused with the allowed alternatives named. The task and event shapes are pinned by `schemas/task.schema.json` and `schemas/event.schema.json`.

A retry or a resume that finds no free `max_parallel` slot parks the task instead of launching it: the projection carries the persisted `slot_wait = true` with `slot_wait_since`, both declared in `schemas/task.schema.json`. A slot wait is not a failure — the task keeps its status and phase and never gains a `failure_reason` — and the flag is cleared at dispatch, in the same event that moves the task to `running`, so a `/reload` replays the wait and the drain still finds it.

## Pipeline

One task goes through these phases, each owned by a module:

1. **Qualify** — `qualify.lua` turns the intention into task sheets, one per unit of work, with declared files, checks and acceptance criteria. A task that asks a question is parked in `awaiting_answers`; the rest become `ready` after the analysis gate.
2. **Analyze** — `analyze.lua` checks the sheets against each other: duplicate titles, missing dependencies, dependency cycles, gate coupling (a check that runs a file another task owns, which deadlocks when the owner waits on this task), empty checks. A blocking finding keeps the task in `qualifying`. Overlapping files and identical file sets are reported as informative (`minor`) findings only: each task has its own worktree and branch, so shared files are expected and any conflict resolves at merge. Cross-task rules only compare tasks cut from the same `base_ref` — two epics have different base branches and are never compared.
3. **Implement** — `engine.run` forwards the task to `metronome run`, which cuts or reuses `<state>/worktrees/<task>` on `metronome/<task>`, runs the implementer, commits what changed and returns the worktree and SHA.
4. **Verify** — `engine.checks_run` runs the declared commands in the worktree and reads the report the engine wrote. A red check rolls back to the checkpoint and sends the task back to `running`.
5. **Converge** — `engine.converge` compares the diff with the task's three lists: `files`, `may_change` and `unchanged_files`. A missing, unexpected, unchanged or contradictory file gets one repair turn; the verdict is the diff after the turn, never the model's word, and the report exposes the comparison as `missing`, `unexpected`, `unchanged` and `optional`.
6. **Review** — `review.lua` reads the exact HEAD SHA, lists the changed files, refuses a protected path before any model call, then asks the reviewer for structured findings. Only gating findings (default `blocking` and `major`, set by `review.gating_severities`) re-open a round; `minor`/`nit` findings are approved and mirrored on the PR. The loop converges on the delta: a round with no *new* gating finding is `approved`, a gating finding repeated after its correction escalates with the typed cause `review_stuck` instead of spending a round, and `review.max_rounds` stays the safety valve for rounds that keep producing new blockers, carrying the last round's findings. Each round's findings are mirrored onto the PR with `gh pr comment`. With `review.engine = "no-mistakes"`, the local `no-mistakes` gate replaces the loop: it cleans, pushes and opens the PR, and a clean gate is merged without re-entering implementation.
7. **PR** — `git.pr_open` creates the pull request, stores it on the task and moves it to `pr_open`.
8. **Merge** — `merge.lua` rebases on the fresh base, merges through `gh`, and re-runs the checks on the merged base. A red base fails the task.
9. **Deploy** — `deploy.lua` requires a merged PR (stored and live), a green checks report and an existing `deploy.md`, asks for confirmation, then runs the plan.

### Convergence contract

A sheet splits its scope into three lists, and a path belongs to **at most one** of them:

| List | Exact convergence semantics |
| --- | --- |
| `files` | **must change**: a declared path left unchanged by the diff is a `missing_file`. |
| `may_change` | **may change**: a change there is declared and produces no finding, and its absence of change is *not* a `missing_file`. It creates no dependency edge and never restricts parallel dispatch. |
| `unchanged_files` | **must not change**: a change there is a violation (`unchanged_file`), named as such rather than reported as a mere unexpected file. |

The declared set is `files ∪ may_change`: a changed path in either of those two lists is in scope. A path in **none** of the three lists that the diff reports is still a blocking `unexpected_file`; declaring `may_change` never loosens the no-scope-creep rule. A path in more than one list is a sheet contradiction: `analyze.lua` refuses it with a blocking `contradictory_file` finding that names the path and the lists it appears in, and convergence blocks on the same overlap instead of guessing which list wins.

Convergence reports the comparison rather than a boolean: `missing` (declared in `files` but unchanged), `unexpected` (changed but in none of the lists), `unchanged` (declared to stay unchanged but changed) and `optional` (the `may_change` files). The repair prompt names the list a path belongs to, so a disagreement between sheet and diff is resolved on the sheet, never by widening the scope in silence.

### Epic branches

An intention that qualifies into more than one task does not merge those tasks into the project base. Qualification creates an epic branch `metronome/epic/<slug>-<first-task-suffix>` from the fresh base and pushes it; every subtask is cut from it (`task.base_ref = <epic branch>`), opens its PR against it, merges into it, re-runs its checks there and stops at `merged` — a subtask never deploys. The subtasks also produce one extra `epic` task (`kind = "epic"`) that depends on all of them: once they are merged, it pushes the epic branch, opens the single PR from the epic branch to the project base, merges it, re-runs the declared checks on the merged base and then deploys. An epic task has no implementation, convergence or review of its own — its state machine goes `running -> pr_open` directly. A single-task intention keeps the old behaviour: it merges into the project base and deploys.

## Scheduler

`pipeline.lua` decides what may run, never how a step runs:

- **Dependencies** — a task starts only when every `depends_on` task is `merged` or `deployed`. A missing, failed or abandoned dependency blocks it with a named reason.
- **Parallelism** — a task starts as soon as its `depends_on` tasks are `merged` or `deployed` and `max_parallel` has a free slot. Declared files never serialise anything: two tasks that declare the same file run in parallel because each works in its own worktree on its own branch, and any textual conflict is resolved at merge time. The only file-driven case is the opposite one — a task that declares no files at all has an unknown blast radius and runs alone until the pipeline is empty (naming a file buys the parallelism back).
- **`max_parallel`** — the hard cap on tasks in flight (`running`, `verifying`, `reviewing`, `merging`). Retries and resumes count against the same cap as a fresh dispatch: the slot is reserved before the run is spawned, so two concurrent retries cannot both take the last slot.
- **Stall detection** — an active task whose last progress is older than `stall_minutes` is stale. A stale `running` task moves to `stalled`; the other active statuses are flagged `stall.suspect`.
- **Resume** — `/reload` kills in-flight sessions. Resume walks each interrupted task back to `running` through legal transitions only (`reviewing -> changes_requested -> running`, `merging -> failed -> running`) and re-dispatches its phase — but only when a slot is free. With the cap reached, the task is marked persisted with `slot_wait = true`, `slot_wait_since` and the journaled reason `waiting for a free slot`, keeps its status and phase, its worktree, branch, checkpoints, transcript and failure cause, and is dispatched by the scheduler when a slot frees. `metronome_status` reports that wait through `wait_reason` and the structured `slot_wait = { reason, in_flight, max_parallel }`, the way it names a dependency wait, with `slot_wait_flag` for the bare parked flag. The wait is named only while the cap is actually full: once a slot frees, the parked task is a drain hand-off and `wait_reason`/`slot_wait` are empty while `slot_wait_flag` still reads true until the dispatch clears it.

### Drain watchdog and stale-drain recovery

A drain pass runs in a host-spawned coroutine that takes an exclusion flag (`scheduler_running`). If the host kills that coroutine mid-pass — end of turn, agent reload, a kill — the flag would stay set forever, `run_pending` would return at it on every call and the whole queue would freeze with nothing in `runtime.log`. The flag is therefore never a bare boolean: it carries the epoch-ms start of the pass that owns it, so the age of an abandoned pass is computable, plus a claim token so a pass that is reclaimed while suspended stands down instead of running beside its replacement.

Recovery is a **bounded one-shot watchdog**, not a supervisor loop. It is a single deferred timer (never a coroutine suspended for the lifetime of the plugin — see the GC constraint in `maki/init.lua`), armed only when the drain owes a pass: `scheduler_dirty`, a non-empty extra queue, or an active task idle past `stall_minutes`. The guard delay is `quality.drain_guard_minutes` with a bounded fallback, and every re-arm applies a bounded backoff, so it can never spin hot; an empty queue, or a pass that ran within the guard, arms nothing at all. A pass arms its own timer when it takes the flag, because that timer is the only thing that can recover it if the host kills it before it clears the flag.

One fire does one of two things, and both are logged in `runtime.log` so a freeze is never silent. Each branch applies the **same** bounded recovery — one shared function, never a second copy — before re-launching exactly one drain pass:

- **Stale flag** — if the flag is older than the guard and work is waiting, the fire releases the flag and its timestamp and logs `stale drain reclaimed after Ns`.
- **No pass at all** — with the flag free, if work is waiting and no pass has completed for longer than the guard, the fire logs `work pending, no drain pass for Ns`. This branch repairs too: `pipeline.tick` never selects a `running` task, so a pass alone would dispatch nothing and leave the orphans `running` for ever.

The recovery hands the pilotless active tasks to the existing stall detector (`pipeline.stall` / `pipeline.mark_stalled`, applied over the projection minus every task that still holds a live spawn), so a `running` orphan moves to `stalled` and is requeued as a persisted slot wait exactly like `metronome_retry`. A task that still holds a live spawn is never touched, and neither is a fire whose only work is a `dirty` flag or a piloted task: a legitimate model turn may outlive `stall_minutes`, so recovery only ever covers tasks without a live pilot.

The requeue is bounded per task per freeze episode. A spent budget, a refused `mark_slot_wait` or a failing `mark_stalled` is written both to `runtime.log` and as a **journal note** naming the task and the exact reason — never silence. The budget resets when the pipeline shows progress (a new checkpoint head, or a status that left the parked state); `updated_at` alone is not proof, since the recovery itself bumps it. A task at a spent budget stays `stalled` but is no longer requeued, and no zero-delay timer is ever armed: the only re-arm is the watchdog's own bounded backoff, so nothing spins hot.

The watchdog **never dispatches**: it only relaunches `runtime.run_pending`, which remains the one path that calls `after_questions` → `pipeline.tick`. `pipeline.tick` therefore stays the single dispatch authority, `max_parallel` and slot reservation are untouched, and the stall detection reached through the recovery is the existing one — no new status is introduced. `runtime.resume` (and so `/metronome resume` and the auto-resume after `/reload`) is the explicit repair path: it resets the flag, its timestamp and the claim, drops any pending watchdog and arms exactly one pass, so a human never needs a second `/reload` to clear a stuck flag.

## Git concurrency

Several tasks in flight fetch the same clone at once, and the sandbox offers neither `io` nor `flock`. The protection is two-layered, and it does **not** claim mutual exclusion across processes:

- **Single-flight fetch, in process.** `git.lua` keeps an in-memory registry (`INFLIGHT`) of fetches in flight, keyed by repository path + remote + arguments. A caller that asks for a fetch already running for the same key does not start a second `git fetch` child: it waits for the one in flight and reuses its outcome — success or failure. There is no lock file, no age, PID or takeover logic: the maki process is the sole owner of the registry. The entry is released on every path (success, error, exception) through `pcall`, so a failed fetch never poisons the next one.
- **`git_lock` cause, and a bounded replay.** `classify` reports `git_lock` (`transient = true`, `retryable = true`) whenever a git command fails with `cannot lock ref`, `unable to update local ref` or `failed to update ref` — fetch, push and rebase alike — with a message naming the contention and a remedy. Every other failure stays `git_error` (or one of the other typed causes). Callers (`runtime.lua` and `merge.lua`) replay only a `git_lock` failure, with a short bounded backoff — 3 attempts, 200 ms plus jitter — before the task is allowed to fail. No task is marked `failed` on a first `git_lock`; a task that exhausts its attempts keeps its worktree, branch, checkpoints and transcript, and its failure names `git_lock` and the remedy.

**Inter-process contention is not locked.** Two maki processes on the same clone can still race for the same `<ref>.lock`, and the registry above knows nothing about the other process. That case is deliberately **not** covered by a lock and there is no mutual exclusion between processes: it is covered by the `git_lock` classification plus the bounded replay, which turns a lost race into a short retry instead of a failed task.

## Recovery

A task that fails is never lost: `failed` is resumable from its last stable state. The engine types the failure and plans the retry; the recovery loop is `engine.failure` (annex) → scheduler → per-task spawn, and it never runs a task synchronously in the scheduler's loop.

1. **Typed diagnosis** — `engine/src/recover.rs` classifies a run error into a closed set of causes (`nothing_to_commit`, `git_identity`, `network`, `binary_missing`, `timeout`, `killed`, `session_dead`, `quota`, `conflict`, `git_lock`, `checks_failed`, `auth`, …) and attaches an actionable remedy. It is pure: no I/O, never raises. `nothing_to_commit` is benign — a tree already at the requested state is not a failure. `git_lock` reaches here only after the caller's bounded replay is exhausted (see *Git concurrency*); it keeps the task's worktree, branch, checkpoints and transcript.
2. **Bounded decision** — the engine writes `next_attempt_at` in the annex; the plugin reads it and never computes a wait. The engine's bounds are constants:

   | Constant | Default | Meaning |
   | --- | --- | --- |
   | `max_attempts` | `3` | Automatic attempts before a failure needs a human. |
   | `backoff_base_secs` | `30` | Delay before the first retry. |
   | `backoff_max_secs` | `900` | Ceiling on the backoff delay. |
   | `factor` | `2` | Multiplier applied to the delay per attempt. |

   These bounds are constants in `engine/src/recover.rs`, not `config.toml` keys: `[limits]` exposes budget, timeout and question cap only.
3. **Scheduler never stops** — `pipeline.lua` never halts on a `failed` task and never runs `run_task` on its own turn: `dispatch_one` only calls `spawn`, so each task runs in its own plugin-lifetime spawn (a strong reference, because a task finishing its own run must keep the shared upvalues alive). A retry queue therefore never blocks the drain: other ready tasks keep starting while a failed one is being redone.
4. **Human relaunch** — `metronome_retry`, `metronome_answer`, `metronome_feedback` and a `/reload` followed by resume all re-dispatch the workflow through the same scheduler path; the task resumes from its last checkpoint, keeping its worktree, branch, checkpoints and transcript. That path obeys `max_parallel`: with no free slot the task is parked `slot_wait` with the reason `waiting for a free slot` and waits for the scheduler instead of starting immediately.

**Fresh base before checks.** The task base is resolved from the task itself (`task.base_ref` for an epic subtask, `cfg.project.base_ref` otherwise), fetched from `origin`, and the branch is rebased onto that fresh commit before the convergence diff and the declared checks run. A fix merged into master or into the epic branch is therefore seen by every task still in flight, and a rebase conflict redoes the task once on the fresh base instead of failing it.

## Security

- **Untrusted content** — diffs, transcripts, command output and repository files are wrapped by `fence.lua` in `<<<METRONOME_UNTRUSTED ...>>>` sentinels with a standing warning. Any sentinel inside the content is escaped, so the block cannot be closed early; `kind` and `label` are reduced to safe tokens.
- **Protected paths** — a diff touching `review-rules.md`, `AGENTS.md`, `.metronome/`, `deploy.md` or the config is a blocking finding, decided before the reviewer model is called.
- **Done is executable** — a task is done when its checks exit 0, not when a model says so.
- **Exact SHA** — the reviewer reviews one commit; if the branch moves during the review, the review is refused rather than stored.
- **No self-approval** — the implementer never reviews its own change, and the reviewer never edits code.
- **Least privilege** — the plugin declares the maki permissions it uses, and the installer never overwrites a permission the user set.

## Testing

- Lua unit and integration tests run inside maki's own host through `tests/run-lua.sh`; they use real git against throwaway repositories and real journals validated by `tools/validate-state.py`.
- `tests/validate.sh` proves the schemas, prompts and config cannot drift.
- `merge.verify_base` proves the base before a merge and `merge.verify_after_merge` proves the merged base; both run `checks.suite` in a detached throwaway worktree and remove it whatever the verdict, so a task's own green checks cannot land on a red union.
- `tools/lint-structure.py` is the static layer Lua cannot get from a compiler: no two documents are byte-identical (`AGENTS.md` is a symlink to `system-prompt.md`, and a diverging copy fails), and the comment and module-size ratchets only go down. `--report` prints new baselines; `tests/lint-structure.sh` proves each ratchet refuses to be loosened.
- `.github/workflows/ci.yml` runs these gates on every push and pull request, so a red base cannot be merged unnoticed.
- `evals/` measures a prompt change: `evals/lib.py` scores an answer against a code rubric (a model never judges), `evals/run.sh` replays recorded answers in CI and `--live` asks the real qualifier, `evals/baseline.json` turns a drop into a failure.
- `docs/agent-trust-criteria.md` is the checklist the pipeline is held to, one row per criterion with the mechanism that enforces it and its status (`enforced`, `partial`, `gap`). The table is parsed by `tools/lint-structure.py`: a cited path must exist, and a status must mean one.
- `scripts/e2e.sh` drives the whole lifecycle on a disposable repository with a bare remote and a fake `gh`, and judges the remote and the journal, not a summary.
- `scripts/e2e-shop.sh` builds a fake e-commerce project, splits it into products, accounts and orders tasks, fails the orders check once to prove the rollback-and-retry loop, deploys, and validates the delivered server over HTTP.

### The 16-task stress harness

`tests/stress16.sh` is the loss harness for parallel work: it proves that a merge of many tasks loses nothing. It is a standalone test invoked explicitly, outside `scripts/validate.sh` (like `tests/parallel-harness.sh`), so a validation run never pays for 16 extra worktrees. Four artefacts make it up:

- `tests/stress16/plan.json` — the scenario contract: a pinned base ref, exactly 16 tasks (`T01`..`T16`) each carrying a unique, stable marker `METRONOME_STRESS_<id>` on every line it adds, one exclusive file per task, and at least three shared files each touched by three or more tasks. A task may also declare an explicit `deletes` list.
- `tests/e2e/stress_driver.lua` — the driver: it cuts the 16 worktrees and branches from the **same** base through `implement.run`, writes the plan's marked lines, commits, then goes through the production merge path (`merge.run`: real rebase, real squash merge, real post-merge check). A conflict is repaired additively — `git.reset_hard` onto the fresh base plus a new `implement.run` turn — never with `--ours`/`--theirs`.
- `tests/loss_verify.py` — the standalone verifier: it never imports the modules whose work it audits. It reads the plan and a repository, and judges the **fresh final base** (the remote's `main`, never a task branch or a worktree). It reports three loss kinds: `absent` (a declared marker or expected added line is missing), `overwritten` (a shared file holds a single task's version instead of the union), and `file-deleted` (a file disappeared without the owning task declaring it in `deletes`).

No protected path (`review-rules.md`, `AGENTS.md`, `.metronome/`, `config.toml`, `deploy.md`) is created, modified or deleted by the harness; `AGENTS.md` stays the existing pointer.

The invariant it proves, task by task and for all 16: every change a task asked for is present in the final base after the merge (a created file, an added line, a changed behaviour); a file modified by several tasks holds the **union** of all their changes, never one task overwriting another during a conflict resolution, a rebase or a squash; no file or hunk is removed unless a task explicitly asked for it; and the final diff covers the union of `git diff <base>..<branch>` over the 16 branches, so any expected hunk missing from the final base is a loss. Every loss makes the harness fail with one stable, parsable line naming the **task**, the **file** and the **hunk** (`LOSS task=... file=... hunk=... reason=...`).

Order matters. **T0 runs first**: `tests/loss-verifier-selftest.sh` proves the verifier DETECTS a simulated loss before it is applied to the real run. It builds a throwaway base, checks the verifier PASSES on it, then injects each loss kind — a marker line removed, a shared hunk overwritten by one branch, a file created by a task deleted, an untouched base file deleted, a duplicate added line lost — and demands exit 1 with the matching `reason`. A negative control that passes is a harness failure, so a verifier that silently always passes cannot vouch for the real run. **T1 is the real 16-task run**: on a throwaway environment (a git repo, a bare remote, a fake `gh`), the driver merges all 16 branches and the verifier judges the fresh `main`, requiring all 16 markers and the union of every declared branch diff; a loss injected on a clone of the real merged base must be detected by every run. Everything happens under a temporary directory, never on a protected path.
- `scripts/e2e-stress.sh` is the parallel stress harness. Its green base and 16 large intentions come from the pure generator `tests/e2e/stress_fixture.lua` (20 to 60 files per intention, four clusters that deliberately share eight files so real merge conflicts arise). The shell creates a throwaway repository, a bare remote and a verified fake `gh`, pins `project.max_parallel = 16` and unattended merge/deploy, then runs `tests/e2e/stress_driver.lua` inside maki's Lua host to schedule, merge, repair conflicts and deploy every task. The pure invariants in `tests/e2e/stress_assert.lua` judge the journal, the merged PRs, the post-merge green base, the orphans and the git residue, and return `TASK <id>: <cause>`; the driver prints that cause and exits non-zero. `tests/stress-e2e.sh` is the full-scale CI gate that runs the harness at 16 tasks and judges its `PASS` line and the artifacts it leaves behind. `--timeout` bounds the whole run (default 300s) so CI cost and time stay predictable.
