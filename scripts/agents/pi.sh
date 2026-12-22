# shellcheck shell=bash
# Pi harness settings, packages, models, resources, install, check, and plan.

# Pi writes these keys for one machine; they never enter the repository.
PI_LOCAL_SETTINGS_KEYS='["lastChangelogVersion", "deviceId", "trackingId",
    "apiKeys", "extensionChangelogVersions"]'

validate_pi_settings_template() {
    local template="$1" key
    key="$(jq -r --argjson local_keys "$PI_LOCAL_SETTINGS_KEYS" '
        . as $settings |
        $local_keys |
        map(select(. as $key | $settings | has($key))) |
        .[0] // empty
    ' "$template")" || return 1
    if [ -n "$key" ]; then
        echo "[ERROR] Pi settings template contains local-only key: $key" >&2
        return 1
    fi
}

render_pi_settings() {
    local source_file="$1"
    local target_file="$2"

    validate_pi_settings_template "$PI_SETTINGS_TEMPLATE" || return 1
    jq -S --slurpfile wanted "$PI_SETTINGS_TEMPLATE" \
        --argjson local_keys "$PI_LOCAL_SETTINGS_KEYS" '
        . as $live |
        reduce $local_keys[] as $key ($wanted[0];
            if ($live | has($key)) then
                .[$key] = $live[$key]
            else .
            end
        )
    ' < <(
        if [ "$source_file" = - ] || [ -f "$source_file" ]; then
            cat -- "$source_file"
        else
            echo '{}'
        fi
    ) >"$target_file"
}

sync_pi_settings() {
    mkdir -p "$PI_AGENT_DIR" || return 1

    local tmp
    tmp="$(mktemp)" || return 1
    render_pi_settings "$PI_SETTINGS_FILE" "$tmp" || {
        rm -f "$tmp"
        return 1
    }

    if [ -f "$PI_SETTINGS_FILE" ] &&
        jq -e --slurpfile wanted "$tmp" '. == $wanted[0]' \
            "$PI_SETTINGS_FILE" >/dev/null; then
        rm -f "$tmp" || return 1
        log_info "Pi settings already in sync"
    else
        mv "$tmp" "$PI_SETTINGS_FILE" || return 1
        log_info "Wrote $PI_SETTINGS_FILE"
    fi
}

pi_package_sources() {
    jq -r '.packages[] | if type == "object" then .source else . end' "$PI_SETTINGS_TEMPLATE"
}

pi_package_installed() {
    local source="$1"
    local spec package version repo ref host path target

    case "$source" in
    npm:*)
        spec="${source#npm:}"
        case "$spec" in
        @*/*@*) package="${spec%@*}"; version="${spec##*@}" ;;
        @*/*) package="$spec"; version="" ;;
        *@*) package="${spec%@*}"; version="${spec##*@}" ;;
        *) package="$spec"; version="" ;;
        esac
        if [ -n "$version" ]; then
            jq -e --arg version "$version" '.version == $version' \
                "${PI_AGENT_DIR}/npm/node_modules/${package}/package.json" \
                >/dev/null 2>&1
        else
            [ -f "${PI_AGENT_DIR}/npm/node_modules/${package}/package.json" ]
        fi
        ;;
    git:*)
        spec="${source#git:}"
        case "$spec" in
        *@*) repo="${spec%@*}"; ref="${spec##*@}" ;;
        *) repo="$spec"; ref="" ;;
        esac
        host="${repo%%/*}"
        path="${repo#*/}"
        target="${PI_AGENT_DIR}/git/${host}/${path}"
        [ -d "${target}/.git" ] &&
            { [ -z "$ref" ] ||
                [ "$(git -C "$target" rev-parse HEAD 2>/dev/null)" = "$ref" ]; }
        ;;
    *)
        return 1
        ;;
    esac
}

cmd_pi_packages_update() {
    command -v pi >/dev/null 2>&1 || {
        echo "[ERROR] Pi CLI not found; cannot update packages" >&2
        return 1
    }
    restore_pi_packages || return 1
    operation_run "Pi packages" "update extensions" install -- \
        pi update --extensions
}

