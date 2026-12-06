---
name: metronome-engine
description: "MUST USE when you drive Metronome's pipeline from a plain harness: reading the task plan, starting agents in their own tmux sessions, and reporting where every task stands. Triggers: 'run the plan', 'what is the pipeline doing', 'start the next task', 'retry T-…', 'board', 'tick'. The engine is a binary and a JSON plan; no plugin and no model wrapper is required."
license: MIT
compatibility: any harness with a shell, git and tmux
allowed-tools: "Bash,Read,Edit,Write"
---

# Driving the Metronome engine

You do not write pipeline code and you do not hold the state in your head. The
engine holds it: a plan in the repository, one annex per agent, one tmux session
per agent. Your job is to call the engine and tell the truth it returns.

```bash
metronome init                       # make this checkout a project: plan + config
metronome doctor                     # is a fresh session enough? every gap is named
metronome plan check                 # is .metronome/plan.json sound?
metronome board                      # where is every task? (text)
metronome board --json               # the same, for a script
metronome status --watch --interval 2   # the board again and again, read-only
metronome tick --max-parallel 2      # one drain pass: start, dead, wait
metronome tick --deliver             # the same pass, plus push what is green
metronome daemon --interval 15       # the loop, if you are not the loop
metronome annex report --task T-… --phase blocked --progress "…"
metronome config show                # where every setting comes from
metronome checks run --task T-…      # re-run the task's own checks
metronome converge check --task T-… --repo PATH  # did the diff stay inside the plan?
metronome send --task T-… --message "…"   # wake a parked session for one more turn
metronome run --task T-… --repo PATH      # one turn in the task's own worktree
metronome deliver --task T-… --repo PATH  # push the branch and open the PR
```

`metronome` is built from `engine/` with `scripts/test-engine.sh`; the contract is
`docs/agent-sessions.md`.

## Driving it from Vibe or maki

A session drives the pipeline through this binary; nothing else has to be
installed. Two ways in, and they call the same code:

```bash
metronome status                      # the board, in one screen
metronome tick --max-parallel 4       # one launcher pass: one tmux session per agent
metronome tick --deliver-merge        # ... and deliver what is green
```

`metronome mcp` is the same pipeline as a Model Context Protocol server on
stdin/stdout, for a client that mounts MCP tools rather than a shell:

```bash
vibe mcp add metronome --transport stdio --command metronome --arg mcp
```

It answers `initialize`, `tools/list` and `tools/call` with eight tools:
`metronome_status`, `metronome_tick`, `metronome_answer`, `metronome_ask`,
`metronome_review`, `metronome_deploy`, `metronome_prompt`, `metronome_logs`.
Every tool runs the subcommand it names, so a tool can never disagree with the
CLI. A session that does not mount MCP tools drives the same commands by hand --
the shell is the fallback, not a second implementation.

## Opening a session

Two commands are all a new checkout needs. `metronome init` writes
`.metronome/plan.json` and `.metronome/config.toml` -- it refuses a directory that
is not a git work tree, never overwrites what is already there without `--force`,
and prints every file it wrote. Then `metronome doctor` answers the only question
that matters before work starts: is this usable from a session? It names each gap
-- no tmux, no plan, a backend that is not on PATH, no plugin, no skill -- and its
exit code is the verdict. It writes nothing.

## What to do, in order

0. **Before anything**, run `metronome config show`. It prints each setting with
   its source: `project.max_parallel`, `project.base_ref`, `engine.backend` and
   every `roles.<name>.model`. A value marked `(default)` is not in the file —
   say so before you change behaviour. A flag you pass (`--max-parallel`,
   `--command`) wins over the file for that one command; anything lasting belongs
   in `.metronome/config.toml`, which is committed with the code.
1. **Before you start a plan**, run `metronome plan check`. A `FAIL` line names the
   task and the defect. Do not "fix" it in your head: edit the plan (or the task),
   re-run the check, and only then dispatch. A blocking finding means the dispatch
   would give an agent a sheet with no file to change, no acceptance, no check, an
   unknown dependency, or a dependency cycle.
2. **To move work**, run `metronome tick --deliver`. It starts whatever is ready, marks dead
   what lost its session, and prints what waits for a slot. Re-run it; do not sleep
   in a loop hoping time passes.
3. **To answer "where are we"**, run `metronome board` (or `--json` when you need
   to parse). Report the rows as they are: `queued` is not "in progress", `dead`
   is not "running", and a token count of `0` means the backend reported none, not
   that the turn was free. To keep looking without touching anything, run
   `metronome status --watch` (optionally `--interval SECS`, floor one second):
   it refreshes the same board, decides nothing and writes nothing, and exits 0
   on `Ctrl-C` or `SIGTERM`.
4. **To prove a task**, run `metronome checks run --task T-…`. It runs the
   task's declared `checks` and writes `<state>/checks/<task>.json`; a red report
   exits non-zero and names the failing command with its last printed line. A
   `run` turn does this for you: a backend that finished but a check that failed
   leaves the annex `blocked`, never `done`. Never report `done` from a backend's
   own claim.
