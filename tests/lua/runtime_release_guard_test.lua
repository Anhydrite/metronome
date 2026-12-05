-- Release guard: prove the guarantee the exit guard gives at the drain level.
--
-- The previous task taught `runtime.run_task` to release a task a pilot stops
-- piloting (see `runtime_stale_verdict_test.lua`). This file pins the contract
-- that makes the release a real recovery instead of a second freeze:
--
--   * a turn that ends on a legitimate hand-back (`pr_open` with
--     `auto_merge = false`, `merged`/`deployed`, a `failed` result) triggers
--     nothing: no guard note, no guard field, no extra dispatch, no `slot_wait`;
--   * the release is a candidate the *real* `pipeline.tick` picks up — it is
--     parked `slot_wait` whatever its (non-terminal) status and is not counted
--     in flight, so it never waits on the slot it is itself holding;
--   * `max_parallel` is obeyed: with another task in flight the tick reports
--     the released task skipped as "waiting for a free slot (max_parallel
--     reached)" and dispatches nothing; once a slot frees, the runtime's own
--     drain moves it `running -> running` clearing `slot_wait` and dispatches
--     it exactly once at phase `implement` — no `resume`, no manual dispatch;
--   * the re-dispatch is single-pilot and non-destructive: no `reset_hard`,
--     no worktree removal, no branch deletion, and `implement.run` gets the
--     same task, worktree and branch it recorded — checkpoints and commits
--     survive;
--   * requirement 4 non-regression: a tick called the way
--     `runtime.after_questions` calls it (`stall = false`) never marks a
--     running task `stalled`, and a guard-parked task is never recorded as a
--     failure by the drain.
--
-- The `pipeline` module is the real one, driven through `pipeline.tick` with
-- `apply = true` over the same in-memory state stub the runtime writes to: the
-- point is that the existing scheduler picks the release up, so stubbing its
-- tick would prove nothing. `spawn` is the production shape — asynchronous —
-- so it queues the job and the test runs it, like the host scheduler does: the
-- runtime's own drain passes are told apart from the test's observations, and
-- the re-dispatch below is proved to come from the drain, never from a
-- `resume`.
--
-- The cases live in top-level functions (Lua 5.1 caps a function at 200
-- locals).

local ACTIVE = {
  running = true,
  verifying = true,
  reviewing = true,
  merging = true,
  deploying = true,
}

local TERMINAL = {
  merged = true,
  deployed = true,
  failed = true,
  abandoned = true,
}

local runtime_module, pipeline_module

local function modules()
  if not runtime_module then
    runtime_module = load_module("runtime")
    pipeline_module = load_module("pipeline")
  end
  return runtime_module, pipeline_module
end

-- A journal-written stamp, in UTC like the real one.
local function utc_stamp(offset_secs)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - (offset_secs or 0))
end

