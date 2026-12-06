//! `metronome mcp` speaks MCP: a session lists the tools and calls them.

use std::io::Write;
use std::process::{Command, Stdio};

fn session(plan: &str, state: &str, calls: &[&str]) -> Vec<serde_json::Value> {
    let mut child = Command::new(env!("CARGO_BIN_EXE_metronome"))
        .args(["mcp", "--plan", plan, "--state-dir", state])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn the server");
    {
        let stdin = child.stdin.as_mut().expect("stdin");
        for call in calls {
            writeln!(stdin, "{call}").expect("write");
        }
    }
    let out = child.wait_with_output().expect("wait");
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(|line| serde_json::from_str(line).expect("one JSON-RPC message per line"))
        .collect()
}

#[test]
fn a_session_lists_the_tools_and_reads_the_board() {
    let home = std::env::temp_dir().join(format!("metronome-mcp-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let plan = home.join("plan.json");
    std::fs::write(
        &plan,
        r#"{"version":1,"base_ref":"main","epics":[],"tasks":[{"id":"T-mcp-0001","title":"speak MCP","files":["a"],"acceptance":["it answers"],"checks":["true"]}]}"#,
    )
    .unwrap();
    let messages = session(
        plan.to_str().unwrap(),
        home.join("state").to_str().unwrap(),
        &[
            r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
            r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"metronome_status","arguments":{}}}"#,
            r#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"metronome_nope","arguments":{}}}"#,
        ],
    );
    // The notification with no id gets no answer: five messages in, four out.
    assert_eq!(messages.len(), 4, "{messages:?}");
    assert_eq!(messages[0]["result"]["serverInfo"]["name"], "metronome");
    let names: Vec<&str> = messages[1]["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|tool| tool["name"].as_str().unwrap())
        .collect();
    assert!(names.contains(&"metronome_status"), "{names:?}");
    assert!(names.contains(&"metronome_answer"), "{names:?}");
    let board = messages[2]["result"]["content"][0]["text"].as_str().unwrap();
    assert!(board.contains("T-mcp-0001"), "{board}");
    assert_eq!(messages[3]["result"]["isError"], true);
    let _ = std::fs::remove_dir_all(&home);
}
