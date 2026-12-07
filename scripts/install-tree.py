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


def parse_with_hint(tree, text, env_file):
    try:
        return parse_selection(tree, text, env_file)
    except InvalidSelection as error:
        hint = (
            f". Run: {command('groups')}"
            if isinstance(error, UnknownInstallPath)
            else ""
        )
        raise SelectionError(f"{error}{hint}") from None


def migrate_groups(tree, text, where):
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
    return parse_selection(tree, ",".join([*paths, *MIGRATED]), where)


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
        return parse_with_hint(self.tree, text, env_file)

    def migrate(self, text, where):
        return migrate_groups(self.tree, text, where)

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
        if resolution.node.casks:
            entry["casks"] = list(resolution.node.casks)
        if resolution.node.skill is not None:
            entry["skill"] = resolution.node.skill
        if resolution.node.plugin is not None:
            entry["plugin"] = resolution.node.plugin
        if resolution.node.mcp is not None:
            entry["mcp"] = resolution.node.mcp
        nodes.append(entry)
    chosen_by_path = {
        resolution.node.path: resolution.chosen_elements
        for resolution in resolved.nodes
    }
    groups = ["core"]
    for group, branches in GROUP_BRANCHES.items():
        if any(chosen_by_path.get(branch, 0) for branch in branches):
            groups.append(group)
    return {
        "selection": resolved.selection.format(),
        "groups": " ".join(groups),
        "facts": {
            "screen": resolved.facts.screen,
            "sudo": resolved.facts.sudo,
            "platform": resolved.facts.platform.value,
        },
        "nodes": nodes,
    }


def resolve(root, raw_selection, env_file, raw_groups=None):
    tree = load_tree(root)
    if raw_selection is not None:
        selection = parse_with_hint(tree, raw_selection, env_file)
    else:
        selection = migrate_groups(tree, raw_groups or "", env_file)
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


ACTIVE_STATE = "selected"


class AgentElements:
    """Find the tree node of each agent inventory element.

    Skill, plugin and MCP nodes carry the element name. An element without
    its own node, which only a fixture inventory has, follows the branch
    that holds the elements of its kind. A machine keeps an element only
    when its node is active: selected, with its conditions met and its
    dependencies usable.
    """

    def __init__(self, nodes):
        self.states = {}
        self.skills = {}
        self.mcp = {}
        self.plugins = {}
        self.branches = {}
        for node in nodes:
            path = node["path"]
            self.states[path] = node["state"]
            if node.get("skill") is not None:
                self.skills[node["skill"]] = path
                self.branches["skills"] = path.rsplit("/", 2)[0]
            if node.get("mcp") is not None:
                self.mcp[node["mcp"]] = path
                self.branches["mcp"] = path.rsplit("/", 1)[0]
            if node.get("plugin") is not None:
                market = path.rsplit("/", 2)[1]
                self.plugins[(market, node["plugin"])] = path
                self.branches["plugins"] = path.rsplit("/", 2)[0]

    def kept_path(self, path, kind):
        path = path or self.branches.get(kind)
        return path is None or self.states.get(path) == ACTIVE_STATE

    def plugin_path(self, name, market):
        if market is not None:
            return self.plugins.get((market, name))
        paths = [path for (_, other), path in self.plugins.items() if other == name]
        return paths[0] if len(paths) == 1 else None

    def market_kept(self, market):
        branch = self.branches.get("plugins")
        path = f"{branch}/{market}" if branch else None
        return path not in self.states or self.kept_path(path, "plugins")


def filter_skill_lock(lock, elements, excluded):
    kept = {}
    for name, entry in lock["skills"].items():
        if elements.kept_path(elements.skills.get(name), "skills"):
            kept[name] = entry
        else:
            excluded["skills"].append(name)
    return {**lock, "skills": kept}


def filter_mcp_servers(servers, elements, excluded):
    kept = {}
    for name, server in servers.items():
        if elements.kept_path(elements.mcp.get(name), "mcp"):
            kept[name] = server
        else:
            excluded["mcp"].append(name)
    return kept


