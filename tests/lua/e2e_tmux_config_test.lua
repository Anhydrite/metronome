-- T0 coherence of the config scripts/e2e-tmux.sh installs (T-20261129-0002).
--
-- The realistic tmux end-to-end harness waits for `deployed`, so the config it
-- installs must make that reachable without a human: auto-merge, auto-deploy,
-- no deploy confirmation, and a `[checks] default` that is green on its own
-- skeleton. A conservative config plus a `deployed` expectation is a harness
-- that contradicts itself, and no run can pass.
--
-- The harness exposes `--print-config`, which writes the exact config a real
-- run installs to stdout and needs no tmux, no gh and no network. This test
-- judges that output, so the coherence is proven in CI in milliseconds instead
-- of after ten minutes of live orchestration. It failed on the pre-fix harness
-- (`--print-config` was an unknown option) and fails again if the config ever
-- drifts back to `npm test` / auto_merge=false / auto_deploy=false /
-- confirm=true.

return function()
  local cwd = maki.uv.cwd()
  local script_path = maki.fs.joinpath(cwd, "scripts", "e2e-tmux.sh")
  local script = maki.fs.read(script_path)
  eq(type(script), "string", "scripts/e2e-tmux.sh exists")

  -- The default check must name a file the harness itself delivers into the
  -- fixture repo; otherwise `node check.js all` is as red as `npm test`.
  has(script, 'cat >"$REPO/check.js"', "the harness delivers the check.js its default check names")

  local job = maki.fn.jobstart(
    { "bash", script_path, "--print-config" },
    { cwd = cwd, scope = "plugin" })
  local res = maki.fn.jobwait(job, 60000)
  eq(type(res), "table", "the harness started")
  eq(res and res.exit_code, 0, "e2e-tmux.sh --print-config exits 0 without tmux, gh or network")

  local out = (res and res.stdout) or ""
  has(out, "[project]", "the printed config has a [project] section")

  -- Parse the printed TOML by section: a value only counts under the section
  -- that owns it, so `confirm = false` cannot pass by sitting in [review].
  local values = {}
  local section = nil
  for line in out:gmatch("[^\n]+") do
    local header = line:match("^%[([%w%._]+)%]$")
    if header then
      section = header
    else
      local key, value = line:match("^([%w_]+)%s*=%s*(.-)%s*$")
      if section and key then
        values[section .. "." .. key] = value
      end
    end
  end

  eq(values["project.base_ref"], '"main"', "the printed config targets base_ref main")
  eq(values["merge.auto_merge"], "true", "the printed config auto-merges")
  eq(values["deploy.auto_deploy"], "true", "the printed config auto-deploys")
  eq(values["deploy.confirm"], "false", "the printed config never waits for a deploy confirmation")
  eq(values["checks.default"], '["node check.js all"]',
    "the checks default is the check the skeleton actually ships")
end
