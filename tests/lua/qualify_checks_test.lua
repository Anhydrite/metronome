-- Tests for the check-command validator in maki/lua/metronome/qualify.lua.
--
-- A check is a shell command the implementer really runs. The qualifier must
-- never emit prose, an empty command, a broken composition or an unbalanced
-- quote as a check: such a task stays quarantined with a blocking finding that
-- names the offending command verbatim, it is never dispatched.
--
-- The validator is lexical and pure: a program word that is merely not
-- installed on the qualifier machine is a non-blocking warning, because the
-- check may be legitimate on the deploy machine.

return function()
  local q = load_module("qualify")
  local state = load_module("state")
  local analyze = load_module("analyze")

  local base = test_dir("qualify-checks")

  -- validate_check: what must be refused -----------------------------------

  local bad = {
    { "", "an empty check" },
    { "   \n\t ", "a whitespace-only check" },
    { "PORT=0", "an assignment with no program word" },
    { "FOO=bar BAZ=qux", "assignments with no program word" },
    { "Vérifier que le fichier est présent", "accented prose" },
    { "Check the file exists", "capitalised prose" },
    { "the build must pass", "prose led by an article" },
    { "run the tests", "prose whose first word looks like a program" },
    { "make sure the build passes", "prose after a make-like program word" },
    { "server must start", "prose after a server-like program word" },
    { 'echo "hello', "an unbalanced double quote" },
    { "echo 'hello", "an unbalanced single quote" },
    { "echo $(git status", "an unbalanced parenthesis" },
    { "echo hi)", "a closing parenthesis with no opening" },
    { "PORT=0 server & curl localhost:$PORT", "a background job reading an unassigned variable" },
    { "server & echo $PORT", "a background job reading $PORT never assigned" },
  }
  for _, case in ipairs(bad) do
    local okv, reason = q.validate_check(case[1])
    eq(okv, false, "validate_check refuses " .. case[2])
    eq(type(reason), "string", "refusing " .. case[2] .. " names a reason")
    eq(reason ~= "", true, "the reason for " .. case[2] .. " is not empty")
  end

  -- The refusal message quotes the offending command verbatim ---------------

  local broken = "PORT=0 server & curl localhost:$PORT"
  local _, broken_reason = q.validate_check(broken)
  has(broken_reason or "", "PORT", "the reason names the unassigned variable")

  -- validate_check: what must be accepted ----------------------------------

  local good = {
    { "true", "a trivial command" },
    { "git status --porcelain", "a real command with flags" },
    { "make test && ./tests/run-lua.sh", "a composed command" },
    { "PORT=0 npm start & wait", "a background job whose variable is assigned" },
    { "cd src && npm run build", "a chained composition" },
    -- A trailing sentence mark is not prose when the tokens prove a command:
    -- these are all real checks a shell runs.
    { "go test ./...", "a command ending with a dot path" },
    { "ls -la .", "a command ending with a dot argument" },
    { "pytest .", "a bare dot argument after a program" },
    { "eslint .", "a linter over the current directory" },
    { "grep -r foo .", "a recursive grep ending with a dot" },
    -- Two bare words are program + argument, never a sentence: a grammatical
    -- argument after a two-word program call must not read as prose.
    { "make all", "a make target that is also a stop-word" },
    { "echo on", "an echo argument that is also a stop-word" },
    { "git branch all", "a branch named like a stop-word" },
    -- A program that is not installed here is not a shape problem.
    { "terraform apply -auto-approve", "a plausible program word" },
  }
  for _, case in ipairs(good) do
    local okv, reason = q.validate_check(case[1])
    eq(okv, true, "validate_check accepts " .. case[2] .. " (" .. tostring(reason) .. ")")
    eq(reason, nil, "an accepted check has no reason: " .. case[2])
  end

  -- check_findings: blocking vs non-blocking --------------------------------

  local blocking, warnings = q.check_findings({ "true", broken, "git status --porcelain" })
  eq(#blocking, 1, "one blocking finding for the one broken check")
  eq(blocking[1] and blocking[1].severity, "blocking", "the finding is blocking")
  eq(blocking[1] and blocking[1].rule, "unexecutable_check", "the finding names the rule")
  has(blocking[1] and blocking[1].message or "", broken, "the finding cites the command verbatim")
  eq(#warnings, 0, "no warning for executable checks")

  local b2, w2 = q.check_findings({ "terraform apply" }, {
    resolve_program = function(name)
      return name ~= "terraform"
    end,
  })
  eq(#b2, 0, "an unresolvable program word is not blocking")
  eq(#w2, 1, "an unresolvable program word is reported as a warning")
  eq(w2[1] and w2[1].severity ~= "blocking", true, "the warning is not blocking")
  eq(w2[1] and w2[1].rule, "unresolved_program", "the warning names its rule")

  -- normalize wires the resolver and surfaces the non-blocking warning ------

  local warned, werr = q.normalize({
    tasks = {
      {
        title = "warning sheet",
        intent = "apply infra",
        files = { "infra/main.tf" },
        checks = { "terraform apply -auto-approve" },
      },
    },
  }, {
    resolve_program = function(name)
      return name ~= "terraform"
    end,
  })
  eq(werr, nil, "normalize accepts a sheet whose program is absent here")
  local warned_task = warned and warned.tasks[1]
  eq(warned_task and warned_task.quarantine, nil, "an unresolved program does not quarantine")
  eq(type(warned_task and warned_task.warnings), "table", "the task carries the warning")
  eq(warned_task and warned_task.warnings[1] and warned_task.warnings[1].rule, "unresolved_program",
    "the per-task warning names its rule")
  eq(warned and warned.warnings[1] and warned.warnings[1].rule, "unresolved_program",
    "the batch result surfaces the warning")

  -- normalize: a broken check quarantines the whole sheet -------------------

  local normalized, nerr = q.normalize({
    tasks = {
      {
        title = "broken sheet",
        intent = "serve",
        files = { "server.sh" },
        checks = { "true", broken },
        acceptance = { "the server starts" },
      },
    },
  })
  eq(nerr, nil, "normalize does not reject a quarantinable sheet")
  local broken_task = normalized and normalized.tasks[1]
  eq(type(broken_task), "table", "normalize returns the task")
  eq(type(broken_task and broken_task.quarantine), "table", "the task carries a quarantine")
  eq(broken_task and broken_task.quarantine.reason, "unexecutable_check", "the quarantine reason is named")
  eq(broken_task and broken_task.quarantine.rules[1], "unexecutable_check", "the quarantine rules name the rule")
  local qfinding = broken_task and broken_task.quarantine.findings and broken_task.quarantine.findings[1]
  eq(qfinding and qfinding.severity, "blocking", "the quarantine holds a blocking finding")
  has(qfinding and qfinding.message or "", broken, "the quarantine finding cites the command verbatim")

  -- normalize: a valid sheet comes out unchanged ----------------------------

  local valid, verr = q.normalize({
    tasks = {
      {
        title = "valid sheet",
        intent = "list files",
        files = { "README.md" },
        checks = { "true", "git status --porcelain" },
      },
    },
  })
  eq(verr, nil, "normalize accepts a valid sheet")
  local valid_task = valid and valid.tasks[1]
  eq(valid_task and valid_task.quarantine, nil, "a valid sheet carries no quarantine")
  eq(valid_task and valid_task.checks[1], "true", "the checks are kept unchanged")
  eq(valid_task and valid_task.checks[2], "git status --porcelain", "the second check is kept unchanged")

  -- apply: the quarantined task is never moved to ready ---------------------

  local root = maki.fs.joinpath(base, "state")
  local applied, aerr = q.apply(state, root, {
    ok = true,
    tasks = {
      valid_task,
      broken_task,
    },
    questions = {},
  }, {})
  eq(aerr, nil, "apply accepts a batch with a quarantined sheet")
  eq(#(applied and applied.tasks or {}), 2, "apply creates both tasks")

  local valid_id = applied and applied.tasks[1].id
  local broken_id = applied and applied.tasks[2].id

  local loaded = state.load(root)
  eq(loaded.tasks[valid_id] and loaded.tasks[valid_id].status, "ready", "the valid task is ready")
  eq(loaded.tasks[broken_id] and loaded.tasks[broken_id].status, "qualifying",
    "the quarantined task stays in qualifying, never ready")
  local stored = loaded.tasks[broken_id] and loaded.tasks[broken_id].quarantine
  eq(type(stored), "table", "the quarantine survives the projection")
  eq(stored and stored.reason, "unexecutable_check", "the stored reason is named")
  eq(stored and stored.rules and stored.rules[1], "unexecutable_check", "the stored rules name the rule")
  local stored_finding = stored and stored.findings and stored.findings[1]
  eq(stored_finding and stored_finding.severity, "blocking", "the stored finding is blocking")
  has(stored_finding and stored_finding.message or "", broken,
    "the stored finding cites the command verbatim")

  -- The sheet still exists, so a human can see why it is parked.
  local sheet = maki.fs.read(maki.fs.joinpath(root, "tasks", broken_id .. ".md"))
  eq(type(sheet), "string", "the quarantined sheet is written")

  -- A fresh replay of the journal yields the same quarantine.
  local replayed = state.load(root)
  eq(replayed.tasks[broken_id] and replayed.tasks[broken_id].quarantine ~= nil, true,
    "a replay keeps the quarantine")

  -- The analysis gate runs right after qualification: a clean analysis must
  -- not lift the qualifier's marker and must not move the task to ready.
  local gate = analyze.gate(state, root, { intention = "serve" })
  eq(type(gate), "table", "the analysis gate runs on the quarantined state")
  local promoted = false
  for _, id in ipairs(gate and gate.tasks or {}) do
    if id == broken_id then
      promoted = true
    end
  end
  eq(promoted, false, "the gate never promotes a task with an unexecutable check")
  local listed = false
  for _, id in ipairs(gate and gate.quarantined or {}) do
    if id == broken_id then
      listed = true
    end
  end
  eq(listed, true, "the gate reports the qualifier quarantine")
  local after_gate = state.load(root)
  eq(after_gate.tasks[broken_id] and after_gate.tasks[broken_id].status, "qualifying",
    "the gate leaves the quarantined task in qualifying")
  eq(after_gate.tasks[broken_id] and after_gate.tasks[broken_id].quarantine
    and after_gate.tasks[broken_id].quarantine.reason, "unexecutable_check",
    "the gate preserves the qualifier reason")

  -- The existing clear_quarantine contract is untouched: lifting the marker
  -- does not change the status, and the task then reads as not quarantined.
  local cleared, cerr = state.clear_quarantine(root, broken_id)
  eq(cerr, nil, "clear_quarantine has no error")
  eq(type(cleared), "table", "clear_quarantine returns the task record")
  local after = state.load(root)
  eq(after.tasks[broken_id] and after.tasks[broken_id].quarantine, nil, "the marker is gone")
  eq(after.tasks[broken_id] and after.tasks[broken_id].status, "qualifying",
    "clearing the quarantine leaves the status alone")
end
