from __future__ import annotations

from pathlib import Path
from typing import TYPE_CHECKING

import utils

if TYPE_CHECKING:
    import pytest


def test_load_all_tools_drops_empty_entries(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    config = tmp_path / ".config" / "pkg_installer"
    config.mkdir(parents=True)
    # A tool template that renders nothing on this OS leaves a null entry.
    (config / "tools.yaml").write_text("- name: fd\n  method: binary\n-\n- name: bat\n  method: binary\n")
    monkeypatch.setattr(Path, "home", lambda: tmp_path)

    assert [tool["name"] for tool in utils.load_all_tools()] == ["fd", "bat"]
