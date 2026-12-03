#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${DOTFILES_DIR}/scripts/host-tools.sh"

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

tmp_dir="$(mktemp -d)"
cleanup() {
    rm -rf "$tmp_dir"
}
trap cleanup EXIT
set_smoke_base_path "$tmp_dir"
use_full_selection "${tmp_dir}"

manifest="${tmp_dir}/plugin-manifest.json"
cache="${tmp_dir}/cache"
sync_log="${tmp_dir}/sync.log"
plugin_list="${tmp_dir}/plugin-list.json"
marketplace_list="${tmp_dir}/marketplace-list.json"
stub_dir="${tmp_dir}/stubs"
plugin_log="${tmp_dir}/plugin.log"

mkdir -p "$cache/figma" "$cache/unexpected-plugin" "$stub_dir"
printf '{"installed":[]}\n' > "$plugin_list"
printf '{"marketplaces":[]}\n' > "$marketplace_list"

cat > "$manifest" <<'JSON'
{
  "marketplaces": {},
  "plugins": {
    "figma": {
      "claude": "figma@example",
      "codex": "plugin_connector_keep"
    },
    "missing-plugin": {
      "codex": "plugin_connector_missing"
    }
  }
}
JSON

cat > "$cache/figma/.codex-remote-plugin-install.json" <<'JSON'
{
  "schema_version": 1,
  "remote_plugin_id": "plugin_connector_keep"
}
JSON

cat > "$cache/unexpected-plugin/.codex-remote-plugin-install.json" <<'JSON'
{
  "schema_version": 1,
  "remote_plugin_id": "plugin_connector_extra"
}
JSON

export CODEX_PLUGIN_MANIFEST="$manifest"
export CODEX_REMOTE_PLUGIN_CACHE="$cache"
export CODEX_PLUGIN_LIST_FILE="$plugin_list"
export CODEX_MARKETPLACE_LIST_FILE="$marketplace_list"

if "$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-check \
    > "$sync_log" 2>&1; then
    fail "Codex plugin check should detect missing and extra plugins"
fi

grep -F "missing-plugin (plugin_connector_missing)" "$sync_log" \
    >/dev/null || fail "Codex plugin check did not report missing plugin"
grep -F 'Open Codex and enter: /plugins' "$sync_log" \
    >/dev/null || fail "Codex plugin check omitted the interactive command"
grep -F 'Complete OAuth when prompted' "$sync_log" \
    >/dev/null || fail "Codex plugin check omitted OAuth instructions"
grep -F 'Run again: just sync' "$sync_log" \
    >/dev/null || fail "Codex plugin check omitted the verification command"

DOTFILES_SKIP_CODEX_REMOTE_PLUGINS=true \
    "$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-check \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Accountless Codex plugin check did not skip remote plugins"
}

"$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-export \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Codex plugin export failed"
}

jq -e '
    .plugins.figma.claude == "figma@example" and
    .plugins.figma.codex == "plugin_connector_keep" and
    .plugins["unexpected-plugin"].codex == "plugin_connector_extra" and
    (.plugins["missing-plugin"] == null)
' "$manifest" >/dev/null || fail "Codex plugin export wrote wrong state"

"$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-check \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Codex plugin check failed after export"
}

if HOME="${tmp_dir}/missing-home" PATH="${SMOKE_BASE_PATH}" \
    CODEX_REMOTE_PLUGIN_CACHE="${tmp_dir}/missing-cache" \
    CODEX_PLUGIN_LIST_FILE='' CODEX_MARKETPLACE_LIST_FILE='' \
    "$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-check \
    > "$sync_log" 2>&1; then
    fail "Codex plugin check skipped missing required runtime state"
fi
grep -F 'figma (plugin_connector_keep)' "$sync_log" >/dev/null || \
    fail "Codex plugin check skipped missing remote plugins without CLI"
grep -F 'Required Codex marketplace plugin state missing' "$sync_log" >/dev/null || \
    fail "Codex plugin check skipped missing marketplace state"

if ! HOME="${tmp_dir}/remote-only-home" \
    PATH="${SMOKE_BASE_PATH}" \
    PLUGIN_MANIFEST="$manifest" \
    CODEX_PLUGIN_LIST_FILE='' \
    CODEX_MARKETPLACE_LIST_FILE='' \
    "$DOTFILES_DIR/sync-agents.sh" --quiet pull-plugins \
    > "$sync_log" 2>&1; then
    cat "$sync_log" >&2
    fail "Plugin pull ignored remote-only Codex state"
