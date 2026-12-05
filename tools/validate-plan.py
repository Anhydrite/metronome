#!/usr/bin/env python3
"""Validate one task-plan JSON file against schemas/plan.schema.json.

The schema governs the closed definition-only shape. This tool also enforces
relationships between entries: unique task ids, known acyclic dependencies,
non-empty file/check lists, and disjoint file scopes. Live state belongs to
state.jsonl, never to this plan.

Usage:
    tools/validate-plan.py <plan.json>

Exit 0 when valid, 1 when invalid, 2 on a usage error.
"""

import json
import sys
from pathlib import Path

try:
    import jsonschema
except ModuleNotFoundError:
    print("error: jsonschema not installed", file=sys.stderr)
    sys.exit(2)

ROOT = Path(__file__).resolve().parent.parent
PLAN_SCHEMA = ROOT / "schemas" / "plan.schema.json"


def fail(msg: str) -> None:
    print(msg, file=sys.stderr)


def dependency_cycle(tasks: list[dict], known_ids: set[str]) -> list[str] | None:
    """Return one dependency cycle as a closed path, or None for an acyclic graph."""
    graph = {
        task["id"]: [dep for dep in task["depends_on"] if dep in known_ids]
        for task in tasks
    }
    state: dict[str, int] = {}
    path: list[str] = []

    def visit(task_id: str) -> list[str] | None:
        state[task_id] = 1
        path.append(task_id)
        for dependency in graph[task_id]:
            if state.get(dependency) == 1:
                start = path.index(dependency)
                return path[start:] + [dependency]
            if state.get(dependency, 0) == 0:
                cycle = visit(dependency)
                if cycle is not None:
                    return cycle
        path.pop()
        state[task_id] = 2
        return None

    for task_id in graph:
        if state.get(task_id, 0) == 0:
            cycle = visit(task_id)
            if cycle is not None:
                return cycle
    return None


def plan_errors(plan: dict) -> list[str]:
    """Return path-specific errors for the relationships the schema cannot express."""
    errors: list[str] = []
    tasks = plan["tasks"]
    first_seen: dict[str, int] = {}
    known_ids = {task["id"] for task in tasks}

    for index, task in enumerate(tasks):
        task_id = task["id"]
        if task_id in first_seen:
            errors.append(
                f"tasks.{index}.id: duplicate task id {task_id!r}; "
                f"first declared at tasks.{first_seen[task_id]}.id"
            )
        else:
            first_seen[task_id] = index

        if not task["title"]:
            errors.append(f"tasks.{index}.title: empty title for task {task_id}")
        if not task["files"]:
            errors.append(f"tasks.{index}.files: task {task_id} has no files")
        if not task["checks"]:
            errors.append(f"tasks.{index}.checks: task {task_id} has no checks")

        for left, right in (
            ("files", "may_change"),
            ("files", "unchanged_files"),
            ("may_change", "unchanged_files"),
        ):
            for path in sorted(set(task[left]) & set(task[right])):
                errors.append(
                    f"tasks.{index}.{right}: path {path!r} is also listed in "
                    f"tasks.{index}.{left} for task {task_id}"
                )

        for dependency_index, dependency in enumerate(task["depends_on"]):
            if dependency not in known_ids:
                errors.append(
                    f"tasks.{index}.depends_on.{dependency_index}: dependency "
                    f"{dependency!r} names no task in this plan"
                )

    cycle = dependency_cycle(tasks, known_ids)
    if cycle is not None:
        errors.append(
            f"tasks.{first_seen[cycle[0]]}.depends_on: dependency cycle: "
            + " -> ".join(cycle)
        )

    return errors


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2

    plan_path = Path(sys.argv[1])
    if not plan_path.is_file():
        fail(f"invalid plan JSON: missing file {plan_path}")
        return 1

    try:
        plan = json.loads(plan_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as e:
        fail(f"invalid plan JSON: {e}")
        return 1

    schema = json.loads(PLAN_SCHEMA.read_text(encoding="utf-8"))
    validator = jsonschema.Draft7Validator(schema)

    errors = sorted(validator.iter_errors(plan), key=lambda e: list(e.absolute_path))
    if errors:
        for err in errors:
            where = ".".join(str(p) for p in err.absolute_path) or "<root>"
            fail(f"{where}: {err.message}")
        return 1

    semantic_errors = plan_errors(plan)
    if semantic_errors:
        for error in semantic_errors:
            fail(error)
        return 1

    print("ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
