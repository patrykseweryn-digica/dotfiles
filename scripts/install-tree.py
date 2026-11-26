# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Install tree: read config/install-tree.toml and resolve the selection.

  install-tree.py json     Print {"nodes": [...]} in tree order for jq.
  install-tree.py check    Compare the tree with the inventories.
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
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path

TREE = "config/install-tree.toml"
SKILLS = ".agents/skill-lock.json"
PLUGINS = ".agents/plugin-manifest.json"
MCP = ".agents/mcp-servers.json"
TOOLS = ".agents/tool-versions.json"
LINKS = "config/managed-links.tsv"
BREWFILE = "Brewfile"

REFERENCES = ("tools", "links", "casks", "files")
LISTS = ("conditions", "requires", *REFERENCES)


def read_json(root, name):
    return json.loads((root / name).read_text())


def skill_author(entry):
    """Author segment harness/<author>/..., else the GitHub account."""
    parts = entry["skillPath"].split("/")
    if parts[0] == "harness" and len(parts) > 2:
        return parts[1]
    return entry["source"].split("/")[0]


def plugin_marketplace(entry):
    """Marketplace of a plugin entry; Codex-only ids are OpenAI curated."""
    if "claude" in entry:
        return entry["claude"].rpartition("@")[2]
    return "openai-curated"


def derived_elements(root):
    """Map each derive kind to (branch segment, element) pairs.

    Skills sit under an author branch and plugins under a marketplace
    branch. MCP servers sit directly under the derive branch (None).
    """
    skills = [
        (skill_author(entry), name)
        for name, entry in read_json(root, SKILLS)["skills"].items()
    ]
    manifest = read_json(root, PLUGINS)
    plugins = [
        (plugin_marketplace(entry), name) for name, entry in manifest["plugins"].items()
    ]
    for spec in manifest.get("codexPlugins", []):
        name, _, marketplace = spec.rpartition("@")
        if (marketplace, name) not in plugins:
            plugins.append((marketplace, name))
    mcp = [(None, name) for name in read_json(root, MCP)]
    return {"skills": skills, "plugins": plugins, "mcp": mcp}


# Derive kind: the node key, the noun in errors, and the noun of the
# middle branch (None: elements sit directly under the derive branch).
DERIVED = {
    "skills": ("skill", "skill", "author"),
    "plugins": ("plugin", "plugin", "marketplace"),
    "mcp": ("mcp", "MCP server", None),
}


CONDITIONS = ("screen", "sudo", "darwin", "linux")
KEYS = {"label": str, "required": bool, "derive": str, "empty": bool}
KEYS.update(dict.fromkeys(LISTS, list))
SEGMENT = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")


def key_error(key, value):
    """Return why one node key is invalid, or None."""
    kind = KEYS.get(key)
    if kind is None:
        return f'unknown key "{key}"'
    if not isinstance(value, kind) or (
        kind is list and not all(isinstance(item, str) for item in value)
    ):
        return f'"{key}" must be a {kind.__name__}'
    return None


def validate(path, spec, declared_before):
    """Return errors in one declared node; unknown keys are not built."""
    errors = []
    parent = path.rpartition("/")[0]
    if not all(SEGMENT.fullmatch(segment) for segment in path.split("/")):
        errors.append(f"{path}: use letters, digits, '.', '_' or '-' between slashes")
    if parent and parent not in declared_before:
        errors.append(f'{path}: declare the parent "{parent}" first')
    if "label" not in spec:
        errors.append(f"{path}: add a label")
    errors += [
        f"{path}: {error}"
        for key, value in spec.items()
        if (error := key_error(key, value))
    ]
    if "derive" in spec and spec["derive"] not in DERIVED:
        errors.append(f'{path}: unknown derive "{spec["derive"]}"')
    for condition in spec.get("conditions", []):
        if condition not in CONDITIONS:
            errors.append(f'{path}: unknown condition "{condition}"')
    return errors


def make_node(path, label, **fields):
    parent = path.rpartition("/")[0] or None
    result = {"path": path, "parent": parent, "label": label}
    result["required"] = fields.pop("required", False)
    for key in LISTS:
        result[key] = fields.pop(key, [])
    result["derive"] = fields.pop("derive", None)
    result["branch"] = fields.pop("empty", False) or result["derive"] is not None
    for key, _, _ in DERIVED.values():
        result[key] = fields.pop(key, None)
    return result


