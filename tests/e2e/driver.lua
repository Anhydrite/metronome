-- End-to-end driver for scripts/e2e.sh.
--
-- The plugin no longer owns the loop. It is a view and a set of human controls
-- over the engine CLI: `metronome tick` decides what starts, waits, retries or
-- is dead; `board --json` says where every task stands; `send` wakes a parked
-- session; the turn log is what a reader tails. This driver composes those real
-- modules against a throwaway repository and a scripted `metronome` binary, so
-- every tool is proven by the command it runs, not by a second implementation.

local REPO = maki.uv.os_getenv("E2E_REPO")
local STATE_ROOT = maki.uv.os_getenv("E2E_STATE")
local ENGINE_LOG = maki.uv.os_getenv("E2E_ENGINE_LOG")
local CONFIG_PATH = maki.uv.os_getenv("E2E_CONFIG")
local RESULT = maki.uv.os_getenv("E2E_RESULT")

local engine = load_module("engine")
local runtime_mod = load_module("runtime")
local config = load_module("config")
local state = load_module("state")
local qualify = load_module("qualify")
local questions = load_module("questions")
local mode = load_module("mode")
local git = load_module("git")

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

local QUALIFIER_TASKS = {
  {
    title = "Add greeting endpoint",
    files = { "app.txt" },
    checks = { "test -f app.txt" },
    acceptance = { "app.txt contains hello" },
  },
  {
    title = "Document the endpoint",
    files = { "docs.md" },
    checks = { "test -f docs.md" },
    acceptance = { "docs.md written" },
    questions = { { id = "q1", text = "Which language should the docs use?" } },
  },
}

local runner_calls = 0
local function scripted_runner(request)
  runner_calls = runner_calls + 1
  if request.role == "qualifier" then
    return { ok = true, text = maki.json.encode({ tasks = QUALIFIER_TASKS }) }
  end
  return { ok = true, text = "{}" }
end

local runtime = runtime_mod.new({
  engine = engine,
  config = config,
  state = state,
  git = git,
  qualify = qualify,
  questions = questions,
  mode = mode,
  roles = {
    session_opts = function()
      return { system = "e2e-system", model_spec = "e2e/model", thinking = "low", tools = {} }
    end,
  },
  runner_fn = scripted_runner,
})

local ROOT = { repo = REPO, root = STATE_ROOT }

-- Submit: qualification writes the plan, tick starts what it can -------------

local submitted, submit_err = runtime.submit({
  intention = "Add a greeting endpoint and document it.",
  repo = REPO,
  root = STATE_ROOT,
})
check(type(submitted) == "table" and submitted.ok == true, "submit: accepted", submit_err)
check(runner_calls >= 1, "submit: ran the qualifier")
check(type(submitted.plan) == "table" and #submitted.plan.tasks == 2, "submit: wrote a two-task plan")
check(maki.fs.read(REPO .. "/.metronome/plan.json") ~= nil, "submit: the plan is on disk")
check(type(submitted.questions) == "table" and #submitted.questions == 1, "submit: surfaces the question")

-- Status: board --json, read, never derived --------------------------------

local all, all_err = runtime.status({ repo = REPO, root = STATE_ROOT })
check(type(all) == "table" and all.ok == true, "status: board read", all_err)
check(type(all.llm_output) == "string" and all.llm_output:find("T-", 1, true) ~= nil,
  "status: shows task rows")
local first_id = submitted.plan.tasks[1].id
local one, one_err = runtime.status({ repo = REPO, root = STATE_ROOT, id = first_id })
check(type(one) == "table" and one.ok == true, "status: one task read", one_err)
check(type(one.llm_output) == "string" and one.llm_output:find(first_id, 1, true) ~= nil,
  "status: names the task")

-- Logs: the tail of the newest turn log ------------------------------------

local logs, logs_err = runtime.logs({ repo = REPO, root = STATE_ROOT, id = first_id })
check(type(logs) == "table" and logs.ok == true, "logs: turn log read", logs_err)
check(type(logs.llm_output) == "string" and logs.llm_output:find("e2e turn", 1, true) ~= nil,
  "logs: returns the turn tail")

-- Proceed: one tick pass ---------------------------------------------------

local proceeded, proceed_err = runtime.proceed({ repo = REPO, root = STATE_ROOT, dry_run = true })
check(type(proceeded) == "table" and proceeded.ok == true, "proceed: tick ran", proceed_err)
check(type(proceeded.llm_output) == "string", "proceed: reports the engine's lines")

-- Retry: wake the session, then tick --------------------------------------

local retried, retry_err = runtime.retry({ repo = REPO, root = STATE_ROOT, id = first_id })
check(type(retried) == "table" and retried.ok == true, "retry: tick ran", retry_err)
check(type(retried.llm_output) == "string" and retried.llm_output:find("woke", 1, true) ~= nil,
  "retry: wakes the parked session")

-- Answer: binding, written into the plan ----------------------------------

local answered, answer_err = runtime.answer({
  repo = REPO,
  root = STATE_ROOT,
  answers = { q1 = "write them in Markdown" },
})
check(type(answered) == "table" and answered.ok == true, "answer: accepted", answer_err)
local plan_text = maki.fs.read(REPO .. "/.metronome/plan.json") or ""
check(plan_text:find("write them in Markdown", 1, true) ~= nil,
  "answer: written into the plan's acceptance")

-- Wait: polls the board until every task is terminal ----------------------

local waited, wait_err = runtime.wait({ repo = REPO, root = STATE_ROOT, timeout_secs = 1,
  interval_secs = 0 })
check(type(waited) == "table" and waited.ok == true, "wait: board polled", wait_err)
check(waited.settled == true, "wait: every task is terminal")

-- The loop is the engine's: the calls above are CLI calls ------------------

local log_text = maki.fs.read(ENGINE_LOG or "") or ""
for _, shape in ipairs({ "plan check", "tick", "send", "board --json" }) do
  check(log_text:find(shape, 1, true) ~= nil, "engine: called `" .. shape .. "`")
end
check(maki.fs.read(STATE_ROOT .. "/state.jsonl") == nil,
  "engine: no plugin journal was written")

finish()
