"""
Remember which tool entries installed, so a re-run skips the unchanged ones.

The state maps each tool name to the sha256 of its rendered entry. Delete the
file to reinstall everything, or one key to reinstall one tool.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any

Tool = dict[str, Any]


def state_path() -> Path:
    base = os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state"
    return Path(base) / "pkg_installer" / "state.json"


def entry_hash(tool: Tool) -> str:
    return hashlib.sha256(json.dumps(tool, sort_keys=True).encode()).hexdigest()


def load(path: Path, tools: list[Tool]) -> dict[str, str]:
    """Read the recorded hashes, dropping tools no longer in the list."""
    try:
        recorded = json.loads(path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        # ponytail: a missing or torn file means one full run, not an error
        recorded = {}
    names = {tool["name"] for tool in tools}
    return {name: digest for name, digest in recorded.items() if name in names}


def pending(hashes: dict[str, str], tools: list[Tool]) -> list[Tool]:
    """Return the tools whose entry changed since they last installed."""
    return [tool for tool in tools if hashes.get(tool["name"]) != entry_hash(tool)]


def save(path: Path, hashes: dict[str, str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(hashes, indent=2, sort_keys=True) + "\n")
    tmp.replace(path)


def record(path: Path, hashes: dict[str, str], tool: Tool) -> None:
    hashes[tool["name"]] = entry_hash(tool)
    save(path, hashes)
