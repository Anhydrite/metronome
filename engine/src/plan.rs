//! The repository's task plan.
//!
//! `.metronome/plan.json` says what work exists, how the tasks depend on each
//! other, and what each one must satisfy. It is a commit, not a state file: the
//! plan changes when a human decides the work changed, and a diff is the review.
//!
//! Validation is deliberately the same shape the Lua analyzer already applies
//! (duplicate titles, missing dependency, dependency cycle, a sheet with nothing
//! to satisfy), so the contract did not move -- only its home did.

use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

#[derive(Debug, Clone, Deserialize, serde::Serialize)]
pub struct Plan {
    #[serde(default = "one")]
    pub version: u32,
    #[serde(default)]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_ref: Option<String>,
    #[serde(default)]
    pub epics: Vec<Epic>,
    pub tasks: Vec<Task>,
}

fn one() -> u32 {
    1
}

#[derive(Debug, Clone, Deserialize, serde::Serialize)]
pub struct Epic {
    pub id: String,
    #[allow(dead_code)]
    pub title: String,
    #[serde(default)]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_ref: Option<String>,
}

#[derive(Debug, Clone, Deserialize, serde::Serialize)]
#[derive(Default)]
pub struct Task {
    pub id: String,
    pub title: String,
    #[serde(default)]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub epic: Option<String>,
    #[serde(default)]
    pub depends_on: Vec<String>,
    /// The files this task must change.
    #[serde(default)]
    pub files: Vec<String>,
    #[serde(default)]
    pub may_change: Vec<String>,
    /// The files this task must leave alone.
    #[serde(default)]
    pub unchanged_files: Vec<String>,
    #[serde(default)]
    pub acceptance: Vec<String>,
    #[serde(default)]
    pub checks: Vec<String>,
    // Declared here because the contract owns them; the board reads them when a
    // plan spans several bases, the scheduler when it picks a role.
    #[serde(default)]
    #[allow(dead_code)]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_ref: Option<String>,
    #[serde(default)]
    #[allow(dead_code)]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    /// `code` (the default) changes a tracked tree and ends in a branch to review
    /// and merge. `ops` acts on a running system: nothing to diff, nothing to
    /// merge -- the operation itself is the work, and its output is the proof.
    #[serde(default)]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    /// For an `ops` task: the command that performs the operation and prints what
    /// happened. It replaces both `files` and `checks`, because there is no tree
    /// to change and no suite to run.
    #[serde(default)]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
}

impl Task {
    /// An operation, not a change: no worktree, no branch, no review of a diff.
    pub fn is_ops(&self) -> bool {
        matches!(self.kind.as_deref(), Some("ops"))
    }