def build(root):
    """Return the nodes in tree order and the errors in their declaration."""
    declared = tomllib.loads((root / TREE).read_text())
    elements = derived_elements(root)
    derive_branches = {
        path: spec["derive"] for path, spec in declared.items() if "derive" in spec
    }
    used = set()
    nodes, errors = [], []
    for kind in set(derive_branches.values()):
        duplicates = [path for path, other in derive_branches.items() if other == kind]
        if len(duplicates) > 1:
            errors.append(
                f'derive "{kind}" has more than one branch: {", ".join(duplicates)}'
            )

    def add_derived(kind, path, segment):
        """Append the derived elements below one branch; return their count."""
        key = DERIVED[kind][0]
        count = 0
        for middle, name in sorted(elements[kind], key=lambda pair: pair[1]):
            if middle == segment:
                used.add((kind, middle, name))
                nodes.append(make_node(f"{path}/{name}", name, **{key: name}))
                count += 1
        return count

    for path, spec in declared.items():
        errors += validate(path, spec, {other["path"] for other in nodes})
        # Build from the valid keys, so that children report their own errors.
        valid = {key: value for key, value in spec.items() if not key_error(key, value)}
        nodes.append(make_node(path, **{"label": path, **valid}))
        parent, _, segment = path.rpartition("/")
        grandparent = parent.rpartition("/")[0]
        kind = spec.get("derive")
        if kind in DERIVED and DERIVED[kind][2] is None:
            add_derived(kind, path, None)
        kind = derive_branches.get(parent)
        if kind in DERIVED and DERIVED[kind][2] is not None:
            # A middle branch: an author or a marketplace.
            nodes[-1]["branch"] = True
            _, noun, middle = DERIVED[kind]
            if not add_derived(kind, path, segment):
                errors.append(f"{path}: no {noun} has this {middle}")
        elif parent in derive_branches or grandparent in derive_branches:
            errors.append(f"{path}: declare nothing below {parent}")
    for kind, pairs in elements.items():
        noun = DERIVED[kind][1]
        home = next((p for p, k in derive_branches.items() if k == kind), None)
        for middle, name in pairs:
            if (kind, middle, name) in used:
                continue
            hint = f": declare {home}/{middle}" if home and middle else ""
            errors.append(f'{noun} "{name}" has no tree node{hint}')
    parents = {built["parent"] for built in nodes}
    for built in nodes:
        built["branch"] = built["branch"] or built["path"] in parents
    return nodes, errors


def inventories(root):
    """Map each node key to its noun and the names its inventory declares."""
    tools = [tool["name"] for tool in read_json(root, TOOLS)["tools"]]
    links = []
    for line in (root / LINKS).read_text().splitlines():
        if line and not line.startswith("#"):
            source = line.split("|")[2]
            if source not in links:
                links.append(source)
    casks = re.findall(r'(?m)^cask "([^"]+)"', (root / BREWFILE).read_text())
    return {
        "tools": ("tool", tools),
        "links": ("managed link", links),
        "casks": ("macOS application", casks),
    }


def check(root, nodes):
    """Return one error line per mismatch between tree and inventories."""
    errors = []
    paths = {built["path"] for built in nodes}
    references = (*REFERENCES, *(key for key, _, _ in DERIVED.values()))
    for built in nodes:
        path = built["path"]
        for other in built["requires"]:
            if other not in paths:
                errors.append(f'{path}: requires "{other}", which is not a tree node')
        for name in built["files"]:
            if not (root / name).is_file():
                errors.append(f'{path}: file "{name}" does not exist')
        if not built["branch"] and not any(built[key] for key in references):
            errors.append(f"{path}: element has no inventory entry")
    for key, (noun, names) in inventories(root).items():
        claimed = {}
        for built in nodes:
            for name in built[key]:
                claimed.setdefault(name, []).append(built["path"])
        for name in names:
            if name not in claimed:
                errors.append(f'{noun} "{name}" has no tree node')
        for name, owners in claimed.items():
            if name not in names:
                errors.extend(
                    f'{owner}: {noun} "{name}" has no inventory entry'
                    for owner in owners
                )
            elif len(owners) > 1:
                errors.append(
                    f'{noun} "{name}" has more than one tree node: {", ".join(owners)}'
                )
    return errors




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
    "screen": "needs a screen",
    "sudo": "needs sudo",
    "darwin": "macOS only",
    "linux": "Linux only",
}
SESSION_DIRS = ("/usr/share/xsessions", "/usr/share/wayland-sessions")


