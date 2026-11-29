-- Process hygiene (T-20261128-0016).
--
-- Two rules, both proven against real processes:
--   * no child survives a check -- neither after a timeout nor after a green
--     check that deliberately leaves a background process behind;
--   * no session survives a run -- success, failure, timeout and exception all
--     close the session and report whatever is still alive.
--
-- A killed child is not enough: `sh -c 'sleep 30 & sleep 30'` forks a child
-- that survives a kill of the direct pid alone, so these tests assert on the
-- actual process table, not on a bookkeeping flag.

return function()
  local checks = load_module("checks")
  local runner = load_module("runner")

  local base = test_dir("process-hygiene")
  local work = maki.fs.joinpath(base, "work")
  maki.fs.mkdir(work, { parents = true })

  local function sh(args, cwd, timeout)
    local ok_start, job = pcall(maki.fn.jobstart, args, { cwd = cwd or work, scope = "plugin" })
    if not ok_start or not job then
      return -1, ""
    end
    local res = maki.fn.jobwait(job, timeout or 10000)
    if type(res) ~= "table" then
      pcall(maki.fn.jobstop, job)
      return -1, ""
    end
    return res.exit_code or -1, (res.stdout or "") .. (res.stderr or "")
  end

  local function pause(ms)
    sh({ "sleep", string.format("%.3f", ms / 1000) })
  end

  -- A process is only dead when `ps` no longer reports it (or reports a
  -- zombie, which is reaped and holds no resource).
  local function alive(pid)
    if type(pid) ~= "number" or pid <= 0 then
      return false
    end
    local code, out = sh({ "ps", "-o", "stat=", "-p", tostring(pid) })
    if code ~= 0 then
      return false
    end
    local state = (out or ""):gsub("%s+", "")
    if state == "" then
      return false
    end
    return state:sub(1, 1) ~= "Z"
  end

  local function wait_gone(pid, tries)
    for _ = 1, (tries or 60) do
      if not alive(pid) then
        return true
      end
      pause(50)
    end
    return false
  end

  -- The check's own wrapper is the group leader (it records its pid in the
  -- leader file): it stays alive as a blocking `tail -f` until the drain
  -- releases it. In group mode the drain must therefore stop it too, or every
  -- check -- green, red or timed out -- leaves its wrapper behind as an orphan.
  -- Assert the reported pgid is dead; a direct-mode run has no group to check.
  local function group_dead(entry, label)
    if entry and entry.isolation == "group" then
      eq(type(entry.pgid), "number", label .. ": the check's group leader pid is reported")
      eq(wait_gone(entry.pgid), true,
        label .. ": the check's own group leader is gone after the run")
    end
  end

  local function read_pid(name)
    local text = maki.fs.read(maki.fs.joinpath(work, name))
    return tonumber((tostring(text or "")):match("^%s*(%d+)") or "")
  end

  -- A timed out check must not leave its forked child behind ----------------

  local slow = "sleep 30 & echo $! > timed-child.pid; sleep 30"
  local timed, terr = checks.run({ slow }, { worktree = work, timeout_ms = 400 })
  eq(terr, nil, "timed out run has no error: " .. tostring(terr))
  eq(timed and timed.results[1].timed_out, true, "the check is marked timed out")
  eq(timed and timed.results[1].cause, "timeout", "the result carries the timeout cause")
  eq(timed and timed.results[1].command, slow, "the result carries the exact command")
  eq(timed and timed.results[1].ok, false, "a timed out check is not ok")

  local timed_child = read_pid("timed-child.pid")
  eq(type(timed_child), "number", "the timed out check forked a child")
  eq(wait_gone(timed_child), true, "the forked child is dead after the timeout")
  group_dead(timed and timed.results[1], "timeout")

  -- An escapee that left the process group is still named and killed --------
  --
  -- `setsid sleep 30 &` puts the child in a session of its own: it leaves the
  -- check's process group and keeps only its parent. Killing the group first
  -- would reparent it to init, so the ppid walk -- the only handle left -- must
  -- run before any signal is sent. If it did not, the child would leak while
  -- the verdict claimed nothing survived.

  if sh({ "setsid", "--wait", "true" }) == 0 then
    local escapee = "setsid sleep 30 & echo $! > escaped-child.pid; sleep 30"
    local escaped, eserr = checks.run({ escapee }, { worktree = work, timeout_ms = 400 })
    eq(eserr, nil, "escapee run has no error: " .. tostring(eserr))
    eq(escaped and escaped.results[1].isolation, "group",
      "the check ran in its own process group")
    eq(escaped and escaped.results[1].cause, "timeout", "the escapee result carries the timeout cause")
    local escaped_child = read_pid("escaped-child.pid")
    eq(type(escaped_child), "number", "the check started a child in its own session")
    eq(wait_gone(escaped_child), true, "the escaped child is dead after the timeout")
    local named_escapee = false
    for _, entry in ipairs(escaped and escaped.results[1].reaped or {}) do
      if entry.pid == escaped_child then
        named_escapee = true
      end
    end
    eq(named_escapee, true, "the escaped child is named among the reaped")
    eq(escaped and #escaped.results[1].survivors, 0, "no escapee survives the drain")
    group_dead(escaped and escaped.results[1], "escapee timeout")
  end

  -- Without a process group, the check still runs and is drained by parentage -
  --
  -- macOS has no `setsid`, busybox has no `--wait`. Refusing every check there
  -- would turn the whole pipeline red, so the direct path runs the check and
  -- drains its descendants through the ppid walk instead.

  local direct = "sleep 30 & echo $! > direct-child.pid; sleep 30"
  local direct_run, dderr = checks.run({ direct }, {
    worktree = work,
    timeout_ms = 400,
    setsid = false,
  })
  eq(dderr, nil, "direct-mode run has no error: " .. tostring(dderr))
  eq(direct_run and direct_run.results[1].isolation, "direct", "no group is used in direct mode")
  eq(direct_run and direct_run.results[1].cause, "timeout", "the direct check still times out")
  local direct_child = read_pid("direct-child.pid")
  eq(type(direct_child), "number", "the direct check forked a child")
  eq(wait_gone(direct_child), true, "the ppid walk drains a direct-mode child")

  -- A green check that leaves a background child is drained, not trusted ----

  local backgrounded = "sleep 30 >/dev/null 2>&1 & echo $! > left-child.pid"
  local drained, derr = checks.run({ backgrounded }, { worktree = work, timeout_ms = 10000 })
  eq(derr, nil, "backgrounding run has no error: " .. tostring(derr))
  eq(drained and drained.results[1].code, 0, "the backgrounding check exits 0")
  local left_child = read_pid("left-child.pid")
  eq(type(left_child), "number", "the green check forked a child")
  eq(wait_gone(left_child), true, "a background child does not outlive a green check")

  local named = drained and drained.results[1].reaped or {}
  eq(#named >= 1, true, "the leftover child is reported as reaped")
  if #named >= 1 then
    eq(type(named[1].pid), "number", "the reaped child is named by pid")
    eq(type(named[1].command), "string", "the reaped child is named by command")
    has(named[1].command, "sleep", "the reaped command is the child's")
  end
  eq(drained and type(drained.results[1].survivors), "table", "survivors are a list")
  eq(drained and #drained.results[1].survivors, 0, "nothing survives the drain")
  group_dead(drained and drained.results[1], "green check")

  -- reap_group names what it kills, with the task id -----------------------
  --
  -- The probe records its own pid exactly as checks.run does: `setsid` may
  -- fork when the spawned child is already a group leader, so the job pid is
  -- not reliably the pgid -- the group leader has to name itself.

  local probe_file = maki.fs.joinpath(work, "probe.pgid")
  local job = maki.fn.jobstart({
    "setsid",
    "--wait",
    "sh",
    "-c",
    'printf "%s" "$$" > ' .. "'" .. probe_file .. "'" .. "; sleep 30 & sleep 30",
  }, { cwd = work, scope = "plugin" })
  eq(job ~= nil, true, "the probe group was started")
  pause(150)
  local pgid = tonumber(((tostring(maki.fs.read(probe_file))):gsub("%s+", "")))
  eq(type(pgid), "number", "the probe group leader named its pgid")
  local reaped = checks.reap_group(pgid, { cwd = work, task_id = "T-20261128-h1" })
  eq(type(reaped), "table", "reap_group returns a report")
  eq(#reaped.reaped >= 1, true, "reap_group reports what it killed")
  if #reaped.reaped >= 1 then
    eq(type(reaped.reaped[1].pid), "number", "reaped entry has a pid")
    eq(reaped.reaped[1].task, "T-20261128-h1", "reaped entry carries the task id")
    has(tostring(reaped.reaped[1].command), "sleep", "reaped entry carries the command")
  end
  eq(#reaped.survivors, 0, "the group is empty after reaping")
  eq(wait_gone(pgid), true, "the probe group leader is gone")
  pcall(maki.fn.jobstop, job)

  -- The ppid walk drains a plain job's descendants ------------------------
  --
  -- This is the second pass checks.run applies to a timed out check: a child
  -- that puts itself in another session leaves the group but keeps its parent,
  -- so the parentage is the only handle left. The walk must name every
  -- descendant before killing any of them, otherwise a child reparented by its
  -- parent's death would escape.

  local tree_child_file = "tree-child.pid"
  local tree_job = maki.fn.jobstart({
    "sh",
    "-c",
    "sleep 30 & echo $! > " .. tree_child_file .. "; sleep 30",
  }, { cwd = work, scope = "plugin" })
  eq(tree_job ~= nil, true, "the plain job was started")
  pause(200)
  local info = maki.fn.jobinfo(tree_job)
  local tree_root = type(info) == "table" and tonumber(info.pid) or nil
  eq(type(tree_root), "number", "the plain job has a pid to walk from")
  local tree_child = read_pid(tree_child_file)
  eq(type(tree_child), "number", "the plain job forked a child")
  local tree_report = checks.reap_tree(tree_root, { cwd = work, task_id = "T-20261128-h6" })
  eq(type(tree_report), "table", "reap_tree returns a report")
  eq(tree_report and tree_report.mode, "tree", "reap_tree says it walked a tree")
  eq(wait_gone(tree_child), true, "the ppid walk killed the job's child")
  eq(tree_report and #tree_report.survivors, 0, "nothing survives the ppid walk")
  local named_child = false
  for _, entry in ipairs(tree_report and tree_report.reaped or {}) do
    eq(entry.task, "T-20261128-h6", "the walked descendant carries the task id")
    if entry.pid == tree_child then
      named_child = true
      eq(type(entry.command), "string", "the walked descendant is named by command")
    end
  end
  eq(named_child, true, "the ppid walk names the descendant it killed")
  pcall(maki.fn.jobstop, tree_job)
  eq(wait_gone(tree_root), true, "the plain job is gone after the drain")

  -- A cancellation starts no new child and says what it skipped -----------
  --
  -- `is_cancelled` is the injectable half of the cancellation contract: a
  -- cancelled task must not fork another shell, because a started check is a
  -- child that outlives the verdict. The skipped checks are named in the
  -- result, and the verdict is never ok.

  local ran_marker = maki.fs.joinpath(work, "ran-check.marker")
  local skipped_marker = maki.fs.joinpath(work, "skipped-check.marker")
  local skipped_command = "echo skipped > " .. skipped_marker
  local cancel_calls = 0
  local cancelled_run, cancel_err = checks.run({
    "echo ran > " .. ran_marker,
    skipped_command,
  }, {
    worktree = work,
    timeout_ms = 10000,
    is_cancelled = function()
      cancel_calls = cancel_calls + 1
      return cancel_calls > 1
    end,
  })
  eq(cancel_err, nil, "a cancelled run has no error: " .. tostring(cancel_err))
  eq(cancelled_run and cancelled_run.ok, false, "a cancelled run is not ok")
  eq(cancelled_run and cancelled_run.cancelled, true, "the verdict says cancelled")
  eq(cancelled_run and cancelled_run.ran, 1, "only the first check ran")
  eq(cancelled_run and #cancelled_run.failed, 0, "a cancellation is not a red check")
  eq(cancelled_run and #cancelled_run.skipped, 1, "the skipped check is named")
  eq(cancelled_run and cancelled_run.skipped[1], skipped_command,
    "the verdict names the exact skipped command")
  eq(type(maki.fs.read(ran_marker)), "string", "the first check did run")
  eq(maki.fs.read(skipped_marker), nil, "the skipped check started no child")

  -- A cancellation interrupts the check already running --------------------
  --
  -- Polling only between checks would let a check started one instant before
  -- the stop keep its children alive until it finished or hit timeout_ms. The
  -- run must cut it off, drain it, and still name what it did not run.

  local cancel_child_cmd = "sleep 30 & echo $! > cancel-child.pid; sleep 30"
  local cancel_started = os.time()
  local interrupted_run, interrupted_err = checks.run({
    cancel_child_cmd,
    "echo never > " .. skipped_marker,
  }, {
    worktree = work,
    -- Far longer than the test will take: the run must not wait for it.
    timeout_ms = 30000,
    is_cancelled = function()
      -- Stop once the running check has actually forked its child: the point is
      -- to interrupt a LIVE check, not to skip starting it.
      return maki.fs.read(maki.fs.joinpath(work, "cancel-child.pid")) ~= nil
    end,
  })
  local cancel_elapsed = os.time() - cancel_started
  eq(interrupted_err, nil, "an interrupted run has no error: " .. tostring(interrupted_err))
  eq(interrupted_run and interrupted_run.ok, false, "an interrupted run is not ok")
  eq(interrupted_run and interrupted_run.cancelled, true, "the interrupted run says cancelled")
  eq(interrupted_run and interrupted_run.results[1].cancelled, true,
    "the running check is reported as interrupted")
  eq(interrupted_run and interrupted_run.results[1].cause, "cancelled",
    "the interrupted check carries the cancelled cause")
  eq(interrupted_run and interrupted_run.results[1].command, cancel_child_cmd,
    "the interrupted result carries the exact command")
  eq(interrupted_run and #interrupted_run.failed, 0, "an interruption is not a red check")
  eq(cancel_elapsed <= 10, true,
    "the run does not wait for the check's own timeout (took " .. tostring(cancel_elapsed) .. "s)")
  local cancel_child = read_pid("cancel-child.pid")
  eq(type(cancel_child), "number", "the interrupted check forked a child")
  eq(wait_gone(cancel_child), true, "no child of an interrupted check outlives the run")
  group_dead(interrupted_run and interrupted_run.results[1], "interrupted check")
  eq(maki.fs.read(skipped_marker), nil, "the check after the interruption started no child")

  -- verify forwards a cancellation instead of calling it a red check --------
  --
  -- A stop is not a failed edit: the verdict keeps `cancelled`/`skipped` so the
  -- caller can tell the two apart, and it must not roll the tree back -- here
  -- no git module is injected, so a rollback attempt would surface as an error.

  local cancelled_verdict, cverr = checks.verify({
    checks = { "echo never" },
    worktree = work,
    is_cancelled = function() return true end,
  })
  eq(cverr, nil, "a cancelled verify has no error: " .. tostring(cverr))
  eq(cancelled_verdict and cancelled_verdict.ok, false, "a cancelled verify is not ok")
  eq(cancelled_verdict and cancelled_verdict.cancelled, true, "the verdict says cancelled")
  eq(cancelled_verdict and cancelled_verdict.rolled_back, false, "a cancellation does not roll back")
  eq(cancelled_verdict and #cancelled_verdict.failed, 0, "a cancellation is not a red check")
  eq(cancelled_verdict and cancelled_verdict.skipped[1], "echo never",
    "the verdict names the skipped command")

  -- runner.reap is testable with injected collaborators ---------------------

  local closed = 0
  local rep = runner.reap({
    session = { close = function() closed = closed + 1 end },
    task_id = "T-20261128-h2",
    scan = function() return {} end,
  })
  eq(closed, 1, "reap closes the injected session")
  eq(rep and rep.ok, true, "reap with no survivor is ok")
  eq(rep and rep.closed, 1, "reap counts the closed session")
  eq(rep and #rep.survivors, 0, "reap with no survivor reports none")

  local survivor = { pid = 4242, command = "sleep 30", task = "T-20261128-h3" }
  local rep2 = runner.reap({ task_id = "T-20261128-h3", scan = function() return { survivor } end })
  eq(rep2 and rep2.ok, false, "reap with a survivor is not ok")
  eq(rep2 and rep2.survivors[1].pid, 4242, "the survivor keeps its pid")
  eq(rep2 and rep2.survivors[1].command, "sleep 30", "the survivor keeps its command")
  eq(rep2 and rep2.survivors[1].task, "T-20261128-h3", "the survivor is named with its task")
  local text = runner.describe_survivors(rep2.survivors)
  has(text, "4242", "the report names the pid")
  has(text, "sleep 30", "the report names the command")
  has(text, "T-20261128-h3", "the report names the task")

  -- Every exit path of a run closes the session ----------------------------

  local function run_with(build, extra)
    local stats = { closed = 0 }
    local session = {
      id = function() return "s" end,
      close = function() stats.closed = stats.closed + 1 end,
      prompt = build,
    }
    local opts = {
      role = "implementer",
      task_id = "T-20261128-h4",
      prompt = "do it",
      open_session = function() return session end,
    }
    for key, value in pairs(extra or {}) do
      opts[key] = value
    end
    return runner.run(opts), stats
  end

  local ok_run, ok_stats = run_with(function()
    return { text = "done", input_tokens = 1, output_tokens = 1 }
  end)
  eq(ok_run.ok, true, "successful run is ok")
  eq(ok_stats.closed, 1, "success closes the session")

  local fail_run, fail_stats = run_with(function()
    return nil, "upstream 500"
  end, { max_attempts = 2 })
  eq(fail_run.ok, false, "exhausted run is not ok")
  eq(fail_stats.closed, 2, "every attempt closes its session")

  local boom_run, boom_stats = run_with(function()
    error("session exploded")
  end, { max_attempts = 1 })
  eq(boom_run.ok, false, "a raising session is not ok")
  eq(boom_stats.closed, 1, "an exception still closes the session")
  has(boom_run.error, "exploded", "the exception is reported")

  local scans = 0
  local slow_run, slow_stats = run_with(function()
    return { text = "late" }
  end, {
    deadline_secs = 0,
    max_attempts = 1,
    clock = (function()
      local n = 0
      return function()
        n = n + 1
        return n
      end
    end)(),
    scan_survivors = function() scans = scans + 1; return {} end,
  })
  eq(slow_run.ok, false, "a run past its deadline is not ok")
  eq(slow_stats.closed, 1, "a timed out run closes the session")
  eq(scans >= 1, true, "a timed out run scans for survivors")

  -- A survivor detected at the end of a green run fails it and is named ----

  local survivor_run = runner.run({
    role = "implementer",
    task_id = "T-20261128-h5",
    prompt = "do it",
    open_session = function()
      return {
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
    end,
    scan_survivors = function()
      return { { pid = 9999, command = "sleep 99", task = "T-20261128-h5" } }
    end,
  })
  eq(survivor_run.ok, false, "a survivor makes a green run not ok")
  has(survivor_run.error, "9999", "the error names the surviving pid")
  has(survivor_run.error, "sleep 99", "the error names the surviving command")
  has(survivor_run.error, "T-20261128-h5", "the error names the task")

  -- runner.run scans for survivors by default, scoped to its own session -----
  --
  -- Without an injected scan the end of a run asks maki for the jobs of the
  -- session it opened. A job still running there is named (pid, command, task)
  -- and stopped; an exited one is not a survivor. Production therefore detects
  -- an orphan instead of only a test that injects one.

  local listed, stopped = {}, {}
  local default_scan_run = runner.run({
    role = "implementer",
    task_id = "T-20261128-h7",
    prompt = "do it",
    ctx = { session = "sess-h7-shared" },
    open_session = function()
      return {
        id = function() return "sess-h7-own" end,
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
    end,
    joblist = function(sid)
      listed[#listed + 1] = sid
      return {
        { id = 7, pid = 4321, command = "sleep 77", status = "running", session = sid },
        { id = 8, pid = 4322, command = "true", status = "exited", session = sid },
      }
    end,
    jobstop = function(id) stopped[#stopped + 1] = id end,
  })
  eq(default_scan_run.ok, false, "a job alive after its session closed fails the run")
  has(default_scan_run.error, "4321", "the default scan names the surviving pid")
  has(default_scan_run.error, "sleep 77", "the default scan names the surviving command")
  has(default_scan_run.error, "T-20261128-h7", "the default scan names the task")
  eq(listed[1], "sess-h7-own", "the scan is scoped to the session the run opened")
  eq(stopped[1], 7, "the surviving job is stopped after being named")
  eq(#stopped, 1, "an exited job is not a survivor")

  local clean_scan = runner.run({
    role = "implementer",
    task_id = "T-20261128-h8",
    prompt = "do it",
    ctx = { session = "sess-h8" },
    open_session = function()
      return {
        id = function() return "sess-h8-own" end,
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
    end,
    joblist = function() return {} end,
  })
  eq(clean_scan.ok, true, "an empty session scan leaves a green run green")

  -- The scan reaches the real job API ---------------------------------------
  --
  -- `Session:id()` is a class method (`fn id(_lua, this)`) and
  -- `maki.fn.joblist` parses its argument as a `MakiId` that a plugin/task job
  -- never carries: an unbound `id()` raises and a per-id `joblist` returns
  -- `nil, err`. The scan therefore binds the method to its session and, when no
  -- listing by id comes back, matches the rows of the full listing on their
  -- `session` field -- still only the sessions this run opened.

  local owned_stopped = {}
  local method_run = runner.run({
    role = "implementer",
    task_id = "T-20261128-h13",
    prompt = "do it",
    ctx = { session = "sess-h13-shared" },
    open_session = function()
      local session = {
        task_id = "session-h13own",
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
      -- A real class method: called unbound, it raises on `self`.
      function session:id() return self.task_id end
      return session
    end,
    joblist = function(sid)
      if sid ~= nil then
        return nil, "joblist: not a maki id"
      end
      return {
        { id = 31, pid = 7101, command = "sleep 81", status = "running", session = "session-h13own" },
        { id = 32, pid = 7102, command = "sleep 82", status = "running", session = "session-h13shared" },
        { id = 33, pid = 7103, command = "true", status = "exited", session = "session-h13own" },
      }
    end,
    jobstop = function(id) owned_stopped[#owned_stopped + 1] = id end,
  })
  eq(method_run.ok, false, "a running job of the run's own session is a survivor")
  has(method_run.error, "7101", "the scan names the pid reached through the row's session")
  has(method_run.error, "sleep 81", "the scan names that survivor's command")
  has(method_run.error, "T-20261128-h13", "the scan names the task")
  eq(#owned_stopped, 1, "only the run's own running job is stopped")
  eq(owned_stopped[1], 31, "the stopped job is the run's own")

  -- An empty by-id listing never hides a survivor ---------------------------
  --
  -- The real `joblist(sid)` answers an EMPTY table for a session that owns no
  -- plugin job -- the common case for a run's own session. The scan must not
  -- read that answer as "no survivor": the session-field match on the full
  -- listing is what still reaches the orphan of that session.

  local empty_stopped = {}
  local empty_id_run = runner.run({
    role = "implementer",
    task_id = "T-20261128-h14",
    prompt = "do it",
    ctx = { session = "sess-h14-shared" },
    open_session = function()
      local session = {
        task_id = "session-h14own",
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
      function session:id() return self.task_id end
      return session
    end,
    joblist = function(sid)
      if sid ~= nil then
        -- A valid id this session owns, but no plugin job of its own.
        return {}
      end
      return {
        { id = 41, pid = 7201, command = "sleep 91", status = "running", session = "session-h14own" },
        { id = 42, pid = 7202, command = "sleep 92", status = "running", session = "session-h14-other" },
      }
    end,
    jobstop = function(id) empty_stopped[#empty_stopped + 1] = id end,
  })
  eq(empty_id_run.ok, false, "an empty by-id listing still finds the run's own survivor")
  has(empty_id_run.error, "7201", "the survivor behind the empty listing is named")
  has(empty_id_run.error, "sleep 91", "the survivor's command is named")
  eq(#empty_stopped, 1, "only the run's own running job is stopped")
  eq(empty_stopped[1], 41, "a foreign session's job is never stopped")

  -- An unscoped by-id listing never stops a sibling's job -------------------
  --
  -- A host whose `joblist(id)` ignores its argument returns every session's
  -- jobs. Those rows are still checked against the ids this run owns, so a
  -- sibling's running job is never named nor `jobstop`ped.

  local unscoped_stopped = {}
  local unscoped_run = runner.run({
    role = "implementer",
    task_id = "T-20261128-h15",
    prompt = "do it",
    ctx = { session = "sess-h15-shared" },
    open_session = function()
      local session = {
        task_id = "session-h15own",
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
      function session:id() return self.task_id end
      return session
    end,
    joblist = function()
      return {
        { id = 51, pid = 7301, command = "sleep 93", status = "running", session = "session-h15-other" },
      }
    end,
    jobstop = function(id) unscoped_stopped[#unscoped_stopped + 1] = id end,
  })
  eq(unscoped_run.ok, true, "an unscoped by-id listing of sibling jobs keeps the run green")
  eq(#unscoped_stopped, 0, "a sibling's job is never stopped by an unscoped listing")

  -- The shared ctx session is never scanned ---------------------------------
  --
  -- `background_ctx` gives every task of a parallel run the same `ctx.session`,
  -- and every role request forwards it unchanged. A task that finished must not
  -- `joblist` (let alone `jobstop`) that session, or it would stop its
  -- siblings' running jobs and turn a green 16-way run red.

  local siblings_listed, siblings_stopped = 0, 0
  local sibling_run = runner.run({
    role = "implementer",
    task_id = "T-20261128-h10",
    prompt = "do it",
    ctx = { session = "sess-shared-16" },
    open_session = function()
      return {
        -- A session opened on the shared chat id may well report it back: the
        -- jobs of that id are still not attributable to this task.
        id = function() return "sess-shared-16" end,
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
    end,
    joblist = function()
      siblings_listed = siblings_listed + 1
      return { { id = 11, pid = 5555, command = "sleep 60", status = "running" } }
    end,
    jobstop = function() siblings_stopped = siblings_stopped + 1 end,
  })
  eq(sibling_run.ok, true, "a task does not fail on a sibling's shared-session job")
  eq(siblings_listed, 0, "the shared ctx session is never listed")
  eq(siblings_stopped, 0, "the shared ctx session's jobs are never stopped")

  local anonymous_run = runner.run({
    role = "implementer",
    task_id = "T-20261128-h11",
    prompt = "do it",
    ctx = { session = "sess-shared-anon" },
    open_session = function()
      -- A session that reports no id at all: nothing can be attributed to it.
      return {
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
    end,
    joblist = function()
      siblings_listed = siblings_listed + 1
      return { { id = 12, pid = 5556, command = "sleep 61", status = "running" } }
    end,
    jobstop = function() siblings_stopped = siblings_stopped + 1 end,
  })
  eq(anonymous_run.ok, true, "an id-less session keeps the run green")
  eq(siblings_listed, 0, "an id-less run falls back to the ctx session for nothing")
  eq(siblings_stopped, 0, "an id-less run stops no job")

  -- An escapee is drained on the success and ordinary-failure paths too ------
  --
  -- `setsid sleep 30 &` leaves the check's process group and would be
  -- reparented to init the moment the check's shell exited. The wrapper
  -- therefore keeps the check's own process alive (it becomes a blocking
  -- `tail -f`) until the reaper has walked the tree, so the escapee still has
  -- a parent on EVERY outcome path -- not only on timeout.

  if sh({ "setsid", "--wait", "true" }) == 0 then
    local green_escapee = "setsid sleep 30 >/dev/null 2>&1 & echo $! > green-escapee.pid"
    local green_esc, geerr = checks.run({ green_escapee }, { worktree = work, timeout_ms = 10000 })
    eq(geerr, nil, "green escapee run has no error: " .. tostring(geerr))
    eq(green_esc and green_esc.results[1].code, 0, "the escapee check exits 0")
    eq(green_esc and green_esc.results[1].ok, true, "a green check stays green")
    eq(green_esc and #green_esc.results[1].survivors, 0, "no escapee survives a green check")
    local green_esc_child = read_pid("green-escapee.pid")
    eq(type(green_esc_child), "number", "the green check escaped a child")
    eq(wait_gone(green_esc_child), true,
      "a child that left the group does not outlive a green check")
    local green_named = false
    for _, entry in ipairs(green_esc and green_esc.results[1].reaped or {}) do
      if entry.pid == green_esc_child then
        green_named = true
      end
    end
    eq(green_named, true, "the escapee of a green check is named among the reaped")
    group_dead(green_esc and green_esc.results[1], "green escapee")

    local red_escapee = "setsid sleep 30 >/dev/null 2>&1 & echo $! > red-escapee.pid; false"
    local red_esc, reerr = checks.run({ red_escapee }, { worktree = work, timeout_ms = 10000 })
    eq(reerr, nil, "red escapee run has no error: " .. tostring(reerr))
    eq(red_esc and red_esc.results[1].code, 1, "the escapee check fails with its own code")
    eq(red_esc and red_esc.results[1].cause, nil,
      "an ordinary red check is a plain failure, not a survivor")
    local red_esc_child = read_pid("red-escapee.pid")
    eq(type(red_esc_child), "number", "the red check escaped a child")
    eq(wait_gone(red_esc_child), true,
      "a child that left the group does not outlive a failed check")
    group_dead(red_esc and red_esc.results[1], "red check")

    -- The direct path has no group at all: the parentage walk is the whole
    -- drain, and it must work on the success path too.
    local direct_green = "setsid sleep 30 >/dev/null 2>&1 & echo $! > direct-green.pid"
    local direct_green_run, dgerr = checks.run({ direct_green }, {
      worktree = work,
      setsid = false,
      timeout_ms = 10000,
    })
    eq(dgerr, nil, "direct green run has no error: " .. tostring(dgerr))
    eq(direct_green_run and direct_green_run.results[1].isolation, "direct",
      "the direct-mode check runs without a group")
    eq(direct_green_run and direct_green_run.results[1].code, 0, "the direct check exits 0")
    local direct_green_child = read_pid("direct-green.pid")
    eq(type(direct_green_child), "number", "the direct check escaped a child")
    eq(wait_gone(direct_green_child), true,
      "the ppid walk drains a direct-mode escapee on a green check")
  end

  -- A blind reaper never reports a clean drain ------------------------------
  --
  -- When `ps` cannot be run (missing, broken, hung) the reaper cannot prove
  -- that nothing survived. Returning an empty list would turn the check green
  -- and leak every child it left behind, so the drain degrades to
  -- `unreapable` and the check is not ok.

  local degraded, dgerr2 = checks.run({ "true" }, {
    worktree = work,
    timeout_ms = 10000,
    process_table = function()
      return nil, "ps: not installed on this host"
    end,
  })
  eq(dgerr2, nil, "degraded run has no error: " .. tostring(dgerr2))
  eq(degraded and degraded.results[1].ok, false, "a blind drain does not mark a check ok")
  eq(degraded and degraded.results[1].cause, "unreapable",
    "a blind drain is reported as unreapable")
  has(tostring(degraded and degraded.results[1].error), "ps: not installed",
    "the degraded report names the failure of the process table")

  -- A truncated process table is never a clean drain ------------------------
  --
  -- maki keeps at most the job's `tail` lines per stream (DEFAULT_TAIL = 20) and
  -- flags the result `truncated` when it cut. A `ps -e` table longer than that
  -- tail would arrive as its last rows only: the group's members and the ppid
  -- walk's root could both be missing from it, and a reaper parsing it would
  -- vouch for a drain it never verified. Every helper is therefore started with
  -- an explicit, large tail, and a result maki still flags as truncated is
  -- reported as `unreapable` instead of being read as an empty table.

  local real_jobstart = maki.fn.jobstart
  local real_jobwait = maki.fn.jobwait
  local ps_jobs, ps_tail = {}, nil
  local patched_ok, partial, perr = pcall(function()
    maki.fn.jobstart = function(argv, job_opts)
      local job = real_jobstart(argv, job_opts)
      if type(argv) == "table" and argv[1] == "ps" then
        if job ~= nil then
          ps_jobs[job] = true
        end
        ps_tail = type(job_opts) == "table" and job_opts.tail or nil
      end
      return job
    end
    maki.fn.jobwait = function(job, ms)
      local result = real_jobwait(job, ms)
      if ps_jobs[job] and type(result) == "table" then
        -- Exactly the shape a too-small tail produces: a few rows and the flag.
        result.stdout = "       1       0       1 Ss   init\n"
        result.truncated = true
      end
      return result
    end
    return checks.run({ "true" }, { worktree = work, timeout_ms = 10000 })
  end)
  maki.fn.jobstart = real_jobstart
  maki.fn.jobwait = real_jobwait
  eq(patched_ok, true, "the truncated-table run did not raise: " .. tostring(partial))
  eq(perr, nil, "truncated-table run has no error: " .. tostring(perr))
  eq(type(ps_tail), "number", "the process table helper is started with an explicit tail")
  eq((ps_tail or 0) >= 1000, true, "that tail is large enough for a full ps -e table")
  eq(partial and partial.results[1].ok, false, "a truncated process table does not mark a check ok")
  eq(partial and partial.results[1].cause, "unreapable",
    "a truncated process table is reported as unreapable, not as a clean drain")
  has(tostring(partial and partial.results[1].error), "truncated",
    "the report says the process table was truncated")

  -- The runner's survivor scan is scoped to the run it belongs to -----------
  --
  -- With no session id attributable to the run, the scan must report nothing:
  -- falling back to `maki.session.current()` would list (and stop) another
  -- task's background jobs.

  local foreign_listed = 0
  local scoped = runner.scan_session_jobs({
    joblist = function()
      foreign_listed = foreign_listed + 1
      return { { id = 1, pid = 4242, command = "sleep 30", status = "running" } }
    end,
    jobstop = function() end,
  })
  eq(#scoped, 0, "a scan with no attributable session reports nothing")
  eq(foreign_listed, 0, "the scan does not list another session's jobs")

  local unowned_listed = 0
  local unowned = runner.run({
    role = "implementer",
    task_id = "T-20261128-h9",
    prompt = "do it",
    open_session = function()
      return {
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
    end,
    joblist = function()
      unowned_listed = unowned_listed + 1
      return { { id = 1, pid = 4243, command = "sleep 31", status = "running" } }
    end,
  })
  eq(unowned.ok, true, "a run with no attributable session stays green")
  eq(unowned_listed, 0, "the end-of-run scan does not touch a session the run does not own")

  -- Captured output is read back as a bounded prefix -------------------------
  --
  -- The wrapper redirects the check's streams to files, so the file on disk is
  -- whatever the check wrote: a CI step logging for its whole timeout window
  -- makes it arbitrarily large. Reading it whole would load it into the VM (and
  -- read the disk until it hurts), which the 16-way harness cannot afford, so
  -- only a prefix sized on `max_output` is read. Before this was bounded the
  -- capture went through a whole-file `maki.fs.read`, which a byte-range read
  -- call makes visible here.

  local real_read_bytes = maki.fs.read_bytes
  local captured_lens = {}
  local capped_ok, capped, caperr = pcall(function()
    maki.fs.read_bytes = function(path, read_opts)
      if type(read_opts) == "table" then
        captured_lens[#captured_lens + 1] = read_opts.len
      end
      return real_read_bytes(path, read_opts)
    end
    return checks.run({ "printf abcdefghij" }, { worktree = work, max_output = 4 })
  end)
  maki.fs.read_bytes = real_read_bytes
  eq(capped_ok, true, "the bounded-capture run did not raise: " .. tostring(capped))
  eq(caperr, nil, "bounded-capture run has no error: " .. tostring(caperr))
  eq(capped and capped.results[1].stdout, "abcd",
    "a bounded prefix still truncates to max_output")
  eq(#captured_lens > 0, true, "the capture is read through a bounded byte read")
  local bounded_read = true
  for _, len in ipairs(captured_lens) do
    if type(len) ~= "number" or len > 4096 then
      bounded_read = false
    end
  end
  eq(bounded_read, true, "no capture reads more than a small prefix of the stream")

  -- A session is a userdata, not a table -------------------------------------
  --
  -- `maki.agent.session()` hands back a `maki.agent.Session` USERDATA. A
  -- `type(session) == "table"` guard in the id scan would skip every real
  -- session, leaving the end-of-run survivor scan empty for every 16-way run --
  -- the exact leak it exists to catch. Every member is probed through pcall, so
  -- a userdata is read (and a member it does not have answers nil) instead of
  -- being discarded on its Lua type.

  eq(type(maki.async and maki.async.spawn), "function", "the host spawns userdata handles")
  local spawned = maki.async.spawn(function()
    maki.async.sleep(50)
  end)
  local ud_ok, ud_report = pcall(runner.reap, {
    session = spawned,
    task_id = "T-20261128-h16",
  })
  pcall(function() spawned:cancel() end)
  eq(type(spawned), "userdata", "a host handle is a userdata, like a real session")
  eq(ud_ok, true, "reaping a userdata session does not raise: " .. tostring(ud_report))
  eq(ud_report and ud_report.ok, true,
    "a userdata the run cannot attribute reports no survivor")
  eq(ud_report and ud_report.closed, 1, "the userdata is reaped as a closed session")

  -- A session the run failed to drain is named through the agent registry ----
  --
  -- A real run's job rows carry no session (a plugin/task job never does), so
  -- the registry is the source that actually sees a 16-way leak: `Session:id()`
  -- is the `id` of a `maki.agent.list` entry, and closing a session removes its
  -- entry. A row of ours still listed after close is a session that outlived
  -- the run. The listing is the shared chat's; the match is not, so a sibling
  -- task's session is never named.

  local listed_agents = {}
  local leaked_agents = runner.run({
    role = "implementer",
    task_id = "T-20261128-h17",
    prompt = "do it",
    ctx = { session = "sess-h17-shared" },
    open_session = function()
      local session = {
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
      function session:id() return "session-h17own" end
      return session
    end,
    joblist = function() return {} end,
    agentlist = function(opts)
      listed_agents[#listed_agents + 1] = type(opts) == "table" and opts.session or nil
      return {
        { id = "session-h17own", name = "metronome-implementer", status = "working" },
        { id = "session-h17-sibling", name = "metronome-reviewer", status = "working" },
      }
    end,
  })
  eq(leaked_agents.ok, false, "a session still listed after close fails the run")
  has(leaked_agents.error, "session-h17own", "the surviving session is named by its id")
  has(leaked_agents.error, "T-20261128-h17", "the report names the task")
  eq(tostring(leaked_agents.error):find("session-h17-sibling", 1, true), nil,
    "a sibling task's session is never named")
  eq(#listed_agents, 1, "the registry is listed once per scan")
  eq(listed_agents[1], "sess-h17-shared", "the listing is seeded with the ctx chat id")

  local clean_agents_listed = 0
  local clean_agents = runner.run({
    role = "implementer",
    task_id = "T-20261128-h18",
    prompt = "do it",
    ctx = { session = "sess-h18-shared" },
    open_session = function()
      local session = {
        close = function() end,
        prompt = function() return { text = "done" } end,
      }
      function session:id() return "session-h18own" end
      return session
    end,
    joblist = function() return {} end,
    agentlist = function()
      clean_agents_listed = clean_agents_listed + 1
      return { { id = "session-h18-sibling", name = "metronome-reviewer", status = "working" } }
    end,
  })
  eq(clean_agents.ok, true, "a registry with none of the run's sessions keeps it green")
  eq(clean_agents_listed, 1, "the registry was still consulted")
  eq(#(clean_agents.reaped and clean_agents.reaped.survivors or {}), 0,
    "no survivor is reported for a drained registry")

  -- Cleanup -----------------------------------------------------------------
  --
  -- The workspace holds no journal, so it can be removed: leaving it behind
  -- when it does would hide a real state.lua write from the suite.
  if not maki.fs.read(maki.fs.joinpath(base, "state.jsonl")) then
    maki.fs.rm(base, { recursive = true })
  end
end
