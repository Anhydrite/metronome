-- End-to-end driver for scripts/e2e.sh (REQ-20261114-43).
--
-- Runs inside maki's Lua host against a throwaway repository created by the
-- shell script. It composes the real modules through the whole lifecycle:
-- init (config), submit (qualification), questions, analysis, scheduling,
-- implementation, checks, convergence, review, PR, merge, deploy, resume and
-- the protected-path guard. Model turns are injected runners; git, state and
-- the fake `gh` are real.

local E2E = maki.uv.os_getenv("E2E_DIR")
local REPO = maki.uv.os_getenv("E2E_REPO")
local STATE_ROOT = maki.uv.os_getenv("E2E_STATE")
local TASKS_DIR = maki.uv.os_getenv("E2E_TASKS")
local WORKTREES = maki.uv.os_getenv("E2E_WORKTREES")
local RUNS = maki.uv.os_getenv("E2E_RUNS")
local CONFIG_PATH = maki.uv.os_getenv("E2E_CONFIG")
local RESULT = maki.uv.os_getenv("E2E_RESULT")
local PORT = tonumber(maki.uv.os_getenv("E2E_PORT") or "")
local NEG_STATE = maki.uv.os_getenv("E2E_NEG_STATE")

local state = load_module("state")
local git = load_module("git")
local config = load_module("config")
local qualify = load_module("qualify")
local questions = load_module("questions")
local analyze = load_module("analyze")
local pipeline = load_module("pipeline")
local implement = load_module("implement")
local engine = load_module("engine")

-- The checks are the engine's now: this bridge runs the task's declared checks
-- and reads the report back. merge.lua still takes a checks table, so the same
-- bridge is what it gets.
local checks_bridge = {
  run = function(_, opts)
    opts = opts or {}
    local timeout_secs = opts.timeout_secs
    if not timeout_secs and opts.timeout_ms then
      timeout_secs = math.floor(opts.timeout_ms / 1000)
    end
    return engine.checks_run(opts.task_id, {
      binary = maki.uv.os_getenv("E2E_ENGINE") or nil,
      cwd = opts.worktree or opts.cwd,
      state_dir = opts.root or opts.state_dir,
      timeout_secs = timeout_secs,
    })
  end,
  write_report = function(root, task_id)
    local path = maki.fs.joinpath(root, "checks", tostring(task_id) .. ".json")
    if maki.fs.read(path) then
      return path
    end
    return nil, "no checks report at " .. path
  end,
}
local review = load_module("review")
local merge = load_module("merge")
local deploy = load_module("deploy")
local fence = load_module("fence")

local out = {}
local failed = false

