# Tasks, sessions and the board

Metronome keeps its work in JSON and its agents in tmux. Two homes, one rule: the
plan is a decision and lives in the repository, the runtime is a fact and lives
outside it.

## One surface, one engine

The engine is a binary and a JSON plan. Everything below is reachable from any
session that can run a command, Vibe or maki:

```bash
metronome status                  # the board
metronome tick --max-parallel 4   # one launcher pass, one tmux session per agent
```

No plugin and no server sit in between: the plan is a file, the sessions are tmux,
and the skill only tells an agent which command answers which question.

## The plan: `.metronome/plan.json`

A commit, reviewed in a diff. It says what work exists, how it depends on other
work, and what each task must satisfy:

```json
{
  "version": 1,
  "base_ref": "main",
  "epics": [{ "id": "E-20261202-aaaa", "title": "a portable engine" }],
  "tasks": [
    {
      "id": "T-20261202-bbbb",
      "title": "the plan lives in the repository",
      "epic": "E-20261202-aaaa",
      "depends_on": [],
      "files": [".metronome/plan.json"],
      "may_change": ["schemas/plan.schema.json"],
      "unchanged_files": ["maki/init.lua"],
      "acceptance": ["metronome plan check exits 0"],
      "checks": ["cargo test --quiet"],
      "role": "implementer"
    }
  ]
}
```

The contract is `schemas/plan.schema.json`; the checker is the engine:

```bash
metronome plan check                      # default .metronome/plan.json
metronome plan check engine/examples/plan.json
```

It refuses, by name, the defects that used to reach an agent: a duplicate id, a
title two tasks share, a dependency the plan does not declare, a dependency
cycle (named by its members), a task that belongs to an epic that does not exist,
a file listed both as `may_change` and as must-change or must-not-change, and --
the one worth the whole contract -- a sheet with no `files`, no `acceptance` or
no `checks`. Two tasks touching one file is only `info`: each has its own
worktree and branch.

### This repository's own plan

`.metronome/plan.json` and `.metronome/config.toml` are checked in here, so a clone
knows both what is left and how it may run:

```bash
metronome plan check      # .metronome/plan.json, from the repository root
metronome board           # every task, and what is waiting on what
metronome config show     # base_ref = master, backend, max_parallel -- and the file
```

`scripts/validate.sh` judges both on every build (`plan-repo`, `config-repo`), so a
plan that drifts from its schema, or a config that loses its base branch, stops the
build instead of a run. The task that removes the last Lua decision from the
pipeline is in that plan, not in a conversation.

### Starting a repository: `init`, then `doctor`

```bash
metronome init            # .metronome/plan.json + .metronome/config.toml, printed
metronome doctor          # is a fresh session enough?
```

`init` refuses a directory that is not a git work tree, refuses to guess a branch
(it reads the one checked out), and keeps any file already there unless `--force`.
`doctor` checks the repository, tmux, git, the plan, the configuration, the backend
command on `PATH`, the maki plugin and the skill of both hosts, one line each; a
`FAIL` line says what to fix, and the exit code is the verdict.

## The runtime: one annex per sub-agent

```text
$XDG_STATE_HOME/metronome/agents/<task>.json
```

```json
{
  "task": "T-20261202-bbbb",
  "role": "implementer",
  "phase": "verifying",
  "session": "metronome/T-20261202-bbbb",
  "model": "opencode-go/mimo-v2.5-high",
  "progress": "2/3 checks green",
  "tokens": { "input": 4120, "output": 268 },
  "started_at": 1796503847,
  "updated_at": 1796504101
}
```

The wrapper that runs a turn writes it (atomically: temporary file and rename), so
a reader never sees half a record. `phase` is a closed set -- `running`,
`verifying`, `done`, `blocked`, `dead` -- and the engine refuses anything else, so
no reader has to guess what a word means.

## The same truth in tmux, for free

One agent, one session, named `metronome/<task-id>`. The report also sets the
session's user options, so an overview costs one fork and no file parsing:

```bash
tmux ls -F '#{session_name} #{@metronome_phase} #{@metronome_tokens}'
tmux attach -t metronome/T-20261202-bbbb
```

