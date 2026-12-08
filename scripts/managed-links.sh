#!/bin/bash

MANAGED_LINKS_FILE="${MANAGED_LINKS_FILE:-${DOTFILES_DIR}/config/managed-links.tsv}"
RETIRED_LINKS_FILE="${RETIRED_LINKS_FILE:-${DOTFILES_DIR}/config/retired-links.tsv}"

# shellcheck source=scripts/groups.sh
source "${DOTFILES_DIR}/scripts/groups.sh"

# Print source|target rows for active paths (mode selected), path|target
# rows that inactive paths skip (mode skipped), or the install tree path of
# each unselected link that still points into the checkout (mode installed).
managed_link_rows() {
    local mode="${1:-selected}" current_platform path platform source target
    local active state

    current_platform="$(managed_link_platform)" || return 1
    paths_load || return 1

    while IFS='|' read -r path platform source target; do
        case "$path" in
        \#* | "") continue ;;
        esac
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
    done <"$MANAGED_LINKS_FILE"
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

# Print the absolute target of each retired link of this platform that
# still points into the checkout.
retired_link_targets() {
    local current_platform platform source target
    current_platform="$(managed_link_platform)" || return 1
    [ -f "$RETIRED_LINKS_FILE" ] || return 0
    while IFS='|' read -r platform source target; do
        case "$platform" in
        \#* | "") continue ;;
        esac
        [ "$platform" = all ] || [ "$platform" = "$current_platform" ] || continue
        if [ -L "${HOME}/${target}" ] &&
            [ "$(readlink "${HOME}/${target}" 2>/dev/null)" = \
                "${DOTFILES_DIR}/${source}" ]; then
            printf '%s\n' "${HOME}/${target}"
        fi
    done <"$RETIRED_LINKS_FILE"
}