-- Build one case: a runtime over stubbed deps, an in-memory journal, and the
-- real scheduler module. `opts.review`, `opts.implement`, `opts.merge` and
-- `opts.deploy` customise the turn; everything else is a shared fixture.
local function new_case(opts)
  opts = opts or {}
  local runtime, pipeline = modules()
  local tag = opts.tag or "case"
  local root = mktmpdir("metronome-runtime-release-guard-" .. tag)
  local config = maki.fs.joinpath(root, "config.toml")
  -- `submit` refuses an unbound project: the config file must exist, even
  -- though `deps.config.load` is stubbed.
  maki.fs.write(config, "[project]\nrepo = \"/tmp/repo\"\n")

  local paths = {
    repo = "/tmp/repo",
    root = root,
    tasks = maki.fs.joinpath(root, "tasks"),
    worktrees = maki.fs.joinpath(root, "worktrees"),
    runs = maki.fs.joinpath(root, "runs"),
    prompts = maki.fs.joinpath(root, "prompts"),
    config = config,
  }

  local task_id = opts.task_id or "T-20261128-0001"
  local tasks = {}
  local journal = {
    transitions = {},
    notes = {},
    fields = {},
    set_fields = {},
  }
  local git_destructive = {}

  local env = {
    runtime = runtime,
    pipeline = pipeline,
    paths = paths,
    tasks = tasks,
    journal = journal,
    git_destructive = git_destructive,
    implement_calls = {},
    task_id = task_id,
    -- Jobs the runtime spawned (the production drain is asynchronous).
    jobs = {},
    -- The exact `fields` tables the implementer stub wrote, so a guard field
    -- write can be told apart from the fixture's own bookkeeping.
    stub_fields = {},
  }

  local api = {}
  env.api = api
  api.load = function()
    return { tasks = tasks }
  end

  -- Mirror the real module's invariant: a slot-wait flag never survives a move
  -- into an active or terminal status (a task that holds a slot is not parked).
  local function apply_fields(task, fields)
    local merged = {}
    for key, value in pairs(fields or {}) do
      merged[key] = value
    end
    for key, value in pairs(merged) do
      if key == "slot_wait" and value == false then
        task.slot_wait = nil
        task.slot_wait_since = nil
      else
        task[key] = value
      end
    end
  end

  api.transition = function(_, id, to, extra)
    local task = tasks[id]
    if not task then
      return nil, "unknown task: " .. tostring(id)
    end
    journal.transitions[#journal.transitions + 1] = { id = id, status = to, extra = extra }
    task.status = to
    if type(extra) == "table" then
      if extra.phase then
        task.phase = extra.phase
      end
      local fields = type(extra.fields) == "table" and extra.fields or nil
      if (ACTIVE[to] or TERMINAL[to]) and task.slot_wait
        and not (fields and fields.slot_wait ~= nil) then
        local merged = {}
        for key, value in pairs(fields or {}) do
          merged[key] = value
        end
        merged.slot_wait = false
        fields = merged
      end
      if fields then
        journal.fields[#journal.fields + 1] = { id = id, fields = fields }
        apply_fields(task, fields)
      end
    end
    return task
  end

  api.set_fields = function(_, id, fields)
    local task = tasks[id]
    if not task then
      return nil, "unknown task: " .. tostring(id)
    end
    journal.set_fields[#journal.set_fields + 1] = { id = id, fields = fields }
    apply_fields(task, fields)
    return task
  end

  api.append = function(_, event)
    local events = event
    if type(events) ~= "table" or type(events[1]) ~= "table" then
      events = { event }
    end
    for _, one in ipairs(events) do
      if type(one) == "table" and one.kind == "note" then
        journal.notes[#journal.notes + 1] = one.text
      elseif type(one) == "table" and one.kind == "field" and tasks[one.task_id] then
        journal.fields[#journal.fields + 1] = { id = one.task_id, fields = one.fields }
        apply_fields(tasks[one.task_id], one.fields)
      elseif type(one) == "table" and one.kind == "status" and tasks[one.task_id] then
        journal.transitions[#journal.transitions + 1] = {
          id = one.task_id, status = one.status, extra = one,
        }
        tasks[one.task_id].status = one.status
        if one.phase then
          tasks[one.task_id].phase = one.phase
        end
      end
    end
    return { tasks = tasks }
  end

  local function destructive(name)
    return function()
      git_destructive[#git_destructive + 1] = name
      return nil
    end
  end

  local deps = {
    config = {
      load = function()
        return {
          project = {
            repo = "/tmp/repo",
            base_ref = "main",
            max_parallel = opts.max_parallel or 1,
          },
          checks = {
            default = { "true" },
            timeout_secs = 10,
            re_run_after_merge = false,
          },
          merge = { method = "squash", auto_merge = opts.auto_merge == true },
          review = { max_rounds = 3, engine = "model" },
          deploy = { auto_deploy = opts.auto_deploy == true, confirm = false },
        }
      end,
    },
    state = api,
    roles = {
      session_opts = function()
        return { system = "", model_spec = "m", thinking = "low", tools = {} }
      end,
    },
    implement = {
      run = function(o)
        -- Mirror `implement.lua`: a retry re-attaches the worktree and branch
        -- the task already carries, and records them on the task. The worktree
        -- root and the task both come from the runtime, so the observations
        -- below are what the runtime really supplied — never a value derived
        -- from the task id on its own.
        local task = type(o.task) == "table" and o.task or nil
        local id = task and task.id or task_id
        local prior_worktree = task and task.worktree or nil
        local prior_branch = task and task.branch or nil
        local worktree = prior_worktree or maki.fs.joinpath(o.worktree_root, tostring(id))
        local branch = prior_branch or ("metronome/task-" .. tostring(id))
        local call = {
          task_id = id,
          worktree_root = o.worktree_root,
          worktree = worktree,
          branch = branch,
          prior_worktree = prior_worktree,
          prior_branch = prior_branch,
        }
        env.implement_calls[#env.implement_calls + 1] = call
        if task and o.state and type(o.state.set_fields) == "function" then
          local fields = { worktree = worktree, branch = branch }
          env.stub_fields[fields] = true
          o.state.set_fields(o.root, id, fields)
        end
        if type(opts.implement) == "function" then
          return opts.implement(env, o, call)
        end
        return { ok = true, ctx = { worktree = worktree, branch = branch }, sha = "sha1" }
      end,
      read_sheet = function() return {} end,
    },
    verifier = {
      verify = function() return { ok = true } end,
      write_report = function() end,
    },
    engine = { converge = function() return { ok = true } end },
    review = {
      loop = function(o)
        if type(opts.review) == "function" then
          return opts.review(env, o)
        end
        return { ok = true, approved = true, round = 1, sha = "sha1" }
      end,
    },
    git = {
      pr_open = function() return { number = 1, url = "u", state = "open" } end,
      pr_attach = function() return true end,
      reset_hard = destructive("reset_hard"),
      clean = destructive("clean"),
      worktree_remove = destructive("worktree_remove"),
      branch_delete = destructive("branch_delete"),
    },
    merge = {
      run = function(o)
        if type(opts.merge) == "function" then
          return opts.merge(env, o)
        end
        api.transition(o.root, o.task, "merged", { phase = "merge" })
        return { ok = true }
      end,
    },
    deploy = {
      run = function(o)
        if type(opts.deploy) == "function" then
          return opts.deploy(env, o)
        end
        api.transition(o.root, o.task, "deployed", { phase = "deploy" })
        return { ok = true }
      end,
    },
    -- The real scheduler: the whole point of this file.
    pipeline = pipeline,
    paths = function() return paths end,
    -- The production shape: the drain is asynchronous. Queue each spawned job
    -- and let the test run it, so the runtime's own drain passes can be told
    -- apart from the test's observations.
    async = true,
    spawn = function(fn)
      env.jobs[#env.jobs + 1] = fn
    end,
    wait_turn_end = false,
    runner = {},
    qualify = {
      next_id = function() return task_id end,
      apply = function()
        tasks[task_id] = tasks[task_id] or {
          id = task_id,
          title = "t",
          status = "ready",
          files = { "src/file.lua" },
          checks = { "true" },
          updated_at = utc_stamp(0),
        }
        return { ok = true, tasks = { tasks[task_id] } }
      end,
    },
    questions = { round = function() return { questions = {} } end },
    analyze = { gate = function() return { ok = true } end },
    calibrate = {},
    fence = {},
    mode = {},
  }

  local rt, err = runtime.new(deps)
  if not rt then
    error("runtime.new refused the stubbed deps: " .. tostring(err))
  end
  env.rt = rt
  env.deps = deps
  return env
end

-- Start the turn the way production does: `submit` (fast lane) creates the
-- ready task and arms the drain.
local function start_turn(env)
  return env.rt.submit({ intention = "implement the thing", fast = true }, { session = "S1" })
end

-- Run exactly one job the runtime spawned, like the host scheduler would.
local function run_one_job(env)
  local fn = table.remove(env.jobs, 1)
  if type(fn) ~= "function" then
    error("no queued job to run")
  end
  fn()
end

-- Run the spawned jobs until `predicate` holds. This runs the runtime's own
-- drain passes; it never dispatches anything itself.
local function run_jobs_until(env, predicate, what)
  local guard = 0
  while not predicate() do
    if #env.jobs == 0 then
      error("no queued job left while waiting for " .. tostring(what))
    end
    run_one_job(env)
    guard = guard + 1
    if guard > 100 then
      error("more than 100 jobs while waiting for " .. tostring(what))
    end
  end
end

-- Let every queued job run to completion (a bounded number of them).
local function drain_all(env)
  local guard = 0
  while #env.jobs > 0 do
    run_one_job(env)
    guard = guard + 1
    if guard > 200 then
      error("spawn loop: more than 200 jobs")
    end
  end
end

local function guard_notes(env)
  local found = {}
  for _, text in ipairs(env.journal.notes) do
    if tostring(text):find("pilot returned with task", 1, true) then
      found[#found + 1] = text
    end
  end
  return found
end

-- Field writes that belong to the failure policy, not to the exit guard: a
-- turn ending on a `failed` result legitimately records its failure.
local FAILURE_POLICY_KEYS = {
  failure = true,
  failure_reason = true,
}

local function is_failure_policy_write(fields)
  local any = false
  for key in pairs(fields) do
    if not FAILURE_POLICY_KEYS[key] then
      return false
    end
    any = true
  end
  return any
end

-- Every field the guard could have written to the journal, whatever the key: a
-- guard that wrote any other field than `slot_wait` must not go unnoticed. The
-- fixture's own implementer bookkeeping and the failure policy's record are
-- excluded, since neither comes from the exit guard.
local function guard_field_writes(env)
  local found = {}
  local function scan(list)
    for _, entry in ipairs(list) do
      local fields = type(entry) == "table" and entry.fields or nil
      if type(fields) == "table" and not env.stub_fields[fields]
        and not is_failure_policy_write(fields) then
        found[#found + 1] = entry
      end
    end
  end
  scan(env.journal.fields)
  scan(env.journal.set_fields)
  return found
end

local function transitions_to(env, id, status)
  local found = {}
  for _, move in ipairs(env.journal.transitions) do
    if move.id == id and move.status == status then
      found[#found + 1] = move
    end
  end
  return found
end

-- 1) Normal endings trigger nothing -----------------------------------------
--
-- Every legitimate hand-back ends the turn with the task in a status this
-- pilot no longer drives. The guard must do nothing at all: no note, no field,
-- no `slot_wait`, no extra dispatch. This is the "no parasitic re-dispatch"
-- case.
local function case_normal_endings(env)
  local outcomes = {
    { name = "pr_open", auto_merge = false, auto_deploy = false, want = "pr_open" },
    { name = "merged", auto_merge = true, auto_deploy = false, want = "merged" },
    { name = "deployed", auto_merge = true, auto_deploy = true, want = "deployed" },
    { name = "failed", fail = true, want = "failed" },
  }

  for _, outcome in ipairs(outcomes) do
    local case = new_case({
      tag = "normal-" .. outcome.name,
      auto_merge = outcome.auto_merge,
      auto_deploy = outcome.auto_deploy,
      implement = outcome.fail and function()
        return { ok = false, error = "checks failed" }
      end or nil,
    })

    local result = start_turn(case)
    eq(type(result), "table", "submit returns a result (" .. outcome.name .. ")")
    drain_all(case)

    local task = case.tasks[case.task_id]
    eq(type(task), "table", "the turn created the task (" .. outcome.name .. ")")
    eq(task and task.status, outcome.want,
      "the turn ends on " .. outcome.name .. " (got " .. tostring(task and task.status) .. ")")

    -- No guard note, and no guard field of any kind (not just `slot_wait`).
    eq(#guard_notes(case), 0,
      "a " .. outcome.name .. " hand-back writes no release note")
    local writes = guard_field_writes(case)
    eq(#writes, 0,
      "a " .. outcome.name .. " hand-back writes no guard field at all")
    eq(task and task.slot_wait, nil,
      "a " .. outcome.name .. " hand-back leaves the task unparked")

    -- No extra dispatch: exactly the one implementer turn the submit started.
    eq(#case.implement_calls, 1,
      "a " .. outcome.name .. " hand-back triggers no parasitic re-dispatch")

    -- Nothing destroyed on the way out either.
    eq(#case.git_destructive, 0,
      "a " .. outcome.name .. " hand-back makes no destructive git call")

    local log_text = maki.fs.read(maki.fs.joinpath(case.paths.root, "runtime.log")) or ""
    eq(log_text:find("pilot returned with task", 1, true), nil,
      "runtime.log carries no release line for " .. outcome.name)
  end
end

-- 2) max_parallel obedience, 3) single pilot, 4) artefact reuse -------------
--
-- A stale review verdict releases the task while another task holds the only
-- slot. The real tick must park it, report the slot wait and dispatch nothing;
-- once the slot frees, the runtime's own drain moves it back to `running`
-- (clearing `slot_wait`) and re-dispatches it exactly once, reusing the
-- worktree and branch the first turn recorded.
local function case_release_respects_max_parallel(env)
  local occupier_id = "T-20261128-0002"
  local review_calls = 0
  local case = new_case({
    tag = "release-max-parallel",
    max_parallel = 1,
    auto_merge = false,
    review = function(self)
      review_calls = review_calls + 1
      if review_calls == 1 then
        -- The observed trigger: by the time the verdict lands, the task has
        -- been moved back to `running` by the round's own fix turn (or another
        -- pilot), and another task occupies the only slot.
        self.tasks[self.task_id].status = "running"
        self.tasks[occupier_id] = {
          id = occupier_id,
          title = "occupier",
          status = "running",
          phase = "implement",
          files = { "src/other.lua" },
          checks = { "true" },
          updated_at = utc_stamp(95 * 60),
        }
        return { ok = true, discarded = true, stale = true }
      end
      return { ok = true, approved = true, round = 1, sha = "sha1" }
    end,
  })

  local id = case.task_id
  start_turn(case)
  -- Non-regression of the claim/spawn couple this file depends on:
  -- `schedule_job` claims the pass *before* spawning it, so the pass is
  -- already queued (`#jobs >= 1`) while `has_pending()` — "waiting *and* not
  -- claimed" — is already `false`. Moving the claim after the spawn would let
  -- a host-killed pass be lost, so the two reads must stay distinct.
  local claimed = case.rt.drain_state()
  eq(#case.jobs >= 1, true, "the submit queues a drain pass")
  eq(claimed.claimed, true, "the drain pass is claimed before it is spawned")
  eq(case.rt.has_pending(), false, "a claimed pass is never reported as pending")
  -- The dispatch completes through the runtime's own drain, not through the
  -- test: run the queued jobs until the release has parked the task.
  run_jobs_until(case, function()
    local task = case.tasks[id]
    return type(task) == "table" and task.slot_wait == true
  end, "the release")

  local task = case.tasks[id]
  local occupier = case.tasks[occupier_id]

  -- The release happened: parked for a full re-dispatch, never left as a
  -- `running` task with nobody piloting it.
  eq(task.status, "running", "the released task keeps its current status")
  eq(task.slot_wait, true, "the release parks the task for re-dispatch")
  eq(task.phase, "implement", "the re-dispatch restarts at implement")
  local notes = guard_notes(case)
  eq(#notes, 1, "exactly one release note is written")
  has(tostring(notes[1]), "pilot returned with task " .. id .. " still in running",
    "the note names the status")
  has(tostring(notes[1]), "stale review verdict", "the note names the cause")
  local writes = guard_field_writes(case)
  eq(#writes, 1, "the release writes exactly one guard field set")
  eq(writes[1] and writes[1].fields and writes[1].fields.slot_wait, true,
    "the guard field set is the dispatch ticket (slot_wait)")

  local log_text = maki.fs.read(maki.fs.joinpath(case.paths.root, "runtime.log")) or ""
  has(log_text, "pilot returned with task " .. id .. " still in running: re-dispatching",
    "runtime.log carries the release line")
  has(log_text, "stale review verdict", "the log line names the cause")

  -- The release armed the production drain on top of the dispatch completion,
  -- so the re-dispatch does not depend on a human `/reload` (`resume`). "Armed"
  -- is the real invariant, and it has two shapes: work may be waiting to be
  -- drained (`pending`) *or* a pass may already own the drain (`claimed` —
  -- `schedule_job` claims before spawning, so `has_pending()` alone can be
  -- `false` while the drain is armed). Assert the disjunction, never one name.
  local drain = case.rt.drain_state()
  eq(drain.pending or drain.claimed, true, "the release leaves the drain armed")
  eq(#case.jobs >= 2, true,
    "the release arms a drain pass on top of the dispatch completion ("
      .. tostring(#case.jobs) .. " queued)")

  -- The released task is parked, not in flight: it is excluded from the
  -- in-flight count, so it never waits on the slot it is itself holding.
  local in_flight, cap = case.pipeline.slots(case.tasks, { max_parallel = 1 })
  eq(in_flight, 1, "only the occupying task holds a slot")
  eq(cap, 1, "the cap is the configured max_parallel")
  local parked_only = { [id] = task }
  local self_in_flight = case.pipeline.slots(parked_only, { max_parallel = 1 })
  eq(self_in_flight, 0, "the parked task is never charged against its own slot")
  eq(occupier.status, "running", "the occupying task is still in flight")

  -- With the cap full, the real tick reports the parked task as waiting for a
  -- free slot and dispatches nothing. `stall = false` is the
  -- `runtime.after_questions` shape: a stale `updated_at` must not mark it
  -- stalled.
  local dispatched = {}
  local function spy(dispatched_task, phase)
    dispatched[#dispatched + 1] = { id = dispatched_task.id, phase = phase }
  end
  local blocked = case.pipeline.tick({
    state = case.api,
    root = case.paths.root,
    max_parallel = 1,
    stall = false,
    apply = true,
    dispatch = spy,
    max_attempts = 0,
  })
  eq(blocked.ok, true, "the tick succeeds")
  eq(#blocked.started, 0, "no task starts while the cap is full")
  eq(#dispatched, 0, "the blocked tick dispatches nothing")
  eq(#blocked.stalled, 0, "stall = false marks no running task stalled")
  local reason
  for _, skip in ipairs(blocked.skipped or {}) do
    if skip.id == id then
      reason = skip.reason
    end
  end
  eq(reason ~= nil, true, "the tick reports the released task as skipped")
  has(tostring(reason), "waiting for a free slot (max_parallel reached)",
    "the skip names the max_parallel limit")

  -- Requirement 4 non-regression: the drain never turns a guard-parked task
  -- into a failure, and a genuine running task is not condemned by the timer.
  eq(task.status, "running", "the drain leaves the parked task in running")
  eq(task.failure, nil, "no failure record is written for the parked task")
  eq(task.failure_reason, nil, "no failure reason is written for the parked task")
  eq(occupier.status, "running", "stall = false never marks a running task stalled")
  for _, move in ipairs(case.journal.transitions) do
    eq(move.status ~= "failed", true, "no turn is recorded as a failure")
  end

  -- Free the slot. Nothing is dispatched by the test: the runtime's own queued
  -- drain is what picks the parked ticket up and re-dispatches it.
  case.api.transition(case.paths.root, occupier_id, "abandoned", { reason = "termine" })
  local before = #case.implement_calls
  eq(before, 1, "the first turn ran the implementer once")
  run_jobs_until(case, function()
    return #case.implement_calls > before
  end, "the drain re-dispatch")
  drain_all(case)

  -- One tick moved the parked task back to `running` and cleared the wait in
  -- that same append; the task was dispatched exactly once afterwards.
  local moves_to_running = transitions_to(case, id, "running")
  eq(#moves_to_running, 2,
    "the task moved to running twice: the first dispatch and the re-dispatch")
  local cleared = nil
  for _, move in ipairs(moves_to_running) do
    local extra = type(move.extra) == "table" and move.extra or {}
    if type(extra.fields) == "table" and extra.fields.slot_wait == false then
      cleared = move
    end
  end
  eq(cleared ~= nil, true, "the re-dispatch clears slot_wait with its running move")
  eq(cleared and cleared.extra and cleared.extra.phase, "implement",
    "the re-dispatch restarts at phase implement")
  eq(task.status, "pr_open", "the re-dispatched turn hands the task back at pr_open")
  eq(task.slot_wait, nil, "the re-dispatched task is no longer parked")

  -- 3) Single pilot: exactly two implementer turns in total, the re-dispatched
  -- one opened by the drain after the parked task was counted as parked.
  eq(#case.implement_calls, 2, "the released task is re-dispatched exactly once")
  local first, second = case.implement_calls[1], case.implement_calls[2]
  eq(second.task_id, id, "the re-dispatch dispatches the released task only")

  -- 4) Artefact reuse: the worktree and branch the runtime supplies are the
  -- recorded ones — same root, same task directory, same branch, and the
  -- second turn found both already on the task. Nothing was reset, removed or
  -- deleted, so checkpoints and commits survive.
  eq(first.worktree_root, case.paths.worktrees,
    "the runtime supplies the project worktree root to the implementer")
  eq(first.worktree, maki.fs.joinpath(case.paths.worktrees, id),
    "the first turn works in <worktrees>/<task id>")
  -- The first turn started with nothing recorded; the re-dispatch's `prior_*`
  -- below therefore come from the state the runtime persisted, not from a
  -- default the stub could have invented on both calls.
  eq(first.prior_worktree, nil, "the first turn starts without a recorded worktree")
  eq(first.prior_branch, nil, "the first turn starts without a recorded branch")
  eq(second.worktree_root, case.paths.worktrees,
    "the re-dispatch gets the project worktree root, never a synthetic one")
  eq(second.worktree_root, first.worktree_root, "the re-dispatch gets the same root")
  eq(second.prior_worktree ~= nil, true,
    "the re-dispatch finds the worktree the first turn recorded")
  eq(second.prior_worktree, first.worktree,
    "the re-dispatch reuses the recorded worktree, not a fresh one")
  eq(second.worktree, first.worktree, "the re-dispatch gets the same worktree")
  eq(second.prior_branch, first.branch,
    "the re-dispatch reuses the recorded branch, not a new one")
  eq(second.branch, first.branch, "the re-dispatch gets the same branch")
  eq(task.worktree, first.worktree,
    "the runtime keeps the worktree on the task across the release")
  eq(task.branch, first.branch,
    "the runtime keeps the branch on the task across the release")
  eq(#case.git_destructive, 0,
    "no reset, worktree removal or branch deletion: "
      .. table.concat(case.git_destructive, ","))
end

return function()
  local env = {}
  case_normal_endings(env)
  case_release_respects_max_parallel(env)
end
