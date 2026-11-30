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

home_dir="${tmp_dir}/home"
manifest="${tmp_dir}/plugin-manifest.json"
sync_log="${tmp_dir}/sync.log"
stub_dir="${tmp_dir}/stubs"
update_log="${tmp_dir}/update.log"
project_dir="${tmp_dir}/project"
codex_cache="${tmp_dir}/codex-cache"

mkdir -p \
    "${home_dir}/.claude/plugins" \
    "${codex_cache}/keep" \
    "${codex_cache}/codex-new" \
    "$stub_dir" \
    "$project_dir"

cat > "$manifest" <<'JSON'
{
  "marketplaces": {
    "keep-mp": {
      "repo": "example/keep",
      "source": "github"
    },
    "stale-mp": {
      "repo": "example/stale",
      "source": "github"
    }
  },
  "plugins": {
    "keep": {
      "claude": "keep@keep-mp",
      "codex": "plugin_connector_keep"
    },
    "removed-only": {
      "claude": "removed-only@stale-mp"
    },
    "removed-shared": {
      "claude": "removed-shared@stale-mp",
      "codex": "plugin_connector_removed_shared"
    }
  }
}
JSON

cat > "${home_dir}/.claude/plugins/installed_plugins.json" <<'JSON'
{
  "plugins": {
    "keep@keep-mp": [
      {"scope": "user"}
    ],
    "new@new-mp": [
      {"scope": "user"}
    ]
  }
}
JSON

cat > "${home_dir}/.claude/plugins/known_marketplaces.json" <<'JSON'
{
  "keep-mp": {
    "source": {
      "repo": "example/keep",
      "source": "github"
    }
  },
  "new-mp": {
    "source": {
      "repo": "example/new",
      "source": "github"
    }
  }
}
JSON

cat > "${codex_cache}/keep/.codex-remote-plugin-install.json" <<'JSON'
{
  "schema_version": 1,
  "remote_plugin_id": "plugin_connector_keep"
}
JSON

cat > "${codex_cache}/codex-new/.codex-remote-plugin-install.json" <<'JSON'
{
  "schema_version": 1,
  "remote_plugin_id": "plugin_connector_new"
}
JSON

export HOME="$home_dir"
export PLUGIN_MANIFEST="$manifest"
export CLAUDE_MANIFEST="$manifest"
export CODEX_PLUGIN_MANIFEST="$manifest"
export CODEX_REMOTE_PLUGIN_CACHE="$codex_cache"
export CODEX_PLUGIN_LIST_FILE="${tmp_dir}/codex-plugins.json"
export CODEX_MARKETPLACE_LIST_FILE="${tmp_dir}/codex-marketplaces.json"
printf '{"installed":[]}\n' > "$CODEX_PLUGIN_LIST_FILE"
printf '{"marketplaces":[]}\n' > "$CODEX_MARKETPLACE_LIST_FILE"

cp "$manifest" "${tmp_dir}/before-cancel.json"
if printf 'n\n' | "$DOTFILES_DIR/sync-agents.sh" --quiet pull-plugins \
    > "$sync_log" 2>&1; then
    fail "Plugin pull ignored cancelled confirmation"
fi
cmp -s "$manifest" "${tmp_dir}/before-cancel.json" || \
    fail "Plugin pull wrote after cancelled confirmation"
grep -F 'codex-new' "$sync_log" >/dev/null || \
    fail "Plugin pull did not preview the repository diff"

printf 'y\n' | "$DOTFILES_DIR/sync-agents.sh" --quiet pull-plugins \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Plugin pull failed"
}

jq -e '
    .plugins.keep.claude == "keep@keep-mp" and
    .plugins.keep.codex == "plugin_connector_keep" and
    .plugins.new.claude == "new@new-mp" and
    .plugins["codex-new"].codex == "plugin_connector_new" and
    (.plugins["removed-shared"] == null) and
    (.plugins["removed-only"] == null) and
    (.marketplaces | keys) == ["keep-mp", "new-mp"] and
    .marketplaces["new-mp"].repo == "example/new"
