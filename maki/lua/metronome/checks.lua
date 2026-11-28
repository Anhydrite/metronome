-- Declared checks.
--
-- A task is done when its declared checks exit 0, not when the model says so.
-- This module runs them in the task worktree, keeps a bounded report, and when
-- a check is red it sends the branch back to the last checkpoint so the next
-- turn starts from a known-good commit instead of from a broken tree.
--
-- Every function returns `(value, err)` and never raises. git and state are
-- injected, so the module is pure Lua and the whole verdict is testable without
-- spending a token.

local M = {}

M.MAX_OUTPUT_DEFAULT = 8000
M.TIMEOUT_DEFAULT = 300000

local fs = maki.fs

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_non_empty(s)
  return type(s) == "string" and trim(s) ~= ""
end

-- A noisy check must not flood the report: both streams are cut to the same
-- bound, so the shape of a result is the same whatever the command printed.
local function truncate(text, limit)
  if type(text) ~= "string" then
    text = tostring(text or "")
  end
  limit = tonumber(limit) or M.MAX_OUTPUT_DEFAULT
  if limit < 0 then
    limit = 0
  end
  if #text > limit then
    return text:sub(1, limit)
  end
  return text
end

-- A declared check must answer the same way whatever the user's locale is: a
-- check that greps a tool's message would otherwise go green on one machine
-- and red on another. maki.fn.jobstart has no option to merge extra variables
-- into the inherited environment, so the argv is prefixed with
-- `env LC_ALL=C LANG=C`: the locale is pinned for the child while every
-- inherited variable (HOME, PATH, GIT_*) survives untouched.
local LOCALE_PREFIX = { "env", "LC_ALL=C", "LANG=C" }

-- Two tasks running at once must not share the state their checks write to
-- (journals, caches, scratch files under XDG_STATE_HOME). The prefix gains a
-- per-task directory, derived from the state root and the task id, so the same
-- task always gets the same home and two tasks never do.
--
-- The decision is read from the command TEXT, never from the inherited
-- environment: a check that already sets XDG_STATE_HOME= itself (either as a
-- `VAR=... cmd` assignment or through `env VAR=... cmd`) is left alone, while
-- a merely inherited value changes nothing -- otherwise the shell's value
-- would silently disable the isolation.
local STATE_HOME_VAR = "XDG_STATE_HOME="
local STATE_HOME_DIR = "checks-state"

-- The directory a check sees as XDG_STATE_HOME: <root>/checks-state/<task_id>.
-- Without a root the state dir is the base; without a task id there is no way
-- to keep tasks apart, so nothing is injected (callers that want isolation,
-- runtime.lua and merge.lua, always pass both).
function M.state_home(root, task_id)
  if not is_non_empty(task_id) then
    return nil
  end

  local base = is_non_empty(root) and root or nil
  if not base then
    local ok_dir, dir = pcall(function()
      return maki.env.state_dir()
    end)
    if not ok_dir or not is_non_empty(dir) then
      return nil
    end
    base = dir
  end

  local slug = tostring(task_id):gsub("[^%w._-]", "_")
  return fs.joinpath(base, STATE_HOME_DIR, slug)
end

-- The command already pins XDG_STATE_HOME: rewriting it would fight the author.
local function fixes_state_home(check)
  return type(check) == "string" and check:find(STATE_HOME_VAR, 1, true) ~= nil
end

