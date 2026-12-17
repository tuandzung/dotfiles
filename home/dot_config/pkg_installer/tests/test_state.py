from __future__ import annotations

from typing import TYPE_CHECKING

import state

if TYPE_CHECKING:
    from pathlib import Path


def test_only_new_or_changed_entries_are_pending(tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    fd = {"name": "fd", "method": "binary", "github": {"version": "latest"}}
    bat = {"name": "bat", "method": "os"}

    hashes = state.load(path, [fd, bat])
    assert state.pending(hashes, [fd, bat]) == [fd, bat]

    state.record(path, hashes, fd)
    state.record(path, hashes, bat)
    changed_bat = {"name": "bat", "method": "os", "is_essential": True}

    hashes = state.load(path, [fd, changed_bat])
    assert state.pending(hashes, [fd, changed_bat]) == [changed_bat]


def test_removed_entries_are_dropped(tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    fd = {"name": "fd"}
    hashes = state.load(path, [fd])
    state.record(path, hashes, fd)
    state.record(path, hashes, {"name": "gone"})

    assert state.load(path, [fd]) == {"fd": {"entry": state.entry_hash(fd)}}


def test_torn_state_file_means_full_run(tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    path.write_text('{"fd": ')

    assert state.load(path, [{"name": "fd"}]) == {}


def test_version_round_trips(tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    fd = {"name": "fd"}
    states = state.load(path, [fd])
    state.record(path, states, fd, "v10.0")

    assert state.load(path, [fd]) == {"fd": {"entry": state.entry_hash(fd), "version": "v10.0"}}


def test_bare_hash_is_migrated_without_version(tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    path.write_text('{"fd": "abc"}')

    assert state.load(path, [{"name": "fd"}]) == {"fd": {"entry": "abc"}}


def test_update_makes_only_floating_binaries_pending(tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    floating = {"name": "fd", "method": "binary", "github": {"repo": "a/fd"}}
    latest = {"name": "gl", "method": "binary", "gitlab": {"repo": "a/gl", "version": "latest"}}
    pinned = {"name": "bat", "method": "binary", "github": {"repo": "a/bat", "version": "1.0"}}
    os_tool = {"name": "git", "method": "os"}
    shell = {"name": "mise", "method": "shell"}
    tools = [floating, latest, pinned, os_tool, shell]
    states = state.load(path, tools)
    for tool in tools:
        state.record(path, states, tool, "v1")

    assert state.pending(states, tools) == []
    assert state.pending(states, tools, update=True) == [floating, latest]

    changed = {**pinned, "is_essential": True}
    assert state.pending(states, [changed, os_tool]) == [changed]


def test_malformed_values_are_dropped(tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    path.write_text('{"fd": null, "bat": 3, "rg": ["x"], "ok": {"entry": "abc"}}')
    tools = [{"name": n} for n in ("fd", "bat", "rg", "ok")]

    states = state.load(path, tools)

    assert states == {"ok": {"entry": "abc"}}
    assert state.pending(states, tools) == tools
