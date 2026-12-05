//! The task's own checks: the only proof a turn is done.
//!
//! A backend saying "finished" is a claim; the declared `checks` are the verdict.
//! They run in the task's working tree, their output is bounded but keeps BOTH
//! ends (a runner names the failing assertion on its last line), and the report
//! is written to `<state>/checks/<task>.json` so the next reader does not have to
//! re-run anything to know what happened.

use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::time::Instant;

/// How much of one stream the report keeps, in characters.
pub const MAX_OUTPUT: usize = 8000;
/// The join a cut report carries, on one line so a log stays greppable.
pub const CUT_MARKER: &str = "\n... (the middle of this output was truncated) ...\n";
/// A check that runs longer than this is killed and reported red.
pub const DEFAULT_TIMEOUT_SECS: u64 = 600;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Result_ {
    pub command: String,
    pub code: Option<i32>,
    pub ok: bool,
    pub duration_ms: u64,
    pub timed_out: bool,
    pub stdout: String,
    pub stderr: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Report {
    pub task: String,
    pub ok: bool,
    pub ran: usize,
    pub failed: Vec<String>,
    pub results: Vec<Result_>,
    pub ran_at: u64,
}

impl Report {
    /// The one line a failure carries: the failing command, its exit code and the
    /// last thing it printed -- which is where a runner names the assertion.
    pub fn failure(&self) -> Option<String> {
        let first = self.results.iter().find(|result| !result.ok)?;
        let how = if first.timed_out {
            "timeout".to_string()
        } else {
            first
                .code
                .map(|code| format!("exited {code}"))
                .unwrap_or_else(|| "killed".to_string())
        };
        let mut line = format!("check failed: {} ({how})", first.command);
        for stream in [&first.stderr, &first.stdout] {
            if let Some(last) = stream.lines().rev().map(str::trim).find(|line| !line.is_empty()) {
                line.push_str(&format!(" | {last}"));
                break;
            }
        }
        Some(line)
    }
}

/// `text` bounded to `limit` characters, keeping both ends.
pub fn bound(text: &str, limit: usize) -> String {
    if text.chars().count() <= limit {
        return text.to_string();
    }
    if limit <= CUT_MARKER.len() + 2 {
        return text.chars().take(limit).collect();
    }
    let budget = limit - CUT_MARKER.len();
    let head: String = text.chars().take(budget / 2).collect();
    let tail: String = text.chars().rev().take(budget - budget / 2).collect::<Vec<char>>()
        .into_iter().rev().collect();
    format!("{head}{CUT_MARKER}{tail}")
}

pub fn report_path(state_dir: &Path, task: &str) -> PathBuf {
    state_dir.join("checks").join(format!("{task}.json"))
}

/// Run every declared check in `cwd`, write the report, and return it.
pub fn run(
    state_dir: &Path,
    task: &str,
    cwd: &str,
    commands: &[String],
    timeout_secs: u64,
) -> Result<Report, String> {
    let mut results = Vec::new();
    for command in commands {
        let started = Instant::now();
        let output = std::process::Command::new("timeout")
            .args([timeout_secs.to_string().as_str(), "sh", "-c", command])
            .current_dir(cwd)
            .output()
            .map_err(|err| format!("cannot run check {command:?}: {err}"))?;
        let stdout = String::from_utf8_lossy(&output.stdout).to_string();
        let stderr = String::from_utf8_lossy(&output.stderr).to_string();
        results.push(Result_ {
            command: command.clone(),
            code: output.status.code(),
            // 124 is `timeout`'s own code: the check was killed, not red on its own.
            ok: output.status.success(),
            duration_ms: started.elapsed().as_millis() as u64,
            timed_out: output.status.code() == Some(124),
            stdout: bound(&stdout, MAX_OUTPUT),
            stderr: bound(&stderr, MAX_OUTPUT),
        });
    }
    let failed: Vec<String> = results
        .iter()
        .filter(|result| !result.ok)
        .map(|result| result.command.clone())
        .collect();
    let report = Report {
        task: task.to_string(),
        ok: failed.is_empty(),
        ran: results.len(),
        failed,
        results,
        ran_at: crate::annex::now(),
    };

    let path = report_path(state_dir, task);
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|err| format!("cannot create {}: {err}", dir.display()))?;
    }
    let text = serde_json::to_string_pretty(&report).map_err(|err| format!("cannot encode the report: {err}"))?;
    std::fs::write(&path, text + "\n").map_err(|err| format!("cannot write {}: {err}", path.display()))?;
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn workspace(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("metronome-checks-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn a_green_check_is_the_only_proof_of_done() {
        let state = workspace("green");
        let report = run(&state, "T-1", state.to_str().unwrap(), &["true".to_string()], 5).unwrap();
        assert!(report.ok);
        assert_eq!(report.ran, 1);
        assert!(report.failed.is_empty());
        assert!(report_path(&state, "T-1").is_file());
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn a_red_check_names_its_command_and_its_last_line() {
        let state = workspace("red");
        // Enough lines to pass the bound, so the cut and the tail are both real.
        let noisy = "i=1; while [ $i -le 3000 ]; do echo \"noise line $i\"; i=$((i+1)); done; echo 'ASSERT the thing failed'; exit 3";
        let report = run(&state, "T-2", state.to_str().unwrap(), &[noisy.to_string()], 10).unwrap();
        assert!(!report.ok);
        let failure = report.failure().expect("a failure line");
        assert!(failure.contains("exited 3"), "{failure}");
        assert!(failure.contains("ASSERT the thing failed"), "{failure}");
        // The report on disk carries the tail too, and stays bounded.
        let text = std::fs::read_to_string(report_path(&state, "T-2")).unwrap();
        assert!(text.contains("ASSERT the thing failed"), "{text}");
        assert!(text.contains("was truncated"), "{text}");
        assert!(text.len() < 20_000, "the report stays bounded: {}", text.len());
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn a_check_that_hangs_is_killed_and_reported_red() {
        let state = workspace("hangs");
        let report = run(&state, "T-3", state.to_str().unwrap(), &["sleep 30".to_string()], 1).unwrap();
        assert!(!report.ok);
        assert!(report.results[0].timed_out, "{:?}", report.results[0]);
        assert!(report.failure().unwrap().contains("timeout"));
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn the_bound_keeps_both_ends_and_never_exceeds_the_limit() {
        let text = format!("{}{}", "h".repeat(5_000), "the last line");
        let bounded = bound(&text, 200);
        assert!(bounded.chars().count() <= 200, "{}", bounded.chars().count());
        assert!(bounded.starts_with('h'));
        assert!(bounded.ends_with("the last line"));
        assert!(bounded.contains("was truncated"));
        assert_eq!(bound("short", 200), "short");
    }

    #[test]
    fn the_report_round_trips_through_its_file() {
        let state = workspace("json");
        run(&state, "T-4", state.to_str().unwrap(), &["true".to_string(), "false".to_string()], 5).unwrap();
        let text = std::fs::read_to_string(report_path(&state, "T-4")).unwrap();
        let parsed: Report = serde_json::from_str(&text).unwrap();
        assert_eq!(parsed.task, "T-4");
        assert_eq!(parsed.ran, 2);
        assert_eq!(parsed.failed, vec!["false".to_string()]);
        let _ = std::fs::remove_dir_all(&state);
    }
}
