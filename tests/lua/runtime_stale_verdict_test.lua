-- Tests for the runtime's exit guard: a turn never hands back a task it was
-- piloting while that task is still in an active status.
--
-- Regression, reproduced on this project: five tasks froze at
-- `status=running, phase=implement` with no child process, no worktree damage
-- and no journal event after the last line
--   "task <id>: stale review verdict discarded, nothing is shipped".
--
-- `deps.review.loop` returned `{ ok = true, discarded = true, stale = true }`
-- while the task had already been moved back to `running` by the review round's
-- own fix turn (or another pilot). `run_task` logged that line and returned
-- `{ ok = true, skipped = true, stale = true }`. Nothing re-dispatched the task
-- afterwards: `pipeline.tick` only selects `ready`, retryable `failed` and
-- `slot_wait` tasks, `mark_stalled` is only called with `stall = false` from
-- `after_questions`, and a retry refuses a `running` status. The task was
-- abandoned in an active status, its dependents waited on it forever, and the
-- log line said the opposite of what was happening.
--
-- The contract pinned here:
--   * every `return` of `run_task` passes through one finaliser that re-reads
--     the projection;
--   * a residual active status (`running`, `verifying`, `reviewing`, `merging`)
--     is released: the dispatch ticket (`slot_wait = true`, `phase =
--     "implement"`) is persisted, a note and one `runtime.log` line name the
--     cause, and the drain is armed;
--   * a legitimate hand-back (`pr_open`, `merged`, `deployed`, `failed`, ...)
--     does nothing at all;
--   * this is not a failure: no `failed` transition, no `failure` field, and
--     the result keeps `ok = true`;
--   * no artefact is destroyed: no reset, no worktree or branch removal;
--   * one release, and only one: a parked task is not parked twice.
--
-- The cases live in top-level functions (Lua 5.1 caps a function at 200
-- locals) and share the fixtures through `env`.

