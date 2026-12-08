#!/bin/bash
# Disk space preflight, offline status check, and safe old-version cleanup.
# Works with Bash 3.2 (macOS) and Linux without GNU-only flags.

DISK_CLEANUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DISK_CLEANUP_DEFAULT_MIN_MB=1024
DISK_CLEANUP_DEFAULT_WARN_MB=2048

disk_cleanup_dotfiles_dir() {
    printf '%s\n' "${DOTFILES_DIR:-$DISK_CLEANUP_DIR}"
}

disk_cleanup_tool_inventory() {
    local root candidate
    if [ -n "${TOOL_INVENTORY:-}" ] && [ -f "$TOOL_INVENTORY" ]; then
        printf '%s\n' "$TOOL_INVENTORY"
        return 0
    fi
    root="$(disk_cleanup_dotfiles_dir)"
    candidate="${root}/.agents/tool-versions.json"
    if [ -f "$candidate" ]; then
        printf '%s\n' "$candidate"
    else
        printf '%s\n' "${DISK_CLEANUP_DIR}/.agents/tool-versions.json"
    fi
}

disk_cleanup_process_inspector() {
    local root candidate
    root="$(disk_cleanup_dotfiles_dir)"
    candidate="${root}/scripts/process-usage.py"
    if [ -f "$candidate" ]; then
        printf '%s\n' "$candidate"
    else
        printf '%s\n' "${DISK_CLEANUP_DIR}/scripts/process-usage.py"
    fi
}

disk_cleanup_record_failure() {
    if declare -F operation_record_failure >/dev/null 2>&1; then
        operation_record_failure "$@"
    fi
}

disk_min_free_mb() {
    local value="${DOTFILES_MIN_FREE_MB:-$DISK_CLEANUP_DEFAULT_MIN_MB}"
    case "$value" in
    '' | *[!0-9]*)
        echo "[ERROR] Invalid DOTFILES_MIN_FREE_MB: $value" >&2
        return 1
        ;;
    esac
    printf '%s\n' "$value"
}

disk_warn_free_mb() {
    local value
    if [ -n "${DOTFILES_WARN_FREE_MB:-}" ]; then
        value="$DOTFILES_WARN_FREE_MB"
    elif [ -n "${DOTFILES_MIN_FREE_MB:-}" ]; then
        value="$DOTFILES_MIN_FREE_MB"
    else
        value="$DISK_CLEANUP_DEFAULT_WARN_MB"
    fi
    case "$value" in
    '' | *[!0-9]*)
        echo "[ERROR] Invalid DOTFILES_WARN_FREE_MB: $value" >&2
        return 1
        ;;
    esac
    printf '%s\n' "$value"
}

disk_existing_ancestor() {
    local cur="$1" parent
    [ -n "$cur" ] || cur="/"
    while [ ! -e "$cur" ] && [ "$cur" != "/" ]; do
        parent="$(dirname "$cur")"
        [ "$parent" != "$cur" ] || break
        cur="$parent"
    done
    printf '%s\n' "$cur"
}