    /// What proves the task: the operation's command for an `ops` task, the
    /// declared checks for a code task.
    pub fn proofs(&self) -> Vec<String> {
        match &self.command {
            Some(command) if self.is_ops() => vec![command.clone()],
            _ => self.checks.clone(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Severity {
    Blocking,
    Info,
}

#[derive(Debug, Clone)]
pub struct Finding {
    pub task: Option<String>,
    pub severity: Severity,
    pub message: String,
}

impl Finding {
    pub fn blocking(&self) -> bool {
        self.severity == Severity::Blocking
    }

    /// `FAIL <task>: <message>` / `info <task>: <message>`. One line, so a check
    /// that greps this output cannot miss it and a human can read it in a log.
    pub fn render(&self) -> String {
        let label = match self.severity {
            Severity::Blocking => "FAIL",
            Severity::Info => "info",
        };
        match &self.task {
            Some(task) => format!("{label} {task}: {}", self.message),
            None => format!("{label} plan: {}", self.message),
        }
    }
}

impl Plan {
    pub fn load(path: &Path) -> Result<Plan, String> {
        let text = std::fs::read_to_string(path)
            .map_err(|err| format!("cannot read {}: {err}", path.display()))?;
        let plan: Plan = serde_json::from_str(&text)
            .map_err(|err| format!("{} is not a valid plan: {err}", path.display()))?;
        if plan.version != 1 {
            return Err(format!("{} is version {}, this build reads version 1", path.display(), plan.version));
        }
        Ok(plan)
    }

    /// The base a task forks from: its own when it names one, the epic's when it
    /// belongs to one, the plan's otherwise.
    pub fn base_for(&self, task: &Task) -> Option<String> {
        task.base_ref
            .clone()
            .or_else(|| {
                task.epic.as_ref().and_then(|id| {
                    self.epics.iter().find(|epic| &epic.id == id).and_then(|epic| epic.base_ref.clone())
                })
            })
            .or_else(|| self.base_ref.clone())
    }

    /// `E-1 (title)` per epic, for the board header.
    pub fn epic_titles(&self) -> Vec<String> {
        self.epics.iter().map(|epic| format!("{} ({})", epic.id, epic.title)).collect()
    }

    pub fn task(&self, id: &str) -> Option<&Task> {
        self.tasks.iter().find(|task| task.id == id)
    }

    /// Every finding, blocking or informative, in one pass.
    pub fn validate(&self) -> Vec<Finding> {
        let mut findings = Vec::new();
        let mut seen: BTreeMap<&str, &Task> = BTreeMap::new();
        for task in &self.tasks {
            if seen.insert(task.id.as_str(), task).is_some() {
                findings.push(Finding {
                    task: Some(task.id.clone()),
                    severity: Severity::Blocking,
                    message: "the id appears twice".to_string(),
                });
            }
        }

        let titles: BTreeMap<&str, &str> = self
            .tasks
            .iter()
            .map(|task| (task.title.as_str(), task.id.as_str()))
            .collect();
        for task in &self.tasks {
            if titles.get(task.title.as_str()) != Some(&task.id.as_str()) {
                findings.push(Finding {
                    task: Some(task.id.clone()),
                    severity: Severity::Blocking,
                    message: format!("the title {:?} is shared with another task", task.title),
                });
            }
            // An empty sheet is the defect this contract exists to make visible:
            // nothing to change and nothing to satisfy is not a task.
            // The kind is the contract: a typo would silently become a code task
            // with an empty sheet, so an unknown kind is refused by name.
            match task.kind.as_deref() {
                None | Some("code") | Some("ops") => {}
                Some(other) => findings.push(Finding {
                    task: Some(task.id.clone()),
                    severity: Severity::Blocking,
                    message: format!("unknown kind {other:?}: it is `code` or `ops`"),
                }),
            }
            if task.is_ops() {
                // An operation has a command and an acceptance, and nothing else:
                // demanding a file or a check would force a fake diff.
                if task.command.as_deref().map(str::trim).unwrap_or("").is_empty() {
                    findings.push(Finding {
                        task: Some(task.id.clone()),
                        severity: Severity::Blocking,
                        message: "an ops task needs the `command` it runs and proves".to_string(),
                    });
                }
            } else {
                if task.files.is_empty() {
                    findings.push(Finding {
                        task: Some(task.id.clone()),
                        severity: Severity::Blocking,
                        message: "no file to change (`files` is empty)".to_string(),
                    });
                }
            }
            if task.acceptance.is_empty() {
                findings.push(Finding {
                    task: Some(task.id.clone()),
                    severity: Severity::Blocking,
                    message: "no acceptance criterion (`acceptance` is empty)".to_string(),
                });
            }
            if task.checks.is_empty() && !task.is_ops() {
                findings.push(Finding {
                    task: Some(task.id.clone()),
                    severity: Severity::Blocking,
                    message: "no check to run (`checks` is empty)".to_string(),
                });
            }
            for dep in &task.depends_on {
                if seen.get(dep.as_str()).is_none() {
                    findings.push(Finding {
                        task: Some(task.id.clone()),
                        severity: Severity::Blocking,
                        message: format!("depends on {dep}, which the plan does not declare"),
                    });
                }
            }
            if let Some(epic) = &task.epic {
                if !self.epics.iter().any(|candidate| &candidate.id == epic) {
                    findings.push(Finding {
                        task: Some(task.id.clone()),
                        severity: Severity::Blocking,
                        message: format!("belongs to epic {epic}, which the plan does not declare"),
                    });
                }
            }
            let must: BTreeSet<&String> = task.files.iter().chain(task.unchanged_files.iter()).collect();
            for shared in task.may_change.iter().filter(|path| must.contains(path)) {
                findings.push(Finding {
                    task: Some(task.id.clone()),
                    severity: Severity::Blocking,
                    message: format!("declares {shared} both as `may_change` and as a must-change or must-not-change file"),
                });
            }
        }

        findings.extend(self.cycles());

        // Informative: two tasks touching one file is expected (each has its own
        // worktree and branch) and only interesting when the merge has to know.
        let mut owners: BTreeMap<&str, Vec<&str>> = BTreeMap::new();
        for task in &self.tasks {
            for path in task.files.iter().chain(task.may_change.iter()) {
                owners.entry(path.as_str()).or_default().push(task.id.as_str());
            }
        }
        for (path, tasks) in owners {
            if tasks.len() > 1 {
                findings.push(Finding {
                    task: None,
                    severity: Severity::Info,
                    message: format!("{path} is declared by {}", tasks.join(", ")),
                });
            }
        }
        findings
    }

    /// Dependency cycles, named by their members rather than by "a cycle".
    fn cycles(&self) -> Vec<Finding> {
        #[derive(Clone, Copy, PartialEq)]
        enum Mark {
            Open,
            Closed,
        }
        let mut state: BTreeMap<&str, Mark> = BTreeMap::new();
        let mut findings = Vec::new();
        let mut stack: Vec<&str> = Vec::new();

        fn walk<'a>(
            id: &'a str,
            plan: &'a Plan,
            state: &mut BTreeMap<&'a str, Mark>,
            stack: &mut Vec<&'a str>,
            findings: &mut Vec<Finding>,
        ) {
            match state.get(id) {
                Some(Mark::Closed) => return,
                Some(Mark::Open) => {
                    if let Some(at) = stack.iter().position(|open| *open == id) {
                        let mut cycle: Vec<&str> = stack[at..].to_vec();
                        cycle.push(id);
                        findings.push(Finding {
                            task: Some(id.to_string()),
                            severity: Severity::Blocking,
                            message: format!("dependency cycle: {}", cycle.join(" -> ")),
                        });
                    }
                    return;
                }
                None => {}
            }
            state.insert(id, Mark::Open);
            stack.push(id);
            if let Some(task) = plan.task(id) {
                for dep in &task.depends_on {
                    if plan.task(dep).is_some() {
                        walk(dep, plan, state, stack, findings);
                    }
                }
            }
            stack.pop();
            state.insert(id, Mark::Closed);
        }

        for task in &self.tasks {
            walk(&task.id, self, &mut state, &mut stack, &mut findings);
        }
        findings
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn task(id: &str, title: &str) -> Task {
        Task {
            id: id.to_string(),
            title: title.to_string(),
            epic: None,
            depends_on: Vec::new(),
            files: vec!["maki/init.lua".to_string()],
            may_change: Vec::new(),
            unchanged_files: Vec::new(),
            acceptance: vec!["the suite is green".to_string()],
            checks: vec!["bash scripts/validate.sh".to_string()],
            base_ref: None,
            role: None,
            ..Default::default()
        }
    }

    fn plan(tasks: Vec<Task>) -> Plan {
        Plan { version: 1, base_ref: None, epics: Vec::new(), tasks }
    }

    fn blocking(plan: &Plan) -> Vec<String> {
        plan.validate().iter().filter(|f| f.blocking()).map(|f| f.render()).collect()
    }

    #[test]
    fn a_sound_plan_has_no_blocking_finding() {
        assert_eq!(blocking(&plan(vec![task("T-1", "one")])), Vec::<String>::new());
    }

    #[test]
    fn an_empty_sheet_is_refused_by_name() {
        let mut empty = task("T-2", "two");
        empty.files.clear();
        empty.acceptance.clear();
        empty.checks.clear();
        let messages = blocking(&plan(vec![empty]));
        assert!(messages.iter().any(|m| m.contains("no file to change")), "{messages:?}");
        assert!(messages.iter().any(|m| m.contains("no acceptance criterion")), "{messages:?}");
        assert!(messages.iter().any(|m| m.contains("no check to run")), "{messages:?}");
    }

    /// An operation is a task with a command and no tree: demanding a file or a
    /// check would force a fake diff, which is exactly what a human asked us to
    /// stop doing.
    #[test]
    fn an_ops_task_needs_a_command_and_no_file() {
        let mut ops = task("T-ops", "rename the machine");
        ops.kind = Some("ops".to_string());
        ops.files.clear();
        ops.checks.clear();
        ops.command = Some("anhywhere rename asd olivier".to_string());
        assert_eq!(blocking(&plan(vec![ops.clone()])), Vec::<String>::new());

        ops.command = None;
        let messages = blocking(&plan(vec![ops]));
        assert!(
            messages.iter().any(|m| m.contains("an ops task needs the `command`")),
            "{messages:?}"
        );
    }

    #[test]
    fn an_unknown_kind_is_refused_by_name() {
        let mut odd = task("T-kind", "a typo");
        odd.kind = Some("opps".to_string());
        let messages = blocking(&plan(vec![odd]));
        assert!(messages.iter().any(|m| m.contains("unknown kind")), "{messages:?}");
    }

    #[test]
    fn a_duplicate_id_is_named() {
        let messages = blocking(&plan(vec![task("T-3", "three"), task("T-3", "four")]));
        assert!(messages.iter().any(|m| m.contains("the id appears twice")), "{messages:?}");
    }

    #[test]
    fn a_missing_dependency_is_named() {
        let mut dependent = task("T-4", "four");
        dependent.depends_on = vec!["T-9".to_string()];
        let messages = blocking(&plan(vec![dependent]));
        assert!(messages.iter().any(|m| m.contains("which the plan does not declare")), "{messages:?}");
    }

    #[test]
    fn a_cycle_is_named_by_its_members() {
        let mut a = task("T-5", "five");
        a.depends_on = vec!["T-6".to_string()];
        let mut b = task("T-6", "six");
        b.depends_on = vec!["T-5".to_string()];
        let messages = blocking(&plan(vec![a, b]));
        assert!(
            messages.iter().any(|m| m.contains("dependency cycle: T-5 -> T-6 -> T-5")
                || m.contains("dependency cycle: T-6 -> T-5 -> T-6")),
            "{messages:?}"
        );
    }

    #[test]
    fn a_shared_file_is_only_informative() {
        let findings = plan(vec![task("T-7", "seven"), task("T-8", "eight")]).validate();
        assert!(findings.iter().all(|f| !f.blocking()));
        assert!(findings.iter().any(|f| f.message.contains("is declared by T-7, T-8")));
    }

    #[test]
    fn a_must_and_a_may_change_on_one_file_is_a_contradiction() {
        let mut contradictory = task("T-9", "nine");
        contradictory.may_change = vec!["maki/init.lua".to_string()];
        let messages = blocking(&plan(vec![contradictory]));
        assert!(messages.iter().any(|m| m.contains("both as `may_change`")), "{messages:?}");
    }
}
