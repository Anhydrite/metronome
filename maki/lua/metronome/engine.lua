-- The portable engine, as the plugin sees it.
--
-- Which task starts, whether a turn converged, what its checks said: those are
-- the `metronome` binary's decisions (engine/, Rust). The plugin asks and draws;
-- it never re-derives them. This module is the one place that runs the binary,
-- so every command shape lives in one file, and every function returns
-- `(value, err)` and never raises: a viewer that dies on a missing binary cannot
-- say what is missing.

local M = {}

M.NAME = "metronome"

-- Where the binary comes from: what the caller named, then METRONOME_ENGINE,
-- then the engine's own debug build in the checkout -- which is what a
-- contributor has before installing anything -- and finally `metronome` on PATH.
function M.binary(opts)
  opts = opts or {}
  if opts.binary and opts.binary ~= "" then
    return opts.binary
  end
  local from_env = maki.uv.os_getenv("METRONOME_ENGINE")
  if from_env and from_env ~= "" then
    return from_env
  end
  if opts.cwd then
    local local_build = maki.fs.joinpath(opts.cwd, "engine", "target", "debug", "metronome")
    if maki.fs.metadata(local_build) then
      return local_build
    end
  end
  return M.NAME
end

local function first_line(text)
  for line in (text or ""):gmatch("[^\n]+") do
    local trimmed = line:gsub("%s+$", "")
    if trimmed:match("%S") then
      return trimmed
    end
  end
  return nil
end

-- Run the binary. `tail` is the harness's maximum: `board --json` is a document a
-- caller parses, not a diagnostic, and maki caps what it hands back at 1024
-- lines. A plan larger than that answers "nothing a reader can parse" below,
-- which names the read instead of pretending the board was empty.
local function run(argv, opts)
  opts = opts or {}
  local job_opts = {
    cwd = opts.cwd,
    tail = opts.tail or 1024,
  }
  local ok_start, job, err = pcall(maki.fn.jobstart, argv, job_opts)
  if not ok_start then
    err = job
    job = nil
  end
  if not job and tostring(err):find("no active task", 1, true) then
    job_opts.scope = "plugin"
    local ok_retry, retry_job, retry_err = pcall(maki.fn.jobstart, argv, job_opts)
    if ok_retry then
      job, err = retry_job, retry_err
    else
      job, err = nil, retry_job
    end
  end
  if not job then
    return nil, "cannot start " .. table.concat(argv, " ") .. ": " .. tostring(err)
  end
  local result, werr = maki.fn.jobwait(job, opts.timeout_ms or 30000)
  if not result then
    return nil, "the engine did not finish: " .. tostring(werr)
  end
  return {
    code = result.exit_code,
    stdout = result.stdout or "",
    stderr = result.stderr or "",
    ok = result.exit_code == 0,
    command = table.concat(argv, " "),
  }
end

M.run = run

-- A refusal is reported with the command and the line the engine printed: the
-- engine names its own finding, and inventing a second message here would hide
-- it behind a paraphrase.
local function refusal(what, result)
  return what .. " refused: " .. (first_line(result.stdout) or first_line(result.stderr) or "no output")
end

