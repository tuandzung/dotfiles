from __future__ import annotations

import argparse
import sys
from typing import Any

from binary_installer import binaries_installer, cleanup
from os_installer import os_packages_installer
from shell_installer import shell_installer

import state
from logger import logger
from utils import get_os_info, load_all_tools

def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="main.py")
    parser.add_argument(
        "--update",
        action="store_true",
        help="Also check floating-version binary tools for a new release",
    )
    args = parser.parse_args(argv[1:])

    all_tools = [tool for tool in load_all_tools() if tool]

    state_path = state.state_path()
    states = state.load(state_path, all_tools)
    state.save(state_path, states)
    changed = {tool["name"] for tool in state.pending(states, all_tools)}
    tools = state.pending(states, all_tools, update=args.update)
    logger.info(f"{len(tools)} of {len(all_tools)} tools to check or install ({state_path})")

    def on_installed(tool: Any, version: str | None = None) -> None:
        state.record(state_path, states, tool, version)

    tools_os = [tool for tool in tools if tool.get("method") == "os"]
    tools_bin = [tool for tool in tools if tool.get("method") == "binary"]
    tools_shell = [tool for tool in tools if tool.get("method") == "shell"]

    os_info = get_os_info()
    logger.info(f"Detected OS: {os_info.get('name')}")
    detected_os = os_info.get("shortCode")

    os_packages_installer(detected_os, tools_os, on_installed)
    failed = binaries_installer(tools_bin, on_installed=on_installed, install_state=states)
    shell_installer(tools_shell, on_installed)

    cleanup()
    # A failed tool whose entry changed must fail the run, so chezmoi retries the script;
    # one pending only for --update is just a warning.
    if blocking := [name for name in failed if name in changed]:
        logger.error(f"Not installed, will retry on the next run: {', '.join(blocking)}")
        return 1
    if failed:
        logger.warning(f"Could not check or update: {', '.join(failed)}")
    logger.info("All tools downloaded and installed.")
    return 0

def cli() -> None:
    raise SystemExit(main(sys.argv))

if __name__ == "__main__":
    cli()
