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

    assert state.load(path, [fd]) == {"fd": state.entry_hash(fd)}


def test_torn_state_file_means_full_run(tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    path.write_text('{"fd": ')

    assert state.load(path, [{"name": "fd"}]) == {}
