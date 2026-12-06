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
#[cfg(test)]
pub fn render_prompt(task: &Task, role: &str, message: &str) -> String {
    render_prompt_with(task, role, message, None)
}

/// The same prompt, framed by what the repository decided to add for this role.
/// The shipped words are never replaced -- a repository can say more, not less --
/// so a hook that forgets the contract cannot hollow it out.
pub fn render_prompt_with(
    task: &Task,
    role: &str,
    message: &str,
    prompts: Option<&crate::prompts::Prompts>,
) -> String {
    let (prefix, suffix) = match prompts {
        Some(prompts) => prompts.for_role(role),
        None => (None, None),
    };
    let mut out = String::new();
    if let Some(prefix) = &prefix {
        out.push_str(prefix);
        out.push_str("\n\n");
    }
    out.push_str(&format!("You are the {role} for task {}.\n\n", task.id));
    out.push_str(&format!("Title: {}\n\n", task.title));
    if task.is_ops() {
        // An operation has no diff and no branch. Saying so in the prompt is what
        // keeps an agent from inventing a commit to look productive.
        out.push_str("This is an operation on the running system, not a change to the code.\n");
        if let Some(command) = &task.command {
            out.push_str(&format!("The command that performs and proves it:\n`{command}`\n"));
        }
        out.push_str("\nDone means:\n");
        for line in &task.acceptance {
            out.push_str(&format!("- {line}\n"));
        }
        out.push_str(
            "\nWork in the repository you were given, in place. Do not create a branch,\n\
             do not commit, do not open a pull request. Report what the command printed:\n\
             its exit code and its output are the evidence a human will read. If the\n\
             operation needs a decision that is not yours, ask with `metronome ask`.\n",
        );
        if !message.trim().is_empty() {
            out.push_str(&format!("\nA human woke this session with:\n{}\n", message.trim()));
        }
        if let Some(suffix) = &suffix {
            out.push_str("\n");
            out.push_str(suffix);
            out.push_str("\n");
        }
        return out;
    }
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
    out.push_str(
        "\nCommit your work on the task's branch. Do not open a pull request.\n\
         Do not merge, rebase onto or cherry-pick from another branch: this turn owns\n\
         one branch, cut from the base. If a file you need is not here, stop and say\n\
         which one is missing instead of reaching for it.\n",
    );
    if !message.trim().is_empty() {
        out.push_str(&format!("\nA human woke this session with:\n{}\n", message.trim()));
    }
    if let Some(suffix) = &suffix {
        out.push_str("\n");
        out.push_str(suffix);
        out.push_str("\n");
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
    /// The worktree the turn ran in, when it ran in one.
    pub worktree: Option<PathBuf>,
    /// The commit the turn produced, when it produced one.
    pub commit: Option<String>,
}

/// Everything one turn needs, named once: a caller that grows a parameter does
/// not silently reorder another.
pub struct Turn<'a> {
    pub state_dir: &'a Path,
    pub task: &'a Task,
    pub role: &'a str,
    pub command: &'a str,
    pub model: Option<String>,
    pub session: String,
    pub cwd: &'a str,
    pub timeout_secs: u64,
    /// What a human said when they woke the session; empty for the first turn.
    pub message: &'a str,
    /// The repository to give the task its own worktree in, when it has one.
    pub repo: Option<&'a Path>,
    pub base_ref: &'a str,
}