disk_canonical_path() {
    local target="$1" depth=0 link dir base
    [ -n "$target" ] || return 1
    while [ -L "$target" ]; do
        depth=$((depth + 1))
        [ "$depth" -le 40 ] || return 1
        link="$(readlink "$target")" || return 1
        case "$link" in
        /*) target="$link" ;;
        *) target="$(dirname "$target")/${link}" ;;
        esac
    done
    if [ -d "$target" ]; then
        (cd -P "$target" 2>/dev/null && pwd -P)
        return $?
    fi
    dir="$(dirname "$target")"
    base="$(basename "$target")"
    dir="$(cd -P "$dir" 2>/dev/null && pwd -P)" || return 1
    if [ "$dir" = "/" ]; then
        printf '/%s\n' "$base"
    else
        printf '%s/%s\n' "$dir" "$base"
    fi
}

disk_target_paths() {
    local entry xdg_data mise_data old_ifs
    if [ -n "${DOTFILES_DISK_CHECK_PATHS:-}" ]; then
        old_ifs="$IFS"
        IFS=':'
        for entry in $DOTFILES_DISK_CHECK_PATHS; do
            [ -n "$entry" ] && printf '%s\n' "$entry"
        done
        IFS="$old_ifs"
        return 0
    fi
    xdg_data="${XDG_DATA_HOME:-${HOME}/.local/share}"
    mise_data="${MISE_DATA_DIR:-${xdg_data}/mise}"
    printf '%s\n' "$HOME" "$xdg_data" "$mise_data"
}

# Print "FILESYSTEM<TAB>AVAIL_KB<TAB>MOUNTPOINT" for PATH using portable df -Pk.
disk_fs_info() {
    local target="$1" existing df_bin out err_file err_msg parsed
    existing="$(disk_existing_ancestor "$target")"
    if [ -n "${DOTFILES_DF_BIN:-}" ]; then
        df_bin="$DOTFILES_DF_BIN"
    elif command -v df >/dev/null 2>&1; then
        df_bin="df"
    elif [ -x /bin/df ]; then
        df_bin="/bin/df"
    elif [ -x /usr/bin/df ]; then
        df_bin="/usr/bin/df"
    else
        df_bin="df"
    fi
    err_file="$(mktemp)" || return 1
    if ! out="$("$df_bin" -Pk "$existing" 2>"$err_file")"; then
        err_msg="$(tr '\t\r\n' '   ' <"$err_file" | sed 's/^ *//;s/ *$//')"
        rm -f "$err_file"
        printf '%s\n' "${err_msg:-df -Pk failed for $existing}" >&2
        return 1
    fi
    rm -f "$err_file"
    parsed="$(printf '%s\n' "$out" | awk '
        NR == 2 {
            mount = $6
            for (i = 7; i <= NF; i++) mount = mount " " $i
            printf "%s\t%s\t%s\n", $1, $4, mount
        }
    ')"
    if [ -z "$parsed" ]; then
        printf 'unexpected df -Pk output for %s\n' "$existing" >&2
        return 1
    fi
    local fs avail_kb mount
    IFS=$'\t' read -r fs avail_kb mount <<<"$parsed"
    case "$avail_kb" in
    '' | *[!0-9]*)
        printf 'non-numeric available space from df -Pk for %s\n' "$existing" >&2
        return 1
        ;;
    esac
    if [ -z "$fs" ] || [ -z "$mount" ]; then
        printf 'incomplete df -Pk fields for %s\n' "$existing" >&2
        return 1
    fi
    printf '%s\t%s\t%s\n' "$fs" "$avail_kb" "$mount"
}

# Print one row per unique checked filesystem:
#   OK|LOW|ERR<TAB>fs<TAB>mount<TAB>avail_mb<TAB>threshold_mb<TAB>detail
disk_inspect_targets() {
    local threshold_mb="$1" path seen=$'\n' info fs avail_kb mount key avail_mb
    local err_file err_msg

    while IFS= read -r path; do
        [ -n "$path" ] || continue
        err_file="$(mktemp)" || return 1
        if ! info="$(disk_fs_info "$path" 2>"$err_file")"; then
            err_msg="$(tr '\t\r\n' '   ' <"$err_file" | sed 's/^ *//;s/ *$//')"
            rm -f "$err_file"
            printf 'ERR\t-\t-\t0\t%s\t%s\n' \
                "$threshold_mb" "${err_msg:-df failed for $path}"
            continue
        fi
        rm -f "$err_file"
        IFS=$'\t' read -r fs avail_kb mount <<<"$info"
        key="${fs}|${mount}"
        case "$seen" in
        *$'\n'"${key}"$'\n'*) continue ;;
        esac
        seen+="${key}"$'\n'
        avail_mb=$((avail_kb / 1024))
        if [ "$avail_mb" -lt "$threshold_mb" ]; then
            printf 'LOW\t%s\t%s\t%s\t%s\t%s\n' \
                "$fs" "$mount" "$avail_mb" "$threshold_mb" "$path"
        else
            printf 'OK\t%s\t%s\t%s\t%s\t%s\n' \
                "$fs" "$mount" "$avail_mb" "$threshold_mb" "$path"
        fi
    done < <(disk_target_paths)
}

# Offline, read-only state-plan check for `just status`.
plan_disk_space() {
    local warn_mb status fs mount avail_mb threshold_mb detail warned=false
    if ! warn_mb="$(disk_warn_free_mb 2>/dev/null)"; then
        printf 'WARN\tdisk\tnone\tInvalid disk space warning threshold; check DOTFILES_WARN_FREE_MB\n'
        return 0
    fi
    while IFS=$'\t' read -r status fs mount avail_mb threshold_mb detail; do
        case "$status" in
        LOW)
            printf 'WARN\tdisk\tnone\tLow disk space on %s (%s): %s MB available, %s MB recommended; free space before installing or upgrading\n' \
                "$mount" "$fs" "$avail_mb" "$threshold_mb"
            warned=true
            ;;
        ERR)
            printf 'WARN\tdisk\tnone\tCould not inspect free disk space: %s\n' "$detail"
            warned=true
            ;;
        esac
    done < <(disk_inspect_targets "$warn_mb")

    if [ "$warned" = false ]; then
        printf 'PASS\tdisk\tnone\tFree disk space meets local threshold\n'
    fi
}

