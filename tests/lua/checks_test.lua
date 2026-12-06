-- Tests for the checks bridge: `engine.checks_run` wraps `metronome checks run`
-- and reads back the report the engine wrote.
--
-- The Lua checks module is gone: the engine spawns the declared commands, bounds
-- both ends of their output and writes `<state>/checks/<task>.json`. This test
-- drives a fake `metronome` binary, so the command shape and the report the
-- bridge returns are proven without a Rust build. One small state journal is
-- still written because tests/run-lua.sh validates it.

return function()
  local engine = load_module("engine")
  local state = load_module("state")

  local base = test_dir("checks")
  local log = maki.fs.joinpath(base, "engine.log")
  local fake = maki.fs.joinpath(base, "metronome")
  maki.fs.write(fake, table.concat({
    "#!/usr/bin/env bash",
    "printf '%s\\n' \"$*\" >> " .. string.format("%q", log),
    "state=''; task=''; cwd=''",
    "while [ $# -gt 0 ]; do",
    "  case \"$1\" in",
    "    --state-dir) state=\"$2\"; shift 2 ;;",
    "    --task) task=\"$2\"; shift 2 ;;",
    "    --cwd) cwd=\"$2\"; shift 2 ;;",
    "    --timeout-secs|--plan) shift 2 ;;",
    "    *) shift ;;",
    "  esac",
    "done",
    "mkdir -p \"$state/checks\"",
    "report=\"$state/checks/$task.json\"",
    "if [ -n \"$cwd\" ] && [ -f \"$cwd/FAIL\" ]; then",
    "  printf '%s\\n' '{\"task\":\"'\"$task\"'\",\"ok\":false,\"ran\":1,\"failed\":[\"false\"],\"results\":[{\"command\":\"false\",\"code\":1,\"ok\":false,\"duration_ms\":1,\"timed_out\":false,\"stdout\":\"\",\"stderr\":\"boom\"}],\"ran_at\":1}' >\"$report\"",
    "  echo \"$task red 1 check(s) report=$report\"",
    "  exit 1",
    "fi",
    "printf '%s\\n' '{\"task\":\"'\"$task\"'\",\"ok\":true,\"ran\":1,\"failed\":[],\"results\":[{\"command\":\"true\",\"code\":0,\"ok\":true,\"duration_ms\":1,\"timed_out\":false,\"stdout\":\"hi\",\"stderr\":\"\"}],\"ran_at\":1}' >\"$report\"",
    "echo \"$task green 1 check(s) report=$report\"",
    "exit 0",
    "",
  }, "\n"))
  local function sh(args)
    local job = maki.fn.jobstart(args, { scope = "plugin" })
    local res = maki.fn.jobwait(job, 30000)
    return res and res.exit_code or -1, res and ((res.stdout or "") .. (res.stderr or "")) or "no result"
  end
  local chmod_code, chmod_out = sh({ "chmod", "+x", fake })
  eq(chmod_code, 0, "the fake engine is executable: " .. chmod_out:sub(1, 80))

  local root = maki.fs.joinpath(base, "state")
  local work = maki.fs.joinpath(base, "work")
  maki.fs.mkdir(root, { parents = true })
  maki.fs.mkdir(work, { parents = true })

  -- Green ---------------------------------------------------------------------

  local green, gerr = engine.checks_run("T-20261205-c001", {
    binary = fake,
    state_dir = root,
    cwd = work,
    timeout_secs = 30,
  })
  eq(gerr, nil, "a green run reads: " .. tostring(gerr))
  eq(green and green.ok, true, "the report is green")
  eq(green and green.ran, 1, "the report counts the checks")
  eq(green and #green.failed, 0, "no failed check")
  eq(green and green.results[1].command, "true", "the command is recorded")
  eq(green and green.report_path, maki.fs.joinpath(root, "checks", "T-20261205-c001.json"),
    "the report path is the file the engine wrote")
  eq(type(maki.fs.read(green.report_path)), "string", "the report file exists")
  local argv = maki.fs.read(log) or ""
  has(argv, "checks run --task T-20261205-c001 --cwd " .. work .. " --state-dir " .. root,
    "the command carries the task, the worktree and the state dir")
  has(argv, "--timeout-secs 30", "the timeout is forwarded")

  -- Red is a verdict, not a read failure --------------------------------------

  maki.fs.write(maki.fs.joinpath(work, "FAIL"), "red\n")
  local red, rerr = engine.checks_run("T-20261205-c001", {
    binary = fake,
    state_dir = root,
    cwd = work,
  })
  eq(rerr, nil, "a red run still answers a report: " .. tostring(rerr))
  eq(red and red.ok, false, "the report is red")
  eq(red and red.failed[1], "false", "the failing command is named")
  eq(red and red.results[1].stderr, "boom", "the failing output is kept")
  eq(maki.fs.read(red.report_path) ~= nil, true, "the red report is on disk")

  -- A refusal is a read failure ------------------------------------------------

  local broken = maki.fs.joinpath(base, "broken")
  maki.fs.write(broken, "#!/usr/bin/env bash\necho 'FAIL no task' >&2\nexit 2\n")
  sh({ "chmod", "+x", broken })
  local absent, aerr = engine.checks_run("T-404", { binary = broken, state_dir = root, cwd = work })
  eq(absent, nil, "a refused run answers no report")
  has(aerr, "checks run refused", "the refusal names the command")
  has(aerr, "no task", "the engine's own finding is kept")

  -- A missing report is named -------------------------------------------------

  local silent = maki.fs.joinpath(base, "silent")
  maki.fs.write(silent, "#!/usr/bin/env bash\nexit 0\n")
  sh({ "chmod", "+x", silent })
  local noreport, nerr = engine.checks_run("T-20261205-c002", {
    binary = silent, state_dir = root, cwd = work,
  })
  eq(noreport, nil, "a green exit with no report is refused")
  has(nerr, "wrote no report", "the failure names the missing report")

  -- The adapter the runtime drives reads the same report file -----------------

  local verifier = engine.verifier()
  local path, perr = verifier.write_report(root, "T-20261205-c001")
  eq(perr, nil, "the verifier names the engine's report: " .. tostring(perr))
  eq(path, maki.fs.joinpath(root, "checks", "T-20261205-c001.json"),
    "the verifier does not write a second report")
  local other, oerr = verifier.write_report(root, "T-20261205-absent")
  eq(other, nil, "a missing report is not invented")
  has(oerr, "no checks report", "the missing report says so")
  local rolled = verifier.rollback({
    git = { reset_hard = function(_, sha) return sha end },
    worktree = work,
    checkpoint = "abc1234",
  })
  eq(rolled and rolled.ok, true, "rollback is a git reset to the checkpoint")
  eq(rolled and rolled.sha, "abc1234", "rollback reports the restored head")

  -- A journal for the harness's schema check -----------------------------------

  local stroot = maki.fs.joinpath(base, "state")
  local created, cerr = state.create(stroot, {
    id = "T-20261205-c001",
    title = "checks",
    status = "ready",
  })
  eq(cerr, nil, "the checks task is created: " .. tostring(cerr))
  eq(created and created.status, "ready", "the task is ready")
end
