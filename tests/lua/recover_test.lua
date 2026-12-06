-- Tests for the failure the engine leaves in the annex (T-20261205-r3cv).
--
-- The Lua failure module is gone: `engine/src/recover.rs` types the failure,
-- parses any announced window and plans `next_attempt_at`. This test pins that
-- `engine.lua` reads those fields from the annex and never classifies the
-- message or computes a wait of its own.

return function()
  local engine = load_module("engine")
  local base = test_dir("recover")
  local state = maki.fs.joinpath(base, "state")
  local agents = maki.fs.joinpath(state, "agents")

  local function write_annex(task, record)
    maki.fs.write(maki.fs.joinpath(agents, task .. ".json"), maki.json.encode(record) .. "\n")
  end

  maki.fs.mkdir(agents, { parents = true })

  -- The engine's typed failure reaches the plugin as data: the cause is the
  -- closed name the engine wrote, the message is its progress line, and the
  -- deadline is the engine's own `next_attempt_at`.
  write_annex("T-20261205-a001", {
    task = "T-20261205-a001",
    role = "implementer",
    phase = "blocked",
    session = "metronome/T-20261205-a001",
    attempts = 2,
    failure = "quota",
    progress = "usage limit reached, resets in 3h 15m",
    next_attempt_at = 1765000000,
    started_at = 1764990000,
    updated_at = 1764990100,
  })
  local failure, annex = engine.failure("T-20261205-a001", { state_dir = state })
  eq(type(failure), "table", "the annex answers a failure: " .. tostring(failure))
  eq(failure.cause, "quota", "the cause is read, not classified")
  eq(failure.message, "usage limit reached, resets in 3h 15m", "the message is the annex's")
  eq(failure.next_attempt_at, 1765000000, "the deadline is the engine's")
  eq(failure.attempts, 2, "the attempt count is read")
  eq(failure.phase, "blocked", "the phase is read")
  eq(type(annex), "table", "the whole annex travels beside the failure")
  eq(annex.session, "metronome/T-20261205-a001", "the annex is untouched")

  -- A turn that succeeded carries no typed failure: the reader says so instead
  -- of inventing a cause from nothing.
  write_annex("T-20261205-a002", {
    task = "T-20261205-a002",
    role = "implementer",
    phase = "done",
    session = "metronome/T-20261205-a002",
    attempts = 1,
    started_at = 1764990000,
    updated_at = 1764990100,
  })
  local none, none_err = engine.failure("T-20261205-a002", { state_dir = state })
  eq(none, nil, "a done annex has no failure")
  has(none_err, "carries no typed failure", "the miss is named")

  -- A missing annex is a named miss, never a silent classification.
  local missing, missing_err = engine.failure("T-20261205-a003", { state_dir = state })
  eq(missing, nil, "an unknown task answers nothing")
  has(missing_err, "no annex", "the miss names the annex")

  -- Reading the annex needs a state dir: a view that guesses one would show a
  -- failure from another checkout.
  local nodir, nodir_err = engine.annex("T-20261205-a001")
  eq(nodir, nil, "no state dir answers nothing")
  has(nodir_err, "state dir", "the miss names the state dir")

  rmtree(base)
end