restore_pi_packages() {
    command -v pi >/dev/null 2>&1 || {
        log_info "Pi CLI not installed; skipping package restore"
        return 0
    }

    local package
    while IFS= read -r package; do
        [ -n "$package" ] || continue
        if pi_package_installed "$package"; then
            [ "${DOTFILES_VERBOSE:-0}" != 1 ] ||
                log_info "Pi package already installed: $package"
        else
            log_info "Installing Pi package: $package"
            operation_run "Pi package $package" install install -- \
                pi install "$package" || return 1
        fi
    done < <(pi_package_sources)
}

pi_models() {
    local action="$1" source target tmp
    source="$(dirname "$PI_SETTINGS_TEMPLATE")/models.json"
    [ -f "$source" ] || return 0
    target="${PI_AGENT_DIR}/models.json"
    if [ "$action" = check ]; then
        jq -es --slurpfile wanted "$source" '
            length == 1 and (.[0] | type == "object" and (. * $wanted[0]) == .)
        ' "$target" >/dev/null 2>&1 || {
            echo "[ERROR] Pi model override drift: $target" >&2
            return 1
        }
        return 0
    fi
    tmp="$(mktemp)"
    if ! jq -S --slurpfile wanted "$source" '. * $wanted[0]' \
        < <(if [ -f "$target" ]; then cat "$target"; else echo '{}'; fi) >"$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if [ -f "$target" ] && jq -e --slurpfile wanted "$tmp" \
        '. == $wanted[0]' "$target" >/dev/null; then
        rm -f "$tmp" || return 1
    else
        mv "$tmp" "$target" || return 1
    fi
}

pi_billion_context() {
    local action="$1" source target merged tmp
    source="$(dirname "$PI_SETTINGS_TEMPLATE")/billion-context.json"
    [ -f "$source" ] || return 0
    target="${XDG_CONFIG_HOME:-$HOME/.config}/billion-context/billion-context.json"
    if ! merged="$(jq -S -s --slurpfile wanted "$source" '
        if length != 1 or (.[0] | type != "object") or
            (.[0].pi | type != "null" and type != "object") then
            error("expected a configuration object")
        else
            .[0] as $local | ($local * $wanted[0]) | select(. != $local)
        end
    ' < <(if [ -e "$target" ] || [ -L "$target" ]; then cat "$target"; else echo '{}'; fi) 2>/dev/null)"; then
        echo "[ERROR] Cannot read Billion Context config as JSON: $target" >&2
        return 1
    fi
    [ -n "$merged" ] || return 0
    if [ "$action" = check ]; then
        echo "[ERROR] Billion Context config drift: $target" >&2
        return 1
    fi
    if [ -L "$target" ]; then
        echo "[ERROR] Update pi.subagents in the linked Billion Context config: $target" >&2
        return 1
    fi
    mkdir -p "$(dirname "$target")" || return 1
    tmp="$(mktemp "${target}.XXXXXX")" || return 1
    if ! printf '%s\n' "$merged" >"$tmp" || ! mv "$tmp" "$target"; then
        rm -f "$tmp"
        return 1
    fi
}

