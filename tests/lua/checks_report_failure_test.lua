-- Tests for the red half of checks.write_report (T-20261128-0020).
--
-- A failing check is exactly the moment a report matters: the failure message
-- tells the operator to read `checks/<task>.json`, so that file must exist even
-- when the verdict is red. These tests run a real `sh` command that exits
-- non-zero and prints known lines, then prove the report on disk carries the
-- command, the exit code, the output and a one-line cause -- the same shape the
-- green report uses, with `ok=false`.
--
-- The second half is the runtime's ordering (T-20261128-0021): a red verify and
-- a red post-merge epic check must write the report *before* the failure is
-- returned, so the path the failure cites can be opened, and the journaled
-- reason and the rendered remedy name that same path.

return function()
  local checks = load_module("checks")

  local base = test_dir("checks-report-failure")
  local work = maki.fs.joinpath(base, "work")
  maki.fs.mkdir(work, { parents = true })

  local FAIL_CMD = "printf 'known stdout\\n'; printf 'known stderr\\n' >&2; exit 7"

  -- A red verdict written through the single writer ---------------------------

  local red, rerr = checks.verify({
    checks = { FAIL_CMD },
    worktree = work,
    rollback = false,
  })
  eq(rerr, nil, "red verify has no error: " .. tostring(rerr))
  eq(red and red.ok, false, "red verify is not ok")
  eq(red and red.failed[1] and red.failed[1].code, 7, "red verify keeps exit code 7")

  local task_id = "T-20261128-red01"
  local now = "2026-11-28T00:00:00Z"
  local path, werr = checks.write_report(base, task_id, red, { now = now })
  eq(werr, nil, "red write_report has no error: " .. tostring(werr))

  local expected = maki.fs.joinpath(base, "checks", task_id .. ".json")
  eq(path, expected, "red report path is checks/<task>.json")
  eq(type(path), "string", "red write_report returns a path")
  eq(path:sub(1, 1), "/", "red report path is absolute")
  eq(maki.fs.read(path) ~= nil, true, "the red report exists at the returned path")

  local text = maki.fs.read(path)
  eq(type(text), "string", "red report file is readable")
  local decoded_ok, decoded = pcall(maki.json.decode, text)
  eq(decoded_ok, true, "red report is valid JSON")
  eq(decoded and decoded.ok, false, "red report records ok=false")
  eq(decoded and decoded.at, now, "red report honours the injected clock")
  eq(decoded and decoded.task_id, task_id, "red report records the task id")
  eq(decoded and decoded.ran, 1, "red report records how many checks ran")
  eq(decoded and type(decoded.results), "table", "red report embeds the results")
  eq(decoded and type(decoded.failed), "table", "red report embeds the failed entries")
  eq(decoded and #decoded.failed, 1, "red report has one failed entry")
  eq(decoded and decoded.path, path, "red report cites its own absolute path")

  local entry = decoded and decoded.results and decoded.results[1]
  eq(entry and entry.command, FAIL_CMD, "red report keeps the command verbatim")
  eq(entry and entry.code, 7, "red report keeps the non-zero exit code")
  has(entry and entry.stdout, "known stdout", "red report keeps the command stdout")
  has(entry and entry.stderr, "known stderr", "red report keeps the command stderr")

  eq(type(decoded and decoded.cause), "string", "red report has a cause string")
  eq(decoded and decoded.cause ~= "", true, "red report cause is not empty")
  eq(decoded and decoded.cause:find("\n", 1, true), nil, "red report cause is one line")
  has(decoded and decoded.cause, FAIL_CMD, "red report cause names the failing command")

  -- A result with no `ok` at all is a red verdict, and its error is the cause.

  local bare_id = "T-20261128-red02"
  local bare_path, berr = checks.write_report(base, bare_id,
    { error = "checks failed early", ran = 0, results = {} },
    { now = now })
  eq(berr, nil, "bare write_report has no error: " .. tostring(berr))
  eq(bare_path, maki.fs.joinpath(base, "checks", bare_id .. ".json"),
    "bare report path is checks/<task>.json")
  local bare_ok, bare = pcall(maki.json.decode, maki.fs.read(bare_path))
  eq(bare_ok, true, "bare report is valid JSON")
  eq(bare and bare.ok, false, "a result without ok is written as ok=false")
  eq(bare and bare.cause, "checks failed early", "a result error becomes the cause")
  eq(bare and bare.path, bare_path, "bare report cites its own absolute path")

  -- Failure to write is reported, and no report is left behind.

  local nil_path, nil_err = checks.write_report(nil, task_id, red, { now = now })
  eq(nil_path, nil, "write_report without a root returns nil")
  eq(nil_err, "write_report needs a root", "write_report says it needs a root")

  local blocked = maki.fs.joinpath(base, "blocked")
  maki.fs.mkdir(blocked, { parents = true })
  maki.fs.write(maki.fs.joinpath(blocked, "checks"), "not a directory\n")
  local blocked_path, blocked_err = checks.write_report(blocked, task_id, red, { now = now })
  eq(blocked_path, nil, "write_report with an unusable checks dir returns nil")
  eq(type(blocked_err), "string", "write_report explains the write failure")
  eq(maki.fs.read(maki.fs.joinpath(blocked, "checks", task_id .. ".json")), nil,
    "write_report leaves no report when it cannot write")

  local file_root = maki.fs.joinpath(base, "not-a-root")
  maki.fs.write(file_root, "file, not a directory\n")
  local file_path, file_err = checks.write_report(file_root, task_id, red, { now = now })
  eq(file_path, nil, "write_report with a file root returns nil")
  eq(type(file_err), "string", "write_report explains the unusable root")

  maki.fs.rm(base, { recursive = true })

  -- The runtime writes the report before returning a red verdict ---------------
  --
  -- Reproduced defect (T-20261128-001b): the verify branch returned immediately
  -- when the checks were red, *before* `checks.write_report`, so the failure
  -- message sent the operator to `checks/<task>.json` -- a file that did not
  -- exist. The runtime is driven through its scheduler with the real writer
  -- behind the fake checks module, so the path the failure cites can be opened.

  local runtime = load_module("runtime")
  local recover_mod = load_module("recover")

  local rt_root = mktmpdir("metronome-checks-report-runtime")
  local rt_config = maki.fs.joinpath(rt_root, "config.toml")
  maki.fs.write(rt_config, "[project]\nrepo = \"/tmp/repo\"\n")
  local rt_paths = {
    repo = "/tmp/repo",
    root = rt_root,
    tasks = maki.fs.joinpath(rt_root, "tasks"),
    worktrees = maki.fs.joinpath(rt_root, "worktrees"),
    runs = maki.fs.joinpath(rt_root, "runs"),
    prompts = maki.fs.joinpath(rt_root, "prompts"),
    config = rt_config,
  }

  local function fake_state(tasks)
    local api = { transitions = {}, events = {}, notes = {} }
    api.load = function()
      return { tasks = tasks }
    end
    api.transition = function(_, id, to, extra)
      local task = tasks[id]
      if not task then
        return nil, "unknown task: " .. tostring(id)
      end
      local event = {
        kind = "status",
        task_id = id,
        status = to,
        reason = type(extra) == "table" and extra.reason or nil,
      }
      api.transitions[#api.transitions + 1] = { id = id, status = to, extra = extra, event = event }
      api.events[#api.events + 1] = event
      task.status = to
      if type(extra) == "table" and extra.reason ~= nil then
        task.failure_reason = extra.reason
      end
      return task
    end
    api.set_fields = function(_, id, fields)
      local task = tasks[id]
      if not task then
        return nil, "unknown task: " .. tostring(id)
      end
      for key, value in pairs(fields or {}) do
        task[key] = value
      end
      api.events[#api.events + 1] = { kind = "field", task_id = id, fields = fields }
      return task
    end
    api.append = function(_, event)
      api.notes[#api.notes + 1] = event
      api.events[#api.events + 1] = event
      return { events = { event } }
    end
    api.can_transition = function()
      return true
    end
    return api
  end

  -- The reason the journal carries for the turn's failure: the runtime-written
  -- `status failed` event, or the `field` event it persists beside it.
  local function journal_reason(state)
    local found = nil
    for _, event in ipairs(state.events) do
      if event.kind == "status" and event.status == "failed" and type(event.reason) == "string" then
        found = event.reason
      elseif event.kind == "field" and type(event.fields) == "table"
        and type(event.fields.failure_reason) == "string" then
        found = event.fields.failure_reason
      end
    end
    return found
  end

  -- The report path must never enter the persisted failure.
  --
  -- `schemas/task.schema.json` pins `failure` with additionalProperties=false
  -- and state.lua's FAILURE_KEYS lists the same closed set, neither of which
  -- knows `checks_report`. The runtime persists the record through `set_fields`
  -- on the `already_failed` path, and that writes it verbatim -- unlike
  -- `state.transition`, which normalises it -- so an extra key there reaches
  -- the projection the project's own validator replays. The path travels in
  -- the failure message, the remedy and the journaled reason instead.
  local function assert_no_report_key(failure, label)
    eq(type(failure), "table", label .. ": a typed failure is persisted")
    eq(failure and failure.checks_report, nil,
      label .. ": the report path stays out of the persisted failure")
  end

  -- Every `failure` object the turn wrote into the journal, whatever event
  -- carried it, so a path leaked through `set_fields` cannot hide.
  local function assert_journal_failures_clean(state, label)
    for _, event in ipairs(state.events) do
      if event.kind == "status" and type(event.failure) == "table" then
        assert_no_report_key(event.failure, label .. " (status event)")
      elseif event.kind == "field" and type(event.fields) == "table"
        and type(event.fields.failure) == "table" then
        assert_no_report_key(event.fields.failure, label .. " (field event)")
      end
    end
  end

  -- A runtime wired like the one the scheduler builds, with the real checks
  -- writer and a fake `verify` the case chooses.
  local function build(env)
    return runtime.new({
      config = {
        load = function()
          return {
            project = { repo = "/tmp/repo", base_ref = "main" },
            checks = { default = { "true" }, timeout_secs = 10 },
            merge = { method = "squash", auto_merge = true },
            review = { max_rounds = 3 },
            deploy = { auto_deploy = false },
          }
        end,
      },
      roles = { session_opts = function() return {} end },
      recover = recover_mod,
      state = env.state,
      implement = {
        run = function()
          return { ok = true, ctx = { worktree = "/tmp/wt", branch = "b" }, sha = "s1" }
        end,
        read_sheet = function() return {} end,
      },
      checks = env.checks,
      engine = { converge = function() return { ok = true } end },
      review = { review = function() return { ok = true, approved = true, sha = "s1" } end },
      git = { pr_open = function() return { number = 1, url = "u", state = "open" } end },
      merge = env.merge or { run = function() return { ok = true } end },
      deploy = { run = function() return { ok = true } end },
      pipeline = {
        tick = function(opts)
          opts.dispatch({ id = env.task_id })
          return { ok = true, started = { env.task_id } }
        end,
      },
      paths = function() return rt_paths end,
      spawn = function(fn) return fn() end,
      wait_turn_end = false,
      runner = { run = function() return { ok = true } end },
      qualify = {
        run = function()
          return { ok = true, tasks = { { title = "t", files = { "f" }, checks = { "true" } } } }
        end,
        next_id = function() return "T1" end,
        apply = function() return { ok = true, tasks = {} } end,
      },
      questions = { round = function() return { questions = {} } end, answer = function() return {} end },
      analyze = { gate = function() return { ok = true } end },
      calibrate = {}, fence = {}, mode = {},
    })
  end

  local function drive(env)
    local rt = build(env)
    if not rt then
      fail("the runtime could not be built for the checks-report case")
      return nil
    end
    rt.submit({ intention = "x", fast = false }, { session = "S1" })
    rt.run_pending()
    local drain = rt.last_background
    return type(drain) == "table" and drain.results and drain.results[1] or nil
  end

  -- (a) A red verify writes the report before the failure, and cites it -------
  do
    local verify_id = "T-20261128-verifyred"
    local tasks = {
      [verify_id] = { id = verify_id, status = "ready", title = "t", checks = { "false" } },
    }
    local state = fake_state(tasks)
    local env = {
      state = state,
      task_id = verify_id,
      checks = {
        verify = function()
          return {
            ok = false,
            ran = 1,
            results = {
              { command = "false", code = 1, ok = false, stdout = "", stderr = "boom" },
            },
            failed = {
              { command = "false", code = 1, ok = false, stdout = "", stderr = "boom" },
            },
          }
        end,
        write_report = checks.write_report,
      },
    }
    local result = drive(env)
    eq(type(result), "table", "a red verify returns a result")

    local cited = maki.fs.joinpath(rt_root, "checks", verify_id .. ".json")
    eq(result and result.ok, false, "a red verify fails the task")
    eq(result and result.checks_report, cited, "the failure carries the report path")
    eq(maki.fs.read(cited) ~= nil, true, "the report exists at the cited path")
    has(result and result.error, "checks failed", "the failure keeps the checks failed wording")
    has(result and result.error, "read the checks report at " .. cited,
      "the failure cites the report's real path")
    eq(recover_mod.classify(result and result.error).cause, "checks_failed",
      "the failure still classifies as checks_failed")

    local decoded_ok, decoded = pcall(maki.json.decode, maki.fs.read(cited))
    eq(decoded_ok, true, "the failure report is valid JSON")
    eq(decoded and decoded.ok, false, "the failure report records ok=false")
    eq(decoded and decoded.path, cited, "the failure report cites its own path")
    eq(decoded and decoded.results and decoded.results[1] and decoded.results[1].code, 1,
      "the failure report keeps the non-zero exit code")

    local reason = journal_reason(state)
    has(reason, cited, "the journaled failure reason contains the report path")
    eq(tasks[verify_id].status, "failed", "the task is failed after a red verify")
    local failed_events = 0
    for _, event in ipairs(state.events) do
      if event.kind == "status" and event.status == "failed" then
        failed_events = failed_events + 1
      end
    end
    eq(failed_events, 1, "one turn writes exactly one failed transition")

    local rendered = recover_mod.describe(tasks[verify_id].failure)
    has(rendered, cited, "recover.describe renders the report path in the remedy")
    has(rendered, "read the checks report at", "the remedy points at the report")
    eq(rendered:find("read the checks report and fix the code", 1, true), nil,
      "the remedy is not the generic sentence")
    assert_no_report_key(tasks[verify_id].failure, "red verify")
    assert_journal_failures_clean(state, "red verify")
  end

  -- (a2) When the write itself fails, no path is cited -----------------------
  do
    local broken_id = "T-20261128-nowrite"
    local tasks = {
      [broken_id] = { id = broken_id, status = "ready", title = "t", checks = { "false" } },
    }
    local state = fake_state(tasks)
    local env = {
      state = state,
      task_id = broken_id,
      checks = {
        verify = function()
          return { ok = false, ran = 1, results = {}, failed = {} }
        end,
        write_report = function()
          return nil, "cannot create checks directory: EACCES"
        end,
      },
    }
    local result = drive(env)
    eq(result and result.ok, false, "an unwritable report still fails the task")
    eq(result and result.checks_report, nil, "no report path is cited when the write fails")
    has(result and result.error, "checks failed", "the failure keeps the checks failed wording")
    has(result and result.error, "could not be written",
      "the failure says the report could not be written")
    has(result and result.error, "EACCES", "the failure names the write error")
    eq(maki.fs.read(maki.fs.joinpath(rt_root, "checks", broken_id .. ".json")), nil,
      "no report is left behind when the write fails")

    -- The remedy must not send the operator to a report this branch just said
    -- it could not write: it points at the artefacts that still exist.
    local failure = tasks[broken_id].failure
    eq(type(failure), "table", "the write failure persists a typed failure")
    local rendered = recover_mod.describe(failure)
    has(rendered, "could not be written", "the remedy says the report could not be written")
    has(rendered, maki.fs.joinpath(rt_root, "state.jsonl"),
      "the remedy points at the journal instead")
    eq(rendered:find("read the checks report at", 1, true), nil,
      "the remedy never sends the operator to a report that was not written")
    eq(rendered:find("read the checks report and fix the code", 1, true), nil,
      "the remedy is not the generic sentence")
  end

  -- (b) A red post-merge epic check writes its report too --------------------
  do
    local epic_id = "T-20261128-epicred"
    local tasks = {
      [epic_id] = {
        id = epic_id,
        kind = "epic",
        status = "merged",
        title = "epic",
        branch = "metronome/epic/x",
        base_ref = "metronome/epic/x",
        pr = { number = 7, url = "u", state = "merged" },
        checks = { "false" },
      },
    }
    local state = fake_state(tasks)
    local env = {
      state = state,
      task_id = epic_id,
      checks = { verify = function() return { ok = true } end, write_report = checks.write_report },
      merge = {
        run = function() return { ok = true } end,
        verify_after_merge = function()
          return {
            ok = false,
            ran = 1,
            results = { { command = "false", code = 2, ok = false, stdout = "", stderr = "red" } },
            failed = { { command = "false", code = 2, ok = false, stdout = "", stderr = "red" } },
          }
        end,
      },
    }
    local result = drive(env)
    eq(type(result), "table", "a red post-merge check returns a result")

    local cited = maki.fs.joinpath(rt_root, "checks", epic_id .. ".json")
    eq(result and result.ok, false, "a red post-merge check fails the epic")
    eq(result and result.checks_report, cited, "the epic failure carries the report path")
    eq(maki.fs.read(cited) ~= nil, true, "the epic report exists at the cited path")
    has(result and result.error, "post-merge checks failed", "the epic failure says what happened")
    has(result and result.error, "read the checks report at " .. cited,
      "the epic failure cites the report's real path")

    local decoded_ok, decoded = pcall(maki.json.decode, maki.fs.read(cited))
    eq(decoded_ok, true, "the epic failure report is valid JSON")
    eq(decoded and decoded.ok, false, "the epic failure report records ok=false")
    eq(decoded and decoded.path, cited, "the epic failure report cites its own path")

    has(journal_reason(state), cited, "the epic journaled reason contains the report path")
    has(recover_mod.describe(tasks[epic_id].failure), cited,
      "recover.describe renders the epic report path")
    assert_no_report_key(tasks[epic_id].failure, "post-merge epic")
    assert_journal_failures_clean(state, "post-merge epic")
  end

  -- (c) The same on a first-time epic merge whose base lands red --------------
  --
  -- `merge.run` runs the post-merge checks itself and returns the red result
  -- without a conflict to reconcile; the epic runtime used to hand that result
  -- straight back, so no report was written and the cited path did not exist.
  do
    local fresh_id = "T-20261128-epicfresh"
    local tasks = {
      [fresh_id] = {
        id = fresh_id,
        kind = "epic",
        status = "ready",
        title = "epic",
        branch = "metronome/epic/fresh",
        base_ref = "main",
        checks = { "false" },
      },
    }
    local state = fake_state(tasks)
    local red_checks = {
      ok = false,
      ran = 1,
      results = { { command = "false", code = 3, ok = false, stdout = "", stderr = "red" } },
      failed = { { command = "false", code = 3, ok = false, stdout = "", stderr = "red" } },
    }
    local env = {
      state = state,
      task_id = fresh_id,
      checks = { verify = function() return { ok = true } end, write_report = checks.write_report },
      merge = {
        run = function()
          -- `merge.run` runs the checks and fails the task with a bare reason;
          -- the runtime must add the report path to the failure it records.
          state.transition(rt_root, fresh_id, "failed", { phase = "merge" })
          return {
            ok = false,
            error = "post-merge checks failed",
            checks = red_checks,
            merge = { method = "squash" },
          }
        end,
      },
    }
    local result = drive(env)
    eq(type(result), "table", "a red first-time epic merge returns a result")

    local cited = maki.fs.joinpath(rt_root, "checks", fresh_id .. ".json")
    eq(result and result.ok, false, "a red first-time epic merge fails the epic")
    eq(result and result.checks_report, cited,
      "the first-time epic failure carries the report path")
    eq(maki.fs.read(cited) ~= nil, true, "the first-time epic report exists at the cited path")
    has(result and result.error, "post-merge checks failed",
      "the first-time epic failure says what happened")
    has(result and result.error, "read the checks report at " .. cited,
      "the first-time epic failure cites the report's real path")

    local decoded_ok, decoded = pcall(maki.json.decode, maki.fs.read(cited))
    eq(decoded_ok, true, "the first-time epic report is valid JSON")
    eq(decoded and decoded.ok, false, "the first-time epic report records ok=false")
    eq(decoded and decoded.path, cited, "the first-time epic report cites its own path")
    eq(decoded and decoded.results and decoded.results[1] and decoded.results[1].code, 3,
      "the first-time epic report keeps the non-zero exit code")

    has(journal_reason(state), cited, "the first-time epic journaled reason contains the report path")
    has(recover_mod.describe(tasks[fresh_id].failure), cited,
      "recover.describe renders the first-time epic report path")
    -- This is the `already_failed` path: `merge.fail_task` moved the task, so
    -- the runtime persists the record through `set_fields`, which does not
    -- normalise it. The record must still be schema-clean.
    assert_no_report_key(tasks[fresh_id].failure, "first-time epic")
    assert_journal_failures_clean(state, "first-time epic")
  end

  -- (d) A stale failure_reason from an earlier failure is replaced ------------
  --
  -- `failure_reason` survives a resume, so a task that failed once for another
  -- cause still carries that line when its post-merge checks go red. Adopting
  -- it verbatim would journal a reason that names no report while the operator
  -- is told to read one: the runtime must re-derive it from the new failure.
  do
    local stale_id = "T-20261128-epicstale"
    local stale_reason = "network: the remote ref could not be fetched"
    local tasks = {
      [stale_id] = {
        id = stale_id,
        kind = "epic",
        status = "ready",
        title = "epic",
        branch = "metronome/epic/stale",
        base_ref = "main",
        checks = { "false" },
      },
    }
    local state = fake_state(tasks)
    local red_checks = {
      ok = false,
      ran = 1,
      results = { { command = "false", code = 4, ok = false, stdout = "", stderr = "red" } },
      failed = { { command = "false", code = 4, ok = false, stdout = "", stderr = "red" } },
    }
    local env = {
      state = state,
      task_id = stale_id,
      checks = { verify = function() return { ok = true } end, write_report = checks.write_report },
      merge = {
        run = function()
          -- An earlier failure left its reason on the task; the module fails it
          -- again without synthesizing a new one.
          state.transition(rt_root, stale_id, "failed", {
            phase = "merge",
            reason = stale_reason,
          })
          return {
            ok = false,
            error = "post-merge checks failed",
            checks = red_checks,
            merge = { method = "squash" },
          }
        end,
      },
    }
    local result = drive(env)
    eq(type(result), "table", "a red merge over a stale reason returns a result")

    local cited = maki.fs.joinpath(rt_root, "checks", stale_id .. ".json")
    eq(result and result.ok, false, "the epic is still failed")
    eq(result and result.checks_report, cited, "the failure carries the report path")
    eq(maki.fs.read(cited) ~= nil, true, "the report exists at the cited path")

    local reason = journal_reason(state)
    has(reason, cited, "the journaled reason names the report, not the stale cause")
    eq(reason and reason:find(stale_reason, 1, true), nil,
      "the stale failure_reason is not adopted verbatim")
    has(tasks[stale_id].failure_reason, cited,
      "the persisted failure_reason names the report too")
    assert_no_report_key(tasks[stale_id].failure, "stale-reason epic")
    assert_journal_failures_clean(state, "stale-reason epic")
    eq(tasks[stale_id].status, "failed", "the task stays failed")
  end

  rmtree(rt_root)
end
