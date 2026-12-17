from __future__ import annotations

import importlib
import sys
from types import ModuleType
from typing import TYPE_CHECKING

import pytest

import executable_binary_installer
import executable_os_installer
import executable_shell_installer
import state

if TYPE_CHECKING:
    from pathlib import Path

FLOATING = {"name": "fd", "method": "binary", "github": {"repo": "o/fd", "release_asset": "fd"}}
PINNED = {
    "name": "bat",
    "method": "binary",
    "github": {"repo": "o/bat", "release_asset": "bat", "version": "1"},
}
OS_TOOL = {"name": "git", "method": "os"}
SHELL_TOOL = {"name": "mise", "method": "shell"}
TOOLS = [FLOATING, PINNED, OS_TOOL, SHELL_TOOL]


@pytest.fixture
def run_main(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """Run main.main with every tool unchanged; return what each installer received."""
    for alias, module in (
        ("binary_installer", executable_binary_installer),
        ("os_installer", executable_os_installer),
        ("shell_installer", executable_shell_installer),
    ):
        monkeypatch.setitem(sys.modules, alias, module)
    sys.modules.pop("executable_main", None)
    main: ModuleType = importlib.import_module("executable_main")

    path = tmp_path / "state.json"
    states = state.load(path, TOOLS)
    for t in TOOLS:
        state.record(path, states, t, "v1")

    got: dict[str, object] = {}
    monkeypatch.setattr(main, "load_all_tools", lambda: TOOLS)
    monkeypatch.setattr(main, "get_os_info", lambda: {"name": "x", "shortCode": "x"})
    monkeypatch.setattr(main, "cleanup", lambda: None)
    monkeypatch.setattr(main.state, "state_path", lambda: path)
    monkeypatch.setattr(main, "os_packages_installer", lambda _os, tools, _cb: got.update(os=tools))
    monkeypatch.setattr(main, "shell_installer", lambda tools, _cb: got.update(shell=tools))

    def fake_binaries(tools: list, *, on_installed: object, install_state: object) -> None:
        got.update(bin=tools, install_state=install_state)

    monkeypatch.setattr(main, "binaries_installer", fake_binaries)

    def run(*args: str) -> dict[str, object]:
        assert main.main(["main.py", *args]) == 0
        return got

    yield run, path
    sys.modules.pop("executable_main", None)


def test_update_passes_only_floating_binaries(run_main) -> None:
    run, path = run_main

    got = run("--update")

    assert got["bin"] == [FLOATING]
    assert got["os"] == []
    assert got["shell"] == []
    assert got["install_state"] == state.load(path, TOOLS)


def test_plain_run_skips_unchanged_floating_binary(run_main) -> None:
    run, path = run_main

    got = run()

    assert got["bin"] == []
    assert got["install_state"] == state.load(path, TOOLS)
