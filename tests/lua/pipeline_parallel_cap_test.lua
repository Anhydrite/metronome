-- Tests for the scheduler's slot accounting at scale (T-20261128-0014).
--
-- The stress case these cases pin: sixteen heavy tasks, sixteen slots, and the
-- cap must hold at every step — during a plain drain, while parked (`slot_wait`)
-- retries and resumes compete for the same budget, and when two drains overlap
-- on one projection. A drain that loses a transition to another drain must
-- report a skip reason, never dispatch the same worktree a second time.
--
-- The `slot_wait` cases matter because a parked task keeps its original status:
-- a task interrupted in `reviewing` is still `reviewing` while it waits, so a
-- naive count would charge it a slot twice — once as active, once as a
-- candidate — and starve the very slot it is waiting for.
--
-- The concurrent cases are pinned two ways. First, a second drain that holds
-- the projection it read before the first one ran (a stale snapshot) must lose
-- its compare-and-set with a named reason. Second, a genuinely overlapping live
-- tick, started from inside the first tick's dispatch callback while the first
-- still owns the root, must start nothing and report `DRAIN_BUSY`: the
-- scheduler claims the state root for the whole apply path, so no two live
-- ticks on one root can both dispatch. That root claim is what closes the
-- `running -> running` legal-no-op window that the compare-and-set alone cannot
-- (the append path is the one place a status expectation could be enforced, and
-- it lives in `state.lua`, outside this task's files).

return function()
  local pipeline = load_module("pipeline")
  local state = load_module("state")

  local CAP = 16

  local ACTIVE = {
    running = true,
    verifying = true,
    reviewing = true,
    merging = true,
    deploying = true,
  }

  local function tmp_root(label)
    return test_dir(label)
  end

  -- A heavy task: a couple of files that name its blast radius, so it is
  -- eligible for the parallel path (a task with no declared files runs alone).
  local function task(id, status, extra)
    local t = {
      id = id,
      title = id,
      status = status,
      files = { "src/" .. id .. "/main.lua", "docs/" .. id .. ".md" },
    }
    for k, v in pairs(extra or {}) do
      t[k] = v
    end
    return t
  end

  local function create(root, t)
    local made, err = state.create(root, t)
    if not made then
      fail("cannot create " .. tostring(t.id) .. ": " .. tostring(err))
    end
    return made
  end

  -- The tasks that hold a slot: active and not parked. This is the number the
  -- acceptance of this task pins against `max_parallel` at every tick.
  local function actives(tasks)
    local list = {}
    for _, t in ipairs(pipeline.collect(tasks)) do
      if ACTIVE[t.status] and not t.slot_wait then
        list[#list + 1] = t
      end
    end
    return list
  end

  local function find_skip(skipped, id)
    for _, entry in ipairs(skipped or {}) do
      if entry.id == id then
        return entry
      end
    end
    return nil
  end

  -- One tick starts exactly max_parallel tasks, the seventeenth waits ---------
  --
  -- Sixteen eligible tasks and sixteen slots: one tick must start every one of
  -- them and park the seventeenth with a named reason. A tick that starts fewer
  -- wastes the machine; one that starts more breaks the cap the checks rely on.

  local bulk_root = tmp_root("pipeline-cap-16")
  local bulk_ids = {}
  for i = 1, 17 do
    local id = string.format("T-20261128-p%02d", i)
    bulk_ids[#bulk_ids + 1] = id
    create(bulk_root, task(id, "ready"))
  end

  local dry = pipeline.tick({
    state = state,
    root = bulk_root,
    max_parallel = CAP,
    stall = false,
    apply = false,
  })
  eq(dry.ok, true, "a dry tick over seventeen tasks succeeds")
  eq(#dry.started, CAP, "one tick selects exactly max_parallel tasks")
  eq(#dry.skipped, 1, "the seventeenth task is reported as skipped")
  local last_skip = find_skip(dry.skipped, bulk_ids[17])
  eq(last_skip ~= nil, true, "the seventeenth task carries a skip reason")
  eq(
    type(last_skip) == "table" and last_skip.reason:find(pipeline.WAIT_SLOT, 1, true) ~= nil,
    true,
    "the seventeenth task waits for a free slot, by name"
  )

  local bulk_dispatched = {}
  local live = pipeline.run({
    state = state,
    root = bulk_root,
    max_parallel = CAP,
    stall = false,
    dispatch = function(t)
      bulk_dispatched[#bulk_dispatched + 1] = t.id
    end,
  })
  eq(live.ok, true, "a live tick over seventeen tasks succeeds")
  eq(#live.started, CAP, "a live tick starts exactly max_parallel tasks")
  eq(#bulk_dispatched, CAP, "a live tick dispatches exactly max_parallel tasks")
  eq(#actives(state.load(bulk_root).tasks), CAP, "exactly max_parallel tasks hold a slot")
  local seen = {}
  local duplicates = 0
  for _, id in ipairs(bulk_dispatched) do
    if seen[id] then
      duplicates = duplicates + 1
    end
    seen[id] = true
  end
  eq(duplicates, 0, "no task is dispatched twice in one tick")
  eq(state.load(bulk_root).tasks[bulk_ids[17]].status, "ready",
    "the seventeenth task is still queued")

  -- A second tick at a full cap starts nothing -------------------------------

  local full_tick = pipeline.run({
    state = state,
    root = bulk_root,
    max_parallel = CAP,
    stall = false,
    dispatch = function(t)
      fail("a full pipeline dispatched " .. tostring(t.id))
    end,
  })
  eq(#full_tick.started, 0, "a tick at the cap starts nothing")
  eq(find_skip(full_tick.skipped, bulk_ids[17]) ~= nil, true,
    "the queued task still reports why it waits")

  -- Shared files are not a serialisation reason ------------------------------
  --
  -- Four tasks naming the same files each have their own worktree; conflicts
  -- resolve at merge. They must start in parallel, or the stress case can never
  -- produce the merge conflicts it is meant to repair.

  local shared_root = tmp_root("pipeline-cap-shared")
  local shared = { "src/shared/heavy.lua", "src/shared/core.lua", "docs/shared.md" }
  for i = 1, 4 do
    create(shared_root, task(string.format("T-20261128-c%02d", i), "ready", { files = shared }))
  end
  local shared_started = pipeline.schedule(
    state.load(shared_root).tasks,
    {},
    { max_parallel = CAP }
  )
  eq(#shared_started, 4, "tasks sharing declared files start in parallel")

  -- A task with no declared files still runs alone ---------------------------
  --
  -- The runs-alone rule is unchanged: an undeclared blast radius waits for an
  -- empty pipeline and yields to every task that names its files.

  local alone_root = tmp_root("pipeline-cap-alone")
  create(alone_root, task("T-20261128-a01", "ready", { files = {} }))
  create(alone_root, task("T-20261128-a02", "ready"))
  local alone_started, alone_skipped = pipeline.schedule(
    state.load(alone_root).tasks,
    {},
    { max_parallel = CAP }
  )
  eq(#alone_started, 1, "only the declared task starts on a busy-capable queue")
  eq(alone_started[1].id, "T-20261128-a02", "the declared task is the one selected")
  local alone_entry = find_skip(alone_skipped, "T-20261128-a01")
  eq(alone_entry ~= nil, true, "the undeclared task is reported as skipped")
  eq(
    type(alone_entry) == "table" and alone_entry.reason:find("runs alone", 1, true) ~= nil,
    true,
    "the undeclared task waits because it runs alone"
  )

  local empty_root = tmp_root("pipeline-cap-alone-empty")
  create(empty_root, task("T-20261128-a03", "ready", { files = {} }))
  local solo, _ = pipeline.schedule(state.load(empty_root).tasks, {}, { max_parallel = CAP })
  eq(#solo, 1, "an undeclared task starts on an empty pipeline")

  -- A parked retry or resume is never counted twice --------------------------
  --
  -- Both tasks fit in two slots: the parked `reviewing` one holds no slot (it
  -- was parked precisely to give it back), so it must not shrink the budget the
  -- ready task competes for.

  local parked_root = tmp_root("pipeline-cap-parked")
  create(parked_root, task("T-20261128-w01", "reviewing", {
    slot_wait = true,
    slot_wait_since = "2026-11-28T10:00:00Z",
  }))
  create(parked_root, task("T-20261128-w02", "ready"))

  local parked_tasks = state.load(parked_root).tasks
  local in_flight, cap, free = pipeline.slots(parked_tasks, { max_parallel = 2 })
  eq(in_flight, 0, "a parked task in an active status holds no slot")
  eq(cap, 2, "the cap is the configured one")
  eq(free, 2, "a parked task does not consume its own slot twice")

  local parked_dispatched = {}
  local parked_tick = pipeline.run({
    state = state,
    root = parked_root,
    max_parallel = 2,
    stall = false,
    dispatch = function(t)
      parked_dispatched[#parked_dispatched + 1] = t.id
    end,
  })
  eq(parked_tick.ok, true, "a tick over a parked and a ready task succeeds")
  eq(#parked_tick.started, 2, "both fit in the two slots")
  eq(#parked_dispatched, 2, "both are dispatched once")
  eq(#actives(state.load(parked_root).tasks), 2, "the two dispatched tasks hold the cap")
  eq(state.load(parked_root).tasks["T-20261128-w01"].slot_wait, nil,
    "the parked task's wait is cleared by the dispatch")

  -- Step-by-step sweep: the cap holds at every tick --------------------------
  --
  -- Twenty candidates (ready tasks plus parked retries and resumes) compete for
  -- sixteen slots. At each tick the tasks already in flight plus the ones the
  -- tick starts must fit under the cap, no id is dispatched twice, and the queue
  -- keeps draining as slots free.

  local sweep_root = tmp_root("pipeline-cap-sweep")
  local sweep_id = 0
  local function next_sweep_id()
    sweep_id = sweep_id + 1
    return string.format("T-20261128-s%02d", sweep_id)
  end
  for _ = 1, 10 do
    create(sweep_root, task(next_sweep_id(), "ready"))
  end
  local parked_statuses = { "failed", "reviewing", "verifying", "merging", "running", "stalled" }
  for i = 1, 10 do
    create(sweep_root, task(next_sweep_id(), parked_statuses[(i % #parked_statuses) + 1], {
      slot_wait = true,
      slot_wait_since = "2026-11-28T11:00:00Z",
    }))
  end

  local dispatched_once = {}
  local total_dispatched = 0
  local double_dispatch = false
  for step = 1, 6 do
    local before = #actives(state.load(sweep_root).tasks)
    eq(before <= CAP, true, string.format("tick %d starts under the cap (%d)", step, before))

    local batch = {}
    local swept = pipeline.run({
      state = state,
      root = sweep_root,
      max_parallel = CAP,
      stall = false,
      dispatch = function(t)
        batch[#batch + 1] = t.id
        if dispatched_once[t.id] then
          double_dispatch = true
        end
        dispatched_once[t.id] = true
      end,
    })
    eq(swept.ok, true, string.format("tick %d succeeds", step))
    eq(#swept.started, #batch, string.format("tick %d dispatches every task it starts", step))
    eq(
      before + #batch <= CAP,
      true,
      string.format("tick %d never overbooks the cap (%d + %d > %d)", step, before, #batch, CAP)
    )
    eq(
      #actives(state.load(sweep_root).tasks) <= CAP,
      true,
      string.format("tick %d leaves at most max_parallel tasks active", step)
    )
    total_dispatched = total_dispatched + #batch

    -- Free half the slots: the queue must keep draining, and the freed slots
    -- must admit exactly as many parked tasks as they free.
    local rank = 0
    for _, t in ipairs(actives(state.load(sweep_root).tasks)) do
      rank = rank + 1
      if rank % 2 == 0 then
        state.transition(sweep_root, t.id, "abandoned", { reason = "sweep" })
      end
    end
  end
  eq(double_dispatch, false, "the sweep never dispatches the same task twice")
  eq(total_dispatched <= 20, true, "the sweep dispatches each candidate at most once")
  eq(#actives(state.load(sweep_root).tasks) <= CAP, true,
    "the pipeline settles under the cap after the sweep")

  -- Two concurrent drains never dispatch more than the cap -------------------
  --
  -- Drain A takes the sixteen slots. Drain B selected from the projection it
  -- read before A ran, so every task it picked already holds a slot. `running ->
  -- running` is a legal no-op, so without a compare-and-set the second drain
  -- would dispatch all sixteen worktrees a second time — invisible to
  -- `max_parallel`, because the count would still read sixteen.

  local conc_root = tmp_root("pipeline-cap-concurrent")
  local conc_ids = {}
  for i = 1, 17 do
    local id = string.format("T-20261128-k%02d", i)
    conc_ids[#conc_ids + 1] = id
    create(conc_root, task(id, "ready"))
  end
  local stale = state.load(conc_root)

  local dispatched_a = {}
  local drain_a = pipeline.run({
    state = state,
    root = conc_root,
    max_parallel = CAP,
    stall = false,
    dispatch = function(t)
      dispatched_a[#dispatched_a + 1] = t.id
    end,
  })
  eq(#drain_a.started, CAP, "the first drain selects sixteen tasks")
  eq(#dispatched_a, CAP, "the first drain takes every slot")

  -- The stale reader: its decision load returns the snapshot taken before A,
  -- every later read (the compare-and-set) sees the shared journal.
  local reads = 0
  local stale_state = {
    load = function(r)
      reads = reads + 1
      if reads == 1 then
        return stale
      end
      return state.load(r)
    end,
    transition = function(r, id, to, extra)
      return state.transition(r, id, to, extra)
    end,
  }

  local dispatched_b = {}
  local drain_b = pipeline.tick({
    state = stale_state,
    root = conc_root,
    max_parallel = CAP,
    stall = false,
    apply = true,
    dispatch = function(t)
      dispatched_b[#dispatched_b + 1] = t.id
    end,
  })
  eq(drain_b.ok, true, "the second drain completes")
  eq(#drain_b.started, 0, "the second drain starts nothing: it lost every transition")
  eq(#dispatched_b, 0, "the second drain dispatches nothing: it lost every transition")
  eq(#drain_b.lost, CAP, "the second drain reports every lost dispatch by name")
  eq(#drain_a.started + #drain_b.started, CAP,
    "the two drains together start exactly max_parallel tasks")
  eq(#dispatched_a + #dispatched_b, CAP, "the two drains dispatch exactly max_parallel tasks in total")
  eq(#actives(state.load(conc_root).tasks), CAP, "the journal holds exactly max_parallel in flight")

  -- A genuinely overlapping live tick cannot dispatch -----------------------

  local overlap_root = tmp_root("pipeline-cap-overlap")
  for i = 1, 17 do
    create(overlap_root, task(string.format("T-20261128-o%02d", i), "ready"))
  end
  local outer_dispatched = 0
  local nested_result = nil
  local nested_fired = false
  local outer = pipeline.run({
    state = state,
    root = overlap_root,
    max_parallel = CAP,
    stall = false,
    dispatch = function(t)
      outer_dispatched = outer_dispatched + 1
      if not nested_fired then
        nested_fired = true
        -- The second drain starts while this one is mid-dispatch and still
        -- owns the root: it must select and start nothing.
        nested_result = pipeline.run({
          state = state,
          root = overlap_root,
          max_parallel = CAP,
          stall = false,
          dispatch = function(other)
            fail("an overlapping tick dispatched " .. tostring(other.id))
          end,
        })
      end
    end,
  })
  eq(outer.ok, true, "the outer drain completes")
  eq(#outer.started, CAP, "the outer drain takes every slot")
  eq(outer_dispatched, CAP, "the outer drain dispatches exactly max_parallel tasks")
  eq(type(nested_result) == "table", true, "the overlapping drain returns a result")
  eq(#nested_result.started, 0, "an overlapping drain starts nothing")
  local busy = false
  for _, entry in ipairs(nested_result.skipped or {}) do
    if type(entry.reason) == "string"
      and entry.reason:find(pipeline.DRAIN_BUSY, 1, true) ~= nil then
      busy = true
    end
  end
  eq(busy, true, "the overlapping drain reports why it skipped, by name")
  eq(#actives(state.load(overlap_root).tasks), CAP,
    "the overlap never dispatches more than max_parallel")

  -- `started` means "this drain dispatched it": the runtime breaks its drain
  -- loop on an empty `started` and the e2e drivers drive `started[1]`. A lost
  -- dispatch must never appear there as well as in `skipped`.
  local started_b = {}
  for _, t in ipairs(drain_b.started) do
    started_b[t.id] = true
  end
  local both = 0
  for _, entry in ipairs(drain_b.skipped) do
    if started_b[entry.id] then
      both = both + 1
    end
  end
  eq(both, 0, "a lost task is never reported both started and skipped")

  local lost = 0
  for _, entry in ipairs(drain_b.skipped) do
    if type(entry.reason) == "string"
      and entry.reason:find(pipeline.LOST_DISPATCH, 1, true) ~= nil then
      lost = lost + 1
    end
  end
  eq(lost, CAP, "every lost dispatch is reported with a named reason")
  for _, id in ipairs(dispatched_b) do
    fail("the second drain re-dispatched " .. tostring(id))
  end

  -- An unreadable projection is not a lost dispatch --------------------------
  --
  -- Nobody necessarily touched the task: the journal could not be read. The
  -- tick must say so with its own reason, not blame a peer drain, and must not
  -- report the task as started either.

  local blind_root = tmp_root("pipeline-cap-unreadable")
  create(blind_root, task("T-20261128-u01", "ready"))
  local blind_reads = 0
  local blind_state = {
    load = function(r)
      blind_reads = blind_reads + 1
      if blind_reads == 1 then
        return state.load(r)
      end
      return nil, "journal is unreadable"
    end,
    transition = function(r, id, to, extra)
      return state.transition(r, id, to, extra)
    end,
  }
  local blind_dispatched = 0
  local blind = pipeline.tick({
    state = blind_state,
    root = blind_root,
    max_parallel = CAP,
    stall = false,
    apply = true,
    dispatch = function()
      blind_dispatched = blind_dispatched + 1
    end,
  })
  eq(blind.ok, true, "a tick over an unreadable projection is not fatal")
  eq(#blind.started, 0, "an unreadable task is never reported as started")
  eq(blind_dispatched, 0, "an unreadable task is never dispatched")
  eq(#blind.lost, 0, "an unreadable projection is not a lost dispatch")
  local blind_entry = find_skip(blind.skipped, "T-20261128-u01")
  eq(blind_entry ~= nil, true, "an unreadable task is reported as skipped")
  eq(
    type(blind_entry) == "table"
      and blind_entry.reason:find(pipeline.UNREADABLE_STATUS, 1, true) ~= nil,
    true,
    "an unreadable projection has its own skip reason"
  )
  eq(
    type(blind_entry) == "table"
      and blind_entry.reason:find(pipeline.LOST_DISPATCH, 1, true) == nil,
    true,
    "an unreadable projection is not reported as a lost dispatch"
  )
  eq(state.load(blind_root).tasks["T-20261128-u01"].status, "ready",
    "the unreadable task is left queued for the next tick")

  -- A walk overtaken midway names the partial move ---------------------------
  --
  -- A parked `reviewing` task walks changes_requested -> running. If another
  -- actor moves it after the first step landed, the tick has mutated the task
  -- (the journal carries our step) and must say so, not claim a clean loss.

  local mid_root = tmp_root("pipeline-cap-overtaken")
  create(mid_root, task("T-20261128-m01", "reviewing", {
    slot_wait = true,
    slot_wait_since = "2026-11-28T12:00:00Z",
  }))
  local mid_reads = 0
  local mid_state = {
    load = function(r)
      mid_reads = mid_reads + 1
      if mid_reads >= 3 then
        -- Another actor moved the task after this tick's first step landed
        -- (`reviewing -> changes_requested`); the second step must refuse to
        -- walk it from a status it no longer holds.
        return { tasks = { ["T-20261128-m01"] = { id = "T-20261128-m01", status = "abandoned" } } }
      end
      return state.load(r)
    end,
    transition = function(r, id, to, extra)
      return state.transition(r, id, to, extra)
    end,
  }
  local mid_dispatched = 0
  local mid = pipeline.tick({
    state = mid_state,
    root = mid_root,
    max_parallel = CAP,
    stall = false,
    apply = true,
    dispatch = function()
      mid_dispatched = mid_dispatched + 1
    end,
  })
  eq(mid.ok, true, "a tick overtaken mid-walk completes")
  eq(mid_dispatched, 0, "a task overtaken mid-walk is not dispatched")
  eq(#mid.started, 0, "a task overtaken mid-walk is not reported as started")
  local mid_entry = find_skip(mid.skipped, "T-20261128-m01")
  eq(mid_entry ~= nil, true, "a task overtaken mid-walk is reported as skipped")
  eq(
    type(mid_entry) == "table"
      and mid_entry.reason:find(pipeline.DISPATCH_OVERTAKEN, 1, true) ~= nil,
    true,
    "a task overtaken mid-walk names the partial move, not a clean loss"
  )
  eq(
    type(mid_entry) == "table"
      and mid_entry.reason:find(pipeline.LOST_DISPATCH, 1, true) == nil,
    true,
    "a partially moved task is not blamed on another drain taking the whole dispatch"
  )
  eq(#mid.lost, 0, "a partially moved task is not reported as a lost dispatch")

  -- The queued task the second drain left still waits by name ----------------
  local still_ready = 0
  for _, id in ipairs(conc_ids) do
    if state.load(conc_root).tasks[id].status == "ready" then
      still_ready = still_ready + 1
    end
  end
  eq(still_ready, 1, "exactly one task is still queued after the two drains")

  -- A slot frees: the queued task is admitted, and only it -------------------
  local freed = 0
  for _, id in ipairs(conc_ids) do
    local current = state.load(conc_root).tasks[id]
    if current.status == "running" and freed == 0 then
      state.transition(conc_root, id, "abandoned", { reason = "freed a slot" })
      freed = freed + 1
    end
  end
  local next_batch = {}
  local after_free = pipeline.run({
    state = state,
    root = conc_root,
    max_parallel = CAP,
    stall = false,
    dispatch = function(t)
      next_batch[#next_batch + 1] = t.id
    end,
  })
  eq(#next_batch, 1, "the freed slot admits exactly one queued task")
  eq(#actives(state.load(conc_root).tasks), CAP, "the pipeline is back at the cap")
  eq(#after_free.skipped, 0, "nothing is reported skipped once the queue is empty")

  -- An unreadable projection is reported once, in `skipped` only -------------
  --
  -- `resume` used to append an unreadable projection to both `errors` and
  -- `skipped`, while a `moved` projection stayed skipped-only. The same fault
  -- must not be double-reported: the move was never attempted, so there is no
  -- error the caller could act on beyond "retry the resume".

  local resume_root = tmp_root("pipeline-cap-resume-unreadable")
  create(resume_root, task("T-20261128-r01", "reviewing"))
  local resume_reads = 0
  local resume_state = {
    load = function(r)
      resume_reads = resume_reads + 1
      if resume_reads == 1 then
        return state.load(r)
      end
      return nil, "journal is unreadable"
    end,
    transition = function(r, id, to, extra)
      return state.transition(r, id, to, extra)
    end,
  }
  local resumed = pipeline.resume(resume_state, resume_root, { apply = true })
  eq(type(resumed) == "table", true, "resume over an unreadable projection returns a result")
  local resume_skip = find_skip(resumed.skipped, "T-20261128-r01")
  eq(resume_skip ~= nil, true, "an unreadable resume is reported as skipped")
  eq(
    type(resume_skip) == "table" and resume_skip.reason:find("unreadable", 1, true) ~= nil,
    true,
    "the unreadable resume names the cause"
  )
  local resume_errors = 0
  for _, entry in ipairs(resumed.errors or {}) do
    if entry.id == "T-20261128-r01" then
      resume_errors = resume_errors + 1
    end
  end
  eq(resume_errors, 0, "an unreadable resume is not double-reported in `errors`")

  -- A walk refused midway discloses the partial move -------------------------
  --
  -- reviewing -> changes_requested -> running: when the first step lands and a
  -- later step is *refused* (an illegal transition, not an overtake), the tick
  -- has already mutated the journal. The skip reason must disclose that partial
  -- move instead of reading as a refusal that left the task untouched.

  local refused_root = tmp_root("pipeline-cap-refused-midwalk")
  create(refused_root, task("T-20261128-f01", "reviewing", {
    slot_wait = true,
    slot_wait_since = "2026-11-28T13:00:00Z",
  }))
  local refused_calls = 0
  local refused_state = {
    load = function(r)
      return state.load(r)
    end,
    transition = function(r, id, to, extra)
      refused_calls = refused_calls + 1
      if refused_calls >= 2 then
        return nil, "forced refusal on step 2"
      end
      return state.transition(r, id, to, extra)
    end,
  }
  local refused_dispatched = 0
  local refused = pipeline.tick({
    state = refused_state,
    root = refused_root,
    max_parallel = CAP,
    stall = false,
    apply = true,
    dispatch = function()
      refused_dispatched = refused_dispatched + 1
    end,
  })
  eq(refused.ok, true, "a tick refused mid-walk completes")
  eq(refused_dispatched, 0, "a task refused mid-walk is not dispatched")
  eq(#refused.started, 0, "a task refused mid-walk is not reported as started")
  eq(state.load(refused_root).tasks["T-20261128-f01"].status, "changes_requested",
    "the first step of the refused walk did land")
  local refused_entry = find_skip(refused.skipped, "T-20261128-f01")
  eq(refused_entry ~= nil, true, "a task refused mid-walk is reported as skipped")
  eq(
    type(refused_entry) == "table"
      and refused_entry.reason:find(pipeline.DISPATCH_OVERTAKEN, 1, true) ~= nil,
    true,
    "a refused mid-walk discloses the partial move this tick landed"
  )
  eq(
    type(refused_entry) == "table"
      and refused_entry.reason:find("forced refusal on step 2", 1, true) ~= nil,
    true,
    "a refused mid-walk keeps the underlying transition error"
  )
  eq(#refused.lost, 0, "a refused mid-walk is not reported as a clean lost dispatch")
end
