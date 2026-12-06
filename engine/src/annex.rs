//! One sub-agent, one annex file.
//!
//! The orchestrator runs each agent in its own tmux session, so "where is the
//! work?" must be answerable from outside any single session. Two readers, one
//! truth: the annex file (`<state>/agents/<task>.json`, durable, survives a
//! tmux restart) and the session's own options (`@metronome_task`,
//! `@metronome_phase`, ..., free to read with `tmux ls -F`).
//!
//! The annex is written by the wrapper that runs the turn, atomically, so a
//! reader never sees half a record.

use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct Tokens {
    #[serde(default)]
    pub input: u64,
    #[serde(default)]
    pub output: u64,
}

impl Tokens {
    pub fn total(&self) -> u64 {
        self.input + self.output
    }
}

fn is_zero(value: &u32) -> bool {
    *value == 0
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Annex {
    pub task: String,
    pub role: String,
    /// A closed set, so a reader never has to guess: what the agent is doing
    /// right now (`running`), what waits on the user (`blocked`), what is done
    /// and parked (`done`), or that the session is gone (`dead`).
    pub phase: String,
    pub session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<String>,
    /// The pull request this task's work was delivered as, once it has one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pr: Option<String>,
    /// How many times this task's turn has been run.
    #[serde(default)]
    pub attempts: u32,
    /// The typed cause of the last failure (`quota`, `timeout`, `network`,
    /// `unknown`), which is what the retry policy keys on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub failure: Option<String>,
    /// Unix seconds: the earliest moment a retry may run.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_attempt_at: Option<u64>,
    /// What the agent asked and has not been answered: a turn that hits a
    /// question must not guess, and the board has to show it waiting.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub questions: Vec<String>,
    /// The answers a human gave, in order. Kept so a wake carries the history.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub answers: Vec<String>,
    /// How many review cycles this task has had. One is the contract: a second
    /// reread of the same commit is a loop, not a review.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub reviews: u32,
    /// The last review verdict, `pass` or `fail`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review: Option<String>,
    /// The deployment command's outcome, once the work has been merged.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deployed: Option<String>,
    #[serde(default)]
    pub tokens: Tokens,
    /// Unix seconds, so the elapsed time needs no clock but this one.
    pub started_at: u64,
    pub updated_at: u64,
}

pub const PHASES: [&str; 5] = ["running", "verifying", "done", "blocked", "dead"];

pub fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Milliseconds since the epoch, for a name that two turns cannot collide on:
/// two turns in one second would otherwise overwrite each other's log.
pub fn now_millis() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis())
        .unwrap_or(0)
}

/// The session name for a task: one agent, one session, named the same way
/// everywhere so `tmux attach -t metronome/T-...` is always the way back in.
pub fn session_name(task: &str) -> String {
    format!("metronome/{task}")
}

impl Annex {
    pub fn new(task: &str, phase: &str) -> Annex {
        let stamp = now();
        Annex {
            task: task.to_string(),
            role: "implementer".to_string(),
            phase: phase.to_string(),
            session: session_name(task),
            model: None,
            progress: None,
            pr: None,
            attempts: 0,
            failure: None,
            next_attempt_at: None,
            questions: Vec::new(),
            answers: Vec::new(),
            reviews: 0,
            review: None,
            deployed: None,
            tokens: Tokens::default(),
            started_at: stamp,
            updated_at: stamp,
        }
    }

    pub fn elapsed(&self, at: u64) -> u64 {
        at.saturating_sub(self.started_at)
    }

}

