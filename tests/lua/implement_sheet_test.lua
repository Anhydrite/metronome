-- Tests for the implementation sheet as the engine reads it.
--
-- The worktree is the engine's: `engine.run` forwards the task to `metronome
-- run`, which cuts/reuses `<state>/worktrees/<task>` on `metronome/<task>` and
-- commits what changed. This test drives a fake binary, so the plan built from
-- the sheet, the argv, and the run's returned context are proven without a Rust
-- build or a model.
--
-- The temp dir is kept so tests/run-lua.sh can validate the journal the state
-- transitions wrote.

return function()
  local engine = load_module("engine")
  local state = load_module("state")

  local base = test_dir("implement")
  local root = maki.fs.joinpath(base, "state")
  local fake = maki.fs.joinpath(base, "metronome")
  local log = maki.fs.joinpath(base, "engine.log")

  local function sh(args)
    local job = maki.fn.jobstart(args, { scope = "plugin" })
    local res = maki.fn.jobwait(job, 30000)
    return res and res.exit_code or -1, res and ((res.stdout or "") .. (res.stderr or "")) or "no result"
  end

  maki.fs.write(fake, table.concat({
    "#!/usr/bin/env bash",
    "printf '%s\\n' \"$*\" >> " .. string.format("%q", log),
    "task=''; statedir=''",
    "while [[ $# -gt 0 ]]; do",
    "  case \"$1\" in",
    "    --task) task=\"$2\"; shift 2 ;;",
    "    --state-dir) statedir=\"$2\"; shift 2 ;;",
    "    *) shift ;;",
    "  esac",
    "done",
    "printf '%s done tokens=0 log=- checks=green commit=abc123 worktree=%s/worktrees/%s\\n' \"$task\" \"$statedir\" \"$task\"",
    "exit 0",
    "",
  }, "\n"))
  local code, out = sh({ "chmod", "+x", fake })
  eq(code, 0, "the fake engine is executable: " .. out:sub(1, 80))

  local task = state.create(root, {
    id = "T-20261205-shet",
    title = "the sheet reaches the engine",
    status = "ready",
    files = { "maki/lua/metronome/engine.lua" },
    may_change = { "tests/lua/implement_sheet_test.lua" },
    unchanged_files = { "AGENTS.md" },
    acceptance = { "the plan carries the sheet" },
    checks = { "true" },
  })
  eq(type(task), "table", "the task is journaled")

  local fake_git = {
    rev_parse = function(_, ref)
      eq(ref, "origin/main", "the checkpoint resolves the fresh base")
      return "abcdef1"
    end,
  }

  local result = engine.run({
    task = task,
    repo = base,
    state = state,
    root = root,
    git = fake_git,
    binary = fake,
    base_ref = "main",
    session_opts = { model_spec = "test/model" },
    deadline_secs = 42,
    feedback = {
      { severity = "blocking", path = "a.txt", line = 3, message = "fix the leak" },
    },
    conflict = {
      files = { "docs/configuration.md" },
      base_sha = "abcdef1",
      command = "git rebase origin/main",
    },
  })
  eq(result.ok, true, "the run succeeds: " .. tostring(result.error))
  eq(result.ctx and result.ctx.worktree,
    maki.fs.joinpath(root, "worktrees", "T-20261205-shet"),
    "the worktree is the engine's convention")
  eq(result.ctx and result.ctx.branch, "metronome/T-20261205-shet",
    "the branch is the engine's convention")
  eq(result.sha, "abc123", "the commit the engine reports is returned")
  eq(result.no_changes, false, "a reported commit is a change")

  local argv = maki.fs.read(log) or ""
  has(argv, "run --task T-20261205-shet", "the run names the task")
  has(argv, "--repo " .. base, "the run gets the repository")
  has(argv, "--base-ref main", "the run gets the base")
  has(argv, "--model test/model", "the role's model travels with the run")
  has(argv, "--timeout-secs 42", "the deadline travels with the run")

  local plan_text = maki.fs.read(maki.fs.joinpath(root, "plans", "T-20261205-shet.json"))
  eq(type(plan_text), "string", "the run plan was written")
  local plan = maki.json.decode(plan_text)
  eq(plan.tasks[1].id, "T-20261205-shet", "the plan names the task")
  eq(plan.tasks[1].files[1], "maki/lua/metronome/engine.lua",
    "the plan carries the declared files")
  eq(plan.tasks[1].may_change[1], "tests/lua/implement_sheet_test.lua",
    "the plan carries the may-change list")
  eq(plan.tasks[1].unchanged_files[1], "AGENTS.md",
    "the plan carries the unchanged list")
  eq(plan.tasks[1].acceptance[1], "the plan carries the sheet",
    "the sheet's acceptance is kept")
  local joined = table.concat(plan.tasks[1].acceptance, "\n")
  has(joined, "fix the leak", "the review feedback reaches the engine's prompt")
  has(joined, "a.txt:3", "the feedback names the file and line")
  has(joined, "docs/configuration.md", "the conflict names the conflicted file")
  has(joined, "abcdef1", "the conflict carries the fresh base SHA")
  has(joined, "git rebase origin/main", "the conflict carries the command")

  local loaded = state.load(root)
  local stored = loaded.tasks["T-20261205-shet"]
  eq(stored.status, "running", "the task moves to running")
  eq(stored.worktree, maki.fs.joinpath(root, "worktrees", "T-20261205-shet"),
    "the state records the worktree")
  eq(stored.branch, "metronome/T-20261205-shet", "the state records the branch")
  eq(stored.checkpoints and stored.checkpoints[1], "abcdef1",
    "the fresh base is the checkpoint a red check returns to")

  -- The engine's own branch convention, and the epic branch naming the runtime
  -- still uses, are pure names: nothing here creates a tree.
  eq(engine.worktree_path(root, "T-1"), maki.fs.joinpath(root, "worktrees", "T-1"),
    "worktree_path is the engine's convention")
  eq(engine.branch_for("T-1"), "metronome/T-1", "branch_for uses the task id")
  eq(engine.slug("Tarte aux pommes à 4,5 €"), "tarte-aux-pommes-a-4-5",
    "the slug folds accents")
end
