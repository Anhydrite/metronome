-- Real-run driver for tests/stress16.sh (T-20261128-000a).
--
-- Runs inside maki's Lua host against a throwaway repository, bare remote and
-- fake `gh` created by the shell script. It composes the real modules and real
-- git for every one of the 16 tasks of tests/stress16/plan.json:
--
--   * `implement.prepare` cuts a dedicated worktree + branch from the SAME base
--     (`stress16-base`) for every task, so every branch starts concrete;
--   * the injected implementer (deterministic, no model call) appends the
--     task's marked lines and applies its declared deletions, then `git.commit`;
--   * the branch is pushed to the remote so the loss verifier can diff it;
--   * the task goes through the production merge path (`merge.run`): real rebase
--     onto `origin/main`, real `gh pr merge --squash` (the fake `gh` really
--     pushes HEAD:main), 16 successive real merges.
--
-- A rebase conflict is never resolved with `--ours`/`--theirs` and the driver
-- never writes a conflict resolution itself: it exercises the production
-- repair, which moves the branch back to the fresh `origin/main` and
-- RE-IMPLEMENTS the task there. Re-implementation is additive by construction
-- (the task's marked lines are appended to what the fresh base already holds),
-- so the union of every task's lines survives. Every conflict and its repair
-- are recorded in the result; a repair that cannot be additive is recorded with
-- its reason and fails the run.
--
-- The result file holds one `BRANCH <id> <branch>` line per task plus a final
-- `PASS`/`FAIL`, which tests/stress16.sh reads.

local PLAN_PATH = maki.uv.os_getenv("STRESS_PLAN")
local REPO = maki.uv.os_getenv("STRESS_REPO")
local STATE_ROOT = maki.uv.os_getenv("STRESS_STATE")
local WORKTREES = maki.uv.os_getenv("STRESS_WORKTREES")
local RESULT = maki.uv.os_getenv("STRESS_RESULT")
local BASE_REF = maki.uv.os_getenv("STRESS_BASE")
local REMOTE = maki.uv.os_getenv("STRESS_REMOTE_NAME")
if not REMOTE or REMOTE == "" then
  REMOTE = "origin"
end
if not BASE_REF or BASE_REF == "" then
  BASE_REF = "stress16-base"
end

local state = load_module("state")
local git = load_module("git")
local implement = load_module("implement")
local merge = load_module("merge")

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

local function write_file(path, text)
  local dir = path:match("^(.*)/[^/]+$")
  if dir then
    maki.fs.mkdir(dir, { parents = true })
  end
  return maki.fs.write(path, text)
end

-- Additive write: the task's marked lines are appended to whatever the file
-- already holds. On a re-implementation the fresh base already carries the
-- earlier tasks' lines, so appending is exactly the union the intent requires.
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
end

local function load_task(id)
  local loaded = state.load(STATE_ROOT)
  return loaded and loaded.tasks and loaded.tasks[id] or nil
end

-- Repair ---------------------------------------------------------------------

-- Re-implement the task on the fresh `origin/main`. This is the production
-- repair path: the branch is moved to the fresh base and the work is redone
-- there. Nothing is taken from an old conflict side, so no `--ours`/`--theirs`
-- can drop a change: the marked lines are appended and the declared deletions
-- applied, exactly as on the first implementation.
local function reimplement(worktree, task)
  local reset = git.run({ "git", "-C", worktree, "reset", "--hard", REMOTE .. "/main" })
  if not reset or not reset.ok then
    return nil, "reset --hard " .. REMOTE .. "/main failed: "
      .. tostring(reset and (reset.stderr or reset.stdout) or "no result")
  end
  local applied, aerr = apply_task(worktree, task)
  if not applied then
    return nil, aerr
  end
  local sha, cerr = git.commit(worktree,
    task.id .. ": re-implement additively on the fresh base")
  if not sha then
    return nil, cerr
  end
  return sha
end

local function conflict_files(result)
  if type(result.conflict_file_list) == "table"
    and #result.conflict_file_list > 0 then
    return table.concat(result.conflict_file_list, ",")
  end
  if type(result.conflict_files) == "string" then
    return result.conflict_files:gsub("%s*,\s*", ",")
  end
  return "unknown"
end

-- Merge ----------------------------------------------------------------------

local function open_pr(task)
  local loaded = load_task(task.id)
  local status = loaded and loaded.status or "running"
  if status == "running" then
    local moved, err = state.transition(STATE_ROOT, task.id, "verifying", { phase = "verify" })
    if not moved then
      return nil, err
    end
    status = "verifying"
  end
  if status == "verifying" then
    local moved, err = state.transition(STATE_ROOT, task.id, "reviewing", { phase = "review" })
    if not moved then
      return nil, err
    end
  end
  local pr, err = git.pr_open(state, STATE_ROOT, task.id, {
    repo = REPO,
    worktree = task.worktree,
    base = "main",
    head = task.branch,
    title = task.id .. " stress16",
    body = "stress16 real-run driver",
    gh = "gh",
  })
  if not pr then
    return nil, err
  end
  return pr
end

local function merge_task(task, worktree, branch)
  local pr, perr = open_pr({ id = task.id, worktree = worktree, branch = branch })
  if not pr then
    return nil, "issue/PR: " .. tostring(perr)
  end

  for attempt = 1, 4 do
    local result = merge.run({
      task = task.id,
      worktree = worktree,
      repo = REPO,
      git = git,
      state = state,
      root = STATE_ROOT,
      remote = REMOTE,
      base = "main",
      gh = "gh",
      method = "squash",
      verify = false,
      delete_branch = false,
    })
    if result and result.ok then
      return true
    end
    if result and result.conflict then
      emit("CONFLICT " .. task.id .. " files=" .. conflict_files(result)
        .. " resolution=additive-reimplementation")
      local sha, rerr = reimplement(worktree, task)
      if not sha then
        emit("NONADDITIVE " .. task.id .. " reason=" .. tostring(rerr))
        return nil, "cannot re-implement additively: " .. tostring(rerr)
      end
      emit("REDO " .. task.id .. " additive=union sha=" .. tostring(sha))
    else
      return nil, tostring(result and result.error or "merge failed")
    end
  end
  return nil, "merge still conflicting after 4 attempts"
end

-- Run ------------------------------------------------------------------------

for _, task in ipairs(plan.tasks) do
  local record, cerr = state.create(STATE_ROOT, {
    id = task.id,
    title = task.id .. " stress16",
    status = "ready",
    branch = task.branch,
    base_ref = BASE_REF,
    files = (function()
      local list = {}
      for path in pairs(task.files or {}) do
        list[#list + 1] = path
      end
      table.sort(list)
      return list
    end)(),
  })
  if not record then
    if not die("cannot create " .. task.id .. ": " .. tostring(cerr)) then
      return
    end
  end
end

for _, task in ipairs(plan.tasks) do
  local prepared, perr = implement.prepare({
    task = load_task(task.id),
    repo = REPO,
    root = STATE_ROOT,
    git = git,
    state = state,
    worktree_root = WORKTREES,
    remote = REMOTE,
    base_ref = BASE_REF,
  })
  if not prepared then
    if not die("prepare " .. task.id .. ": " .. tostring(perr)) then
      return
    end
  end

  local worktree = prepared.worktree
  local branch = prepared.branch
  local applied, aerr = apply_task(worktree, task)
  if not applied then
    if not die("implement " .. task.id .. ": " .. tostring(aerr)) then
      return
    end
  end
  local sha, cerr = git.commit(worktree, task.id .. ": apply marked lines")
  if not sha then
    if not die("commit " .. task.id .. ": " .. tostring(cerr)) then
      return
    end
  end

  -- Publish the PRISTINE branch (cut from the common base, carrying only this
  -- task's own changes) before any rebase. The verifier compares base..branch
  -- per task, so it must see exactly that task's change; the rebased/merged
  -- commits live only locally and land on main through the merge.
  local pushed, push_err = git.push(worktree, branch)
  if not pushed then
    if not die("push " .. task.id .. ": " .. tostring(push_err)) then
      return
    end
  end

  local merged, merr = merge_task(task, worktree, branch)
  if not merged then
    if not die("merge " .. task.id .. ": " .. tostring(merr)) then
      return
    end
  end

  branches[#branches + 1] = "BRANCH " .. task.id .. " " .. branch
end

for _, line in ipairs(branches) do
  emit(line)
end

finish()
