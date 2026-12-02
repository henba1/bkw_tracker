#!/usr/bin/env python3
"""Update key=value pairs in a shell env file, preserving comments and order."""

from __future__ import annotations

import sys
from pathlib import Path


def set_env_values(path: Path, updates: dict[str, str]) -> None:
    pending = dict(updates)
    lines = path.read_text().splitlines() if path.exists() else []
    output: list[str] = []

    for line in lines:
        stripped = line.strip()
        if stripped and not stripped.startswith("#") and "=" in line:
            key, _ = line.split("=", 1)
            if key in pending:
                output.append(f"{key}={pending.pop(key)}")
                continue
        output.append(line)

    for key, value in pending.items():
        output.append(f"{key}={value}")

    path.write_text("\n".join(output) + "\n")


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: write_env.py <env-file> KEY=VALUE [KEY=VALUE ...]", file=sys.stderr)
        return 1

    path = Path(sys.argv[1])
    updates: dict[str, str] = {}
    for arg in sys.argv[2:]:
        key, value = arg.split("=", 1)
        updates[key] = value

    if not path.exists():
        print(f"file not found: {path}", file=sys.stderr)
        return 1

    set_env_values(path, updates)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