def filter_plugin_manifest(manifest, elements, excluded):
    result = dict(manifest)
    used = set()
    result["plugins"] = {}
    for name, entry in manifest["plugins"].items():
        spec = entry.get("claude")
        market = spec.rpartition("@")[2] if spec else None
        path = elements.plugin_path(name, market)
        if market is None and path is not None:
            market = path.rsplit("/", 2)[1]
        if elements.kept_path(path, "plugins"):
            result["plugins"][name] = entry
            used.add(market)
        else:
            if spec:
                excluded["claudePlugins"].append(spec)
            if entry.get("codex"):
                excluded["codexRemotePlugins"].append(entry["codex"])
    if "codexPlugins" in manifest:
        result["codexPlugins"] = []
        for spec in manifest["codexPlugins"]:
            name, _, market = spec.rpartition("@")
            if elements.kept_path(elements.plugin_path(name, market), "plugins"):
                result["codexPlugins"].append(spec)
                used.add(market)
            else:
                excluded["codexPlugins"].append(spec)
    for key in ("marketplaces", "codexMarketplaces"):
        if isinstance(manifest.get(key), dict):
            result[key] = {}
            for market, value in manifest[key].items():
                if market in used or elements.market_kept(market):
                    result[key][market] = value
                else:
                    excluded[key].append(market)
    sparse = manifest.get("codexMarketplaceSparsePaths")
    if isinstance(sparse, dict):
        markets = result.get("codexMarketplaces", {})
        result["codexMarketplaceSparsePaths"] = {
            market: paths for market, paths in sparse.items() if market in markets
        }
    return result


AGENT_FILTERS = {
    "skills": (filter_skill_lock, "skills"),
    "plugins": (filter_plugin_manifest, "plugins"),
    "mcp": (filter_mcp_servers, None),
}
EXCLUDED_KINDS = (
    "skills",
    "mcp",
    "claudePlugins",
    "codexPlugins",
    "codexRemotePlugins",
    "marketplaces",
    "codexMarketplaces",
)


def read_inventory(path, member):
    """Return a JSON object inventory, or None when it is missing or invalid."""
    try:
        value = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None
    if not isinstance(value, dict):
        return None
    if member is not None and not isinstance(value.get(member), dict):
        return None
    return value


def run_agents(resolved_file, pairs, excluded_file):
    """Write each selected inventory; leave an invalid one for its own check.

    The excluded file lists the repository elements this machine must not
    have, so that apply removes them and status reports them.
    """
    resolved = json.loads(Path(resolved_file).read_text())
    elements = AgentElements(resolved["nodes"])
    excluded = {kind: [] for kind in EXCLUDED_KINDS}
    for kind, source, target in pairs:
        function, member = AGENT_FILTERS[kind]
        inventory = read_inventory(source, member)
        if inventory is None:
            continue
        # An unselected category stays as it is: sync and status skip it,
        # so apply must not remove its elements either.
        if not elements.kept_path(None, kind):
            Path(target).write_text(json.dumps(inventory, indent=2) + "\n")
            continue
        try:
            kept = function(inventory, elements, excluded)
        except (AttributeError, KeyError, TypeError):
            continue
        # Keep the inventory order: skills install in lock order.
        Path(target).write_text(json.dumps(kept, indent=2) + "\n")
    payload = {kind: sorted(set(names)) for kind, names in excluded.items()}
    Path(excluded_file).write_text(json.dumps(payload, indent=2) + "\n")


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
    selection = argparse.ArgumentParser(add_help=False, parents=[root])
    setting = selection.add_mutually_exclusive_group(required=True)
    setting.add_argument("--selection", help=f"the {SETTING} value")
    setting.add_argument("--groups", help=f"an old {OLD_SETTING} value to migrate")
    selection.add_argument("--env-file", default="the env file", help="for errors")
    commands.add_parser("resolve", parents=[selection])
    pick_parser = commands.add_parser("pick", parents=[root])
    pick_mode = pick_parser.add_mutually_exclusive_group(required=True)
    pick_mode.add_argument("--selection", help=f"the {SETTING} value")
    pick_mode.add_argument(
        "--first-install",
        action="store_true",
        help="start with required nodes only for first-time install",
    )
    pick_parser.add_argument("--env-file", default="the env file", help="for errors")
    agents_parser = commands.add_parser("agents", parents=[root])
    agents_parser.add_argument("--resolved", required=True, help="resolve output")
    agents_parser.add_argument("--excluded", required=True, help="output file")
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
    view.add_argument("--color", action="store_true")
    args = parser.parse_args(normalize_selection_args(sys.argv[1:]))

    if args.command == "pick":
        try:
            tree = load_tree(args.root)
            raw_selection = "" if args.first_install else args.selection
            initial = parse_selection(tree, raw_selection, args.env_file)
            picked = pick_selection(tree, initial, MachineFacts.detect(os.environ))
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
                resolved_payload(
                    resolve(args.root, args.selection, args.env_file, args.groups)
                ),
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
            run_agents(args.resolved, pairs, args.excluded)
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
    except SelectionError as error:
        sys.exit(f"[ERROR] {error}")


if __name__ == "__main__":
    main()
