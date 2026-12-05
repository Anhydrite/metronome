-- Tests for the drain watchdog in runtime.lua.
--
-- Regression: a drain pass is a coroutine spawned by the host. If the host
-- kills it (turn end, agent reload, a kill) while it holds the exclusion flag,
-- `run_pending` returns at that flag forever: no tick, no stall detection, no
-- retry, no log line. The queue freezes silently until a human `/reload`s.
--
-- The contract these cases pin:
--   * the flag carries the epoch-ms start of the pass, so its age is computable
--     through an injected clock and no test sleeps;
--   * one one-shot deferred timer recovers an abandoned pass: it logs
--     `stale drain reclaimed after Ns`, clears the flag, marks pilotless
--     `running` tasks stalled through `pipeline.mark_stalled` and re-launches
--     exactly one drain pass;
--   * a watchdog that fires with work waiting but no stale flag logs
--     `work pending, no drain pass for Ns`, so a freeze is never silent;
--   * nothing is armed for an empty queue, and a fresh pass in flight does not
--     get a second timer;
--   * `runtime.resume` resets a stuck flag and arms one pass;
--   * the watchdog never dispatches: it only calls the drain.
--
-- `spawn` queues its job instead of running it, so a pass that is never pumped
-- is exactly an abandoned pass. `defer` is a timer the test fires by hand and
-- `now` is the injected clock.