class SelectionError(Exception):
    """A selection or a command path that must stop before any change."""


def lineage(path):
    """Yield the path and its ancestors, nearest first."""
    while path:
        yield path
        path = path.rpartition("/")[0]


def format_selection(entries):
    return ",".join(("" if include else "-") + path for path, include in entries.items())


def command(*words):
    """Print a public command in the syntax of the calling runner."""
    if os.environ.get("DOTFILES_RUNNER") == "make" and len(words) > 1:
        return f"make {words[0]} path={words[1]}"
    return " ".join((os.environ.get("DOTFILES_RUNNER") or "just", *words))


class Resolver:
    """Resolve the tree, the selection and the machine facts per node."""

    def __init__(self, nodes, facts=None):
        self.nodes = {node["path"]: node for node in nodes}
        self.order = [node["path"] for node in nodes]
        self.facts = facts or {}
        self.entries = {}
        self.elements = {path: [] for path in self.order}
        for node in nodes:
            if not node["branch"]:
                for path in lineage(node["parent"] or ""):
                    self.elements[path].append(node["path"])

    def required(self, path):
        if any(self.nodes[other]["required"] for other in lineage(path)):
            return True
        elements = self.elements[path]
        return bool(elements) and all(self.required(other) for other in elements)

    def inherited(self, path, entries):
        """Return the nearest stored choice above the path, or False."""
        for other in lineage(path.rpartition("/")[0]):
            if other in entries:
                return entries[other]
        return False

    def chosen(self, path):
        """Return whether the selection rules choose one node."""
        if path in self.entries:
            return self.required(path) or self.entries[path]
        return self.required(path) or self.inherited(path, self.entries)

    def count(self, path):
        """Return (chosen elements, all elements) below a node."""
        elements = self.elements[path]
        return sum(self.chosen(other) for other in elements), len(elements)

    def collect(self, path, key):
        """Return the values of a list key along the lineage, root first."""
        values = []
        for other in reversed(list(lineage(path))):
            values += [v for v in self.nodes[other][key] if v not in values]
        return values

    def status(self, path):
        """Return (state, reason): on, off, partial, condition or requires."""
        if self.elements[path]:
            chosen, total = self.count(path)
            state = "off" if not chosen else "on" if chosen == total else "partial"
        else:
            state = "on" if self.chosen(path) else "off"
        if state == "off":
            return state, ""
        unmet = [c for c in self.collect(path, "conditions") if not self.facts.get(c)]
        if unmet:
            return "condition", ", ".join(CONDITION_TEXT[c] for c in unmet)
        for other in self.collect(path, "requires"):
            if not self.usable(other, {path}):
                return "requires", f"requires {other}"
        return state, ""

    def usable(self, path, visiting):
        """Return whether a dependency installs: it or an element is on."""
        if path in visiting:
            return False
        visiting = visiting | {path}
        elements = self.elements[path] or [path]
        for element in elements:
            if not self.chosen(element):
                continue
            if any(not self.facts.get(c) for c in self.collect(element, "conditions")):
                continue
            if all(self.usable(other, visiting) for other in self.collect(element, "requires")):
                return True
        return False

    # Selection ----------------------------------------------------------

    def parse(self, text, where):
        """Return {path: include} from "a,-b/c"; raise SelectionError."""
        entries = {}
        for word in re.split(r"[\s,]+", text.strip()):
            if not word:
                continue
            include = not word.startswith("-")
            path = word.removeprefix("-")
            if path not in self.nodes:
                raise SelectionError(
                    f'Unknown install tree path "{path}" in {where}. '
                    f"Run: {command('groups')}"
                )
            if entries.get(path, include) != include:
                raise SelectionError(f'"{path}" is both selected and excluded in {where}')
            if not include and self.required(path):
                raise SelectionError(f"{path} is required; it cannot be excluded ({where})")
            entries[path] = include
        return entries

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
        paths = [p for group in groups or ["core"] for p in MIGRATION[group]]
        return dict.fromkeys([*paths, *MIGRATED], True)

    def normalize(self, entries):
        """Return the shortest entries in tree order with the same result."""
        result = {}
        for path in self.order:
            if path in entries and not self.required(path):
                if entries[path] != self.inherited(path, result):
                    result[path] = entries[path]
        return result

    def load(self, entries):
        self.entries = self.normalize(entries)

    def change(self, action, path):
        """Return the entries after `enable` or `disable` of one path."""
        if path not in self.nodes:
            raise SelectionError(
                f'Unknown install tree path "{path}". Run: {command("groups")}'
            )
        if action == "disable" and self.required(path):
            raise SelectionError(f"{path} is required; it cannot be disabled")
        entries = {
            other: include
            for other, include in self.entries.items()
            if other != path and not other.startswith(path + "/")
        }
        entries[path] = action == "enable"
        return self.normalize(entries)

    def old_groups(self):
        groups = ["core"]
        for group, branches in GROUP_BRANCHES.items():
            if any(self.count(branch)[0] for branch in branches):
                groups.append(group)
        return groups


