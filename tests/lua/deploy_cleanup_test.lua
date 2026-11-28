-- Tests for the systematic cleanup of a deploy (T-20261128-0003).
--
-- A deploy is the only step that touches the real world, so it is the only one
-- that can leave things behind: a server started by the plan, a bound port, a
-- stale `.git/index.lock` or an interrupted rebase. These tests prove that a
-- run cleans all of it on success and on every failure path, and that a drain
-- carries the follow-up deploy itself instead of leaving it to another caller.
--
-- Everything runs against a throwaway repository and a real bound port, so a
-- leftover process or lock is observed, not assumed.

return function()
  local deploy = load_module("deploy")
  local state = load_module("state")
  local git = load_module("git")

  local base = test_dir("deploy-cleanup")

  local function join(...)
    return maki.fs.joinpath(...)
  end

  local repo = join(base, "repo")
  local root = join(base, "state")
  local tasks_dir = join(base, "tasks")
  local run_state_root = join(base, "runs")
  maki.fs.mkdir(repo, { parents = true })
  maki.fs.mkdir(tasks_dir, { parents = true })
  maki.fs.mkdir(join(root, "checks"), { parents = true })

  -- Helpers -------------------------------------------------------------------

  local function sh(args, cwd)
    local job = maki.fn.jobstart(args, { cwd = cwd, scope = "plugin" })
    local res = maki.fn.jobwait(job, 30000)
    return res and res.exit_code or -1,
      res and ((res.stdout or "") .. (res.stderr or "")) or "no result"
  end

  local function must(args, cwd, label)
    local code, out = sh(args, cwd)
    eq(code, 0, label .. ": " .. tostring(out):sub(1, 400))
    return out
  end

  local function sleep_ms(ms)
    if type(maki.uv) == "table" and type(maki.uv.sleep) == "function" then
      maki.uv.sleep(ms)
    end
  end

  local function port_listening(port)
    local code, out = sh({ "ss", "-ltnpH", "sport = :" .. tostring(port) }, base)
    return code == 0 and out:find("pid=", 1, true) ~= nil
  end

  local function free_port(start)
    local port = start
    while port < start + 400 do
      if not port_listening(port) then
        return port
      end
      port = port + 1
    end
    return start
  end

  local function wait_port_free(port)
    for _ = 1, 40 do
      if not port_listening(port) then
        return true
      end
      sleep_ms(50)
    end
    return not port_listening(port)
  end

  local function write_plan(lines)
    maki.fs.write(join(repo, "deploy.md"), table.concat(lines, "\n") .. "\n")
  end

  -- A real repository: the residue tests need real git directories, and the
  -- deploy runs need a worktree `git status` can judge.
  must({ "git", "init", "-q", "-b", "main" }, repo, "git init")
  must({ "git", "-C", repo, "config", "user.email", "cleanup@example.com" }, base, "git email")
  must({ "git", "-C", repo, "config", "user.name", "Cleanup Test" }, base, "git name")
  maki.fs.write(join(repo, "README.md"), "# cleanup\n")
  must({ "git", "-C", repo, "add", "." }, base, "git add")
  must({ "git", "-C", repo, "commit", "-q", "-m", "init" }, base, "git commit")

  -- git.cleanup_residue -------------------------------------------------------

  -- Build a real interrupted rebase: a stale index.lock on top of it makes the
  -- worktree unusable exactly as a kill mid-rebase would.
  maki.fs.write(join(repo, "f.txt"), "base\n")
  must({ "git", "-C", repo, "add", "f.txt" }, base, "add f.txt")
  must({ "git", "-C", repo, "commit", "-q", "-m", "base f" }, base, "commit base f")
  must({ "git", "-C", repo, "checkout", "-q", "-b", "feature" }, base, "branch feature")
  maki.fs.write(join(repo, "f.txt"), "feature\n")
  must({ "git", "-C", repo, "add", "f.txt" }, base, "add feature f")
  must({ "git", "-C", repo, "commit", "-q", "-m", "feature f" }, base, "commit feature f")
  must({ "git", "-C", repo, "checkout", "-q", "main" }, base, "back to main")
  maki.fs.write(join(repo, "f.txt"), "main\n")
  must({ "git", "-C", repo, "add", "f.txt" }, base, "add main f")
  must({ "git", "-C", repo, "commit", "-q", "-m", "main f" }, base, "commit main f")
  must({ "git", "-C", repo, "checkout", "-q", "feature" }, base, "back to feature")

  local rebase_code = sh({ "git", "-C", repo, "rebase", "main" }, base)
  eq(rebase_code ~= 0, true, "the conflicting rebase fails and stops")
  eq(maki.fs.metadata(join(repo, ".git", "rebase-merge")) ~= nil, true,
    "an interrupted rebase leaves .git/rebase-merge behind")
  -- A stale lock and a REBASE_HEAD are exactly the residue a killed child
  -- leaves; create both so their removal is proven, not inferred.
  must({ "touch", join(repo, ".git", "index.lock") }, base, "stale index.lock")
  maki.fs.write(join(repo, ".git", "REBASE_HEAD"), "0000000000000000000000000000000000000000\n")
  local cleaned = git.cleanup_residue(repo)
  eq(type(cleaned), "table", "cleanup_residue returns a list")
  local seen = {}
  for _, item in ipairs(cleaned) do
    seen[tostring(item)] = true
  end
  eq(seen["index.lock"], true, "the list names the removed index.lock")
  eq(seen["REBASE_HEAD"], true, "the list names the removed REBASE_HEAD")
  eq(seen["rebase:rebase-merge"], true, "the list names the aborted rebase")
  eq(maki.fs.metadata(join(repo, ".git", "index.lock")), nil, "the stale index.lock is gone")
  eq(maki.fs.metadata(join(repo, ".git", "REBASE_HEAD")), nil, "REBASE_HEAD is gone")
  eq(maki.fs.metadata(join(repo, ".git", "rebase-merge")), nil,
    "the rebase directory is gone")

  local status_code, status_out = sh({ "git", "-C", repo, "status", "--porcelain" }, base)
  eq(status_code, 0, "git status works after the cleanup: " .. status_out:sub(1, 200))
  eq(status_out:find("rebase", 1, true), nil, "no rebase is reported as in progress")
  eq(maki.fs.metadata(join(repo, ".git", "index.lock")), nil,
    "git status did not recreate the lock")

  local again = git.cleanup_residue(repo)
  eq(#again, 0, "a clean worktree has nothing left to clean")

  local raised, value = pcall(git.cleanup_residue, join(base, "does-not-exist"))
  eq(raised, true, "cleanup_residue never raises on a missing worktree")
  eq(type(value), "table", "a missing worktree still yields a list")

  -- Deploy fixtures -----------------------------------------------------------

  local MERGED_PR = {
    number = 17,
    url = "https://github.com/example/shop/pull/17",
    state = "merged",
  }

  local function write_checks(id, ok_value)
    maki.fs.write(join(root, "checks", id .. ".json"), maki.json.encode({
      at = "2026-11-28T00:00:00Z",
      task_id = id,
      ok = ok_value,
      rolled_back = false,
      ran = 1,
      results = { { command = "true", code = ok_value and 0 or 1, ok = ok_value } },
    }))
  end

  local function make_task(id, extra)
    local task = {
      id = id,
      title = "Cleanup " .. id,
      status = "merged",
      checks = { "true" },
      pr = MERGED_PR,
    }
    for key, value in pairs(extra or {}) do
      task[key] = value
    end
    local created, err = state.create(root, task)
    eq(err, nil, id .. ": task created: " .. tostring(err))
    return created
  end

  local function opts_for(id, extra)
    local opts = {
      task_id = id,
      state = state,
      root = root,
      repo = repo,
      tasks_dir = tasks_dir,
      state_root = run_state_root,
      ctx = "deploy-cleanup-ctx",
      git = git,
    }
    for key, value in pairs(extra or {}) do
      opts[key] = value
    end
    return opts
  end

  -- Deploy: success cleans the process and the port --------------------------

  local port_success = free_port(39100)
  write_plan({
    "# Deploy plan",
    "",
    "port: " .. port_success,
    "",
    "```sh",
    "echo deploy-step-ok",
    "python3 -m http.server " .. port_success .. " --bind 127.0.0.1 >/dev/null 2>&1 &",
    "sleep 0.3",
    "echo deploy-server-started",
    "```",
  })

  local id_ok = "T-20261128-clean-ok"
  make_task(id_ok)
  write_checks(id_ok, true)

  local ok_run = deploy.run(opts_for(id_ok, {
    script = true,
    confirm = false,
    confirmed = true,
    timeout_ms = 20000,
  }))
  eq(ok_run.ok, true, "the script deploy succeeds: " .. tostring(ok_run.error))
  eq(ok_run.deployed, true, "the successful deploy is reported deployed")
  eq(type(ok_run.cleanup), "table", "the run carries a cleanup summary")
  eq(wait_port_free(port_success), true, "the port the plan bound is released")
  eq(sh({ "pgrep", "-f", "http.server " .. port_success }, base) ~= 0, true,
    "the server the plan started is gone")
  eq(#(ok_run.cleanup.processes or {}) >= 1, true,
    "the cleanup reports the pid it terminated")

  local ok_log = maki.fs.read(ok_run.log) or ""
  has(ok_log, "deploy-step-ok", "the deploy log carries the script output")
  has(ok_log, "deploy-server-started", "the deploy log carries the full output")
  has(ok_log, "## Cleanup", "the deploy log carries the cleanup summary")
  has(ok_log, "ports: " .. port_success, "the cleanup summary names the released port")

  -- Deploy: a non-zero script still cleans ------------------------------------

  local port_fail = free_port(port_success + 1)
  write_plan({
    "# Deploy plan",
    "",
    "port: " .. port_fail,
    "",
    "```sh",
    "python3 -m http.server " .. port_fail .. " --bind 127.0.0.1 >/dev/null 2>&1 &",
    "sleep 0.3",
    "echo about-to-fail",
    "exit 3",
    "```",
  })

  local id_fail = "T-20261128-clean-script-fail"
  make_task(id_fail)
  write_checks(id_fail, true)

  local fail_run = deploy.run(opts_for(id_fail, {
    script = true,
    confirm = false,
    confirmed = true,
    timeout_ms = 20000,
  }))
  eq(fail_run.ok, false, "a non-zero script fails the deploy")
  has(fail_run.error, "exited 3", "the failure names the script exit code")
  eq(wait_port_free(port_fail), true, "a failing script still releases its port")
  eq(sh({ "pgrep", "-f", "http.server " .. port_fail }, base) ~= 0, true,
    "a failing script still kills the server it started")
  eq(state.load(root).tasks[id_fail].status, "failed", "the failed deploy fails the task")
  local fail_log = maki.fs.read(fail_run.log) or ""
  has(fail_log, "about-to-fail", "the failure log carries the script output")
  has(fail_log, "## Cleanup", "the failure log carries the cleanup summary")

  -- Deploy: a runner KO still removes git residue -----------------------------

  write_plan({ "# Deploy plan", "", "1. run the deploy script by hand" })

  local id_ko = "T-20261128-clean-runner-ko"
  make_task(id_ko)
  write_checks(id_ko, true)
  must({ "touch", join(repo, ".git", "index.lock") }, base, "stale index.lock")

  local ko_run = deploy.run(opts_for(id_ko, {
    confirmed = true,
    runner = function()
      return { ok = false, error = "runner boom", text = "half done\n" }
    end,
  }))
  eq(ko_run.ok, false, "a runner KO fails the deploy")
  eq(maki.fs.metadata(join(repo, ".git", "index.lock")), nil,
    "a runner KO removes the stale index.lock")
  local ko_residue = false
  for _, item in ipairs(ko_run.cleanup.residue or {}) do
    if tostring(item) == "index.lock" then
      ko_residue = true
    end
  end
  eq(ko_residue, true, "the runner-KO cleanup summary names the removed lock")

  -- Deploy: a refused transition still cleans ---------------------------------

  local refusing = {}
  for key, value in pairs(state) do
    refusing[key] = value
  end
  refusing.transition = function(state_root, task_id, to, extra)
    if to == "deployed" then
      return nil, "deployed transition refused by test"
    end
    return state.transition(state_root, task_id, to, extra)
  end

  local id_trans = "T-20261128-clean-transition"
  make_task(id_trans)
  write_checks(id_trans, true)
  must({ "touch", join(repo, ".git", "index.lock") }, base, "stale index.lock")

  local trans_run = deploy.run(opts_for(id_trans, {
    state = refusing,
    confirmed = true,
    runner = function()
      return { ok = true, text = "deployed, then refused\n" }
    end,
  }))
  eq(trans_run.ok, false, "a refused transition fails the deploy")
  has(trans_run.error, "refused", "the refusal names the transition")
  eq(maki.fs.metadata(join(repo, ".git", "index.lock")), nil,
    "a refused transition removes the stale index.lock")
  local trans_log = maki.fs.read(trans_run.log) or ""
  has(trans_log, "deployed, then refused", "the refused-transition log keeps the runner output")
  has(trans_log, "## Cleanup", "the refused-transition log carries the cleanup summary")

  -- Deploy: a raising plan does not skip the cleanup ---------------------------

  -- The plan is an injected call and may raise. The contract is a result table
  -- and the cleanup must still run: a raise before the runner is exactly the
  -- case a bare `M.plan` outside a pcall used to turn into "no result at all",
  -- leaving the residue behind.
  local id_raise = "T-20261128-clean-plan-raise"
  make_task(id_raise)
  write_checks(id_raise, true)
  must({ "touch", join(repo, ".git", "index.lock") }, base, "stale index.lock before the raise")

  local real_plan = deploy.plan
  deploy.plan = function()
    error("plan boom")
  end
  local raise_ok, raise_run = pcall(deploy.run, opts_for(id_raise, {
    confirmed = true,
    runner = function()
      return { ok = true, text = "should never run\n" }
    end,
  }))
  deploy.plan = real_plan
  eq(raise_ok, true, "a raising plan does not raise out of run()")
  eq(type(raise_run), "table", "a raising plan still yields a result table")
  eq(raise_run.ok, false, "a raising plan fails the deploy")
  has(raise_run.error, "plan boom", "the failure carries the raise message")
  eq(type(raise_run.cleanup), "table", "a raising plan still carries a cleanup summary")
  eq(maki.fs.metadata(join(repo, ".git", "index.lock")), nil,
    "a raising plan still removes the stale index.lock")

  -- Drain: the follow-up is performed by the same call ------------------------

  write_plan({ "# Deploy plan", "", "1. run the deploy script by hand" })

  local function drain_opts(extra)
    extra = extra or {}
    local opts = opts_for("", extra)
    opts.task = nil
    opts.task_id = nil
    return opts
  end

  local id_follow_a = "T-20261128-drain-follow-a"
  local id_follow_b = "T-20261128-drain-follow-b"
  make_task(id_follow_a)
  make_task(id_follow_b)
  write_checks(id_follow_a, true)
  write_checks(id_follow_b, true)
  state.set_deploy_pending(root, "follow-a")

  local follow_calls = 0
  local followed = deploy.drain(drain_opts({
    confirmed = true,
    resolve = function(pending)
      if pending.base == "follow-a" then
        return id_follow_a
      end
      if pending.base == "follow-b" then
        return id_follow_b
      end
      return nil
    end,
    runner = function()
      follow_calls = follow_calls + 1
      if follow_calls == 1 then
        -- A merge lands while the first deploy runs.
        state.set_deploy_pending(root, "follow-b")
      end
      return { ok = true, text = "follow deploy " .. follow_calls .. "\n" }
    end,
  }))
  eq(followed.ok, true, "the draining call succeeds: " .. tostring(followed.error))
  eq(follow_calls, 2, "the newer base is drained in the same call")
  eq(followed.follow_up_rounds, 2, "the drain reports both rounds")
  eq(type(followed.first), "table", "the drain keeps the first round for the caller")
  eq(state.deploy_pending(root), nil, "the followed-up base is cleared")
  eq(state.deploy_lock(root), nil, "the drain releases the lock after both rounds")
  eq(state.load(root).tasks[id_follow_a].status, "deployed", "the first task is deployed")
  eq(state.load(root).tasks[id_follow_b].status, "deployed", "the follow-up task is deployed")

  -- Drain: the follow-up loop is bounded --------------------------------------

  local max_follow_ups = deploy.DRAIN_FOLLOW_UP_MAX
  eq(type(max_follow_ups), "number", "the follow-up bound is a documented constant")
  eq(max_follow_ups >= 1, true, "the follow-up bound is at least one round")

  local loop_ids = {}
  for i = 0, max_follow_ups do
    local id = "T-20261128-drain-loop-" .. i
    loop_ids[i] = id
    make_task(id)
    write_checks(id, true)
  end
  state.set_deploy_pending(root, "loop-0")

  local loop_calls = 0
  local bounded = deploy.drain(drain_opts({
    confirmed = true,
    resolve = function(pending)
      local number = tonumber(tostring(pending.base):match("loop%-(%d+)"))
      return number and loop_ids[number] or nil
    end,
    runner = function()
      loop_calls = loop_calls + 1
      -- Every deploy is overtaken by yet another merge: a pathological burst.
      state.set_deploy_pending(root, "loop-" .. loop_calls)
      return { ok = true, text = "loop deploy " .. loop_calls .. "\n" }
    end,
  }))
  eq(loop_calls, max_follow_ups, "the follow-up loop stops at the documented bound")
  eq(bounded.follow_up_rounds, max_follow_ups, "the drain reports the bounded number of rounds")
  eq(bounded.bounded, true, "the drain says the bound was reached")
  eq(bounded.follow_up, true, "a base is still owed after the bound")
  eq(state.deploy_pending(root).base, "loop-" .. max_follow_ups,
    "the base owed after the bound survives for the next drain")
  eq(state.deploy_lock(root), nil, "the bounded drain still releases the lock")
  state.clear_deploy_pending(root)

  -- Drain: the follow-up is the default, not an option -------------------------

  local id_legacy_a = "T-20261128-drain-legacy-a"
  local id_legacy_b = "T-20261128-drain-legacy-b"
  make_task(id_legacy_a)
  make_task(id_legacy_b)
  write_checks(id_legacy_a, true)
  write_checks(id_legacy_b, true)
  state.set_deploy_pending(root, "legacy-a")

  local legacy_calls = 0
  local legacy = deploy.drain(drain_opts({
    confirmed = true,
    resolve = function(pending)
      if pending.base == "legacy-a" then
        return id_legacy_a
      end
      if pending.base == "legacy-b" then
        return id_legacy_b
      end
      return nil
    end,
    runner = function()
      legacy_calls = legacy_calls + 1
      if legacy_calls == 1 then
        state.set_deploy_pending(root, "legacy-b")
      end
      return { ok = true, text = "legacy\n" }
    end,
  }))
  eq(legacy.ok, true, "a drain without options succeeds: " .. tostring(legacy.error))
  eq(legacy_calls, 2, "a drain without options still performs the follow-up itself")
  eq(legacy.follow_up_rounds, 2, "the default drain reports both rounds")
  eq(state.deploy_pending(root), nil, "the default drain clears the followed-up base")
  eq(state.load(root).tasks[id_legacy_b].status, "deployed",
    "the base that landed during the run is deployed without another caller")
  eq(state.deploy_lock(root), nil, "the default drain releases the lock")
  state.clear_deploy_pending(root)

  -- Drain: an explicit opt-out keeps a single round ----------------------------

  local id_optout_a = "T-20261128-drain-optout-a"
  local id_optout_b = "T-20261128-drain-optout-b"
  make_task(id_optout_a)
  make_task(id_optout_b)
  write_checks(id_optout_a, true)
  write_checks(id_optout_b, true)
  state.set_deploy_pending(root, "optout-a")

  local optout_calls = 0
  local optout = deploy.drain(drain_opts({
    confirmed = true,
    follow_up = false,
    resolve = function(pending)
      return pending.base == "optout-a" and id_optout_a or nil
    end,
    runner = function()
      optout_calls = optout_calls + 1
      state.set_deploy_pending(root, "optout-b")
      return { ok = true, text = "optout\n" }
    end,
  }))
  eq(optout.ok, true, "the opt-out drain succeeds: " .. tostring(optout.error))
  eq(optout_calls, 1, "follow_up = false runs exactly one deploy")
  eq(optout.follow_up, true, "the opt-out drain still reports the owed follow-up")
  eq(optout.follow_up_rounds, 1, "the opt-out drain reports a single round")
  eq(state.deploy_pending(root).base, "optout-b", "the opt-out drain leaves the newer base")
  eq(state.deploy_lock(root), nil, "the opt-out drain releases the lock")
  state.clear_deploy_pending(root)

  -- Ports: only a real annotation is a port ------------------------------------

  local ports = deploy.declared_ports(table.concat({
    "report: 42",
    "support 8080",
    "import 3000",
    "port: 4321",
    "PORT=8765",
    "open http://localhost:5555/",
  }, "\n"))
  local port_seen = {}
  for _, port in ipairs(ports) do
    port_seen[port] = true
  end
  eq(port_seen[42], nil, "an incidental number after 'report' is not a port")
  eq(port_seen[8080], nil, "an incidental number after 'support' is not a port")
  eq(port_seen[3000], nil, "an incidental number after 'import' is not a port")
  eq(port_seen[4321], true, "an explicit 'port:' annotation is a port")
  eq(port_seen[8765], true, "an explicit 'PORT=' annotation is a port")
  eq(port_seen[5555], true, "a localhost URL is a port")

  -- Residue: a lock held by a live process is not removed ----------------------

  local live_lock = join(repo, ".git", "index.lock")
  maki.fs.write(live_lock, "")
  -- A live child opens the file and keeps it open: exactly what git does while
  -- it holds the lock. It reports its pid through a file.
  local holder_pidfile = join(base, "lock-holder.pid")
  pcall(maki.fs.rm, holder_pidfile, { force = true })
  local started, start_out = sh({ "sh", "-c",
    "( exec 3<>" .. live_lock .. "; exec sleep 30 ) >/dev/null 2>&1 & echo $! > "
      .. holder_pidfile }, base)
  eq(started, 0, "the lock holder starts: " .. tostring(start_out):sub(1, 200))
  local holder_pid = nil
  for _ = 1, 40 do
    local text = maki.fs.read(holder_pidfile)
    holder_pid = tonumber((tostring(text or ""):gsub("%s+", "")))
    if holder_pid then
      break
    end
    sleep_ms(50)
  end
  eq(type(holder_pid), "number", "the lock holder reports its pid")
  -- The background subshell writes its pid before it opens the file; wait for
  -- the open to be visible so the probe is exercised, not raced.
  local holding = false
  for _ = 1, 60 do
    local code = sh({ "lsof", "-t", "--", live_lock }, base)
    if code == 0 then
      holding = true
      break
    end
    sleep_ms(50)
  end
  eq(holding, true, "the live holder has the lock open")
  if holder_pid then
    local held = git.cleanup_residue(repo)
    eq(maki.fs.metadata(live_lock) ~= nil, true,
      "a lock held by a live process is not deleted")
    local held_cleaned, held_skipped = false, false
    for _, item in ipairs(held) do
      if tostring(item) == "index.lock" then
        held_cleaned = true
      end
    end
    for _, item in ipairs(held.skipped or {}) do
      if tostring(item):find("index.lock", 1, true) then
        held_skipped = true
      end
    end
    eq(held_cleaned, false, "the held lock is not reported as cleaned")
    eq(held_skipped, true, "the held lock is reported as skipped")
    sh({ "kill", "-KILL", tostring(holder_pid) }, base)
    for _ = 1, 60 do
      if maki.fs.metadata("/proc/" .. tostring(holder_pid)) == nil then
        break
      end
      sleep_ms(50)
    end
  end
  local after_holder = git.cleanup_residue(repo)
  local after_seen = false
  for _, item in ipairs(after_holder) do
    if tostring(item) == "index.lock" then
      after_seen = true
    end
  end
  eq(after_seen, true, "the lock becomes residue once its holder is gone")
  eq(maki.fs.metadata(live_lock), nil, "the released lock is cleaned")
end