# Preflight free space check before installs/upgrades in sync and upgrade.
disk_preflight_check() {
    [ "${DOTFILES_DISK_CHECKED:-0}" != 1 ] || return 0
    local min_mb status fs mount avail_mb threshold_mb detail
    local failed=false needed_mb runner="${DOTFILES_RUNNER:-just}"

    min_mb="$(disk_min_free_mb)" || {
        disk_cleanup_record_failure disk "preflight space check" \
            "invalid DOTFILES_MIN_FREE_MB setting" 1 \
            "Set DOTFILES_MIN_FREE_MB to a whole number of MB, then run: ${runner} sync"
        return 1
    }

    while IFS=$'\t' read -r status fs mount avail_mb threshold_mb detail; do
        case "$status" in
        LOW)
            needed_mb=$((threshold_mb - avail_mb))
            [ "$needed_mb" -ge 1 ] || needed_mb=1
            {
                printf '[ERROR] Insufficient disk space on %s (%s): %s MB available, %s MB required\n' \
                    "$mount" "$fs" "$avail_mb" "$threshold_mb"
                printf '  cause: low free disk space on %s (%s)\n' "$mount" "$fs"
                printf '  next: Free at least %s MB on %s, then run: %s sync\n' \
                    "$needed_mb" "$mount" "$runner"
            } >&2
            disk_cleanup_record_failure "disk (${mount})" "preflight space check" \
                "insufficient disk space on ${mount} (${fs}): ${avail_mb} MB available, ${threshold_mb} MB required" \
                1 "Free at least ${needed_mb} MB on ${mount}, then run: ${runner} sync"
            failed=true
            ;;
        ERR)
            {
                printf '[ERROR] Could not check free disk space: %s\n' "$detail"
                printf '  next: Check df output and mount health, then run: %s sync\n' "$runner"
            } >&2
            disk_cleanup_record_failure disk "preflight space check" \
                "could not inspect free disk space (${detail})" 1 \
                "Check df output and mount health, then run: ${runner} sync"
            failed=true
            ;;
        esac
    done < <(disk_inspect_targets "$min_mb")

    [ "$failed" = false ]
}

# True when DIR contains at least one child directory.
disk_dir_has_subdirs() {
    local dir="$1" child
    [ -d "$dir" ] || return 1
    for child in "$dir"/*; do
        [ -d "$child" ] && return 0
    done
    return 1
}

# Collect recognized old versions of managed tools.
# Row formats:
#   CAND<TAB>family<TAB>tool_id<TAB>display_name<TAB>launch_cmd<TAB>active_ver<TAB>active_path<TAB>old_ver<TAB>old_path
#   ERR<TAB>element<TAB>obstacle
disk_collect_old_versions() {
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
            local mise_rows=""
            if ! mise_rows="$(jq -r --argjson ls "$ls_json" '
                def managed:
                    [{id: "node", name: "Node", cmd: "node"}] +
                    [.tools[] | select(.scope == "core") |
                        {id: (.mise // .name), name: .name, cmd: .commands[0]}] +
                    [.tools[] | select(.installer == "npm") |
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
    if [ -d "$claude_dir" ]; then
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
    if [ -d "$cursor_dir" ]; then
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

# Emit UNKNOWN<TAB>path<TAB>obstacle for every input path.
disk_emit_unknown_paths() {
    local obstacle="$1"
    shift
    local clean_obs path
    clean_obs="$(printf '%s' "$obstacle" | tr '\t\r\n' '   ' | sed 's/^ *//;s/ *$//')"
    for path in "$@"; do
        printf 'UNKNOWN\t%s\t%s\n' "$path" "${clean_obs:-process inspection failed}"
    done
}

