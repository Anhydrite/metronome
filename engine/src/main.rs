//! `metronome` -- the portable half of Metronome.
//!
//! Three subcommands, each with one job and no model, no harness and no maki:
//!
//! * `plan check [PATH]`   -- is the repository's task plan sound?
//! * `annex report`        -- record where one sub-agent stands (its own file and
//!                            its tmux session options, so both an operator and a
//!                            `tmux ls -F` reader see the same truth);
//! * `board`               -- merge the plan and every annex into one answer.
//!
//! Nothing here knows how a turn is run: another process runs the agent and calls
//! `annex report`. That is what makes the engine portable.

mod annex;
mod board;
mod plan;

use std::collections::BTreeMap;
use std::path::PathBuf;

fn usage() -> ! {
    eprintln!(
        "usage:
  metronome plan check [PATH]                      (default .metronome/plan.json)
  metronome board [--json] [--plan PATH] [--state-dir DIR]
  metronome annex report --task ID --phase PHASE [--role R] [--state-dir DIR]
                       [--session NAME] [--model M] [--progress TEXT]
                       [--tokens N] [--started-at EPOCH]"
    );
    std::process::exit(2)
}

/// `--key value` and `--key=value` flags, so a caller can quote a value with
/// spaces without the tool inventing an escaping rule.
fn flags(args: &[String]) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if let Some(rest) = arg.strip_prefix("--") {
            if let Some((key, value)) = rest.split_once('=') {
                out.insert(key.to_string(), value.to_string());
                i += 1;
                continue;
            }
            let value = args.get(i + 1).cloned().unwrap_or_default();
            out.insert(rest.to_string(), value);
            i += 2;
            continue;
        }
        i += 1;
    }
    out
}

fn state_dir(flags: &BTreeMap<String, String>) -> PathBuf {
    if let Some(dir) = flags.get("state-dir") {
        return PathBuf::from(dir);
    }
    if let Some(dir) = std::env::var_os("XDG_STATE_HOME") {
        return PathBuf::from(dir).join("metronome");
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home).join(".local/state/metronome")
}

fn plan_path(flags: &BTreeMap<String, String>) -> PathBuf {
    flags
        .get("plan")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(".metronome/plan.json"))
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let code = match args.first().map(String::as_str) {
        Some("plan") => cmd_plan(&args[1..]),
        Some("board") => cmd_board(&args[1..]),
        Some("annex") => cmd_annex(&args[1..]),
        _ => usage(),
    };
    std::process::exit(code);
}

fn cmd_plan(args: &[String]) -> i32 {
    match args.first().map(String::as_str) {
        Some("check") => {}
        _ => usage(),
    }
    let path = args.get(1).map(PathBuf::from).unwrap_or_else(|| PathBuf::from(".metronome/plan.json"));
    let plan = match plan::Plan::load(&path) {
        Ok(plan) => plan,
        Err(err) => {
            println!("FAIL {err}");
            return 1;
        }
    };
    let findings = plan.validate();
    let blocking: Vec<_> = findings.iter().filter(|f| f.blocking()).collect();
    for finding in &findings {
        println!("{}", finding.render());
    }
    // The bases the plan forks from, so a plan that quietly lost its base_ref is
    // visible before anything is dispatched.
    let mut bases: BTreeMap<String, usize> = BTreeMap::new();
    for task in &plan.tasks {
        let base = plan.base_for(task).unwrap_or_else(|| "(unset)".to_string());
        *bases.entry(base).or_default() += 1;
    }
    let bases: Vec<String> = bases.iter().map(|(base, count)| format!("{base} ({count})")).collect();
    println!("bases: {}", bases.join(", "));

    if blocking.is_empty() {
        println!("PASS {} task(s), {} epic(s), no blocking finding", plan.tasks.len(), plan.epics.len());
        0
    } else {
        println!("FAIL {} blocking finding(s)", blocking.len());
        1
    }
}

fn cmd_board(args: &[String]) -> i32 {
    let flags = flags(args);
    let plan = plan::Plan::load(&plan_path(&flags));
    let mut board = board::Board::collect(plan.as_ref().ok(), &state_dir(&flags));
    board.header = format!("{} · {} in flight", board.header, board.in_flight());
    if flags.contains_key("json") {
        println!("{}", board.to_json());
    } else {
        println!("{}", board.render());
    }
    0
}

fn cmd_annex(args: &[String]) -> i32 {
    let flags = flags(args);
    match args.first().map(String::as_str) {
        Some("report") => {}
        _ => usage(),
    }
    let (Some(task), Some(phase)) = (flags.get("task"), flags.get("phase")) else {
        usage()
    };
    if !annex::phase_ok(phase) {
        eprintln!(
            "FAIL {phase:?} is not a phase: use one of {}",
            annex::PHASES.join(", ")
        );
        return 2;
    }
    let mut record = annex::Annex::new(task, phase);
    record.role = flags.get("role").cloned().unwrap_or_else(|| "implementer".to_string());
    record.model = flags.get("model").cloned();
    record.progress = flags.get("progress").cloned();
    record.session = flags.get("session").cloned().unwrap_or_else(|| annex::session_name(task));
    if let Some(tokens) = flags.get("tokens").and_then(|n| n.parse().ok()) {
        record.tokens.input = tokens;
    }
    if let Some(started) = flags.get("started-at").and_then(|n| n.parse().ok()) {
        record.started_at = started;
    }
    match annex::write(&state_dir(&flags), &record) {
        Ok(path) => {
            // A session that is not there is not an error: the annex file is the
            // record, tmux is only the cheap reader in front of it.
            annex::set_tmux_options(&record.session, &record);
            println!("{}", path.display());
            0
        }
        Err(err) => {
            eprintln!("FAIL {err}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn flags_take_both_spellings() {
        let args: Vec<String> = ["--task", "T-1", "--phase=running", "--progress", "3/5 checks"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let got = flags(&args);
        assert_eq!(got["task"], "T-1");
        assert_eq!(got["phase"], "running");
        assert_eq!(got["progress"], "3/5 checks");
    }
}
