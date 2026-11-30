# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Install tree: read config/install-tree.toml and resolve the selection.

  install-tree.py json     Print {"nodes": [...]} in tree order for jq.
  install-tree.py check    Compare the tree with the inventories.
  install-tree.py resolve  Print every node's typed resolution as JSON.
  install-tree.py generate Generate derived artifacts (links, brewfile).
  install-tree.py select   Validate the selection; print the old groups and
                           the selection, optionally after enable or disable.
  install-tree.py show     Print the tree status (tree) or the top-level
                           groups (menu).
  install-tree.py choices  Print the groups that enable or disable offers.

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
    Selected,
    SelectionAction,
    change_selection,
    generate_artifact,
    load_tree,
    parse_selection,
    resolve_tree,
)
from install_tree.legacy import (
    LegacyResolverCore,
    UnknownInstallPath,
    load_legacy_tree,
)

# SELECTION RULES
#   - Selecting a branch selects all its descendants, also future ones.
#   - "-<path>" excludes a descendant of a selected branch.
#   - The most specific path wins.
#   - Required nodes are always selected, cannot be excluded, and are never
#     stored. A branch whose elements are all required counts as required.
#   - An unknown path, or a path both selected and excluded, is an error.

SETTING = "DOTFILES_SELECTION"
OLD_SETTING = "DOTFILES_GROUPS"
OLD_GROUPS = ("core", "agents", "desktop")
# Old group -> selected paths. Every old setting also selects MIGRATED.
MIGRATION = {
    "core": ("dev/lint", "dev/hooks"),
    "agents": ("agents", "dev"),
    "desktop": ("editors/vscode", "apps"),
}
MIGRATED = ("work/identity",)
# Old group -> branches. Install and sync still ask for old groups until
# each step reads its own node: an old group is selected when any element
# below one of its branches is selected. Core is always selected.
GROUP_BRANCHES = {"agents": ("agents",), "desktop": ("editors/vscode", "apps")}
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


class LegacyResolver(LegacyResolverCore):
    """Adapt legacy commands to the typed resolver until issue #115."""

    def status(self, path):
        """Return (state, reason): on, off, partial, condition or requires."""
        resolution = self.resolution(path)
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

    # Selection ----------------------------------------------------------

    def parse(self, text, env_file):
        try:
            return parse_selection(self.tree, text, env_file)
        except InvalidSelection as error:
            hint = f". Run: {command('groups')}" if isinstance(
                error, UnknownInstallPath
            ) else ""
            raise SelectionError(f"{error}{hint}") from None

    def migrate(self, text, where):
        """Translate an old group setting into selection entries."""
        groups = [word for word in re.split(r"[\s,]+", text.strip()) if word]
        for group in groups:
            if group not in OLD_GROUPS:
                raise SelectionError(
                    f'Unknown install group "{group}" in {OLD_SETTING} ({where}). '
                    f"Use: {', '.join(OLD_GROUPS)}"
                )
        if groups and "core" not in groups:
            raise SelectionError(f"{OLD_SETTING} must include core ({where}): {text}")
        paths = [path for group in groups or ["core"] for path in MIGRATION[group]]
        return parse_selection(self.tree, ",".join([*paths, *MIGRATED]), where)

    def change(self, action, path):
        """Return the entries after `enable` or `disable` of one path."""
        try:
            return change_selection(
                self.tree,
                self.selection,
                SelectionAction(action),
                InstallPath(path),
            )
        except InvalidSelection as error:
            hint = f". Run: {command('groups')}" if isinstance(
                error, UnknownInstallPath
            ) else ""
            raise SelectionError(f"{error}{hint}") from None

    def old_groups(self):
        groups = ["core"]
        for group, branches in GROUP_BRANCHES.items():
            if any(self.count(branch)[0] for branch in branches):
                groups.append(group)
        return groups


class Styles:
    def __init__(self, color):
        codes = {"bold": "1", "green": "32", "yellow": "33", "dim": "2", "reset": "0"}
        for name, code in codes.items():
            setattr(self, name, f"\033[{code}m" if color else "")


MARKS = {"on": "✓", "off": "○", "partial": "~", "condition": "!", "requires": "!"}
WIDTH = 79


def render_rows(resolver, paths, styles):
    """Return aligned rows: mark, path, count and a note, within WIDTH."""
    rows = []
    for path in paths:
        state, reason = resolver.status(path)
        depth = path.count("/")
        if resolver.elements[path]:
            chosen, total = resolver.count(path)
            count = f"{chosen} of {total}"
        else:
            count = ""
        if reason:
            note = reason
        elif resolver.required(path):
            note = "required"
        else:
            note = resolver.nodes[path]["label"]
        rows.append((state, "  " * depth + path, count, note))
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


def tree_paths(resolver):
    """Return the paths `groups` shows: top-level groups, and the children
    of each shown branch whose descendants differ in status."""
    shown = []
    children = {}
    for path in resolver.order:
        children.setdefault(path.rpartition("/")[0], []).append(path)

    def mixed(path):
        below = [*resolver.elements[path], *children.get(path, [])]
        return len({resolver.status(other) for other in below}) > 1

    def visit(path):
        shown.append(path)
        if mixed(path):
            for child in children[path]:
                visit(child)

    for path in children[""]:
        visit(path)
    return shown


