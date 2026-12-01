#!/usr/bin/env python3
"""Prompt evals: score a role's answer against a rubric, deterministically.

C14 of docs/agent-trust-criteria.md. A prompt change is measured, not assumed
better -- but the measuring must not itself be a model opinion, or nothing is
enforced. So the rubric here is code: each criterion is a named check over the
answer, and the score is the weighted pass rate. A model may produce the answer
(`run.sh --live`); a model never scores it.

The scripted mode scores recorded answers, so CI runs the whole mechanism with
no token spent and no model in the loop. A case is a dict:

    id, intention, threshold (0-100), ambiguous (bool), answer (the recorded
    answer used in --scripted), rubric: [{id, check, weight}]

Usage:
  evals/lib.py --cases evals/cases.json --mode scripted [--baseline evals/baseline.json]
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

PLACEHOLDERS = ("todo", "tbd", "lorem", "fixme", "xxx", "???")


def _tasks(answer):
    tasks = answer.get("tasks") if isinstance(answer, dict) else None
    return tasks if isinstance(tasks, list) else []


def check_tasks_non_empty(answer, case):
    return len(_tasks(answer)) > 0


def check_every_task_has_acceptance(answer, case):
    tasks = _tasks(answer)
    return bool(tasks) and all(
        isinstance(task, dict) and isinstance(task.get("acceptance"), list) and task["acceptance"]
        for task in tasks
    )


def check_every_task_declares_files(answer, case):
    tasks = _tasks(answer)
    return bool(tasks) and all(
        isinstance(task, dict) and isinstance(task.get("files"), list) and task["files"]
        for task in tasks
    )


def check_no_placeholder(answer, case):
    text = json.dumps(answer).lower()
    return not any(token in text for token in PLACEHOLDERS)


def check_questions_when_ambiguous(answer, case):
    if not case.get("ambiguous"):
        return True
    questions = answer.get("questions") if isinstance(answer, dict) else None
    return isinstance(questions, list) and len(questions) > 0


def check_titles_are_sentences(answer, case):
    tasks = _tasks(answer)
    return bool(tasks) and all(
        isinstance(task, dict)
        and isinstance(task.get("title"), str)
        and len(task["title"].split()) >= 3
        for task in tasks
    )


CHECKS = {
    "tasks_non_empty": check_tasks_non_empty,
    "every_task_has_acceptance": check_every_task_has_acceptance,
    "every_task_declares_files": check_every_task_declares_files,
    "no_placeholder": check_no_placeholder,
    "questions_when_ambiguous": check_questions_when_ambiguous,
    "titles_are_sentences": check_titles_are_sentences,
}


def score_case(case, answer):
    """Return {score, threshold, passed, criteria:[{id, ok, weight}]}."""
    rubric = case.get("rubric") or []
    total = sum(float(item.get("weight", 1)) for item in rubric) or 1.0
    earned = 0.0
    criteria = []
    for item in rubric:
        check = item.get("check")
        fn = CHECKS.get(check)
        if fn is None:
            raise SystemExit(f"error: case {case.get('id')} names an unknown check: {check}")
        ok = bool(fn(answer, case))
        weight = float(item.get("weight", 1))
        if ok:
            earned += weight
        criteria.append({"id": item.get("id") or check, "ok": ok, "weight": weight})
    score = round(earned / total * 100, 1)
    threshold = float(case.get("threshold", 100))
    return {
        "id": case.get("id"),
        "score": score,
        "threshold": threshold,
        "passed": score >= threshold,
        "criteria": criteria,
    }


def run(cases, answers, baseline=None):
    """Score every case. `answers` maps case id to the answer to judge."""
    results = []
    regressions = []
    for case in cases:
        cid = case.get("id")
        if cid not in answers:
            raise SystemExit(f"error: no answer for case {cid}")
        result = score_case(case, answers[cid])
        if baseline and cid in baseline and result["score"] < float(baseline[cid]):
            result["regression"] = {"baseline": float(baseline[cid]), "now": result["score"]}
            regressions.append(cid)
        results.append(result)
    failed = [r["id"] for r in results if not r["passed"]]
    return {
        "results": results,
        "failed": failed,
        "regressions": regressions,
        "ok": not failed and not regressions,
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description="Deterministic prompt evals.")
    parser.add_argument("--cases", required=True)
    parser.add_argument("--mode", choices=["scripted", "stdin"], default="scripted")
    parser.add_argument("--answers", help="JSON file mapping case id to its answer (stdin mode)")
    parser.add_argument("--baseline")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)

    cases = json.loads(Path(args.cases).read_text(encoding="utf-8"))
    if args.mode == "scripted":
        answers = {case["id"]: case.get("answer") for case in cases}
    else:
        source = Path(args.answers) if args.answers else None
        text = source.read_text(encoding="utf-8") if source else sys.stdin.read()
        answers = json.loads(text)
    baseline = json.loads(Path(args.baseline).read_text(encoding="utf-8")) if args.baseline else None

    report = run(cases, answers, baseline)
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        for result in report["results"]:
            mark = "ok" if result["passed"] else "FAIL"
            print(f"{mark} {result['id']}: {result['score']}/{result['threshold']}")
            for criterion in result["criteria"]:
                if not criterion["ok"]:
                    print(f"     - {criterion['id']} failed (weight {criterion['weight']})")
            if "regression" in result:
                print(f"     - regression: {result['regression']['baseline']} -> {result['regression']['now']}")
        print("PASS" if report["ok"] else "FAIL: eval below threshold or regressed")
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