local function append_flags(argv, opts)
  if opts.plan then
    argv[#argv + 1] = "--plan"
    argv[#argv + 1] = opts.plan
  end
  if opts.state_dir then
    argv[#argv + 1] = "--state-dir"
    argv[#argv + 1] = opts.state_dir
  end
  return argv
end

-- The board: every task of the plan, with the phase its annex reports. Read, not
-- decided -- `metronome board --json` is the whole contract.
function M.board(opts)
  opts = opts or {}
  local argv = append_flags({ M.binary(opts), "board", "--json" }, opts)
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  if not result.ok then
    return nil, refusal("board", result)
  end
  local decoded, decode_err = maki.json.decode(result.stdout)
  if type(decoded) ~= "table" then
    return nil, "board printed nothing a reader can parse: " .. tostring(decode_err)
  end
  return decoded
end

-- One row by task id, or nil and a reason: a viewer asking for a task the plan
-- does not have deserves a name, not an empty table.
function M.row(board, task)
  for _, row in ipairs((board or {}).rows or {}) do
    if row.task == task then
      return row
    end
  end
  return nil, "no task " .. tostring(task) .. " on the board"
end

local function is_non_empty(value)
  return type(value) == "string" and value:match("%S") ~= nil
end

-- One task's annex: the durable record the engine's turn wrapper writes, with
-- the typed failure it left behind when the turn failed. Read, not derived --
-- the engine classified the failure, parsed any announced window and planned
-- `next_attempt_at`; the plugin only reads what the file says.
function M.annex(task, opts)
  opts = opts or {}
  if not is_non_empty(opts.state_dir) then
    return nil, "annex needs a state dir to read"
  end
  local path = maki.fs.joinpath(opts.state_dir, "agents", tostring(task) .. ".json")
  local text = maki.fs.read(path)
  if type(text) ~= "string" then
    return nil, "no annex at " .. path
  end
  local decoded, decode_err = maki.json.decode(text)
  if type(decoded) ~= "table" then
    return nil, "annex is not JSON: " .. tostring(decode_err)
  end
  return decoded
end

-- The typed failure the annex carries, shaped for display. `failure` is the
-- closed cause the engine wrote; `progress` is the message it recorded; and
-- `next_attempt_at` is the engine's own retry deadline, in unix seconds. The
-- plugin never classifies the message and never computes the wait: it shows
-- what the engine decided.
function M.failure(task, opts)
  local annex, err = M.annex(task, opts)
  if not annex then
    return nil, err
  end
  if not is_non_empty(annex.failure) then
    return nil, "the annex for " .. tostring(task) .. " carries no typed failure"
  end
  return {
    cause = annex.failure,
    message = is_non_empty(annex.progress) and annex.progress or nil,
    attempts = tonumber(annex.attempts),
    next_attempt_at = tonumber(annex.next_attempt_at),
    phase = annex.phase,
    at = tonumber(annex.updated_at),
  }, annex
end

-- The plan contract, judged by the engine: named refusals instead of a boolean,
-- so a sheet that lost its acceptance says so.
function M.plan_check(opts)
  opts = opts or {}
  local argv = { M.binary(opts), "plan", "check" }
  if opts.plan then
    argv[#argv + 1] = opts.plan
  end
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  if not result.ok then
    return nil, refusal("plan check", result)
  end
  return result.stdout
end

-- The convergence: did the task's own branch stay inside the three lists? The
-- engine answers in one line and a reason, so the plugin reads that line instead
-- of computing a diff of its own -- two engines disagree eventually.
--
-- The answer is a table even when the task diverged: a divergence is a verdict,
-- not a failure to read. `ok` is the verdict; `reason` names the files.
function M.converge(task, opts)
  opts = opts or {}
  local argv = { M.binary(opts), "converge", "check", "--task", task }
  if opts.repo then
    argv[#argv + 1] = "--repo"
    argv[#argv + 1] = opts.repo
  end
  if opts.base_ref then
    argv[#argv + 1] = "--base-ref"
    argv[#argv + 1] = opts.base_ref
  end
  append_flags(argv, opts)
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  if result.code ~= 0 and result.code ~= 1 then
    return nil, refusal("converge check", result)
  end
  local verdict = { ok = result.code == 0, reason = nil }
  for line in result.stdout:gmatch("[^\n]+") do
    local word = line:match("^(%a+) changed=")
    if word then
      verdict.ok = word == "converged"
      for key, value in line:gmatch(" (%a+)=(%d+)") do
        verdict[key] = tonumber(value)
      end
    else
      local trimmed = line:gsub("%s+$", "")
      if trimmed:match("%S") and not verdict.reason then
        verdict.reason = trimmed
      end
    end
  end
  return verdict
end

-- The task's own checks: the engine runs the declared commands in the working
-- tree, bounds both ends of their output and writes `<state>/checks/<task>.json`.
-- The report read back is that same file -- the one the board and the delivery
-- gate read -- so a red verdict is a report, not a failure to read. A non-zero
-- exit is the engine's verdict (`ok = false`), never a refused command.
function M.checks_run(task, opts)
  opts = opts or {}
  local argv = { M.binary(opts), "checks", "run", "--task", tostring(task) }
  if opts.cwd then
    argv[#argv + 1] = "--cwd"
    argv[#argv + 1] = opts.cwd
  end
  if opts.state_dir then
    argv[#argv + 1] = "--state-dir"
    argv[#argv + 1] = opts.state_dir
  end
  if opts.plan then
    argv[#argv + 1] = "--plan"
    argv[#argv + 1] = opts.plan
  end
  if opts.timeout_secs then
    argv[#argv + 1] = "--timeout-secs"
    argv[#argv + 1] = tostring(math.floor(tonumber(opts.timeout_secs) or 600))
  end
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  -- 0 is green, 1 is red: both carry a report. Anything else is a refusal.
  if result.code ~= 0 and result.code ~= 1 then
    return nil, refusal("checks run", result)
  end
  local path = opts.report_path
  if not is_non_empty(path) and is_non_empty(opts.state_dir) then
    path = maki.fs.joinpath(opts.state_dir, "checks", tostring(task) .. ".json")
  end
  if not is_non_empty(path) then
    return nil, "checks run has no state dir to read the report from"
  end
  local text = maki.fs.read(path)
  if type(text) ~= "string" then
    return nil, "checks run wrote no report at " .. path
  end
  local decoded, decode_err = maki.json.decode(text)
  if type(decoded) ~= "table" then
    return nil, "checks report is not JSON: " .. tostring(decode_err)
  end
  decoded.report_path = path
  return decoded
end

-- Where every setting comes from, as the engine prints it: one `key = value
-- (source)` per line, decoded so the plugin can show the file it read.
function M.config(opts)
  opts = opts or {}
  local argv = { M.binary(opts), "config", "show" }
  if opts.cwd then
    argv[#argv + 1] = "--cwd"
    argv[#argv + 1] = opts.cwd
  end
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  if not result.ok then
    return nil, refusal("config show", result)
  end
  local settings = {}
  for line in result.stdout:gmatch("[^\n]+") do
    local key, value, source = line:match("^(%S+) = (.-)%s+%((.*)%)$")
    if key then
      settings[key] = { value = value, source = source }
    end
  end
  return settings
end

-- The verifier table the runtime drives: the engine owns running the checks and
-- writing the report, so `run` forwards to `checks_run` and `write_report` only
-- names the file already on disk. Rollback is a git reset to the last
-- checkpoint, passed in by the caller -- it is not a second checks run.
function M.verifier()
  local verifier = {}

  local function non_empty(value)
    return type(value) == "string" and value:match("%S") ~= nil
  end

  function verifier.last_checkpoint(opts)
    opts = type(opts) == "table" and opts or {}
    if non_empty(opts.checkpoint) then
      return opts.checkpoint
    end
    if type(opts.state) ~= "table" or type(opts.state.load) ~= "function"
      or not non_empty(opts.root) or not non_empty(opts.task_id) then
      return nil, "last_checkpoint needs a state module, a root and a task id"
    end
    local loaded = opts.state.load(opts.root)
    local task = loaded and loaded.tasks and loaded.tasks[opts.task_id]
    local checkpoints = type(task) == "table" and type(task.checkpoints) == "table"
      and task.checkpoints or {}
    local last = checkpoints[#checkpoints]
    if not non_empty(last) then
      return nil, "no checkpoint to return to"
    end
    return last
  end

  function verifier.rollback(opts)
    opts = type(opts) == "table" and opts or {}
    local sha, serr = verifier.last_checkpoint(opts)
    if not sha then
      return nil, serr
    end
    if type(opts.git) ~= "table" or type(opts.git.reset_hard) ~= "function"
      or not non_empty(opts.worktree) then
      return nil, "rollback needs a git module with reset_hard and a worktree"
    end
    local head, herr = opts.git.reset_hard(opts.worktree, sha)
    if not head then
      return nil, herr
    end
    return { ok = true, checkpoint = sha, sha = head }
  end

  function verifier.run(_, opts)
    opts = type(opts) == "table" and opts or {}
    local timeout_secs = opts.timeout_secs
    if not timeout_secs and opts.timeout_ms then
      timeout_secs = math.floor(opts.timeout_ms / 1000)
    end
    local report, err = M.checks_run(opts.task_id, {
      cwd = opts.worktree or opts.cwd,
      state_dir = opts.root or opts.state_dir,
      plan = opts.plan,
      timeout_secs = timeout_secs,
    })
    if not report then
      return nil, err
    end
    -- The merge reads the failing entries, not only their command names: shape
    -- them from the results the engine recorded, without touching the file.
    local failed = {}
    for _, entry in ipairs(type(report.results) == "table" and report.results or {}) do
      if type(entry) == "table" and entry.ok == false then
        failed[#failed + 1] = entry
      end
    end
    if type(report.failed) ~= "table" or #report.failed ~= #failed then
      report.failed = failed
    end
    return report
  end

  function verifier.verify(opts)
    opts = type(opts) == "table" and opts or {}
    local verdict, err = verifier.run(opts.checks, opts)
    if not verdict then
      return nil, err
    end
    verdict.rolled_back = false
    if verdict.ok ~= true and opts.rollback ~= false then
      local rolled, rerr = verifier.rollback(opts)
      if not rolled then
        return nil, rerr
      end
      verdict.rolled_back = true
      verdict.checkpoint = rolled.checkpoint
      verdict.sha = rolled.sha
    end
    return verdict
  end

  function verifier.write_report(root, task_id)
    if not non_empty(root) or not non_empty(task_id) then
      return nil, "no checks report path"
    end
    local path = maki.fs.joinpath(root, "checks", tostring(task_id) .. ".json")
    if not maki.fs.metadata(path) then
      return nil, "no checks report at " .. path
    end
    return path
  end

  return verifier
end

return M