def show(resolver, view, styles):
    top = [path for path in resolver.order if "/" not in path]
    chosen = sum(resolver.count(path)[0] for path in top)
    total = sum(resolver.count(path)[1] for path in top)
    if view == "menu":
        print(
            f"{styles.bold}dotfiles - {chosen} of {total} elements selected{styles.reset}"
        )
        print("\n".join(render_rows(resolver, top, styles)))
        return
    print(
        f"{styles.bold}Install tree - {chosen} of {total} elements selected{styles.reset}"
    )
    print("\n".join(render_rows(resolver, tree_paths(resolver), styles)))
    print(f"\nChange: {command('enable', '<path>')}, {command('disable', '<path>')}")


def choices(resolver, action):
    """Return top-level groups that enable or disable can change."""
    result = []
    for path in resolver.order:
        if "/" in path or resolver.required(path):
            continue
        optional = [
            element
            for element in resolver.elements[path] or [path]
            if not resolver.required(element)
        ]
        chosen = sum(resolver.chosen(element) for element in optional)
        if (action == "enable" and chosen < len(optional)) or (
            action == "disable" and chosen
        ):
            result.append((path, resolver.nodes[path]["label"]))
    return result


def describe_state(state):
    """Return the JSON state name and its CLI reason."""
    if isinstance(state, Selected):
        return "selected", ""
    if isinstance(state, NotSelected):
        return "not_selected", "not selected"
    if isinstance(state, ConditionUnmet):
        reason = ", ".join(
            CONDITION_TEXT[condition] for condition in state.conditions
        )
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
        if isinstance(resolution.state, ConditionUnmet) and resolution.state.admin_command:
            entry["admin_command"] = resolution.state.admin_command
        if resolution.node.tools:
            entry["tools"] = list(resolution.node.tools)
        if resolution.node.links:
            entry["links"] = list(resolution.node.links)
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
    selection = parse_selection(tree, raw_selection, env_file)
    return resolve_tree(tree, selection, MachineFacts.detect(os.environ))


ARTIFACT_FILES = {
    ArtifactKind.LINKS: "config/managed-links.tsv",
    ArtifactKind.BREWFILE: "Brewfile",
}


def run_generate(root, kind_name, check):
    kind = ArtifactKind(kind_name)
    _, tree = load_legacy_tree(root, check_inventories=False)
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
    commands.add_parser("check", parents=[root])
    resolve_parser = commands.add_parser("resolve", parents=[root])
    resolve_parser.add_argument("--selection", required=True)
    resolve_parser.add_argument("--env-file", default="the env file", help="for errors")
    generate_parser = commands.add_parser("generate", parents=[root])
    generate_parser.add_argument("kind", choices=("links", "brewfile"))
    generate_parser.add_argument("--check", action="store_true")
    selection = argparse.ArgumentParser(add_help=False, parents=[root])
    setting = selection.add_mutually_exclusive_group(required=True)
    setting.add_argument("--selection", help=f"the {SETTING} value")
    setting.add_argument("--groups", help=f"an old {OLD_SETTING} value to migrate")
    selection.add_argument("--env-file", default="the env file", help="for errors")
    select = commands.add_parser("select", parents=[selection])
    select.add_argument("--enable", metavar="PATH")
    select.add_argument("--disable", metavar="PATH")
    view = commands.add_parser("show", parents=[selection])
    view.add_argument("view", choices=("tree", "menu"))
    view.add_argument("--color", action="store_true")
    choose = commands.add_parser("choices", parents=[selection])
    choose.add_argument("action", choices=("enable", "disable"))
    args = parser.parse_args(normalize_selection_args(sys.argv[1:]))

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
        except InvalidSelection as error:
            sys.exit(f"[ERROR] {error}")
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
        nodes, tree = load_legacy_tree(
            args.root, check_inventories=args.command in ("json", "check")
        )
    except InvalidTree as error:
        sys.exit("\n".join(f"[ERROR] {line}" for line in error.errors))
    if args.command == "json":
        json.dump({"nodes": nodes}, sys.stdout, indent=2)
        print()
    if args.command in ("json", "check"):
        return
    facts = MachineFacts.detect(os.environ) if args.command == "show" else None
    resolver = LegacyResolver(nodes, tree, facts)
    try:
        if args.selection is not None:
            selection = resolver.parse(args.selection, args.env_file)
        else:
            selection = resolver.migrate(args.groups, args.env_file)
        resolver.load(selection)
        if args.command == "select":
            print(f"groups\t{' '.join(resolver.old_groups())}")
            print(f"before\t{resolver.selection.format()}")
            if args.enable or args.disable:
                action = "enable" if args.enable else "disable"
                resolver.load(resolver.change(action, args.enable or args.disable))
                print(f"groups\t{' '.join(resolver.old_groups())}")
            print(f"selection\t{resolver.selection.format()}")
        elif args.command == "show":
            show(resolver, args.view, Styles(args.color))
        else:
            for path, label in choices(resolver, args.action):
                print(f"{path}\t{label}")
    except SelectionError as error:
        sys.exit(f"[ERROR] {error}")


if __name__ == "__main__":
    main()
