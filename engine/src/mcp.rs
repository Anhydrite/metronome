//! `metronome mcp`: the engine as a Model Context Protocol server.
//!
//! Vibe and maki both speak MCP; the engine speaking it too is what makes the
//! pipeline drivable from a session without a plugin that reimplements it. One
//! process, one JSON-RPC message per line, one subcommand per tool -- and every
//! tool is the CLI it wraps, so a tool can never disagree with the binary.

use std::io::{BufRead, Write};
use std::path::PathBuf;
use std::process::Command;

use serde_json::{json, Value};

const PROTOCOL: &str = "2024-11-05";

/// The flags the server was started with, handed to every tool it runs: a
/// session drives one plan in one state directory, and repeating that on every
/// call is a chance to forget it.
struct Server {
    plan: Option<String>,
    state_dir: Option<String>,
    repo: Option<String>,
    base_ref: Option<String>,
}

impl Server {
    fn from_args(args: &[String]) -> Server {
        let mut server = Server { plan: None, state_dir: None, repo: None, base_ref: None };
        let mut i = 0;
        while i + 1 < args.len() + 1 {
            match args.get(i).map(String::as_str) {
                Some("--plan") => server.plan = args.get(i + 1).cloned(),
                Some("--state-dir") => server.state_dir = args.get(i + 1).cloned(),
                Some("--repo") => server.repo = args.get(i + 1).cloned(),
                Some("--base-ref") => server.base_ref = args.get(i + 1).cloned(),
                _ => {}
            }
            i += 2;
        }
        // A session spawns the server in the checkout it is working in: the plan,
        // the repository and the state directory are resolved there, absolutely,
        // so every tool call reads the same pipeline whatever directory the agent
        // happens to be in when it calls.
        let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
        server.plan = server.plan.or_else(|| Some(cwd.join(".metronome/plan.json").display().to_string()));
        server.repo = server.repo.or_else(|| Some(cwd.display().to_string()));
        server.base_ref = server.base_ref.take();
        server.state_dir = server.state_dir.or_else(|| {
            std::env::var_os("METRONOME_STATE_DIR")
                .or_else(|| std::env::var_os("XDG_STATE_HOME").map(|dir| {
                    PathBuf::from(dir).join("metronome").into_os_string()
                }))
                .map(|dir| PathBuf::from(dir).display().to_string())
                .or_else(|| {
                    std::env::var("HOME").ok().map(|home| {
                        PathBuf::from(home).join(".local/state/metronome").display().to_string()
                    })
                })
        });
        server
    }

    fn carried(&self) -> Vec<String> {
        let mut out = Vec::new();
        for (flag, value) in [
            ("--plan", &self.plan),
            ("--state-dir", &self.state_dir),
            ("--repo", &self.repo),
            ("--base-ref", &self.base_ref),
        ] {
            if let Some(value) = value {
                out.push(flag.to_string());
                out.push(value.clone());
            }
        }
        out
    }

    /// Run one subcommand of this same binary and return its text and status.
    fn run(&self, args: &[String]) -> (bool, String) {
        let exe = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("metronome"));
        let mut argv = args.to_vec();
        argv.extend(self.carried());
        let output = Command::new(exe).args(&argv).output();
        match output {
            Ok(output) => {
                let text = format!(
                    "{}{}",
                    String::from_utf8_lossy(&output.stdout),
                    String::from_utf8_lossy(&output.stderr)
                );
                (output.status.success(), text.trim_end().to_string())
            }
            Err(err) => (false, format!("cannot run metronome: {err}")),
        }
    }
}

fn text(value: Value) -> Value {
    json!({ "content": [{ "type": "text", "text": value.as_str().unwrap_or("").to_string() }] })
}

fn failure(message: &str) -> Value {
    json!({
        "content": [{ "type": "text", "text": message }],
        "isError": true
    })
}