pi_resources() {
    local action="$1" root source target failed=false
    root="$(dirname "$PI_SETTINGS_TEMPLATE")"
    for source in "$root"/themes/*.json "$root"/extensions/*.ts; do
        [ -f "$source" ] || continue
        target="${PI_AGENT_DIR}/${source#"$root"/}"
        if [ "$action" = install ]; then
            mkdir -p "$(dirname "$target")" || return 1
            ln -sfn "$source" "$target" || return 1
        elif [[ "$source" == *.json ]]; then
            jq -e --slurpfile wanted "$source" '. == $wanted[0]' \
                "$target" >/dev/null 2>&1 || failed=true
        elif ! cmp -s "$source" "$target"; then
            failed=true
        fi
        if [ "$failed" = true ]; then
            echo "[ERROR] Pi resource drift: $target" >&2
            return 1
        fi
    done
}

install_pi_config() {
    log_info "Installing Pi agent config..."
    mkdir -p "$PI_AGENT_DIR" || return 1
    if [ -z "${DOTFILES_ENABLE_BEFORE+x}" ] || path_active agents/config/pi; then
        ln -sfn "$PI_AGENTS_SOURCE" "$PI_AGENTS_FILE" || return 1
    fi
    sync_pi_settings || return 1
    pi_resources install || return 1
    pi_models install || return 1
    pi_billion_context install || return 1
    restore_pi_packages
}

cmd_pi_install() {
    install_pi_config || return 1
    sync_pi_mcp_config
}

cmd_pi_check() {
    [ -f "$PI_SETTINGS_FILE" ] || {
        echo "[ERROR] Pi settings missing: $PI_SETTINGS_FILE" >&2
        echo "Run: ./sync-agents.sh pi-install" >&2
        return 1
    }
    local settings tmp package failed=false
    settings="$(read_json_config "$PI_SETTINGS_FILE" pi-install)" || return 1
    pi_resources check || failed=true
    pi_models check || failed=true
    pi_billion_context check || failed=true
    tmp="$(mktemp)"
    render_pi_settings - "$tmp" <<<"$settings" || {
        rm -f "$tmp"
        return 1
    }
    if ! jq -e --slurpfile wanted "$tmp" '. == $wanted[0]' \
        <<<"$settings" >/dev/null; then
        echo "[ERROR] Pi settings drift detected: $PI_SETTINGS_FILE" >&2
        diff -u "$tmp" <(jq -S . <<<"$settings") >&2 || true
        failed=true
    fi
    rm -f "$tmp"

    while IFS= read -r package; do
        [ -n "$package" ] || continue
        if ! pi_package_installed "$package"; then
            echo "[ERROR] Pi package drift: $package" >&2
            failed=true
        fi
    done < <(pi_package_sources)

    [ "$failed" = false ] || return 2
}

plan_pi_settings() {
    local settings tmp res_err diff_keys pkg_name missing_pkgs=""
    local display_path
    display_path="$(short_home_path "$PI_SETTINGS_FILE")"
    local -a reasons=()
    local joined="" reason

    if [ ! -e "$PI_SETTINGS_FILE" ] && [ ! -L "$PI_SETTINGS_FILE" ]; then
        emit_state_plan FAIL settings:pi update \
            "Pi settings file is missing: ${display_path}"
        return 0
    fi
    if ! settings="$(read_json_config "$PI_SETTINGS_FILE" pi-install 2>/dev/null)"; then
        emit_state_plan FAIL settings:pi update \
            "Pi settings file is unreadable or invalid JSON: ${display_path}"
        return 0
    fi

    if ! res_err="$(pi_resources check 2>&1)"; then
        res_err="$(sed -n 's/^\[ERROR\] Pi resource drift: //p' <<<"$res_err" |
            awk -F '/' '{ print $(NF-1) "/" $NF }')"
        if [ -n "$res_err" ]; then
            reasons+=("resources: $(format_plan_list "$res_err")")
        else
            reasons+=("resources")
        fi
    fi
    pi_models check >/dev/null 2>&1 || reasons+=("models.json")
    pi_billion_context check >/dev/null 2>&1 || reasons+=("billion-context.json")

    tmp="$(mktemp)" || return 1
    if ! render_pi_settings - "$tmp" <<<"$settings" >/dev/null 2>&1; then
        rm -f "$tmp"
        emit_state_plan FAIL settings:pi update \
            'Pi settings template or live settings JSON is invalid'
        return 0
    fi
    diff_keys="$(jq -r --slurpfile wanted "$tmp" '
        if type != "object" then "(not a JSON object)"
        elif . == $wanted[0] then empty
        else
            . as $live | $wanted[0] as $want |
            (([($live | keys[]), ($want | keys[])] | unique)[]) |
            select($live[.] != $want[.])
        end
    ' <<<"$settings" 2>/dev/null)" || {
        rm -f "$tmp"
        emit_state_plan FAIL settings:pi update \
            "Pi settings file is unreadable or invalid JSON: ${display_path}"
        return 0
    }
    rm -f "$tmp"
    [ -z "$diff_keys" ] ||
        reasons+=("settings.json: $(format_plan_list "$diff_keys")")

    while IFS= read -r pkg_name; do
        [ -n "$pkg_name" ] || continue
        if ! pi_package_installed "$pkg_name"; then
            missing_pkgs="${missing_pkgs:+${missing_pkgs}$'\n'}${pkg_name}"
        fi
    done < <(pi_package_sources)
    [ -z "$missing_pkgs" ] ||
        reasons+=("missing packages: $(format_plan_list "$missing_pkgs")")

    if [ "${#reasons[@]}" -eq 0 ]; then
        emit_plan_check 0 settings:pi "Pi settings"
    else
        for reason in "${reasons[@]}"; do
            joined="${joined:+${joined}; }${reason}"
        done
        emit_plan_check 2 settings:pi "Pi settings" "$joined"
    fi
}
