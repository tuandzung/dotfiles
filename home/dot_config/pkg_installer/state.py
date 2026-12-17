"""
Remember which tool entries installed, so a re-run skips the unchanged ones.

The install state maps each tool name to {"entry": sha256 of its rendered tool
entry, "version": release tag}. Binary installs record the version, so a floating
version can be compared with the latest release. Delete the file to reinstall
everything, or one key to reinstall one tool.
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


def is_floating(tool: Tool) -> bool:
    """Tell whether a tool entry is a binary with a floating version."""
    if tool.get("method") != "binary":
        return False
    source = tool.get("github") or tool.get("gitlab")
    return bool(source) and source.get("version") in (None, "latest")


def load(path: Path, tools: list[Tool]) -> dict[str, dict[str, str]]:
    """
    Read the install state, dropping tools no longer in the list.

    A bare hash string is the old shape: an entry with no version recorded.
    """
    try:
        recorded = json.loads(path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        # ponytail: a missing or torn file means one full run, not an error
        recorded = {}
    names = {tool["name"] for tool in tools}
    return {
        name: {"entry": value} if isinstance(value, str) else value
        for name, value in recorded.items()
        if name in names and isinstance(value, str | dict)
    }


def pending(states: dict[str, dict[str, str]], tools: list[Tool], *, update: bool = False) -> list[Tool]:
    """
    Return the tools whose entry changed since they last installed.

    In update mode every floating-version binary tool is pending too, so the
    installer can compare its latest release tag with the recorded version.
    """
    return [
        tool
        for tool in tools
        if states.get(tool["name"], {}).get("entry") != entry_hash(tool) or (update and is_floating(tool))
    ]


def save(path: Path, states: dict[str, dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(states, indent=2, sort_keys=True) + "\n")
    tmp.replace(path)


def record(path: Path, states: dict[str, dict[str, str]], tool: Tool, version: str | None = None) -> None:
    states[tool["name"]] = {"entry": entry_hash(tool)} | ({"version": version} if version else {})
    save(path, states)
