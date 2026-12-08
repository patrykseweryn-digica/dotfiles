#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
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

case_sync_and_providers() {
    local cdir="${tmp_dir}/sync"
    local home_dir="${cdir}/home"
    local manifest="${cdir}/plugin-manifest.json"
    local sync_log="${cdir}/sync.log"
    local stub_dir="${cdir}/stubs"
    local update_log="${cdir}/update.log"
    local project_dir="${cdir}/project"
    local codex_cache="${cdir}/codex-cache"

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
    export CODEX_PLUGIN_LIST_FILE="${cdir}/codex-plugins.json"
    export CODEX_MARKETPLACE_LIST_FILE="${cdir}/codex-marketplaces.json"
    printf '{"installed":[]}\n' > "$CODEX_PLUGIN_LIST_FILE"
    printf '{"marketplaces":[]}\n' > "$CODEX_MARKETPLACE_LIST_FILE"

    cp "$manifest" "${cdir}/before-cancel.json"
    if printf 'n\n' | "$DOTFILES_DIR/sync-agents.sh" --quiet pull-plugins \
        > "$sync_log" 2>&1; then
        fail "Plugin pull ignored cancelled confirmation"
    fi
    cmp -s "$manifest" "${cdir}/before-cancel.json" || \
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
    local marketplace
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
    cp "${home_dir}/.claude/plugins/installed_plugins.json" "$cdir/provider-plugins.json"
    cp "${home_dir}/.claude/plugins/known_marketplaces.json" "$cdir/provider-marketplaces.json"
    for marketplace in openai-bundled openai-curated openai-primary-runtime; do
        jq --arg marketplace "$marketplace" \
            '.plugins[("foreign@" + $marketplace)] = [{scope: "user"}]' \
            "$cdir/provider-plugins.json" > "${home_dir}/.claude/plugins/installed_plugins.json"
        cp "$manifest" "$cdir/provider-before.json"
        if "$DOTFILES_DIR/sync-agents.sh" --quiet claude-export > "$sync_log" 2>&1; then
            fail "Claude imported a Codex-only plugin"
        fi
        grep -F 'Provider-specific marketplaces' "$sync_log" >/dev/null ||
            fail "Claude export omitted the provider ownership error"
        cmp -s "$manifest" "$cdir/provider-before.json" ||
            fail "Claude export changed the manifest after a provider error"
    done
    cp "$cdir/provider-plugins.json" "${home_dir}/.claude/plugins/installed_plugins.json"
    jq '.renamed = {source: {source: "git", url: "https://github.com/openai/plugins.git"}}' \
        "$cdir/provider-marketplaces.json" > "${home_dir}/.claude/plugins/known_marketplaces.json"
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
    cp "$cdir/provider-marketplaces.json" "${home_dir}/.claude/plugins/known_marketplaces.json"

    echo "[INFO] Claude plugin sync smoke test passed"
}