fi

cat > "${stub_dir}/codex" <<'STUB'
#!/bin/bash
exit 97
STUB
chmod +x "${stub_dir}/codex"
export PATH="${stub_dir}:${SMOKE_BASE_PATH}"
export CODEX_REMOTE_PLUGIN_CACHE="${tmp_dir}/missing-cache"
cp "$manifest" "${tmp_dir}/fresh-codex-before.json"
HOME="${tmp_dir}/fresh-home" CODEX_HOME="${tmp_dir}/fresh-home/.codex" \
    CODEX_PLUGIN_LIST_FILE='' CODEX_MARKETPLACE_LIST_FILE='' \
    "$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-export \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Fresh Codex plugin export failed"
}
cmp -s "$manifest" "${tmp_dir}/fresh-codex-before.json" ||
    fail "Fresh Codex erased repository plugin state"
if "$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-check \
    > "$sync_log" 2>&1; then
    fail "Codex plugin check passed without remote plugin state"
fi
grep -F 'figma (plugin_connector_keep)' "$sync_log" >/dev/null || \
    fail "Codex plugin check did not report missing state"
export CODEX_REMOTE_PLUGIN_CACHE="$cache"

cat > "$plugin_list" <<'JSON'
{
  "installed": [
    {
      "pluginId": "keep@official",
      "installed": true,
      "enabled": true,
      "marketplaceSource": {"sourceType": "git"}
    }
  ]
}
JSON
cat > "$marketplace_list" <<'JSON'
{
  "marketplaces": [
    {
      "name": "official",
      "marketplaceSource": {
        "sourceType": "git",
        "source": "https://example.test/official.git"
      }
    },
    {
      "name": "built-in",
      "marketplaceSource": {
        "sourceType": "local",
        "source": "/tmp/built-in"
      }
    }
  ]
}
JSON
jq '.codexMarketplaces = {
    official: "https://example.test/official.git",
    removed: "https://example.test/removed.git"
} | .codexMarketplaceSparsePaths = {
    official: [".claude-plugin"],
    removed: ["obsolete"]
}' "$manifest" > "$manifest.next"
mv "$manifest.next" "$manifest"
"$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-export \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Codex marketplace plugin export failed"
}
jq -e '
    .codexPlugins == ["keep@official"] and
    .codexMarketplaces == {
      official: "https://example.test/official.git"
    } and
    .codexMarketplaceSparsePaths == {official: [".claude-plugin"]}
' "$manifest" >/dev/null ||
    fail "Codex marketplace plugin export wrote wrong state"

# Runtime-local plugins never become portable requirements.
for present in true false; do
    if [ "$present" = true ]; then
        jq '.installed += [{pluginId: "browser@openai-bundled",
            installed: true, enabled: true,
            marketplaceSource: {sourceType: "local", source: "/runtime/plugins"}}]' \
            "$plugin_list" > "$plugin_list.next"
        mv "$plugin_list.next" "$plugin_list"
    else
        jq '.installed |= map(select(.marketplaceSource.sourceType == "git"))' \
            "$plugin_list" > "$plugin_list.next"
        mv "$plugin_list.next" "$plugin_list"
    fi
    for _ in 1 2; do
        HOME="$tmp_dir/pull-home" PATH="${SMOKE_BASE_PATH}" \
            PLUGIN_MANIFEST="$manifest" \
            "$DOTFILES_DIR/sync-agents.sh" --quiet pull-plugins \
            > "$sync_log" 2>&1 || { cat "$sync_log" >&2; fail "Portable pull failed"; }
        jq -e '.codexPlugins == ["keep@official"]' "$manifest" >/dev/null ||
            fail "Runtime plugin leaked into portable export"
        "$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-check > "$sync_log" 2>&1 ||
            fail "Runtime availability changed portable check"
    done
done