# Resolve a binary from override, PATH, or standard fallback paths.
disk_find_binary() {
    local override="$1" name="$2"
    shift 2
    local candidate
    if [ -n "$override" ]; then
        [ -f "$override" ] && [ -x "$override" ] && printf '%s\n' "$override"
        return $?
    fi
    if candidate="$(command -v "$name" 2>/dev/null)"; then
        printf '%s\n' "$candidate"
        return 0
    fi
    for candidate in "$@"; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# Pure-POSIX/Bash Linux /proc process inspector (used when python3 is absent).
disk_inspect_processes_proc_shell() {
    local out_file="$1"
    shift
    local proc_root="${DOTFILES_PROC_ROOT:-/proc}"
    local work targets_file prefixes_file hits_file
    local path canon pref cur stat_line rest ppid ancestors=" "
    local pid_dir pid comm own_uid readable_own=0 denied_own=0 first_denied=""
    local proc_readable proc_denied exe_target cwd_target fd_list

    if [ ! -d "$proc_root" ] || [ ! -r "$proc_root" ] ||
        [ ! -d "${proc_root}/$$" ]; then
        disk_emit_unknown_paths "${proc_root} is unavailable" "$@" >"$out_file"
        return 0
    fi
    if ! readlink "${proc_root}/$$/exe" >/dev/null 2>&1 ||
        ! ls "${proc_root}/$$/fd" >/dev/null 2>&1 ||
        [ ! -r "${proc_root}/$$/maps" ]; then
        disk_emit_unknown_paths \
            "cannot inspect current process under ${proc_root}" "$@" >"$out_file"
        return 0
    fi
    if [ "${PPID:-0}" -gt 1 ] && [ -O "${proc_root}/${PPID}" ]; then
        if ! readlink "${proc_root}/${PPID}/exe" >/dev/null 2>&1 ||
            ! ls "${proc_root}/${PPID}/fd" >/dev/null 2>&1; then
            disk_emit_unknown_paths \
                "cannot inspect parent process ${proc_root}/${PPID}: Permission denied" \
                "$@" >"$out_file"
            return 0
        fi
    fi

    # Collect ancestor PIDs so this shell never matches its own command line.
    cur="$$"
    while [ -n "$cur" ] && [ "$cur" -gt 1 ]; do
        case "$ancestors" in *" ${cur} "*) break ;; esac
        ancestors="${ancestors}${cur} "
        [ -r "${proc_root}/${cur}/stat" ] || break
        stat_line="$(cat "${proc_root}/${cur}/stat" 2>/dev/null)" || break
        rest="${stat_line##*) }"
        read -r _ ppid _ <<<"$rest"
        case "${ppid:-}" in
        '' | *[!0-9]*) break ;;
        esac
        cur="$ppid"
    done

    work="$(mktemp -d)" || return 1
    targets_file="${work}/targets"
    prefixes_file="${work}/prefixes"
    hits_file="${work}/hits"
    : >"$targets_file"
    : >"$prefixes_file"
    : >"$hits_file"

    for path in "$@"; do
        pref="${path%/}"
        [ -n "$pref" ] || pref="/"
        printf '%s\t%s\n' "$path" "$pref" >>"$targets_file"
        printf '%s\n' "$pref" >>"$prefixes_file"
        canon="$(disk_canonical_path "$path" 2>/dev/null || true)"
        if [ -n "$canon" ]; then
            canon="${canon%/}"
            [ -n "$canon" ] || canon="/"
            if [ "$canon" != "$pref" ]; then
                printf '%s\t%s\n' "$path" "$canon" >>"$targets_file"
                printf '%s\n' "$canon" >>"$prefixes_file"
            fi
        fi
    done

    for pid_dir in "${proc_root}"/[0-9]*; do
        [ -d "$pid_dir" ] || continue
        pid="${pid_dir##*/}"
        case "$ancestors" in *" ${pid} "*) continue ;; esac
        comm=""
        if [ -r "${pid_dir}/comm" ]; then
            IFS= read -r comm <"${pid_dir}/comm" 2>/dev/null || comm=""
        fi
        comm="$(printf '%s' "$comm" | tr '\t\r\n' '   ')"
        [ -n "$comm" ] || comm="pid-${pid}"

        # Check world-readable cmdline tokens for every process.
        if [ -r "${pid_dir}/cmdline" ]; then
            tr '\0' '\n' <"${pid_dir}/cmdline" 2>/dev/null |
                grep -F -f "$prefixes_file" 2>/dev/null |
                while IFS= read -r tok; do
                    [ -n "$tok" ] || continue
                    printf '%s\t%s\t%s\n' "$pid" "$comm" "$tok" >>"$hits_file"
                done || true
        fi

        own_uid=false
        [ ! -O "$pid_dir" ] || own_uid=true
        [ "$own_uid" = true ] || continue

        proc_readable=false
        proc_denied=""

        if exe_target="$(readlink "${pid_dir}/exe" 2>/dev/null)"; then
            proc_readable=true
            printf '%s\t%s\t%s\n' "$pid" "$comm" "$exe_target" >>"$hits_file"
        elif [ -L "${pid_dir}/exe" ] && [ -z "$proc_denied" ]; then
            proc_denied="cannot inspect ${pid_dir}/exe: Permission denied"
        fi

        if cwd_target="$(readlink "${pid_dir}/cwd" 2>/dev/null)"; then
            proc_readable=true
            printf '%s\t%s\t%s\n' "$pid" "$comm" "$cwd_target" >>"$hits_file"
        elif [ -L "${pid_dir}/cwd" ] && [ -z "$proc_denied" ]; then
            proc_denied="cannot inspect ${pid_dir}/cwd: Permission denied"
        fi

        if fd_list="$(ls -l "${pid_dir}/fd" 2>/dev/null)"; then
            proc_readable=true
            if printf '%s\n' "$fd_list" | grep -Fq -f "$prefixes_file" 2>/dev/null; then
                printf '%s\n' "$fd_list" | awk -v pid="$pid" -v comm="$comm" '
                    {
                        idx = index($0, " -> ")
                        if (idx > 0) {
                            printf "%s\t%s\t%s\n", pid, comm, substr($0, idx + 4)
                        }
                    }
                ' >>"$hits_file"
            fi
        elif [ -d "${pid_dir}/fd" ] && [ -z "$proc_denied" ]; then
            proc_denied="cannot inspect ${pid_dir}/fd: Permission denied"
        fi

        if [ -r "${pid_dir}/maps" ]; then
            proc_readable=true
            if grep -Fq -f "$prefixes_file" "${pid_dir}/maps" 2>/dev/null; then
                grep -F -f "$prefixes_file" "${pid_dir}/maps" 2>/dev/null |
                    awk -v pid="$pid" -v comm="$comm" '
                        {
                            idx = index($0, "/")
                            if (idx > 0) {
                                printf "%s\t%s\t%s\n", pid, comm, substr($0, idx)
                            }
                        }
                    ' >>"$hits_file"
            fi
        elif [ -e "${pid_dir}/maps" ] && [ -z "$proc_denied" ]; then
            proc_denied="cannot inspect ${pid_dir}/maps: Permission denied"
        fi

        if [ "$proc_readable" = true ]; then
            readable_own=$((readable_own + 1))
        elif [ -n "$proc_denied" ]; then
            denied_own=$((denied_own + 1))
            [ -n "$first_denied" ] || first_denied="$proc_denied"
        fi
    done

    local obstacle=""
    if [ "$readable_own" -eq 0 ] && [ "$denied_own" -gt 0 ]; then
        obstacle="$first_denied"
    fi

    awk -F '\t' -v obstacle="$obstacle" '
        function strip_deleted(s) {
            if (length(s) > 10 && substr(s, length(s) - 9) == " (deleted)") {
                return substr(s, 1, length(s) - 10)
            }
            return s
        }
        function strip_slash(s) {
            while (length(s) > 1 && substr(s, length(s), 1) == "/") {
                s = substr(s, 1, length(s) - 1)
            }
            return s
        }
        function path_match(cand, pref) {
            cand = strip_slash(strip_deleted(cand))
            if (cand == pref) return 1
            if (pref == "/") return substr(cand, 1, 1) == "/"
            return index(cand, pref "/") == 1
        }
        function token_match(tok, pref, eq) {
            if (path_match(tok, pref)) return 1
            if (substr(tok, 1, 1) == "-") {
                eq = index(tok, "=")
                if (eq > 0 && path_match(substr(tok, eq + 1), pref)) return 1
            }
            return 0
        }
        NR == FNR {
            raw = $1
            pref = $2
            if (!(raw in seen_raw)) {
                seen_raw[raw] = 1
                order[++n_raw] = raw
            }
            t_count[raw]++
            t_pref[raw, t_count[raw]] = pref
            next
        }
        {
            pid = $1
            comm = $2
            cand = $3
            for (i = 1; i <= n_raw; i++) {
                raw = order[i]
                for (j = 1; j <= t_count[raw]; j++) {
                    if (token_match(cand, t_pref[raw, j])) {
                        key = raw SUBSEP pid
                        if (!(key in seen_hit)) {
                            seen_hit[key] = 1
                            hit_count[raw]++
                            hit_pid[raw, hit_count[raw]] = pid + 0
                            hit_comm[raw, hit_count[raw]] = comm
                        }
                        break
                    }
                }
            }
        }
        END {
            for (i = 1; i <= n_raw; i++) {
                raw = order[i]
                cnt = hit_count[raw] + 0
                if (cnt > 0) {
                    # Sort matched PIDs ascending (small array insertion sort).
                    for (a = 2; a <= cnt; a++) {
                        kp = hit_pid[raw, a]; kc = hit_comm[raw, a]
                        b = a - 1
                        while (b >= 1 && hit_pid[raw, b] > kp) {
                            hit_pid[raw, b + 1] = hit_pid[raw, b]
                            hit_comm[raw, b + 1] = hit_comm[raw, b]
                            b--
                        }
                        hit_pid[raw, b + 1] = kp; hit_comm[raw, b + 1] = kc
                    }
                    summary = ""
                    limit = cnt < 5 ? cnt : 5
                    for (a = 1; a <= limit; a++) {
                        item = hit_comm[raw, a] " (PID " hit_pid[raw, a] ")"
                        summary = (summary == "" ? item : summary ", " item)
                    }
                    if (cnt > 5) summary = summary ", (+" (cnt - 5) " more)"
                    printf "IN_USE\t%s\t%s\n", raw, summary
                } else if (obstacle != "") {
                    printf "UNKNOWN\t%s\t%s\n", raw, obstacle
                } else {
                    printf "FREE\t%s\n", raw
                }
            }
        }
    ' "$targets_file" "$hits_file" >"$out_file"

    rm -rf "$work"
}

