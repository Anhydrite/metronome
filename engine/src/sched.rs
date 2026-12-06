//! Who runs next, and who is gone.
//!
//! The engine decides nothing about *how* a turn is run, but it does own the
//! order: a task starts only when every dependency reported `done`, at most
//! `max_parallel` agents are in flight, and an agent whose session vanished is
//! declared `dead` instead of being counted as work in progress forever.
//!
//! Everything here is pure: the caller hands in the plan, the annexes and the
//! list of live sessions, and gets back a decision. That is what makes the
//! scheduler testable without a tmux server, a model or a repository.

use crate::annex::Annex;
use crate::plan::Plan;

/// Phases that mean "an agent is working right now".
pub const IN_FLIGHT: [&str; 2] = ["running", "verifying"];

/// Tasks whose turn is done, whose checks are green, and which carry no pull
/// request yet: the ones delivery may push without asking twice.
pub fn deliverable(annexes: &[Annex], green: &[String]) -> Vec<String> {
    annexes
        .iter()
        .filter(|annex| annex.phase == "done" && annex.pr.is_none())
        .filter(|annex| green.iter().any(|task| task == &annex.task))
        .map(|annex| annex.task.clone())
        .collect()
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Decision {
    /// Tasks to launch, in plan order.
    pub start: Vec<String>,
    /// Tasks whose session disappeared while their annex said it was working.
    pub dead: Vec<String>,
    /// Ready tasks a slot withheld this pass; printed so the wait is visible.
    pub waiting: Vec<String>,
}

pub fn in_flight(annex: &Annex) -> bool {
    IN_FLIGHT.contains(&annex.phase.as_str())
}

/// The decision for one pass.
pub fn decide(plan: &Plan, annexes: &[Annex], live: &[String], max_parallel: usize, now: u64) -> Decision {
    let find = |task: &str| annexes.iter().find(|annex| annex.task == task);
    let done: Vec<&str> = annexes
        .iter()
        .filter(|annex| annex.phase == "done")
        .map(|annex| annex.task.as_str())
        .collect();

    let mut decision = Decision::default();

    // A session that is gone is not work in progress: record it and free the slot.
    for annex in annexes.iter().filter(|annex| in_flight(annex)) {
        if !live.iter().any(|session| session == &annex.session) {
            decision.dead.push(annex.task.clone());
        }
    }

    let working = annexes
        .iter()
        .filter(|annex| in_flight(annex) && !decision.dead.contains(&annex.task))
        .count();
    let mut slots = max_parallel.saturating_sub(working);

    for task in &plan.tasks {
        // A task already in flight, or just declared dead, is not a candidate:
        // launching it again would run two agents on one branch.
        if decision.dead.contains(&task.id) {
            continue;
        }
        if let Some(annex) = find(&task.id) {
            if in_flight(annex) {
                continue;
            }
            // A parked task is a candidate again only when its typed failure says
            // a retry can help and the announced window has passed.
            if annex.phase == "blocked" && !crate::recover::due(annex, now) {
                continue;
            }
        }
        if finished(find(&task.id)) {
            continue;
        }
        let waiting_on: Vec<&String> = task
            .depends_on
            .iter()
            .filter(|dep| !done.contains(&dep.as_str()))
            .collect();
        if !waiting_on.is_empty() {
            continue;
        }
        if slots == 0 {
            decision.waiting.push(task.id.clone());
            continue;
        }
        decision.start.push(task.id.clone());
        slots -= 1;
    }
    decision
}

/// A task nobody should launch again: it reported done, or it is parked for a
/// human (`blocked`, `dead`). Restarting those by itself would loop.
fn finished(annex: Option<&Annex>) -> bool {
    match annex {
        // `blocked` is decided above: it may come back through a retry window.
        Some(annex) => matches!(annex.phase.as_str(), "done" | "dead"),
        None => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::annex::Annex;
    use crate::plan::{Epic, Task};

    fn task(id: &str, depends_on: &[&str]) -> Task {
        Task {
            id: id.to_string(),
            title: format!("title {id}"),
            epic: None,
            depends_on: depends_on.iter().map(|dep| dep.to_string()).collect(),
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

    fn annex(task: &str, phase: &str) -> Annex {
        Annex::new(task, phase)
    }

    #[test]
    fn only_a_done_task_with_green_checks_and_no_pr_may_be_delivered() {
        let mut pending = annex("T-1", "done");
        let green = vec!["T-1".to_string()];
        assert_eq!(deliverable(&[pending.clone()], &green), vec!["T-1".to_string()]);
        // Already delivered: never twice.
        pending.pr = Some("https://example/pull/1".to_string());
        assert!(deliverable(&[pending.clone()], &green).is_empty());
        // Red checks: not deliverable, whatever the phase says.
        assert!(deliverable(&[annex("T-2", "done")], &green).is_empty());
        // Still working: not deliverable.
        assert!(deliverable(&[annex("T-3", "running")], &["T-3".to_string()]).is_empty());
    }

    #[test]
    fn a_task_waits_until_every_dependency_reported_done() {
        let plan = plan(vec![task("T-1", &[]), task("T-2", &["T-1"])]);
        let decision = decide(&plan, &[], &[], 4, 1_000);
        assert_eq!(decision.start, vec!["T-1".to_string()]);
        let done = vec![annex("T-1", "done")];
        let decision = decide(&plan, &done, &[], 4, 1_000);
        assert_eq!(decision.start, vec!["T-2".to_string()]);
    }

    #[test]
    fn max_parallel_withholds_the_rest_and_says_so() {
        let plan = plan(vec![task("T-1", &[]), task("T-2", &[]), task("T-3", &[])]);
        let decision = decide(&plan, &[], &[], 2, 1_000);
        assert_eq!(decision.start, vec!["T-1".to_string(), "T-2".to_string()]);
        assert_eq!(decision.waiting, vec!["T-3".to_string()]);
    }

    #[test]
    fn a_session_that_vanished_is_dead_and_frees_its_slot() {
        let plan = plan(vec![task("T-1", &[])]);
        let running = vec![annex("T-1", "running")];
        let gone = decide(&plan, &running, &[], 1, 1_000);
        assert_eq!(gone.dead, vec!["T-1".to_string()]);
        assert!(gone.start.is_empty(), "a dead task is not restarted by the engine");

        let alive = vec![format!("metronome/T-1")];
        let kept = decide(&plan, &running, &alive, 1, 1_000);
        assert!(kept.dead.is_empty());
        assert!(kept.start.is_empty());
    }

    #[test]
    fn a_done_task_is_never_launched_again() {
        let plan = plan(vec![task("T-1", &[])]);
        let decision = decide(&plan, &[annex("T-1", "done")], &[], 4, 1_000);
        assert!(decision.start.is_empty());
        let blocked = decide(&plan, &[annex("T-1", "blocked")], &[], 4, 1_000);
        assert!(blocked.start.is_empty(), "a parked task waits for a human");
    }

    #[test]
    fn a_blocked_task_comes_back_only_past_its_window() {
        let plan = plan(vec![task("T-1", &[])]);
        let mut parked = annex("T-1", "blocked");
        parked.failure = Some("quota".to_string());
        parked.attempts = 1;
        parked.next_attempt_at = Some(5_000);
        assert!(decide(&plan, &[parked.clone()], &[], 2, 4_999).start.is_empty());
        assert_eq!(decide(&plan, &[parked], &[], 2, 5_000).start, vec!["T-1".to_string()]);
    }

    #[test]
    fn two_in_flight_agents_take_both_slots() {
        let plan = plan(vec![task("T-1", &[]), task("T-2", &[]), task("T-3", &[])]);
        let running = vec![annex("T-1", "running"), annex("T-2", "verifying")];
        let live: Vec<String> = running.iter().map(|annex| annex.session.clone()).collect();
        let decision = decide(&plan, &running, &live, 2, 1_000);
        assert!(decision.start.is_empty());
        assert_eq!(decision.waiting, vec!["T-3".to_string()]);
    }
}
