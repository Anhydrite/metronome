-- Tests for tests/e2e/stress_assert.lua (T-20261128-000e).
--
-- The stress harness proves 16 parallel tasks merge on their own; that proof is
-- only usable if each requirement is a pure function that can be exercised
-- without running the 16-task scenario. Every invariant is therefore tested
-- twice here: on green evidence it must pass, and on evidence corrupted by one
-- real defect it must fail with a diagnostic that names the task and the exact
-- cause -- never `false` alone and never a generic message.

return function()
  -- Locate tests/e2e/stress_assert.lua. The unit harness runs from the
  -- repository root, but resolve upwards too so a run from a subdirectory still
  -- loads the real module instead of silently testing nothing.
  local function module_path()
    local cwd = maki.uv.cwd()
    local dir = cwd
    for _ = 1, 8 do
      local candidate = maki.fs.joinpath(dir, "tests", "e2e", "stress_assert.lua")
      if maki.fs.read(candidate) ~= nil then
        return candidate
      end
      local parent = maki.fs.joinpath(dir, "..")
      if parent == dir then
        break
      end
      dir = parent
    end
    return nil
  end

  local path = module_path()
  if not path then
    error("cannot find tests/e2e/stress_assert.lua from " .. tostring(maki.uv.cwd()))
  end
  local src = maki.fs.read(path)
  local chunk, lerr = loadstring(src, "@" .. path)
  if not chunk then
    error("cannot compile " .. path .. ": " .. tostring(lerr))
  end
  setfenv(chunk, setmetatable({ maki = maki }, { __index = _G }))
  local A = chunk()

  eq(type(A), "table", "stress_assert returns a module table")

  local IDS = { "T-20261128-000a", "T-20261128-000b" }
  local REPO = "/srv/stress/repo"
  local WT_ROOT = "/srv/stress/worktrees"

  local function copy(value)
    if type(value) ~= "table" then
      return value
    end
    local out = {}
    for k, v in pairs(value) do
      out[k] = copy(v)
    end
    return out
  end

  -- One coherent, green evidence set: two tasks, both merged, both PRs MERGED,
  -- both with a green post-merge report, one auto-repaired conflict that left
  -- its journal note, no residue and no child process.
  local function green()
    return {
      expected = 2,
      task_ids = { IDS[1], IDS[2] },
      events = {
        { kind = "task", task_id = IDS[1], task = { id = IDS[1], status = "ready" } },
        { kind = "task", task_id = IDS[2], task = { id = IDS[2], status = "ready" } },
        { kind = "status", task_id = IDS[1], status = "running" },
        { kind = "status", task_id = IDS[2], status = "running" },
        {
          kind = "note",
          task_id = IDS[1],
          text = "merge conflict (repairable): rebase conflict on origin/main will be redone on the fresh base",
        },
        { kind = "field", task_id = IDS[1], fields = { conflict_retried = true, conflict_retries = 1 } },
        { kind = "status", task_id = IDS[1], status = "merged" },
        { kind = "status", task_id = IDS[2], status = "merged" },
      },
      prs = {
        { number = 1, task_id = IDS[1], state = "MERGED" },
        { number = 2, task_id = IDS[2], state = "MERGED" },
      },
      checks_reports = {
        { task_id = IDS[1], after_merge = true, ok = true, base = "abc1234" },
        { task_id = IDS[2], after_merge = true, ok = true, base = "def5678" },
      },
      max_parallel = 2,
      repo = REPO,
      worktree_roots = { WT_ROOT },
      worktrees = { REPO, WT_ROOT .. "/" .. IDS[1], WT_ROOT .. "/" .. IDS[2] },
      git_meta = {},
      git_status = "",
      self_pid = 1000,
      live_pids = { 1000 },
      children = {},
      merge = { max_conflict_retries = 2 },
    }
  end

  -- Each invariant must expose a name, run on injected evidence, and return
  -- (ok, diagnostic) with a string diagnostic on failure.
  local INVARIANTS = {
    "terminal_outcomes",
    "no_failure_statuses",
    "prs_merged",
    "post_merge_checks",
    "max_concurrency",
    "git_residue",
    "no_orphan_children",
    "conflicts_repaired",
  }

  eq(type(A.invariants), "table", "the module lists its invariants")
  eq(#A.invariants, #INVARIANTS, "every required invariant is listed")
  local by_name = {}
  for _, inv in ipairs(A.invariants) do
    by_name[inv.name] = inv.fn
  end
  for _, name in ipairs(INVARIANTS) do
    eq(type(by_name[name]), "function", "invariant " .. name .. " is exposed")
    eq(type(A[name]), "function", "A." .. name .. " is a function")
    local good, diagnostic = A[name](green())
    eq(good, true, name .. ": green evidence passes")
    eq(diagnostic, nil, name .. ": green evidence returns no diagnostic")
  end

  -- A violating invariant returns a string `TASK <id>: <cause>`. This helper
  -- enforces the shape on every red case, so a bare boolean or a generic
  -- message can never slip through.
  local function expect_fail(name, evidence, id, cause)
    local good, diagnostic = A[name](evidence)
    eq(good, false, name .. ": corrupted evidence fails")
    eq(type(diagnostic), "string", name .. ": diagnostic is a string, not a boolean")
    if type(diagnostic) == "string" then
      eq(diagnostic:sub(1, 5), "TASK ", name .. ": diagnostic starts with TASK")
      has(diagnostic, "TASK " .. id .. ":", name .. ": diagnostic names the task " .. id)
      has(diagnostic, cause, name .. ": diagnostic names the cause")
    end
  end

  -- terminal_outcomes: 16/16 merged or deployed ------------------------------

  local e = green()
  e.events[#e.events + 1] = { kind = "status", task_id = IDS[2], status = "failed" }
  expect_fail("terminal_outcomes", e, IDS[2], "expected merged or deployed")

  -- A task missing from the journal is named from the declared ids.
  e = green()
  e.task_ids = { IDS[1], IDS[2], "T-20261128-000c" }
  e.expected = 3
  expect_fail("terminal_outcomes", e, "T-20261128-000c", "no journal record")

  -- Without a declared id list the count mismatch still fails with a TASK id.
  e = green()
  e.expected = 16
  expect_fail("terminal_outcomes", e, "(missing)", "journal records 2 tasks, expected 16")

  -- A task the harness spawned beyond the declared list is reported, even when
  -- every declared task is merged: a 17th task in `running` must not slip
  -- through the declared list's count.
  e = green()
  local extra_id = "T-20261128-0017"
  e.events[#e.events + 1] = { kind = "status", task_id = extra_id, status = "running" }
  expect_fail("terminal_outcomes", e, extra_id, "beyond the 2 declared")

  -- A deployed task is a valid terminal outcome, not a failure.
  e = green()
  e.events[#e.events] = { kind = "status", task_id = IDS[2], status = "deployed" }
  local deployed_ok, deployed_diag = A.terminal_outcomes(e)
  eq(deployed_ok, true, "terminal_outcomes: deployed counts as merged")
  eq(deployed_diag, nil, "terminal_outcomes: deployed returns no diagnostic")

  -- no_failure_statuses: 0 failed, 0 stalled, 0 abandoned --------------------

  for _, status in ipairs({ "failed", "stalled", "abandoned" }) do
    e = green()
    e.events[#e.events + 1] = { kind = "status", task_id = IDS[1], status = status }
    expect_fail("no_failure_statuses", e, IDS[1], status)
  end

  -- prs_merged: every PR the fake gh lists is really MERGED -------------------

  e = green()
  e.prs[1].state = "OPEN"
  expect_fail("prs_merged", e, IDS[1], "expected MERGED")

  e = green()
  e.prs[2].state = "CLOSED"
  expect_fail("prs_merged", e, IDS[2], "expected MERGED")

  -- A merged task with no PR at all is its own defect.
  e = green()
  table.remove(e.prs, 2)
  expect_fail("prs_merged", e, IDS[2], "no PR")

  -- The fake gh log can be fed as text and parsed into the same evidence.
  local parsed = A.parse_gh_log("T-20261128-000a pr #7 MERGED\nT-20261128-000b pr #8 OPEN\n")
  eq(#parsed, 2, "parse_gh_log reads one entry per logged PR")
  eq(parsed[1].number, "7", "parse_gh_log keeps the PR number")
  eq(parsed[1].state, "MERGED", "parse_gh_log keeps the PR state")
  eq(parsed[2].task_id, IDS[2], "parse_gh_log keeps the task id")
  e = green()
  e.prs = "T-20261128-000a pr #7 MERGED\nT-20261128-000b pr #8 OPEN\n"
  expect_fail("prs_merged", e, IDS[2], "expected MERGED")

  -- post_merge_checks: a green report exists for every merged task ------------

  e = green()
  e.checks_reports[1].ok = false
  expect_fail("post_merge_checks", e, IDS[1], "post-merge checks are red")

  e = green()
  table.remove(e.checks_reports, 2)
  expect_fail("post_merge_checks", e, IDS[2], "no green post-merge checks report")

  -- A report from the pre-merge worktree is not the proof the base stayed green.
  e = green()
  e.checks_reports[1].after_merge = false
  expect_fail("post_merge_checks", e, IDS[1], "not from the merged base")

  e = green()
  e.checks_reports[1].base = ""
  expect_fail("post_merge_checks", e, IDS[1], "names no merged base")

  -- max_concurrency: measured from the journal, never above max_parallel ------

  e = green()
  e.max_parallel = 1
  expect_fail("max_concurrency", e, IDS[2], "exceeds max_parallel 1")

  -- The bound is 16 when the evidence does not say otherwise.
  e = green()
  e.max_parallel = nil
  local many = {}
  for i = 1, 17 do
    many[#many + 1] = { kind = "status", task_id = string.format("T-20261128-%04d", i), status = "running" }
  end
  e.events = many
  e.task_ids = nil
  e.expected = 17
  expect_fail("max_concurrency", e, "T-20261128-0017", "exceeds max_parallel 16")

  -- git_residue: no rebase/merge state, no lock, no undeclared worktree -------

  e = green()
  e.git_meta = { REPO .. "/.git/worktrees/" .. IDS[1] .. "/REBASE_HEAD" }
  expect_fail("git_residue", e, IDS[1], "REBASE_HEAD")

  e = green()
  e.git_meta = { REPO .. "/.git/MERGE_HEAD" }
  expect_fail("git_residue", e, "(global)", "MERGE_HEAD")

  e = green()
  e.git_meta = { REPO .. "/.git/index.lock" }
  expect_fail("git_residue", e, "(global)", "index.lock")

  e = green()
  e.worktrees = { REPO, WT_ROOT .. "/" .. IDS[1], "/tmp/stray/" .. IDS[2] }
  expect_fail("git_residue", e, IDS[2], "outside the declared worktree roots")

  -- `git worktree list` output is accepted verbatim.
  e = green()
  e.worktrees = REPO .. "  abc1234 [main]\n/tmp/stray/" .. IDS[2] .. "  def5678 [x]\n"
  expect_fail("git_residue", e, IDS[2], "outside the declared worktree roots")

  -- `git worktree list --porcelain` metadata lines (`HEAD <sha>`, `branch
  -- <ref>`, `bare`, `detached`, `locked`, `prunable <reason>`) are not worktree
  -- paths: only `worktree <path>` lines are, so a clean porcelain listing must
  -- not inject bogus entries like `HEAD`.
  e = green()
  e.worktrees = "worktree " .. REPO .. "\nHEAD abc1234\nbranch refs/heads/main\nbare\n"
  local porcelain_ok, porcelain_diag = A.git_residue(e)
  eq(porcelain_ok, true, "git_residue: porcelain metadata lines are not worktree paths")
  eq(porcelain_diag, nil, "git_residue: porcelain metadata lines yield no diagnostic")

  -- A stray worktree in the porcelain form is still caught, past the metadata.
  e = green()
  e.worktrees = table.concat({
    "worktree " .. REPO,
    "HEAD 0123456789abcdef",
    "branch refs/heads/main",
    "worktree " .. WT_ROOT .. "/" .. IDS[1],
    "HEAD abc1234",
    "branch refs/heads/" .. IDS[1],
    "worktree /tmp/stray/" .. IDS[2],
    "HEAD def5678",
    "detached",
    "locked",
    "prunable gitdir file points to non-existent location",
  }, "\n")
  expect_fail("git_residue", e, IDS[2], "outside the declared worktree roots")

  -- A single worktree record (not wrapped in a list) is read as one worktree,
  -- not flattened into its scalar fields.
  e = green()
  e.worktrees = { path = WT_ROOT .. "/" .. IDS[1], head = "abc1234" }
  local one_wt_ok, one_wt_diag = A.git_residue(e)
  eq(one_wt_ok, true, "git_residue: a single worktree record is accepted")
  eq(one_wt_diag, nil, "git_residue: a single worktree record yields no diagnostic")

  e = green()
  e.git_status = "UU docs/" .. IDS[1] .. "/file.md\n"
  expect_fail("git_residue", e, IDS[1], "unmerged")

  -- no_orphan_children: no child process survives the run ---------------------

  e = green()
  e.children = { { pid = 4242, ppid = 1, cmd = "maki run " .. IDS[1] } }
  expect_fail("no_orphan_children", e, IDS[1], "orphaned")

  -- A live child of a parent that is gone is orphaned even with ppid 0.
  e = green()
  e.children = { { pid = 4243, ppid = 0, cmd = "git fetch " .. IDS[2] } }
  expect_fail("no_orphan_children", e, IDS[2], "orphaned")

  -- A bare pid list cannot prove parentage: leftover children are orphans.
  e = green()
  e.children = { 4244 }
  expect_fail("no_orphan_children", e, "(global)", "4244")

  -- A single child record (not wrapped in a list) is read as one child, not
  -- flattened into its scalar fields.
  e = green()
  e.children = { pid = 4246, ppid = 1, cmd = "maki run " .. IDS[1] }
  expect_fail("no_orphan_children", e, IDS[1], "orphaned")

  -- Without any live set, every ppid is outside the (empty) live set: a
  -- leftover child with a plausible-looking ppid is still an orphan.
  e = green()
  e.self_pid = nil
  e.live_pids = nil
  e.children = { { pid = 4245, ppid = 77, cmd = "maki run " .. IDS[2] } }
  expect_fail("no_orphan_children", e, IDS[2], "orphaned")

  -- conflicts_repaired: note journaled, retries under the bound, no escalation -

  -- Green already covers a retried task with its note; drop the note and the
  -- repair counter becomes an unjournaled conflict.
  expect_fail("conflicts_repaired",
    (function()
      local copy_e = copy(green())
      for i = #copy_e.events, 1, -1 do
        if copy_e.events[i].kind == "note" then
          table.remove(copy_e.events, i)
        end
      end
      return copy_e
    end)(), IDS[1], "without a repairable-conflict note")

  e = green()
  e.events[#e.events + 1] = { kind = "field", task_id = IDS[1], fields = { conflict_retries = 2 } }
  expect_fail("conflicts_repaired", e, IDS[1], "reached the bound merge.max_conflict_retries 2")

  e = green()
  e.events[#e.events + 1] = { kind = "note", task_id = IDS[2], text = "conflict requires human intervention" }
  expect_fail("conflicts_repaired", e, IDS[2], "escalated to a human")

  -- A tighter project bound is honoured: retries 1 is already at the bound 1.
  e = green()
  e.merge = { max_conflict_retries = 1 }
  expect_fail("conflicts_repaired", e, IDS[1], "reached the bound merge.max_conflict_retries 1")

  -- validate: aggregate green/red with the invariant name ---------------------

  local all_ok, diagnostics = A.validate(green())
  eq(all_ok, true, "validate: green evidence passes every invariant")
  eq(diagnostics, nil, "validate: green evidence returns no diagnostics")
  eq(type(A.report), "function", "validate: report is exposed")

  e = green()
  e.prs[1].state = "OPEN"
  e.events[#e.events + 1] = { kind = "status", task_id = IDS[2], status = "failed" }
  local any_ok, found = A.validate(e)
  eq(any_ok, false, "validate: a defect fails the aggregate")
  eq(type(found), "table", "validate: failures come as a list")
  local named = {}
  for _, entry in ipairs(found or {}) do
    eq(type(entry.diagnostic), "string", "validate: " .. tostring(entry.invariant) .. " carries a diagnostic")
    has(entry.diagnostic, "TASK ", "validate: " .. tostring(entry.invariant) .. " names the task")
    named[entry.invariant] = true
  end
  eq(named.prs_merged, true, "validate: the PR defect is reported")
  eq(named.no_failure_statuses, true, "validate: the failure status is reported")
  has(A.report(e), "prs_merged", "report: the invariant name appears in the text")
  has(A.report(e), "TASK " .. IDS[1] .. ":", "report: the exact task id appears in the text")
end