`@metronome_task`, `@metronome_role`, `@metronome_phase`, `@metronome_started`,
`@metronome_tokens`, `@metronome_updated`, plus `@metronome_model` and
`@metronome_progress` when they are known. A session that is gone is not an
error: the file is the record and tmux is the fast reader in front of it.

## The board

```bash
metronome board                   # aligned table, plan order
metronome board --json            # the same rows, for a panel or a script
metronome status                  # the same board under its status name
metronome status --watch          # refresh it in place, read-only
metronome status --watch --interval 2   # the same, with an explicit interval
```

`status --watch` is the way to look without touching. It re-reads the plan and
every annex on each frame, so a task that moved shows up on the next refresh; it
decides nothing, dispatches nothing, and writes nothing -- the state directory is
byte-identical before and after a watch. `--interval` is in seconds, with a floor
of one second; `Ctrl-C` (or `SIGTERM`) closes the watch and exits 0.

```text
plan: base main · 2 task(s) · epic(s) E-20261202-aaaa (a portable engine) · 1 in flight
TASK              PHASE      ELAPSED  TOKENS  MODEL                        TITLE
T-20261202-bbbb   done       0:04:12  4388    opencode-go/mimo-v2.5-high   the plan lives in the repository
T-20261202-cccc   running    0:00:37  912     -                            one agent, one tmux session (2/3 checks green)
```

A task the plan knows but no agent has touched reads `queued`; a task whose
dependency has not reported `done` carries `[waiting on T-...]`; a report with no
task in the plan is shown and noted instead of silently dropped.

## A session parks, a message wakes it

`tick` starts `metronome serve` in `metronome/<task>`. It runs one turn, then
**parks** on its channel (`tmux wait-for metronome/<task>`) instead of exiting:
the transcript, the working tree and the context survive until the next step.

```bash
metronome send --task T-20261202-bbbb --message "tests/docs.sh is yours now"
```

`send` writes the instruction to `<state>/inbox/<task>.jsonl` **before** it
announces it, and `serve` drains that file (leaving it empty) before acting, so a
lost wake-up costs one park and never an instruction. The park is bounded (5 s) on
purpose: `tmux wait-for -S` is not queued when nobody waits, so a message sent in
the instant between a turn ending and the session parking would otherwise wait for
a restart.

When no session is listening, `send` exits non-zero and says so: the message stays
queued, and the next `tick` will report the task `dead`. A queued message is never
presented as delivered.

## A question is not a failure

A turn that cannot decide must not guess and must not sit silently: it asks, and
the annex carries the question until a human answers.

```bash
metronome ask --task T-20261202-bbbb --question "should feature 07 bill in EUR or USD?"
metronome answer --task T-20261202-bbbb --text "EUR, and say so in the code"
```

`ask` parks the task `blocked` with its question, and the board prints it in the
row (`[? …]`), because a task waiting on a human and a task that crashed are not
the same wait. `answer` records the text and wakes the parked session with it: the
next prompt carries `answer to \`…\`: …`, so the agent reads the decision in the
turn it resumes. An unanswered question outranks the convergence verdict — a turn
that asked and stopped is waiting, not failed, and the engine reports it as such.

## One review cycle, never two

The checks prove behaviour; a reviewer reads the diff. It gets exactly one cycle
per task, so a review can never become an unbounded loop of opinions:

```bash
metronome review --task T-20261202-bbbb --repo . --command ./scripts/reviewer.sh
```

The reviewer's last `REVIEW: pass|fail <why>` line is the verdict and lands in the
annex and on the board (`[review: pass]`). A second call is refused by name: the
task already has its cycle.

## Deployment happens on the merged base

```bash
metronome deploy --task T-20261202-bbbb --repo .
```

`[deploy] command` from `.metronome/config.toml` runs in the repository, after the
checkout has been fetched and fast-forwarded to `origin/<base_ref>`: a deployment
that ran on the commit the tree was cut from would prove the previous state. A
dirty tracked tree is refused rather than stashed, and the annex records
`deploy: ok at <sha>`, which the board shows as `[deploy: ok]`.

## The prompts are the repository's, not the engine's

