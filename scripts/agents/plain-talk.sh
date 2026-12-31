# shellcheck shell=bash
# Shared upstream cache for the plain-talk plugin (harnesses without a marketplace).

PLAIN_TALK_CACHE_DIR="${PLAIN_TALK_CACHE_DIR:-${HOME}/.agents/plugins/plain-talk}"
PLAIN_TALK_CACHE_HARNESSES=(
    "agents/harness/antigravity"
    "agents/harness/cursor-cli"
    "agents/harness/kimi-code"
)
PLAIN_TALK_REQUIRED_FILES=(
    "plugin.json"
    "hooks.json"
    "rules/AGENTS.md"
    "cursor-rules/plain-talk.mdc"
    "scripts/agy_reminder.py"
    "scripts/reminder.txt"
)

plain_talk_harness_active() {
    local harness
    for harness in "${PLAIN_TALK_CACHE_HARNESSES[@]}"; do
        if path_active "$harness" ||
            [[ " ${DOTFILES_ENABLE_DESTINATIONS:-} " == *" $harness "* ]]; then
            return 0
        fi
    done
    return 1
}

plain_talk_cache_needed() {
    path_active agents/plugins || return 1
    path_active agents/plugins/p-severin-skills/plain-talk || return 1
    plain_talk_harness_active
}

plain_talk_source_url() {
    if [ -n "${PLAIN_TALK_SOURCE_URL:-}" ]; then
        printf '%s\n' "$PLAIN_TALK_SOURCE_URL"
        return 0
    fi
    local url="" repo=""
    if [ -n "${PLUGIN_MANIFEST:-}" ] && [ -f "$PLUGIN_MANIFEST" ]; then
        url="$(jq -r '.codexMarketplaces["p-severin-skills"] // empty' \
            "$PLUGIN_MANIFEST" 2>/dev/null || true)"
        if [ -z "$url" ]; then
            repo="$(jq -r '.marketplaces["p-severin-skills"].repo // empty' \
                "$PLUGIN_MANIFEST" 2>/dev/null || true)"
            [ -z "$repo" ] || url="https://github.com/${repo}.git"
        fi
    fi
    printf '%s\n' "${url:-https://github.com/p-severin/skills.git}"
}

validate_plain_talk_dir() {
    local quiet=false
    if [ "${1:-}" = --quiet ]; then
        quiet=true
        shift
    fi
    local dir="$1" rel missing=""
    if [ ! -d "$dir" ]; then
        [ "$quiet" = true ] || echo "[ERROR] Shared plain-talk cache directory missing: $dir" >&2
        return 1
    fi
    for rel in "${PLAIN_TALK_REQUIRED_FILES[@]}"; do
        if [ ! -s "${dir}/${rel}" ]; then
            missing="${missing:+${missing}, }${rel}"
        fi
    done
    if [ -n "$missing" ]; then
        [ "$quiet" = true ] ||
            echo "[ERROR] Shared plain-talk cache is incomplete (missing: ${missing}): $dir" >&2
        return 1
    fi
    return 0
}

fetch_plain_talk_to_stage() {
    local url="$1" stage_dir="$2"
    local clone_dir="${stage_dir}/repo"
    local staged_dir="${stage_dir}/plain-talk"

    command -v git >/dev/null 2>&1 || {
        echo "[ERROR] git is required to fetch plain-talk from upstream" >&2
        return 1
    }

    operation_run "plain-talk plugin" "fetch upstream" fetch -- \
        env GIT_TERMINAL_PROMPT=0 git clone --depth 1 --single-branch \
        --no-checkout "$url" "$clone_dir" || return 1
    git -C "$clone_dir" sparse-checkout init --cone >/dev/null 2>&1 || return 1
    git -C "$clone_dir" sparse-checkout set plugins/plain-talk >/dev/null 2>&1 || return 1
    env GIT_TERMINAL_PROMPT=0 git -C "$clone_dir" checkout --quiet || return 1

    if [ ! -d "${clone_dir}/plugins/plain-talk" ]; then
        echo "[ERROR] Upstream repository does not contain plugins/plain-talk: $url" >&2
        return 1
    fi
    cp -R "${clone_dir}/plugins/plain-talk" "$staged_dir" || return 1
    validate_plain_talk_dir "$staged_dir"
}

cmd_plain_talk_sync() {
    local refresh=false
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --refresh)
            refresh=true
            shift
            ;;
        *)
            echo "[ERROR] Unknown plain-talk-sync option: $1" >&2
            return 1
            ;;
        esac
    done

    if ! plain_talk_cache_needed; then
        [ "$QUIET" = true ] ||
            echo "[SKIP] plain-talk shared cache: no harness using shared cache is active"
        return 0
    fi

    if [ "$refresh" = false ] &&
        validate_plain_talk_dir --quiet "$PLAIN_TALK_CACHE_DIR"; then
        log_info "Shared plain-talk cache is ready"
        return 0
    fi

    local url stage_dir status=0
    url="$(plain_talk_source_url)"
    stage_dir="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-plain-talk.XXXXXX")" || return 1

    log_info "Fetching plain-talk plugin from upstream: $url"
    if ! fetch_plain_talk_to_stage "$url" "$stage_dir"; then
        if [ -e "$PLAIN_TALK_CACHE_DIR" ]; then
            echo "[ERROR] Failed to refresh shared plain-talk cache; existing cache preserved" >&2
        else
            echo "[ERROR] Failed to populate shared plain-talk cache" >&2
        fi
        rm -rf "$stage_dir"
        return 1
    fi

    replace_directory_from_stage "${stage_dir}/plain-talk" \
        "$PLAIN_TALK_CACHE_DIR" "${stage_dir}/backup" || status=$?
    rm -rf "$stage_dir"
    if [ "$status" -ne 0 ]; then
        echo "[ERROR] Failed to install shared plain-talk cache: $PLAIN_TALK_CACHE_DIR" >&2
        return "$status"
    fi
    if declare -F operation_record_change >/dev/null 2>&1; then
        operation_record_change plugins "plain-talk (shared cache)"
    fi
    log_info "Updated shared plain-talk cache: $PLAIN_TALK_CACHE_DIR"
}

cmd_plain_talk_check() {
    if ! plain_talk_cache_needed; then
        return 0
    fi
    validate_plain_talk_dir "$PLAIN_TALK_CACHE_DIR"
}

cmd_plain_talk_plan() {
    if ! path_active agents/plugins/p-severin-skills/plain-talk; then
        return 0
    fi
    if ! plain_talk_cache_needed; then
        emit_state_plan SKIP plugins none \
            "plain-talk shared cache: no harness using shared cache is active"
        return 0
    fi
    if validate_plain_talk_dir --quiet "$PLAIN_TALK_CACHE_DIR"; then
        emit_state_plan PASS plugins none \
            "Shared plain-talk cache matches repository intent"
    elif [ -e "$PLAIN_TALK_CACHE_DIR" ]; then
        emit_state_plan UPDATE plugins update \
            "Shared plain-talk cache is incomplete"
    else
        emit_state_plan UPDATE plugins update \
            "Shared plain-talk cache is missing"
    fi
}
