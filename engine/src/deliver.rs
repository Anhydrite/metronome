//! From a green worktree to a pull request.
//!
//! Delivery is the one step that leaves the machine, so it refuses more than it
//! does: no PR without a commit the base does not already have, no PR without a
//! green checks report, and no merge without an explicit instruction. Every
//! refusal names what is missing, because "delivery failed" is not actionable.

use crate::annex;
use crate::checks;
use std::path::Path;
use std::process::Command;

fn git(cwd: &Path, args: &[&str]) -> Result<String, String> {
    let output = Command::new("git")
        .args(args)
        .current_dir(cwd)
        .output()
        .map_err(|err| format!("cannot run git: {err}"))?;
    if !output.status.success() {
        return Err(format!(
            "git {} failed: {}",
            args.join(" "),
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}

/// Run a `gh`-shaped command through the shell, so `--gh "sh fake-gh.sh"` works
/// and a project can point at its own wrapper.
fn gh(command: &str, cwd: &Path, args: &[&str]) -> Result<String, String> {
    let quoted: Vec<String> = args.iter().map(|arg| crate::tmux::shell_quote(arg)).collect();
    let line = format!("{command} {}", quoted.join(" "));
    let output = Command::new("sh")
        .arg("-c")
        .arg(&line)
        // `gh` reads the repository it runs in: the task's worktree, never the
        // directory the engine happened to be started from.
        .current_dir(cwd)
        .output()
        .map_err(|err| format!("cannot run {command}: {err}"))?;
    if !output.status.success() {
        return Err(format!(
            "{command} failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

/// The directory `gh` must run in: the worktree itself.
fn cwd_of(worktree: &Path) -> &Path {
    worktree
}

#[derive(Debug)]
pub struct Delivered {
    pub pr: String,
    pub merged: bool,
}

/// Push the branch, open the PR, and merge it only when asked.
pub fn deliver(
    state_dir: &Path,
    task: &str,
    worktree: &Path,
    base_ref: &str,
    gh_command: &str,
    title: &str,
    body: &str,
    merge: bool,
) -> Result<Delivered, String> {
    // 1. The work is committed and the base does not already contain it.
    let ahead = git(worktree, &["rev-list", "--count", &format!("{base_ref}..HEAD")])?;
    let ahead: u64 = ahead.trim().parse().unwrap_or(0);
    if ahead == 0 {
        return Err(format!(
            "nothing to deliver: {} holds no commit that {base_ref} does not have",
            worktree.display()
        ));
    }

    // 2. The task's own checks said green, and the report is on disk.
    let report_path = checks::report_path(state_dir, task);
    let text = std::fs::read_to_string(&report_path)
        .map_err(|_| format!("no checks report at {}: run the checks first", report_path.display()))?;
    let report: checks::Report = serde_json::from_str(&text)
        .map_err(|err| format!("{} is not a checks report: {err}", report_path.display()))?;
    if !report.ok {
        return Err(format!(
            "refusing to deliver {task}: its checks are red ({})",
            report.failure().unwrap_or_else(|| "no failure line".to_string())
        ));
    }

    // 3. Push, then open the PR.
    let branch = crate::worktree::branch_for(task);
    git(worktree, &["push", "-q", "-u", "origin", &branch])?;
    let pr = gh(gh_command, cwd_of(worktree), &["pr", "create", "--head", &branch, "--base", base_ref, "--title", title, "--body", body])?;
    if pr.is_empty() {
        return Err(format!("{gh_command} opened no PR for {branch}"));
    }

    let mut merged = false;
    if merge {
        // `--delete-branch` makes gh check the base branch out locally after the
        // merge -- and the base is already checked out in the repository's own
        // worktree, so gh fails *after* merging and the engine reports a failure
        // for work that landed. The branch is deleted on the remote instead,
        // which is where it lives.
        gh(gh_command, cwd_of(worktree), &["pr", "merge", &pr, "--squash"])?;
        let _ = git(worktree, &["push", "-q", "origin", "--delete", &branch]);
        merged = true;
    }

    // 4. The annex carries the PR, so the board and the next turn see it.
    if let Ok(mut record) = annex::read(state_dir, task) {
        record.pr = Some(pr.clone());
        record.updated_at = annex::now();
        record.progress = Some(if merged { format!("merged {pr}") } else { format!("PR {pr}") });
        annex::write(state_dir, &record)?;
    }
    Ok(Delivered { pr, merged })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn repo(name: &str) -> (PathBuf, PathBuf) {
        let dir = std::env::temp_dir().join(format!("metronome-deliver-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let origin = dir.join("origin.git");
        let work = dir.join("repo");
        std::fs::create_dir_all(&work).unwrap();
        let run = |args: &[&str], cwd: &Path| {
            let output = Command::new("git").args(args).current_dir(cwd).output().unwrap();
            assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
        };
        run(&["init", "-q", "--bare", origin.to_str().unwrap()], &dir);
        run(&["init", "-q", "-b", "main"], &work);
        run(&["remote", "add", "origin", origin.to_str().unwrap()], &work);
        run(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base"], &work);
        run(&["push", "-q", "-u", "origin", "main"], &work);
        (dir, work)
    }

    fn fake_gh(dir: &Path) -> (PathBuf, PathBuf) {
        let log = dir.join("gh.log");
        let script = dir.join("fake-gh.sh");
        std::fs::write(
            &script,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"$*\" >> {}\ncase \"$1 $2\" in\n  \"pr create\") echo https://github.com/o/r/pull/7 ;;\nesac\n",
                log.display()
            ),
        )
        .unwrap();
        (script, log)
    }

    fn green_report(state: &Path, task: &str) {
        checks::run(state, task, state.to_str().unwrap(), &["true".to_string()], 10).unwrap();
    }

    #[test]
    fn a_delivery_pushes_the_branch_and_records_the_pr() {
        let (dir, work) = repo("ok");
        let state = dir.join("state");
        std::fs::create_dir_all(&state).unwrap();
        let worktree = crate::worktree::ensure(&work, &state, "T-1", "main").unwrap();
        std::fs::write(worktree.join("f.txt"), "work\n").unwrap();
        crate::worktree::commit_declared(&worktree, "T-1", "the work", &["f.txt".to_string()]).unwrap();
        green_report(&state, "T-1");
        annex::write(&state, &annex::Annex::new("T-1", "done")).unwrap();
        let (script, log) = fake_gh(&dir);

        let delivered = deliver(
            &state, "T-1", &worktree, "main",
            &format!("sh {}", script.display()), "title", "body", false,
        )
        .expect("deliver");
        assert_eq!(delivered.pr, "https://github.com/o/r/pull/7");
        assert!(!delivered.merged);
        let calls = std::fs::read_to_string(&log).unwrap();
        assert!(calls.contains("pr create --head metronome/T-1 --base main"), "{calls}");
        let record = annex::read(&state, "T-1").unwrap();
        assert_eq!(record.pr.as_deref(), Some("https://github.com/o/r/pull/7"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_red_task_is_refused_and_gh_is_never_called() {
        let (dir, work) = repo("red");
        let state = dir.join("state");
        std::fs::create_dir_all(&state).unwrap();
        let worktree = crate::worktree::ensure(&work, &state, "T-2", "main").unwrap();
        std::fs::write(worktree.join("f.txt"), "work\n").unwrap();
        crate::worktree::commit_declared(&worktree, "T-2", "the work", &["f.txt".to_string()]).unwrap();
        checks::run(&state, "T-2", state.to_str().unwrap(), &["false".to_string()], 10).unwrap();
        let (script, log) = fake_gh(&dir);

        let err = deliver(
            &state, "T-2", &worktree, "main",
            &format!("sh {}", script.display()), "title", "body", false,
        )
        .unwrap_err();
        assert!(err.contains("checks are red"), "{err}");
        assert!(!log.exists(), "no PR may be opened for a red task");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_worktree_with_nothing_new_is_refused_by_name() {
        let (dir, work) = repo("empty");
        let state = dir.join("state");
        std::fs::create_dir_all(&state).unwrap();
        let worktree = crate::worktree::ensure(&work, &state, "T-3", "main").unwrap();
        green_report(&state, "T-3");
        let (script, _log) = fake_gh(&dir);
        let err = deliver(
            &state, "T-3", &worktree, "main",
            &format!("sh {}", script.display()), "title", "body", false,
        )
        .unwrap_err();
        assert!(err.contains("nothing to deliver"), "{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_missing_checks_report_is_refused() {
        let (dir, work) = repo("noreport");
        let state = dir.join("state");
        std::fs::create_dir_all(&state).unwrap();
        let worktree = crate::worktree::ensure(&work, &state, "T-4", "main").unwrap();
        std::fs::write(worktree.join("f.txt"), "work\n").unwrap();
        crate::worktree::commit_declared(&worktree, "T-4", "the work", &["f.txt".to_string()]).unwrap();
        let (script, _log) = fake_gh(&dir);
        let err = deliver(
            &state, "T-4", &worktree, "main",
            &format!("sh {}", script.display()), "title", "body", false,
        )
        .unwrap_err();
        assert!(err.contains("no checks report"), "{err}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