/// Run one turn for `task`. The command's first word resolves against `PATH`.
/// Run one turn for `task`.
pub fn run(turn: Turn) -> Result<Outcome, String> {
    let Turn {
        state_dir,
        task,
        role,
        command,
        model,
        session,
        cwd,
        timeout_secs,
        message,
        repo,
        base_ref,
    } = turn;

    // A task with a repository gets its own worktree and branch; a task without
    // one runs where the caller pointed, which is what the tests use.
    let (cwd_path, worktree) = match repo {
        // An operation is not a change: there is no branch to cut, so it works in
        // the repository the human named, not in a copy of it.
        Some(repo) if task.is_ops() => (repo.display().to_string(), None),
        Some(repo) => {
            let path = crate::worktree::ensure(repo, state_dir, &task.id, base_ref)?;
            (path.display().to_string(), Some(path))
        }
        None => (cwd.to_string(), None),
    };
    let cwd = cwd_path.as_str();

    let prompts = crate::prompts::load(&crate::prompts::path_for(cwd)).map_err(|err| err.to_string())?;
    let prompt = render_prompt_with(task, role, message, prompts.as_ref());
    let runs = state_dir.join("runs").join(&task.id);
    std::fs::create_dir_all(&runs).map_err(|err| format!("cannot create {}: {err}", runs.display()))?;
    let log = runs.join(format!("turn-{}.log", annex::now_millis()));
    let prompt_file = runs.join("prompt.txt");
    std::fs::write(&prompt_file, &prompt)
        .map_err(|err| format!("cannot write {}: {err}", prompt_file.display()))?;

    // The annex says "running" before the backend starts, so a supervisor never
    // double-launches a task between the spawn and the first output line.
    let mut record = Annex::new(&task.id, "running");
    // The attempt counter survives a re-plan: it is what stops the engine from
    // retrying a task forever.
    record.attempts = annex::read(state_dir, &task.id).map(|prev| prev.attempts + 1).unwrap_or(1);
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
        // The child needs to know which task it is and where the state lives, or
        // an agent that calls `metronome ask` cannot: the session's environment is
        // not the engine's, and a variable the engine knows is not a variable the
        // backend has.
        .env("METRONOME_STATE_DIR", state_dir)
        .env("METRONOME_TASK", &task.id)
        .env("METRONOME_PLAN", &prompt_file)
        // The backend must work in the task's worktree, not wherever `metronome`
        // happened to be started: a turn that writes into the wrong tree is a
        // turn whose checks are red for the wrong reason.
        .current_dir(cwd)
        .stdin(Stdio::from(stdin))
        .stdout(Stdio::from(output))
        .stderr(Stdio::from(errors))
        .status()
        .map_err(|err| format!("cannot run the backend: {err}"))?;

    let text = std::fs::read_to_string(&log).unwrap_or_default();
    record.updated_at = annex::now();
    record.tokens = parse_usage(&text);
    // The child writes to the annex too -- it asks, it answers, it reports. This
    // record was read before the turn started, so writing it back as it stands
    // would erase the question the turn just asked, and the board would report a
    // silent blocked task where a human is actually expected.
    if let Ok(latest) = annex::read(state_dir, &task.id) {
        record.questions = latest.questions;
        record.answers = latest.answers;
        record.reviews = latest.reviews;
        record.review = latest.review;
        record.deployed = latest.deployed;
    }
    // An open question is not a failure and not a finished task: the turn parked
    // itself on purpose, and only an answer can move it.
    let waiting = record.questions.len() > record.answers.len();
    let mut verdict = None;
    // The turn's work is committed on its own branch, with the task named, and
    // only when there is something to commit. The commit happens before the
    // verdict: the convergence compares a diff, and a diff needs a commit.
    let mut commit = None;
    if let Some(path) = &worktree {
        if status.success() {
            commit = crate::worktree::commit_declared(path, &task.id, message, &task.files)?;
        }
    }
    if status.success() && waiting {
        record.phase = "blocked".to_string();
        record.progress = Some(format!(
            "waiting on an answer to: {}",
            record.questions.last().cloned().unwrap_or_default()
        ));
    } else if status.success() {
        // A finished turn is a claim; two things are the verdict, and both must
        // hold: the task's own checks, and the diff staying inside the plan. A
        // green check on a file nobody declared is not a finished task.
        record.phase = "verifying".to_string();
        record.progress = Some("checks running".to_string());
        annex::write(state_dir, &record)?;
        annex::set_tmux_options(&session, &record);
        let divergence = match &worktree {
            // A merge commit above the base means the turn pulled in work nobody
            // declared. Say that before comparing files, because the file list
            // of a merge is long and says nothing about what was intended.
            Some(path) => match crate::worktree::merges_since(path, base_ref) {
                Ok(merges) if !merges.is_empty() => Some(format!(
                    "the task branch holds a merge the plan never declared: {}",
                    merges.join(", ")
                )),
                Ok(_) => match crate::converge::changed(path, base_ref) {
                    Ok(files) => crate::converge::compare(&files, task).reason(),
                    Err(err) => Some(format!("convergence unreadable: {err}")),
                },
                Err(err) => Some(format!("convergence unreadable: {err}")),
            },
            None => None,
        };
        // The proof is the operation's own command for an ops task: it both does
        // the work and prints what happened, so a green report *is* the evidence.
        let proofs = task.proofs();
        let report = checks::run(state_dir, &task.id, cwd, &proofs, timeout_secs)?;
        record.updated_at = annex::now();
        match (divergence, report.ok) {
            (Some(reason), _) => {
                record.phase = "blocked".to_string();
                record.progress = Some(reason);
            }
            (None, true) => {
                record.phase = "done".to_string();
                record.progress = Some(if task.is_ops() {
                    // An operation has no suite: what went green is the command.
                    format!("operation green ({})", task.command.clone().unwrap_or_default())
                } else {
                    format!("{} check(s) green", report.ran)
                });
            }
            (None, false) => {
                record.phase = "blocked".to_string();
                record.progress = report.failure();
            }
        }
        verdict = Some(report);
    } else {
        // A failed turn is parked, and typed: the cause decides whether waiting
        // helps and, when the provider announces a window, *when* to come back.
        let failure = crate::recover::classify(&text);
        record.phase = "blocked".to_string();
        record.failure = Some(failure.cause.clone());
        record.progress = Some(if failure.message.is_empty() {
            format!("turn failed ({})", failure.cause)
        } else {
            failure.message.clone()
        });
        if failure.transient && record.attempts < crate::recover::MAX_ATTEMPTS {
            record.next_attempt_at =
                Some(annex::now() + crate::recover::wait_secs(&failure, record.attempts));
        }
    }
    if let Some(sha) = &commit {
        record.progress = Some(format!(
            "{} · {}",
            record.progress.clone().unwrap_or_default(),
            &sha[..7.min(sha.len())]
        ));
    }
    annex::write(state_dir, &record)?;
    annex::set_tmux_options(&session, &record);
    Ok(Outcome { annex: record, log, checks: verdict, worktree, commit })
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
            ..Default::default()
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
        assert!(prompt.contains("Do not merge, rebase onto or cherry-pick"), "{prompt}");
        assert!(prompt.contains("stop and say"), "the prompt says what to do instead: {prompt}");
    }

    #[test]
    fn the_repository_can_frame_a_role_without_replacing_the_contract() {
        let prompts = crate::prompts::Prompts {
            prefix: Some("every turn reads this".to_string()),
            suffix: None,
            roles: [(
                "reviewer".to_string(),
                crate::prompts::RolePrompts {
                    prefix: Some("reviewers read this".to_string()),
                    suffix: Some("say `blocking` or `fine`".to_string()),
                },
            )]
            .into_iter()
            .collect(),
        };
        let prompt = render_prompt_with(&task(), "reviewer", "", Some(&prompts));
        assert!(prompt.starts_with("every turn reads this\n\nreviewers read this\n\n"), "{prompt}");
        assert!(prompt.contains("- engine/src/run.rs"), "the shipped contract survives: {prompt}");
        assert!(prompt.trim_end().ends_with("say `blocking` or `fine`"), "{prompt}");
        // A role with no paragraph of its own still gets the repository's.
        let implementer = render_prompt_with(&task(), "implementer", "", Some(&prompts));
        assert!(implementer.starts_with("every turn reads this\n\n"), "{implementer}");
        assert!(!implementer.contains("reviewers read this"), "{implementer}");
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
        let outcome = run(Turn {
            state_dir: &state,
            task: &task(),
            role: "implementer",
            command: "false",
            model: None,
            session: "metronome/T-20261202-abcd".to_string(),
            cwd: state.to_str().unwrap(),
            timeout_secs: 5,
            message: "",
            repo: None,
            base_ref: "main",
        })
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
        let outcome = run(Turn {
            state_dir: &state,
            task: &task(),
            role: "implementer",
            command,
            model: Some("m".to_string()),
            session: "metronome/T-20261202-abcd".to_string(),
            cwd: state.to_str().unwrap(),
            timeout_secs: 5,
            message: "",
            repo: None,
            base_ref: "main",
        })
        .expect("run");
        assert_eq!(outcome.annex.phase, "done");
        assert_eq!(outcome.annex.tokens.total(), 10);
        assert_eq!(outcome.annex.model.as_deref(), Some("m"));
        let _ = std::fs::remove_dir_all(&state);
    }

    /// A repository shaped like the one the plan describes, so a turn can run in
    /// a real worktree and the convergence has a real diff to compare.
    fn repo_named(tag: &str) -> (PathBuf, PathBuf, Task) {
        let root = std::env::temp_dir().join(format!("metronome-run-converge-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let repo = root.join("repo");
        let state = root.join("state");
        std::fs::create_dir_all(repo.join("engine/src")).unwrap();
        std::fs::create_dir_all(repo.join("docs")).unwrap();
        std::fs::create_dir_all(&state).unwrap();
        std::fs::write(repo.join("engine/src/run.rs"), "// base\n").unwrap();
        std::fs::write(repo.join("docs/agent-sessions.md"), "# base\n").unwrap();
        let git = |args: &[&str]| {
            let output = Command::new("git")
                .args(["-c", "user.name=t", "-c", "user.email=t@t"])
                .args(args)
                .current_dir(&repo)
                .output()
                .unwrap();
            assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
        };
        git(&["init", "-q", "-b", "main"]);
        git(&["add", "-A"]);
        git(&["commit", "-q", "-m", "the base"]);
        let mut task = task();
        task.files = vec!["engine/src/run.rs".to_string()];
        task.may_change = Vec::new();
        task.unchanged_files = vec!["docs/agent-sessions.md".to_string()];
        (repo, state, task)
    }

    #[test]
    fn a_turn_that_changes_what_the_plan_declared_is_done() {
        let (repo, state, task) = repo_named("in-plan");
        let outcome = run(Turn {
            state_dir: &state,
            task: &task,
            role: "implementer",
            command: "sh -c 'echo changed >> engine/src/run.rs'",
            model: None,
            session: "metronome/T-20261202-abcd".to_string(),
            cwd: state.to_str().unwrap(),
            timeout_secs: 5,
            message: "",
            repo: Some(&repo),
            base_ref: "main",
        })
        .expect("run");
        assert_eq!(outcome.annex.phase, "done", "{:?}", outcome.annex.progress);
        assert!(outcome.commit.is_some(), "the work is committed");
        let _ = std::fs::remove_dir_all(repo.parent().unwrap());
    }

    #[test]
    fn a_turn_that_changes_a_file_outside_the_plan_is_blocked_and_named() {
        let (repo, state, task) = repo_named("off-plan");
        let outcome = run(Turn {
            state_dir: &state,
            task: &task,
            role: "implementer",
            // The check is green and the turn exits zero: only the diff says no.
            command: "sh -c 'echo changed >> engine/src/run.rs; echo changed >> docs/agent-sessions.md'",
            model: None,
            session: "metronome/T-20261202-abcd".to_string(),
            cwd: state.to_str().unwrap(),
            timeout_secs: 5,
            message: "",
            repo: Some(&repo),
            base_ref: "main",
        })
        .expect("run");
        assert_eq!(outcome.annex.phase, "blocked", "{:?}", outcome.annex.progress);
        let progress = outcome.annex.progress.unwrap_or_default();
        assert!(progress.contains("must not change but did: docs/agent-sessions.md"), "{progress}");
        assert!(outcome.checks.as_ref().expect("checks ran").ok, "the checks were green");
        let _ = std::fs::remove_dir_all(repo.parent().unwrap());
    }

    #[test]
    fn a_turn_that_merges_another_branch_is_blocked_by_name() {
        let (repo, state, task) = repo_named("merged");
        // Another branch exists in the repository with a file nobody declared.
        let git = |args: &[&str]| {
            let output = Command::new("git")
                .args(["-c", "user.name=t", "-c", "user.email=t@t"])
                .args(args)
                .current_dir(&repo)
                .output()
                .unwrap();
            assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
        };
        git(&["checkout", "-q", "-b", "elsewhere"]);
        std::fs::write(repo.join("engine/not-declared.rs"), "// nobody asked\n").unwrap();
        git(&["add", "-A"]);
        git(&["commit", "-q", "-m", "work elsewhere"]);
        git(&["checkout", "-q", "main"]);

        let outcome = run(Turn {
            state_dir: &state,
            task: &task,
            role: "implementer",
            // The turn's own file is right, its checks would be green: reaching
            // for another branch is the only thing wrong, and it is named.
            // The turn commits its own work first, then reaches for the other
            // branch: a fast-forward would leave no merge to name, and the test
            // is about the merge.
            command: "sh -c 'echo changed >> engine/src/run.rs; git -c user.name=a -c user.email=a@a commit -qam work; git -c user.name=a -c user.email=a@a merge -q --no-edit elsewhere'",
            model: None,
            session: "metronome/T-20261202-abcd".to_string(),
            cwd: state.to_str().unwrap(),
            timeout_secs: 10,
            message: "",
            repo: Some(&repo),
            base_ref: "main",
        })
        .expect("run");
        assert_eq!(outcome.annex.phase, "blocked", "{:?}", outcome.annex.progress);
        let progress = outcome.annex.progress.unwrap_or_default();
        assert!(progress.contains("holds a merge the plan never declared"), "{progress}");
        assert!(progress.contains("Merge branch 'elsewhere'"), "the merge is named: {progress}");
        let _ = std::fs::remove_dir_all(repo.parent().unwrap());
    }

    #[test]
    fn the_prompt_reaches_the_backend_on_stdin() {
        let state = std::env::temp_dir().join(format!("metronome-run-stdin-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&state);
        std::fs::create_dir_all(&state).unwrap();
        let outcome = run(Turn {
            state_dir: &state,
            task: &task(),
            role: "implementer",
            command: "cat",
            model: None,
            session: "s".to_string(),
            cwd: state.to_str().unwrap(),
            timeout_secs: 5,
            message: "",
            repo: None,
            base_ref: "main",
        })
        .expect("run");
        let log = std::fs::read_to_string(&outcome.log).unwrap();
        assert!(log.contains("You are the implementer for task T-20261202-abcd."), "{log}");
        let _ = std::fs::remove_dir_all(&state);
    }
}
