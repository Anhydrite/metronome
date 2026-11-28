-- Tests for the red half of checks.write_report (T-20261128-0020).
--
-- A failing check is exactly the moment a report matters: the failure message
-- tells the operator to read `checks/<task>.json`, so that file must exist even
-- when the verdict is red. These tests run a real `sh` command that exits
-- non-zero and prints known lines, then prove the report on disk carries the
-- command, the exit code, the output and a one-line cause -- the same shape the
-- green report uses, with `ok=false`.

return function()
  local checks = load_module("checks")

  local base = test_dir("checks-report-failure")
  local work = maki.fs.joinpath(base, "work")
  maki.fs.mkdir(work, { parents = true })

  local FAIL_CMD = "printf 'known stdout\\n'; printf 'known stderr\\n' >&2; exit 7"

  -- A red verdict written through the single writer ---------------------------

  local red, rerr = checks.verify({
    checks = { FAIL_CMD },
    worktree = work,
    rollback = false,
  })
  eq(rerr, nil, "red verify has no error: " .. tostring(rerr))
  eq(red and red.ok, false, "red verify is not ok")
  eq(red and red.failed[1] and red.failed[1].code, 7, "red verify keeps exit code 7")

  local task_id = "T-20261128-red01"
  local now = "2026-11-28T00:00:00Z"
  local path, werr = checks.write_report(base, task_id, red, { now = now })
  eq(werr, nil, "red write_report has no error: " .. tostring(werr))

  local expected = maki.fs.joinpath(base, "checks", task_id .. ".json")
  eq(path, expected, "red report path is checks/<task>.json")
  eq(type(path), "string", "red write_report returns a path")
  eq(path:sub(1, 1), "/", "red report path is absolute")
  eq(maki.fs.read(path) ~= nil, true, "the red report exists at the returned path")

  local text = maki.fs.read(path)
  eq(type(text), "string", "red report file is readable")
  local decoded_ok, decoded = pcall(maki.json.decode, text)
  eq(decoded_ok, true, "red report is valid JSON")
  eq(decoded and decoded.ok, false, "red report records ok=false")
  eq(decoded and decoded.at, now, "red report honours the injected clock")
  eq(decoded and decoded.task_id, task_id, "red report records the task id")
  eq(decoded and decoded.ran, 1, "red report records how many checks ran")
  eq(decoded and type(decoded.results), "table", "red report embeds the results")
  eq(decoded and type(decoded.failed), "table", "red report embeds the failed entries")
  eq(decoded and #decoded.failed, 1, "red report has one failed entry")
  eq(decoded and decoded.path, path, "red report cites its own absolute path")

  local entry = decoded and decoded.results and decoded.results[1]
  eq(entry and entry.command, FAIL_CMD, "red report keeps the command verbatim")
  eq(entry and entry.code, 7, "red report keeps the non-zero exit code")
  has(entry and entry.stdout, "known stdout", "red report keeps the command stdout")
  has(entry and entry.stderr, "known stderr", "red report keeps the command stderr")

  eq(type(decoded and decoded.cause), "string", "red report has a cause string")
  eq(decoded and decoded.cause ~= "", true, "red report cause is not empty")
  eq(decoded and decoded.cause:find("\n", 1, true), nil, "red report cause is one line")
  has(decoded and decoded.cause, FAIL_CMD, "red report cause names the failing command")

  -- A result with no `ok` at all is a red verdict, and its error is the cause.

  local bare_id = "T-20261128-red02"
  local bare_path, berr = checks.write_report(base, bare_id,
    { error = "checks failed early", ran = 0, results = {} },
    { now = now })
  eq(berr, nil, "bare write_report has no error: " .. tostring(berr))
  eq(bare_path, maki.fs.joinpath(base, "checks", bare_id .. ".json"),
    "bare report path is checks/<task>.json")
  local bare_ok, bare = pcall(maki.json.decode, maki.fs.read(bare_path))
  eq(bare_ok, true, "bare report is valid JSON")
  eq(bare and bare.ok, false, "a result without ok is written as ok=false")
  eq(bare and bare.cause, "checks failed early", "a result error becomes the cause")
  eq(bare and bare.path, bare_path, "bare report cites its own absolute path")

  -- Failure to write is reported, and no report is left behind.

  local nil_path, nil_err = checks.write_report(nil, task_id, red, { now = now })
  eq(nil_path, nil, "write_report without a root returns nil")
  eq(nil_err, "write_report needs a root", "write_report says it needs a root")

  local blocked = maki.fs.joinpath(base, "blocked")
  maki.fs.mkdir(blocked, { parents = true })
  maki.fs.write(maki.fs.joinpath(blocked, "checks"), "not a directory\n")
  local blocked_path, blocked_err = checks.write_report(blocked, task_id, red, { now = now })
  eq(blocked_path, nil, "write_report with an unusable checks dir returns nil")
  eq(type(blocked_err), "string", "write_report explains the write failure")
  eq(maki.fs.read(maki.fs.joinpath(blocked, "checks", task_id .. ".json")), nil,
    "write_report leaves no report when it cannot write")

  local file_root = maki.fs.joinpath(base, "not-a-root")
  maki.fs.write(file_root, "file, not a directory\n")
  local file_path, file_err = checks.write_report(file_root, task_id, red, { now = now })
  eq(file_path, nil, "write_report with a file root returns nil")
  eq(type(file_err), "string", "write_report explains the unusable root")

  maki.fs.rm(base, { recursive = true })
end