`.metronome/prompts.json` frames every turn without touching the contract the
engine renders:

```json
{
  "prefix": "You are working in the shop. Read AGENTS.md first.",
  "suffix": "Stop when the checks are green.",
  "roles": {
    "reviewer": { "suffix": "A review needs nothing more than a verdict line." }
  }
}
```

The global prefix comes first, then the role's prefix, then the rendered task
prompt (files, acceptance, checks, the ban on merging), then the suffixes. The
contract is never replaced: a repository frames a turn, it does not rewrite what
the engine guarantees. `metronome prompt --task T-… [--role reviewer]` prints the
exact string, so a prompt is inspectable before an agent ever reads it.

## The backend: one command, one turn

`[engine].backend` is a shell line; the task prompt arrives on its standard input,
so a command with flags needs no escaping. Two proven choices:

| Backend | Command | What to know |
|---|---|---|
| Vibe | `vibe -p --approval-policy auto-approve --output text --max-turns 20` | the flag is `--output`; a headless session denies `bash` without the auto-approve policy |
| maki | `maki -p --output-format stream-json` | `stream-json` carries usage, so the annex counts tokens |

A review is a turn of its own: the engine reads the **last** line of its log, so a
reviewer command must print `REVIEW: pass|fail <reason>` as its final line. A
wrapper that greps the model's verdict and echoes it is the reliable shape --
otherwise a trailing `Stopped: turn_limit` buries the verdict and the task is
blocked for a reason nobody can see.

## The worktree: one task, one branch, one tree

A turn never writes in the repository the human is working in. With `--repo`, the
engine gives the task its own worktree, cut from `--base-ref` (the flag, else the
plan's, else the configuration's, else `main`):

```bash
metronome run --task T-… --repo /path/to/repo --base-ref main
```

```text
<state>/worktrees/<task>   on branch metronome/<task>
```

What that means for a task is one branch, one commit, one diff for the
convergence: every turn in the tree commits on `metronome/<task>` only when it
changed something, and `converge check` judges that single branch against the
merge-base with `base_ref`. There is no second tree to reconcile.

Two rules earn their keep. A worktree is **reused**, never re-created: the check
is git's own `worktree list --porcelain` compared by canonical path, because
re-adding a path git already knows is the `worktree_exists` loop. And a commit
happens only when the turn left something to commit, on the task's branch, with
the task in the subject (`feat(T-…): …`) -- an empty turn leaves no empty commit.
The base branch is untouched: nothing lands there until a merge.

`tick` gives the session the repository it was started in whenever that is a git
work tree, so a pass run from a checkout isolates the turn in
`<state>/worktrees/<task>`. A directory without a repository has nothing to cut a
worktree from, so it keeps running in place: refusing there would refuse every
test.

A task branch is one line of work: the base plus its own commits. A merge commit
above the base means the turn pulled in work nobody declared, and the turn is
parked `blocked` naming it -- before the file list, because the file list of a
merge is long and says nothing about what was intended:

```
the task branch holds a merge the plan never declared: 1cc89ae Merge branch 'other' into metronome/T-1
```

"Descends from the base" would not catch it: merging a sibling branch keeps the
base an ancestor. `git log --merges base..HEAD` is the honest question.

Paths are made absolute before git sees them: git resolves a relative worktree
path against its own working directory, so a relative `--state-dir` would put the
tree *inside* the repository, where neither the reuse check nor the checks would
find it.

## A failure is typed, and its window is read

A failed turn is not one thing, so it is classified into a closed cause and the
engine acts on the cause, never on the clock:

| cause | retried by the engine? | when |
| --- | --- | --- |
| `quota` | yes | on the window the provider announces (`resets in 3h 15m`, `retry after 90s`) |
| `timeout` | yes | announced window, else 30 s doubling per attempt |
| `network` | yes | same |
| `unknown` | no | parked for a human |

The annex carries `attempts`, `failure` and `next_attempt_at`, so the decision
survives a restart. At most three attempts: past that the task stays `blocked`.

