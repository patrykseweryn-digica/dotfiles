#!/usr/bin/env -S uv run --no-project --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Verify the install tree contract symbols and picker module boundaries."""

import ast
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PACKAGE_DIR = ROOT / "scripts" / "install_tree"

FORBIDDEN_IMPORTS = {"tomllib"}
FORBIDDEN_CALLS = {"open"}
FORBIDDEN_ATTR_CALLS = {
    "write_text",
    "write_bytes",
    "open",
    "replace",
    "rename",
    "move",
}

EXPECTED_SYMBOLS = {
    "ArtifactKind",
    "Condition",
    "ConditionUnmet",
    "DependencyUnmet",
    "InstallNode",
    "InstallPath",
    "InstallTree",
    "InvalidSelection",
    "InvalidTree",
    "MachineFacts",
    "NodeResolution",
    "NotSelected",
    "PickerUnavailable",
    "Platform",
    "ResolutionState",
    "ResolvedTree",
    "Selected",
    "Selection",
    "SelectionAction",
    "change_selection",
    "generate_artifact",
    "load_tree",
    "parse_selection",
    "pick_selection",
    "resolve_tree",
}


def check_picker_source(source: str, label: str) -> list[str]:
    tree = ast.parse(source, filename=label)
    errors: list[str] = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                top = alias.name.split(".")[0]
                if top in FORBIDDEN_IMPORTS:
                    errors.append(f"{label}:{node.lineno}: forbidden import {top}")
        elif isinstance(node, ast.ImportFrom):
            top = (node.module or "").split(".")[0]
            if top in FORBIDDEN_IMPORTS:
                errors.append(f"{label}:{node.lineno}: forbidden import {top}")
        elif isinstance(node, ast.Call):
            if isinstance(node.func, ast.Name) and node.func.id in FORBIDDEN_CALLS:
                errors.append(f"{label}:{node.lineno}: forbidden call {node.func.id}()")
            elif (
                isinstance(node.func, ast.Attribute)
                and node.func.attr in FORBIDDEN_ATTR_CALLS
            ):
                errors.append(
                    f"{label}:{node.lineno}: forbidden file write/open call .{node.func.attr}()"
                )
        elif isinstance(node, ast.Constant) and isinstance(node.value, str):
            if ".env" in node.value:
                errors.append(f"{label}:{node.lineno}: picker must not reference .env")
    return errors


def self_check() -> list[str]:
    errors: list[str] = []
    if not check_picker_source("import tomllib\n", "<probe:tomllib>"):
        errors.append("self-check failed: tomllib import was not rejected")
    if not check_picker_source("from pathlib import Path\nPath('.env').write_text('x')\n", "<probe:env>"):
        errors.append("self-check failed: .env write was not rejected")
    if check_picker_source("import curses\ndef run():\n    return None\n", "<probe:clean>"):
        errors.append("self-check failed: clean curses module was rejected")
    return errors


def main() -> None:
    sys.path.insert(0, str(ROOT))
    import scripts.install_tree as contract_pkg

    errors = self_check()
    missing = sorted(EXPECTED_SYMBOLS - set(dir(contract_pkg)))
    for name in missing:
        errors.append(f"scripts/install_tree/contract.py: missing symbol {name}")

    picker_files = sorted(PACKAGE_DIR.glob("*picker*.py")) + sorted(
        (ROOT / "scripts").glob("*picker*.py")
    )
    for path in picker_files:
        rel = str(path.relative_to(ROOT))
        errors.extend(check_picker_source(path.read_text(), rel))

    if errors:
        sys.exit("\n".join(errors))
    print("Install tree contract and picker boundary checks passed.")


if __name__ == "__main__":
    main()