/// The tool surface, in the vocabulary the plugin already uses: a session asks
/// for status, launches a pass, answers a question, reviews, deploys.
fn tools() -> Value {
    let schema = |properties: Value, required: Vec<&str>| {
        json!({ "type": "object", "properties": properties, "required": required })
    };
    json!([
        {
            "name": "metronome_status",
            "description": "Read the board: every task of the plan with its phase, its question, its review verdict and its deployment.",
            "inputSchema": schema(json!({
                "id": { "type": "string", "description": "Task id for one row; omit for the whole board." }
            }), vec![])
        },
        {
            "name": "metronome_tick",
            "description": "Run one launcher pass: start what the slots allow, each agent in its own tmux session, and report the tasks that are dead or waiting.",
            "inputSchema": schema(json!({
                "max_parallel": { "type": "number", "description": "How many agents may run at once." },
                "deliver": { "type": "boolean", "description": "Also push, open a pull request and merge the tasks whose checks are green." }
            }), vec![])
        },
        {
            "name": "metronome_answer",
            "description": "Answer the question a task is waiting on. The answer is recorded in its annex and delivered to its parked session.",
            "inputSchema": schema(json!({
                "task": { "type": "string" },
                "text": { "type": "string" }
            }), vec!["task", "text"])
        },
        {
            "name": "metronome_ask",
            "description": "Park a task with a question a human must answer.",
            "inputSchema": schema(json!({
                "task": { "type": "string" },
                "question": { "type": "string" }
            }), vec!["task", "question"])
        },
        {
            "name": "metronome_review",
            "description": "Run the task's single review cycle. A second call is refused by name.",
            "inputSchema": schema(json!({ "task": { "type": "string" } }), vec!["task"])
        },
        {
            "name": "metronome_deploy",
            "description": "Run the repository's [deploy] command on the merged base, after fetching and fast-forwarding it.",
            "inputSchema": schema(json!({ "task": { "type": "string" } }), vec!["task"])
        },
        {
            "name": "metronome_prompt",
            "description": "Print the exact prompt an agent would receive for a task, framed by the repository's .metronome/prompts.json.",
            "inputSchema": schema(json!({
                "task": { "type": "string" },
                "role": { "type": "string" }
            }), vec!["task"])
        },
        {
            "name": "metronome_logs",
            "description": "Read the newest turn log of a task: what the agent printed while it worked.",
            "inputSchema": schema(json!({
                "task": { "type": "string" },
                "lines": { "type": "number", "description": "How many trailing lines to keep (default 40)." }
            }), vec!["task"])
        }
    ])
}

fn string_arg(args: &Value, key: &str) -> Option<String> {
    args.get(key).and_then(Value::as_str).map(str::to_string)
}

fn call(server: &Server, name: &str, arguments: &Value) -> Value {
    let text_arg = |key: &str| match string_arg(arguments, key) {
        Some(value) => Some(value),
        None => None,
    };
    let (ok, output) = match name {
        "metronome_status" => {
            let mut argv = vec!["board".to_string()];
            argv.extend(server.carried());
            if let Some(id) = text_arg("id") {
                let mut board = vec!["board".to_string(), "--json".to_string()];
                board.extend(server.carried());
                let (_, json_text) = server.run(&board);
                match row_line(&json_text, &id) {
                    Some(line) => (true, line),
                    None => (false, format!("no task {id} on the board")),
                }
            } else {
                server.run(&argv)
            }
        }
        "metronome_tick" => {
            let mut argv = vec!["tick".to_string()];
            if let Some(max) = arguments.get("max_parallel").and_then(Value::as_u64) {
                argv.push("--max-parallel".to_string());
                argv.push(max.to_string());
            }
            if arguments.get("deliver").and_then(Value::as_bool).unwrap_or(false) {
                argv.push("--deliver".to_string());
            }
            server.run(&argv)
        }
        "metronome_answer" => match (text_arg("task"), text_arg("text")) {
            (Some(task), Some(text)) => server.run(&["answer".into(), "--task".into(), task, "--text".into(), text]),
            _ => return failure("metronome_answer needs a task and a text"),
        },
        "metronome_ask" => match (text_arg("task"), text_arg("question")) {
            (Some(task), Some(question)) => {
                server.run(&["ask".into(), "--task".into(), task, "--question".into(), question])
            }
            _ => return failure("metronome_ask needs a task and a question"),
        },
        "metronome_review" => match text_arg("task") {
            Some(task) => server.run(&["review".into(), "--task".into(), task]),
            None => return failure("metronome_review needs a task"),
        },
        "metronome_deploy" => match text_arg("task") {
            Some(task) => server.run(&["deploy".into(), "--task".into(), task]),
            None => return failure("metronome_deploy needs a task"),
        },
        "metronome_prompt" => match text_arg("task") {
            Some(task) => {
                let mut argv = vec!["prompt".into(), "--task".into(), task];
                if let Some(role) = text_arg("role") {
                    argv.push("--role".into());
                    argv.push(role);
                }
                server.run(&argv)
            }
            None => return failure("metronome_prompt needs a task"),
        },
        "metronome_logs" => match text_arg("task") {
            Some(task) => {
                let keep = arguments.get("lines").and_then(Value::as_u64).unwrap_or(40);
                match newest_log(server, &task) {
                    Some(path) => match std::fs::read_to_string(&path) {
                        Ok(text) => {
                            let lines: Vec<&str> = text.lines().collect();
                            let start = lines.len().saturating_sub(keep as usize);
                            (true, lines[start..].join("\n"))
                        }
                        Err(err) => (false, format!("cannot read {}: {err}", path.display())),
                    },
                    None => (false, format!("no turn log for {task}")),
                }
            }
            None => return failure("metronome_logs needs a task"),
        },
        other => return failure(&format!("unknown tool {other}")),
    };
    if ok {
        text(Value::String(output))
    } else {
        failure(&output)
    }
}