This is the difference between waiting and burning a budget: a provider that says
"resets in 3h 15m" yields a next attempt in three hours, not thirty seconds, and a
pass in between prints `nothing to do` instead of consuming an attempt. When the
window finally passes, `tick` does not start a second agent on the branch -- the
parked session still holds its name, so it is **woken** with `wake T-…`.

## Delivery: push, pull request, merge on request

```bash
metronome deliver --task T-… --repo /path/to/repo [--gh "gh"] [--merge]
```

It refuses, by name, more than it acts: no commit ahead of the base
(`nothing to deliver: … holds no commit that main does not have`), no checks report
(`no checks report at …: run the checks first`), a red report (`refusing to deliver
T-…: its checks are red (…)`). A refusal never calls `gh`. When it does act, it
pushes `metronome/<task>`, opens the PR against the base branch with the task as
title, records the URL on the annex (`pr`, and `progress` says `PR …` or
`merged …`), and merges only when `--merge` is passed.

`--gh` is a command, not a name: the tests use `--gh "sh fake-gh.sh"` where GitHub
would be, and the same hook points a project at its own wrapper.

## The checks: the only proof a turn is done

A backend saying "finished" is a claim; the task's own `checks` are the verdict.
`metronome run` runs them after the turn, in the task's working tree, and writes
`<state>/checks/<task>.json`:

```bash
metronome checks run --task T-20261202-bbbb --timeout-secs 600
```

A green report moves the annex to `done`; a red one moves it to `blocked` with one
line naming the failing command, its exit code and the last thing it printed --
which is where a runner names the assertion. A check that outlives
`--timeout-secs` is killed and reported red (`timeout`), never counted as green.
Each stream is bounded to 8000 characters but keeps **both ends** around a marked
cut, so a noisy check still shows the line that failed.

## The diff: the turn must stay inside the plan

The checks prove the behaviour; the diff proves the blast radius. A task declares
three lists -- `files` (must change), `may_change` (allowed, reported) and
`unchanged_files` (must not) -- and every finished turn is compared with the diff
of its branch against the merge-base with `base_ref`:

```bash
metronome converge check --task T-20261202-bbbb --repo .
converged changed=2 missing=0 unexpected=0 unchanged=0 optional=1
```

`metronome run` does this itself, after the commit and before it believes a green
check, and a divergence parks the task `blocked` with one line naming the files --
never `done`:

```
convergence failed: declared but untouched: engine/src/board.rs; changed outside the plan: engine/src/tick.rs; must not change but did: maki/init.lua
```

The verdict is the diff, never the backend's claim about what it touched: a file
written but forgotten, or a "small fix" in a file someone else owns, is exactly
what a scope is for. `changed` is `git diff --name-only base...HEAD`, so a turn
that never commits has changed nothing and fails on the `missing` side.

## The supervisor: `run`, `tick`, `daemon`

An agent runs in its own session, and the loop that starts it lives outside any
user session:

```bash
metronome run --task T-20261202-bbbb          # one turn, in the session you are in
metronome tick --max-parallel 2 --dry-run    # what one drain pass would do
metronome tick --max-parallel 2              # one drain pass
metronome daemon --interval 15               # the loop, for metronome.supervisor
```

`run` is the wrapper a session executes: it renders the task into a prompt
(files, acceptance, checks), puts it on the backend's stdin, streams the backend's
output into `<state>/runs/<task>/turn-<epoch>.log`, sums the `input_tokens` /
`output_tokens` the backend reports, and leaves the annex saying `done` -- or
`blocked`, with the exit code, when the turn failed. A failed turn is parked on
purpose: the scheduler never re-burns the same turn.

`tick` is one pass over the plan:

- **dead** -- an annex says `running` but its session is gone. The task is written
  `dead` and its slot is freed, never relaunched automatically.
- **start** -- every dependency reported `done`, at most `max_parallel` agents are
  in flight, and the task reported neither `done`, `blocked`, `dead` nor a live
  `running`. It spawns `metronome/<task>` with `run` inside.
- **wait** -- ready, but no free slot. Printed, so the wait is not a mystery.
- **deliver** -- with `--deliver`, a task whose annex says `done`, whose checks
  report is green and which carries no `pr` yet is pushed and opened as a pull
  request (`--deliver-merge` merges it). It is opt-in: pushing is the one step that
  leaves the machine. A task is never delivered twice, because the annex records
  the URL.

