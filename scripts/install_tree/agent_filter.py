"""Filter agent skill, MCP, and plugin inventories against resolved install tree nodes."""

import json
from pathlib import Path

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


def filter_skill_lock(lock, elements, excluded, no_access=()):
    kept = {}
    for name, entry in lock["skills"].items():
        if entry.get("source") not in no_access and elements.kept_path(
            elements.skills.get(name), "skills"
        ):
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


def run_agents(resolved_file, pairs, excluded_file, no_access=()):
    """Write each selected inventory; leave an invalid one for its own check.

    The excluded file identifies installed elements to leave alone.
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
            if kind == "skills":
                kept = function(inventory, elements, excluded, no_access)
            else:
                kept = function(inventory, elements, excluded)
        except (AttributeError, KeyError, TypeError):
            continue
        # Keep the inventory order: skills install in lock order.
        Path(target).write_text(json.dumps(kept, indent=2) + "\n")
    payload = {kind: sorted(set(names)) for kind, names in excluded.items()}
    Path(excluded_file).write_text(json.dumps(payload, indent=2) + "\n")
