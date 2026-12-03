import json
import re
import shutil
import subprocess
import sys
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from enum import StrEnum
from pathlib import Path
from types import MappingProxyType
from typing import NewType, TypedDict, TypeVar, cast

import tomllib

_TREE = "config/install-tree.toml"
_SKILLS = ".agents/skill-lock.json"
_PLUGINS = ".agents/plugin-manifest.json"
_MCP = ".agents/mcp-servers.json"
_TOOLS = ".agents/tool-versions.json"
_LINKS = "config/managed-links.tsv"
_BREWFILE = "Brewfile"
_LINUX_APPS = "config/linux-apps.json"

_REFERENCES = ("tools", "links", "casks", "files")
_LISTS = ("conditions", "requires", *_REFERENCES)
_CONDITIONS = ("screen", "sudo", "darwin", "linux")
_SESSION_DIRS = ("/usr/share/xsessions", "/usr/share/wayland-sessions")

_T = TypeVar("_T")

InstallPath = NewType("InstallPath", str)


class Platform(StrEnum):
    DARWIN = "darwin"
    LINUX = "linux"


class Condition(StrEnum):
    SCREEN = "screen"
    SUDO = "sudo"
    DARWIN = "darwin"
    LINUX = "linux"


class SelectionAction(StrEnum):
    ENABLE = "enable"
    DISABLE = "disable"


class ArtifactKind(StrEnum):
    LINKS = "links"
    BREWFILE = "brewfile"


@dataclass(frozen=True)
class InstallNode:
    path: InstallPath
    label: str
    required: bool
    branch: bool
    conditions: tuple[Condition, ...]
    requires: tuple[InstallPath, ...]
    tools: tuple[str, ...]
    links: tuple[str, ...]
    casks: tuple[str, ...]
    files: tuple[str, ...]
    skill: str | None
    plugin: str | None
    mcp: str | None


@dataclass(frozen=True)
class InstallTree:
    nodes: tuple[InstallNode, ...]
    by_path: Mapping[InstallPath, InstallNode]


@dataclass(frozen=True)
class _LoadedTree(InstallTree):
    """A tree loaded from a checkout, with package metadata of its tools and apps."""

    system_packages: Mapping[str, Mapping[str, str]] = field(
        default_factory=dict, compare=False
    )
    linux_apps: Mapping[str, Mapping[str, object]] = field(
        default_factory=dict, compare=False
    )


def _system_packages(tree: InstallTree) -> Mapping[str, Mapping[str, str]]:
    return tree.system_packages if isinstance(tree, _LoadedTree) else {}


def _linux_apps(tree: InstallTree) -> Mapping[str, Mapping[str, object]]:
    return tree.linux_apps if isinstance(tree, _LoadedTree) else {}


@dataclass(frozen=True)
class Selection:
    entries: Mapping[InstallPath, bool]

    def format(self) -> str:
        return ",".join(
            ("" if include else "-") + path for path, include in self.entries.items()
        )


@dataclass(frozen=True)
class MachineFacts:
    screen: bool
    sudo: bool
    platform: Platform

    @classmethod
    def detect(cls, env: Mapping[str, str]) -> "MachineFacts":
        platform = Platform(
            env.get("DOTFILES_PLATFORM")
            or (Platform.DARWIN if sys.platform == "darwin" else Platform.LINUX)
        )
        screen = env.get("DOTFILES_SCREEN")
        if screen:
            has_screen = screen == "yes"
        else:
            has_screen = platform is Platform.DARWIN or any(
                any(Path(directory).glob("*.desktop"))
                for directory in _SESSION_DIRS
            )
        sudo = env.get("HAS_SUDO")
        if sudo in ("true", "false"):
            has_sudo = sudo == "true"
        else:
            has_sudo = bool(shutil.which("sudo")) and (
                subprocess.run(
                    ["sudo", "-n", "true"], capture_output=True, check=False
                ).returncode
                == 0
            )
        return cls(screen=has_screen, sudo=has_sudo, platform=platform)


@dataclass(frozen=True)
class Selected:
    pass


@dataclass(frozen=True)
class NotSelected:
    pass


