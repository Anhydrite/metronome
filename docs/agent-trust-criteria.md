# Agent-trust criteria

The criteria this repository is held to when an agent writes the code. They come
from one argument, stated three ways in *All Code Is Slop (Except Mine)* and the
two Lauren Tan interviews: **you do not get to trust an agent's word — you build
an environment where its word is not needed.** Trust is produced, not promised.

A criterion is only listed here with the mechanism that enforces it. Where the
only mechanism is a sentence in this file, it is a *gap*, and it says so.

| # | Criterion | Enforced by | Status |
| --- | --- | --- | --- |
| C1 | Done means the declared commands exit 0, never that a model said so | `engine/src/checks.rs`, `tests/lua/checks_test.lua` | enforced |
| C2 | The review gates one exact commit; a branch that moves is refused | `maki/lua/metronome/review.lua`, `tests/lua/review_test.lua` | enforced |
| C3 | The base is proven before the merge and again after it, with the project suite | `maki/lua/metronome/merge.lua`, `tests/lua/merge_base_gate_test.lua` | enforced |
| C4 | Enforcement is code, not prose: lint, static checks, CI, not a paragraph | `tools/lint-structure.py`, `scripts/validate.sh`, `.github/workflows/ci.yml` | enforced |
| C5 | Footguns are eliminated categorically, not reviewed each time | `maki/lua/metronome/config.lua`, `schemas/config.schema.json` | partial |
| C6 | The shortest path to finish a task is the path that is correct | `docs/architecture.md`, `tests/e2e/driver.lua` | partial |
| C7 | Prose never carries a rule: comments state a contract or they go | `tools/lint-structure.py`, `tests/lint-structure.sh` | partial |
| C8 | One document, one path — a second copy of the rules is a divergent copy | `tools/lint-structure.py`, `tests/lint-structure.sh` | enforced |
| C9 | Verification runs the real thing: real git, a real remote, a real session | `scripts/e2e.sh`, `scripts/e2e-tmux.sh`, `tests/e2e/driver.lua` | enforced |
| C10 | Invariants are properties, and the verifier is proven by a negative control | `tests/loss_verify.py`, `tests/loss-verifier-selftest.sh` | enforced |
| C11 | The rules and the harness are untouchable by the work they judge | `maki/lua/metronome/config.lua`, `tests/lua/protected_floor_test.lua` | enforced |
| C12 | A failure is diagnosed at the root cause, bounded, and resumable | `engine/src/recover.rs`, `maki/lua/metronome/engine.lua`, `maki/lua/metronome/state.lua` | enforced |
| C13 | A module that must be loaded to change one line is a context tax | `tools/lint-structure.py` | partial |
| C14 | A prompt or skill change is measured, not assumed better | `evals/lib.py`, `evals/run.sh`, `tests/evals.sh` | partial |
| C15 | A pull request stays small enough to review and to revert | `maki/lua/metronome/review.lua`, `tests/lua/review_diff_bound_test.lua` | enforced |
| C16 | The quality of the output is measured, not felt: delivery, failures, rescues, cycle time | `tools/metronome-stats.py`, `tests/metronome-stats.sh` | enforced |

## Reading the statuses

- **enforced** — a failing run proves the criterion is broken, and the failure
  names the task, the file and the cause.
- **partial** — a mechanism exists but only covers part of the surface. C5: the
  pipeline bans the patterns it knows; a project still writes its own. C6: the
  conventions are documented and exercised, not yet checked. C7 and C13: the
  ratchets stop the bleeding (comments and module sizes can only go down), they
  do not enforce the target.
- **gap** — no mechanism yet. None at this time: every criterion has a
  mechanism, and the three *partial* ones say what their mechanism does not yet
  cover.

C14 is *partial* rather than *enforced* for one honest reason: the scoring is
deterministic and gated by CI on recorded answers, but a live run needs a model
budget (`evals/run.sh --live`). The moment a live run joins the gate with a
baseline, it becomes *enforced*.

## Adding a criterion

A criterion is added with its mechanism, in the same change. A row whose
`Enforced by` names a path that does not exist fails `tools/lint-structure.py`,
so this table cannot drift into a wish list: it is parsed, and every path it
cites is checked.

Promoting a `partial` or a `gap` means writing the red test first, then the
mechanism — the order this repository holds its own pipeline to.
