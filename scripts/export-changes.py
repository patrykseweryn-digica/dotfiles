# /// script
# requires-python = ">=3.11"
# dependencies = ["tomlkit==0.13.2"]
# ///
"""List portable changes, narrow staged candidates to the rows to save and
describe the rows to undo on this machine."""

import json
import sys
from pathlib import Path


def entries(kind, data) -> dict[tuple[str, ...], object]:
    if kind == "tools":
        return {
            ("tools", tool["name"], tool.get("command") or tool["commands"][0]): tool
            for tool in data["tools"]
        }
    if kind == "plugins":
        return {
            **{
                ("plugins", name, provider): spec
                for name, plugin in data["plugins"].items()
                for provider, spec in plugin.items()
            },
            **{("codexPlugins", spec): spec for spec in data.get("codexPlugins", [])},
            **{
                (group, name): source
                for group in ("marketplaces", "codexMarketplaces")
                for name, source in data.get(group, {}).items()
            },
        }
    if kind == "skills":
        return {("skills", name): skill for name, skill in data["skills"].items()} | {
            ("dismissed",): data.get("dismissed", {})
        }
    return {(key,): value for key, value in data.items()}


def apply(data, after, path):
    group = path[0]
    if group == "tools" and len(path) == 3:
        data[group].append(after[path])  # The tool exporter only appends new packages.
    elif group == "codexPlugins" and len(path) == 2:
        specs = data.setdefault(group, [])
        if path in after:
            specs.append(path[1])
            specs.sort()
        else:
            specs.remove(path[1])
    else:
        parent = data
        for key in path[:-1]:
            parent = parent.setdefault(key, {})
        if path in after:
            parent[path[-1]] = after[path]
        else:
            del parent[path[-1]]
            if group == "plugins" and len(path) == 3 and not parent:
                del data[group][path[1]]
            if group == "codexMarketplaces" and len(path) == 2:
                data.get("codexMarketplaceSparsePaths", {}).pop(path[1], None)


def check_marketplaces(data, before, after):
    changed = before.keys() ^ after.keys()
    for group, specs in (
        (
            "marketplaces",
            [p["claude"] for p in data["plugins"].values() if p.get("claude")],
        ),
        ("codexMarketplaces", data.get("codexPlugins", [])),
    ):
        for spec in specs:
            name = spec.rsplit("@", 1)[-1]
            if (group, name) in changed and name not in data.get(group, {}):
                sys.exit(
                    f"[ERROR] {spec} needs {name}. Select compatible plugin and marketplace changes."
                )


def plain(value):
    """Convert TOML values to ones that JSON can hold."""
    value = value.unwrap() if hasattr(value, "unwrap") else value
    return json.loads(json.dumps(value, default=str))


def keep_reason(kind, path, action):
    """Say why this machine cannot undo a change, or return an empty string."""
    if path == ("dismissed",):
        return "the skills CLI owns this list."
    if kind == "plugins" and path[-1] == "codex":
        return "this plugin belongs to your Codex account, not to one machine."
    if action == "CHANGE" and path[0] in ("marketplaces", "codexMarketplaces"):
        return "remove the marketplace and run sync instead."
    if action != "ADD" and kind in ("mcp", "tools"):
        return "run sync instead."
    return ""


def filter_candidate(candidate, saved, undone):
    kind = candidate.stem
    base = Path(f"{candidate}.base")
    if kind == "codex":
        import tomlkit

        loads = tomlkit.loads
        dumps = tomlkit.dumps
    else:
        loads = json.loads

        def dumps(data):
            return (
                json.dumps(
                    data, ensure_ascii=False, indent=2, sort_keys=kind != "tools"
                )
                + "\n"
            )

    data = loads(base.read_text())
    live = loads(candidate.read_text())
    before = entries(kind, data)
    after = entries(kind, loads(candidate.read_text()))
    rows = []
    changed = False
    paths = sorted(before.keys() | after.keys())
    if kind == "tools":
        paths = list(after)  # Keep the exporter's append order.
    for index, path in enumerate(paths):
        if path not in before:
            action = "ADD"
        elif path not in after:
            action = "REMOVE"
        elif dumps({"value": before[path]}) == dumps({"value": after[path]}):
            continue
        else:
            action = "CHANGE"
        # Never use display text as an identifier.
        row = f"{kind}:{index}"
        label = ".".join(path)
        if kind == "tools":
            label = f"{path[1]} ({path[2]})"
        elif path[0] == kind and len(path) > 1:
            label = ".".join(path[1:])
        change = {
            "id": row,
            "action": action,
            "kind": kind,
            "name": ascii(label)[1:-1],
            "path": path,
            "keep": keep_reason(kind, path, action),
            "before": plain(before.get(path)),
            "after": plain(after.get(path)),
        }
        if saved is None:
            rows.append(change)
        elif row in saved:
            apply(data, after, path)
            changed = True
        elif row in undone:
            if change["keep"]:
                sys.exit(f"[ERROR] Cannot undo {label}: {change['keep']}")
            if kind == "plugins":
                apply(live, before, path)
            rows.append(change)
    if saved is None:
        return rows
    if kind == "plugins" and rows:
        check_marketplaces(live, before, after)
    if not changed:
        candidate.unlink()
        return rows
    if kind == "plugins":
        check_marketplaces(data, before, after)
    candidate.write_text(dumps(data))
    return rows


def ids(path):
    return {line.split("\t", 1)[0] for line in path.read_text().splitlines()}


root = Path(sys.argv[1])
saved = undone = None
if (root / "selected").exists():
    saved, undone = ids(root / "selected"), ids(root / "undone")
changes = [
    change
    for base in sorted(root.glob("*.base"))
    for change in filter_candidate(base.with_suffix(""), saved, undone)
]
output = "rows.json" if saved is None else "undo.json"
(root / output).write_text(json.dumps(changes))