@dataclass(frozen=True)
class ConditionUnmet:
    conditions: tuple[Condition, ...]
    # The command that installs the node's system packages with sudo.
    admin_command: str | None = None


@dataclass(frozen=True)
class DependencyUnmet:
    dependency: InstallPath


ResolutionState = Selected | NotSelected | ConditionUnmet | DependencyUnmet


@dataclass(frozen=True)
class NodeResolution:
    node: InstallNode
    state: ResolutionState
    chosen_elements: int
    total_elements: int


@dataclass(frozen=True)
class ResolvedTree:
    selection: Selection
    facts: MachineFacts
    nodes: tuple[NodeResolution, ...]


@dataclass
class InvalidTree(Exception):  # noqa: N818 - fixed public contract
    errors: tuple[str, ...]

    def __str__(self) -> str:
        return "\n".join(self.errors)


@dataclass
class InvalidSelection(Exception):  # noqa: N818 - fixed public contract
    message: str

    def __str__(self) -> str:
        return self.message


class UnknownInstallPath(InvalidSelection):
    """Internal legacy error type until issue #115 removes the bridge."""


@dataclass
class PickerUnavailable(Exception):  # noqa: N818 - fixed public contract
    reason: str

    def __str__(self) -> str:
        return self.reason


def _read_json(root: Path, name: str) -> object:
    try:
        return json.loads((root / name).read_text())
    except (OSError, json.JSONDecodeError) as error:
        raise InvalidTree((f"{name}: {error}",)) from None


def _invalid_json(name: str) -> InvalidTree:
    return InvalidTree((f"{name}: invalid JSON structure",))


def _json_object(root: Path, name: str) -> dict[str, object]:
    value = _read_json(root, name)
    if not isinstance(value, dict) or not all(isinstance(key, str) for key in value):
        raise _invalid_json(name)
    return cast(dict[str, object], value)


def _string_object(value: object, name: str) -> dict[str, str]:
    if not isinstance(value, dict) or not all(
        isinstance(key, str) and isinstance(item, str) for key, item in value.items()
    ):
        raise _invalid_json(name)
    return cast(dict[str, str], value)


def _skill_author(entry: Mapping[str, str]) -> str:
    parts = entry["skillPath"].split("/")
    if parts[0] == "harness" and len(parts) > 2:
        return parts[1]
    return entry["source"].split("/")[0]


def _plugin_marketplace(entry: Mapping[str, str]) -> str:
    if "claude" in entry:
        return entry["claude"].rpartition("@")[2]
    return "openai-curated"


def _derived_elements(root: Path) -> dict[str, list[tuple[str | None, str]]]:
    skills_json = _json_object(root, _SKILLS)
    skills_value = skills_json.get("skills")
    if not isinstance(skills_value, dict):
        raise _invalid_json(_SKILLS)
    skills: list[tuple[str | None, str]] = []
    for name, value in skills_value.items():
        if not isinstance(name, str):
            raise _invalid_json(_SKILLS)
        entry = _string_object(value, _SKILLS)
        if "skillPath" not in entry or "source" not in entry:
            raise _invalid_json(_SKILLS)
        skills.append((_skill_author(entry), name))

    plugins_json = _json_object(root, _PLUGINS)
    plugins_value = plugins_json.get("plugins")
    if not isinstance(plugins_value, dict):
        raise _invalid_json(_PLUGINS)
    plugins: list[tuple[str | None, str]] = []
    for name, value in plugins_value.items():
        if not isinstance(name, str):
            raise _invalid_json(_PLUGINS)
        plugins.append((_plugin_marketplace(_string_object(value, _PLUGINS)), name))
    codex_plugins = plugins_json.get("codexPlugins", [])
    if not isinstance(codex_plugins, list) or not all(
        isinstance(spec, str) for spec in codex_plugins
    ):
        raise _invalid_json(_PLUGINS)
    for spec in codex_plugins:
        name, _, marketplace = spec.rpartition("@")
        if (marketplace, name) not in plugins:
            plugins.append((marketplace, name))
    mcp_json = _json_object(root, _MCP)
    mcp: list[tuple[str | None, str]] = [(None, name) for name in mcp_json]
    return {"skills": skills, "plugins": plugins, "mcp": mcp}


