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

disk_cleanup_record_change() {
    if declare -F operation_record_change >/dev/null 2>&1; then
        operation_record_change "$@"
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

