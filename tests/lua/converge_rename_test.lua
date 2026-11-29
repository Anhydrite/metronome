-- Tests for the convergence rename/deletion diagnosis (T-20261128-0004).
--
-- A semantically present change -- a rename, a move onto another path -- must
-- not be reported as a hollow "declared file was not changed". The diff is read
-- with rename detection, the observed status/paths are quoted, and the repair
-- prompt hands that fact to the implementer. The binding answer to q1 is
-- stricter than "ignore renames": a declared path must be accounted for, so a
-- move is only fine when both the old and the new path are declared; a declared
-- path moved away or deleted on its own still blocks, with a message that names
-- the move. Everything here runs real git against a throwaway repository.

return function()
  local converge = load_module("converge")
  local git = load_module("git")

  local base = test_dir("converge-rename")

  local repo = maki.fs.joinpath(base, "repo")

  local function sh(args, cwd)
    local job = maki.fn.jobstart(args, { cwd = cwd, scope = "plugin" })
    local res = maki.fn.jobwait(job, 30000)
    return res and res.exit_code or -1, res and (res.stdout .. res.stderr) or "no result"
  end

  local function write_file(worktree, rel, text)
    local dir = rel:match("^(.*)/[^/]+$")
    if dir then
      maki.fs.mkdir(maki.fs.joinpath(worktree, dir), { parents = true })
    end
    maki.fs.write(maki.fs.joinpath(worktree, rel), text or "content\n")
  end

  -- A throwaway repository whose main branch already holds docs/old.md, so a
  -- branch can rename a file git has a real base to compare against.
  maki.fs.mkdir(repo, { parents = true })
  local code, out = sh({ "git", "init", "-b", "main" }, repo)
  eq(code, 0, "repo created: " .. out:sub(1, 80))
  sh({ "git", "config", "user.email", "test@example.com" }, repo)
  sh({ "git", "config", "user.name", "Test" }, repo)
  write_file(repo, "README.md", "# throwaway\n")
  write_file(repo, "docs/old.md", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n")
  sh({ "git", "add", "-A" }, repo)
  code, out = sh({ "git", "commit", "-m", "chore: init" }, repo)
  eq(code, 0, "initial commit: " .. out:sub(1, 80))

  local seeded = 0
  local function new_worktree()
    seeded = seeded + 1
    local id = string.format("T-20261128-rn%02d", seeded)
    local worktree = maki.fs.joinpath(base, "wt-" .. id)
    local added, aerr = git.worktree_add(repo, worktree, "metronome/" .. id, "main")
    eq(aerr, nil, id .. ": worktree created: " .. tostring(aerr))
    return worktree, id
  end

  -- Commit a rename of docs/old.md -> docs/new.md on the branch.
  local function rename_commit(worktree)
    local moved, mout = sh({ "git", "mv", "docs/old.md", "docs/new.md" }, worktree)
    eq(moved, 0, "git mv works: " .. mout:sub(1, 120))
    local sha, cerr = git.commit(worktree, "refactor(docs): rename old to new")
    eq(cerr, nil, "rename committed: " .. tostring(cerr))
    eq(type(sha), "string", "rename commit returns a sha")
  end

  local function find_rename(records)
    for _, record in ipairs(records or {}) do
      if tostring(record.status):sub(1, 1) == "R" then
        return record
      end
    end
    return nil
  end

  local function contains(list, value)
    for _, item in ipairs(list or {}) do
      if item == value then
        return true
      end
    end
    return false
  end

  -- git.changed_files: flat list contract plus rename pairs -------------------

  local wt_flat = new_worktree()
  rename_commit(wt_flat)

  local files, ferr, records = git.changed_files(wt_flat, "main", { three_dot = true })
  eq(ferr, nil, "changed_files has no error: " .. tostring(ferr))
  eq(contains(files, "docs/new.md"), true, "flat list names the rename destination")
  eq(contains(files, "docs/old.md"), true, "flat list names the rename source too")
  eq(contains(files, "README.md"), false, "untouched files stay out of the flat list")

  local rename = find_rename(records)
  eq(type(rename), "table", "records expose the rename")
  eq(rename and rename.from, "docs/old.md", "rename records the source")
  eq(rename and rename.to, "docs/new.md", "rename records the destination")
  eq(rename and tostring(rename.status):sub(1, 1), "R", "rename status is an R")

  -- analyze: both ends declared is a complete move ---------------------------

  local both = converge.analyze(
    { id = "T-both", files = { "docs/old.md", "docs/new.md" } },
    wt_flat, "main", { git = git }
  )
  eq(both and both.ok, true, "a move declared on both sides converges: " .. tostring(both and both.error))
  eq(both and #both.findings, 0, "a fully declared move has no findings")
  eq(both and contains(both.comparison.touched, "docs/new.md"), true,
    "the destination counts as touched")
  eq(both and type(both.comparison.observed["docs/new.md"]), "string",
    "the comparison records the observed rename entry")

  -- analyze: the old path alone is a loss, quoted as a move ------------------

  local moved = converge.analyze(
    { id = "T-moved", files = { "docs/old.md" } },
    wt_flat, "main", { git = git }
  )
  eq(moved and moved.ok, false, "a declared path moved away blocks")
  eq(moved and #moved.findings, 1, "exactly one finding for the moved path")
  local moved_finding = moved and moved.findings[1] or {}
  eq(moved_finding.rule, "moved_file", "the finding is a dedicated move, not a hollow missing")
  has(moved_finding.message, "docs/old.md", "the move message names the declared path")
  has(moved_finding.message, "docs/new.md", "the move message names the destination")
  has(moved_finding.message, "R", "the move message quotes the status letter")
  has(moved_finding.message, " -> ", "the move message quotes the source-destination pair")
  eq(moved and contains(moved.comparison.missing, "docs/old.md"), true,
    "the moved path is listed as missing")

  local moved_prompt = converge.prompt({ id = "T-moved" }, "sheet", moved, {})
  has(moved_prompt, "docs/old.md -> docs/new.md", "the prompt quotes the observed rename")
  has(moved_prompt, "R", "the prompt quotes the rename status")

  -- analyze: a genuine deletion still blocks --------------------------------

  local wt_del = new_worktree()
  local rm_code, rm_out = sh({ "git", "rm", "docs/old.md" }, wt_del)
  eq(rm_code, 0, "git rm works: " .. rm_out:sub(1, 120))
  local del_sha, del_err = git.commit(wt_del, "chore(docs): delete old")
  eq(del_err, nil, "deletion committed: " .. tostring(del_err))
  eq(type(del_sha), "string", "deletion commit returns a sha")

  local deleted = converge.analyze(
    { id = "T-deleted", files = { "docs/old.md" } },
    wt_del, "main", { git = git }
  )
  eq(deleted and deleted.ok, false, "a genuine deletion of a declared file blocks")
  local del_finding = deleted and deleted.findings[1] or {}
  eq(del_finding.rule, "deleted_file", "the finding is a dedicated deletion")
  has(del_finding.message, "docs/old.md", "the deletion message names the file")
  has(del_finding.message, "D", "the deletion message quotes the status letter")

  -- analyze: a content move onto a declared path is not a missing change -----

  local onto = converge.analyze(
    { id = "T-onto", files = { "docs/new.md" } },
    wt_flat, "main", { git = git }
  )
  eq(onto and onto.ok, false, "an undeclared source still makes the move block")
  local saw_missing_new = false
  for _, finding in ipairs(onto and onto.findings or {}) do
    if finding.rule == "missing_file" and finding.file == "docs/new.md" then
      saw_missing_new = true
    end
  end
  eq(saw_missing_new, false, "the declared destination is not reported missing")
  eq(onto and contains(onto.comparison.touched, "docs/new.md"), true,
    "a content move onto the declared path counts as a touch")

  -- analyze: a really unchanged declared file keeps the plain message --------

  local missing = converge.analyze(
    { id = "T-missing", files = { "docs/old.md", "docs/absent.md" } },
    wt_flat, "main", { git = git }
  )
  eq(missing and missing.ok, false, "an absent declared file blocks")
  local absent = nil
  for _, finding in ipairs(missing and missing.findings or {}) do
    if finding.file == "docs/absent.md" then
      absent = finding
    end
  end
  eq(absent and absent.rule, "missing_file", "an absent file is a plain missing_file")
  eq(absent and absent.message,
    "declared file docs/absent.md was not changed; if the task requires it to stay unchanged, move it to unchanged_files; otherwise change it",
    "the missing message names the file and its resolution")

  -- run: the observed move reaches the implementer turn ---------------------

  local wt_run = new_worktree()
  rename_commit(wt_run)
  local task_run = { id = "T-run-move", title = "Undo the move", files = { "docs/old.md" } }
  local seen = nil
  local result, rerr = converge.run({
    task = task_run,
    worktree = wt_run,
    base = "main",
    git = git,
    sheet = "# sheet\n\n- Files: docs/old.md\n",
    runner = function(request)
      seen = request
      -- The implementer repairs from the quoted move: keep a real change on the
      -- declared path and drop the undeclared destination.
      write_file(wt_run, "docs/old.md", "one\ntwo\nthree\nfour\nfive\nsix\nseven\nNINE\n")
      maki.fs.rm(maki.fs.joinpath(wt_run, "docs/new.md"))
      return { ok = true }
    end,
  })
  eq(rerr, nil, "a repairing run has no error: " .. tostring(rerr))
  eq(result and result.ok, true, "the repair converges: " .. tostring(result and result.error))
  eq(type(seen), "table", "the runner was called")
  eq(seen and seen.role, "implementer", "the repair turn is the implementer")
  has(seen and seen.prompt, "docs/old.md -> docs/new.md",
    "the repair prompt carries the observed move")
  eq(seen and type(seen.findings), "table", "the repair turn receives the structured findings")
  eq(seen and seen.findings[1] and seen.findings[1].rule, "moved_file",
    "the repair turn receives the move finding")

  maki.fs.rm(base, { recursive = true })
end
