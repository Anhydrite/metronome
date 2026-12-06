-- Tests for the convergence bridge in maki/lua/metronome/engine.lua.
--
-- The convergence is the engine's: the plugin asks `metronome converge check`
-- and reads the verdict it prints. Nothing here computes a diff. Every case
-- drives a fake `metronome` script, so the command shape and the parsing are
-- proven without a Rust build.

return function()
  local engine = load_module("engine")
  local base = test_dir("converge")

  local log = maki.fs.joinpath(base, "engine.log")
  local fake = maki.fs.joinpath(base, "metronome")
  maki.fs.write(fake, table.concat({
    "#!/usr/bin/env bash",
    "printf '%s\\n' \"$*\" >> " .. string.format("%q", log),
    "case \"$*\" in",
    "  *T-drift*)",
    "    echo 'diverged changed=3 missing=1 unexpected=1 unchanged=1 optional=1'",
    "    echo 'convergence failed: declared but untouched: src/a.lua; changed outside the plan: src/b.lua; must not change but did: Cargo.toml'",
    "    exit 1",
    "    ;;",
    "  *T-broken*)",
    "    echo 'FAIL cannot read the plan' >&2",
    "    exit 2",
    "    ;;",
    "esac",
    "echo 'converged changed=2 missing=0 unexpected=0 unchanged=0 optional=1'",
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

  -- A converged task is a verdict, not a failure: the engine's counts arrive
  -- under their own names and `ok` is its exit code.
  local met, met_err = engine.converge("T-1", {
    binary = fake,
    repo = "/tmp/wt",
    base_ref = "origin/main",
    plan = ".metronome/plan.json",
    state_dir = "/tmp/state",
  })
  eq(met_err, nil, "a converged task answers: " .. tostring(met_err))
  eq(met.ok, true, "the verdict is the engine's word")
  eq(met.changed, 2, "the changed count is read")
  eq(met.missing, 0, "the missing count is read")
  eq(met.unexpected, 0, "the unexpected count is read")
  eq(met.unchanged, 0, "the unchanged count is read")
  eq(met.optional, 1, "the allowed count is read")
  eq(met.reason, nil, "a converged task has no reason")

  local argv = maki.fs.read(log) or ""
  has(argv, "converge check --task T-1 --repo /tmp/wt --base-ref origin/main"
    .. " --plan .metronome/plan.json --state-dir /tmp/state",
    "the bridge passes the task, the place and the base through")

  -- A divergence is also a verdict: `ok = false` and the engine's own sentence
  -- are kept, file names and all, so the failure policy can name them.
  local drifted, drift_err = engine.converge("T-drift", { binary = fake, repo = "/tmp/wt" })
  eq(drift_err, nil, "a divergence is not a read failure")
  eq(drifted.ok, false, "a diverged task says so")
  eq(drifted.missing, 1, "the missing count is read")
  eq(drifted.unexpected, 1, "the unexpected count is read")
  eq(drifted.unchanged, 1, "the unchanged count is read")
  eq(drifted.optional, 1, "the optional count is read")
  has(drifted.reason, "declared but untouched: src/a.lua", "the reason names a missing file")
  has(drifted.reason, "changed outside the plan: src/b.lua", "the reason names an unexpected file")
  has(drifted.reason, "must not change but did: Cargo.toml", "the reason names a forbidden file")

  -- An engine that cannot answer is a named read failure, never a silent nil.
  local broken, broken_err = engine.converge("T-broken", { binary = fake })
  eq(broken, nil, "a refused convergence answers nothing")
  has(broken_err, "converge check refused", "the read failure names the command")
  has(broken_err, "cannot read the plan", "the read failure keeps the engine's line")

  -- A binary that does not exist is the same named failure.
  local dead, dead_err = engine.converge("T-1", { binary = maki.fs.joinpath(base, "absent") })
  eq(dead, nil, "a missing binary answers nothing")
  has(dead_err, "cannot start", "the failure names the start")

  rmtree(base)
end
