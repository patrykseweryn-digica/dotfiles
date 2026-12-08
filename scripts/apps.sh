#!/bin/bash
set -euo pipefail

default_dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTFILES_DIR="${DOTFILES_DIR:-$default_dotfiles_dir}"
if [ -z "${LINUX_APPS_INVENTORY:-}" ]; then
    if [ -f "${DOTFILES_DIR}/config/linux-apps.json" ]; then
        LINUX_APPS_INVENTORY="${DOTFILES_DIR}/config/linux-apps.json"
    else
        LINUX_APPS_INVENTORY="${default_dotfiles_dir}/config/linux-apps.json"
    fi
fi
if [ -z "${BREWFILE:-}" ]; then
    if [ -f "${DOTFILES_DIR}/Brewfile" ]; then
        BREWFILE="${DOTFILES_DIR}/Brewfile"
    else
        BREWFILE="${default_dotfiles_dir}/Brewfile"
    fi
fi

# shellcheck source=scripts/operation.sh
source "${default_dotfiles_dir}/scripts/operation.sh"
# shellcheck source=scripts/groups.sh
source "${default_dotfiles_dir}/scripts/groups.sh"

jq_run() {
    if [ -x "${JQ_BIN:-}" ]; then
        "$JQ_BIN" "$@"
    elif command -v jq >/dev/null 2>&1; then
        jq "$@"
    else
        "${MISE_BIN:-${HOME}/.local/bin/mise}" exec jq@latest -- jq "$@"
    fi
}

resolved_platform() {
    jq_run -r '.facts.platform' <<<"$DOTFILES_RESOLVED_JSON"
}

apps_branch_row() {
    jq_run -r '
        .nodes[] | select(.path == "apps") |
        [.state, (if .reason != "" then .reason else "-" end),
         (.chosen_elements | tostring)] | @tsv
    ' <<<"$DOTFILES_RESOLVED_JSON"
}

