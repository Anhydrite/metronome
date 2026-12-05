//! The tmux half of the contract, against a real tmux server.
//!
//! The annex file is only useful if the session an operator attaches to carries
//! the same truth, so this test starts a real session, reports through the real
//! binary, and reads the value back the way a human would: with `tmux ls -F`.
//!
//! Skipped (with a note) when the machine has no tmux, so the suite stays usable
//! on a host that only builds.

use std::process::Command;

fn binary() -> &'static str {
    env!("CARGO_BIN_EXE_metronome")
}

fn tmux_available() -> bool {
    Command::new("tmux").arg("-V").output().map(|out| out.status.success()).unwrap_or(false)
}

fn run(args: &[&str]) -> (bool, String) {
    let output = Command::new(binary()).args(args).output().expect("run the binary");
    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    let stderr = String::from_utf8_lossy(&output.stderr).to_string();
    (output.status.success(), format!("{stdout}{stderr}"))
}

#[test]
fn a_report_reaches_the_session_and_the_board() {
    if !tmux_available() {
        eprintln!("skipping: no tmux on this host");
        return;
    }
    let state = std::env::temp_dir().join(format!("metronome-tmux-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&state);
    std::fs::create_dir_all(&state).unwrap();
    let session = format!("metronome/T-test-{}", std::process::id());

    let started = Command::new("tmux")
        .args(["new-session", "-d", "-s", &session, "sleep 300"])
        .status()
        .expect("start tmux");
    assert!(started.success(), "tmux refused to start a session");

    let (ok, out) = run(&[
        "annex", "report",
        "--task", "T-test",
        "--phase", "verifying",
        "--session", &session,
        "--tokens", "4242",
        "--model", "opencode-go/mimo-v2.5-high",
        "--progress", "2/3 checks green",
        "--state-dir", state.to_str().unwrap(),
    ]);
    assert!(ok, "annex report failed: {out}");

    // The session carries the same truth as the file, readable in one fork.
    let listed = Command::new("tmux")
        .args([
            "list-sessions",
            "-F",
            "#{session_name} #{@metronome_task} #{@metronome_phase} #{@metronome_tokens}",
        ])
        .output()
        .expect("tmux list-sessions");
    let text = String::from_utf8_lossy(&listed.stdout).to_string();
    let line = text
        .lines()
        .find(|line| line.starts_with(&session))
        .unwrap_or_else(|| panic!("no session line in {text:?}"));
    assert!(line.contains("T-test"), "{line}");
    assert!(line.contains("verifying"), "{line}");
    assert!(line.contains("4242"), "{line}");

    // The annex file is durable and carries the same values.
    let annex = std::fs::read_to_string(state.join("agents/T-test.json")).expect("annex file");
    assert!(annex.contains("\"phase\": \"verifying\""));
    assert!(annex.contains("\"input\": 4242"));

    // The board merges it, with no plan present.
    let (ok, out) = run(&["board", "--state-dir", state.to_str().unwrap()]);
    assert!(ok, "board failed: {out}");
    assert!(out.contains("T-test"), "{out}");
    assert!(out.contains("verifying"), "{out}");
    assert!(out.contains("4242"), "{out}");
    assert!(out.contains("no plan"), "{out}");

    let _ = Command::new("tmux").args(["kill-session", "-t", &session]).status();
    let _ = std::fs::remove_dir_all(&state);
}
