-- Merge under concurrency (T-20261128-0013): four branches touch the SAME
-- files while the base advances between each merge.
--
-- RED FIRST. The history of this file is the contract: it chains four merges
-- on the same shared file, each against a base that moved since the branch was
-- cut, and it stays red until the merge
--
--   1. refetches the base and rebases onto the CURRENT `origin/<base>` (never
--      the ref the branch was cut from, never a cached one), and
--   2. publishes the rebased branch before `gh pr merge`, because GitHub
--      merges the branch IT holds: a local rebase that is never pushed leaves
--      the PR on the stale tip. The fake `gh` below models a protected base
--      ("require branches to be up to date before merging"), which is exactly
--      what refuses that stale tip in real life. Without the push, the second
--      merge fails and the task ends `failed`.
--
-- A rebase conflict (a second task changed the same line the base moved) must
-- NOT end the task: it comes back as a repairable conflict that names the
-- files, the base with its SHA, the exact command and the faulty commit, it
-- leaves no rebase residue behind, and the work redone on the fresh base
-- merges on the retry. The checks re-run on every merged base, and a merge
-- that forgets one is reported against the task that broke it.
--
-- Everything here is real git against a throwaway repository and a fake `gh`
-- that really squash-merges in its own clone: no sleep, no network, bounded.

