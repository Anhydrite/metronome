//! The board: one answer to "where is the work?".
//!
//! It merges the two durable halves -- the plan in the repository and the annex
//! of every sub-agent in the state directory -- and prints them in plan order.
//! It reads only: a board that also decided would be a second scheduler.

use crate::annex::{self, elapsed_text, Annex};
use crate::plan::Plan;
use serde::Serialize;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Serialize)]
pub struct Row {
    pub task: String,
    pub title: String,
    pub phase: String,
    pub elapsed_s: u64,
    pub tokens: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub progress: Option<String>,
    pub session: String,
    /// Declared dependencies that have not reported work yet, so a human can see
    /// why a task is not moving without opening anything.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub waiting_on: Vec<String>,
    /// What the agent asked and nobody answered: a task waiting on a person.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub question: Option<String>,
    /// The single review cycle's verdict, once it has run.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub review: Option<String>,
    /// The deployment's outcome, once it has run.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deployed: Option<String>,
    /// True when the annex exists but the plan does not declare the task.
    pub not_in_plan: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct Board {
    /// `base main`, the epics and the task count, so a reader knows which plan it
    /// is looking at before reading a single row.
    pub header: String,
    pub rows: Vec<Row>,
    pub notes: Vec<String>,
}

/// A task with no annex yet: the plan knows it, no agent has touched it.
pub const QUEUED: &str = "queued";

/// The watch never refreshes faster than this: a terminal redraw loop is not a
/// scheduler, and a floor keeps `--interval 0` from spinning a core.
pub const MIN_WATCH_INTERVAL_SECS: u64 = 1;
pub const DEFAULT_WATCH_INTERVAL_SECS: u64 = 2;

/// The interval actually slept between two frames, with the floor applied.
pub fn watch_interval(seconds: u64) -> Duration {
    Duration::from_secs(seconds.max(MIN_WATCH_INTERVAL_SECS))
}

/// Render the board, sleep, render it again, until `stop` is set. The plan and
/// the annexes are re-read every frame, so a plan edited or an agent that
/// reported while the watch ran shows up on the next refresh. This only reads:
/// it never writes an annex, a check report or a plan.
pub fn watch<F>(
    plan_path: &Path,
    state_dir: &Path,
    interval: Duration,
    stop: &AtomicBool,
    mut draw: F,
) where
    F: FnMut(&Board),
{
    loop {
        if stop.load(Ordering::SeqCst) {
            return;
        }
        let plan = Plan::load(plan_path).ok();
        let mut board = Board::collect(plan.as_ref(), state_dir);
        board.header = format!("{} · {} in flight", board.header, board.in_flight());
        draw(&board);

        let deadline = Instant::now() + interval;
        while Instant::now() < deadline {
            if stop.load(Ordering::SeqCst) {
                return;
            }
            let left = deadline.saturating_duration_since(Instant::now());
            std::thread::sleep(left.min(Duration::from_millis(50)));
        }
    }
}

impl Board {
    pub fn collect(plan: Option<&Plan>, state_dir: &Path) -> Board {
        let now = annex::now();
        let annexes = annex::read_all(state_dir);
        let mut notes = Vec::new();

        let mut rows: Vec<Row> = Vec::new();
        let known: Vec<String> = plan.map(|p| p.tasks.iter().map(|t| t.id.clone()).collect()).unwrap_or_default();
        let done: Vec<String> = annexes
            .iter()
            .filter(|a| a.phase == "done")
            .map(|a| a.task.clone())
            .collect();

        let mut header = "plan: none".to_string();
        if let Some(plan) = plan {
            let base = plan.base_ref.clone().unwrap_or_else(|| "(unset)".to_string());
            let epics = plan.epic_titles();
            header = format!(
                "plan: base {base} · {} task(s){}",
                plan.tasks.len(),
                if epics.is_empty() { String::new() } else { format!(" · epic(s) {}", epics.join(", ")) }
            );
            for task in &plan.tasks {
                let annex = annexes.iter().find(|a| a.task == task.id);
                let waiting_on: Vec<String> = task
                    .depends_on
                    .iter()
                    .filter(|dep| !done.contains(dep))
                    .cloned()
                    .collect();
                // An operation is not a change: the board says so, because a
                // reader who expects a diff and a merge would misread the row.
                let title = if task.is_ops() {
                    format!("[ops] {}", task.title)
                } else {
                    task.title.clone()
                };
                rows.push(row(&task.id, &title, annex, now, waiting_on, false));
            }
        } else {
            notes.push("no plan: only the agents that reported are shown".to_string());
        }

        for annex in annexes.iter().filter(|a| !known.contains(&a.task)) {
            notes.push(format!("{} has a report but no task in the plan", annex.task));
            rows.push(row(&annex.task, "(not in the plan)", Some(annex), now, Vec::new(), true));
        }

        Board { header, rows, notes }
    }

