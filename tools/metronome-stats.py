#!/usr/bin/env python3
"""Delivery metrics from the Metronome journal.

C16 of docs/agent-trust-criteria.md: the quality of the output is measured, not
felt. The journal is append-only and already the source of truth, so the metrics
are a projection of it — nothing here asks a model anything.

What it reports, all derived from events that actually exist:

- tasks by status, and the terminal split (delivered / failed / abandoned);
- why tasks failed: the reason of every transition to `failed`;
- rescues: a task that entered `running` again after a `failed` (the pipeline's
  own retry, which is the human-saving mechanism worth counting);
- review rounds: transitions into `review` beyond the first, per task;
- cycle time: median wall clock from `task_created` to the last transition,
  over delivered tasks only;
- pull requests: tasks that carry a PR number.

Usage:
  tools/metronome-stats.py --root DIR      # DIR holds state.jsonl
  tools/metronome-stats.py --root DIR --json
"""

from __future__ import annotations

import argparse
import json
import statistics
import sys
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path

TERMINAL_DELIVERED = {"merged", "deployed"}


def parse_time(value):
    if not isinstance(value, str) or not value:
        return None
    text = value.replace("Z", "+00:00")
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed


def replay(journal_path: Path):
    """Return (tasks, kinds, bad_lines) from an append-only journal.

    A torn line is counted and skipped: a crash mid-append must not make the
    report unreadable, exactly like the pipeline's own replay.
    """
    tasks: dict[str, dict] = {}
    kinds: Counter = Counter()
    rescues: Counter = Counter()
    reasons: Counter = Counter()
    review_rounds: Counter = Counter()
    bad = 0

    for line in journal_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            bad += 1
            continue
        if not isinstance(event, dict):
            bad += 1
            continue
        kind = str(event.get("kind") or "")
        kinds[kind] += 1
        task_id = event.get("task_id")
        if not isinstance(task_id, str) or not task_id:
            continue
        task = tasks.setdefault(task_id, {"id": task_id, "status": None, "created": None, "last": None, "pr": None})
        at = parse_time(event.get("at"))
        if at is not None:
            if task["created"] is None or at < task["created"]:
                task["created"] = at
            if task["last"] is None or at > task["last"]:
                task["last"] = at
        if kind == "task_created":
            task["created"] = at or task["created"]
        if kind == "status" or "status" in event:
            status = event.get("status")
            if isinstance(status, str) and status:
                previous = task["status"]
                if status == "running" and previous == "failed":
                    rescues[task_id] += 1
                if status == "failed":
                    reasons[str(event.get("reason") or "unstated")] += 1
                if status == "review" and previous == "review":
                    review_rounds[task_id] += 1
                task["status"] = status
        fields = event.get("fields")
        if isinstance(fields, dict):
            pr = fields.get("pr")
            if isinstance(pr, dict) and pr.get("number"):
                task["pr"] = pr.get("number")
    return tasks, kinds, bad, rescues, reasons, review_rounds


def compute(tasks, bad, rescues, reasons, review_rounds):
    statuses = Counter((task["status"] or "unknown") for task in tasks.values())
    delivered = [task for task in tasks.values() if task["status"] in TERMINAL_DELIVERED]
    durations = [
        (task["last"] - task["created"]).total_seconds()
        for task in delivered
        if task["created"] and task["last"] and task["last"] >= task["created"]
    ]
    return {
        "tasks": len(tasks),
        "by_status": dict(sorted(statuses.items())),
        "delivered": len(delivered),
        "failed": statuses.get("failed", 0),
        "rescued_tasks": len(rescues),
        "rescue_attempts": sum(rescues.values()),
        "pulled_requests": sum(1 for task in tasks.values() if task["pr"]),
        "reviews_beyond_first_round": sum(review_rounds.values()),
        "median_cycle_seconds": int(statistics.median(durations)) if durations else None,
        "failure_reasons": dict(reasons.most_common(10)),
        "unreadable_journal_lines": bad,
    }


def render(report):
    lines = [
        "Metronome delivery report",
        f"  tasks:            {report['tasks']}",
        f"  delivered:        {report['delivered']} (merged or deployed)",
        f"  failed:           {report['failed']}",
        f"  pull requests:    {report['pulled_requests']}",
        f"  rescued:          {report['rescued_tasks']} task(s), {report['rescue_attempts']} attempt(s)",
        f"  review rounds:    {report['reviews_beyond_first_round']} beyond the first",
    ]
    if report["median_cycle_seconds"] is not None:
        lines.append(f"  median cycle:     {report['median_cycle_seconds']}s (delivered tasks)")
    if report["by_status"]:
        lines.append("  by status:")
        for status, count in report["by_status"].items():
            lines.append(f"    {status}: {count}")
    if report["failure_reasons"]:
        lines.append("  failure reasons:")
        for reason, count in report["failure_reasons"].items():
            lines.append(f"    {count}x {reason}")
    if report["unreadable_journal_lines"]:
        lines.append(f"  unreadable lines: {report['unreadable_journal_lines']}")
    return "\n".join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Delivery metrics from the Metronome journal.")
    parser.add_argument("--root", required=True, help="directory holding state.jsonl")
    parser.add_argument("--json", action="store_true", help="print JSON instead of text")
    args = parser.parse_args(argv)

    journal = Path(args.root) / "state.jsonl"
    if not journal.is_file():
        print(f"error: no journal at {journal}", file=sys.stderr)
        return 2

    tasks, _kinds, bad, rescues, reasons, review_rounds = replay(journal)
    report = compute(tasks, bad, rescues, reasons, review_rounds)
    print(json.dumps(report, indent=2) if args.json else render(report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
