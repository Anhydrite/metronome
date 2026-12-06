//! A session that parks instead of dying.
//!
//! One agent, one tmux session, and that session outlives its turn: when the work
//! is done the process waits -- `tmux wait-for` on its own channel -- so the next
//! instruction needs no restart and no lost transcript. A human (or the primary
//! session) wakes it with `metronome send`, which appends to the task's inbox and
//! signals the channel.
//!
//! Two failures are made visible rather than silent: a `send` that nobody is
//! listening for says so (the session is gone, `tick` will mark it `dead`), and a
//! message is drained before it is acted on, so a crash cannot replay it.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub fn inbox_path(state_dir: &Path, task: &str) -> PathBuf {
    state_dir.join("inbox").join(format!("{task}.jsonl"))
}

pub fn channel(task: &str) -> String {
    format!("metronome/{task}")
}

/// Append one instruction and wake the session. The file is written first, so a
/// session that wakes and drains always sees the message that woke it.
pub fn send(state_dir: &Path, task: &str, message: &str) -> Result<PathBuf, String> {
    let path = inbox_path(state_dir, task);
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|err| format!("cannot create {}: {err}", dir.display()))?;
    }
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .map_err(|err| format!("cannot open {}: {err}", path.display()))?;
    let line = serde_json::json!({ "message": message, "at": crate::annex::now() }).to_string();
    writeln!(file, "{line}").map_err(|err| format!("cannot write {}: {err}", path.display()))?;
    file.flush().map_err(|err| format!("cannot flush {}: {err}", path.display()))?;

    // `tmux wait-for -S` succeeds even when nobody waits, so the session is
    // checked, not the signal: a queued message with no reader is exactly what an
    // operator must be told, because `tick` is about to call the task `dead`.
    let listening = Command::new("tmux")
        .args(["has-session", "-t", &crate::annex::session_name(task)])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false);
    let _ = Command::new("tmux")
        .args(["wait-for", "-S", &channel(task)])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    if !listening {
        return Err(format!(
            "no session {} is listening: the message is queued at {}, and `metronome tick` will report {task} dead",
            crate::annex::session_name(task),
            path.display()
        ));
    }
    Ok(path)
}

/// Take every queued message, leaving the file empty: an instruction is acted on
/// once, even if the process is restarted.
pub fn drain(state_dir: &Path, task: &str) -> Vec<String> {
    let path = inbox_path(state_dir, task);
    let text = std::fs::read_to_string(&path).unwrap_or_default();
    if text.trim().is_empty() {
        return Vec::new();
    }
    let messages: Vec<String> = text
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .filter_map(|value| value.get("message").and_then(|message| message.as_str()).map(str::to_string))
        .collect();
    let _ = std::fs::write(&path, "");
    messages
}

/// How long one park lasts before the loop re-reads its inbox.
///
/// `tmux wait-for -S` on a channel with no waiter is not queued by tmux, so a
/// message sent in the instant between a turn ending and the session parking
/// would otherwise be lost until a restart. A bounded park turns that race into
/// at most [`PARK_SECS`] of latency: the loop drains again on every wake, whether
/// a signal caused it or not.
pub const PARK_SECS: u64 = 5;

/// Park for one slot, then return so the caller drains again. A missing tmux, a
/// stopped server or a lost signal all end the same way: a short sleep, no spin.
pub fn wait(task: &str) {
    let status = Command::new("timeout")
        .args([PARK_SECS.to_string().as_str(), "tmux", "wait-for", &channel(task)])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    if !matches!(status, Ok(status) if status.success()) {
        std::thread::sleep(std::time::Duration::from_millis(200));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("metronome-serve-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn a_message_is_queued_before_it_is_announced() {
        let dir = state("queue");
        // No tmux server is not a failure of the queue: the message must be on
        // disk before the wake-up is attempted.
        let _ = send(&dir, "T-1", "next step please");
        let text = std::fs::read_to_string(inbox_path(&dir, "T-1")).unwrap();
        assert!(text.contains("next step please"), "{text}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn draining_takes_each_message_once() {
        let dir = state("drain");
        for message in ["first", "second"] {
            let _ = send(&dir, "T-2", message);
        }
        assert_eq!(drain(&dir, "T-2"), vec!["first".to_string(), "second".to_string()]);
        assert!(drain(&dir, "T-2").is_empty(), "a message is acted on once");
        assert_eq!(std::fs::read_to_string(inbox_path(&dir, "T-2")).unwrap(), "");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_empty_or_missing_inbox_is_not_an_error() {
        let dir = state("empty");
        assert!(drain(&dir, "T-3").is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