    /// One line per task, columns aligned, so a terminal or a log tail reads the
    /// same. The whole picture is meant to fit on one screen.
    pub fn render(&self) -> String {
        let mut lines = vec![self.header.clone()];
        let header = ["TASK", "PHASE", "ELAPSED", "TOKENS", "MODEL", "TITLE"];
        let mut table: Vec<[String; 6]> = vec![header.map(|cell| cell.to_string())];
        for row in &self.rows {
            let title = match &row.progress {
                Some(progress) => format!("{} ({progress})", row.title),
                None => row.title.clone(),
            };
            let mut title = title;
            if !row.waiting_on.is_empty() {
                title = format!("{title} [waiting on {}]", row.waiting_on.join(", "));
            }
            // A question outranks everything: the task is not working, it waits.
            if let Some(question) = &row.question {
                title = format!("{title} [? {question}]");
            }
            if let Some(review) = &row.review {
                title = format!("{title} [review: {review}]");
            }
            if let Some(deployed) = &row.deployed {
                title = format!("{title} [deploy: {deployed}]");
            }
            table.push([
                row.task.clone(),
                row.phase.clone(),
                elapsed_text(row.elapsed_s),
                row.tokens.to_string(),
                row.model.clone().unwrap_or_else(|| "-".to_string()),
                title,
            ]);
        }
        let mut widths = [0usize; 6];
        for row in &table {
            for (index, cell) in row.iter().enumerate() {
                widths[index] = widths[index].max(cell.chars().count());
            }
        }
        for row in &table {
            let mut line = String::new();
            for (index, cell) in row.iter().enumerate() {
                if index > 0 {
                    line.push_str("  ");
                }
                if index + 1 == row.len() {
                    line.push_str(cell);
                } else {
                    line.push_str(&format!("{cell:<width$}", width = widths[index]));
                }
            }
            lines.push(line.trim_end().to_string());
        }
        lines.extend(self.notes.iter().map(|note| format!("note: {note}")));
        lines.join("\n")
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string_pretty(self).unwrap_or_else(|_| "{}".to_string())
    }

    pub fn in_flight(&self) -> usize {
        self.rows
            .iter()
            .filter(|row| matches!(row.phase.as_str(), "running" | "verifying"))
            .count()
    }
}

fn row(
    task: &str,
    title: &str,
    annex: Option<&Annex>,
    now: u64,
    waiting_on: Vec<String>,
    not_in_plan: bool,
) -> Row {
    match annex {
        Some(annex) => Row {
            task: task.to_string(),
            title: title.to_string(),
            phase: annex.phase.clone(),
            elapsed_s: annex.elapsed(now),
            tokens: annex.tokens.total(),
            model: annex.model.clone(),
            progress: annex.progress.clone(),
            session: annex.session.clone(),
            waiting_on,
            question: annex.questions.first().cloned(),
            review: annex.review.clone(),
            deployed: annex.deployed.clone(),
            not_in_plan,
        },
        None => Row {
            task: task.to_string(),
            title: title.to_string(),
            phase: QUEUED.to_string(),
            elapsed_s: 0,
            tokens: 0,
            model: None,
            progress: None,
            session: annex::session_name(task),
            waiting_on,
            question: None,
            review: None,
            deployed: None,
            not_in_plan,
        },
    }
}


#[cfg(test)]
mod tests {
    use super::*;
    use crate::annex::{write, Annex};
    use crate::plan::{Epic, Plan, Task};

