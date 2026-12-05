//! One turn, in one session, recorded in one annex.
//!
//! `metronome run` is the wrapper the supervisor launches inside
//! `metronome/<task>`: it renders the task into a prompt, runs the configured
//! backend with that prompt on stdin, streams the backend's output to a log,
//! reads the tokens it reports, and leaves the annex saying `done` or `blocked`.
//!
//! Nothing about the model is hard-coded: the command is a template, so the same
//! wrapper drives `maki -p`, `claude -p` or a script used by the tests.

use crate::annex::{self, Annex, Tokens};
use crate::checks;
use crate::plan::Task;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// The backend used when the caller names none.
pub const DEFAULT_COMMAND: &str = "maki -p --output-format stream-json";

/// The task as a prompt: what to change, what must be true, what proves it, and
/// what a human said when they woke the session.
pub fn render_prompt(task: &Task, role: &str, message: &str) -> String {
    let mut out = String::new();
    out.push_str(&format!("You are the {role} for task {}.\n\n", task.id));
    out.push_str(&format!("Title: {}\n\n", task.title));
    out.push_str("Change these files:\n");
    for path in &task.files {
        out.push_str(&format!("- {path}\n"));
    }
    if !task.may_change.is_empty() {
        out.push_str("\nYou may also change:\n");
        for path in &task.may_change {
            out.push_str(&format!("- {path}\n"));
        }
    }
    if !task.unchanged_files.is_empty() {
        out.push_str("\nDo not change:\n");
        for path in &task.unchanged_files {
            out.push_str(&format!("- {path}\n"));
        }
    }
    out.push_str("\nDone means:\n");
    for line in &task.acceptance {
        out.push_str(&format!("- {line}\n"));
    }
    out.push_str("\nProve it by running:\n");
    for line in &task.checks {
        out.push_str(&format!("- {line}\n"));
    }
    out.push_str("\nCommit your work on the task's branch. Do not open a pull request.\n");
    if !message.trim().is_empty() {
        out.push_str(&format!("\nA human woke this session with:\n{}\n", message.trim()));
    }
    out
}

/// The tokens a backend reported, summed over every usage block in its stream.
///
/// A backend that prints nothing parseable reports zero rather than failing: the
/// count is information, not a verdict.
pub fn parse_usage(text: &str) -> Tokens {
    let mut tokens = Tokens::default();
    for key in ["input_tokens", "output_tokens"] {
        let mut rest = text;
        while let Some(at) = rest.find(&format!("\"{key}\"")) {
            rest = &rest[at + key.len() + 2..];
            let mut chars = rest.char_indices().filter(|(_, c)| !c.is_whitespace());
            if chars.next().map(|(_, c)| c) != Some(':') {
                continue;
            }
            let digits: String = rest
                .chars()
                .skip_while(|c| !c.is_ascii_digit())
                .take_while(|c| c.is_ascii_digit())
                .collect();
            if let Ok(value) = digits.parse::<u64>() {
                if key == "input_tokens" {
                    tokens.input += value;
                } else {
                    tokens.output += value;
                }
            }
        }
    }
    tokens
}

pub struct Outcome {
    pub annex: Annex,
    pub log: PathBuf,
    pub checks: Option<checks::Report>,
}

/// Run one turn for `task`. The command's first word resolves against `PATH`.
pub fn run_turn(
    state_dir: &Path,
    task: &Task,
    role: &str,
    command: &str,
    model: Option<String>,
    session: String,
    cwd: &str,
    timeout_secs: u64,
) -> Result<Outcome, String> {
    run_turn_with(state_dir, task, role, command, model, session, cwd, timeout_secs, "")
}

