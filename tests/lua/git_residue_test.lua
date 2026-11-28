-- Tests for git residue detection and cleanup (T-20261128-0015).
--
-- A parallel run that is killed, or a rebase/merge/cherry-pick that is
-- interrupted, leaves markers (REBASE_HEAD, MERGE_HEAD, CHERRY_PICK_HEAD), an
-- orphan .git/index.lock and a registered worktree behind. This exercises the
-- real git commands against a throwaway repository: detection must report each
-- residue with the task that owns it, cleanup must drop the markers, the orphan
-- lock and the unowned worktree, and it must never touch the worktree of a task
-- that is still resumable (failed, stalled, abandoned) nor a lock a live process
-- still holds.

return function()
  local git = load_module("git")
  -- test_dir() empties and recreates the per-test workspace, so a rerun never
  -- inherits a worktree, a marker or a lock from the previous one.
  local base = test_dir("git-residue")

  local repo = maki.fs.joinpath(base, "repo")
  local worktrees = maki.fs.joinpath(base, "worktrees")
  local wt_active = maki.fs.joinpath(worktrees, "T-20261128-0101")
  local wt_failed = maki.fs.joinpath(worktrees, "T-20261128-0102")
  local wt_stale = maki.fs.joinpath(worktrees, "T-20261128-0103")

  local function sh(args, cwd)
    local job = maki.fn.jobstart(args, { cwd = cwd, scope = "plugin" })
    local res = maki.fn.jobwait(job, 30000)
    return res and res.exit_code or -1, res and (res.stdout .. res.stderr) or "no result"
  end

  local function exists(path)
    return maki.fs.metadata(path) ~= nil
  end

  local function lines(text)
    local out = {}
    for line in (text or ""):gmatch("[^\n]+") do
      out[#out + 1] = line
    end
    return out
  end

  local function gitdir_of(path)
    local res = maki.fn.jobstart({ "git", "-C", path, "rev-parse", "--absolute-git-dir" },
      { scope = "plugin" })
    local out = maki.fn.jobwait(res, 30000)
    return out and out.exit_code == 0 and out.stdout:gsub("%s+$", "") or nil
  end

  local function find(residue, kind, path)
    for _, entry in ipairs(residue) do
      if entry.type == kind and (path == nil or entry.path == path) then
        return entry
      end
    end
    return nil
  end

  -- Throwaway repository with one green commit -------------------------------

  maki.fs.mkdir(repo, { parents = true })
  local code, out = sh({ "git", "init", "-b", "main" }, repo)
  eq(code, 0, "repo created: " .. out:sub(1, 80))
  sh({ "git", "config", "user.email", "test@example.com" }, repo)
  sh({ "git", "config", "user.name", "Test" }, repo)
  maki.fs.write(maki.fs.joinpath(repo, "README.md"), "# throwaway\n")
  sh({ "git", "add", "-A" }, repo)
  code, out = sh({ "git", "commit", "-m", "chore: init" }, repo)
  eq(code, 0, "initial commit: " .. out:sub(1, 80))

  -- Three task worktrees: one running, one failed (both resumable or active),
  -- one that belongs to no task at all (the residue cleanup must drop it).
  maki.fs.mkdir(worktrees, { parents = true })
  code, out = sh({ "git", "worktree", "add", "-b", "metronome/active-T-20261128-0101", wt_active, "main" }, repo)
  eq(code, 0, "active worktree created: " .. out:sub(1, 80))
  code, out = sh({ "git", "worktree", "add", "-b", "metronome/failed-T-20261128-0102", wt_failed, "main" }, repo)
  eq(code, 0, "failed worktree created: " .. out:sub(1, 80))
  code, out = sh({ "git", "worktree", "add", "-b", "metronome/stale-T-20261128-0103", wt_stale, "main" }, repo)
  eq(code, 0, "stale worktree created: " .. out:sub(1, 80))
  -- Uncommitted work in the stale checkout proves the removal is a deliberate
  -- force, not a silent skip of a dirty directory.
  maki.fs.write(maki.fs.joinpath(wt_stale, "scratch.txt"), "uncommitted\n")

  local repo_git = gitdir_of(repo)
  local active_git = gitdir_of(wt_active)
  eq(type(repo_git) == "string" and repo_git ~= "", true, "repo git dir resolved")
  eq(type(active_git) == "string" and active_git ~= "", true, "worktree git dir resolved")

  -- Interrupted history rewrites: two markers in the main checkout, one in a
  -- task worktree, so the association with the owning worktree is exercised.
  maki.fs.write(maki.fs.joinpath(repo_git, "REBASE_HEAD"), "0000000000000000000000000000000000000000\n")
  maki.fs.write(maki.fs.joinpath(repo_git, "MERGE_HEAD"), "1111111111111111111111111111111111111111\n")
  maki.fs.write(maki.fs.joinpath(active_git, "CHERRY_PICK_HEAD"), "2222222222222222222222222222222222222222\n")

  -- Orphan lock: nothing holds it, so it is removable.
  local orphan_lock = maki.fs.joinpath(repo_git, "index.lock")
  maki.fs.write(orphan_lock, "")

  local tasks = {
    {
      id = "T-20261128-0101",
      status = "running",
      worktree = wt_active,
      branch = "metronome/active-T-20261128-0101",
    },
    {
      id = "T-20261128-0102",
      status = "failed",
      worktree = wt_failed,
      branch = "metronome/failed-T-20261128-0102",
    },
  }

  -- Detection ---------------------------------------------------------------

  local residue, rerr = git.residue(repo, { tasks = tasks })
  eq(rerr, nil, "residue has no error: " .. tostring(rerr))
  eq(type(residue), "table", "residue is a list")

  local rebase = find(residue, "rebase_head")
  eq(rebase ~= nil, true, "REBASE_HEAD detected")
  eq(rebase and rebase.path, maki.fs.joinpath(repo_git, "REBASE_HEAD"), "REBASE_HEAD path reported")
  eq(rebase and rebase.worktree, repo, "REBASE_HEAD attached to the main checkout")
  eq(rebase and rebase.removable, true, "REBASE_HEAD is removable")

  local merge = find(residue, "merge_head")
  eq(merge ~= nil, true, "MERGE_HEAD detected")
  eq(merge and merge.worktree, repo, "MERGE_HEAD attached to the main checkout")

  local cherry = find(residue, "cherry_pick_head")
  eq(cherry ~= nil, true, "CHERRY_PICK_HEAD detected")
  eq(cherry and cherry.worktree, wt_active, "CHERRY_PICK_HEAD attached to its worktree")
  eq(cherry and cherry.task_id, "T-20261128-0101", "CHERRY_PICK_HEAD names its task")
  eq(cherry and cherry.status, "running", "CHERRY_PICK_HEAD carries the task status")

  local orphan = find(residue, "index_lock")
  eq(orphan ~= nil, true, "orphan index.lock detected")
  eq(orphan and orphan.live, false, "orphan lock is not held")
  eq(orphan and orphan.removable, true, "orphan lock is removable")

  local active_entry = find(residue, "worktree", wt_active)
  eq(active_entry ~= nil, true, "active worktree listed")
  eq(active_entry and active_entry.protected, true, "running task worktree is protected")
  eq(active_entry and active_entry.task_id, "T-20261128-0101", "active worktree names its task")

  local failed_entry = find(residue, "worktree", wt_failed)
  eq(failed_entry ~= nil, true, "failed worktree listed")
  eq(failed_entry and failed_entry.protected, true, "failed (resumable) task worktree is protected")
  eq(failed_entry and failed_entry.status, "failed", "failed worktree carries its status")

  local stale_entry = find(residue, "worktree", wt_stale)
  eq(stale_entry ~= nil, true, "unowned worktree listed")
  eq(stale_entry and stale_entry.protected, false, "unowned worktree is not protected")
  eq(stale_entry and stale_entry.removable, true, "unowned worktree is removable")
  eq(stale_entry and stale_entry.task_id, "T-20261128-0103", "task id derived from the worktree path")

  local main_entry = find(residue, "worktree", repo)
  eq(main_entry ~= nil, true, "main checkout listed")
  eq(main_entry and main_entry.main, true, "main checkout is flagged")
  eq(main_entry and main_entry.protected, true, "main checkout is never removed")

  -- Detection without task knowledge: still structured, never raises, and the
  -- task id is recovered from the path.
  local bare, berr = git.residue(repo)
  eq(berr, nil, "residue without tasks has no error")
  local bare_stale = find(bare, "worktree", wt_stale)
  eq(bare_stale ~= nil, true, "unowned worktree found without task knowledge")
  eq(bare_stale and bare_stale.task_id, "T-20261128-0103", "task id recovered without task knowledge")
  eq(bare_stale and bare_stale.protected, false, "no task means no protection")

  -- A lock a live process holds is reported, never broken.
  local live_lock = maki.fs.joinpath(repo_git, "index.lock")
  maki.fs.write(live_lock, "")
  local holder = maki.fn.jobstart({ "sh", "-c", 'exec 9>"$1"; sleep 30', "holder", live_lock },
    { scope = "plugin" })
  eq(type(holder), "number", "lock holder started")
  local live_entry
  for _ = 1, 50 do
    local probe = git.residue(repo, { tasks = tasks })
    live_entry = find(probe, "index_lock")
    if live_entry and live_entry.live then
      break
    end
    pcall(maki.uv.sleep, 20)
  end
  eq(live_entry ~= nil and live_entry.live, true, "a lock held by a live process is reported as live")
  eq(live_entry and live_entry.removable, false, "a live lock is not removable")
  eq(live_entry and type(live_entry.pid) == "string" and live_entry.pid ~= "", true, "the holder pid is reported")

  local live_report = git.clear_residue(repo, { live_entry })
  eq(exists(live_lock), true, "cleanup keeps a lock a live process holds")
  eq(live_report and #live_report.kept, 1, "cleanup reports the kept lock")
  pcall(maki.fn.jobstop, holder)
  -- Wait for the holder to be reaped so the /proc scan sees no owner.
  sh({ "sleep", "0.3" })

  -- Cleanup -----------------------------------------------------------------

  local report, cerr = git.clear_residue(repo, residue, { tasks = tasks })
  eq(cerr, nil, "cleanup has no error: " .. tostring(cerr))
  eq(type(report), "table", "cleanup returns a report")

  eq(exists(maki.fs.joinpath(repo_git, "REBASE_HEAD")), false, "REBASE_HEAD removed")
  eq(exists(maki.fs.joinpath(repo_git, "MERGE_HEAD")), false, "MERGE_HEAD removed")
  eq(exists(maki.fs.joinpath(active_git, "CHERRY_PICK_HEAD")), false, "CHERRY_PICK_HEAD removed")
  eq(exists(orphan_lock), false, "orphan index.lock removed")

  local listed = lines(select(2, sh({ "git", "worktree", "list", "--porcelain" }, repo)))
  -- list --porcelain prints the paths on `worktree <path>` lines.
  local present = {}
  for _, line in ipairs(listed) do
    local path = line:match("^worktree%s+(.+)$")
    if path then present[path] = true end
  end
  eq(present[wt_stale], nil, "unowned worktree unregistered")
  eq(exists(wt_stale), false, "unowned worktree directory removed")
  eq(present[wt_active], true, "running task worktree kept")
  eq(present[wt_failed], true, "failed (resumable) task worktree kept")
  eq(exists(wt_active), true, "running task worktree still on disk")
  eq(exists(wt_failed), true, "failed task worktree still on disk")

  -- The branch of a resumable task survives: it is what a retry re-attaches to.
  local branches = select(2, sh({ "git", "branch", "--list", "metronome/failed-T-20261128-0102" }, repo))
  eq(branches:find("metronome/failed-T-20261128-0102", 1, true) ~= nil, true,
    "resumable task branch kept")

  eq(#report.removed >= 5, true, "cleanup reports what it removed")
  eq(#report.errors, 0, "cleanup reported no error entry: " .. tostring(report.errors[1]))

  -- Idempotence: nothing is left to clean, and a second pass agrees.
  local after, aerr = git.residue(repo, { tasks = tasks })
  eq(aerr, nil, "residue after cleanup has no error")
  eq(find(after, "rebase_head"), nil, "no REBASE_HEAD left")
  eq(find(after, "merge_head"), nil, "no MERGE_HEAD left")
  eq(find(after, "cherry_pick_head"), nil, "no CHERRY_PICK_HEAD left")
  eq(find(after, "index_lock"), nil, "no index.lock left")
  eq(find(after, "worktree", wt_stale), nil, "no stale worktree left")

  local second, serr = git.clear_residue(repo, after, { tasks = tasks })
  eq(serr, nil, "second cleanup has no error")
  eq(second and #second.removed, 0, "second cleanup removes nothing")
  eq(second and #second.errors, 0, "second cleanup reports no error")
  eq(find(git.residue(repo, { tasks = tasks }), "worktree", wt_active) ~= nil, true,
    "protected worktree still listed after the second pass")

  -- Never raise on a directory that is not a git repository.
  local not_repo = maki.fs.joinpath(base, "plain")
  maki.fs.mkdir(not_repo, { parents = true })
  local ok_call, list, nerr = pcall(git.residue, not_repo)
  eq(ok_call, true, "residue on a plain directory does not raise")
  eq(type(list), "table", "residue on a plain directory still returns a list")
  eq(nerr ~= nil, true, "residue on a plain directory explains itself")
end
