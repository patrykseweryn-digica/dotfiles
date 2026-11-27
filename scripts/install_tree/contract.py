from collections.abc import Mapping
from dataclasses import dataclass
from enum import StrEnum
from pathlib import Path
from typing import NewType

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
class Selection:
    entries: Mapping[InstallPath, bool]

    def format(self) -> str:
        raise NotImplementedError


@dataclass(frozen=True)
class MachineFacts:
    screen: bool
    sudo: bool
    platform: Platform

    @classmethod
    def detect(cls, env: Mapping[str, str]) -> "MachineFacts":
        raise NotImplementedError


@dataclass(frozen=True)
class Selected:
    pass


@dataclass(frozen=True)
class NotSelected:
    pass


@dataclass(frozen=True)
class ConditionUnmet:
    conditions: tuple[Condition, ...]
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
class InvalidTree(Exception):
    errors: tuple[str, ...]


@dataclass
class InvalidSelection(Exception):
    message: str


@dataclass
class PickerUnavailable(Exception):
    reason: str


def load_tree(root: Path) -> InstallTree:
    raise NotImplementedError


def parse_selection(
    tree: InstallTree, raw: str, env_file: str
) -> Selection:
    raise NotImplementedError


def change_selection(
    tree: InstallTree,
    selection: Selection,
    action: SelectionAction,
    path: InstallPath,
) -> Selection:
    raise NotImplementedError


def resolve_tree(
    tree: InstallTree, selection: Selection, facts: MachineFacts
) -> ResolvedTree:
    raise NotImplementedError


def pick_selection(
    tree: InstallTree, initial: Selection, facts: MachineFacts
) -> Selection | None:
    raise NotImplementedError


def generate_artifact(
    kind: ArtifactKind, root: Path, tree: InstallTree
) -> str:
    raise NotImplementedError
