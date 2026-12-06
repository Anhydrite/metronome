//! The project's configuration, shared by the repository.
//!
//! `.metronome/config.toml` is the same file the plugin already validates
//! (`schemas/config.schema.json`), read here from the repository instead of the
//! state directory so a checkout carries its own settings. The engine reads only
//! the keys it acts on -- `project.max_parallel`, `project.base_ref`,
//! `roles.<name>.model`, `engine.backend` -- and leaves the rest to the schema,
//! which owns the full contract. A key the engine does not read is not a key it
//! may reject.

use serde::Deserialize;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// The file a repository carries, relative to its root.
pub const DEFAULT_PATH: &str = ".metronome/config.toml";
/// The schema's default for `project.max_parallel`.
pub const DEFAULT_MAX_PARALLEL: usize = 2;
pub const MAX_PARALLEL_CEILING: usize = 16;

#[derive(Debug, Clone, Default, Deserialize)]
pub struct Config {
    #[serde(default)]
    pub project: Project,
    #[serde(default)]
    pub roles: BTreeMap<String, Role>,
    #[serde(default)]
    pub engine: Engine,
    #[serde(default)]
    pub review: Review,
    #[serde(default)]
    pub deploy: Deploy,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct Review {
    /// The role the single review cycle runs as. One cycle: a second reread of
    /// the same commit is a loop, not a review.
    #[serde(default)]
    pub role: Option<String>,
    /// The command the review turn runs. A repository that wraps its reviewer --
    /// to grep a verdict out of a chatty transcript -- names the wrapper here
    /// instead of on every call.
    #[serde(default)]
    pub command: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct Deploy {
    /// What "deployed" means for this repository: a command run in the merged
    /// base. Absent, nothing is deployed and the engine says so rather than
    /// pretending.
    #[serde(default)]
    pub command: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct Project {
    #[serde(default)]
    pub base_ref: Option<String>,
    #[serde(default)]
    pub max_parallel: Option<usize>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct Role {
    #[serde(default)]
    pub model: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct Engine {
    /// The command a session runs; `{prompt}` is not needed -- the prompt goes in
    /// on stdin, so a backend never has to quote it.
    #[serde(default)]
    pub backend: Option<String>,
}

/// `None` when the repository carries no configuration: a repository that does
/// not want one keeps the defaults, and `plan check` stays usable.
pub fn load(path: &Path) -> Result<Option<Config>, String> {
    if !path.is_file() {
        return Ok(None);
    }
    let text = std::fs::read_to_string(path).map_err(|err| format!("cannot read {}: {err}", path.display()))?;
    let config: Config = toml::from_str(&text).map_err(|err| format!("{} is not valid TOML: {err}", path.display()))?;
    let problems = config.problems();
    if !problems.is_empty() {
        return Err(format!("{}: {}", path.display(), problems.join("; ")));
    }
    Ok(Some(config))
}

impl Config {
    /// What the engine itself refuses, named so a human can fix it: the schema
    /// validates the whole file, but the engine must not act on a nonsense value
    /// just because a validator was not run.
    pub fn problems(&self) -> Vec<String> {
        let mut problems = Vec::new();
        if let Some(value) = self.project.max_parallel {
            if value == 0 || value > MAX_PARALLEL_CEILING {
                problems.push(format!(
                    "project.max_parallel is {value}, expected 1..={MAX_PARALLEL_CEILING}"
                ));
            }
        }
        for (name, role) in &self.roles {
            if name.trim().is_empty() {
                problems.push("a role has an empty name".to_string());
            }
            if role.model.as_deref().map(|model| model.trim().is_empty()).unwrap_or(false) {
                problems.push(format!("roles.{name}.model is empty"));
            }
        }
        if self
            .engine
            .backend
            .as_deref()
            .map(|command| command.trim().is_empty())
            .unwrap_or(false)
        {
            problems.push("engine.backend is empty".to_string());
        }
        problems
    }

    pub fn max_parallel(&self) -> usize {
        self.project
            .max_parallel
            .filter(|value| *value > 0 && *value <= MAX_PARALLEL_CEILING)
            .unwrap_or(DEFAULT_MAX_PARALLEL)
    }

    pub fn role_model(&self, role: &str) -> Option<String> {
        self.roles.get(role).and_then(|entry| entry.model.clone())
    }

    /// `key = value (source)` lines, so an operator sees where each value came
    /// from instead of guessing which file won.
    pub fn explain(&self, source: &str) -> Vec<String> {
        let mut lines = vec![format!("config = {source}")];
        let (base, base_src) = match &self.project.base_ref {
            Some(value) => (value.clone(), source.to_string()),
            None => ("(unset)".to_string(), "default".to_string()),
        };
        lines.push(format!("project.base_ref = {base} ({base_src})"));
        let parallel_src = if self.project.max_parallel.is_some() { source } else { "default" };
        lines.push(format!("project.max_parallel = {} ({parallel_src})", self.max_parallel()));
        let backend = self.engine.backend.clone();
        let (backend, backend_src) = match backend {
            Some(value) => (value, source.to_string()),
            None => (crate::run::DEFAULT_COMMAND.to_string(), "default".to_string()),
        };
        lines.push(format!("engine.backend = {backend} ({backend_src})"));
        for (name, role) in &self.roles {
            match &role.model {
                Some(model) => lines.push(format!("roles.{name}.model = {model} ({source})")),
                None => lines.push(format!("roles.{name}.model = (unset) (default)")),
            }
        }
        lines
    }
}

/// The configuration path a caller asked for, or the one a repository carries.
pub fn path_for(flag: Option<&String>, cwd: &str) -> PathBuf {
    match flag {
        Some(path) => PathBuf::from(path),
        None => Path::new(cwd).join(DEFAULT_PATH),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn written(name: &str, text: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("metronome-config-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("config.toml");
        std::fs::write(&path, text).unwrap();
        path
    }

    #[test]
    fn a_repository_without_a_config_keeps_the_defaults() {
        let path = std::env::temp_dir().join("metronome-config-absent.toml");
        let _ = std::fs::remove_file(&path);
        assert!(load(&path).unwrap().is_none());
        assert_eq!(Config::default().max_parallel(), DEFAULT_MAX_PARALLEL);
    }

    #[test]
    fn the_keys_the_engine_acts_on_are_read_and_the_rest_is_ignored() {
        let path = written(
            "read",
            r#"
[project]
repo = "/srv/metronome"
base_ref = "master"
max_parallel = 4
max_parallel_qualifiers = 8

[roles.implementer]
model = "opencode-go/mimo-v2.5-high"
thinking = "high"

[engine]
backend = "claude -p"
review = "whatever the schema owns"
"#,
        );
        let config = load(&path).unwrap().expect("a config");
        assert_eq!(config.max_parallel(), 4);
        assert_eq!(config.project.base_ref.as_deref(), Some("master"));
        assert_eq!(config.role_model("implementer").as_deref(), Some("opencode-go/mimo-v2.5-high"));
        assert_eq!(config.role_model("analyst"), None);
        assert_eq!(config.engine.backend.as_deref(), Some("claude -p"));
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn a_nonsense_value_is_refused_by_name_instead_of_acted_on() {
        let path = written("bad", "[project]\nmax_parallel = 99\n\n[engine]\nbackend = \"  \"\n");
        let err = load(&path).unwrap_err();
        assert!(err.contains("project.max_parallel is 99"), "{err}");
        assert!(err.contains("engine.backend is empty"), "{err}");
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn a_malformed_file_names_itself() {
        let path = written("broken", "[project\nmax_parallel = 2\n");
        let err = load(&path).unwrap_err();
        assert!(err.contains("is not valid TOML"), "{err}");
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn the_explanation_names_the_source_of_every_value() {
        let config: Config = toml::from_str("[project]\nmax_parallel = 3\n").unwrap();
        let lines = config.explain(".metronome/config.toml").join("\n");
        assert!(lines.contains("config = .metronome/config.toml"), "{lines}");
        assert!(lines.contains("project.max_parallel = 3 (.metronome/config.toml)"), "{lines}");
        assert!(lines.contains("project.base_ref = (unset) (default)"), "{lines}");
        assert!(lines.contains("engine.backend = maki -p --output-format stream-json (default)"), "{lines}");
    }

    #[test]
    fn the_path_prefers_the_flag_then_the_repository() {
        let flag = "/tmp/explicit.toml".to_string();
        assert_eq!(path_for(Some(&flag), "/repo"), PathBuf::from("/tmp/explicit.toml"));
        assert_eq!(path_for(None, "/repo"), PathBuf::from("/repo/.metronome/config.toml"));
    }
}