cat > "$plugin_list" <<'JSON'
{
  "installed": [
    {
      "pluginId": "extra@extra",
      "installed": true,
      "enabled": true,
      "marketplaceSource": {"sourceType": "git"}
    }
  ]
}
JSON
cat > "$marketplace_list" <<'JSON'
{
  "marketplaces": [
    {
      "name": "extra",
      "marketplaceSource": {
        "sourceType": "git",
        "source": "https://example.test/extra.git"
      }
    }
  ]
}
JSON
cat > "${stub_dir}/codex" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$CODEX_PLUGIN_LOG"
if [[ "$*" == plugin\ marketplace\ remove\ * ]]; then
    marketplace="${*: -1}"
    jq --arg marketplace "$marketplace" '
        .installed |= map(select(
            (.marketplaceName // (.pluginId | split("@")[-1])) != $marketplace
        ))
    ' "$CODEX_PLUGIN_LIST_FILE" >"$CODEX_PLUGIN_LIST_FILE.next" &&
        mv "$CODEX_PLUGIN_LIST_FILE.next" "$CODEX_PLUGIN_LIST_FILE"
    jq --arg marketplace "$marketplace" '
        .marketplaces |= map(select(.name != $marketplace))
    ' "$CODEX_MARKETPLACE_LIST_FILE" >"$CODEX_MARKETPLACE_LIST_FILE.next" &&
        mv "$CODEX_MARKETPLACE_LIST_FILE.next" "$CODEX_MARKETPLACE_LIST_FILE"
fi
if [ "$*" = "plugin list --marketplace openai-curated-remote --available --json" ]; then
    cat "$CODEX_REMOTE_CATALOG_FILE"
    exit 0
fi
if [[ "$*" == plugin\ add\ *@openai-curated-remote ]]; then
    plugin_name="${3%@*}"
    [ "$plugin_name" != broken ] || exit 1
    remote_id="$(jq -r --arg plugin "$3" '
        .available[] | select(.pluginId == $plugin) | .source.id
    ' "$CODEX_REMOTE_CATALOG_FILE")"
    mkdir -p "$CODEX_REMOTE_PLUGIN_CACHE/$plugin_name"
    printf '{"schema_version":1,"remote_plugin_id":"%s"}\n' "$remote_id" \
        >"$CODEX_REMOTE_PLUGIN_CACHE/$plugin_name/.codex-remote-plugin-install.json"
fi
if [[ "$*" == plugin\ marketplace\ upgrade* ]] &&
    [ "${FAIL_CODEX_UPGRADE:-false}" = true ]; then
    mkdir -p "$CODEX_HOME/.tmp/marketplaces/.staging/marketplace-upgrade-new"
    exit 1
fi
STUB
cat > "${stub_dir}/claude" <<'STUB'
#!/bin/bash
exit 0
STUB
chmod +x "${stub_dir}/codex" "${stub_dir}/claude"
mkdir -p "${tmp_dir}/home"
: > "$plugin_log"
jq '.codexMarketplaceSparsePaths = {
    official: [".claude-plugin", "plugin"]
}' "$manifest" > "$manifest.next"
mv "$manifest.next" "$manifest"
HOME="${tmp_dir}/home" PATH="${stub_dir}:$PATH" \
    CODEX_PLUGIN_LOG="$plugin_log" \
    "$DOTFILES_DIR/sync-agents.sh" --quiet push-plugins \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Codex marketplace plugin push failed"
}
for command in \
    "plugin marketplace add https://example.test/official.git --sparse .claude-plugin --sparse plugin" \
    "plugin add keep@official"; do
    grep -Fx "$command" "$plugin_log" >/dev/null ||
        fail "Codex marketplace plugin push omitted: $command"
done

if grep -q 'remove' "$plugin_log"; then
    fail "Codex push removed additional user plugins or marketplaces"
fi

# Push adds remote plugins that the manifest lists and the cache lacks.
export CODEX_REMOTE_CATALOG_FILE="${tmp_dir}/remote-catalog.json"
cat >"$CODEX_REMOTE_CATALOG_FILE" <<'JSON'
{
  "installed": [],
  "available": [
    {
      "pluginId": "visualize@openai-curated-remote",
      "source": {"source": "remote", "id": "plugin_connector_visualize"}
    },
    {
      "pluginId": "broken@openai-curated-remote",
      "source": {"source": "remote", "id": "plugin_connector_broken"}
    }
  ]
}
JSON
cp "$manifest" "$tmp_dir/remote-push-manifest.json"
jq '.plugins.visualize = {codex: "plugin_connector_visualize"}' \
    "$tmp_dir/remote-push-manifest.json" >"$manifest"
