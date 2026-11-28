-- Real-run driver for tests/stress16.sh (T-20261128-000a).
--
-- Runs inside maki's Lua host against a throwaway repository, bare remote and
-- fake `gh` created by the shell script. It composes the real modules and real
-- git for every one of the 16 tasks of tests/stress16/plan.json:
--
--   * `implement.run` (the production implementation turn) prepares the
--     dedicated worktree + branch from the SAME base (`stress16-base`) for
--     every task, runs the injected deterministic implementer (no model call),
--     commits and pushes the branch;
--   * the real declared check runs on the branch, then `git.pr_open` (real
--     `gh`) records the PR and moves the task to `pr_open`;
--   * the task goes through the production merge path (`merge.run`): real
--     rebase onto `origin/main`, real `gh pr merge --squash` (the fake `gh`
--     really pushes HEAD:main), real post-merge checks on a detached checkout
--     of the merged base, 16 successive real merges.
--
-- A rebase conflict is never resolved by this driver and never with
-- `--ours`/`--theirs`. The driver reproduces the PRODUCTION repair of
-- `runtime.lua` with the production functions: resolve the fresh `origin/main`
-- with `git.rev_parse`, put the branch back on it with `git.reset_hard`, set
-- the task back to `running`/`implement` and journal the conflict, then run
-- the production `implement.run` turn again with the conflict facts. The
-- re-implementation is therefore done by the production turn (its injected
-- implementer appends the task's marked lines to what the fresh base already
-- holds, so the union survives); a repair that cannot be additive fails the
-- run instead of being silently substituted. So a loss in `merge.rebase` or in
-- the production repair itself is revealed here, not hidden.
--
-- The branch published to the remote is the PRISTINE branch cut from the
-- common base (recorded before any rebase and restored after the merge), so
-- the verifier's `base..branch` diff per task is exactly that task's own
-- change, never the accumulated union of earlier merges.
--
-- The result file holds one `BRANCH <id> <branch>` line per task plus a final
-- `PASS`/`FAIL`, which tests/stress16.sh reads.

local PLAN_PATH = maki.uv.os_getenv("STRESS_PLAN")
local REPO = maki.uv.os_getenv("STRESS_REPO")
local STATE_ROOT = maki.uv.os_getenv("STRESS_STATE")
local WORKTREES = maki.uv.os_getenv("STRESS_WORKTREES")
local TASKS_DIR = maki.uv.os_getenv("STRESS_TASKS")
local RESULT = maki.uv.os_getenv("STRESS_RESULT")
local BASE_REF = maki.uv.os_getenv("STRESS_BASE")
local REMOTE = maki.uv.os_getenv("STRESS_REMOTE_NAME")
if not REMOTE or REMOTE == "" then
  REMOTE = "origin"
end
if not BASE_REF or BASE_REF == "" then
  BASE_REF = "stress16-base"
end
local RUNS = maki.fs.joinpath(STATE_ROOT, "runs")

local state = load_module("state")
local git = load_module("git")
local implement = load_module("implement")
local merge = load_module("merge")
local checks = load_module("checks")
local config = load_module("config")

-- The production repair bound: `merge.max_conflict_retries`, whose default in
-- config.lua is 2. It is read from the project's config when there is one, so
-- the harness never invents a bound of its own, and it is used with the
-- persisted `conflict_retries` counter exactly as runtime.lua does.
local DEFAULT_CONFLICT_RETRIES = 2

local out = {}
local failed = false
local branches = {}