/// One turn, with the instruction that woke the session appended to the prompt.
#[allow(clippy::too_many_arguments)]
pub fn run_turn_with(
    state_dir: &Path,
    task: &Task,
    role: &str,
    command: &str,
    model: Option<String>,
    session: String,
    cwd: &str,
    timeout_secs: u64,
    message: &str,
) -> Result<Outcome, String> {
    let prompt = render_prompt(task, role, message);
    let runs = state_dir.join("runs").join(&task.id);
    std::fs::create_dir_all(&runs).map_err(|err| format!("cannot create {}: {err}", runs.display()))?;
    let log = runs.join(format!("turn-{}.log", annex::now_millis()));
    let prompt_file = runs.join("prompt.txt");
    std::fs::write(&prompt_file, &prompt)
        .map_err(|err| format!("cannot write {}: {err}", prompt_file.display()))?;

    // The annex says "running" before the backend starts, so a supervisor never
    // double-launches a task between the spawn and the first output line.
    let mut record = Annex::new(&task.id, "running");
    record.role = role.to_string();
    record.session = session.clone();
    record.model = model;
    annex::write(state_dir, &record)?;
    annex::set_tmux_options(&session, &record);

    let stdin = std::fs::File::open(&prompt_file).map_err(|err| format!("cannot read the prompt: {err}"))?;
    let output = std::fs::File::create(&log).map_err(|err| format!("cannot write {}: {err}", log.display()))?;
    let errors = output.try_clone().map_err(|err| format!("cannot clone the log handle: {err}"))?;

    if command.trim().is_empty() {
        return Err("the backend command is empty".to_string());
    }
    // The template is a shell string, so a caller can quote an argument with a
    // space or chain a probe: `/bin/sh -c` is the only honest reading of it.
    let status = Command::new("sh")
        .arg("-c")
        .arg(command)
        .stdin(Stdio::from(stdin))
        .stdout(Stdio::from(output))
        .stderr(Stdio::from(errors))
        .status()
        .map_err(|err| format!("cannot run the backend: {err}"))?;

    let text = std::fs::read_to_string(&log).unwrap_or_default();
    record.updated_at = annex::now();
    record.tokens = parse_usage(&text);
    let mut verdict = None;
    if status.success() {
        // A finished turn is a claim; the task's own checks are the verdict.
        record.phase = "verifying".to_string();
        record.progress = Some("checks running".to_string());
        annex::write(state_dir, &record)?;
        annex::set_tmux_options(&session, &record);
        let report = checks::run(state_dir, &task.id, cwd, &task.checks, timeout_secs)?;
        record.updated_at = annex::now();
        if report.ok {
            record.phase = "done".to_string();
            record.progress = Some(format!("{} check(s) green", report.ran));
        } else {
            record.phase = "blocked".to_string();
            record.progress = report.failure();
        }
        verdict = Some(report);
    } else {
        // A failed turn parks the task where a human will look at it instead of
        // letting the scheduler burn the same turn again.
        record.phase = "blocked".to_string();
        record.progress = Some(format!("turn failed: {}", status.code().map(|c| c.to_string()).unwrap_or_else(|| "killed".to_string())));
    }
    annex::write(state_dir, &record)?;
    annex::set_tmux_options(&session, &record);
    Ok(Outcome { annex: record, log, checks: verdict })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn task() -> Task {
        Task {
            id: "T-20261202-abcd".to_string(),
            title: "a wrapper that records its turn".to_string(),
            epic: None,
            depends_on: Vec::new(),
            files: vec!["engine/src/run.rs".to_string()],
            may_change: vec!["docs/agent-sessions.md".to_string()],
            unchanged_files: vec!["maki/init.lua".to_string()],
            acceptance: vec!["the annex says done".to_string()],
            checks: vec!["true".to_string()],
            base_ref: None,
            role: None,
        }
    }

    #[test]
    fn the_prompt_names_the_files_the_acceptance_and_the_checks() {
        let prompt = render_prompt(&task(), "implementer", "");
        assert!(prompt.contains("You are the implementer for task T-20261202-abcd."));
        assert!(prompt.contains("- engine/src/run.rs"));
        assert!(prompt.contains("You may also change:"));
        assert!(prompt.contains("Do not change:"));
        assert!(prompt.contains("- the annex says done"));
        assert!(prompt.contains("Prove it by running:"), "{prompt}");
        assert!(prompt.contains("- true"), "{prompt}");
    }

    #[test]
    fn a_wake_up_message_reaches_the_prompt() {
        let prompt = render_prompt(&task(), "implementer", "the check tests/docs.sh is yours now");
        assert!(prompt.contains("A human woke this session with:"), "{prompt}");
        assert!(prompt.contains("the check tests/docs.sh is yours now"), "{prompt}");
    }

    #[test]
    fn usage_is_summed_over_every_block_and_ignores_noise() {
        let stream = r#"{"type":"text","text":"input_tokens is a word here"}
{"usage":{"input_tokens": 100, "output_tokens": 20}}
{"usage":{"input_tokens": 50, "output_tokens": 5}}"#;
        let tokens = parse_usage(stream);
        assert_eq!(tokens.input, 150);
        assert_eq!(tokens.output, 25);
        assert_eq!(tokens.total(), 175);
    }

    #[test]
    fn a_stream_without_usage_reports_zero() {
        assert_eq!(parse_usage("plain text, no counters"), Tokens::default());
    }

    #[test]
    fn a_turn_that_fails_parks_the_task_as_blocked() {
        let state = std::env::temp_dir().join(format!("metronome-run-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&state);
        std::fs::create_dir_all(&state).unwrap();
        let outcome = run_turn(&state, &task(), "implementer", "false", None, "metronome/T-20261202-abcd".to_string(), state.to_str().unwrap(), 5)
            .expect("the wrapper must not fail on a failed turn");
        assert_eq!(outcome.annex.phase, "blocked");
        assert!(outcome.log.exists());
        let stored = annex::read(&state, "T-20261202-abcd").expect("annex");
        assert_eq!(stored.phase, "blocked");
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn a_turn_that_succeeds_records_its_tokens() {
        let state = std::env::temp_dir().join(format!("metronome-run-ok-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&state);
        std::fs::create_dir_all(&state).unwrap();
        let command = r#"sh -c cat; printf '{"usage":{"input_tokens":7,"output_tokens":3}}\n'"#;
        let outcome = run_turn(&state, &task(), "implementer", command, Some("m".to_string()), "metronome/T-20261202-abcd".to_string(), state.to_str().unwrap(), 5)
            .expect("run");
        assert_eq!(outcome.annex.phase, "done");
        assert_eq!(outcome.annex.tokens.total(), 10);
        assert_eq!(outcome.annex.model.as_deref(), Some("m"));
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn the_prompt_reaches_the_backend_on_stdin() {
        let state = std::env::temp_dir().join(format!("metronome-run-stdin-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&state);
        std::fs::create_dir_all(&state).unwrap();
        let outcome = run_turn(&state, &task(), "implementer", "cat", None, "s".to_string(), state.to_str().unwrap(), 5).expect("run");
        let log = std::fs::read_to_string(&outcome.log).unwrap();
        assert!(log.contains("You are the implementer for task T-20261202-abcd."), "{log}");
        let _ = std::fs::remove_dir_all(&state);
    }
}
