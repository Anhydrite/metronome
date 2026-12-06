//! `init` and `doctor`: the two commands that make a checkout usable from a
//! fresh session, judged through the binary a user actually runs.

use std::path::{Path, PathBuf};
use std::process::Command;

fn binary() -> &'static str {
    env!("CARGO_BIN_EXE_metronome")
}

fn workspace(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("metronome-setup-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn git(dir: &Path, args: &[&str]) {
    let output = Command::new("git")
        .args(["-c", "user.name=t", "-c", "user.email=t@t"])
        .args(args)
        .current_dir(dir)
        .output()
        .unwrap();
    assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
}

fn repo(name: &str) -> PathBuf {
    let dir = workspace(name);
    git(&dir, &["init", "-q", "-b", "main"]);
    std::fs::write(dir.join("a.txt"), "one\n").unwrap();
    git(&dir, &["add", "-A"]);
    git(&dir, &["commit", "-q", "-m", "base"]);
    dir
}

fn run(args: &[&str]) -> (bool, String) {
    let output = Command::new(binary()).args(args).output().expect("run");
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
fn init_writes_the_two_files_and_never_overwrites_them() {
    let dir = repo("init");
    let (ok, out) = run(&["init", "--cwd", dir.to_str().unwrap()]);
    assert!(ok, "{out}");
    assert!(out.contains("wrote"), "{out}");
    assert!(dir.join(".metronome/plan.json").is_file(), "{out}");
    assert!(dir.join(".metronome/config.toml").is_file(), "{out}");

    // The files it wrote are files the binary itself accepts.
    let (ok_plan, plan_out) = run(&["plan", "check", dir.join(".metronome/plan.json").to_str().unwrap()]);
    assert!(ok_plan, "{plan_out}");
    let (ok_config, config_out) = run(&["config", "show", "--cwd", dir.to_str().unwrap()]);
    assert!(ok_config, "{config_out}");
    assert!(config_out.contains("base_ref = main"), "{config_out}");

    // A second run keeps what a human may have edited since.
    let plan = dir.join(".metronome/plan.json");
    std::fs::write(&plan, "{\"version\":1,\"base_ref\":\"main\",\"epics\":[],\"tasks\":[]}\n").unwrap();
    let (ok_again, again) = run(&["init", "--cwd", dir.to_str().unwrap()]);
    assert!(ok_again, "{again}");
    assert!(again.contains("kept"), "{again}");
    assert!(!again.contains("wrote"), "{again}");

    // A directory that is not a repository has nothing to fork from.
    let plain = workspace("init-plain");
    let (ok_plain, plain_out) = run(&["init", "--cwd", plain.to_str().unwrap()]);
    assert!(!ok_plain, "a directory without a repository must be refused");
    assert!(plain_out.contains("not a git work tree"), "{plain_out}");
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_dir_all(&plain);
}

#[test]
fn doctor_names_what_is_missing_and_passes_when_nothing_is() {
    let dir = repo("doctor");
    let maki = workspace("doctor-maki");
    let vibe = workspace("doctor-vibe");
    let (_, init_out) = run(&["init", "--cwd", dir.to_str().unwrap()]);
    assert!(dir.join(".metronome/plan.json").is_file(), "{init_out}");

    // Nothing installed yet: every gap is named, and the verdict is a failure.
    let (ok, out) = run(&[
        "doctor",
        "--cwd",
        dir.to_str().unwrap(),
        "--maki-dir",
        maki.to_str().unwrap(),
        "--vibe-dir",
        vibe.to_str().unwrap(),
    ]);
    assert!(!ok, "a doctor that finds gaps must exit non-zero: {out}");
    assert!(out.contains("no maki plugin under"), "{out}");
    assert!(out.contains("no vibe skill under"), "{out}");
    assert!(out.contains("ok repository"), "{out}");
    assert!(out.contains("ok plan"), "{out}");

    // Install the two things it asked for, and it passes.
    std::fs::create_dir_all(maki.join("lua/metronome")).unwrap();
    std::fs::write(maki.join("lua/metronome/engine.lua"), "return {}\n").unwrap();
    for host in [&maki, &vibe] {
        std::fs::create_dir_all(host.join("skills/metronome-engine")).unwrap();
        std::fs::write(host.join("skills/metronome-engine/SKILL.md"), "---\nname: metronome-engine\n---\n").unwrap();
    }
    let (ok_now, now) = run(&[
        "doctor",
        "--cwd",
        dir.to_str().unwrap(),
        "--maki-dir",
        maki.to_str().unwrap(),
        "--vibe-dir",
        vibe.to_str().unwrap(),
    ]);
    assert!(ok_now, "{now}");
    assert!(now.contains("PASS this checkout is usable from a fresh maki or vibe session"), "{now}");

    // A plan the engine refuses is a failure named as such, not a silent pass.
    std::fs::write(
        dir.join(".metronome/plan.json"),
        "{\"version\":1,\"base_ref\":\"main\",\"epics\":[],\"tasks\":[{\"id\":\"T-20261205-aaaa\",\"title\":\"x\",\"files\":[],\"acceptance\":[],\"checks\":[]}]}\n",
    )
    .unwrap();
    let (ok_broken, broken) = run(&[
        "doctor",
        "--cwd",
        dir.to_str().unwrap(),
        "--maki-dir",
        maki.to_str().unwrap(),
        "--vibe-dir",
        vibe.to_str().unwrap(),
    ]);
    assert!(!ok_broken, "an empty sheet must fail the doctor: {broken}");
    assert!(broken.contains("no file to change"), "{broken}");
    let _ = std::fs::remove_dir_all(&dir);
}