/// `h:mm:ss`, the one rendering of a duration in the whole tool.
pub fn elapsed_text(seconds: u64) -> String {
    format!("{}:{:02}:{:02}", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
}

/// Whether `phase` is one of the documented ones. The set is closed so a reader
/// (a human, a `tmux ls -F` format, the future board UI) never has to guess.
pub fn phase_ok(phase: &str) -> bool {
    PHASES.contains(&phase)
}

pub fn agents_dir(state_dir: &Path) -> PathBuf {
    state_dir.join("agents")
}

pub fn path(state_dir: &Path, task: &str) -> PathBuf {
    agents_dir(state_dir).join(format!("{task}.json"))
}

/// Write the annex through a temporary file and a rename, so a reader sees the
/// old record or the new one and never a truncated one.
pub fn write(state_dir: &Path, annex: &Annex) -> Result<PathBuf, String> {
    let dir = agents_dir(state_dir);
    std::fs::create_dir_all(&dir).map_err(|err| format!("cannot create {}: {err}", dir.display()))?;
    let target = path(state_dir, &annex.task);
    let temporary = dir.join(format!("{}.json.tmp", annex.task));
    let text = serde_json::to_string_pretty(annex).map_err(|err| format!("cannot encode the annex: {err}"))?;
    std::fs::write(&temporary, text + "\n")
        .map_err(|err| format!("cannot write {}: {err}", temporary.display()))?;
    std::fs::rename(&temporary, &target)
        .map_err(|err| format!("cannot move {} into place: {err}", temporary.display()))?;
    Ok(target)
}

/// One annex. `read_all` is what the board uses; this is the single-task read the
/// skill and the Lua adapter use to answer "what is T-... doing".
#[allow(dead_code)]
pub fn read(state_dir: &Path, task: &str) -> Result<Annex, String> {
    let file = path(state_dir, task);
    let text = std::fs::read_to_string(&file).map_err(|err| format!("cannot read {}: {err}", file.display()))?;
    serde_json::from_str(&text).map_err(|err| format!("{} is not a valid annex: {err}", file.display()))
}

/// Every annex in the state directory, sorted by task id.
pub fn read_all(state_dir: &Path) -> Vec<Annex> {
    let dir = agents_dir(state_dir);
    let mut out: Vec<Annex> = match std::fs::read_dir(&dir) {
        Ok(entries) => entries
            .flatten()
            .map(|entry| entry.path())
            .filter(|file| file.extension().map(|ext| ext == "json").unwrap_or(false))
            .filter_map(|file| std::fs::read_to_string(&file).ok())
            .filter_map(|text| serde_json::from_str::<Annex>(&text).ok())
            .collect(),
        Err(_) => Vec::new(),
    };
    out.sort_by(|a, b| a.task.cmp(&b.task));
    out
}

/// The tmux user options that mirror the annex. Set through `tmux set-option`
/// so `tmux ls -F '#{session_name} #{@metronome_phase}'` costs one fork and no
/// file parsing. A session that does not exist is not an error: the annex file
/// is the record and tmux is the fast reader in front of it.
pub fn tmux_options(annex: &Annex) -> Vec<(String, String)> {
    let mut options = vec![
        ("@metronome_task".to_string(), annex.task.clone()),
        ("@metronome_role".to_string(), annex.role.clone()),
        ("@metronome_phase".to_string(), annex.phase.clone()),
        ("@metronome_started".to_string(), annex.started_at.to_string()),
        ("@metronome_tokens".to_string(), annex.tokens.total().to_string()),
        ("@metronome_updated".to_string(), annex.updated_at.to_string()),
    ];
    if let Some(model) = &annex.model {
        options.push(("@metronome_model".to_string(), model.clone()));
    }
    if let Some(progress) = &annex.progress {
        options.push(("@metronome_progress".to_string(), progress.clone()));
    }
    options
}

/// Best effort: a missing `tmux`, a closed session or a refused option must not
/// turn a report into a failure.
pub fn set_tmux_options(session: &str, annex: &Annex) {
    for (key, value) in tmux_options(annex) {
        let _ = std::process::Command::new("tmux")
            .args(["set-option", "-t", session, &key, &value])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_state(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("metronome-annex-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn a_report_round_trips_through_the_file() {
        let state = temp_state("roundtrip");
        let mut record = Annex::new("T-20261202-ab12", "running");
        record.model = Some("opencode-go/mimo-v2.5-high".to_string());
        record.progress = Some("3/5 checks green".to_string());
        record.tokens = Tokens { input: 1200, output: 300 };
        let written = write(&state, &record).expect("write");
        assert_eq!(written, path(&state, "T-20261202-ab12"));
        let read_back = read(&state, "T-20261202-ab12").expect("read");
        assert_eq!(read_back, record);
        assert_eq!(read_back.tokens.total(), 1500);
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn the_annex_carries_the_task_the_phase_and_the_tokens_as_tmux_options() {
        let mut record = Annex::new("T-20261202-cd34", "verifying");
        record.tokens = Tokens { input: 40, output: 2 };
        let options: std::collections::BTreeMap<_, _> = tmux_options(&record).into_iter().collect();
        assert_eq!(options["@metronome_task"], "T-20261202-cd34");
        assert_eq!(options["@metronome_phase"], "verifying");
        assert_eq!(options["@metronome_tokens"], "42");
        assert_eq!(options["@metronome_started"], record.started_at.to_string());
    }

    #[test]
    fn every_annex_in_the_directory_is_read_and_sorted() {
        let state = temp_state("all");
        for (task, phase) in [("T-2", "done"), ("T-1", "running")] {
            write(&state, &Annex::new(task, phase)).unwrap();
        }
        let all = read_all(&state);
        assert_eq!(all.iter().map(|a| a.task.as_str()).collect::<Vec<_>>(), vec!["T-1", "T-2"]);
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn elapsed_is_computed_from_the_recorded_start() {
        let mut record = Annex::new("T-3", "running");
        record.started_at = 1_000;
        assert_eq!(record.elapsed(4_661), 3_661);
        assert_eq!(elapsed_text(record.elapsed(4_661)), "1:01:01");
        assert_eq!(record.elapsed(10), 0);
    }

    #[test]
    fn the_documented_phases_are_the_closed_set() {
        for phase in PHASES {
            assert_eq!(Annex::new("T-4", phase).phase, phase);
            assert!(phase_ok(phase), "{phase} must be accepted");
        }
        assert!(!phase_ok("finished"));
        assert!(PHASES.len() == 5);
    }
}
