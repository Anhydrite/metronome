//! The words a turn is given, configurable by the repository.
//!
//! The task's sheet decides *what* a turn must do; this file decides how it is
//! asked. A repository can add a paragraph that every turn reads, and a paragraph
//! for one role only -- what a reviewer must know is not what a qualifier must
//! know. `.metronome/prompts.json` is optional: without it, the prompt is the
//! shipped one, which is what every test asserts.

use serde::Deserialize;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// The file a repository carries, relative to its root.
pub fn path_for(cwd: &str) -> PathBuf {
    Path::new(cwd).join(".metronome").join("prompts.json")
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct RolePrompts {
    #[serde(default)]
    pub prefix: Option<String>,
    #[serde(default)]
    pub suffix: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct Prompts {
    #[serde(default)]
    pub prefix: Option<String>,
    #[serde(default)]
    pub suffix: Option<String>,
    #[serde(default)]
    pub roles: BTreeMap<String, RolePrompts>,
}

fn joined(outer: Option<&String>, inner: Option<&String>) -> Option<String> {
    let mut parts: Vec<&str> = Vec::new();
    for text in [outer, inner].into_iter().flatten() {
        if !text.trim().is_empty() {
            parts.push(text.trim_end());
        }
    }
    if parts.is_empty() {
        None
    } else {
        Some(parts.join("\n\n"))
    }
}

impl Prompts {
    /// The paragraphs this role gets: the repository's, then the role's own. One
    /// comes before the shipped prompt, the other after it, so a role can frame
    /// the task and also say what to do once the turn is over.
    pub fn for_role(&self, role: &str) -> (Option<String>, Option<String>) {
        let role_prompts = self.roles.get(role);
        (
            joined(self.prefix.as_ref(), role_prompts.and_then(|entry| entry.prefix.as_ref())),
            joined(self.suffix.as_ref(), role_prompts.and_then(|entry| entry.suffix.as_ref())),
        )
    }

    /// Whether the file says anything at all: a caller can then skip the extra
    /// blank lines a wrapper would add.
    pub fn is_empty(&self) -> bool {
        self.prefix.is_none() && self.suffix.is_none() && self.roles.is_empty()
    }
}

/// `None` when the repository carries no prompts file: a repository that wants
/// the shipped words keeps them, and an absent file is not an error.
pub fn load(path: &Path) -> Result<Option<Prompts>, String> {
    if !path.is_file() {
        return Ok(None);
    }
    let text = std::fs::read_to_string(path)
        .map_err(|err| format!("cannot read {}: {err}", path.display()))?;
    let prompts: Prompts = serde_json::from_str(&text)
        .map_err(|err| format!("{} is not valid prompt JSON: {err}", path.display()))?;
    Ok(Some(prompts))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn written(name: &str, body: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("metronome-prompts-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("prompts.json");
        std::fs::write(&path, body).unwrap();
        path
    }

    #[test]
    fn a_repository_without_the_file_keeps_the_shipped_words() {
        let missing = std::env::temp_dir().join("metronome-prompts-absent/prompts.json");
        assert_eq!(load(&missing).expect("absent is not an error"), None);
    }

    #[test]
    fn the_global_paragraph_comes_before_the_roles_own() {
        let path = written(
            "order",
            r#"{"prefix":"every turn reads this","roles":{"reviewer":{"prefix":"reviewers read this","suffix":"and end like this"}}}"#,
        );
        let prompts = load(&path).expect("load").expect("some");
        let (prefix, suffix) = prompts.for_role("reviewer");
        assert_eq!(prefix.as_deref(), Some("every turn reads this\n\nreviewers read this"));
        assert_eq!(suffix.as_deref(), Some("and end like this"));
        let (other_prefix, other_suffix) = prompts.for_role("implementer");
        assert_eq!(other_prefix.as_deref(), Some("every turn reads this"));
        assert_eq!(other_suffix, None);
    }

    #[test]
    fn a_file_that_is_not_json_is_refused_by_name() {
        let path = written("broken", "{not json");
        let err = load(&path).expect_err("a broken file must be refused");
        assert!(err.contains("is not valid prompt JSON"), "{err}");
    }

    #[test]
    fn an_empty_file_says_nothing_and_adds_nothing() {
        let path = written("empty", "{}");
        let prompts = load(&path).expect("load").expect("some");
        assert!(prompts.is_empty());
        assert_eq!(prompts.for_role("reviewer"), (None, None));
    }

    #[test]
    fn the_file_is_the_one_the_repository_carries() {
        assert_eq!(path_for("/srv/shop"), PathBuf::from("/srv/shop/.metronome/prompts.json"));
    }
}
