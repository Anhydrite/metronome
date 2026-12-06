//! The supervisor, against a real tmux server and a fake backend.
//!
//! A tick is the smallest honest end-to-end: a plan on disk, no token spent, an
//! agent launched in its own session, an annex that says `done`, and a second
//! pass that finds nothing left to do. The fake backend stands where a model
//! would be; everything else is the production path.

use std::process::Command;
use std::time::{Duration, Instant};

fn binary() -> &'static str {
    env!("CARGO_BIN_EXE_metronome")
}

fn tmux_available() -> bool {
    Command::new("tmux").arg("-V").output().map(|out| out.status.success()).unwrap_or(false)
}

fn workspace(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("metronome-sup-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn plan_with(tasks: &str) -> String {
    format!(r#"{{"version":1,"base_ref":"main","epics":[],"tasks":[{tasks}]}}"#)
}

fn task(id: &str, depends_on: &str) -> String {
    format!(
        r#"{{"id":"{id}","title":"title of {id}","depends_on":[{depends_on}],
            "files":["src/{id}.rs"],"acceptance":["it works"],"checks":["true"],"role":"implementer"}}"#
    )
}

/// A backend that answers like a model would: it reads the prompt and reports
/// usage. No token is spent and no network is touched.
fn fake_backend(dir: &std::path::Path) -> std::path::PathBuf {
    let path = dir.join("backend.sh");
    std::fs::write(
        &path,
        "#!/bin/sh\ncat > /dev/null\nprintf '{\"usage\":{\"input_tokens\":40,\"output_tokens\":2}}\\n'\n",
    )
    .unwrap();
    path
}

fn tick(dir: &std::path::Path, extra: &[&str]) -> (bool, String) {
    let plan = dir.join("plan.json");
    let state = dir.join("state");
    let mut args = vec![
        "tick".to_string(),
        "--plan".to_string(),
        plan.display().to_string(),
        "--state-dir".to_string(),
        state.display().to_string(),
        "--cwd".to_string(),
        dir.display().to_string(),
    ];
    args.extend(extra.iter().map(|arg| arg.to_string()));
    let output = Command::new(binary()).args(&args).output().expect("tick");
    (
        output.status.success(),
        format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        ),
    )
}

