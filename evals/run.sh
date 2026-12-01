#!/usr/bin/env bash
# Run the prompt evals (C14 of docs/agent-trust-criteria.md).
#
#   evals/run.sh              score the recorded answers (no model, no token, CI)
#   evals/run.sh --live       ask the real qualifier for each case, then score
#   evals/run.sh --live --update-baseline
#
# The scoring is deterministic (evals/lib.py): a model produces the answer, a
# model never judges it. A case whose score is below its threshold, or below its
# recorded baseline, fails the run.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CASES="$ROOT/evals/cases.json"
BASELINE="$ROOT/evals/baseline.json"
LIB="$ROOT/evals/lib.py"
MODE="scripted"

for arg in "$@"; do
  case "$arg" in
    --live) MODE="live" ;;
    --scripted) MODE="scripted" ;;
    --update-baseline) UPDATE=1 ;;
    --help|-h)
      echo "usage: evals/run.sh [--scripted|--live] [--update-baseline]"
      exit 0
      ;;
    *)
      echo "error: unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

if [[ "$MODE" == "scripted" ]]; then
  python3 "$LIB" --cases "$CASES" --baseline "$BASELINE"
  exit $?
fi

command -v maki >/dev/null || {
  echo "error: --live needs maki on PATH; the scripted mode spends no tokens" >&2
  exit 2
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
python3 - "$CASES" "$WORK" <<'PY'
import json, subprocess, sys
from pathlib import Path

cases_path, work = Path(sys.argv[1]), Path(sys.argv[2])
cases = json.loads(cases_path.read_text(encoding="utf-8"))
root = cases_path.parent.parent
system = "\n\n".join(
    (root / "prompts" / name).read_text(encoding="utf-8")
    for name in ("_global.md", "qualifier.md")
)
answers = {}
for case in cases:
    prompt = (
        f"{system}\n\nINTENTION: {case['intention']}\n\n"
        "Answer with one JSON object holding `tasks` (each with title, acceptance, files) "
        "and `questions`. No prose around the JSON."
    )
    done = subprocess.run(
        ["maki", "--print", prompt], capture_output=True, text=True, timeout=300
    )
    text = done.stdout.strip()
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end <= start:
        raise SystemExit(f"error: case {case['id']}: no JSON object in the answer")
    answers[case["id"]] = json.loads(text[start : end + 1])
(work / "answers.json").write_text(json.dumps(answers, indent=2), encoding="utf-8")
if "UPDATE" in __import__("os").environ:
    (root / "evals" / "baseline.json").write_text(json.dumps({}, indent=2), encoding="utf-8")
PY
python3 "$LIB" --cases "$CASES" --mode stdin --answers "$WORK/answers.json" --baseline "$BASELINE"
