"""Load config/install-tree.toml and validate cross-inventory consistency."""

import json
import re
from collections.abc import Mapping
from pathlib import Path
from types import MappingProxyType
from typing import TypedDict, cast

import tomllib

from .resolver import (
    TREE_FILE,
    Condition,
    InstallNode,
    InstallPath,
    InstallTree,
    InvalidTree,
)

_TREE = TREE_FILE
_SKILLS = ".agents/skill-lock.json"
_PLUGINS = ".agents/plugin-manifest.json"
_MCP = ".agents/mcp-servers.json"
_TOOLS = ".agents/tool-versions.json"
_LINKS = "config/managed-links.json"
_BREWFILE = "Brewfile"
_LINUX_APPS = "config/linux-apps.json"

_REFERENCES = ("tools", "links", "casks", "files")
_LISTS = ("conditions", "requires", *_REFERENCES)
_CONDITIONS = ("screen", "sudo", "darwin", "linux")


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
    if "claude" not in entry:
        raise _invalid_json(_PLUGINS)
    return entry["claude"].rpartition("@")[2]


def _derived_elements(
    root: Path, skill_lock: str
) -> dict[str, list[tuple[str | None, str]]]:
    skills_json = _json_object(root, skill_lock)
    skills_value = skills_json.get("skills")
    if not isinstance(skills_value, dict):
        raise _invalid_json(skill_lock)
    skills: list[tuple[str | None, str]] = []
    for name, value in skills_value.items():
        if not isinstance(name, str):
            raise _invalid_json(skill_lock)
        entry = _string_object(value, skill_lock)
        if "skillPath" not in entry or "source" not in entry:
            raise _invalid_json(skill_lock)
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
_KEYS = {"label": str, "required": bool, "default": bool, "derive": str, "empty": bool}
_KEYS.update(dict.fromkeys(_LISTS, list))
_SEGMENT = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")


class _RawNode(TypedDict):
    path: str
    parent: str | None
    label: str
    required: bool
    default: bool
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
        default=cast(bool, fields.pop("default", False)),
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


def _build_tree(root: Path, skill_lock: str) -> tuple[list[_RawNode], list[str]]:
    declared = tomllib.loads((root / _TREE).read_text())
    elements = _derived_elements(root, skill_lock)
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
    links_json = _json_object(root, _LINKS)
    links_value = links_json.get("links")
    if not isinstance(links_value, list):
        raise _invalid_json(_LINKS)
    links = []
    for value in links_value:
        if not isinstance(value, dict) or not isinstance(value.get("source"), str):
            raise _invalid_json(_LINKS)
        source = value["source"]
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
        default=node["default"],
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


def load_tree(
    root: Path, *, check_inventories: bool = True, skill_lock: Path | None = None
) -> InstallTree:
    skills = str(skill_lock.absolute()) if skill_lock is not None else _SKILLS
    raw_nodes, errors = _build_tree(root, skills)
    if check_inventories:
        errors += _check_tree(root, raw_nodes)
    if errors:
        raise InvalidTree(tuple(f"{TREE_FILE}: {error}" for error in errors))
    nodes = tuple(_typed_node(node) for node in raw_nodes)
    return InstallTree(
        nodes=nodes,
        by_path=MappingProxyType({node.path: node for node in nodes}),
        system_packages=MappingProxyType(_read_system_packages(root)),
        linux_apps=MappingProxyType(_read_linux_apps(root)),
    )