_DERIVED = {
    "skills": ("skill", "skill", "author"),
    "plugins": ("plugin", "plugin", "marketplace"),
    "mcp": ("mcp", "MCP server", None),
}
_KEYS = {"label": str, "required": bool, "derive": str, "empty": bool}
_KEYS.update(dict.fromkeys(_LISTS, list))
_SEGMENT = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")


class _RawNode(TypedDict):
    path: str
    parent: str | None
    label: str
    required: bool
    branch: bool
    conditions: list[str]
    requires: list[str]
    tools: list[str]
    links: list[str]
    casks: list[str]
    files: list[str]
    derive: str | None
    skill: str | None
    plugin: str | None
    mcp: str | None


def _key_error(key: str, value: object) -> str | None:
    kind = _KEYS.get(key)
    if kind is None:
        return f'unknown key "{key}"'
    if not isinstance(value, kind) or (
        kind is list
        and isinstance(value, list)
        and not all(isinstance(item, str) for item in value)
    ):
        return f'"{key}" must be a {kind.__name__}'
    return None


def _validate(
    path: str, spec: Mapping[str, object], declared_before: set[str]
) -> list[str]:
    errors = []
    parent = path.rpartition("/")[0]
    if not all(_SEGMENT.fullmatch(segment) for segment in path.split("/")):
        errors.append(f"{path}: use letters, digits, '.', '_' or '-' between slashes")
    if parent and parent not in declared_before:
        errors.append(f'{path}: declare the parent "{parent}" first')
    if "label" not in spec:
        errors.append(f"{path}: add a label")
    errors += [
        f"{path}: {error}"
        for key, value in spec.items()
        if (error := _key_error(key, value))
    ]
    if "derive" in spec and spec["derive"] not in _DERIVED:
        errors.append(f'{path}: unknown derive "{spec["derive"]}"')
    conditions = spec.get("conditions", [])
    if isinstance(conditions, list):
        for condition in conditions:
            if condition not in _CONDITIONS:
                errors.append(f'{path}: unknown condition "{condition}"')
    return errors


def _make_node(path: str, label: str, **fields: object) -> _RawNode:
    parent = path.rpartition("/")[0] or None
    return _RawNode(
        path=path,
        parent=parent,
        label=label,
        required=cast(bool, fields.pop("required", False)),
        branch=cast(bool, fields.pop("empty", False))
        or fields.get("derive") is not None,
        conditions=cast(list[str], fields.pop("conditions", [])),
        requires=cast(list[str], fields.pop("requires", [])),
        tools=cast(list[str], fields.pop("tools", [])),
        links=cast(list[str], fields.pop("links", [])),
        casks=cast(list[str], fields.pop("casks", [])),
        files=cast(list[str], fields.pop("files", [])),
        derive=cast(str | None, fields.pop("derive", None)),
        skill=cast(str | None, fields.pop("skill", None)),
        plugin=cast(str | None, fields.pop("plugin", None)),
        mcp=cast(str | None, fields.pop("mcp", None)),
    )


def _build_tree(root: Path) -> tuple[list[_RawNode], list[str]]:
    declared = tomllib.loads((root / _TREE).read_text())
    elements = _derived_elements(root)
    derive_branches = {
        path: spec["derive"]
        for path, spec in declared.items()
        if isinstance(spec.get("derive"), str)
    }
    used: set[tuple[str, str | None, str]] = set()
    nodes: list[_RawNode] = []
    errors: list[str] = []
    for kind in set(derive_branches.values()):
        duplicates = [path for path, other in derive_branches.items() if other == kind]
        if len(duplicates) > 1:
            errors.append(
                f'derive "{kind}" has more than one branch: {", ".join(duplicates)}'
            )

    def add_derived(kind: str, path: str, segment: str | None) -> int:
        key = _DERIVED[kind][0]
        count = 0
        for middle, name in sorted(elements[kind], key=lambda pair: pair[1]):
            if middle == segment:
                used.add((kind, middle, name))
                nodes.append(_make_node(f"{path}/{name}", name, **{key: name}))
                count += 1
        return count

    for path, spec in declared.items():
        errors += _validate(path, spec, {str(other["path"]) for other in nodes})
        valid = {
            key: value for key, value in spec.items() if not _key_error(key, value)
        }
        nodes.append(_make_node(path, **{"label": path, **valid}))
        parent, _, segment = path.rpartition("/")
        grandparent = parent.rpartition("/")[0]
        kind = spec.get("derive")
        if kind in _DERIVED and _DERIVED[kind][2] is None:
            add_derived(kind, path, None)
        kind = derive_branches.get(parent)
        if kind in _DERIVED and _DERIVED[kind][2] is not None:
            nodes[-1]["branch"] = True
            _, noun, middle = _DERIVED[kind]
            if not add_derived(kind, path, segment):
                errors.append(f"{path}: no {noun} has this {middle}")
        elif parent in derive_branches or grandparent in derive_branches:
            errors.append(f"{path}: declare nothing below {parent}")
    for kind, pairs in elements.items():
        noun = _DERIVED[kind][1]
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