/// One row of `board --json`, rendered as the line the CLI prints for it.
fn row_line(json_text: &str, id: &str) -> Option<String> {
    let board: Value = serde_json::from_str(json_text).ok()?;
    let row = board.get("rows")?.as_array()?.iter().find(|row| row.get("task").and_then(Value::as_str) == Some(id))?;
    let mut line = format!(
        "{:<14} {:<10} {}",
        id,
        row.get("phase").and_then(Value::as_str).unwrap_or("-"),
        row.get("title").and_then(Value::as_str).unwrap_or("")
    );
    if let Some(question) = row.get("question").and_then(Value::as_str) {
        line.push_str(&format!(" [? {question}]"));
    }
    if let Some(review) = row.get("review").and_then(Value::as_str) {
        line.push_str(&format!(" [review: {review}]"));
    }
    if let Some(deployed) = row.get("deployed").and_then(Value::as_str) {
        line.push_str(&format!(" [deploy: {deployed}]"));
    }
    if let Some(progress) = row.get("progress").and_then(Value::as_str) {
        line.push_str(&format!(" — {progress}"));
    }
    Some(line)
}

/// The newest turn log the engine wrote for a task.
fn newest_log(server: &Server, task: &str) -> Option<PathBuf> {
    let state = match &server.state_dir {
        Some(dir) => PathBuf::from(dir),
        None => PathBuf::from(std::env::var("HOME").ok()?).join(".local/state/metronome"),
    };
    let dir = state.join("runs").join(task);
    let mut newest: Option<(std::time::SystemTime, PathBuf)> = None;
    for entry in std::fs::read_dir(&dir).ok()? {
        let path = entry.ok()?.path();
        let modified = path.metadata().ok()?.modified().ok()?;
        if newest.as_ref().map(|(time, _)| modified > *time).unwrap_or(true) {
            newest = Some((modified, path));
        }
    }
    newest.map(|(_, path)| path)
}

fn reply(id: &Value, result: Value) -> String {
    json!({ "jsonrpc": "2.0", "id": id, "result": result }).to_string()
}

fn error_reply(id: &Value, code: i64, message: &str) -> String {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } }).to_string()
}

pub fn serve(args: &[String]) -> i32 {
    let server = Server::from_args(args);
    let stdin = std::io::stdin();
    let mut stdout = std::io::stdout();
    for line in stdin.lock().lines() {
        let line = match line {
            Ok(line) => line,
            Err(_) => break,
        };
        if line.trim().is_empty() {
            continue;
        }
        let message: Value = match serde_json::from_str(&line) {
            Ok(message) => message,
            Err(err) => {
                let _ = writeln!(stdout, "{}", error_reply(&Value::Null, -32700, &format!("parse error: {err}")));
                let _ = stdout.flush();
                continue;
            }
        };
        // A notification has no id and expects no answer: `notifications/initialized`
        // arrives this way and must not be answered with an id of null.
        let id = match message.get("id") {
            Some(id) => id.clone(),
            None => continue,
        };
        let method = message.get("method").and_then(Value::as_str).unwrap_or("").to_string();
        let answer = match method.as_str() {
            "initialize" => reply(
                &id,
                json!({
                    // Echo the version the client asked for when it names one: a
                    // client that negotiated a revision must not be handed a
                    // different one and then quietly drop the tools it listed.
                    "protocolVersion": message
                        .get("params")
                        .and_then(|params| params.get("protocolVersion"))
                        .and_then(Value::as_str)
                        .unwrap_or(PROTOCOL),
                    "capabilities": { "tools": {} },
                    "serverInfo": { "name": "metronome", "version": env!("CARGO_PKG_VERSION") }
                }),
            ),
            "ping" => reply(&id, json!({})),
            "tools/list" => reply(&id, json!({ "tools": tools() })),
            "tools/call" => {
                let params = message.get("params").cloned().unwrap_or(Value::Null);
                let name = params.get("name").and_then(Value::as_str).unwrap_or("");
                let arguments = params.get("arguments").cloned().unwrap_or(json!({}));
                match name {
                    "" => error_reply(&id, -32602, "tools/call needs a name"),
                    other => reply(&id, call(&server, other, &arguments)),
                }
            }
            other => error_reply(&id, -32601, &format!("method not found: {other}")),
        };
        let _ = writeln!(stdout, "{answer}");
        let _ = stdout.flush();
    }
    0
}
