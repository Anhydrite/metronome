//! End to end, without a model: a real repository, a real bare remote, a real
//! worktree, a real push, and a fake `gh` where GitHub would be.
//!
//! This is the shape the pipeline promises: a turn produces work on its branch,
//! the checks prove it, delivery pushes and opens the pull request, and the annex
//! records the URL. A red task never reaches the remote.

use std::process::Command;

fn binary() -> &'static str {
    env!("CARGO_BIN_EXE_metronome")
}

fn run(cmd: &mut Command) -> (bool, String) {
    let output = cmd.output().expect("run");
    (
        output.status.success(),
        format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        ),
    )
}

#[test]
fn a_green_task_is_pushed_and_opened_as_a_pull_request() {
    let dir = std::env::temp_dir().join(format!("metronome-e2e-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let origin = dir.join("origin.git");
    let repo = dir.join("repo");
    std::fs::create_dir_all(&repo).unwrap();

    for (args, cwd) in [
        (vec!["init", "-q", "--bare", origin.to_str().unwrap()], dir.as_path()),
        (vec!["init", "-q", "-b", "main"], repo.as_path()),
        (vec!["remote", "add", "origin", origin.to_str().unwrap()], repo.as_path()),
        (vec!["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base"], repo.as_path()),
        (vec!["push", "-q", "-u", "origin", "main"], repo.as_path()),
    ] {
        let (ok, out) = run(Command::new("git").args(&args).current_dir(cwd));
        assert!(ok, "git {args:?}: {out}");
    }

    // The backend does the task: write the file the plan declares.
    let backend = dir.join("backend.sh");
    std::fs::write(&backend, "#!/bin/sh\ncat > /dev/null\nprintf 'work\\n' > done.txt\n").unwrap();
    // Where GitHub would be: it records its arguments and answers with a URL.
    let gh = dir.join("gh.sh");
    let gh_log = dir.join("gh.log");
    std::fs::write(
        &gh,
        format!(
            "#!/bin/sh\nprintf '%s\\n' \"$*\" >> {}\ncase \"$1 $2\" in \"pr create\") echo https://github.com/o/r/pull/9 ;; esac\n",
            gh_log.display()
        ),
    )
    .unwrap();

    let plan = dir.join("plan.json");
    std::fs::write(
        &plan,
        r#"{"version":1,"base_ref":"main","epics":[],"tasks":[
            {"id":"T-e2e-0001","title":"write done.txt","files":["done.txt"],
             "acceptance":["done.txt holds the work"],"checks":["grep -q work done.txt"],
             "role":"implementer"}]}"#,
    )
    .unwrap();
    let state = dir.join("state");

    // 1. The turn: worktree, turn, checks, commit.
    let (ok, out) = run(Command::new(binary()).args([
        "run",
        "--task", "T-e2e-0001",
        "--plan", plan.to_str().unwrap(),
        "--state-dir", state.to_str().unwrap(),
        "--repo", repo.to_str().unwrap(),
        "--base-ref", "main",
        "--command", &format!("sh {}", backend.display()),
    ]));
    assert!(ok, "run: {out}");
    assert!(out.contains("checks=green"), "{out}");

    // 2. Delivery: push and open the PR.
    let (ok, out) = run(Command::new(binary()).args([
        "deliver",
        "--task", "T-e2e-0001",
        "--plan", plan.to_str().unwrap(),
        "--state-dir", state.to_str().unwrap(),
        "--repo", repo.to_str().unwrap(),
        "--base-ref", "main",
        "--gh", &format!("sh {}", gh.display()),
    ]));
    assert!(ok, "deliver: {out}");
    assert!(out.contains("https://github.com/o/r/pull/9"), "{out}");

    let calls = std::fs::read_to_string(&gh_log).unwrap();
    assert!(calls.contains("pr create --head metronome/T-e2e-0001 --base main"), "{calls}");

    // The branch really is on the remote.
    let remote = Command::new("git")
        .args(["branch", "--list", "metronome/T-e2e-0001"])
        .current_dir(&origin)
        .output()
        .unwrap();
    assert!(
        String::from_utf8_lossy(&remote.stdout).contains("metronome/T-e2e-0001"),
        "the branch was pushed"
    );

    // The annex carries the pull request, so the board shows it.
    let annex = std::fs::read_to_string(state.join("agents/T-e2e-0001.json")).unwrap();
    assert!(annex.contains("https://github.com/o/r/pull/9"), "{annex}");

    // 3. A second delivery of an already merged task still records the merge.
    let (ok, out) = run(Command::new(binary()).args([
        "deliver",
        "--task", "T-e2e-0001",
        "--plan", plan.to_str().unwrap(),
        "--state-dir", state.to_str().unwrap(),
        "--repo", repo.to_str().unwrap(),
        "--gh", &format!("sh {}", gh.display()),
        "--merge",
    ]));
    assert!(ok, "deliver --merge: {out}");
    assert!(out.contains("merged=true"), "{out}");
    let calls = std::fs::read_to_string(&gh_log).unwrap();
    assert!(calls.contains("pr merge https://github.com/o/r/pull/9 --squash --delete-branch"), "{calls}");

    let _ = std::fs::remove_dir_all(&dir);
}
