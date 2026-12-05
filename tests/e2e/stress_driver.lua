-- Stress-test driver entry point shared by two harnesses.
--
-- Two independently written harnesses drive the stress run through this one
-- path, and each reads its own environment:
--
--   * tests/stress16.sh (STRESS_PLAN set) runs the per-task real-merge driver:
--     it composes implement/checks/merge over a throwaway repository and
--     restores each pristine branch for the verifier.
--   * scripts/e2e-stress.sh (E2E_STRESS_PHASE set) runs the fixture-driven
--     end-to-end driver: it materialises the green base and drives N
--     intentions through the real pipeline, judging the run with the pure
--     invariants in tests/e2e/stress_assert.lua.
--
-- The dispatcher picks the body from the environment so the two harnesses never
-- share state, and neither body is wrapped, renamed or otherwise altered.

local function env_non_empty(...)
  for _, name in ipairs({ ... }) do
    local value = maki.uv.os_getenv(name)
    if value and value ~= "" then
      return value
    end
  end
  return nil
end

local function run_stress16()

-- Real-run driver for tests/stress16.sh (T-20261128-000a).
--
-- Runs inside maki's Lua host against a throwaway repository, bare remote and
-- fake `gh` created by the shell script. It composes the real modules and real
-- git for every one of the 16 tasks of tests/stress16/plan.json:
--
--   * `implement.run` (the production implementation turn) prepares the
--     dedicated worktree + branch from the SAME base (`stress16-base`) for
--     every task, runs the injected deterministic implementer (no model call),
--     commits and pushes the branch;
--   * the real declared check runs on the branch, then `git.pr_open` (real
--     `gh`) records the PR and moves the task to `pr_open`;
--   * the task goes through the production merge path (`merge.run`): real
--     rebase onto `origin/main`, real `gh pr merge --squash` (the fake `gh`
--     really pushes HEAD:main), real post-merge checks on a detached checkout
--     of the merged base, 16 successive real merges.
--
-- A rebase conflict is never resolved by this driver and never with
-- `--ours`/`--theirs`. The driver reproduces the PRODUCTION repair of
-- `runtime.lua` with the production functions: resolve the fresh `origin/main`
-- with `git.rev_parse`, put the branch back on it with `git.reset_hard`, set
-- the task back to `running`/`implement` and journal the conflict, then run
-- the production `implement.run` turn again with the conflict facts. The
-- re-implementation is therefore done by the production turn (its injected
-- implementer appends the task's marked lines to what the fresh base already
-- holds, so the union survives); a repair that cannot be additive fails the
-- run instead of being silently substituted. So a loss in `merge.rebase` or in
-- the production repair itself is revealed here, not hidden.
--
-- The branch published to the remote is the PRISTINE branch cut from the
-- common base (recorded before any rebase and restored after the merge), so
-- the verifier's `base..branch` diff per task is exactly that task's own
-- change, never the accumulated union of earlier merges.
--
-- The result file holds one `BRANCH <id> <branch>` line per task plus a final
-- `PASS`/`FAIL`, which tests/stress16.sh reads.

local PLAN_PATH = maki.uv.os_getenv("STRESS_PLAN")
local REPO = maki.uv.os_getenv("STRESS_REPO")
local STATE_ROOT = maki.uv.os_getenv("STRESS_STATE")
local WORKTREES = maki.uv.os_getenv("STRESS_WORKTREES")
local TASKS_DIR = maki.uv.os_getenv("STRESS_TASKS")
local RESULT = maki.uv.os_getenv("STRESS_RESULT")
local BASE_REF = maki.uv.os_getenv("STRESS_BASE")
local REMOTE = maki.uv.os_getenv("STRESS_REMOTE_NAME")
if not REMOTE or REMOTE == "" then
  REMOTE = "origin"
end
if not BASE_REF or BASE_REF == "" then
  BASE_REF = "stress16-base"
end
local RUNS = maki.fs.joinpath(STATE_ROOT, "runs")

local state = load_module("state")
local git = load_module("git")
local implement = load_module("implement")
local merge = load_module("merge")
local checks = make_checks()
local config = load_module("config")

