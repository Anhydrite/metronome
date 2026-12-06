//! One worktree, one branch, one task.
//!
//! A task never runs in the repository the human is working in: it gets its own
//! worktree on its own branch, cut from the plan's `base_ref`. Two rules earn
//! their comments here, because both have already cost a pipeline a night:
//!
//! * a worktree is **reused**, never re-created -- re-adding an existing path is
//!   the `worktree_exists` loop, and the check is done on git's own canonical
//!   answer (`worktree list --porcelain`), not on a string we built;
//! * a commit happens only when there is something to commit, and it names the
//!   task, so an empty turn leaves no empty commit behind.

use std::path::{Path, PathBuf};
use std::process::Command;

pub fn branch_for(task: &str) -> String {
    format!("metronome/{task}")
}

/// The merge commits between `base_ref` and the worktree's HEAD.
///
/// A task branch is the base plus its own commits, one line of work: a merge
/// commit means the turn pulled in work the plan never declared, and the diff
/// above it can only name that work after the fact. "Descends from the base" is
/// not enough -- merging a sibling branch keeps the base an ancestor.
pub fn merges_since(worktree: &Path, base_ref: &str) -> Result<Vec<String>, String> {
    let range = format!("{base_ref}..HEAD");
    let output = Command::new("git")
        .args(["log", "--merges", "--format=%h %s", &range])
        .current_dir(worktree)
        .output()
        .map_err(|err| format!("cannot run git: {err}"))?;
    if !output.status.success() {
        return Err(format!(
            "git log {range} failed: {} -- is {base_ref} readable here?",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(|line| line.trim().to_string())
        .filter(|line| !line.is_empty())
        .collect())
}

/// Whether a directory is a git work tree root. A task runs in its own worktree
/// when there is a repository to cut one from; a scratch directory has none, and
/// pretending otherwise would refuse every test.
pub fn is_repository(path: &Path) -> bool {
    Command::new("git")
        .args(["rev-parse", "--is-inside-work-tree"])
        .current_dir(path)
        .output()
        .map(|output| output.status.success() && String::from_utf8_lossy(&output.stdout).trim() == "true")
        .unwrap_or(false)
}

/// Bring a repository's base branch up to what the remote holds.
///
/// A delivery lands on the remote: the checkout the deployment runs in still sits
/// on the commit it was cut from, so deploying there ships the *previous* state
/// and the check that follows reads a base nobody merged into. Fetching and
/// fast-forwarding is the only way "deploy the merged base" means what it says.
/// A dirty tree is refused rather than stashed: a deployment is not the place to
/// discover somebody's uncommitted work.
pub fn sync_base(repo: &Path, base_ref: &str) -> Result<String, String> {
    if !is_repository(repo) {
        return Ok(String::new());
    }
    let run = |args: &[&str]| -> Result<String, String> {
        let output = Command::new("git")
            .args(args)
            .current_dir(repo)
            .output()
            .map_err(|err| format!("cannot run git: {err}"))?;
        if output.status.success() {
            Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
        } else {
            Err(format!(
                "git {} failed in {}: {}",
                args.join(" "),
                repo.display(),
                String::from_utf8_lossy(&output.stderr).trim()
            ))
        }
    };
    // Only tracked modifications block: an untracked `.metronome/` or a scratch
    // file is not part of what git ships, and git itself refuses the fast-forward
    // if one of them stands in the way of a incoming path.
    if !run(&["status", "--porcelain", "--untracked-files=no"])?.is_empty() {
        return Err(format!(
            "{} has uncommitted changes: deploying it would ship work nobody merged",
            repo.display()
        ));
    }
    // A repository with no remote has nothing to catch up with: deploying it
    // deploys what is there, and saying so is better than refusing.
    if run(&["remote", "get-url", "origin"]).is_err() {
        return Ok(run(&["rev-parse", "HEAD"])?);
    }
    run(&["fetch", "-q", "origin"])?;
    let remote = format!("origin/{base_ref}");
    if run(&["rev-parse", "--verify", "--quiet", &remote]).is_err() {
        return Ok(run(&["rev-parse", "HEAD"])?);
    }
    run(&["checkout", "-q", base_ref])?;
    run(&["merge", "-q", "--ff-only", &remote])?;
    run(&["rev-parse", "HEAD"])
}

/// The path `git worktree list` reports for a branch, if any.
fn branch_holder(repo: &Path, branch: &str) -> Option<PathBuf> {
    let listing = git(repo, &["worktree", "list", "--porcelain"]).ok()?;
    let mut path: Option<PathBuf> = None;
    for line in listing.lines() {
        if let Some(rest) = line.strip_prefix("worktree ") {
            path = Some(PathBuf::from(rest.trim()));
        } else if line.trim() == format!("branch refs/heads/{branch}") {
            return path;
        }
    }
    None
}

pub fn path_for(state_dir: &Path, task: &str) -> PathBuf {
    state_dir.join("worktrees").join(task)
}

fn git(cwd: &Path, args: &[&str]) -> Result<String, String> {
    let output = Command::new("git")
        .args(args)
        .current_dir(cwd)
        .output()
        .map_err(|err| format!("cannot run git: {err}"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("git {} failed: {}", args.join(" "), stderr.trim()));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}

/// The worktrees git itself reports, canonical paths included.
pub fn registered(repo: &Path) -> Vec<PathBuf> {
    git(repo, &["worktree", "list", "--porcelain"])
        .unwrap_or_default()
        .lines()
        .filter_map(|line| line.strip_prefix("worktree "))
        .map(PathBuf::from)
        .collect()
}

fn canonical(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

/// An absolute path: git resolves a relative one against *its* working
/// directory, so a relative state dir would put the worktree inside the
/// repository and neither reuse nor the checks would find it.
fn absolute(path: &Path) -> PathBuf {
    std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf())
}

/// The task's worktree, created on first use and reused afterwards.
pub fn ensure(repo: &Path, state_dir: &Path, task: &str, base_ref: &str) -> Result<PathBuf, String> {
    let repo = absolute(repo);
    let repo = repo.as_path();
    let target = absolute(&path_for(state_dir, task));
    let wanted = canonical(&target);

    // Reuse: the path is already a worktree of this repository.
    if registered(repo).iter().any(|path| canonical(path) == wanted) {
        return Ok(target);
    }

    if let Some(parent) = target.parent() {
        std::fs::create_dir_all(parent).map_err(|err| format!("cannot create {}: {err}", parent.display()))?;
    }
    // A directory that git does not know about is a leftover: it cannot be added
    // over, so it is removed before the worktree is created.
    if target.exists() {
        std::fs::remove_dir_all(&target)
            .map_err(|err| format!("cannot clear the leftover {}: {err}", target.display()))?;
    }

    let branch = branch_for(task);
    let target_arg = target.display().to_string();
    let exists = git(repo, &["rev-parse", "--verify", "--quiet", &format!("refs/heads/{branch}")]).is_ok();
    let add = |exists: bool| -> Result<String, String> {
        if exists {
            git(repo, &["worktree", "add", &target_arg, &branch])
        } else {
            git(repo, &["worktree", "add", "-b", &branch, &target_arg, base_ref])
        }
    };
    match add(exists) {
        Ok(_) => Ok(target),
        // A branch still registered to a worktree that no longer exists is a dead
        // registration: it happens to anyone who moves or deletes the state
        // directory, and git refuses the branch until the record is pruned. The
        // tree on disk is the authority, so prune once and retry -- but never
        // steal a branch another *live* tree is holding.
        Err(err) if err.contains("already used by worktree") => {
            let holder = branch_holder(repo, &branch);
            if let Some(path) = &holder {
                if path.exists() {
                    return Err(format!(
                        "{branch} is checked out at {}: use that state directory, or remove the tree first",
                        path.display()
                    ));
                }
            }
            git(repo, &["worktree", "prune"])?;
            add(exists)?;
            Ok(target)
        }
        Err(err) => Err(err),
    }
}

/// Commit the turn's work when there is some. `None` means "nothing to commit",
/// which is not an error: a turn can legitimately change no file.
/// Commit a turn: everything git already tracks, plus the files the plan
/// declared for this task -- nothing else.
///
/// `git add -A` looked honest and was not: a check that imported a module left
/// `__pycache__/*.pyc` behind, the engine committed them, and the convergence
/// then (rightly) blocked the task for changing files the plan never named. The
/// turn owns its declared files, so those are what get added; a generated
/// artefact nobody declared is left where the tool that made it put it.
pub fn commit_declared(
    worktree: &Path,
    task: &str,
    message: &str,
    files: &[String],
) -> Result<Option<String>, String> {
    git(worktree, &["add", "-u"])?;
    for file in files {
        let path = worktree.join(file);
        if path.exists() {
            git(worktree, &["add", "--", file])?;
        } else {
            // A declared file the turn deleted is part of the turn too.
            let _ = git(worktree, &["rm", "--cached", "--ignore-unmatch", "--", file]);
        }
    }
    let staged = git(worktree, &["diff", "--cached", "--name-only"])?;
    if staged.trim().is_empty() {
        return Ok(None);
    }
    let subject = if message.trim().is_empty() {
        format!("feat({task}): the turn's work")
    } else {
        format!("feat({task}): {}", message.trim())
    };
    git(
        worktree,
        &[
            "-c", "user.name=metronome", "-c", "user.email=metronome@localhost",
            "commit", "-q", "-m", &subject,
        ],
    )?;
    Ok(Some(git(worktree, &["rev-parse", "HEAD"])?.trim().to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("metronome-wt-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let dir = canonical(&dir);
        git(&dir, &["init", "-q", "-b", "main"]).unwrap();
        git(&dir, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base"]).unwrap();
        dir
    }

    #[test]
    fn a_worktree_is_created_once_and_reused_afterwards() {
        let repo = repo("reuse");
        let state = repo.join("state");
        let first = ensure(&repo, &state, "T-1", "main").expect("create");
        assert!(first.join(".git").exists());
        // The second call must reuse: re-adding the path is the loop this guards.
        let second = ensure(&repo, &state, "T-1", "main").expect("reuse");
        assert_eq!(first, second);
        let listed = registered(&repo);
        assert_eq!(listed.iter().filter(|path| canonical(path) == canonical(&first)).count(), 1);
        let _ = std::fs::remove_dir_all(&repo);
    }

    #[test]
    fn a_deleted_state_directory_does_not_hold_the_branch_hostage() {
        // Moving or deleting the state directory leaves git holding a branch for
        // a tree that is gone: the next session must recover, not die in a tmux
        // window nobody reads.
        let repo = repo("stale");
        let first = repo.join("state-a");
        let created = ensure(&repo, &first, "T-stale", "main").expect("create");
        assert!(created.join(".git").exists());
        std::fs::remove_dir_all(&first).unwrap();
        let second = repo.join("state-b");
        let recovered = ensure(&repo, &second, "T-stale", "main").expect("recover from the dead registration");
        assert_eq!(canonical(&recovered), canonical(&second.join("worktrees").join("T-stale")));
        assert!(recovered.join(".git").exists());
        let _ = std::fs::remove_dir_all(&repo);
    }

    #[test]
    fn a_live_tree_holding_the_branch_is_named_not_stolen() {
        let repo = repo("live");
        let first = repo.join("state-a");
        ensure(&repo, &first, "T-live", "main").expect("create");
        let second = repo.join("state-b");
        let refused = ensure(&repo, &second, "T-live", "main").expect_err("a live tree keeps its branch");
        assert!(refused.contains("is checked out at"), "{refused}");
        assert!(refused.contains("state-a"), "{refused}");
        let _ = std::fs::remove_dir_all(&repo);
    }

    #[test]
    fn a_deployment_catches_up_with_the_merged_base() {
        // A delivery lands on the remote: the checkout stays behind unless the
        // deployment fetches, and then the deploy command proves the wrong tree.
        let work = std::env::temp_dir().join(format!("metronome-sync-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&work);
        std::fs::create_dir_all(&work).unwrap();
        let remote = work.join("remote.git");
        let dir = work.join("repo");
        git(&work, &["init", "-q", "--bare", "-b", "main", remote.to_str().unwrap()]).unwrap();
        std::fs::create_dir_all(&dir).unwrap();
        let dir = canonical(&dir);
        git(&dir, &["init", "-q", "-b", "main"]).unwrap();
        std::fs::write(dir.join("a.txt"), "base\n").unwrap();
        git(&dir, &["add", "-A"]).unwrap();
        git(&dir, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base"]).unwrap();
        git(&dir, &["remote", "add", "origin", remote.to_str().unwrap()]).unwrap();
        git(&dir, &["push", "-q", "-u", "origin", "main"]).unwrap();
        // Another checkout merges a feature into main, as a forge would.
        let other = work.join("other");
        git(&work, &["clone", "-q", "-b", "main", remote.to_str().unwrap(), other.to_str().unwrap()]).unwrap();
        std::fs::write(other.join("feature.txt"), "feature\n").unwrap();
        git(&other, &["add", "-A"]).unwrap();
        git(&other, &["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "feat"]).unwrap();
        git(&other, &["push", "-q", "origin", "main"]).unwrap();
        let before = sync_base(&dir, "main").expect("sync");
        assert!(dir.join("feature.txt").exists(), "the merged feature is on the base now");
        assert_eq!(before.trim(), git(&dir, &["rev-parse", "HEAD"]).unwrap().trim());
        // Uncommitted tracked work is refused, not stashed.
        std::fs::write(dir.join("a.txt"), "edited\n").unwrap();
        let refused = sync_base(&dir, "main").expect_err("a dirty tree is refused");
        assert!(refused.contains("uncommitted changes"), "{refused}");
        let _ = std::fs::remove_dir_all(&work);
    }

    #[test]
    fn a_checkout_without_a_remote_deploys_what_it_has() {
        let repo = repo("noremote");
        assert_eq!(
            sync_base(&repo, "main").unwrap().trim(),
            git(&repo, &["rev-parse", "HEAD"]).unwrap().trim()
        );
        let _ = std::fs::remove_dir_all(&repo);
    }

    #[test]
    fn a_merged_branch_is_named_as_a_merge() {
        let dir = std::env::temp_dir().join(format!("metronome-merges-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let git = |args: &[&str]| {
            let output = Command::new("git")
                .args(["-c", "user.name=t", "-c", "user.email=t@t"])
                .args(args)
                .current_dir(&dir)
                .output()
                .unwrap();
            assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
        };
        git(&["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "one\n").unwrap();
        git(&["add", "-A"]);
        git(&["commit", "-q", "-m", "base"]);
        git(&["checkout", "-q", "-b", "other"]);
        std::fs::write(dir.join("elsewhere.txt"), "not declared\n").unwrap();
        git(&["add", "-A"]);
        git(&["commit", "-q", "-m", "work elsewhere"]);
        git(&["checkout", "-q", "main"]);
        git(&["checkout", "-q", "-b", "metronome/T-1"]);
        std::fs::write(dir.join("a.txt"), "two\n").unwrap();
        git(&["commit", "-q", "-am", "the task's own work"]);

        assert!(
            merges_since(&dir, "main").expect("log").is_empty(),
            "a task branch cut from the base has no merge"
        );
        git(&["merge", "-q", "--no-edit", "other"]);
        let merges = merges_since(&dir, "main").expect("log");
        assert_eq!(merges.len(), 1, "the merge is reported: {merges:?}");
        assert!(merges[0].contains("Merge branch 'other'"), "the merge names its branch: {merges:?}");
        assert!(
            merges_since(&dir, "nowhere").is_err(),
            "a base branch that cannot be read is an error, never a pass"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_branch_is_cut_from_the_base_ref_and_named_after_the_task() {
        let repo = repo("branch");
        let state = repo.join("state");
        let worktree = ensure(&repo, &state, "T-2", "main").unwrap();
        let branch = git(&worktree, &["rev-parse", "--abbrev-ref", "HEAD"]).unwrap();
        assert_eq!(branch.trim(), "metronome/T-2");
        let _ = std::fs::remove_dir_all(&repo);
    }

    #[test]
    fn a_turn_that_changed_nothing_leaves_no_commit() {
        let repo = repo("empty");
        let state = repo.join("state");
        let worktree = ensure(&repo, &state, "T-3", "main").unwrap();
        assert_eq!(commit_declared(&worktree, "T-3", "", &[]).unwrap(), None);
        let _ = std::fs::remove_dir_all(&repo);
    }

    #[test]
    fn a_generated_artefact_nobody_declared_is_not_committed() {
        // The real failure: a check imported the module, Python wrote __pycache__,
        // `git add -A` committed it, and the convergence blocked a task whose own
        // files were perfectly inside the plan.
        let repo = repo("junk");
        let state = repo.join("state");
        let worktree = ensure(&repo, &state, "T-5", "main").unwrap();
        std::fs::create_dir_all(worktree.join("calc/__pycache__")).unwrap();
        std::fs::write(worktree.join("calc/__pycache__/x.pyc"), "junk").unwrap();
        assert_eq!(commit_declared(&worktree, "T-5", "", &[]).unwrap(), None);
        std::fs::write(worktree.join("calc/divide.py"), "def divide(a, b): return a / b\n").unwrap();
        let sha = commit_declared(&worktree, "T-5", "", &["calc/divide.py".to_string()]).unwrap().expect("a commit");
        assert_eq!(sha.len(), 40);
        let files = git(&worktree, &["show", "--name-only", "--pretty=format:", "HEAD"]).unwrap();
        assert!(files.contains("calc/divide.py"), "{files}");
        assert!(!files.contains("__pycache__"), "the artefact must stay out: {files}");
        let _ = std::fs::remove_dir_all(&repo);
    }

    #[test]
    fn the_turns_work_is_committed_on_the_task_branch_with_the_task_named() {
        let repo = repo("commit");
        let state = repo.join("state");
        let worktree = ensure(&repo, &state, "T-4", "main").unwrap();
        std::fs::write(worktree.join("file.txt"), "work\n").unwrap();
        let sha = commit_declared(&worktree, "T-4", "tests/docs.sh is mine now", &["file.txt".to_string()]).unwrap().expect("a commit");
        assert_eq!(sha.len(), 40);
        let subject = git(&worktree, &["log", "-1", "--pretty=%s"]).unwrap();
        assert_eq!(subject.trim(), "feat(T-4): tests/docs.sh is mine now");
        // The repository itself is untouched: only the worktree moved.
        assert_eq!(git(&repo, &["rev-parse", "HEAD"]).unwrap().trim(), git(&repo, &["rev-parse", "main"]).unwrap().trim());
        let _ = std::fs::remove_dir_all(&repo);
    }
}