app_rows() {
    jq_run -r '
        .nodes[] | select(.total_elements == 0 and ((.casks // []) | length > 0)) |
        [.path, .label, .state,
         (if .reason != "" then .reason else "-" end),
         (.admin_command // "-"),
         (.casks | join(" "))] | @tsv
    ' <<<"$DOTFILES_RESOLVED_JSON"
}

validate_linux_apps() {
    jq_run -e '
        (.apps | type == "object") and
        all(.apps[];
            type == "object" and
            (((.apt // "") | type == "string" and length > 0) or
             ((.snap // "") | type == "string" and length > 0)) and
            ((has("snapClassic") | not) or (.snapClassic | type == "boolean")) and
            (.commands | type == "array" and length > 0 and
                all(.[]; type == "string" and length > 0))
        )
    ' "$LINUX_APPS_INVENTORY" >/dev/null || {
        echo "[ERROR] Invalid Linux app inventory: ${LINUX_APPS_INVENTORY}" >&2
        return 1
    }
}

linux_app_spec() {
    local cask="$1"
    jq_run -r --arg cask "$cask" '
        .apps[$cask] // empty |
        [(.apt // "-"), (.snap // "-"),
         (if .snapClassic == true then "true" else "false" end),
         (.commands | join(" "))] | @tsv
    ' "$LINUX_APPS_INVENTORY"
}

linux_app_installed() {
    local apt_pkg="$1" snap_pkg="$2" commands="$3" cmd
    for cmd in $commands; do
        command -v "$cmd" >/dev/null 2>&1 && return 0
    done
    if [ "$apt_pkg" != - ] && command -v dpkg-query >/dev/null 2>&1; then
        if dpkg-query -W -f='${Status}' "$apt_pkg" 2>/dev/null |
            grep -Fq 'install ok installed'; then
            return 0
        fi
    fi
    if [ "$snap_pkg" != - ] && command -v snap >/dev/null 2>&1; then
        if snap list "$snap_pkg" >/dev/null 2>&1; then
            return 0
        fi
    fi
    return 1
}

linux_choose_manager() {
    local apt_pkg="$1" snap_pkg="$2"
    if [ "$apt_pkg" != - ] && command -v apt-get >/dev/null 2>&1; then
        if [ "$snap_pkg" != - ] && command -v snap >/dev/null 2>&1 &&
            command -v apt-cache >/dev/null 2>&1; then
            if apt-cache show "$apt_pkg" >/dev/null 2>&1; then
                printf 'apt\n'
            else
                printf 'snap\n'
            fi
            return 0
        fi
        printf 'apt\n'
        return 0
    fi
    if [ "$snap_pkg" != - ] && command -v snap >/dev/null 2>&1; then
        printf 'snap\n'
        return 0
    fi
    return 1
}

linux_install_one() {
    local action="$1" label="$2" cask="$3"
    local spec apt_pkg snap_pkg snap_classic commands manager
    spec="$(linux_app_spec "$cask")"
    if [ -z "$spec" ]; then
        echo "[ERROR] ${label}: no Linux package entry for ${cask}" >&2
        return 1
    fi
    IFS=$'\t' read -r apt_pkg snap_pkg snap_classic commands <<<"$spec"

    if linux_app_installed "$apt_pkg" "$snap_pkg" "$commands"; then
        if [ "$action" = install ]; then
            [ "${DOTFILES_VERBOSE:-0}" != 1 ] ||
                echo "[INFO] ${label} is already installed"
            return 0
        fi
        if [ "$snap_pkg" != - ] && command -v snap >/dev/null 2>&1 &&
            snap list "$snap_pkg" >/dev/null 2>&1; then
            operation_run "$label" "refresh with snap" install -- \
                sudo snap refresh "$snap_pkg"
            return $?
        fi
        if [ "$apt_pkg" != - ] && command -v apt-get >/dev/null 2>&1; then
            operation_run "$label" "upgrade with apt-get" install -- \
                sudo apt-get install -y "$apt_pkg"
            return $?
        fi
        return 0
    fi

    manager="$(linux_choose_manager "$apt_pkg" "$snap_pkg")" || {
        echo "[ERROR] ${label}: no supported package manager (apt-get or snap)" >&2
        return 1
    }
    case "$manager" in
    apt)
        operation_run "$label" "install with apt-get" install -- \
            sudo apt-get install -y "$apt_pkg" &&
            operation_record_change apps "$label"
        ;;
    snap)
        if [ "$snap_classic" = true ]; then
            operation_run "$label" "install with snap" install -- \
                sudo snap install --classic "$snap_pkg" &&
                operation_record_change apps "$label"
        else
            operation_run "$label" "install with snap" install -- \
                sudo snap install "$snap_pkg" &&
                operation_record_change apps "$label"
        fi
        ;;
    esac
}

# Build a Brewfile for the active casks. Reuse the repository Brewfile when
# every declared cask is selected; otherwise write a temporary filtered file.
prepare_macos_brewfile() {
    local out_file="$1"
    local active_casks all_casks cask
    active_casks="$(jq_run -r '
        [.nodes[] | select(.total_elements == 0 and .state == "selected") |
         (.casks // [])[]] | sort | unique[]
    ' <<<"$DOTFILES_RESOLVED_JSON")"
    if [ -z "$active_casks" ]; then
        printf '\n'
        return 0
    fi
    if [ -f "$BREWFILE" ]; then
        all_casks="$(sed -n 's/^cask "\([^"]*\)"$/\1/p' "$BREWFILE" | LC_ALL=C sort -u)"
        if [ "$active_casks" = "$all_casks" ]; then
            printf '%s\n' "$BREWFILE"
            return 0
        fi
    fi
    : >"$out_file"
    while IFS= read -r cask; do
        [ -n "$cask" ] || continue
        printf 'cask "%s"\n' "$cask" >>"$out_file"
    done <<<"$active_casks"
    printf '%s\n' "$out_file"
}

plan_apps() {
    local platform="$1"
    local branch_state branch_reason chosen
    local path label state reason admin_cmd casks cask spec
    local apt_pkg snap_pkg snap_classic commands
    local tmp_brewfile="" bundle_file=""

    IFS=$'\t' read -r branch_state branch_reason chosen < <(apps_branch_row)
    if [ "$branch_state" = not_selected ] || [ "${chosen:-0}" -eq 0 ]; then
        printf 'SKIP\tapps\tnone\tApplications (apps): not selected\n'
        return 0
    fi
    if [ "$branch_state" != selected ]; then
        # plan_node_skips reports unmet screen/platform conditions per element.
        return 0
    fi

    if [ "$platform" = darwin ]; then
        while IFS=$'\t' read -r path label state reason admin_cmd casks; do
            [ -n "$path" ] || continue
            if [ "$state" = not_selected ]; then
                printf 'SKIP\tapps\tnone\t%s (%s): not selected\n' "$label" "$path"
            fi
        done < <(app_rows)
        tmp_brewfile="$(mktemp)" || return 1
        bundle_file="$(prepare_macos_brewfile "$tmp_brewfile")"
        if [ -z "$bundle_file" ]; then
            rm -f "$tmp_brewfile"
            return 0
        fi
        if ! command -v brew >/dev/null 2>&1; then
            printf 'SKIP\tapps\tnone\tHomebrew not found; skipping macOS applications\n'
        elif brew bundle check --no-upgrade --file "$bundle_file" >/dev/null 2>&1; then
            printf 'PASS\tapps\tnone\tmacOS applications match Brewfile\n'
        else
            printf 'UPDATE\tapps\tupdate\tmacOS applications need installation\n'
        fi
        rm -f "$tmp_brewfile"
        return 0
    fi

    validate_linux_apps || return 1
    while IFS=$'\t' read -r path label state reason admin_cmd casks; do
        [ -n "$path" ] || continue
        case "$state" in
        not_selected)
            printf 'SKIP\tapps\tnone\t%s (%s): not selected\n' "$label" "$path"
            ;;
        condition_unmet)
            # Only own sudo-blocked apps; plan_node_skips reports macOS-only apps.
            [ "$admin_cmd" != - ] || continue
            local installed=true
            for cask in $casks; do
                spec="$(linux_app_spec "$cask")"
                if [ -z "$spec" ]; then
                    installed=false
                    break
                fi
                IFS=$'\t' read -r apt_pkg snap_pkg snap_classic commands <<<"$spec"
                linux_app_installed "$apt_pkg" "$snap_pkg" "$commands" || {
                    installed=false
                    break
                }
            done
            if [ "$installed" = true ]; then
                printf 'PASS\tapps\tnone\t%s is available\n' "$label"
            else
                printf 'SKIP\tapps\tnone\t%s (%s): %s\n' "$label" "$path" "$reason"
            fi
            ;;
        selected)
            local all_present=true
            for cask in $casks; do
                spec="$(linux_app_spec "$cask")"
                if [ -z "$spec" ]; then
                    all_present=false
                    break
                fi
                IFS=$'\t' read -r apt_pkg snap_pkg snap_classic commands <<<"$spec"
                linux_app_installed "$apt_pkg" "$snap_pkg" "$commands" || {
                    all_present=false
                    break
                }
            done
            if [ "$all_present" = true ]; then
                printf 'PASS\tapps\tnone\t%s is available\n' "$label"
            else
                printf 'UPDATE\tapps\tupdate\t%s is missing\n' "$label"
            fi
            ;;
        esac
    done < <(app_rows)
}

run_macos_apps() {
    local action="$1"
    local path label state reason admin_cmd casks
    local tmp_brewfile="" bundle_file=""

    while IFS=$'\t' read -r path label state reason admin_cmd casks; do
        [ -n "$path" ] || continue
        if [ "$state" != selected ]; then
            [ "$reason" != - ] || reason="not selected"
            echo "[SKIP] ${label} (${path}): ${reason}"
        fi
    done < <(app_rows)

    tmp_brewfile="$(mktemp)" || return 1
    bundle_file="$(prepare_macos_brewfile "$tmp_brewfile")"
    if [ -n "$bundle_file" ]; then
        if ! command -v brew >/dev/null 2>&1; then
            echo "[WARN] Homebrew not found, skipping macOS app bundle"
        elif [ "$action" = install ]; then
            if brew bundle check --no-upgrade --file "$bundle_file" >/dev/null 2>&1; then
                echo "[INFO] Brewfile dependencies are already installed"
            else
                echo "[INFO] Installing missing macOS apps and tools from Brewfile..."
                if ! brew bundle install --no-upgrade --file "$bundle_file"; then
                    echo "[WARN] Brewfile installation had issues, continuing..."
                fi
            fi
        else
            echo "[INFO] Updating macOS apps from Brewfile..."
            if ! brew bundle install --file "$bundle_file"; then
                echo "[WARN] Brewfile update had issues, continuing..."
            fi
        fi
    fi
    rm -f "$tmp_brewfile"

    if [ -f "${default_dotfiles_dir}/bootstrap.d/10-macos-apps.sh" ]; then
        # shellcheck source=bootstrap.d/10-macos-apps.sh
        source "${default_dotfiles_dir}/bootstrap.d/10-macos-apps.sh"
        if path_active apps/dev/vscode; then
            IS_MACOS=true install_vscode_cli
        fi
        if path_active editors/vscode/extensions; then
            install_vscode_extensions || true
        fi
        if path_active apps/productivity/rectangle; then
            IS_MACOS=true apply_rectangle_defaults
        fi
    fi
}

run_linux_apps() {
    local action="$1" failed=false
    local path label state reason admin_cmd casks cask spec
    local apt_pkg snap_pkg snap_classic commands

    validate_linux_apps || return 1
    while IFS=$'\t' read -r path label state reason admin_cmd casks; do
        [ -n "$path" ] || continue
        if [ "$state" != selected ]; then
            if [ "$state" = condition_unmet ] && [ "$admin_cmd" != - ]; then
                local installed=true
                for cask in $casks; do
                    spec="$(linux_app_spec "$cask")"
                    if [ -z "$spec" ]; then
                        installed=false
                        break
                    fi
                    IFS=$'\t' read -r apt_pkg snap_pkg snap_classic commands <<<"$spec"
                    linux_app_installed "$apt_pkg" "$snap_pkg" "$commands" || {
                        installed=false
                        break
                    }
                done
                if [ "$installed" = true ]; then
                    [ "${DOTFILES_VERBOSE:-0}" != 1 ] ||
                        echo "[INFO] ${label} is already installed"
                    continue
                fi
            fi
            [ "$reason" != - ] || reason="not selected"
            echo "[SKIP] ${label} (${path}): ${reason}"
            continue
        fi
        for cask in $casks; do
            linux_install_one "$action" "$label" "$cask" || failed=true
        done
    done < <(app_rows)

    if path_active editors/vscode/extensions && command -v code >/dev/null 2>&1 &&
        [ -f "${default_dotfiles_dir}/bootstrap.d/10-macos-apps.sh" ]; then
        # shellcheck source=bootstrap.d/10-macos-apps.sh
        source "${default_dotfiles_dir}/bootstrap.d/10-macos-apps.sh"
        install_vscode_extensions || true
    fi

    [ "$failed" = false ]
}

main() {
    local action="${1:-}" platform branch_state branch_reason chosen
    case "$action" in
    plan | install | update) ;;
    *)
        echo "Usage: $0 [plan|install|update]" >&2
        return 1
        ;;
    esac

    paths_load || return 1
    platform="$(resolved_platform)"

    if [ "$action" = plan ]; then
        plan_apps "$platform"
        return $?
    fi

    IFS=$'\t' read -r branch_state branch_reason chosen < <(apps_branch_row)
    if [ "$branch_state" != selected ] || [ "${chosen:-0}" -eq 0 ]; then
        [ "$branch_reason" != - ] || branch_reason="not selected"
        echo "[SKIP] Applications (apps): ${branch_reason}"
        return 0
    fi

    if [ "$platform" = darwin ]; then
        run_macos_apps "$action"
    else
        run_linux_apps "$action"
    fi
}

main "$@"
