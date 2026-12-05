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

return M