    fn temp_state(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("metronome-board-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn task(id: &str, depends_on: Vec<String>) -> Task {
        Task {
            id: id.to_string(),
            title: format!("title of {id}"),
            epic: None,
            depends_on,
            files: vec![format!("src/{id}.rs")],
            may_change: Vec::new(),
            unchanged_files: Vec::new(),
            acceptance: vec!["it works".to_string()],
            checks: vec!["cargo test".to_string()],
            base_ref: None,
            role: None,
            kind: None,
            command: None,
        }
    }

    fn plan(tasks: Vec<Task>) -> Plan {
        Plan { version: 1, base_ref: None, epics: Vec::<Epic>::new(), tasks }
    }

    #[test]
    fn a_task_the_plan_knows_but_no_agent_reported_is_queued() {
        let state = temp_state("queued");
        let board = Board::collect(Some(&plan(vec![task("T-1", Vec::new())])), &state);
        assert_eq!(board.rows[0].phase, QUEUED);
        assert_eq!(board.rows[0].tokens, 0);
        assert!(board.render().contains("queued"));
        assert!(board.render().starts_with("plan: base (unset) · 1 task(s)"), "{}", board.render());
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn a_working_agent_is_shown_with_its_tokens_and_time() {
        let state = temp_state("running");
        let mut record = Annex::new("T-2", "running");
        record.tokens.input = 900;
        record.tokens.output = 100;
        record.model = Some("opencode-go/mimo-v2.5-high".to_string());
        record.progress = Some("3/5 checks green".to_string());
        record.started_at = annex::now().saturating_sub(90);
        write(&state, &record).unwrap();
        let board = Board::collect(Some(&plan(vec![task("T-2", Vec::new())])), &state);
        let row = &board.rows[0];
        assert_eq!(row.phase, "running");
        assert_eq!(row.tokens, 1000);
        assert!(row.elapsed_s >= 90);
        let rendered = board.render();
        assert!(rendered.contains("opencode-go/mimo-v2.5-high"), "{rendered}");
        assert!(rendered.contains("3/5 checks green"), "{rendered}");
        assert_eq!(board.in_flight(), 1);
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn a_task_whose_dependency_never_reported_says_what_it_waits_on() {
        let state = temp_state("depends");
        let board = Board::collect(
            Some(&plan(vec![task("T-3", Vec::new()), task("T-4", vec!["T-3".to_string()])])),
            &state,
        );
        assert_eq!(board.rows[1].waiting_on, vec!["T-3".to_string()]);
        assert!(board.render().contains("[waiting on T-3]"));
        write(&state, &Annex::new("T-3", "done")).unwrap();
        let board = Board::collect(
            Some(&plan(vec![task("T-3", Vec::new()), task("T-4", vec!["T-3".to_string()])])),
            &state,
        );
        assert!(board.rows[1].waiting_on.is_empty());
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn a_report_without_a_task_in_the_plan_is_shown_and_noted() {
        let state = temp_state("orphan");
        write(&state, &Annex::new("T-4777", "done")).unwrap();
        let board = Board::collect(Some(&plan(vec![task("T-5", Vec::new())])), &state);
        assert!(board.rows.iter().any(|row| row.task == "T-4777" && row.not_in_plan));
        assert!(board.notes.iter().any(|note| note.contains("no task in the plan")));
        let _ = std::fs::remove_dir_all(&state);
    }

    #[test]
    fn without_a_plan_the_board_still_shows_the_reports() {
        let state = temp_state("noplan");
        write(&state, &Annex::new("T-6", "blocked")).unwrap();
        let board = Board::collect(None, &state);
        assert_eq!(board.rows.len(), 1);
        assert_eq!(board.rows[0].phase, "blocked");
        assert!(board.notes.iter().any(|note| note.contains("no plan")));
        let json = board.to_json();
        assert!(json.contains("\"phase\": \"blocked\""), "{json}");
        let _ = std::fs::remove_dir_all(&state);
    }

    fn snapshot(dir: &Path) -> Vec<(String, Vec<u8>)> {
        fn walk(root: &Path, dir: &Path, out: &mut Vec<(String, Vec<u8>)>) {
            let mut entries: Vec<_> = std::fs::read_dir(dir).unwrap().flatten().collect();
            entries.sort_by_key(|entry| entry.path());
            for entry in entries {
                let path = entry.path();
                if path.is_dir() {
                    walk(root, &path, out);
                } else {
                    let relative = path.strip_prefix(root).unwrap().to_string_lossy().to_string();
                    out.push((relative, std::fs::read(&path).unwrap()));
                }
            }
        }
        let mut out = Vec::new();
        walk(dir, dir, &mut out);
        out
    }

    #[test]
    fn the_watch_interval_has_a_floor() {
        assert_eq!(watch_interval(0), Duration::from_secs(MIN_WATCH_INTERVAL_SECS));
        assert_eq!(watch_interval(MIN_WATCH_INTERVAL_SECS), Duration::from_secs(MIN_WATCH_INTERVAL_SECS));
        assert_eq!(watch_interval(9), Duration::from_secs(9));
    }

    #[test]
    fn watching_renders_the_board_and_writes_nothing() {
        let root = temp_state("watch");
        let state = root.join("state");
        std::fs::create_dir_all(&state).unwrap();
        write(&state, &Annex::new("T-watch", "running")).unwrap();
        let plan_path = root.join("plan.json");
        std::fs::write(
            &plan_path,
            r#"{"version":1,"base_ref":"main","epics":[],"tasks":[{"id":"T-watch","title":"watch it","files":["x"],"acceptance":["it works"],"checks":["true"],"role":"implementer"}]}"#,
        )
        .unwrap();

        let before = snapshot(&state);
        let stop = AtomicBool::new(false);
        let mut frames = 0;
        watch(&plan_path, &state, Duration::from_millis(1), &stop, |board| {
            assert!(board.render().contains("T-watch"), "{}", board.render());
            frames += 1;
            if frames == 3 {
                stop.store(true, Ordering::SeqCst);
            }
        });

        assert_eq!(frames, 3);
        assert_eq!(snapshot(&state), before, "a watch must leave the state directory byte-identical");
        let _ = std::fs::remove_dir_all(&root);
    }
}