def _read_system_packages(root: Path) -> dict[str, dict[str, str]]:
    """Map each system tool to its package name per package manager.

    The inventory check reports an invalid inventory; this reader skips it.
    """
    try:
        tools = json.loads((root / _TOOLS).read_text()).get("tools")
    except (OSError, ValueError, AttributeError):
        return {}
    packages: dict[str, dict[str, str]] = {}
    for value in tools if isinstance(tools, list) else []:
        if not isinstance(value, dict) or value.get("scope") != "system":
            continue
        name, names = value.get("name"), value.get("packages")
        if isinstance(name, str) and isinstance(names, dict):
            packages[name] = {
                manager: package
                for manager, package in names.items()
                if isinstance(manager, str) and isinstance(package, str)
            }
    return packages


def _read_linux_apps(root: Path) -> dict[str, dict[str, object]]:
    """Map each Linux-supported cask to its apt/snap metadata.

    The inventory check reports an invalid inventory; this reader skips it.
    """
    try:
        apps = json.loads((root / _LINUX_APPS).read_text()).get("apps")
    except (OSError, ValueError, AttributeError):
        return {}
    if not isinstance(apps, dict):
        return {}
    result: dict[str, dict[str, object]] = {}
    for cask, spec in apps.items():
        if isinstance(cask, str) and isinstance(spec, dict):
            result[cask] = dict(spec)
    return result


def _validate_linux_apps(
    root: Path, nodes: list[_RawNode], brew_casks: set[str]
) -> list[str]:
    apps_json = _json_object(root, _LINUX_APPS)
    apps_value = apps_json.get("apps")
    if not isinstance(apps_value, dict):
        raise _invalid_json(_LINUX_APPS)
    apps: dict[str, dict[str, object]] = {}
    errors: list[str] = []
    for cask, spec in apps_value.items():
        if not isinstance(cask, str) or not isinstance(spec, dict):
            raise _invalid_json(_LINUX_APPS)
        apt_pkg = spec.get("apt")
        snap_pkg = spec.get("snap")
        snap_classic = spec.get("snapClassic", False)
        commands = spec.get("commands")
        if (apt_pkg is not None and (not isinstance(apt_pkg, str) or not apt_pkg)) or (
            snap_pkg is not None and (not isinstance(snap_pkg, str) or not snap_pkg)
        ):
            raise _invalid_json(_LINUX_APPS)
        if not isinstance(snap_classic, bool):
            raise _invalid_json(_LINUX_APPS)
        if (
            not isinstance(commands, list)
            or not commands
            or not all(isinstance(cmd, str) and cmd for cmd in commands)
        ):
            raise _invalid_json(_LINUX_APPS)
        if not apt_pkg and not snap_pkg:
            errors.append(
                f'{_LINUX_APPS}: "{cask}" must declare an "apt" or "snap" package'
            )
        apps[cask] = dict(spec)

    by_path = {built["path"]: built for built in nodes}

    def is_darwin_only(path: str) -> bool:
        current = path
        while current:
            if "darwin" in by_path[current]["conditions"]:
                return True
            current = current.rpartition("/")[0]
        return False

    linux_casks: set[str] = set()
    for built in nodes:
        if not built["casks"]:
            continue
        darwin_only = is_darwin_only(built["path"])
        for cask in built["casks"]:
            if cask not in brew_casks:
                continue
            if darwin_only:
                if cask in apps:
                    errors.append(
                        f'{built["path"]}: darwin-only app "{cask}" must not appear in {_LINUX_APPS}'
                    )
            else:
                linux_casks.add(cask)
                if cask not in apps:
                    errors.append(
                        f'{built["path"]}: Linux app "{cask}" has no entry in {_LINUX_APPS} (or declare conditions = ["darwin"])'
                    )
    for cask in apps:
        if cask not in linux_casks:
            errors.append(f'{_LINUX_APPS}: Linux app "{cask}" has no non-darwin tree node')
    return errors


