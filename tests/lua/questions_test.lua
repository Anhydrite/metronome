-- Tests for maki/lua/metronome/questions.lua (REQ-20261114-25).
--
-- The question loop is exercised in two halves: the pure functions (dedup,
-- collect, synthesize) on hand-built tables, and the stateful half (round,
-- answer) on a real state root whose journal tests/run-lua.sh validates
-- afterwards. Nothing here spends a token: the state module is injected.

return function()
  local questions = load_module("questions")
  local qualify = load_module("qualify")
  local state = load_module("state")

  -- test_dir() empties and recreates the per-test workspace, so two runs (or
  -- two tests) never share a journal, a temporary repository or a worktree. The
  -- base itself is kept, because run-lua.sh validates the journal left in it.
  local base = test_dir("questions")

  local root = maki.fs.joinpath(base, "state")
  local journal_path = maki.fs.joinpath(root, "state.jsonl")
  local tasks_dir = maki.fs.joinpath(root, "tasks")

  -- The sheet a task starts with. Every answer the loop applies must rewrite
  -- this file, through the same renderer qualify.apply used.
  local function sheet_path(id)
    return maki.fs.joinpath(tasks_dir, id .. ".md")
  end

  local function write_sheet(id)
    local task = state.load(root).tasks[id]
    return maki.fs.write(sheet_path(id), qualify.sheet_markdown(task))
  end

  maki.fs.mkdir(tasks_dir, { parents = true })

  -- Every answer call injects the one sheet renderer and the sheet directory:
  -- questions.answer refuses to run without them.
  local function answer_opts(extra)
    local opts = { qualify = qualify, tasks_dir = tasks_dir }
    for key, value in pairs(extra or {}) do
      opts[key] = value
    end
    return opts
  end

  -- dedup_key --------------------------------------------------------------

  eq(questions.MAX_PER_ROUND_DEFAULT, 15, "the per-round cap defaults to 15")
  eq(questions.dedup_key("  Which AUTH?  "), "which auth", "dedup_key lowercases, trims and strips punctuation")
  eq(questions.dedup_key("which auth"), "which auth", "dedup_key keeps an already-normal key")
  eq(questions.dedup_key("  Which AUTH?  "), questions.dedup_key("which auth"), "two variants share one key")
  eq(questions.dedup_key("Which\n\tAUTH   now?!"), "which auth now", "dedup_key collapses whitespace")
  eq(questions.dedup_key("What.now."), "what.now", "dedup_key only strips trailing punctuation")
  eq(questions.dedup_key(nil), "", "nil is an empty key")
  eq(questions.dedup_key(42), "", "a number is an empty key")
  eq(questions.dedup_key({}), "", "a table is an empty key")

  -- collect ----------------------------------------------------------------

  local synthetic = {
    tasks = {
      ["T-20261114-0001"] = {
        id = "T-20261114-0001",
        status = "awaiting_answers",
        created_at = "2026-11-14T00:00:01Z",
        questions = {
          { id = "q1", text = "Which AUTH?" },
          { id = "q2", text = "Which database?" },
        },
      },
      ["T-20261114-0002"] = {
        id = "T-20261114-0002",
        status = "awaiting_answers",
        created_at = "2026-11-14T00:00:02Z",
        questions = { { id = "q1", text = "Which AUTH?" } },
      },
      ["T-20261114-0003"] = {
        id = "T-20261114-0003",
        status = "ready",
        created_at = "2026-11-14T00:00:03Z",
        questions = { { id = "q1", text = "Should be ignored?" } },
      },
      ["T-20261114-0004"] = {
        id = "T-20261114-0004",
        status = "awaiting_answers",
        created_at = "2026-11-14T00:00:04Z",
        questions = { { id = "q1", text = "Already answered?", answer = "yes" } },
      },
    },
  }

  local pending = questions.collect(synthetic)
  eq(#pending, 3, "collect keeps the three unanswered questions")
  eq(pending[1].task_id, "T-20261114-0001", "collect sorts tasks by id")
  eq(pending[1].question_id, "q1", "collect keeps the question id")
  eq(pending[1].index, 1, "collect records the question index")
  eq(pending[1].text, "Which AUTH?", "collect keeps the text verbatim")
  eq(pending[1].created_at, "2026-11-14T00:00:01Z", "collect carries created_at")
  eq(pending[2].question_id, "q2", "collect keeps the second question")
  eq(pending[2].index, 2, "collect records the second index")
  eq(pending[3].task_id, "T-20261114-0002", "the duplicate-text question is still collected")
  eq(pending[3].text, "Which AUTH?", "the duplicate keeps its own text")
  eq(#questions.collect({ tasks = {} }), 0, "collect on an empty state is empty")
  eq(#questions.collect(nil), 0, "collect on nil is empty")

  local no_id = questions.collect({
    tasks = {
      ["T-20261114-0005"] = {
        id = "T-20261114-0005",
        status = "awaiting_answers",
        questions = { { text = "No id?" } },
      },
    },
  })
  eq(no_id[1] and no_id[1].question_id, "q1", "a missing question id falls back to q<index>")

  -- synthesize -------------------------------------------------------------

  local synth_pending = {
    { task_id = "T-20261114-0001", question_id = "q1", text = "Which AUTH?", index = 1, created_at = "2026-11-14T00:00:02Z" },
    { task_id = "T-20261114-0002", question_id = "q1", text = "which auth", index = 1, created_at = "2026-11-14T00:00:01Z" },
    { task_id = "T-20261114-0003", question_id = "q1", text = "Which cache?", index = 1, created_at = "2026-11-14T00:00:03Z" },
  }
  local synth = questions.synthesize(synth_pending, { blockers = { ["T-20261114-0003"] = 2 } })
  eq(synth.total, 2, "duplicates collapse into one group")
  eq(synth.truncated, 0, "nothing is truncated without a cap")
  eq(#synth.questions, 2, "two groups are kept")
  eq(synth.questions[1].id, "T-20261114-0003/q1", "the blocking group ranks first")
  eq(synth.questions[1].priority, 2, "the priority is the blocker count")
  eq(synth.questions[1].blocking, true, "a blocking group is flagged")
  eq(synth.questions[2].id, "T-20261114-0001/q1", "the id is <task_id>/<question_id>")
  eq(synth.questions[2].text, "Which AUTH?", "the first text is canonical")
  eq(synth.questions[2].blocking, false, "a non-blocking group is not flagged")
  eq(synth.questions[2].priority, 0, "a non-blocking group has priority 0")
  eq(#synth.questions[2].sources, 2, "both duplicate sources are listed")
  eq(synth.questions[2].sources[1].task_id, "T-20261114-0001", "the first source comes first")
  eq(synth.questions[2].sources[2].task_id, "T-20261114-0002", "the second source follows")
  eq(synth.questions[2].sources[2].question_id, "q1", "sources carry the question id")

  local capped = questions.synthesize({
    { task_id = "T-1", question_id = "q1", text = "one", index = 1, created_at = "2026-11-14T00:00:01Z" },
    { task_id = "T-2", question_id = "q1", text = "two", index = 1, created_at = "2026-11-14T00:00:02Z" },
    { task_id = "T-3", question_id = "q1", text = "three", index = 1, created_at = "2026-11-14T00:00:03Z" },
  }, { max_questions = 2 })
  eq(capped.total, 3, "the cap reports the full total")
  eq(#capped.questions, 2, "the cap keeps two")
  eq(capped.truncated, 1, "the cap reports one truncated")
  eq(capped.questions[1].id, "T-1/q1", "ties break on created_at")

  local many = {}
  for i = 1, 16 do
    many[i] = {
      task_id = string.format("T-%02d", i),
      question_id = "q1",
      text = "question " .. i,
      index = 1,
      created_at = "2026-11-14T00:00:00Z",
    }
  end
  local default_cap = questions.synthesize(many)
  eq(#default_cap.questions, 15, "the default cap is 15")
  eq(default_cap.total, 16, "the default cap still reports the total")
  eq(default_cap.truncated, 1, "the default cap truncates the excess")

  -- round ------------------------------------------------------------------

  local a, aerr0 = state.create(root, {
    id = "T-20261114-aaaa",
    title = "Auth task",
    status = "awaiting_answers",
    created_at = "2026-11-14T00:00:01Z",
    questions = {
      { id = "q1", text = "Which AUTH?" },
      { id = "q2", text = "Which database?" },
    },
  })
  eq(type(a), "table", "task A is created")
  eq(aerr0, nil, "creating task A has no error")
  local b = state.create(root, {
    id = "T-20261114-bbbb",
    title = "Duplicate auth task",
    status = "awaiting_answers",
    created_at = "2026-11-14T00:00:02Z",
    questions = { { id = "q1", text = "which auth" } },
  })
  eq(type(b), "table", "task B is created")
  local c = state.create(root, {
    id = "T-20261114-cccc",
    title = "Cache task",
    status = "awaiting_answers",
    created_at = "2026-11-14T00:00:03Z",
    questions = { { id = "q1", text = "Which cache?" } },
  })
  eq(type(c), "table", "task C is created")
  local d = state.create(root, {
    id = "T-20261114-dddd",
    title = "Dependent task",
    status = "ready",
    created_at = "2026-11-14T00:00:04Z",
    depends_on = { "T-20261114-cccc" },
  })
  eq(type(d), "table", "task D is created")

  for _, id in ipairs({
    "T-20261114-aaaa",
    "T-20261114-bbbb",
    "T-20261114-cccc",
    "T-20261114-dddd",
  }) do
    write_sheet(id)
  end
  local untouched_sheet = maki.fs.read(sheet_path("T-20261114-dddd"))
  eq(type(untouched_sheet), "string", "the unrelated task has an initial sheet")

  local round, rerr = questions.round(state, root, { max_questions = 2 })
  eq(rerr, nil, "round has no error")
  eq(round and round.total, 3, "round sees three groups")
  eq(round and #round.questions, 2, "round caps at two")
  eq(round and round.truncated, 1, "round reports the truncation")
  eq(round and round.questions[1].id, "T-20261114-cccc/q1", "the blocking task ranks first")
  eq(round and round.questions[1].priority, 1, "the blocker count is one")
  eq(round and round.questions[1].blocking, true, "the blocking task is flagged")
  eq(round and round.questions[2].id, "T-20261114-aaaa/q1", "the deduped group follows by created_at")
  eq(round and #round.questions[2].sources, 2, "the deduped group has both sources")
  eq(round and round.questions[2].text, "Which AUTH?", "the first text is canonical")

  local full_round = questions.round(state, root)
  eq(full_round and full_round.total, 3, "the default round sees every group")
  eq(full_round and #full_round.questions, 3, "the default round keeps every group")

  -- answer: the deduped canonical id writes to both sources -----------------

  local ans, anserr = questions.answer(
    state, root, { ["T-20261114-aaaa/q1"] = "OAuth" },
    answer_opts({ now = "2026-11-14T12:00:00Z" })
  )
  eq(anserr, nil, "answer has no error")
  eq(ans and ans.answered, 1, "one answer was given")
  eq(ans and ans.applied, 2, "the answer is applied to both sources")
  eq(ans and #ans.tasks, 2, "two tasks moved")
  eq(ans and ans.tasks[1], "T-20261114-aaaa", "the first moved task is sorted")
  eq(ans and ans.tasks[2], "T-20261114-bbbb", "the second moved task is sorted")

  local after = state.load(root)
  eq(after.tasks["T-20261114-aaaa"].status, "qualifying", "task A moved to qualifying")
  eq(after.tasks["T-20261114-bbbb"].status, "qualifying", "task B moved to qualifying")
  eq(after.tasks["T-20261114-aaaa"].questions[1].answer, "OAuth", "task A keeps the answer")
  eq(after.tasks["T-20261114-aaaa"].questions[1].answered_at, "2026-11-14T12:00:00Z", "task A records answered_at")
  eq(after.tasks["T-20261114-aaaa"].questions[1].id, "q1", "the question id is preserved")
  eq(after.tasks["T-20261114-aaaa"].questions[1].text, "Which AUTH?", "the question text is preserved")
  eq(after.tasks["T-20261114-aaaa"].questions[2].answer, nil, "the other question is untouched")
  eq(after.tasks["T-20261114-bbbb"].questions[1].answer, "OAuth", "task B keeps the answer")
  eq(after.tasks["T-20261114-bbbb"].questions[1].answered_at, "2026-11-14T12:00:00Z", "task B records answered_at")

  -- the sheet the implementer reads carries the answer ---------------------

  local sheet_a = maki.fs.read(sheet_path("T-20261114-aaaa"))
  has(sheet_a or "", "- q1: Which AUTH?", "task A's sheet keeps the question line")
  has(sheet_a or "", "  - Réponse (2026-11-14T12:00:00Z): OAuth",
    "task A's sheet renders the answer under its question")
  local sheet_b = maki.fs.read(sheet_path("T-20261114-bbbb"))
  has(sheet_b or "", "OAuth", "the duplicate source's sheet carries the answer too")
  eq(maki.fs.read(sheet_path("T-20261114-dddd")), untouched_sheet,
    "a task whose questions got no answer keeps its sheet bytes")
  eq(sheet_a, qualify.sheet_markdown(after.tasks["T-20261114-aaaa"]),
    "the rewritten sheet is exactly what sheet_markdown renders")

  -- the answer must survive journal replay, not just the projection --------

  maki.fs.rm(maki.fs.joinpath(root, "state.json"))
  local replayed = state.load(root)
  eq(replayed.tasks["T-20261114-aaaa"].questions[1].answer, "OAuth", "the answer survives journal replay")
  eq(replayed.tasks["T-20261114-bbbb"].questions[1].answer, "OAuth", "the duplicate source survives replay")
  eq(replayed.tasks["T-20261114-aaaa"].status, "qualifying", "the status survives replay")

  -- a remaining question on an already-qualifying task ---------------------

  local rest, resterr = questions.answer(
    state, root, { ["T-20261114-aaaa/q2"] = "Postgres" },
    answer_opts({ now = "2026-11-14T12:05:00Z" })
  )
  eq(resterr, nil, "answering a remaining question on a qualifying task does not fail")
  eq(rest and rest.answered, 1, "the remaining answer is counted")
  eq(rest and rest.applied, 1, "the remaining answer is written once")
  eq(rest and #rest.tasks, 0, "an already-qualifying task is not re-added")
  local after_rest = state.load(root)
  eq(after_rest.tasks["T-20261114-aaaa"].questions[2].answer, "Postgres", "the remaining answer is stored")
  eq(after_rest.tasks["T-20261114-aaaa"].status, "qualifying", "the task stays qualifying")

  -- refusals write nothing -------------------------------------------------

  local before_journal = maki.fs.read(journal_path)
  eq(type(before_journal), "string", "the journal exists before the refusals")

  local unknown, uerr = questions.answer(
    state, root, { ["T-20261114-aaaa/nope"] = "x" }, answer_opts()
  )
  eq(unknown, nil, "an unknown id returns nil")
  eq(uerr ~= nil and uerr:find("unknown question id", 1, true) ~= nil, true, "the unknown id explains itself")
  eq(maki.fs.read(journal_path), before_journal, "a refused answer writes nothing")

  local mixed, merr = questions.answer(state, root, {
    ["T-20261114-cccc/q1"] = "redis",
    ["T-20261114-zzzz/q1"] = "x",
  }, answer_opts())
  eq(mixed, nil, "a partially invalid batch returns nil")
  eq(merr ~= nil and merr:find("unknown question id", 1, true) ~= nil, true, "the invalid entry is named")
  eq(maki.fs.read(journal_path), before_journal, "a partially invalid batch writes nothing")

  local empty, eerr = questions.answer(
    state, root, { ["T-20261114-cccc/q1"] = "   " }, answer_opts()
  )
  eq(empty, nil, "an empty answer returns nil")
  eq(eerr ~= nil and eerr:find("non-empty string", 1, true) ~= nil, true, "the empty answer explains itself")
  eq(maki.fs.read(journal_path), before_journal, "an empty answer writes nothing")

  local notstr, nserr = questions.answer(
    state, root, { ["T-20261114-cccc/q1"] = 42 }, answer_opts()
  )
  eq(notstr, nil, "a non-string answer returns nil")
  eq(nserr ~= nil and nserr:find("non-empty string", 1, true) ~= nil, true, "the non-string answer explains itself")

  local bad, baderr = questions.answer(state, root, nil, answer_opts())
  eq(bad, nil, "nil answers returns nil")
  eq(baderr, "answers must be a table", "nil answers explains itself")

  -- the list form ----------------------------------------------------------

  local listed, lerr = questions.answer(state, root, {
    { id = "T-20261114-cccc/q1", answer = "redis" },
  }, answer_opts({ now = "2026-11-14T12:10:00Z" }))
  eq(lerr, nil, "the list form has no error")
  eq(listed and listed.answered, 1, "the list form counts the answer")
  eq(listed and listed.applied, 1, "the list form applies the answer")
  eq(listed and listed.tasks[1], "T-20261114-cccc", "the list form moves the task")
  local after_list = state.load(root)
  eq(after_list.tasks["T-20261114-cccc"].questions[1].answer, "redis", "the list form stores the answer")
  eq(after_list.tasks["T-20261114-cccc"].status, "qualifying", "the list form moves the task to qualifying")

  -- named_paths ------------------------------------------------------------

  eq(table.concat(questions.named_paths("see `docs/configuration.md`, then schemas/config.schema.json"), ","),
    "docs/configuration.md,schemas/config.schema.json",
    "named_paths accepts a backticked path and a comma-terminated one, sorted")
  eq(table.concat(questions.named_paths("./src/a.lua and src\\b.lua"), ","),
    "src/a.lua,src/b.lua",
    "named_paths normalizes ./ and backslashes like converge.normalize_path")
  eq(#questions.named_paths("v1.2, https://exemple/x.y, /etc/passwd, ../hors.lua, --flag/x"), 0,
    "named_paths rejects an extensionless token, a URL, an absolute path, a parent path and a flag path")
  eq(table.concat(questions.named_paths("Modifiez `docs/configuration.md`."), ","),
    "docs/configuration.md",
    "named_paths keeps a backticked path that ends the sentence (period after the backtick)")
  eq(table.concat(questions.named_paths("Reportez la règle dans (`docs/configuration.md`)."), ","),
    "docs/configuration.md",
    "named_paths keeps a backticked path wrapped in parentheses and ended by a period")
  eq(#questions.named_paths("une phrase en français, sans chemin"), 0,
    "named_paths finds nothing in prose")
  eq(#questions.named_paths(nil), 0, "named_paths on nil is empty")

  -- answer: a constraining reply widens files ---------------------------------

  local wide_id = "T-20261114-wide"
  state.create(root, {
    id = wide_id,
    title = "Widened task",
    status = "awaiting_answers",
    created_at = "2026-11-14T00:00:06Z",
    files = { "./maki/lua/metronome/runtime.lua", "tests/lua/runtime_scheduler_test.lua" },
    questions = { { id = "q1", text = "Which files should change?" } },
  })
  local constrained = "Ajoutez `schemas/config.schema.json`, maki/lua/metronome/config.lua, "
    .. "templates/config.toml et ./docs/configuration.md."
  local log_path = maki.fs.joinpath(root, "runtime.log")

  local wide_answer, wide_err = questions.answer(
    state, root, { [wide_id .. "/q1"] = constrained },
    answer_opts({ now = "2026-11-14T12:20:00Z" })
  )
  eq(wide_err, nil, "the widening answer has no error")
  local named_four = {
    "docs/configuration.md",
    "maki/lua/metronome/config.lua",
    "schemas/config.schema.json",
    "templates/config.toml",
  }
  eq(table.concat(wide_answer and wide_answer.widened[wide_id] or {}, ","),
    table.concat(named_four, ","),
    "answer reports the paths it added per task")
  local wide_after = state.load(root).tasks[wide_id]
  eq(table.concat(wide_after.files, ","),
    "maki/lua/metronome/runtime.lua,tests/lua/runtime_scheduler_test.lua,"
      .. table.concat(named_four, ","),
    "files keeps the declared order and appends the named paths, deduped and normalized")
  eq(wide_after.questions[1].answer, constrained, "the answer text is stored verbatim")
  eq(wide_after.questions[1].text, "Which files should change?", "the question text is untouched")
  eq(wide_after.status, "qualifying", "the answered task moves to qualifying")

  local wide_sheet = maki.fs.read(sheet_path(wide_id))
  for _, path in ipairs(named_four) do
    has(wide_sheet or "", path, "the re-rendered sheet lists " .. path)
  end

  local wide_note = nil
  for _, text in ipairs(wide_after.notes or {}) do
    if type(text) == "string" and text:sub(1, #"files_widened:") == "files_widened:" then
      wide_note = text
    end
  end
  has(wide_note or "", "q1", "the files_widened note names the question id")
  for _, path in ipairs(named_four) do
    has(wide_note or "", path, "the files_widened note names " .. path)
  end

  local log_after = maki.fs.read(log_path) or ""
  has(log_after, "files_widened task=" .. wide_id .. " question=q1 files=",
    "runtime.log records the widening once, naming task and question")
  for _, path in ipairs(named_four) do
    has(log_after, path, "runtime.log names " .. path)
  end
  eq(log_after:find("%[%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ%] files_widened", 1) ~= nil, true,
    "runtime.log line is timestamped with an iso8601 stamp")

  -- answer: a prose reply without a path adds nothing ------------------------

  local prose_id = "T-20261114-pros"
  state.create(root, {
    id = prose_id,
    title = "Prose task",
    status = "awaiting_answers",
    created_at = "2026-11-14T00:00:07Z",
    files = { "src/keep.lua" },
    questions = { { id = "q1", text = "Anything else?" } },
  })
  local prose_answer, prose_err = questions.answer(
    state, root, {
      [prose_id .. "/q1"] = "Utilisez la v1.2 de https://exemple/x.y, pas /etc/passwd, "
        .. "ni ../hors.lua, ni --flag/x, et rien d'autre.",
    },
    answer_opts({ now = "2026-11-14T12:21:00Z" })
  )
  eq(prose_err, nil, "the prose answer has no error")
  eq(prose_answer and prose_answer.widened[prose_id], nil,
    "a prose answer reports no widening")
  local prose_after = state.load(root).tasks[prose_id]
  eq(table.concat(prose_after.files, ","), "src/keep.lua", "a prose answer keeps files unchanged")
  eq(maki.fs.read(log_path), log_after, "a prose answer writes no runtime.log line")
  local prose_note = nil
  for _, text in ipairs(prose_after.notes or {}) do
    if type(text) == "string" and text:sub(1, #"files_widened:") == "files_widened:" then
      prose_note = text
    end
  end
  eq(prose_note, nil, "a prose answer writes no files_widened note")

  -- answer: re-naming a declared file changes nothing -----------------------

  local same_id = "T-20261114-same"
  state.create(root, {
    id = same_id,
    title = "Same file task",
    status = "awaiting_answers",
    created_at = "2026-11-14T00:00:08Z",
    files = { "src/a.lua", "src/b.lua" },
    questions = { { id = "q1", text = "Which file?" } },
  })
  local same_answer, same_err = questions.answer(
    state, root, { [same_id .. "/q1"] = "Touchez `src/b.lua` uniquement." },
    answer_opts({ now = "2026-11-14T12:22:00Z" })
  )
  eq(same_err, nil, "the same-file answer has no error")
  eq(same_answer and same_answer.widened[same_id], nil,
    "re-naming a declared file reports no widening")
  local same_after = state.load(root).tasks[same_id]
  eq(table.concat(same_after.files, ","), "src/a.lua,src/b.lua",
    "re-naming a declared file neither adds nor reorders")
  eq(maki.fs.read(log_path), log_after, "re-naming a declared file writes no runtime.log line")

  -- a failing sheet write is an error, not a silent success ----------------

  local e = state.create(root, {
    id = "T-20261114-eeee",
    title = "Sheet failure task",
    status = "awaiting_answers",
    created_at = "2026-11-14T00:00:05Z",
    questions = { { id = "q1", text = "Which region?" } },
  })
  eq(type(e), "table", "task E is created")

  -- A regular file where the sheet directory should be: every write fails.
  local blocked = maki.fs.joinpath(base, "blocked")
  maki.fs.write(blocked, "not a directory")
  local unwritten, unwritten_err = questions.answer(
    state, root, { ["T-20261114-eeee/q1"] = "eu-west" },
    { qualify = qualify, tasks_dir = maki.fs.joinpath(blocked, "tasks") }
  )
  eq(unwritten, nil, "a failing sheet write returns nil")
  eq(
    unwritten_err ~= nil and unwritten_err:find("cannot write sheet for T-20261114-eeee", 1, true) ~= nil,
    true,
    "the sheet failure names the task"
  )
end
