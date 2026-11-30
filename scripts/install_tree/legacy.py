"""Bridge for legacy install-tree commands until issue #115 removes them."""

from pathlib import Path
from typing import cast

from .contract import (
    InstallPath,
    InstallTree,
    MachineFacts,
    NodeResolution,
    Selection,
    TreeResolver,
    UnknownInstallPath,
    load_tree_parts,
    resolve_tree_with,
)

__all__ = ["LegacyResolverCore", "UnknownInstallPath", "load_legacy_tree"]


def load_legacy_tree(
    root: Path, *, check_inventories: bool = False
) -> tuple[list[dict[str, object]], InstallTree]:
    nodes, tree = load_tree_parts(root, check_inventories=check_inventories)
    return cast(list[dict[str, object]], nodes), tree


class LegacyResolverCore:
    def __init__(
        self,
        nodes: list[dict[str, object]],
        tree: InstallTree,
        facts: MachineFacts | None = None,
    ):
        self.nodes = {cast(str, node["path"]): node for node in nodes}
        self.order = [cast(str, node["path"]) for node in nodes]
        self.tree = tree
        self.facts = facts
        self.resolutions: dict[str, NodeResolution] | None = None
        self.load(Selection({}))

    def load(self, selection: Selection) -> None:
        self.selection = selection
        self.core = TreeResolver(self.tree, selection.entries)
        self.elements = {
            str(path): [str(element) for element in elements]
            for path, elements in self.core.elements.items()
        }
        if self.facts is not None:
            resolved = resolve_tree_with(
                self.tree, selection, self.facts, self.core
            )
            self.resolutions = {
                str(resolution.node.path): resolution for resolution in resolved.nodes
            }

    def required(self, path: str) -> bool:
        return self.core.required(InstallPath(path))

    def chosen(self, path: str) -> bool:
        return self.core.chosen(InstallPath(path))

    def count(self, path: str) -> tuple[int, int]:
        return self.core.count(InstallPath(path))

    def resolution(self, path: str) -> NodeResolution:
        if self.resolutions is None:
            raise RuntimeError("resolution status requires machine facts")
        return self.resolutions[path]