: >"$plugin_log"
HOME="${tmp_dir}/home" PATH="${stub_dir}:$PATH" \
    CODEX_PLUGIN_LOG="$plugin_log" \
    "$DOTFILES_DIR/sync-agents.sh" --quiet push-plugins \
    >"$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Codex push did not add a missing remote plugin"
}
grep -Fx 'plugin add visualize@openai-curated-remote' "$plugin_log" \
    >/dev/null || fail "Codex push omitted the remote plugin install"
jq -e '.remote_plugin_id == "plugin_connector_visualize"' \
    "$cache/visualize/.codex-remote-plugin-install.json" >/dev/null ||
    fail "Remote plugin install left no cache marker"

# Failed installs and unknown plugins keep the manual instructions.
: >"$plugin_log"
HOME="${tmp_dir}/home" PATH="${stub_dir}:$PATH" \
    CODEX_PLUGIN_LOG="$plugin_log" \
    "$DOTFILES_DIR/sync-agents.sh" --quiet push-plugins \
    >"$sync_log" 2>&1 || fail "Codex push failed without remote drift"
grep -F 'openai-curated-remote' "$plugin_log" >/dev/null &&
    fail "Codex push queried remote plugins without drift"
jq '.plugins.broken = {codex: "plugin_connector_broken"} |
    .plugins.retired = {codex: "plugin_connector_retired"}' \
    "$tmp_dir/remote-push-manifest.json" >"$manifest"
if HOME="${tmp_dir}/home" PATH="${stub_dir}:$PATH" \
    CODEX_PLUGIN_LOG="$plugin_log" \
    "$DOTFILES_DIR/sync-agents.sh" --quiet push-plugins \
    >"$sync_log" 2>&1; then
    fail "Codex push accepted a failed remote plugin install"
fi
for expected in 'broken (plugin_connector_broken)' \
    'retired (plugin_connector_retired)' \
    'not in catalog: retired' 'Open Codex and enter: /plugins'; do
    grep -F "$expected" "$sync_log" >/dev/null ||
        fail "Codex push omitted: $expected"
done
cp "$tmp_dir/remote-push-manifest.json" "$manifest"
rm -rf "$cache/visualize"

: > "$plugin_log"
HOME="${tmp_dir}/home" CODEX_HOME="${tmp_dir}/home/.codex" \
    CODEX_PLUGIN_LOG="$plugin_log" \
    "$DOTFILES_DIR/sync-agents.sh" --quiet plugins-update \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Codex sparse marketplace update failed"
}
grep -Fx 'plugin marketplace upgrade official --config marketplaces.official.sparse_paths=[".claude-plugin","plugin"]' \
    "$plugin_log" >/dev/null ||
    fail "Codex marketplace update omitted sparse paths"

staging="${tmp_dir}/home/.codex/.tmp/marketplaces/.staging"
mkdir -p "$staging/marketplace-upgrade-old"
if HOME="${tmp_dir}/home" CODEX_HOME="${tmp_dir}/home/.codex" \
    CODEX_PLUGIN_LOG="$plugin_log" FAIL_CODEX_UPGRADE=true \
    "$DOTFILES_DIR/sync-agents.sh" --quiet plugins-update \
    > "$sync_log" 2>&1; then
    fail "Codex marketplace update accepted a clone failure"
fi
[ -d "$staging/marketplace-upgrade-old" ] ||
    fail "Codex marketplace cleanup removed old staging"
[ ! -e "$staging/marketplace-upgrade-new" ] ||
    fail "Codex marketplace cleanup kept failed staging"