fn wait_for_phase(dir: &std::path::Path, task: &str, phase: &str) -> String {
    let annex = dir.join("state").join("agents").join(format!("{task}.json"));
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        if let Ok(text) = std::fs::read_to_string(&annex) {
            if text.contains(&format!("\"phase\": \"{phase}\"")) {
                return text;
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("{task} never reached {phase}: {:?}", std::fs::read_to_string(&annex));
}

#[test]
fn a_tick_launches_the_ready_task_in_its_own_session_and_the_turn_is_recorded() {
    if !tmux_available() {
        eprintln!("skipping: no tmux on this host");
        return;
    }
    let dir = workspace("run");
    std::fs::write(dir.join("plan.json"), plan_with(&task("T-sup-0001", ""))).unwrap();
    let backend = fake_backend(&dir);

    let (ok, out) = tick(&dir, &["--max-parallel", "1", "--command", &format!("sh {}", backend.display())]);
    assert!(ok, "tick failed: {out}");
    assert!(out.contains("start T-sup-0001 in metronome/T-sup-0001"), "{out}");

    let annex = wait_for_phase(&dir, "T-sup-0001", "done");
    assert!(annex.contains("\"input\": 40"), "{annex}");
    assert!(annex.contains("\"output\": 2"), "{annex}");

    // The turn's own log carries the prompt and the backend's answer.
    let runs = dir.join("state").join("runs").join("T-sup-0001");
    let log = std::fs::read_dir(&runs)
        .unwrap()
        .flatten()
        .map(|entry| entry.path())
        .find(|path| path.to_string_lossy().contains("turn-"))
        .expect("a turn log");
    let text = std::fs::read_to_string(log).unwrap();
    assert!(text.contains("input_tokens"), "{text}");
    let prompt = std::fs::read_to_string(runs.join("prompt.txt")).unwrap();
    assert!(prompt.contains("You are the implementer for task T-sup-0001."), "{prompt}");

    let (ok, out) = tick(&dir, &["--max-parallel", "1", "--command", &format!("sh {}", backend.display())]);
    assert!(ok, "{out}");
    assert!(out.contains("nothing to do"), "a done task must not be launched again: {out}");

    let _ = Command::new("tmux").args(["kill-session", "-t", "metronome/T-sup-0001"]).status();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn one_slot_starts_one_task_and_the_next_pass_starts_the_follower() {
    if !tmux_available() {
        eprintln!("skipping: no tmux on this host");
        return;
    }
    let dir = workspace("slots");
    let tasks = format!(
        "{},{}",
        task("T-sup-0002", ""),
        task("T-sup-0003", "\"T-sup-0002\"")
    );
    std::fs::write(dir.join("plan.json"), plan_with(&tasks)).unwrap();
    let backend = fake_backend(&dir);
    let command = format!("sh {}", backend.display());

    let (ok, out) = tick(&dir, &["--max-parallel", "2", "--command", &command]);
    assert!(ok, "{out}");
    // The follower waits on a dependency that has not reported done at decision time.
    assert!(out.contains("start T-sup-0002"), "{out}");
    assert!(!out.contains("start T-sup-0003"), "a dependency gates the follower: {out}");

    wait_for_phase(&dir, "T-sup-0002", "done");
    let (ok, out) = tick(&dir, &["--max-parallel", "2", "--command", &command]);
    assert!(ok, "{out}");
    assert!(out.contains("start T-sup-0003"), "{out}");
    wait_for_phase(&dir, "T-sup-0003", "done");

    let _ = Command::new("tmux").args(["kill-session", "-t", "metronome/T-sup-0002"]).status();
    let _ = Command::new("tmux").args(["kill-session", "-t", "metronome/T-sup-0003"]).status();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_session_killed_mid_turn_is_reported_dead_and_not_relaunched() {
    if !tmux_available() {
        eprintln!("skipping: no tmux on this host");
        return;
    }
    let dir = workspace("dead");
    std::fs::write(dir.join("plan.json"), plan_with(&task("T-sup-0004", ""))).unwrap();
    let state = dir.join("state");
    let session = "metronome/T-sup-0004";

    // A session that exists but never reports: the annex says running.
    let started = Command::new("tmux")
        .args(["new-session", "-d", "-s", session, "sleep", "120"])
        .status()
        .unwrap();
    assert!(started.success());
    let reported = Command::new(binary())
        .args([
            "annex", "report",
            "--task", "T-sup-0004",
            "--phase", "running",
            "--session", session,
            "--state-dir", state.to_str().unwrap(),
        ])
        .output()
        .expect("annex report");
    assert!(
        reported.status.success(),
        "{}",
        String::from_utf8_lossy(&reported.stderr)
    );

    // Present: the pass leaves it alone.
    let (ok, out) = tick(&dir, &["--max-parallel", "1"]);
    assert!(ok, "{out}");
    assert!(out.contains("nothing to do"), "{out}");

    Command::new("tmux").args(["kill-session", "-t", session]).status().unwrap();
    let (ok, out) = tick(&dir, &["--max-parallel", "1"]);
    assert!(ok, "{out}");
    assert!(out.contains("dead T-sup-0004"), "{out}");
    assert!(!out.contains("start T-sup-0004"), "a dead task is not restarted: {out}");
    let annex = std::fs::read_to_string(state.join("agents/T-sup-0004.json")).unwrap();
    assert!(annex.contains("\"phase\": \"dead\""), "{annex}");

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_turn_whose_backend_succeeded_but_whose_checks_are_red_is_not_done() {
    if !tmux_available() {
        eprintln!("skipping: no tmux on this host");
        return;
    }
    let dir = workspace("red-checks");
    // The backend "succeeds"; the task's own check says otherwise.
    let red = |id: &str| {
        format!(
            r#"{{"id":"{id}","title":"title of {id}","depends_on":[],
                "files":["src/{id}.rs"],"acceptance":["it works"],
                "checks":["i=1; while [ $i -le 50 ]; do echo noise $i; i=$((i+1)); done; echo 'ASSERT it is still broken'; exit 4"],
                "role":"implementer"}}"#
        )
    };
    std::fs::write(dir.join("plan.json"), plan_with(&red("T-sup-0005"))).unwrap();
    let backend = fake_backend(&dir);
    let (ok, out) = tick(&dir, &["--max-parallel", "1", "--command", &format!("sh {}", backend.display())]);
    assert!(ok, "{out}");

    let annex = wait_for_phase(&dir, "T-sup-0005", "blocked");
    assert!(annex.contains("ASSERT it is still broken"), "the failing assertion is named: {annex}");
    assert!(!annex.contains("\"phase\": \"done\""), "{annex}");

    let report = dir.join("state").join("checks").join("T-sup-0005.json");
    let text = std::fs::read_to_string(&report).expect("a checks report");
    assert!(text.contains("\"ok\": false"), "{text}");
    assert!(text.contains("ASSERT it is still broken"), "{text}");

    // The engine will not re-launch it either: a parked task needs a human.
    let (ok, out) = tick(&dir, &["--max-parallel", "1", "--command", &format!("sh {}", backend.display())]);
    assert!(ok, "{out}");
    assert!(out.contains("nothing to do"), "{out}");

    let _ = Command::new("tmux").args(["kill-session", "-t", "metronome/T-sup-0005"]).status();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_finished_session_parks_and_a_message_wakes_it_for_the_next_turn() {
    if !tmux_available() {
        eprintln!("skipping: no tmux on this host");
        return;
    }
    // A previous run that panicked may have left the session behind.
    let _ = Command::new("tmux").args(["kill-session", "-t", "metronome/T-sup-0006"]).status();
    let dir = workspace("parked");
    std::fs::write(dir.join("plan.json"), plan_with(&task("T-sup-0006", ""))).unwrap();
    let backend = fake_backend(&dir);
    let (ok, out) = tick(&dir, &["--max-parallel", "1", "--command", &format!("sh {}", backend.display())]);
    assert!(ok, "{out}");

    let runs = dir.join("state").join("runs").join("T-sup-0006");
    wait_for_phase(&dir, "T-sup-0006", "done");
    let turns = |dir: &std::path::Path| -> usize {
        std::fs::read_dir(dir.join("state").join("runs").join("T-sup-0006"))
            .map(|entries| {
                entries
                    .flatten()
                    .filter(|entry| entry.file_name().to_string_lossy().starts_with("turn-"))
                    .count()
            })
            .unwrap_or(0)
    };
    assert_eq!(turns(&dir), 1, "one turn so far");
    // The session outlives its turn: it is parked, not dead.
    assert!(
        Command::new("tmux")
            .args(["has-session", "-t", "metronome/T-sup-0006"])
            .status()
            .unwrap()
            .success(),
        "the session must still exist after the turn"
    );

    // A message wakes it for exactly one more turn.
    let sent = Command::new(binary())
        .args([
            "send",
            "--task",
            "T-sup-0006",
            "--message",
            "the check tests/docs.sh is yours now",
            "--state-dir",
            dir.join("state").to_str().unwrap(),
        ])
        .output()
        .expect("send");
    assert!(
        sent.status.success(),
        "{}",
        String::from_utf8_lossy(&sent.stderr)
    );

    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline && turns(&dir) < 2 {
        std::thread::sleep(Duration::from_millis(100));
    }
    assert_eq!(turns(&dir), 2, "the wake-up ran a second turn");
    let prompt = std::fs::read_to_string(runs.join("prompt.txt")).unwrap();
    assert!(prompt.contains("A human woke this session with:"), "{prompt}");
    assert!(prompt.contains("the check tests/docs.sh is yours now"), "{prompt}");

    let _ = Command::new("tmux").args(["kill-session", "-t", "metronome/T-sup-0006"]).status();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_turn_in_a_repository_runs_in_its_own_worktree_and_commits_on_its_branch() {
    // No tmux needed: `run` is the wrapper a session executes, and its git
    // behaviour is what this proves.
    let dir = workspace("delivery");
    let repo = dir.join("repo");
    std::fs::create_dir_all(&repo).unwrap();
    let git = |args: &[&str]| {
        let status = Command::new("git")
            .args(args)
            .current_dir(&repo)
            .status()
            .expect("git");
        assert!(status.success(), "git {args:?}");
    };
    git(&["init", "-q", "-b", "main"]);
    git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base"]);
    let base = Command::new("git")
        .args(["rev-parse", "HEAD"])
        .current_dir(&repo)
        .output()
        .unwrap();
    let base_sha = String::from_utf8_lossy(&base.stdout).trim().to_string();

    // A backend that does the task's work: write the file the plan declares.
    let backend = dir.join("backend.sh");
    std::fs::write(&backend, "#!/bin/sh\ncat > /dev/null\nprintf 'work\\n' > done.txt\n").unwrap();

    // The plan declares the file and a check that proves it.
    let plan = dir.join("plan.json");
    std::fs::write(
        &plan,
        r#"{"version":1,"base_ref":"main","epics":[],"tasks":[
            {"id":"T-del-0001","title":"write done.txt","files":["done.txt"],
             "acceptance":["done.txt exists with the work"],"checks":["grep -q work done.txt"],
             "role":"implementer"}]}"#,
    )
    .unwrap();

    let output = Command::new(binary())
        .args([
            "run",
            "--task", "T-del-0001",
            "--plan", plan.to_str().unwrap(),
            "--state-dir", dir.join("state").to_str().unwrap(),
            "--repo", repo.to_str().unwrap(),
            "--base-ref", "main",
            "--command", &format!("sh {}", backend.display()),
        ])
        .output()
        .expect("run");
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(output.status.success(), "{text}");
    assert!(text.contains("done"), "the turn is done: {text}");
    assert!(text.contains("checks=green"), "{text}");
    assert!(text.contains("commit="), "{text}");

    // The work landed on the task's branch, not on the base.
    let branch = Command::new("git")
        .args(["rev-parse", "--abbrev-ref", "HEAD"])
        .current_dir(dir.join("state").join("worktrees").join("T-del-0001"))
        .output()
        .unwrap();
    assert_eq!(String::from_utf8_lossy(&branch.stdout).trim(), "metronome/T-del-0001");
    let main = Command::new("git")
        .args(["rev-parse", "HEAD"])
        .current_dir(&repo)
        .output()
        .unwrap();
    assert_eq!(String::from_utf8_lossy(&main.stdout).trim(), base_sha, "the base is untouched");
    let subject = Command::new("git")
        .args(["log", "-1", "--pretty=%s"])
        .current_dir(dir.join("state").join("worktrees").join("T-del-0001"))
        .output()
        .unwrap();
    assert!(String::from_utf8_lossy(&subject.stdout).contains("T-del-0001"), "the commit names the task");

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_usage_limit_parks_the_task_until_the_window_it_announces() {
    if !tmux_available() {
        eprintln!("skipping: no tmux on this host");
        return;
    }
    let dir = workspace("quota");
    std::fs::write(dir.join("plan.json"), plan_with(&task("T-sup-0007", ""))).unwrap();
    // The backend answers the way a rationing provider does.
    let backend = dir.join("quota.sh");
    std::fs::write(
        &backend,
        "#!/bin/sh\ncat > /dev/null\necho 'API error (429): GoUsageLimitError: usage limit reached, resets in 3h 15m' >&2\nexit 1\n",
    )
    .unwrap();
    let before = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();

    let (ok, out) = tick(&dir, &["--max-parallel", "1", "--command", &format!("sh {}", backend.display())]);
    assert!(ok, "{out}");
    let annex = wait_for_phase(&dir, "T-sup-0007", "blocked");
    assert!(annex.contains("\"failure\": \"quota\""), "{annex}");
    assert!(annex.contains("resets in 3h 15m"), "the provider's line is kept: {annex}");
    assert!(annex.contains("\"attempts\": 1"), "{annex}");

    // The window is 3h15m, so a pass in the next minute must not try again: that
    // is the difference between waiting and burning three attempts in 90 seconds.
    let at: u64 = annex
        .lines()
        .find_map(|line| line.trim().strip_prefix("\"next_attempt_at\": "))
        .map(|value| value.trim_end_matches(',').parse().unwrap_or(0))
        .expect("a planned retry");
    assert!(at >= before + 11_700, "the next attempt is planned on the window: {at} vs {before}");

    let (ok, out) = tick(&dir, &["--max-parallel", "1", "--command", &format!("sh {}", backend.display())]);
    assert!(ok, "{out}");
    assert!(out.contains("nothing to do"), "the window is not reached yet: {out}");
    assert!(!out.contains("start T-sup-0007"), "{out}");

    let _ = Command::new("tmux").args(["kill-session", "-t", "metronome/T-sup-0007"]).status();
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_transient_failure_with_a_short_window_is_retried_by_the_next_pass() {
    if !tmux_available() {
        eprintln!("skipping: no tmux on this host");
        return;
    }
    let dir = workspace("retry");
    std::fs::write(dir.join("plan.json"), plan_with(&task("T-sup-0008", ""))).unwrap();
    // Fails once with a one-second window, then succeeds.
    let backend = dir.join("flaky.sh");
    let counter = dir.join("count");
    std::fs::write(
        &backend,
        format!(
            "#!/bin/sh\ncat > /dev/null\nif [ -f {c} ]; then echo '{{\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}'; exit 0; fi\ntouch {c}\necho 'connection reset by peer, retry after 1s' >&2\nexit 1\n",
            c = counter.display()
        ),
    )
    .unwrap();
    let command = format!("sh {}", backend.display());

    let (ok, out) = tick(&dir, &["--max-parallel", "1", "--command", &command]);
    assert!(ok, "{out}");
    let annex = wait_for_phase(&dir, "T-sup-0008", "blocked");
    assert!(annex.contains("\"failure\": \"network\""), "{annex}");

    std::thread::sleep(Duration::from_millis(1_500));
    let (ok, out) = tick(&dir, &["--max-parallel", "1", "--command", &command]);
    assert!(ok, "{out}");
    // The agent is parked, not gone: the retry wakes that session instead of
    // starting a second one on the same branch.
    assert!(out.contains("wake T-sup-0008"), "the parked session is woken: {out}");
    let annex = wait_for_phase(&dir, "T-sup-0008", "done");
    assert!(annex.contains("\"attempts\": 2"), "{annex}");

    let _ = Command::new("tmux").args(["kill-session", "-t", "metronome/T-sup-0008"]).status();
    let _ = std::fs::remove_dir_all(&dir);
}

/// The defect this guards: `tick` started from a checkout used to start the
/// session without `--repo`, so the turn ran in the live working tree -- no
/// worktree, no branch, and a convergence with no diff to compare. A dry run is
/// enough to see it, because the session command is printed before it runs.
#[test]
fn a_tick_in_a_repository_isolates_the_turn_in_its_own_worktree() {
    let dir = workspace("repo-isolated");
    let repo = dir.join("repo");
    std::fs::create_dir_all(&repo).unwrap();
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
    std::fs::write(repo.join("a.txt"), "one\n").unwrap();
    git(&["add", "-A"]);
    git(&["commit", "-q", "-m", "base"]);

    std::fs::write(repo.join("plan.json"), plan_with(&task("T-1", ""))).unwrap();
    let (ok_run, out) = tick(&repo, &["--dry-run"]);
    assert!(ok_run, "{out}");
    assert!(
        out.contains(&format!("--repo {}", repo.display())),
        "the session must be given the repository: {out}"
    );

    // A scratch directory has no repository to cut a worktree from, and the turn
    // stays in it: refusing to run there would refuse every test.
    let scratch = workspace("repo-absent");
    std::fs::write(scratch.join("plan.json"), plan_with(&task("T-1", ""))).unwrap();
    let (ok_scratch, scratch_out) = tick(&scratch, &["--dry-run"]);
    assert!(ok_scratch, "{scratch_out}");
    assert!(
        !scratch_out.contains("--repo"),
        "a directory without a repository must not get one: {scratch_out}"
    );
}

/// A sheet may name the branch it is cut from: a task that edits the engine
/// cannot be forked from a base that does not carry it yet. The per-task word
/// wins over the plan's.
#[test]
fn a_task_cut_from_another_branch_says_so_in_its_session() {
    let dir = workspace("task-base");
    std::fs::write(
        dir.join("plan.json"),
        plan_with(&format!(
            "{},{}",
            task("T-1", ""),
            r#"{"id":"T-2","title":"cut from a branch","base_ref":"release/next",
                "files":["engine/src/run.rs"],"acceptance":["it works"],"checks":["true"],
                "role":"implementer"}"#
        )),
    )
    .unwrap();
    let (ok_run, out) = tick(&dir, &["--dry-run", "--max-parallel", "2"]);
    assert!(ok_run, "{out}");
    let line = out
        .lines()
        .find(|line| line.contains("would start T-2"))
        .unwrap_or_else(|| panic!("T-2 was not started: {out}"));
    assert!(line.contains("--base-ref release/next"), "the sheet's branch is used: {line}");
    let other = out
        .lines()
        .find(|line| line.contains("would start T-1"))
        .unwrap_or_else(|| panic!("T-1 was not started: {out}"));
    assert!(other.contains("--base-ref main"), "a task without one falls back to the plan: {other}");
}
