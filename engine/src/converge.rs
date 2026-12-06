//! The diff against the plan's three lists.
//!
//! A task declares what must change (`files`), what may change (`may_change`) and
//! what must not (`unchanged_files`). A turn that drifts outside that is not a
//! finished task, whatever its checks say: the checks prove the behaviour, the
//! convergence proves the blast radius. The verdict is the diff -- never the
//! backend's word, and never a list of files it claims to have touched.

use crate::plan::Task;
use std::path::Path;
use std::process::Command;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Comparison {
    /// Declared to change, and did not.
    pub missing: Vec<String>,
    /// Changed without being declared at all.
    pub unexpected: Vec<String>,
    /// Declared to stay untouched, and changed.
    pub unchanged: Vec<String>,
    /// Changed and allowed to: reported, never a failure.
    pub optional: Vec<String>,
}

impl Comparison {
    pub fn ok(&self) -> bool {
        self.missing.is_empty() && self.unexpected.is_empty() && self.unchanged.is_empty()
    }

    /// One line naming what is wrong, so a parked task says why.
    pub fn reason(&self) -> Option<String> {
        if self.ok() {
            return None;
        }
        let mut parts = Vec::new();
        if !self.missing.is_empty() {
            parts.push(format!("declared but untouched: {}", self.missing.join(", ")));
        }
        if !self.unexpected.is_empty() {
            parts.push(format!("changed outside the plan: {}", self.unexpected.join(", ")));
        }
        if !self.unchanged.is_empty() {
            parts.push(format!("must not change but did: {}", self.unchanged.join(", ")));
        }
        Some(format!("convergence failed: {}", parts.join("; ")))
    }
}

/// The files the branch changed, relative to the merge-base with `base_ref`.
pub fn changed(worktree: &Path, base_ref: &str) -> Result<Vec<String>, String> {
    let output = Command::new("git")
        .args(["diff", "--name-only", &format!("{base_ref}...HEAD")])
        .current_dir(worktree)
        .output()
        .map_err(|err| format!("cannot run git: {err}"))?;
    if !output.status.success() {
        return Err(format!(
            "git diff against {base_ref} failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(|line| line.trim().to_string())
        .filter(|line| !line.is_empty())
        .collect())
}

/// Compare a list of changed files with what the task declared.
pub fn compare(changed: &[String], task: &Task) -> Comparison {
    let declared: Vec<&String> = task.files.iter().collect();
    let allowed: Vec<&String> = task.may_change.iter().collect();
    let forbidden: Vec<&String> = task.unchanged_files.iter().collect();

    let mut comparison = Comparison::default();
    for path in &declared {
        if !changed.iter().any(|entry| entry == *path) {
            comparison.missing.push((*path).clone());
        }
    }
    for path in changed {
        if forbidden.iter().any(|entry| *entry == path) {
            comparison.unchanged.push(path.clone());
        } else if declared.iter().any(|entry| *entry == path) {
            continue;
        } else if allowed.iter().any(|entry| *entry == path) {
            comparison.optional.push(path.clone());
        } else {
            comparison.unexpected.push(path.clone());
        }
    }
    comparison
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn task() -> Task {
        Task {
            id: "T-1".to_string(),
            title: "a task".to_string(),
            epic: None,
            depends_on: Vec::new(),
            files: vec!["src/a.rs".to_string(), "src/b.rs".to_string()],
            may_change: vec!["docs/a.md".to_string()],
            unchanged_files: vec!["Cargo.toml".to_string()],
            acceptance: vec!["it works".to_string()],
            checks: vec!["true".to_string()],
            base_ref: None,
            role: None,
            kind: None,
            command: None,
        }
    }

    fn paths(items: &[&str]) -> Vec<String> {
        items.iter().map(|item| item.to_string()).collect()
    }

    #[test]
    fn a_diff_that_matches_the_plan_converges() {
        let comparison = compare(&paths(&["src/a.rs", "src/b.rs", "docs/a.md"]), &task());
        assert!(comparison.ok(), "{comparison:?}");
        assert_eq!(comparison.optional, paths(&["docs/a.md"]), "an allowed file is reported");
        assert_eq!(comparison.reason(), None);
    }

    #[test]
    fn a_declared_file_left_untouched_is_named() {
        let comparison = compare(&paths(&["src/a.rs"]), &task());
        assert!(!comparison.ok());
        assert_eq!(comparison.missing, paths(&["src/b.rs"]));
        assert!(comparison.reason().unwrap().contains("declared but untouched: src/b.rs"));
    }

    #[test]
    fn a_file_outside_the_plan_is_named() {
        let comparison = compare(&paths(&["src/a.rs", "src/b.rs", "src/elsewhere.rs"]), &task());
        assert!(!comparison.ok());
        assert_eq!(comparison.unexpected, paths(&["src/elsewhere.rs"]));
        assert!(comparison.reason().unwrap().contains("changed outside the plan: src/elsewhere.rs"));
    }

    #[test]
    fn a_file_that_must_not_change_is_named() {
        let comparison = compare(&paths(&["src/a.rs", "src/b.rs", "Cargo.toml"]), &task());
        assert!(!comparison.ok());
        assert_eq!(comparison.unchanged, paths(&["Cargo.toml"]));
        assert!(comparison.reason().unwrap().contains("must not change but did: Cargo.toml"));
    }

    #[test]
    fn the_changed_files_come_from_the_diff_not_from_a_claim() {
        let dir: PathBuf = std::env::temp_dir().join(format!("metronome-converge-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("src")).unwrap();
        let git = |args: &[&str]| {
            let output = Command::new("git").args(args).current_dir(&dir).output().unwrap();
            assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
        };
        git(&["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("src/a.rs"), "one\n").unwrap();
        git(&["add", "-A"]);
        git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base"]);
        git(&["checkout", "-q", "-b", "metronome/T-1"]);
        std::fs::write(dir.join("src/a.rs"), "two\n").unwrap();
        std::fs::write(dir.join("src/new.rs"), "new\n").unwrap();
        git(&["add", "-A"]);
        git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "work"]);
        let files = changed(&dir, "main").expect("diff");
        assert_eq!(files, paths(&["src/a.rs", "src/new.rs"]));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
