-- Tests for maki/lua/metronome/engine.lua.
--
-- The plugin asks the portable engine what is true; it never re-derives it. Every
-- case here drives a fake `metronome` script, so the command shape and the
-- parsing are proven without a Rust build: the binary argv, the JSON the board
-- answers, and the refusal a broken plan produces are all data this test writes.

return function()
  local engine = load_module("engine")
  local base = test_dir("engine")

  -- Legal note: the fake engine logs its argv, so a shape that silently reorders
  -- or drops a flag fails here instead of in a session at three in the morning.
  local log = maki.fs.joinpath(base, "engine.log")
  local fake = maki.fs.joinpath(base, "metronome")
  maki.fs.write(fake, table.concat({
    "#!/usr/bin/env bash",
    "printf '%s\\n' \"$*\" >> " .. string.format("%q", log),
    "case \"$1 $2\" in",
    "  'board --json')",
    "    printf '%s\\n' '{\"header\":\"plan: base master \\u00b7 2 task(s)\",\"rows\":[{\"task\":\"T-1\",\"title\":\"a task\",\"phase\":\"done\",\"elapsed_s\":5,\"tokens\":12,\"session\":\"metronome/T-1\"},{\"task\":\"T-2\",\"title\":\"another\",\"phase\":\"queued\",\"elapsed_s\":0,\"tokens\":0,\"session\":\"metronome/T-2\",\"waiting_on\":[\"T-1\"]}],\"notes\":[]}'",
    "    exit 0",
    "    ;;",
    "  'plan check')",
    "    if [ \"$3\" = \"broken.json\" ]; then",
    "      echo 'FAIL T-1 has no acceptance: a sheet a human must decide'",
    "      exit 1",
    "    fi",
    "    echo 'PASS 1 task(s), no blocking finding'",
    "    exit 0",
    "    ;;",
    "  'converge check')",
    "    if [ \"$4\" = \"T-drift\" ]; then",
    "      echo 'diverged changed=2 missing=0 unexpected=1 unchanged=0 optional=0'",
    "      echo 'convergence failed: changed outside the plan: engine/src/tick.rs'",
    "      exit 1",
    "    fi",
    "    echo 'converged changed=2 missing=0 unexpected=0 unchanged=0 optional=1'",
    "    exit 0",
    "    ;;",
    "  'config show')",
    "    echo 'config = ./.metronome/config.toml'",
    "    echo 'project.base_ref = master (./.metronome/config.toml)'",
    "    exit 0",
    "    ;;",
    "esac",
    "echo \"unexpected: $*\" >&2",
    "exit 2",
    "",
  }, "\n"))
  local function sh(args)
    local job = maki.fn.jobstart(args, { scope = "plugin" })
    local res = maki.fn.jobwait(job, 30000)
    return res and res.exit_code or -1, res and ((res.stdout or "") .. (res.stderr or "")) or "no result"
  end
  local chmod_code, chmod_out = sh({ "chmod", "+x", fake })
  eq(chmod_code, 0, "the fake engine is executable: " .. chmod_out:sub(1, 80))

  -- The binary a caller named wins, and nothing else is consulted.
  eq(engine.binary({ binary = "/opt/metronome" }), "/opt/metronome", "an explicit binary wins")

  -- A checkout that has been built answers with its own binary, before PATH is
  -- consulted: that is what a contributor has before installing anything.
  local checkout = maki.fs.joinpath(base, "checkout")
  maki.fs.mkdir(maki.fs.joinpath(checkout, "engine", "target", "debug"), { parents = true })
  local built = maki.fs.joinpath(checkout, "engine", "target", "debug", "metronome")
  maki.fs.write(built, "#!/bin/sh\nexit 0\n")
  eq(engine.binary({ cwd = checkout }), built, "a built checkout answers first")
  eq(engine.binary({ cwd = base }), "metronome", "otherwise the installed command is used")

  -- The board is the engine's answer, decoded -- not a second rendering of it.
  local board, board_err = engine.board({ binary = fake, plan = "p.json", state_dir = "s" })
  eq(board_err, nil, "the board reads: " .. tostring(board_err))
  eq(type(board), "table", "the board is a table")
  eq(board.rows[1].task, "T-1", "the first row is the first task")
  eq(board.rows[1].phase, "done", "a phase comes from the annex, untouched")
  eq(board.rows[2].waiting_on[1], "T-1", "a waiting task keeps its dependency")
  has(board.header, "base master", "the header names the base branch")

  local row, row_err = engine.row(board, "T-2")
  eq(row_err, nil, "a task on the board is found: " .. tostring(row_err))
  eq(row.phase, "queued", "the row is the one asked for")
  local missing, missing_err = engine.row(board, "T-404")
  eq(missing, nil, "an unknown task is not invented")
  has(missing_err, "no task T-404", "the miss names the task")

  local argv = maki.fs.read(log) or ""
  has(argv, "board --json --plan p.json --state-dir s", "the board command carries its flags")

  -- A refusal keeps the engine's own sentence: the finding is named there, and a
  -- paraphrase here would hide which sheet is broken.
  local checked, check_err = engine.plan_check({ binary = fake, plan = "ok.json" })
  eq(check_err, nil, "a sound plan passes: " .. tostring(check_err))
  has(checked, "no blocking finding", "the engine's own line is returned")
  local refused, refused_err = engine.plan_check({ binary = fake, plan = "broken.json" })
  eq(refused, nil, "a broken plan is refused")
  has(refused_err, "T-1 has no acceptance", "the refusal names the sheet and the finding")

  -- The configuration shows where every setting came from, so the view can say
  -- "this came from the checkout" without reading the file itself.
  local settings, config_err = engine.config({ binary = fake, cwd = base })
  eq(config_err, nil, "the configuration reads: " .. tostring(config_err))
  eq(settings["project.base_ref"].value, "master", "the base branch is read")
  eq(settings["project.base_ref"].source, "./.metronome/config.toml", "the source is kept")

  -- The convergence is a verdict, not a failure: a divergence answers a table
  -- with `ok = false` and the reason the engine printed, so the panel can show it
  -- without re-deriving anything.
  local met, met_err = engine.converge("T-1", { binary = fake, repo = ".", base_ref = "main" })
  eq(met_err, nil, "a converged task answers: " .. tostring(met_err))
  eq(met.ok, true, "the verdict is the engine's word")
  eq(met.changed, 2, "the counts are read")
  eq(met.optional, 1, "an allowed file is counted")
  local drifted, drift_err = engine.converge("T-drift", { binary = fake, repo = "." })
  eq(drift_err, nil, "a divergence is not a read failure")
  eq(drifted.ok, false, "a diverged task says so")
  eq(drifted.unexpected, 1, "the unexpected count is read")
  has(drifted.reason, "changed outside the plan: engine/src/tick.rs",
    "the engine's sentence is kept, file and all")

  -- A binary that does not exist is a named failure, never a silent nil.
  local dead, dead_err = engine.board({ binary = maki.fs.joinpath(base, "absent") })
  eq(dead, nil, "a missing binary answers nothing")
  has(dead_err, "cannot start", "the failure names the start")

  rmtree(base)
end
