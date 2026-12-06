//! The tmux substrate: one session per agent, and nothing else.
//!
//! Every call is best effort in the sense that a machine without tmux still gets
//! a working board -- but a machine without tmux cannot start an agent, so
//! `spawn` reports the failure instead of pretending.

use std::process::{Command, Stdio};

pub fn available() -> bool {
    Command::new("tmux")
        .arg("-V")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

/// The live session names, or an empty list when there is no server: a stopped
/// tmux server means no agent is running, which is exactly what an empty list
/// says.
pub fn sessions() -> Vec<String> {
    let output = match Command::new("tmux")
        .args(["list-sessions", "-F", "#{session_name}"])
        .stderr(Stdio::null())
        .output()
    {
        Ok(output) if output.status.success() => output,
        _ => return Vec::new(),
    };
    String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(|line| line.trim().to_string())
        .filter(|line| !line.is_empty())
        .collect()
}

/// Whether the session is already there (a parked agent still holds its name).
pub fn has_session(session: &str) -> bool {
    Command::new("tmux")
        .args(["has-session", "-t", session])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

/// The `METRONOME_*` variables the engine carries, handed to the session.
///
/// A session is not a fork: tmux starts it from the server's environment, so a
/// variable the launcher exports never reaches the agent on its own, and an
/// agent that cannot find its state directory can neither ask a question nor
/// report. Passing them explicitly is the only honest way across that boundary.
pub fn carried_env() -> Vec<(String, String)> {
    std::env::vars()
        .filter(|(key, _)| key.starts_with("METRONOME_"))
        .collect()
}

/// Start a detached session running `command` (a shell string) in `cwd`.
pub fn spawn(session: &str, cwd: &str, command: &str) -> Result<(), String> {
    let mut args: Vec<String> = vec!["new-session".into(), "-d".into(), "-s".into(), session.into()];
    for (key, value) in carried_env() {
        args.push("-e".into());
        args.push(format!("{key}={value}"));
    }
    args.extend(["-c".into(), cwd.into(), command.into()]);
    let status = Command::new("tmux")
        .args(&args)
        .status()
        .map_err(|err| format!("cannot run tmux: {err}"))?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("tmux refused to start {session}"))
    }
}

/// Quote a word for `/bin/sh`, so an argument with a space survives tmux.
pub fn shell_quote(word: &str) -> String {
    if !word.is_empty() && word.chars().all(|c| c.is_ascii_alphanumeric() || "-_./=:@".contains(c)) {
        return word.to_string();
    }
    format!("'{}'", word.replace('\'', r#"'\''"#))
}
