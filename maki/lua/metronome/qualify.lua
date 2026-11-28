-- The qualifier: turn an intention into task sheets.
--
-- This module reads the repository, builds the prompt that asks a model for
-- tasks and questions, and turns the answer into state the pipeline can carry.
-- It owns no session and no state module of its own: the runner function and
-- the state module are injected, because `require` cannot yield in this host
-- and because a test must be able to run the whole thing without a token.
--
-- Everything returns (value, err) and never raises: a bad answer from a model
-- is a normal outcome, not a crash.

local M = {}

local fs = maki.fs
local json = maki.json

M.MAX_QUESTIONS_DEFAULT = 15

-- Directories that are never part of the work: dependency caches, build
-- output, and the git database. Walking them wastes the budget and buries the
-- files that matter.
local SKIP_DIRS = {
  [".git"] = true,
  ["node_modules"] = true,
  ["vendor"] = true,
  ["dist"] = true,
  ["build"] = true,
  [".next"] = true,
  ["target"] = true,
  [".venv"] = true,
  ["__pycache__"] = true,
}

-- Files worth showing first: they describe the project and its commands.
local PREFERRED = {
  "README.md",
  "README",
  "package.json",
  "pyproject.toml",
  "Cargo.toml",
  "go.mod",
  "AGENTS.md",
  "CLAUDE.md",
  "Makefile",
}

local ID_PATTERN = "^T%-%d%d%d%d%d%d%d%d%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]$"

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function entry_name(entry)
  return entry.name or entry[1]
end

local function entry_kind(entry)
  return entry.kind or entry[2]
end

local function basename(path)
  return path:match("([^/]+)$") or path
end

-- Repository context ---------------------------------------------------------