The backend is a template, never a hard-coded model:

```bash
metronome tick --command "maki -p --output-format stream-json"   # the default
metronome tick --command "claude -p"
```

Nothing in the engine knows how a model answers: the tests use a shell script
that prints one usage block, so the whole supervisor is proven end to end in real
tmux sessions without spending a token.

## The whole lifecycle, without a model

`scripts/e2e-engine.sh` runs the real binary on a throwaway repo, a bare remote and
a fake `gh`: two turns (one conforming, one drifting), the annexes they leave, the
convergence that separates them, the delivery of the green one through push, PR and
merge, and one agent in one tmux session. The backend is a shell script, so the
scenario needs no model, no network and no provider quota; what it exercises is the
plan, the worktree, the checks, the diff and the push.

```bash
./scripts/e2e-engine.sh          # PASS: the engine delivers end to end (7 assertions)
```

## The configuration the repository carries

`.metronome/config.toml` is the same file the plugin validates
(`schemas/config.schema.json`), read from the checkout instead of the state
directory, so a repository carries its own settings. The engine reads only the
keys it acts on and ignores the rest:

```bash
metronome config show                       # .metronome/config.toml, with sources
metronome config show --config path.toml    # an explicit file
```

```text
config = .metronome/config.toml
project.base_ref = main (.metronome/config.toml)
project.max_parallel = 2 (.metronome/config.toml)
engine.backend = maki -p --output-format stream-json (.metronome/config.toml)
roles.implementer.model = opencode-go/deepseek-v4.1-flash (.metronome/config.toml)
```

A value marked `(default)` is not in the file. A flag wins over the file for the
command that carries it (`--max-parallel`, `--command`, `--model`); anything
lasting belongs in the file, which is committed with the code. An absent file is
not an error: the defaults apply and the engine still runs.

`[engine].backend` is the one section the engine owns: it names the command a
sub-agent session runs, and the task prompt arrives on its standard input, so a
command with flags or quotes needs no escaping and no placeholder.

## What the plugin still owns

`maki/lua/metronome/engine.lua` is the single place the maki plugin runs the
`metronome` binary: the board as JSON, the plan contract, the configuration with
its sources. The engine's refusal sentence is kept verbatim, so a broken sheet
names itself in the panel exactly as it names itself in a terminal. A viewer that
re-derived any of it would be a second engine, and two engines disagree eventually.

## The skill

`engine/skill/SKILL.md` is the portable half's interface: it tells an agent to run
`plan check` before dispatching, `tick` to move work, `board` to answer "where are
we", and `annex report` to steer one task -- and it names what not to do (never
invent a plan field, never report `done` without green checks, never poll with
`sleep`, never restart a `blocked`/`dead` task). No plugin is needed: a harness
with a shell, git and tmux can drive the whole pipeline.

`tests/engine-skill.sh` runs every command the skill names, so the document is
executable truth: a subcommand the binary does not accept fails the gate.

## What owns what

| Question | Answer | Reader |
| --- | --- | --- |
| What work exists, and what must it satisfy? | `.metronome/plan.json` | `metronome plan check`, the skill |
| Where is one task, and what did it cost? | `agents/<task>.json` | `metronome board`, the skill |
| Where is it right now, in one fork? | tmux session options | `tmux ls -F`, `tmux attach` |
| When the next task starts | `metronome tick` / `metronome daemon` | the skill, a timer, or both |
| How a turn is run | the harness command in that session | not the engine |
| Is the task actually done? | `checks run` | `<state>/checks/<task>.json` |
| Where does a task's work land? | `run --repo …` | `<state>/worktrees/<task>` on `metronome/<task>` |
| How does it reach the base? | `deliver` | the PR URL on the annex |
| How do I hand a parked agent the next step? | `send` | `<state>/inbox/<task>.jsonl` |

The engine decides nothing: it validates the plan, records what a wrapper reports,
and merges the two durable halves into one answer. That is what lets a skill drive
the whole pipeline and leaves the harness as visual comfort.