case_parallel_marketplace_refresh() {
    # Parallel marketplace refresh: bounded concurrency, isolated CLAUDE_CONFIG_DIR,
    # overlapping execution in operation log, single-parent commit, and partial
    # failure preservation.
    local parallel_dir="${tmp_dir}/claude-parallel"
    local p_home="${parallel_dir}/home"
    local p_stubs="${parallel_dir}/stubs"
    local p_manifest="${parallel_dir}/manifest.json"
    local p_op_log="${parallel_dir}/operations.log"
    local p_failures="${parallel_dir}/failures.tsv"
    local p_out="${parallel_dir}/run.log"
    local mp max_active
    mkdir -p "${p_home}/.claude/plugins/marketplaces" "$p_stubs" "${parallel_dir}/active"
    : >"$p_op_log"
    : >"$p_failures"

    for mp in mp-a mp-b mp-c; do
        mkdir -p "${p_home}/.claude/plugins/marketplaces/${mp}"
        printf 'v1\n' >"${p_home}/.claude/plugins/marketplaces/${mp}/version"
    done
    cat >"${p_home}/.claude/plugins/known_marketplaces.json" <<JSON
{
  "mp-a": {
    "source": {"source": "github", "repo": "example/mp-a"},
    "installLocation": "${p_home}/.claude/plugins/marketplaces/mp-a",
    "lastUpdated": "2026-01-01T00:00:00.000Z"
  },
  "mp-b": {
    "source": {"source": "github", "repo": "example/mp-b"},
    "installLocation": "${p_home}/.claude/plugins/marketplaces/mp-b",
    "lastUpdated": "2026-01-01T00:00:00.000Z"
  },
  "mp-c": {
    "source": {"source": "github", "repo": "example/mp-c"},
    "installLocation": "${p_home}/.claude/plugins/marketplaces/mp-c",
    "lastUpdated": "2026-01-01T00:00:00.000Z"
  }
}
JSON
    cat >"$p_manifest" <<'JSON'
{
  "codexMarketplaces": {},
  "codexPlugins": [],
  "marketplaces": {
    "mp-a": {"source": "github", "repo": "example/mp-a"},
    "mp-b": {"source": "github", "repo": "example/mp-b"},
    "mp-c": {"source": "github", "repo": "example/mp-c"}
  },
  "plugins": {}
}
JSON
    printf '#!/bin/bash\nexit 0\n' >"${p_stubs}/codex"
    cat >"${p_stubs}/claude" <<'STUB'
#!/bin/bash
set -eu
if [[ "$*" != plugin\ marketplace\ update\ * ]]; then
    exit 0
fi
mp="${*: -1}"
if [ -z "${CLAUDE_CONFIG_DIR:-}" ] || [ "$CLAUDE_CONFIG_DIR" = "$HOME/.claude" ]; then
    echo "Expected isolated CLAUDE_CONFIG_DIR, got: ${CLAUDE_CONFIG_DIR:-unset}" >&2
    exit 91
fi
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
    printf 'corrupt\n' >"${CLAUDE_CONFIG_DIR}/plugins/marketplaces/${mp}/version"
    echo "network connection failed: simulated error for mp-b" >&2
    exit 1
fi

printf 'v2\n' >"${CLAUDE_CONFIG_DIR}/plugins/marketplaces/${mp}/version"
known="${CLAUDE_CONFIG_DIR}/plugins/known_marketplaces.json"
jq --arg mp "$mp" '.[$mp].lastUpdated = "2026-12-03T12:00:00.000Z"' \
    "$known" >"${known}.next" && mv "${known}.next" "$known"
STUB
    chmod +x "${p_stubs}/codex" "${p_stubs}/claude"

    if HOME="$p_home" \
        PATH="${p_stubs}:${SMOKE_BASE_PATH}" \
        PLUGIN_MANIFEST="$p_manifest" \
        CLAUDE_MANIFEST="$p_manifest" \
        CODEX_PLUGIN_MANIFEST="$p_manifest" \
        PARALLEL_DIR="$parallel_dir" \
        MARKETPLACE_REFRESH_LANES=2 \
        DOTFILES_OPERATION_LOG="$p_op_log" \
        DOTFILES_OPERATION_FAILURES="$p_failures" \
        "$DOTFILES_DIR/sync-agents.sh" plugins-update >"$p_out" 2>&1; then
        cat "$p_out" >&2
        fail "Parallel Claude marketplace update ignored a failed marketplace"
    fi

    [ -f "${parallel_dir}/overlap.mp-a" ] && [ -f "${parallel_dir}/overlap.mp-b" ] ||
        fail "Claude marketplaces did not refresh concurrently"
    max_active="$(sort -n "${parallel_dir}/concurrency.log" | tail -n 1)"
    [ "$max_active" -eq 2 ] ||
        fail "Claude marketplace refresh concurrency was ${max_active}, expected 2"

    for mp in mp-a mp-c; do
        [ "$(cat "${p_home}/.claude/plugins/marketplaces/${mp}/version")" = v2 ] ||
            fail "Succeeded Claude marketplace was not committed: $mp"
        jq -e --arg mp "$mp" --arg loc "${p_home}/.claude/plugins/marketplaces/${mp}" '
            .[$mp].lastUpdated == "2026-12-03T12:00:00.000Z" and
            .[$mp].installLocation == $loc
        ' "${p_home}/.claude/plugins/known_marketplaces.json" >/dev/null ||
            fail "Succeeded Claude marketplace metadata not merged: $mp"
    done
    [ "$(cat "${p_home}/.claude/plugins/marketplaces/mp-b/version")" = v1 ] ||
        fail "Failed Claude marketplace mutated live checkout"
    jq -e '.["mp-b"].lastUpdated == "2026-01-01T00:00:00.000Z"' \
        "${p_home}/.claude/plugins/known_marketplaces.json" >/dev/null ||
        fail "Failed Claude marketplace mutated known_marketplaces.json"

    grep -F '[ERROR] Claude marketplace mp-b: update failed' "$p_out" >/dev/null ||
        fail "Parallel Claude refresh lost error header"
    grep -F 'simulated error for mp-b' "$p_out" >/dev/null ||
        fail "Parallel Claude refresh lost tool error output"
    grep -F 'Claude marketplace mp-b' "$p_failures" >/dev/null ||
        fail "Parallel Claude refresh omitted operation failure record"
    grep -F 'Refreshed 3 Claude plugin marketplace(s) in ' "$p_out" >/dev/null ||
        fail "Parallel Claude refresh omitted phase timing in stdout"
    grep -F 'Claude plugin marketplaces refresh: 3 marketplace(s) (' "$p_op_log" >/dev/null ||
        fail "Parallel Claude refresh omitted phase timing in operation log"

    awk '
        /^==> .* Claude marketplace mp-a: update \(started / {
            end_a = $2
            if (match($0, /started [^,]+/)) start_a = substr($0, RSTART + 8, RLENGTH - 8)
        }
        /^==> .* Claude marketplace mp-b: update \(started / {
            end_b = $2
            if (match($0, /started [^,]+/)) start_b = substr($0, RSTART + 8, RLENGTH - 8)
        }
        END {
            exit (start_a != "" && end_a != "" && start_b != "" && end_b != "" &&
                  start_a < end_b && start_b < end_a) ? 0 : 1
        }
    ' "$p_op_log" || {
        cat "$p_op_log" >&2
        fail "Claude operation log did not record overlapping marketplace refreshes"
    }
    if find "${p_home}/.claude/plugins" -maxdepth 1 -name '.marketplace-refresh.*' | grep .; then
        fail "Claude marketplace refresh left staging directory behind"
    fi
    echo "[INFO] Claude parallel marketplace refresh smoke test passed"
}

case_settings_json_values() {
    # Compare settings by JSON values, preserving ordered arrays.
    local cdir="${tmp_dir}/settings"
    local sync_log="${cdir}/sync.log"
    mkdir -p "$cdir"
    export CLAUDE_MANIFEST="${cdir}/empty-manifest.json"
    export MCP_SERVERS="${cdir}/empty-mcp.json"
    export CLAUDE_TEMPLATE_FILE="${cdir}/settings-template.json"
    export CLAUDE_SETTINGS_FILE="${cdir}/settings-live.json"
    printf '{"marketplaces":{},"plugins":{}}\n' > "$CLAUDE_MANIFEST"
    printf '{}\n' > "$MCP_SERVERS"
    printf '{"model":"opus","hooks":{"SessionStart":[]}}\n' > "$CLAUDE_TEMPLATE_FILE"
    printf '{"hooks":{"SessionStart":[]},"model":"opus","permissions":{"allow":[]},"extraKnownMarketplaces":{},"enabledPlugins":{}}\n' > "$CLAUDE_SETTINGS_FILE"
    "$DOTFILES_DIR/sync-agents.sh" --quiet claude-settings-check ||
        fail "Claude settings check rejected equivalent JSON"
    jq '.model = "drift"' "$CLAUDE_SETTINGS_FILE" > "${cdir}/drift.json"
    mv "${cdir}/drift.json" "$CLAUDE_SETTINGS_FILE"
    if "$DOTFILES_DIR/sync-agents.sh" --quiet claude-settings-check > "$sync_log" 2>&1; then
        fail "Claude settings check ignored changed values"
    fi
}

smoke_parallel_init "${tmp_dir}/parallel" 3
smoke_parallel_add "sync-and-providers" case_sync_and_providers
smoke_parallel_add "parallel-marketplace-refresh" case_parallel_marketplace_refresh
smoke_parallel_add "settings-json-values" case_settings_json_values
smoke_parallel_wait