# Pure-POSIX/Bash lsof+ps process inspector fallback when python3 is absent.
disk_inspect_processes_lsof_shell() {
    local out_file="$1"
    shift
    local lsof_bin ps_bin work targets_file lsof_out ps_out err_file err_msg
    local path pref canon uid_val

    lsof_bin="$(disk_find_binary "${DOTFILES_LSOF_BIN:-}" lsof /usr/sbin/lsof /usr/bin/lsof)" || {
        disk_emit_unknown_paths "lsof is unavailable" "$@" >"$out_file"
        return 0
    }
    ps_bin="$(disk_find_binary "${DOTFILES_PS_BIN:-}" ps /bin/ps /usr/bin/ps)" || {
        disk_emit_unknown_paths "ps is unavailable" "$@" >"$out_file"
        return 0
    }

    work="$(mktemp -d)" || return 1
    targets_file="${work}/targets"
    lsof_out="${work}/lsof"
    ps_out="${work}/ps"
    err_file="${work}/err"
    : >"$targets_file"

    for path in "$@"; do
        pref="${path%/}"
        [ -n "$pref" ] || pref="/"
        printf '%s\t%s\n' "$path" "$pref" >>"$targets_file"
        canon="$(disk_canonical_path "$path" 2>/dev/null || true)"
        if [ -n "$canon" ]; then
            canon="${canon%/}"
            [ -n "$canon" ] || canon="/"
            if [ "$canon" != "$pref" ]; then
                printf '%s\t%s\n' "$path" "$canon" >>"$targets_file"
            fi
        fi
    done

    uid_val="$(id -u)"
    if ! "$lsof_bin" -w -n -P -u "$uid_val" -F pcn >"$lsof_out" 2>"$err_file"; then
        err_msg="$(tr '\t\r\n' '   ' <"$err_file" | sed 's/^ *//;s/ *$//')"
        disk_emit_unknown_paths "lsof failed (${err_msg:-exit non-zero})" "$@" >"$out_file"
        rm -rf "$work"
        return 0
    fi
    if ! "$ps_bin" -A -o pid= -o ppid= -o comm= >"$ps_out" 2>"$err_file"; then
        err_msg="$(tr '\t\r\n' '   ' <"$err_file" | sed 's/^ *//;s/ *$//')"
        disk_emit_unknown_paths "ps failed (${err_msg:-exit non-zero})" "$@" >"$out_file"
        rm -rf "$work"
        return 0
    fi

    awk -v self_pid="$$" -v f1="$targets_file" -v f2="$ps_out" -v f3="$lsof_out" '
        function strip_slash(s) {
            while (length(s) > 1 && substr(s, length(s), 1) == "/") {
                s = substr(s, 1, length(s) - 1)
            }
            return s
        }
        function path_match(cand, pref) {
            cand = strip_slash(cand)
            if (cand == pref) return 1
            if (pref == "/") return substr(cand, 1, 1) == "/"
            return index(cand, pref "/") == 1
        }
        FILENAME == f1 {
            split($0, f, "\t")
            raw = f[1]; pref = f[2]
            if (!(raw in seen_raw)) { seen_raw[raw] = 1; order[++n_raw] = raw }
            t_count[raw]++; t_pref[raw, t_count[raw]] = pref
            next
        }
        FILENAME == f2 {
            p = $1 + 0; pp = $2 + 0
            $1 = ""; $2 = ""; sub(/^ +/, "")
            n = split($0, parts, "/")
            ppid_map[p] = pp
            comm_map[p] = parts[n]
            next
        }
        FILENAME == f3 {
            if (!anc_built) {
                cur = self_pid + 0
                while (cur > 1 && !(cur in anc)) { anc[cur] = 1; cur = ppid_map[cur] + 0 }
                anc_built = 1
            }
            tag = substr($0, 1, 1); val = substr($0, 2)
            if (tag == "p") { cur_pid = val + 0; cur_comm = (cur_pid in comm_map ? comm_map[cur_pid] : "") }
            else if (tag == "c" && cur_comm == "") { cur_comm = val }
            else if (tag == "n" && cur_pid > 0 && !(cur_pid in anc)) {
                for (i = 1; i <= n_raw; i++) {
                    raw = order[i]
                    for (j = 1; j <= t_count[raw]; j++) {
                        if (path_match(val, t_pref[raw, j])) {
                            key = raw SUBSEP cur_pid
                            if (!(key in seen_hit)) {
                                seen_hit[key] = 1
                                hit_count[raw]++
                                hit_pid[raw, hit_count[raw]] = cur_pid
                                hit_comm[raw, hit_count[raw]] = (cur_comm != "" ? cur_comm : "pid-" cur_pid)
                            }
                            break
                        }
                    }
                }
            }
        }
        END {
            for (i = 1; i <= n_raw; i++) {
                raw = order[i]; cnt = hit_count[raw] + 0
                if (cnt > 0) {
                    summary = ""
                    limit = cnt < 5 ? cnt : 5
                    for (a = 1; a <= limit; a++) {
                        item = hit_comm[raw, a] " (PID " hit_pid[raw, a] ")"
                        summary = (summary == "" ? item : summary ", " item)
                    }
                    if (cnt > 5) summary = summary ", (+" (cnt - 5) " more)"
                    printf "IN_USE\t%s\t%s\n", raw, summary
                } else {
                    printf "FREE\t%s\n", raw
                }
            }
        }
    ' "$targets_file" "$ps_out" "$lsof_out" >"$out_file"

    rm -rf "$work"
}