def _inventories(root: Path) -> dict[str, tuple[str, list[str]]]:
    tools_json = _json_object(root, _TOOLS)
    tools_value = tools_json.get("tools")
    if not isinstance(tools_value, list):
        raise _invalid_json(_TOOLS)
    tools = []
    for value in tools_value:
        if not isinstance(value, dict) or not isinstance(value.get("name"), str):
            raise _invalid_json(_TOOLS)
        tools.append(cast(str, value["name"]))
    links = []
    for line in (root / _LINKS).read_text().splitlines():
        if line and not line.startswith("#"):
            source = line.split("|")[2]
            if source not in links:
                links.append(source)
    casks = re.findall(r'(?m)^cask "([^"]+)"', (root / _BREWFILE).read_text())
    return {
        "tools": ("tool", tools),
        "links": ("managed link", links),
        "casks": ("macOS application", casks),
    }


def _check_tree(root: Path, nodes: list[_RawNode]) -> list[str]:
    errors = []
    paths = {built["path"] for built in nodes}
    references = (*_REFERENCES, *(key for key, _, _ in _DERIVED.values()))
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
    inventories = _inventories(root)
    for key, (noun, names) in inventories.items():
        claimed: dict[str, list[str]] = {}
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
    errors.extend(_validate_linux_apps(root, nodes, set(inventories["casks"][1])))
    return errors


def _typed_node(node: _RawNode) -> InstallNode:
    return InstallNode(
        path=InstallPath(node["path"]),
        label=node["label"],
        required=node["required"],
        branch=node["branch"],
        conditions=tuple(Condition(value) for value in node["conditions"]),
        requires=tuple(InstallPath(value) for value in node["requires"]),
        tools=tuple(node["tools"]),
        links=tuple(node["links"]),
        casks=tuple(node["casks"]),
        files=tuple(node["files"]),
        skill=node["skill"],
        plugin=node["plugin"],
        mcp=node["mcp"],
    )


def load_tree_parts(
    root: Path, *, check_inventories: bool
) -> tuple[list[_RawNode], InstallTree]:
    """Internal legacy bridge until issue #115 removes raw nodes."""
    raw_nodes, errors = _build_tree(root)
    if check_inventories:
        errors += _check_tree(root, raw_nodes)
    if errors:
        raise InvalidTree(tuple(f"{_TREE}: {error}" for error in errors))
    nodes = tuple(_typed_node(node) for node in raw_nodes)
    return raw_nodes, _LoadedTree(
        nodes=nodes,
        by_path=MappingProxyType({node.path: node for node in nodes}),
        system_packages=MappingProxyType(_read_system_packages(root)),
        linux_apps=MappingProxyType(_read_linux_apps(root)),
    )


def load_tree(root: Path) -> InstallTree:
    _, tree = load_tree_parts(root, check_inventories=True)
    return tree