-- Walk the repository and return the file list plus a few excerpts.
--
-- The walk is deterministic (names sorted at every level) and capped, so a
-- huge repository cannot blow up the prompt. Reading is best-effort: a file
-- that disappears mid-walk is simply not excerpted.
--
-- `opts.ref` reads the tree from git instead of the working directory. That is
-- the mode the pipeline uses: the qualifier must describe `origin/<base>`,
-- because that is what the task worktree is cut from. A local checkout that
-- diverged would otherwise make the qualifier name files the implementer never
-- sees. `opts.git` is the git module (injected, like the state module, because
-- `require` cannot yield here).
function M.repo_context(repo, opts)
  opts = opts or {}
  if type(repo) ~= "string" or repo == "" then
    return nil, "no repository path"
  end

  local max_files = opts.max_files or 400
  local max_excerpts = opts.max_excerpts or 12
  local max_bytes = opts.max_bytes or 4096
  local max_depth = opts.max_depth or 6
  local ref = opts.ref
  local git = opts.git

  if ref ~= nil then
    if type(ref) ~= "string" or ref == "" then
      return nil, "repo_context ref must be a non-empty string"
    end
    if type(git) ~= "table" or type(git.ls_tree) ~= "function" then
      return nil, "repo_context needs the git module to read ref " .. ref
    end
  elseif not fs.dir(repo) then
    return nil, "cannot read repository: " .. repo
  end

  local files = {}
  local truncated = false

  local function walk(abs, rel, depth)
    local entries = fs.dir(abs)
    if not entries then
      return
    end
    local sorted = {}
    for _, entry in ipairs(entries) do
      local name, kind = entry_name(entry), entry_kind(entry)
      if type(name) == "string" and (kind == "file" or kind == "directory") then
        sorted[#sorted + 1] = { name = name, kind = kind }
      end
    end
    table.sort(sorted, function(a, b)
      return a.name < b.name
    end)

    for _, entry in ipairs(sorted) do
      if truncated then
        return
      end
      local child_rel = rel == "" and entry.name or (rel .. "/" .. entry.name)
      if entry.kind == "directory" then
        if not SKIP_DIRS[entry.name] and depth < max_depth then
          walk(fs.joinpath(abs, entry.name), child_rel, depth + 1)
        end
      elseif #files < max_files then
        files[#files + 1] = child_rel
      else
        -- One more file than the cap: the list is incomplete, and saying so
        -- is more useful than silently pretending it is whole.
        truncated = true
        return
      end
    end
  end

  local function read_at(path)
    if ref then
      local text = git.show_file(repo, ref, path)
      return text
    end
    return fs.read(fs.joinpath(repo, path))
  end

  if ref then
    -- `ls-tree` lists committed files only, so there is nothing to skip: the
    -- git database is not in the tree and dependency caches are whatever the
    -- repository committed. Sorting keeps the prompt stable across runs.
    local listed, lerr = git.ls_tree(repo, ref)
    if not listed then
      return nil, lerr
    end
    table.sort(listed)
    for _, path in ipairs(listed) do
      if #files < max_files then
        files[#files + 1] = path
      else
        truncated = true
        break
      end
    end
  else
    walk(repo, "", 0)
  end

  -- Excerpts: key files first, then whatever else fits.
  local excerpts = {}
  local seen = {}
  local function add(path)
    if #excerpts >= max_excerpts or seen[path] then
      return
    end
    local text = read_at(path)
    if type(text) ~= "string" then
      return
    end
    if #text > max_bytes then
      text = text:sub(1, max_bytes)
    end
    seen[path] = true
    excerpts[#excerpts + 1] = { path = path, text = text }
  end

  local by_basename = {}
  for _, path in ipairs(files) do
    local base = basename(path)
    if not by_basename[base] then
      by_basename[base] = path
    end
  end
  for _, name in ipairs(PREFERRED) do
    if by_basename[name] then
      add(by_basename[name])
    end
  end
  for _, path in ipairs(files) do
    add(path)
  end

  return {
    root = repo,
    ref = ref,
    files = files,
    excerpts = excerpts,
    truncated = truncated,
  }
end

-- Deterministic file inference ------------------------------------------------
--
-- The fast lane skips the qualifier, so it has no sheet to declare files. It
-- can still read the intention: a path or a file name the user wrote is a
-- declaration, not a guess. Only an exact repository path or a basename that
-- resolves to exactly one file counts, so "styles.css" is declared and "page"
-- is not. The result is sorted and capped, so two runs on the same intention
-- give the same contract.
function M.infer_files(intention, files, opts)
  opts = type(opts) == "table" and opts or {}
  local cap = tonumber(opts.max_files) or 8
  if type(intention) ~= "string" or intention == "" or type(files) ~= "table" then
    return {}
  end

  local paths = {}
  local by_basename = {}
  for _, path in ipairs(files) do
    if type(path) == "string" and path ~= "" then
      paths[path] = true
      local base = path:match("([^/]+)$") or path
      by_basename[base] = by_basename[base] or {}
      by_basename[base][#by_basename[base] + 1] = path
    end
  end

  local found = {}
  local seen = {}
  local function add(path)
    if not seen[path] and #found < cap then
      seen[path] = true
      found[#found + 1] = path
    end
  end

  for token in intention:gmatch("[%w%._/%-]+") do
    local clean = token:gsub("^[%./]+", ""):gsub("[%.,;:!?%)]+$", "")
    if clean ~= "" then
      if paths[clean] then
        add(clean)
      else
        local matches = by_basename[clean]
        if matches and #matches == 1 then
          add(matches[1])
        end
      end
    end
  end

  table.sort(found)
  return found
end

-- Prompt ---------------------------------------------------------------------

-- The widening rule, emitted verbatim in two places: the output contract (every
-- prompt) and the re-qualification section (after the answers). A binding
-- answer that names a repository path widens the perimeter; a qualifier that
-- forgot it would leave a modified file undeclared and block the diff.
M.WIDENING_RULE = "Every repository file path named by a binding answer to a question must be declared in files: an answer prevails over the guessed perimeter, and a path an answer adds is never removed."

function M.build_prompt(intent, context, opts)
  opts = opts or {}
  local max_questions = opts.max_questions or M.MAX_QUESTIONS_DEFAULT
  local out = {}

  local function line(s)
    out[#out + 1] = s
  end

  line("# Qualification")
  line("")
  line("## Intention (verbatim)")
  line("")
  line(intent or "")

  if context then
    line("")
    line("## Repository")
    line("")
    line("Root: " .. tostring(context.root))
    if context.ref then
      line("Ref: " .. tostring(context.ref) .. " (the tree every task worktree is cut from)")
    end
    line("")
    line("Files:")
    for _, path in ipairs(context.files or {}) do
      line("- " .. path)
    end
    if context.truncated then
      line("(the file list is truncated)")
    end
    for _, excerpt in ipairs(context.excerpts or {}) do
      line("")
      line("### " .. excerpt.path)
      line("```")
      line(excerpt.text)
      line("```")
    end
  end

  -- Re-qualification. A task goes back to `qualifying` after its questions are
  -- answered (questions.lua M.answer), and the sheet may still lag behind the
  -- journal, so the prompt renders the answers itself instead of trusting the
  -- sheet to carry them.
  local answers = opts.answers
  if type(answers) == "table" and #answers > 0 then
    line("")
    line("## Réponses déjà données (contraignantes)")
    line("")
    line("A human answered these questions after the first qualification, and the")
    line("task is back in qualification. The answers are binding and are rendered")
    line("verbatim: when an answer contradicts the guessed perimeter, the answer wins.")
    line("")
    for _, entry in ipairs(answers) do
      if type(entry) == "table" then
        line("- " .. tostring(entry.id or "?") .. ": " .. tostring(entry.text or ""))
        line("  - Réponse: " .. tostring(entry.answer or ""))
      end
    end
    line("")
    line(M.WIDENING_RULE)
    line("The pipeline also widens files deterministically when an answer is "
      .. "recorded: stay consistent with that widening and never remove a path "
      .. "an answer added.")
  end

  line("")
  line("## Output contract")
  line("")
  line("Return exactly one JSON object with this shape:")
  line("")
  line('{"tasks":[{"title":"...","intent":"...","files":["..."],"may_change":["..."],"unchanged_files":["..."],"checks":["..."],"acceptance":["..."],"depends_on":["..."],"questions":[{"id":"q1","text":"..."}]}]}')
  line("")
  line("Every task needs at least one file and at least one check.")
  line("A file whose acceptance requires it to stay unchanged goes in "
    .. "unchanged_files, never in files: files is exactly what the branch "
    .. "must modify, and a declared file the branch leaves alone is a "
    .. "missing_file. A path the branch MAY touch as a predictable "
    .. "repercussion — the existing test suite of a declared module "
    .. "(tests/lua/<module>_test.lua), a direct consumer named in the checks "
    .. "or acceptance — goes in may_change, never in files: a may_change path "
    .. "is declared when it changes and its absence is not a missing_file. A "
    .. "path outside the three lists stays blocking when it changes. A file "
    .. "appears in at most one of files, may_change and unchanged_files.")
  line(M.WIDENING_RULE)
  line("Declare depends_on for every cross-file contract: if a task's checks or "
    .. "acceptance name a file, route or payload another task produces, it must "
    .. "depend on that task. An undeclared edge runs both tasks together and "
    .. "fails review.")
  line("Questions are only for decisions the repository cannot answer.")
  line(string.format("At most %d questions in total.", max_questions))

  return table.concat(out, "\n")
end

-- JSON extraction ------------------------------------------------------------

-- Find the first balanced {...} starting at `start`, ignoring braces inside
-- strings and honouring backslash escapes.
local function balanced_object(text, start)
  local depth = 0
  local in_string = false
  local escaped = false
  for i = start, #text do
    local c = text:sub(i, i)
    if in_string then
      if escaped then
        escaped = false
      elseif c == "\\" then
        escaped = true
      elseif c == '"' then
        in_string = false
      end
    elseif c == '"' then
      in_string = true
    elseif c == "{" then
      depth = depth + 1
    elseif c == "}" then
      depth = depth - 1
      if depth == 0 then
        return text:sub(start, i)
      end
    end
  end
  return nil
end

function M.extract_json(text)
  if type(text) ~= "string" then
    return nil, "no text"
  end

  local slice = text:match("```[^\n]*\n(.-)```")
  if not slice then
    slice = text:match("```(.-)```")
  end
  if not slice then
    local start = text:find("{", 1, true)
    if not start then
      return nil, "invalid JSON: no JSON object found"
    end
    slice = balanced_object(text, start)
    if not slice then
      return nil, "invalid JSON: unbalanced object"
    end
  end

  local decoded, derr = json.decode(slice)
  if decoded == nil then
    return nil, "invalid JSON: " .. tostring(derr)
  end
  return decoded
end

-- Schema validation ----------------------------------------------------------

-- The repository root, derived from this module's own source path. The module
-- is loaded with loadstring("@<path>"), so debug.getinfo gives the real file
-- and the root is what precedes /maki/lua/metronome/qualify.lua. Falling back
-- to the cwd keeps a host that hides debug working.
local function repo_root()
  local ok, info = pcall(debug.getinfo, 1, "S")
  if ok and type(info) == "table" and type(info.source) == "string" then
    local source = info.source
    if source:sub(1, 1) == "@" then
      source = source:sub(2)
    end
    local root = source:gsub("/maki/lua/metronome/qualify%.lua$", "")
    if root ~= source and root ~= "" then
      return root
    end
  end
  return nil
end

local function first_line(text)
  for line in (text or ""):gmatch("[^\n]+") do
    local trimmed = line:gsub("%s+$", "")
    if trimmed ~= "" then
      return trimmed
    end
  end
  return ""
end

-- The object task.schema.json governs: the qualifier's own fields, with an id
-- the schema accepts. `acceptance` is optional on the record and validated
-- structurally by M.normalize, so it does not need to enter this shape check.
-- A task that has not been applied yet has no id, so a placeholder that
-- matches the pattern stands in: the validator must judge the shape, not the
-- identity.
function M.task_projection(task, opts)
  opts = opts or {}
  task = type(task) == "table" and task or {}

  local id = opts.placeholder_id or "T-19700101-0000"
  if type(task.id) == "string" and task.id:match(ID_PATTERN) then
    id = task.id
  end

  local projection = {
    id = id,
    title = task.title or "",
    intent = task.intent or "",
    status = task.status or "draft",
    files = task.files or {},
    checks = task.checks or {},
  }
  -- maki.json.encode writes an empty Lua table as `{}`, which the schema
  -- rejects where an array is required. Omit empty arrays instead: absence is
  -- legal, an object where an array belongs is not.
  if type(task.unchanged_files) == "table" and #task.unchanged_files > 0 then
    projection.unchanged_files = task.unchanged_files
  end
  if type(task.may_change) == "table" and #task.may_change > 0 then
    projection.may_change = task.may_change
  end
  if type(task.depends_on) == "table" and #task.depends_on > 0 then
    projection.depends_on = task.depends_on
  end
  if type(task.questions) == "table" and #task.questions > 0 then
    projection.questions = task.questions
  end
  return projection
end

local validate_counter = 0

-- Validate a projection against the real schema.
--
-- `opts.validator` is a test seam: when it is a function it decides, and no
-- process is spawned. Otherwise tools/validate-task.py is the authority, run
-- through the same jobstart path git.lua uses so it works from a task, a tool
-- handler, and a test alike.
function M.validate_projection(projection, opts)
  opts = opts or {}

  if type(opts.validator) == "function" then
    return opts.validator(projection)
  end

  local root = repo_root()
  local tools_dir = opts.tools_dir
  if not tools_dir then
    tools_dir = root and fs.joinpath(root, "tools") or fs.joinpath(maki.uv.cwd(), "tools")
  end

  local tmp_dir = opts.tmp_dir or fs.joinpath(maki.env.state_dir(), "metronome-validate")
  local made, mkerr = fs.mkdir(tmp_dir, { parents = true })
  if not made then
    return nil, "cannot create validator directory: " .. tostring(mkerr)
  end

  validate_counter = validate_counter + 1
  local id = type(projection) == "table" and tostring(projection.id) or "task"
  local path = fs.joinpath(tmp_dir, string.format("%s-%d.json", id:gsub("[^%w%-%.]", "_"), validate_counter))

  local ok_enc, encoded = pcall(json.encode, projection)
  if not ok_enc or type(encoded) ~= "string" then
    return nil, "cannot encode task projection: " .. tostring(encoded)
  end
  local wrote, werr = fs.write(path, encoded)
  if not wrote then
    return nil, "cannot write task projection: " .. tostring(werr)
  end

  local args = { "python3", fs.joinpath(tools_dir, "validate-task.py"), path }
  local job_opts = { tail = 200 }
  -- jobstart raises (rather than returning nil) when there is no active task
  -- to own the job, which happens at plugin top level. Retrying with a plugin
  -- scope keeps the same code usable from a tool handler and from a test.
  local ok_start, job, serr = pcall(maki.fn.jobstart, args, job_opts)
  if not ok_start then
    serr = job
    job = nil
  end
  if not job and tostring(serr):find("no active task", 1, true) then
    job_opts.scope = "plugin"
    local ok_retry, retry_job, retry_err = pcall(maki.fn.jobstart, args, job_opts)
    if ok_retry then
      job, serr = retry_job, retry_err
    else
      job, serr = nil, retry_job
    end
  end
  if not job then
    fs.rm(path)
    return nil, "task validator did not finish: " .. tostring(serr)
  end

  local result, jerr = maki.fn.jobwait(job, opts.timeout_ms or 30000)
  if not result then
    fs.rm(path)
    return nil, "task validator did not finish: " .. tostring(jerr)
  end

  fs.rm(path)

  if result.exit_code == 0 then
    return true, nil
  end

  local detail = first_line(result.stderr)
  if detail == "" then
    detail = first_line(result.stdout)
  end
  return nil, string.format("task %s violates task.schema.json: %s", id, detail)
end

function M.validate_task(task, opts)
  return M.validate_projection(M.task_projection(task, opts), opts)
end

-- Normalization --------------------------------------------------------------

local function non_empty_strings(value)
  if type(value) ~= "table" or #value == 0 then
    return nil
  end
  local out = {}
  for i, item in ipairs(value) do
    if type(item) ~= "string" or trim(item) == "" then
      return nil
    end
    out[i] = trim(item)
  end
  return out
end

local function optional_strings(value)
  if value == nil then
    return {}
  end
  if type(value) ~= "table" then
    return nil
  end
  local out = {}
  for i, item in ipairs(value) do
    if type(item) ~= "string" or trim(item) == "" then
      return nil
    end
    out[i] = trim(item)
  end
  return out
end

-- A JSON object decodes as a table whose keys are strings. `ipairs` yields
-- nothing on it, so optional_strings would silently return an empty list and a
-- mistyped declaration would be dropped instead of repaired. may_change uses
-- this stricter array check so a non-array is an explicit, repairable error.
local function is_array(value)
  if type(value) ~= "table" then
    return false
  end
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" then
      return false
    end
    count = count + 1
  end
  return count == #value
end

-- Normalize one answer into the shape state.lua stores.
--
-- The cap is applied once, over the whole answer, in task order then
-- top-level order: a model that ignores the limit must not be able to flood
-- the user with questions.
function M.normalize(parsed, opts)
  opts = opts or {}
  if type(parsed) ~= "table" then
    return nil, "no parsed tasks"
  end
  local raw_tasks = parsed.tasks
  if type(raw_tasks) ~= "table" or #raw_tasks == 0 then
    return nil, "no tasks"
  end

  local max_questions = opts.max_questions or M.MAX_QUESTIONS_DEFAULT
  local counter = 0

  -- Validation is opt-in for a pure normalize (the structural tests stay
  -- fast), and on when a validator is injected or `validate` is true.
  -- `validate = false` is the explicit opt-out, even with a validator.
  local should_validate = opts.validate == true
    or (type(opts.validator) == "function" and opts.validate ~= false)

  local function normalize_questions(list, index)
    local out = {}
    if list == nil then
      return out
    end
    if type(list) ~= "table" then
      return nil, string.format("task %d: questions must be an array", index)
    end
    for j, question in ipairs(list) do
      counter = counter + 1
      local text = type(question) == "table" and question.text or nil
      if type(text) ~= "string" or trim(text) == "" then
        return nil, string.format("task %d: question %d has no text", index, j)
      end
      local id = type(question) == "table" and question.id or nil
      if type(id) ~= "string" or trim(id) == "" then
        id = "q" .. counter
      end
      out[#out + 1] = { id = trim(id), text = trim(text) }
    end
    return out
  end

  local tasks = {}
  for i, raw in ipairs(raw_tasks) do
    if type(raw) ~= "table" then
      return nil, string.format("task %d: not an object", i)
    end

    local title = type(raw.title) == "string" and trim(raw.title) or ""
    if title == "" then
      return nil, string.format("task %d: title is empty", i)
    end
    if #title > 200 then
      return nil, string.format("task %d: title is longer than 200 chars", i)
    end

    local files = non_empty_strings(raw.files)
    if not files then
      return nil, string.format("task %d: files must be a non-empty array", i)
    end
    local checks = non_empty_strings(raw.checks)
    if not checks then
      return nil, string.format("task %d: checks must be a non-empty array", i)
    end

    local acceptance = optional_strings(raw.acceptance)
    if not acceptance then
      return nil, string.format("task %d: acceptance must be an array of non-empty strings", i)
    end
    -- Files the task touches conceptually but must NOT modify. Kept optional:
    -- a qualifier that omits it (or sends an empty list) yields no key at all,
    -- because an empty Lua table would encode as `{}`, not `[]`.
    local unchanged_files = optional_strings(raw.unchanged_files)
    if not unchanged_files then
      return nil, string.format("task %d: unchanged_files must be an array of non-empty strings", i)
    end
    -- Files the task MAY touch as a repercussion (the module's existing test
    -- suite, a direct consumer). Same shape as unchanged_files, and omitted
    -- when empty so an empty list never encodes as `{}` instead of `[]`.
    -- Unlike the other optional lists it rejects a non-array outright: a
    -- dropped declaration resurfaces later as an unexpected change instead of
    -- a repair prompt that names the field.
    if raw.may_change ~= nil and not is_array(raw.may_change) then
      return nil, string.format("task %d: may_change must be an array of non-empty strings", i)
    end
    local may_change = optional_strings(raw.may_change)
    if not may_change then
      return nil, string.format("task %d: may_change must be an array of non-empty strings", i)
    end
    local depends_on = optional_strings(raw.depends_on)
    if not depends_on then
      return nil, string.format("task %d: depends_on must be an array of non-empty strings", i)
    end

    local questions, qerr = normalize_questions(raw.questions, i)
    if not questions then
      return nil, qerr
    end

    local intent = raw.intent
    if type(intent) ~= "string" then
      intent = opts.intention or ""
    end

    local task = {
      title = title,
      intent = intent,
      -- The submitted intention, kept on every task so the panel can group a
      -- request's tasks together. `intent` is the qualifier's per-task detail
      -- and is not a stable request identity.
      origin = opts.intention or "",
      files = files,
      checks = checks,
      acceptance = acceptance,
      depends_on = depends_on,
      questions = questions,
    }
    if #unchanged_files > 0 then
      task.unchanged_files = unchanged_files
    end
    if #may_change > 0 then
      task.may_change = may_change
    end
    if type(raw.id) == "string" and raw.id:match(ID_PATTERN) then
      task.id = raw.id
    end
    tasks[i] = task

    -- A schema refusal is the same kind of outcome as broken JSON: it makes
    -- the answer unusable and triggers the repair pass in M.run.
    if should_validate then
      local valid, verr = M.validate_task(task, opts)
      if not valid then
        return nil, string.format("task %d: %s", i, tostring(verr))
      end
    end
  end

  -- Top-level questions belong to the first task: the answer is one
  -- qualification, and the user answers it in one round.
  local top_questions = {}
  if parsed.questions ~= nil then
    if type(parsed.questions) ~= "table" then
      return nil, "questions must be an array"
    end
    for j, question in ipairs(parsed.questions) do
      counter = counter + 1
      local text = type(question) == "table" and question.text or nil
      if type(text) ~= "string" or trim(text) == "" then
        return nil, string.format("top-level question %d has no text", j)
      end
      local id = type(question) == "table" and question.id or nil
      if type(id) ~= "string" or trim(id) == "" then
        id = "q" .. counter
      end
      top_questions[#top_questions + 1] = { id = trim(id), text = trim(text) }
    end
  end

  -- Cap in task order, then top-level order.
  local kept = {}
  local total = 0
  for _, task in ipairs(tasks) do
    local own = task.questions
    task.questions = {}
    for _, question in ipairs(own) do
      total = total + 1
      if #kept < max_questions then
        kept[#kept + 1] = question
        task.questions[#task.questions + 1] = question
      end
    end
  end
  for _, question in ipairs(top_questions) do
    total = total + 1
    if #kept < max_questions then
      kept[#kept + 1] = question
      tasks[1].questions[#tasks[1].questions + 1] = question
    end
  end

  return {
    tasks = tasks,
    questions = kept,
    truncated_questions = total - #kept,
  }
end

function M.parse(text, opts)
  local parsed, err = M.extract_json(text)
  if not parsed then
    return nil, err
  end
  return M.normalize(parsed, opts)
end

function M.repair_prompt(intent, raw, err)
  local previous = type(raw) == "string" and raw or tostring(raw)
  if #previous > 8000 then
    previous = previous:sub(1, 8000)
  end
  return table.concat({
    "Your previous answer could not be used.",
    "",
    "Error: " .. tostring(err),
    "",
    "Return ONLY a corrected JSON object matching the contract.",
    "",
    "## Intention (verbatim)",
    "",
    intent or "",
    "",
    "## Previous answer",
    "",
    "```",
    previous,
    "```",
  }, "\n")
end

-- Run ------------------------------------------------------------------------

-- Qualify one intention.
--
-- The runner is injected and called once per attempt. A parse failure is
-- repaired once by default: one bad answer is a model hiccup, two in a row is
-- a prompt or contract problem, and looping on it only burns money.
function M.run(opts)
  if type(opts) ~= "table" then
    return { ok = false, error = "qualify.run needs an options table", attempts = 0, cost = 0 }
  end
  local intention = opts.intention
  if type(intention) ~= "string" or trim(intention) == "" then
    return { ok = false, error = "qualify.run needs an intention", attempts = 0, cost = 0 }
  end
  if type(opts.runner) ~= "function" then
    return { ok = false, error = "qualify.run needs a runner function", attempts = 0, cost = 0 }
  end
  local session_opts = opts.session_opts
  if type(session_opts) ~= "table" then
    return { ok = false, error = "qualify.run needs session_opts", attempts = 0, cost = 0 }
  end

  local max_questions = opts.max_questions or M.MAX_QUESTIONS_DEFAULT
  local max_repairs = opts.max_repairs or 1

  local context = nil
  if type(opts.repo) == "string" and opts.repo ~= "" then
    local cerr
    context, cerr = M.repo_context(opts.repo, opts)
    if not context then
      return { ok = false, error = cerr, attempts = 0, cost = 0 }
    end
  end

  local prompt = M.build_prompt(intention, context, {
    max_questions = max_questions,
    -- Forwarded as-is: on a re-qualification the caller hands the binding
    -- answers, and the prompt renders them verbatim.
    answers = opts.answers,
  })
  local total_cost = 0
  local attempt = 0
  local repairs = 0
  local last_text = nil

  while true do
    attempt = attempt + 1
    local result = opts.runner({
      role = "qualifier",
      task_id = opts.task_id or "qualify",
      phase = "qualify",
      prompt = prompt,
      system = session_opts.system,
      model_spec = session_opts.model_spec,
      thinking = session_opts.thinking,
      tools = session_opts.tools,
      state_root = opts.state_root,
      ctx = opts.ctx,
      max_attempts = opts.max_attempts,
      deadline_secs = opts.deadline_secs,
    })
    if type(result) ~= "table" then
      result = { ok = false, error = "runner returned no result" }
    end
    total_cost = total_cost + (result.cost or 0)

    if not result.ok then
      return {
        ok = false,
        error = result.error or "runner failed",
        attempts = attempt,
        cost = total_cost,
      }
    end

    last_text = result.text
    local parsed, perr = M.parse(result.text, {
      max_questions = max_questions,
      intention = intention,
      validator = opts.validator,
      -- On by default: `opts.validate = false` is the explicit opt-out.
      validate = opts.validate ~= false,
      tools_dir = opts.tools_dir,
      tmp_dir = opts.tmp_dir,
      timeout_ms = opts.timeout_ms,
    })
    if parsed then
      return {
        ok = true,
        tasks = parsed.tasks,
        questions = parsed.questions,
        truncated_questions = parsed.truncated_questions,
        attempts = attempt,
        cost = total_cost,
        text = result.text,
      }
    end

    if repairs >= max_repairs then
      return {
        ok = false,
        error = "qualifier output invalid after repair: " .. tostring(perr),
        attempts = attempt,
        cost = total_cost,
        raw = last_text,
      }
    end
    repairs = repairs + 1
    prompt = M.repair_prompt(intention, result.text, perr)
  end
end

-- Identity -------------------------------------------------------------------

function M.next_id(state, date)
  date = date or os.date("!%Y%m%d")
  local tasks = type(state) == "table" and type(state.tasks) == "table" and state.tasks or {}
  -- `ids` is the never-shrinking ledger: a deleted task keeps its id reserved,
  -- so a new submission can never collide with its old run artifacts.
  local ledger = type(state) == "table" and type(state.ids) == "table" and state.ids or tasks
  local max = 0
  for id in pairs(ledger) do
    if type(id) == "string" then
      local day, hex = id:match("^T%-(%d%d%d%d%d%d%d%d)%-([0-9a-f][0-9a-f][0-9a-f][0-9a-f])$")
      if day == date then
        local n = tonumber(hex, 16)
        if n and n > max then
          max = n
        end
      end
    end
  end
  return string.format("T-%s-%04x", date, max + 1)
end

-- Sheets ---------------------------------------------------------------------

function M.sheet_markdown(task)
  local out = {}
  local function line(s)
    out[#out + 1] = s
  end

  line("# " .. tostring(task.title or ""))
  line("")
  line("- ID: " .. tostring(task.id or ""))
  line("- Intent: " .. tostring(task.intent or ""))
  if type(task.origin) == "string" and task.origin ~= "" then
    line("- Origin: " .. task.origin)
  end
  line("- Files: " .. table.concat(task.files or {}, ", "))
  if task.unchanged_files and #task.unchanged_files > 0 then
    line("- Unchanged (must not be modified): " .. table.concat(task.unchanged_files, ", "))
  end
  if task.may_change and #task.may_change > 0 then
    line("- Optional (may change): " .. table.concat(task.may_change, ", "))
  end
  line("- Checks: " .. table.concat(task.checks or {}, ", "))
  if task.depends_on and #task.depends_on > 0 then
    line("- Depends on: " .. table.concat(task.depends_on, ", "))
  end
  line("")
  line("## Acceptance")
  for _, item in ipairs(task.acceptance or {}) do
    line("- " .. item)
  end
  line("")
  line("## Questions")
  for _, question in ipairs(task.questions or {}) do
    line("- " .. tostring(question.id) .. ": " .. tostring(question.text))
    -- An answered question is part of the contract the implementer reads: the
    -- sheet is the only thing it sees, so an answer that stays in the journal
    -- is an answer that never arrives. answered_at is rendered verbatim; a
    -- missing one gets a stable placeholder instead of dropping the answer.
    if type(question.answer) == "string" and trim(question.answer) ~= "" then
      local answered_at = question.answered_at
      if type(answered_at) ~= "string" or answered_at == "" then
        answered_at = "unknown"
      end
      line("  - Réponse (" .. answered_at .. "): " .. question.answer)
    end
  end

  return table.concat(out, "\n") .. "\n"
end

-- Apply ----------------------------------------------------------------------

-- Write a successful qualification into the state store.
--
-- Each task is created as a draft, moved through qualifying, and then parked
-- where it belongs: awaiting answers if it asked something, ready otherwise.
-- The sheet is written last, so a task never points at a sheet that is not
-- there yet.
--
-- `opts.epic = { branch, base }` is the multi-task rule: when one intention
-- qualifies into several tasks they must not merge into the project base
-- directly. Every subtask is cut from the epic branch, and one extra `epic`
-- task owns the single PR from that branch to the project base. A single-task
-- intention keeps the old behaviour and gets no epic.
function M.apply(state, root, result, opts)
  opts = opts or {}
  if type(result) ~= "table" or result.ok ~= true then
    return nil, "cannot apply an unsuccessful qualification"
  end
  if type(state) ~= "table" then
    return nil, "apply needs a state module"
  end

  local tasks_dir = opts.tasks_dir or fs.joinpath(root, "tasks")
  local made, mkerr = fs.mkdir(tasks_dir, { parents = true })
  if not made then
    return nil, "cannot create tasks directory: " .. tostring(mkerr)
  end

  -- The epic options are validated once: a half-specified epic would create
  -- subtasks cut from a branch nobody pushed. The rule only applies when the
  -- intention really produced several tasks: a single task has no epic branch
  -- to merge into, so it keeps the project base.
  local epic = opts.epic
  if epic ~= nil and #(result.tasks or {}) <= 1 then
    epic = nil
  end
  if epic ~= nil then
    if type(epic) ~= "table" or type(epic.branch) ~= "string" or epic.branch == "" then
      return nil, "epic options need a branch"
    end
    if type(epic.base) ~= "string" or epic.base == "" then
      return nil, "epic options need a base"
    end
  end

  local created = {}
  local current = state.load(root)

  -- Preassign every id before creating any record so a dependency expressed
  -- as a batch position (e.g. "4") can resolve forward to a task not yet
  -- created. The preview state accumulates the new ids so next_id keeps
  -- counting past them.
  local preassigned = {}
  local preview = { tasks = {}, ids = {} }
  for id, task in pairs(current.tasks or {}) do
    preview.tasks[id] = task
  end
  for id, v in pairs(current.ids or current.tasks or {}) do
    preview.ids[id] = v
  end
  for i, task in ipairs(result.tasks or {}) do
    local id = task.id
    if not id and type(opts.id_factory) == "function" then
      id = opts.id_factory(i)
    end
    if not id then
      id = M.next_id(preview, opts.date)
    end
    if type(id) ~= "string" or id == "" then
      return nil, string.format("task %d: cannot assign an id", i)
    end
    preassigned[i] = id
    preview.tasks[id] = true
    preview.ids[id] = true
  end

  -- Resolution map for depends_on entries, by ascending precedence: a batch
  -- title maps to that task's id, a 1-based batch position (bare number) maps
  -- to the preassigned id, and the "T<n>" form designates the n-th task of the
  -- batch. The table is filled in reverse precedence order so a later write
  -- wins: titles are only inserted when absent, bare positions overwrite a
  -- title that happens to look numeric, and "T<n>" overwrites a title that
  -- happens to look like it. All of them lose to a real task id, which the
  -- loop below checks (state and preassigned batch ids) before this map.
  -- Anything else is left verbatim so the analysis gate can block it with a
  -- clear message.
  local resolve_dep = {}
  local batch = result.tasks or {}
  for i, id in ipairs(preassigned) do
    local title = batch[i] and batch[i].title
    if title and resolve_dep[title] == nil then
      resolve_dep[title] = id
    end
  end
  for i, id in ipairs(preassigned) do
    resolve_dep[tostring(i)] = id
  end
  for i, id in ipairs(preassigned) do
    resolve_dep["T" .. i] = id
  end

  -- Every id that a dependency can name exactly: a task already in state or a
  -- task preassigned earlier in this batch.
  local known_ids = {}
  for dep_id in pairs(current.tasks or {}) do
    known_ids[dep_id] = true
  end
  for _, id in ipairs(preassigned) do
    known_ids[id] = true
  end

  for i, task in ipairs(result.tasks or {}) do
    local id = preassigned[i]
    if current.tasks[id] then
      return nil, "task already exists: " .. id
    end

    local resolved_depends
    if #(task.depends_on or {}) > 0 then
      resolved_depends = {}
      for _, dep in ipairs(task.depends_on) do
        if type(dep) == "string" and known_ids[dep] then
          resolved_depends[#resolved_depends + 1] = dep
        else
          resolved_depends[#resolved_depends + 1] = resolve_dep[dep] or dep
        end
      end
    end

    local questions = task.questions or {}
    local acceptance = task.acceptance or {}
    -- maki.json.encode writes an empty Lua table as `{}`, which the task
    -- schema rejects where an array is required. Omit empty arrays instead:
    -- absence is legal, an object where an array belongs is not.
    local record = {
      id = id,
      title = task.title,
      intent = task.intent or "",
      origin = task.origin or "",
      files = task.files,
      checks = task.checks,
      status = "draft",
    }
    if #acceptance > 0 then
      record.acceptance = acceptance
    end
    if #(task.unchanged_files or {}) > 0 then
      record.unchanged_files = task.unchanged_files
    end
    if #(task.may_change or {}) > 0 then
      record.may_change = task.may_change
    end
    if resolved_depends then
      record.depends_on = resolved_depends
    end
    if #questions > 0 then
      record.questions = questions
    end
    -- A subtask of a multi-task intention is cut from the epic branch, never
    -- from the project base: its PR must target the epic branch.
    if epic and epic.branch then
      record.base_ref = epic.branch
    end
    local created_task, cerr = state.create(root, record)
    if not created_task then
      return nil, cerr
    end

    -- Runs and checks are keyed by task id only. An id is never reused now,
    -- but a project migrated from the old behaviour may still hold artifacts
    -- under this id: drop them so a fresh task never reads a previous run.
    for _, dir in ipairs({ "runs", "worktrees" }) do
      pcall(fs.rm, fs.joinpath(root, dir, id), { recursive = true, force = true })
    end
    pcall(fs.rm, fs.joinpath(root, "checks", id .. ".json"), { force = true })

    local moved, terr = state.transition(root, id, "qualifying", { phase = "qualify" })
    if not moved then
      return nil, terr
    end

    local target = #questions > 0 and "awaiting_answers" or "ready"
    local settled, serr = state.transition(root, id, target, { phase = "qualify" })
    if not settled then
      return nil, serr
    end

    -- The sheet is rendered from the persisted projection, not from an ad-hoc
    -- copy of the record: the initial sheet and every later rewrite therefore
    -- go through qualify.sheet_markdown and cannot drift apart.
    local sheet = M.sheet_markdown(settled)
    local wrote, werr = fs.write(fs.joinpath(tasks_dir, id .. ".md"), sheet)
    if not wrote then
      return nil, "cannot write sheet for " .. id .. ": " .. tostring(werr)
    end

    created[#created + 1] = settled
    current = state.load(root)
  end

  -- One epic per multi-task intention. It is created after the subtasks so its
  -- `depends_on` can name their real ids: the scheduler only starts it once
  -- every subtask is `merged` (into the epic branch), and a failed subtask
  -- blocks it with a named reason instead of opening a half-empty PR.
  local epic_task = nil
  if epic and #created > 1 then
    local origin = created[1].origin
    if type(origin) ~= "string" or origin == "" then
      origin = created[1].intent or ""
    end
    -- The title is a panel line, and the schema caps it at 200 characters.
    local title = "epic: " .. origin
    if #title > 200 then
      title = title:sub(1, 200)
    end

    -- The epic declares the union of what its subtasks touch, so the scheduler
    -- sees its blast radius. Deduplicated, order preserved: the sheet reads
    -- like the subtasks it came from.
    local function union(field)
      local seen, list = {}, {}
      for _, task in ipairs(created) do
        for _, value in ipairs(type(task[field]) == "table" and task[field] or {}) do
          if not seen[value] then
            seen[value] = true
            list[#list + 1] = value
          end
        end
      end
      return list
    end

    local epic_id
    if type(opts.id_factory) == "function" then
      epic_id = opts.id_factory(#created + 1)
    end
    if type(epic_id) ~= "string" or epic_id == "" then
      epic_id = M.next_id(current, opts.date)
    end

    local depends_on = {}
    for _, task in ipairs(created) do
      depends_on[#depends_on + 1] = task.id
    end

    local record = {
      id = epic_id,
      kind = "epic",
      title = title,
      intent = origin,
      origin = origin,
      branch = epic.branch,
      base_ref = epic.base,
      depends_on = depends_on,
      status = "draft",
    }
    -- An empty Lua table encodes as `{}`, which the task schema rejects where
    -- an array is required: omit the field instead of writing an object.
    local unchanged = union("unchanged_files")
    local unchanged_set = {}
    for _, value in ipairs(unchanged) do
      unchanged_set[value] = true
    end
    -- A file belongs to at most one of the three lists, and a required change
    -- wins: a file some subtask requires unchanged is not a file the epic must
    -- change, and a file some subtask declares in `files` is never demoted to
    -- the epic's may_change (that would label a required change optional and
    -- stop convergence from reporting it as missing).
    local files = {}
    local files_set = {}
    for _, value in ipairs(union("files")) do
      if not unchanged_set[value] then
        files_set[value] = true
        files[#files + 1] = value
      end
    end
    -- may_change is the third list: the epic carries the union of what its
    -- subtasks may touch, minus anything a subtask requires unchanged or
    -- another subtask requires changing.
    local may = {}
    for _, value in ipairs(union("may_change")) do
      if not unchanged_set[value] and not files_set[value] then
        may[#may + 1] = value
      end
    end
    if #files > 0 then
      record.files = files
    end
    local checks = union("checks")
    if #checks > 0 then
      record.checks = checks
    end
    if #unchanged > 0 then
      record.unchanged_files = unchanged
    end
    if #may > 0 then
      record.may_change = may
    end

    local epic_record, eerr = state.create(root, record)
    if not epic_record then
      return nil, eerr
    end
    local moved, terr = state.transition(root, epic_id, "qualifying", { phase = "qualify" })
    if not moved then
      return nil, terr
    end
    -- The epic asks nothing: its scope is exactly the subtasks it depends on.
    local settled, serr = state.transition(root, epic_id, "ready", { phase = "qualify" })
    if not settled then
      return nil, serr
    end

    -- Same renderer as a subtask: the epic sheet comes from its projection.
    local sheet = M.sheet_markdown(settled)
    local wrote, werr = fs.write(fs.joinpath(tasks_dir, epic_id .. ".md"), sheet)
    if not wrote then
      return nil, "cannot write sheet for " .. epic_id .. ": " .. tostring(werr)
    end
    epic_task = settled
  end

  return {
    tasks = created,
    epic = epic_task,
    questions = result.questions or {},
    truncated_questions = result.truncated_questions or 0,
  }
end

return M
