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
mod checks;
mod deliver;
mod config;
mod converge;
mod plan;
mod prompts;
mod recover;
mod run;
mod sched;
mod serve;
mod worktree;
mod tmux;

use std::collections::BTreeMap;
use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};

fn usage(code: i32) -> ! {
    eprintln!(
        "usage:
  metronome plan check [PATH]                      (default .metronome/plan.json)
  metronome board [--json] [--plan PATH] [--state-dir DIR]
  metronome status [--json] [--plan PATH] [--state-dir DIR]   (read the board once)
  metronome status --watch [--interval SECS]                   (a human's terminal; --force)
  metronome annex report --task ID --phase PHASE [--role R] [--state-dir DIR]
                       [--session NAME] [--model M] [--progress TEXT]
                       [--tokens N] [--started-at EPOCH]
  metronome run --task ID [--role R] [--command TEMPLATE] [--state-dir DIR]
                [--plan PATH] [--session NAME] [--model M] [--repo DIR]
                [--base-ref BRANCH] [--cwd DIR] [--timeout-secs N]
  metronome tick [--plan PATH] [--state-dir DIR] [--max-parallel N] [--cwd DIR]
                 [--command TEMPLATE] [--dry-run] [--deliver] [--deliver-merge]
                 [--repo DIR] [--base-ref BRANCH] [--gh CMD]
  metronome daemon [--interval SECS] (same options as tick)
  metronome wait --task ID [--interval SECS] [--timeout SECS] [--state-dir DIR]
                     (for a human: returns when the task stops moving)
  metronome dispatch \"ONE SENTENCE\" [--repo DIR] [--plan PATH] [--state-dir DIR]
                     [--command TEMPLATE] [--max-parallel N] [--dry-run]
                     (one sentence -> one sheet -> one tick: never edit by hand)
  metronome prompt --task ID [--role R] [--message TEXT] [--cwd DIR] [--plan PATH]
  metronome init [--cwd DIR] [--base-ref BRANCH] [--force]
  metronome doctor [--cwd DIR] [--plan PATH] [--maki-dir DIR] [--vibe-dir DIR]
  metronome config show [--config PATH] [--cwd DIR]
  metronome checks run --task ID [--state-dir DIR] [--cwd DIR] [--timeout-secs N]
  metronome converge check --task ID --repo DIR [--base-ref BRANCH] [--plan PATH]
  metronome deliver --task ID --repo DIR [--base-ref BRANCH] [--state-dir DIR]
                    [--plan PATH] [--gh CMD] [--merge]
  metronome serve --task ID [--role R] [--command TEMPLATE] [--state-dir DIR]
                  [--plan PATH] [--cwd DIR] [--timeout-secs N] [--repo DIR]
                  [--base-ref BRANCH]
  metronome send --task ID --message TEXT [--state-dir DIR]
  metronome ask --task ID --question TEXT [--state-dir DIR]
  metronome answer --task ID --text TEXT [--state-dir DIR]
  metronome review --task ID --repo DIR [--command TEMPLATE] (one cycle, never two)
  metronome deploy [--task ID] [--repo DIR] [--config PATH] [--base-ref BRANCH]\n                   (defaults: --repo ., --task deploy)"
    );
    std::process::exit(code)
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
            // A flag with no value is `--flag` followed by another flag (or by
            // nothing): taking the next token as its value would swallow the
            // option that follows, which is how a bare `--deliver` once ate the
            // `--gh` command and called the wrong tool.
            match args.get(i + 1) {
                Some(next) if !next.starts_with("--") => {
                    out.insert(rest.to_string(), next.clone());
                    i += 2;
                }
                _ => {
                    out.insert(rest.to_string(), "true".to_string());
                    i += 1;
                }
            }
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
    // The engine hands this to the agents it starts, so an agent that calls
    // `metronome ask` without flags writes where its own pipeline reads. Ignoring
    // it here sent those writes to the global directory instead, and the question
    // landed in a state nobody was watching.
    if let Some(dir) = std::env::var_os("METRONOME_STATE_DIR") {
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
    // A CLI prints into pipes: `metronome board | head`, `| grep -q`, `| less`
    // that quits early. Rust ignores SIGPIPE, so the first write after the reader
    // leaves panics with `Broken pipe`; restoring the default makes the process
    // die quietly, which is what every other shell tool does.
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_DFL);
    }
    let args: Vec<String> = std::env::args().skip(1).collect();
    // `--help` anywhere is a question, not a command: answer it and stop.
    if args.iter().any(|arg| arg == "--help" || arg == "-h") || args.first().map(String::as_str) == Some("help") {
        usage(0);
    }
    let code = match args.first().map(String::as_str) {
        Some("plan") => cmd_plan(&args[1..]),
        Some("board") => cmd_board(&args[1..]),
        Some("status") => cmd_status(&args[1..]),
        Some("annex") => cmd_annex(&args[1..]),
        Some("run") => cmd_run(&args[1..]),
        Some("tick") => cmd_tick(&args[1..]),
        Some("daemon") => cmd_daemon(&args[1..]),
        Some("init") => cmd_init(&args[1..]),
        Some("prompt") => cmd_prompt(&args[1..]),
        Some("wait") => cmd_wait(&args[1..]),
        Some("dispatch") => cmd_dispatch(&args[1..]),
        Some("doctor") => cmd_doctor(&args[1..]),
        Some("config") => cmd_config(&args[1..]),
        Some("checks") => cmd_checks(&args[1..]),
        Some("serve") => cmd_serve(&args[1..]),
        Some("deliver") => cmd_deliver(&args[1..]),
        Some("converge") => cmd_converge(&args[1..]),
        Some("send") => cmd_send(&args[1..]),
        Some("ask") => cmd_ask(&args[1..]),
        Some("answer") => cmd_answer(&args[1..]),
        Some("review") => cmd_review(&args[1..]),
        Some("deploy") => cmd_deploy(&args[1..]),
        _ => usage(2),
    };
    std::process::exit(code);
}

