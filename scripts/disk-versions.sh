#!/bin/bash
# Part of the disk cleanup tool. Sourced by scripts/disk-cleanup.sh.
# Works with Bash 3.2 (macOS) and Linux without GNU-only flags.

# Collect recognized old versions of managed tools.
# Row formats:
#   CAND<TAB>family<TAB>tool_id<TAB>display_name<TAB>launch_cmd<TAB>active_ver<TAB>active_path<TAB>old_ver<TAB>old_path
#   ERR<TAB>element<TAB>obstacle
disk_collect_old_versions() {
    # Keep ambiguous versions (suffixes, mixed schemes, oversized numbers).
    disk_version_inventory | awk -F '\t' '
        function older(old, active, a, b, i) {
            if (split(old, a, "[.]") != 3 || split(active, b, "[.]") != 3) return 0
            for (i = 1; i <= 3; i++)
                if (a[i] !~ /^[0-9]+$/ || b[i] !~ /^[0-9]+$/ ||
                    length(a[i]) > 9 || length(b[i]) > 9) return 0
            if ((a[1]+0 >= 1000) != (b[1]+0 >= 1000)) return 0
            for (i = 1; i <= 3; i++)
                if (a[i]+0 != b[i]+0) return a[i]+0 < b[i]+0
            return 0
        }
        $1 == "ERR" || ($1 == "CAND" && older($8, $6))
    '
}