local function emit(line)
  out[#out + 1] = line
end

local function fail(msg)
  failed = true
  emit("FAIL: " .. tostring(msg))
end

local function finish()
  emit(failed and "FAIL" or "PASS")
  local dir = RESULT:match("^(.*)/[^/]+$")
  if dir then
    maki.fs.mkdir(dir, { parents = true })
  end
  maki.fs.write(RESULT, table.concat(out, "\n") .. "\n")
end

local function die(msg)
  fail(msg)
  finish()
  return false
end

-- Files ----------------------------------------------------------------------

local function join(a, b)
  return maki.fs.joinpath(a, b)
end

-- The project's repair bound, read from its config when there is one, exactly
-- like runtime.lua's `conflict_retry_bound`: a config that tightens or loosens
-- `merge.max_conflict_retries` must drive this harness too, and the default is
-- config.lua's, never a constant invented here.
local function conflict_retry_bound()
  local cfg = config.load(join(REPO, "config.toml"))
  local configured = cfg and cfg.merge and tonumber(cfg.merge.max_conflict_retries)
  if configured ~= nil then
    return math.floor(configured)
  end
  return DEFAULT_CONFLICT_RETRIES
end

local function write_file(path, text)
  local dir = path:match("^(.*)/[^/]+$")
  if dir then
    maki.fs.mkdir(dir, { parents = true })
  end
  return maki.fs.write(path, text)
end

-- Additive write: the task's marked lines are appended to whatever the file
-- already holds. On a re-implementation on the fresh base the file already
-- carries the earlier tasks' lines, so appending is exactly the union the
-- intent requires.
local function append_lines(path, lines)
  local existing = maki.fs.read(path) or ""
  if existing ~= "" and existing:sub(-1) ~= "\n" then
    existing = existing .. "\n"
  end
  local body = table.concat(lines, "\n") .. "\n"
  return write_file(path, existing .. body)
end

local function apply_task(worktree, task)
  for path, lines in pairs(task.files or {}) do
    local wrote, err = append_lines(join(worktree, path), lines)
    if not wrote then
      return nil, "cannot write " .. path .. ": " .. tostring(err)
    end
  end
  for _, path in ipairs(task.deletes or {}) do
    local full = join(worktree, path)
    if maki.fs.metadata(full) then
      local removed, err = maki.fs.rm(full, { force = true })
      if not removed then
        return nil, "cannot delete " .. path .. ": " .. tostring(err)
      end
    end
  end
  return true
end

-- Plan -----------------------------------------------------------------------

local plan
local plan_by_id = {}
do
  local text = maki.fs.read(PLAN_PATH)
  if not text then
    die("cannot read plan at " .. tostring(PLAN_PATH))
    return
  end
  local ok, decoded = pcall(maki.json.decode, text)
  if not ok or type(decoded) ~= "table" or type(decoded.tasks) ~= "table" then
    die("cannot decode plan at " .. tostring(PLAN_PATH))
    return
  end
  plan = decoded
  for _, task in ipairs(plan.tasks) do
    plan_by_id[task.id] = task
  end
end

local function load_task(id)
  local loaded = state.load(STATE_ROOT)
  return loaded and loaded.tasks and loaded.tasks[id] or nil
end

-- The real check of a task, run in its worktree before the PR and again on the
-- merged base by `merge.run`: its own marker must live in its own exclusive
-- file. A real command (the production checks module), not a no-op.
local function task_check(task)
  return "grep -q " .. task.marker .. " exclusive/" .. task.id .. ".txt"
end

-- Injected deterministic implementer (no model call): it writes the plan's
-- marked lines into the worktree `implement.run` prepared. Everything around
-- it -- prepare, checkpoint, commit, push -- is the production turn.
local function implementer(request)
  local task = plan_by_id[request.task_id]
  if not task then
    return { ok = false, error = "unknown task: " .. tostring(request.task_id) }
  end
  local worktree = join(WORKTREES, tostring(request.task_id))
  local applied, err = apply_task(worktree, task)
  if not applied then
    return { ok = false, error = err }
  end
  return { ok = true, text = "wrote the marked lines of " .. task.id }
end

local SESSION = {
  system = "stress16-system",
  model_spec = "stress16/deterministic",
  thinking = "low",
  tools = { "read", "write", "run" },
}

-- Implementation turn (production) ------------------------------------------

local function run_implement(task, conflict, feedback)
  local result = implement.run({
    task = load_task(task.id),
    repo = REPO,
    state = state,
    root = STATE_ROOT,
    git = git,
    worktree_root = WORKTREES,
    tasks_dir = TASKS_DIR,
    remote = REMOTE,
    base_ref = BASE_REF,
    runner = implementer,
    session_opts = SESSION,
    state_root = RUNS,
    max_attempts = 1,
    conflict = conflict,
    feedback = feedback,
  })
  if not result.ok then
    return nil, result.error or "implement run failed", result
  end
  return result, nil
end

-- Verify turn -----------------------------------------------------------------

local function verify_task(task, worktree)
  local moved = state.transition(STATE_ROOT, task.id, "verifying", { phase = "verify" })
  if not moved then
    return nil, "cannot move " .. task.id .. " to verifying"
  end
  local result, err = checks.run({ task_check(task) }, {
    worktree = worktree,
    root = STATE_ROOT,
    task_id = task.id,
  })
  if not result then
    return nil, "checks of " .. task.id .. " could not run: " .. tostring(err)
  end
  if result.ok == false then
    return nil, "checks of " .. task.id .. " failed on its branch"
  end
  local reviewing = state.transition(STATE_ROOT, task.id, "reviewing", { phase = "review" })
  if not reviewing then
    return nil, "cannot move " .. task.id .. " to reviewing"
  end
  return true
end

-- PR -------------------------------------------------------------------------

local function open_pr(task, worktree, branch)
  local pr, err = git.pr_open(state, STATE_ROOT, task.id, {
    repo = REPO,
    worktree = worktree,
    base = "main",
    head = branch,
    title = task.id .. " stress16",
    body = "stress16 real-run driver",
    gh = "gh",
  })
  if not pr then
    return nil, err
  end
  return pr
end

-- Merge ----------------------------------------------------------------------

local function trim(s)
  return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_non_empty(s)
  return type(s) == "string" and trim(s) ~= ""
end

-- The production `conflict_file_list` (runtime.lua): the normalised files from
-- any of the three shapes merge.run reports. `conflict = true` names no file,
-- so the hunks git printed name them.
local function conflict_file_list(result)
  result = type(result) == "table" and result or {}
  if type(result.conflict_file_list) == "table" and #result.conflict_file_list > 0 then
    return result.conflict_file_list
  end
  local raw = result.conflict_files or result.conflict
  if type(raw) == "table" then
    return raw
  end
  local out = {}
  if type(raw) == "string" then
    for piece in raw:gmatch("[^,]+") do
      local name = trim(piece)
      if name ~= "" then
        out[#out + 1] = name
      end
    end
  end
  if #out == 0 then
    local hunks = type(result.conflict_hunks) == "table" and result.conflict_hunks
      or (type(result.hunks) == "table" and result.hunks or nil)
    for _, hunk in ipairs(hunks or {}) do
      if type(hunk) == "table" and is_non_empty(hunk.file) then
        out[#out + 1] = hunk.file
      end
    end
  end
  return out
end

local function conflict_files_text(result)
  local files = conflict_file_list(result)
  if #files == 0 then
    return "unknown"
  end
  return table.concat(files, ",")
end

-- The production `conflict_details` (runtime.lua): the ONE shape the runtime
-- hands to `implement.run`, aliases normalised. The repair prompt
-- (`implement.render_prompt`) reads `files`/`hunks`/`base`/`base_sha`/
-- `upstream`/`commit`/`command`, so a raw `merge.run` result would render no
-- facts at all; the driver therefore passes exactly what the runtime passes,
-- and a real implementer would receive the conflict it must resolve.
local function conflict_details(result, base)
  result = type(result) == "table" and result or {}
  local upstream = is_non_empty(result.upstream) and result.upstream
    or (REMOTE .. "/" .. tostring(is_non_empty(base) and base or "main"))
  local hunks = type(result.conflict_hunks) == "table" and result.conflict_hunks
    or (type(result.hunks) == "table" and result.hunks or nil)
  local commit = is_non_empty(result.conflict_commit) and result.conflict_commit
    or (is_non_empty(result.commit) and result.commit or nil)
  local command = is_non_empty(result.rebase_command) and result.rebase_command
    or (is_non_empty(result.command) and result.command or nil)
  return {
    files = conflict_file_list(result),
    hunks = hunks,
    base = is_non_empty(result.base) and result.base or (is_non_empty(base) and base or nil),
    base_sha = is_non_empty(result.base_sha) and result.base_sha or nil,
    upstream = upstream,
    commit = commit,
    command = command or ("git rebase " .. upstream),
  }
end

local function journal_conflict(task, details, summary)
  if type(state.append) ~= "function" then
    return
  end
  local lines = { summary }
  for _, hunk in ipairs(type(details.hunks) == "table" and details.hunks or {}) do
    if type(hunk) == "table" then
      lines[#lines + 1] = string.format("--- %s:%s\n%s",
        tostring(hunk.file or "unknown"), tostring(hunk.start or "?"),
        tostring(hunk.text or ""))
    end
  end
  pcall(state.append, STATE_ROOT, {
    kind = "note",
    task_id = task.id,
    text = table.concat(lines, "\n"),
  })
end

-- The production repair of `runtime.lua`, in its steps and its data: the fresh
-- base SHA (never a ref, `reset_hard` refuses refs), the reset onto it, the
-- task back to running/implement with the PERSISTED counter the runtime writes
-- (`conflict_retried` AND `conflict_retries`), the normalised conflict
-- journalled, the reset branch pushed, then the production implement turn again
-- with the conflict facts. The driver never writes a resolution itself and
-- never takes a conflict side.
local function repair_conflict(task, worktree, branch, details, repairs)
  local base_sha, rerr = git.rev_parse(worktree, REMOTE .. "/main")
  if not base_sha then
    return nil, "cannot resolve " .. REMOTE .. "/main: " .. tostring(rerr)
  end
  local reset, serr = git.reset_hard(worktree, base_sha)
  if not reset then
    return nil, "reset_hard onto the fresh base failed: " .. tostring(serr)
  end
  details.base_sha = details.base_sha or base_sha
  local moved, merr = state.set_fields(STATE_ROOT, task.id, {
    status = "running",
    phase = "implement",
    conflict_retried = true,
    conflict_retries = repairs,
  })
  if not moved then
    return nil, "cannot set " .. task.id .. " back to running: " .. tostring(merr)
  end
  journal_conflict(task, details,
    "merge conflict (repairable) on " .. details.upstream .. ": "
    .. (#details.files > 0 and table.concat(details.files, ", ") or "unknown")
    .. "; re-implementing on " .. base_sha)
  local pushed, perr = git.push(worktree, branch, { remote = REMOTE, force = true })
  if not pushed then
    return nil, "cannot push the branch put back on the fresh base: " .. tostring(perr)
  end
  return base_sha
end

local function merge_task(task, worktree, branch)
  local repairs = 0
  local bound = conflict_retry_bound()
  while true do
    local result = merge.run({
      task = task.id,
      worktree = worktree,
      repo = REPO,
      git = git,
      state = state,
      root = STATE_ROOT,
      remote = REMOTE,
      base = "main",
      checks = checks,
      gh = "gh",
      method = "squash",
      -- The post-merge check path is production behaviour: never skipped.
      verify = true,
      commands = { task_check(task) },
      delete_branch = false,
    })
    if result and result.ok then
      return true, result
    end
    -- The three repairable shapes are recognised exactly as runtime.lua does:
    -- `conflict = true`, `conflict` as the file list, or `conflict_files` alone.
    local details = (result and (result.conflict or result.conflict_files))
      and conflict_details(result, "main") or nil
    if not details then
      return nil, tostring(result and result.error or "merge failed")
    end
    if repairs >= bound then
      return nil, "conflict cannot be repaired within " .. bound
        .. " attempt(s) (merge.max_conflict_retries): " .. tostring(result.error)
    end
    repairs = repairs + 1
    local base_sha, rerr = repair_conflict(task, worktree, branch, details, repairs)
    if not base_sha then
      return nil, rerr
    end
    emit("CONFLICT " .. task.id .. " files=" .. conflict_files_text(result)
      .. " resolution=production-reimplementation base=" .. base_sha)
    local impl, ierr = run_implement(task, details,
      "the base moved under the branch; reconcile the conflict and re-implement")
    if not impl then
      return nil, "production re-implementation failed: " .. tostring(ierr)
    end
    emit("REDO " .. task.id .. " via=implement.run repair=" .. repairs
      .. " sha=" .. tostring(impl.sha))
    local verified, verr = verify_task(task, worktree)
    if not verified then
      return nil, verr
    end
    local pr, perr = open_pr(task, worktree, branch)
    if not pr then
      return nil, "issue/PR after repair: " .. tostring(perr)
    end
  end
end

-- Publish the pristine branch -------------------------------------------------

-- The verifier compares `base..branch` per task: it must see exactly that
-- task's change, so the remote branch is restored to the pristine commit cut
-- from the common base. The rebased/merged commits live in `main` only.
local function restore_pristine(worktree, branch, sha)
  if not sha then
    return nil, "no pristine commit recorded"
  end
  local result, err = git.run({
    "git", "-C", worktree, "push", "--force", REMOTE,
    sha .. ":refs/heads/" .. branch,
  })
  if not result then
    return nil, tostring(err)
  end
  if not result.ok then
    return nil, tostring(result.stderr or result.stdout or "push failed")
  end
  return true
end

-- Run ------------------------------------------------------------------------

for _, task in ipairs(plan.tasks) do
  local files = {}
  for path in pairs(task.files or {}) do
    files[#files + 1] = path
  end
  table.sort(files)
  local record, cerr = state.create(STATE_ROOT, {
    id = task.id,
    title = task.id .. " stress16",
    status = "ready",
    branch = task.branch,
    base_ref = BASE_REF,
    files = files,
    checks = { task_check(task) },
  })
  if not record then
    if not die("cannot create " .. task.id .. ": " .. tostring(cerr)) then
      return
    end
  end
end

for _, task in ipairs(plan.tasks) do
  local impl, ierr = run_implement(task, nil, nil)
  if not impl then
    if not die("implement " .. task.id .. ": " .. tostring(ierr)) then
      return
    end
  end

  local worktree = impl.ctx and impl.ctx.worktree
  local branch = impl.ctx and impl.ctx.branch
  if not worktree or not branch then
    if not die("implement " .. task.id .. ": no worktree/branch returned") then
      return
    end
  end
  -- The pristine commit: cut from the common base, carrying only this task's
  -- own change. It is what the verifier diffs; it is restored on the remote
  -- after the merge.
  local pristine = impl.sha

  local verified, verr = verify_task(task, worktree)
  if not verified then
    if not die(verr) then
      return
    end
  end

  local pr, perr = open_pr(task, worktree, branch)
  if not pr then
    if not die("issue/PR " .. task.id .. ": " .. tostring(perr)) then
      return
    end
  end

  local merged, merr = merge_task(task, worktree, branch)
  if not merged then
    if not die("merge " .. task.id .. ": " .. tostring(merr)) then
      return
    end
  end

  local restored, rerr = restore_pristine(worktree, branch, pristine)
  if not restored then
    if not die("restore pristine branch " .. branch .. ": " .. tostring(rerr)) then
      return
    end
  end

  branches[#branches + 1] = "BRANCH " .. task.id .. " " .. branch
end

for _, line in ipairs(branches) do
  emit(line)
end

finish()