local function ok(name)
  out[#out + 1] = "ok[" .. name .. "]"
end

local function fail(msg)
  failed = true
  out[#out + 1] = "FAIL: " .. tostring(msg)
end

local function check(cond, name, detail)
  if cond then
    ok(name)
  else
    fail(name .. (detail ~= nil and (": " .. tostring(detail)) or ""))
  end
end

local function finish()
  out[#out + 1] = failed and "FAIL" or "PASS"
  maki.fs.write(RESULT, table.concat(out, "\n") .. "\n")
end

local function read(path)
  return maki.fs.read(path)
end

local function write(path, text)
  local dir = path:match("^(.*)/[^/]+$")
  if dir then
    maki.fs.mkdir(dir, { parents = true })
  end
  return maki.fs.write(path, text)
end

local SESSION = {
  system = "e2e-system",
  model_spec = "e2e/model",
  thinking = "low",
  tools = { "read", "write", "run" },
}

-- Init -----------------------------------------------------------------------

local cfg, cfg_errors = config.load(CONFIG_PATH)
check(cfg ~= nil, "init: config loads", cfg_errors and table.concat(cfg_errors, "; "))
check(cfg ~= nil and cfg.project and cfg.project.base_ref == "main", "init: base_ref is main")
check(cfg ~= nil and cfg.roles and cfg.roles.implementer ~= nil, "init: implementer role is configured")

-- Submit: qualification ------------------------------------------------------

local QUALIFY_JSON = [[{"tasks":[
  {"title":"Add greeting endpoint","files":["app.txt"],"checks":["test -f app.txt"],"acceptance":["app.txt contains hello"]},
  {"title":"Document the endpoint","files":["docs.md"],"checks":["test -f docs.md"],"acceptance":["docs.md written"],"questions":[{"text":"Which language should the docs use?"}]}
]}]]

local qualified = qualify.run({
  intention = "Add a greeting endpoint and document it.",
  runner = function()
    return { ok = true, text = QUALIFY_JSON }
  end,
  session_opts = SESSION,
  repo = REPO,
  task_id = "qualify",
  validate = false,
})
check(qualified.ok, "submit: qualification runs", qualified.error)

local applied, apply_err = nil, nil
if qualified.ok then
  applied, apply_err = qualify.apply(state, STATE_ROOT, qualified, {
    tasks_dir = TASKS_DIR,
    id_factory = function(i)
      return string.format("T-20261114-e%03d", i)
    end,
  })
end
check(applied ~= nil, "submit: tasks are created", apply_err)

-- Questions ------------------------------------------------------------------

local round = questions.round(state, STATE_ROOT)
check(round ~= nil and #round.questions == 1, "questions: one blocking question",
  round and #round.questions)

if round and #round.questions > 0 then
  local answers = {}
  answers[round.questions[1].id] = "English"
  local answered, answer_err = questions.answer(state, STATE_ROOT, answers, {
    tasks_dir = TASKS_DIR,
    qualify = qualify,
  })
  check(answered ~= nil, "questions: the answer applies", answer_err)
  check(answered ~= nil and answered.applied >= 1, "questions: one answer was written")
end

-- Analysis gate --------------------------------------------------------------

local gate, gate_err = analyze.gate(state, STATE_ROOT, { tasks_dir = TASKS_DIR })
check(gate ~= nil and gate.ok, "analyze: the gate passes", gate_err or (gate and gate.verdict))

-- Scheduler ------------------------------------------------------------------

local dispatched = {}
local tick = pipeline.tick({
  state = state,
  root = STATE_ROOT,
  max_parallel = 1,
  stall = false,
  apply = true,
  dispatch = function(task, phase)
    dispatched[#dispatched + 1] = { id = task.id, phase = phase }
  end,
})
check(tick.ok, "scheduler: tick succeeds", tick.error)
check(#tick.started == 1, "scheduler: max_parallel starts one task", #tick.started)
check(#dispatched == 1, "scheduler: the task is dispatched")

local main_id = tick.started[1] and tick.started[1].id
check(main_id ~= nil, "scheduler: the task has an id")

-- Transient failure + automatic retry ----------------------------------------
--
-- The autonomy proof needs a failure that the pipeline repairs on its own, not
-- a human. A network failure is classified transient, so the recovery policy
-- plans a bounded retry; the scheduler must select the task again, move it back
-- to `running` through the legal `failed -> running` edge and leave the
-- machine-readable `automatic retry:` note an external verifier reads.
if main_id then
  local now = os.time()
  local failure = {
    cause = "network",
    message = "fatal: unable to access 'https://example/e2e': connection reset by peer",
    remedy = "check the network, the remote and the credentials, then retry.",
    transient = true,
    retryable = true,
    remediable = true,
    attempts = 1,
    at = now,
    -- The engine's planned deadline: a retry is due only after this wait.
    next_retry_at = now + 30,
    phase = "implement",
  }
  check(failure.cause == "network", "retry: the injected failure is transient", failure.cause)

  local failed_task, fail_err = state.transition(STATE_ROOT, main_id, "failed", {
    phase = "implement",
    failure = failure,
    reason = failure.message,
  })
  check(failed_task ~= nil, "retry: the transient failure is journaled", fail_err)

  local restart = pipeline.tick({
    state = state,
    root = STATE_ROOT,
    max_parallel = 1,
    stall = false,
    apply = true,
    max_attempts = 3,
    now = failure.next_retry_at or now,
    dispatch = function() end,
  })
  check(restart.ok, "retry: the scheduler tick survives the failure", restart.error)
  check(#restart.retrying >= 1, "retry: the failed task is a retry candidate", #restart.retrying)
  check(state.load(STATE_ROOT).tasks[main_id].status == "running",
    "retry: the failed task runs again without a human")

  local journal = read(maki.fs.joinpath(STATE_ROOT, "state.jsonl")) or ""
  -- Match the exact prefix the guard accepts, not a loose substring: a note
  -- worded `task <id>: automatic retry …` would satisfy a bare `automatic
  -- retry:` search and silently disable the guard's detection.
  check(journal:find("automatic retry: cause=", 1, true) ~= nil,
    "retry: the journal records the automatic retry")
end

-- Implementation -------------------------------------------------------------

local impl, worktree, branch = nil, nil, nil
if main_id then
  local task = state.load(STATE_ROOT).tasks[main_id]
  impl = implement.run({
    task = task,
    repo = REPO,
    state = state,
    root = STATE_ROOT,
    git = git,
    worktree_root = WORKTREES,
    tasks_dir = TASKS_DIR,
    remote = "origin",
    base_ref = "main",
    runner = function(request)
      local wt = maki.fs.joinpath(WORKTREES, request.task_id)
      write(maki.fs.joinpath(wt, "app.txt"), "hello from metronome\n")
      return { ok = true, text = "wrote app.txt" }
    end,
    session_opts = SESSION,
    state_root = RUNS,
    ctx = "e2e",
    max_attempts = 1,
    deadline_secs = 60,
  })
  check(impl.ok, "implement: the turn succeeds", impl.error)
  worktree = impl.ctx and impl.ctx.worktree
  branch = impl.ctx and impl.ctx.branch
  check(worktree ~= nil, "implement: a worktree was prepared")
  check(impl.sha ~= nil, "implement: the turn committed")
end

-- Resume ---------------------------------------------------------------------

if main_id then
  local resumed = pipeline.resume(state, STATE_ROOT, { apply = false })
  check(resumed ~= nil and #resumed.resumed >= 1, "resume: the running task is found")
end

-- Checks ---------------------------------------------------------------------

local verified = nil
if main_id and worktree then
  verified = engine.checks_run(main_id, {
    binary = maki.uv.os_getenv("E2E_ENGINE") or nil,
    state_dir = STATE_ROOT,
    cwd = worktree,
    timeout_secs = 30,
  })
  check(verified ~= nil and verified.ok, "checks: the declared check passes",
    verified and verified.reason)
  if verified then
    check(read(verified.report_path) ~= nil, "checks: the report file exists")
  end
end

-- Convergence ----------------------------------------------------------------

if main_id and worktree then
  local converged, converge_err = engine.converge(main_id, {
    binary = maki.uv.os_getenv("E2E_ENGINE") or nil,
    repo = worktree,
    base_ref = "main",
    state_dir = STATE_ROOT,
  })
  check(converged ~= nil and converged.ok, "converge: the diff matches the sheet",
    converge_err or (converged and converged.reason))
end

-- Review ---------------------------------------------------------------------

if main_id and worktree then
  state.transition(STATE_ROOT, main_id, "verifying", { phase = "verify" })
  state.transition(STATE_ROOT, main_id, "reviewing", { phase = "review" })
  local reviewed = review.review({
    task = main_id,
    worktree = worktree,
    base = "main",
    git = git,
    state = state,
    root = STATE_ROOT,
    runner = function()
      return { ok = true, text = '{"findings":[]}' }
    end,
    tasks_dir = TASKS_DIR,
    repo = REPO,
    state_root = RUNS,
    ctx = "e2e",
    session_opts = SESSION,
    fence = fence,
  })
  check(reviewed.ok and reviewed.approved, "review: the commit is approved", reviewed.error)
end

-- Pull request ---------------------------------------------------------------

local pr = nil
if main_id and worktree then
  pr = git.pr_open(state, STATE_ROOT, main_id, {
    repo = REPO,
    worktree = worktree,
    base = "main",
    head = branch,
    title = "Add greeting endpoint",
    body = "End-to-end scenario.",
    gh = "gh",
  })
  check(pr ~= nil and pr.number == 7, "pr: the pull request is opened",
    pr and pr.url or "no pr")
end

-- Merge ----------------------------------------------------------------------

if main_id and worktree then
  local merged = merge.run({
    task = main_id,
    worktree = worktree,
    repo = REPO,
    git = git,
    state = state,
    root = STATE_ROOT,
    remote = "origin",
    base = "main",
    checks = checks_bridge,
    gh = "gh",
    method = "squash",
    verify = true,
    commands = { "test -f app.txt" },
  })
  check(merged.ok, "merge: the PR merges and the base stays green", merged.error)
  check(state.load(STATE_ROOT).tasks[main_id].status == "merged", "merge: the task is merged")
end

-- Deploy ---------------------------------------------------------------------
--
-- The plan carries a real `sh` block that starts a server on the port it
-- declares. `script = true` runs those commands for real (no model), so the
-- deploy paths this proof is about — a child process launched, a port bound,
-- then the systematic cleanup — are actually traversed rather than narrated.
if main_id then
  local deployed = deploy.run({
    task = main_id,
    root = STATE_ROOT,
    state = state,
    repo = REPO,
    plan_path = maki.fs.joinpath(REPO, "deploy.md"),
    script = true,
    confirm = false,
    confirmed = true,
    session_opts = SESSION,
    state_root = RUNS,
    ctx = "e2e",
    checks = checks_bridge,
    timeout_ms = 60000,
  })
  check(deployed.ok, "deploy: the plan runs", deployed.error)
  check(state.load(STATE_ROOT).tasks[main_id].status == "deployed", "deploy: the task is deployed")
  local after = state.load(STATE_ROOT)
  check(after.deploy == nil or after.deploy.lock == nil,
    "deploy: no deploy lock is left held after the run")

  -- The cleanup must prove it dealt with what the plan spawned: the process
  -- group it recorded and the port the server bound.
  local cleanup = deployed.cleanup
  check(type(cleanup) == "table", "deploy: the cleanup summary is returned")
  if type(cleanup) == "table" then
    check(cleanup.ok == true, "deploy: the cleanup reported no error", cleanup.text)
    local released = false
    for _, port in ipairs(type(cleanup.ports) == "table" and cleanup.ports or {}) do
      if PORT ~= nil and tonumber(port) == PORT then
        released = true
      end
    end
    check(released, "deploy: the spawned server's port was released", cleanup.text)
    check(#(type(cleanup.processes) == "table" and cleanup.processes or {}) >= 1,
      "deploy: the spawned process group was killed", cleanup.text)
  end
  if deployed.log then
    local log_text = read(deployed.log) or ""
    check(log_text:find("## Cleanup", 1, true) ~= nil,
      "deploy: the log records the cleanup summary")
    if PORT ~= nil then
      check(log_text:find("ports: " .. tostring(PORT), 1, true) ~= nil,
        "deploy: the log names the released port", log_text)
    end
  end
end

-- Worktree cleanup: a run that leaves a checkout behind has not finished.
if main_id and worktree and maki.fs.metadata(worktree) then
  local removed, remove_err = git.worktree_remove(REPO, worktree, { force = true })
  check(removed, "cleanup: the task worktree is removed", remove_err)
end

-- Protected paths ------------------------------------------------------------

local protected_id = "T-20261114-e003"
local created, create_err = state.create(STATE_ROOT, {
  id = protected_id,
  title = "Touch the review rules",
  status = "reviewing",
  files = { "review-rules.md" },
  checks = { "true" },
})
check(created ~= nil, "protected: the task is created", create_err)

if created then
  local pwt = maki.fs.joinpath(WORKTREES, protected_id)
  local added, add_err = git.worktree_add(REPO, pwt, "metronome/" .. protected_id, "main")
  check(added, "protected: the worktree is created", add_err)
  if added then
    write(maki.fs.joinpath(pwt, "review-rules.md"), "# changed rules\n")
    local sha, commit_err = git.commit(pwt, "docs: change the rules")
    check(sha ~= nil, "protected: the commit exists", commit_err)
    local guarded = review.review({
      task = protected_id,
      worktree = pwt,
      base = "main",
      git = git,
      state = state,
      root = STATE_ROOT,
      runner = function()
        return { ok = true, text = '{"findings":[]}' }
      end,
      tasks_dir = TASKS_DIR,
      repo = REPO,
      state_root = RUNS,
      ctx = "e2e",
      session_opts = SESSION,
      fence = fence,
    })
    check(guarded ~= nil and guarded.protected == true,
      "protected: the change is blocking", guarded and guarded.error)
    check(state.load(STATE_ROOT).tasks[protected_id].status == "changes_requested",
      "protected: the task is sent back")
    if maki.fs.metadata(pwt) then
      local removed, remove_err = git.worktree_remove(REPO, pwt, { force = true })
      check(removed, "cleanup: the protected task worktree is removed", remove_err)
    end
  end
end

-- Retry proof on real produced data ------------------------------------------
--
-- The main scenario recovers on its own, so its journal is clean and the guard
-- would only exercise its all-pass mode. Drive the real state module to
-- journal a task that ends `failed` with a terminal cause (credentials), which
-- no automatic retry can clear: the guard must turn red on that journal and
-- name the task. This is the failing verdict, proven against produced data.
if NEG_STATE then
  local unrecovered_id = "T-20261114-e900"
  local neg_created, neg_create_err = state.create(NEG_STATE, {
    id = unrecovered_id,
    title = "Unrecoverable credentials failure",
    status = "running",
    files = { "notes.md" },
    checks = { "true" },
  })
  check(neg_created ~= nil, "retry-proof: the unrecovered task is created", neg_create_err)

  if neg_created then
    local neg_failure = {
      cause = "auth",
      message = "fatal: Authentication failed for 'https://example/e2e'",
      remedy = "refresh the credentials, then retry.",
      transient = false,
      retryable = false,
      remediable = true,
      attempts = 1,
      at = os.time(),
      next_retry_at = os.time(),
      phase = "implement",
    }
    check(neg_failure.cause == "auth",
      "retry-proof: the negative failure is terminal", neg_failure.cause)
    local neg_failed, neg_fail_err = state.transition(NEG_STATE, unrecovered_id, "failed", {
      phase = "implement",
      failure = neg_failure,
      reason = neg_failure.message,
    })
    check(neg_failed ~= nil, "retry-proof: the unrecovered failure is journaled", neg_fail_err)
    check(state.load(NEG_STATE).tasks[unrecovered_id].status == "failed",
      "retry-proof: the negative task ends failed")
  end
end

finish()
