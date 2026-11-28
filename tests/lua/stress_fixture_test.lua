-- Tests for tests/e2e/stress_fixture.lua (T-20261128-000d).
--
-- The stress harness needs a deterministic generator of 16 large intentions
-- and a green throwaway base tree. This file is the contract: the counts, the
-- file-size bounds, the deliberate shared clusters that produce real merge
-- conflicts, the schema validity of the generated task sheets, the fact that
-- checks use only git + POSIX sh, and the green base check.
--
-- Written before the module on purpose: every assertion below is red until
-- tests/e2e/stress_fixture.lua exists and satisfies the contract.

return function()
  -- test_dir() empties and recreates the per-test workspace, so two runs never
  -- share a generated repository or a validation temp dir.
  local base = test_dir("stress-fixture")

  local function write_file(path, text)
    local dir = path:match("^(.*)/[^/]+$")
    if dir then
      maki.fs.mkdir(dir, { parents = true })
    end
    maki.fs.write(path, text)
  end

  local function sh(args, cwd)
    local job = maki.fn.jobstart(args, { cwd = cwd, scope = "plugin" })
    local res = maki.fn.jobwait(job, 30000)
    return res and res.exit_code or -1, res and ((res.stdout or "") .. (res.stderr or "")) or "no result"
  end

  -- Load the fixture the way the e2e drivers load their helpers: plain Lua
  -- source with no dependency on the metronome modules.
  local fixture_path = maki.fs.joinpath(maki.uv.cwd(), "tests", "e2e", "stress_fixture.lua")
  local src, read_err = maki.fs.read(fixture_path)
  eq(type(src), "string", "stress_fixture.lua is readable: " .. tostring(read_err))
  local chunk, compile_err = loadstring(src, "@" .. fixture_path)
  eq(type(chunk), "function", "stress_fixture.lua compiles: " .. tostring(compile_err))
  if type(chunk) ~= "function" then
    return
  end
  setfenv(chunk, setmetatable({}, { __index = _G }))
  local fixture = chunk()
  eq(type(fixture), "table", "stress_fixture.lua returns a module table")

  -- Intention count, shape and determinism ------------------------------------

  local intents = fixture.intentions()
  eq(type(intents), "table", "intentions() returns a table")
  eq(#intents, 16, "intentions() returns exactly 16 intentions")

  eq(
    fixture.encode(fixture.intentions()),
    fixture.encode(fixture.intentions()),
    "intentions() is deterministic byte for byte without a seed"
  )
  eq(
    fixture.encode(fixture.intentions({ seed = "stress-seed" })),
    fixture.encode(fixture.intentions({ seed = "stress-seed" })),
    "intentions() is deterministic byte for byte for the same seed"
  )

  local ids = {}
  local files_per_intention = {}

  for i, intent in ipairs(intents) do
    eq(type(intent), "table", "intention " .. i .. " is a table")
    eq(type(intent.id), "string", "intention " .. i .. " has an id")
    eq(
      intent.id:match("^T%-%d%d%d%d%d%d%d%d%-[a-z0-9][a-z0-9][a-z0-9][a-z0-9]$") ~= nil,
      true,
      "intention " .. i .. " has a schema-shaped id: " .. tostring(intent.id)
    )
    eq(ids[intent.id], nil, "intention " .. i .. " has a unique id")
    ids[intent.id] = true

    eq(type(intent.title), "string", "intention " .. i .. " has a title")
    eq(#intent.title > 0, true, "intention " .. i .. " has a non-empty title")
    eq(type(intent.intent), "string", "intention " .. i .. " has an intent")
    eq(#intent.intent > 0, true, "intention " .. i .. " has a non-empty intent")

    local files = intent.files
    eq(type(files), "table", "intention " .. i .. " has a files list")
    eq(#files >= 20, true, "intention " .. i .. " names at least 20 files (got " .. #files .. ")")
    eq(#files <= 60, true, "intention " .. i .. " names at most 60 files (got " .. #files .. ")")
    files_per_intention[i] = files

    local seen = {}
    for _, path in ipairs(files) do
      eq(type(path), "string", "intention " .. i .. " file path is a string")
      eq(path:sub(1, 1) ~= "/", true, "intention " .. i .. " file path is relative: " .. tostring(path))
      eq(seen[path], nil, "intention " .. i .. " names " .. path .. " once")
      seen[path] = true
    end

    local checks = intent.checks
    eq(type(checks), "table", "intention " .. i .. " has a checks list")
    eq(#checks >= 1, true, "intention " .. i .. " has at least one check")
    for _, command in ipairs(checks) do
      eq(type(command), "string", "intention " .. i .. " check is a string")
      eq(command:find("sh -c", 1, true) ~= nil or command:sub(1, 3) == "sh ", true, "intention " .. i .. " check is shell: " .. command)
      eq(command:find("node", 1, true), nil, "intention " .. i .. " check avoids node: " .. command)
      eq(command:find("python", 1, true), nil, "intention " .. i .. " check avoids python: " .. command)
      eq(command:find("npm", 1, true), nil, "intention " .. i .. " check avoids npm: " .. command)
      eq(command:sub(1, 1) ~= "/", true, "intention " .. i .. " check has no absolute path: " .. command)
    end

    eq(type(intent.acceptance), "table", "intention " .. i .. " has an acceptance list")
    eq(#intent.acceptance >= 1, true, "intention " .. i .. " has at least one acceptance item")
    eq(type(intent.depends_on), "table", "intention " .. i .. " has a depends_on list")
  end

  -- Shared clusters: at least four intentions name the same 5 to 10 files ----

  local function set_of(list)
    local set = {}
    for _, v in ipairs(list) do
      set[v] = true
    end
    return set
  end

  local function intersection_size(a, b)
    local n = 0
    for v in pairs(a) do
      if b[v] then
        n = n + 1
      end
    end
    return n
  end

  local sets = {}
  for i, files in ipairs(files_per_intention) do
    sets[i] = set_of(files)
  end

  local best_group = 0
  local saw_overlap = false
  for i = 1, #sets do
    local group = 1
    for j = 1, #sets do
      if i ~= j then
        local n = intersection_size(sets[i], sets[j])
        eq(n <= 10, true, "intentions " .. i .. " and " .. j .. " share at most 10 files")
        if n >= 5 and n <= 10 then
          saw_overlap = true
          group = group + 1
        end
      end
    end
    if group > best_group then
      best_group = group
    end
  end
  eq(saw_overlap, true, "at least one pair of intentions shares 5 to 10 files")
  eq(best_group >= 4, true, "at least four intentions share the same 5 to 10 files (got " .. best_group .. ")")

  -- qualify_json: valid for tools/validate-task.py ---------------------------

  local qualify = load_module("qualify")
  local validate_tmp = maki.fs.joinpath(base, "validate")

  for i = 1, #intents do
    local text = fixture.qualify_json({ index = i })
    eq(type(text), "string", "qualify_json(" .. i .. ") returns a string")

    local decoded_ok, decoded = pcall(maki.json.decode, text)
    eq(decoded_ok, true, "qualify_json(" .. i .. ") is valid JSON: " .. tostring(decoded))
    if decoded_ok then
      eq(type(decoded.title), "string", "qualify_json(" .. i .. ") carries a title")
      eq(type(decoded.files), "table", "qualify_json(" .. i .. ") carries files")
      eq(type(decoded.checks), "table", "qualify_json(" .. i .. ") carries checks")
      eq(type(decoded.acceptance), "table", "qualify_json(" .. i .. ") carries acceptance")
      eq(type(decoded.depends_on), "table", "qualify_json(" .. i .. ") carries depends_on")
      eq(decoded.id, intents[i].id, "qualify_json(" .. i .. ") keeps the intention id")

      local valid, verr = qualify.validate_projection(decoded, { tmp_dir = validate_tmp })
      eq(valid, true, "qualify_json(" .. i .. ") passes tools/validate-task.py: " .. tostring(verr))
    end
  end

  -- base_tree: green before any work -----------------------------------------

  local tree = fixture.base_tree()
  eq(type(tree), "table", "base_tree() returns a table")
  eq(type(tree.files), "table", "base_tree() returns files")
  eq(#tree.files >= 1, true, "base_tree() returns at least one file")
  eq(type(tree.check), "string", "base_tree() returns a check command")
  eq(tree.check:find("sh", 1, true) ~= nil, true, "base_tree() check is shell: " .. tostring(tree.check))
  eq(tree.check:sub(1, 1) ~= "/", true, "base_tree() check has no absolute path")

  eq(
    fixture.encode(tree),
    fixture.encode(fixture.base_tree()),
    "base_tree() is deterministic byte for byte"
  )

  local tree_dir = maki.fs.joinpath(base, "base-tree")
  maki.fs.mkdir(tree_dir, { parents = true })
  for _, file in ipairs(tree.files) do
    eq(type(file.path), "string", "base_tree() file has a path")
    eq(file.path:sub(1, 1) ~= "/", true, "base_tree() file path is relative: " .. tostring(file.path))
    write_file(maki.fs.joinpath(tree_dir, file.path), file.content)
  end

  local code, out = sh({ "sh", "-c", tree.check }, tree_dir)
  eq(code, 0, "base_tree() check exits 0 on the initial tree: " .. out)
end
