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
        elif (
            isinstance(node, ast.Constant)
            and isinstance(node.value, str)
            and ".env" in node.value
        ):
            errors.append(f"{label}:{node.lineno}: picker must not reference .env")
    return errors


def check_public_imports(
    source: str,
    label: str,
    *,
    allowed_modules: set[str] | None = None,
) -> list[str]:
    tree = ast.parse(source, filename=label)
    errors: list[str] = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.ImportFrom):
            continue
        if node.level:
            module = f"install_tree.{node.module}" if node.module else "install_tree"
        else:
            module = node.module or ""
        if module != "install_tree" and not module.startswith("install_tree."):
            continue
        if allowed_modules is not None and module not in allowed_modules:
            errors.append(
                f"{label}:{node.lineno}: unsupported install_tree import {module}"
            )
        for alias in node.names:
            if alias.name.startswith("_"):
                errors.append(
                    f"{label}:{node.lineno}: private install_tree import {alias.name}"
                )
    return errors


def self_check() -> list[str]:
    errors: list[str] = []
    if not check_picker_source("import tomllib\n", "<probe:tomllib>"):
        errors.append("self-check failed: tomllib import was not rejected")
    if not check_picker_source(
        "from pathlib import Path\nPath('.env').write_text('x')\n", "<probe:env>"
    ):
        errors.append("self-check failed: .env write was not rejected")
    if check_picker_source(
        "import curses\ndef run():\n    return None\n", "<probe:clean>"
    ):
        errors.append("self-check failed: clean curses module was rejected")
    if not check_public_imports(
        "from install_tree import _private\n", "<probe:private>"
    ):
        errors.append("self-check failed: private contract import was not rejected")
    if not check_public_imports(
        "from install_tree.contract import Public\n",
        "<probe:submodule>",
        allowed_modules={"install_tree"},
    ):
        errors.append("self-check failed: contract submodule import was not rejected")
    if not check_public_imports(
        "from install_tree.legacy import Public\n",
        "<probe:legacy>",
        allowed_modules={"install_tree"},
    ):
        errors.append("self-check failed: legacy bridge import was not rejected")
    if check_public_imports(
        "from install_tree import load_tree\n",
        "<probe:public>",
        allowed_modules={"install_tree"},
    ):
        errors.append("self-check failed: public contract import was rejected")
    return errors


def main() -> None:
    sys.path.insert(0, str(ROOT))
    import scripts.install_tree as contract_pkg

    errors = self_check()
    cli = ROOT / "scripts" / "install-tree.py"
    errors.extend(
        check_public_imports(
            cli.read_text(),
            str(cli.relative_to(ROOT)),
            allowed_modules={"install_tree", "install_tree.agent_filter"},
        )
    )
    for path in sorted(PACKAGE_DIR.glob("*.py")):
        errors.extend(
            check_public_imports(path.read_text(), str(path.relative_to(ROOT)))
        )
    exported = set(contract_pkg.__all__)
    missing = sorted(EXPECTED_SYMBOLS - exported)
    unexpected = sorted(exported - EXPECTED_SYMBOLS)
    for name in missing:
        errors.append(f"scripts/install_tree/__init__.py: missing symbol {name}")
    for name in unexpected:
        errors.append(f"scripts/install_tree/__init__.py: unexpected symbol {name}")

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