' "$manifest" >/dev/null || fail "Plugin pull wrote wrong state"

"$DOTFILES_DIR/sync-agents.sh" --quiet claude-export --check \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Claude plugin check failed after export"
}
"$DOTFILES_DIR/sync-agents.sh" --quiet codex-plugins-check \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Codex plugin check failed after pull"
}

cat > "${home_dir}/.claude/plugins/installed_plugins.json" <<'JSON'
{
  "plugins": {
    "keep@keep-mp": [
      {"scope": "user"}
    ]
  }
}
JSON
if "$DOTFILES_DIR/sync-agents.sh" --quiet plugins-check \
    > "$sync_log" 2>&1; then
    fail "Plugin check ignored a missing Claude plugin"
fi
grep -F 'new@new-mp' "$sync_log" >/dev/null || \
    fail "Plugin check did not report the missing Claude plugin"
grep -F 'Run: just export to review local state, or just sync to restore it' \
    "$sync_log" >/dev/null || \
    fail "Plugin check did not recommend the public recovery commands"

cat > "${home_dir}/.claude/plugins/installed_plugins.json" <<JSON
{
  "plugins": {
    "keep@keep-mp": [
      {"scope": "user"}
    ],
    "project-plugin@keep-mp": [
      {"scope": "project", "projectPath": "$project_dir"}
    ]
  }
}
JSON

cat > "${stub_dir}/codex" <<'STUB'
#!/bin/bash
set -eu
printf 'codex\t%s\n' "$*" >> "$PLUGIN_UPDATE_LOG"
STUB

cat > "${stub_dir}/claude" <<'STUB'
#!/bin/bash
set -eu
printf 'claude\t%s\t%s\n' "$PWD" "$*" >> "$PLUGIN_UPDATE_LOG"
if [[ "$*" == plugin\ marketplace\ remove\ * ]]; then
    marketplace="${*: -1}"
    installed="$HOME/.claude/plugins/installed_plugins.json"
    known="$HOME/.claude/plugins/known_marketplaces.json"
    jq --arg marketplace "$marketplace" '
        .plugins |= with_entries(select(
            (.key | split("@")[-1]) != $marketplace
        ))
    ' "$installed" >"$installed.next" && mv "$installed.next" "$installed"
    jq --arg marketplace "$marketplace" 'del(.[$marketplace])' \
        "$known" >"$known.next" && mv "$known.next" "$known"
fi
STUB

chmod +x "${stub_dir}/codex" "${stub_dir}/claude"
: > "$update_log"

export PATH="${stub_dir}:${SMOKE_BASE_PATH}"
export PLUGIN_UPDATE_LOG="$update_log"

"$DOTFILES_DIR/sync-agents.sh" --quiet push-plugins \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Plugin push failed"
}
grep -F $'\tplugin install new@new-mp' "$update_log" \
    >/dev/null || fail "Plugin push did not install missing membership"
grep -F $'\tplugin uninstall project-plugin@keep-mp' "$update_log" \
    >/dev/null || fail "Plugin push did not remove extra membership"
if grep -F $'\tplugin update ' "$update_log" >/dev/null; then
    fail "Plugin push upgraded a plugin"
fi

: > "$update_log"
jq '.codexMarketplaces = {
    "managed-codex": "https://example.test/codex.git"
}' "$manifest" > "${manifest}.next"
mv "${manifest}.next" "$manifest"
"$DOTFILES_DIR/sync-agents.sh" --quiet plugins-update \
    > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Plugin update failed"
}

grep -Fx $'codex\tplugin marketplace upgrade managed-codex' "$update_log" \
    >/dev/null || fail "Codex marketplaces were not updated"
for marketplace in keep-mp new-mp; do
    grep -F $'claude\t' "$update_log" |
        grep -F $'\tplugin marketplace update '"$marketplace" \
        >/dev/null || fail "Claude marketplace was not updated: $marketplace"
