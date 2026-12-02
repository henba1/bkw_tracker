#!/usr/bin/env python3
"""Collapse the duplicate logger-online entity left behind by the unique_id rename.

The logger-online binary sensor was published as `<inverter>_logger_status` before
the topic-profile rework and as `<inverter>_device_status` after it. Home Assistant
treats a changed unique_id as a brand new entity, so upgrading leaves two registry
entries: the orphaned original holding the clean entity_id, and the live one pushed
to a `_2` suffix. The dashboard references the clean id, so it reads the orphan.

This drops the orphan and moves the live entity onto the freed entity_id.

Home Assistant must be stopped — it writes the registry from memory and would
overwrite the edit on shutdown.

Usage:
    scripts/migrate_logger_entity_id.py [--dry-run]
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
from datetime import datetime
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


def stack_env() -> dict[str, str]:
    values: dict[str, str] = {}
    env_file = REPO_ROOT / "stack.env"
    if not env_file.is_file():
        return values
    for line in env_file.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip()
    return values


def slugify(manufacturer: str, model: str) -> str:
    mfg = "".join(c for c in manufacturer.lower().replace(" ", "_") if c.isalnum() or c == "_")
    mdl = "".join(c for c in model.lower().replace(" ", "_").replace("-", "_") if c.isalnum() or c == "_")
    return f"{mfg}_{mdl}"


def container_running(name: str) -> bool:
    result = subprocess.run(
        ["docker", "ps", "--format", "{{.Names}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    return name in result.stdout.split()


def resolve_ha_config(env: dict[str, str]) -> Path:
    configured = env.get("HA_CONFIG", "")
    if configured and Path(configured).is_dir():
        return Path(configured)

    container = env.get("HA_CONTAINER", "homeassistant")
    result = subprocess.run(
        [
            "docker",
            "inspect",
            container,
            "--format",
            '{{range .Mounts}}{{if eq .Destination "/config"}}{{.Source}}{{end}}{{end}}',
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    path = Path(result.stdout.strip())
    if not path.is_dir():
        raise SystemExit(f"Could not resolve HA config dir for container {container}")
    return path


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true", help="report what would change, write nothing")
    args = parser.parse_args()

    env = stack_env()
    inverter_id = env.get("INVERTER_ID", "sun300g3")
    slug = env.get("HA_ENTITY_SLUG") or slugify(
        env.get("HA_INVERTER_MANUFACTURER", "Solar"),
        env.get("HA_INVERTER_MODEL", "Inverter"),
    )
    container = env.get("HA_CONTAINER", "homeassistant")

    orphan_uid = f"{inverter_id}_logger_status"
    live_uid = f"{inverter_id}_device_status"
    target_entity_id = f"binary_sensor.{slug}_solar_logger_online"

    if not args.dry_run and container_running(container):
        raise SystemExit(f"Stop {container} first — a running HA overwrites the registry on shutdown.")

    registry = resolve_ha_config(env) / ".storage" / "core.entity_registry"
    data = json.loads(registry.read_text(encoding="utf-8"))
    entities = data["data"]["entities"]

    orphan = next((e for e in entities if e.get("unique_id") == orphan_uid), None)
    live = next((e for e in entities if e.get("unique_id") == live_uid), None)

    if live is None:
        raise SystemExit(f"No entity with unique_id {live_uid} — nothing to migrate.")
    if orphan is None and live["entity_id"] == target_entity_id:
        print(f"Already migrated: {target_entity_id} ({live_uid})")
        return 0

    if orphan is not None:
        print(f"remove  {orphan['entity_id']}  (unique_id {orphan_uid}, no longer published)")
    if live["entity_id"] != target_entity_id:
        print(f"rename  {live['entity_id']} -> {target_entity_id}  (unique_id {live_uid})")

    if args.dry_run:
        print("\n--dry-run: no changes written")
        return 0

    backup = registry.with_name(f"core.entity_registry.bak.{datetime.now():%Y%m%d%H%M%S}")
    shutil.copy2(registry, backup)
    print(f"backup  {backup}")

    if orphan is not None:
        entities.remove(orphan)
    live["entity_id"] = target_entity_id

    registry.write_text(json.dumps(data, indent=2), encoding="utf-8")
    print(f"wrote   {registry}")
    print(f"\nStart Home Assistant: docker start {container}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