disk_version_inventory() {
    local mise_bin="${MISE_BIN:-${HOME}/.local/bin/mise}"
    local xdg_data="${XDG_DATA_HOME:-${HOME}/.local/share}"
    local mise_data="${MISE_DATA_DIR:-${xdg_data}/mise}"
    local mise_installs="${mise_data}/installs"
    local inventory ls_json ls_rc=0 installs_real
    local family tool_id display_name launch_cmd active_ver active_path old_ver old_path
    local active_real old_real rel_old

    # 1. Managed mise tools (Node + core tools + npm agent tools).
    if [ -x "$mise_bin" ]; then
        inventory="$(disk_cleanup_tool_inventory)"
        ls_json="$(env -u MISE_NODE_VERSION "$mise_bin" --cd "$HOME" \
            ls --offline --installed --json 2>/dev/null)" || ls_rc=$?
        if [ "$ls_rc" -ne 0 ] || [ -z "$ls_json" ]; then
            if disk_dir_has_subdirs "$mise_installs"; then
                printf 'ERR\tmise tools\tmise ls --offline --installed --json failed (exit %s)\n' \
                    "$ls_rc"
            fi
        elif ! command -v jq >/dev/null 2>&1; then
            printf 'ERR\tmise tools\tjq is unavailable to inspect mise installations\n'
        elif [ ! -f "$inventory" ]; then
            printf 'ERR\tmise tools\ttool inventory is missing: %s\n' "$inventory"
        else
            installs_real="$(disk_canonical_path "$mise_installs" 2>/dev/null || true)"
            local mise_rows="" prunable
            # Another project or running process may need an inactive version.
            # Older mise cannot tell, so keep its installations.
            prunable="$(env -u MISE_NODE_VERSION "$mise_bin" --cd "$HOME" \
                ls --offline --prunable --json 2>/dev/null)" || prunable='{}'
            if ! mise_rows="$(jq -r --argjson ls "$ls_json" --argjson unused "$prunable" \
                --argjson resolved "$DOTFILES_RESOLVED_JSON" '
                '"$TOOL_TREE_JQ"'
                def managed:
                    [{id: "node", name: "Node", cmd: "node"}] +
                    [.tools[] | select(tool_active and .scope == "core") |
                        {id: (.mise // .name), name: .name, cmd: .commands[0]}] +
                    [.tools[] | select(tool_active and .installer == "npm") |
                        {id: ("npm:" + .package), name: .name, cmd: .command}];
                if ($ls | type) != "object" then
                    error("invalid mise ls json")
                else
                    managed[] | . as $tool |
                    ($ls[$tool.id] // []) as $entries |
                    ($entries | map(select(.installed == true and .active == true)) | .[0]) as $active |
                    select($active != null and ($active.install_path | type == "string") and
                        ($active.install_path | length > 0)) |
                    $entries[] |
                    select(.installed == true and (.active != true) and
                        (.install_path | type == "string") and
                        (.install_path | length > 0) and
                        .install_path != $active.install_path) |
                    . as $candidate |
                    select(any($unused[$tool.id][]?;
                        .install_path == $candidate.install_path and
                        .version == $candidate.version)) |
                    ["mise", $tool.id, $tool.name, $tool.cmd,
                     ($active.version // "active"), $active.install_path,
                     (.version // "unknown"), .install_path] | @tsv
                end
            ' "$inventory" 2>/dev/null)"; then
                printf 'ERR\tmise tools\tinvalid JSON from mise ls --offline --installed --json\n'
            elif [ -n "$mise_rows" ] && [ -n "$installs_real" ]; then
                while IFS=$'\t' read -r family tool_id display_name launch_cmd \
                    active_ver active_path old_ver old_path; do
                    [ -n "$old_path" ] && [ -e "$old_path" ] || continue
                    active_real="$(disk_canonical_path "$active_path" 2>/dev/null || true)"
                    old_real="$(disk_canonical_path "$old_path" 2>/dev/null || true)"
                    [ -n "$old_real" ] || continue
                    [ "$old_real" != "$active_real" ] || continue
                    # Restrict strictly to installs/<tool>/<version> inside mise installs root.
                    case "$old_real" in
                    "${installs_real}/"*)
                        rel_old="${old_real#"${installs_real}/"}"
                        case "$rel_old" in
                        */*) ;;
                        *) continue ;;
                        esac
                        ;;
                    *) continue ;;
                    esac
                    printf 'CAND\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                        "$family" "$tool_id" "$display_name" "$launch_cmd" \
                        "$active_ver" "$active_path" "$old_ver" "$old_path"
                done <<<"$mise_rows"
            fi
        fi
    fi

    # 2. Claude Code native versions (~/.local/share/claude/versions/<semver>).
    local claude_dir="${CLAUDE_VERSIONS_DIR:-${xdg_data}/claude/versions}"
    local claude_bin="${CLAUDE_BIN:-${HOME}/.local/bin/claude}"
    local versions_real entry ver
    if [ -d "$claude_dir" ] && path_active agents/harness/claude-code; then
        if [ ! -e "$claude_bin" ] && [ ! -L "$claude_bin" ]; then
            claude_bin="$(command -v claude 2>/dev/null || true)"
        fi
        if [ -n "$claude_bin" ] && [ -e "$claude_bin" ]; then
            versions_real="$(disk_canonical_path "$claude_dir" 2>/dev/null || true)"
            active_real="$(disk_canonical_path "$claude_bin" 2>/dev/null || true)"
            if [ -n "$versions_real" ] && [ -n "$active_real" ] &&
                [ "$(dirname "$active_real")" = "$versions_real" ]; then
                active_ver="$(basename "$active_real")"
                for entry in "$claude_dir"/*; do
                    [ -e "$entry" ] && [ ! -L "$entry" ] || continue
                    ver="$(basename "$entry")"
                    [ "$ver" != "$active_ver" ] || continue
                    if [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z._-]+)?$ ]]; then
                        printf 'CAND\tnative\tclaude-native\tClaude Code\tclaude\t%s\t%s\t%s\t%s\n' \
                            "$active_ver" "$active_real" "$ver" "$entry"
                    fi
                done
            fi
        fi
    fi

    # 3. Cursor CLI native versions (~/.local/share/cursor-agent/versions/<ver>/).
    local cursor_dir="${CURSOR_VERSIONS_DIR:-${xdg_data}/cursor-agent/versions}"
    local cursor_bin="${CURSOR_BIN:-${HOME}/.local/bin/agent}"
    local rel_active
    if [ -d "$cursor_dir" ] && path_active agents/harness/cursor-cli; then
        if [ ! -e "$cursor_bin" ] && [ ! -L "$cursor_bin" ]; then
            cursor_bin="$(command -v agent 2>/dev/null || true)"
        fi
        if [ -n "$cursor_bin" ] && [ -e "$cursor_bin" ]; then
            versions_real="$(disk_canonical_path "$cursor_dir" 2>/dev/null || true)"
            active_real="$(disk_canonical_path "$cursor_bin" 2>/dev/null || true)"
            if [ -n "$versions_real" ] && [ -n "$active_real" ]; then
                case "$active_real" in
                "${versions_real}/"*)
                    rel_active="${active_real#"${versions_real}/"}"
                    active_ver="${rel_active%%/*}"
                    for entry in "$cursor_dir"/*; do
                        [ -d "$entry" ] && [ ! -L "$entry" ] || continue
                        ver="$(basename "$entry")"
                        [ "$ver" != "$active_ver" ] || continue
                        if [[ "$ver" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}(-[0-9A-Za-z._-]+)?$ ]] ||
                            [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z._-]+)?$ ]]; then
                            printf 'CAND\tnative\tcursor-native\tCursor CLI\tagent\t%s\t%s\t%s\t%s\n' \
                                "$active_ver" "$active_real" "$ver" "$entry"
                        fi
                    done
                    ;;
                esac
            fi
        fi
    fi
}

disk_has_old_versions() {
    local found
    found="$(disk_collect_old_versions)"
    [ -n "$found" ]
}

# Launch-check the active version of a managed tool before removing old ones.
disk_verify_active_tool() {
    local family="$1" launch_cmd="$2" active_path="$3" mise_env_script="${4:-}"
    local mise_bin="${MISE_BIN:-${HOME}/.local/bin/mise}"
    local active_bin active_dir_real active_path_real flag version_out

    if [ "$family" = native ]; then
        [ -x "$active_path" ] || return 1
        "$active_path" --version >/dev/null 2>&1
        return $?
    fi

    active_bin="$(env -u MISE_NODE_VERSION "$mise_bin" --cd "$HOME" \
        which "$launch_cmd" 2>/dev/null || true)"
    [ -n "$active_bin" ] && [ -x "$active_bin" ] || return 1

    active_path_real="$(disk_canonical_path "$active_path" 2>/dev/null || true)"
    active_dir_real="$(disk_canonical_path "$(dirname "$active_bin")" 2>/dev/null || true)"
    [ -n "$active_path_real" ] && [ -n "$active_dir_real" ] || return 1
    case "$active_dir_real" in
    "$active_path_real" | "${active_path_real}/"*) ;;
    *) return 1 ;;
    esac

    if [ "$launch_cmd" = node ]; then
        version_out="$("$active_bin" --version 2>/dev/null)" || return 1
        [[ "$version_out" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]
        return $?
    fi

    flag="--version"
    [ "$launch_cmd" != tmux ] || flag="-V"
    (
        if [ -n "$mise_env_script" ]; then
            eval "$mise_env_script" 2>/dev/null || true
        fi
        "$active_bin" "$flag" >/dev/null 2>&1
    )
}


disk_cleanup_old_versions() {
    local mise_bin="${MISE_BIN:-${HOME}/.local/bin/mise}"
    local runner="${DOTFILES_RUNNER:-just}"
    local rows_file failed=false
    local kind family tool_id display_name launch_cmd active_ver active_path old_ver old_path
    local verified_tools=$'\n' failed_tools=$'\n' tool_key
    local mise_env_script=""
    local -a verified_rows=()

    rows_file="$(mktemp)" || return 1
    disk_collect_old_versions >"$rows_file"
    if [ ! -s "$rows_file" ]; then
        rm -f "$rows_file"
        return 0
    fi

    if [ -x "$mise_bin" ]; then
        mise_env_script="$(env -u MISE_NODE_VERSION "$mise_bin" --cd "$HOME" \
            env -s bash 2>/dev/null || true)"
    fi

    while IFS=$'\t' read -r kind family tool_id display_name launch_cmd \
        active_ver active_path old_ver old_path; do
        if [ "$kind" = ERR ]; then
            # For ERR rows: family=element, tool_id=obstacle.
            printf '[ERROR] Kept old %s: %s\n' "$family" "$tool_id" >&2
            printf '  next: Fix the inspection obstacle, then run: %s upgrade\n' \
                "$runner" >&2
            disk_cleanup_record_failure "$family" "inspect old versions" \
                "$tool_id" 1 "Fix the inspection obstacle, then run: ${runner} upgrade"
            failed=true
            continue
        fi
        [ "$kind" = CAND ] || continue
        if [ "$family" = native ]; then
            command -v lsof >/dev/null || continue
            local in_use=0 probe
            if [ -d "$old_path" ]; then
                probe="$(lsof -t +D "$old_path" 2>&1)" || in_use=$?
            else
                probe="$(lsof -t "$old_path" 2>&1)" || in_use=$?
            fi
            [ "$in_use" = 1 ] && [ -z "$probe" ] || continue
        fi
        tool_key="${family}|${tool_id}"
        case "$failed_tools" in
        *$'\n'"${tool_key}"$'\n'*) continue ;;
        esac
        case "$verified_tools" in
        *$'\n'"${tool_key}"$'\n'*) ;;
        *)
            if disk_verify_active_tool "$family" "$launch_cmd" "$active_path" \
                "$mise_env_script"; then
                verified_tools+="${tool_key}"$'\n'
            else
                failed_tools+="${tool_key}"$'\n'
                printf '[ERROR] Kept old %s versions: active %s %s failed launch check\n' \
                    "$display_name" "$display_name" "$active_ver" >&2
                printf '  next: Repair or reinstall %s, then run: %s upgrade\n' \
                    "$display_name" "$runner" >&2
                disk_cleanup_record_failure "$display_name" \
                    "verify new version before cleanup" \
                    "active version ${active_ver} failed launch check; old versions kept" \
                    1 "Repair or reinstall ${display_name}, then run: ${runner} upgrade"
                failed=true
                continue
            fi
            ;;
        esac
        verified_rows+=("${family}"$'\t'"${tool_id}"$'\t'"${display_name}"$'\t'"${old_ver}"$'\t'"${old_path}")
    done <"$rows_file"
    rm -f "$rows_file"

    if [ "${#verified_rows[@]}" -eq 0 ]; then
        [ "$failed" = false ]
        return $?
    fi

    local row p_detail uninstall_err
    for row in "${verified_rows[@]}"; do
        IFS=$'\t' read -r family tool_id display_name old_ver old_path <<<"$row"
        if [ "$family" = mise ]; then
            uninstall_err="$(mktemp)" || {
                failed=true
                continue
            }
            if ! env -u MISE_NODE_VERSION "$mise_bin" --cd "$HOME" \
                uninstall "${tool_id}@${old_ver}" >/dev/null 2>"$uninstall_err"; then
                p_detail="$(tr '\t\r\n' '   ' <"$uninstall_err" | sed 's/^ *//;s/ *$//')"
                rm -f "$uninstall_err"
                printf '[ERROR] Failed to remove old %s %s: %s\n' \
                    "$display_name" "$old_ver" "${p_detail:-mise uninstall failed}" >&2
                disk_cleanup_record_failure "${display_name} ${old_ver}" \
                    "remove old version" "${p_detail:-mise uninstall failed}" 1 \
                    "Fix permissions or mise state, then run: ${runner} upgrade"
                failed=true
                continue
            fi
            rm -f "$uninstall_err"
            if [ -e "$old_path" ]; then
                printf '[ERROR] Old %s %s still exists after mise uninstall: %s\n' \
                    "$display_name" "$old_ver" "$old_path" >&2
                disk_cleanup_record_failure "${display_name} ${old_ver}" \
                    "remove old version" "path remained after mise uninstall" 1 \
                    "Inspect ${old_path}, then run: ${runner} upgrade"
                failed=true
                continue
            fi
        else
            if ! rm -rf "$old_path" 2>/dev/null || [ -e "$old_path" ]; then
                printf '[ERROR] Failed to remove old %s %s: %s\n' \
                    "$display_name" "$old_ver" "$old_path" >&2
                disk_cleanup_record_failure "${display_name} ${old_ver}" \
                    "remove old version" "could not remove ${old_path}" 1 \
                    "Fix permissions on ${old_path}, then run: ${runner} upgrade"
                failed=true
                continue
            fi
        fi
        printf '[CLEANUP] Removed old %s %s\n' "$display_name" "$old_ver"
        disk_cleanup_record_change cleanup "${display_name} ${old_ver}"
    done

    [ "$failed" = false ]
}