class TreeResolver:
    """Internal legacy bridge until issue #115 removes resolver access."""

    def __init__(self, tree: InstallTree, entries: Mapping[InstallPath, bool]):
        self.tree = tree
        self.entries = entries
        elements: dict[InstallPath, list[InstallPath]] = {
            node.path: [] for node in tree.nodes
        }
        for node in tree.nodes:
            if node.branch:
                continue
            for path in self.lineage(node.path)[1:]:
                elements[path].append(node.path)
        self.elements = {
            path: tuple(descendants) for path, descendants in elements.items()
        }

    @staticmethod
    def lineage(path: InstallPath) -> tuple[InstallPath, ...]:
        result = []
        value = str(path)
        while value:
            result.append(InstallPath(value))
            value = value.rpartition("/")[0]
        return tuple(result)

    def required(self, path: InstallPath) -> bool:
        if any(self.tree.by_path[other].required for other in self.lineage(path)):
            return True
        elements = self.elements[path]
        return bool(elements) and all(self.required(other) for other in elements)

    def inherited(self, path: InstallPath, entries: Mapping[InstallPath, bool]) -> bool:
        parent = InstallPath(str(path).rpartition("/")[0])
        for other in self.lineage(parent):
            if other in entries:
                return entries[other]
        return False

    def chosen(self, path: InstallPath) -> bool:
        if path in self.entries:
            return self.required(path) or self.entries[path]
        return self.required(path) or self.inherited(path, self.entries)

    def count(self, path: InstallPath) -> tuple[int, int]:
        elements = self.elements[path]
        return sum(self.chosen(other) for other in elements), len(elements)

    def _collect(
        self,
        path: InstallPath,
        values_for: Callable[[InstallNode], tuple[_T, ...]],
    ) -> tuple[_T, ...]:
        values: list[_T] = []
        for other in reversed(self.lineage(path)):
            for value in values_for(self.tree.by_path[other]):
                if value not in values:
                    values.append(value)
        return tuple(values)

    def collect_conditions(self, path: InstallPath) -> tuple[Condition, ...]:
        return self._collect(path, lambda node: node.conditions)

    def collect_requires(self, path: InstallPath) -> tuple[InstallPath, ...]:
        return self._collect(path, lambda node: node.requires)

    def normalize(
        self, entries: Mapping[InstallPath, bool]
    ) -> Mapping[InstallPath, bool]:
        result: dict[InstallPath, bool] = {}
        for node in self.tree.nodes:
            path = node.path
            if (
                path in entries
                and not self.required(path)
                and entries[path] != self.inherited(path, result)
            ):
                result[path] = entries[path]
        return MappingProxyType(result)

    def usable(
        self, path: InstallPath, facts: MachineFacts, visiting: set[InstallPath]
    ) -> bool:
        if path in visiting:
            return False
        visiting = visiting | {path}
        elements = self.elements[path] or (path,)
        for element in elements:
            if not self.chosen(element):
                continue
            node = self.tree.by_path[element]
            conditions = self.collect_conditions(element)
            if _unmet_conditions(self.tree, node, conditions, facts):
                continue
            requires = self.collect_requires(element)
            if all(self.usable(other, facts, visiting) for other in requires):
                return True
        return False


def parse_selection(tree: InstallTree, raw: str, env_file: str) -> Selection:
    entries: dict[InstallPath, bool] = {}
    resolver = TreeResolver(tree, entries)
    where = f"DOTFILES_SELECTION ({env_file})"
    for word in re.split(r"[\s,]+", raw.strip()):
        if not word:
            continue
        include = not word.startswith("-")
        path = InstallPath(word.removeprefix("-"))
        if path not in tree.by_path:
            raise UnknownInstallPath(f'Unknown install tree path "{path}" in {where}')
        if entries.get(path, include) != include:
            raise InvalidSelection(f'"{path}" is both selected and excluded in {where}')
        if not include and resolver.required(path):
            raise InvalidSelection(
                f"{path} is required; it cannot be excluded ({where})"
            )
        entries[path] = include
    return Selection(resolver.normalize(entries))


def change_selection(
    tree: InstallTree,
    selection: Selection,
    action: SelectionAction,
    path: InstallPath,
) -> Selection:
    resolver = TreeResolver(tree, selection.entries)
    if path not in tree.by_path:
        raise UnknownInstallPath(f'Unknown install tree path "{path}"')
    if action is SelectionAction.DISABLE and resolver.required(path):
        raise InvalidSelection(f"{path} is required; it cannot be disabled")
    entries = {
        other: include
        for other, include in selection.entries.items()
        if other != path and not str(other).startswith(f"{path}/")
    }
    entries[path] = action is SelectionAction.ENABLE
    return Selection(resolver.normalize(entries))


def _condition_met(condition: Condition, facts: MachineFacts) -> bool:
    return {
        Condition.SCREEN: facts.screen,
        Condition.SUDO: facts.sudo,
        Condition.DARWIN: facts.platform is Platform.DARWIN,
        Condition.LINUX: facts.platform is Platform.LINUX,
    }[condition]


