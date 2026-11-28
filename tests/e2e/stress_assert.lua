-- Pure invariants of the 16-task stress test (T-20261128-000e).
--
-- The stress harness is only trustworthy if every requirement it claims is a
-- function of evidence it can collect, not a line buried in an ad-hoc driver.
-- This module is that layer: it does no IO, starts no process and reads no
-- journal -- the caller injects evidence and gets back `(ok, diagnostic)`.
--
-- Every violation returns `TASK <id>: <cause>` (a string, never a bare
-- boolean), where `<id>` is a real task id whenever the evidence can attribute
-- the defect, and the sentinels `(global)` / `(missing)` only when no task can
-- own it (a git lock outside every worktree, a journal missing tasks the
-- caller did not declare). The stress driver prints that string verbatim and
-- exits non-zero, so the failing task and cause are always named.
--
-- Evidence shape (all fields optional unless noted):
--
--   expected            number of tasks the run should produce (default 16)
--   task_ids            declared ids, so a task absent from the journal is named
--   events              the state.jsonl projection: list of {kind, task_id, ...}
--                       kinds used: `task` (task = {id, status, ...}), `status`
--                       (status, phase, reason), `field` (fields = {...}),
--                       `note` (text)
--   tasks               optional overlay: map id -> task, or list of tasks
--   prs                 list of {number, task_id, state} (state MERGED/OPEN/...)
--                       or the fake gh log as text (see parse_gh_log)
--   checks_reports      list of {task_id, after_merge, ok, base} or map id ->
--                       report; one green post-merge report per merged task
--   max_parallel        configured project.max_parallel (default 16)
--   repo                path of the main worktree (always an allowed worktree)
--   worktree_roots      declared roots for per-task worktrees
--   worktrees           list of paths or raw `git worktree list` output
--   git_meta            entries of the git dir: list or raw text (REBASE_HEAD,
--                       MERGE_HEAD, index.lock, rebase-merge, ...)
--   git_status          raw `git status --porcelain` output (unmerged markers)
--   self_pid, live_pids, children
--                       children: list of {pid, ppid, cmd} or bare pids; a
--                       child is orphaned when its parent is gone
--   merge               {max_conflict_retries = N} (default 2)

local M = {}

-- Terminal statuses that count as success: a merged task is done, a deployed
-- task even more so.
local TERMINAL_OK = { merged = true, deployed = true }

-- Statuses that hold a scheduling slot. They are the ones concurrency counts:
-- a task in any of them is in flight, so max_parallel must cover them all.
local ACTIVE = {
  running = true,
  verifying = true,
  reviewing = true,
  merging = true,
  deploying = true,
}

-- A task id in the canonical Metronome shape (T-YYYYMMDD-XXXX). Used to
-- attribute a defect to a task from a path, a command line or a gh log line.
local TASK_ID_PATTERN = "T%-%d%d%d%d%d%d%d%d%-%w+"

local DEFAULT_EXPECTED = 16
local DEFAULT_MAX_PARALLEL = 16
local DEFAULT_CONFLICT_RETRIES = 2

-- Statuses that no healthy run may end in. `stalled` is listed next to the two
-- fatal ones because the goal is 16/16 merged: a stalled task is a failure.
local BAD_STATUSES = { failed = true, stalled = true, abandoned = true }

-- Files whose presence in the git dir means an interrupted operation was left
-- behind for the next run -- or the next human -- to trip over.
local GIT_RESIDUE = {
  "REBASE_HEAD",
  "MERGE_HEAD",
  "CHERRY_PICK_HEAD",
  "rebase-merge",
  "rebase-apply",
  "index.lock",
}

local function diagnostic(id, cause)
  return string.format("TASK %s: %s", tostring(id), tostring(cause))
end

local function fail(id, cause)
  return false, diagnostic(id, cause)
end

local function pass()
  return true, nil
end

local function extract_task_id(text)
  if type(text) ~= "string" then
    return nil
  end
  return text:match(TASK_ID_PATTERN)
