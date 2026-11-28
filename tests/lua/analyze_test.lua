-- Tests for maki/lua/metronome/analyze.lua (REQ-20261114-26).
--
-- The analyzer is exercised in two halves: the pure structural checks on
-- hand-built task tables, and the gate on a real state root whose journal
-- tests/run-lua.sh validates afterwards. Nothing here spends a token: the
-- runner is injected and the semantic half is scripted.

return function()
  local analyze = load_module("analyze")
  local state = load_module("state")

  -- test_dir() empties and recreates the per-test workspace, so two runs (or
  -- two tests) never share a journal, a temporary repository or a worktree.
  local base = test_dir("analyze")

  local root = maki.fs.joinpath(base, "state")

  -- A task table in the shape state.lua stores. Passing `{}` for checks keeps
  -- the empty array; passing nil falls back to the default.
  local function task(id, title, files, checks, deps)
    return {
      id = id,
      title = title,
      files = files or {},
      checks = checks or { "make test" },
      depends_on = deps or {},
    }
  end

  local function find_rule(result, rule)
    for _, finding in ipairs(result and result.findings or {}) do
      if finding.rule == rule then
        return finding
      end
    end
    return nil
  end

  local function count_rule(result, rule)
    local n = 0
    for _, finding in ipairs(result and result.findings or {}) do
      if finding.rule == rule then
        n = n + 1
      end
    end
    return n
  end

  local function named(finding)
    local set = {}
    for _, id in ipairs(finding and finding.tasks or {}) do
      set[id] = true
    end
    return set
  end

  -- normalize_title --------------------------------------------------------

  eq(analyze.normalize_title("  Add   AUTH page.  "), "add auth page", "normalize_title lowercases, collapses, trims and strips punctuation")
  eq(analyze.normalize_title("Fix: auth?!"), "fix: auth", "normalize_title strips trailing punctuation")
  eq(analyze.normalize_title("  Add   AUTH page.  "), analyze.normalize_title("add auth page"), "two title variants share one normalized form")
  eq(analyze.normalize_title("What.now."), "what.now", "normalize_title only strips trailing punctuation")
  eq(analyze.normalize_title(nil), "", "nil title normalizes to empty")
  eq(analyze.normalize_title(42), "", "a number title normalizes to empty")

  -- file_key ---------------------------------------------------------------

  eq(analyze.file_key({ "b.lua", "a.lua" }), "a.lua,b.lua", "file_key sorts the set")
  eq(analyze.file_key({ "a.lua", "b.lua" }), analyze.file_key({ "b.lua", "a.lua" }), "file_key is order independent")
  eq(analyze.file_key({ "a.lua", "a.lua" }), "a.lua", "file_key dedupes")
  eq(analyze.file_key({}), "", "an empty file set has an empty key")
  eq(analyze.file_key(nil), "", "nil files has an empty key")
  eq(analyze.file_key({ "", "a.lua" }), "a.lua", "blank entries are dropped")

  -- analyze: a coherent pair ----------------------------------------------

  local coherent = analyze.analyze({
    task("T-20261114-a001", "Add login", { "src/login.lua" }),
    task("T-20261114-a002", "Add logout", { "src/logout.lua" }),
  })
  eq(coherent.ok, true, "a coherent pair is ok")
  eq(coherent.verdict, "ok", "a coherent pair has verdict ok")
  eq(#coherent.findings, 0, "a coherent pair produces no findings")

  -- analyze: duplicate_title ----------------------------------------------

  local dup_title = analyze.analyze({
    task("T-20261114-b001", "Add login", { "src/a.lua" }),
    task("T-20261114-b002", "  add   LOGIN.  ", { "src/b.lua" }),
  })
  local dup_title_finding = find_rule(dup_title, "duplicate_title")
  eq(dup_title_finding and dup_title_finding.severity, "blocking", "duplicate_title is blocking")
  eq(dup_title_finding and dup_title_finding.tasks[1], "T-20261114-b001", "duplicate_title names the first task")
  eq(dup_title_finding and dup_title_finding.tasks[2], "T-20261114-b002", "duplicate_title names the second task")
  eq(dup_title.ok, false, "duplicate_title blocks")
  eq(dup_title.verdict, "blocked", "duplicate_title sets verdict blocked")
  eq(count_rule(dup_title, "duplicate_title"), 1, "duplicate_title fires once for a pair")

  -- analyze: duplicate_files ----------------------------------------------

  local dup_files = analyze.analyze({
    task("T-20261114-b003", "First", { "src/a.lua", "src/b.lua" }),
    task("T-20261114-b004", "Second", { "src/b.lua", "src/a.lua" }),
  })
  -- A task whose checks name a file another task produces must depend on it.
  local cross = analyze.analyze({
    { id = "T-20261115-0001", title = "orders route", files = { "routes/orders.js" },
      checks = { "node check.js orders" }, depends_on = {} },
    { id = "T-20261115-0002", title = "account page", files = { "public/mon-compte.html" },
      checks = { "grep -q 'routes/orders.js' public/mon-compte.html" }, depends_on = {} },
  })
  local cross_finding = find_rule(cross, "undeclared_file_dependency")
  eq(cross_finding ~= nil, true, "an undeclared cross-file dependency is flagged")
  eq(cross_finding and cross_finding.severity, "major", "undeclared_file_dependency is major")
  local declared = analyze.analyze({
    { id = "T-20261115-0003", title = "orders route", files = { "routes/orders.js" },
      checks = { "node check.js orders" }, depends_on = {} },
    { id = "T-20261115-0004", title = "account page", files = { "public/mon-compte.html" },
      checks = { "grep -q 'routes/orders.js' public/mon-compte.html" },
      depends_on = { "T-20261115-0003" } },
  })
  eq(count_rule(declared, "undeclared_file_dependency"), 0,
    "a declared dependency is not flagged")

  local dup_files_finding = find_rule(dup_files, "duplicate_files")
  eq(dup_files_finding and dup_files_finding.severity, "minor", "duplicate_files is minor")
  eq(dup_files_finding and dup_files_finding.tasks[1], "T-20261114-b003", "duplicate_files names the first task")
  eq(dup_files_finding and dup_files_finding.tasks[2], "T-20261114-b004", "duplicate_files names the second task")
  has(dup_files_finding and dup_files_finding.message or "", "src/a.lua", "duplicate_files names the files")
  eq(dup_files.ok, true, "duplicate_files does not block")

  -- analyze: file_overlap -------------------------------------------------

  local overlap = analyze.analyze({
    task("T-20261114-c001", "First", { "src/shared.lua", "src/one.lua" }),
    task("T-20261114-c002", "Second", { "src/shared.lua", "src/two.lua" }),
  })
  local overlap_finding = find_rule(overlap, "file_overlap")
  eq(overlap.ok, true, "file_overlap does not block")
  eq(overlap_finding == nil or overlap_finding.severity, "minor", "file_overlap is minor when emitted")
  if overlap_finding then
    eq(overlap_finding.tasks[1], "T-20261114-c001", "file_overlap names the first task")
    eq(overlap_finding.tasks[2], "T-20261114-c002", "file_overlap names the second task")
    has(overlap_finding.message, "src/shared.lua", "file_overlap names the shared file")
  end
  for _, finding in ipairs(overlap.findings) do
    eq(finding.severity ~= "blocking", true, "two tasks sharing a file produce no blocking finding")
  end

  -- analyze: inter-task rules are scoped by base_ref -----------------------

  -- Two tasks cut from different base branches are never concurrent: same
  -- title, partially overlapping files and checks that name each other's
  -- files must not be compared at all. The file sets are deliberately not
  -- identical (so file_overlap can fire on the shared file) and each check
  -- names a file only the other task owns (so undeclared_file_dependency and
  -- undeclared_gate_dependency can fire): any rule that forgets its
  -- same-group guard fails this block.
  local other_epics = analyze.analyze({
    { id = "T-20261122-a001", title = "Shared title",
      files = { "src/shared.lua", "src/only_a.lua" },
      checks = { "node src/only_b.lua" }, depends_on = {},
      base_ref = "metronome/epic/a" },
    { id = "T-20261122-b001", title = "  shared   TITLE.  ",
      files = { "src/shared.lua", "src/only_b.lua" },
      checks = { "node src/only_a.lua" }, depends_on = {},
      base_ref = "metronome/epic/b" },
  })
  eq(other_epics.ok, true, "tasks of different epics are ok")
  eq(count_rule(other_epics, "duplicate_title"), 0,
    "duplicate_title never crosses base_ref groups")
  eq(count_rule(other_epics, "duplicate_files"), 0,
    "duplicate_files never crosses base_ref groups")
  eq(count_rule(other_epics, "file_overlap"), 0,
    "file_overlap never crosses base_ref groups")
  eq(count_rule(other_epics, "undeclared_file_dependency"), 0,
    "undeclared_file_dependency never crosses base_ref groups")
  eq(count_rule(other_epics, "undeclared_gate_dependency"), 0,
    "undeclared_gate_dependency never crosses base_ref groups")
  eq(#other_epics.findings, 0, "tasks of different base_refs are never compared")

  -- A shared base_ref via opts groups the whole batch: a real duplicate is
  -- still caught inside one epic.
  local same_epic = analyze.analyze({
    { id = "T-20261122-a002", title = "Shared title", files = { "src/shared.lua" },
      checks = { "make test" }, depends_on = {} },
    { id = "T-20261122-a003", title = "shared title", files = { "src/other.lua" },
      checks = { "make test" }, depends_on = {} },
  }, { base_ref = "metronome/epic/a" })
  eq(find_rule(same_epic, "duplicate_title") ~= nil, true, "duplicate_title still fires inside one base_ref group")

  -- A task base_ref wins over the batch base_ref.
  local task_base_wins = analyze.analyze({
    { id = "T-20261122-a004", title = "Shared title", files = { "src/shared.lua" },
      checks = { "make test" }, depends_on = {}, base_ref = "metronome/epic/a" },
    { id = "T-20261122-a005", title = "shared title", files = { "src/other.lua" },
      checks = { "make test" }, depends_on = {} },
  }, { base_ref = "metronome/epic/b" })
  eq(find_rule(task_base_wins, "duplicate_title"), nil, "a task base_ref overrides the batch base_ref")

  -- A dependency cycle that spans two base branches is not a cycle: those
  -- tasks are never scheduled together, so the edges never both matter.
  local cross_epic_cycle = analyze.analyze({
    { id = "T-20261122-a006", title = "First", files = { "src/a.lua" },
      checks = { "make test" }, depends_on = { "T-20261122-b006" },
      base_ref = "metronome/epic/a" },
    { id = "T-20261122-b006", title = "Second", files = { "src/b.lua" },
      checks = { "make test" }, depends_on = { "T-20261122-a006" },
      base_ref = "metronome/epic/b" },
  })
  eq(find_rule(cross_epic_cycle, "dependency_cycle"), nil,
    "a cycle spanning two base_ref groups is not reported")
  eq(cross_epic_cycle.ok, true, "cross-group edges do not block")

  -- Two cycles in two groups: the findings are emitted per group in
  -- task-index order, so the report is reproducible (pairs order is not).
  local two_cycles = analyze.analyze({
    { id = "T-20261122-a008", title = "A first", files = { "src/a1.lua" },
      checks = { "make test" }, depends_on = { "T-20261122-a009" },
      base_ref = "metronome/epic/a" },
    { id = "T-20261122-b008", title = "B first", files = { "src/b1.lua" },
      checks = { "make test" }, depends_on = { "T-20261122-b009" },
      base_ref = "metronome/epic/b" },
    { id = "T-20261122-a009", title = "A second", files = { "src/a2.lua" },
      checks = { "make test" }, depends_on = { "T-20261122-a008" },
      base_ref = "metronome/epic/a" },
    { id = "T-20261122-b009", title = "B second", files = { "src/b2.lua" },
      checks = { "make test" }, depends_on = { "T-20261122-b008" },
      base_ref = "metronome/epic/b" },
  })
  local cycles = {}
  for _, finding in ipairs(two_cycles.findings) do
    if finding.rule == "dependency_cycle" then
      cycles[#cycles + 1] = finding
    end
  end
  eq(#cycles, 2, "each group reports its own cycle")
  eq(cycles[1] and cycles[1].tasks[1], "T-20261122-a008",
    "groups are walked in task-index order (first group first)")
  eq(cycles[2] and cycles[2].tasks[1], "T-20261122-b008",
    "groups are walked in task-index order (second group second)")

  -- Per-task rules still run on every task, whatever its group.
  local per_task_groups = analyze.analyze({
    { id = "T-20261122-a007", title = "No files", files = {},
      checks = { "make test" }, depends_on = {}, base_ref = "metronome/epic/a" },
    { id = "T-20261122-b007", title = "No checks", files = { "src/b.lua" },
      checks = {}, depends_on = {}, base_ref = "metronome/epic/b" },
  })
  local empty_files_finding = find_rule(per_task_groups, "empty_files")
  local empty_checks_finding = find_rule(per_task_groups, "empty_checks")
  eq(empty_files_finding and empty_files_finding.tasks[1], "T-20261122-a007",
    "empty_files still fires inside its own group")
  eq(empty_checks_finding and empty_checks_finding.tasks[1], "T-20261122-b007",
    "empty_checks still fires inside its own group")
  eq(per_task_groups.ok, false, "per-task findings still block across groups")

  local ordered = analyze.analyze({
    task("T-20261114-c003", "Second", { "src/shared.lua", "src/two.lua" }, nil, { "T-20261114-c004" }),
    task("T-20261114-c004", "First", { "src/shared.lua", "src/one.lua" }),
  })
  eq(find_rule(ordered, "file_overlap"), nil, "a direct dependency suppresses the overlap")
  eq(#ordered.findings, 0, "an ordered pair produces no findings")

  local transitive = analyze.analyze({
    task("T-20261114-c005", "Top", { "src/shared.lua", "src/top.lua" }, nil, { "T-20261114-c006" }),
    task("T-20261114-c006", "Mid", { "src/mid.lua" }, nil, { "T-20261114-c007" }),
    task("T-20261114-c007", "Base", { "src/shared.lua", "src/base.lua" }),
  })
  eq(find_rule(transitive, "file_overlap"), nil, "a transitive dependency suppresses the overlap")

  -- analyze: missing_dependency -------------------------------------------

  local missing = analyze.analyze({
    task("T-20261114-e001", "First", { "src/a.lua" }, nil, { "T-20261114-ffff" }),
  }, { known_ids = { ["T-20261114-e001"] = true } })
  local missing_finding = find_rule(missing, "missing_dependency")
  eq(missing_finding and missing_finding.severity, "blocking", "missing_dependency is blocking")
  eq(missing_finding and missing_finding.tasks[1], "T-20261114-e001", "missing_dependency names the task")
  has(missing_finding and missing_finding.message or "", "T-20261114-ffff", "missing_dependency names the unknown id")
  has(missing_finding and missing_finding.message or "", "neither a task id, a 'T<n>' batch position, a 1-based batch index nor a task title", "missing_dependency explains the reference kinds")
  eq(missing.ok, false, "missing_dependency blocks")

  local known = analyze.analyze({
    task("T-20261114-e001", "First", { "src/a.lua" }, nil, { "T-20261114-e002" }),
    task("T-20261114-e002", "Second", { "src/b.lua" }),
  }, { known_ids = { "T-20261114-e001", "T-20261114-e002" } })
  eq(find_rule(known, "missing_dependency"), nil, "a known dependency produces no finding")
  eq(#known.findings, 0, "a known dependency pair is coherent")

  local no_known = analyze.analyze({
    task("T-20261114-e003", "First", { "src/a.lua" }, nil, { "T-20261114-ffff" }),
  })
  eq(find_rule(no_known, "missing_dependency"), nil, "missing_dependency is skipped without known_ids")

  -- analyze: self_dependency ----------------------------------------------

  local self_dep = analyze.analyze({
    task("T-20261114-f001", "First", { "src/a.lua" }, nil, { "T-20261114-f001" }),
  })
  local self_finding = find_rule(self_dep, "self_dependency")
  eq(self_finding and self_finding.severity, "blocking", "self_dependency is blocking")
  eq(self_finding and self_finding.tasks[1], "T-20261114-f001", "self_dependency names the task")
  eq(find_rule(self_dep, "dependency_cycle"), nil, "a self dependency is not also reported as a cycle")
  eq(self_dep.ok, false, "self_dependency blocks")

  -- analyze: dependency_cycle ---------------------------------------------

  local cycle = analyze.analyze({
    task("T-20261114-d001", "First", { "src/a.lua" }, nil, { "T-20261114-d002" }),
    task("T-20261114-d002", "Second", { "src/b.lua" }, nil, { "T-20261114-d001" }),
  })
  local cycle_finding = find_rule(cycle, "dependency_cycle")
  eq(cycle_finding and cycle_finding.severity, "blocking", "dependency_cycle is blocking")
  eq(cycle_finding and #cycle_finding.tasks, 2, "dependency_cycle names both tasks")
  local cycle_named = named(cycle_finding)
  eq(cycle_named["T-20261114-d001"], true, "dependency_cycle names the first task")
  eq(cycle_named["T-20261114-d002"], true, "dependency_cycle names the second task")
  eq(count_rule(cycle, "dependency_cycle"), 1, "dependency_cycle reports the cycle once")
  eq(cycle.ok, false, "dependency_cycle blocks")

  -- analyze: gate_cycle and undeclared_gate_dependency ---------------------

  -- A check that runs a file another task owns is an implicit dependency. If
  -- the owner waits on us, neither task can go green: this is the deadlock
  -- the declared graph cannot see.
  local gate_cycle = analyze.analyze({
    task("T-20261114-h001", "Require a password", { "routes/auth.js" }, { "node check.js" }),
    task("T-20261114-h002", "Update the gate", { "check.js" }, { "node check.js" }, { "T-20261114-h001" }),
  })
  local gate_finding = find_rule(gate_cycle, "gate_cycle")
  eq(gate_finding and gate_finding.severity, "blocking", "gate_cycle is blocking")
  local gate_named = named(gate_finding)
  eq(gate_named["T-20261114-h001"], true, "gate_cycle names the task whose check runs the gate")
  eq(gate_named["T-20261114-h002"], true, "gate_cycle names the task that owns the gate")
  has(gate_finding and gate_finding.message or "", "check.js", "gate_cycle names the gate file")
  eq(gate_cycle.ok, false, "gate_cycle blocks")

  -- The same coupling with the right order is not a cycle: the task that
  -- runs the gate waits for the task that updates it.
  local gate_ordered = analyze.analyze({
    task("T-20261114-h003", "Require a password", { "routes/auth.js" }, { "node check.js" }, { "T-20261114-h004" }),
    task("T-20261114-h004", "Update the gate", { "check.js" }, { "node check.js" }),
  })
  eq(find_rule(gate_ordered, "gate_cycle"), nil, "a declared gate dependency is not a cycle")
  eq(find_rule(gate_ordered, "undeclared_gate_dependency"), nil, "a declared gate dependency is not undeclared")

  -- No ordering at all: the check would run the old gate. Major, not blocking,
  -- because adding the dependency is enough to fix it.
  local gate_undeclared = analyze.analyze({
    task("T-20261114-h005", "Require a password", { "routes/auth.js" }, { "node check.js" }),
    task("T-20261114-h006", "Update the gate", { "check.js" }, { "node check.js" }),
  })
  local undeclared_finding = find_rule(gate_undeclared, "undeclared_gate_dependency")
  eq(undeclared_finding and undeclared_finding.severity, "major", "undeclared_gate_dependency is major")
  eq(find_rule(gate_undeclared, "gate_cycle"), nil, "without an ordering there is no cycle")

  -- A task that owns the file its check runs is not coupled to anyone.
  local gate_own = analyze.analyze({
    task("T-20261114-h007", "Update the gate", { "check.js" }, { "node check.js" }),
  })
  eq(find_rule(gate_own, "gate_cycle"), nil, "a task that owns its gate is fine")
  eq(find_rule(gate_own, "undeclared_gate_dependency"), nil, "a task that owns its gate is not coupled")

  -- A check that names no declared file is opaque: no false positive.
  local gate_opaque = analyze.analyze({
    task("T-20261114-h008", "Run the suite", { "routes/auth.js" }, { "npm test" }),
    task("T-20261114-h009", "Update the gate", { "check.js" }, { "node check.js" }, { "T-20261114-h008" }),
  })
  eq(find_rule(gate_opaque, "gate_cycle"), nil, "an opaque check produces no gate finding")

  -- analyze: file_in_both_lists -------------------------------------------

  -- A file the sheet both promises to change and promises to leave untouched
  -- is an internal contradiction: no branch can satisfy it.
  local both_lists = analyze.analyze({
    { id = "T-20261114-k001", title = "Contradictory contract",
      files = { "src/a.lua", "src/b.lua" },
      unchanged_files = { "src/b.lua" },
      checks = { "make test" } },
  })
  local both_finding = find_rule(both_lists, "file_in_both_lists")
  eq(both_finding ~= nil, true, "file_in_both_lists fires when a path is in both lists")
  eq(both_finding and both_finding.severity, "blocking", "file_in_both_lists is blocking")
  eq(both_finding and both_finding.tasks[1], "T-20261114-k001", "file_in_both_lists names the task")
  has(both_finding and both_finding.message or "", "src/b.lua", "file_in_both_lists names the path")
  has(both_finding and both_finding.message or "", "files", "file_in_both_lists names the files list")
  has(both_finding and both_finding.message or "", "unchanged_files", "file_in_both_lists names the unchanged_files list")
  eq(count_rule(both_lists, "file_in_both_lists"), 1, "file_in_both_lists reports one finding per duplicated path")
  eq(both_lists.ok, false, "file_in_both_lists blocks")
  eq(both_lists.verdict, "blocked", "file_in_both_lists sets verdict blocked")

  local two_both = analyze.analyze({
    { id = "T-20261114-k002", title = "Two contradictions",
      files = { "src/a.lua", "src/b.lua" },
      unchanged_files = { "src/a.lua", "src/b.lua" },
      checks = { "make test" } },
  })
  eq(count_rule(two_both, "file_in_both_lists"), 2, "two duplicated paths produce two findings")

  local disjoint_lists = analyze.analyze({
    { id = "T-20261114-k003", title = "Disjoint lists",
      files = { "src/a.lua" },
      unchanged_files = { "tests/a_test.lua" },
      checks = { "make test" } },
  })
  eq(find_rule(disjoint_lists, "file_in_both_lists"), nil,
    "disjoint files and unchanged_files produce no contradiction")
  eq(disjoint_lists.ok, true, "disjoint lists analyze cleanly")

  -- A genuine unchanged_files-only sheet: it declares a file it must leave
  -- alone and nothing to change. The contradiction rule stays silent; the
  -- verdict is still blocked by empty_files, which is the intended outcome for
  -- a sheet with no work, not a defect of the new rule.
  local unchanged_only = analyze.analyze({
    { id = "T-20261114-k004", title = "Only unchanged",
      unchanged_files = { "tests/a_test.lua" },
      checks = { "make test" } },
  })
  eq(find_rule(unchanged_only, "file_in_both_lists"), nil,
    "a task declaring unchanged_files alone has no contradiction")
  local unchanged_empty = find_rule(unchanged_only, "empty_files")
  eq(unchanged_empty ~= nil, true,
    "an unchanged_files-only sheet is blocked by empty_files, not by file_in_both_lists")
  eq(unchanged_empty and unchanged_empty.tasks[1], "T-20261114-k004",
    "empty_files names the unchanged_files-only task")
  eq(count_rule(unchanged_only, "file_in_both_lists"), 0,
    "the unchanged_files-only sheet produces no contradiction finding")

  local neither_list = analyze.analyze({
    { id = "T-20261114-k005", title = "Neither list", checks = { "make test" } },
  })
  eq(find_rule(neither_list, "file_in_both_lists"), nil,
    "a task with neither list produces no contradiction")
  -- "Analyzes cleanly" means the new rule does not fire; the verdict is still
  -- blocked for the independent reason that the sheet declares nothing to
  -- change. Pin both so a future change cannot make this pass by accident.
  eq(count_rule(neither_list, "file_in_both_lists"), 0,
    "the neither-list sheet produces no contradiction finding")
  local neither_empty = find_rule(neither_list, "empty_files")
  eq(neither_empty ~= nil, true,
    "the neither-list sheet is blocked by empty_files and only that")
  eq(neither_list.verdict, "blocked",
    "the neither-list verdict is blocked solely because there is no file to change")

  -- analyze: may_change -----------------------------------------------------

  -- Kept in its own scope: this test function is already at Lua 5.1's 200-local
  -- ceiling, and block-scoped locals reuse the same registers.
  do

  -- `may_change` is the third list: paths the branch may touch as a
  -- repercussion. A populated `may_change` alone declares no work to do, so it
  -- must not silence `empty_files`; and it is not `files`, so it never feeds
  -- the overlap, duplicate or existence rules.
  local may_alone = analyze.analyze({
    { id = "T-20261114-m001", title = "Deploy with a test suite",
      files = { "src/deploy.lua" },
      may_change = { "tests/deploy_test.lua" },
      checks = { "make test" } },
  })
  eq(may_alone.ok, true, "a may_change path alongside files analyzes cleanly")
  eq(#may_alone.findings, 0, "a may_change path produces no finding on its own")
  eq(count_rule(may_alone, "empty_files"), 0,
    "a populated files list is not empty because may_change exists")

  local may_only = analyze.analyze({
    { id = "T-20261114-m002", title = "Only repercussions",
      files = {},
      may_change = { "tests/deploy_test.lua" },
      checks = { "make test" } },
  })
  local may_empty = find_rule(may_only, "empty_files")
  eq(may_empty ~= nil, true, "a may_change-only sheet still trips empty_files")
  eq(may_empty and may_empty.tasks[1], "T-20261114-m002",
    "empty_files names the may_change-only task")
  eq(may_only.verdict, "blocked", "a may_change-only sheet stays blocked")

  -- Exclusivity: a path may live in one list only. Each dup reports the path
  -- and the two lists that both claim it.
  local may_files = analyze.analyze({
    { id = "T-20261114-m003", title = "Repercussion claimed as work",
      files = { "src/a.lua", "src/b.lua" },
      may_change = { "src/b.lua" },
      checks = { "make test" } },
  })
  local may_files_finding = find_rule(may_files, "file_in_both_lists")
  eq(may_files_finding ~= nil, true, "files and may_change cannot share a path")
  eq(may_files_finding and may_files_finding.severity, "blocking",
    "the files/may_change contradiction is blocking")
  eq(may_files_finding and may_files_finding.tasks[1], "T-20261114-m003",
    "the files/may_change contradiction names the task")
  has(may_files_finding and may_files_finding.message or "", "src/b.lua",
    "the files/may_change contradiction names the path")
  has(may_files_finding and may_files_finding.message or "", "files",
    "the files/may_change contradiction names the files list")
  has(may_files_finding and may_files_finding.message or "", "may_change",
    "the files/may_change contradiction names the may_change list")
  eq(may_files.ok, false, "the files/may_change contradiction blocks")

  local may_unchanged = analyze.analyze({
    { id = "T-20261114-m004", title = "Repercussion claimed as untouched",
      files = { "src/a.lua" },
      may_change = { "tests/a_test.lua" },
      unchanged_files = { "tests/a_test.lua" },
      checks = { "make test" } },
  })
  local may_unchanged_finding = find_rule(may_unchanged, "file_in_both_lists")
  eq(may_unchanged_finding ~= nil, true, "may_change and unchanged_files cannot share a path")
  eq(may_unchanged_finding and may_unchanged_finding.severity, "blocking",
    "the may_change/unchanged_files contradiction is blocking")
  has(may_unchanged_finding and may_unchanged_finding.message or "", "tests/a_test.lua",
    "the may_change/unchanged_files contradiction names the path")
  has(may_unchanged_finding and may_unchanged_finding.message or "", "may_change",
    "the may_change/unchanged_files contradiction names the may_change list")
  has(may_unchanged_finding and may_unchanged_finding.message or "", "unchanged_files",
    "the may_change/unchanged_files contradiction names the unchanged_files list")

  -- Parallelism: a shared may_change path is a shared repercussion, not a
  -- conflict. It creates no dependency edge and no finding, so the two tasks
  -- stay dispatchable in parallel. The suites both tasks run are deliberately
  -- named in the other's checks to prove may_change is not a fileset.
  local may_parallel = analyze.analyze({
    { id = "T-20261114-m005", title = "Change recover",
      files = { "src/recover.lua" },
      may_change = { "tests/recover_test.lua" },
      checks = { "make test" } },
    { id = "T-20261114-m006", title = "Change review",
      files = { "src/review.lua" },
      may_change = { "tests/recover_test.lua" },
      checks = { "make test" } },
  })
  eq(may_parallel.ok, true, "two tasks sharing a may_change path stay ok")
  eq(#may_parallel.findings, 0,
    "a shared may_change path produces no overlap, duplicate or dependency finding")
  eq(count_rule(may_parallel, "file_overlap"), 0,
    "may_change is excluded from file_overlap")
  eq(count_rule(may_parallel, "duplicate_files"), 0,
    "may_change is excluded from duplicate_files")

  local may_identical = analyze.analyze({
    { id = "T-20261114-m007", title = "First repercussion",
      files = { "src/one.lua" },
      may_change = { "tests/shared_test.lua", "tests/one_test.lua" },
      checks = { "make test" } },
    { id = "T-20261114-m008", title = "Second repercussion",
      files = { "src/two.lua" },
      may_change = { "tests/shared_test.lua", "tests/one_test.lua" },
      checks = { "make test" } },
  })
  eq(count_rule(may_identical, "duplicate_files"), 0,
    "identical may_change lists are not duplicate files")
  eq(count_rule(may_identical, "file_overlap"), 0,
    "identical may_change lists are not a file overlap")

  local may_named_elsewhere = analyze.analyze({
    { id = "T-20261114-m009", title = "Owner of a repercussion",
      files = { "src/owner.lua" },
      may_change = { "tests/owner_test.lua" },
      checks = { "make test" } },
    { id = "T-20261114-m010", title = "Consumer of the repercussion",
      files = { "src/consumer.lua" },
      checks = { "grep -q 'tests/owner_test.lua' src/consumer.lua" } },
  })
  eq(count_rule(may_named_elsewhere, "undeclared_file_dependency"), 0,
    "a may_change path named by another sheet creates no dependency edge")

  -- may_change is excluded from the existence check and from the size cap: it
  -- is a declaration of intent, not a file the branch must own.
  local may_existence = analyze.analyze({
    { id = "T-20261114-m011", title = "Repercussion not yet on disk",
      files = { "src/exists.lua" },
      may_change = { "src/not_yet_there.lua" },
      checks = { "make test" } },
  }, { repo = repo })
  eq(find_rule(may_existence, "unknown_file"), nil,
    "a may_change path is excluded from the existence check")

  local may_cap = analyze.analyze({
    { id = "T-20261114-m012", title = "Small change, many repercussions",
      files = { "src/a.lua" },
      may_change = { "tests/a_test.lua", "tests/b_test.lua", "tests/c_test.lua" },
      checks = { "make test" } },
  }, { max_files_per_task = 2 })
  eq(find_rule(may_cap, "oversized"), nil,
    "may_change entries are excluded from the oversized count")

  end

  -- analyze: empty_files and empty_checks ---------------------------------

  local no_files = analyze.analyze({
    task("T-20261114-g001", "First", {}),
  })
  local no_files_finding = find_rule(no_files, "empty_files")
  eq(no_files_finding and no_files_finding.severity, "blocking", "empty_files is blocking")
  eq(no_files_finding and no_files_finding.tasks[1], "T-20261114-g001", "empty_files names the task")
  eq(no_files.ok, false, "empty_files blocks")

  local no_checks = analyze.analyze({
    { id = "T-20261114-g002", title = "First", files = { "src/a.lua" }, checks = {} },
  })
  local no_checks_finding = find_rule(no_checks, "empty_checks")
  eq(no_checks_finding and no_checks_finding.severity, "blocking", "empty_checks is blocking")
  eq(no_checks_finding and no_checks_finding.tasks[1], "T-20261114-g002", "empty_checks names the task")
  eq(no_checks.ok, false, "empty_checks blocks")

  -- analyze: unknown_file -------------------------------------------------

  local repo = maki.fs.joinpath(base, "repo")
  maki.fs.mkdir(maki.fs.joinpath(repo, "src"), { parents = true })
  maki.fs.write(maki.fs.joinpath(repo, "src", "exists.lua"), "-- hi\n")

  local unknown = analyze.analyze({
    task("T-20261114-h001", "First", { "src/exists.lua", "src/missing.lua" }),
  }, { repo = repo })
  local unknown_finding = find_rule(unknown, "unknown_file")
  eq(unknown_finding and unknown_finding.severity, "minor", "unknown_file is minor")
  eq(unknown_finding and unknown_finding.tasks[1], "T-20261114-h001", "unknown_file names the task")
  has(unknown_finding and unknown_finding.message or "", "src/missing.lua", "unknown_file names the missing file")
  eq(unknown.ok, true, "unknown_file is a warning, not a blocker")
  eq(unknown.verdict, "ok", "unknown_file leaves the verdict ok")

  local existing = analyze.analyze({
    task("T-20261114-h002", "First", { "src/exists.lua" }),
  }, { repo = repo })
  eq(find_rule(existing, "unknown_file"), nil, "an existing file produces no finding")

  local no_repo = analyze.analyze({
    task("T-20261114-h003", "First", { "src/missing.lua" }),
  })
  eq(find_rule(no_repo, "unknown_file"), nil, "unknown_file is skipped without a repo")

  -- With a ref, existence is read from git, not the checkout: a file that is
  -- only in the local checkout must not satisfy the check, and a file that is
  -- in the ref must satisfy it even when the checkout lacks it.
  local ref_git = {
    ls_tree = function(_, ref)
      if ref ~= "origin/main" then
        return nil, "unknown ref"
      end
      return { "src/on_base.lua" }
    end,
  }
  local ref_only = analyze.analyze({
    task("T-20261114-h004", "First", { "src/on_base.lua" }),
  }, { repo = repo, ref = "origin/main", git = ref_git })
  eq(find_rule(ref_only, "unknown_file"), nil, "a file on the ref is known")

  local local_only = analyze.analyze({
    task("T-20261114-h005", "First", { "src/exists.lua" }),
  }, { repo = repo, ref = "origin/main", git = ref_git })
  local local_only_finding = find_rule(local_only, "unknown_file")
  eq(local_only_finding ~= nil, true, "a file only in the checkout is not on the ref")
  has(local_only_finding and local_only_finding.message or "", "src/exists.lua",
    "the ref finding names the file")

  local bad_ref = analyze.analyze({
    task("T-20261114-h006", "First", { "src/exists.lua" }),
  }, {
    repo = repo,
    ref = "origin/main",
    git = { ls_tree = function() return nil, "boom" end },
  })
  eq(find_rule(bad_ref, "unknown_file"), nil, "an unreadable ref skips the check instead of guessing")

  -- analyze: oversized ----------------------------------------------------

  local oversized = analyze.analyze({
    task("T-20261114-i001", "First", { "a.lua", "b.lua", "c.lua" }),
  }, { max_files_per_task = 2 })
  local oversized_finding = find_rule(oversized, "oversized")
  eq(oversized_finding and oversized_finding.severity, "major", "oversized is major")
  eq(oversized_finding and oversized_finding.tasks[1], "T-20261114-i001", "oversized names the task")
  has(oversized_finding and oversized_finding.message or "", "3", "oversized names the count")
  eq(oversized.ok, true, "oversized is major, not blocking")

  local many_files = {}
  for i = 1, 16 do
    many_files[i] = string.format("src/f%02d.lua", i)
  end
  local default_cap = analyze.analyze({
    task("T-20261114-i002", "First", many_files),
  })
  eq(find_rule(default_cap, "oversized") ~= nil, true, "the default cap is 15 files")

  -- semantic_prompt -------------------------------------------------------

  local tasks_dir = maki.fs.joinpath(base, "tasks")
  maki.fs.mkdir(tasks_dir, { parents = true })
  maki.fs.write(
    maki.fs.joinpath(tasks_dir, "T-20261114-j001.md"),
    "# Sheet for j001\n\nAcceptance: login works.\n"
  )

  local prompt = analyze.semantic_prompt("Add a login page", {
    task("T-20261114-j001", "Add login", { "src/login.lua" }),
    { id = "T-20261114-j002", title = "Add logout", files = { "src/logout.lua" },
      may_change = { "tests/logout_test.lua" },
      checks = { "make test" }, depends_on = { "T-20261114-j001" } },
  }, { tasks_dir = tasks_dir })
  has(prompt, "Add a login page", "semantic_prompt carries the intention verbatim")
  has(prompt, "T-20261114-j001", "semantic_prompt names the first task")
  has(prompt, "T-20261114-j002", "semantic_prompt names the second task")
  has(prompt, "src/login.lua", "semantic_prompt carries the files")
  has(prompt, "may_change: tests/logout_test.lua", "semantic_prompt names the may_change list")
  has(prompt, "make test", "semantic_prompt carries the checks")
  has(prompt, "Acceptance: login works.", "semantic_prompt includes the sheet text when it exists")
  has(prompt, '"findings":[', "semantic_prompt states the JSON contract")
  has(prompt, '"severity":"blocking|major|minor|nit"', "semantic_prompt states the severity enum")
  has(prompt, '"rule":"contradiction|duplicate|gap|ordering|scope"', "semantic_prompt states the rule enum")
  has(prompt, "unexecutable", "semantic_prompt explains when blocking is allowed")

  -- parse_findings --------------------------------------------------------

  local parsed_object = analyze.parse_findings(
    '{"findings":[{"severity":"blocking","rule":"contradiction","message":"A and B disagree","tasks":["T-20261114-a001"]}]}'
  )
  eq(type(parsed_object), "table", "parse_findings decodes an object")
  eq(#parsed_object, 1, "parse_findings keeps one finding")
  eq(parsed_object and parsed_object[1].severity, "blocking", "parse_findings keeps the severity")
  eq(parsed_object and parsed_object[1].rule, "contradiction", "parse_findings keeps the rule")
  eq(parsed_object and parsed_object[1].message, "A and B disagree", "parse_findings keeps the message")
  eq(parsed_object and parsed_object[1].tasks[1], "T-20261114-a001", "parse_findings keeps the tasks")

  local parsed_array = analyze.parse_findings('[{"severity":"minor","message":"a gap"}]')
  eq(#parsed_array, 1, "parse_findings decodes a bare array")
  eq(parsed_array and parsed_array[1].rule, "semantic", "a missing rule defaults to semantic")
  eq(type(parsed_array and parsed_array[1].tasks), "table", "a missing tasks list becomes empty")
  eq(#(parsed_array and parsed_array[1].tasks or {}), 0, "the default tasks list is empty")

  local parsed_fenced = analyze.parse_findings('```json\n{"findings":[{"severity":"nit","message":"n"}]}\n```')
  eq(#parsed_fenced, 1, "parse_findings decodes fenced JSON")

  local parsed_prose = analyze.parse_findings('Here you go:\n{"findings":[]}\nDone.')
  eq(type(parsed_prose), "table", "parse_findings decodes JSON surrounded by prose")
  eq(#parsed_prose, 0, "an empty findings list is valid")

  local parsed_empty_array = analyze.parse_findings("[]")
  eq(type(parsed_empty_array), "table", "an empty bare array is valid")
  eq(#parsed_empty_array, 0, "an empty bare array has no findings")

  local bad_json, bad_json_err = analyze.parse_findings("{nope")
  eq(bad_json, nil, "invalid JSON returns nil")
  eq(bad_json_err ~= nil and bad_json_err:find("invalid JSON", 1, true) ~= nil, true, "invalid JSON explains itself")

  local no_json, no_json_err = analyze.parse_findings("no json here")
  eq(no_json, nil, "text without JSON returns nil")
  eq(no_json_err ~= nil and no_json_err:find("no JSON", 1, true) ~= nil, true, "text without JSON explains itself")

  local bad_severity, bad_severity_err = analyze.parse_findings(
    '{"findings":[{"severity":"fatal","message":"x"}]}'
  )
  eq(bad_severity, nil, "a bad severity returns nil")
  eq(bad_severity_err ~= nil and bad_severity_err:find("severity", 1, true) ~= nil, true, "a bad severity explains itself")

  local no_message, no_message_err = analyze.parse_findings(
    '{"findings":[{"severity":"minor"}]}'
  )
  eq(no_message, nil, "a missing message returns nil")
  eq(no_message_err ~= nil and no_message_err:find("message", 1, true) ~= nil, true, "a missing message explains itself")

  local bad_tasks, bad_tasks_err = analyze.parse_findings(
    '{"findings":[{"severity":"minor","message":"x","tasks":[""]}]}'
  )
  eq(bad_tasks, nil, "an empty task id returns nil")
  eq(bad_tasks_err ~= nil and bad_tasks_err:find("tasks", 1, true) ~= nil, true, "an empty task id explains itself")

  local bad_rule, bad_rule_err = analyze.parse_findings(
    '{"findings":[{"severity":"minor","message":"x","rule":42}]}'
  )
  eq(bad_rule, nil, "a non-string rule returns nil")
  eq(bad_rule_err ~= nil and bad_rule_err:find("rule", 1, true) ~= nil, true, "a non-string rule explains itself")

  local nil_text, nil_text_err = analyze.parse_findings(nil)
  eq(nil_text, nil, "nil text returns nil")
  eq(nil_text_err ~= nil, true, "nil text explains itself")

  -- run -------------------------------------------------------------------

  local session_opts = { system = "sys", model_spec = "test/model", thinking = "low", tools = {} }
  local run_tasks = {
    task("T-20261114-k001", "Add login", { "src/login.lua" }),
    task("T-20261114-k002", "Add logout", { "src/logout.lua" }),
  }

  local runner_calls = 0
  local major_runner = function()
    runner_calls = runner_calls + 1
    return {
      ok = true,
      text = '{"findings":[{"severity":"major","rule":"gap","message":"no test for logout","tasks":["T-20261114-k002"]}]}',
    }
  end
  local ran = analyze.run({
    tasks = run_tasks,
    intention = "add auth",
    runner = major_runner,
    session_opts = session_opts,
  })
  eq(runner_calls, 1, "run calls the runner once")
  eq(ran and ran.ok, true, "a major semantic finding does not block")
  eq(ran and ran.verdict, "ok", "a major semantic finding leaves the verdict ok")
  eq(ran and #ran.findings, 1, "the semantic finding is merged")
  eq(ran and ran.findings[1].rule, "gap", "the merged finding keeps its rule")
  eq(ran and ran.semantic.ok, true, "the semantic half succeeded")
  eq(ran and ran.structural.ok, true, "the structural half is exposed")

  local blocking_runner = function()
    return {
      ok = true,
      text = '{"findings":[{"severity":"blocking","rule":"contradiction","message":"A and B conflict","tasks":["T-20261114-k001"]}]}',
    }
  end
  local blocked = analyze.run({
    tasks = run_tasks,
    intention = "add auth",
    runner = blocking_runner,
    session_opts = session_opts,
  })
  eq(blocked and blocked.ok, false, "a blocking semantic finding blocks")
  eq(blocked and blocked.verdict, "blocked", "a blocking semantic finding sets verdict blocked")
  eq(blocked and #blocked.findings, 1, "the blocking finding is merged")

  local failing_runner = function()
    return { ok = false, error = "upstream 500" }
  end
  local failed = analyze.run({
    tasks = run_tasks,
    intention = "add auth",
    runner = failing_runner,
    session_opts = session_opts,
  })
  local failed_finding = find_rule(failed, "semantic_failed")
  eq(failed and failed.ok, false, "a failed runner blocks")
  eq(failed_finding and failed_finding.severity, "blocking", "semantic_failed is blocking")
  has(failed_finding and failed_finding.message or "", "upstream 500", "semantic_failed carries the error")

  local garbled_runner = function()
    return { ok = true, text = "not json" }
  end
  local garbled = analyze.run({
    tasks = run_tasks,
    intention = "add auth",
    runner = garbled_runner,
    session_opts = session_opts,
  })
  eq(garbled and garbled.ok, false, "unparseable semantic output blocks")
  eq(find_rule(garbled, "semantic_failed") ~= nil, true, "unparseable output becomes semantic_failed")

  local skipped_calls = 0
  local skipped = analyze.run({
    tasks = run_tasks,
    intention = "add auth",
    semantic = false,
    runner = function()
      skipped_calls = skipped_calls + 1
      return { ok = true, text = "{}" }
    end,
    session_opts = session_opts,
  })
  eq(skipped and skipped.ok, true, "semantic=false returns the structural result")
  eq(skipped and skipped.semantic.skipped, true, "semantic=false marks the semantic half skipped")
  eq(skipped_calls, 0, "semantic=false never calls the runner")

  local no_runner = analyze.run({ tasks = run_tasks, intention = "add auth" })
  eq(no_runner and no_runner.semantic.skipped, true, "no runner marks the semantic half skipped")

  local seen = nil
  local capture_runner = function(opts)
    seen = opts
    return { ok = true, text = '{"findings":[]}' }
  end
  analyze.run({
    tasks = run_tasks,
    intention = "add auth",
    runner = capture_runner,
    session_opts = session_opts,
    state_root = root,
    ctx = "ctx",
  })
  eq(seen and seen.role, "analyst", "the runner is called as the analyst")
  eq(seen and seen.phase, "analyze", "the runner is called in the analyze phase")
  eq(seen and seen.task_id, "analyze", "the runner gets a default task id")
  eq(seen and seen.system, "sys", "the runner receives the system prompt")
  eq(seen and seen.model_spec, "test/model", "the runner receives the model spec")
  eq(seen and seen.thinking, "low", "the runner receives the thinking level")
  eq(seen and seen.state_root, root, "the runner receives the state root")
  eq(seen and seen.ctx, "ctx", "the runner receives the context")
  has(seen and seen.prompt or "", "add auth", "the runner receives the semantic prompt")

  -- write_report ----------------------------------------------------------

  local report_root = maki.fs.joinpath(base, "report")
  local report_path, report_err = analyze.write_report(report_root, {
    verdict = "ok",
    findings = {},
  }, { intention = "add auth", now = "2026-11-14T00:00:00Z" })
  eq(report_err, nil, "write_report has no error")
  eq(report_path, maki.fs.joinpath(report_root, "analysis.json"), "write_report writes analysis.json")
  local report_text = maki.fs.read(report_path)
  eq(type(report_text), "string", "the analysis report exists")
  local decoded_ok, report = pcall(maki.json.decode, report_text)
  eq(decoded_ok, true, "the analysis report decodes")
  eq(report and report.at, "2026-11-14T00:00:00Z", "the report records the timestamp")
  eq(report and report.intention, "add auth", "the report records the intention")
  eq(report and report.verdict, "ok", "the report records the verdict")
  eq(type(report and report.findings), "table", "the report records the findings")

  -- gate ------------------------------------------------------------------

  local created_a = state.create(root, {
    id = "T-20261114-m001",
    title = "Add login",
    files = { "src/login.lua" },
    checks = { "make test" },
    status = "qualifying",
  })
  eq(type(created_a), "table", "the first qualifying task is created")
  local created_b = state.create(root, {
    id = "T-20261114-m002",
    title = "Add logout",
    files = { "src/logout.lua" },
    checks = { "make test" },
    status = "qualifying",
  })
  eq(type(created_b), "table", "the second qualifying task is created")

  local gated = analyze.gate(state, root, { intention = "add auth", now = "2026-11-14T00:00:00Z" })
  eq(gated and gated.ok, true, "the gate passes a coherent pair")
  eq(gated and gated.verdict, "ok", "the gate verdict is ok")
  eq(gated and #gated.tasks, 2, "the gate moves both tasks")
  eq(gated and gated.tasks[1], "T-20261114-m001", "the first moved task is sorted")
  eq(gated and gated.tasks[2], "T-20261114-m002", "the second moved task is sorted")
  eq(gated and #gated.quarantined, 0, "a coherent pair quarantines nothing")
  eq(gated and next(gated.blocked), nil, "a coherent pair has an empty blocked map")

  local after_gate = state.load(root)
  eq(after_gate.tasks["T-20261114-m001"].status, "ready", "the first task moved to ready")
  eq(after_gate.tasks["T-20261114-m002"].status, "ready", "the second task moved to ready")

  local analysis_path = maki.fs.joinpath(root, "analysis.json")
  local analysis_text = maki.fs.read(analysis_path)
  eq(type(analysis_text), "string", "the gate writes analysis.json")
  local analysis_ok, analysis = pcall(maki.json.decode, analysis_text)
  eq(analysis_ok, true, "analysis.json decodes")
  eq(analysis and analysis.verdict, "ok", "analysis.json records the verdict")
  eq(analysis and analysis.intention, "add auth", "analysis.json records the intention")

  local empty_gate = analyze.gate(state, root, { intention = "nothing to do" })
  eq(empty_gate and empty_gate.ok, true, "a gate with no qualifying task is ok")
  eq(empty_gate and #empty_gate.tasks, 0, "a gate with no qualifying task moves nothing")
  eq(empty_gate and #empty_gate.findings, 0, "a gate with no qualifying task has no findings")

  state.create(root, {
    id = "T-20261114-m003",
    title = "Add cache",
    files = { "src/cache.lua" },
    checks = { "make test" },
    status = "qualifying",
  })
  state.create(root, {
    id = "T-20261114-m004",
    title = "  add   CACHE.  ",
    files = { "src/other.lua" },
    checks = { "make test" },
    status = "qualifying",
  })

  local blocked_gate = analyze.gate(state, root, { intention = "add cache", now = "2026-11-14T00:01:00Z" })
  eq(blocked_gate and blocked_gate.ok, true, "a completed analysis is always ok, even when blocked")
  eq(blocked_gate and blocked_gate.verdict, "blocked", "the gate verdict is blocked")
  eq(blocked_gate and #blocked_gate.tasks, 0, "the gate moves nothing when both tasks are blocked")
  eq(blocked_gate and blocked_gate.quarantined[1], "T-20261114-m003", "the first duplicate is quarantined (sorted)")
  eq(blocked_gate and blocked_gate.quarantined[2], "T-20261114-m004", "the second duplicate is quarantined (sorted)")
  local gate_finding = find_rule(blocked_gate, "duplicate_title")
  eq(gate_finding and gate_finding.severity, "blocking", "the gate reports the blocking finding")
  eq(blocked_gate and blocked_gate.findings ~= nil, true, "the gate exposes every finding")

  local after_blocked = state.load(root)
  eq(after_blocked.tasks["T-20261114-m003"].status, "qualifying", "the first duplicate stays qualifying")
  eq(after_blocked.tasks["T-20261114-m004"].status, "qualifying", "the second duplicate stays qualifying")
  local first_quarantine = after_blocked.tasks["T-20261114-m003"].quarantine
  eq(type(first_quarantine), "table", "a blocked task carries a quarantine marker")
  eq(first_quarantine and first_quarantine.reason, "analysis_blocked", "the quarantine names its reason")
  eq(first_quarantine and first_quarantine.rules[1], "duplicate_title", "the quarantine names the rules")
  eq(type(first_quarantine and first_quarantine.findings), "table", "the quarantine carries the findings")
  eq(first_quarantine and first_quarantine.findings[1].severity, "blocking", "the quarantined finding is blocking")
  eq(first_quarantine and first_quarantine.since, "2026-11-14T00:01:00Z", "the quarantine records when it started")

  -- gate: a mixed batch moves only the clean task --------------------------

  local mixed_root = maki.fs.joinpath(base, "mixed")

  state.create(mixed_root, {
    id = "T-20261114-n001",
    title = "Blocked task",
    files = { "src/blocked.lua" },
    checks = { "make test" },
    status = "qualifying",
    depends_on = { "T-20261114-ffff" },
  })
  state.create(mixed_root, {
    id = "T-20261114-n002",
    title = "Clean task",
    files = { "src/clean.lua" },
    checks = { "make test" },
    status = "qualifying",
  })

  local mixed = analyze.gate(state, mixed_root, { intention = "mixed batch", now = "2026-11-14T00:02:00Z" })
  eq(mixed and mixed.ok, true, "a mixed batch is a completed analysis")
  eq(mixed and mixed.verdict, "blocked", "a mixed batch keeps the analysis verdict blocked")
  eq(mixed and #mixed.tasks, 1, "a mixed batch moves exactly one task")
  eq(mixed and mixed.tasks[1], "T-20261114-n002", "the clean task moves to ready")
  eq(mixed and mixed.quarantined[1], "T-20261114-n001", "the blocked task is quarantined")
  eq(mixed and mixed.quarantined[2], nil, "only the blocked task is quarantined")
  local mixed_missing = find_rule(mixed, "missing_dependency")
  eq(mixed_missing and mixed_missing.severity, "blocking", "the mixed batch reports missing_dependency")
  eq(mixed and mixed.blocked["T-20261114-n001"] ~= nil, true, "the blocked map names the blocked task")
  eq(mixed and mixed.blocked["T-20261114-n001"].reason, "analysis_blocked", "the blocked map carries the reason")
  eq(mixed and mixed.blocked["T-20261114-n001"].rules[1], "missing_dependency", "the blocked map carries the rules")
  eq(mixed and mixed.blocked["T-20261114-n001"].findings[1].tasks[1], "T-20261114-n001",
    "the blocked map keeps the finding and its task")
  eq(mixed and mixed.blocked["T-20261114-n002"], nil, "the clean task is not in the blocked map")

  local mixed_after = state.load(mixed_root)
  eq(mixed_after.tasks["T-20261114-n001"].status, "qualifying", "the blocked task stays qualifying")
  eq(mixed_after.tasks["T-20261114-n002"].status, "ready", "the clean task is ready")
  local mixed_quarantine = mixed_after.tasks["T-20261114-n001"].quarantine
  eq(type(mixed_quarantine), "table", "the blocked task carries a quarantine marker")
  eq(mixed_quarantine and mixed_quarantine.rules[1], "missing_dependency", "the mixed quarantine names the rule")
  eq(mixed_quarantine and mixed_quarantine.findings[1].rule, "missing_dependency", "the mixed quarantine carries the finding")

  local mixed_report_text = maki.fs.read(maki.fs.joinpath(mixed_root, "analysis.json"))
  local mixed_report_ok, mixed_report = pcall(maki.json.decode, mixed_report_text)
  eq(mixed_report_ok, true, "the mixed gate writes analysis.json")
  eq(mixed_report and mixed_report.verdict, "blocked", "the mixed analysis.json keeps its verdict")
  eq(type(mixed_report and mixed_report.findings), "table", "the mixed analysis.json keeps its findings")

  -- gate: an unattributable blocking finding quarantines the whole batch ---

  local unattributable_root = maki.fs.joinpath(base, "unattributable")

  state.create(unattributable_root, {
    id = "T-20261114-p001",
    title = "First clean",
    files = { "src/p1.lua" },
    checks = { "make test" },
    status = "qualifying",
  })
  state.create(unattributable_root, {
    id = "T-20261114-p002",
    title = "Second clean",
    files = { "src/p2.lua" },
    checks = { "make test" },
    status = "qualifying",
  })

  -- A batch-level finding names no task: it cannot be pinned on one sheet, so
  -- it sets aside every task of the analysed batch and moves none.
  local batch_runner = function()
    return {
      ok = true,
      text = '{"findings":[{"severity":"blocking","rule":"contradiction","message":"the batch contradicts itself","tasks":[]}]}',
    }
  end
  local unattributable = analyze.gate(state, unattributable_root, {
    intention = "unattributable",
    runner = batch_runner,
    session_opts = session_opts,
    now = "2026-11-14T00:03:00Z",
  })
  eq(unattributable ~= nil, true, "the unattributable gate returns a result, not an error")
  eq(unattributable and unattributable.ok, true, "the unattributable analysis is ok")
  eq(unattributable and #unattributable.tasks, 0, "the unattributable batch moves nothing")
  eq(unattributable and #unattributable.quarantined, 2, "the unattributable batch quarantines every task")
  eq(unattributable and unattributable.quarantined[1], "T-20261114-p001", "the first task is quarantined (sorted)")
  eq(unattributable and unattributable.quarantined[2], "T-20261114-p002", "the second task is quarantined (sorted)")
  eq(unattributable and unattributable.blocked["T-20261114-p002"].rules[1], "contradiction",
    "the batch-level rule reaches every task")

  local unattributable_after = state.load(unattributable_root)
  eq(unattributable_after.tasks["T-20261114-p001"].status, "qualifying", "the first task stays qualifying")
  eq(unattributable_after.tasks["T-20261114-p002"].status, "qualifying", "the second task stays qualifying")
  eq(type(unattributable_after.tasks["T-20261114-p001"].quarantine), "table", "the first task is marked")
  eq(type(unattributable_after.tasks["T-20261114-p002"].quarantine), "table", "the second task is marked")

  -- gate: a both-lists contradiction reaches quarantine --------------------

  -- The acceptance names the file but says nothing certain about whether it
  -- may change, so the analyzer must not guess: it blocks and the quarantine
  -- marker carries the new rule.
  local both_root = maki.fs.joinpath(base, "both-lists")
  state.create(both_root, {
    id = "T-20261114-s001",
    title = "Contradictory sheet",
    files = { "src/s1.lua", "src/s2.lua" },
    unchanged_files = { "src/s2.lua" },
    checks = { "make test" },
    acceptance = { "src/s2.lua keeps its current contract" },
    status = "qualifying",
  })

  local both_gate = analyze.gate(state, both_root, {
    intention = "both lists",
    now = "2026-11-14T00:06:00Z",
  })
  eq(both_gate and both_gate.ok, true, "the contradiction analysis is a completed gate")
  eq(both_gate and both_gate.verdict, "blocked", "the contradiction blocks the verdict")
  eq(both_gate and both_gate.quarantined[1], "T-20261114-s001",
    "the contradictory task is quarantined")
  eq(both_gate and both_gate.blocked["T-20261114-s001"].rules[1], "file_in_both_lists",
    "the blocked map names file_in_both_lists")
  eq(both_gate and #both_gate.relocated, 0,
    "an ambiguous acceptance relocates nothing")

  local both_after = state.load(both_root)
  eq(type(both_after.tasks["T-20261114-s001"].quarantine), "table",
    "the contradictory task carries a quarantine marker")
  eq(both_after.tasks["T-20261114-s001"].quarantine.rules[1], "file_in_both_lists",
    "the quarantine marker names file_in_both_lists")

  -- The journal is the durable proof: the field event that wrote the marker
  -- names the rule, so a freeze is never silent.
  local both_journal_text = maki.fs.read(maki.fs.joinpath(both_root, "state.jsonl"))
  local journal_names_rule = false
  for line in tostring(both_journal_text):gmatch("[^\n]+") do
    local decoded_ok, event = pcall(maki.json.decode, line)
    if decoded_ok and type(event) == "table" and event.kind == "field"
      and type(event.fields) == "table" and type(event.fields.quarantine) == "table" then
      for _, rule in ipairs(event.fields.quarantine.rules or {}) do
        if rule == "file_in_both_lists" then
          journal_names_rule = true
        end
      end
    end
  end
  eq(journal_names_rule, true, "the quarantine journal names file_in_both_lists")

  -- gate: an unambiguous contradiction is relocated automatically ----------

  -- The acceptance explicitly says the path is unchanged, so the gate moves
  -- it from files to unchanged_files instead of blocking, and logs both lists.
  local auto_root = maki.fs.joinpath(base, "both-lists-auto")
  state.create(auto_root, {
    id = "T-20261114-s002",
    title = "Self-contradictory but decidable",
    files = { "src/s3.lua", "tests/s3_test.lua" },
    unchanged_files = { "tests/s3_test.lua" },
    checks = { "make test" },
    acceptance = { "tests/s3_test.lua is unchanged and stays green" },
    status = "qualifying",
  })

  local auto_gate = analyze.gate(state, auto_root, {
    intention = "auto relocate",
    now = "2026-11-14T00:07:00Z",
  })
  eq(auto_gate and #auto_gate.relocated, 1, "the unambiguous contradiction is relocated")
  eq(auto_gate and auto_gate.relocated[1].id, "T-20261114-s002", "the relocation names the task")
  eq(auto_gate and auto_gate.relocated[1].files[1], "tests/s3_test.lua", "the relocation names the moved path")
  eq(find_rule(auto_gate, "file_in_both_lists"), nil, "the relocated contradiction no longer blocks")
  eq(auto_gate and auto_gate.verdict, "ok", "the relocated task analyzes cleanly")
  eq(auto_gate and auto_gate.tasks[1], "T-20261114-s002", "the relocated task moves to ready")

  local auto_after = state.load(auto_root)
  local auto_task = auto_after.tasks["T-20261114-s002"]
  eq(table.concat(auto_task.files, ","), "src/s3.lua", "the moved path leaves files")
  eq(table.concat(auto_task.unchanged_files, ","), "tests/s3_test.lua", "the moved path stays in unchanged_files")

  local auto_journal_text = maki.fs.read(maki.fs.joinpath(auto_root, "state.jsonl"))
  local relocation_events = 0
  for line in tostring(auto_journal_text):gmatch("[^\n]+") do
    local decoded_ok, event = pcall(maki.json.decode, line)
    if decoded_ok and type(event) == "table" and event.kind == "field"
      and type(event.fields) == "table" then
      if type(event.fields.files) == "table" and type(event.fields.unchanged_files) == "table" then
        relocation_events = relocation_events + 1
        eq(table.concat(event.fields.files, ","), "src/s3.lua",
          "the journal field event names the new files list")
        eq(table.concat(event.fields.unchanged_files, ","), "tests/s3_test.lua",
          "the journal field event names the new unchanged_files list")
      end
    end
  end
  eq(relocation_events, 1, "the relocation is journaled once as a field event naming both lists")

  -- A second pass over the same (now ready) task is idempotent: no overlap
  -- remains, so nothing is moved and no new relocation event is written.
  local auto_again = analyze.gate(state, auto_root, {
    intention = "auto relocate",
    tasks = { auto_task },
  })
  eq(auto_again and #auto_again.relocated, 0, "a second pass relocates nothing")
  local auto_journal_again = maki.fs.read(maki.fs.joinpath(auto_root, "state.jsonl"))
  local relocation_events_again = 0
  for line in tostring(auto_journal_again):gmatch("[^\n]+") do
    local decoded_ok, event = pcall(maki.json.decode, line)
    if decoded_ok and type(event) == "table" and event.kind == "field"
      and type(event.fields) == "table"
      and type(event.fields.files) == "table"
      and type(event.fields.unchanged_files) == "table" then
      relocation_events_again = relocation_events_again + 1
    end
  end
  eq(relocation_events_again, relocation_events, "the second pass journals no new relocation")

  -- The acceptance must name the exact path: a line that only shares the
  -- basename (`tests/s3.lua`) or the path as a prefix (`src/a.lua.bak`) must
  -- not decide the contradiction. It stays ambiguous and blocks.
  local near_root = maki.fs.joinpath(base, "both-lists-near-path")
  state.create(near_root, {
    id = "T-20261114-s003",
    title = "Ambiguous near-path acceptance",
    files = { "src/s3.lua", "src/a.lua" },
    unchanged_files = { "src/a.lua" },
    checks = { "make test" },
    -- Neither line names `src/a.lua` as a whole token: the first only shares
    -- its basename, the second carries the path as a prefix.
    acceptance = {
      "tests/a.lua is unchanged and stays green",
      "src/a.lua.bak is unchanged",
    },
    status = "qualifying",
  })

  local near_gate = analyze.gate(state, near_root, {
    intention = "near path",
    now = "2026-11-14T00:08:00Z",
  })
  eq(near_gate and #near_gate.relocated, 0,
    "an acceptance naming only a sibling or a prefixed path relocates nothing")
  eq(find_rule(near_gate, "file_in_both_lists") ~= nil, true,
    "the near-path contradiction stays blocking rather than being silently relocated")
  eq(near_gate and near_gate.blocked["T-20261114-s003"] ~= nil, true,
    "the near-path task is quarantined, not moved")

  -- gate: a may_change contradiction is never relocated --------------------

  do
  -- The acceptance says the path is unchanged, but the sheet also declares it
  -- as a may_change repercussion. Moving it to unchanged_files would silently
  -- drop a declared permission, so the gate keeps it where it is and the
  -- explicit file_in_both_lists finding blocks the task.
  local may_root = maki.fs.joinpath(base, "may-change-relocate")
  state.create(may_root, {
    id = "T-20261114-s004",
    title = "Repercussion declared as untouched",
    files = { "src/s4.lua", "tests/s4_test.lua" },
    may_change = { "tests/s4_test.lua" },
    unchanged_files = { "tests/s4_test.lua" },
    checks = { "make test" },
    acceptance = { "tests/s4_test.lua is unchanged and stays green" },
    status = "qualifying",
  })

  local may_gate = analyze.gate(state, may_root, {
    intention = "may change relocate",
    now = "2026-11-14T00:09:00Z",
  })
  eq(may_gate and #may_gate.relocated, 0,
    "a may_change path involved in a contradiction is never relocated")
  eq(find_rule(may_gate, "file_in_both_lists") ~= nil, true,
    "the may_change contradiction stays an explicit blocking finding")
  local may_after = state.load(may_root)
  eq(table.concat(may_after.tasks["T-20261114-s004"].files, ","),
    "src/s4.lua,tests/s4_test.lua",
    "the may_change path stays in files")
  eq(table.concat(may_after.tasks["T-20261114-s004"].may_change, ","),
    "tests/s4_test.lua",
    "the may_change path stays in may_change")
  end

  -- gate: the fingerprint cache -------------------------------------------

  local cache_root = maki.fs.joinpath(base, "cache")
  local cache_tasks_dir = maki.fs.joinpath(cache_root, "tasks")
  maki.fs.mkdir(cache_tasks_dir, { parents = true })
  maki.fs.write(maki.fs.joinpath(cache_tasks_dir, "T-20261114-q001.md"), "# First sheet\n")

  state.create(cache_root, {
    id = "T-20261114-q001",
    title = "Cached first",
    files = { "src/q1.lua" },
    checks = { "make test" },
    status = "qualifying",
  })
  state.create(cache_root, {
    id = "T-20261114-q002",
    title = "Cached second",
    files = { "src/q2.lua" },
    checks = { "make test" },
    status = "qualifying",
  })

  local cache_calls = 0
  local cache_runner = function()
    cache_calls = cache_calls + 1
    return {
      ok = true,
      text = '{"findings":[{"severity":"blocking","rule":"ordering","message":"the pair must land together","tasks":["T-20261114-q001","T-20261114-q002"]}]}',
    }
  end

  local cache_first = analyze.gate(state, cache_root, {
    intention = "cache",
    runner = cache_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
    now = "2026-11-14T00:04:00Z",
  })
  eq(cache_calls, 1, "the first gate calls the semantic runner")
  eq(cache_first and cache_first.cached, false, "the first gate is a cache miss")
  eq(cache_first and #cache_first.tasks, 0, "the blocked pair moves nothing")
  eq(cache_first and cache_first.quarantined[1], "T-20261114-q001", "the blocking finding quarantines q001")
  eq(cache_first and cache_first.quarantined[2], "T-20261114-q002", "the blocking finding quarantines q002")

  local cache_second = analyze.gate(state, cache_root, {
    intention = "cache",
    runner = cache_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
    now = "2026-11-14T00:05:00Z",
  })
  eq(cache_calls, 1, "an unchanged input reuses the cache and never calls the runner")
  eq(cache_second and cache_second.cached, true, "the second gate is a cache hit")
  eq(cache_second and cache_second.verdict, "blocked", "a cache hit keeps the blocked verdict")
  eq(cache_second and cache_second.quarantined[1], "T-20261114-q001", "the cached findings still quarantine q001")
  eq(cache_second and find_rule(cache_second, "ordering") ~= nil, true, "the cached findings are reused")
  local cache_second_report_text = maki.fs.read(maki.fs.joinpath(cache_root, "analysis.json"))
  local cache_second_report_ok, cache_second_report = pcall(maki.json.decode, cache_second_report_text)
  eq(cache_second_report_ok and type(cache_second_report) == "table", true,
    "a cache hit writes analysis.json")
  eq(cache_second_report and cache_second_report.verdict, "blocked",
    "a cache hit keeps the blocked verdict in analysis.json")
  eq(cache_second_report and cache_second_report.findings[1].rule, "ordering",
    "a cache hit keeps the findings in analysis.json")
  local cache_after_second = state.load(cache_root)
  eq(cache_after_second.tasks["T-20261114-q001"].quarantine.since, "2026-11-14T00:04:00Z",
    "a repeated quarantine keeps its original since")

  maki.fs.write(maki.fs.joinpath(cache_tasks_dir, "T-20261114-q001.md"), "# First sheet, edited\n")
  analyze.gate(state, cache_root, {
    intention = "cache",
    runner = cache_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
  })
  eq(cache_calls, 2, "changing a sheet invalidates the cache")

  state.set_fields(cache_root, "T-20261114-q002", { depends_on = { "T-20261114-q001" } })
  analyze.gate(state, cache_root, {
    intention = "cache",
    runner = cache_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
  })
  eq(cache_calls, 3, "changing a dependency invalidates the cache")

  -- `acceptance` feeds `undeclared_file_dependency`, so a change there must
  -- invalidate the cache too: otherwise analysis.json would replay a rule that
  -- no longer holds (or miss a new one).
  state.set_fields(cache_root, "T-20261114-q002", { acceptance = { "q1 is merged" } })
  analyze.gate(state, cache_root, {
    intention = "cache",
    runner = cache_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
  })
  eq(cache_calls, 4, "changing acceptance invalidates the cache")

  -- `unchanged_files` feeds `file_in_both_lists`, so an entry that contradicts
  -- `files` must miss the cache: replaying a stale clean finding list would
  -- hide the contradiction forever. Here q002 gains its own changed path in
  -- `unchanged_files`, which no other fingerprint row reflects.
  state.set_fields(cache_root, "T-20261114-q002", { unchanged_files = { "src/q2.lua" } })
  local cache_both = analyze.gate(state, cache_root, {
    intention = "cache",
    runner = cache_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
  })
  eq(cache_calls, 5, "changing unchanged_files invalidates the cache")
  eq(cache_both and find_rule(cache_both, "file_in_both_lists") ~= nil, true,
    "the contradictions introduced by unchanged_files are reported after the cache miss")

  -- `may_change` feeds `file_in_both_lists` too: a sheet that gains or alters
  -- it must miss the cache, or the findings list would never reflect it. q002
  -- gains its changed path in `may_change` while it is still in
  -- `unchanged_files`, so the new miss must report the contradiction.
  state.set_fields(cache_root, "T-20261114-q002", { may_change = { "src/q2.lua" } })
  local cache_may = analyze.gate(state, cache_root, {
    intention = "cache",
    runner = cache_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
  })
  eq(cache_calls, 6, "changing may_change invalidates the cache")
  eq(cache_may and find_rule(cache_may, "file_in_both_lists") ~= nil, true,
    "the contradiction introduced by may_change is reported after the cache miss")

  -- Clear the injected contradictions so the later clean re-analysis sees a
  -- genuinely clean q002. This is a state write, not a gate call, so the
  -- runner-call count is untouched.
  state.set_fields(cache_root, "T-20261114-q002", { unchanged_files = {}, may_change = {} })

  -- Edit the finding the cache stores: the signature no longer matches, so the
  -- gate cannot trust the cache and asks the analyst again.
  local cache_file = maki.fs.joinpath(cache_root, "analysis-cache.json")
  local cache_text = maki.fs.read(cache_file)
  local cache_ok, cache_payload = pcall(maki.json.decode, cache_text)
  eq(cache_ok and type(cache_payload) == "table", true, "the cache file is readable")
  cache_payload.findings[1].message = "the pair perhaps lands together"
  maki.fs.write(cache_file, maki.json.encode(cache_payload))
  analyze.gate(state, cache_root, {
    intention = "cache",
    runner = cache_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
  })
  eq(cache_calls, 7, "changing a finding invalidates the cache")

  -- A malformed cache (a findings entry that is not a table, as a hand-edited
  -- or half-written file can produce) is a cache miss, never a crash: the gate
  -- must still reach its quarantine/dispatch step.
  local malformed_text = maki.fs.read(cache_file)
  local malformed_ok, malformed_payload = pcall(maki.json.decode, malformed_text)
  eq(malformed_ok and type(malformed_payload) == "table", true, "the cache file is readable again")
  malformed_payload.findings[1] = 42
  maki.fs.write(cache_file, maki.json.encode(malformed_payload))
  local malformed = analyze.gate(state, cache_root, {
    intention = "cache",
    runner = cache_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
  })
  eq(cache_calls, 8, "a malformed cache entry is a miss and retries the analyst")
  eq(malformed and malformed.cached, false, "a malformed cache is not served")

  -- A re-analysis that finds the quarantined tasks clean lifts the markers and
  -- moves them to ready without a new submit. The sheet changes, so the cache
  -- is invalidated and the analyst gets a fresh say.
  maki.fs.write(maki.fs.joinpath(cache_tasks_dir, "T-20261114-q001.md"), "# First sheet, fixed\n")
  local clean_runner = function()
    cache_calls = cache_calls + 1
    return { ok = true, text = '{"findings":[]}' }
  end
  local reopened = analyze.gate(state, cache_root, {
    intention = "cache",
    runner = clean_runner,
    session_opts = session_opts,
    tasks_dir = cache_tasks_dir,
  })
  eq(reopened and reopened.ok, true, "the clean re-analysis is ok")
  eq(reopened and reopened.quarantined[1], nil, "the clean re-analysis quarantines nothing")
  eq(reopened and #reopened.tasks, 2, "the clean re-analysis moves both tasks")
  local reopened_after = state.load(cache_root)
  eq(reopened_after.tasks["T-20261114-q001"].status, "ready", "the formerly blocked task moves to ready")
  eq(reopened_after.tasks["T-20261114-q001"].quarantine, nil, "the quarantine marker is cleared")
  eq(reopened_after.tasks["T-20261114-q002"].quarantine, nil, "the second marker is cleared")

  -- A failed semantic run is never cached: the next pass retries the analyst
  -- instead of replaying the synthesised `semantic_failed` finding forever.
  local retry_root = maki.fs.joinpath(base, "semantic-retry")
  state.create(retry_root, {
    id = "T-20261114-r001",
    title = "Retried task",
    files = { "src/r1.lua" },
    checks = { "make test" },
    status = "qualifying",
  })
  local retry_calls = 0
  local flaky_runner = function()
    retry_calls = retry_calls + 1
    if retry_calls == 1 then
      return { ok = false, error = "analyst timed out" }
    end
    return { ok = true, text = '{"findings":[]}' }
  end

  local retry_first = analyze.gate(state, retry_root, {
    intention = "retry",
    runner = flaky_runner,
    session_opts = session_opts,
  })
  eq(retry_calls, 1, "the first gate asks the analyst")
  eq(retry_first and find_rule(retry_first, "semantic_failed") ~= nil, true,
    "a failed analyst is a blocking semantic_failed finding")
  eq(retry_first and retry_first.quarantined[1], "T-20261114-r001",
    "the failed analyst quarantines the task")

  local retry_second = analyze.gate(state, retry_root, {
    intention = "retry",
    runner = flaky_runner,
    session_opts = session_opts,
  })
  eq(retry_calls, 2, "an unchanged input after a semantic failure still retries the analyst")
  eq(retry_second and retry_second.cached, false, "a failed semantic run is not served from the cache")
  eq(retry_second and retry_second.quarantined[1], nil, "the retried pass quarantines nothing")
  eq(retry_second and retry_second.tasks[1], "T-20261114-r001", "the retried pass moves the task to ready")
  local retry_after = state.load(retry_root)
  eq(retry_after.tasks["T-20261114-r001"].quarantine, nil, "the retried pass clears the marker")

  -- gate: a ready task with an unresolved dependency is re-analyzed --------

  -- A task created straight in ready never went through the gate. If its
  -- depends_on names nothing the state knows, it is ready-but-never-
  -- dispatchable: the gate must notice it, report it and pull it back.
  local gate_root = maki.fs.joinpath(base, "state-gate")
  local created_n001 = state.create(gate_root, {
    id = "T-20261114-n001",
    title = "Add search",
    files = { "src/search.lua" },
    checks = { "make test" },
    depends_on = { "T1" },
    status = "ready",
  })
  eq(type(created_n001), "table", "a ready task with a phantom dependency is created")
  state.create(gate_root, {
    id = "T-20261114-n002",
    title = "Add filters",
    files = { "src/filters.lua" },
    checks = { "make test" },
    depends_on = { "T-20261114-n001" },
    status = "ready",
  })

  -- No task is qualifying: a gate that returned early would hide the defect
  -- forever. It must select the unresolved ready task instead.
  local demotion_gate = analyze.gate(state, gate_root, {
    intention = "re-analyze ready tasks",
    now = "2026-11-14T00:02:00Z",
  })
  eq(demotion_gate and demotion_gate.ok, true, "a completed analysis is ok even when it demotes")
  eq(demotion_gate and demotion_gate.verdict, "blocked", "the demoting gate verdict is blocked")
  eq(demotion_gate and #demotion_gate.tasks, 0, "a blocked gate promotes nothing")
  eq(demotion_gate and #demotion_gate.demoted, 1, "the gate lists exactly the demoted task")
  eq(demotion_gate and demotion_gate.demoted[1], "T-20261114-n001", "the demoted task is the unresolved one")
  local demoted_finding = find_rule(demotion_gate, "missing_dependency")
  eq(demoted_finding and demoted_finding.severity, "blocking", "the demoted task carries a blocking missing_dependency")
  eq(demoted_finding and demoted_finding.tasks[1], "T-20261114-n001", "the finding names the demoted task")
  has(demoted_finding and demoted_finding.message or "", "T1", "the finding names the phantom dependency")
  eq(count_rule(demotion_gate, "missing_dependency"), 1, "a ready task whose dependencies resolve is not re-analyzed")

  local after_demotion = state.load(gate_root)
  eq(after_demotion.tasks["T-20261114-n001"].status, "qualifying", "the unresolved ready task goes back to qualifying")
  eq(after_demotion.tasks["T-20261114-n001"].phase, "analyze", "the demotion carries the analyze phase")
  -- A demotion is a status move, not a failure: the reason is journaled on the
  -- status event and named by the finding in analysis.json, never written into
  -- failure_reason (a non-failure move must not invent a failure cause).
  eq(after_demotion.tasks["T-20261114-n001"].failure_reason, nil,
    "a demotion is not recorded as a failure")
  eq(after_demotion.tasks["T-20261114-n002"].status, "ready", "a ready task whose dependency is known stays ready")

  local demotion_report_text = maki.fs.read(maki.fs.joinpath(gate_root, "analysis.json"))
  eq(type(demotion_report_text), "string", "the demoting gate writes analysis.json")
  local demotion_report_ok, demotion_report = pcall(maki.json.decode, demotion_report_text)
  eq(demotion_report_ok, true, "the demoting analysis.json decodes")
  eq(find_rule(demotion_report, "missing_dependency") ~= nil, true, "the missing_dependency finding lands in analysis.json")
  eq(demotion_report and demotion_report.verdict, "blocked", "analysis.json records the demoting verdict")

  -- Now the unresolved task is qualifying: a still-blocking gate must not
  -- promote it, and must not demote it twice.
  local still_blocked = analyze.gate(state, gate_root, { intention = "re-analyze ready tasks" })
  eq(still_blocked and still_blocked.ok, true, "the now-qualifying task still blocks the verdict")
  eq(still_blocked and #still_blocked.tasks, 0, "a blocking gate promotes no qualifying task")
  eq(still_blocked and #still_blocked.demoted, 0, "a qualifying task is not demoted again")
  eq(state.load(gate_root).tasks["T-20261114-n001"].status, "qualifying", "the blocked task stays qualifying")
end
