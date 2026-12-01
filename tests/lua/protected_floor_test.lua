-- The verification harness is protected, the pipeline's own tests are not.
--
-- The contract, end to end: the shipped configuration resolves a set of
-- protected paths, and a diff touching the harness that judges the work is a
-- blocking finding *before* any model is called. `tests/lua/` stays writable,
-- because the pipeline writes its own T0 there on every task and a floor that
-- blocked it would stall the product.

return function()
  local config = load_module("config")
  local review = load_module("review")

  local cwd = maki.uv.cwd()
  local loaded, err = config.load(maki.fs.joinpath(cwd, "templates", "config.toml"))
  eq(err, nil, "the shipped template loads")
  local protected = loaded and loaded.review and loaded.review.protected_paths or {}

  local function blocks(path)
    return #review.protected_findings({ path }, protected) > 0
  end

  -- The harness that judges the work cannot be reached by the work.
  eq(blocks("tests/loss_verify.py"), true, "the loss verifier is protected")
  eq(blocks("tests/e2e/stress_assert.lua"), true, "the stress invariants are protected")
  eq(blocks("tools/lint-structure.py"), true, "the ratchet owner is protected")
  eq(blocks("AGENTS.md"), true, "the agent rules are protected")
  eq(blocks("deploy.md"), true, "the deploy plan is protected")

  -- The pipeline's own tests are not: it writes a red test first, every time.
  eq(blocks("tests/lua/config_test.lua"), false, "the Lua suite stays writable")
  eq(blocks("tests/validate.sh"), false, "a shell test stays writable")
  eq(blocks("maki/lua/metronome/merge.lua"), false, "product code stays writable")

  -- A project that empties the list still gets the harness back.
  local empty = config.parse([[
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
protected_paths = []
]])
  local resolved, resolved_err = config.validate(empty)
  eq(resolved_err, nil, "an empty protected_paths list still validates")
  local floor = resolved and resolved.review and resolved.review.protected_paths or {}
  eq(#review.protected_findings({ "tests/loss_verify.py" }, floor), 1,
    "the loss verifier is restored by the floor")
  eq(#review.protected_findings({ "tools/lint-structure.py" }, floor), 1,
    "the ratchet owner is restored by the floor")
  eq(#review.protected_findings({ "tests/lua/merge_test.lua" }, floor), 0,
    "the Lua suite is still writable with an empty list")
end
