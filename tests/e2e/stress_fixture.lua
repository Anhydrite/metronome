-- Deterministic generator for the 16-intention parallel stress test
-- (T-20261128-000d).
--
-- This module is pure Lua: it depends on no metronome module, no maki API and
-- no external toolchain. It produces three things the stress harness needs:
--
--   * intentions(opts)   -- exactly 16 large intentions, each naming 20 to 60
--                           files and at least one POSIX-shell check. Four
--                           intentions per shared cluster name the same eight
--                           files, so merging them produces real conflicts.
--   * base_tree(opts)    -- the initial, green tree of the throwaway project:
--                           its check script exits 0 before any work.
--   * qualify_json(opts) -- one intention as a task-schema-legal JSON object
--                           (id, title, status, intent, files, checks,
--                           acceptance, depends_on), valid for
--                           tools/validate-task.py.
--
-- The generated checks use git and POSIX sh only. No node, no python3, no
-- absolute path: the throwaway project is fast and environment-free (q3).
--
-- Everything is a pure function of opts: the same seed produces the same
-- output byte for byte, and encode() is the canonical serializer used to
-- compare two runs.

local M = {}

-- Shared clusters ------------------------------------------------------------
--
-- Four clusters of eight files. Intention i belongs to cluster ((i - 1) % 4) + 1,
-- so intentions 1/5/9/13 all name cluster alpha, 2/6/10/14 all name beta, and
-- so on: exactly the overlap the stress test needs to force merge conflicts,
-- bounded to 8 files per pair (inside the 5-to-10 acceptance window).

local CLUSTERS = {
  { name = "alpha", dir = "shared/alpha" },
  { name = "beta", dir = "shared/beta" },
  { name = "gamma", dir = "shared/gamma" },
  { name = "delta", dir = "shared/delta" },
}

local SHARED_PER_CLUSTER = 8
local INTENTION_COUNT = 16

local function shared_path(cluster, n)
  return string.format("%s/%02d.txt", cluster.dir, n)
end

-- Private files vary per intention and stay disjoint between intentions, so
-- the only overlap is the deliberate shared cluster.
local function private_count(index)
  -- 12, 16, 20, 24, 28 private files cycling with the intention index.
  return 12 + ((index - 1) % 5) * 4
end

-- Deterministic id -----------------------------------------------------------
--
-- The schema requires ^T-[0-9]{8}-[a-z0-9]{4}$. The last two hex digits encode
-- the intention index, so the 16 ids never collide; the first two depend on the
-- seed so two different seeds produce different -- but still deterministic --
-- ids.

local function small_hash(text, modulus)
  local h = 7
  for i = 1, #text do
    h = (h * 31 + text:byte(i)) % modulus
  end
  return h
end

local function task_id(index, seed)
  local h = small_hash(tostring(seed or "") .. ":" .. index, 65536)
  return string.format("T-20261128-%02x%02x", h % 256, index % 256)
end

-- Intention construction -----------------------------------------------------