done
grep -F $'\tplugin update keep@keep-mp --scope user' "$update_log" \
    >/dev/null || fail "User-scoped Claude plugin was not updated"
if grep -F $'\tplugin update project-plugin@keep-mp' "$update_log" >/dev/null; then
    fail "Unmanaged Claude plugin was updated"
fi

# Claude must not import Codex-only marketplaces, even under an alias.
cp "${home_dir}/.claude/plugins/installed_plugins.json" "$tmp_dir/provider-plugins.json"
cp "${home_dir}/.claude/plugins/known_marketplaces.json" "$tmp_dir/provider-marketplaces.json"
for marketplace in openai-bundled openai-curated openai-primary-runtime; do
    jq --arg marketplace "$marketplace" \
        '.plugins[("foreign@" + $marketplace)] = [{scope: "user"}]' \
        "$tmp_dir/provider-plugins.json" > "${home_dir}/.claude/plugins/installed_plugins.json"
    cp "$manifest" "$tmp_dir/provider-before.json"
    if "$DOTFILES_DIR/sync-agents.sh" --quiet claude-export > "$sync_log" 2>&1; then
        fail "Claude imported a Codex-only plugin"
    fi
    grep -F 'Provider-specific marketplaces' "$sync_log" >/dev/null ||
        fail "Claude export omitted the provider ownership error"
    cmp -s "$manifest" "$tmp_dir/provider-before.json" ||
        fail "Claude export changed the manifest after a provider error"
done
cp "$tmp_dir/provider-plugins.json" "${home_dir}/.claude/plugins/installed_plugins.json"
jq '.renamed = {source: {source: "git", url: "https://github.com/openai/plugins.git"}}' \
    "$tmp_dir/provider-marketplaces.json" > "${home_dir}/.claude/plugins/known_marketplaces.json"
: > "$update_log"
"$DOTFILES_DIR/sync-agents.sh" --quiet plugins-update > "$sync_log" 2>&1 || {
    cat "$sync_log" >&2
    fail "Claude did not repair a renamed Codex marketplace"
}
grep -F $'\tplugin marketplace remove renamed' "$update_log" >/dev/null ||
    fail "Claude update omitted automatic provider repair"
jq -e 'has("renamed") | not' \
    "${home_dir}/.claude/plugins/known_marketplaces.json" >/dev/null ||
    fail "Claude update retained the foreign marketplace"
cp "$tmp_dir/provider-marketplaces.json" "${home_dir}/.claude/plugins/known_marketplaces.json"

echo "[INFO] Claude plugin sync smoke test passed"

# Compare settings by JSON values, preserving ordered arrays.
(
    export CLAUDE_MANIFEST="${tmp_dir}/empty-manifest.json"
    export MCP_SERVERS="${tmp_dir}/empty-mcp.json"
    export CLAUDE_TEMPLATE_FILE="${tmp_dir}/settings-template.json"
    export CLAUDE_SETTINGS_FILE="${tmp_dir}/settings-live.json"
    printf '{"marketplaces":{},"plugins":{}}\n' > "$CLAUDE_MANIFEST"
    printf '{}\n' > "$MCP_SERVERS"
    printf '{"model":"opus","hooks":{"SessionStart":[]}}\n' > "$CLAUDE_TEMPLATE_FILE"
    printf '{"hooks":{"SessionStart":[]},"model":"opus","permissions":{"allow":[]},"extraKnownMarketplaces":{},"enabledPlugins":{}}\n' > "$CLAUDE_SETTINGS_FILE"
    "$DOTFILES_DIR/sync-agents.sh" --quiet claude-settings-check ||
        fail "Claude settings check rejected equivalent JSON"
    jq '.model = "drift"' "$CLAUDE_SETTINGS_FILE" > "${tmp_dir}/drift.json"
    mv "${tmp_dir}/drift.json" "$CLAUDE_SETTINGS_FILE"
    if "$DOTFILES_DIR/sync-agents.sh" --quiet claude-settings-check > "$sync_log" 2>&1; then
        fail "Claude settings check ignored changed values"
    fi
)
