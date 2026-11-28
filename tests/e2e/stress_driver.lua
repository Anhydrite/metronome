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
local checks = require_module("checks")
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
