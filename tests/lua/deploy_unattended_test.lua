-- Tests for the unattended deploy gate (`[deploy] confirm`) of runtime.lua and
-- deploy.lua.
--
-- Regression: every auto-deploy call site in runtime.lua passed
-- `confirm = false, confirmed = true` unconditionally. A project that keeps
-- `[deploy] confirm = true` was therefore deployed by the drain without a
-- human, while the stress harness (`confirm = false`) is the only project that
-- may deploy unattended. The contract these cases pin:
--
--   * `confirm = true`: a merged task stays `merged`, the wait is journaled as
--     a note, and no `deploying` / `deployed` status is ever written;
--   * `confirm = false` + `auto_deploy = true`: the merge path deploys without
--     any human, and the task reaches `deployed`;
--   * the unattended path stays behind the existing guard: red checks on the
--     merged base never deploy.

return function()
  local runtime = load_module("runtime")
  local state = load_module("state")
  local deploy = load_module("deploy")

  local base = test_dir("deploy-unattended")
  local root = maki.fs.joinpath(base, "state")
  local repo = maki.fs.joinpath(base, "repo")
  local config = maki.fs.joinpath(root, "config.toml")

  local TASK = "T-20261128-0001"
  local MERGED_PR = {
    number = 42,
    url = "https://example.test/shop/pull/42",
    state = "merged",
  }

  -- What the project config carries; each case flips `confirm`.
  local settings = { confirm = true }

  local function remove_tree(path)
    local entries = maki.fs.dir(path)
    if not entries then
      return
    end
    for _, entry in ipairs(entries) do
      maki.fs.rm(maki.fs.joinpath(path, entry[1]), { recursive = true })
    end
  end

  local function write_checks(ok)
    maki.fs.mkdir(maki.fs.joinpath(root, "checks"), { parents = true })
    maki.fs.write(maki.fs.joinpath(root, "checks", TASK .. ".json"), maki.json.encode({
      at = "2026-11-28T00:00:00Z",
      task_id = TASK,
      ok = ok,
      rolled_back = false,
      ran = 1,
      results = { { command = "true", code = ok and 0 or 1, ok = ok } },
    }))
  end

  -- A fresh journal, merged base and deploy plan for one case. The task itself
  -- is created by the qualifier's `apply`, exactly like a real run.
  local function reset(opts)
    remove_tree(root)
    remove_tree(repo)
    maki.fs.mkdir(root, { parents = true })
    maki.fs.mkdir(repo, { parents = true })
    maki.fs.write(config, "[project]\nrepo = \"" .. repo .. "\"\nbase_ref = \"main\"\n")
    maki.fs.write(maki.fs.joinpath(repo, "deploy.md"),
      "# Deploy plan\n\n```sh\ntrue\n```\n")
    write_checks((opts and opts.checks_ok) ~= false)
  end

  local function build()
    local paths = {
      repo = repo,
      root = root,
      tasks = maki.fs.joinpath(root, "tasks"),
      worktrees = maki.fs.joinpath(root, "worktrees"),
      runs = maki.fs.joinpath(root, "runs"),
      prompts = maki.fs.joinpath(root, "prompts"),
      config = config,
    }
    local rt, err = runtime.new({
      config = {
        load = function()
          return {
            project = { repo = repo, base_ref = "main", max_parallel = 1 },
            checks = { default = { "true" }, timeout_secs = 10 },
            merge = { method = "squash", auto_merge = true },
            review = { max_rounds = 3 },
            deploy = {
              auto_deploy = true,
              confirm = settings.confirm,
              plan_file = "deploy.md",
            },
          }
        end,
      },
      roles = {
        session_opts = function()
          return { system = "", model_spec = "test/model", thinking = "low", tools = {} }
        end,
      },
      state = state,
      implement = { run = function() return { ok = true } end, read_sheet = function() return {} end },
      verifier = {
        verify = function() return { ok = true } end,
        write_report = function() end,
      },
      engine = { converge = function() return { ok = true } end },
      review = { review = function() return { ok = true, approved = true } end },
      git = {},
      merge = { run = function() return { ok = true } end },
      -- The real deploy module: the case exercises the whole gate, not a stub.
      deploy = deploy,
      pipeline = { tick = function() return { ok = true, started = {} } end },
      qualify = {
        next_id = function() return TASK end,
        apply = function(st, task_root)
          local created, cerr = state.create(task_root, {
            id = TASK,
            title = "deploy me",
            status = "merged",
            phase = "merge",
            checks = { "true" },
            pr = MERGED_PR,
            base_ref = "main",
          })
          eq(created ~= nil, true, "the merged task is seeded: " .. tostring(cerr))
          return { ok = true, tasks = { state.load(task_root).tasks[TASK] } }
        end,
      },
      questions = { round = function() return nil end },
      analyze = { gate = function() return { ok = true } end },
      calibrate = {},
      fence = {},
      mode = {},
      paths = function() return paths end,
      -- Run the background pass inline: the case observes the drain's result.
      spawn = function(fn) fn() end,
      runner = { run = function() return { ok = true, text = "" } end },
      wait_turn_end = false,
    })
    eq(rt ~= nil, true, "the runtime is wired: " .. tostring(err))
    return rt
  end

  -- The statuses the journal actually recorded for the task.
  local function journal_status(status)
    local text = maki.fs.read(maki.fs.joinpath(root, "state.jsonl")) or ""
    for line in text:gmatch("[^\n]+") do
      local event = state.parse_line(line)
      if event and event.kind == "status" and event.task_id == TASK
        and event.status == status then
        return true
      end
    end
    return false
  end

  local function journal_note(text_wanted)
    local loaded = state.load(root)
    local task = loaded and loaded.tasks and loaded.tasks[TASK] or nil
    for _, note in ipairs(type(task) == "table" and task.notes or {}) do
      if note == text_wanted then
        return true
      end
    end
    return false
  end

  local function current_status()
    local loaded = state.load(root)
    local task = loaded and loaded.tasks and loaded.tasks[TASK] or nil
    return type(task) == "table" and task.status or nil
  end

  local function deploy_case()
    local rt = build()
    local submitted = rt.submit({ intention = "deploy me", fast = true }, { session = "S1" })
    eq(submitted and submitted.ok, true,
      "the submit reaches the merged base: " .. tostring(submitted and submitted.error))
    return rt, rt.last_background
  end

  -- confirm = true: the drain must not confirm on the human's behalf ----------

  settings.confirm = true
  reset()
  local _, background = deploy_case()

  eq(current_status(), "merged", "confirm=true leaves the merged task undeployed")
  eq(journal_status("deploying"), false, "confirm=true never writes `deploying`")
  eq(journal_status("deployed"), false, "confirm=true never writes `deployed`")
  eq(journal_note(deploy.CONFIRMATION_NOTE), true,
    "confirm=true journals the pending confirmation")
  eq(type(background), "table", "the background pass reports its result")
  eq(background and background.deployed, false,
    "confirm=true reports that nothing was deployed")

  -- confirm = false: the harness path deploys with no human -------------------

  settings.confirm = false
  reset()
  local _, unattended = deploy_case()

  eq(current_status(), "deployed", "confirm=false deploys the merged task unattended")
  eq(journal_status("deploying"), true, "confirm=false walks the task to `deploying`")
  eq(journal_status("deployed"), true, "confirm=false walks the task to `deployed`")
  eq(journal_note(deploy.CONFIRMATION_NOTE), false,
    "confirm=false never records a pending confirmation")
  eq(unattended and unattended.deployed, true,
    "confirm=false reports the deployment")

  -- The unattended path keeps the guard: red checks never deploy --------------

  settings.confirm = false
  reset({ checks_ok = false })
  local _, guarded = deploy_case()

  eq(current_status(), "merged", "red checks keep the task merged even when unattended")
  eq(journal_status("deploying"), false, "red checks never start a deploy")
  eq(journal_status("deployed"), false, "red checks never reach `deployed`")
  eq(guarded and guarded.deployed, false, "red checks report no deployment")
end
