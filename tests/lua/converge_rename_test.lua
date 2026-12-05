-- Tests that the convergence bridge keeps a rename/delete diagnosis verbatim.
--
-- Rename detection used to live in converge.lua. It lives in the engine now, so
-- the bridge must not reinterpret or re-derive anything: whatever sentence the
-- engine prints is the reason the task carries, including the file it names.
-- A fake `metronome` script is the whole evidence.

return function()
  local engine = load_module("engine")
  local base = test_dir("converge-rename")

  local log = maki.fs.joinpath(base, "engine.log")
  local fake = maki.fs.joinpath(base, "metronome")
  maki.fs.write(fake, table.concat({
    "#!/usr/bin/env bash",
    "printf '%s\\n' \"$*\" >> " .. string.format("%q", log),
    "case \"$*\" in",
    "  *T-moved-away*)",
    "    echo 'diverged changed=2 missing=1 unexpected=0 unchanged=0 optional=0'",
    "    echo 'convergence failed: declared but untouched: docs/old.md'",
    "    exit 1",
    "    ;;",
    "  *T-renamed*)",
    "    echo 'converged changed=2 missing=0 unexpected=0 unchanged=0 optional=1'",
    "    exit 0",
    "    ;;",
    "esac",
    "echo 'unexpected task' >&2",
    "exit 2",
    "",
  }, "\n"))
  local function sh(args)
    local job = maki.fn.jobstart(args, { scope = "plugin" })
    local res = maki.fn.jobwait(job, 30000)
    return res and res.exit_code or -1, res and ((res.stdout or "") .. (res.stderr or "")) or "no result"
  end
  local chmod_code, chmod_out = sh({ "chmod", "+x", fake })
  eq(chmod_code, 0, "the fake engine is executable: " .. chmod_out:sub(1, 80))

  -- A declared path moved away stays blocking: the engine names the missing
  -- file and the bridge hands that sentence to the failure path unchanged.
  local moved, moved_err = engine.converge("T-moved-away", {
    binary = fake,
    repo = "/tmp/wt",
    base_ref = "origin/main",
  })
  eq(moved_err, nil, "a divergence is read: " .. tostring(moved_err))
  eq(moved.ok, false, "a moved-away declared path diverges")
  eq(moved.missing, 1, "the missing file is counted")
  has(moved.reason, "declared but untouched: docs/old.md",
    "the engine's rename diagnosis is kept verbatim")

  -- A rename whose destination is declared converges; the allowed file is
  -- reported in the optional count, never turned into a finding here.
  local renamed, renamed_err = engine.converge("T-renamed", {
    binary = fake,
    repo = "/tmp/wt",
    base_ref = "origin/main",
  })
  eq(renamed_err, nil, "a converged rename answers: " .. tostring(renamed_err))
  eq(renamed.ok, true, "the engine's verdict approves the rename")
  eq(renamed.optional, 1, "the declared destination is an allowed change")
  eq(renamed.missing, 0, "the source is not reported missing")

  local argv = maki.fs.read(log) or ""
  has(argv, "converge check --task T-moved-away --repo /tmp/wt --base-ref origin/main",
    "the bridge forwards the branch base the engine compares against")

  rmtree(base)
end
