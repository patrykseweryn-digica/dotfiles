"""Domain types, selection normalization, and pure install-tree resolution."""

import re
import shutil
import subprocess
import sys
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from enum import StrEnum
from pathlib import Path
from types import MappingProxyType
from typing import NewType, TypeVar

TREE_FILE = "config/install-tree.toml"

_SESSION_DIRS = ("/usr/share/xsessions", "/usr/share/wayland-sessions")
_LINUX_PACKAGE_MANAGERS = ("apt-get", "dnf", "pacman", "snap")
_EMPTY_PACKAGES: Mapping[str, Mapping[str, str]] = MappingProxyType({})
_EMPTY_LINUX_APPS: Mapping[str, Mapping[str, object]] = MappingProxyType({})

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
    default: bool = False


@dataclass(frozen=True)
class InstallTree:
    nodes: tuple[InstallNode, ...]
    by_path: Mapping[InstallPath, InstallNode]
    system_packages: Mapping[str, Mapping[str, str]] = field(
        default=_EMPTY_PACKAGES, compare=False
    )
    linux_apps: Mapping[str, Mapping[str, object]] = field(
        default=_EMPTY_LINUX_APPS, compare=False
    )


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
    available_tools: frozenset[str] = field(default_factory=frozenset, compare=False)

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
                any(Path(directory).glob("*.desktop")) for directory in _SESSION_DIRS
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
        available = frozenset(
            tool for tool in _LINUX_PACKAGE_MANAGERS if shutil.which(tool)
        )
        return cls(
            screen=has_screen,
            sudo=has_sudo,
            platform=platform,
            available_tools=available,
        )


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
    required: bool = field(default=False, compare=False)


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


@dataclass
class PickerUnavailable(Exception):  # noqa: N818 - fixed public contract
    reason: str

    def __str__(self) -> str:
        return self.reason


class TreeResolver:
    """Internal resolver core shared by resolution and picker."""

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
        return any(self.tree.by_path[p].default for p in self.lineage(path))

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
            if unmet_conditions(self.tree, node, conditions, facts):
                continue
            requires = self.collect_requires(element)
            if all(self.usable(other, facts, visiting) for other in requires):
                return True
        return False


# Branches that left the tree for good. A machine can still name one in its
# saved selection, and that must not stop its next sync.
RETIRED_BRANCHES = ("agents/plugins/openai-curated",)


def parse_selection(tree: InstallTree, raw: str, env_file: str) -> Selection:
    entries: dict[InstallPath, bool] = {}
    resolver = TreeResolver(tree, entries)
    where = f"DOTFILES_SELECTION ({env_file})"
    for word in re.split(r"[\s,]+", raw.strip()):
        if not word:
            continue
        include = not word.startswith("-")
        path = InstallPath(word.removeprefix("-"))
        if f"{path}/".startswith(tuple(f"{old}/" for old in RETIRED_BRANCHES)):
            continue
        if path not in tree.by_path:
            raise InvalidSelection(f'Unknown install tree path "{path}" in {where}')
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
    *,
    dependencies: bool = False,
) -> Selection:
    resolver = TreeResolver(tree, selection.entries)
    if path not in tree.by_path:
        raise InvalidSelection(f'Unknown install tree path "{path}"')
    if action is SelectionAction.DISABLE and resolver.required(path):
        raise InvalidSelection(f"{path} is required; it cannot be disabled")
    targets = resolver.elements[path] or (path,)
    if (
        dependencies
        and action is SelectionAction.ENABLE
        and all(resolver.chosen(item) for item in targets)
    ):
        return selection
    entries = {
        other: include
        for other, include in selection.entries.items()
        if other != path and not str(other).startswith(f"{path}/")
    }
    entries[path] = action is SelectionAction.ENABLE
    if dependencies and action is SelectionAction.ENABLE:
        pending = [item for item in targets if not resolver.chosen(item)]
        updated = TreeResolver(tree, entries)
        while pending:
            for dependency in resolver.collect_requires(pending.pop()):
                if not updated.chosen(dependency):
                    entries[dependency] = True
                    pending.append(dependency)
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
    packages = tree.system_packages
    return bool(node.tools) and all(
        bool(packages.get(tool, {}).get("brew")) for tool in node.tools
    )


def unmet_conditions(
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


def _linux_app_admin_command(
    spec: Mapping[str, object], available_tools: frozenset[str]
) -> str | None:
    apt_pkg = spec.get("apt") if isinstance(spec.get("apt"), str) else None
    snap_pkg = spec.get("snap") if isinstance(spec.get("snap"), str) else None
    snap_flag = " --classic" if spec.get("snapClassic") is True else ""
    if apt_pkg and "apt-get" in available_tools:
        return f"sudo apt-get install -y {apt_pkg}"
    if snap_pkg and "snap" in available_tools:
        return f"sudo snap install{snap_flag} {snap_pkg}"
    if apt_pkg:
        return f"sudo apt-get install -y {apt_pkg}"
    if snap_pkg:
        return f"sudo snap install{snap_flag} {snap_pkg}"
    return None


def _linux_admin_command(
    tree: InstallTree, node: InstallNode, facts: MachineFacts
) -> str | None:
    if node.tools:
        manager = "apt-get"
        for candidate in ("apt-get", "dnf", "pacman"):
            if candidate in facts.available_tools:
                manager = candidate
                break
        pkg_key = "apt" if manager == "apt-get" else manager
        names = tree.system_packages
        packages = [names.get(tool, {}).get(pkg_key, tool) for tool in node.tools]
        joined = " ".join(packages)
        if manager == "dnf":
            return f"sudo dnf install -y {joined}"
        if manager == "pacman":
            return f"sudo pacman -S --noconfirm {joined}"
        return f"sudo apt-get install -y {joined}"
    if node.casks:
        apps = tree.linux_apps
        commands = [
            cmd
            for cask in node.casks
            if (spec := apps.get(cask)) is not None
            and (cmd := _linux_app_admin_command(spec, facts.available_tools))
            is not None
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
        return _linux_admin_command(tree, node, facts)
    return None


def resolve_tree(
    tree: InstallTree,
    selection: Selection,
    facts: MachineFacts,
    *,
    since: Selection | None = None,
) -> ResolvedTree:
    resolver = TreeResolver(tree, selection.entries)
    previous = TreeResolver(tree, since.entries) if since is not None else None
    nodes = []
    for node in tree.nodes:
        chosen, total = resolver.count(node.path)
        if previous is not None:
            chosen -= previous.count(node.path)[0]
        newly_chosen = resolver.chosen(node.path) and not (
            previous and previous.chosen(node.path)
        )
        if not (chosen if total else newly_chosen):
            state: ResolutionState = NotSelected()
        else:
            all_conditions = resolver.collect_conditions(node.path)
            conditions = unmet_conditions(tree, node, all_conditions, facts)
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
        nodes.append(
            NodeResolution(
                node, state, chosen, total, required=resolver.required(node.path)
            )
        )
    return ResolvedTree(selection, facts, tuple(nodes))