# Provider ownership must survive imports, aliases, and disabled plugins.
reject_provider() {
    local command="$1" marketplace="$2" expect_repair="${3:-false}"
    cp "$manifest" "$tmp_dir/provider-before.json"
    : > "$plugin_log"
    if HOME="$tmp_dir/home" CODEX_PLUGIN_LOG="$plugin_log" \
        "$DOTFILES_DIR/sync-agents.sh" --quiet "$command" \
        > "$sync_log" 2>&1; then
        fail "$command accepted a marketplace belonging to another provider"
    fi
    grep -F 'Provider-specific marketplaces' "$sync_log" >/dev/null ||
        fail "$command omitted the provider ownership error"
    grep -F "$marketplace" "$sync_log" >/dev/null ||
        fail "$command omitted the foreign marketplace name"
    if [ "$expect_repair" = true ]; then
        grep -F "Run: codex plugin marketplace remove $marketplace" \
            "$sync_log" >/dev/null ||
            fail "$command omitted the foreign marketplace repair"
    fi
    cmp -s "$manifest" "$tmp_dir/provider-before.json" ||
        fail "$command imported foreign provider state"
    [ ! -s "$plugin_log" ] || fail "$command mutated foreign provider state"
}

repair_provider() {
    local command="$1" marketplace="$2"
    cp "$manifest" "$tmp_dir/provider-before.json"
    : > "$plugin_log"
    HOME="$tmp_dir/home" CODEX_PLUGIN_LOG="$plugin_log" \
        "$DOTFILES_DIR/sync-agents.sh" --quiet "$command" \
        > "$sync_log" 2>&1 || {
        cat "$sync_log" >&2
        fail "$command did not repair a foreign provider marketplace"
    }
    grep -Fx "plugin marketplace remove $marketplace" "$plugin_log" \
        >/dev/null || fail "$command omitted automatic provider repair"
    cmp -s "$manifest" "$tmp_dir/provider-before.json" ||
        fail "$command changed the provider manifest during repair"
}

cp "$manifest" "$tmp_dir/provider-manifest.json"
cp "$plugin_list" "$tmp_dir/provider-plugins.json"
cp "$marketplace_list" "$tmp_dir/provider-marketplaces.json"
for marketplace in claude-plugins-official anthropic-agent-skills; do
    for command in codex-plugins-check codex-plugins-export; do
        jq --arg marketplace "$marketplace" '.installed += [{
            pluginId: ("foreign@" + $marketplace), installed: true,
            enabled: false, marketplaceSource: {sourceType: "local"}}]' \
            "$tmp_dir/provider-plugins.json" > "$plugin_list"
        reject_provider "$command" "$marketplace" true
    done
    for command in push-plugins plugins-update; do
        jq --arg marketplace "$marketplace" '.installed += [{
            pluginId: ("foreign@" + $marketplace), installed: true,
            enabled: false, marketplaceSource: {sourceType: "local"}}]' \
            "$tmp_dir/provider-plugins.json" > "$plugin_list"
        repair_provider "$command" "$marketplace"
    done
done

jq '.installed += [{pluginId: "foreign@renamed", installed: true,
    enabled: true, marketplaceSource: {sourceType: "git",
    source: "git@github.com:anthropics/claude-plugins-official.git"}}]' \
    "$tmp_dir/provider-plugins.json" > "$plugin_list"
reject_provider codex-plugins-check renamed true
cp "$tmp_dir/provider-plugins.json" "$plugin_list"
jq '.marketplaces += [{name: "renamed", marketplaceSource: {sourceType: "git",
    source: "https://github.com/anthropics/skills.git"}}]' \
    "$tmp_dir/provider-marketplaces.json" > "$marketplace_list"
reject_provider codex-plugins-export renamed true
cp "$tmp_dir/provider-marketplaces.json" "$marketplace_list"

for filter in \
    '.codexPlugins += ["foreign@claude-plugins-official"]' \
    '.codexMarketplaces.renamed = "https://github.com/anthropics/skills.git"' \
    '.plugins.foreign = {claude: "foreign@openai-bundled"}' \
    '.marketplaces.renamed = {source: "github", repo: "openai/plugins"}'; do
    jq "$filter" "$tmp_dir/provider-manifest.json" > "$manifest"
    reject_provider push-plugins 'Provider-specific marketplaces'
done
cp "$tmp_dir/provider-manifest.json" "$manifest"

echo "[INFO] Codex plugin sync smoke test passed"

