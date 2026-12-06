#!/usr/bin/env python3
"""Judge a task plan against the plan schema.

The plan is the contract an agent reads before it touches anything, so the
example the documentation points at must satisfy the schema the engine enforces:
a contract and its example that drift apart are two contracts.

Usage:
  tools/validate-plan.py [PLAN] [--schema PATH] [--help]
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

DEFAULT_PLAN = "engine/examples/plan.json"
DEFAULT_SCHEMA = "schemas/plan.schema.json"


def main() -> int:
    parser = argparse.ArgumentParser(description="Judge a task plan against the plan schema.")
    parser.add_argument("plan", nargs="?", default=DEFAULT_PLAN)
    parser.add_argument("--schema", default=DEFAULT_SCHEMA)
    args = parser.parse_args()

    try:
        import jsonschema
    except ImportError:
        print("error: jsonschema is not installed", file=sys.stderr)
        return 2

    root = Path(__file__).resolve().parent.parent
    plan_path = root / args.plan
    schema_path = root / args.schema
    for path in (plan_path, schema_path):
        if not path.is_file():
            print(f"error: {path} is missing", file=sys.stderr)
            return 1

    schema = json.loads(schema_path.read_text(encoding="utf-8"))
    plan = json.loads(plan_path.read_text(encoding="utf-8"))
    try:
        jsonschema.Draft202012Validator(schema).validate(plan)
    except jsonschema.ValidationError as err:
        where = "/".join(str(part) for part in err.absolute_path) or "(root)"
        print(f"error: {args.plan}: {where}: {err.message}", file=sys.stderr)
        return 1
    print(f"ok: {args.plan} satisfies {args.schema}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