def _darwin_no_sudo(tree: InstallTree, node: InstallNode) -> bool:
    if node.casks:
        return True
    packages = _system_packages(tree)
    return bool(node.tools) and all(
        bool(packages.get(tool, {}).get("brew")) for tool in node.tools
    )


def _unmet_conditions(
    tree: InstallTree,
    node: InstallNode,
    conditions: tuple[Condition, ...],
    facts: MachineFacts,
) -> tuple[Condition, ...]:
    unmet: list[Condition] = []
    for condition in conditions:
        if (
            condition is Condition.SUDO
            and facts.platform is Platform.DARWIN
            and Condition.DARWIN not in conditions
            and _darwin_no_sudo(tree, node)
        ):
            continue
        if not _condition_met(condition, facts):
            unmet.append(condition)
    if Condition.DARWIN in unmet or Condition.LINUX in unmet:
        unmet = [c for c in unmet if c is not Condition.SUDO]
    return tuple(unmet)


def _linux_app_admin_command(spec: Mapping[str, object]) -> str | None:
    apt_pkg = spec.get("apt") if isinstance(spec.get("apt"), str) else None
    snap_pkg = spec.get("snap") if isinstance(spec.get("snap"), str) else None
    snap_flag = " --classic" if spec.get("snapClassic") is True else ""
    if apt_pkg and shutil.which("apt-get"):
        return f"sudo apt-get install -y {apt_pkg}"
    if snap_pkg and shutil.which("snap"):
        return f"sudo snap install{snap_flag} {snap_pkg}"
    if apt_pkg:
        return f"sudo apt-get install -y {apt_pkg}"
    if snap_pkg:
        return f"sudo snap install{snap_flag} {snap_pkg}"
    return None


def _linux_admin_command(tree: InstallTree, node: InstallNode) -> str | None:
    if node.tools:
        manager = "apt-get"
        for candidate in ("apt-get", "dnf", "pacman"):
            if shutil.which(candidate):
                manager = candidate
                break
        pkg_key = "apt" if manager == "apt-get" else manager
        names = _system_packages(tree)
        packages = [names.get(tool, {}).get(pkg_key, tool) for tool in node.tools]
        joined = " ".join(packages)
        if manager == "dnf":
            return f"sudo dnf install -y {joined}"
        if manager == "pacman":
            return f"sudo pacman -S --noconfirm {joined}"
        return f"sudo apt-get install -y {joined}"
    if node.casks:
        apps = _linux_apps(tree)
        commands = [
            cmd
            for cask in node.casks
            if (spec := apps.get(cask)) is not None
            and (cmd := _linux_app_admin_command(spec)) is not None
        ]
        return " && ".join(commands) if commands else None
    return None


def _admin_command(
    tree: InstallTree,
    node: InstallNode,
    unmet: tuple[Condition, ...],
    facts: MachineFacts,
) -> str | None:
    if unmet == (Condition.SUDO,) and facts.platform is Platform.LINUX:
        return _linux_admin_command(tree, node)
    return None


def resolve_tree(
    tree: InstallTree, selection: Selection, facts: MachineFacts
) -> ResolvedTree:
    return resolve_tree_with(
        tree, selection, facts, TreeResolver(tree, selection.entries)
    )


def resolve_tree_with(
    tree: InstallTree,
    selection: Selection,
    facts: MachineFacts,
    resolver: TreeResolver,
) -> ResolvedTree:
    """Internal legacy bridge that reuses an existing resolver."""
    nodes = []
    for node in tree.nodes:
        chosen, total = resolver.count(node.path)
        if not (chosen if total else resolver.chosen(node.path)):
            state: ResolutionState = NotSelected()
        else:
            all_conditions = resolver.collect_conditions(node.path)
            conditions = _unmet_conditions(tree, node, all_conditions, facts)
            if conditions:
                state = ConditionUnmet(
                    conditions,
                    _admin_command(tree, node, conditions, facts),
                )
            else:
                dependency = next(
                    (
                        other
                        for other in resolver.collect_requires(node.path)
                        if not resolver.usable(other, facts, {node.path})
                    ),
                    None,
                )
                state = DependencyUnmet(dependency) if dependency else Selected()
        nodes.append(NodeResolution(node, state, chosen, total))
    return ResolvedTree(selection, facts, tuple(nodes))


