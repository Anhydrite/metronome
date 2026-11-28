-- Tests for the schema constraint on the qualifier (REQ-20261114-24).
--
-- REQ-23 gave the qualifier a structural normalization and a one-shot repair
-- pass. This file proves the missing half: the answer is validated against the
-- REAL schemas/task.schema.json, through tools/validate-task.py, and a
-- schema-illegal answer triggers the same repair pass a broken JSON answer
-- does. The projection is the object the schema actually governs: `acceptance`
-- is optional on the task schema but is structurally validated by
-- `M.normalize` before it ever becomes a record, so `task_projection` still
-- omits it (the assertion below pins that), while a schema-illegal projection
-- is still caught by the real validator.

return function()
  local q = load_module("qualify")

  -- test_dir() empties and recreates the per-test workspace, so two runs (or
  -- two tests) never share a journal, a temporary repository or a worktree.
  local base = test_dir("qualify-schema")
  local validate_tmp = maki.fs.joinpath(base, "validate-tmp")

  -- task_projection ---------------------------------------------------------

  local with_acceptance = {
    title = "Add login",
    intent = "add login",
    files = { "src/app.js" },
    checks = { "npm test" },
    acceptance = { "login works" },
  }
  local proj = q.task_projection(with_acceptance)
  eq(type(proj), "table", "task_projection returns a table")
  eq(proj.acceptance, nil, "the projection omits acceptance")
  eq(proj.status, "draft", "the projection defaults status to draft")
  eq(type(proj.id), "string", "the projection has an id")
  eq(
    proj.id:match("^T%-%d%d%d%d%d%d%d%d%-[a-z0-9][a-z0-9][a-z0-9][a-z0-9]$") ~= nil,
    true,
    "the placeholder id matches the schema pattern"
  )
  eq(proj.title, "Add login", "the projection keeps the title")
  eq(proj.intent, "add login", "the projection keeps the intent")
  eq(proj.files[1], "src/app.js", "the projection keeps files")
  eq(proj.checks[1], "npm test", "the projection keeps checks")
  eq(proj.depends_on, nil, "an empty depends_on is omitted")
  eq(proj.questions, nil, "empty questions are omitted")

  local kept = q.task_projection({ id = "T-20261114-abcd", title = "t", files = { "f" }, checks = { "c" } })
  eq(kept.id, "T-20261114-abcd", "a valid id is kept in the projection")

  local full = q.task_projection({
    title = "t",
    files = { "f" },
    checks = { "c" },
    depends_on = { "T-20261113-0001" },
    questions = { { id = "q1", text = "why?" } },
  })
  eq(full.depends_on and full.depends_on[1], "T-20261113-0001", "a non-empty depends_on is kept")
  eq(full.questions and full.questions[1].id, "q1", "non-empty questions are kept")

  -- unchanged_files is emitted like depends_on: present when non-empty, absent
  -- otherwise, and legal for the real schema.
  local unchanged_proj = q.task_projection({
    title = "t",
    files = { "src/app.js" },
    unchanged_files = { "tests/checks_test.lua" },
    checks = { "c" },
  })
  eq(unchanged_proj.unchanged_files and unchanged_proj.unchanged_files[1], "tests/checks_test.lua",
    "the projection keeps a non-empty unchanged_files")
  eq(proj.unchanged_files, nil, "an empty unchanged_files is omitted from the projection")

  local uok, uerr = q.validate_projection(unchanged_proj, { tmp_dir = validate_tmp })
  eq(uok, true, "the real validator accepts a projection with unchanged_files: " .. tostring(uerr))
  eq(uerr, nil, "unchanged_files is schema-legal")

  -- may_change is the third list, symmetric of unchanged_files: a path the
  -- branch MAY touch as a repercussion. It is emitted like unchanged_files
  -- (present when non-empty, absent otherwise) and legal for the real schema.
  local may_proj = q.task_projection({
    title = "t",
    files = { "src/app.js" },
    may_change = { "tests/lua/app_test.lua" },
    checks = { "c" },
  })
  eq(may_proj.may_change and may_proj.may_change[1], "tests/lua/app_test.lua",
    "the projection keeps a non-empty may_change")

  -- An explicitly empty may_change must be omitted too: emitting `may_change =
  -- {}` would encode as `{}` where the schema expects an array.
  local empty_may_proj = q.task_projection({
    title = "t",
    files = { "src/app.js" },
    may_change = {},
    checks = { "c" },
  })
  eq(empty_may_proj.may_change, nil, "an explicitly empty may_change is omitted from the projection")

  local mok, merr = q.validate_projection(may_proj, { tmp_dir = validate_tmp })
  eq(mok, true, "the real validator accepts a projection with may_change: " .. tostring(merr))
  eq(merr, nil, "may_change is schema-legal")

  -- normalize keeps the same shape contract: may_change is trimmed, stored
  -- only when non-empty, and a non-array declaration is a repairable error
  -- rather than a silently dropped list. A JSON object decodes as a
  -- string-keyed table, which an ipairs-only check would read as empty.
  local function normalize_may(value)
    local task = { title = "t", intent = "i", files = { "src/app.js" }, checks = { "c" } }
    if value ~= nil then
      task.may_change = value
    end
    return q.normalize({ tasks = { task } }, {})
  end
  local trimmed, terr = normalize_may({ " tests/lua/app_test.lua " })
  eq(type(trimmed), "table", "normalize accepts a may_change array: " .. tostring(terr))
  eq(trimmed.tasks[1].may_change and trimmed.tasks[1].may_change[1], "tests/lua/app_test.lua",
    "normalize trims may_change entries")
  local absent = normalize_may(nil)
  eq(absent.tasks[1].may_change, nil, "a task without may_change gets no key")
  local blank = normalize_may({})
  eq(blank.tasks[1].may_change, nil, "an empty may_change is never stored")
  local as_obj, objerr = normalize_may({ a = "b" })
  eq(as_obj, nil, "normalize rejects a may_change that is not an array")
  has(objerr or "", "may_change", "the non-array rejection names may_change")
  local with_num, numerr = normalize_may({ 42 })
  eq(with_num, nil, "normalize rejects a non-string may_change entry")
  has(numerr or "", "may_change", "the non-string rejection names may_change")

  -- Epic aggregation keeps the three lists disjoint with required changes
  -- winning: a path one subtask requires in `files` must not be demoted to the
  -- epic's may_change just because another subtask lists it as optional.
  local state_mod = load_module("state")
  local epic_root = maki.fs.joinpath(base, "epic-state")
  maki.fs.mkdir(epic_root, { parents = true })
  local epic_result = {
    ok = true,
    tasks = {
      {
        title = "Required",
        intent = "r",
        files = { "src/shared.lua" },
        may_change = { "tests/lua/shared_test.lua" },
        checks = { "c" },
      },
      {
        title = "Repercussion",
        intent = "p",
        files = { "src/other.lua" },
        may_change = { "src/shared.lua", "tests/lua/shared_test.lua" },
        checks = { "c" },
      },
    },
    questions = {},
    truncated_questions = 0,
  }
  local epic_applied, epic_err = q.apply(state_mod, epic_root, epic_result, {
    epic = { branch = "metronome/epic/demo-0001", base = "main" },
  })
  eq(epic_err, nil, "apply with epic options has no error")
  local epic = epic_applied and epic_applied.epic
  local epic_files, epic_may = {}, {}
  for _, path in ipairs(epic and epic.files or {}) do
    epic_files[path] = true
  end
  for _, path in ipairs(epic and epic.may_change or {}) do
    epic_may[path] = true
  end
  eq(epic_files["src/shared.lua"], true, "a required change stays in the epic files")
  eq(epic_files["src/other.lua"], true, "every subtask file is in the epic files")
  eq(epic_may["src/shared.lua"], nil, "a required change is never demoted to may_change")
  eq(epic_may["tests/lua/shared_test.lua"], true, "the epic unions the subtasks' may_change")

  local bad_unchanged = {
    id = "T-20261114-abcd",
    title = "t",
    status = "draft",
    files = { "f" },
    unchanged_files = { "ok", 42 },
    checks = { "c" },
  }
  local buok, buerr = q.validate_projection(bad_unchanged, { tmp_dir = validate_tmp })
  eq(buok, nil, "the real validator rejects a non-string unchanged_files entry")
  has(buerr or "", "unchanged_files", "the rejection names unchanged_files")

  -- validate_projection: fake validator ------------------------------------

  local okv, verr = q.validate_projection({ id = "T-20261114-abcd" }, {
    validator = function()
      return true, nil
    end,
  })
  eq(okv, true, "a passing fake validator returns true")
  eq(verr, nil, "a passing fake validator returns no error")

  local badv, badverr = q.validate_projection({}, {
    validator = function()
      return nil, "schema says no"
    end,
  })
  eq(badv, nil, "a failing fake validator returns nil")
  eq(badverr, "schema says no", "the fake validator error propagates")

  -- validate_projection: the real Python validator -------------------------

  local legal = q.task_projection({
    title = "Add login",
    intent = "add login",
    files = { "src/app.js" },
    checks = { "npm test" },
  })
  local rok, rerr = q.validate_projection(legal, { tmp_dir = validate_tmp })
  eq(rok, true, "the real validator accepts a legal projection: " .. tostring(rerr))
  eq(rerr, nil, "the real validator returns no error for a legal projection")

  -- The schema now carries an optional `acceptance` array: a record that keeps
  -- it (as qualify.apply does) must stay schema-legal. task_projection omits
  -- it, so the field is added by hand to prove the schema side of the contract.
  local with_acc = {
    id = "T-20261114-abcd",
    title = "t",
    status = "draft",
    files = { "f" },
    checks = { "c" },
    acceptance = { "works" },
  }
  local aok, aerr = q.validate_projection(with_acc, { tmp_dir = validate_tmp })
  eq(aok, true, "the real validator accepts an acceptance array: " .. tostring(aerr))
  eq(aerr, nil, "the acceptance array is schema-legal")

  -- The rejection proof stays meaningful with a projection that is illegal for
  -- a real reason: an unknown property the schema does not declare.
  local illegal = {
    id = "T-20261114-abcd",
    title = "t",
    status = "draft",
    files = { "f" },
    checks = { "c" },
    bogus_property = { "works" },
  }
  local iok, ierr = q.validate_projection(illegal, { tmp_dir = validate_tmp })
  eq(iok, nil, "the real validator rejects an unknown property")
  eq(ierr ~= nil and ierr:find("task.schema.json", 1, true) ~= nil, true, "the rejection names the schema")
  eq(ierr ~= nil and ierr:find("bogus_property", 1, true) ~= nil, true, "the rejection names the extra property")

  local bidok, biderr = q.validate_projection(
    { id = "bad", title = "t", status = "draft", files = { "f" }, checks = { "c" } },
    { tmp_dir = validate_tmp }
  )
  eq(bidok, nil, "the real validator rejects an id that does not match the pattern")
  eq(biderr ~= nil and biderr:find("task.schema.json", 1, true) ~= nil, true, "the id rejection names the schema")

  -- run --------------------------------------------------------------------

  local session_opts = { system = "sys", model_spec = "test/model", thinking = "low", tools = {} }
  local answer = '```json\n{"tasks":[{"title":"Add login","intent":"add login","files":["src/app.js"],"checks":["npm test"],"acceptance":["login works"]}]}\n```'

  local function scripted(steps)
    local calls = {}
    local i = 0
    local fn = function(opts)
      i = i + 1
      calls[i] = opts
      local step = steps[i] or steps[#steps]
      if step.ok == false then
        return { ok = false, error = step.error or "boom", attempts = 1, cost = step.cost or 0 }
      end
      return { ok = true, text = step.text, attempts = 1, cost = step.cost or 0 }
    end
    return fn, calls
  end

  -- A validator that rejects the first attempt and accepts the second: the
  -- same repair pass that handles broken JSON must handle a schema refusal.
  local seen = 0
  local stateful = function()
    seen = seen + 1
    if seen == 1 then
      return nil, "schema says no"
    end
    return true, nil
  end
  local runner_s, calls_s = scripted({ { text = answer }, { text = answer } })
  local ran_s = q.run({
    intention = "add login",
    runner = runner_s,
    session_opts = session_opts,
    validator = stateful,
  })
  eq(ran_s and ran_s.ok, true, "run repairs a schema-rejected answer")
  eq(ran_s and ran_s.attempts, 2, "the schema rejection costs one repair")
  eq(seen, 2, "the validator saw both attempts")
  has(calls_s[2] and calls_s[2].prompt or "", "could not be used", "the repair prompt says the answer was unusable")
  has(calls_s[2] and calls_s[2].prompt or "", "schema says no", "the repair prompt carries the validator error")

  -- The default path: no fake validator, the real Python one runs.
  local runner_p, _ = scripted({ { text = answer } })
  local ran_p = q.run({
    intention = "add login",
    runner = runner_p,
    session_opts = session_opts,
    tmp_dir = validate_tmp,
  })
  eq(ran_p and ran_p.ok, true, "run validates with the real schema by default")
  eq(ran_p and ran_p.attempts, 1, "a schema-legal answer needs no repair")

  -- The explicit opt-out: validate=false must skip the validator entirely.
  local reject_all = function()
    return nil, "schema says no"
  end
  local runner_o, _ = scripted({ { text = answer } })
  local ran_o = q.run({
    intention = "add login",
    runner = runner_o,
    session_opts = session_opts,
    validator = reject_all,
    validate = false,
  })
  eq(ran_o and ran_o.ok, true, "validate=false opts out of schema validation")
  eq(ran_o and ran_o.attempts, 1, "the opt-out needs no repair")
end
