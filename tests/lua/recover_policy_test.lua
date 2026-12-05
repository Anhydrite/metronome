-- Tests for the unified failure-recovery policy (T-20261128-0005).
--
-- The promise this file pins:
--   * every cause of the closed set gets a typed diagnosis and a remedy, and
--     the scheduler's policy (`recover.policy`) retries it automatically with a
--     positive backoff while the attempt budget is not spent — including a red
--     check and a conflict, which used to escalate on the first failure and
--     leave an autonomous run waiting on a human;
--   * only a spent budget (or a terminal cause: auth, nothing to commit)
--     escalates, with the cause, the remedy and the attempts/max count in the
--     message; a review escalation is repaired by a retry that grants a fresh
--     review round budget, like a human relaunch does;
--   * each automatic retry appends a journal note naming the task id, the typed
--     cause, the attempt number and the delay, so an external verifier can
--     prove a retry really happened;
--   * a `pipeline.tick` whose step raises is caught, journaled and returned as a
--     result — the scheduler loop keeps going;
--   * a spent task stays relaunchable from its checkpoint, and two retries
--     admitted at once never exceed max_parallel (the slot_wait path);
--   * a red checks run is repeated once in a separate environment before a
--     model turn is spent on it (the answer to q1).

return function()
  local recover = load_module("recover")
  local pipeline = load_module("pipeline")
  local state = load_module("state")

  local function tmp_root(label)
    return test_dir(label)
  end

  -- 1. Every cause of the closed set: typed, remedied, decided --------------

  -- One realistic message per cause, so the typing is exercised for real and
  -- not by hand-writing `cause = ...` into a record.
  local samples = {
    { "nothing_to_commit", "nothing to commit, working tree clean" },
    { "git_identity", "fatal: Please tell me who you are." },
    { "network", "fatal: unable to access 'https://github.com/x/y': Could not resolve host: github.com" },
    { "binary_missing", "sh: 1: gh: command not found" },
    { "timeout", "turn timed out after 900s" },
    { "killed", "exit 137" },
    { "session_dead", "session closed while the turn was running" },
    { "quota", "HTTP 429 Too Many Requests" },
    { "conflict", "CONFLICT (content): Merge conflict in maki/init.lua" },
    { "checks_failed", "checks failed: bash tests/run-lua.sh exited 1" },
    { "convergence_missing_change", "convergence failed: declared file src/a.lua was not changed" },
    { "convergence_unexpected_change", "convergence failed: file src/c.lua was changed but is not declared" },
    { "auth", "HTTP 401 Unauthorized" },
    { "review_escalated", "review escalated after 3 round(s)" },
    { "review_stuck", "review stuck: a gating finding survived the correction" },
    { "unknown", "the model said something strange" },
  }

  -- The closed set is covered by the samples: a cause added to the module
  -- without a case here fails the test instead of being silently untested.
  local sampled = {}
  for _, sample in ipairs(samples) do
    sampled[sample[1]] = true
  end
  for _, cause in ipairs(recover.CAUSES) do
    eq(sampled[cause] == true, true, "the cause " .. cause .. " has a sample message")
  end

  -- Terminal causes never retry; everything else does, with a positive backoff.
  -- `review_stuck` is not terminal but its escalation is a human arbitration,
  -- so the policy returns `human` too (the relaunch it grants is manual).
  local terminal = { auth = true, nothing_to_commit = true, review_stuck = true }
  for _, sample in ipairs(samples) do
    local cause, err = sample[1], sample[2]
    local diagnosis = recover.classify(err)
    eq(diagnosis.cause, cause, "classify types " .. cause)
    eq(type(diagnosis.remedy) == "string" and diagnosis.remedy ~= "", true,
      "the diagnosis of " .. cause .. " carries a remedy")

    local failure = recover.record(err, nil, { now = 1000 })
    local decision = recover.policy(failure, { now = 1000 })
    -- The documented entry point must hand an external caller the very same
    -- verdict: no second, conservative policy hides behind `decide`.
    local by_decide = recover.decide(failure, { now = 1000 })
    eq(by_decide.action, decision.action,
      "decide and policy agree on the action for " .. cause)
    eq(by_decide.delay_secs, decision.delay_secs,
      "decide and policy agree on the backoff for " .. cause)
    if cause == "nothing_to_commit" then
      eq(decision.action, "none", "a benign cause is no action at all")
    elseif terminal[cause] then
      eq(decision.action, "human", cause .. " is terminal: it escalates at once")
    else
      eq(decision.action, "auto_retry", cause .. " is retried automatically")
      eq(by_decide.action, "auto_retry",
        cause .. " is retried by decide too, without any extra flag")
      eq(tonumber(decision.delay_secs) > 0, true,
        cause .. " waits a positive backoff before its retry")
      eq(tonumber(by_decide.delay_secs) > 0, true,
        cause .. " gets a positive backoff from decide too")
    end
  end

  -- The causes that used to be dead ends are explicitly retried: a red check,
  -- a conflict, an inexplicable failure and a review escalation (whose retry
  -- grants a fresh review round budget, applied by the runtime).
  local dead_ends = {
    { "checks_failed", "checks failed: bash tests/run-lua.sh exited 1" },
    { "conflict", "CONFLICT (content): Merge conflict in maki/init.lua" },
    { "unknown", "the model said something strange" },
    { "review_escalated", "review escalated after 3 round(s)" },
  }
  for _, sample in ipairs(dead_ends) do
    local cause, err = sample[1], sample[2]
    local decision = recover.policy(recover.record(err, nil, { now = 0 }), { now = 0 })
    eq(decision.action, "auto_retry", cause .. " is retried under the unified policy")
    eq(decision.delay_secs, 30, cause .. " waits the policy's first backoff")
  end
  -- A review escalation hits the same bound as every other cause, so it can
  -- never loop for ever: the third attempt is the escalation to a human.
  local escalated = recover.record("review escalated after 3 round(s)", nil,
    { now = 0, max_attempts = 3 })
  escalated.attempts = 3
  local escalated_decision = recover.policy(escalated, { now = 0, max_attempts = 3 })
  eq(escalated_decision.action, "human", "a spent review escalation escalates to a human")
  has(escalated_decision.reason, "3/3", "the escalation names the spent budget")

  -- A structured conflict — the shape a merge/rebase failure really has — is
  -- retried too, so a repairable conflict never reaches a human first.
  local structured = recover.record({
    conflict = true,
    conflict_files = { "maki/lua/metronome/runtime.lua" },
    base = "origin/master",
  }, nil, { now = 0 })
  eq(structured.cause, "conflict", "a structured conflict keeps its cause")
  eq(recover.policy(structured, { now = 0 }).action, "auto_retry",
    "a structured conflict is retried automatically")

  -- 2. The budget: retries first, then one complete escalation --------------

  local prior = nil
  local actions = {}
  for attempt = 1, 4 do
    local failure = recover.record("checks failed: bash tests/run-lua.sh exited 1", prior,
      { now = 1000 * attempt, max_attempts = 3 })
    prior = failure
    local decision = recover.policy(failure, { now = 1000 * attempt, max_attempts = 3 })
    actions[#actions + 1] = { attempt = attempt, action = decision.action, reason = decision.reason }
    if decision.action == "auto_retry" then
      eq(decision.delay_secs > 0, true, "attempt " .. attempt .. " waits a positive backoff")
    end
  end
  eq(actions[1].action, "auto_retry", "attempt 1/3 of a red check is retried")
  eq(actions[2].action, "auto_retry", "attempt 2/3 of a red check is retried")
  eq(actions[3].action, "human", "attempt 3/3 of a red check escalates")
  eq(actions[4].action, "human", "beyond the budget it stays escalated")

  local escalation = actions[3].reason
  has(escalation, "checks_failed", "the escalation names the cause")
  has(escalation, "read the checks report", "the escalation names the remedy")
  has(escalation, "3/3", "the escalation names the attempts/max count")
  eq(escalation:find("\n", 1, true), nil, "the escalation stays on one line")

  -- `decide` is the unified policy: the documented entry point now returns the
  -- same decision as `policy` for every cause, so an external caller can no
  -- longer get the old dead-end verdict for a red check, a conflict or an
  -- unknown. `unified = true` is still accepted and changes nothing.
  local red = recover.record("checks failed: bash tests/run-lua.sh exited 1", nil, { now = 0 })
  eq(recover.decide(red, { now = 0 }).action, "auto_retry",
    "decide retries a red check without any extra flag")
  eq(recover.decide(red, { now = 0 }).delay_secs > 0, true,
    "decide retries a red check with a positive backoff")
  eq(recover.decide(red, { now = 0, unified = true }).action, "auto_retry",
    "decide(unified = true) still runs the unified policy")
  local structured_conflict = recover.record({
    conflict = true,
    conflict_files = { "maki/lua/metronome/runtime.lua" },
    base = "origin/master",
  }, nil, { now = 0 })
  eq(recover.decide(structured_conflict, { now = 0 }).action, "auto_retry",
    "decide retries a conflict without any extra flag")
  eq(recover.policy(red, { now = 0 }).action, recover.decide(red, { now = 0 }).action,
    "policy and decide agree")
  eq(recover.describe(red):find("retry in", 1, true) ~= nil, true,
    "describe reports the retry the policy will really perform")

  -- A caller's deliberate "permanent" verdict still wins for a transient cause.
  local permanent = recover.record("Could not resolve host: github.com", nil, { now = 0 })
  permanent.transient = false
  eq(recover.policy(permanent, { now = 0 }).action, "human",
    "a cause diagnosed as permanent is not retried in a loop")

  -- 3. pipeline.tick never lets an exception escape ------------------------

  -- A `note` is a task-scoped journal event (`schemas/event.schema.json`), so
  -- an incident note must carry a `task_id` or the schema rejects it and
  -- `state.replay` drops it — the very silent gap the trace exists to close.
  local crash_root = tmp_root("recover-policy-crash")
  state.create(crash_root, {
    id = "T-20261128-0005z",
    title = "crashes while starting",
    status = "ready",
    files = { "src/z.lua" },
  })
  local crash_notes = {}
  local real_load = state.load
  local crashing = {
    load = function(root)
      return real_load(root)
    end,
    transition = function()
      error("state exploded")
    end,
    append = function(_root, event)
      crash_notes[#crash_notes + 1] = event
      return {}
    end,
  }
  local tick_ok, tick_result = pcall(pipeline.tick, {
    state = crashing,
    root = crash_root,
    stall = false,
    max_parallel = 1,
    apply = true,
  })
  eq(tick_ok, true, "a raising step does not escape pipeline.tick")
  eq(type(tick_result), "table", "the crashing tick returns a result")
  eq(tick_result and tick_result.ok, false, "the crashing tick reports the failure")
  eq(tick_result and tick_result.caught, true, "the tick says the exception was caught")
  has(tostring(tick_result and tick_result.error), "state exploded",
    "the result names what raised")
  eq(tick_result and tick_result.task_id, "T-20261128-0005z",
    "the crash result names the task that was in flight")
  eq(#crash_notes, 1, "the crash is journaled as one note")
  has(tostring(crash_notes[1] and crash_notes[1].text), "scheduler tick crashed",
    "the journal note names the scheduler crash")
  eq(crash_notes[1] and crash_notes[1].kind, "note", "the crash is a note event")
  eq(crash_notes[1] and crash_notes[1].task_id, "T-20261128-0005z",
    "the crash note is scoped to the task in flight, so the schema accepts it")

  -- A crash before any task is known (the projection cannot even be loaded) has
  -- nothing to scope a note to: the tick writes no schema-invalid line, and the
  -- incident is carried by the returned result instead — the loop logs
  -- `test_result.error` and runs the next tick, so it is still visible.
  local blind_notes = {}
  local blind = {
    load = function()
      error("state exploded")
    end,
    append = function(_root, event)
      blind_notes[#blind_notes + 1] = event
      return {}
    end,
  }
  local blind_ok, blind_result = pcall(pipeline.tick, {
    state = blind,
    root = "/nonexistent-root",
    apply = true,
  })
  eq(blind_ok, true, "a crash with no task in flight does not escape the tick")
  eq(blind_result and blind_result.caught, true, "the blind crash is caught")
  eq(#blind_notes, 0, "no unscoped, schema-invalid note is written")
  eq(blind_result and blind_result.journaled, false, "the result says nothing was journaled")
  has(tostring(blind_result and blind_result.error), "state exploded",
    "the returned incident still names what raised")

  -- A journal that refuses the note (append returns nil, err without raising)
  -- must not be reported as journaled: the pcall status alone would lie about
  -- the very trace the crash result exists to guarantee. The state loads and
  -- the task goes in flight (so the note has a scope), then the transition
  -- raises and the journal refuses the write — the refusal, not a missing task
  -- id, is what the result must report.
  local refused = {
    load = function(root)
      return real_load(root)
    end,
    transition = function()
      error("state exploded")
    end,
    append = function()
      return nil, "journal is read-only"
    end,
  }
  local refused_ok, refused_result = pcall(pipeline.tick, {
    state = refused,
    root = crash_root,
    stall = false,
    max_parallel = 1,
    apply = true,
  })
  eq(refused_ok, true, "a refused journal does not escape the tick")
  eq(refused_result and refused_result.caught, true, "the crash is still caught")
  eq(refused_result and refused_result.task_id, "T-20261128-0005z",
    "the refused-journal crash has a task scope, so the note was actually attempted")
  eq(refused_result and refused_result.journaled, false,
    "a refused append is reported as not journaled")
  has(tostring(refused_result and refused_result.error), "state exploded",
    "the refused-journal result still names what raised")

  -- A dispatch that raises is contained as well: the tick still succeeds, and
  -- the incident — a task `running` with no worker — is journaled on the
  -- task's scope instead of staying invisible.
  local dispatch_root = tmp_root("recover-policy-dispatch")
  state.create(dispatch_root, {
    id = "T-20261128-0005a",
    title = "raises on dispatch",
    status = "ready",
    files = { "src/a.lua" },
  })
  local raised_notes = {}
  local raised_state = {}
  for key, value in pairs(state) do
    raised_state[key] = value
  end
  raised_state.append = function(root, event)
    raised_notes[#raised_notes + 1] = event
    return state.append(root, event)
  end
  local raised = pipeline.tick({
    state = raised_state,
    root = dispatch_root,
    stall = false,
    max_parallel = 1,
    apply = true,
    dispatch = function()
      error("dispatch exploded")
    end,
  })
  eq(raised and raised.ok, true, "a raising dispatch is contained by the tick")
  eq(#(raised and raised.started or {}), 1, "the task was still admitted")
  local dispatch_note
  for _, event in ipairs(raised_notes) do
    if tostring(event.text or ""):find("dispatch of task", 1, true) then
      dispatch_note = event
    end
  end
  eq(type(dispatch_note), "table", "a raising dispatch appends a journal note")
  eq(dispatch_note and dispatch_note.kind, "note", "the dispatch incident is a note event")
  eq(dispatch_note and dispatch_note.task_id, "T-20261128-0005a",
    "the dispatch note is scoped to the task it stranded")
  has(tostring(dispatch_note and dispatch_note.text), "dispatch exploded",
    "the dispatch note names the error the dispatch raised")
  local dispatch_skip = (raised and raised.skipped or {})[1] or {}
  eq(dispatch_skip.dispatch_failed, true,
    "the tick reports the stranded dispatch in its skipped list")

  -- 3b. The retry the scheduler itself starts appends the same machine-readable
  --     note the runtime's scheduled retry writes, so a run driven through
  --     `pipeline.tick` leaves the trace an external verifier reads.
  local note_root = tmp_root("recover-policy-retry-note")
  local note_failure = {
    cause = "checks_failed",
    message = "checks failed: bash tests/run-lua.sh exited 1",
    remedy = "read the checks report and fix the code.",
    transient = false,
    attempts = 1,
    at = 1000,
    next_retry_at = 1030,
    phase = "verify",
  }
  state.create(note_root, {
    id = "T-20261128-0005n",
    title = "retried by the drain",
    status = "failed",
    files = { "src/n.lua" },
    branch = "metronome/n",
    worktree = "/tmp/wt-n",
    failure = note_failure,
  })
  local retry_notes = {}
  local retry_state = {}
  for key, value in pairs(state) do
    retry_state[key] = value
  end
  retry_state.append = function(root, event)
    retry_notes[#retry_notes + 1] = event
    return state.append(root, event)
  end
  local retry_tick = pipeline.tick({
    state = retry_state,
    root = note_root,
    stall = false,
    max_parallel = 1,
    now = 2000,
    max_attempts = 3,
    recover = recover,
    apply = true,
    dispatch = function() end,
  })
  eq(retry_tick and retry_tick.ok, true, "the drain tick succeeds")
  eq(#(retry_tick and retry_tick.started or {}), 1, "the due retry is started")
  local drain_note
  for _, event in ipairs(retry_notes) do
    if tostring(event.text or ""):find("automatic retry:", 1, true) then
      drain_note = event
    end
  end
  eq(type(drain_note), "table", "the drain's automatic retry appends a journal note")
  eq(drain_note and drain_note.kind, "note", "the drain's retry trace is a note event")
  eq(drain_note and drain_note.task_id, "T-20261128-0005n",
    "the drain retry note names the task id")
  has(tostring(drain_note and drain_note.text), "cause=checks_failed",
    "the drain retry note names the typed cause")
  has(tostring(drain_note and drain_note.text), "attempt=1/3",
    "the drain retry note names the attempt and the bound")
  has(tostring(drain_note and drain_note.text), "delay=30s",
    "the drain retry note names the backoff it waited")
  has(tostring(drain_note and drain_note.text), "phase=verify",
    "the drain retry note names the phase it resumes in")

  -- 4. Two retries admitted at once never exceed max_parallel --------------

  local slot_root = tmp_root("recover-policy-slots")
  local due = {
    cause = "conflict",
    message = "CONFLICT (content): Merge conflict in maki/init.lua",
    remedy = "resolve the merge/rebase conflict in the worktree, then retry.",
    transient = false,
    attempts = 1,
    at = 1000,
    next_retry_at = 1030,
    phase = "implement",
  }
  state.create(slot_root, {
    id = "T-20261128-0005b",
    title = "retry one",
    status = "failed",
    files = { "src/b.lua" },
    branch = "metronome/b",
    worktree = "/tmp/wt-b",
    failure = due,
  })
  state.create(slot_root, {
    id = "T-20261128-0005c",
    title = "retry two",
    status = "failed",
    files = { "src/c.lua" },
    branch = "metronome/c",
    worktree = "/tmp/wt-c",
    failure = due,
  })
  local dispatched = {}
  local slot_tick = pipeline.tick({
    state = state,
    root = slot_root,
    stall = false,
    max_parallel = 1,
    now = 2000,
    max_attempts = 3,
    recover = recover,
    apply = true,
    dispatch = function(task, phase)
      dispatched[#dispatched + 1] = { id = task.id, phase = phase }
    end,
  })
  eq(slot_tick and slot_tick.ok, true, "the slot tick succeeds")
  eq(#dispatched, 1, "only one automatic retry takes the single slot")
  local skipped_reason = slot_tick and slot_tick.skipped and slot_tick.skipped[1]
    and slot_tick.skipped[1].reason or ""
  has(tostring(skipped_reason), pipeline.WAIT_SLOT,
    "the second retry is reported as waiting for a free slot")

  -- 4b. A retry the runtime parked for want of a slot is still a retry when the
  --     drain finally starts it: it resumes in the phase the failure named and
  --     is granted its remedy (the fresh review budget), even though it enters
  --     the candidate list through the `slot_wait` path.
  local parked_root = tmp_root("recover-policy-parked-retry")
  local parked_failure = {
    cause = "review_escalated",
    message = "review escalated after 2/2 rounds",
    remedy = "grant a fresh review budget and run one more review round.",
    transient = false,
    attempts = 1,
    at = 1000,
    next_retry_at = 1030,
    phase = "review",
  }
  state.create(parked_root, {
    id = "T-20261128-0005p",
    title = "parked review retry",
    status = "failed",
    files = { "src/p.lua" },
    branch = "metronome/p",
    worktree = "/tmp/wt-p",
    phase = "implement",
    slot_wait = true,
    slot_wait_since = "2026-11-28T20:00:00Z",
    review = {
      round = 2,
      max_rounds = 2,
      findings = { { severity = "blocking", message = "fix the finding" } },
    },
    failure = parked_failure,
  })
  local parked_dispatched = {}
  local parked_notes = {}
  local parked_state = {}
  for key, value in pairs(state) do
    parked_state[key] = value
  end
  parked_state.append = function(root, event)
    parked_notes[#parked_notes + 1] = event
    return state.append(root, event)
  end
  local parked_tick = pipeline.tick({
    state = parked_state,
    root = parked_root,
    stall = false,
    max_parallel = 1,
    now = 2000,
    max_attempts = 3,
    recover = recover,
    apply = true,
    dispatch = function(task, phase)
      parked_dispatched[#parked_dispatched + 1] = { id = task.id, phase = phase }
    end,
  })
  eq(parked_tick and parked_tick.ok, true, "the drain starts the parked retry")
  eq(#parked_dispatched, 1, "the parked retry is dispatched exactly once")
  eq(parked_dispatched[1] and parked_dispatched[1].phase, "review",
    "the parked retry resumes in the phase the failure named")
  local parked_note
  for _, event in ipairs(parked_notes) do
    if tostring(event.text or ""):find("automatic retry:", 1, true) then
      parked_note = event
    end
  end
  eq(type(parked_note), "table", "starting the parked retry appends a journal note")
  eq(parked_note and parked_note.task_id, "T-20261128-0005p",
    "the parked retry note names the task id")
  has(tostring(parked_note and parked_note.text), "cause=review_escalated",
    "the parked retry note names the typed cause")
  has(tostring(parked_note and parked_note.text), "attempt=1/3",
    "the parked retry note names the attempt and the bound")
  has(tostring(parked_note and parked_note.text), "delay=30s",
    "the parked retry note names the backoff it waited")
  local parked_task = state.load(parked_root).tasks["T-20261128-0005p"]
  eq(parked_task and parked_task.status, "running", "the parked retry is running")
  eq(parked_task and parked_task.slot_wait, nil, "the wait is cleared when the retry starts")
  eq(parked_task and parked_task.review and parked_task.review.round, 0,
    "the parked review retry is granted its fresh review budget")
  eq(parked_task and parked_task.review and parked_task.review.max_rounds, 2,
    "the parked review retry keeps the configured review budget")

  -- 4b2. The production drain runs beside the runtime's `schedule_retry` and
  --      passes `max_attempts = 0`, so `retry_ready` names nothing and
  --      `retry_ids` is empty. A retry the runtime had to park for want of a
  --      slot is still started by that drain, and it must still be granted its
  --      remedy: without the reset the resumed attempt would spend an
  --      already-spent budget and re-escalate without performing a review. The
  --      retry trace is `schedule_retry`'s (written when the task was parked),
  --      so this drain adds no second `automatic retry:` note.
  local zero_parked_root = tmp_root("recover-policy-zero-bound-parked")
  state.create(zero_parked_root, {
    id = "T-20261128-0005pz",
    title = "parked review retry started by the production drain",
    status = "failed",
    files = { "src/pz.lua" },
    branch = "metronome/pz",
    worktree = "/tmp/wt-pz",
    phase = "implement",
    slot_wait = true,
    slot_wait_since = "2026-11-28T20:00:00Z",
    review = {
      round = 2,
      max_rounds = 2,
      findings = { { severity = "blocking", message = "fix the finding" } },
    },
    failure = {
      cause = "review_escalated",
      message = "review escalated after 2/2 rounds",
      remedy = "grant a fresh review budget and run one more review round.",
      transient = false,
      attempts = 1,
      at = 1000,
      next_retry_at = 1030,
      phase = "review",
    },
  })
  local zero_parked_dispatched = {}
  local zero_parked_notes = {}
  local zero_parked_state = {}
  for key, value in pairs(state) do
    zero_parked_state[key] = value
  end
  zero_parked_state.append = function(root, event)
    zero_parked_notes[#zero_parked_notes + 1] = event
    return state.append(root, event)
  end
  local zero_parked_tick = pipeline.tick({
    state = zero_parked_state,
    root = zero_parked_root,
    stall = false,
    max_parallel = 1,
    now = 2000,
    max_attempts = 0,
    recover = recover,
    apply = true,
    dispatch = function(task, phase)
      zero_parked_dispatched[#zero_parked_dispatched + 1] = { id = task.id, phase = phase }
    end,
  })
  eq(zero_parked_tick and zero_parked_tick.ok, true, "the zero-bound drain succeeds")
  eq(#zero_parked_dispatched, 1, "the zero-bound drain starts the parked retry")
  eq(zero_parked_dispatched[1] and zero_parked_dispatched[1].phase, "review",
    "the parked retry resumed by the production drain keeps the failure's phase")
  local zero_parked_task = state.load(zero_parked_root).tasks["T-20261128-0005pz"]
  eq(zero_parked_task and zero_parked_task.status, "running",
    "the parked retry is running after the zero-bound drain")
  eq(zero_parked_task and zero_parked_task.slot_wait, nil,
    "the wait is cleared when the zero-bound drain starts the retry")
  eq(zero_parked_task and zero_parked_task.review and zero_parked_task.review.round, 0,
    "the zero-bound drain still grants the parked review retry its fresh budget")
  eq(zero_parked_task and zero_parked_task.review
    and zero_parked_task.review.max_rounds, 2,
    "the zero-bound drain keeps the configured review budget")
  local zero_parked_retry_note, zero_parked_reset_note
  for _, event in ipairs(zero_parked_notes) do
    local text = tostring(event.text or "")
    if text:find("automatic retry:", 1, true) then
      zero_parked_retry_note = event
    end
    if text:find("review budget", 1, true) then
      zero_parked_reset_note = event
    end
  end
  eq(zero_parked_retry_note, nil,
    "the zero-bound drain writes no second automatic retry note")
  eq(type(zero_parked_reset_note), "table",
    "the review budget reset is journaled by the zero-bound drain")

  -- 4c. A human relaunch parked `slot_wait` is dispatched, never counted as an
  --     automatic retry: it carries no counted attempt and no retry deadline.
  --     The audit trace must keep only genuine automatic retries, and the
  --     already-fresh review budget is not reset a second time.
  local human_root = tmp_root("recover-policy-human-relaunch")
  state.create(human_root, {
    id = "T-20261128-0005h",
    title = "human relaunch",
    status = "failed",
    files = { "src/h.lua" },
    branch = "metronome/h",
    worktree = "/tmp/wt-h",
    phase = "review",
    slot_wait = true,
    slot_wait_since = "2026-11-28T20:00:00Z",
    review = { round = 0, max_rounds = 2 },
    failure = {
      cause = "review_escalated",
      message = "review escalated after 2/2 rounds",
      remedy = "grant a fresh review budget and run one more review round.",
      transient = false,
      attempts = 0,
      next_retry_at = nil,
      phase = "review",
    },
  })
  local human_dispatched = {}
  local human_notes = {}
  local human_state = {}
  for key, value in pairs(state) do
    human_state[key] = value
  end
  human_state.append = function(root, event)
    human_notes[#human_notes + 1] = event
    return state.append(root, event)
  end
  local human_tick = pipeline.tick({
    state = human_state,
    root = human_root,
    stall = false,
    max_parallel = 1,
    now = 2000,
    max_attempts = 3,
    recover = recover,
    apply = true,
    dispatch = function(task, phase)
      human_dispatched[#human_dispatched + 1] = { id = task.id, phase = phase }
    end,
  })
  eq(human_tick and human_tick.ok, true, "the human relaunch tick succeeds")
  eq(#human_dispatched, 1, "a human relaunch is dispatched by the drain")
  eq(human_dispatched[1] and human_dispatched[1].phase, "review",
    "a human relaunch resumes in the phase it was parked in")
  local human_retry_note
  local human_reset_note
  for _, event in ipairs(human_notes) do
    local text = tostring(event.text or "")
    if text:find("automatic retry:", 1, true) then
      human_retry_note = event
    end
    if text:find("review round", 1, true) or text:find("review budget", 1, true) then
      human_reset_note = event
    end
  end
  eq(human_retry_note, nil,
    "a human relaunch is not journaled as an automatic retry")
  eq(human_reset_note, nil,
    "a human relaunch does not reset an already-fresh review budget again")
  local human_task = state.load(human_root).tasks["T-20261128-0005h"]
  eq(human_task and human_task.review and human_task.review.round, 0,
    "the human relaunch keeps its fresh review budget")

  -- 4d. A zero bound disables automatic retries outright: the drain that runs
  --     beside the runtime's scheduled retry passes `max_attempts = 0` so
  --     `retry_ready` selects nothing, matching the documented semantics.
  local zero_root = tmp_root("recover-policy-zero-bound")
  state.create(zero_root, {
    id = "T-20261128-0005z",
    title = "zero bound",
    status = "failed",
    files = { "src/z.lua" },
    branch = "metronome/z",
    worktree = "/tmp/wt-z",
    failure = {
      cause = "checks_failed",
      message = "checks failed",
      remedy = "fix the code",
      transient = false,
      attempts = 1,
      next_retry_at = 1000,
      phase = "verify",
    },
  })
  local zero_ready = pipeline.retry_ready(
    state.load(zero_root).tasks, { now = 2000, max_attempts = 0, recover = recover })
  eq(#zero_ready, 0, "a zero bound makes retry_ready select nothing")
  local zero_notes = {}
  local zero_state = {}
  for key, value in pairs(state) do
    zero_state[key] = value
  end
  zero_state.append = function(root, event)
    zero_notes[#zero_notes + 1] = event
    return state.append(root, event)
  end
  local zero_dispatched = {}
  pipeline.tick({
    state = zero_state,
    root = zero_root,
    stall = false,
    max_parallel = 1,
    now = 2000,
    max_attempts = 0,
    recover = recover,
    apply = true,
    dispatch = function(task)
      zero_dispatched[#zero_dispatched + 1] = task.id
    end,
  })
  eq(#zero_dispatched, 0, "a zero bound starts no automatic retry")
  local zero_note
  for _, event in ipairs(zero_notes) do
    if tostring(event.text or ""):find("automatic retry:", 1, true) then
      zero_note = event
    end
  end
  eq(zero_note, nil, "a zero bound journals no automatic retry")

  -- 5. A spent task stays relaunchable from its checkpoint ----------------

  local spent = {
    cause = "checks_failed",
    message = "checks failed: bash tests/run-lua.sh exited 1",
    remedy = "read the checks report and fix the code.",
    transient = false,
    attempts = 3,
    at = 1000,
    next_retry_at = 1000,
    phase = "verify",
  }
  state.create(slot_root, {
    id = "T-20261128-0005d",
    title = "spent",
    status = "failed",
    files = { "src/d.lua" },
    branch = "metronome/d",
    worktree = "/tmp/wt-d",
    checkpoints = { "c1", "c2" },
    failure = spent,
  })
  local spent_dispatched = {}
  pipeline.tick({
    state = state,
    root = slot_root,
    stall = false,
    max_parallel = 2,
    now = 2000,
    max_attempts = 3,
    recover = recover,
    apply = true,
    dispatch = function(task)
      spent_dispatched[#spent_dispatched + 1] = task.id
    end,
  })
  local spent_task = state.load(slot_root).tasks["T-20261128-0005d"]
  eq(spent_task.status, "failed", "a spent task is not started by the scheduler")
  eq(spent_task.branch, "metronome/d", "a spent task keeps its branch")
  eq(spent_task.worktree, "/tmp/wt-d", "a spent task keeps its worktree")
  eq(#(spent_task.checkpoints or {}), 2, "a spent task keeps its checkpoints")
  eq(spent_task.failure and spent_task.failure.phase, "verify",
    "a spent task keeps the phase it must resume in")
  eq(state.checkpoint_of(spent_task), "c2", "the checkpoint is still readable")

  -- The same task is relaunchable: a fresh budget (what metronome_retry and
  -- /metronome resume grant by zeroing the counter) makes it a candidate again.
  local relaunch = {}
  for key, value in pairs(spent) do
    relaunch[key] = value
  end
  relaunch.attempts = 0
  state.set_fields(slot_root, "T-20261128-0005d", { failure = relaunch })
  local relaunched = pipeline.tick({
    state = state,
    root = slot_root,
    stall = false,
    max_parallel = 3,
    now = 2000,
    max_attempts = 3,
    recover = recover,
    apply = true,
    dispatch = function(task)
      spent_dispatched[#spent_dispatched + 1] = task.id
    end,
  })
  eq(relaunched and relaunched.ok, true, "the relaunch tick succeeds")
  eq(spent_dispatched[#spent_dispatched], "T-20261128-0005d",
    "a task with a fresh budget is started from its checkpoint")

  -- 6. The runtime: an automatic retry is journaled and a false red is
  --    re-checked once in a separate environment --------------------------

  local runtime = load_module("runtime")
  -- The engine owns the report now; this test writes the same file it would, so
  -- the report_path contract is still a file a deploy guard can read.
  local function checks_mod()
    return {
      write_report = function(root, task_id, result)
        local dir = maki.fs.joinpath(root, "checks")
        maki.fs.mkdir(dir, { parents = true })
        local path = maki.fs.joinpath(dir, tostring(task_id) .. ".json")
        maki.fs.write(path, maki.json.encode(result or {}))
        return path
      end,
    }
  end

  -- A stub state that behaves like the journal for one task: the status moves,
  -- the failure fields land on the record, and every `note` event is captured
  -- so the retry trace can be asserted.
  local function mem_state(record, captured)
    return {
      load = function()
        return { tasks = { [record.id] = record } }
      end,
      transition = function(_, id, status, extra)
        extra = extra or {}
        if type(extra.failure) == "table" then
          record.failure = extra.failure
        end
        if extra.reason then
          record.failure_reason = extra.reason
        end
        if extra.phase then
          record.phase = extra.phase
        end
        record.status = status
        if status == "running" and type(record.failure) == "table" then
          record.failure.attempts = 0
          record.failure.next_retry_at = nil
        end
        return { id = id, status = status }
      end,
      set_fields = function(_, _id, fields)
        for key, value in pairs(fields or {}) do
          record[key] = value
        end
        return record
      end,
      append = function(_root, event)
        captured[#captured + 1] = event
        return {}
      end,
    }
  end

  local function runtime_deps(cfg_extra, record, captured, overrides)
    local root = test_dir("recover-policy-runtime-" .. record.id)
    local paths = {
      repo = "/tmp/repo",
      root = root,
      tasks = maki.fs.joinpath(root, "tasks"),
      worktrees = maki.fs.joinpath(root, "worktrees"),
      runs = maki.fs.joinpath(root, "runs"),
      prompts = maki.fs.joinpath(root, "prompts"),
      config = maki.fs.joinpath(root, "config.toml"),
    }
    -- `submit` refuses an unbound project: the config file is its marker.
    maki.fs.write(paths.config, "[project]\nrepo = \"/tmp/repo\"\n")
    local deps = {
      config = {
        load = function()
          return {
            project = { repo = "/tmp/repo", base_ref = "main", max_parallel = 1 },
            checks = { default = { "true" }, timeout_secs = 10 },
            merge = { method = "squash", auto_merge = true },
            deploy = { auto_deploy = true, plan_file = "deploy.md" },
            recover = cfg_extra,
          }
        end,
      },
      roles = {
        session_opts = function()
          return { system = "", model_spec = "m", thinking = "low", tools = {} }
        end,
      },
      recover = recover,
      state = overrides.state or mem_state(record, captured),
      implement = overrides.implement or {
        run = function()
          return { ok = false, error = "checks failed: bash tests/run-lua.sh exited 1" }
        end,
        read_sheet = function() return {} end,
      },
      verifier = overrides.verifier or {
        verify = function() return { ok = true } end,
        write_report = function() end,
      },
      engine = { converge = function() return { ok = true } end },
      review = overrides.review
        or { review = function() return { ok = true, approved = true } end },
      git = {
        pr_open = function() return { number = 1, url = "u", state = "open" } end,
        push = function() return { ok = true } end,
      },
      merge = { run = function() return { ok = true } end },
      deploy = { run = function() return { ok = true, deployed = true } end },
      pipeline = {
        tick = function(opts)
          if record.status == "ready" then
            opts.dispatch({ id = record.id })
          end
          return { ok = true, started = {} }
        end,
      },
      paths = function() return paths end,
      spawn = function(fn) fn() end,
      defer = function(fn, ms)
        if type(overrides.deferred) == "table" then
          overrides.deferred[#overrides.deferred + 1] = { fn = fn, ms = ms }
        end
        return {}
      end,
      wait_turn_end = false,
      runner = {},
      qualify = {
        run = function()
          return { ok = true, tasks = { { title = "t", files = { "f" }, checks = { "true" } } } }
        end,
        next_id = function() return record.id end,
        apply = function() return { ok = true, tasks = { { id = record.id, title = "t" } } } end,
      },
      questions = {
        round = function() return { questions = {} } end,
        answer = function() return {} end,
      },
      analyze = { gate = function() return { ok = true } end },
      calibrate = {}, fence = {}, mode = {},
    }
    local rt = runtime.new(deps)
    -- The resolved paths, so a test can prove what the runtime actually wrote
    -- (its log, a checks report) instead of recomputing the workspace root —
    -- which `test_dir` would wipe.
    rt.test_paths = paths
    return rt
  end

  local saved_notify, saved_prompt = maki.session.notify, maki.session.prompt
  maki.session.notify = function() return true end
  maki.session.prompt = function() return true end

  -- 6a. A red check is an automatic retry, and the journal proves it.
  local red_record = {
    id = "T-20261128-0005e", status = "ready", title = "red checks",
    checks = { "true" }, branch = "metronome/e", worktree = "/tmp/wt-e",
  }
  local red_notes = {}
  local rt_red = runtime_deps({ max_attempts = 3, backoff_base_secs = 30 },
    red_record, red_notes, {})
  rt_red.submit({ intention = "x", fast = false }, { session = "S1" })
  rt_red.run_pending()
  eq(red_record.status, "failed", "the red check fails the turn")
  eq(red_record.failure and red_record.failure.cause, "checks_failed",
    "a red check is a typed checks_failed failure")
  local red_result = type(rt_red.last_background) == "table"
    and type(rt_red.last_background.results) == "table"
    and rt_red.last_background.results[1] or nil
  eq(red_result and red_result.decision and red_result.decision.action, "auto_retry",
    "a red check is retried automatically, not escalated")
  eq(red_result and red_result.retrying, true, "the task says it is being retried")
  local retry_note
  for _, event in ipairs(red_notes) do
    if tostring(event.text or ""):find("automatic retry:", 1, true) then
      retry_note = event
    end
  end
  eq(type(retry_note), "table", "the automatic retry appends a journal note")
  eq(retry_note and retry_note.kind, "note", "the retry trace is a note event")
  eq(retry_note and retry_note.task_id, "T-20261128-0005e",
    "the retry note names the task id")
  has(tostring(retry_note and retry_note.text), "cause=checks_failed",
    "the retry note names the typed cause")
  has(tostring(retry_note and retry_note.text), "attempt=1/3",
    "the retry note names the attempt number")
  has(tostring(retry_note and retry_note.text), "delay=30s",
    "the retry note names the delay")
  eq(red_record.branch, "metronome/e", "the retried task keeps its branch")

  -- 6b. q1: on a red gate the checks are re-run once in a separate environment
  --     against the SAME edited tree, so a false red (flaky check, concurrent
  --     run) never spends a model turn and the turn's commit is never silently
  --     discarded before the re-run. The rollback only happens once the red is
  --     confirmed (6c).
  local flaky_verifies = {}
  local flaky_report_paths = {}
  local flaky_rollbacks = {}
  local flaky_record = {
    id = "T-20261128-0005f", status = "ready", title = "flaky checks",
    checks = { "true" }, branch = "metronome/f", worktree = "/tmp/wt-f",
  }
  local flaky_notes = {}
  local rt_flaky = runtime_deps({ max_attempts = 3, backoff_base_secs = 30 },
    flaky_record, flaky_notes, {
      implement = {
        run = function()
          return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "abc" }
        end,
        read_sheet = function() return {} end,
      },
      verifier = {
        verify = function(opts)
          flaky_verifies[#flaky_verifies + 1] = opts
          local result
          if #flaky_verifies == 1 then
            result = { ok = false, error = "check failed: bash tests/run-lua.sh (exit 1)" }
          else
            result = { ok = true, results = {} }
          end
          -- Mirror checks.verify: the report lands under opts.root and the
          -- result carries the path actually written.
          result.report_path = checks_mod().write_report(opts.root, opts.task_id, result, {})
          -- Capture the path as written: the runtime later repoints the shared
          -- result table at the canonical report on a green re-run.
          flaky_report_paths[#flaky_report_paths + 1] = result.report_path
          return result
        end,
        rollback = function(opts)
          flaky_rollbacks[#flaky_rollbacks + 1] = { opts = opts, after = #flaky_verifies }
          return { ok = true, checkpoint = "cp-f", sha = "sha-f" }
        end,
        write_report = function(root, task_id, result, opts)
          return checks_mod().write_report(root, task_id, result, opts)
        end,
      },
    })
  rt_flaky.submit({ intention = "x", fast = false }, { session = "S1" })
  rt_flaky.run_pending()
  eq(#flaky_verifies, 2, "a red check is re-run exactly once")
  eq(#flaky_rollbacks, 0,
    "a false red never rolls the worktree back: the re-run must see the edited tree")
  local rerun = flaky_verifies[2] or {}
  local first = flaky_verifies[1] or {}
  eq(tostring(rerun.worktree), tostring(first.worktree),
    "the re-run runs against the same edited tree that just failed")
  eq(rerun.rollback, false, "the re-run leaves the edited tree in place")
  eq(tostring(rerun.root) ~= tostring(first.root), true,
    "the re-run runs in a separate environment")
  has(tostring(rerun.root), "T-20261128-0005f",
    "the re-run root is named after the task, so concurrent re-runs never share it")
  eq(flaky_record.status ~= "failed", true,
    "a false red does not fail the task")
  local false_red_note
  for _, event in ipairs(flaky_notes) do
    if tostring(event.text or ""):find("false one", 1, true) then
      false_red_note = event
    end
  end
  eq(type(false_red_note), "table", "the false red is journaled")
  eq(false_red_note and false_red_note.task_id, "T-20261128-0005f",
    "the false-red note names the task")
  has(tostring(false_red_note and false_red_note.text), "edited tree",
    "the false-red note says the re-run saw the edited tree")
  -- The re-run reported under its isolated root, not the canonical one: the
  -- verdict the rest of the run reads is paths.root/checks/<task>.json, and it
  -- must be green now. A red canonical file would refuse the deploy and
  -- contradict the reviewer's 'continuing' evidence.
  local canonical_root = tostring(first.root or "")
  local rerun_path = tostring(flaky_report_paths[2] or "")
  eq(canonical_root ~= "" and rerun_path ~= "", true,
    "the re-run returns the report_path contract, not a bare ok")
  eq(rerun_path:find("checks-rerun", 1, true) ~= nil, true,
    "the isolated re-run writes its report under its per-task root")
  local canonical_path = maki.fs.joinpath(canonical_root, "checks",
    "T-20261128-0005f.json")
  eq(maki.fs.metadata(canonical_path) ~= nil, true,
    "the canonical checks report is written at paths.root")
  local decoded = maki.json.decode(maki.fs.read(canonical_path) or "")
  eq(type(decoded) == "table" and decoded.ok, true,
    "the canonical report is green after the false red, not the stale red payload")

  -- 6c. A red that stays red: the implementer is relaunched with the checks
  --     report as feedback (q1), never a bare re-run of the same red gate.
  local stuck_verifies = 0
  local stuck_feedback = nil
  local stuck_record = {
    id = "T-20261128-0005e1", status = "ready", title = "stuck checks",
    checks = { "true" }, branch = "metronome/g", worktree = "/tmp/wt-g",
  }
  local stuck_notes = {}
  local stuck_deferred = {}
  local stuck_rollbacks = {}
  local rt_stuck = runtime_deps({ max_attempts = 3, backoff_base_secs = 30 },
    stuck_record, stuck_notes, {
      deferred = stuck_deferred,
      implement = {
        run = function(opts)
          if opts.feedback and #opts.feedback > 0 then
            stuck_feedback = opts.feedback[1].message
          end
          return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "abc" }
        end,
        read_sheet = function() return {} end,
      },
      verifier = {
        verify = function()
          stuck_verifies = stuck_verifies + 1
          return { ok = false, error = "check failed: bash tests/run-lua.sh (exit 1)" }
        end,
        rollback = function(opts)
          stuck_rollbacks[#stuck_rollbacks + 1] = { opts = opts, after = stuck_verifies }
          return { ok = true, checkpoint = "cp-g", sha = "sha-g" }
        end,
        write_report = function() end,
      },
    })
  rt_stuck.submit({ intention = "x", fast = false }, { session = "S1" })
  rt_stuck.run_pending()
  eq(stuck_record.status, "failed", "a red that stays red fails the turn")
  eq(stuck_verifies, 2, "the gate is re-run exactly once before the retry")
  eq(#stuck_rollbacks, 1,
    "a confirmed red is rolled back to its checkpoint once, before the relaunch")
  eq(stuck_rollbacks[1] and stuck_rollbacks[1].after, 2,
    "the rollback happens only after the re-run confirmed the red, never before it")
  eq(#stuck_deferred, 1, "the red check schedules one automatic retry")
  eq(stuck_deferred[1] and stuck_deferred[1].ms, 30000,
    "the automatic retry waits the policy's backoff")
  stuck_deferred[1].fn()
  rt_stuck.run_pending()
  eq(type(stuck_feedback), "string", "the retried implementer gets the checks report")
  has(tostring(stuck_feedback), "tests/run-lua.sh",
    "the feedback names the failing check command")

  -- 6d. A review escalation is an automatic retry too, and that retry grants
  --     the fresh review round budget its remedy requires: retrying with the
  --     counter already spent would escalate again on the very first round and
  --     burn every attempt for nothing.
  local escalation_record = {
    id = "T-20261128-0005c1", status = "ready", title = "review escalated",
    checks = { "true" }, branch = "metronome/h", worktree = "/tmp/wt-h",
    review = { round = 3, max_rounds = 3, commit_sha = "abcdef1",
      findings = { { severity = "blocking", message = "still broken" } } },
  }
  local escalation_notes = {}
  local escalation_deferred = {}
  local rt_escalation = runtime_deps({ max_attempts = 3, backoff_base_secs = 30 },
    escalation_record, escalation_notes, {
      deferred = escalation_deferred,
      -- The turn has to reach the review phase: the earlier steps succeed, the
      -- review is what escalates.
      implement = {
        run = function()
          return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "abc" }
        end,
        read_sheet = function() return {} end,
      },
      verifier = {
        verify = function() return { ok = true } end,
        write_report = function() end,
      },
      review = {
        review = function()
          return { ok = false, escalated = true, round = 3 }
        end,
      },
    })
  rt_escalation.submit({ intention = "x", fast = false }, { session = "S1" })
  rt_escalation.run_pending()
  eq(escalation_record.failure and escalation_record.failure.cause, "review_escalated",
    "a review escalation is a typed review_escalated failure")
  eq(#escalation_deferred, 1, "a review escalation schedules one automatic retry")
  local escalation_retry_note
  for _, event in ipairs(escalation_notes) do
    if tostring(event.text or ""):find("automatic retry:", 1, true)
      and tostring(event.text or ""):find("cause=review_escalated", 1, true) then
      escalation_retry_note = event
    end
  end
  eq(type(escalation_retry_note), "table", "the review retry is journaled")
  eq(escalation_retry_note and escalation_retry_note.task_id, "T-20261128-0005c1",
    "the review retry note names the task")
  -- Run the deferred retry: the review budget is reset before the task crosses
  -- back to `running`, in the same gesture as a human relaunch.
  escalation_deferred[1].fn()
  eq(escalation_record.review and escalation_record.review.round, 0,
    "the automatic review retry grants a fresh review round budget")
  eq(escalation_record.review and escalation_record.review.max_rounds, 3,
    "the automatic review retry keeps the configured review budget")
  local reset_note
  for _, event in ipairs(escalation_notes) do
    if tostring(event.text or ""):find("review.round 3 -> 0", 1, true) then
      reset_note = event
    end
  end
  eq(type(reset_note), "table", "the review budget reset is journaled")
  eq(reset_note and reset_note.task_id, "T-20261128-0005c1",
    "the reset note names the task")

  -- 6e. A checks *infrastructure* error is not a red. When checks.verify
  --     returns no verdict (a mkdir failure, an invalid check entry, a job
  --     start error) the isolated re-run cannot confirm anything, so the
  --     worktree is never rolled back: the implementer's already-committed turn
  --     survives, the incident is journaled, and the task is still retried.
  local infra_verifies = 0
  local infra_rollbacks = 0
  local infra_record = {
    id = "T-20261128-0005a1", status = "ready", title = "checks infra",
    checks = { "true" }, branch = "metronome/i", worktree = "/tmp/wt-i",
  }
  local infra_notes = {}
  local infra_deferred = {}
  local rt_infra = runtime_deps({ max_attempts = 3, backoff_base_secs = 30 },
    infra_record, infra_notes, {
      deferred = infra_deferred,
      implement = {
        run = function()
          return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "abc" }
        end,
        read_sheet = function() return {} end,
      },
      verifier = {
        verify = function()
          infra_verifies = infra_verifies + 1
          -- The infrastructure failed before any check could run: no verdict.
          return nil, "cannot run the checks: cannot create checks/T-20261128-0005a1.json"
        end,
        rollback = function()
          infra_rollbacks = infra_rollbacks + 1
          return { ok = true, checkpoint = "cp-i", sha = "sha-i" }
        end,
        write_report = function() end,
      },
    })
  rt_infra.submit({ intention = "x", fast = false }, { session = "S1" })
  rt_infra.run_pending()
  eq(infra_record.status, "failed", "a checks infrastructure error still fails the turn")
  eq(infra_rollbacks, 0,
    "no red was confirmed: a checks infrastructure error never rolls the worktree back")
  eq(infra_verifies, 1, "a nil verdict is not re-run: there is no red to explore")
  local infra_note
  for _, event in ipairs(infra_notes) do
    if tostring(event.text or ""):find("infrastructure error", 1, true) then
      infra_note = event
    end
  end
  eq(type(infra_note), "table", "the checks infrastructure error is journaled")
  eq(infra_note and infra_note.task_id, "T-20261128-0005a1",
    "the incident note names the task")
  has(tostring(infra_note and infra_note.text), "left as committed",
    "the incident note records that the committed turn was preserved")
  has(tostring(infra_record.failure_reason or ""), "no verdict",
    "the failure message says no verdict was obtained")
  eq(#infra_deferred, 1,
    "a checks infrastructure error still schedules one bounded retry")

  -- 6f. A journal that refuses the retry note is never reported as journaled:
  --     state.append signals a refusal by returning nil plus an error (it does
  --     not raise), so the runtime must inspect the returned state. A refused
  --     trace is logged as lost, and the bounded retry still runs.
  local refused_verifies = 0
  local refused_record = {
    id = "T-20261128-0005a2", status = "ready", title = "refused journal",
    checks = { "true" }, branch = "metronome/r", worktree = "/tmp/wt-r",
  }
  local refused_notes = {}
  local refused_deferred = {}
  local refused_state = mem_state(refused_record, refused_notes)
  refused_state.append = function() return nil, "journal is read-only" end
  local rt_refused = runtime_deps({ max_attempts = 3, backoff_base_secs = 30 },
    refused_record, refused_notes, {
      state = refused_state,
      deferred = refused_deferred,
      implement = {
        run = function()
          return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "abc" }
        end,
        read_sheet = function() return {} end,
      },
      verifier = {
        verify = function()
          refused_verifies = refused_verifies + 1
          return { ok = false, error = "check failed: bash tests/run-lua.sh (exit 1)" }
        end,
        rollback = function() return { ok = true, checkpoint = "cp-r", sha = "sha-r" } end,
        write_report = function() end,
      },
    })
  rt_refused.submit({ intention = "x", fast = false }, { session = "S1" })
  rt_refused.run_pending()
  eq(refused_record.status, "failed", "the red check still fails the turn")
  eq(#refused_deferred, 1, "the retry is scheduled even when the note is refused")
  eq(#refused_notes, 0, "the refusing journal took no note")
  local refused_log = maki.fs.read(maki.fs.joinpath(
    rt_refused.test_paths.root, "runtime.log")) or ""
  has(refused_log, "automatic retry of T-20261128-0005a2 could not be journaled",
    "a refused retry note is reported as lost, never as journaled")

  maki.session.notify = saved_notify
  maki.session.prompt = saved_prompt
end
