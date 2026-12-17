from __future__ import annotations

import argparse
import subprocess
from pathlib import Path
from typing import Any

import yaml

from logger import logger


def run_hook(hook_commands: str | None) -> None:
    """Run a hook by executing the specified commands."""
    if not hook_commands:
        return None

    logger.info("Running hook...")
    subprocess.run(hook_commands, shell=True, check=True)


def handle_version_tags(s: str, version: str) -> str:
    ret_s = s
    if s.find("%1s") != -1:
        ret_s = s.replace("%1s", "v%s") % version
    elif s.find("%s") != -1:
        ret_s = s % version
    return ret_s


def load_all_tools() -> list[dict[str, Any]]:
    with open(f"{Path.home()}/.config/pkg_installer/tools.yaml") as f:
        # A tool template that renders nothing on this OS leaves a null entry.
        return [tool for tool in yaml.safe_load(f) or [] if tool]


def get_os_info() -> dict[str, str]:
    with open(f"{Path.home()}/.config/pkg_installer/os_info.yaml") as f:
        return yaml.safe_load(f) or {}


def tool_arg_parser(argv0: str) -> argparse.ArgumentParser:
    """Build the parser the per-method installers share: -e, -t and a positional tool name."""
    parser = argparse.ArgumentParser(prog=Path(argv0).name)
    parser.add_argument(
        "-e",
        "--essential-only",
        action="store_true",
        help="Install only tools marked as essential",
    )
    parser.add_argument(
        "-t",
        "--tool",
        dest="tool",
        default=None,
        help="Install only one specific tool",
    )
    parser.add_argument("tool_positional", nargs="?", default=None)
    return parser


def select_tools(all_tools: list[Any], method: str, args: argparse.Namespace) -> list[Any]:
    """Tools of `method`, narrowed to the one named on the command line; warns when none match."""
    tools = [tool for tool in all_tools if tool and tool.get("method") == method]
    tool_name = args.tool or args.tool_positional
    if tool_name:
        tools = [tool for tool in tools if tool.get("name") == tool_name]
    if not tools:
        logger.warning(f'No tool with method: "{method}" found with name: "{tool_name or ""}"')
    return tools