# Parallel marketplace refresh: bounded concurrency, isolated CODEX_HOME,
# overlapping execution in operation log, single-parent commit, and partial
# failure preservation.
(
    parallel_dir="${tmp_dir}/codex-parallel"
    p_home="${parallel_dir}/home"
    p_codex_home="${p_home}/.codex"
    p_stubs="${parallel_dir}/stubs"
    p_manifest="${parallel_dir}/manifest.json"
    p_plugins="${parallel_dir}/plugins.json"
    p_markets="${parallel_dir}/marketplaces.json"
    p_op_log="${parallel_dir}/operations.log"
    p_failures="${parallel_dir}/failures.tsv"
    p_out="${parallel_dir}/run.log"
    mkdir -p "${p_codex_home}/.tmp/marketplaces" "${p_codex_home}/plugins/cache" \
        "$p_stubs" "${parallel_dir}/active"
    : >"$p_op_log"
    : >"$p_failures"
    printf '[marketplaces.mp-a]\nsource_type = "git"\n' >"${p_codex_home}/config.toml"

    for mp in mp-a mp-b mp-c; do
        mkdir -p "${p_codex_home}/.tmp/marketplaces/${mp}" \
            "${p_codex_home}/plugins/cache/${mp}"
        printf 'v1\n' >"${p_codex_home}/.tmp/marketplaces/${mp}/version"
        printf 'v1\n' >"${p_codex_home}/plugins/cache/${mp}/ver"
    done
    printf '{"installed":[]}\n' >"$p_plugins"
    cat >"$p_markets" <<'JSON'
{
  "marketplaces": [
    {"name": "mp-a", "marketplaceSource": {"sourceType": "git", "source": "https://example.test/mp-a.git"}},
    {"name": "mp-b", "marketplaceSource": {"sourceType": "git", "source": "https://example.test/mp-b.git"}},
    {"name": "mp-c", "marketplaceSource": {"sourceType": "git", "source": "https://example.test/mp-c.git"}}
  ]
}
JSON
    cat >"$p_manifest" <<'JSON'
{
  "codexMarketplaces": {
    "mp-a": "https://example.test/mp-a.git",
    "mp-b": "https://example.test/mp-b.git",
    "mp-c": "https://example.test/mp-c.git"
  },
  "codexPlugins": [],
  "marketplaces": {},
  "plugins": {}
}
JSON
    printf '#!/bin/bash\nexit 0\n' >"${p_stubs}/claude"
    cat >"${p_stubs}/codex" <<'STUB'
#!/bin/bash
set -eu
if [[ "$*" != plugin\ marketplace\ upgrade\ * ]]; then
    exit 0
fi
mp="$4"
if [ -z "${CODEX_HOME:-}" ] || [ "$CODEX_HOME" = "$LIVE_CODEX_HOME" ]; then
    echo "Expected isolated CODEX_HOME, got: ${CODEX_HOME:-unset}" >&2
    exit 91
fi
[ -f "${CODEX_HOME}/config.toml" ] || {
    echo "Isolated CODEX_HOME missing config.toml" >&2
    exit 92
}
active_dir="${PARALLEL_DIR}/active"
: >"${active_dir}/${mp}"
count="$(find "$active_dir" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
printf '%s\n' "$count" >>"${PARALLEL_DIR}/concurrency.log"
cleanup_active() { rm -f "${active_dir}/${mp}"; }
trap cleanup_active EXIT

if [ "$mp" = mp-a ] || [ "$mp" = mp-b ]; then
    : >"${PARALLEL_DIR}/started.${mp}"
    other="mp-b"
    [ "$mp" = mp-a ] || other="mp-a"
    i=0
    while [ "$i" -lt 100 ]; do
        if [ -f "${PARALLEL_DIR}/started.${other}" ]; then
            : >"${PARALLEL_DIR}/overlap.${mp}"
            break
        fi
        sleep 0.05
        i=$((i + 1))
    done
    # Cross a second boundary so started/finished timestamps strictly overlap.
    sleep 1
fi

if [ "$mp" = mp-b ]; then
    printf 'corrupt\n' >"${CODEX_HOME}/.tmp/marketplaces/${mp}/version"
    echo "network connection failed: simulated codex error for mp-b" >&2
    exit 1
fi

mkdir -p "${CODEX_HOME}/.tmp/marketplaces/${mp}" "${CODEX_HOME}/plugins/cache/${mp}"
printf 'v2\n' >"${CODEX_HOME}/.tmp/marketplaces/${mp}/version"
printf 'v2\n' >"${CODEX_HOME}/plugins/cache/${mp}/ver"
STUB
    chmod +x "${p_stubs}/codex" "${p_stubs}/claude"

    if HOME="$p_home" \
        CODEX_HOME="$p_codex_home" \
        LIVE_CODEX_HOME="$p_codex_home" \
        PATH="${p_stubs}:${SMOKE_BASE_PATH}" \
        PLUGIN_MANIFEST="$p_manifest" \
        CLAUDE_MANIFEST="$p_manifest" \
        CODEX_PLUGIN_MANIFEST="$p_manifest" \
        CODEX_PLUGIN_LIST_FILE="$p_plugins" \
        CODEX_MARKETPLACE_LIST_FILE="$p_markets" \
        PARALLEL_DIR="$parallel_dir" \
        MARKETPLACE_REFRESH_LANES=2 \
        DOTFILES_OPERATION_LOG="$p_op_log" \
        DOTFILES_OPERATION_FAILURES="$p_failures" \
        "$DOTFILES_DIR/sync-agents.sh" plugins-update >"$p_out" 2>&1; then
        cat "$p_out" >&2
        fail "Parallel Codex marketplace update ignored a failed marketplace"
    fi

    [ -f "${parallel_dir}/overlap.mp-a" ] && [ -f "${parallel_dir}/overlap.mp-b" ] ||
        fail "Codex marketplaces did not refresh concurrently"
    max_active="$(sort -n "${parallel_dir}/concurrency.log" | tail -n 1)"
    [ "$max_active" -eq 2 ] ||
        fail "Codex marketplace refresh concurrency was ${max_active}, expected 2"

    for mp in mp-a mp-c; do
        [ "$(cat "${p_codex_home}/.tmp/marketplaces/${mp}/version")" = v2 ] ||
            fail "Succeeded Codex marketplace was not committed: $mp"
        [ "$(cat "${p_codex_home}/plugins/cache/${mp}/ver")" = v2 ] ||
            fail "Succeeded Codex plugin cache was not committed: $mp"
    done
    [ "$(cat "${p_codex_home}/.tmp/marketplaces/mp-b/version")" = v1 ] ||
        fail "Failed Codex marketplace mutated live checkout"
    [ "$(cat "${p_codex_home}/plugins/cache/mp-b/ver")" = v1 ] ||
        fail "Failed Codex marketplace mutated live plugin cache"

    grep -F '[ERROR] Codex marketplace mp-b: upgrade failed' "$p_out" >/dev/null ||
        fail "Parallel Codex refresh lost error header"
    grep -F 'simulated codex error for mp-b' "$p_out" >/dev/null ||
        fail "Parallel Codex refresh lost tool error output"
    grep -F 'Codex marketplace mp-b' "$p_failures" >/dev/null ||
        fail "Parallel Codex refresh omitted operation failure record"
    grep -F 'Refreshed 3 Codex plugin marketplace(s) in ' "$p_out" >/dev/null ||
        fail "Parallel Codex refresh omitted phase timing in stdout"
    grep -F 'Codex plugin marketplaces refresh: 3 marketplace(s) (' "$p_op_log" >/dev/null ||
        fail "Parallel Codex refresh omitted phase timing in operation log"

    awk '
        /^==> .* Codex marketplace mp-a: upgrade \(started / {
            end_a = $2
            if (match($0, /started [^,]+/)) start_a = substr($0, RSTART + 8, RLENGTH - 8)
        }
        /^==> .* Codex marketplace mp-b: upgrade \(started / {
            end_b = $2
            if (match($0, /started [^,]+/)) start_b = substr($0, RSTART + 8, RLENGTH - 8)
        }
        END {
            exit (start_a != "" && end_a != "" && start_b != "" && end_b != "" &&
                  start_a < end_b && start_b < end_a) ? 0 : 1
        }
    ' "$p_op_log" || {
        cat "$p_op_log" >&2
        fail "Codex operation log did not record overlapping marketplace refreshes"
    }
    if find "${p_codex_home}/.tmp" -maxdepth 1 -name 'marketplace-refresh.*' | grep .; then
        fail "Codex marketplace refresh left staging directory behind"
    fi
)
echo "[INFO] Codex parallel marketplace refresh smoke test passed"