def machine_facts():
    """Return the conditions this machine meets.

    DOTFILES_PLATFORM, DOTFILES_SCREEN and HAS_SUDO (true or false) replace
    the detection, for example in tests.
    """
    platform = os.environ.get("DOTFILES_PLATFORM") or (
        "darwin" if sys.platform == "darwin" else "linux"
    )
    screen = os.environ.get("DOTFILES_SCREEN")
    if screen:
        has_screen = screen == "yes"
    else:
        # An installed graphical environment counts, also over SSH.
        has_screen = platform == "darwin" or any(
            any(Path(directory).glob("*.desktop")) for directory in SESSION_DIRS
        )
    sudo = os.environ.get("HAS_SUDO")
    if sudo in ("true", "false"):
        has_sudo = sudo == "true"
    else:
        has_sudo = bool(shutil.which("sudo")) and (
            subprocess.run(
                ["sudo", "-n", "true"], capture_output=True, check=False
            ).returncode
            == 0
        )
    return {
        "screen": has_screen,
        "sudo": has_sudo,
        "darwin": platform == "darwin",
        "linux": platform == "linux",
    }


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
        lines.append(f"    {color}{MARKS[state]}{styles.reset} {text}{styles.dim}{note}{styles.reset}".rstrip())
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
        print(f"{styles.bold}dotfiles - {chosen} of {total} elements selected{styles.reset}")
        print("\n".join(render_rows(resolver, top, styles)))
        return
    print(f"{styles.bold}Install tree - {chosen} of {total} elements selected{styles.reset}")
    print("\n".join(render_rows(resolver, tree_paths(resolver), styles)))
    print(
        f"\nChange: {command('enable', '<path>')}, {command('disable', '<path>')}"
    )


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


def main():
    parser = argparse.ArgumentParser(description=(__doc__ or "").partition("\n")[0])
    root = argparse.ArgumentParser(add_help=False)
    root.add_argument(
        "--root", type=Path, default=Path(__file__).resolve().parents[1]
    )
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("json", parents=[root])
    commands.add_parser("check", parents=[root])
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
    args = parser.parse_args()

    nodes, errors = build(args.root)
    if args.command in ("json", "check"):
        errors += check(args.root, nodes)
    if errors:
        sys.exit("\n".join(f"[ERROR] {TREE}: {error}" for error in errors))
    if args.command == "json":
        json.dump({"nodes": nodes}, sys.stdout, indent=2)
        print()
    if args.command in ("json", "check"):
        return

    facts = machine_facts() if args.command == "show" else None
    resolver = Resolver(nodes, facts)
    try:
        if args.selection is not None:
            entries = resolver.parse(args.selection, f"{SETTING} ({args.env_file})")
        else:
            entries = resolver.migrate(args.groups, args.env_file)
        resolver.load(entries)
        if args.command == "select":
            print(f"groups\t{' '.join(resolver.old_groups())}")
            print(f"before\t{format_selection(resolver.entries)}")
            if args.enable or args.disable:
                action = "enable" if args.enable else "disable"
                resolver.load(resolver.change(action, args.enable or args.disable))
                print(f"groups\t{' '.join(resolver.old_groups())}")
            print(f"selection\t{format_selection(resolver.entries)}")
        elif args.command == "show":
            show(resolver, args.view, Styles(args.color))
        else:
            for path, label in choices(resolver, args.action):
                print(f"{path}\t{label}")
    except SelectionError as error:
        sys.exit(f"[ERROR] {error}")


if __name__ == "__main__":
    main()
