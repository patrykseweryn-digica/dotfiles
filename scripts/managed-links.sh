#!/bin/bash

MANAGED_LINKS_FILE="${MANAGED_LINKS_FILE:-${DOTFILES_DIR}/config/managed-links.json}"

# shellcheck source=scripts/groups.sh
if ! declare -F paths_load >/dev/null 2>&1; then
    source "${DOTFILES_DIR}/scripts/groups.sh"
fi

_link_file_log_info() {
    if declare -F log_info >/dev/null 2>&1; then
        log_info "$1"
    else
        echo "[INFO] $1"
    fi
}

link_file() {
    local source_path="$1"
    local target_path="$2"
    local backup_dir="${HOME}/.dotfiles-backup"

    if [ ! -e "$source_path" ]; then
        echo "[ERROR] Cannot link $target_path: missing source $source_path" >&2
        return 1
    fi

    # Already a correct symlink - nothing to do
    if [ -L "$target_path" ] && [ "$(readlink "$target_path")" = "$source_path" ]; then
        return 0
    fi

    # Refuse to replace a real path that resolves to the source (e.g. via a parent symlink)
    if [ ! -L "$target_path" ] && [ "$target_path" -ef "$source_path" ]; then
        echo "[ERROR] Refusing to replace $target_path: resolves to source $source_path (check parent symlinks)" >&2
        return 1
    fi

    # Target exists and is not our symlink - backup with drift warning
    if [ -e "$target_path" ] || [ -L "$target_path" ]; then
        mkdir -p "$backup_dir" || return 1
        local backup_path
        backup_path="$(mktemp -d "${backup_dir}/$(basename "$target_path").XXXXXX")" || return 1
        backup_path="${backup_path}/$(basename "$target_path")"
        cp -RP "$target_path" "$backup_path" || return 1

        if [ ! -L "$target_path" ] && [ -f "$target_path" ] && [ -f "$source_path" ] &&
            ! diff -q "$source_path" "$target_path" >/dev/null 2>&1; then
            echo "[WARN] $target_path differs from dotfiles source. Backed up to $backup_path"
            echo "[WARN] Diff (source vs target):"
            diff -u "$source_path" "$target_path" | head -n 20 || true
        else
            _link_file_log_info "Backed up $target_path to $backup_path"
        fi

        rm -rf "$target_path" || return 1
    fi

    mkdir -p "$(dirname "$target_path")" || return 1
    ln -s "$source_path" "$target_path" || return 1
    _link_file_log_info "Linked $target_path -> $source_path"
}

_managed_links_read_json() {
    local file="$1" py
    if command -v jq >/dev/null 2>&1; then
        jq -r '.links[] | [(.path // ""), (.platform // ""), (.source // ""), (.target // "")] | join("|")' "$file"
        return $?
    fi
    py="${DOTFILES_PYTHON:-python3}"
    "$py" -c '
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
for item in data["links"]:
    print("|".join(str(item.get(k, "")) for k in ("path", "platform", "source", "target")))
' "$file"
}

# Print source|target rows for active paths (mode selected), path|target
# rows that inactive paths skip (mode skipped), or the install tree path of
# each unselected link that still points into the checkout (mode installed).
managed_link_rows() {
    local mode="${1:-selected}" current_platform path platform source target
    local active state raw_rows

    current_platform="$(managed_link_platform)" || return 1
    paths_load || return 1
    raw_rows="$(_managed_links_read_json "$MANAGED_LINKS_FILE")" || return 1

    while IFS='|' read -r path platform source target; do
        [ -n "$path$platform$source$target" ] || continue
        case "$platform" in
        all | "$current_platform") ;;
        darwin | linux) continue ;;
        *)
            echo "[ERROR] Invalid managed-link platform: $platform" >&2
            return 1
            ;;
        esac
        if [ -z "$path" ] || [ -z "$source" ] || [ -z "$target" ]; then
            echo "[ERROR] Invalid managed-link declaration" >&2
            return 1
        fi
        _path_lookup "$path" || return 1
        state="$_PATH_STATE"
        active=false
        [ "$state" != selected ] || active=true
        case "$mode:$active" in
        selected:true)
            printf '%s|%s\n' "${DOTFILES_DIR}/${source}" "${HOME}/${target}"
            ;;
        skipped:false) printf '%s|%s\n' "$path" "$target" ;;
        installed:false)
            if [ "$state" = not_selected ] &&
                [ -L "${HOME}/${target}" ] &&
                [ "$(readlink "${HOME}/${target}" 2>/dev/null)" = \
                    "${DOTFILES_DIR}/${source}" ]; then
                printf '%s\n' "$path"
            fi
            ;;
        esac
    done <<<"$raw_rows"
}

# Print darwin or linux for the link rows of this machine.
managed_link_platform() {
    case "${DOTFILES_PLATFORM:-${OS:-$(uname -s)}}" in
    darwin | Darwin) echo darwin ;;
    linux | Linux) echo linux ;;
    *)
        echo "[ERROR] Unsupported managed-link platform" >&2
        return 1
        ;;
    esac
}
