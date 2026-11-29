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
    -- A program-like first word does not launder a sentence: the grammatical
    -- word right after it (or a run of several of them) still gives it away.
    { "make it work", "prose with a pronoun after a make-like program" },
    { "pytest must succeed", "prose with a modal after a program word" },
    { "start the server", "prose shaped as verb + determiner" },
    { "eslint --fix all of the files", "prose whose stop-words sit in a later run" },
    { 'echo "hello', "an unbalanced double quote" },
    { "echo 'hello", "an unbalanced single quote" },
    { "echo $(git status", "an unbalanced parenthesis" },
    { "echo hi)", "a closing parenthesis with no opening" },
    { "PORT=0 server & curl localhost:$PORT", "a background job reading an unassigned variable" },
    { "server & echo $PORT", "a background job reading $PORT never assigned" },
    -- Prose is caught in every simple command, not only the first: a sentence
    -- hidden after a shell operator must not slip through as a composition.
    { "echo ok && all tests pass", "prose hidden in a second segment" },
    { "true && every check is green", "prose led by a determiner after &&" },
    { "echo ok && the build succeeds", "prose after a first command" },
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
    -- A stop-word used as a plain argument is still a command: a run of only
    -- two bare words is program + argument, never a sentence.
    { "grep -rn the src", "a stop-word as a grep pattern" },
    { "grep -n the README", "a stop-word before a capitalised argument" },
    -- A stop-word as the second bare token of a longer real invocation is an
    -- argument, not a sentence: these must never be refused as prose.
    { "make all test", "a grammatical make target followed by another target" },
    { "make all install", "two grammatical make targets" },
    { "make all of install", "several grammatical words as plain make targets" },
    { "grep the src", "a three-word grep for a grammatical pattern" },
    { "echo the result", "an echo of a grammatical word" },
    { "grep in the src", "a preposition and article as grep arguments" },
    { "echo all of the args", "a run of determiners as plain echo arguments" },
    { "grep sure file", "a predicate word used as a lone pattern" },
    -- A program name may start with a digit or be a variable expansion: both
    -- are executable shapes, not prose.
    { "7z x file.7z", "a program name starting with a digit" },
    { "2to3 -w .", "another digit-leading program name" },
    { "$MAKE test", "a program chosen by a variable expansion" },
    -- A program that is not installed here is not a shape problem.
    { "terraform apply -auto-approve", "a plausible program word" },
    -- Shell syntax is executable, not prose: subshells, the test builtin and
    -- keyword-led compositions are real checks that must never be refused.
    { "(cd src && make)", "a subshell composition" },
    { "[ -f deploy.md ]", "the test builtin" },
    { "[[ -f deploy.md ]]", "the bash test builtin" },
    { "if [ -f x ]; then echo ok; fi", "an if/then/fi composition" },
    { "for f in src; do test -f $f; done", "a for/do/done composition" },
    { "true && make all", "a composition whose second program is a stop-word" },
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

  -- The default resolver (no injected `resolve_program`) really probes PATH
  -- through `command -v`: a program no machine has yields the warning, a real
  -- program does not. This pins the wiring in qualify.run, not just the
  -- injected path.
  local function resolver_runner(checks)
    return function()
      return {
        ok = true,
        text = maki.json.encode({
          tasks = {
            {
              title = "resolver sheet",
              intent = "inspect",
              files = { "README.md" },
              checks = checks,
            },
          },
          questions = {},
        }),
        cost = 0,
      }
    end
  end

  local absent = q.run({
    intention = "inspect",
    runner = resolver_runner({ "metronome-no-such-program-xyz --version" }),
    session_opts = {},
    validator = function() return true, nil end,
  })
  eq(absent and absent.ok, true, "run accepts a sheet naming an absent program")
  eq(absent and absent.tasks[1] and absent.tasks[1].quarantine, nil,
    "an absent program does not quarantine through the default resolver")
  eq(absent and absent.warnings[1] and absent.warnings[1].rule, "unresolved_program",
    "the default resolver reports the program it cannot resolve")
  has(absent and absent.warnings[1] and absent.warnings[1].message or "",
    "metronome-no-such-program-xyz", "the default warning names the program")

  local present = q.run({
    intention = "inspect",
    runner = resolver_runner({ "sh -c true" }),
    session_opts = {},
    validator = function() return true, nil end,
  })
  eq(present and present.ok, true, "run accepts a sheet naming a present program")
  eq(#(present and present.warnings or {}), 0,
    "the default resolver is silent for a program that resolves on PATH")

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

  -- A sheet whose checks are shell compositions is valid and unchanged too:
  -- the validator must not refuse executable syntax as prose.
  local composed, cnerr = q.normalize({
    tasks = {
      {
        title = "composed checks",
        intent = "verify the deploy plan",
        files = { "deploy.md" },
        checks = { "[ -f deploy.md ]", "if [ -f deploy.md ]; then true; fi", "(cd src && make)" },
      },
    },
  })
  eq(cnerr, nil, "normalize accepts shell compositions")
  eq(composed and composed.tasks[1] and composed.tasks[1].quarantine, nil,
    "an executable composition is not quarantined")
  eq(composed and composed.tasks[1] and composed.tasks[1].checks[1], "[ -f deploy.md ]",
    "the composition is kept unchanged")

  -- The reviewer's false-positive cases must never quarantine a real sheet:
  -- a grammatical word as a bare argument of a longer invocation (`make all
  -- test`, `grep the src`, `echo the result`) is an argument, and a program
  -- name starting with a digit is executable. normalize must keep the sheet as
  -- is, not park it in qualifying.
  local reviewer_checks = {
    "make all test",
    "make all install",
    "grep the src",
    "echo the result",
    "7z x file.7z",
    "2to3 -w .",
  }
  local accepted, acerr = q.normalize({
    tasks = {
      {
        title = "reviewer cases",
        intent = "run the build",
        files = { "Makefile" },
        checks = reviewer_checks,
      },
    },
  })
  eq(acerr, nil, "normalize accepts the reviewer's legitimate commands")
  local accepted_task = accepted and accepted.tasks[1]
  eq(accepted_task and accepted_task.quarantine, nil,
    "a grammatical argument of a longer command does not quarantine the sheet")
  for i, check in ipairs(reviewer_checks) do
    eq(accepted_task and accepted_task.checks[i], check,
      "the legitimate check is kept unchanged: " .. check)
  end

  -- Prose hidden in a second segment quarantines the sheet and is cited
  -- verbatim, exactly like prose in the first segment.
  local prose_check = "echo ok && all tests pass"
  local prose_sheet, pserr = q.normalize({
    tasks = {
      {
        title = "prose sheet",
        intent = "serve",
        files = { "server.sh" },
        checks = { prose_check },
      },
    },
  })
  eq(pserr, nil, "normalize keeps a sheet with prose in a later segment")
  local prose_quarantine = prose_sheet and prose_sheet.tasks[1] and prose_sheet.tasks[1].quarantine
  eq(prose_quarantine and prose_quarantine.reason, "unexecutable_check",
    "prose in a later segment quarantines the sheet")
  has(prose_quarantine and prose_quarantine.findings[1] and prose_quarantine.findings[1].message or "",
    prose_check, "the finding cites the prose check verbatim")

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

  -- The same durability holds when the gate runs the way the pipeline runs it:
  -- with a semantic runner, a repo to fingerprint and a cache to reuse. A clean
  -- analysis of the sheet must still not lift a marker it did not write.
  local real_root = maki.fs.joinpath(base, "state-real-gate")
  local real_applied, real_err = q.apply(state, real_root, {
    ok = true,
    tasks = { valid_task, broken_task },
    questions = {},
  }, {})
  eq(real_err, nil, "apply into the pipeline-shaped root succeeds")
  local real_broken_id = real_applied and real_applied.tasks[2].id
  eq(real_applied and real_applied.tasks[2].quarantine ~= nil, true,
    "the pipeline-shaped apply keeps the quarantine marker")

  local clean_runner = function()
    return { ok = true, text = "[]" }
  end
  local semantic_gate = analyze.gate(state, real_root, {
    intention = "serve",
    repo = base,
    runner = clean_runner,
    semantic = true,
    tasks_dir = maki.fs.joinpath(real_root, "tasks"),
  })
  eq(type(semantic_gate), "table", "the semantic gate runs")
  eq(semantic_gate and semantic_gate.verdict, "ok", "the clean analysis is ok")
  local semantic_promoted = false
  for _, id in ipairs(semantic_gate and semantic_gate.tasks or {}) do
    if id == real_broken_id then
      semantic_promoted = true
    end
  end
  eq(semantic_promoted, false, "a clean semantic analysis never promotes an unexecutable-check task")
  local semantic_state = state.load(real_root)
  eq(semantic_state.tasks[real_broken_id] and semantic_state.tasks[real_broken_id].status, "qualifying",
    "the real-path gate leaves the quarantined task in qualifying")
  eq(semantic_state.tasks[real_broken_id] and semantic_state.tasks[real_broken_id].quarantine
    and semantic_state.tasks[real_broken_id].quarantine.reason, "unexecutable_check",
    "the real-path gate preserves the qualifier reason")

  -- A second pass replays the cached analysis: the marker must survive that too.
  local cached_gate = analyze.gate(state, real_root, {
    intention = "serve",
    repo = base,
    runner = clean_runner,
    semantic = true,
    tasks_dir = maki.fs.joinpath(real_root, "tasks"),
  })
  eq(cached_gate and cached_gate.cached, true, "the second gate reuses the cached analysis")
  local cached_promoted = false
  for _, id in ipairs(cached_gate and cached_gate.tasks or {}) do
    if id == real_broken_id then
      cached_promoted = true
    end
  end
  eq(cached_promoted, false, "a cached clean analysis never promotes an unexecutable-check task")
  local cached_state = state.load(real_root)
  eq(cached_state.tasks[real_broken_id] and cached_state.tasks[real_broken_id].quarantine
    and cached_state.tasks[real_broken_id].quarantine.reason, "unexecutable_check",
    "the cached pass keeps the qualifier reason")

  -- A quarantined sheet that also asks a question parks in awaiting_answers,
  -- never in ready: the answer round moves it back to qualifying, where the
  -- gate re-evaluates it against a marker it still carries.
  local asking = q.normalize({
    tasks = {
      {
        title = "asking broken sheet",
        intent = "serve",
        files = { "server.sh" },
        checks = { broken },
        questions = { { id = "q1", text = "which port?" } },
      },
    },
    questions = { { id = "q1", text = "which port?" } },
  })
  eq(type(asking), "table", "normalize keeps a quarantinable sheet that asks a question")
  local ask_root = maki.fs.joinpath(base, "state-asking")
  local ask_applied, ask_err = q.apply(state, ask_root, {
    ok = true,
    tasks = { asking.tasks[1] },
    questions = asking.questions,
  }, {})
  eq(ask_err, nil, "apply accepts a quarantined sheet with a question")
  local ask_id = ask_applied and ask_applied.tasks[1].id
  local ask_state = state.load(ask_root)
  eq(ask_state.tasks[ask_id] and ask_state.tasks[ask_id].status, "awaiting_answers",
    "the asking sheet waits for its answer, never becomes ready")
  eq(ask_state.tasks[ask_id] and ask_state.tasks[ask_id].quarantine ~= nil, true,
    "the asking sheet keeps its quarantine marker")

  -- qualify.run wires the resolver and surfaces the non-blocking warning, and
  -- still quarantines a genuinely unexecutable check end to end.
  local function answer(sheet)
    return function()
      return { ok = true, text = maki.json.encode(sheet), cost = 0 }
    end
  end
  local warn_run = q.run({
    intention = "apply infra",
    runner = answer({
      tasks = {
        {
          title = "warn sheet",
          intent = "apply infra",
          files = { "infra/main.tf" },
          checks = { "terraform apply -auto-approve" },
        },
      },
      questions = {},
    }),
    session_opts = {},
    validator = function() return true, nil end,
    resolve_program = function(name) return name ~= "terraform" end,
  })
  eq(warn_run and warn_run.ok, true, "qualify.run accepts a sheet whose program is absent here")
  eq(warn_run and warn_run.tasks[1] and warn_run.tasks[1].quarantine, nil,
    "an unresolved program does not quarantine through run")
  eq(warn_run and warn_run.warnings[1] and warn_run.warnings[1].rule, "unresolved_program",
    "qualify.run surfaces the non-blocking warning")

  local broken_run = q.run({
    intention = "serve",
    runner = answer({
      tasks = {
        {
          title = "broken sheet",
          intent = "serve",
          files = { "server.sh" },
          checks = { broken },
        },
      },
      questions = {},
    }),
    session_opts = {},
    validator = function() return true, nil end,
    resolve_program = function() return true end,
  })
  eq(broken_run and broken_run.ok, true, "qualify.run keeps a quarantinable sheet")
  local run_quarantine = broken_run and broken_run.tasks[1] and broken_run.tasks[1].quarantine
  eq(run_quarantine and run_quarantine.reason, "unexecutable_check",
    "qualify.run quarantines an unexecutable check")
  has(run_quarantine and run_quarantine.findings[1] and run_quarantine.findings[1].message or "", broken,
    "the run-level finding cites the command verbatim")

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
