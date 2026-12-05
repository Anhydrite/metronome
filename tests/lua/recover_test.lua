-- Tests for maki/lua/metronome/recover.lua (T-20261122-001e).
--
-- The module is the only authority that turns a run error into a typed cause
-- and a bounded retry decision. These tests pin the closed cause set, the
-- exponential backoff and its cap, the escalation bound, and the promise that
-- no input (including nil) ever raises.

return function()
  local recover = load_module("recover")

  local function cause_of(err, opts)
    local got = recover.classify(err, opts)
    return got and got.cause
  end

  -- Defaults ----------------------------------------------------------------

  eq(recover.DEFAULTS.max_attempts, 3, "default max_attempts is 3")
  eq(recover.DEFAULTS.backoff_base_secs, 30, "default backoff base is 30s")
  eq(recover.DEFAULTS.backoff_max_secs, 900, "default backoff is capped at 900s")
  eq(recover.DEFAULTS.factor, 2, "default backoff factor is 2")

  -- Every cause is recognised ----------------------------------------------

  local cases = {
    { "git_identity", "fatal: Please tell me who you are.\nRun git config --global user.email ..." },
    { "git_identity", "error: unable to auto-detect email address ('root@localhost')" },
    { "network", "fatal: unable to access 'https://github.com/x/y': Could not resolve host: github.com" },
    { "network", "dial tcp: connect: Connection refused" },
    { "network", "Connection timed out" },
    { "binary_missing", "sh: 1: gh: command not found" },
    { "binary_missing", "exec: no-mistakes: executable file not found in $PATH" },
    { "binary_missing", "spawn git: No such file or directory: git" },
    { "timeout", "turn timed out after 900s" },
    { "timeout", "context deadline exceeded" },
    { "killed", "process killed by signal 9" },
    { "killed", "exit 137" },
    { "session_dead", "session closed while the turn was running" },
    { "session_dead", "subagent open failed" },
    { "session_dead", "stopped by parent agent" },
    { "quota", "HTTP 429 Too Many Requests" },
    { "quota", "rate limit exceeded, retry later" },
    { "quota", "api_key_expired" },
    { "conflict", "CONFLICT (content): Merge conflict in maki/init.lua" },
    { "conflict", "error: could not apply 0badf00d... fix" },
    { "checks_failed", "checks failed: bash tests/run-lua.sh exited 1" },
    { "auth", "HTTP 401 Unauthorized" },
    { "auth", "remote: Permission denied (publickey)" },
    { "auth", "authentication failed for the API key" },
    { "nothing_to_commit", "nothing to commit, working tree clean" },
    { "convergence_missing_change",
      "convergence failed: declared file src/a.lua was not changed; if the task requires it to stay unchanged, move it to unchanged_files; otherwise change it" },
    { "convergence_unexpected_change",
      "convergence failed: file src/c.lua was changed but is not declared" },
    { "convergence_unexpected_change",
      "convergence failed: file src/b.lua is declared as a file that must not be modified" },
    { "unknown", "the model said something strange" },
  }
  for _, case in ipairs(cases) do
    eq(cause_of(case[2]), case[1], "classify " .. case[1] .. " from its message")
  end

  -- The convergence causes are in the closed set and never `unknown` --------

  local in_set = {}
  for _, cause in ipairs(recover.CAUSES) do
    in_set[cause] = true
  end
  eq(in_set.convergence_missing_change, true,
    "CAUSES contains convergence_missing_change")
  eq(in_set.convergence_unexpected_change, true,
    "CAUSES contains convergence_unexpected_change")

  for _, cause in ipairs({ "convergence_missing_change", "convergence_unexpected_change" }) do
    local message = cause == "convergence_missing_change"
      and "convergence failed: declared file src/a.lua was not changed"
      or "convergence failed: file src/b.lua is declared as a file that must not be modified"
    local diagnosed = recover.classify(message)
    eq(diagnosed.cause, cause, cause .. " is classified from its convergence message")
    eq(diagnosed.transient, true, cause .. " is transient (bounded auto-retry)")
    eq(diagnosed.retryable, true, cause .. " is retryable")
    eq(diagnosed.remediable, true, cause .. " is remediable")
    eq(type(diagnosed.remedy), "string", cause .. " carries a remedy")
    eq(#(diagnosed.remedy or "") > 0, true, cause .. "'s remedy is non-empty")

    local record = recover.record(message, nil, { phase = "converge", now = 0 })
    eq(record.cause, cause, cause .. " survives record")
    eq(record.transient, true, cause .. " stays transient in the record")
    eq(recover.decide(record, { now = 0 }).action, "auto_retry",
      cause .. " is auto-retried under the bound")
    -- Once the bound is exhausted, the human reason names the remedy.
    local last = { cause = cause, transient = true, attempts = 3,
      remedy = diagnosed.remedy, phase = "converge" }
    local decision = recover.decide(last, { now = 0 })
    eq(decision.action, "human", cause .. " escalates after the budget")
    eq(decision.reason:find(diagnosed.remedy, 1, true) ~= nil, true,
      cause .. " escalation reason names the remedy")
  end

  -- The real incident: French git output from `git commit` on a clean tree.
  local french = cause_of("exit 1: Sur la branche metronome/x\nrien à valider, l'arbre de travail est propre")
  eq(french, "nothing_to_commit", "French git commit output is benign")
  eq(cause_of("rien à valider"), "nothing_to_commit", "French 'rien à valider' is benign")
  -- A bare branch header is NOT a benign signal: a real failure often appends a
  -- `git status` dump that starts with it, and it must stay recoverable.
  eq(cause_of("Sur la branche master"), "unknown", "a bare 'Sur la branche' header is not benign")
  eq(cause_of("On branch main"), "unknown", "a bare 'On branch' header is not benign")
  eq(cause_of("Sur la branche x\nrien à valider, l'arbre de travail est propre"), "nothing_to_commit",
    "the French header plus the specific phrase is benign")

  -- Bare numeric tokens must not steal a transient failure (review feedback).
  local slow = recover.classify("turn timed out after 401s")
  eq(slow.cause, "timeout", "'timed out after 401s' is a timeout, not auth")
  eq(recover.decide(recover.record("turn timed out after 401s", nil, { now = 0 })).action, "auto_retry",
    "a timeout carrying 401 stays retryable")
  eq(cause_of("turn timed out after 429s"), "timeout", "'timed out after 429s' is a timeout, not quota")
  eq(cause_of("exit 137 after 403ms"), "killed", "'exit 137 ... 403ms' is killed, not auth")
  eq(cause_of("the tool said boom"), "unknown", "'boom' is not an OOM kill")
  eq(cause_of("no more room in the buffer"), "unknown", "'room' is not an OOM kill")
  eq(cause_of("the kernel: oom-kill:constraint=CONSTRAINT_NONE"), "killed", "'oom-kill' is killed")
  eq(cause_of("fatal: out of memory"), "killed", "'out of memory' is killed")

  -- The real incident (T-20261205-0002/0007/0009, 2026-12-05): the provider
  -- answered every role turn with `API error (429): {... "type":
  -- "GoUsageLimitError", "message":"OpenCode Go usage limit reached (5-hour,
  -- resets in 3h 15m)" ...}`. No quota pattern matched the "API error (429)"
  -- spelling, so an exhausted quota was diagnosed `unknown` — remedy "inspect
  -- the transcript", retryable false — and the automatic retries spent the whole
  -- attempt budget in 90 s against a five-hour window before escalating.
  local usage_limit = 'API error (429): {"type":"error","error":{"type":"GoUsageLimitError",'
    .. '"message":"OpenCode Go usage limit reached (5-hour, resets in 3h 15m). To keep going '
    .. 'now, turn on Extra Usage or upgrade to Go Plus."}}'
  local limit = recover.classify(usage_limit)
  eq(limit.cause, "quota", "a provider usage limit is a quota, not an unknown")
  eq(limit.transient, true, "a provider usage limit is transient")
  eq(limit.retryable, true, "a provider usage limit is retryable")
  eq(cause_of("usage limit reached for this workspace"), "quota", "'usage limit reached' is a quota")
  eq(cause_of('{"type":"error","error":{"type":"GoUsageLimitError"}}'), "quota",
    "a GoUsageLimitError body is a quota")

  -- The window the provider announces is the wait. A retry that fires 30 s into
  -- a five-hour window only burns the budget.
  eq(recover.reset_window_secs(usage_limit), 3 * 3600 + 15 * 60,
    "the announced reset window is parsed in seconds")
  eq(recover.reset_window_secs("HTTP 429 Too Many Requests"), nil,
    "a 429 without an announced window has no window")
  eq(recover.reset_window_secs("rate limited, try again in 90s"), 90,
    "'try again in 90s' is a window")
  eq(recover.reset_window_secs("retry after 120"), 120, "'retry after 120' is a window")
  local waited = recover.record(usage_limit, nil, { phase = "implement", now = 0 })
  eq(waited.cause, "quota", "the usage limit survives record")
  eq(waited.next_retry_at, 3 * 3600 + 15 * 60,
    "the record waits for the announced window instead of the 30 s backoff")
  local bare = recover.record("HTTP 429 Too Many Requests", nil, { phase = "implement", now = 0 })
  eq(bare.next_retry_at, recover.backoff_secs(1, nil), "a bare 429 keeps the exponential backoff")

  -- A benign phrase does not hide a genuine failure appended after it.
  eq(cause_of("On branch main\nCONFLICT (content): Merge conflict in maki/init.lua"), "conflict",
    "a conflict dump with a branch header stays a conflict")

  -- Structural fields -------------------------------------------------------

  local id = recover.classify("fatal: Please tell me who you are")
  eq(id.transient, true, "git_identity is transient")
  eq(id.retryable, true, "git_identity is retryable")
  eq(type(id.remedy), "string", "git_identity carries a remedy")
  eq(id.remedy:find("user.email", 1, true) ~= nil, true, "the remedy names user.email")

  local benign = recover.classify("nothing to commit, working tree clean")
  eq(benign.transient, false, "nothing_to_commit is not transient")
  eq(benign.retryable, false, "nothing_to_commit is not retryable")
  eq(benign.remediable, false, "nothing_to_commit is not remediable")

  local auth = recover.classify("HTTP 401 Unauthorized")
  eq(auth.transient, false, "auth is not transient")
  eq(auth.retryable, false, "auth is not retryable")

  -- A table error is understood too, including its exit code.
  eq(cause_of({ exit_code = 137, stderr = "boom" }), "killed", "an exit_code field is classified")
  eq(cause_of({ message = "Could not resolve host: github.com" }), "network",
    "a message field is classified")
  eq(cause_of({ stderr = "sh: gh: command not found" }), "binary_missing",
    "a stderr field is classified")

  -- Structured conflicts carry their details in fields, not in text ----------
  --
  -- The real incident: a merge failure carried `conflict = true` plus the file
  -- list, the base and the rebase command, but no human-readable message, so
  -- classify fell back to "conflict: no error details". Every shape of a
  -- repairable conflict must be recognised, and the message must name the
  -- actionable facts.

  local structured = {
    conflict = true,
    conflict_files = { "maki/lua/metronome/runtime.lua", "maki/lua/metronome/merge.lua" },
    base = "origin/master",
    base_sha = "b9150c4",
    rebase_command = "git rebase origin/master",
  }
  local sc = recover.classify(structured)
  eq(sc.cause, "conflict", "a structured conflict is classified as conflict")
  eq(sc.message:find("runtime.lua", 1, true) ~= nil, true, "the message names the first file")
  eq(sc.message:find("merge.lua", 1, true) ~= nil, true, "the message names the second file")
  eq(sc.message:find("b9150c4", 1, true) ~= nil, true, "the message names the base sha")
  eq(sc.message:find("origin/master", 1, true) ~= nil, true, "the message names the base")
  eq(sc.message:find("git rebase origin/master", 1, true) ~= nil, true, "the message names the command")
  eq(sc.message:find("no error details", 1, true), nil, "a detailed conflict never says 'no error details'")
  eq(sc.transient, false, "a structured conflict is not transient")
  eq(sc.retryable, false, "a structured conflict is not retryable")
  eq(sc.remediable, true, "a structured conflict is remediable")
  eq(recover.decide(recover.record(structured, nil, { now = 0 })).action, "auto_retry",
    "a structured conflict is retried automatically, its repair is the conflict fix")

  -- `conflict` as the bare file table (no conflict_files field).
  local as_table = recover.classify({
    conflict = { "a.txt", "b.txt" },
    base = "origin/main",
    command = "git rebase origin/main",
  })
  eq(as_table.cause, "conflict", "conflict as a file table is classified as conflict")
  eq(as_table.message:find("a.txt", 1, true) ~= nil, true, "the table conflict names a.txt")
  eq(as_table.message:find("b.txt", 1, true) ~= nil, true, "the table conflict names b.txt")
  eq(as_table.message:find("git rebase origin/main", 1, true) ~= nil, true,
    "the table conflict names the command")

  -- `conflict_files` alone, with a joined string.
  local files_only = recover.classify({
    conflict_files = "one.lua, two.lua",
    base_sha = "deadbee",
  })
  eq(files_only.cause, "conflict", "conflict_files alone is classified as conflict")
  eq(files_only.message:find("one.lua", 1, true) ~= nil, true, "the string list names one.lua")
  eq(files_only.message:find("two.lua", 1, true) ~= nil, true, "the string list names two.lua")
  eq(files_only.message:find("deadbee", 1, true) ~= nil, true, "a lone base_sha is named")

  -- `conflict_file_list` alone.
  eq(cause_of({ conflict_file_list = { "x.lua" } }), "conflict",
    "conflict_file_list alone is classified as conflict")

  -- A bare `conflict = true` without files still names the cause, never the
  -- dead-end message.
  local bare = recover.classify({ conflict = true })
  eq(bare.cause, "conflict", "a bare conflict=true is classified as conflict")
  eq(bare.message:find("no error details", 1, true), nil, "a bare conflict never says 'no error details'")

  -- Details nested under `error` (or any sub-table) are found too.
  local nested = recover.classify({ error = structured })
  eq(nested.cause, "conflict", "a conflict nested under error is classified as conflict")
  eq(nested.message:find("runtime.lua", 1, true) ~= nil, true, "a nested conflict names its files")

  -- No conflict carrying details anywhere yields the dead-end message.
  for _, err in ipairs({ structured, as_table, files_only, bare, nested }) do
    local c = recover.classify(err)
    eq(c.cause, "conflict", "every structured conflict keeps the conflict cause")
    eq(c.message:find("no error details", 1, true), nil,
      "no structured conflict renders 'no error details'")
  end

  -- The pure-text conflict path is unchanged.
  local text = recover.classify("CONFLICT (content): Merge conflict in maki/init.lua")
  eq(text.cause, "conflict", "the text conflict cause is unchanged")
  eq(text.message, "CONFLICT (content): Merge conflict in maki/init.lua",
    "the text conflict message is unchanged")

  -- A deep or cyclic table never raises and still classifies.
  local cyclic = { conflict = true, message = "deep" }
  cyclic.self = cyclic
  cyclic.error = cyclic
  local cyc = recover.classify(cyclic)
  eq(cyc.cause, "conflict", "a cyclic conflict table is classified")
  eq(cyc.message:find("deep", 1, true) ~= nil, true, "a cyclic conflict keeps its text")

  -- Nil and hostile inputs never raise --------------------------------------

  local nilc, nilerr = recover.classify(nil)
  eq(nilerr, nil, "classify(nil) returns no error")
  eq(nilc.cause, "unknown", "classify(nil) is unknown")
  eq(nilc.transient, false, "classify(nil) is not transient")

  local threw = false
  pcall(function()
    recover.classify(42)
    recover.classify(true)
    recover.classify({})
    recover.record(nil, nil, nil)
    recover.decide(nil)
    recover.describe(nil)
    recover.describe({})
  end)
  eq(threw, false, "no input makes classify/record/decide/describe raise")

  eq(recover.decide(nil).action, "none", "decide(nil) is none")
  eq(recover.decide({ cause = "nothing_to_commit" }).action, "none",
    "decide on a benign diagnostic is none")

  -- record: attempt counting, timestamps and backoff ------------------------

  local f1 = recover.record("Could not resolve host: github.com", nil, { phase = "implement", now = 1000 })
  eq(f1.cause, "network", "record keeps the cause")
  eq(f1.attempts, 1, "the first record is attempt 1")
  eq(f1.phase, "implement", "record keeps the phase")
  eq(f1.at, 1000, "record stamps at now")
  eq(f1.next_retry_at, 1030, "attempt 1 waits the 30s base")

  local f2 = recover.record("Could not resolve host: github.com", f1, { now = 1000 })
  eq(f2.attempts, 2, "the second record is attempt 2")
  eq(f2.next_retry_at, 1060, "attempt 2 waits 60s")

  local f3 = recover.record("Could not resolve host: github.com", f2, { now = 1000 })
  eq(f3.next_retry_at, 1120, "attempt 3 waits 120s")

  -- Exponential backoff is capped at backoff_max_secs.
  eq(recover.backoff_secs(1), 30, "backoff attempt 1 is 30s")
  eq(recover.backoff_secs(2), 60, "backoff attempt 2 is 60s")
  eq(recover.backoff_secs(3), 120, "backoff attempt 3 is 120s")
  eq(recover.backoff_secs(4), 240, "backoff attempt 4 is 240s")
  eq(recover.backoff_secs(5), 480, "backoff attempt 5 is 480s")
  eq(recover.backoff_secs(6), 900, "backoff is capped at 900s")
  eq(recover.backoff_secs(50), 900, "backoff stays capped for a huge attempt count")

  -- Bounds are overridable per call.
  local custom = recover.record("timeout", nil,
    { now = 0, max_attempts = 5, backoff_base_secs = 10, factor = 3, backoff_max_secs = 100 })
  eq(custom.next_retry_at, 10, "a custom base is honoured")
  local custom2 = recover.record("timeout", custom,
    { now = 0, max_attempts = 5, backoff_base_secs = 10, factor = 3, backoff_max_secs = 100 })
  eq(custom2.next_retry_at, 30, "a custom factor is honoured")
  local custom3 = recover.record("timeout", custom2,
    { now = 0, max_attempts = 5, backoff_base_secs = 10, factor = 3, backoff_max_secs = 100 })
  eq(custom3.next_retry_at, 90, "a custom factor grows exponentially")
  local custom4 = recover.record("timeout", custom3,
    { now = 0, max_attempts = 5, backoff_base_secs = 10, factor = 3, backoff_max_secs = 100 })
  eq(custom4.next_retry_at, 100, "a custom cap is honoured")
  eq(recover.decide(custom4, { max_attempts = 5 }).action, "auto_retry",
    "the custom attempt bound is honoured")
  eq(recover.decide(custom4, { max_attempts = 5 }).max_attempts, 5,
    "decide reports the overridden max_attempts")

  -- decide: auto_retry under the bound, human beyond it ---------------------

  local d1 = recover.decide(f1, { now = 1000 })
  eq(d1.action, "auto_retry", "a transient failure under the bound is auto-retried")
  eq(d1.delay_secs, 30, "the decision carries the remaining delay")
  eq(d1.max_attempts, 3, "the decision carries the attempt bound")
  eq(d1.phase, "implement", "the decision carries the phase")

  local d3 = recover.decide(f3, { now = 1000 })
  eq(d3.action, "human", "attempt 3 of 3 escalates to a human")
  eq(d3.reason:find("budget", 1, true) ~= nil, true, "the escalation reason names the budget")
  local f4 = recover.record("Could not resolve host: github.com", f3, { now = 1000 })
  eq(f4.attempts, 4, "the fourth record is attempt 4")
  eq(recover.decide(f4, { now = 1000 }).action, "human", "attempt 4 stays escalated")
  local d2 = recover.decide(f2, { now = 1000 })
  eq(d2.action, "auto_retry", "attempt 2 of 3 is still under the bound")

  -- auth escalates immediately, whatever the attempt count; an unknown is
  -- retried once from the checkpoint before it escalates.
  local auth_fail = recover.record("HTTP 401 Unauthorized", nil, { now = 0 })
  eq(recover.decide(auth_fail, { now = 0 }).action, "human", "auth escalates at once")
  local unknown_fail = recover.record("something inexplicable", nil, { now = 0 })
  eq(recover.decide(unknown_fail, { now = 0 }).action, "auto_retry",
    "unknown is retried automatically under the bound")
  local benign_fail = recover.record("nothing to commit, working tree clean", nil, { now = 0 })
  eq(recover.decide(benign_fail, { now = 0 }).action, "none", "a benign diagnostic is none")

  -- describe ---------------------------------------------------------------

  local line = recover.describe(f1)
  eq(type(line), "string", "describe returns a string")
  eq(line:find("\n", 1, true), nil, "describe stays on one line")
  eq(line:find("network", 1, true), 1, "describe starts with the cause")
  eq(line:find("check the network", 1, true) ~= nil, true, "describe includes the remedy")
  eq(line:find("retry", 1, true) ~= nil, true, "describe includes the action")
  eq(line:find("1/3", 1, true) ~= nil, true, "describe includes the attempt count")
  eq(line:find("next at", 1, true) ~= nil, true, "describe includes the next retry time")

  -- A non-empty error keeps its own text: the context never replaces it.
  eq(recover.classify("HTTP 401 Unauthorized").message, "HTTP 401 Unauthorized",
    "a non-empty error keeps its text as the message")
  eq(recover.classify({ stderr = "sh: bh: command not found" }).message:find("bh", 1, true) ~= nil,
    true, "a table error keeps its text as the message")

  -- An empty error never loses the failure's context ------------------------

  -- A failure whose result carried no `error` field still has a phase, a
  -- reason and a status: the diagnostic must be built from them instead of
  -- falling back to an empty "no error details".
  local function assert_diagnostic(message, label)
    eq(type(message), "string", label .. ": message is a string")
    eq(#message > 0, true, label .. ": message is not empty")
    eq(message:find("no error details", 1, true), nil, label .. ": never 'no error details'")
    eq(message:find("\n", 1, true), nil, label .. ": message stays on one line")
  end

  local escalated = recover.classify("", {
    task_id = "T-20261122-0043",
    phase = "review",
    reason = "review escalated after 3 rounds",
    status = "failed",
  })
  eq(escalated.cause, "unknown", "an empty error is an unknown cause")
  eq(escalated.transient, false, "an empty error is not transient")
  assert_diagnostic(escalated.message, "escalation")
  eq(escalated.message:find("T-20261122-0043", 1, true) ~= nil, true,
    "the message names the task")
  eq(escalated.message:find("phase review", 1, true) ~= nil, true,
    "the message names the phase")
  eq(escalated.message:find("review escalated after 3 rounds", 1, true) ~= nil, true,
    "the message names the reason")
  eq(escalated.message:find("failed", 1, true) ~= nil, true,
    "the message names the status")

  -- Without a reason, the last journal note is the detail, flagged as such.
  local conflict = recover.classify(nil, {
    phase = "merge",
    status = "merging",
    note = "merge conflict (repairable): a.js, b.js",
  })
  eq(conflict.cause, "unknown", "a nil error with context is unknown")
  assert_diagnostic(conflict.message, "merge conflict")
  eq(conflict.message:find("phase merge", 1, true) ~= nil, true,
    "the message names the merge phase")
  eq(conflict.message:find("merge conflict (repairable): a.js, b.js", 1, true) ~= nil, true,
    "the message carries the latest note")
  eq(conflict.message:find("see note", 1, true) ~= nil, true,
    "the message marks the note as a note")
  eq(conflict.message:find("merging", 1, true) ~= nil, true,
    "the message names the status")

  -- Neither reason nor note: the message still names phase and status.
  local bare = recover.classify("", { task_id = "T-1", phase = "deploy", status = "failed" })
  assert_diagnostic(bare.message, "bare")
  eq(bare.message:find("phase deploy", 1, true) ~= nil, true,
    "the message names the deploy phase")
  eq(bare.message:find("failed", 1, true) ~= nil, true,
    "the message names the status")

  -- No context at all: still a non-empty message that names a phase.
  local blind = recover.classify("")
  assert_diagnostic(blind.message, "no context")
  eq(blind.message:find("phase", 1, true) ~= nil, true,
    "the message names a phase even without context")

  -- Global assertion: no empty diagnostic ever says "no error details".
  for _, input in ipairs({
    "",
    nil,
    42,
    true,
    {},
    { message = "" },
    { stderr = "" },
  }) do
    local got = recover.classify(input, { phase = "review", status = "failed" })
    assert_diagnostic(got.message, "empty input " .. type(input))
  end

  -- record keeps the same contextual message and phase as classify.
  local rec_opts = {
    task_id = "T-1",
    phase = "deploy",
    status = "failed",
    reason = "deploy script exited 2",
    now = 0,
  }
  local rec = recover.record("", nil, rec_opts)
  eq(rec.cause, "unknown", "the contextual record is unknown")
  eq(rec.phase, "deploy", "the contextual record keeps the phase")
  eq(rec.message, recover.classify("", rec_opts).message,
    "record and classify build the same message")
  assert_diagnostic(rec.message, "recorded")
  eq(rec.message:find("deploy script exited 2", 1, true) ~= nil, true,
    "the recorded message names the reason")

  -- A prior record's phase is enough context, and describe stays one line.
  local rec_prior = recover.record("", { phase = "review" }, { now = 0 })
  eq(rec_prior.phase, "review", "the prior phase is carried over")
  eq(rec_prior.message:find("phase review", 1, true) ~= nil, true,
    "the recorded message names the carried-over phase")
  local rec_line = recover.describe(rec)
  eq(type(rec_line), "string", "describe of a contextual record is a string")
  eq(rec_line:find("\n", 1, true), nil, "describe of a contextual record stays on one line")
  eq(rec_line:find("unknown:", 1, true), 1, "describe starts with the unknown cause")
  eq(rec_line:find("no error details", 1, true), nil, "describe never says 'no error details'")
  eq(rec_line:find("(no message)", 1, true), nil, "describe never says '(no message)'")

  -- Typed review disagreement: review_stuck is not a budget escalation ------

  -- A repeated gating finding is a reviewer/implementer disagreement, not a
  -- spent review budget: the diagnosis must name it and hand it to a human.
  eq(in_set.review_stuck, true, "CAUSES contains review_stuck")

  local stuck_message = "review stuck: blocking finding 'off-by-one in the retry bound' "
    .. "in maki/lua/metronome/recover.lua at sha 4f2a1c9"
  local stuck = recover.classify(stuck_message)
  eq(stuck.cause, "review_stuck", "a repeated-finding review message is classified review_stuck")
  eq(stuck.transient, false, "review_stuck is not transient: a retry repeats the same finding")
  eq(stuck.retryable, false, "review_stuck is not retryable")
  eq(stuck.remediable, true, "review_stuck needs a human remedy")
  eq(type(stuck.remedy), "string", "review_stuck carries a remedy")
  eq(#(stuck.remedy or "") > 0, true, "review_stuck's remedy is non-empty")
  eq((stuck.remedy or ""):find("finding", 1, true) ~= nil, true,
    "the review_stuck remedy names the finding to arbitrate")
  eq((stuck.remedy or ""):find("file", 1, true) ~= nil, true,
    "the review_stuck remedy names the file")
  eq((stuck.remedy or ""):find("SHA", 1, true) ~= nil, true,
    "the review_stuck remedy names the reviewed SHA")
  eq(stuck.message:find("off-by-one in the retry bound", 1, true) ~= nil, true,
    "the diagnosis keeps the finding")
  eq(stuck.message:find("maki/lua/metronome/recover.lua", 1, true) ~= nil, true,
    "the diagnosis keeps the file")
  eq(stuck.message:find("4f2a1c9", 1, true) ~= nil, true,
    "the diagnosis keeps the sha")
  eq(cause_of("review_stuck: finding X in a.lua at sha abc123"), "review_stuck",
    "the typed review_stuck token is recognised too")
  eq(recover.decide(recover.record(stuck_message, nil, { now = 0 }), { now = 0 }).action,
    "human", "review_stuck escalates to a human instead of auto-retrying")

  -- Operator amendment (2026-11-28): review_stuck stays a typed, non-transient
  -- cause (never a silent auto-retry) but IS a relaunchable review escalation:
  -- a human relaunch gets a fresh round 0 with the findings kept as feedback.
  -- Without it the relaunch would restart at the round already consumed and
  -- re-escalate before any review could happen (T-20261122-0057 / #85).
  local stuck_task = {
    status = "failed",
    failure = { cause = "review_stuck", phase = "review", message = stuck_message },
    review = { round = 2, max_rounds = 3, findings = {
      { severity = "blocking", message = "off-by-one in the retry bound",
        path = "maki/lua/metronome/recover.lua", sha = "4f2a1c9" },
    } },
  }
  eq(recover.is_review_escalation(stuck_task), true,
    "review_stuck is a relaunchable review escalation")
  local stuck_reset = recover.review_budget_reset(stuck_task)
  eq(type(stuck_reset), "table", "review_stuck gets a fresh review budget on relaunch")
  eq(stuck_reset and stuck_reset.review and stuck_reset.review.round, 0,
    "review_stuck goes back to round 0")
  eq(stuck_reset and stuck_reset.review and stuck_reset.review.max_rounds, 3,
    "review_stuck keeps the review.max_rounds safety bound")
  eq(stuck_reset and stuck_reset.review and #stuck_reset.review.findings, 1,
    "review_stuck keeps the last findings as feedback")
  eq(stuck_reset and stuck_reset.review and stuck_reset.review.findings[1]
    and stuck_reset.review.findings[1].path, "maki/lua/metronome/recover.lua",
    "review_stuck keeps the disputed finding's file")
  eq(type(stuck_reset and stuck_reset.note), "string",
    "the review_stuck reset carries an auditable note")
  -- The fresh budget does not make the cause auto-retryable: it still escalates
  -- to a human.
  eq(stuck.transient, false, "the fresh budget never makes review_stuck transient")

  -- A spent budget (review_escalated) keeps its fresh round 0 and its
  -- findings as implementer feedback.
  local escalated_task = {
    status = "failed",
    failure = { cause = "review_escalated", phase = "review",
      message = "review escalated after 3 rounds" },
    review = { round = 3, max_rounds = 3, findings = {
      { severity = "major", message = "the retry bound is wrong",
        path = "maki/lua/metronome/recover.lua", sha = "4f2a1c9" },
    } },
  }
  eq(recover.is_review_escalation(escalated_task), true,
    "review_escalated is a review budget escalation")
  local reset = recover.review_budget_reset(escalated_task)
  eq(type(reset), "table", "review_escalated gets a fresh review budget")
  eq(reset and reset.review and reset.review.round, 0,
    "review_escalated goes back to round 0")
  eq(reset and reset.review and reset.review.max_rounds, 3,
    "review_escalated keeps the budget size")
  eq(reset and reset.review and #reset.review.findings, 1,
    "review_escalated keeps the last findings as feedback")
  eq(reset and reset.review and reset.review.findings[1]
    and reset.review.findings[1].message, "the retry bound is wrong",
    "review_escalated keeps the last round's finding")

  -- The legacy shape (a stored round at the budget plus the review phase or
  -- the escalation wording) is still recognised when no typed cause is there.
  local legacy_task = {
    status = "failed",
    failure = { phase = "review", message = "review escalated after 3 rounds" },
    review = { round = 3, max_rounds = 3 },
  }
  eq(recover.is_review_escalation(legacy_task), true,
    "the legacy review escalation shape stays recognised")
  eq(recover.review_budget_reset(legacy_task) ~= nil, true,
    "a legacy review escalation still gets its budget reset")
end
