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
model = "ocgo/deepseek-v4.1-flash"
thinking = "high"

[roles.analyst]
model = "ocgo/deepseek-v4.1-flash"
thinking = "medium"

[roles.implementer]
model = "opencode-go/kimi-k3"
thinking = "max"

[roles.reviewer]
model = "ocgo/deepseek-v4-pro"
thinking = "high"

[roles.deployer]
model = "ocgo/deepseek-v4.1-flash"
thinking = "medium"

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
  eq(parsed.roles.implementer.model, "opencode-go/kimi-k3", "deeply nested table parsed")
  eq(parsed.roles.implementer.thinking, "max", "role thinking parsed")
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
thinking = "high"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "max"

[roles.reviewer]
model = "a/b"
thinking = "high"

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
thinking = "high"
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
thinking = "high"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "max"

[roles.reviewer]
model = "a/b"
thinking = "high"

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
thinking = "max"

[roles.reviewer]
model = "a/b"
thinking = "high"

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

  -- The conflict repair bound must be an integer inside 0–10.
  local function with_retries(value)
    return config.parse([[
[project]
repo = "/tmp/repo"
base_ref = "main"

[roles.qualifier]
model = "a/b"
thinking = "high"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "max"

[roles.reviewer]
model = "a/b"
thinking = "high"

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
thinking = "high"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "max"

[roles.reviewer]
model = "a/b"
thinking = "high"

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
thinking = "high"

[roles.analyst]
model = "a/b"
thinking = "low"

[roles.implementer]
model = "a/b"
thinking = "max"

[roles.reviewer]
model = "a/b"
thinking = "high"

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

  -- Team defaults come from a throwaway repository, never this checkout.
  local team_repo = test_dir("config-team")
  local team_dir = maki.fs.joinpath(team_repo, ".metronome")
  local team_path = maki.fs.joinpath(team_dir, "config.toml")
  maki.fs.mkdir(team_dir, { parents = true })
  local TEAM = VALID:gsub('repo = "/tmp/repo"[^\n]*\n', "", 1)
  TEAM = TEAM:gsub("max_parallel = 3\n", "max_parallel = 3\nmax_parallel_qualifiers = 2\n", 1)
  maki.fs.write(team_path, TEAM)
  local team, team_err = config.team_defaults(team_repo)
  eq(team_err, nil, "team config without project.repo is accepted")
  eq(team and team.repo, team_repo, "team defaults carry the derived absolute repo")
  eq(team and team.base_ref, "master", "team base_ref is preserved")
  eq(team and team.max_parallel, 3, "team max_parallel is preserved")
  eq(team and team.max_parallel_qualifiers, 2, "team max_parallel_qualifiers is preserved")
  eq(team and team.checks[1], "npm test", "team checks use the init answers shape")
  eq(team and team.auto_merge, true, "team auto_merge is preserved")
  eq(team and team.auto_deploy, false, "team auto_deploy default applies")
  eq(team and team.deploy_confirm, true, "team deploy_confirm default applies")
  eq(team and team.roles.implementer.thinking, "max", "team roles are preserved")
  eq(team and team.git.commit_style, "conventional", "team git defaults apply")
  eq(team and team.review.max_rounds, 4, "team review policy is preserved")
  eq(team and team.merge.max_conflict_retries, 1, "team merge policy is preserved")
  eq(team and team.deploy.plan_file, "deploy.md", "team deploy defaults apply")
  eq(team and team.quality.variants, 1, "team quality defaults apply")
  eq(team and team.limits.timeout_minutes, 30, "team limits defaults apply")

  local empty_repo = maki.fs.joinpath(team_repo, "empty")
  maki.fs.mkdir(empty_repo, { parents = true })
  local absent, absent_err = config.team_defaults(empty_repo)
  eq(absent, nil, "missing team config returns nil")
  eq(absent_err, nil, "missing team config returns no error")

  maki.fs.write(team_path, (TEAM:gsub("%[project%]\n", '[project]\nrepo = "relative/machine"\n', 1)))
  local owned, owned_err = config.team_defaults(team_repo)
  eq(owned, nil, "team config carrying project.repo is refused")
  local owned_text = table.concat(owned_err or {}, " | ")
  has(owned_text, "project.repo", "team repo refusal names the key")
  has(owned_text, "working directory", "team repo refusal explains the derived path")
  has(owned_text, team_path, "team repo refusal names the file")

  maki.fs.write(team_path, (TEAM:gsub('thinking = "max"', 'thinking = "ultra"', 1)))
  local invalid_team, invalid_err = config.team_defaults(team_repo)
  eq(invalid_team, nil, "invalid team thinking is refused")
  local invalid_text = table.concat(invalid_err or {}, " | ")
  has(invalid_text, "roles.implementer.thinking", "invalid team thinking names the field")
  has(invalid_text, team_path, "invalid team thinking names the file")

  -- Loading the shipped template through the real loader.
  local loaded, lerr = config.load(maki.fs.joinpath(cwd, "templates", "config.toml"))
  eq(lerr, nil, "shipped template loads")
  eq(loaded ~= nil and loaded.roles.implementer.thinking, "max", "template implementer thinking")
  eq(loaded ~= nil and loaded.limits.max_questions_per_round, 15, "template question limit")
  eq(loaded ~= nil and loaded.merge.max_conflict_retries, 2, "template conflict retry bound")
  eq(loaded ~= nil and loaded.review.gating_severities[2], "major", "template gating default applies")

  -- A missing file is reported, not raised.
  local nf, nferr = config.load(maki.fs.joinpath(cwd, "does-not-exist.toml"))
  eq(nf, nil, "missing file returns nil")
  eq(type(nferr), "table", "missing file returns problems")
  has(table.concat(nferr, " | "), "cannot read", "missing file explains itself")
end