-- The Lua checks module is gone; the stress driver runs the declared commands
-- itself, because the throwaway repositories carry no engine plan to read.
local function make_checks()
  local checks = {}
  function checks.run(commands, opts)
    opts = opts or {}
    local worktree = opts.worktree or opts.cwd or "."
    local results, failed = {}, {}
    for _, command in ipairs(commands or {}) do
      local job = maki.fn.jobstart({ "sh", "-c", command }, { cwd = worktree, scope = "plugin" })
      local res = maki.fn.jobwait(job, opts.timeout_ms or 60000)
      local entry = {
        command = command,
        code = res and res.exit_code or nil,
        ok = res and res.exit_code == 0 or false,
        stdout = res and (res.stdout or "") or "",
        stderr = res and (res.stderr or "") or "",
        timed_out = res and res.exit_code == 124 or false,
      }
      results[#results + 1] = entry
      if not entry.ok then
        failed[#failed + 1] = entry
      end
    end
    return { ok = #failed == 0, ran = #results, results = results, failed = failed }
  end
  function checks.write_report(root, task_id, result)
    local dir = maki.fs.joinpath(root, "checks")
    maki.fs.mkdir(dir, { parents = true })
    local path = maki.fs.joinpath(dir, tostring(task_id) .. ".json")
    local payload = result or {}
    payload.task_id = payload.task_id or task_id
    payload.path = payload.path or path
    payload.at = payload.at or os.date("!%Y-%m-%dT%H:%M:%SZ")
    if payload.ok == false and not payload.cause then
      payload.cause = "checks failed"
    end
    maki.fs.write(path, maki.json.encode(payload))
    return path
  end
  function checks.verify(opts)
    local run = checks.run(opts.checks, opts)
    run.rolled_back = false
    if run.ok ~= true and opts.rollback ~= false then
      local loaded = opts.state and opts.state.load and opts.state.load(opts.root)
      local task = loaded and loaded.tasks and loaded.tasks[opts.task_id]
      local checkpoints = task and task.checkpoints or {}
      local sha = checkpoints[#checkpoints]
      if sha and opts.git and opts.git.reset_hard then
        local head = opts.git.reset_hard(opts.worktree, sha)
        if head then
          run.rolled_back = true
          run.checkpoint = sha
          run.sha = head
        end
      end
    end
    run.report_path = checks.write_report(opts.root, opts.task_id, run)
    return run
  end
  return checks
end

-- The production repair bound: `merge.max_conflict_retries`, whose default in
-- config.lua is 2. It is read from the project's config when there is one, so
-- the harness never invents a bound of its own, and it is used with the
-- persisted `conflict_retries` counter exactly as runtime.lua does.
local DEFAULT_CONFLICT_RETRIES = 2

local out = {}
local failed = false
local branches = {}

local function emit(line)
  out[#out + 1] = line
end

local function fail(msg)
  failed = true
  emit("FAIL: " .. tostring(msg))
end

local function finish()
  emit(failed and "FAIL" or "PASS")
  local dir = RESULT:match("^(.*)/[^/]+$")
  if dir then
    maki.fs.mkdir(dir, { parents = true })
  end
  maki.fs.write(RESULT, table.concat(out, "\n") .. "\n")
end

local function die(msg)
  fail(msg)
  finish()
  return false
end

-- Files ----------------------------------------------------------------------

local function join(a, b)
  return maki.fs.joinpath(a, b)
end

-- The project's repair bound, read from its config when there is one, exactly
-- like runtime.lua's `conflict_retry_bound`: a config that tightens or loosens
-- `merge.max_conflict_retries` must drive this harness too, and the default is
-- config.lua's, never a constant invented here.
local function conflict_retry_bound()
  local cfg = config.load(join(REPO, "config.toml"))
  local configured = cfg and cfg.merge and tonumber(cfg.merge.max_conflict_retries)
  if configured ~= nil then
    return math.floor(configured)
  end
  return DEFAULT_CONFLICT_RETRIES
end

local function write_file(path, text)
  local dir = path:match("^(.*)/[^/]+$")
  if dir then
    maki.fs.mkdir(dir, { parents = true })
  end
  return maki.fs.write(path, text)
end

-- Additive write: the task's marked lines are appended to whatever the file
-- already holds. On a re-implementation on the fresh base the file already
-- carries the earlier tasks' lines, so appending is exactly the union the
-- intent requires.
local function append_lines(path, lines)
  local existing = maki.fs.read(path) or ""
  if existing ~= "" and existing:sub(-1) ~= "\n" then
    existing = existing .. "\n"
  end
  local body = table.concat(lines, "\n") .. "\n"
  return write_file(path, existing .. body)
end

local function apply_task(worktree, task)
  for path, lines in pairs(task.files or {}) do
    local wrote, err = append_lines(join(worktree, path), lines)
    if not wrote then
      return nil, "cannot write " .. path .. ": " .. tostring(err)
    end
  end
  for _, path in ipairs(task.deletes or {}) do
    local full = join(worktree, path)
    if maki.fs.metadata(full) then
      local removed, err = maki.fs.rm(full, { force = true })
      if not removed then
        return nil, "cannot delete " .. path .. ": " .. tostring(err)
      end
    end
  end
  return true
end

-- Plan -----------------------------------------------------------------------

local plan
local plan_by_id = {}
do
  local text = maki.fs.read(PLAN_PATH)
  if not text then
    die("cannot read plan at " .. tostring(PLAN_PATH))
    return
  end
  local ok, decoded = pcall(maki.json.decode, text)
  if not ok or type(decoded) ~= "table" or type(decoded.tasks) ~= "table" then
    die("cannot decode plan at " .. tostring(PLAN_PATH))
    return
  end
  plan = decoded
  for _, task in ipairs(plan.tasks) do
    plan_by_id[task.id] = task
  end
end

local function load_task(id)
  local loaded = state.load(STATE_ROOT)
  return loaded and loaded.tasks and loaded.tasks[id] or nil
end

-- The real check of a task, run in its worktree before the PR and again on the
-- merged base by `merge.run`: its own marker must live in its own exclusive
-- file. A real command (the production checks module), not a no-op.
local function task_check(task)
  return "grep -q " .. task.marker .. " exclusive/" .. task.id .. ".txt"
end

-- Injected deterministic implementer (no model call): it writes the plan's
-- marked lines into the worktree `implement.run` prepared. Everything around
-- it -- prepare, checkpoint, commit, push -- is the production turn.
local function implementer(request)
  local task = plan_by_id[request.task_id]
  if not task then
    return { ok = false, error = "unknown task: " .. tostring(request.task_id) }
  end
  local worktree = join(WORKTREES, tostring(request.task_id))
  local applied, err = apply_task(worktree, task)
  if not applied then
    return { ok = false, error = err }
  end
  return { ok = true, text = "wrote the marked lines of " .. task.id }
end

local SESSION = {
  system = "stress16-system",
  model_spec = "stress16/deterministic",
  thinking = "low",
  tools = { "read", "write", "run" },
}

-- Implementation turn (production) ------------------------------------------

local function run_implement(task, conflict, feedback)
  local result = implement.run({
    task = load_task(task.id),
    repo = REPO,
    state = state,
    root = STATE_ROOT,
    git = git,
    worktree_root = WORKTREES,
    tasks_dir = TASKS_DIR,
    remote = REMOTE,
    base_ref = BASE_REF,
    runner = implementer,
    session_opts = SESSION,
    state_root = RUNS,
    max_attempts = 1,
    conflict = conflict,
    feedback = feedback,
  })
  if not result.ok then
    return nil, result.error or "implement run failed", result
  end
  return result, nil
end

-- Verify turn -----------------------------------------------------------------

local function verify_task(task, worktree)
  local moved = state.transition(STATE_ROOT, task.id, "verifying", { phase = "verify" })
  if not moved then
    return nil, "cannot move " .. task.id .. " to verifying"
  end
  local result, err = checks.run({ task_check(task) }, {
    worktree = worktree,
    root = STATE_ROOT,
    task_id = task.id,
  })
  if not result then
    return nil, "checks of " .. task.id .. " could not run: " .. tostring(err)
  end
  if result.ok == false then
    return nil, "checks of " .. task.id .. " failed on its branch"
  end
  local reviewing = state.transition(STATE_ROOT, task.id, "reviewing", { phase = "review" })
  if not reviewing then
    return nil, "cannot move " .. task.id .. " to reviewing"
  end
  return true
end

-- PR -------------------------------------------------------------------------

local function open_pr(task, worktree, branch)
  local pr, err = git.pr_open(state, STATE_ROOT, task.id, {
    repo = REPO,
    worktree = worktree,
    base = "main",
    head = branch,
    title = task.id .. " stress16",
    body = "stress16 real-run driver",
    gh = "gh",
  })
  if not pr then
    return nil, err
  end
  return pr
end

-- Merge ----------------------------------------------------------------------

local function trim(s)
  return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_non_empty(s)
  return type(s) == "string" and trim(s) ~= ""
end

-- The production `conflict_file_list` (runtime.lua): the normalised files from
-- any of the three shapes merge.run reports. `conflict = true` names no file,
-- so the hunks git printed name them.
local function conflict_file_list(result)
  result = type(result) == "table" and result or {}
  if type(result.conflict_file_list) == "table" and #result.conflict_file_list > 0 then
    return result.conflict_file_list
  end
  local raw = result.conflict_files or result.conflict
  if type(raw) == "table" then
    return raw
  end
  local out = {}
  if type(raw) == "string" then
    for piece in raw:gmatch("[^,]+") do
      local name = trim(piece)
      if name ~= "" then
        out[#out + 1] = name
      end
    end
  end
  if #out == 0 then
    local hunks = type(result.conflict_hunks) == "table" and result.conflict_hunks
      or (type(result.hunks) == "table" and result.hunks or nil)
    for _, hunk in ipairs(hunks or {}) do
      if type(hunk) == "table" and is_non_empty(hunk.file) then
        out[#out + 1] = hunk.file
      end
    end
  end
  return out
end

local function conflict_files_text(result)
  local files = conflict_file_list(result)
  if #files == 0 then
    return "unknown"
  end
  return table.concat(files, ",")
end

-- The production `conflict_details` (runtime.lua): the ONE shape the runtime
-- hands to `implement.run`, aliases normalised. The repair prompt
-- (`implement.render_prompt`) reads `files`/`hunks`/`base`/`base_sha`/
-- `upstream`/`commit`/`command`, so a raw `merge.run` result would render no
-- facts at all; the driver therefore passes exactly what the runtime passes,
-- and a real implementer would receive the conflict it must resolve.
local function conflict_details(result, base)
  result = type(result) == "table" and result or {}
  local upstream = is_non_empty(result.upstream) and result.upstream
    or (REMOTE .. "/" .. tostring(is_non_empty(base) and base or "main"))
  local hunks = type(result.conflict_hunks) == "table" and result.conflict_hunks
    or (type(result.hunks) == "table" and result.hunks or nil)
  local commit = is_non_empty(result.conflict_commit) and result.conflict_commit
    or (is_non_empty(result.commit) and result.commit or nil)
  local command = is_non_empty(result.rebase_command) and result.rebase_command
    or (is_non_empty(result.command) and result.command or nil)
  return {
    files = conflict_file_list(result),
    hunks = hunks,
    base = is_non_empty(result.base) and result.base or (is_non_empty(base) and base or nil),
    base_sha = is_non_empty(result.base_sha) and result.base_sha or nil,
    upstream = upstream,
    commit = commit,
    command = command or ("git rebase " .. upstream),
  }
end

local function journal_conflict(task, details, summary)
  if type(state.append) ~= "function" then
    return
  end
  local lines = { summary }
  for _, hunk in ipairs(type(details.hunks) == "table" and details.hunks or {}) do
    if type(hunk) == "table" then
      lines[#lines + 1] = string.format("--- %s:%s\n%s",
        tostring(hunk.file or "unknown"), tostring(hunk.start or "?"),
        tostring(hunk.text or ""))
    end
  end
  pcall(state.append, STATE_ROOT, {
    kind = "note",
    task_id = task.id,
    text = table.concat(lines, "\n"),
  })
end

-- The production repair of `runtime.lua`, in its steps and its data: the fresh
-- base SHA (never a ref, `reset_hard` refuses refs), the reset onto it, the
-- task back to running/implement with the PERSISTED counter the runtime writes
-- (`conflict_retried` AND `conflict_retries`), the normalised conflict
-- journalled, the reset branch pushed, then the production implement turn again
-- with the conflict facts. The driver never writes a resolution itself and
-- never takes a conflict side.
local function repair_conflict(task, worktree, branch, details, repairs)
  local base_sha, rerr = git.rev_parse(worktree, REMOTE .. "/main")
  if not base_sha then
    return nil, "cannot resolve " .. REMOTE .. "/main: " .. tostring(rerr)
  end
  local reset, serr = git.reset_hard(worktree, base_sha)
  if not reset then
    return nil, "reset_hard onto the fresh base failed: " .. tostring(serr)
  end
  details.base_sha = details.base_sha or base_sha
  local moved, merr = state.set_fields(STATE_ROOT, task.id, {
    status = "running",
    phase = "implement",
    conflict_retried = true,
    conflict_retries = repairs,
  })
  if not moved then
    return nil, "cannot set " .. task.id .. " back to running: " .. tostring(merr)
  end
  journal_conflict(task, details,
    "merge conflict (repairable) on " .. details.upstream .. ": "
    .. (#details.files > 0 and table.concat(details.files, ", ") or "unknown")
    .. "; re-implementing on " .. base_sha)
  local pushed, perr = git.push(worktree, branch, { remote = REMOTE, force = true })
  if not pushed then
    return nil, "cannot push the branch put back on the fresh base: " .. tostring(perr)
  end
  return base_sha
end

local function merge_task(task, worktree, branch)
  local repairs = 0
  local bound = conflict_retry_bound()
  while true do
    local result = merge.run({
      task = task.id,
      worktree = worktree,
      repo = REPO,
      git = git,
      state = state,
      root = STATE_ROOT,
      remote = REMOTE,
      base = "main",
      checks = checks,
      gh = "gh",
      method = "squash",
      -- The post-merge check path is production behaviour: never skipped.
      verify = true,
      commands = { task_check(task) },
      delete_branch = false,
    })
    if result and result.ok then
      return true, result
    end
    -- The three repairable shapes are recognised exactly as runtime.lua does:
    -- `conflict = true`, `conflict` as the file list, or `conflict_files` alone.
    local details = (result and (result.conflict or result.conflict_files))
      and conflict_details(result, "main") or nil
    if not details then
      return nil, tostring(result and result.error or "merge failed")
    end
    if repairs >= bound then
      return nil, "conflict cannot be repaired within " .. bound
        .. " attempt(s) (merge.max_conflict_retries): " .. tostring(result.error)
    end
    repairs = repairs + 1
    local base_sha, rerr = repair_conflict(task, worktree, branch, details, repairs)
    if not base_sha then
      return nil, rerr
    end
    emit("CONFLICT " .. task.id .. " files=" .. conflict_files_text(result)
      .. " resolution=production-reimplementation base=" .. base_sha)
    local impl, ierr = run_implement(task, details,
      "the base moved under the branch; reconcile the conflict and re-implement")
    if not impl then
      return nil, "production re-implementation failed: " .. tostring(ierr)
    end
    emit("REDO " .. task.id .. " via=implement.run repair=" .. repairs
      .. " sha=" .. tostring(impl.sha))
    local verified, verr = verify_task(task, worktree)
    if not verified then
      return nil, verr
    end
    local pr, perr = open_pr(task, worktree, branch)
    if not pr then
      return nil, "issue/PR after repair: " .. tostring(perr)
    end
  end
end

-- Publish the pristine branch -------------------------------------------------

-- The verifier compares `base..branch` per task: it must see exactly that
-- task's change, so the remote branch is restored to the pristine commit cut
-- from the common base. The rebased/merged commits live in `main` only.
local function restore_pristine(worktree, branch, sha)
  if not sha then
    return nil, "no pristine commit recorded"
  end
  local result, err = git.run({
    "git", "-C", worktree, "push", "--force", REMOTE,
    sha .. ":refs/heads/" .. branch,
  })
  if not result then
    return nil, tostring(err)
  end
  if not result.ok then
    return nil, tostring(result.stderr or result.stdout or "push failed")
  end
  return true
end

-- Run ------------------------------------------------------------------------

for _, task in ipairs(plan.tasks) do
  local files = {}
  for path in pairs(task.files or {}) do
    files[#files + 1] = path
  end
  table.sort(files)
  local record, cerr = state.create(STATE_ROOT, {
    id = task.id,
    title = task.id .. " stress16",
    status = "ready",
    branch = task.branch,
    base_ref = BASE_REF,
    files = files,
    checks = { task_check(task) },
  })
  if not record then
    if not die("cannot create " .. task.id .. ": " .. tostring(cerr)) then
      return
    end
  end
end

for _, task in ipairs(plan.tasks) do
  local impl, ierr = run_implement(task, nil, nil)
  if not impl then
    if not die("implement " .. task.id .. ": " .. tostring(ierr)) then
      return
    end
  end

  local worktree = impl.ctx and impl.ctx.worktree
  local branch = impl.ctx and impl.ctx.branch
  if not worktree or not branch then
    if not die("implement " .. task.id .. ": no worktree/branch returned") then
      return
    end
  end
  -- The pristine commit: cut from the common base, carrying only this task's
  -- own change. It is what the verifier diffs; it is restored on the remote
  -- after the merge.
  local pristine = impl.sha

  local verified, verr = verify_task(task, worktree)
  if not verified then
    if not die(verr) then
      return
    end
  end

  local pr, perr = open_pr(task, worktree, branch)
  if not pr then
    if not die("issue/PR " .. task.id .. ": " .. tostring(perr)) then
      return
    end
  end

  local merged, merr = merge_task(task, worktree, branch)
  if not merged then
    if not die("merge " .. task.id .. ": " .. tostring(merr)) then
      return
    end
  end

  local restored, rerr = restore_pristine(worktree, branch, pristine)
  if not restored then
    if not die("restore pristine branch " .. branch .. ": " .. tostring(rerr)) then
      return
    end
  end

  branches[#branches + 1] = "BRANCH " .. task.id .. " " .. branch
end

for _, line in ipairs(branches) do
  emit(line)
end

finish()

end

local function run_e2e_stress()

-- End-to-end stress driver for scripts/e2e-stress.sh (T-20261128-000f).
--
-- Runs inside maki's Lua host against a throwaway repository created by the
-- shell. It uses the deterministic fixture (tests/e2e/stress_fixture.lua) and
-- the pure invariants (tests/e2e/stress_assert.lua). The journal-level
-- judgements live in that module; the checks this task owns (the scheduler
-- bound and the final-base content) run here because they need the fixture's
-- intentions and the live git repository, which the pure module must not touch.
--
-- Model turns are scripted: `EPS` writes the files the fixture declares and
-- returns a synthetic result. No model is called, so the CI mode costs nothing
-- (q1). The driver still exercises the real modules -- state, qualify,
-- pipeline, implement, checks, review, merge, deploy, git -- against a real
-- git repository, a bare remote and a fake `gh`.
--
-- The tasks are driven as interleaved coroutines: one pipeline per task. The
-- concurrency peak is replayed from the journal's active-status transitions,
-- never from a driver-side counter, and the hard `max_parallel` bound is proven
-- by `bound_probe()`: the same N tasks are submitted to a second state root
-- under a deliberately smaller bound, so an overrun is observable from the real
-- slot accounting. `--timeout` is a hard bound: every module call gets a
-- timeout clamped to the remaining budget, so the run cannot drift past it.
--
-- Two phases share this file:
--   E2E_STRESS_PHASE=base   materialise the fixture's green base tree in REPO
--                           (the shell commits and pushes it before the run);
--   E2E_STRESS_PHASE=run    submit N intentions, drive them to merged/deployed
--                           and judge the run with stress_assert.
--
-- Fault injection: E2E_STRESS_FAULT="<task_id>:<cause>" fails that task on
-- purpose, proving the non-zero path names the task and the cause. It is off
-- by default and never weakens an assertion.

local function env(name)
  return maki.uv.os_getenv(name)
end

local E2E_DIR = env("E2E_DIR")
local REPO = env("E2E_REPO")
local STATE_ROOT = env("E2E_STATE")
local TASKS_DIR = env("E2E_TASKS")
local WORKTREES = env("E2E_WORKTREES")
local RUNS = env("E2E_RUNS")
local CONFIG_PATH = env("E2E_CONFIG")
local RESULT = env("E2E_RESULT")
local ROOT = env("E2E_STRESS_ROOT") or maki.uv.cwd()

local PHASE = env("E2E_STRESS_PHASE") or "run"
local EXPECTED = tonumber(env("E2E_STRESS_TASKS") or "") or 16
local TIMEOUT = tonumber(env("E2E_STRESS_TIMEOUT") or "") or 300
local FAULT = env("E2E_STRESS_FAULT") or ""
local SEED = env("E2E_STRESS_SEED") or "stress"
-- The scheduler bound the harness exercises. The generated config must agree
-- (the config checks below assert 16); the value is then read back from the
-- config so a smaller bound is honoured instead of silently ignored. The real
-- bound is proven by `bound_probe()` below, which provisions every task against
-- a deliberately smaller max_parallel and reads the peak from `pipeline.slots`.
local DEFAULT_MAX_PARALLEL = 16
local MAX_PARALLEL = DEFAULT_MAX_PARALLEL

local out = {}
local failed = false

local function push(line)
  out[#out + 1] = line
end

local function ok(name)
  push("ok[" .. name .. "]")
end

local function fail_line(id, cause)
  failed = true
  push(string.format("FAIL: TASK %s: %s", tostring(id), tostring(cause)))
end

local function finish()
  push(failed and "FAIL" or "PASS")
  if RESULT then
    maki.fs.write(RESULT, table.concat(out, "\n") .. "\n")
  end
end

local function read(path)
  return maki.fs.read(path)
end

local function write(path, text)
  local dir = path:match("^(.*)/[^/]+$")
  if dir then
    maki.fs.mkdir(dir, { parents = true })
  end
  return maki.fs.write(path, text)
end

local function join(...)
  return maki.fs.joinpath(...)
end

-- Load a pure Lua module from the repository, outside `require` (which cannot
-- yield on maki.fs). The loaded chunk only sees maki and the global library.
local function load_file(path)
  local src = read(path)
  if not src then
    return nil, "cannot read " .. tostring(path)
  end
  local chunk, err = loadstring(src, "@" .. path)
  if not chunk then
    return nil, "cannot compile " .. tostring(path) .. ": " .. tostring(err)
  end
  setfenv(chunk, setmetatable({ maki = maki }, { __index = _G }))
  local called, mod = pcall(chunk)
  if not called then
    return nil, tostring(mod)
  end
  return mod
end

local fixture, fixture_err = load_file(join(ROOT, "tests", "e2e", "stress_fixture.lua"))
local invariants, invariants_err = load_file(join(ROOT, "tests", "e2e", "stress_assert.lua"))

-- Base phase -----------------------------------------------------------------
--
-- The shell owns `git init`, the commit, the bare remote and the green check.
-- This phase only materialises the fixture tree so there is one source of
-- truth for the base project.

if PHASE == "base" then
  if not fixture then
    fail_line("(global)", "cannot load stress fixture: " .. tostring(fixture_err))
    finish()
    return
  end
  local tree = fixture.base_tree({ seed = SEED })
  for _, file in ipairs(tree.files) do
    local wrote, werr = write(join(REPO, file.path), file.content)
    if not wrote then
      fail_line("(global)", "cannot write base file " .. file.path .. ": " .. tostring(werr))
      finish()
      return
    end
  end
  ok("base tree written")
  push("BASE")
  if RESULT then
    maki.fs.write(RESULT, table.concat(out, "\n") .. "\n")
  end
  return
end

-- Run phase ------------------------------------------------------------------

if not fixture or not invariants then
  fail_line("(global)", "cannot load harness modules: "
    .. tostring(fixture_err or invariants_err or "unknown"))
  finish()
  return
end

-- A module that raises while loading must still be a named failure: an
-- uncaught error aborts the driver before it writes a result, and the shell can
-- only report that as a muted `FAIL`. Every top-level call is guarded so the
-- result file always carries `FAIL: TASK <id>: <cause>`.
local function require_module(name)
  local called, mod = pcall(load_module, name)
  if not called then
    fail_line("(global)", "cannot load module " .. name .. ": " .. tostring(mod))
    return nil
  end
  return mod
end

local state = require_module("state")
local git = require_module("git")
local config = require_module("config")
local qualify = require_module("qualify")
local pipeline = require_module("pipeline")
local implement = require_module("implement")
local checks = make_checks()
local review = require_module("review")
local merge = require_module("merge")
local deploy = require_module("deploy")
local fence = require_module("fence")

if not (state and git and config and qualify and pipeline and implement and checks
    and review and merge and deploy and fence) then
  finish()
  return
end

local SESSION = {
  system = "stress-e2e-system",
  model_spec = "e2e/model",
  thinking = "low",
  tools = { "read", "write", "run" },
}

local problems = {}
local checks_reports = {}
local intents = {}
local intents_by_id = {}
local task_ids = {}

local function problem(id, cause)
  problems[#problems + 1] = { id = id, cause = cause }
end

local function run_cmd(args, cwd, timeout_ms)
  local job_opts = { cwd = cwd, tail = 400 }
  local started, job, err = pcall(maki.fn.jobstart, args, job_opts)
  if not started then
    err, job = job, nil
  end
  if not job and tostring(err):find("no active task", 1, true) then
    job_opts.scope = "plugin"
    local retried, retry_job, retry_err = pcall(maki.fn.jobstart, args, job_opts)
    if retried then
      job, err = retry_job, retry_err
    else
      job, err = nil, retry_job
    end
  end
  if not job then
    return nil, tostring(err)
  end
  local result, werr = maki.fn.jobwait(job, timeout_ms or 60000)
  if not result then
    return nil, tostring(werr)
  end
  return {
    code = result.exit_code,
    stdout = result.stdout or "",
    stderr = result.stderr or "",
  }
end

local function content_for(intent, path, existing)
  if path:match("^shared/") then
    -- Every task appends its own marker to the shared file it finds in its
    -- worktree. The marker is an addition, never a replacement: a conflict
    -- repair resets onto the fresh base (which already carries the markers of
    -- the tasks merged before) and appends this task's line, so the final base
    -- holds the UNION of every writer's bytes instead of the last writer's.
    local base = type(existing) == "string" and existing or ""
    if base ~= "" and base:sub(-1) ~= "\n" then
      base = base .. "\n"
    end
    local marker = "written by " .. intent.id
    if base:find(marker, 1, true) then
      return base
    end
    return base .. marker .. "\n"
  end
  return string.format("# %s\n\nowned by %s\n", path, intent.id)
end

local function apply_files(worktree, intent)
  for _, path in ipairs(intent.files) do
    local existing = read(join(worktree, path))
    write(join(worktree, path), content_for(intent, path, existing))
  end
end

local function task_of(id)
  local loaded = state.load(STATE_ROOT)
  return loaded and loaded.tasks and loaded.tasks[id] or nil
end

local function status_of(id)
  local task = task_of(id)
  return task and task.status or "missing"
end

local function fail_task(id, cause)
  cause = tostring(cause or "unknown")
  problem(id, cause)
  local task = task_of(id)
  if task and task.status ~= "failed" and state.can_transition(task.status, "failed") then
    state.transition(STATE_ROOT, id, "failed", {
      phase = task.phase or "implement",
      reason = cause,
      failure = { message = cause, cause = "stress_e2e", phase = task.phase or "implement", attempts = 1 },
    })
  end
end

-- Task selection -------------------------------------------------------------

-- With fewer than 16 tasks the run must still exercise a real merge conflict.
-- Indices 1, 5, 9 and 13 all belong to cluster alpha (the fixture assigns
-- clusters with `((index - 1) % 4) + 1`), so selecting them first guarantees
-- that at least four selected tasks share the same eight files -- even for the
-- bounded CI run (`--tasks 4`). Remaining slots are filled in ascending order.
local function select_indices(n)
  local selected, used = {}, {}
  local function add(index)
    if index >= 1 and index <= 16 and not used[index] and #selected < n then
      used[index] = true
      selected[#selected + 1] = index
    end
  end
  for _, index in ipairs({ 1, 5, 9, 13 }) do
    add(index)
  end
  for index = 1, 16 do
    add(index)
  end
  return selected
end

-- Config ---------------------------------------------------------------------

local config_ok = true

local function config_check(cond, name, detail)
  if cond then
    ok(name)
  else
    config_ok = false
    problem("(global)", name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

local loaded_ok, cfg, cfg_errors = pcall(config.load, CONFIG_PATH)
if not loaded_ok then
  -- `cfg` holds the raised message; re-shape it so the failure keeps its name.
  cfg, cfg_errors = nil, { "config.load raised: " .. tostring(cfg) }
end
config_check(cfg ~= nil, "config loads",
  cfg_errors and table.concat(cfg_errors, "; ") or nil)
if cfg then
  config_check(cfg.project and cfg.project.max_parallel == 16,
    "config max_parallel is 16", cfg.project and cfg.project.max_parallel)
  config_check(cfg.project and cfg.project.max_parallel_qualifiers >= 4,
    "config max_parallel_qualifiers is at least 4",
    cfg.project and cfg.project.max_parallel_qualifiers)
  config_check(cfg.merge and cfg.merge.auto_merge == true, "config auto_merge is on")
  config_check(cfg.deploy and cfg.deploy.auto_deploy == true, "config auto_deploy is on")
  config_check(cfg.deploy and cfg.deploy.confirm == false, "config deploy confirm is off")
  MAX_PARALLEL = tonumber(cfg.project and cfg.project.max_parallel) or MAX_PARALLEL
end

if not config_ok or not cfg then
  -- Never a bare FAIL: the problems list names the task and the cause, which is
  -- the contract the harness exits on. A bare FAIL would exit non-zero muted.
  if #problems == 0 then
    problem("(global)", "generated config is unusable: " .. tostring(CONFIG_PATH))
  end
  for _, item in ipairs(problems) do
    fail_line(item.id, item.cause)
  end
  finish()
  return
end

-- Submit ---------------------------------------------------------------------

local indices = select_indices(EXPECTED)
for _, index in ipairs(indices) do
  local intent = fixture.intention(index, { seed = SEED })
  intents[#intents + 1] = intent
  intents_by_id[intent.id] = intent
  task_ids[#task_ids + 1] = intent.id
end

local batch = {}
for _, intent in ipairs(intents) do
  batch[#batch + 1] = {
    id = intent.id,
    title = intent.title,
    intent = intent.intent,
    files = intent.files,
    checks = intent.checks,
    acceptance = intent.acceptance,
    depends_on = {},
  }
end

local applied_ok, applied, apply_err = pcall(qualify.apply, state, STATE_ROOT,
  { ok = true, tasks = batch }, { tasks_dir = TASKS_DIR })
if not applied_ok then
  applied, apply_err = nil, applied
end
if not applied then
  fail_line("(missing)", "cannot submit the intentions: " .. tostring(apply_err))
  finish()
  return
end
ok("submit " .. #task_ids .. " intentions")

-- Bound proof ----------------------------------------------------------------
--
-- The main run submits exactly as many tasks as the configured max_parallel,
-- so on its own it can never demonstrate that the scheduler refuses one task
-- too many. This second, isolated state root submits the SAME N tasks (>= 5 in
-- the bounded CI mode) against a deliberately smaller bound and reads the peak
-- from the real slot accounting (`pipeline.slots` over state.jsonl) after
-- `pipeline.tick` -- the real scheduler, not a driver-side counter. With more
-- tasks than slots, an overrun is observable: the tick that admits a fifth task
-- under a bound of four fails the run by name. Relaxing the bound to N must
-- then admit the remaining queue, which proves the earlier peak came from the
-- bound and not from the fixture size.

-- The bound is smaller than the task count, so an admission past it is
-- observable. It caps at 4 (the sheet's example) but halves on a small batch:
-- the bounded CI run (`--tasks 4`) still provisions more tasks than slots.
local function probe_bound(count)
  local bound = math.floor(count / 2)
  if bound > 4 then
    bound = 4
  end
  if bound < 1 then
    bound = 1
  end
  return bound
end

local function probe_tick(probe_root, bound)
  local called, result = pcall(pipeline.tick, {
    state = state,
    root = probe_root,
    max_parallel = bound,
    stall = false,
    apply = true,
    dispatch = function() end,
  })
  if not called then
    return nil, "pipeline.tick raised: " .. tostring(result)
  end
  if type(result) ~= "table" or not result.ok then
    return nil, "scheduler tick failed: " .. tostring(result and result.error)
  end
  return result
end

-- Returns `true` on success, or `nil, cause, offender_id`. `offender_id` is
-- the task the scheduler admitted past the bound (or the task in flight beyond
-- it), so the failure names a real task instead of a bare count.
local function bound_probe(batch)
  local probe_root = join(env("E2E_DIR") or (STATE_ROOT .. "-bound"), "bound-probe")
  local ids = {}
  for _, task in ipairs(batch) do
    ids[#ids + 1] = task.id
  end
  local bound = probe_bound(#ids)
  if #ids <= bound then
    return nil, string.format("the bound probe needs more than %d tasks, got %d",
      bound, #ids)
  end

  local called, applied, apply_err = pcall(qualify.apply, state, probe_root,
    { ok = true, tasks = batch }, { tasks_dir = TASKS_DIR })
  if not called then
    applied, apply_err = nil, applied
  end
  if not applied then
    return nil, "cannot submit the bound-probe tasks: " .. tostring(apply_err)
  end

  local first, err = probe_tick(probe_root, bound)
  if not first then
    return nil, err
  end
  if #first.started ~= bound then
    local offender = first.started[bound + 1]
    return nil, string.format("the scheduler admitted %d tasks under max_parallel %d",
      #first.started, bound), offender and offender.id
  end

  local loaded = state.load(probe_root)
  local inflight = pipeline.slots(loaded and loaded.tasks or {},
    { max_parallel = bound })
  if inflight ~= bound then
    local offender = first.started[inflight + 1]
    return nil, string.format(
      "slot accounting reports %d tasks in flight under max_parallel %d",
      inflight, bound), offender and offender.id
  end

  local second, serr = probe_tick(probe_root, bound)
  if not second then
    return nil, serr
  end
  if #second.started ~= 0 then
    return nil, string.format(
      "the scheduler admitted %d more tasks while the %d slots were taken",
      #second.started, bound), second.started[1] and second.started[1].id
  end
  local queued = #ids - bound
  local waiting = 0
  for _, entry in ipairs(second.skipped or {}) do
    if type(entry.reason) == "string" and entry.reason:find("free slot", 1, true) then
      waiting = waiting + 1
    end
  end
  if waiting ~= queued then
    return nil, string.format("%d of %d queued tasks named the slot limit %d",
      waiting, queued, bound)
  end

  local wide, werr = probe_tick(probe_root, #ids)
  if not wide then
    return nil, werr
  end
  if #wide.started ~= queued then
    return nil, string.format("the wider bound started %d of the %d queued tasks",
      #wide.started, queued)
  end
  local loaded_wide = state.load(probe_root)
  local wide_inflight = pipeline.slots(loaded_wide and loaded_wide.tasks or {},
    { max_parallel = #ids })
  if wide_inflight ~= #ids then
    return nil, string.format("the wider bound reached %d tasks in flight, expected %d",
      wide_inflight, #ids)
  end

  ok(string.format(
    "scheduler bound proven: %d tasks, max_parallel %d -> %d in flight (%d queued), max_parallel %d -> %d in flight",
    #ids, bound, inflight, queued, #ids, wide_inflight))
  return true
end

local probe_ok, probe_cause, probe_offender = bound_probe(batch)
if not probe_ok then
  fail_line(probe_offender or "(global)",
    "max_parallel invariant: " .. tostring(probe_cause))
end

-- Scheduler ------------------------------------------------------------------
--
-- The real scheduler decides what runs: `pipeline.tick` walks the journal and
-- hands only the admitted tasks to the dispatch callback. The driver runs
-- exactly those tasks -- it never invents its own work list -- so admission is
-- the pipeline's decision, and the bound it applies is the configured
-- max_parallel (proven non-vacuously by `bound_probe` above with more tasks
-- than slots).

local dispatched_ids = {}
local tick_ok, tick = pcall(pipeline.tick, {
  state = state,
  root = STATE_ROOT,
  max_parallel = MAX_PARALLEL,
  stall = false,
  apply = true,
  dispatch = function(task)
    if type(task) == "table" and task.id then
      dispatched_ids[#dispatched_ids + 1] = task.id
    end
  end,
})
if not tick_ok then
  tick = { ok = false, error = "pipeline.tick raised: " .. tostring(tick) }
end
if not tick.ok then
  fail_line("(global)", "scheduler tick failed: " .. tostring(tick.error))
elseif #tick.started ~= #task_ids then
  fail_line("(global)", string.format("scheduler started %d of %d tasks",
    #tick.started, #task_ids))
else
  ok("scheduler dispatched " .. #dispatched_ids .. " tasks under max_parallel "
    .. MAX_PARALLEL)
end

-- Fault injection (off by default) -------------------------------------------

local fault_id, fault_cause = nil, nil
if FAULT ~= "" then
  fault_id, fault_cause = FAULT:match("^([^:]+):(.*)$")
  if not fault_id or fault_id == "" then
    fault_id, fault_cause = FAULT, "injected fault"
  end
end

local fault_applied = false
if fault_id then
  for _, id in ipairs(task_ids) do
    if id == fault_id then
      fail_task(id, "injected fault: " .. tostring(fault_cause))
      fault_applied = true
      break
    end
  end
  if not fault_applied then
    problem("(global)", "fault injection names no submitted task: " .. tostring(fault_id))
  end
end

-- Wall-clock bound -----------------------------------------------------------
--
-- `--timeout` is a hard bound, not an advisory one: every module call gets a
-- timeout clamped to the remaining budget, and no new step starts once the
-- budget is gone. An overrun therefore fails by name instead of letting the run
-- drift past the declared duration.

local deadline = os.time() + TIMEOUT

local function remaining_ms()
  local left = deadline - os.time()
  if left <= 0 then
    return 0
  end
  return math.floor(left * 1000)
end

-- Milliseconds left, capped by `cap` (nil = no cap). Zero means the budget is
-- exhausted: no caller may start a step on it.
local function budget_ms(cap)
  local left = remaining_ms()
  if left <= 0 then
    return 0
  end
  if cap and cap < left then
    return cap
  end
  return left
end

local function budget_secs(cap)
  local ms = budget_ms(cap and cap * 1000 or nil)
  if ms <= 0 then
    return 0
  end
  return math.max(1, math.floor(ms / 1000))
end

local function timeout_cause(phase)
  return string.format("timeout: the %ds budget ran out before %s", TIMEOUT, phase)
end

local function expire(id, phase)
  problem(id, timeout_cause(phase))
end

-- Concurrency ----------------------------------------------------------------
--
-- Implement, verify, review and PR run for every task through
-- `maki.async.gather`, which really overlaps the coroutines on the host
-- scheduler. The peak is not a driver-side counter: it is replayed from the
-- `state.jsonl` status events (a task occupies a slot while it is in an active
-- status), i.e. from the same journal a supervisor reads. A sequential run
-- therefore shows a peak of 1 and fails `peak < #tasks`; a genuine overrun
-- shows more than `max_parallel` and fails `peak > max_parallel`. The hard
-- bound itself is proven separately by `bound_probe()` with more tasks than
-- slots. Merge and deploy stay sequential because both move the shared base.
--
-- Without a real async host the parallel stage cannot exist, so the driver says
-- so by name instead of degrading into a sequential run labelled parallel.

local gather = maki.async and maki.async.gather
if type(gather) ~= "function" then
  fail_line("(global)", "the host exposes no maki.async.gather: "
    .. "the tasks cannot run in parallel")
  finish()
  return
end

local max_conflict_retries =
  tonumber(cfg.merge and cfg.merge.max_conflict_retries) or 2
local conflict_repairs = 0

-- Stage 1: implement, verify, review, PR -------------------------------------
--
-- One coroutine per task, all in flight at once. A stage returns the cause of
-- its failure (nil on success); the state write happens after the gather, so a
-- failure is never recorded by a turn that is still racing the others.

local function stage_one(id)
  local intent = intents_by_id[id]
  if not intent then
    return "driver: no fixture intent for this task"
  end
  if remaining_ms() <= 0 then
    return timeout_cause("implementation")
  end
  local start_status = status_of(id)
  if start_status ~= "running" then
    return "driver: task is " .. tostring(start_status) .. " before implementation"
  end

  local impl = implement.run({
    task = task_of(id),
    repo = REPO,
    state = state,
    root = STATE_ROOT,
    git = git,
    worktree_root = WORKTREES,
    tasks_dir = TASKS_DIR,
    remote = "origin",
    base_ref = "main",
    runner = function(request)
      local worktree = join(WORKTREES, request.task_id)
      apply_files(worktree, intent)
      return { ok = true, text = "wrote " .. #intent.files .. " files" }
    end,
    session_opts = SESSION,
    state_root = RUNS,
    ctx = "stress",
    max_attempts = 1,
    deadline_secs = budget_secs(60),
  })
  if not impl.ok then
    return "implement: " .. tostring(impl.error)
  end

  if budget_ms() <= 0 then
    return timeout_cause("checks")
  end
  local verified = checks.verify({
    checks = intent.checks,
    worktree = impl.ctx.worktree,
    root = STATE_ROOT,
    task_id = id,
    state = state,
    git = git,
    rollback = true,
    timeout_ms = budget_ms(60000),
  })
  if not (verified and verified.ok) then
    return "checks: " .. tostring(verified and verified.error or "no result")
  end
  checks.write_report(STATE_ROOT, id, verified, {})
  state.transition(STATE_ROOT, id, "verifying", { phase = "verify" })
  state.transition(STATE_ROOT, id, "reviewing", { phase = "review" })

  local reviewed = review.review({
    task = id,
    worktree = impl.ctx.worktree,
    base = "origin/main",
    git = git,
    state = state,
    root = STATE_ROOT,
    runner = function()
      return { ok = true, text = '{"findings":[]}' }
    end,
    tasks_dir = TASKS_DIR,
    repo = REPO,
    state_root = RUNS,
    ctx = "stress",
    session_opts = SESSION,
    fence = fence,
  })
  if not (reviewed and reviewed.ok and reviewed.approved) then
    return "review: " .. tostring(reviewed and reviewed.error or "not approved")
  end

  local pr = git.pr_open(state, STATE_ROOT, id, {
    repo = REPO,
    worktree = impl.ctx.worktree,
    base = "main",
    head = impl.ctx.branch,
    title = intent.title,
    body = "Deterministic stress task.",
    gh = "gh",
  })
  if not pr then
    return "pr: pull request could not be opened"
  end
  ok("task " .. id .. " reviewed and PR opened")
  return nil
end

-- The injected fault already failed its task before this stage ran: scheduling
-- it here would report a second failure for the same task and blur the cause
-- the fault path is supposed to prove. Every other task runs.
local stage_ids = {}
for _, id in ipairs(dispatched_ids) do
  if not (fault_applied and id == fault_id) then
    stage_ids[#stage_ids + 1] = id
  end
end
if #stage_ids == 0 then
  -- Nothing was dispatched: the run would look terminal while no task was ever
  -- driven. Name it instead of reporting a silent PASS.
  fail_line("(global)", "the scheduler dispatched no task to run")
end

local stage_one_fns = {}
for _, id in ipairs(stage_ids) do
  stage_one_fns[#stage_one_fns + 1] = function()
    return stage_one(id)
  end
end

local stage_one_failures = 0
local gathered, stage_one_results = pcall(gather, stage_one_fns)
if not gathered then
  -- The host raised instead of returning per-task results: name every task
  -- rather than aborting with no result file.
  for _, id in ipairs(stage_ids) do
    fail_task(id, "driver: the parallel stage raised: " .. tostring(stage_one_results))
  end
  stage_one_failures = #stage_ids
  stage_one_results = nil
end
for index, id in ipairs(stage_ids) do
  local result = stage_one_results and stage_one_results[index]
  local cause
  if type(result) ~= "table" then
    cause = "driver: the parallel stage returned no result"
  elseif result.ok == false then
    cause = "driver: the parallel stage raised: " .. tostring(result.err)
  else
    cause = result.value
  end
  if cause then
    stage_one_failures = stage_one_failures + 1
    fail_task(id, cause)
  end
end

-- Stage 2: merge, repair, verify ---------------------------------------------
--
-- Merges are serialised: each one moves origin/main, and a concurrent merge
-- would race the base the others rebase onto. A conflict is repaired, not
-- escalated: the branch is moved back to the fresh base, the work is redone by
-- the same scripted runner, and the merge is retried.

-- Sequential stages move the shared base, so a raise there would abort the
-- whole driver. Guarding them keeps the failure named instead of muted.
local function guarded(label, fn)
  local called, result = pcall(fn)
  if not called then
    return nil, label .. " raised: " .. tostring(result)
  end
  return result
end

local function merge_one(id)
  if remaining_ms() <= 0 then
    expire(id, "merge")
    return
  end
  local status = status_of(id)
  if status ~= "pr_open" and status ~= "merging" then
    return
  end

  local task = task_of(id)
  local intent = intents_by_id[id]
  local worktree = task and task.worktree
  local branch = task and task.branch
  local function attempt()
    return merge.run({
      task = id,
      worktree = worktree,
      repo = REPO,
      git = git,
      state = state,
      root = STATE_ROOT,
      remote = "origin",
      base = "main",
      checks = checks,
      gh = "gh",
      method = "squash",
      verify = true,
      commands = intent.checks,
      timeout_ms = budget_ms(60000),
    })
  end
  local merged, merge_err = guarded("merge.run", attempt)
  if not merged then
    fail_task(id, "merge: " .. tostring(merge_err))
    return
  end
  local repairs = 0
  while not merged.ok and merged.conflict and repairs < max_conflict_retries do
    if budget_ms() <= 0 then
      expire(id, "conflict repair")
      return
    end
    repairs = repairs + 1
    conflict_repairs = conflict_repairs + 1
    if type(state.set_fields) == "function" then
      state.set_fields(STATE_ROOT, id, { conflict_retries = repairs })
    end
    local note = merged.repair_note
      or ("rebase conflict on origin/main will be redone on the fresh base")
    state.append(STATE_ROOT, {
      kind = "note",
      task_id = id,
      text = "merge conflict (repairable): " .. note,
    })
    local fetched = git.fetch(REPO, "origin")
    local base_sha = fetched and git.rev_parse(worktree, "origin/main")
    local reset = base_sha and git.reset_hard(worktree, base_sha)
    if not reset then
      fail_task(id, "conflict repair: cannot reset onto origin/main")
      return
    end
    apply_files(worktree, intent)
    local sha, cerr = git.commit(worktree, "fix: redo " .. id .. " on the fresh base")
    if not sha then
      fail_task(id, "conflict repair: commit failed: " .. tostring(cerr))
      return
    end
    local pushed, perr = git.push(worktree, branch, { remote = "origin", force = true })
    if not pushed then
      fail_task(id, "conflict repair: push failed: " .. tostring(perr))
      return
    end
    ok("task " .. id .. " conflict repaired on the fresh base (" .. repairs .. ")")
    merged, merge_err = guarded("merge.run", attempt)
    if not merged then
      fail_task(id, "merge: " .. tostring(merge_err))
      return
    end
  end
  if not merged.ok then
    fail_task(id, "merge: " .. tostring(merged.error))
    return
  end
  if merged.checks and merged.checks.ok == true then
    checks.write_report(STATE_ROOT, id, merged.checks, {})
    checks_reports[#checks_reports + 1] = {
      task_id = id,
      after_merge = true,
      ok = true,
      base = "origin/main",
    }
    ok("task " .. id .. " merged and the base is green")
  else
    fail_task(id, "post-merge checks are not green")
  end
end

for _, id in ipairs(task_ids) do
  merge_one(id)
end

-- Stage 3: deploy (unattended: [deploy] confirm = false) ---------------------

local function deploy_one(id)
  if remaining_ms() <= 0 then
    expire(id, "deploy")
    return
  end
  if status_of(id) ~= "merged" then
    return
  end
  local deployed, deploy_err = guarded("deploy.run", function()
    return deploy.run({
      task = id,
      root = STATE_ROOT,
      state = state,
      repo = REPO,
      plan_path = join(REPO, "deploy.md"),
      runner = function()
        return { ok = true, text = "deployed" }
      end,
      confirm = false,
      confirmed = true,
      session_opts = SESSION,
      state_root = RUNS,
      ctx = "stress",
      checks = checks,
      git = git,
      gh = "gh",
      worktree = REPO,
      timeout_ms = budget_ms(60000),
    })
  end)
  if not deployed then
    fail_task(id, "deploy: " .. tostring(deploy_err))
  elseif not deployed.ok then
    fail_task(id, "deploy: " .. tostring(deployed.error))
  else
    ok("task " .. id .. " deployed without confirmation")
  end
end

for _, id in ipairs(task_ids) do
  deploy_one(id)
end

if os.time() > deadline then
  problem("(global)", string.format("the run exceeded its %ds timeout by %ds",
    TIMEOUT, os.time() - deadline))
end

if conflict_repairs > 0 then
  ok("merge conflicts repaired automatically: " .. conflict_repairs)
end

-- Evidence collection --------------------------------------------------------

local function journal_events()
  local text = read(join(STATE_ROOT, "state.jsonl")) or ""
  local events = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local event = state.parse_line(line)
    if event then
      if event.kind == "task_created" then
        events[#events + 1] = { kind = "task", task_id = event.task_id, task = event.task }
      else
        events[#events + 1] = event
      end
    end
  end
  return events
end

local function git_residue_entries()
  local args = { "find", join(REPO, ".git"), "(", "-name", "REBASE_HEAD", "-o",
    "-name", "MERGE_HEAD", "-o", "-name", "CHERRY_PICK_HEAD", "-o",
    "-name", "rebase-merge", "-o", "-name", "rebase-apply", "-o",
    "-name", "index.lock", ")", "-print" }
  local result = run_cmd(args, REPO, 30000)
  local entries = {}
  if result and result.code == 0 then
    for line in result.stdout:gmatch("[^\r\n]+") do
      if line ~= "" then
        entries[#entries + 1] = line
      end
    end
  elseif result then
    -- The find itself failing is not git residue, but it must never hide one:
    -- report it as an unreadable git dir so the run is not silently green.
    entries[#entries + 1] = "unreadable git dir: " .. tostring(result.stderr)
  end
  return entries
end

-- Our own pid, from the host when it exposes one, else from the file the shell
-- writes just before `exec`-ing maki (so it really is the driver's pid). A
-- missing source is not "no children": the orphan invariant must fail by name.
local function self_pid()
  if type(maki.uv.os_getpid) == "function" then
    local called, pid = pcall(maki.uv.os_getpid)
    if called and pid then
      return tostring(pid)
    end
  end
  local path = env("E2E_STRESS_PIDFILE")
  if type(path) == "string" and path ~= "" then
    local text = read(path)
    local pid = type(text) == "string" and text:match("^%s*(%d+)%s*$")
    if pid then
      return pid
    end
  end
  return nil
end

local function leftover_children()
  local result, err = run_cmd({ "ps", "-eo", "pid=,ppid=,args=" }, REPO, 30000)
  if not result or result.code ~= 0 then
    -- An unreadable process table is not "no children": returning an empty
    -- list would silently skip the orphan invariant. Hand the invariant a
    -- parentless entry so it fails by name instead.
    local detail = err
    if not detail and result then
      detail = result.stderr
    end
    return { { pid = "?", ppid = nil, cmd = "cannot read the process table: " .. tostring(detail) } }
  end
  local pid_self = self_pid()
  if not pid_self then
    -- Without our own pid we cannot tell a leftover child from the harness
    -- itself, so the orphan invariant must fail rather than pass blind.
    return { { pid = "?", ppid = nil,
      cmd = "no pid source: neither maki.uv.os_getpid nor E2E_STRESS_PIDFILE is available" } }
  end
  local children = {}
  for line in result.stdout:gmatch("[^\r\n]+") do
    local pid, ppid, cmd = line:match("^%s*(%d+)%s+(%d+)%s+(.+)$")
    if pid and cmd and pid ~= pid_self then
      if cmd:find(WORKTREES or "\0", 1, true) or cmd:find(STATE_ROOT or "\0", 1, true) then
        children[#children + 1] = { pid = pid, ppid = ppid, cmd = cmd }
      end
    end
  end
  return children
end

local events = journal_events()
local worktree_list = run_cmd({ "git", "-C", REPO, "worktree", "list", "--porcelain" }, REPO, 30000)
local git_status = run_cmd({ "git", "-C", REPO, "status", "--porcelain" }, REPO, 30000)
local gh_log = read(env("E2E_GH_PR_LOG") or "") or ""

for _, id in ipairs(task_ids) do
  push(string.format("TASK %s %s", id, status_of(id)))
end

local terminal = 0
for _, id in ipairs(task_ids) do
  local status = status_of(id)
  if status == "merged" or status == "deployed" or status == "failed"
    or status == "abandoned" or status == "stalled" then
    terminal = terminal + 1
  end
end
if terminal < #task_ids then
  problem("(missing)", string.format("%d of %d tasks are terminal", terminal, #task_ids))
end

-- The peak is replayed from the journal: a task occupies a slot while it is in
-- an active status. Allowing for an injected fault (whose task never enters the
-- parallel stage), the reached peak must be exactly the number of driven tasks:
-- fewer means the stages did not actually overlap, more means the bound was
-- overrun. Both failures name the consequence instead of passing a counter.
local ACTIVE_STATUS = {
  running = true,
  verifying = true,
  reviewing = true,
  merging = true,
  deploying = true,
}

local function peak_active(list)
  local active, count, peak = {}, 0, 0
  for _, event in ipairs(list) do
    if type(event) == "table" and event.kind == "status"
      and type(event.task_id) == "string" then
      local id = event.task_id
      if ACTIVE_STATUS[event.status] then
        if not active[id] then
          active[id] = true
          count = count + 1
          if count > peak then
            peak = count
          end
        end
      elseif active[id] then
        active[id] = nil
        count = count - 1
      end
    end
  end
  return peak
end

local observed_parallel = peak_active(events)
if stage_one_failures == 0 then
  local expected_parallel = #stage_ids
  if observed_parallel > MAX_PARALLEL then
    problem("(global)", string.format(
      "journal shows %d tasks active at once, max_parallel %d",
      observed_parallel, MAX_PARALLEL))
  elseif observed_parallel < expected_parallel then
    problem("(global)", string.format(
      "journal shows only %d of %d tasks active at once: the pipeline did not overlap them",
      observed_parallel, expected_parallel))
  else
    ok(string.format("concurrency: %d tasks active at once, max_parallel %d never exceeded",
      observed_parallel, MAX_PARALLEL))
  end
end

local worktrees = invariants.parse_worktree_list(worktree_list and worktree_list.stdout or "")
for _, path in ipairs(worktrees) do
  if path ~= REPO then
    problem((path:match("T%-%d%d%d%d%d%d%d%d%-%w+") or "(global)"),
      "worktree still registered after merge: " .. path)
  end
end

-- Final base -----------------------------------------------------------------
--
-- The journal says a task merged; it does not say its bytes survived. Read the
-- final base itself (`origin/main`, the tip the fake gh really pushed) and
-- assert, for every task, that each of its private files is present with its own
-- content AND that every deliberately shared file carries the union of all its
-- writers' markers. A repair that resets the branch onto the fresh base and
-- rewrites the files must therefore preserve what was merged before; a
-- last-writer-wins repair loses a marker and fails the run by name. Each
-- expectation is also written to `base-expect.tsv` so the shell can re-check the
-- same facts against the bare remote.

local function base_file(path)
  local result = run_cmd({ "git", "-C", REPO, "show", "origin/main:" .. path },
    REPO, 30000)
  if not result or result.code ~= 0 then
    return nil, result and result.stderr or "git show failed"
  end
  return result.stdout
end

local function verify_final_base()
  local fetched, ferr = run_cmd({ "git", "-C", REPO, "fetch", "origin" },
    REPO, math.max(1, budget_ms(30000)))
  if not fetched or fetched.code ~= 0 then
    problem("(global)", "cannot fetch the final base: "
      .. tostring(fetched and fetched.stderr or ferr))
    return
  end

  local base_lines = {}
  for _, file in ipairs(fixture.base_tree({ seed = SEED }).files) do
    base_lines[file.path] = (file.content:match("^[^\n]*") or file.content)
  end

  local expected_rows = {}
  local defects = 0
  for _, id in ipairs(task_ids) do
    local intent = intents_by_id[id]
    -- Only a task that claims to have landed is checked: a task that never
    -- merged is reported by `terminal_outcomes`, and its absence from the base
    -- is not a second defect. The fault-injection mode relies on this, so the
    -- injected task is reported exactly once with its injected cause.
    local status = status_of(id)
    if intent and (status == "merged" or status == "deployed") then
      local reported = false
      local function defect(cause)
        defects = defects + 1
        if not reported then
          reported = true
          fail_line(id, cause)
        end
      end
      for _, path in ipairs(intent.files) do
        local content = base_file(path)
        if content == nil then
          defect("file missing from the final base: " .. path)
        elseif path:match("^shared/") then
          expected_rows[#expected_rows + 1] = "shared\t" .. id .. "\t" .. path
          if not content:find("written by " .. id, 1, true) then
            defect("the final base lost this task's bytes in the shared file " .. path)
          elseif base_lines[path] and not content:find(base_lines[path], 1, true) then
            defect("the final base lost the base content of " .. path)
          end
        else
          expected_rows[#expected_rows + 1] = "private\t" .. id .. "\t" .. path
          if not content:find("owned by " .. id, 1, true) then
            defect("the final base does not carry this task's bytes in " .. path)
          end
        end
      end
    end
  end

  local evidence_dir = env("E2E_DIR")
  if evidence_dir then
    write(join(evidence_dir, "base-expect.tsv"),
      table.concat(expected_rows, "\n") .. "\n")
  end
  if defects == 0 then
    ok("final base: every task's files and every shared file's full union present")
  end
end

verify_final_base()

local evidence = {
  expected = #task_ids,
  task_ids = task_ids,
  events = events,
  prs = gh_log,
  checks_reports = checks_reports,
  max_parallel = MAX_PARALLEL,
  repo = REPO,
  worktree_roots = { WORKTREES },
  worktrees = worktrees,
  git_meta = git_residue_entries(),
  git_status = git_status and git_status.stdout or "",
  children = leftover_children(),
  observed_parallel = observed_parallel,
  merge = { max_conflict_retries = max_conflict_retries },
}

local invariants_ok, failures = invariants.validate(evidence)
if not invariants_ok then
  for _, failure in ipairs(failures or {}) do
    local diagnostic = tostring(failure.diagnostic)
    -- The injected fault is the whole point of that mode: its task was already
    -- reported failed once with the injected cause, so the invariants must not
    -- repeat it. Every other task's failure is still surfaced.
    local is_faulted = fault_applied and diagnostic:find("TASK " .. fault_id .. ":", 1, true) == 1
    if not is_faulted then
      -- `diagnostic` is already `TASK <id>: <cause>`; keep the contract exact.
      failed = true
      push("FAIL: " .. diagnostic)
    end
  end
end

for _, item in ipairs(problems) do
  fail_line(item.id, item.cause)
end

finish()

end

if env_non_empty("STRESS_PLAN") then
  run_stress16()
else
  run_e2e_stress()
end