# Pure-shell process inspector dispatcher when python3 is unavailable.
disk_inspect_processes_shell() {
    local out_file="$1"
    shift
    local mode="${DOTFILES_PROCESS_INSPECTOR:-auto}"
    local proc_root="${DOTFILES_PROC_ROOT:-/proc}"
    local os_name
    os_name="$(uname -s)"

    case "$mode" in
    proc)
        disk_inspect_processes_proc_shell "$out_file" "$@"
        ;;
    lsof)
        disk_inspect_processes_lsof_shell "$out_file" "$@"
        ;;
    *)
        if [ "$os_name" = Linux ] && [ -d "${proc_root}/$$" ]; then
            disk_inspect_processes_proc_shell "$out_file" "$@"
        elif [ "$os_name" = Linux ]; then
            disk_inspect_processes_lsof_shell "$out_file" "$@"
            if grep -q $'^UNKNOWN\t' "$out_file" 2>/dev/null; then
                disk_emit_unknown_paths \
                    "${proc_root} is unavailable and lsof is unavailable" "$@" >"$out_file"
            fi
        else
            disk_inspect_processes_lsof_shell "$out_file" "$@"
        fi
        ;;
    esac
}

disk_cleanup_old_versions() {
    local mise_bin="${MISE_BIN:-${HOME}/.local/bin/mise}"
    local runner="${DOTFILES_RUNNER:-just}"
    local rows_file failed=false
    local kind family tool_id display_name launch_cmd active_ver active_path old_ver old_path
    local verified_tools=$'\n' failed_tools=$'\n' tool_key
    local mise_env_script=""
    local -a verified_rows=()
    local -a verified_paths=()
    local inspector inspector_out inspector_err inspector_rc=0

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
            printf '  next: Fix the inspection obstacle, then run: %s sync\n' \
                "$runner" >&2
            disk_cleanup_record_failure "$family" "inspect old versions" \
                "$tool_id" 1 "Fix the inspection obstacle, then run: ${runner} sync"
            failed=true
            continue
        fi
        [ "$kind" = CAND ] || continue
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
                printf '  next: Repair or reinstall %s, then run: %s sync\n' \
                    "$display_name" "$runner" >&2
                disk_cleanup_record_failure "$display_name" \
                    "verify new version before cleanup" \
                    "active version ${active_ver} failed launch check; old versions kept" \
                    1 "Repair or reinstall ${display_name}, then run: ${runner} sync"
                failed=true
                continue
            fi
            ;;
        esac
        verified_rows+=("${family}"$'\t'"${tool_id}"$'\t'"${display_name}"$'\t'"${old_ver}"$'\t'"${old_path}")
        verified_paths+=("$old_path")
    done <"$rows_file"
    rm -f "$rows_file"

    if [ "${#verified_paths[@]}" -eq 0 ]; then
        [ "$failed" = false ]
        return $?
    fi

    inspector="$(disk_cleanup_process_inspector)"
    inspector_out="$(mktemp)" || return 1
    inspector_err="$(mktemp)" || {
        rm -f "$inspector_out"
        return 1
    }
    local global_obstacle=""
    if [ "${DOTFILES_NO_PYTHON_INSPECTOR:-0}" != 1 ] &&
        command -v python3 >/dev/null 2>&1 && [ -f "$inspector" ]; then
        python3 "$inspector" -- "${verified_paths[@]}" \
            >"$inspector_out" 2>"$inspector_err" || inspector_rc=$?
    else
        disk_inspect_processes_shell "$inspector_out" "${verified_paths[@]}" \
            2>"$inspector_err" || inspector_rc=$?
    fi
    if [ "$inspector_rc" -ne 0 ]; then
        global_obstacle="$(tr '\t\r\n' '   ' <"$inspector_err" | sed 's/^ *//;s/ *$//')"
        [ -n "$global_obstacle" ] ||
            global_obstacle="process inspector exited with status ${inspector_rc}"
    fi

    local idx=0 row p_status p_path p_detail uninstall_err
    for row in "${verified_rows[@]}"; do
        IFS=$'\t' read -r family tool_id display_name old_ver old_path <<<"$row"
        idx=$((idx + 1))
        if [ -n "$global_obstacle" ]; then
            p_status="UNKNOWN"
            p_detail="$global_obstacle"
        else
            p_status=""
            p_path=""
            p_detail=""
            IFS=$'\t' read -r p_status p_path p_detail <<<"$(sed -n "${idx}p" "$inspector_out")"
            if [ -z "$p_status" ] || [ "$p_path" != "$old_path" ]; then
                p_status="UNKNOWN"
                p_detail="process inspector returned an incomplete result"
            fi
        fi

        case "$p_status" in
        FREE)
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
                        "Fix permissions or mise state, then run: ${runner} sync"
                    failed=true
                    continue
                fi
                rm -f "$uninstall_err"
                if [ -e "$old_path" ]; then
                    printf '[ERROR] Old %s %s still exists after mise uninstall: %s\n' \
                        "$display_name" "$old_ver" "$old_path" >&2
                    disk_cleanup_record_failure "${display_name} ${old_ver}" \
                        "remove old version" "path remained after mise uninstall" 1 \
                        "Inspect ${old_path}, then run: ${runner} sync"
                    failed=true
                    continue
                fi
            else
                if ! rm -rf "$old_path" 2>/dev/null || [ -e "$old_path" ]; then
                    printf '[ERROR] Failed to remove old %s %s: %s\n' \
                        "$display_name" "$old_ver" "$old_path" >&2
                    disk_cleanup_record_failure "${display_name} ${old_ver}" \
                        "remove old version" "could not remove ${old_path}" 1 \
                        "Fix permissions on ${old_path}, then run: ${runner} sync"
                    failed=true
                    continue
                fi
            fi
            printf '[CLEANUP] Removed old %s %s\n' "$display_name" "$old_ver"
            ;;
        IN_USE)
            printf '[WARN] Kept old %s %s: in use by %s\n' \
                "$display_name" "$old_ver" "$p_detail" >&2
            printf '  next: Stop %s, then run: %s sync\n' "$p_detail" "$runner" >&2
            disk_cleanup_record_failure "${display_name} ${old_ver}" \
                "remove old version" "in use by ${p_detail}" 1 \
                "Stop ${p_detail}, then run: ${runner} sync"
            failed=true
            ;;
        *)
            printf '[WARN] Kept old %s %s: could not verify process usage (%s)\n' \
                "$display_name" "$old_ver" "${p_detail:-unknown obstacle}" >&2
            printf '  next: Resolve the process inspection obstacle (%s), then run: %s sync\n' \
                "${p_detail:-unknown obstacle}" "$runner" >&2
            disk_cleanup_record_failure "${display_name} ${old_ver}" \
                "remove old version" \
                "could not verify process usage (${p_detail:-unknown obstacle})" 1 \
                "Resolve the process inspection obstacle, then run: ${runner} sync"
            failed=true
            ;;
        esac
    done

    rm -f "$inspector_out" "$inspector_err"
    [ "$failed" = false ]
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -euo pipefail
    # shellcheck source=scripts/operation.sh
    source "${DISK_CLEANUP_DIR}/scripts/operation.sh"
    case "${1:-}" in
    plan-disk) plan_disk_space ;;
    preflight) disk_preflight_check ;;
    cleanup) disk_cleanup_old_versions ;;
    has-old) disk_has_old_versions ;;
    *)
        echo "Usage: $0 {plan-disk|preflight|cleanup|has-old}" >&2
        exit 1
        ;;
    esac
fi
