#!/usr/bin/env python3
"""Structural lint for the Metronome tree.

Lua has no compiler to lean on, so the layer that must stay deterministic is
this file: the checks below are the ones a human reviewer would otherwise repeat
by hand, and repeating them is exactly what a reviewer forgets.

Five contracts, each enforced rather than described:

1. No two tracked files are byte-identical. Duplicated prose drifts, and both
   copies then claim to be the rule. The single declared exception is listed in
   DECLARED_IDENTICAL with the reason it exists.
2. A declared pair *stays* byte-identical. The exception above is a contract,
   not a licence: if the two copies diverge, the run fails.
3. Comment ratchet. `--` narration is an escape hatch for an agent: it looks
   like a rule, it is not enforceable, and it goes stale. The count can only go
   down, never up.
4. Size ratchet. A module over its recorded size is a context tax on every
   agent that must touch it. Existing sizes are frozen; a file may shrink, and
   a new file may not be born large.
5. Criteria table. `docs/agent-trust-criteria.md` is parsed: every criterion
   cites paths that must exist and a status that means one.

`--report` prints the current numbers in the exact shape to paste back into the
ratchets, so a deliberate change is a reviewable edit to this file and nothing
else.

Usage:
  tools/lint-structure.py [--root DIR] [--report] [--help]
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import sys
from pathlib import Path

# --- Ratchets ----------------------------------------------------------------
# Frozen so the tree can only improve. Refresh on purpose, with --report.

# +23: the four commands a human drives by hand (ask, answer, review, deploy),
# the question they carry into the board, and the repository framing a role.
COMMENT_LINES_MAX = 3190

FILE_LINES_MAX = {
    "maki/lua/metronome/analyze.lua": 1776,
    "maki/lua/metronome/checks.lua": 1530,
    "maki/lua/metronome/converge.lua": 936,
    "maki/lua/metronome/deploy.lua": 1260,
    "maki/lua/metronome/git.lua": 2498,
    "maki/lua/metronome/merge.lua": 1550,
    "maki/lua/metronome/pipeline.lua": 1264,
    "maki/lua/metronome/qualify.lua": 2179,
    # Listed rather than left under the bulk ceiling: the annex read path the
    # engine needs pushed it past 800, and a file that crossed a limit deserves
    # its own number, not a quieter neighbourhood.
    "maki/lua/metronome/state.lua": 864,
    "maki/lua/metronome/recover.lua": 1048,
    "maki/lua/metronome/review.lua": 1586,
    # +35: the engine's convergence verdict has to be turned into the failure the
    # task policy reads. This file is what p1pe shrinks; the ratchet comes down
    # with it, not before.
    "maki/lua/metronome/runtime.lua": 1248,
    "maki/lua/metronome/ui/panel.lua": 964,
    "maki/lua/metronome/ui/render.lua": 1239,
}

# Any file absent from FILE_LINES_MAX must stay below this.
UNLISTED_FILE_LINES_MAX = 800

# Pairs that must stay one document under two paths: the maki convention
# (AGENTS.md) and the plugin's own system prompt. A symlink is the intended
# shape; two copies that happen to match are accepted but not preferred, and
# any drift fails (check 2).
DECLARED_IDENTICAL = [("AGENTS.md", "system-prompt.md")]

# A duplicate is worth failing only when both copies carry real prose.
DUPLICATE_MIN_LINES = 20
MAX_SCAN_BYTES = 512 * 1024
# Build output is not source: `cargo build --release` writes a second copy of the
# same files under engine/target, and a linter that judges them judges the
# compiler, not the tree.
SKIP_DIRS = {".git", "node_modules", "__pycache__", ".mypy_cache", "target"}


def fail(msg: str) -> None:
    print(f"FAIL: {msg}")


def ok(label: str) -> None:
    print(f"ok[{label}]")


def text_files(root: Path) -> list[Path]:
    """Every readable text file under root, in a stable order."""
    found: list[Path] = []
    for path in sorted(root.rglob("*")):
        if not path.is_file() or path.is_symlink():
            continue
        if any(part in SKIP_DIRS for part in path.relative_to(root).parts):
            continue
        try:
            if path.stat().st_size > MAX_SCAN_BYTES:
                continue
            blob = path.read_bytes()
        except OSError:
            continue
        if b"\0" in blob:
            continue
        found.append(path)
    return found


def lua_files(root: Path) -> list[Path]:
    return [
        p
        for p in text_files(root)
        if p.suffix == ".lua" and p.relative_to(root).parts[0] == "maki"
    ]


def count_comment_lines(paths: list[Path]) -> int:
    total = 0
    for path in paths:
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            if line.lstrip().startswith("--"):
                total += 1
    return total


def check_duplicates(root: Path, files: list[Path]) -> bool:
    declared = {frozenset(pair) for pair in DECLARED_IDENTICAL}
    by_digest: dict[str, list[Path]] = {}
    for path in files:
        rel_lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        if len([line for line in rel_lines if line.strip()]) < DUPLICATE_MIN_LINES:
            continue
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        by_digest.setdefault(digest, []).append(path)

    healthy = True
    for group in by_digest.values():
        if len(group) < 2:
            continue
        rels = {str(p.relative_to(root)) for p in group}
        if frozenset(rels) in declared and len(rels) == 2:
            continue
        healthy = False
        fail(
            "identical files: "
            + ", ".join(sorted(rels))
            + " — keep one copy, or declare the pair in DECLARED_IDENTICAL"
        )
    if healthy:
        ok("duplicates")
    return healthy


CRITERIA_DOC = "docs/agent-trust-criteria.md"
CRITERIA_STATUSES = {"enforced", "partial", "gap"}


def check_criteria(root: Path) -> bool:
    """Every criterion cites a path that exists, and a status that means one.

    The criteria table is the one place where prose is allowed to describe the
    work: it earns that by being parsed. A row that cites a file nobody wrote is
    a wish, and a wish is exactly what an agent will treat as satisfied.
    """
    doc = root / CRITERIA_DOC
    if not doc.is_file():
        return True  # partial fixture tree
    healthy = True
    seen_ids = set()
    for number, line in enumerate(
        doc.read_text(encoding="utf-8", errors="replace").splitlines(), start=1
    ):
        if not line.startswith("| C"):
            continue
        cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
        if len(cells) < 4:
            healthy = False
            fail(f"{CRITERIA_DOC}:{number}: a criterion row needs 4 cells")
            continue
        cid, _, enforced_by, status = cells[0], cells[1], cells[2], cells[3]
        if cid in seen_ids:
            healthy = False
            fail(f"{CRITERIA_DOC}:{number}: duplicate criterion id {cid}")
        seen_ids.add(cid)
        if status not in CRITERIA_STATUSES:
            healthy = False
            fail(
                f"{CRITERIA_DOC}:{number}: {cid} has status '{status}', "
                f"expected one of {sorted(CRITERIA_STATUSES)}"
            )
        paths = re.findall(r"`([^`]+)`", enforced_by)
        if not paths:
            healthy = False
            fail(f"{CRITERIA_DOC}:{number}: {cid} cites no enforced-by path")
        for cited in paths:
            if (root / cited).exists():
                continue
            healthy = False
            fail(
                f"{CRITERIA_DOC}:{number}: {cid} cites '{cited}', "
                "which does not exist — a criterion without a mechanism is a wish"
            )
    if healthy:
        ok("criteria")
    return healthy


def check_declared_identical(root: Path) -> bool:
    healthy = True
    for left, right in DECLARED_IDENTICAL:
        a, b = root / left, root / right
        if not b.is_file():
            continue  # partial fixture tree
        if a.is_symlink():
            target = os.readlink(a)
            if Path(os.path.normpath(root / target)) != Path(os.path.normpath(b)):
                healthy = False
                fail(f"declared pair: {left} points at {target}, expected {right}")
            continue
        if not a.is_file() or a.read_bytes() != b.read_bytes():
            healthy = False
            fail(
                f"declared pair drifted: {left} != {right} "
                f"(make {left} a symlink to {right} instead of a second copy)"
            )
    if healthy:
        ok("declared-pair")
    return healthy


def check_comment_ratchet(root: Path) -> bool:
    files = lua_files(root)
    if not files:
        return True  # partial fixture tree
    total = count_comment_lines(files)
    if total > COMMENT_LINES_MAX:
        fail(
            f"comment ratchet: {total} comment lines in maki/lua, "
            f"max {COMMENT_LINES_MAX} (+{total - COMMENT_LINES_MAX})"
        )
        return False
    ok("comments")
    return True


def check_size_ratchet(root: Path) -> bool:
    healthy = True
    for path in lua_files(root):
        rel = str(path.relative_to(root))
        lines = len(path.read_text(encoding="utf-8", errors="replace").splitlines())
        ceiling = FILE_LINES_MAX.get(rel, UNLISTED_FILE_LINES_MAX)
        if lines > ceiling:
            healthy = False
            fail(f"size ratchet: {rel} has {lines} lines, max {ceiling}")
    if healthy:
        ok("sizes")
    return healthy


def report(root: Path) -> None:
    files = lua_files(root)
    print(f"COMMENT_LINES_MAX = {count_comment_lines(files)}")
    print("")
    print("FILE_LINES_MAX = {")
    for path in files:
        rel = str(path.relative_to(root))
        lines = len(path.read_text(encoding="utf-8", errors="replace").splitlines())
        if lines >= UNLISTED_FILE_LINES_MAX:
            print(f'    "{rel}": {lines},')
    print("}")
    print("")
    groups: dict[str, list[str]] = {}
    for path in text_files(root):
        if len([l for l in path.read_text(encoding="utf-8", errors="replace").splitlines() if l.strip()]) < DUPLICATE_MIN_LINES:
            continue
        groups.setdefault(hashlib.sha256(path.read_bytes()).hexdigest(), []).append(
            str(path.relative_to(root))
        )
    print("DECLARED_IDENTICAL = [")
    for rels in groups.values():
        if len(rels) > 1:
            pair = ", ".join(f'"{rel}"' for rel in sorted(rels))
            print(f"    ({pair}),")
    for left, right in DECLARED_IDENTICAL:
        if (root / left).is_symlink():
            print(f'    ("{left}", "{right}"),  # symlink')
    print("]")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Structural lint: duplicates, declared pairs, comment and size ratchets."
    )
    parser.add_argument(
        "--root",
        default=str(Path(__file__).resolve().parent.parent),
        help="tree to lint (default: this repository)",
    )
    parser.add_argument(
        "--report",
        action="store_true",
        help="print the current ratchet values instead of checking",
    )
    args = parser.parse_args()

    root = Path(args.root)
    if not root.is_dir():
        print(f"error: no such directory: {root}", file=sys.stderr)
        return 2

    if args.report:
        report(root)
        return 0

    results = [
        check_duplicates(root, text_files(root)),
        check_declared_identical(root),
        check_criteria(root),
        check_comment_ratchet(root),
        check_size_ratchet(root),
    ]
    print("")
    if not all(results):
        print("FAIL: structural lint found problems", file=sys.stderr)
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