local function env_prefix(check, state_home)
  local prefix = {}
  for i = 1, #LOCALE_PREFIX do
    prefix[i] = LOCALE_PREFIX[i]
  end
  if state_home and not fixes_state_home(check) then
    prefix[#prefix + 1] = STATE_HOME_VAR .. state_home
  end
  return prefix
end

-- jobstart raises (rather than returning nil) when there is no active task to
-- own the job, which happens at plugin top level. Retrying with a plugin scope
-- keeps the same code usable from a tool handler and from a test.
local function spawn(argv, cwd)
  local job_opts = { cwd = cwd }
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
    return nil, tostring(err)
  end
  return job
end

-- Run a helper command (ps, kill, sleep) and keep its bounded result. A
-- helper that cannot be started or does not answer is reported as nil: the
-- reaper degrades, it never raises inside a verdict.
--
-- A helper past its timeout is stopped, not trusted: maki reports a timed out
-- jobwait as a table whose `exit_code` is nil (the same signal checks.run uses
-- to detect a timed out check), so a hung `ps` or `kill` must be recognised by
-- that field -- otherwise it would be handed back as a valid, empty result and
-- the survivor scan would loop on stale output while the helper lingers.
local function capture(argv, cwd, timeout_ms)
  local job, err = spawn(argv, cwd)
  if not job then
    return nil, err
  end
  local ok_wait, result = pcall(maki.fn.jobwait, job, timeout_ms or 10000)
  local timed_out = not ok_wait
    or type(result) ~= "table"
    or result.exit_code == nil
  if timed_out then
    pcall(maki.fn.jobstop, job)
    if not ok_wait then
      return nil, tostring(result)
    end
    return nil, "helper timed out: " .. table.concat(argv, " ")
  end
  return result
end

-- Process hygiene -----------------------------------------------------------
--
-- A check is a shell: `sh -c 'sleep 30 & sleep 30'` forks a descendant that
-- outlives a kill of the direct pid. A timeout that stops only the job pid
-- therefore leaks an orphan per check, and sixteen parallel tasks turn that
-- into an avalanche. The check is thus started as the leader of its OWN
-- process group (`setsid --wait`), records its pid in a file, and every exit
-- path -- success, failure, timeout, cancellation -- drains that whole group.
--
-- `setsid` makes the invoked process the session and group leader, so the pid
-- it records with `$$` is also the pgid to signal. The reaper is testable on
-- its own (reap_group) and reports what it killed and what survived.
--
-- A job pid is not a process-group id, so feeding it to `kill -- -<pid>` would
-- either miss every descendant (the job is not a group leader) or signal an
-- unrelated group that happens to use that number. Where no group can be
-- established -- no util-linux `setsid --wait` (macOS has no `setsid`, busybox
-- has no `--wait`), or a leader file that cannot be written -- the check still
-- runs, in `direct` mode: the job pid is stopped and the ppid walk drains its
-- descendants. That is weaker than a group (a child that left both the parent
-- and the group escapes it), but running checks at all beats making every task
-- fail on a host without `setsid`. The mode is reported on each result
-- (`isolation`) so a weaker drain is never mistaken for a complete one.

local LEADER_PREFIX = 'printf "%s" "$$" > '
local PID_DIR = "checks-pids"

local function sh_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local setsid_supported = false

-- Old util-linux releases have no `--wait`: without it the wrapper would exit
-- immediately and the check's exit code would be lost. Only a positive answer
-- is remembered: a probe that fails (no `setsid`, no `--wait`, a transient
-- spawn error) is retried on the next check, so a host is never permanently
-- branded by one unlucky probe -- `start` simply degrades to direct mode.
local function supports_setsid(cwd)
  if setsid_supported then
    return true
  end
  local result = capture({ "setsid", "--wait", "true" }, cwd, 5000)
  if result ~= nil and result.exit_code == 0 then
    setsid_supported = true
  end
  return setsid_supported
end

local job_seq = 0

-- A file per check, in the task's private state home when there is one: two
-- tasks never race for the same leader pid. Returns `(path, err)`: a check
-- whose group cannot be recorded cannot be drained, and must not be started.
local function leader_file(cwd, state_home)
  local base = state_home
  if not is_non_empty(base) then
    local ok_dir, dir = pcall(function()
      return maki.env.state_dir()
    end)
    if ok_dir and is_non_empty(dir) then
      base = dir
    end
  end
  if not is_non_empty(base) then
    base = cwd
  end
  if not is_non_empty(base) then
    return nil, "no state directory to record the check's process group in"
  end

  local dir = fs.joinpath(base, PID_DIR)
  local made, mkerr = fs.mkdir(dir, { parents = true })
  if not made then
    return nil, "cannot create " .. tostring(dir) .. ": " .. tostring(mkerr)
  end

  job_seq = job_seq + 1
  -- Three independent components (wall clock, in-process sequence, table
  -- address) so two maki processes sharing a state dir never collide.
  local unique = tostring({}):gsub("[^%w]", "")
  local name = string.format(
    "%d-%d-%d-%s.pid",
    os.time(),
    job_seq,
    math.floor(os.clock() * 1000000),
    unique
  )
  return fs.joinpath(dir, name)
end

-- Start a check, isolated in its own process group when the host can do it.
--
-- Returns `(job, spec)`, `spec = { mode = "group", leader_path = ... }` or
-- `{ mode = "direct" }`, and `(nil, error)` when nothing could be started.
-- `opts.setsid` forces the decision (`true` = require a group, `false` = never
-- use one); it exists so the direct path is testable, and so an operator can
-- turn the wrapper off on a host where it misbehaves.
local function start(check, cwd, state_home, opts)
  opts = type(opts) == "table" and opts or {}
  local prefix = env_prefix(check, state_home)

  local isolated = opts.setsid == true
    or (opts.setsid ~= false and supports_setsid(cwd))

  if isolated then
    local leader_path, lerr = leader_file(cwd, state_home)
    if leader_path then
      local argv = {}
      for i = 1, #prefix do
        argv[i] = prefix[i]
      end
      argv[#argv + 1] = "setsid"
      argv[#argv + 1] = "--wait"
      argv[#argv + 1] = "sh"
      argv[#argv + 1] = "-c"
      argv[#argv + 1] = LEADER_PREFIX .. sh_quote(leader_path) .. "; " .. check

      local job, err = spawn(argv, cwd)
      if not job then
        pcall(fs.rm, leader_path)
        return nil, "cannot start check: " .. tostring(err)
      end
      return job, { mode = "group", leader_path = leader_path }
    end
    -- No group id can be recorded: run the check anyway, drained by the ppid
    -- walk. Refusing here would turn a full state directory into a red base.
    if opts.setsid == true then
      return nil, "cannot record a check's process group: " .. tostring(lerr)
    end
  end

  local argv = {}
  for i = 1, #prefix do
    argv[i] = prefix[i]
  end
  argv[#argv + 1] = "sh"
  argv[#argv + 1] = "-c"
  argv[#argv + 1] = check

  local job, err = spawn(argv, cwd)
  if not job then
    return nil, "cannot start check: " .. tostring(err)
  end
  return job, { mode = "direct" }
end

local function read_leader(path)
  if not is_non_empty(path) then
    return nil
  end
  local text = fs.read(path)
  local pid = tonumber(trim(text))
  if pid and pid > 1 then
    return pid
  end
  return nil
end

local function is_live(proc)
  -- A zombie holds no resource and is about to disappear: counting it would
  -- make every drained group look like a leak.
  local state = tostring(proc.state or "")
  if state == "" then
    return false
  end
  local head = state:sub(1, 1)
  return head ~= "Z" and head ~= "X"
end

local function process_table(cwd)
  local result = capture({ "ps", "-e", "-o", "pid=,ppid=,pgid=,stat=,args=" }, cwd, 10000)
  local list = {}
  if not result then
    return list
  end
  local text = tostring(result.stdout or "")
  for line in text:gmatch("[^\n]+") do
    local pid, ppid, pgid, state, command =
      line:match("^%s*(%d+)%s+(%d+)%s+(%d+)%s+(%S+)%s*(.*)$")
    if pid then
      list[#list + 1] = {
        pid = tonumber(pid),
        ppid = tonumber(ppid),
        pgid = tonumber(pgid),
        state = state,
        command = command,
      }
    end
  end
  return list
end

local function live_members(pgid, cwd)
  local members = {}
  if not pgid then
    return members
  end
  for _, proc in ipairs(process_table(cwd)) do
    if proc.pgid == pgid and is_live(proc) then
      members[#members + 1] = proc
    end
  end
  return members
end

local function signal_group(pgid, signal, cwd)
  if not pgid or pgid < 2 then
    return
  end
  capture({
    "sh",
    "-c",
    "kill -" .. signal .. " -- -" .. tostring(pgid) .. " 2>/dev/null; true",
  }, cwd, 5000)
end

-- Signal individual pids. Used by the ppid-walk drain, which cannot rely on a
-- group: it names every descendant before killing any of them.
local function signal_pids(pids, signal, cwd)
  if type(pids) ~= "table" or #pids == 0 then
    return
  end
  local argv = { "kill", "-" .. signal }
  for i = 1, #pids do
    argv[#argv + 1] = tostring(pids[i])
  end
  capture(argv, cwd, 5000)
end

-- The pid of the process maki started for `job`. It is the group leader in
-- group mode (modulo `setsid` forking), and the only handle direct mode has.
local function job_pid(job)
  if job == nil then
    return nil
  end
  local ok, info = pcall(maki.fn.jobinfo, job)
  if not ok or type(info) ~= "table" then
    return nil
  end
  local pid = tonumber(info.pid)
  if pid and pid > 1 then
    return pid
  end
  return nil
end

local function pause(cwd)
  capture({ "sleep", "0.05" }, cwd, 5000)
end

local function wait_empty(pgid, cwd, budget_ms)
  local waited = 0
  local members = live_members(pgid, cwd)
  while #members > 0 and waited < budget_ms do
    pause(cwd)
    waited = waited + 50
    members = live_members(pgid, cwd)
  end
  return members
end

-- Stop every live process in `pgid` and report the outcome:
--   { pgid, reaped = { {pid, command, task} }, survivors = { {pid, command, task} } }
-- `reaped` is what had to be killed (evidence of a leaked child), `survivors`
-- is what even SIGKILL could not remove (a real hygiene failure).
function M.reap_group(pgid, opts)
  opts = type(opts) == "table" and opts or {}
  local cwd = opts.cwd or opts.worktree
  local report = { pgid = pgid, reaped = {}, survivors = {} }
  if not pgid or pgid < 2 then
    return report
  end

  local members = live_members(pgid, cwd)
  if #members == 0 then
    return report
  end
  for _, proc in ipairs(members) do
    report.reaped[#report.reaped + 1] = {
      pid = proc.pid,
      command = proc.command,
      task = opts.task_id,
    }
  end

  local term_grace = tonumber(opts.term_grace_ms) or 200
  local kill_grace = tonumber(opts.kill_grace_ms) or 500

  signal_group(pgid, "TERM", cwd)
  members = wait_empty(pgid, cwd, term_grace)
  if #members > 0 then
    signal_group(pgid, "KILL", cwd)
    members = wait_empty(pgid, cwd, kill_grace)
  end

  for _, proc in ipairs(members) do
    report.survivors[#report.survivors + 1] = {
      pid = proc.pid,
      command = proc.command,
      task = opts.task_id,
    }
  end
  return report
end

-- Descendants of `root` by ppid walk, `root` included while it is alive.
-- Needed as a second pass: a check may put a child in a session of its own
-- (`setsid` inside the check), which leaves the group below but keeps the
-- parentage, so only the tree still reaches it.
local function tree_members(root, cwd)
  local by_ppid, by_pid = {}, {}
  for _, proc in ipairs(process_table(cwd)) do
    by_pid[proc.pid] = proc
    local children = by_ppid[proc.ppid]
    if not children then
      children = {}
      by_ppid[proc.ppid] = children
    end
    children[#children + 1] = proc
  end

  local members = {}
  local queue, seen = { root }, { [root] = true }
  local i = 1
  while i <= #queue do
    local pid = queue[i]
    i = i + 1
    local proc = by_pid[pid]
    if proc and is_live(proc) then
      members[#members + 1] = proc
    end
    for _, child in ipairs(by_ppid[pid] or {}) do
      if not seen[child.pid] then
        seen[child.pid] = true
        queue[#queue + 1] = child.pid
      end
    end
  end
  return members
end

-- Escapee drain: kill the live descendants of `root` by pid. Every pid is
-- named before the first signal, so a child that is reparented when its parent
-- dies is still killed; the walk is re-run after each signal to catch children
-- forked in between.
--
-- Returns the same shape as reap_group, with `root` in place of `pgid`. The
-- root itself (the job maki owns) is drained but never reported: what matters
-- here is the descendant that outlived it.
function M.reap_tree(root, opts)
  opts = type(opts) == "table" and opts or {}
  local cwd = opts.cwd or opts.worktree
  local report = { root = root, mode = "tree", reaped = {}, survivors = {} }
  if type(root) ~= "number" or root < 2 then
    return report
  end

  local known = {}
  local function collect()
    for _, proc in ipairs(tree_members(root, cwd)) do
      known[proc.pid] = proc
    end
    known[root] = nil
  end

  local function alive()
    local by_pid = {}
    for _, proc in ipairs(process_table(cwd)) do
      by_pid[proc.pid] = proc
    end
    local list = {}
    for pid, seen_as in pairs(known) do
      local proc = by_pid[pid]
      -- A pid seen here must still be the process first walked: the reaper
      -- names pids once and may signal them after their parent died, so a pid
      -- recycled by the system in between must never be mistaken for ours.
      if proc and is_live(proc) and proc.command == seen_as.command then
        list[#list + 1] = proc
      end
    end
    table.sort(list, function(a, b)
      return a.pid < b.pid
    end)
    return list
  end

  local function named(list)
    local out = {}
    for _, proc in ipairs(list) do
      out[#out + 1] = {
        pid = proc.pid,
        command = proc.command,
        task = opts.task_id,
      }
    end
    return out
  end

  collect()
  local found = alive()
  if #found == 0 then
    return report
  end
  report.reaped = named(found)

  local term_grace = tonumber(opts.term_grace_ms) or 200
  local kill_grace = tonumber(opts.kill_grace_ms) or 500

  local function kill_pass(signal, budget_ms)
    local waited = 0
    local left = alive()
    while #left > 0 and waited < budget_ms do
      local pids = {}
      for _, proc in ipairs(left) do
        pids[#pids + 1] = proc.pid
      end
      signal_pids(pids, signal, cwd)
      pause(cwd)
      waited = waited + 50
      collect()
      left = alive()
    end
    return left
  end

  local left = kill_pass("TERM", term_grace)
  if #left > 0 then
    left = kill_pass("KILL", kill_grace)
  end

  report.survivors = named(left)
  return report
end

-- Drain everything a check started, in the only order that can name an
-- escapee: the ppid walk runs BEFORE the group is signalled.
--
-- The group leader is the job itself, so killing the group first reparents to
-- init every child that left it (a check doing `setsid sleep 30 &`); a walk
-- started afterwards would find nothing and the escapee would be leaked while
-- the verdict claimed nothing had survived. The walk therefore names -- and
-- kills -- the descendants while the parentage still exists, then the group
-- pass sweeps whatever stayed in the group.
--
-- Returns `{ mode, pgid, reaped, survivors }`, each entry `{ pid, command, task }`.
local function drain(started, job, opts, timed_out)
  opts = type(opts) == "table" and opts or {}
  local graces = {
    cwd = opts.worktree,
    task_id = opts.task_id,
    term_grace_ms = opts.term_grace_ms,
    kill_grace_ms = opts.kill_grace_ms,
  }
  local report = { mode = started.mode, pgid = nil, reaped = {}, survivors = {} }

  if started.mode == "group" then
    report.pgid = read_leader(started.leader_path)
  end

  local function absorb(other)
    for _, item in ipairs((other and other.reaped) or {}) do
      report.reaped[#report.reaped + 1] = item
    end
    for _, item in ipairs((other and other.survivors) or {}) do
      report.survivors[#report.survivors + 1] = item
    end
  end

  -- First pass: parentage. Run while the job that owns the descendants is
  -- still alive (a timed out check), or always in direct mode, where the job
  -- pid is the only rooted handle there is. On the success path the job has
  -- exited and its children are reparented, so the walk could only anchor on a
  -- pid the system may already have reused: it is skipped there.
  if timed_out or started.mode == "direct" then
    local pid = job_pid(job)
    if pid then
      absorb(M.reap_tree(pid, graces))
    end
  end

  -- Second pass: the process group, which still holds the children that kept
  -- it (a plain `sleep 30 &`) even after their parent was reparented.
  if started.mode == "group" then
    if report.pgid then
      absorb(M.reap_group(report.pgid, graces))
    else
      report.unreapable = "the check's process group could not be read back from "
        .. tostring(started.leader_path)
      report.survivors[#report.survivors + 1] = {
        pid = nil,
        command = opts.command,
        task = opts.task_id,
      }
    end
  end

  return report
end

-- Run every declared check, in order, and stop early when asked.
--
-- `opts.root` and `opts.task_id` scope the checks' XDG_STATE_HOME: passed both,
-- each check runs with a state home private to the task (created first), so two
-- tasks can run their checks at the same time without colliding.
--
-- A check that never returns is a failure, not a hang: jobwait is bounded by
-- timeout_ms, the whole process group is drained, and the result names the
-- cause (`timeout`) with the exact command. Whatever the outcome, nothing the
-- check started survives it: the drain runs on success and on failure too.
--
-- `opts.is_cancelled`, when injected, is consulted before each check so a
-- cancelled task starts no new child; the checks not run are returned in
-- `skipped` and the verdict says `cancelled` instead of blaming a check. The
-- verdict is then never `ok`, so a cancelled task cannot be read as green.
--
-- The three outcome paths -- success, failure, timeout -- all go through the
-- same drain: the check's own process group when the host has one, and its
-- descendants by parentage when it does not (see the process hygiene notes
-- above and `drain`).
function M.run(checks, opts)
  opts = type(opts) == "table" and opts or {}
  if not is_non_empty(opts.worktree) then
    return nil, "run needs a worktree"
  end
  if type(checks) ~= "table" then
    return nil, "checks must be a list"
  end

  local timeout_ms = tonumber(opts.timeout_ms) or M.TIMEOUT_DEFAULT
  local max_output = tonumber(opts.max_output) or M.MAX_OUTPUT_DEFAULT
  local fail_fast = opts.fail_fast == true

  local results = {}
  local failed = {}
  local skipped = {}
  local cancelled = false

  local function is_cancelled()
    if type(opts.is_cancelled) ~= "function" then
      return false
    end
    local ok, value = pcall(opts.is_cancelled)
    return ok and value == true
  end

  local state_home = M.state_home(opts.root, opts.task_id)
  if state_home then
    local made, mkerr = fs.mkdir(state_home, { parents = true })
    if not made then
      return nil, "cannot create the check state home: " .. tostring(mkerr)
    end
  end

  for i = 1, #checks do
    local check = checks[i]
    if not is_non_empty(check) then
      return nil, string.format("check %d is not a non-empty string", i)
    end

    if is_cancelled() then
      -- A cancelled task starts no new child: the remaining checks are named as
      -- skipped, so the verdict says what was not run and why.
      cancelled = true
      for j = i, #checks do
        skipped[#skipped + 1] = checks[j]
      end
      break
    end

    local started = os.time()
    local job, spec = start(check, opts.worktree, state_home, opts)
    if not job then
      return nil, spec
    end

    local ok_wait, awaited = pcall(maki.fn.jobwait, job, timeout_ms)
    local result = ok_wait and awaited or nil
    local wait_error = not ok_wait and tostring(awaited) or nil
    local timed_out = wait_error ~= nil
      or type(result) ~= "table"
      or result.exit_code == nil

    -- Drain everything the check started, whatever the outcome: the
    -- descendants by parentage first (an escapee is only reachable while its
    -- parent lives), then the process group, so neither a forked nor a
    -- backgrounded child outlives its verdict.
    local drained = drain(spec, job, {
      worktree = opts.worktree,
      task_id = opts.task_id,
      command = check,
      term_grace_ms = opts.term_grace_ms,
      kill_grace_ms = opts.kill_grace_ms,
    }, timed_out)
    local pgid = drained.pgid
    local reaped = drained.reaped
    local survivors = drained.survivors
    local unreapable = drained.unreapable

    pcall(maki.fn.jobstop, job)
    if is_non_empty(spec.leader_path) then
      pcall(fs.rm, spec.leader_path)
    end

    local code = type(result) == "table" and result.exit_code or nil
    local stdout = type(result) == "table" and (result.stdout or "") or ""
    local stderr = type(result) == "table" and (result.stderr or "") or ""

    local cause = nil
    if timed_out then
      cause = "timeout"
    elseif unreapable then
      cause = "unreapable"
    elseif #survivors > 0 then
      cause = "survivors"
    end

    local entry = {
      command = check,
      code = code,
      ok = (cause == nil and code == 0),
      stdout = truncate(stdout, max_output),
      stderr = truncate(stderr, max_output),
      timed_out = timed_out,
      cause = cause,
      pgid = pgid,
      isolation = spec.mode,
      reaped = reaped,
      survivors = survivors,
      duration_ms = (os.time() - started) * 1000,
    }
    if wait_error then
      entry.error = wait_error
    end
    if unreapable then
      entry.error = unreapable
    end
    results[#results + 1] = entry
    if not entry.ok then
      failed[#failed + 1] = entry
      if fail_fast then
        break
      end
    end
  end

  return {
    ok = (#failed == 0 and not cancelled),
    results = results,
    failed = failed,
    ran = #results,
    cancelled = cancelled or nil,
    skipped = skipped,
  }
end

-- The commit a red check returns to. An explicit checkpoint wins; otherwise the
-- task's history is the authority, and its last element is the newest starting
-- point.
function M.last_checkpoint(opts)
  opts = type(opts) == "table" and opts or {}

  if is_non_empty(opts.checkpoint) then
    return opts.checkpoint
  end
  if type(opts.state) ~= "table" or type(opts.state.load) ~= "function" then
    return nil, "last_checkpoint needs a state module"
  end
  if not is_non_empty(opts.root) then
    return nil, "last_checkpoint needs a state root"
  end
  if not is_non_empty(opts.task_id) then
    return nil, "last_checkpoint needs a task id"
  end

  local loaded = opts.state.load(opts.root)
  local task = loaded and loaded.tasks and loaded.tasks[opts.task_id]
  if type(task) ~= "table" then
    return nil, "unknown task: " .. tostring(opts.task_id)
  end

  local checkpoints = type(task.checkpoints) == "table" and task.checkpoints or {}
  local last = checkpoints[#checkpoints]
  if not is_non_empty(last) then
    return nil, "no checkpoint to return to"
  end
  return last
end

-- Roll the worktree back to the last checkpoint, hard: the commit and the files
-- both go back, so the next turn cannot inherit a failed edit.
function M.rollback(opts)
  opts = type(opts) == "table" and opts or {}
  if type(opts.git) ~= "table" or type(opts.git.reset_hard) ~= "function" then
    return nil, "rollback needs a git module with reset_hard"
  end
  if not is_non_empty(opts.worktree) then
    return nil, "rollback needs a worktree"
  end

  local sha, serr = M.last_checkpoint(opts)
  if not sha then
    return nil, serr
  end

  local head, herr = opts.git.reset_hard(opts.worktree, sha)
  if not head then
    return nil, herr
  end

  return { ok = true, checkpoint = sha, sha = head }
end

-- The verdict: run the checks, and when they are red, go back to the last
-- checkpoint unless the caller asked to keep the tree for inspection.
--
-- A cancellation is not a red check: it keeps `cancelled`/`skipped` so the
-- caller can tell "a check failed" from "we stopped before the checks were
-- done", and it never rolls the tree back -- there is no failed edit to undo,
-- and resetting on a stop would throw away the work in progress.
function M.verify(opts)
  opts = type(opts) == "table" and opts or {}
  if type(opts.checks) ~= "table" then
    return nil, "verify needs checks"
  end

  local run, rerr = M.run(opts.checks, opts)
  if not run then
    return nil, rerr
  end

  local verdict = {
    ok = run.ok,
    results = run.results,
    failed = run.failed,
    rolled_back = false,
    ran = run.ran,
    cancelled = run.cancelled or nil,
    skipped = run.skipped or {},
  }

  if run.ok then
    verdict.failed = {}
    return verdict
  end

  if run.cancelled or opts.rollback == false then
    return verdict
  end

  local rb, berr = M.rollback(opts)
  if not rb then
    return nil, berr
  end

  verdict.rolled_back = true
  verdict.checkpoint = rb.checkpoint
  verdict.sha = rb.sha
  return verdict
end

-- The report is the durable half of the verdict: a red check that nobody can
-- read afterwards is just a log line. It lands next to the state root, under
-- checks/<task>.json, so a human or a later turn can find it by task id.
function M.write_report(root, task_id, result, opts)
  opts = type(opts) == "table" and opts or {}
  result = type(result) == "table" and result or {}
  if not is_non_empty(root) then
    return nil, "write_report needs a root"
  end

  local dir = fs.joinpath(root, "checks")
  local made, mkerr = fs.mkdir(dir, { parents = true })
  if not made then
    return nil, "cannot create checks directory: " .. tostring(mkerr)
  end

  local path = fs.joinpath(dir, tostring(task_id) .. ".json")
  local payload = {
    at = opts.now or os.date("!%Y-%m-%dT%H:%M:%SZ"),
    task_id = task_id,
    ok = result.ok,
    rolled_back = result.rolled_back,
    checkpoint = result.checkpoint,
    ran = result.ran,
    results = result.results,
  }

  local ok_enc, encoded = pcall(maki.json.encode, payload)
  if not ok_enc or type(encoded) ~= "string" then
    return nil, "cannot encode checks report: " .. tostring(encoded)
  end

  local wrote, werr = fs.write(path, encoded)
  if not wrote then
    return nil, "cannot write checks report: " .. tostring(werr)
  end

  return path
end

return M
