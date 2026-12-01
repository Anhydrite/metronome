-- The diff-size bound: a change nobody can read is refused, not reviewed.
--
-- `review.diff_size_findings` is the gate; the loop decides on it before any
-- model turn, so a task that produced 10 000 lines gets "split the task", never
-- a reviewer that skims it and approves.

return function()
  local review = load_module("review")

  local function diff(changed_lines)
    local out = { "--- a/x", "+++ b/x", "@@ -1 +1 @@" }
    for i = 1, changed_lines do
      out[#out + 1] = "+line " .. i
    end
    return table.concat(out, "\n")
  end

  -- Off by default: a project that names no bound keeps the previous behaviour.
  eq(#review.diff_size_findings(diff(5000), 0), 0, "0 disables the bound")
  eq(#review.diff_size_findings(diff(5000), nil), 0, "no bound means no finding")

  -- Under the bound passes, over the bound is one blocking finding.
  eq(#review.diff_size_findings(diff(10), 100), 0, "a small change passes")
  local findings = review.diff_size_findings(diff(101), 100)
  eq(#findings, 1, "one finding past the bound")
  eq(findings[1].severity, "blocking", "the finding is blocking")
  eq(findings[1].rule, "diff_too_large", "the rule is typed")
  eq(findings[1].changed_lines, 101, "the finding counts the changed lines")
  eq(findings[1].max_diff_lines, 100, "the finding names the bound")
  has(findings[1].message, "101", "the message states the size")
  has(findings[1].message, "100", "the message states the bound")
  has(findings[1].message, "split the task", "the message carries the remedy")

  -- The file headers and the context are not changes: a diff with a long
  -- context and a small change must not trip a bound about the change.
  local context = { "--- a/x", "+++ b/x", "@@ -1 +1 @@" }
  for i = 1, 500 do
    context[#context + 1] = " context " .. i
  end
  context[#context + 1] = "+one added line"
  eq(#review.diff_size_findings(table.concat(context, "\n"), 10), 0,
    "context and file headers do not count as change")

  -- A deletion counts exactly like an addition: a task that deletes a module is
  -- a task that has to be reviewable.
  local removed = { "--- a/x", "+++ b/x", "@@ -1 +1 @@" }
  for i = 1, 50 do
    removed[#removed + 1] = "-gone " .. i
  end
  eq(review.diff_size_findings(table.concat(removed, "\n"), 10)[1].changed_lines, 50,
    "removed lines count as change")

  eq(#review.diff_size_findings(nil, 10), 0, "no diff means no finding")
end
