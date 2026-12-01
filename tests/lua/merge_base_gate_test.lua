-- Tests for the pre-merge base gate (merge.verify_base and merge.run).
--
-- The contract: a task's own checks prove its branch, never the base it lands
-- on. With `checks.suite` configured, a red base refuses the merge, names the
-- failing command and stays resumable; with no suite, the merge path is exactly
-- what it was before.

return function()
  local merge = load_module("merge")

  local function base_task(extra)
    local task = {
      id = "T-base-1",
      status = "merging",
      branch = "metronome/T-base-1",
      worktree = "/tmp/wt/T-base-1",
      pr = { number = 7, url = "https://example.test/pr/7" },
    }
    for key, value in pairs(extra or {}) do
      task[key] = value
    end
    return task
  end

  -- A git module that records calls. `worktree_list` reports no stale checkout;
  -- every other call succeeds unless a hook overrides it.
  local function fake_git(hooks)
    hooks = hooks or {}
    local calls = {}
    local function record(name, ...)
      calls[#calls + 1] = { name = name, args = { ... } }
    end
    local git = {
      fetch = function(...)
        record("fetch", ...)
        if hooks.fetch then
          return hooks.fetch(...)
        end
        return true
      end,
      worktree_list = function(...)
        record("worktree_list", ...)
        return hooks.worktree_list and hooks.worktree_list(...) or {}
      end,
      worktree_add = function(...)
        record("worktree_add", ...)
        if hooks.worktree_add then
          return hooks.worktree_add(...)
        end
        return true
      end,
      worktree_remove = function(...)
        record("worktree_remove", ...)
        return true
      end,
    }
    return git, calls
  end

  local function fake_checks(verdict)
    local calls = {}
    return {
      write_report = function()
        return "/tmp/checks-report.json"
      end,
      run = function(commands, opts)
        calls[#calls + 1] = { commands = commands, opts = opts }
        return verdict(commands, opts)
      end,
    }, calls
  end

  local function green()
    return { ok = true, passed = { { command = "suite", code = 0 } }, failed = {} }
  end

  local function red(command, code, stderr)
    return {
      ok = false,
      passed = {},
      failed = { { command = command, code = code, stderr = stderr or "boom" } },
    }
  end

  -- verify_base --------------------------------------------------------------

  do
    local git, git_calls = fake_git()
    local checks, checks_calls = fake_checks(green)
    local result, err = merge.verify_base({
      git = git,
      checks = checks,
      repo = "/tmp/repo",
      root = "/tmp/root",
      base = "master",
      remote = "origin",
      commands = { "make suite" },
    })
    eq(err, nil, "verify_base reports no error on a green base")
    eq(result and result.ok, true, "verify_base passes a green base")
    eq(result and result.upstream, "origin/master", "verify_base names the upstream")
    eq(#checks_calls, 1, "verify_base runs the suite once")
    eq(checks_calls[1].commands[1], "make suite", "verify_base runs the declared suite")
    eq(checks_calls[1].opts.task_id, "base", "verify_base checks the base identity")
    local added = 0
    local removed = 0
    for _, call in ipairs(git_calls) do
      if call.name == "worktree_add" then
        added = added + 1
        eq(call.args[4], "origin/master", "verify_base checks out the upstream")
      elseif call.name == "worktree_remove" then
        removed = removed + 1
      end
    end
    eq(added, 1, "verify_base adds one worktree")
    eq(removed, 1, "verify_base removes its worktree")
  end

  do
    local git = fake_git()
    local checks = fake_checks(function()
      return red("make suite", 2, "2 tests failed")
    end)
    local result = merge.verify_base({
      git = git, checks = checks, repo = "/tmp/repo", root = "/tmp/root",
      base = "master", commands = { "make suite" },
    })
    eq(result and result.ok, false, "verify_base reports a red base")
    eq(result.failed[1].command, "make suite", "the red base names the command")
  end

  -- A stale worktree from a run that died is removed first.
  do
    local removed = 0
    local git = fake_git({
      worktree_list = function(root)
        return { "/tmp/root/merge-check/base" }
      end,
    })
    git.worktree_remove = function(_, path)
      removed = removed + 1
      return path == "/tmp/root/merge-check/base" or nil
    end
    local checks = fake_checks(green)
    merge.verify_base({
      git = git, checks = checks, repo = "/tmp/repo", root = "/tmp/root",
      base = "master", commands = { "make suite" },
    })
    eq(removed, 2, "a stale base worktree is removed before and after the run")
  end

  -- A base that cannot be fetched refuses the merge instead of guessing.
  do
    local git = fake_git({ fetch = function() return nil, "remote unreachable" end })
    local checks = fake_checks(green)
    local result, err = merge.verify_base({
      git = git, checks = checks, repo = "/tmp/repo", root = "/tmp/root",
      base = "master", commands = { "make suite" },
    })
    eq(result, nil, "a failed fetch yields no verdict")
    has(err, "remote unreachable", "the fetch failure names its cause")
  end

  -- run: the gate itself -----------------------------------------------------

  -- A red base refuses the merge: no gh call, the task is failed with the
  -- reason, and the result says the base is what is broken.
  do
    local git = fake_git()
    local checks = fake_checks(function()
      return red("make suite", 2, "2 tests failed")
    end)
    local failures = 0
    local state = {
      -- The stored task is the current one: run re-reads it so the transition
      -- sees the status the journal holds.
      load = function()
        return { tasks = { [base_task().id] = base_task() } }
      end,
      append = function() return true end,
      can_transition = function() return true end,
      transition = function()
        failures = failures + 1
        return { id = "T-base-1", status = "failed" }
      end,
    }
    local gh_calls = 0
    local result = merge.run({
      git = git,
      checks = checks,
      state = state,
      root = "/tmp/root",
      repo = "/tmp/repo",
      task = base_task(),
      base = "master",
      gh = "gh",
      -- The rebase is not what this test is about: skip it so the run reaches
      -- the base gate with only the git calls the gate itself makes.
      auto_rebase = false,
      suite = { "make suite" },
      pr_merge = function()
        gh_calls = gh_calls + 1
        return true
      end,
    })
    eq(gh_calls, 0, "a red base never asks GitHub to merge")
    eq(result and result.ok, false, "a red base refuses the merge")
    eq(result and result.base_red, true, "the refusal says the base is red")
    eq(failures, 1, "the task is moved to failed, not left merging")
    has(result and result.error or "", "base origin/master is red before this merge",
      "the refusal names the base")
    has(result and result.error or "", "make suite", "the refusal names the command")
    has(result and result.error or "", "fix the base, then resume the task",
      "the refusal carries the remedy")
    eq(result and result.diagnosis and result.diagnosis.cause, "base_red",
      "the refusal is typed")
    eq(result and result.diagnosis and result.diagnosis.retryable, true,
      "a red base is retryable once fixed")
  end

  -- No suite configured: the gate is off and the previous path runs untouched.
  do
    local git = fake_git()
    local checks, checks_calls = fake_checks(green)
    local state = {
      -- The stored task is the current one: run re-reads it so the transition
      -- sees the status the journal holds.
      load = function()
        return { tasks = { [base_task().id] = base_task() } }
      end,
      append = function() return true end,
      can_transition = function() return true end,
      transition = function() return { id = "T-base-1", status = "failed" } end,
      set_fields = function() return { id = "T-base-1" } end,
    }
    local result = merge.run({
      git = git,
      checks = checks,
      state = state,
      root = "/tmp/root",
      repo = "/tmp/repo",
      task = base_task(),
      base = "master",
      gh = "gh",
      auto_rebase = false,
      suite = {},
      verify = false,
      delete_branch = false,
    })
    eq(#checks_calls, 0, "no suite means no base verification")
    -- The run walked past the gate to the merge step itself: the stub git has no
    -- merge capability, so the refusal names merge_pr, never the base.
    eq(result and result.base_red, nil, "no base gate ran with no suite configured")
    has(result and result.error or "", "merge_pr", "the merge path is reached")
  end
end
