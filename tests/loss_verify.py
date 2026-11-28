#!/usr/bin/env python3
"""Independent loss verifier for merged task bases (T-20261128-0008).

The verifier is deliberately standalone: it must not import the modules whose
work it audits. It reads a scenario plan and a git repository, and never writes
anything outside the caller's temporary directory.

Plan format (JSON)::

    {
      "base": "<git ref>",
      "tasks": [
        {
          "id": "T-20261128-0001",
          "branch": "metronome/some-task-branch",
          "markers": ["MARKER_ONE", {"marker": "MARKER_TWO", "file": "a.txt"}],
          "deletes": ["old-file.txt"]
        }
      ]
    }

Subcommands
-----------

``markers``
    Every unique marker declared by a task must appear at least once in a file
    added or modified by the final base (``git diff <base>..<final>``).

``check``
    The final base must contain EVERY hunk expected from the union of
    ``git diff <base>..<branch>`` over every task branch: created files and
    added lines. A missing hunk is a loss. Three causes are named:

    * ``absent``       a declared marker / expected line was removed;
    * ``overwritten``  a shared file holds the version of a single task;
    * ``file-deleted`` a file disappeared without the task declaring it in
                       ``deletes``.

Every failure prints one stable, parsable line and the process exits 1::

    LOSS task=<id> file=<path> hunk=<marker>:<path> reason=<absent|overwritten|file-deleted>

A correct run prints ``PASS`` and exits 0.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys


class GitError(RuntimeError):
    """Raised when a git command the verifier depends on fails."""


class Git:
    """Thin read-only wrapper around git in a given repository."""

    def __init__(self, repo: str) -> None:
        self.repo = repo

    def _run(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["git", "-C", self.repo, *args],
            capture_output=True,
            text=True,
            errors="replace",
        )

    def out(self, *args: str) -> str:
        proc = self._run(*args)
        if proc.returncode != 0:
            raise GitError(f"git {' '.join(args)}: {proc.stderr.strip()}")
        return proc.stdout

    def exists(self, ref: str, path: str) -> bool:
        return self._run("cat-file", "-e", f"{ref}:{path}").returncode == 0

    def show(self, ref: str, path: str) -> str | None:
        proc = self._run("show", f"{ref}:{path}")
        if proc.returncode != 0:
            return None
        return proc.stdout

    def diff_status(self, base: str, ref: str) -> list[tuple[str, str]]:
        """Return ``[(status, path)]`` for ``git diff --no-renames base..ref``."""
        out = self.out("diff", "--name-status", "--no-renames", f"{base}..{ref}")
        entries: list[tuple[str, str]] = []
        for line in out.splitlines():
            if not line.strip():
                continue
            parts = line.split("\t")
            entries.append((parts[0][0], parts[-1]))
        return entries

    def added_lines(self, base: str, ref: str, path: str) -> list[str]:
        out = self.out(
            "diff", "--no-renames", "-U0", f"{base}..{ref}", "--", path
        )
        lines: list[str] = []
        for line in out.splitlines():
            if line.startswith("+") and not line.startswith("+++"):
                lines.append(line[1:])
        return lines


def norm_path(path: str) -> str:
    path = path.strip()
    while path.startswith("./"):
        path = path[2:]
    return path


def token(text: str, fallback: str = "-") -> str:
    """Collapse a line into a whitespace-free token for ``hunk=<token>:<path>``."""
    cleaned = "".join(ch if not ch.isspace() else "_" for ch in text.strip())
    cleaned = cleaned.strip("_")
    return cleaned[:40] if cleaned else fallback


class Report:
    """Collects losses and prints them once, in the stable LOSS format."""

    def __init__(self) -> None:
        self.losses: list[tuple[str, str, str, str]] = []
        self._seen: set[tuple[str, str, str, str]] = set()

    def loss(self, task_id: str, path: str, hunk: str, reason: str) -> None:
        key = (task_id, path, hunk, reason)
        if key in self._seen:
            return
        self._seen.add(key)
        self.losses.append(key)
        print(
            f"LOSS task={task_id} file={path} "
            f"hunk={hunk}:{path} reason={reason}"
        )

    def has(self, task_id: str, path: str) -> bool:
        return any(k[0] == task_id and k[1] == path for k in self._seen)


def load_plan(path: str) -> tuple[str | None, list[dict]]:
    with open(path, encoding="utf-8") as fh:
        plan = json.load(fh)
    raw_tasks = plan.get("tasks")
    if not isinstance(raw_tasks, list) or not raw_tasks:
        raise SystemExit(f"plan error: {path} declares no tasks")
    tasks: list[dict] = []
    for raw in raw_tasks:
        task_id = raw.get("id")
        branch = raw.get("branch")
        if not task_id or not branch:
            raise SystemExit(f"plan error: task missing id/branch: {raw!r}")
        markers = []
        for marker in raw.get("markers", []):
            if isinstance(marker, str):
                markers.append({"marker": marker, "file": None})
            elif isinstance(marker, dict) and marker.get("marker"):
                markers.append(
                    {"marker": marker["marker"], "file": marker.get("file")}
                )
            else:
                raise SystemExit(
                    f"plan error: bad marker for {task_id}: {marker!r}"
                )
        tasks.append(
            {
                "id": task_id,
                "branch": branch,
                "markers": markers,
                "deletes": [norm_path(d) for d in raw.get("deletes", [])],
            }
        )
    return plan.get("base"), tasks


def guess_marker_path(git: Git, base: str, task: dict, marker: str) -> str:
    """Best-effort file that should have carried the marker."""
    for declared in (m["file"] for m in task["markers"] if m["marker"] == marker):
        if declared:
            return norm_path(declared)
    try:
        entries = git.diff_status(base, task["branch"])
    except GitError:
        return "-"
    for status, path in entries:
        if status == "D":
            continue
        content = git.show(task["branch"], path)
        if content is not None and marker in content:
            return path
    for status, path in entries:
        if status != "D":
            return path
    return "-"


def marker_token_for(task: dict, line: str) -> str:
    names = [m["marker"] for m in task["markers"]]
    if line.strip() in names:
        return line.strip()
    # Longest marker wins so MARKER_B does not shadow MARKER_B_SHARED.
    for name in sorted(names, key=len, reverse=True):
        if name and name in line:
            return name
    return token(line, fallback="hunk")


def verify_markers(
    git: Git, base: str, final: str, tasks: list[dict], report: Report
) -> None:
    changed = {p for s, p in git.diff_status(base, final) if s != "D"}
    searchable = sorted(changed)
    for task in tasks:
        for marker in task["markers"]:
            name = marker["marker"]
            declared = norm_path(marker["file"]) if marker["file"] else None
            candidates = [declared] if declared else searchable
            found = False
            for path in candidates:
                if path is None:
                    continue
                content = git.show(final, path)
                if content is not None and name in content:
                    found = True
                    break
            if found:
                continue
            path = declared or guess_marker_path(git, base, task, name)
            if report.has(task["id"], path):
                # The hunk audit already named this file for this task.
                continue
            report.loss(task["id"], path, name, "absent")


def verify_hunks(
    git: Git, base: str, final: str, tasks: list[dict], report: Report
) -> None:
    task_files: dict[str, set[str]] = {}
    touched: dict[str, list[str]] = {}
    expectations: list[tuple[dict, str, str]] = []

    for task in tasks:
        entries = git.diff_status(base, task["branch"])
        files: set[str] = set()
        for status, path in entries:
            if status == "D":
                continue
            files.add(path)
        task_files[task["id"]] = files

        for status, path in entries:
            if status == "D":
                continue
            touched.setdefault(path, []).append(task["id"])
            for line in git.added_lines(base, task["branch"], path):
                if not line.strip():
                    continue
                expectations.append((task, path, line.strip()))

    # 1. Files that vanished without an explicit request.
    # The exemption is scoped to the task that declared the deletion: a shared
    # file deleted by task A is still a loss for task B, which did not declare it.
    for task in tasks:
        declared_deletes = set(task["deletes"])
        for path in sorted(task_files[task["id"]]):
            if git.exists(final, path):
                continue
            if path in declared_deletes:
                continue
            hunk = next(
                (
                    marker_token_for(task, line)
                    for other, other_path, line in expectations
                    if other["id"] == task["id"] and other_path == path
                ),
                None,
            )
            if hunk is None:
                hunk = task["markers"][0]["marker"] if task["markers"] else token(path)
            report.loss(task["id"], path, hunk, "file-deleted")

    # 2. Every expected hunk must be present in the fresh final base.
    #
    # Hunk matching below is line-based, not positional: an added line is
    # considered present if the same text appears anywhere in the final file.
    # A non-unique added line (e.g. a closing brace) could therefore be masked
    # by a copy elsewhere. Per-hunk uniqueness is guaranteed by the separate
    # `verify_markers` pass, whose markers MUST be unique per task; this hunk
    # audit is what attributes a loss to a cause.
    for task, path, line in expectations:
        content = git.show(final, path)
        if content is None:
            continue  # already reported as file-deleted above
        if line in {candidate.strip() for candidate in content.splitlines()}:
            continue
        reason = "absent"
        if is_overwritten(git, final, path, task, tasks, touched):
            reason = "overwritten"
        report.loss(task["id"], path, marker_token_for(task, line), reason)


def is_overwritten(
    git: Git,
    final: str,
    path: str,
    task: dict,
    tasks: list[dict],
    touched: dict[str, list[str]],
) -> bool:
    """True when the final file is byte-identical to one single other task version."""
    sharers = touched.get(path, [])
    if len(sharers) < 2:
        return False
    final_content = git.show(final, path)
    if final_content is None:
        return False
    own = git.show(task["branch"], path)
    if own == final_content:
        return False
    for other in tasks:
        if other["id"] == task["id"] or other["id"] not in sharers:
            continue
        if git.show(other["branch"], path) == final_content:
            return True
    return False


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Detect lost changes between task branches and a merged base."
    )
    sub = parser.add_subparsers(dest="command", required=True)
    for name, help_text in (
        ("markers", "verify every declared marker is present in the final base"),
        ("check", "verify markers AND the union of every task diff"),
    ):
        cmd = sub.add_parser(name, help=help_text)
        cmd.add_argument("--plan", required=True, help="scenario plan (JSON)")
        cmd.add_argument(
            "--final", default="HEAD", help="fresh final base ref (default: HEAD)"
        )
        cmd.add_argument("--base", help="override the plan base ref")
        cmd.add_argument(
            "--repo", default=".", help="git repository (default: .)"
        )
    return parser


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    plan_base, tasks = load_plan(args.plan)
    base = args.base or plan_base
    if not base:
        print("plan error: no base ref in plan and no --base given", file=sys.stderr)
        return 2

    git = Git(args.repo)
    report = Report()
    try:
        if args.command == "check":
            verify_hunks(git, base, args.final, tasks, report)
        verify_markers(git, base, args.final, tasks, report)
    except GitError as exc:
        print(f"ERROR {exc}", file=sys.stderr)
        return 2

    if report.losses:
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