-- Age in whole minutes of a UTC journal stamp, computed the same way the
-- runtime does (the fields are UTC, `os.time(table)` reads them as local, so
-- the host's offset has to come back off). The fallback case derives its
-- expected age from this instead of pinning a literal, so the assertion holds
-- on a non-UTC host too.
local function utc_age_minutes(stamp)
  local year, month, day, hour, minute, second =
    tostring(stamp or ""):match("^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)")
  if not year then
    return nil
  end
  local as_local = os.time({
    year = tonumber(year), month = tonumber(month), day = tonumber(day),
    hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
    isdst = false,
  })
  local utc = os.date("!*t", as_local)
  local round_trip = os.time({
    year = utc.year, month = utc.month, day = utc.day,
    hour = utc.hour, min = utc.min, sec = utc.sec, isdst = false,
  })
  local age = math.floor(os.difftime(os.time(), as_local + os.difftime(as_local, round_trip)) / 60)
  if age < 0 then
    age = 0
  end
  return age
end

local function case_stale_verdict_running(env)
  local runtime = env.runtime
  local paths = env.paths("stale-running")
  local tasks = {
    T1 = {
      id = "T1", status = "running", phase = "implement", title = "t",
      checks = { "true" }, updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 95 * 60),
    },
  }

  -- The journal, in memory. `transition` moves the status like the real one
  -- (that is how a projection ends up `reviewing` mid-turn) and records every
  -- move; `append` records notes and applies field events.
  local journal = { transitions = {}, notes = {}, fields = {} }
  local api = {}
  api.load = function()
    return { tasks = tasks }
  end
  api.transition = function(_, id, to, extra)
    local task = tasks[id]
    if not task then
      return nil, "unknown task: " .. tostring(id)
    end
    journal.transitions[#journal.transitions + 1] = { id = id, status = to, extra = extra }
    task.status = to
    local extra_fields = type(extra) == "table" and extra.fields or nil
    if type(extra_fields) == "table" then
      for key, value in pairs(extra_fields) do
        task[key] = value
      end
    end
    if type(extra) == "table" and extra.phase then
      task.phase = extra.phase
    end
    return task
  end
  local function apply_fields(id, fields)
    local task = tasks[id]
    if not task then
      return nil, "unknown task: " .. tostring(id)
    end
    for key, value in pairs(fields or {}) do
      task[key] = value
    end
    journal.fields[#journal.fields + 1] = { id = id, fields = fields }
    return task
  end
  api.set_fields = function(_, id, fields)
    return apply_fields(id, fields)
  end
  api.append = function(_, event)
    local events = event
    if type(events) ~= "table" or type(events[1]) ~= "table" then
      events = { event }
    end
    for _, one in ipairs(events) do
      if one.kind == "note" then
        journal.notes[#journal.notes + 1] = one.text
      elseif one.kind == "field" and one.task_id then
        apply_fields(one.task_id, one.fields)
      elseif one.kind == "status" and one.task_id and tasks[one.task_id] then
        tasks[one.task_id].status = one.status
      end
    end
    return { tasks = tasks }
  end

  local git_calls = {}
  local function spy_git(name)
    return function()
      git_calls[#git_calls + 1] = name
      return nil
    end
  end

  local ticks = {}
  local deps = {
    config = {
      load = function()
        return {
          project = { repo = "/tmp/repo", base_ref = "main", max_parallel = 1 },
          checks = { default = { "true" }, timeout_secs = 10 },
          merge = { method = "squash", auto_merge = false },
          review = { max_rounds = 3 },
          deploy = { auto_deploy = false },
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
      run = function()
        return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "s1" }
      end,
      read_sheet = function() return {} end,
    },
    verifier = { verify = function() return { ok = true } end, write_report = function() end },
    engine = { converge = function() return { ok = true } end },
    review = {
      loop = function()
        -- The observed trigger: by the time the verdict lands, the task has
        -- been moved back to `running` (the round's own fix turn, or another
        -- pilot). The review module discards the verdict as stale.
        tasks.T1.status = "running"
        return { ok = true, discarded = true, stale = true }
      end,
    },
    git = {
      pr_open = function() return { number = 1, url = "u", state = "open" } end,
      pr_attach = function() return true end,
      reset_hard = spy_git("reset_hard"),
      clean = spy_git("clean"),
      worktree_add = spy_git("worktree_add"),
      worktree_remove = spy_git("worktree_remove"),
      branch_delete = spy_git("branch_delete"),
    },
    merge = { run = function() return { ok = true } end },
    deploy = { run = function() return { ok = true } end },
    pipeline = {
      tick = function(opts)
        local snapshot = {
          dispatch = type(opts.dispatch) == "function",
          status = tasks.T1.status,
          slot_wait = tasks.T1.slot_wait,
          phase = tasks.T1.phase,
        }
        ticks[#ticks + 1] = snapshot
        -- Dispatch the task once, like the scheduler does, and never again:
        -- a second dispatch would recurse through the guard in this harness.
        if #ticks == 1 then
          opts.dispatch({ id = "T1" })
        end
        return { ok = true, started = {} }
      end,
    },
    paths = function() return paths end,
    -- The production shape: the drain is asynchronous, so the release must arm
    -- it rather than rely on the ending turn's own completion path.
    async = true,
    spawn = function(fn) fn() end,
    wait_turn_end = false,
    runner = {},
    qualify = {
      run = function()
        return { ok = true, tasks = { { title = "t", files = { "f" }, checks = { "true" } } } }
      end,
      next_id = function() return "T1" end,
      apply = function() return { ok = true, tasks = { { id = "T1", title = "t" } } } end,
    },
    questions = { round = function() return { questions = {} } end, answer = function() return {} end },
    analyze = { gate = function() return { ok = true } end },
    calibrate = {}, fence = {}, mode = {},
  }

  local rt = runtime.new(deps)
  if not rt then
    fail("runtime.new refused the stubbed deps")
    return
  end
  rt.submit({ intention = "x", fast = false }, { session = "S1" })
  rt.run_pending()

  -- The release: the task is parked for a full re-dispatch, never left as a
  -- `running` task with nobody piloting it.
  eq(tasks.T1.slot_wait, true, "the stale verdict leaves the task parked for re-dispatch")
  eq(tasks.T1.phase, "implement", "the re-dispatch restarts at implement")
  eq(#journal.notes >= 1, true, "the release writes a journal note")
  local note_text = journal.notes[1] or ""
  has(note_text, "pilot returned with task T1 still in running", "the note names the status")
  has(note_text, "stale review verdict", "the note names the cause")

  local log_text = maki.fs.read(maki.fs.joinpath(paths.root, "runtime.log")) or ""
  has(log_text, "pilot returned with task T1 still in running: re-dispatching",
    "runtime.log carries the release line")
  has(log_text, "stale review verdict", "the log line names the cause")

  -- Armed drain: the tick runs again after the release and sees the parked
  -- task, so the release does not depend on this turn's completion path.
  eq(#ticks >= 2, true, "the drain is armed after the release")
  local seen_parked = false
  for _, snapshot in ipairs(ticks) do
    if snapshot.slot_wait == true and snapshot.phase == "implement" then
      seen_parked = true
    end
  end
  eq(seen_parked, true, "a later tick sees the parked task")

  -- Not a failure, and nothing destroyed.
  for _, move in ipairs(journal.transitions) do
    eq(move.status ~= "failed", true, "the release never fails the task")
  end
  eq(tasks.T1.failure, nil, "no failure record is written")
  eq(tasks.T1.failure_reason, nil, "no failure reason is written")
  eq(#git_calls, 0, "the release touches no git artefact: " .. table.concat(git_calls, ","))
end

local function case_stale_verdict_reviewing(env)
  local runtime = env.runtime
  local paths = env.paths("stale-reviewing")
  local tasks = {
    T1 = {
      id = "T1", status = "running", phase = "implement", title = "t",
      checks = { "true" }, updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 40 * 60),
    },
  }

  local journal = { transitions = {}, notes = {}, fields = {} }
  local api = {}
  api.load = function()
    return { tasks = tasks }
  end
  api.transition = function(_, id, to, extra)
    local task = tasks[id]
    if not task then
      return nil, "unknown task: " .. tostring(id)
    end
    journal.transitions[#journal.transitions + 1] = { id = id, status = to, extra = extra }
    task.status = to
    local extra_fields = type(extra) == "table" and extra.fields or nil
    if type(extra_fields) == "table" then
      for key, value in pairs(extra_fields) do
        task[key] = value
      end
    end
    if type(extra) == "table" and extra.phase then
      task.phase = extra.phase
    end
    return task
  end
  local function apply_fields(id, fields)
    local task = tasks[id]
    if not task then
      return nil, "unknown task: " .. tostring(id)
    end
    for key, value in pairs(fields or {}) do
      task[key] = value
    end
    journal.fields[#journal.fields + 1] = { id = id, fields = fields }
    return task
  end
  api.set_fields = function(_, id, fields)
    return apply_fields(id, fields)
  end
  api.append = function(_, event)
    local events = event
    if type(events) ~= "table" or type(events[1]) ~= "table" then
      events = { event }
    end
    for _, one in ipairs(events) do
      if one.kind == "note" then
        journal.notes[#journal.notes + 1] = one.text
      elseif one.kind == "field" and one.task_id then
        apply_fields(one.task_id, one.fields)
      elseif one.kind == "status" and one.task_id and tasks[one.task_id] then
        tasks[one.task_id].status = one.status
      end
    end
    return { tasks = tasks }
  end

  local git_calls = {}
  local function spy_git(name)
    return function()
      git_calls[#git_calls + 1] = name
      return nil
    end
  end

  local ticks = {}
  local deps = {
    config = {
      load = function()
        return {
          project = { repo = "/tmp/repo", base_ref = "main", max_parallel = 1 },
          checks = { default = { "true" }, timeout_secs = 10 },
          merge = { method = "squash", auto_merge = false },
          review = { max_rounds = 3 },
          deploy = { auto_deploy = false },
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
      run = function()
        return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "s1" }
      end,
      read_sheet = function() return {} end,
    },
    verifier = { verify = function() return { ok = true } end, write_report = function() end },
    engine = { converge = function() return { ok = true } end },
    review = {
      -- No `review` round is stored and no fix turn is run: the verdict is
      -- discarded by the review module itself, exactly as `discard_if_stale`
      -- does. The task stays in `reviewing`, which the exit guard must release.
      loop = function()
        return { ok = true, discarded = true, stale = true }
      end,
    },
    git = {
      pr_open = function() return { number = 1, url = "u", state = "open" } end,
      pr_attach = function() return true end,
      reset_hard = spy_git("reset_hard"),
      clean = spy_git("clean"),
      worktree_add = spy_git("worktree_add"),
      worktree_remove = spy_git("worktree_remove"),
      branch_delete = spy_git("branch_delete"),
    },
    merge = { run = function() return { ok = true } end },
    deploy = { run = function() return { ok = true } end },
    pipeline = {
      tick = function(opts)
        ticks[#ticks + 1] = {
          dispatch = type(opts.dispatch) == "function",
          status = tasks.T1.status,
          slot_wait = tasks.T1.slot_wait,
          phase = tasks.T1.phase,
        }
        if #ticks == 1 then
          opts.dispatch({ id = "T1" })
        end
        return { ok = true, started = {} }
      end,
    },
    paths = function() return paths end,
    -- The production shape: the drain is asynchronous, so the release must arm
    -- it rather than rely on the ending turn's own completion path.
    async = true,
    spawn = function(fn) fn() end,
    wait_turn_end = false,
    runner = {},
    qualify = {
      run = function()
        return { ok = true, tasks = { { title = "t", files = { "f" }, checks = { "true" } } } }
      end,
      next_id = function() return "T1" end,
      apply = function() return { ok = true, tasks = { { id = "T1", title = "t" } } } end,
    },
    questions = { round = function() return { questions = {} } end, answer = function() return {} end },
    analyze = { gate = function() return { ok = true } end },
    calibrate = {}, fence = {}, mode = {},
  }

  local rt = runtime.new(deps)
  if not rt then
    fail("runtime.new refused the stubbed deps")
    return
  end
  rt.submit({ intention = "x", fast = false }, { session = "S1" })
  rt.run_pending()

  -- The verdict is still discarded: no review round is stored, and the task is
  -- never moved to `changes_requested` or `pr_open` by this turn.
  eq(tasks.T1.review, nil, "the stale verdict stores no review round")
  for _, move in ipairs(journal.transitions) do
    eq(move.status ~= "changes_requested", true, "the stale verdict requests no changes")
    eq(move.status ~= "pr_open", true, "the stale verdict opens no pull request")
    eq(move.status ~= "failed", true, "the release never fails the task")
  end

  -- ... and the exit guard applies anyway: the task was ours and it is still
  -- in an active status.
  eq(tasks.T1.slot_wait, true, "the exit guard parks a task left in reviewing")
  eq(tasks.T1.phase, "implement", "the re-dispatch restarts at implement")
  local released = 0
  for _, text in ipairs(journal.notes) do
    if tostring(text):find("pilot returned with task T1 still in reviewing", 1, true) then
      released = released + 1
    end
  end
  eq(released, 1, "exactly one release note is written")
  local log_text = maki.fs.read(maki.fs.joinpath(paths.root, "runtime.log")) or ""
  has(log_text, "pilot returned with task T1 still in reviewing: re-dispatching",
    "runtime.log carries the release line for a reviewing task")
  eq(#ticks >= 2, true, "the drain is armed after the release")
  eq(tasks.T1.failure, nil, "no failure record is written")
  eq(tasks.T1.failure_reason, nil, "no failure reason is written")
  eq(#git_calls, 0, "the release touches no git artefact: " .. table.concat(git_calls, ","))
end

local function case_hand_back_untouched(env)
  local runtime = env.runtime
  local paths = env.paths("hand-back")
  -- A turn that ends on a legitimate hand-back must not re-dispatch anything:
  -- no note, no ticket, no second drain.
  local tasks = {
    T1 = {
      id = "T1", status = "running", phase = "implement", title = "t",
      checks = { "true" }, updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 95 * 60),
    },
  }

  local journal = { transitions = {}, notes = {}, fields = {} }
  local api = {}
  api.load = function()
    return { tasks = tasks }
  end
  api.transition = function(_, id, to, extra)
    local task = tasks[id]
    if not task then
      return nil, "unknown task: " .. tostring(id)
    end
    journal.transitions[#journal.transitions + 1] = { id = id, status = to }
    task.status = to
    return task
  end
  api.set_fields = function(_, id, fields)
    for key, value in pairs(fields or {}) do
      tasks[id][key] = value
    end
    journal.fields[#journal.fields + 1] = { id = id, fields = fields }
    return tasks[id]
  end
  api.append = function(_, event)
    local events = event
    if type(events) ~= "table" or type(events[1]) ~= "table" then
      events = { event }
    end
    for _, one in ipairs(events) do
      if one.kind == "note" then
        journal.notes[#journal.notes + 1] = one.text
      end
    end
    return { tasks = tasks }
  end

  local ticks = {}
  local deps = {
    config = {
      load = function()
        return {
          project = { repo = "/tmp/repo", base_ref = "main", max_parallel = 1 },
          checks = { default = { "true" }, timeout_secs = 10 },
          merge = { method = "squash", auto_merge = false },
          review = { max_rounds = 3 },
          deploy = { auto_deploy = false },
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
      run = function()
        return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "s1" }
      end,
      read_sheet = function() return {} end,
    },
    verifier = { verify = function() return { ok = true } end, write_report = function() end },
    engine = { converge = function() return { ok = true } end },
    review = {
      -- An approved review: the turn ends on `pr_open`, a legitimate
      -- hand-back. The guard must do nothing.
      loop = function()
        return { ok = true, approved = true, round = 1, sha = "s1" }
      end,
    },
    git = {
      pr_open = function() return { number = 1, url = "u", state = "open" } end,
      pr_attach = function() return true end,
    },
    merge = { run = function() return { ok = true } end },
    deploy = { run = function() return { ok = true } end },
    pipeline = {
      tick = function(opts)
        ticks[#ticks + 1] = { slot_wait = tasks.T1.slot_wait, status = tasks.T1.status }
        if #ticks == 1 then
          opts.dispatch({ id = "T1" })
        end
        return { ok = true, started = {} }
      end,
    },
    paths = function() return paths end,
    -- The production shape: the drain is asynchronous, so the release must arm
    -- it rather than rely on the ending turn's own completion path.
    async = true,
    spawn = function(fn) fn() end,
    wait_turn_end = false,
    runner = {},
    qualify = {
      run = function()
        return { ok = true, tasks = { { title = "t", files = { "f" }, checks = { "true" } } } }
      end,
      next_id = function() return "T1" end,
      apply = function() return { ok = true, tasks = { { id = "T1", title = "t" } } } end,
    },
    questions = { round = function() return { questions = {} } end, answer = function() return {} end },
    analyze = { gate = function() return { ok = true } end },
    calibrate = {}, fence = {}, mode = {},
  }

  local rt = runtime.new(deps)
  if not rt then
    fail("runtime.new refused the stubbed deps")
    return
  end
  rt.submit({ intention = "x", fast = false }, { session = "S1" })
  rt.run_pending()

  eq(tasks.T1.status, "pr_open", "the approved review hands the task back at pr_open")
  eq(tasks.T1.slot_wait, nil, "a legitimate hand-back is not parked")
  for _, text in ipairs(journal.notes) do
    eq(tostring(text):find("pilot returned with task", 1, true), nil,
      "a legitimate hand-back writes no release note: " .. tostring(text))
  end
end

local function case_release_is_idempotent(env)
  local runtime = env.runtime
  local paths = env.paths("idempotent")
  -- Two turns end on the same parked task: the second one must write nothing.
  local tasks = {
    T1 = {
      id = "T1", status = "running", phase = "implement", title = "t",
      checks = { "true" }, slot_wait = true, slot_wait_since = "2026-01-01T00:00:00Z",
      updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 95 * 60),
    },
  }

  local notes = {}
  local fields = {}
  local api = {}
  api.load = function()
    return { tasks = tasks }
  end
  api.transition = function(_, id, to)
    tasks[id].status = to
    return tasks[id]
  end
  api.set_fields = function(_, id, values)
    for key, value in pairs(values or {}) do
      tasks[id][key] = value
    end
    fields[#fields + 1] = values
    return tasks[id]
  end
  api.append = function(_, event)
    local events = event
    if type(events) ~= "table" or type(events[1]) ~= "table" then
      events = { event }
    end
    for _, one in ipairs(events) do
      if one.kind == "note" then
        notes[#notes + 1] = one.text
      end
    end
    return { tasks = tasks }
  end

  local ticks = 0
  local deps = {
    config = {
      load = function()
        return {
          project = { repo = "/tmp/repo", base_ref = "main", max_parallel = 1 },
          checks = { default = { "true" }, timeout_secs = 10 },
          merge = { method = "squash", auto_merge = false },
          review = { max_rounds = 3 },
          deploy = { auto_deploy = false },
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
      run = function()
        return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "s1" }
      end,
      read_sheet = function() return {} end,
    },
    verifier = { verify = function() return { ok = true } end, write_report = function() end },
    engine = { converge = function() return { ok = true } end },
    review = { loop = function() return { ok = true, discarded = true, stale = true } end },
    git = {
      pr_open = function() return { number = 1, url = "u", state = "open" } end,
      pr_attach = function() return true end,
    },
    merge = { run = function() return { ok = true } end },
    deploy = { run = function() return { ok = true } end },
    pipeline = {
      tick = function(opts)
        ticks = ticks + 1
        if ticks == 1 then
          opts.dispatch({ id = "T1" })
        end
        return { ok = true, started = {} }
      end,
    },
    paths = function() return paths end,
    -- The production shape: the drain is asynchronous, so the release must arm
    -- it rather than rely on the ending turn's own completion path.
    async = true,
    spawn = function(fn) fn() end,
    wait_turn_end = false,
    runner = {},
    qualify = {
      run = function()
        return { ok = true, tasks = { { title = "t", files = { "f" }, checks = { "true" } } } }
      end,
      next_id = function() return "T1" end,
      apply = function() return { ok = true, tasks = { { id = "T1", title = "t" } } } end,
    },
    questions = { round = function() return { questions = {} } end, answer = function() return {} end },
    analyze = { gate = function() return { ok = true } end },
    calibrate = {}, fence = {}, mode = {},
  }

  local rt = runtime.new(deps)
  if not rt then
    fail("runtime.new refused the stubbed deps")
    return
  end
  rt.submit({ intention = "x", fast = false }, { session = "S1" })
  rt.run_pending()

  eq(#notes, 0, "an already parked task is not released a second time")
  eq(#fields, 0, "an already parked task gets no second ticket")
  eq(tasks.T1.slot_wait_since, "2026-01-01T00:00:00Z", "the existing ticket is untouched")
end

local function case_refused_ticket_stalls(env)
  local runtime = env.runtime
  local paths = env.paths("refused-ticket")
  -- The journal refuses the ticket (a read-only journal, a locked append). The
  -- task must not be left `running` anyway: the same ticket is persisted with a
  -- `stalled` status, which the existing resume machinery takes, and the line
  -- names the cause and the age.
  local tasks = {
    T1 = {
      id = "T1", status = "running", phase = "implement", title = "t",
      checks = { "true" },
      updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 95 * 60),
    },
  }

  local transitions = {}
  local api = {}
  api.load = function()
    return { tasks = tasks }
  end
  api.transition = function(_, id, to, extra)
    transitions[#transitions + 1] = to
    tasks[id].status = to
    local extra_fields = type(extra) == "table" and extra.fields or nil
    for key, value in pairs(extra_fields or {}) do
      tasks[id][key] = value
    end
    return tasks[id]
  end
  api.set_fields = function(_, id, values)
    for key, value in pairs(values or {}) do
      tasks[id][key] = value
    end
    return tasks[id]
  end
  api.append = function()
    return nil, "append failed: read-only file system"
  end

  local ticks = 0
  local deps = {
    config = {
      load = function()
        return {
          project = { repo = "/tmp/repo", base_ref = "main", max_parallel = 1 },
          checks = { default = { "true" }, timeout_secs = 10 },
          merge = { method = "squash", auto_merge = false },
          review = { max_rounds = 3 },
          deploy = { auto_deploy = false },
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
      run = function()
        return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "s1" }
      end,
      read_sheet = function() return {} end,
    },
    verifier = { verify = function() return { ok = true } end, write_report = function() end },
    engine = { converge = function() return { ok = true } end },
    review = {
      loop = function()
        tasks.T1.status = "running"
        return { ok = true, discarded = true, stale = true }
      end,
    },
    git = {
      pr_open = function() return { number = 1, url = "u", state = "open" } end,
      pr_attach = function() return true end,
    },
    merge = { run = function() return { ok = true } end },
    deploy = { run = function() return { ok = true } end },
    pipeline = {
      tick = function(opts)
        ticks = ticks + 1
        if ticks == 1 then
          opts.dispatch({ id = "T1" })
        end
        return { ok = true, started = {} }
      end,
    },
    paths = function() return paths end,
    async = true,
    spawn = function(fn) fn() end,
    wait_turn_end = false,
    runner = {},
    qualify = {
      run = function()
        return { ok = true, tasks = { { title = "t", files = { "f" }, checks = { "true" } } } }
      end,
      next_id = function() return "T1" end,
      apply = function() return { ok = true, tasks = { { id = "T1", title = "t" } } } end,
    },
    questions = { round = function() return { questions = {} } end, answer = function() return {} end },
    analyze = { gate = function() return { ok = true } end },
    calibrate = {}, fence = {}, mode = {},
  }

  local rt = runtime.new(deps)
  if not rt then
    fail("runtime.new refused the stubbed deps")
    return
  end
  rt.submit({ intention = "x", fast = false }, { session = "S1" })
  rt.run_pending()

  eq(tasks.T1.status, "stalled", "a refused ticket parks the task as stalled")
  eq(tasks.T1.slot_wait, true, "the stalled task keeps the ticket, so the tick picks it up")
  eq(tasks.T1.phase, "implement", "the fallback restarts at implement")
  local saw_stalled = false
  for _, status in ipairs(transitions) do
    if status == "stalled" then
      saw_stalled = true
    end
    eq(status ~= "failed", true, "the fallback never fails the task")
  end
  eq(saw_stalled, true, "the fallback moves the task through the legal running -> stalled edge")
  local log_text = maki.fs.read(maki.fs.joinpath(paths.root, "runtime.log")) or ""
  has(log_text, "pilot returned with task T1 still in running: releasing",
    "runtime.log names the fallback action")
  has(log_text, "stale review verdict", "the fallback line names the cause")
  -- Derived from `updated_at`, never pinned: the literal only held on a UTC
  -- host (the parsed stamp used to be off by the host's UTC offset).
  local expected_age = utc_age_minutes(tasks.T1.updated_at)
  local logged_age = tonumber((log_text:match("age (%d+) minutes")))
  eq(logged_age ~= nil, true, "the fallback line names the age of the frozen task in minutes")
  eq(expected_age ~= nil and logged_age ~= nil
      and math.abs(logged_age - expected_age) <= 1, true,
    "the logged age is the age from updated_at (expected " .. tostring(expected_age)
      .. ", got " .. tostring(logged_age) .. ")")
  eq(tasks.T1.failure, nil, "no failure record is written")
  eq(tasks.T1.failure_reason, nil, "no failure reason is written")
end

return function()
  local runtime = load_module("runtime")

  local function paths_for(tag)
    local root = mktmpdir("metronome-runtime-stale-" .. tag)
    local config = maki.fs.joinpath(root, "config.toml")
    -- `submit` refuses an unbound project: the config file must exist, even
    -- though `deps.config.load` is stubbed.
    maki.fs.write(config, "[project]\nrepo = \"/tmp/repo\"\n")
    return {
      repo = "/tmp/repo",
      root = root,
      tasks = maki.fs.joinpath(root, "tasks"),
      worktrees = maki.fs.joinpath(root, "worktrees"),
      runs = maki.fs.joinpath(root, "runs"),
      prompts = maki.fs.joinpath(root, "prompts"),
      config = config,
    }
  end

  local env = { runtime = runtime, paths = paths_for }
  case_stale_verdict_running(env)
  case_stale_verdict_reviewing(env)
  case_hand_back_untouched(env)
  case_release_is_idempotent(env)
  case_refused_ticket_stalls(env)
end
