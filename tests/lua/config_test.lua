-- Tests for maki/lua/metronome/config.lua (REQ-20261114-17).
--
-- The host-side validator pins the same contract in Python; these tests keep
-- the Lua loader honest so the two cannot drift.

return function()
  local config = load_module("config")
  local cwd = maki.uv.cwd()

  local VALID = [[
# a comment
[project]
repo = "/tmp/repo"      # trailing comment
base_ref = "master"
max_parallel = 3

[git]
branch_prefix = "metronome/"

[roles.qualifier]
model = "opencode-go/deepseek-v4.1-flash"
thinking = "low"

[roles.analyst]
model = "opencode-go/deepseek-v4.1-flash"
thinking = "low"

[roles.implementer]
model = "opencode-go/deepseek-v4.1-flash"
thinking = "low"

[roles.reviewer]
model = "opencode-go/deepseek-v4.1-flash"
thinking = "low"

[roles.deployer]
model = "opencode-go/deepseek-v4.1-flash"
thinking = "low"

[checks]
default = ["npm test", "npm run lint"]
re_run_after_merge = true

[review]
max_rounds = 4
protected_paths = ["review-rules.md", "AGENTS.md"]
gating_severities = ["blocking"]

[merge]
auto_merge = true
max_conflict_retries = 1

[limits]
max_task_cost_usd = 2.5
max_questions_per_round = 15
]]

  -- Parsing -----------------------------------------------------------------

  local parsed = config.parse(VALID)
  eq(parsed.project.repo, "/tmp/repo", "string value parsed")
  eq(parsed.project.base_ref, "master", "trailing comment stripped")
  eq(parsed.project.max_parallel, 3, "integer parsed")
  eq(parsed.git.branch_prefix, "metronome/", "nested table parsed")
  eq(parsed.roles.implementer.model, "opencode-go/deepseek-v4.1-flash", "deeply nested table parsed")
  eq(parsed.roles.implementer.thinking, "low", "role thinking parsed")
  eq(parsed.checks.default[1], "npm test", "array first element")
  eq(parsed.checks.default[2], "npm run lint", "array second element")
  eq(parsed.checks.re_run_after_merge, true, "boolean parsed")
  eq(parsed.merge.auto_merge, true, "boolean in nested table")
  eq(parsed.merge.max_conflict_retries, 1, "integer in nested table")
  eq(parsed.limits.max_task_cost_usd, 2.5, "float parsed")
  eq(parsed.limits.max_questions_per_round, 15, "question limit parsed")

  -- A '#' inside a string is not a comment.
  local quoted = config.parse('[project]\nrepo = "/tmp/a#b"\nbase_ref = "main"\n')
  eq(quoted.project.repo, "/tmp/a#b", "hash inside a string kept")

  -- Malformed input must name the line.
  local ok1, err1 = pcall(config.parse, '[project]\nrepo = "unterminated\n')
  eq(ok1, false, "unterminated string refused")
  eq(err1 ~= nil and tostring(err1):find("line 2") ~= nil, true, "parse error names the line")

  local ok2, err2 = pcall(config.parse, '[project]\nrepo\n')
  eq(ok2, false, "line without '=' refused")
  eq(err2 ~= nil and tostring(err2):find("line 2") ~= nil, true, "missing '=' names the line")

  -- Validation --------------------------------------------------------------

  local valid, verr = config.validate(config.parse(VALID))
  eq(verr, nil, "valid config has no problems")
  eq(valid.project.max_parallel, 3, "explicit value kept")
  eq(valid.review.max_rounds, 4, "explicit review rounds kept")
  eq(valid.review.gating_severities[1], "blocking", "explicit gating severity kept")
  eq(#valid.review.gating_severities, 1, "explicit gating list kept whole")
  eq(valid.merge.max_conflict_retries, 1, "explicit conflict retry bound kept")

  -- Defaults fill what the file leaves out.
  local minimal = config.parse([[
[project]
repo = "/tmp/repo"
base_ref = "main"

[roles.qualifier]
model = "a/b"
thinking = "low"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "low"

[roles.reviewer]
model = "a/b"
thinking = "low"

[roles.deployer]
model = "a/b"
thinking = "low"
]])
  local filled, ferr = config.validate(minimal)
  eq(ferr, nil, "minimal config validates")
  eq(filled.project.max_parallel, 2, "max_parallel defaulted")
  eq(filled.review.max_rounds, 3, "max_rounds defaulted")
  eq(filled.merge.auto_merge, false, "auto_merge defaults off")
  eq(filled.merge.max_conflict_retries, 2, "max_conflict_retries defaults to 2")
  eq(filled.limits.max_questions_per_round, 15, "question limit defaults to 15")
  eq(filled.review.protected_paths[1], "review-rules.md", "protected paths defaulted")
  eq(filled.review.gating_severities[1], "blocking", "gating severity defaults to blocking")
  eq(filled.review.gating_severities[2], "major", "gating severity defaults to major")
  eq(#filled.review.gating_severities, 2, "gating severity default is exactly blocking+major")
  eq(filled.quality.variants, 1, "variants default to 1")
  eq(filled.deploy.plan_file, "deploy.md", "deploy plan defaulted")

  -- A missing role names the role.
  local missing = config.parse([[
[project]
repo = "/tmp/repo"
base_ref = "main"

[roles.qualifier]
model = "a/b"
thinking = "low"
]])
  local none, problems = config.validate(missing)
  eq(none, nil, "config missing roles is refused")
  local joined = table.concat(problems, " | ")
  has(joined, "roles.analyst is missing", "missing analyst named")
  has(joined, "roles.implementer is missing", "missing implementer named")
  has(joined, "roles.reviewer is missing", "missing reviewer named")
  has(joined, "roles.deployer is missing", "missing deployer named")

  -- A bad model spec names the field.
  local bad_model = config.parse([[
[project]
repo = "/tmp/repo"
base_ref = "main"

[roles.qualifier]
model = "not a spec"
thinking = "low"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "low"

[roles.reviewer]
model = "a/b"
thinking = "low"

[roles.deployer]
model = "a/b"
thinking = "low"
]])
  local bm, bmprob = config.validate(bad_model)
  eq(bm, nil, "bad model refused")
  has(table.concat(bmprob, " | "), "roles.qualifier.model", "bad model names the field")

  -- A bad thinking level names the field.
  local bad_thinking = config.parse([[
[project]
repo = "/tmp/repo"
base_ref = "main"

[roles.qualifier]
model = "a/b"
thinking = "ultra"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "low"

[roles.reviewer]
model = "a/b"
thinking = "low"

[roles.deployer]
model = "a/b"
thinking = "low"
]])
  local bt, btprob = config.validate(bad_thinking)
  eq(bt, nil, "bad thinking refused")
  has(table.concat(btprob, " | "), "roles.qualifier.thinking", "bad thinking names the field")

  -- A relative repo path is refused: the pipeline needs an absolute one.
  local relative = config.parse([[
[project]
repo = "repo"
base_ref = "main"
]])
  local rel, relprob = config.validate(relative)
  eq(rel, nil, "relative repo refused")
  has(table.concat(relprob, " | "), "project.repo", "relative repo names the field")
  has(table.concat(relprob, " | "), "project.repo must be an absolute path",
    "relative repo keeps its own message")

  -- The conflict repair bound must be an integer inside 0–10.
  local function with_retries(value)
    return config.parse([[
[project]
repo = "/tmp/repo"
base_ref = "main"

[roles.qualifier]
model = "a/b"
thinking = "low"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "low"

[roles.reviewer]
model = "a/b"
thinking = "low"

[roles.deployer]
model = "a/b"
thinking = "low"

[merge]
max_conflict_retries = ]] .. value .. "\n")
  end

  local zero, zerr = config.validate(with_retries("0"))
  eq(zerr, nil, "zero retries is accepted")
  eq(zero ~= nil and zero.merge.max_conflict_retries, 0, "explicit zero kept, not defaulted")

  for _, bad in ipairs({ "11", "-1", "2.5", '"two"' }) do
    local cfg, prob = config.validate(with_retries(bad))
    eq(cfg, nil, "max_conflict_retries " .. bad .. " is refused")
    has(
      table.concat(prob or {}, " | "),
      "merge.max_conflict_retries",
      "invalid max_conflict_retries names the key"
    )
  end

  -- The gating severity list decides when a review reopens implementation:
  -- an empty list or a severity outside {blocking, major} is refused, because
  -- that would either gate everything or nothing.
  local function with_gating(value)
    return config.parse([[
[project]
repo = "/tmp/repo"
base_ref = "main"

[roles.qualifier]
model = "a/b"
thinking = "low"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "low"

[roles.reviewer]
model = "a/b"
thinking = "low"

[roles.deployer]
model = "a/b"
thinking = "low"

[review]
gating_severities = ]] .. value .. "\n")
  end

  for _, bad in ipairs({ "[]", '["blocking", "nit"]', '["minor"]', '["critical"]', '"blocking"' }) do
    local cfg, prob = config.validate(with_gating(bad))
    eq(cfg, nil, "gating_severities " .. bad .. " is refused")
    has(
      table.concat(prob or {}, " | "),
      "review.gating_severities",
      "invalid gating_severities names the key"
    )
  end

  local strict, strict_err = config.validate(with_gating('["blocking"]'))
  eq(strict_err, nil, "a blocking-only gating list is accepted")
  eq(strict ~= nil and strict.review.gating_severities[1], "blocking", "blocking-only list kept")

  -- The protected-path floor. A project may add paths but never remove the ones
  -- that carry the rules it obeys: otherwise `protected_paths = []` would let an
  -- agent rewrite the very constraint that forbids it (P7).
  local function with_protected(value)
    return config.parse([[
[project]
repo = "/tmp/repo"
base_ref = "main"

[roles.qualifier]
model = "a/b"
thinking = "low"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "low"

[roles.reviewer]
model = "a/b"
thinking = "low"

[roles.deployer]
model = "a/b"
thinking = "low"

[review]
protected_paths = ]] .. value .. "\n")
  end

  local function contains(list, needle)
    for _, entry in ipairs(list or {}) do
      if entry == needle then
        return true
      end
    end
    return false
  end

  local empty, empty_err = config.validate(with_protected("[]"))
  eq(empty_err, nil, "an empty protected_paths list is accepted")
  eq(contains(empty and empty.review.protected_paths, "review-rules.md"), true,
    "the floor restores review-rules.md")
  eq(contains(empty and empty.review.protected_paths, "AGENTS.md"), true,
    "the floor restores AGENTS.md")
  eq(contains(empty and empty.review.protected_paths, ".metronome/"), true,
    "the floor restores .metronome/")
  eq(contains(empty and empty.review.protected_paths, "deploy.md"), true,
    "the floor restores deploy.md")

  local extra, extra_err = config.validate(with_protected('["release.md"]'))
  eq(extra_err, nil, "a custom protected_paths list is accepted")
  eq(extra.review.protected_paths[1], "release.md", "the custom path keeps its place")
  eq(contains(extra and extra.review.protected_paths, "AGENTS.md"), true,
    "a custom list gains the floor")

  local full, full_err = config.validate(with_protected(
    '["review-rules.md", "AGENTS.md", ".metronome/", "deploy.md", "docs/"]'))
  eq(full_err, nil, "the declared defaults plus an extra path are accepted")
  eq(full.review.protected_paths[1], "review-rules.md", "the declared order is kept")
  eq(contains(full.review.protected_paths, "docs/"), true, "the extra path is kept")
  -- No magic count: whatever the floor holds, a declared path appears once.
  local seen, duplicates = {}, 0
  for _, entry in ipairs(full.review.protected_paths) do
    if seen[entry] then
      duplicates = duplicates + 1
    end
    seen[entry] = true
  end
  eq(duplicates, 0, "the floor never duplicates a declared path")

  -- A repository-carried config may omit project.repo: the file lives in
  -- .metronome/, so the repository root is the directory that contains it.
  local base = test_dir("config")
  local repo_root = maki.fs.joinpath(base, "shop")
  local dot_metronome = maki.fs.joinpath(repo_root, ".metronome")
  maki.fs.mkdir(dot_metronome, { parents = true })
  local carried_path = maki.fs.joinpath(dot_metronome, "config.toml")

  local WITHOUT_REPO = [[
[project]
base_ref = "main"

[roles.qualifier]
model = "a/b"
thinking = "low"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "low"

[roles.reviewer]
model = "a/b"
thinking = "low"

[roles.deployer]
model = "a/b"
thinking = "low"
]]

  maki.fs.write(carried_path, WITHOUT_REPO)
  local carried, carried_err = config.load(carried_path)
  eq(carried_err, nil, "a config carried in .metronome/ loads without project.repo")
  eq(carried ~= nil and carried.project.repo, repo_root,
    "a carried config reports the repository root as project.repo")

  -- A relative path is still refused even inside .metronome/: the loader derives
  -- a root only when the key is absent, never to repair a relative value.
  maki.fs.write(carried_path, (WITHOUT_REPO:gsub(
    'base_ref = "main"', 'repo = "shop"\nbase_ref = "main"', 1)))
  local rel_carried, rel_carried_err = config.load(carried_path)
  eq(rel_carried, nil, "a carried config with a relative repo is refused")
  has(table.concat(rel_carried_err or {}, " | "), "project.repo must be an absolute path",
    "a carried config keeps the relative-repo message")
  rmtree(base)

  -- Loading the shipped template through the real loader.
  local loaded, lerr = config.load(maki.fs.joinpath(cwd, "templates", "config.toml"))
  eq(lerr, nil, "shipped template loads")
  eq(loaded ~= nil and loaded.roles.implementer.thinking, "low", "template implementer thinking")
  eq(loaded ~= nil and loaded.limits.max_questions_per_round, 15, "template question limit")
  eq(loaded ~= nil and loaded.merge.max_conflict_retries, 2, "template conflict retry bound")
  eq(loaded ~= nil and loaded.review.gating_severities[2], "major", "template gating default applies")

  -- A missing file is reported, not raised.
  local nf, nferr = config.load(maki.fs.joinpath(cwd, "does-not-exist.toml"))
  eq(nf, nil, "missing file returns nil")
  eq(type(nferr), "table", "missing file returns problems")
  has(table.concat(nferr, " | "), "cannot read", "missing file explains itself")
end