5. **To steer one task**, report the phase you actually know:
   `metronome annex report --task T-… --phase blocked --progress "the check
   tests/docs.sh fails: <the last line>"`. Use `blocked` when a human must decide,
   `done` only when the task's own checks are green.

## Delivery refuses before it acts

`metronome deliver --task T-… --repo PATH` pushes the task branch and opens the
pull request (`--gh` names the command, `--merge` merges it). It refuses, by name,
when the worktree holds no commit the base does not have, when the checks report
is missing, or when it is red -- and a refusal never calls `gh`. Report a red
refusal as what it is: the task is not deliverable, not "the PR failed".

## Nothing lands on the base branch

A task with a repository runs in its own worktree, `<state>/worktrees/<task>`, on
the branch `metronome/<task>`: its own tree, its own branch, committed only when
the turn changed something. `tick` gives the session the repository it was started
in whenever that is a git work tree, so a pass launched from a checkout isolates
the turn without an explicit `--repo`. The base branch stays untouched until a
merge. If a turn "succeeded" but the commit is `-`, nothing changed -- say so
instead of inventing progress.

## One branch, and nothing merged into it

A turn owns its branch: the base plus its own commits. Do not merge, rebase onto or
cherry-pick from another branch, even to reach a file you need -- say which file is
missing instead. The engine parks the task `blocked` naming any merge above the
base (`git log --merges base..HEAD`), and no checks can turn that back into `done`.

## A session parks; a message wakes it

`tick` starts `metronome serve` in `metronome/<task>`: it runs one turn, then
**parks** on its channel instead of dying, so the transcript and the context are
still there when the next step arrives. To hand it the next step:

```bash
metronome send --task T-… --message "tests/docs.sh is yours now, not the follower's"
```

The message is queued first and then announced, so a lost wake-up costs one park
(the loop re-reads its inbox every few seconds) and never loses the instruction.
`send` exits non-zero when no session is listening — the message stays queued and
`tick` is about to call the task `dead`; do not pretend it was delivered.

## Ask, do not guess

When a decision is not yours, ask, and stop:

```bash
metronome ask --task T-… --question "which currency should the invoice use?"
```

The task parks `blocked` and the board shows the question (`[? …]`). A human
answers with `metronome answer --task T-… --text "EUR"`, and the next turn's prompt
carries the answer. Never invent the answer, and never report progress while a
question is open: an unanswered question is the task's state.

## One review, then deployment

```bash
metronome review --task T-… --repo .    # one cycle per task; a second is refused
metronome deploy --task T-… --repo .    # runs [deploy] command on the merged base
```

The reviewer's last `REVIEW: pass|fail …` line is the verdict. `deploy` fetches and
fast-forwards the base first, so the command proves the merged state; a dirty
tracked tree is refused.

## What you must never do

- **Never invent a plan field.** `files`, `acceptance` and `checks` come from a
  human decision; an empty list is a blocking finding, not something to fill in.
- **Never report `done` for a task whose checks you have not seen pass.** The
  annex is what every other reader trusts.
- **Never call a turn finished because its checks are green.** The checks prove the
  behaviour; `converge check` proves the blast radius. A green run that touched a
  file the plan never declared is a `blocked` task, named by the file.
- **Never retry a `blocked` task yourself.** Its typed `failure` decides: a
  `quota`/`timeout`/`network` cause carries `next_attempt_at`, and `tick` wakes the
  parked session when that moment passes. `unknown` means a human must decide.
- **Never poll with `sleep`** in a foreground turn: `board` answers instantly, and
  the loop is `tick`/`daemon`'s business, not yours.
- **Never restart a `blocked` or `dead` task yourself.** Those phases mean a human
  is expected. If you are that human, say what you changed first.
- **Never kill a session to "free" a slot.** `tick` declares a vanished session
  `dead` and frees the slot, which is the only path that keeps the annex honest.

## Reading a task in the plan

```json
{
  "id": "T-20261202-bbbb",
  "title": "…", "depends_on": ["T-…"],
  "files": ["…"], "may_change": ["…"], "unchanged_files": ["…"],
  "acceptance": ["…"], "checks": ["…"], "role": "implementer"
}
```

`files` must change, `may_change` may, `unchanged_files` must not; `acceptance` is
what a human wanted, `checks` is what proves it. When they disagree with the diff,
the diff is the evidence and the plan is wrong — say so instead of adjusting the
plan to the work.

## The prompts the repository owns

`.metronome/prompts.json` frames every turn: `prefix` and `suffix` apply to all
turns, `roles.<role>.prefix/suffix` to one role. It frames, it never replaces, the
contract the engine renders. `metronome prompt --task T-… [--role R]` prints the
exact string an agent would receive.

## Where the truth lives

| Question | Command | File |
| --- | --- | --- |
| What work exists? | `plan check` | `.metronome/plan.json` |
| Where is one task? | `board` | `<state>/agents/<task>.json` |
| Which sessions are live? | `tmux ls -F '#{session_name} #{@metronome_phase}'` | tmux server |
| What did a turn print? | — | `<state>/runs/<task>/turn-<epoch>.log` |

If the engine is missing, say so and stop: inventing a pipeline is worse than
reporting that the binary is not installed.