local function build_intention(index, seed)
  local cluster = CLUSTERS[((index - 1) % #CLUSTERS) + 1]
  local files = {}

  for n = 1, SHARED_PER_CLUSTER do
    files[#files + 1] = shared_path(cluster, n)
  end
  for n = 1, private_count(index) do
    files[#files + 1] = string.format("tasks/t%02d/files/%02d.md", index, n)
  end

  -- A real check of every declared path, plus the project check script and a
  -- git sanity probe. Long on purpose: the stress test wants many files, and
  -- this proves they all exist after the implementation.
  local quoted = {}
  for _, path in ipairs(files) do
    quoted[#quoted + 1] = path
  end
  local all_files = table.concat(quoted, " ")

  local checks = {
    "sh check.sh",
    "sh -c 'for f in " .. all_files .. "; do test -f \"$f\" || exit 1; done'",
    "sh -c 'git rev-parse --is-inside-work-tree >/dev/null'",
  }

  local seed_note = ""
  if seed ~= nil and tostring(seed) ~= "" then
    seed_note = " (seed " .. tostring(seed) .. ")"
  end

  return {
    index = index,
    id = task_id(index, seed),
    title = string.format("Stress intention %d: the %s cluster%s", index, cluster.name, seed_note),
    intent = string.format(
      "Touch the %s cluster (8 shared files) and %d private files, then keep check.sh green%s.",
      cluster.name,
      private_count(index),
      seed_note
    ),
    files = files,
    checks = checks,
    acceptance = {
      string.format("all %d declared files exist", #files),
      "sh check.sh exits 0 on the merged base",
      "the shared cluster is updated without breaking the private files",
    },
    depends_on = {},
  }
end

-- Public intentions ----------------------------------------------------------

function M.intentions(opts)
  opts = opts or {}
  local out = {}
  for i = 1, INTENTION_COUNT do
    out[i] = build_intention(i, opts.seed)
  end
  return out
end

function M.intention(index, opts)
  opts = opts or {}
  index = tonumber(index) or 1
  return build_intention(index, opts.seed)
end

-- Base tree ------------------------------------------------------------------
--
-- The initial project: a README, a POSIX check script, and the eight shared
-- files of every cluster. Nothing private exists yet, so the check script is
-- green before any task runs.

local function base_check_script()
  local lines = {
    "#!/bin/sh",
    "set -eu",
    'test -f README.md',
  }
  for _, cluster in ipairs(CLUSTERS) do
    for n = 1, SHARED_PER_CLUSTER do
      lines[#lines + 1] = string.format('test -f %s || { echo "missing %s" >&2; exit 1; }', shared_path(cluster, n), shared_path(cluster, n))
    end
  end
  lines[#lines + 1] = 'echo "base green"'
  return table.concat(lines, "\n") .. "\n"
end

function M.base_tree(opts)
  opts = opts or {}
  local files = {}

  files[#files + 1] = {
    path = "README.md",
    content = "# Stress fixture\n\nA throwaway project generated by tests/e2e/stress_fixture.lua.\n"
      .. "It depends on git and POSIX sh only.\n",
  }
  files[#files + 1] = {
    path = "check.sh",
    content = base_check_script(),
  }

  for _, cluster in ipairs(CLUSTERS) do
    for n = 1, SHARED_PER_CLUSTER do
      files[#files + 1] = {
        path = shared_path(cluster, n),
        content = string.format("# %s %02d\n", cluster.name, n),
      }
    end
  end

  local seed_note = ""
  if opts.seed ~= nil and tostring(opts.seed) ~= "" then
    seed_note = " (seed " .. tostring(opts.seed) .. ")"
  end

  return {
    files = files,
    check = "sh check.sh",
    description = "green base tree" .. seed_note,
  }
end

-- Canonical JSON -------------------------------------------------------------
--
-- A tiny serializer with sorted object keys and a deterministic array/object
-- decision. Empty tables are arrays (the only empty tables generated here are
-- depends_on and files lists). This is what makes "same seed, same bytes"
-- observable without depending on the host's JSON encoder.

local ESCAPES = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
}

local function quote_string(s)
  local out = { '"' }
  for i = 1, #s do
    local c = s:sub(i, i)
    local escape = ESCAPES[c]
    if escape then
      out[#out + 1] = escape
    elseif s:byte(i) < 32 then
      out[#out + 1] = string.format("\\u%04x", s:byte(i))
    else
      out[#out + 1] = c
    end
  end
  out[#out + 1] = '"'
  return table.concat(out)
end

local function is_array(value)
  local count = #value
  if count == 0 then
    -- An empty table is an array; a table with string keys is an object even
    -- though its array part is empty.
    for _ in pairs(value) do
      return false
    end
    return true
  end
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key > count or key % 1 ~= 0 then
      return false
    end
  end
  return true
end

function M.encode(value)
  local buf = {}

  local function emit(v)
    local kind = type(v)
    if v == nil then
      buf[#buf + 1] = "null"
    elseif kind == "boolean" then
      buf[#buf + 1] = v and "true" or "false"
    elseif kind == "number" then
      if v % 1 == 0 then
        buf[#buf + 1] = string.format("%d", v)
      else
        buf[#buf + 1] = tostring(v)
      end
    elseif kind == "string" then
      buf[#buf + 1] = quote_string(v)
    elseif kind == "table" then
      if is_array(v) then
        buf[#buf + 1] = "["
        for i = 1, #v do
          if i > 1 then
            buf[#buf + 1] = ","
          end
          emit(v[i])
        end
        buf[#buf + 1] = "]"
      else
        local keys = {}
        for key in pairs(v) do
          keys[#keys + 1] = key
        end
        table.sort(keys)
        buf[#buf + 1] = "{"
        for i, key in ipairs(keys) do
          if i > 1 then
            buf[#buf + 1] = ","
          end
          buf[#buf + 1] = quote_string(key)
          buf[#buf + 1] = ":"
          emit(v[key])
        end
        buf[#buf + 1] = "}"
      end
    else
      error("stress_fixture.encode: cannot encode a " .. kind)
    end
  end

  emit(value)
  return table.concat(buf)
end

-- Qualifier JSON -------------------------------------------------------------

function M.qualify_json(opts)
  opts = opts or {}
  local index = tonumber(opts.index) or 1
  local intent = build_intention(index, opts.seed)

  -- Only the fields the task schema governs. `index` is internal bookkeeping
  -- and would fail additionalProperties=false.
  local task = {
    id = intent.id,
    title = intent.title,
    status = "draft",
    intent = intent.intent,
    files = intent.files,
    checks = intent.checks,
    acceptance = intent.acceptance,
    depends_on = intent.depends_on,
  }
  return M.encode(task)
end

return M
