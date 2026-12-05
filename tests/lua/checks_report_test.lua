-- Tests for the checks report (T-20261128-0002).
--
-- A red check that leaves no report is a failure nobody can read: the runtime
-- used to journal a generic "checks failed", and the durable file was written
-- only on green. These cases pin the contract:
--   * checks.verify writes <root>/checks/<task>.json on green AND on red and
--     returns the path it actually wrote,
--   * a red verdict carries an error naming that absolute path, the first
--     failing command, its exit code (or the timeout marker) and a bounded
--     excerpt of stdout/stderr,
--   * the runtime relays that error verbatim instead of a generic string.
--
-- The real `sh` commands run in a temporary worktree, so the proof is observed
-- rather than assumed.

return function()
  local checks = load_module("checks")
  local runtime = load_module("runtime")
  local recover_mod = load_module("recover")

  local base = test_dir("checks-report")
  local root = maki.fs.joinpath(base, "state")
  local work = maki.fs.joinpath(base, "work")
  maki.fs.mkdir(root, { parents = true })
  maki.fs.mkdir(work, { parents = true })

  local task_id = "T-20261128-0002"

  -- Green ---------------------------------------------------------------------

  local green = checks.verify({
    checks = { "true" },
    worktree = work,
    rollback = false,
    root = root,
    task_id = task_id,
  })
  eq(green and green.ok, true, "green verify is ok")
  local green_path = green and green.report_path
  eq(green_path, maki.fs.joinpath(root, "checks", task_id .. ".json"),
    "green verify returns the report it wrote")
  local green_text = maki.fs.read(green_path)
  eq(type(green_text), "string", "green verify wrote the report file")
  local green_ok, green_report = pcall(maki.json.decode, green_text or "")
  eq(green_ok, true, "green report is valid JSON")
  eq(green_report and green_report.ok, true, "green report records the green verdict")
  eq(green and green.error, nil, "green verify carries no error")

  -- Red -----------------------------------------------------------------------

  local red = checks.verify({
    checks = { "echo 'boom detail'; echo 'err detail' >&2; exit 7" },
    worktree = work,
    rollback = false,
    root = root,
    task_id = task_id,
  })
  eq(red and red.ok, false, "red verify is not ok")
  local red_path = red and red.report_path
  eq(red_path, maki.fs.joinpath(root, "checks", task_id .. ".json"),
    "red verify returns the report it wrote")
  local red_text = maki.fs.read(red_path)
  eq(type(red_text), "string", "red verify wrote the report file")
  local red_ok, red_report = pcall(maki.json.decode, red_text or "")
  eq(red_ok, true, "red report is valid JSON")
  eq(red_report and red_report.ok, false, "red report records the red verdict")

  local err = red and red.error
  eq(type(err), "string", "red verify carries an error string")
  eq(err ~= "", true, "the red error is not empty")
  has(err, red_path, "the red error names the absolute report path actually written")
  has(err, "echo 'boom detail'; echo 'err detail' >&2; exit 7",
    "the red error names the first failing command")
  has(err, "7", "the red error names the exit code")
  has(err, "boom detail", "the red error carries a stdout excerpt")
  has(err, "err detail", "the red error carries a stderr excerpt")
  eq(err:find("checks failed", 1, true), nil, "the red error is not the generic text")

  -- A noisy check is excerpted, not dumped whole into the failure reason.
  local noisy = checks.verify({
    checks = { "printf 'x%.0s' $(seq 1 2000); exit 2" },
    worktree = work,
    rollback = false,
    root = root,
    task_id = task_id,
  })
  eq(noisy and noisy.ok, false, "the noisy verify is red")
  has(noisy and noisy.error, "truncated", "the noisy excerpt is marked as truncated")
  eq(type(noisy and noisy.error), "string", "the noisy failure reason is a string")
  eq((noisy and #noisy.error or 0) < 2000, true, "the noisy failure reason stays bounded")

  -- Timeout -------------------------------------------------------------------

  local slow = checks.verify({
    checks = { "sleep 5" },
    worktree = work,
    rollback = false,
    root = root,
    task_id = task_id,
    timeout_ms = 200,
  })
  eq(slow and slow.ok, false, "a timed out check is red")
  has(slow and slow.error, "timed out", "the timeout is named in the failure message")
  eq(type(slow and slow.report_path), "string", "a timed out check still writes a report")

  -- The runtime relays the error verbatim --------------------------------------

  local state_root = maki.fs.joinpath(base, "runtime-state")
  maki.fs.mkdir(state_root, { parents = true })
  local config = maki.fs.joinpath(base, "config.toml")
  maki.fs.write(config, "[project]\nrepo = \"/tmp/repo\"\n")
  local paths = {
    repo = "/tmp/repo",
    root = state_root,
    tasks = maki.fs.joinpath(base, "tasks"),
    worktrees = maki.fs.joinpath(base, "worktrees"),
    runs = maki.fs.joinpath(base, "runs"),
    prompts = maki.fs.joinpath(base, "prompts"),
    config = config,
  }

  local tasks = {
    T1 = {
      id = "T1",
      status = "ready",
      title = "t",
      checks = { "echo 'runtime boom'; exit 9" },
    },
  }
  local api = { events = {} }
  api.load = function()
    return { tasks = tasks }
  end
  api.transition = function(_, id, to, extra)
    api.events[#api.events + 1] = {
      kind = "status",
      status = to,
      reason = type(extra) == "table" and extra.reason or nil,
    }
    tasks[id].status = to
    if type(extra) == "table" and extra.reason ~= nil then
      tasks[id].failure_reason = extra.reason
    end
    return tasks[id]
  end
  api.set_fields = function(_, id, fields)
    for key, value in pairs(fields or {}) do
      tasks[id][key] = value
    end
    return tasks[id]
  end
  api.append = function(_, event)
    api.events[#api.events + 1] = event
    return { events = { event } }
  end
  api.can_transition = function()
    return true
  end

  local rt = runtime.new({
    config = {
      load = function()
        return {
          project = { repo = "/tmp/repo", base_ref = "main" },
          checks = { default = { "true" }, timeout_secs = 10 },
          merge = { method = "squash", auto_merge = false },
          review = { max_rounds = 3 },
          deploy = { auto_deploy = false },
        }
      end,
    },
    roles = {
      session_opts = function()
        return { system = "", model_spec = "test/model", thinking = "low", tools = {} }
      end,
    },
    recover = recover_mod,
    state = api,
    implement = {
      run = function()
        return { ok = true, ctx = { worktree = work, branch = "b" }, sha = "s1" }
      end,
      read_sheet = function()
        return {}
      end,
    },
    checks = checks,
    engine = { converge = function() return { ok = true } end },
    review = { review = function() return { ok = true, approved = true, sha = "s1" } end },
    git = {
      pr_open = function()
        return { number = 1, url = "u", state = "open" }
      end,
    },
    merge = { run = function() return { ok = true } end },
    deploy = { run = function() return { ok = true } end },
    pipeline = {
      tick = (function()
        local calls = 0
        return function(opts)
          calls = calls + 1
          if calls == 1 then
            opts.dispatch({ id = "T1" })
            return { ok = true, started = { "T1" } }
          end
          return { ok = true, started = {} }
        end
      end)(),
    },
    paths = function()
      return paths
    end,
    spawn = function(fn)
      return fn()
    end,
    async = nil,
    wait_turn_end = false,
    runner = { run = function() return { ok = true } end },
    qualify = {
      run = function()
        return { ok = true, tasks = { { title = "t", files = { "f" }, checks = { "true" } } } }
      end,
      next_id = function() return "T1" end,
      apply = function()
        return { ok = true, tasks = { { id = "T1", title = "t" } } }
      end,
    },
    questions = { round = function() return { questions = {} } end, answer = function() return {} end },
    analyze = { gate = function() return { ok = true } end },
    calibrate = {}, fence = {}, mode = {},
  })

  eq(rt ~= nil, true, "the runtime could be built")
  rt.submit({ intention = "x", fast = false }, { session = "S1" })
  rt.run_pending()

  local reason = nil
  for _, event in ipairs(api.events) do
    if event.kind == "status" and event.status == "failed" and type(event.reason) == "string" then
      reason = event.reason
    end
  end
  reason = reason or tasks.T1.failure_reason
  eq(type(reason), "string", "the runtime journals a failure reason")
  has(reason or "", "runtime boom", "the runtime relays the command's output")
  has(reason or "", "9", "the runtime relays the exit code")
  -- The journal reason is bounded by the failure policy, so the tail of the
  -- path may be cut; the `report:` line proves verify's message was relayed
  -- (the generic "checks failed" carries no such line).
  has(reason or "", "report: ", "the runtime relays the report pointer")
  eq((reason or ""):find("checks failed", 1, true), nil,
    "the runtime no longer journalizes the generic 'checks failed'")
end