return function()
  local runtime = load_module("runtime")
  local pipeline = load_module("pipeline")
  local state = load_module("state")
  local recover_mod = load_module("recover")

  local base = maki.env.state_dir()
  local root = maki.fs.joinpath(base, "metronome-tests", "runtime-scheduler")
  local config = maki.fs.joinpath(root, "config.toml")

  local paths = {
    repo = "/tmp/repo",
    root = root,
    tasks = maki.fs.joinpath(root, "tasks"),
    worktrees = maki.fs.joinpath(root, "worktrees"),
    runs = maki.fs.joinpath(root, "runs"),
    prompts = maki.fs.joinpath(root, "prompts"),
    config = config,
  }

  local GUARD_MS = 5 * 60 * 1000

  local function reset()
    local entries = maki.fs.dir(root)
    if entries then
      for _, entry in ipairs(entries) do
        maki.fs.rm(maki.fs.joinpath(root, entry[1]), { recursive = true })
      end
    end
    maki.fs.mkdir(root, { parents = true })
    maki.fs.write(config, "[project]\nrepo = \"/tmp/repo\"\nmax_parallel = 1\n")
  end

  local function journal_text()
    return maki.fs.read(maki.fs.joinpath(root, "state.jsonl")) or ""
  end

  local function runtime_log()
    return maki.fs.read(maki.fs.joinpath(root, "runtime.log")) or ""
  end

  local function log_has(needle)
    return runtime_log():find(needle, 1, true) ~= nil
  end

  local function journal_events()
    local events = {}
    for line in journal_text():gmatch("[^\n]+") do
      local event = state.parse_line(line)
      if event then
        events[#events + 1] = event
      end
    end
    return events
  end

  local function journal_reached_status(task_id, status)
    for _, event in ipairs(journal_events()) do
      if event.kind == "status" and event.task_id == task_id
        and event.status == status then
        return true
      end
    end
    return false
  end

  -- Does the journal carry a field event setting `field` to `value` for the
  -- task? Read from the whole history, not the final projection: a recovered
  -- task is parked `slot_wait = true` and the very next drain may clear it.
  local function journal_has_field(task_id, field, value)
    for _, event in ipairs(journal_events()) do
      if event.kind == "field" and event.task_id == task_id
        and type(event.fields) == "table" and event.fields[field] == value then
        return true
      end
    end
    return false
  end

  local function journal_field_count(task_id, field, value)
    local count = 0
    for _, event in ipairs(journal_events()) do
      if event.kind == "field" and event.task_id == task_id
        and type(event.fields) == "table" and event.fields[field] == value then
        count = count + 1
      end
    end
    return count
  end

  local function journal_has_note(task_id, needle)
    for _, event in ipairs(journal_events()) do
      if event.kind == "note" and event.task_id == task_id
        and type(event.text) == "string"
        and event.text:find(needle, 1, true) then
        return true
      end
    end
    return false
  end

  local function new_env()
    return {
      calls = {},
      queue = {},
      defer = {},
      peak = 0,
      now = os.time() * 1000,
      gate_calls = 0,
      tick_calls = 0,
      mark_stalled_calls = 0,
      drain_calls = 0,
    }
  end

  -- A runtime wired like the scheduler's, with a spawn queue and a timer queue
  -- the test pumps by hand, an injected clock and spies on the drain steps.
  local function build(env)
    local pmod = setmetatable({}, { __index = pipeline })
    pmod.tick = function(opts)
      env.tick_calls = env.tick_calls + 1
      if type(env.on_tick) == "function" then
        env.on_tick()
      end
      if env.raise_tick then
        error("injected tick failure")
      end
      return pipeline.tick(opts)
    end
    pmod.mark_stalled = function(module, state_root, opts)
      env.mark_stalled_calls = env.mark_stalled_calls + 1
      if env.mark_stalled_error then
        return { { id = env.mark_stalled_error, error = "injected transition failure" } }
      end
      return pipeline.mark_stalled(module, state_root, opts)
    end

    local rt = runtime.new({
      config = {
        load = function()
          local cfg = {
            project = { repo = "/tmp/repo", base_ref = "main", max_parallel = 1 },
            checks = { default = { "true" }, timeout_secs = 10 },
            merge = { method = "squash", auto_merge = false },
            review = { max_rounds = 3 },
            deploy = { auto_deploy = false },
            quality = { variants = 1, stall_minutes = 20, drain_guard_minutes = 5 },
          }
          return cfg
        end,
      },
      roles = {
        session_opts = function()
          return { system = "", model_spec = "test/model", thinking = "low", tools = {} }
        end,
      },
      recover = recover_mod,
      state = state,
      implement = {
        run = function(opts)
          local id = opts.task and opts.task.id or "?"
          env.calls[#env.calls + 1] = id
          local snapshot = state.load(root)
          local busy = 0
          for _, other in pairs(snapshot.tasks or {}) do
            if not other.slot_wait and (other.status == "running" or other.status == "verifying"
              or other.status == "reviewing" or other.status == "merging") then
              busy = busy + 1
            end
          end
          if busy > env.peak then
            env.peak = busy
          end
          return {
            ok = true,
            ctx = { worktree = "/tmp/wt-" .. id, branch = "metronome/" .. id },
            sha = "0123456",
          }
        end,
        read_sheet = function()
          return {}
        end,
      },
      checks = {
        verify = function() return { ok = true } end,
        write_report = function() end,
      },
      converge = { run = function() return { ok = true } end },
      review = {
        review = function() return { ok = true, approved = true, sha = "0123456" } end,
      },
      git = {
        pr_open = function()
          return { number = 1, url = "https://example.test/pr/1", state = "open" }
        end,
      },
      merge = { run = function() return { ok = true } end },
      deploy = { run = function() return { ok = true } end },
      pipeline = pmod,
      paths = function() return paths end,
      spawn = function(fn)
        env.queue[#env.queue + 1] = fn
        return { cancel = function() end }
      end,
      defer = function(fn, ms)
        local entry = { fn = fn, ms = ms, cancelled = false }
        entry.handle = { cancel = function() entry.cancelled = true end }
        env.defer[#env.defer + 1] = entry
        return entry.handle
      end,
      defer_watchdog = function(fn, ms)
        local entry = { fn = fn, ms = ms, cancelled = false }
        entry.handle = { cancel = function() entry.cancelled = true end }
        env.defer[#env.defer + 1] = entry
        return entry.handle
      end,
      now = function()
        return env.now
      end,
      async = true,
      wait_turn_end = false,
      runner = { run = function() return { ok = true } end },
      qualify = {},
      questions = { round = function() return { questions = {} } end },
      analyze = {
        gate = function()
          env.gate_calls = env.gate_calls + 1
          return { ok = true }
        end,
      },
      calibrate = {}, fence = {}, mode = {},
    })
    -- Count every drain entry the watchdog (or any caller) triggers, so "the
    -- watchdog only calls the drain" is observable.
    local run_pending = rt.run_pending
    rt.run_pending = function(...)
      env.drain_calls = env.drain_calls + 1
      return run_pending(...)
    end
    return rt
  end

  local function pump_one(env)
    local fn = table.remove(env.queue, 1)
    if not fn then
      return false
    end
    fn()
    return true
  end

  local function pump_all(env)
    local guard = 0
    while pump_one(env) do
      guard = guard + 1
      if guard > 200 then
        fail("the scheduler queue never emptied")
        return
      end
    end
  end

  local function active_timers(env)
    local active = 0
    for _, entry in ipairs(env.defer) do
      if not entry.cancelled then
        active = active + 1
      end
    end
    return active
  end

  -- The most recently armed, still-live timer: the watchdog the test fires.
  local function fire_last_timer(env)
    for index = #env.defer, 1, -1 do
      local entry = env.defer[index]
      if not entry.cancelled then
        entry.cancelled = true
        entry.fn()
        return true
      end
    end
    return false
  end

  local function create_running(id, title)
    local task, err = state.create(root, {
      id = id,
      title = title,
      status = "running",
      phase = "implement",
      files = { "src/" .. id:sub(-4) .. ".lua" },
      checks = { "true" },
      branch = "metronome/" .. id,
      worktree = "/tmp/wt-" .. id,
    })
    eq(task ~= nil, true, "a running task is seeded: " .. tostring(err))
    return task
  end

  local function create_failed(id, title)
    local task, err = state.create(root, {
      id = id,
      title = title,
      status = "failed",
      phase = "review",
      files = { "src/" .. id:sub(-4) .. ".lua" },
      checks = { "true" },
      branch = "metronome/" .. id,
      worktree = "/tmp/wt-" .. id,
      run_dir = "/tmp/runs/" .. id,
      checkpoints = { "abcdef1" },
      failure_reason = "checks exited 1",
      failure = {
        cause = "network",
        message = "boom",
        remedy = "retry once the network is back",
        transient = true,
        attempts = 2,
      },
    })
    eq(task ~= nil, true, "a failed task is seeded: " .. tostring(err))
    return task
  end

  -- An abandoned pass is reclaimed by the watchdog ---------------------------
  --
  -- `rt.resume` claims a pass and spawns it; the test never pumps that spawn,
  -- which is exactly a host that killed the coroutine after it took the flag.
  -- The flag keeps its start timestamp, so moving the injected clock past the
  -- guard and firing the armed timer reclaims it, logs the line, marks the
  -- pilotless `running` task stalled and re-launches the drain.
  reset()
  local env = new_env()
  local rt = build(env)
  local A = "T-20261128-0001"
  create_running(A, "drain abandonne")

  -- The task was created in real time; put the injected clock past
  -- `stall_minutes` so it is a genuine pilotless stale task.
  env.now = os.time() * 1000 + 30 * 60 * 1000
  local first = rt.resume()
  eq(first and first.ok, true, "the resume claims and arms a drain pass")
  eq(#env.queue, 1, "the pass is spawned but not run: it is abandoned")
  eq(active_timers(env), 1, "the claimed pass arms exactly one watchdog")
  eq(env.gate_calls, 0, "the abandoned pass never reached the drain loop")

  -- Past the guard with no pass having finished.
  env.now = env.now + GUARD_MS + 60000
  eq(fire_last_timer(env), true, "the watchdog fires")
  eq(log_has("stale drain reclaimed after"), true,
    "the reclaim is named in runtime.log as `stale drain reclaimed after Ns`")
  eq(env.mark_stalled_calls >= 1, true,
    "the reclaim runs stall detection through pipeline.mark_stalled")
  eq(env.tick_calls >= 1, true, "the reclaimed pass re-ran the drain loop")
  eq(env.gate_calls >= 1, true, "after_questions ran again after the reclaim")
  eq(journal_reached_status(A, "stalled"), true,
    "the pilotless running task was marked stalled")

  -- The stale spawn is still queued. Pumping it must not start a second pass:
  -- its claim token is no longer the current one, so it never reaches a tick.
  local ticks_before = env.tick_calls
  pump_one(env)
  eq(env.tick_calls, ticks_before,
    "the abandoned spawn stands down instead of running beside the reclaimed pass")
  pump_all(env)
  eq(#env.calls, 1, "the reclaimed pass dispatches the task exactly once")
  eq(env.calls[1], A, "the implementer turn belongs to the stalled task")
  eq(env.peak <= 1, true, "the reclaim never exceeds max_parallel")

  -- A raising pass clears the flag and logs the failure ----------------------
  reset()
  local env2 = new_env()
  env2.raise_tick = true
  local rt2 = build(env2)
  local B = "T-20261128-0002"
  create_failed(B, "passe qui leve")

  local resumed = rt2.resume()
  eq(resumed and resumed.ok, true, "the resume arms a pass")
  pump_all(env2)
  has(runtime_log(), "background scheduler error: ",
    "a raising pass is logged as `background scheduler error: ...`")

  -- The flag was released on the pcall-failure path: a new job can spawn a
  -- fresh pass instead of waiting at a stuck flag forever.
  env2.raise_tick = false
  local queued_before = #env2.queue
  local retried = rt2.retry({ id = B }, { session = "S1" })
  eq(retried and retried.ok, true, "the retry is accepted after a raising pass")
  eq(#env2.queue, queued_before + 1,
    "a pass is spawned again: the failed pass did not keep the flag")
  pump_all(env2)
  eq(#env2.calls, 1, "the retried task runs through the fresh drain")

  -- No timer on an empty queue -----------------------------------------------
  reset()
  local env3 = new_env()
  local rt3 = build(env3)
  local empty_resume = rt3.resume()
  eq(empty_resume and empty_resume.ok, true, "a resume with no task succeeds")
  eq(active_timers(env3), 1, "the pass still arms its abandonment guard while claimed")
  pump_all(env3)
  eq(active_timers(env3), 0,
    "once the empty queue drained, the watchdog is disarmed: no hot loop")

  -- No second timer for a fresh pass in flight -------------------------------
  reset()
  local env4 = new_env()
  local rt4 = build(env4)
  local C = "T-20261128-0003"
  create_failed(C, "travail pendant une passe fraiche")
  rt4.resume()
  eq(#env4.queue, 1, "the first job spawns one pass")
  eq(active_timers(env4), 1, "that pass owns exactly one watchdog")
  local queued4 = #env4.queue
  rt4.retry({ id = C }, { session = "S1" })
  eq(#env4.queue, queued4,
    "work queued during a fresh pass spawns no second pass")
  eq(active_timers(env4), 1,
    "work queued during a fresh pass arms no second timer")

  -- Resume repairs a stuck flag and visits pilotless running tasks ------------
  reset()
  local env5 = new_env()
  local rt5 = build(env5)
  local D = "T-20261128-0004"
  create_running(D, "drapeau bloque")
  env5.now = os.time() * 1000

  -- The first resume claims a pass the test never pumps: the flag is stuck.
  rt5.resume()
  local queued5 = #env5.queue
  eq(queued5, 1, "the first resume spawns a pass")
  eq(active_timers(env5), 1, "the stuck pass has a watchdog armed")

  -- A second resume must reset the drain state and arm one more pass, with no
  -- human `/reload`.
  env5.now = env5.now + 10 * 60 * 1000
  local repair = rt5.resume()
  eq(repair and repair.ok, true, "the repair resume succeeds")
  eq(#env5.queue, queued5 + 1,
    "the repair resume arms one more pass despite the stuck flag")
  pump_all(env5)
  eq(#env5.calls >= 1, true, "the armed pass visits the pilotless running task")
  local visited = false
  for _, id in ipairs(env5.calls) do
    if id == D then
      visited = true
    end
  end
  eq(visited, true, "the pilotless running task is dispatched after the repair")

  -- The watchdog only calls the drain ----------------------------------------
  reset()
  local env6 = new_env()
  local rt6 = build(env6)
  env6.now = os.time() * 1000

  -- Dirty work but no task: the only thing a reclaim may do is re-run the
  -- drain. It never starts a task itself, never bypassing `max_parallel`.
  rt6.resume()          -- claims a pass; never pumped => abandoned
  eq(#env6.queue, 1, "an abandoned empty pass is queued")
  env6.now = env6.now + GUARD_MS + 60000
  local drains_before6 = env6.drain_calls
  fire_last_timer(env6)
  eq(env6.drain_calls, drains_before6 + 1,
    "the watchdog triggers exactly one drain")
  eq(env6.tick_calls >= 1, true,
    "dispatch decisions stay inside the drain's tick")
  eq(#env6.calls, 0, "the watchdog dispatched no task on its own")

  -- Work pending with no stale flag is never silent --------------------------
  --
  -- A pass whose tick raises after a retry re-dirtied the scheduler: the flag
  -- is released (pcall failure path) but work remains, so the next watchdog
  -- fire logs `work pending, no drain pass for Ns` and re-launches the drain.
  reset()
  local env7 = new_env()
  local rt7 = build(env7)
  local E = "T-20261128-0005"
  create_failed(E, "travail reste apres l'echec")
  env7.now = os.time() * 1000
  env7.raise_tick = true
  env7.on_tick = function()
    env7.on_tick = nil
    -- Re-dirty the scheduler while the pass is running: a retry parks its task
    -- and calls schedule_job, which sets `scheduler_dirty` without spawning a
    -- second pass because one is already claimed.
    rt7.retry({ id = E }, { session = "S1" })
  end
  rt7.resume()
  pump_all(env7)
  has(runtime_log(), "background scheduler error: ",
    "the raising pass is logged before the work-pending heartbeat")
  eq(#env7.queue, 0, "the failed pass consumed its spawn")

  env7.raise_tick = false
  env7.now = env7.now + GUARD_MS + 60000
  eq(fire_last_timer(env7), true, "the watchdog fires with work still pending")
  has(runtime_log(), "work pending, no drain pass for ",
    "the freeze is named in runtime.log as `work pending, no drain pass for Ns`")
  pump_all(env7)
  eq(#env7.calls, 1, "the re-launched drain dispatches the pending retry")

  -- Claim before spawn, and the watchdog recovers an abandoned claim ----------
  --
  -- Non-regression for the couple "schedule_job claims before it spawns" +
  -- "a claimed pass that is never executed is recovered by the watchdog". The
  -- order is the whole contract: the claim (flag + start timestamp) must exist
  -- BEFORE the spawn, otherwise an abandoned spawn leaves no trace and the
  -- watchdog has nothing to recover. Nobody may "fix" this by spawning first.
  --
  -- `drain_state()` names the two distinct notions: `claimed` (a pass owns the
  -- flag, `since` is its start) and `pending` (work still to drain). Right
  -- after a claim `has_pending()` answers the narrower question "work waiting,
  -- no pass claimed" and is therefore `false`, even though work is pending.
  reset()
  local env8 = new_env()
  local rt8 = build(env8)
  local F = "T-20261128-0006"
  create_failed(F, "reclamation avant spawn")
  env8.now = os.time() * 1000

  -- An async retry goes through schedule_job: claim, watchdog, one spawn, and
  -- no tick yet — the claim strictly precedes the spawn.
  local retried8 = rt8.retry({ id = F }, { session = "S1" })
  eq(retried8 and retried8.ok, true, "the async retry is accepted")
  eq(#env8.queue, 1, "the claim queues exactly one drain spawn")
  eq(env8.tick_calls, 0, "no tick ran yet: the claim precedes the spawn")
  eq(env8.gate_calls, 0, "the drain loop has not been entered yet")

  local claimed8 = rt8.drain_state()
  eq(claimed8.claimed, true, "drain_state().claimed is true once the pass is claimed")
  eq(claimed8.since ~= nil, true,
    "drain_state().since carries the epoch-ms start of the claimed pass")
  eq(claimed8.pending, true, "the parked task is genuine pending work")
  eq(rt8.has_pending(), false,
    "has_pending() is false while a pass is claimed, even with work waiting")
  eq(active_timers(env8), 1, "the claimed pass owns exactly one abandonment guard")

  -- Do not pump that spawn: the host killed it before `run_pending` started.
  -- Past the guard, the armed watchdog must reclaim the claim, name it, and
  -- relaunch the drain in place — never a second concurrent spawn.
  local spawns_before = #env8.queue
  env8.now = env8.now + GUARD_MS + 60000
  eq(fire_last_timer(env8), true, "the claim left a watchdog that fires")
  eq(log_has("stale drain reclaimed after"), true,
    "the abandoned claim is recovered, not silently lost: `stale drain reclaimed after`")
  eq(#env8.queue, spawns_before + 1,
    "the reclaim queues no second drain: only the dispatched task's spawn is added")
  eq(env8.drain_calls, 1,
    "the reclaim re-runs the drain in place, exactly once")

  -- The abandoned spawn is still queued: pumping it must stand down, not run a
  -- second pass beside the reclaimed one.
  local ticks_before8 = env8.tick_calls
  pump_one(env8)
  eq(env8.tick_calls, ticks_before8,
    "the abandoned spawn stands down instead of running beside the reclaim")
  pump_all(env8)
  eq(#env8.calls, 1, "the reclaimed pass dispatches the parked task exactly once")
  eq(env8.calls[1], F, "the implementer turn belongs to the parked task")

  -- Once the work is done the same state reports an empty, unclaimed drain:
  -- `pending` and `claimed` both fall back to `false`.
  local settled8 = rt8.drain_state()
  eq(settled8.claimed, false, "the drain released its claim once the work was done")
  eq(settled8.pending, false, "nothing is left pending once the queue settled")

  -- A free flag with pilotless running tasks is repaired, not only logged -----
  --
  -- Regression (P3): the flag is free and `scheduler_last_pass_at` is old, but
  -- two `running` tasks lost their pilot. `pipeline.tick` never selects a
  -- `running` task, so the old `work pending` branch logged and re-ran a pass
  -- that dispatched nothing: the orphans stayed `running` for ever. The fire
  -- must apply the same bounded recovery as the stale-flag branch, then
  -- re-launch exactly one pass.
  reset()
  local envA = new_env()
  local rtA = build(envA)
  local aSweep = "T-20261128-0100"
  local aA = "T-20261128-0101"
  local aB = "T-20261128-0102"
  create_running(aA, "orpheline A")
  create_running(aB, "orpheline B")
  create_failed(aSweep, "declencheur de passe")

  envA.now = os.time() * 1000 + 30 * 60 * 1000
  local retriedA = rtA.retry({ id = aSweep }, { session = "S1" })
  eq(retriedA and retriedA.ok, true, "the sweep retry claims a pass")
  pump_all(envA)
  -- The pass ran, but the two `running` orphans hold both slots (cap 1), so
  -- nothing was dispatched: exactly the frozen state the regression describes.
  eq(#envA.calls, 0,
    "the fresh pass dispatched nothing: tick ignores running and the slots are full")
  eq(active_timers(envA) >= 1, true, "work still pending arms one watchdog")

  envA.now = envA.now + GUARD_MS + 60000
  local drainsA = envA.drain_calls
  eq(fire_last_timer(envA), true, "the watchdog fires with work pending and a free flag")
  eq(#envA.calls, 0, "the watchdog dispatched nothing itself before any pumping")
  eq(envA.mark_stalled_calls >= 1, true,
    "the work-pending branch now runs stall detection through pipeline.mark_stalled")
  eq(journal_reached_status(aA, "stalled"), true, "orphan A is marked stalled")
  eq(journal_reached_status(aB, "stalled"), true, "orphan B is marked stalled")
  eq(journal_has_field(aA, "slot_wait", true), true, "orphan A is requeued as a slot wait")
  eq(journal_has_field(aB, "slot_wait", true), true, "orphan B is requeued as a slot wait")
  eq(envA.drain_calls, drainsA + 1, "exactly one drain pass is re-launched")
  eq(log_has("work pending, no drain pass for "), true,
    "the existing work-pending line is still written")
  eq(log_has("task " .. aA .. ": stalled by a reclaimed drain"), true,
    "the recovery of A is named in runtime.log")
  eq(log_has("task " .. aB .. ": stalled by a reclaimed drain"), true,
    "the recovery of B is named in runtime.log")
  pump_all(envA)
  eq(#envA.calls >= 1, true, "the re-launched drain picks up at least one orphan")

  -- A fresh active task stays under periodic observation ---------------------
  -- The first drain must not disarm the only timer before stall_minutes is met.
  reset()
  local envD = new_env()
  local rtD = build(envD)
  local dTask = "T-20261205-0141"
  local dSweep = "T-20261205-0140"
  create_running(dTask, "tache fraiche sans pilote")
  create_failed(dSweep, "declencheur de passe")
  rtD.retry({ id = dSweep }, { session = "S1" })
  pump_all(envD)
  eq(active_timers(envD), 1, "a fresh active task keeps one watchdog armed")
  local marksD = envD.mark_stalled_calls
  envD.now = envD.now + GUARD_MS + 1000
  eq(fire_last_timer(envD), true, "the first periodic observation fires")
  eq(envD.mark_stalled_calls, marksD, "a fresh task is not recovered")
  eq(journal_reached_status(dTask, "stalled"), false, "a fresh task stays running")
  eq(active_timers(envD), 1, "the fresh observation arms the next one")
  envD.now = envD.now + 20 * 60 * 1000
  eq(fire_last_timer(envD), true, "a later observation sees the task is stale")
  eq(envD.mark_stalled_calls > marksD, true, "the stale task is examined")
  eq(journal_reached_status(dTask, "stalled"), true, "the stale task is marked stalled")
  eq(journal_has_field(dTask, "slot_wait", true), true, "the stale task is requeued")

  -- A task with a live pilot is never recovered -------------------------------
  reset()
  local envB = new_env()
  local rtB = build(envB)
  local bPilot = "T-20261128-0111"
  local bOrphan = "T-20261128-0112"
  local pilot_task = state.create(root, {
    id = bPilot,
    title = "pilote vivant",
    status = "ready",
    phase = "implement",
    files = { "src/pilot.lua" },
    checks = { "true" },
    branch = "metronome/" .. bPilot,
    worktree = "/tmp/wt-" .. bPilot,
  })
  eq(pilot_task ~= nil, true, "the pilot task is seeded")

  envB.now = os.time() * 1000 + 30 * 60 * 1000
  rtB.resume()
  -- Run the pass but not the task spawn: `task_handles[bPilot]` stays live.
  pump_one(envB)
  local piloted = state.load(root).tasks[bPilot]
  eq(piloted.status, "running", "the dispatched pilot task is running")
  eq(#envB.calls, 0, "the task spawn is still queued: its handle is live")

  -- The pilotless orphan appears after the pass; it must be recovered while the
  -- piloted task is left alone.
  create_running(bOrphan, "orpheline sans handle")
  envB.now = envB.now + GUARD_MS + 60000
  eq(fire_last_timer(envB), true, "the watchdog fires")
  eq(journal_reached_status(bOrphan, "stalled"), true,
    "the pilotless orphan is recovered")
  eq(journal_reached_status(bPilot, "stalled"), false,
    "a task with a live handle is never marked stalled")
  eq(journal_has_field(bPilot, "slot_wait", true), false,
    "a piloted task is never requeued by the watchdog")
  eq(log_has("task " .. bPilot .. ": stalled by a reclaimed drain"), false,
    "no recovery line names the piloted task")

  -- The recovery budget is bounded, and a spent budget is logged and noted ----
  reset()
  local envC = new_env()
  local rtC = build(envC)
  local cHolder = "T-20261128-0121"
  local cTarget = "T-20261128-0122"
  -- A live pilot holds the only slot, so the re-launched drain cannot dispatch
  -- the parked target and it stays parked across fires.
  local holder = state.create(root, {
    id = cHolder,
    title = "porteur de slot",
    status = "ready",
    phase = "implement",
    files = { "src/holder.lua" },
    checks = { "true" },
    branch = "metronome/" .. cHolder,
    worktree = "/tmp/wt-" .. cHolder,
  })
  eq(holder ~= nil, true, "the slot holder is seeded")

  envC.now = os.time() * 1000 + 30 * 60 * 1000
  rtC.resume()
  pump_one(envC)
  eq(#envC.calls, 0, "the holder's spawn stays queued: its handle is live")

  -- The target is a pilotless active task whose status `mark_stalled` flags
  -- suspect instead of moving (verifying has no `stalled` edge), so it stays
  -- ACTIVE and reaches the recovery loop again on the next fire.
  local target = state.create(root, {
    id = cTarget,
    title = "cible verrouillee",
    status = "verifying",
    phase = "verify",
    files = { "src/target.lua" },
    checks = { "true" },
    branch = "metronome/" .. cTarget,
    worktree = "/tmp/wt-" .. cTarget,
  })
  eq(target ~= nil, true, "the budget target is seeded")

  local fired = 0
  for _ = 1, 4 do
    envC.now = envC.now + GUARD_MS + 60000
    if not fire_last_timer(envC) then
      break
    end
    fired = fired + 1
  end
  eq(fired, 4, "four watchdog fires reached the recovery loop")
  eq(journal_field_count(cTarget, "slot_wait", true), 3,
    "at most DRAIN_RECOVERY_MAX replaces are applied")
  eq(log_has("retry budget spent"), true,
    "the spent budget is logged, never silent")
  eq(journal_has_note(cTarget, "retry budget spent"), true,
    "a journal note names the task and the spent budget")
  for _, entry in ipairs(envC.defer) do
    eq(entry.ms > 0, true, "no zero-delay timer is armed: no hot loop")
  end

  -- A recovery that cannot run is logged and noted, never silent --------------
  reset()
  local envF = new_env()
  local rtF = build(envF)
  local fSweep = "T-20261128-0130"
  local fTask = "T-20261128-0131"
  create_running(fTask, "cible qui refuse")
  create_failed(fSweep, "declencheur de passe")
  envF.now = os.time() * 1000 + 30 * 60 * 1000
  rtF.retry({ id = fSweep }, { session = "S1" })
  pump_all(envF)
  eq(#envF.calls, 0, "the pass dispatched nothing: the orphan holds the slot")
  envF.mark_stalled_error = fTask
  envF.now = envF.now + GUARD_MS + 60000
  eq(fire_last_timer(envF), true, "the watchdog fires")
  eq(log_has("could not be marked stalled"), true,
    "a failed mark_stalled is logged with the task and the error")
  eq(journal_has_note(fTask, "could not be marked stalled"), true,
    "a failed mark_stalled also writes a journal note naming the task")

  return true
end
