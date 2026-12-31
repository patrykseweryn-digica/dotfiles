# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Install tree: read config/install-tree.toml and resolve the selection.

  install-tree.py json     Print {"nodes": [...]} in tree order for jq.
  install-tree.py check    Compare the tree with the inventories.
  install-tree.py resolve  Print every node's typed resolution as JSON.
  install-tree.py generate Generate derived artifacts (links, brewfile).
  install-tree.py select   Validate the selection; print the normalized
                           selection, optionally after enable or disable.
  install-tree.py show     Print the tree status (tree) or totals (menu).
  install-tree.py pick     Open the full-screen terminal picker and print
                           the normalized selection (exit 2 on cancel).
  install-tree.py agents   Write the agent inventories with only the
                           selected skills, plugins and MCP servers.

Skill, plugin and MCP elements come from their inventories; see the header
of config/install-tree.toml. --root selects another checkout (tests).

The selection is the DOTFILES_SELECTION value of the machine-local env file:
comma-separated paths, where "-<path>" excludes a path. See SELECTION RULES.
"""

import argparse
import json
import os
import re
import sys
from pathlib import Path

from install_tree import (
    ArtifactKind,
    Condition,
    ConditionUnmet,
    DependencyUnmet,
    InstallPath,
    InvalidSelection,
    InvalidTree,
    MachineFacts,
    NotSelected,
    PickerUnavailable,
    Selected,
    SelectionAction,
    change_selection,
    generate_artifact,
    load_tree,
    parse_selection,
    pick_selection,
    resolve_tree,
)
from install_tree.agent_filter import AGENT_FILTERS, run_agents

# SELECTION RULES
#   - Selecting a branch selects all its descendants, also future ones.
#   - "-<path>" excludes a descendant of a selected branch.
#   - The most specific path wins. Defaults apply without an explicit choice.
#   - Required nodes are always selected, cannot be excluded, and are never
#     stored. A branch whose elements are all required counts as required.
#   - An unknown path, or a path both selected and excluded, is an error.

SETTING = "DOTFILES_SELECTION"
CONDITION_TEXT = {
    Condition.SCREEN: "needs a screen",
    Condition.SUDO: "needs sudo",
    Condition.DARWIN: "macOS only",
    Condition.LINUX: "Linux only",
}


class SelectionError(Exception):
    """A selection or a command path that must stop before any change."""


def command(*words):
    """Print a public command in the syntax of the calling runner."""
    if os.environ.get("DOTFILES_RUNNER") == "make" and len(words) > 1:
        return f"make {words[0]} path={words[1]}"
    return " ".join((os.environ.get("DOTFILES_RUNNER") or "just", *words))


def _selection_hint(error):
    return (
        f". Run: {command('groups')}"
        if str(error).startswith("Unknown install tree path ")
        else ""
    )


def parse_with_hint(tree, text, env_file):
    try:
        return parse_selection(tree, text, env_file)
    except InvalidSelection as error:
        raise SelectionError(f"{error}{_selection_hint(error)}") from None


def change_with_hint(tree, selection, action, path):
    """Return the selection after `enable` or `disable` of one path."""
    try:
        return change_selection(
            tree,
            selection,
            SelectionAction(action),
            InstallPath(path),
            dependencies=True,
        )
    except InvalidSelection as error:
        raise SelectionError(f"{error}{_selection_hint(error)}") from None


def node_dict(node):
    """Serialize one typed InstallNode for `install-tree.py json`."""
    parent = str(node.path).rpartition("/")[0] or None
    return {
        "path": node.path,
        "parent": parent,
        "label": node.label,
        "required": node.required,
        "default": node.default,
        "branch": node.branch,
        "conditions": [condition.value for condition in node.conditions],
        "requires": list(node.requires),
        "tools": list(node.tools),
        "links": list(node.links),
        "casks": list(node.casks),
        "files": list(node.files),
        "skill": node.skill,
        "plugin": node.plugin,
        "mcp": node.mcp,
    }


def _branch_elements(tree):
    """Return descendant element paths for each node."""
    elements = {node.path: [] for node in tree.nodes}
    for node in tree.nodes:
        if node.branch:
            continue
        ancestor = str(node.path).rpartition("/")[0]
        while ancestor:
            elements[InstallPath(ancestor)].append(node.path)
            ancestor = ancestor.rpartition("/")[0]
    return elements


def _node_status(resolution):
    """Return (state, reason): on, off, partial, condition or requires."""
    state, reason = describe_state(resolution.state)
    if state == "not_selected":
        return "off", ""
    if state == "condition_unmet":
        return "condition", reason
    if state == "dependency_unmet":
        return "requires", reason
    if resolution.total_elements > resolution.chosen_elements:
        return "partial", ""
    return "on", ""


class Styles:
    def __init__(self, color):
        codes = {"bold": "1", "green": "32", "yellow": "33", "dim": "2", "reset": "0"}
        for name, code in codes.items():
            setattr(self, name, f"\033[{code}m" if color else "")


MARKS = {"on": "✓", "off": "○", "partial": "~", "condition": "!", "requires": "!"}
WIDTH = 79


def render_rows(by_path, elements, paths, styles):
    """Return aligned rows: mark, path, count and a note, within WIDTH."""
    rows = []
    for path in paths:
        resolution = by_path[path]
        state, reason = _node_status(resolution)
        depth = str(path).count("/")
        if elements[path]:
            count = f"{resolution.chosen_elements} of {resolution.total_elements}"
        else:
            count = ""
        if reason:
            note = reason
        elif resolution.required:
            note = "required"
        else:
            note = resolution.node.label
        rows.append((state, "  " * depth + str(path), count, note))
    name_width = max(len(row[1]) for row in rows)
    count_width = max(len(row[2]) for row in rows)
    lines = []
    for state, name, count, note in rows:
        color = {"on": styles.green, "off": styles.dim}.get(state, styles.yellow)
        text = f"{name:<{name_width}}  {count:<{count_width}}  "
        room = WIDTH - 6 - len(text)
        if len(note) > room:
            note = note[: max(room - 1, 0)] + "…"
        lines.append(
            f"    {color}{MARKS[state]}{styles.reset} {text}{styles.dim}{note}{styles.reset}".rstrip()
        )
    return lines


def tree_paths(tree, by_path, elements):
    """Return the paths `groups` shows: top-level groups, and the children
    of each shown branch whose descendants differ in status."""
    shown = []
    children = {}
    for node in tree.nodes:
        parent = str(node.path).rpartition("/")[0]
        children.setdefault(parent, []).append(node.path)

    def mixed(path):
        below = [*elements[path], *children.get(str(path), [])]
        return len({_node_status(by_path[other]) for other in below}) > 1

    def visit(path):
        shown.append(path)
        if mixed(path):
            for child in children[str(path)]:
                visit(child)

    for path in children[""]:
        visit(path)
    return shown


def show(tree, resolved, view, styles, path):
    by_path = {resolution.node.path: resolution for resolution in resolved.nodes}
    elements = _branch_elements(tree)
    top = [node.path for node in tree.nodes if "/" not in str(node.path)]
    if path:
        root = InstallPath(path)
        if root not in by_path:
            raise SelectionError(f"Unknown install tree path: {path}")
        top = [root]
        paths = [p for p in by_path if p == root or str(p).startswith(path + "/")]
    else:
        paths = tree_paths(tree, by_path, elements)
    chosen = sum(by_path[path].chosen_elements for path in top)
    total = sum(by_path[path].total_elements for path in top)
    if view == "menu":
        print(f"dotfiles   {chosen}/{total} selected")
        return
    print(
        f"{styles.bold}Install tree - {chosen} of {total} elements selected{styles.reset}"
    )
    print("\n".join(render_rows(by_path, elements, paths, styles)))
    print(f"\nChange: {command('configure')}")


def describe_state(state):
    """Return the JSON state name and its CLI reason."""
    if isinstance(state, Selected):
        return "selected", ""
    if isinstance(state, NotSelected):
        return "not_selected", "not selected"
    if isinstance(state, ConditionUnmet):
        reason = ", ".join(CONDITION_TEXT[condition] for condition in state.conditions)
        if state.admin_command:
            reason = f"{reason} (run: {state.admin_command})"
        return "condition_unmet", reason
    if isinstance(state, DependencyUnmet):
        return "dependency_unmet", f"requires {state.dependency}"
    raise TypeError(f"Unknown resolution state: {state!r}")


def resolved_payload(resolved):
    """Return the stable JSON boundary for a typed resolved tree."""
    nodes = []
    for resolution in resolved.nodes:
        name, reason = describe_state(resolution.state)
        entry = {
            "path": resolution.node.path,
            "label": resolution.node.label,
            "state": name,
            "reason": reason,
            "chosen_elements": resolution.chosen_elements,
            "total_elements": resolution.total_elements,
        }
        if (
            isinstance(resolution.state, ConditionUnmet)
            and resolution.state.admin_command
        ):
            entry["admin_command"] = resolution.state.admin_command
        if resolution.node.tools:
            entry["tools"] = list(resolution.node.tools)
        if resolution.node.links:
            entry["links"] = list(resolution.node.links)
        if resolution.node.casks:
            entry["casks"] = list(resolution.node.casks)
        if resolution.node.skill is not None:
            entry["skill"] = resolution.node.skill
        if resolution.node.plugin is not None:
            entry["plugin"] = resolution.node.plugin
        if resolution.node.mcp is not None:
            entry["mcp"] = resolution.node.mcp
        nodes.append(entry)
    return {
        "selection": resolved.selection.format(),
        "facts": {
            "screen": resolved.facts.screen,
            "sudo": resolved.facts.sudo,
            "platform": resolved.facts.platform.value,
        },
        "nodes": nodes,
    }


def resolve(root, raw_selection, env_file):
    tree = load_tree(root)
    selection = parse_with_hint(tree, raw_selection, env_file)
    before = os.environ.get("DOTFILES_ENABLE_BEFORE")
    since = parse_with_hint(tree, before, env_file) if before is not None else None
    return resolve_tree(tree, selection, MachineFacts.detect(os.environ), since=since)


ARTIFACT_FILES = {
    ArtifactKind.LINKS: "config/managed-links.json",
    ArtifactKind.BREWFILE: "Brewfile",
}


def run_generate(root, kind_name, check):
    kind = ArtifactKind(kind_name)
    tree = load_tree(root, check_inventories=False)
    expected = generate_artifact(kind, root, tree)
    if not check:
        sys.stdout.write(expected)
        return
    rel_path = ARTIFACT_FILES[kind]
    target = root / rel_path
    try:
        actual = target.read_text()
    except OSError:
        actual = None
    if actual == expected:
        return
    if actual is None:
        detail = f"missing {rel_path}"
    else:
        actual_lines = actual.splitlines()
        expected_lines = expected.splitlines()
        missing = [line for line in expected_lines if line not in actual_lines]
        extra = [line for line in actual_lines if line not in expected_lines]
        parts = []
        if missing:
            parts.append(f"missing: {', '.join(missing[:3])}")
        if extra:
            parts.append(f"extra: {', '.join(extra[:3])}")
        detail = "; ".join(parts) or "line order differs"
    sys.exit(
        f"[ERROR] {rel_path} drifted from config/install-tree.toml ({detail}). "
        f"Run: uv run --no-project --script scripts/install-tree.py generate {kind.value} > {rel_path}"
    )


def normalize_selection_args(argv):
    """Keep a leading exclusion from being parsed as an option."""
    result = list(argv)
    for index, value in enumerate(result[:-1]):
        if value == "--selection" and re.fullmatch(
            r"-[A-Za-z0-9][^=]*", result[index + 1]
        ):
            result[index : index + 2] = [f"--selection={result[index + 1]}"]
            break
    return result


def main():
    parser = argparse.ArgumentParser(description=(__doc__ or "").partition("\n")[0])
    root = argparse.ArgumentParser(add_help=False)
    root.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("json", parents=[root])
    check = commands.add_parser("check", parents=[root])
    check.add_argument(
        "--skill-lock",
        type=Path,
        help="check a proposed skill lock instead of the repository lock",
    )
    selection = argparse.ArgumentParser(add_help=False, parents=[root])
    selection.add_argument("--selection", required=True, help=f"the {SETTING} value")
    selection.add_argument("--env-file", default="the env file", help="for errors")
    commands.add_parser("resolve", parents=[selection])
    pick_parser = commands.add_parser("pick", parents=[root])
    pick_mode = pick_parser.add_mutually_exclusive_group(required=True)
    pick_mode.add_argument("--selection", help=f"the {SETTING} value")
    pick_mode.add_argument(
        "--first-install",
        action="store_true",
        help="start with the default selection for first-time install",
    )
    pick_parser.add_argument("--review", action="store_true")
    pick_parser.add_argument("--action", choices=("enable", "disable"))
    pick_parser.add_argument("--env-file", default="the env file", help="for errors")
    agents_parser = commands.add_parser("agents", parents=[root])
    agents_parser.add_argument("--resolved", required=True, help="resolve output")
    agents_parser.add_argument("--excluded", required=True, help="output file")
    agents_parser.add_argument(
        "--no-access",
        action="append",
        default=[],
        metavar="SOURCE",
        help="skill source this machine cannot read",
    )
    for kind in AGENT_FILTERS:
        agents_parser.add_argument(
            f"--{kind}",
            nargs=2,
            action="append",
            default=[],
            metavar=("SOURCE", "TARGET"),
        )
    generate_parser = commands.add_parser("generate", parents=[root])
    generate_parser.add_argument("kind", choices=("links", "brewfile"))
    generate_parser.add_argument("--check", action="store_true")
    select = commands.add_parser("select", parents=[selection])
    select.add_argument("--enable", metavar="PATH")
    select.add_argument("--disable", metavar="PATH")
    view = commands.add_parser("show", parents=[selection])
    view.add_argument("view", choices=("tree", "menu"))
    view.add_argument("--path", default="")
    view.add_argument("--color", action="store_true")
    args = parser.parse_args(normalize_selection_args(sys.argv[1:]))

    if args.command == "pick":
        try:
            tree = load_tree(args.root)
            raw_selection = "" if args.first_install else args.selection
            initial = parse_selection(tree, raw_selection, args.env_file)
            picked = pick_selection(
                tree,
                initial,
                MachineFacts.detect(os.environ),
                review=args.review,
                action=SelectionAction(args.action) if args.action else None,
            )
        except InvalidTree as error:
            sys.exit("\n".join(f"[ERROR] {line}" for line in error.errors))
        except (InvalidSelection, PickerUnavailable) as error:
            sys.exit(f"[ERROR] {error}")
        if picked is None:
            print("[INFO] Selection cancelled", file=sys.stderr)
            sys.exit(2)
        print(picked.format())
        return

    if args.command == "resolve":
        try:
            json.dump(
                resolved_payload(resolve(args.root, args.selection, args.env_file)),
                sys.stdout,
                indent=2,
            )
            print()
        except InvalidTree as error:
            sys.exit("\n".join(f"[ERROR] {line}" for line in error.errors))
        except (InvalidSelection, SelectionError) as error:
            sys.exit(f"[ERROR] {error}")
        return

    if args.command == "agents":
        pairs = [
            (kind, source, target)
            for kind in AGENT_FILTERS
            for source, target in getattr(args, kind)
        ]
        try:
            run_agents(args.resolved, pairs, args.excluded, args.no_access)
        except InvalidTree as error:
            sys.exit("\n".join(f"[ERROR] {line}" for line in error.errors))
        except (OSError, ValueError, KeyError) as error:
            sys.exit(f"[ERROR] Could not filter agent inventories: {error}")
        return

    if args.command == "generate":
        try:
            run_generate(args.root, args.kind, args.check)
        except InvalidTree as error:
            sys.exit("\n".join(f"[ERROR] {line}" for line in error.errors))
        except NotImplementedError as error:
            sys.exit(f"[ERROR] {error}")
        return

    try:
        tree = load_tree(
            args.root,
            check_inventories=args.command in ("json", "check"),
            skill_lock=args.skill_lock if args.command == "check" else None,
        )
    except InvalidTree as error:
        sys.exit("\n".join(f"[ERROR] {line}" for line in error.errors))
    if args.command == "json":
        json.dump(
            {"nodes": [node_dict(node) for node in tree.nodes]}, sys.stdout, indent=2
        )
        print()
    if args.command in ("json", "check"):
        return
    try:
        selection = parse_with_hint(tree, args.selection, args.env_file)
        if args.command == "select":
            print(f"before\t{selection.format()}")
            if args.enable or args.disable:
                action = "enable" if args.enable else "disable"
                selection = change_with_hint(
                    tree, selection, action, args.enable or args.disable
                )
            print(f"selection\t{selection.format()}")
        elif args.command == "show":
            resolved = resolve_tree(tree, selection, MachineFacts.detect(os.environ))
            show(tree, resolved, args.view, Styles(args.color), args.path)
    except SelectionError as error:
        sys.exit(f"[ERROR] {error}")


if __name__ == "__main__":
    main()