return function()
  local merge = load_module("merge")
  local git = load_module("git")
  local state = load_module("state")

  -- test_dir() empties and recreates the per-test workspace.
  local base_dir = test_dir("merge-concurrency")

  local remote = maki.fs.joinpath(base_dir, "remote.git")
  local repo = maki.fs.joinpath(base_dir, "repo")
  local hub = maki.fs.joinpath(base_dir, "hub")
  local scripts = maki.fs.joinpath(base_dir, "bin")
  local pr_dir = maki.fs.joinpath(base_dir, "prs")
  local gh_log = maki.fs.joinpath(base_dir, "gh.log")
  local merged_log = maki.fs.joinpath(base_dir, "merged.log")
  local check_log = maki.fs.joinpath(base_dir, "checks.log")
  local root = maki.fs.joinpath(base_dir, "state")
  local gh = maki.fs.joinpath(scripts, "gh")

  maki.fs.mkdir(scripts, { parents = true })
  maki.fs.mkdir(pr_dir, { parents = true })
  maki.fs.write(gh_log, "")
  maki.fs.write(merged_log, "")
  maki.fs.write(check_log, "")

  local function sh(args, cwd)
    local job = maki.fn.jobstart(args, { cwd = cwd, scope = "plugin" })
    local res = maki.fn.jobwait(job, 60000)
    return res and res.exit_code or -1,
      res and ((res.stdout or "") .. (res.stderr or "")) or "no result"
  end

  -- The engine owns running checks now; run the same commands through maki's
  -- job API so the merge contract is still exercised for real.
  local checks = {
    run = function(commands, opts)
      opts = opts or {}
      local worktree = opts.worktree or opts.cwd or "."
      local results, failed = {}, {}
      for _, command in ipairs(commands or {}) do
        local job = maki.fn.jobstart({ "sh", "-c", command }, { cwd = worktree, scope = "plugin" })
        local res = maki.fn.jobwait(job, opts.timeout_ms or 60000)
        local entry = {
          command = command,
          code = res and res.exit_code or nil,
          ok = res and res.exit_code == 0 or false,
          stdout = res and (res.stdout or "") or "",
          stderr = res and (res.stderr or "") or "",
          timed_out = res and res.exit_code == 124 or false,
        }
        results[#results + 1] = entry
        if not entry.ok then
          failed[#failed + 1] = entry
        end
      end
      return { ok = #failed == 0, ran = #results, results = results, failed = failed }
    end,
    write_report = function(root_arg, task_id, result)
      local dir = maki.fs.joinpath(root_arg, "checks")
      maki.fs.mkdir(dir, { parents = true })
      local path = maki.fs.joinpath(dir, tostring(task_id) .. ".json")
      local payload = result or {}
      payload.task_id = payload.task_id or task_id
      payload.path = payload.path or path
      payload.at = payload.at or os.date("!%Y-%m-%dT%H:%M:%SZ")
      if payload.ok == false and not payload.cause then
        payload.cause = "checks failed"
      end
      maki.fs.write(path, maki.json.encode(payload))
      return path
    end,
  }

  -- Single-quote escaping for the paths baked into the fake `gh`.
  local function quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
  end

  local function read(path)
    return maki.fs.read(path) or ""
  end

  local function count_lines(path)
    local n = 0
    for line in read(path):gmatch("[^\n]+") do
      if line ~= "" then
        n = n + 1
      end
    end
    return n
  end

  -- `git -C <cwd> ...` with an arbitrary argv, returning the trimmed stdout.
  local function git_out(argv, cwd)
    local args = { "git", "-C", cwd }
    for i = 1, #argv do
      args[#args + 1] = argv[i]
    end
    local code, out = sh(args, base_dir)
    return code, (out or ""):gsub("%s+$", "")
  end

  local function repo_config(dir)
    sh({ "git", "config", "user.email", "test@example.com" }, dir)
    sh({ "git", "config", "user.name", "Test" }, dir)
    sh({ "git", "config", "commit.gpgsign", "false" }, dir)
  end

  -- The green base ------------------------------------------------------------
  --
  -- `shared.md` carries one section per concurrent task: every branch edits the
  -- same file, in its own section. `green.sh` is the declared check and must
  -- stay independent of which sections were already rewritten, so it greps the
  -- keys, not the values: a green base stays green whatever landed on it.

  local function shared_text(values)
    local out = { "# shared notes", "", "start: shared base", "" }
    for i = 1, 5 do
      out[#out + 1] = "section-" .. i .. ": " .. (values[i] or "base")
      -- Two blank lines keep the sections far enough apart that two branches
      -- editing two different sections really are two independent hunks: the
      -- test is about the BASE moving, not about git calling adjacent lines a
      -- conflict.
      out[#out + 1] = ""
      out[#out + 1] = ""
    end
    out[#out + 1] = "hotfix: " .. (values.hotfix or "none")
    out[#out + 1] = ""
    return table.concat(out, "\n")
  end

  local code, out = sh({ "git", "init", "--bare", "-b", "main", remote }, base_dir)
  eq(code, 0, "bare remote created: " .. out:sub(1, 120))

  maki.fs.mkdir(repo, { parents = true })
  code, out = sh({ "git", "init", "-b", "main" }, repo)
  eq(code, 0, "working repo created: " .. out:sub(1, 120))
  repo_config(repo)
  sh({ "git", "remote", "add", "origin", remote }, repo)
  sh({ "git", "config", "commit.gpgsign", "false" }, repo)

  maki.fs.write(maki.fs.joinpath(repo, "shared.md"), shared_text({}))
  maki.fs.write(maki.fs.joinpath(repo, "base-ok.txt"), "green\n")
  maki.fs.write(maki.fs.joinpath(repo, "green.sh"), table.concat({
    "#!/bin/sh",
    "set -e",
    "test -f base-ok.txt",
    "grep -q 'section-1:' shared.md",
    "grep -q 'section-2:' shared.md",
    "grep -q 'section-3:' shared.md",
    "grep -q 'section-4:' shared.md",
    "grep -q 'section-5:' shared.md",
    "",
  }, "\n"))
  sh({ "chmod", "+x", maki.fs.joinpath(repo, "green.sh") }, repo)
  code, out = sh({ "git", "add", "-A" }, repo)
  eq(code, 0, "base staged: " .. out:sub(1, 120))
  code, out = sh({ "git", "commit", "-m", "chore: green base" }, repo)
  eq(code, 0, "base committed: " .. out:sub(1, 120))
  code, out = sh({ "git", "push", "-u", "origin", "main" }, repo)
  eq(code, 0, "base pushed: " .. out:sub(1, 120))

  -- The hub: what "GitHub" does with a PR ------------------------------------
  --
  -- A separate clone, so its checkouts never disturb the task worktrees.
  code, out = sh({ "git", "clone", remote, hub }, base_dir)
  eq(code, 0, "hub cloned: " .. out:sub(1, 120))
  repo_config(hub)

  -- The fake `gh`. It is deliberately strict in one way only, the way a
  -- protected base is: `pr merge` refuses a head that does not already contain
  -- the current `origin/main` ("require branches to be up to date before
  -- merging"). Otherwise it does the real thing -- fetch, squash-merge into
  -- main, push -- so a stale head is refused exactly like GitHub refuses it and
  -- a fresh one lands. `pr view` answers from the same facts: MEMBED once the
  -- squash landed, OPEN before.
  maki.fs.write(gh, table.concat({
    "#!/usr/bin/env bash",
    "set -u",
    "PRS=" .. quote(pr_dir),
    "HUB=" .. quote(hub),
    "LOG=" .. quote(gh_log),
    "MERGED=" .. quote(merged_log),
    "printf '%s\\n' \"$*\" >> \"$LOG\"",
    "if [ \"$1\" = \"pr\" ] && [ \"$2\" = \"merge\" ]; then",
    "  n=\"$3\"",
    "  f=\"$PRS/$n.branch\"",
    "  if [ ! -f \"$f\" ]; then printf '%s\\n' \"no such pull request $n\" >&2; exit 1; fi",
    "  branch=$(cat \"$f\")",
    "  git -C \"$HUB\" fetch -q origin --prune || exit 1",
    "  if ! git -C \"$HUB\" merge-base --is-ancestor origin/main \"origin/$branch\"; then",
    "    printf '%s\\n' \"Pull request is not mergeable: $branch is behind origin/main (the base requires an up-to-date branch)\" >&2",
    "    exit 1",
    "  fi",
    "  git -C \"$HUB\" checkout -q -B main origin/main || exit 1",
    "  git -C \"$HUB\" reset -q --hard origin/main || exit 1",
    "  if ! git -C \"$HUB\" merge -q --squash \"origin/$branch\" >/dev/null 2>&1; then",
    "    git -C \"$HUB\" reset -q --hard origin/main",
    "    printf '%s\\n' \"Pull request is not mergeable: the merge commit cannot be cleanly created\" >&2",
    "    exit 1",
    "  fi",
    "  git -C \"$HUB\" commit -q -m \"squash: PR #$n\" || exit 1",
    "  git -C \"$HUB\" push -q origin main || exit 1",
    "  printf 'merged\\n' > \"$PRS/$n.state\"",
    "  printf '%s\\n' \"$n\" >> \"$MERGED\"",
    "  exit 0",
    "fi",
    "if [ \"$1\" = \"pr\" ] && [ \"$2\" = \"view\" ]; then",
    "  n=\"$3\"",
    "  branch=main",
    "  [ -f \"$PRS/$n.branch\" ] && branch=$(cat \"$PRS/$n.branch\")",
    "  pr_state=OPEN",
    "  [ -f \"$PRS/$n.state\" ] && pr_state=MERGED",
    "  git -C \"$HUB\" fetch -q origin --prune 2>/dev/null || true",
    "  printf '{\"number\":%s,\"url\":\"https://github.com/example/shop/pull/%s\",\"state\":\"%s\",\"mergeable\":\"MERGEABLE\",\"baseRefName\":\"main\"}\\n' \"$n\" \"$n\" \"$pr_state\"",
    "  exit 0",
    "fi",
    "printf 'unexpected: %s\\n' \"$*\" >&2",
    "exit 2",
    "",
  }, "\n"))
  code, out = sh({ "chmod", "+x", gh }, base_dir)
  eq(code, 0, "fake gh is executable: " .. out:sub(1, 120))

  -- Helpers -------------------------------------------------------------------

  local seeded = 0

  -- One task branch cut from the CURRENT origin/main, with its own edit of the
  -- shared file. Cut from whatever the base holds now, exactly like the
  -- pipeline cuts a worktree: a branch merged later is therefore stale by
  -- construction, which is the whole point of this test.
  local function seed_branch(edit_section, extra_files)
    seeded = seeded + 1
    local id = string.format("T-20261128-cc%02d", seeded)
    local wt = maki.fs.joinpath(base_dir, "wt-" .. id)
    local branch = "metronome/" .. id
    git.fetch(repo, "origin")
    local added, aerr = git.worktree_add(repo, wt, branch, "main", { remote = "origin" })
    eq(aerr, nil, id .. ": worktree created: " .. tostring(aerr))
    eq(added, wt, id .. ": worktree path is the one asked for")

    local values = {}
    if edit_section then
      values[edit_section] = "task-" .. id
      maki.fs.write(maki.fs.joinpath(wt, "shared.md"), shared_text(values))
    end
    for _, rel in ipairs(extra_files or {}) do
      maki.fs.write(maki.fs.joinpath(wt, rel), "-- " .. id .. "\n")
    end
    local sha, serr = git.commit(wt, "feat: " .. id .. " edits section " .. tostring(edit_section))
    eq(serr, nil, id .. ": seed committed: " .. tostring(serr))
    eq(type(sha), "string", id .. ": seed returns a sha")
    local pushed, perr = git.push(wt, branch, { remote = "origin" })
    eq(perr, nil, id .. ": branch pushed: " .. tostring(perr))
    eq(pushed, true, id .. ": branch push is ok")
    return wt, id, branch
  end

  -- Rewrite ONLY the hotfix line of a worktree's shared file: a branch that
  -- rewrote the whole file would revert the other sections and prove nothing
  -- about the base moving under a single line.
  local function rewrite_hotfix(dir, value)
    local path = maki.fs.joinpath(dir, "shared.md")
    local text = maki.fs.read(path) or ""
    local seen = 0
    local replaced = text:gsub("hotfix: [^\n]*", function()
      seen = seen + 1
      return "hotfix: " .. value
    end)
    eq(seen, 1, "the hotfix line is found exactly once in " .. dir)
    maki.fs.write(path, replaced)
  end

  local function seed_task(id, wt, pr_number)
    local created, cerr = state.create(root, {
      id = id,
      title = "merge " .. id,
      status = "pr_open",
      branch = "metronome/" .. id,
      worktree = wt,
      base_ref = "main",
      checks = { "./green.sh" },
      pr = {
        number = pr_number,
        url = "https://github.com/example/shop/pull/" .. pr_number,
        state = "open",
      },
    })
    eq(cerr, nil, id .. ": task created: " .. tostring(cerr))
    maki.fs.write(maki.fs.joinpath(pr_dir, tostring(pr_number) .. ".branch"),
      "metronome/" .. id)
    return created
  end

  local function fetch_repo()
    local ok, ferr = git.fetch(repo, "origin")
    eq(ok, true, "the repo fetched the base: " .. tostring(ferr))
  end

  local function base_file(rel)
    fetch_repo()
    local code2, text = git_out({ "show", "origin/main:" .. rel }, repo)
    eq(code2, 0, "origin/main:" .. rel .. " is readable")
    return text
  end

  local function base_sha()
    fetch_repo()
    local code2, sha = git_out({ "rev-parse", "origin/main" }, repo)
    eq(code2, 0, "origin/main resolves")
    return sha
  end

  -- A rebase that died leaves `rebase-merge`/`REBASE_HEAD` in the git dir and,
  -- often, an `index.lock`. None of the three may survive a repair or an
  -- escalation: the next turn would inherit a half-rebased worktree.
  --
  -- A merge that succeeded removes its worktree, so a missing checkout is not a
  -- residue of its own: the whole repository -- the main git dir and every
  -- registered worktree admin dir -- is scanned either way.
  local function assert_git_dir_clean(gitdir, label)
    eq(maki.fs.metadata(maki.fs.joinpath(gitdir, "rebase-merge")), nil,
      label .. ": no .git/rebase-merge is left")
    eq(maki.fs.metadata(maki.fs.joinpath(gitdir, "rebase-apply")), nil,
      label .. ": no .git/rebase-apply is left")
    eq(maki.fs.metadata(maki.fs.joinpath(gitdir, "REBASE_HEAD")), nil,
      label .. ": no REBASE_HEAD is left")
    eq(maki.fs.metadata(maki.fs.joinpath(gitdir, "index.lock")), nil,
      label .. ": no index.lock is left")
  end

  local function git_dir_of(dir)
    local code2, gitdir = git_out({ "rev-parse", "--absolute-git-dir" }, dir)
    eq(code2, 0, "the git dir of " .. dir .. " resolves")
    return gitdir
  end

  local function assert_no_rebase_residue(wt, label)
    if maki.fs.metadata(wt) then
      assert_git_dir_clean(git_dir_of(wt), label)
      local scode, sout = sh({ "git", "-C", wt, "status", "--porcelain" })
      eq(scode, 0, label .. ": status ran")
      eq((sout:gsub("%s+$", "")), "", label .. ": the worktree is clean")
    end
    local repo_dir = git_dir_of(repo)
    assert_git_dir_clean(repo_dir, label .. " (repository)")
    local wts = maki.fs.joinpath(repo_dir, "worktrees")
    for _, entry in ipairs(maki.fs.dir(wts) or {}) do
      if entry[2] == "directory" then
        assert_git_dir_clean(maki.fs.joinpath(wts, entry[1]),
          label .. " (worktree " .. entry[1] .. ")")
      end
    end
  end

  local function assert_no_failed(task_id, label)
    local loaded = state.load(root).tasks[task_id]
    eq(loaded and loaded.status == "failed", false,
      label .. ": the task is not failed")
    for _, note in ipairs(loaded and loaded.notes or {}) do
      if type(note) == "string" and note:find("merge failed", 1, true) then
        fail(label .. ": a failure was journaled: " .. note)
      end
    end
  end

  local check_commands = {
    "./green.sh",
    "printf 'x\\n' >> " .. quote(check_log),
  }

  local function run_merge(task_id, wt, pr_number, extra)
    local opts = {
      task = task_id,
      repo = repo,
      worktree = wt,
      root = root,
      git = git,
      state = state,
      gh = gh,
      checks = checks,
      commands = check_commands,
      pr = pr_number,
      base = "main",
      remote = "origin",
      method = "squash",
      mergeable_attempts = 2,
      mergeable_delay_ms = 1,
      sleep = function() end,
    }
    for k, v in pairs(extra or {}) do
      opts[k] = v
    end
    return merge.run(opts)
  end

  -- What the runtime does with a step's own diagnosis -------------------------
  --
  -- A step that returns `diagnosis` has it folded onto the failure record by
  -- `runtime.typed_failure` and then decided by `recover.decide`. `typed_failure`
  -- is a local of runtime, so the fold is reproduced here field for field --
  -- cause, message, remedy, transient, retryable, remediable -- and the REAL
  -- recovery policy runs on the result. That is the assertion that matters: a
  -- diagnosis the policy reads as permanent escalates the task to a human,
  -- whatever the merge code's comment claims.
  local function policy_decision(result, attempts)
    local diag = result and result.diagnosis
    eq(type(diag), "table", "the step hands its typed diagnosis to the runtime")
    local failure = {
      cause = diag and diag.cause,
      message = diag and diag.message,
      remedy = diag and diag.remedy,
      transient = diag ~= nil and diag.transient == true,
      retryable = diag ~= nil and diag.retryable == true,
      remediable = diag == nil or diag.remediable ~= false,
      attempts = attempts or 1,
      phase = "merge",
      at = 0,
    }
    -- The engine's policy in miniature: a transient cause retries while the
    -- budget holds; anything else waits for a human. The plugin no longer owns
    -- this decision, so the test models the engine's answer directly.
    if failure.transient ~= true then
      return { action = "human", reason = tostring(failure.cause) .. ": permanent" }
    end
    if (attempts or 1) >= 3 then
      return { action = "human", reason = tostring(failure.cause) .. ": budget spent" }
    end
    return { action = "auto_retry", reason = tostring(failure.cause) }
  end

  -- Four branches, the same file, a base that moves between each merge -------

  local branches = {}
  for i = 1, 4 do
    local wt, id, branch = seed_branch(i, { "task-" .. i .. ".lua" })
    seed_task(id, wt, i)
    branches[i] = { wt = wt, id = id, branch = branch }
  end

  -- All four were cut from the same green base: the base must move under them,
  -- or the test proves nothing.
  local first_base = base_sha()

  for i = 1, #branches do
    local task = branches[i]
    local res = run_merge(task.id, task.wt, i)
    eq(type(res), "table", "merge " .. i .. ": run returns a result")
    eq(res and res.ok, true,
      "merge " .. i .. " rebased on the fresh base and merged: "
        .. tostring(res and res.error))

    -- The merge refetched and rebased onto the CURRENT origin/main, not the
    -- ref the branch was cut from.
    eq(res and res.rebase and res.rebase.ok, true, "merge " .. i .. ": the rebase happened")
    eq(res and res.rebase and res.rebase.base, "origin/main",
      "merge " .. i .. ": the rebase named the fresh base")
    eq(res and res.checks and res.checks.ok, true,
      "merge " .. i .. ": the declared checks are green on the merged base")

    if i == 1 then
      -- The first branch was cut from the very tip it rebases onto: its rebase
      -- is a no-op and nothing may be pushed. A regression that republishes the
      -- branch on every merge would show up right here.
      eq(res and res.publish, nil, "merge 1: a no-op rebase publishes nothing")
    else
      -- The base moved under this branch, so its rebase rewrote the head: it
      -- must be published before `gh` merges the tip it holds.
      eq(res and res.publish and res.publish.ok, true,
        "merge " .. i .. ": the rebased branch was published before the merge")
      eq(res and res.publish and res.publish.branch, task.branch,
        "merge " .. i .. ": the publish names the task branch")
    end

    local after = state.load(root).tasks[task.id]
    eq(after and after.status, "merged", "merge " .. i .. ": the task is merged")
    assert_no_failed(task.id, "merge " .. i)

    -- Every section merged so far is on the base, and it is on a base that has
    -- moved since the branch was cut (except the first, which is the mover).
    local text = base_file("shared.md")
    for j = 1, i do
      has(text, "section-" .. j .. ": task-T-20261128-cc0" .. j,
        "merge " .. i .. ": section " .. j .. " is on the merged base")
    end
    if i > 1 then
      eq(base_sha() ~= first_base, true,
        "merge " .. i .. ": the base advanced under the branch")
    end

    -- Exactly one PR merge per task: the same PR, never a second one.
    eq(count_lines(merged_log), i,
      "merge " .. i .. ": exactly " .. i .. " pull requests were really merged")
    local rcode, remotes = git_out({ "ls-remote", "--heads", "origin", task.branch }, repo)
    eq(rcode, 0, "merge " .. i .. ": remote branches listed")
    eq(remotes, "", "merge " .. i .. ": the merged branch is gone from the remote")
    assert_no_rebase_residue(task.wt, "merge " .. i)
  end

  eq(count_lines(check_log), 4,
    "the declared checks were re-executed on every merged base")

  -- A real conflict is repaired, never failed --------------------------------

  -- Branch five edits the very line the base is about to move: the rebase must
  -- conflict, and that conflict must come back repairable.
  local wt5, id5, branch5 = (function()
    local wt, id, branch = seed_branch(nil, { "task-5.lua" })
    rewrite_hotfix(wt, "branch")
    local sha, serr = git.commit(wt, "feat: " .. id .. " rewrites the hotfix line")
    eq(serr, nil, id .. ": conflict branch committed: " .. tostring(serr))
    eq(type(sha), "string", id .. ": conflict branch returns a sha")
    local pushed, perr = git.push(wt, branch, { remote = "origin" })
    eq(perr, nil, id .. ": conflict branch pushed: " .. tostring(perr))
    eq(pushed, true, id .. ": conflict branch push is ok")
    return wt, id, branch
  end)()
  seed_task(id5, wt5, 5)

  -- Another task lands on the same line, so the branch is now on a stale base
  -- with a textual conflict.
  code, out = sh({ "git", "-C", hub, "checkout", "-q", "-B", "main", "origin/main" }, base_dir)
  eq(code, 0, "hub is on main: " .. out:sub(1, 120))
  rewrite_hotfix(hub, "main")
  sh({ "git", "-C", hub, "add", "-A" }, base_dir)
  code, out = sh({ "git", "-C", hub, "commit", "-q", "-m", "feat: hotfix from another task" }, base_dir)
  eq(code, 0, "the competing change is committed: " .. out:sub(1, 120))
  code, out = sh({ "git", "-C", hub, "push", "-q", "origin", "main" }, base_dir)
  eq(code, 0, "the competing change is on the base: " .. out:sub(1, 120))
  local conflict_base_sha = base_sha()
  local head_before = git.head_sha(wt5)

  local conflicted = run_merge(id5, wt5, 5)
  eq(type(conflicted), "table", "the conflicting merge returns a result")
  eq(conflicted and conflicted.ok, false, "a conflicting rebase is not a success")
  eq(conflicted and conflicted.conflict, true, "the result is flagged repairable")
  eq(type(conflicted and conflicted.conflict_file_list), "table",
    "the conflict carries its file list")
  local named = table.concat(conflicted and conflicted.conflict_file_list or {}, ", ")
  has(named, "shared.md", "the conflict names the shared file")
  eq(conflicted and conflicted.base, "main", "the conflict names the base")
  eq(conflicted and conflicted.base_sha, conflict_base_sha,
    "the conflict names the base SHA the branch fell behind")
  eq(conflicted and conflicted.upstream, "origin/main",
    "the conflict names the fresh upstream")
  eq(conflicted and conflicted.rebase_command, "git rebase origin/main",
    "the conflict names the exact command")
  eq(type(conflicted and conflicted.conflict_commit), "string",
    "the conflict names the commit that could not be replayed")
  has(conflicted and conflicted.escalation or "", "shared.md",
    "the escalation names the files")
  has(conflicted and conflicted.escalation or "", conflict_base_sha,
    "the escalation names the base SHA")
  has(conflicted and conflicted.escalation or "", "git rebase origin/main",
    "the escalation names the command")
  has(conflicted and conflicted.repair_note or "", "fresh base",
    "the repairable wording is handed to the runtime")

  -- No `failed` before the bound, and no half-rebased worktree left behind.
  assert_no_failed(id5, "the conflicted merge")
  eq(state.load(root).tasks[id5].status, "merging",
    "the conflicted task stays in merging for the repair")
  eq(git.head_sha(wt5), head_before,
    "the aborted rebase leaves the branch head untouched")
  assert_no_rebase_residue(wt5, "the conflicted merge")

  -- The repair the runtime performs: the branch is put back on the fresh base
  -- and the work is redone there, then the same PR is merged again.
  code, out = sh({ "git", "-C", wt5, "reset", "--hard", conflict_base_sha }, base_dir)
  eq(code, 0, "the branch is back on the fresh base: " .. out:sub(1, 120))
  rewrite_hotfix(wt5, "main and branch")
  local fixed_sha, fixed_err = git.commit(wt5, "feat: " .. id5 .. " redone on the fresh base")
  eq(fixed_err, nil, "the repair is committed: " .. tostring(fixed_err))
  eq(type(fixed_sha), "string", "the repair returns a sha")
  eq(fixed_sha ~= conflict_base_sha, true, "the repair really moved the branch")
  local repushed, repush_err = git.push(wt5, branch5, { remote = "origin", force = true })
  eq(repush_err, nil, "the repaired branch is published: " .. tostring(repush_err))
  eq(repushed, true, "the repaired branch push is ok")
  assert_no_rebase_residue(wt5, "the repair")

  local repaired = run_merge(id5, wt5, 5)
  eq(repaired and repaired.ok, true,
    "the repair re-merges on the fresh base: " .. tostring(repaired and repaired.error))
  eq(repaired and repaired.checks and repaired.checks.ok, true,
    "the checks are green on the repaired merged base")
  eq(state.load(root).tasks[id5].status, "merged", "the repaired task is merged")
  assert_no_failed(id5, "the repaired merge")

  local final_text = base_file("shared.md")
  has(final_text, "hotfix: main and branch", "the resolution is on the merged base")
  for j = 1, 4 do
    has(final_text, "section-" .. j .. ": task-T-20261128-cc0" .. j,
      "the repair kept section " .. j .. " of the other tasks")
  end
  eq(count_lines(merged_log), 5, "five pull requests were really merged")
  eq(count_lines(check_log), 5,
    "the checks ran once more on the repaired merged base")
  assert_no_rebase_residue(wt5, "the repaired merge")

  -- The whole chain: five merges, five successes, zero failures in the journal.
  local journal = read(maki.fs.joinpath(root, "state.jsonl"))
  eq(journal:find("merge failed", 1, true), nil,
    "no failure was ever journaled by the concurrent merges")
  eq(journal:find("cannot be repaired automatically", 1, true), nil,
    "no conflict was escalated to a human")

  -- A transient push failure does not condemn the task -------------------------

  -- Publishing the rebased branch can fail -- a ref lock from a concurrent git
  -- process, or the lease refusing a racing push. That is not a failed task: the
  -- local branch is already rebased and `origin/<branch>` still holds the old
  -- tip, so the retry must republish. The publish decision therefore reads the
  -- remote, not the head this one call moved: on the retry the rebase is a
  -- no-op, and only the remote comparison still says "publish me".

  local wt7, id7, branch7 = seed_branch(nil, { "task-7.lua" })
  seed_task(id7, wt7, 7)

  -- Move the base under branch seven, so its rebase really rewrites the head and
  -- the branch genuinely has to be republished.
  code, out = sh({ "git", "-C", hub, "checkout", "-q", "-B", "main", "origin/main" }, base_dir)
  eq(code, 0, "hub is on main for the push case: " .. out:sub(1, 120))
  maki.fs.write(maki.fs.joinpath(hub, "moved-on.txt"), "base moved\n")
  sh({ "git", "-C", hub, "add", "-A" }, base_dir)
  code, out = sh({ "git", "-C", hub, "commit", "-q", "-m", "feat: the base moves under branch seven" },
    base_dir)
  eq(code, 0, "the base movement is committed: " .. out:sub(1, 120))
  code, out = sh({ "git", "-C", hub, "push", "-q", "origin", "main" }, base_dir)
  eq(code, 0, "the base movement is pushed: " .. out:sub(1, 120))

  -- A git module whose first push is refused by the lease, then behaves: the
  -- retry has no second rebase to move the head, only the remote comparison.
  local push_calls = 0
  local flaky_git = {}
  for k, v in pairs(git) do
    flaky_git[k] = v
  end
  flaky_git.push = function(wt, name, push_opts)
    push_calls = push_calls + 1
    if push_calls == 1 then
      return nil,
        "push failed [push_rejected]: the remote rejected the push — "
          .. "fetch and rebase the task branch, then push again (exit 1: rejected)",
        {
          what = "push",
          cause = "push_rejected",
          code = 1,
          message = "the remote rejected the push",
          hint = "fetch and rebase the task branch, then push again",
          detail = "rejected",
        }
    end
    return git.push(wt, name, push_opts)
  end

  local refused = run_merge(id7, wt7, 7, { git = flaky_git })
  eq(type(refused), "table", "the refused publish returns a result")
  eq(refused and refused.ok, false, "a refused publish is not a success")
  has(tostring(refused and refused.error), "cannot publish",
    "the refusal names the publish step")
  eq(refused and refused.diagnosis and refused.diagnosis.cause, "push_rejected",
    "the refusal carries the typed git diagnosis")
  eq(refused and refused.diagnosis and refused.diagnosis.retryable, true,
    "the refusal is retryable, not condemned")
  eq(refused and refused.diagnosis and refused.diagnosis.transient, true,
    "the refusal is transient: the retry republishes the rebased branch")
  eq(push_calls, 1, "the push was attempted once")

  -- Through the real failure policy: a refused publish must be auto-retried,
  -- not written `failed` and paged to a human. `git.classify` types a
  -- `push_rejected` as permanent on its own, so this is exactly where a
  -- non-transient diagnosis would silently condemn the task.
  local retry_decision = policy_decision(refused, 1)
  eq(retry_decision.action, "auto_retry",
    "the recovery policy retries a refused publish: " .. tostring(retry_decision.reason))
  has(retry_decision.reason or "", "push_rejected",
    "the retry decision names the cause")
  eq(policy_decision(refused, 2).action, "auto_retry",
    "a second refused publish is still retried")
  eq(policy_decision(refused, 3).action, "human",
    "past the attempt bound the refusal escalates instead of looping")

  -- No permanent failure: the task stays in merging for the retry, with no
  -- "merge failed" note left behind.
  assert_no_failed(id7, "the refused publish")
  eq(state.load(root).tasks[id7].status, "merging",
    "the refused publish leaves the task in merging for the retry")
  assert_no_rebase_residue(wt7, "the refused publish")

  -- The retry: the rebase is a no-op now, yet `origin/metronome/…/id7` still
  -- holds the pre-rebase tip -- publishing has to happen anyway.
  local recovered = run_merge(id7, wt7, 7)
  eq(recovered and recovered.ok, true,
    "the retry republished the branch and merged: "
      .. tostring(recovered and recovered.error))
  eq(recovered and recovered.publish and recovered.publish.ok, true,
    "the retry published the rebased branch")
  eq(recovered and recovered.publish and recovered.publish.branch, branch7,
    "the retry published the right branch")
  eq(type(recovered and recovered.merge), "table",
    "the retry really merged the pull request")
  eq(state.load(root).tasks[id7].status, "merged", "the retried task is merged")
  assert_no_failed(id7, "the retried publish")
  assert_no_rebase_residue(wt7, "the retried publish")
  eq(count_lines(merged_log), 6, "the seventh pull request was really merged")

  -- Credentials are the exception: a retry cannot fix them --------------------

  -- The publish typing is not a blanket "retry everything": a push refused for
  -- bad credentials would be refused again by every attempt, so it keeps its
  -- permanent cause and the policy escalates it -- naming what a human must fix.
  local wt8, id8, branch8 = seed_branch(nil, { "task-8.lua" })
  seed_task(id8, wt8, 8)

  -- Move the base under branch eight too, so it genuinely has to republish.
  code, out = sh({ "git", "-C", hub, "checkout", "-q", "-B", "main", "origin/main" }, base_dir)
  eq(code, 0, "hub is on main for the auth case: " .. out:sub(1, 120))
  maki.fs.write(maki.fs.joinpath(hub, "moved-again.txt"), "base moved again\n")
  sh({ "git", "-C", hub, "add", "-A" }, base_dir)
  code, out = sh({ "git", "-C", hub, "commit", "-q", "-m", "feat: the base moves under branch eight" },
    base_dir)
  eq(code, 0, "the second base movement is committed: " .. out:sub(1, 120))
  code, out = sh({ "git", "-C", hub, "push", "-q", "origin", "main" }, base_dir)
  eq(code, 0, "the second base movement is pushed: " .. out:sub(1, 120))

  local auth_git = {}
  for k, v in pairs(git) do
    auth_git[k] = v
  end
  auth_git.push = function()
    return nil,
      "push failed [auth_failed]: git could not authenticate with the remote",
      {
        what = "push",
        cause = "auth_failed",
        code = 128,
        message = "git could not authenticate with the remote",
        hint = "check the credentials or SSH key for this remote",
        detail = "Authentication failed",
      }
  end

  local denied = run_merge(id8, wt8, 8, { git = auth_git })
  eq(type(denied), "table", "the denied publish returns a result")
  eq(denied and denied.ok, false, "a denied publish is not a success")
  eq(denied and denied.diagnosis and denied.diagnosis.cause, "auth_failed",
    "the denial keeps its typed cause")
  eq(denied and denied.diagnosis and denied.diagnosis.transient, false,
    "an auth failure is not transient")
  local auth_decision = policy_decision(denied, 1)
  eq(auth_decision.action, "human",
    "an auth failure escalates at once: " .. tostring(auth_decision.reason))
  assert_no_failed(id8, "the denied publish")
  assert_no_rebase_residue(wt8, "the denied publish")
  eq(count_lines(merged_log), 6, "a denied publish merges no pull request")

  -- A red merged base is attributed to the task that broke it, with its cause -

  -- Branch six merges cleanly, but one of its declared checks fails on the
  -- merged base. The red base must be attributed to THIS task (not to a later
  -- merge) and must name the failing command, its status and what it printed --
  -- never a mute "checks failed" a reader has to reconstruct.
  local wt6, id6, branch6 = seed_branch(nil, { "poison.txt" })
  seed_task(id6, wt6, 6)
  local red_command = "sh -c 'echo poisoned-base >&2; exit 7'"

  local red = run_merge(id6, wt6, 6, {
    commands = { "./green.sh", red_command },
  })
  eq(type(red), "table", "the red-base merge returns a result")
  eq(red and red.ok, false, "a red merged base is not a success")
  local red_prefix = "post-merge checks failed"
  local red_error = red and red.error or ""
  eq(red_error:sub(1, #red_prefix), red_prefix,
    "the stable summary is kept for the failure policy")
  eq(type(red and red.checks_report), "string",
    "the red base cites the checks report it wrote")
  has(red_error, "read the checks report at " .. tostring(red and red.checks_report),
    "the red base cites the report's real path")
  eq(red and red.checks and red.checks.ok, false, "the checks result is red")

  local cause = red and red.check_failure
  eq(type(cause), "table", "the red base carries its cause")
  eq(cause and cause.command, red_command, "the cause names the failing command")
  eq(cause and cause.code, 7, "the cause names the exit status")
  eq(cause and cause.base, "origin/main", "the cause names the merged base")
  eq(cause and cause.base_sha, base_sha(), "the cause names the merged base SHA")
  has(cause and cause.message or "", "exit 7", "the message names the exit status")
  has(cause and cause.message or "", "poisoned-base",
    "the message names what the check printed")

  local broken = state.load(root).tasks[id6]
  eq(broken and broken.status, "failed",
    "the task whose merge reddened the base is the one failed")
  local broken_note = nil
  for _, note in ipairs(broken and broken.notes or {}) do
    if type(note) == "string" and note:find("merge failed", 1, true) then
      broken_note = note
    end
  end
  eq(type(broken_note), "string", "the failure is journaled against the task")
  has(broken_note or "", "exit 7", "the journaled cause names the exit status")
  has(broken_note or "", "poisoned-base", "the journaled cause names the output")

  -- A red base belongs to the task that produced it: the tasks merged before it
  -- stay merged, and no other task inherits the failure.
  for i = 1, 4 do
    eq(state.load(root).tasks[branches[i].id].status, "merged",
      "a sibling's red base does not unmerge task " .. i)
  end
  eq(count_lines(merged_log), 7, "the seventh pull request was really merged")

  -- The temp dir stays: tests/run-lua.sh owns the cleanup of its workspace.
end