fn cmd_plan(args: &[String]) -> i32 {
    match args.first().map(String::as_str) {
        Some("check") => {}
        _ => usage(2),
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
    cmd_status(args)
}

/// `status` is the board, with one extra permission: `--watch` refreshes it in
/// place. It never decides and never writes; a signal closes the watch with 0.
fn cmd_status(args: &[String]) -> i32 {
    let flags = flags(args);
    let plan_file = plan_path(&flags);
    let state = state_dir(&flags);
    if flags.contains_key("watch") {
        let interactive = std::io::stdout().is_terminal();
        // `--watch` is a human's view: it holds a turn open until a phase moves,
        // and that is exactly what an agent must never do on the human's behalf.
        // A pipe is not an eye, so a non-terminal caller is refused by name.
        if !interactive && !flags.contains_key("force") {
            eprintln!(
                "FAIL --watch is a view for a human at a terminal: it holds the turn open.\n\
                 An agent reads `metronome board` once, reports the rows, and stops.\n\
                 A script that really must follow the board passes --force."
            );
            return 1;
        }
        let seconds = flags
            .get("interval")
            .and_then(|value| value.parse::<u64>().ok())
            .unwrap_or(board::DEFAULT_WATCH_INTERVAL_SECS);
        let interval = board::watch_interval(seconds);
        WATCH_STOP.store(false, Ordering::SeqCst);
        install_watch_signals();
        board::watch(&plan_file, &state, interval, &WATCH_STOP, |board| {
            if interactive {
                print!("\x1b[2J\x1b[H");
            }
            println!("{}", board.render());
            let _ = std::io::Write::flush(&mut std::io::stdout());
        });
        return 0;
    }
    let plan = plan::Plan::load(&plan_file);
    let mut board = board::Board::collect(plan.as_ref().ok(), &state);
    board.header = format!("{} · {} in flight", board.header, board.in_flight());
    if flags.contains_key("json") {
        println!("{}", board.to_json());
    } else {
        println!("{}", board.render());
    }
    0
}

/// Set by SIGINT/SIGTERM so a closed watch leaves through the normal return path
/// and exits 0 instead of being killed by the default signal action.
static WATCH_STOP: AtomicBool = AtomicBool::new(false);

const SIGINT: i32 = 2;
const SIGTERM: i32 = 15;

extern "C" fn watch_signal(_number: i32) {
    WATCH_STOP.store(true, Ordering::SeqCst);
}

extern "C" {
    fn signal(number: i32, handler: extern "C" fn(i32)) -> usize;
}

fn install_watch_signals() {
    // Safety: the handler only stores into an atomic, which is async-signal safe.
    unsafe {
        signal(SIGINT, watch_signal);
        signal(SIGTERM, watch_signal);
    }
}

fn cmd_annex(args: &[String]) -> i32 {
    let flags = flags(args);
    match args.first().map(String::as_str) {
        Some("report") => {}
        _ => usage(2),
    }
    let (Some(task), Some(phase)) = (flags.get("task"), flags.get("phase")) else {
        usage(2)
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

/// Render the command a session runs: this binary, `run`, the task, and every
/// option the wrapper needs. Quoted once, here, so nothing else has to know how.
fn session_command(
    task: &str,
    role: &str,
    plan: &PathBuf,
    state_dir: &PathBuf,
    backend: &str,
    repo: Option<&String>,
    base_ref: &str,
) -> String {
    let exe = std::env::current_exe()
        .map(|path| path.display().to_string())
        .unwrap_or_else(|_| "metronome".to_string());
    let words = [
        exe.as_str(),
        "serve",
        "--task",
        task,
        "--role",
        role,
        "--plan",
        &plan.display().to_string(),
        "--state-dir",
        &state_dir.display().to_string(),
        "--command",
        backend,
    ];
    // A session must know where the task works, or the turn has no worktree and
    // the delivery pass finds nothing to push.
    let mut words: Vec<&str> = words.to_vec();
    let repo_flag;
    let base_flag;
    if let Some(repo) = repo {
        repo_flag = repo.as_str();
        words.extend(["--repo", repo_flag]);
    }
    base_flag = base_ref;
    words.extend(["--base-ref", base_flag]);
    words.iter().map(|word| tmux::shell_quote(word)).collect::<Vec<_>>().join(" ")
}

fn cmd_run(args: &[String]) -> i32 {
    let flags = flags(args);
    let Some(task_id) = flags.get("task") else { usage(2) };
    let state = state_dir(&flags);
    let path = plan_path(&flags);
    let plan = match plan::Plan::load(&path) {
        Ok(plan) => plan,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let Some(task) = plan.task(task_id) else {
        eprintln!("FAIL {task_id} is not a task in {}", path.display());
        return 1;
    };
    let role = flags
        .get("role")
        .or_else(|| task.role.as_ref())
        .cloned()
        .unwrap_or_else(|| "implementer".to_string());
    let config = match config::load(&config::path_for(flags.get("config"), ".")) {
        Ok(config) => config.unwrap_or_default(),
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let backend = flags
        .get("command")
        .cloned()
        .or_else(|| config.engine.backend.clone())
        .unwrap_or_else(|| run::DEFAULT_COMMAND.to_string());
    let model = flags.get("model").cloned().or_else(|| config.role_model(&role));
    let session = flags.get("session").cloned().unwrap_or_else(|| annex::session_name(task_id));
    let cwd = flags.get("cwd").cloned().unwrap_or_else(|| ".".to_string());
    let timeout_secs = flags
        .get("timeout-secs")
        .and_then(|value| value.parse().ok())
        .unwrap_or(checks::DEFAULT_TIMEOUT_SECS);
    let repo_path = flags.get("repo").map(PathBuf::from);
    let base_ref = flags
        .get("base-ref")
        .cloned()
        .or_else(|| task.base_ref.clone())
        .or_else(|| plan.base_ref.clone())
        .or_else(|| config.project.base_ref.clone())
        .unwrap_or_else(|| "main".to_string());
    match run::run(run::Turn {
        state_dir: &state,
        task,
        role: &role,
        command: &backend,
        model,
        session,
        cwd: &cwd,
        timeout_secs,
        message: "",
        repo: repo_path.as_deref(),
        base_ref: &base_ref,
    }) {
        Ok(outcome) => {
            println!(
                "{} {} tokens={} log={} checks={} commit={} worktree={}",
                outcome.annex.task,
                outcome.annex.phase,
                outcome.annex.tokens.total(),
                outcome.log.display(),
                outcome
                    .checks
                    .as_ref()
                    .map(|report| if report.ok { "green".to_string() } else { "red".to_string() })
                    .unwrap_or_else(|| "not run".to_string()),
                outcome.commit.clone().unwrap_or_else(|| "-".to_string()),
                outcome
                    .worktree
                    .as_ref()
                    .map(|path| path.display().to_string())
                    .unwrap_or_else(|| "-".to_string())
            );
            0
        }
        Err(err) => {
            eprintln!("FAIL {err}");
            1
        }
    }
}

fn cmd_tick(args: &[String]) -> i32 {
    let flags = flags(args);
    let state = state_dir(&flags);
    let path = plan_path(&flags);
    let plan = match plan::Plan::load(&path) {
        Ok(plan) => plan,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let cwd = flags.get("cwd").cloned().unwrap_or_else(|| ".".to_string());
    // Repository configuration first, flags after: a flag is a one-off decision,
    // the file is what the checkout decided.
    let config = match config::load(&config::path_for(flags.get("config"), &cwd)) {
        Ok(config) => config.unwrap_or_default(),
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let max_parallel = flags
        .get("max-parallel")
        .and_then(|value| value.parse().ok())
        .unwrap_or_else(|| config.max_parallel())
        .max(1);
    let backend = flags
        .get("command")
        .cloned()
        .or_else(|| config.engine.backend.clone())
        .unwrap_or_else(|| run::DEFAULT_COMMAND.to_string());
    let dry_run = flags.contains_key("dry-run");

    if !dry_run && !tmux::available() {
        eprintln!("FAIL tmux is not installed: an agent runs in its own session");
        return 1;
    }
    let base_ref = flags
        .get("base-ref")
        .cloned()
        .or_else(|| plan.base_ref.clone())
        .or_else(|| config.project.base_ref.clone())
        .unwrap_or_else(|| "main".to_string());
    let live = tmux::sessions();
    let annexes = annex::read_all(&state);
    let now = annex::now();
    let decision = sched::decide(&plan, &annexes, &live, max_parallel, now);

    for task in &decision.dead {
        let mut record = annexes
            .iter()
            .find(|annex| &annex.task == task)
            .cloned()
            .unwrap_or_else(|| annex::Annex::new(task, "dead"));
        record.phase = "dead".to_string();
        record.updated_at = annex::now();
        record.progress = Some(format!("session {} is gone", record.session));
        if !dry_run {
            if let Err(err) = annex::write(&state, &record) {
                eprintln!("FAIL {err}");
                return 1;
            }
        }
        println!("dead {task} (session {} is gone)", record.session);
    }

    for task in &decision.start {
        let session = annex::session_name(task);
        let role = plan
            .task(task)
            .and_then(|entry| entry.role.clone())
            .unwrap_or_else(|| "implementer".to_string());
        // A repository task runs in its own worktree, never in the tree the
        // caller happens to stand in: `tick` started from a checkout must isolate
        // the turn by itself, or the convergence has no branch to compare and a
        // model writes straight into the live working tree.
        // An ops task runs in the tree as it stands: no worktree, no branch, so
        // `tick` hands it the repository itself rather than a copy of it.
        let ops = plan.task(task).map(|entry| entry.is_ops()).unwrap_or(false);
        let repo = if ops {
            flags.get("repo").cloned().or_else(|| Some(cwd.clone()))
        } else {
            flags.get("repo").cloned().or_else(|| {
                crate::worktree::is_repository(Path::new(&cwd)).then(|| cwd.clone())
            })
        };
        // The sheet may name the branch it is cut from -- a task that edits the
        // engine cannot be forked from a base that does not carry it yet. The
        // per-task word wins over the plan's, which is the fallback.
        let task_base = plan
            .task(task)
            .and_then(|entry| entry.base_ref.clone())
            .unwrap_or_else(|| base_ref.clone());
        let command = session_command(task, &role, &path, &state, &backend, repo.as_ref(), &task_base);
        if dry_run {
            println!("would start {task}: tmux new-session -d -s {session} -c {cwd} {command}");
            continue;
        }
        // A parked agent still holds its session name: a retry wakes it with a
        // message instead of starting a second agent on the same branch.
        if tmux::has_session(&session) {
            let message = annexes
                .iter()
                .find(|annex| &annex.task == task)
                .and_then(|annex| annex.progress.clone())
                .unwrap_or_else(|| "retry".to_string());
            match serve::send(&state, task, &format!("retry: {message}")) {
                Ok(_) => println!("wake {task} in {session}"),
                Err(err) => {
                    eprintln!("FAIL {task}: {err}");
                    return 1;
                }
            }
            continue;
        }
        if let Err(err) = tmux::spawn(&session, &cwd, &command) {
            eprintln!("FAIL {task}: {err}");
            return 1;
        }
        println!("start {task} in {session}");
    }

    // Delivery is a second decision, taken after the drain: a task whose turn is
    // done, whose checks are green and which has no PR yet may be pushed. It is
    // opt-in, because pushing is the one step that leaves the machine.
    // `--deliver-merge` is `--deliver` that also merges: a caller who asks for a
    // merge and gets no delivery at all has been silently ignored. A dry run
    // never delivers, whatever is asked: pushing is the one step that leaves the
    // machine, and a rehearsal that pushes is not a rehearsal.
    if !dry_run && (flags.contains_key("deliver") || flags.contains_key("deliver-merge")) {
        let green = annex::read_all(&state)
            .iter()
            .filter(|annex| {
                checks::report_path(&state, &annex.task)
                    .exists()
                    .then(|| std::fs::read_to_string(checks::report_path(&state, &annex.task)).ok())
                    .flatten()
                    .and_then(|text| serde_json::from_str::<checks::Report>(&text).ok())
                    .map(|report| report.ok)
                    .unwrap_or(false)
            })
            .map(|annex| annex.task.clone())
            .collect::<Vec<String>>();
        let gh_command = flags.get("gh").cloned().unwrap_or_else(|| "gh".to_string());
        let merge = flags.contains_key("deliver-merge");
        let base_ref = flags
            .get("base-ref")
            .cloned()
            .or_else(|| plan.base_ref.clone())
            .or_else(|| config.project.base_ref.clone())
            .unwrap_or_else(|| "main".to_string());
        for task in sched::deliverable(&annexes, &green) {
            let Some(entry) = plan.task(&task) else { continue };
            let worktree = crate::worktree::path_for(&state, &task);
            if !worktree.exists() {
                println!("skip {task} (no worktree to deliver)");
                continue;
            }
            let title = entry.title.clone();
            let body = format!("{}\n\nTask {task} from the plan.\n", entry.title);
            match deliver::deliver(&state, &task, &worktree, &base_ref, &gh_command, &title, &body, merge) {
                Ok(delivered) => println!("deliver {task} pr={} merged={}", delivered.pr, delivered.merged),
                Err(err) => println!("FAIL deliver {task}: {err}"),
            }
        }
    }

    for task in &decision.waiting {
        println!("wait {task} (no free slot, max-parallel={max_parallel})");
    }
    if decision.start.is_empty() && decision.dead.is_empty() && decision.waiting.is_empty() {
        println!("nothing to do");
    }
    0
}

fn cmd_daemon(args: &[String]) -> i32 {
    let flags = flags(args);
    let interval = flags
        .get("interval")
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(15)
        .max(1);
    println!("metronome daemon: one drain every {interval}s");
    loop {
        let mut tick_args: Vec<String> = args.iter().filter(|arg| *arg != "--interval").cloned().collect();
        // `--interval N` is the loop's own business, not the pass's.
        if let Some(at) = tick_args.iter().position(|arg| arg == &interval.to_string()) {
            if at > 0 && tick_args[at - 1] == "--interval" {
                tick_args.drain(at - 1..=at);
            }
        }
        let code = cmd_tick(&tick_args);
        if code != 0 {
            eprintln!("metronome daemon: pass failed with {code}, continuing");
        }
        std::thread::sleep(std::time::Duration::from_secs(interval));
    }
}

fn cmd_converge(args: &[String]) -> i32 {
    let flags = flags(args);
    match args.first().map(String::as_str) {
        Some("check") => {}
        _ => usage(2),
    }
    let (Some(task_id), Some(repo)) = (flags.get("task"), flags.get("repo")) else { usage(2) };
    let state = state_dir(&flags);
    let path = plan_path(&flags);
    let plan = match plan::Plan::load(&path) {
        Ok(plan) => plan,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let Some(task) = plan.task(task_id) else {
        eprintln!("FAIL {task_id} is not a task in {}", path.display());
        return 1;
    };
    // Convergence compares a diff against the plan's file list. An operation has
    // neither, so this check has nothing to compare and says so.
    if task.is_ops() {
        eprintln!("FAIL {task_id} is an ops task: no diff, so no convergence to check");
        return 1;
    }
    let base_ref = flags
        .get("base-ref")
        .cloned()
        .or_else(|| plan.base_ref.clone())
        .unwrap_or_else(|| "main".to_string());
    let worktree = crate::worktree::path_for(&state, &task.id);
    let place = if worktree.exists() { worktree } else { PathBuf::from(repo) };
    match converge::changed(&place, &base_ref) {
        Ok(files) => {
            let comparison = converge::compare(&files, task);
            println!(
                "{} changed={} missing={} unexpected={} unchanged={} optional={}",
                if comparison.ok() { "converged" } else { "diverged" },
                files.len(),
                comparison.missing.len(),
                comparison.unexpected.len(),
                comparison.unchanged.len(),
                comparison.optional.len()
            );
            if let Some(reason) = comparison.reason() {
                println!("{reason}");
                return 1;
            }
            0
        }
        Err(err) => {
            eprintln!("FAIL {err}");
            1
        }
    }
}

/// The configuration a fresh project gets: the schema's required keys, the roles
/// the pipeline knows, and nothing invented. `repo` is absolute because a
/// generated file knows exactly where it was generated.
const CONFIG_TEMPLATE: &str = "[project]\nrepo = \"{repo}\"\nbase_ref = \"{base}\"\nmax_parallel = 2\nmax_parallel_qualifiers = 1\n\n[roles.qualifier]\nmodel = \"opencode-go/deepseek-v4.1-flash\"\nthinking = \"low\"\n\n[roles.analyst]\nmodel = \"opencode-go/deepseek-v4.1-flash\"\nthinking = \"low\"\n\n[roles.implementer]\nmodel = \"opencode-go/deepseek-v4.1-flash\"\nthinking = \"low\"\n\n[roles.reviewer]\nmodel = \"opencode-go/deepseek-v4.1-flash\"\nthinking = \"low\"\n\n[roles.deployer]\nmodel = \"opencode-go/deepseek-v4.1-flash\"\nthinking = \"low\"\n\n[checks]\ndefault = [\"bash scripts/validate.sh\"]\nre_run_after_merge = true\ntimeout_secs = 900\n\n[engine]\nbackend = \"{backend}\"\n";

fn current_branch(root: &Path) -> Option<String> {
    let output = Command::new("git")
        .args(["rev-parse", "--abbrev-ref", "HEAD"])
        .current_dir(root)
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let name = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if name.is_empty() || name == "HEAD" {
        None
    } else {
        Some(name)
    }
}

/// `metronome init`: give a repository the two files that make it a Metronome
/// project. Refuses to guess a branch, refuses to overwrite without `--force`,
/// and writes nothing it does not print.
/// `metronome prompt`: the exact words a turn for this task and role would be
/// given, with the repository's paragraphs applied. Configuration that cannot be
/// read without spending a model turn is configuration nobody verifies.
/// `metronome ask`: the agent hits a question a human must answer. The annex
/// carries it so the board shows a task waiting on a person, not a task working.
fn cmd_ask(args: &[String]) -> i32 {
    let flags = flags(args);
    let Some(task_id) = flags.get("task") else { usage(2) };
    let Some(question) = flags.get("question") else { usage(2) };
    if question.trim().is_empty() {
        eprintln!("FAIL an empty question asks nothing");
        return 1;
    }
    let state = state_dir(&flags);
    let mut record = annex::read(&state, task_id).unwrap_or_else(|_| annex::Annex::new(task_id, "running"));
    record.questions.push(question.trim().to_string());
    record.updated_at = annex::now();
    record.progress = Some(format!("asks: {}", question.trim()));
    if let Err(err) = annex::write(&state, &record) {
        eprintln!("FAIL {err}");
        return 1;
    }
    annex::set_tmux_options(&record.session, &record);
    println!("asked {task_id}: {}", question.trim());
    0
}

/// `metronome answer`: the human's answer goes into the annex and into the
/// session's inbox, so a parked agent wakes with it instead of being restarted.
fn cmd_answer(args: &[String]) -> i32 {
    let flags = flags(args);
    let Some(task_id) = flags.get("task") else { usage(2) };
    let Some(text) = flags.get("text") else { usage(2) };
    if text.trim().is_empty() {
        eprintln!("FAIL an empty answer answers nothing");
        return 1;
    }
    let state = state_dir(&flags);
    let mut record = annex::read(&state, task_id).unwrap_or_else(|_| annex::Annex::new(task_id, "running"));
    let question = record.questions.last().cloned();
    record.answers.push(text.trim().to_string());
    record.questions.clear();
    record.updated_at = annex::now();
    record.progress = Some("answered".to_string());
    if let Err(err) = annex::write(&state, &record) {
        eprintln!("FAIL {err}");
        return 1;
    }
    annex::set_tmux_options(&record.session, &record);
    let message = match question {
        Some(question) => format!("answer to `{question}`: {}", text.trim()),
        None => format!("answer: {}", text.trim()),
    };
    match serve::send(&state, task_id, &message) {
        Ok(_) => println!("answered {task_id}"),
        Err(err) => {
            // An answer to a session that no longer exists is still recorded: the
            // next turn reads it, so losing the wake is not losing the answer.
            println!("answered {task_id} (no session to wake: {err})");
        }
    }
    0
}

/// `metronome review`: one review cycle, on the exact commit the task left.
/// A second call is refused by name -- the contract is one cycle, and a loop is
/// not a review.
fn cmd_review(args: &[String]) -> i32 {
    let flags = flags(args);
    let Some(task_id) = flags.get("task") else { usage(2) };
    let Some(repo) = flags.get("repo") else { usage(2) };
    let state = state_dir(&flags);
    let path = plan_path(&flags);
    let plan = match plan::Plan::load(&path) {
        Ok(plan) => plan,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let Some(task) = plan.task(task_id) else {
        eprintln!("FAIL {task_id} is not a task in {}", path.display());
        return 1;
    };
    // A review reads a diff. An operation has none, so a review of it would be a
    // verdict on nothing; its proof is the command's own output.
    if task.is_ops() {
        eprintln!("FAIL {task_id} is an ops task: there is no diff to review, its proof is `command`");
        return 1;
    }
    let mut record = annex::read(&state, task_id).unwrap_or_else(|_| annex::Annex::new(task_id, "verifying"));
    // The review is one more turn of the same task, not a new task: what the
    // implementer spent and which role owns the sheet must survive it.
    let spent_before = record.tokens;
    let task_role = task.role.clone().unwrap_or_else(|| "implementer".to_string());
    if record.reviews >= 1 {
        eprintln!(
            "FAIL {task_id} already had its review cycle ({})",
            record.review.clone().unwrap_or_else(|| "no verdict".to_string())
        );
        return 1;
    }
    let worktree = crate::worktree::path_for(&state, &task.id);
    let place = if worktree.exists() {
        worktree
    } else {
        PathBuf::from(repo)
    };
    let config = config::load(&config::path_for(flags.get("config"), repo)).ok().flatten().unwrap_or_default();
    let role = flags
        .get("role")
        .cloned()
        .or_else(|| config.review.role.clone())
        .unwrap_or_else(|| "reviewer".to_string());
    let command = flags
        .get("command")
        .cloned()
        .or_else(|| config.review.command.clone())
        .or_else(|| config.engine.backend.clone())
        .unwrap_or_else(|| run::DEFAULT_COMMAND.to_string());
    let model = flags.get("model").cloned().or_else(|| config.role_model(&role));
    let base_ref = flags
        .get("base-ref")
        .cloned()
        .or_else(|| plan.base_for(task))
        .unwrap_or_else(|| "main".to_string());
    let outcome = run::run(run::Turn {
        state_dir: &state,
        task,
        role: &role,
        command: &command,
        model,
        session: record.session.clone(),
        cwd: place.to_str().unwrap_or("."),
        timeout_secs: flags
            .get("timeout-secs")
            .and_then(|value| value.parse().ok())
            .unwrap_or(checks::DEFAULT_TIMEOUT_SECS),
        message: "This is the single review cycle for this task: read the diff, then print one last line `REVIEW: pass` or `REVIEW: fail <reason>`.",
        repo: None,
        base_ref: &base_ref,
    });
    let outcome = match outcome {
        Ok(outcome) => outcome,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let text = std::fs::read_to_string(&outcome.log).unwrap_or_default();
    // The verdict is found anywhere in the transcript, scanned from the end: a
    // reviewer that prints JSON puts the line inside a string, and a reviewer
    // that says something afterwards must not bury it. The last `REVIEW:` wins.
    let verdict = text
        .lines()
        .rev()
        .find_map(|line| {
            let at = line.find("REVIEW:")?;
            let rest = &line[at + "REVIEW:".len()..];
            // Stop at the end of the quoted string a JSON transcript wraps it in.
            let rest = rest.split(['"', '\\']).next().unwrap_or(rest);
            Some(rest.trim().to_string())
        })
        .unwrap_or_else(|| "fail no verdict line: the review named nothing".to_string());
    record = annex::read(&state, task_id).unwrap_or(outcome.annex);
    record.tokens = crate::annex::Tokens {
        input: spent_before.input.saturating_add(record.tokens.input),
        output: spent_before.output.saturating_add(record.tokens.output),
    };
    record.role = task_role;
    record.reviews = record.reviews.saturating_add(1);
    let passed = verdict.to_lowercase().starts_with("pass");
    record.review = Some(if passed { "pass".to_string() } else { verdict.clone() });
    record.phase = if passed { "done".to_string() } else { "blocked".to_string() };
    record.updated_at = annex::now();
    record.progress = Some(format!("review: {verdict}"));
    if let Err(err) = annex::write(&state, &record) {
        eprintln!("FAIL {err}");
        return 1;
    }
    annex::set_tmux_options(&record.session, &record);
    println!("review {task_id} reviews={} verdict={verdict}", record.reviews);
    if passed { 0 } else { 1 }
}

/// `metronome deploy`: run what this repository calls deployment, in the merged
/// base, and record it. No command configured is a refusal, not a silent success.
fn cmd_deploy(args: &[String]) -> i32 {
    let flags = flags(args);
    // Deploying is a whole-project act, not a task: standing in the checkout is
    // enough, and the record lands under a reserved name so no caller has to
    // invent a task id to ship.
    let task_id = flags.get("task").cloned().unwrap_or_else(|| "deploy".to_string());
    let repo = flags.get("repo").cloned().unwrap_or_else(|| ".".to_string());
    let task_id = task_id.as_str();
    let repo = repo.as_str();
    let state = state_dir(&flags);
    let config = match config::load(&config::path_for(flags.get("config"), repo)) {
        Ok(Some(config)) => config,
        Ok(None) => {
            eprintln!("FAIL no configuration under {repo}: nothing says what deploying means");
            return 1;
        }
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let Some(command) = flags.get("command").cloned().or_else(|| config.deploy.command.clone()) else {
        eprintln!("FAIL no [deploy] command in the configuration: deploying would be a claim");
        return 1;
    };
    // Deploying means deploying the *merged* base, so the checkout is brought up
    // to the remote first. Without this the command runs on the commit the tree
    // was cut from, passes for the wrong reason, and the board claims a
    // deployment that predates the work.
    let base_ref = flags
        .get("base-ref")
        .cloned()
        .or_else(|| config.project.base_ref.clone())
        .unwrap_or_else(|| "main".to_string());
    let synced = match crate::worktree::sync_base(Path::new(repo), &base_ref) {
        Ok(sha) => sha,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let output = Command::new("sh").arg("-c").arg(&command).current_dir(repo).output();
    let (status, text) = match output {
        Ok(output) => (
            output.status.success(),
            format!(
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            ),
        ),
        Err(err) => {
            eprintln!("FAIL cannot run `{command}`: {err}");
            return 1;
        }
    };
    let mut record = annex::read(&state, task_id).unwrap_or_else(|_| annex::Annex::new(task_id, "done"));
    let last = text.lines().rev().find(|line| !line.trim().is_empty()).unwrap_or("").trim().to_string();
    record.deployed = Some(if status { "ok".to_string() } else { format!("fail: {last}") });
    record.updated_at = annex::now();
    record.progress = Some(format!(
        "deploy: {}{}",
        record.deployed.clone().unwrap_or_default(),
        if synced.is_empty() {
            String::new()
        } else {
            format!(" at {}", &synced[..7.min(synced.len())])
        }
    ));
    if let Err(err) = annex::write(&state, &record) {
        eprintln!("FAIL {err}");
        return 1;
    }
    println!("deploy {task_id} {}", if status { "ok" } else { "FAIL" });
    if status { 0 } else { 1 }
}

/// One model turn, with the prompt on stdin and everything it prints captured.
/// Used where the answer *is* the product: a sheet, a verdict, a diagnosis.
fn ask_backend(command: &str, cwd: &Path, prompt: &str) -> Result<String, String> {
    use std::io::Write;
    let mut child = Command::new("sh")
        .arg("-c")
        .arg(command)
        .current_dir(cwd)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .map_err(|err| format!("cannot run `{command}`: {err}"))?;
    child
        .stdin
        .as_mut()
        .ok_or_else(|| "the backend has no stdin".to_string())?
        .write_all(prompt.as_bytes())
        .map_err(|err| format!("cannot write the prompt: {err}"))?;
    let out = child.wait_with_output().map_err(|err| format!("the backend died: {err}"))?;
    let mut text = String::from_utf8_lossy(&out.stdout).to_string();
    if !out.status.success() {
        text.push_str(&String::from_utf8_lossy(&out.stderr));
    }
    Ok(text)
}

/// The prompt that turns one sentence into one sheet. It names the repository,
/// the five fields, and the rule that a decision the model cannot take is a
/// question -- never an invented file.
fn dispatch_prompt(intention: &str, repo: &str) -> String {
    format!(
        "You are the qualifier. Turn one intention into exactly one task sheet for the\n\
         repository at {repo}.\n\n\
         The intention, in the human's words:\n{intention}\n\n\
         Read the repository (README, the test command, the layout) before answering.\n\
         Reply with ONE JSON object and nothing else:\n\
         {{\"title\": \"...\", \"files\": [\"path/that/must/change\"], \"acceptance\": [\"what a human\n\
         would accept, one line each\"], \"checks\": [\"the command that proves it\"]}}\n\n\
         Rules:\n\
         First decide the lane, and say it in `kind`:\n\
         - \"code\": a change to this repository (a feature, a fix, a refactor). It needs\n\
           files, checks, a branch, one review, a merge and a deployment.\n\
         - \"ops\": an operation on the running system -- maintenance, a stuck service,\n\
           a repair, a one-shot command, a technical investigation. It needs a command\n\
           and nothing else: no diff, no branch, no merge.\n\
         For \"code\": files must be real paths in this repository that the change must\n\
         modify, and checks must be a command that fails before the change and passes\n\
         after; a task with no file to change is not a task. For \"ops\": command must be\n\
         the command that performs and proves the operation.\n\
         If the intention is already delivered, or you cannot decide, reply\n\
         {{\"question\": \"...\"}} and nothing else.\n"
    )
}

/// The last JSON object in a transcript that looks like a sheet. A model wraps
/// its answer in prose often enough that reading only the whole text would fail
/// on a correct answer.
/// Every string a JSONL transcript carries, concatenated: a backend that speaks
/// `stream-json` puts the model's answer inside a JSON string, so the sheet is
/// quoted, escaped, and invisible to a reader of the raw bytes. This is the text
/// the model actually wrote.
fn spoken_text(raw: &str) -> String {
    fn walk(value: &serde_json::Value, out: &mut String) {
        match value {
            serde_json::Value::String(text) => {
                out.push_str(text);
                out.push('\n');
            }
            serde_json::Value::Array(items) => items.iter().for_each(|item| walk(item, out)),
            serde_json::Value::Object(map) => map.values().for_each(|item| walk(item, out)),
            _ => {}
        }
    }
    let mut out = String::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if !trimmed.starts_with('{') {
            out.push_str(line);
            out.push('\n');
            continue;
        }
        match serde_json::from_str::<serde_json::Value>(trimmed) {
            Ok(value) => walk(&value, &mut out),
            Err(_) => {
                out.push_str(line);
                out.push('\n');
            }
        }
    }
    out
}

fn extract_sheet(raw: &str) -> Result<serde_json::Value, String> {
    // The transcript first, then the raw bytes: a plain-text backend has nothing
    // to unwrap, and asking the decoder for one costs nothing.
    for text in [spoken_text(raw), raw.to_string()] {
        if let Ok(found) = find_sheet(&text) {
            return Ok(found);
        }
    }
    let tail: String = raw.chars().rev().take(400).collect::<Vec<char>>().into_iter().rev().collect();
    Err(format!(
        "the backend answered with no sheet: nothing with a title and files (or an ops command). It said: {tail}"
    ))
}

fn find_sheet(text: &str) -> Result<serde_json::Value, String> {
    let bytes: Vec<char> = text.chars().collect();
    let mut candidates: Vec<String> = Vec::new();
    for start in 0..bytes.len() {
        if bytes[start] != '{' {
            continue;
        }
        let mut depth = 0i32;
        for end in start..bytes.len() {
            match bytes[end] {
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if depth == 0 {
                        candidates.push(bytes[start..=end].iter().collect());
                        break;
                    }
                }
                _ => {}
            }
        }
    }
    for candidate in candidates.iter().rev() {
        if let Ok(value) = serde_json::from_str::<serde_json::Value>(candidate) {
            if value.get("question").is_some() {
                return Ok(value);
            }
            let has_files = value.get("files").and_then(|v| v.as_array()).map(|a| !a.is_empty()).unwrap_or(false);
            let is_ops = value.get("kind").and_then(|v| v.as_str()) == Some("ops");
            if value.get("title").is_some() && (has_files || is_ops) {
                return Ok(value);
            }
        }
    }
    Err("the backend answered with no sheet: nothing with a title and files (or an ops command)".to_string())
}

/// `T-YYYYMMDD-xxxx`, the identifier the plan schema demands.
fn next_task_id(epoch: u64, salt: u64) -> String {
    // Days since the epoch, then the civil date: no dependency, no clock skew.
    let days = (epoch / 86_400) as i64;
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    let alphabet = b"abcdefghijklmnopqrstuvwxyz0123456789";
    let mut n = salt;
    let mut suffix = String::new();
    for _ in 0..4 {
        suffix.push(alphabet[(n % alphabet.len() as u64) as usize] as char);
        n /= alphabet.len() as u64;
    }
    format!("T-{year:04}{m:02}{d:02}-{suffix}")
}

/// `metronome dispatch "<one sentence>"`: the whole gesture, in one call.
///
/// A session that has to hand-edit a file to answer a sentence will hand-edit the
/// file. This gives it the honest alternative: one command that turns the
/// sentence into a sheet, checks the plan and starts the agent.
fn cmd_dispatch(args: &[String]) -> i32 {
    let flags = flags(args);
    let cwd = flags.get("cwd").cloned().unwrap_or_else(|| ".".to_string());
    let repo = flags.get("repo").cloned().unwrap_or_else(|| cwd.clone());
    // The sentence comes right after the subcommand: `metronome dispatch "add a
    // label" --repo .`. Looking for "the first non-flag anywhere" would swallow a
    // flag's value and dispatch a path as if it were the request.
    let intention = flags
        .get("intention")
        .cloned()
        .or_else(|| args.first().filter(|arg| !arg.starts_with("--")).cloned());
    let Some(intention) = intention else {
        eprintln!("FAIL dispatch needs the sentence: metronome dispatch \"add a label\"");
        return 2;
    };
    let state = state_dir(&flags);
    let path = plan_path(&flags);
    let config = config::load(&config::path_for(flags.get("config"), &repo))
        .ok()
        .flatten()
        .unwrap_or_default();
    let command = flags
        .get("command")
        .cloned()
        .or_else(|| config.engine.backend.clone())
        .unwrap_or_else(|| run::DEFAULT_COMMAND.to_string());
    let prompt = dispatch_prompt(&intention, &repo);
    let answer = match ask_backend(&command, Path::new(&cwd), &prompt) {
        Ok(answer) => answer,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let sheet = match extract_sheet(&answer) {
        Ok(sheet) => sheet,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    if let Some(question) = sheet.get("question").and_then(|value| value.as_str()) {
        // The qualifier could not decide: that is a question for the human, not a
        // sheet invented on their behalf.
        println!("dispatch blocked: {question}");
        return 0;
    }
    let mut plan = match plan::Plan::load(&path) {
        Ok(plan) => plan,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let before = std::fs::read_to_string(&path).unwrap_or_default();
    let salt = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos() as u64 + d.as_secs())
        .unwrap_or(0);
    let mut task = sheet.clone();
    if task.get("id").is_none() {
        task["id"] = serde_json::Value::String(next_task_id(annex::now(), salt));
    }
    let id = task["id"].as_str().unwrap_or_default().to_string();
    match serde_json::from_value::<plan::Task>(task) {
        Ok(task) => plan.tasks.push(task),
        Err(err) => {
            eprintln!("FAIL the sheet is not a task: {err}");
            return 1;
        }
    }
    let text = match serde_json::to_string_pretty(&plan) {
        Ok(text) => text + "\n",
        Err(err) => {
            eprintln!("FAIL cannot write the plan: {err}");
            return 1;
        }
    };
    if let Err(err) = std::fs::write(&path, &text) {
        eprintln!("FAIL {err}");
        return 1;
    }
    // The plan is the contract: a sheet that plan check refuses is rolled back
    // rather than dispatched, because an agent given a broken sheet is worse off
    // than a human told what is missing.
    let findings: Vec<String> = plan.validate().iter().filter(|f| f.blocking()).map(|f| f.render()).collect();
    if !findings.is_empty() {
        let _ = std::fs::write(&path, before);
        for finding in findings {
            eprintln!("{finding}");
        }
        eprintln!("FAIL the sheet for {id} was refused and rolled back");
        return 1;
    }
    let lane = plan
        .task(&id)
        .map(|task| if task.is_ops() { "ops" } else { "code" })
        .unwrap_or("code");
    println!("dispatch {id} queued ({lane} lane) in {}", path.display());
    let mut tick_args: Vec<String> = vec![
        "--plan".to_string(),
        path.display().to_string(),
        "--state-dir".to_string(),
        state.display().to_string(),
        "--repo".to_string(),
        repo.clone(),
    ];
    if let Some(parallel) = flags.get("max-parallel") {
        tick_args.extend(["--max-parallel".to_string(), parallel.clone()]);
    }
    if flags.contains_key("dry-run") {
        tick_args.push("--dry-run".to_string());
    }
    cmd_tick(&tick_args)
}

/// `metronome wait --task T-…`: block until that task stops moving, for a human.
///
/// The engine has no callback into a session, and it should not: a turn that
/// waits on a machine is a session held hostage. What a human needs is the
/// opposite -- a command *they* run in *their* terminal, which returns when the
/// answer exists. That is this one. It sleeps inside the process, never in a
/// turn, which is why an agent is not allowed to use it to fake progress.
fn cmd_wait(args: &[String]) -> i32 {
    let flags = flags(args);
    let Some(task_id) = flags.get("task") else {
        eprintln!("FAIL wait needs --task ID");
        return 2;
    };
    let state = state_dir(&flags);
    let interval = flags.get("interval").and_then(|v| v.parse::<u64>().ok()).unwrap_or(5);
    let timeout = flags.get("timeout").and_then(|v| v.parse::<u64>().ok()).unwrap_or(0);
    // A typo must not hang forever: a task the plan does not declare and that has
    // no annex is not "queued", it does not exist.
    let declared = plan::Plan::load(&plan_path(&flags))
        .map(|plan| plan.task(task_id).is_some())
        .unwrap_or(false);
    if !declared && annex::read(&state, task_id).is_err() {
        eprintln!("FAIL {task_id} is not a task in the plan and has no report: nothing to wait for");
        return 1;
    }
    let started = annex::now();
    let mut last = String::new();
    loop {
        let record = annex::read(&state, task_id).ok();
        let phase = record
            .as_ref()
            .map(|annex| annex.phase.clone())
            .unwrap_or_else(|| "queued".to_string());
        if phase != last {
            println!("{task_id} {phase}");
            last = phase.clone();
        }
        let question = record.as_ref().and_then(|annex| annex.questions.last().cloned());
        match phase.as_str() {
            "done" => return 0,
            "blocked" | "dead" => {
                match question {
                    Some(question) => println!("  waiting on an answer: {question}"),
                    None => {
                        if let Some(progress) = record.as_ref().and_then(|annex| annex.progress.clone()) {
                            println!("  {progress}");
                        }
                    }
                }
                return 1;
            }
            _ => {}
        }
        if timeout > 0 && annex::now().saturating_sub(started) >= timeout {
            println!("{task_id} still {phase} after {timeout}s");
            return 2;
        }
        std::thread::sleep(std::time::Duration::from_secs(interval));
    }
}

fn cmd_prompt(args: &[String]) -> i32 {
    let flags = flags(args);
    let Some(task_id) = flags.get("task") else { usage(2) };
    let cwd = flags.get("cwd").cloned().unwrap_or_else(|| ".".to_string());
    // `--cwd` names the checkout, so the plan is read from *that* checkout: the
    // prompt a repository renders is the prompt its own plan describes, not one
    // found relative to wherever the caller happened to stand.
    let path = flags
        .get("plan")
        .map(PathBuf::from)
        .unwrap_or_else(|| Path::new(&cwd).join(".metronome/plan.json"));
    let plan = match plan::Plan::load(&path) {
        Ok(plan) => plan,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let Some(task) = plan.task(task_id) else {
        eprintln!("FAIL {task_id} is not a task in {}", path.display());
        return 1;
    };
    let role = flags
        .get("role")
        .cloned()
        .or_else(|| task.role.clone())
        .unwrap_or_else(|| "implementer".to_string());
    let prompts_path = crate::prompts::path_for(&cwd);
    let prompts = match crate::prompts::load(&prompts_path) {
        Ok(prompts) => prompts,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let message = flags.get("message").cloned().unwrap_or_default();
    let prompt = run::render_prompt_with(task, &role, &message, prompts.as_ref());
    print!("{prompt}");
    match &prompts {
        Some(prompts) if !prompts.is_empty() => {
            eprintln!("-- {} applies to role {role}", prompts_path.display())
        }
        Some(_) => eprintln!("-- {} is empty", prompts_path.display()),
        None => eprintln!("-- no {}: the shipped words", prompts_path.display()),
    }
    0
}

/// The backend this machine can actually run. `init` used to write `maki` on every
/// host, so a checkout on a machine with only Vibe produced sessions that never
/// started -- the configuration named a program that was not there.
fn default_backend() -> String {
    let has = |program: &str| {
        std::env::var_os("PATH")
            .map(|paths| {
                std::env::split_paths(&paths).any(|dir| {
                    let candidate = dir.join(program);
                    candidate.is_file()
                        && std::fs::metadata(&candidate)
                            .map(|meta| {
                                use std::os::unix::fs::PermissionsExt;
                                meta.permissions().mode() & 0o111 != 0
                            })
                            .unwrap_or(false)
                })
            })
            .unwrap_or(false)
    };
    if has("maki") {
        "maki -p --output-format stream-json".to_string()
    } else if has("vibe") {
        // Vibe's flag is --output (not --output-format), and a headless session
        // refuses bash without the policy.
        "vibe -p --approval-policy auto-approve --output text --max-turns 20".to_string()
    } else {
        "maki -p --output-format stream-json".to_string()
    }
}

fn cmd_init(args: &[String]) -> i32 {
    let flags = flags(args);
    let cwd = flags.get("cwd").cloned().unwrap_or_else(|| ".".to_string());
    let root = match std::path::absolute(Path::new(&cwd)) {
        Ok(path) => path,
        Err(err) => {
            eprintln!("FAIL cannot resolve {cwd}: {err}");
            return 1;
        }
    };
    if !crate::worktree::is_repository(&root) {
        eprintln!("FAIL {} is not a git work tree: Metronome forks every task from a branch", root.display());
        return 1;
    }
    let base_ref = match flags.get("base-ref").cloned().or_else(|| current_branch(&root)) {
        Some(branch) => branch,
        None => {
            eprintln!("FAIL no branch to fork from: pass --base-ref BRANCH");
            return 1;
        }
    };
    let force = flags.contains_key("force");
    let dir = root.join(".metronome");
    if let Err(err) = std::fs::create_dir_all(&dir) {
        eprintln!("FAIL cannot create {}: {err}", dir.display());
        return 1;
    }
    let plan_path = dir.join("plan.json");
    let config_path = dir.join("config.toml");
    let mut wrote = Vec::new();
    let mut refused = Vec::new();
    for (path, body) in [
        (
            &plan_path,
            format!("{{\n  \"version\": 1,\n  \"base_ref\": \"{base_ref}\",\n  \"epics\": [],\n  \"tasks\": []\n}}\n"),
        ),
        (
            &config_path,
            CONFIG_TEMPLATE
                .replace("{repo}", &root.display().to_string())
                .replace("{base}", &base_ref)
                .replace("{backend}", &default_backend()),
        ),
    ] {
        if path.exists() && !force {
            refused.push(path.display().to_string());
            continue;
        }
        if let Err(err) = std::fs::write(path, body) {
            eprintln!("FAIL cannot write {}: {err}", path.display());
            return 1;
        }
        wrote.push(path.display().to_string());
    }
    // A skill is loaded by a sentence that triggers it; a project's instructions
    // are read by every session, always. The rule that a bound repository is
    // dispatched, never hand-edited, belongs there -- the skill alone has been
    // read and ignored.
    let agents = root.join("AGENTS.md");
    let block = "<!-- metronome:begin -->\n\
## This repository is driven by Metronome\n\
\n\
Never edit the code of this repository yourself, not even for a one-line change.\n\
You are the conductor:\n\
\n\
```bash\n\
metronome dispatch \"<the sentence, in the human's words>\"\n\
metronome board            # once, then report and stop\n\
```\n\
\n\
`dispatch` asks the qualifier for one sheet, refuses it if `plan check` would,\n\
and starts the agent in its own tmux session and worktree. An operation on the\n\
running system (maintenance, a stuck service, a repair) becomes an `ops` sheet\n\
with a command instead of a diff: same command, no branch, no merge.\n\
\n\
Do not wait for it. Report the board as it stands and end the turn.\n\
<!-- metronome:end -->\n";
    let existing = std::fs::read_to_string(&agents).unwrap_or_default();
    if !existing.contains("<!-- metronome:begin -->") {
        let joined = if existing.trim().is_empty() {
            block.to_string()
        } else {
            format!("{}\n{}\n", existing.trim_end(), block)
        };
        match std::fs::write(&agents, joined) {
            Ok(_) => println!("wrote {}", agents.display()),
            Err(err) => eprintln!("FAIL cannot write {}: {err}", agents.display()),
        }
    } else {
        println!("kept {} (the Metronome block is already there)", agents.display());
    }
    for path in &wrote {
        println!("wrote {path}");
    }
    for path in &refused {
        println!("kept {path} (already there; --force rewrites it)");
    }
    if wrote.is_empty() && !refused.is_empty() {
        println!("nothing to do: {base_ref} is already a Metronome project");
    } else {
        println!("base {base_ref} · next: metronome doctor, then write the plan's tasks");
    }
    0
}

/// Resolve a command the way a shell would: the first PATH entry that holds an
/// executable file. A backend that only exists in the config is not a backend.
fn on_path(program: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(program);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

/// `metronome doctor`: is this checkout usable from a fresh session? Every line
/// answers one question, a `FAIL` line names what to fix, and the exit code is
/// the verdict. It writes nothing -- a doctor that treats is not a doctor.
fn cmd_doctor(args: &[String]) -> i32 {
    let flags = flags(args);
    let cwd = flags.get("cwd").cloned().unwrap_or_else(|| ".".to_string());
    let root = std::path::absolute(Path::new(&cwd)).unwrap_or_else(|_| PathBuf::from(&cwd));
    let mut failures = 0;
    let ok = |line: String| println!("ok {line}");
    let mut fail = |line: String| {
        println!("FAIL {line}");
        failures += 1;
    };

    // The two things a task needs from the place it is started in.
    if crate::worktree::is_repository(&root) {
        ok(format!("repository {}", root.display()));
    } else {
        fail(format!("{} is not a git work tree", root.display()));
    }
    match on_path("tmux") {
        Some(path) => ok(format!("tmux {}", path.display())),
        None => fail("tmux is not on PATH: one agent, one session needs it".to_string()),
    }
    match on_path("git") {
        Some(path) => ok(format!("git {}", path.display())),
        None => fail("git is not on PATH".to_string()),
    }

    // The plan and the configuration this repository carries. Both are read from
    // the directory the doctor was pointed at, never from where it was started.
    let plan_path = match flags.get("plan") {
        Some(path) => PathBuf::from(path),
        None => root.join(".metronome/plan.json"),
    };
    match plan::Plan::load(&plan_path) {
        Ok(plan) => {
            let findings: Vec<String> = plan
                .validate()
                .into_iter()
                .filter(|finding| finding.blocking())
                .map(|finding| finding.render())
                .collect();
            if findings.is_empty() {
                ok(format!("plan {} ({} task(s))", plan_path.display(), plan.tasks.len()));
            } else {
                fail(format!("plan {}: {}", plan_path.display(), findings.join("; ")));
            }
        }
        Err(err) => fail(err),
    }
    let config_path = config::path_for(flags.get("config"), &root.display().to_string());
    match config::load(&config_path) {
        Ok(Some(config)) => {
            ok(format!(
                "config {} (base_ref = {})",
                config_path.display(),
                config.project.base_ref.clone().unwrap_or_else(|| "unset".to_string())
            ));
            let backend = config
                .engine
                .backend
                .clone()
                .unwrap_or_else(|| run::DEFAULT_COMMAND.to_string());
            let program = backend.split_whitespace().next().unwrap_or("");
            if on_path(program).is_some() {
                ok(format!("backend {backend}"));
            } else {
                fail(format!("backend `{program}` is not on PATH: {backend}"));
            }
        }
        Ok(None) => fail(format!("no configuration at {}: run metronome init", config_path.display())),
        Err(err) => fail(err),
    }

    // What a session loads: the plugin for maki, the skill for both.
    let maki_dir = flags.get("maki-dir").map(PathBuf::from).unwrap_or_else(|| {
        std::env::var_os("MAKI_CONFIG_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".config/maki"))
    });
    if maki_dir.join("lua/metronome/engine.lua").is_file() {
        ok(format!("maki plugin {}", maki_dir.join("lua/metronome").display()));
    } else {
        fail(format!("no maki plugin under {}: run scripts/install.sh", maki_dir.display()));
    }
    let vibe_dir = flags.get("vibe-dir").map(PathBuf::from).unwrap_or_else(|| {
        PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".vibe")
    });
    for (program, dir) in [("maki", &maki_dir), ("vibe", &vibe_dir)] {
        if dir.join("skills/metronome-engine/SKILL.md").is_file() {
            ok(format!("{program} skill {}", dir.join("skills/metronome-engine").display()));
        } else {
            fail(format!("no {program} skill under {}: run scripts/install.sh", dir.display()));
        }
    }

    if failures == 0 {
        println!("PASS this checkout is usable from a fresh maki or vibe session");
        0
    } else {
        println!("FAIL {failures} thing(s) to fix before a session can drive this repository");
        1
    }
}

fn cmd_deliver(args: &[String]) -> i32 {
    let flags = flags(args);
    let Some(task_id) = flags.get("task") else { usage(2) };
    if flags.get("repo").is_none() {
        usage(2);
    }
    let state = state_dir(&flags);
    let path = plan_path(&flags);
    let plan = match plan::Plan::load(&path) {
        Ok(plan) => plan,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let Some(task) = plan.task(task_id) else {
        eprintln!("FAIL {task_id} is not a task in {}", path.display());
        return 1;
    };
    // Delivery pushes a branch and opens a pull request. An operation produced
    // neither: its evidence is the command's report, not a commit.
    if task.is_ops() {
        eprintln!("FAIL {task_id} is an ops task: there is no branch to push or merge");
        return 1;
    }
    let config = config::load(&config::path_for(flags.get("config"), "."))
        .ok()
        .flatten()
        .unwrap_or_default();
    let base_ref = flags
        .get("base-ref")
        .cloned()
        .or_else(|| plan.base_ref.clone())
        .or_else(|| config.project.base_ref.clone())
        .unwrap_or_else(|| "main".to_string());
    let worktree = crate::worktree::path_for(&state, &task.id);
    if !worktree.exists() {
        eprintln!("FAIL no worktree at {}: run the task first", worktree.display());
        return 1;
    }
    let gh_command = flags.get("gh").cloned().unwrap_or_else(|| "gh".to_string());
    let body = format!("{}\n\nTask {} from the plan.\n", task.title, task.id);
    match deliver::deliver(
        &state,
        &task.id,
        &worktree,
        &base_ref,
        &gh_command,
        &task.title,
        &body,
        flags.contains_key("merge"),
    ) {
        Ok(delivered) => {
            println!("delivered={} merged={}", delivered.pr, delivered.merged);
            0
        }
        Err(err) => {
            eprintln!("FAIL {err}");
            1
        }
    }
}

/// The long-lived session: one turn, then park until someone sends the next
/// instruction. This is what `tick` starts, so a finished agent waits instead of
/// dying with its transcript.
fn cmd_serve(args: &[String]) -> i32 {
    let flags = flags(args);
    let Some(task_id) = flags.get("task") else { usage(2) };
    let state = state_dir(&flags);
    let path = plan_path(&flags);
    let cwd = flags.get("cwd").cloned().unwrap_or_else(|| ".".to_string());
    let timeout_secs = flags
        .get("timeout-secs")
        .and_then(|value| value.parse().ok())
        .unwrap_or(checks::DEFAULT_TIMEOUT_SECS);
    let session = flags.get("session").cloned().unwrap_or_else(|| annex::session_name(task_id));

    let mut first = true;
    loop {
        let messages = if first {
            first = false;
            vec![String::new()]
        } else {
            serve::drain(&state, task_id)
        };
        if messages.is_empty() {
            serve::wait(task_id);
            continue;
        }
        for message in messages {
            let plan = match plan::Plan::load(&path) {
                Ok(plan) => plan,
                Err(err) => {
                    eprintln!("FAIL {err}");
                    return 1;
                }
            };
            let Some(task) = plan.task(task_id) else {
                eprintln!("FAIL {task_id} is not a task in {}", path.display());
                return 1;
            };
            let config = config::load(&config::path_for(flags.get("config"), &cwd))
                .ok()
                .flatten()
                .unwrap_or_default();
            let role = flags
                .get("role")
                .cloned()
                .or_else(|| task.role.clone())
                .unwrap_or_else(|| "implementer".to_string());
            let backend = flags
                .get("command")
                .cloned()
                .or_else(|| config.engine.backend.clone())
                .unwrap_or_else(|| run::DEFAULT_COMMAND.to_string());
            let model = flags.get("model").cloned().or_else(|| config.role_model(&role));
            let repo_path = flags.get("repo").map(PathBuf::from);
            let base_ref = flags
                .get("base-ref")
                .cloned()
                .or_else(|| plan.base_ref.clone())
                .or_else(|| config.project.base_ref.clone())
                .unwrap_or_else(|| "main".to_string());
            let outcome = run::run(run::Turn {
                state_dir: &state,
                task,
                role: &role,
                command: &backend,
                model,
                session: session.clone(),
                cwd: &cwd,
                timeout_secs,
                message: &message,
                repo: repo_path.as_deref(),
                base_ref: &base_ref,
            });
            match outcome {
                Ok(outcome) => println!(
                    "{} {} tokens={} log={}",
                    outcome.annex.task,
                    outcome.annex.phase,
                    outcome.annex.tokens.total(),
                    outcome.log.display()
                ),
                Err(err) => {
                    eprintln!("FAIL {err}");
                    return 1;
                }
            }
        }
    }
}

fn cmd_send(args: &[String]) -> i32 {
    let flags = flags(args);
    let Some(task_id) = flags.get("task") else { usage(2) };
    let Some(message) = flags.get("message") else { usage(2) };
    match serve::send(&state_dir(&flags), task_id, message) {
        Ok(path) => {
            println!("queued for {task_id} in {}", path.display());
            0
        }
        Err(err) => {
            eprintln!("FAIL {err}");
            1
        }
    }
}

fn cmd_checks(args: &[String]) -> i32 {
    let flags = flags(args);
    match args.first().map(String::as_str) {
        Some("run") => {}
        _ => usage(2),
    }
    let Some(task_id) = flags.get("task") else { usage(2) };
    let state = state_dir(&flags);
    let path = plan_path(&flags);
    let plan = match plan::Plan::load(&path) {
        Ok(plan) => plan,
        Err(err) => {
            eprintln!("FAIL {err}");
            return 1;
        }
    };
    let Some(task) = plan.task(task_id) else {
        eprintln!("FAIL {task_id} is not a task in {}", path.display());
        return 1;
    };
    let cwd = flags.get("cwd").cloned().unwrap_or_else(|| ".".to_string());
    let timeout_secs = flags
        .get("timeout-secs")
        .and_then(|value| value.parse().ok())
        .unwrap_or(checks::DEFAULT_TIMEOUT_SECS);
    match checks::run(&state, &task.id, &cwd, &task.checks, timeout_secs) {
        Ok(report) => {
            println!(
                "{} {} {} check(s) report={}",
                report.task,
                if report.ok { "green" } else { "red" },
                report.ran,
                checks::report_path(&state, &task.id).display()
            );
            if let Some(failure) = report.failure() {
                println!("{failure}");
            }
            if report.ok { 0 } else { 1 }
        }
        Err(err) => {
            eprintln!("FAIL {err}");
            1
        }
    }
}

fn cmd_config(args: &[String]) -> i32 {
    let flags = flags(args);
    match args.first().map(String::as_str) {
        Some("show") => {}
        _ => usage(2),
    }
    let cwd = flags.get("cwd").cloned().unwrap_or_else(|| ".".to_string());
    let path = config::path_for(flags.get("config"), &cwd);
    match config::load(&path) {
        Ok(None) => {
            println!("config = {} (absent: defaults apply)", path.display());
            for line in config::Config::default().explain("default") {
                println!("{line}");
            }
            0
        }
        Ok(Some(config)) => {
            for line in config.explain(&path.display().to_string()) {
                println!("{line}");
            }
            0
        }
        Err(err) => {
            println!("FAIL {err}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_bare_flag_does_not_swallow_the_option_after_it() {
        let args: Vec<String> = ["--deliver", "--gh", "sh fake.sh", "--max-parallel", "2"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let got = flags(&args);
        assert_eq!(got["deliver"], "true");
        assert_eq!(got["gh"], "sh fake.sh");
        assert_eq!(got["max-parallel"], "2");
        // A trailing bare flag is still a flag.
        let tail: Vec<String> = ["--merge"].iter().map(|s| s.to_string()).collect();
        assert_eq!(flags(&tail)["merge"], "true");
    }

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