end

-- Evidence lists: accept nil, a single value, or a list, so a caller with one
-- worktree or one child does not have to wrap it. A table is a list when its
-- first index is set; a map-like table is a single record (e.g. one
-- `{number=..., state=...}` PR or one `{path=...}` worktree) and must not be
-- flattened into its scalar fields.
local function as_list(value)
  if value == nil then
    return {}
  end
  if type(value) ~= "table" then
    return { value }
  end
  if next(value) == nil then
    return {}
  end
  if value[1] ~= nil then
    return value
  end
  return { value }
end

local function is_under(path, root)
  if type(path) ~= "string" or type(root) ~= "string" or root == "" then
    return false
  end
  if path == root then
    return true
  end
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  return path:sub(1, #prefix) == prefix
end

-- Projection of the journal events into tasks, keeping first-seen order so the
-- diagnostics are deterministic. A status event wins over the `task` snapshot;
-- a field event overlays counters; a note is kept in order.
function M.projection(evidence)
  evidence = evidence or {}
  local tasks, order = {}, {}
  local events = evidence.events or {}

  local function touch(id)
    local task = tasks[id]
    if not task then
      task = { id = id, notes = {} }
      tasks[id] = task
      order[#order + 1] = id
    end
    if type(task.notes) ~= "table" then
      task.notes = {}
    end
    return task
  end

  for _, event in ipairs(events) do
    if type(event) == "table" then
      local id = event.task_id
      if type(id) == "string" and id ~= "" then
        local task = touch(id)
        if event.kind == "task" and type(event.task) == "table" then
          for k, v in pairs(event.task) do
            task[k] = v
          end
          task.id = id
        elseif event.kind == "status" and type(event.status) == "string" then
          task.status = event.status
          if event.phase ~= nil then
            task.phase = event.phase
          end
          if type(event.reason) == "string" and event.reason ~= "" then
            task.failure_reason = event.reason
          end
        elseif event.kind == "field" and type(event.fields) == "table" then
          for k, v in pairs(event.fields) do
            task[k] = v
          end
        elseif event.kind == "note" and type(event.text) == "string" then
          task.notes[#task.notes + 1] = event.text
        end
      end
    end
  end

  -- Callers that already hold the state.json projection inject it here; the
  -- journal still wins on status and counters, the overlay only fills gaps.
  local overlay = evidence.tasks
  if type(overlay) == "table" then
    local list = overlay[1] ~= nil and overlay or nil
    local function merge(task, id)
      if type(task) ~= "table" then
        return
      end
      id = id or task.id
      if type(id) ~= "string" or id == "" then
        return
      end
      local target = touch(id)
      for k, v in pairs(task) do
        if k ~= "notes" then
          target[k] = v
        end
      end
      target.id = id
      for _, note in ipairs(type(task.notes) == "table" and task.notes or {}) do
        target.notes[#target.notes + 1] = note
      end
    end
    if list then
      for _, task in ipairs(list) do
        merge(task)
      end
    else
      for id, task in pairs(overlay) do
        merge(task, id)
      end
    end
  end

  return { tasks = tasks, order = order, events = events }
end

local function expected_count(evidence)
  return tonumber(evidence.expected) or DEFAULT_EXPECTED
end

-- The ids a function iterates: the caller's declared list when it has one (it
-- is the only way to name a task the journal never recorded), else whatever
-- the journal holds.
local function declared_ids(evidence, projection)
  local ids = evidence.task_ids
  if type(ids) == "table" and #ids > 0 then
    return ids
  end
  return projection.order
end

-- 16/16 merged or deployed -----------------------------------------------------

-- Every declared task exists and ends in a success status. A task absent from
-- the journal is named from `task_ids`; a count mismatch without a declared
-- list cannot name the absent task, so the sentinel `(missing)` carries the
-- numeric cause instead of hiding it.
function M.terminal_outcomes(evidence)
  evidence = evidence or {}
  local projection = M.projection(evidence)
  local expected = expected_count(evidence)
  local declared = type(evidence.task_ids) == "table" and #evidence.task_ids > 0
    and evidence.task_ids or nil

  if declared then
    local known = {}
    for _, id in ipairs(declared) do
      known[id] = true
    end
    -- A task the journal records but the caller never declared is a task the
    -- harness spawned beyond the scenario; a running 17th task must be named,
    -- not hidden behind the declared list's count.
    for _, id in ipairs(projection.order) do
      if not known[id] then
        return fail(id, string.format(
          "journal records a task beyond the %d declared tasks", #declared))
      end
    end
    for _, id in ipairs(declared) do
      if projection.tasks[id] == nil then
        return fail(id, "no journal record (task never reached a terminal status)")
      end
    end
  end

  local ids = declared_ids(evidence, projection)
  if #ids ~= expected then
    local offender = projection.order[expected + 1]
      or (declared and declared[expected + 1])
      or "(missing)"
    return fail(offender, string.format(
      "journal records %d tasks, expected %d", #ids, expected))
  end

  for _, id in ipairs(ids) do
    local task = projection.tasks[id]
    local status = task and task.status
    if not TERMINAL_OK[status] then
      return fail(id, string.format(
        'terminal status is "%s", expected merged or deployed', tostring(status)))
    end
  end

  return pass()
end

-- 0 failed, 0 stalled, 0 abandoned ---------------------------------------------

function M.no_failure_statuses(evidence)
  local projection = M.projection(evidence or {})
  for _, id in ipairs(projection.order) do
    local status = projection.tasks[id].status
    if BAD_STATUSES[status] then
      return fail(id, string.format(
        "status is %s (0 failed, 0 stalled, 0 abandoned expected)", tostring(status)))
    end
  end
  return pass()
end

-- Every PR the fake gh lists is really MERGED ---------------------------------

-- Tolerant reader for a fake-gh log: one line per PR command, with an optional
-- task id, a `#<number>` (or `pr <number>`) and a state word. Lines without a
-- number or a task id are ignored -- a `gh auth status` line is not evidence.
function M.parse_gh_log(text)
  local out = {}
  if type(text) ~= "string" then
    return out
  end
  for line in text:gmatch("[^\r\n]+") do
    local id = extract_task_id(line)
    local number = line:match("#(%d+)") or line:match("[Pp][Rr]%s+(%d+)")
    if id or number then
      local upper = line:upper()
      local state
      for word in upper:gmatch("%u+") do
        if word == "MERGED" or word == "OPEN" or word == "CLOSED" then
          state = word
          break
        end
      end
      out[#out + 1] = { task_id = id, number = number, state = state, raw = line }
    end
  end
  return out
end

-- Every PR is MERGED, and every task that ended merged/deployed has a PR. A
-- PR with no task id is still named by its number, so the diagnostic always
-- points at something.
function M.prs_merged(evidence)
  evidence = evidence or {}
  local projection = M.projection(evidence)
  local prs = evidence.prs
  if type(prs) == "string" then
    prs = M.parse_gh_log(prs)
  end
  prs = as_list(prs)

  local merged_tasks = {}
  for _, pr in ipairs(prs) do
    local state = pr.state
    if state == nil and pr.merged == true then
      state = "MERGED"
    end
    state = tostring(state or "UNKNOWN"):upper()
    local id = pr.task_id or extract_task_id(pr.raw)
    if state ~= "MERGED" then
      return fail(id or ("#" .. tostring(pr.number or "?")), string.format(
        "PR #%s state is %s, expected MERGED", tostring(pr.number or "?"), state))
    end
    if id then
      merged_tasks[id] = true
    end
  end

  for _, id in ipairs(declared_ids(evidence, projection)) do
    local task = projection.tasks[id]
    if task and TERMINAL_OK[task.status] and not merged_tasks[id] then
      return fail(id, "no PR listed by the fake gh log")
    end
  end

  return pass()
end

-- A green post-merge checks report exists for every task -----------------------

-- "The base is green after each merge" means a checks run against the merged
-- base (`after_merge = true`) that passed, for the task that merged. A report
-- produced in the task worktree or against no named base does not count.
function M.post_merge_checks(evidence)
  evidence = evidence or {}
  local projection = M.projection(evidence)

  local reports = {}
  local raw = evidence.checks_reports
  if type(raw) == "table" then
    if raw[1] ~= nil then
      for _, report in ipairs(raw) do
        reports[#reports + 1] = report
      end
    else
      for id, report in pairs(raw) do
        if type(report) == "table" then
          local copy = { task_id = report.task_id or id }
          for k, v in pairs(report) do
            copy[k] = v
          end
          reports[#reports + 1] = copy
        end
      end
    end
  end

  for _, id in ipairs(declared_ids(evidence, projection)) do
    local task = projection.tasks[id]
    if task and TERMINAL_OK[task.status] then
      local green_report, red_report, stale_report, baseless_report
      for _, report in ipairs(reports) do
        if report.task_id == id then
          if report.after_merge ~= true then
            stale_report = report
          elseif report.ok ~= true then
            red_report = report
          elseif type(report.base) ~= "string" or report.base == "" then
            baseless_report = report
          else
            green_report = report
          end
        end
      end
      if not green_report then
        if red_report then
          return fail(id, "post-merge checks are red")
        end
        if baseless_report then
          return fail(id, "post-merge checks report names no merged base")
        end
        if stale_report then
          return fail(id, "checks report is not from the merged base (after_merge is not true)")
        end
        return fail(id, "no green post-merge checks report")
      end
    end
  end

  return pass()
end

-- Measured concurrency never exceeds max_parallel ------------------------------

-- Replays the status events: a task entering an active status takes a slot, a
-- task leaving one frees it. The first event that pushes the count over the
-- bound is the offender, so the diagnostic names the task that overbooked.
function M.max_concurrency(evidence)
  evidence = evidence or {}
  local bound = tonumber(evidence.max_parallel) or DEFAULT_MAX_PARALLEL
  local active = {}
  local count = 0

  for _, event in ipairs(evidence.events or {}) do
    if type(event) == "table"
      and event.kind == "status"
      and type(event.task_id) == "string" then
      local id = event.task_id
      local was = active[id] == true
      local now = ACTIVE[event.status] == true
      if now and not was then
        active[id] = true
        count = count + 1
        if count > bound then
          return fail(id, string.format(
            "%d tasks active at once exceeds max_parallel %d", count, bound))
        end
      elseif was and not now then
        active[id] = nil
        count = count - 1
      end
    end
  end

  -- A caller that measured the peak itself can inject it.
  local observed = tonumber(evidence.observed_parallel)
  if observed and observed > bound then
    return fail(evidence.observed_parallel_task or "(global)", string.format(
      "%d tasks active at once exceeds max_parallel %d", observed, bound))
  end

  return pass()
end

-- `git worktree list` output -> paths -----------------------------------------

-- Porcelain metadata keys: a porcelain listing interleaves `worktree <path>`
-- with `HEAD <sha>`, `branch <ref>`, `bare`, `detached`, `locked <reason>` and
-- `prunable <reason>` lines that carry no worktree path.
local PORCELAIN_KEYS = {
  HEAD = true,
  branch = true,
  bare = true,
  detached = true,
  locked = true,
  prunable = true,
}

-- Accepts both the human table (`/path  sha [branch]`) and the porcelain form
-- (`worktree /path`). Blank lines and comments are skipped.
function M.parse_worktree_list(text)
  local out = {}
  if type(text) ~= "string" then
    return out
  end
  for line in text:gmatch("[^\r\n]+") do
    local path = line:match("^worktree%s+(.+)$")
    if path then
      if path:sub(1, 1) ~= "#" and path ~= "worktree" then
        out[#out + 1] = path
      end
    else
      -- Human rows start with the path; porcelain metadata rows start with a
      -- reserved key and must never be read as a worktree.
      local first = line:match("^(%S+)")
      if first and first:sub(1, 1) ~= "#" and not PORCELAIN_KEYS[first] then
        out[#out + 1] = first
      end
    end
  end
  return out
end

-- No git residue and no undeclared worktree -----------------------------------

-- Three independent defects, each with its own cause: an interrupted
-- operation's marker file, a worktree registered outside the declared roots,
-- and an unmerged path left in the index.
function M.git_residue(evidence)
  evidence = evidence or {}

  local meta = evidence.git_meta
  local entries = {}
  if type(meta) == "string" then
    for line in meta:gmatch("[^\r\n]+") do
      entries[#entries + 1] = line
    end
  else
    entries = as_list(meta)
  end
  for _, entry in ipairs(entries) do
    local text = type(entry) == "table" and tostring(entry.path or entry.name or "") or tostring(entry)
    for _, name in ipairs(GIT_RESIDUE) do
      if text == name or text:find("/" .. name, 1, true) or text:find(name, 1, true) then
        return fail(extract_task_id(text) or "(global)",
          "git residue present: " .. name)
      end
    end
  end

  local worktrees = evidence.worktrees
  if type(worktrees) == "string" then
    worktrees = M.parse_worktree_list(worktrees)
  end
  local roots = {}
  if type(evidence.repo) == "string" and evidence.repo ~= "" then
    roots[#roots + 1] = evidence.repo
  end
  for _, root in ipairs(as_list(evidence.worktree_roots)) do
    if type(root) == "string" and root ~= "" then
      roots[#roots + 1] = root
    end
  end
  for _, entry in ipairs(as_list(worktrees)) do
    local path = type(entry) == "table" and (entry.path or entry[1]) or entry
    if type(path) == "string" and path ~= "" then
      local allowed = false
      for _, root in ipairs(roots) do
        if is_under(path, root) then
          allowed = true
          break
        end
      end
      if not allowed then
        return fail(extract_task_id(path) or "(global)",
          "worktree registered outside the declared worktree roots: " .. path)
      end
    end
  end

  local status = evidence.git_status
  if type(status) == "string" then
    for line in status:gmatch("[^\r\n]+") do
      local marker = line:sub(1, 2)
      if marker == "UU" or marker == "AA" or marker == "DD"
        or marker == "AU" or marker == "UA" or marker == "DU" or marker == "UD" then
        local path = line:sub(4)
        return fail(extract_task_id(line) or "(global)",
          "unmerged path left in the index: " .. path)
      end
    end
  end

  return pass()
end

-- No orphan child process ------------------------------------------------------

-- The evidence is what survives the run: any child still alive is suspect. A
-- child is orphaned when its parent is gone (ppid 0 or 1, or a ppid outside the
-- live set). With no live set supplied, every ppid is outside it, so a leftover
-- child is reported rather than silently accepted. A bare pid carries no
-- parentage, so a leftover bare pid is treated as orphaned rather than ignored.
function M.no_orphan_children(evidence)
  evidence = evidence or {}

  local live = {}
  for _, pid in ipairs(as_list(evidence.live_pids)) do
    live[tostring(pid)] = true
  end
  if evidence.self_pid ~= nil then
    live[tostring(evidence.self_pid)] = true
  end

  for _, raw in ipairs(as_list(evidence.children)) do
    local pid, ppid, cmd
    if type(raw) == "table" then
      pid, ppid, cmd = raw.pid, raw.ppid, raw.cmd
    else
      pid = raw
    end
    local orphaned
    if ppid == nil then
      orphaned = true
    else
      ppid = tonumber(ppid)
      orphaned = (ppid == nil or ppid == 0 or ppid == 1 or not live[tostring(ppid)])
    end
    if orphaned then
      local label = extract_task_id(cmd) or extract_task_id(tostring(pid)) or "(global)"
      local cause = string.format("child process %s is orphaned (ppid %s)",
        tostring(pid), tostring(ppid or "unknown"))
      if type(cmd) == "string" and cmd ~= "" then
        cause = cause .. ": " .. cmd
      end
      return fail(label, cause)
    end
  end

  return pass()
end

-- Auto-repaired conflicts leave a note, stay under the bound, never escalate --

-- For every task with a repair counter: the journal carries the repairable
-- conflict note, the counter is strictly under `merge.max_conflict_retries`
-- (at the bound the runtime escalates), and no note or failure reason asks for
-- a human. Escalation is checked on every task, retried or not.
function M.conflicts_repaired(evidence)
  evidence = evidence or {}
  local projection = M.projection(evidence)
  local bound = tonumber(evidence.merge and evidence.merge.max_conflict_retries)
    or DEFAULT_CONFLICT_RETRIES

  for _, id in ipairs(projection.order) do
    local task = projection.tasks[id]
    local retries = tonumber(task.conflict_retries)
      or ((task.conflict_retried == true) and 1 or 0)

    if retries > 0 then
      if retries >= bound then
        return fail(id, string.format(
          "conflict_retries %d reached the bound merge.max_conflict_retries %d",
          retries, bound))
      end
      local noted = false
      for _, text in ipairs(task.notes or {}) do
        local lower = tostring(text):lower()
        if lower:find("conflict", 1, true) and lower:find("repairable", 1, true) then
          noted = true
          break
        end
      end
      if not noted then
        return fail(id, string.format(
          "%d conflict repair(s) journaled without a repairable-conflict note", retries))
      end
    end

    for _, text in ipairs(task.notes or {}) do
      local lower = tostring(text):lower()
      if lower:find("human intervention", 1, true) or lower:find("escalat", 1, true) then
        return fail(id, "conflict escalated to a human: " .. tostring(text))
      end
    end
    if task.status == "failed" and type(task.failure_reason) == "string" then
      local lower = task.failure_reason:lower()
      if lower:find("human intervention", 1, true) or lower:find("escalat", 1, true) then
        return fail(id, "conflict escalated to a human: " .. task.failure_reason)
      end
    end
  end

  return pass()
end

-- Aggregation ------------------------------------------------------------------

-- Ordered so a harness reports the most consequential defect first and always
-- prints the invariant's name next to the `TASK <id>: <cause>` string.
M.invariants = {
  { name = "terminal_outcomes", fn = M.terminal_outcomes },
  { name = "no_failure_statuses", fn = M.no_failure_statuses },
  { name = "prs_merged", fn = M.prs_merged },
  { name = "post_merge_checks", fn = M.post_merge_checks },
  { name = "max_concurrency", fn = M.max_concurrency },
  { name = "git_residue", fn = M.git_residue },
  { name = "no_orphan_children", fn = M.no_orphan_children },
  { name = "conflicts_repaired", fn = M.conflicts_repaired },
}

-- Runs every invariant on one evidence set. Returns `true, nil` when all pass,
-- else `false, {{invariant=name, diagnostic="TASK id: cause"}, ...}`.
function M.validate(evidence)
  local failures = {}
  for _, invariant in ipairs(M.invariants) do
    local ok, diagnostic = invariant.fn(evidence)
    if not ok then
      failures[#failures + 1] = {
        invariant = invariant.name,
        diagnostic = diagnostic,
      }
    end
  end
  if #failures == 0 then
    return true, nil
  end
  return false, failures
end

-- Human-readable rendering of a validate() result, one line per failure.
function M.report(evidence)
  local ok, failures = M.validate(evidence)
  if ok then
    return "PASS: every stress invariant holds"
  end
  local lines = {}
  for _, failure in ipairs(failures or {}) do
    lines[#lines + 1] = string.format("%s: %s", failure.invariant, failure.diagnostic)
  end
  return table.concat(lines, "\n")
end

return M