_LINK_TARGETS: Mapping[str, tuple[tuple[str, str], ...]] = MappingProxyType(
    {
        ".p10k.zsh": (("all", ".p10k.zsh"),),
        ".zshrc": (("all", ".zshrc"),),
        ".aliases": (("all", ".aliases"),),
        ".tmux.conf": (("all", ".tmux.conf"),),
        "config/ghostty/config.ghostty": (
            (
                "darwin",
                "Library/Application Support/com.mitchellh.ghostty/config.ghostty",
            ),
        ),
        "config/git/config": (("all", ".config/git/config"),),
        "config/git/config-personal": (("all", ".config/git/config-personal"),),
        "config/git/ignore": (("all", ".config/git/ignore"),),
        "config/gh/config.yml": (("all", ".config/gh/config.yml"),),
        "config/nvim": (("all", ".config/nvim"),),
        ".vimrc": (("all", ".vimrc"),),
        "config/Code/settings.json": (
            ("darwin", "Library/Application Support/Code/User/settings.json"),
            ("linux", ".config/Code/User/settings.json"),
        ),
        "config/Code/keybindings.json": (
            ("darwin", "Library/Application Support/Code/User/keybindings.json"),
            ("linux", ".config/Code/User/keybindings.json"),
        ),
        "config/mise/conf.d/00-settings.toml": (
            ("all", ".config/mise/conf.d/00-settings.toml"),
        ),
        "pythonrc.py": (("all", ".pythonrc.py"),),
        "config/ruff": (("all", ".config/ruff"),),
        "config/claude/CLAUDE.md": (("all", ".claude/CLAUDE.md"),),
        "config/claude/statusline-command.sh": (
            ("all", ".claude/statusline-command.sh"),
        ),
        "config/claude/settings.local.json": (("all", ".claude/settings.local.json"),),
        "config/claude/output-styles": (("all", ".claude/output-styles"),),
        "config/claude/agents": (("all", ".claude/agents"),),
        "config/codex/AGENTS.md": (("all", ".codex/AGENTS.md"),),
        "config/pi/AGENTS.md": (("all", ".pi/agent/AGENTS.md"),),
        "config/summarize/config.json": (("all", ".summarize/config.json"),),
    }
)


def pick_selection(
    tree: InstallTree, initial: Selection, facts: MachineFacts
) -> Selection | None:
    from .picker import pick_selection as run_picker

    return run_picker(tree, initial, facts)


def generate_artifact(kind: ArtifactKind, root: Path, tree: InstallTree) -> str:
    if kind is ArtifactKind.LINKS:
        lines = [
            "# Generated by scripts/install-tree.py generate links. Do not edit by hand.",
            "# path|platform|source|target",
        ]
        errors: list[str] = []
        for node in tree.nodes:
            for source in node.links:
                entries = _LINK_TARGETS.get(source)
                if entries is None:
                    errors.append(
                        f'{_TREE}: {node.path}: managed link "{source}" has no target mapping'
                    )
                    continue
                for platform, target in entries:
                    lines.append(f"{node.path}|{platform}|{source}|{target}")
        if errors:
            raise InvalidTree(tuple(errors))
        return "\n".join(lines) + "\n"
    if kind is ArtifactKind.BREWFILE:
        lines = [
            "# Generated by scripts/install-tree.py generate brewfile. Do not edit by hand.",
        ]
        seen: dict[str, InstallPath] = {}
        errors = []
        casks: list[str] = []
        for node in tree.nodes:
            for cask in node.casks:
                if cask in seen:
                    errors.append(
                        f'{_TREE}: macOS application "{cask}" has more than one tree node: '
                        f"{seen[cask]}, {node.path}"
                    )
                    continue
                seen[cask] = node.path
                casks.append(cask)
        if errors:
            raise InvalidTree(tuple(errors))
        lines.extend(f'cask "{cask}"' for cask in sorted(casks))
        return "\n".join(lines) + "\n"
    raise NotImplementedError(f"{kind.value} generation is not implemented yet")
