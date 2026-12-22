#!/bin/bash

OBSIDIAN_THINGS_URL="https://github.com/colineckert/obsidian-things/releases/download/2.2.6"

# Add my Obsidian settings to the vault. config/obsidian mirrors the vault's
# .obsidian directory and lists only values that differ from the defaults.
# Existing values win, so changes made in Obsidian survive every sync.
install_obsidian_settings() {
    local vault="${OBSIDIAN_VAULT:-${HOME}/Documents/just-stefan-things}"
    local source_dir="${DOTFILES_DIR}/config/obsidian"
    local target_dir="${vault}/.obsidian"

    if [ ! -d "$vault" ]; then
        echo "[INFO] Obsidian vault not found at ${vault}, skipping settings"
        return
    fi

    local source_path target merged
    while IFS= read -r source_path; do
        target="${target_dir}/${source_path#"${source_dir}/"}"
        mkdir -p "$(dirname "$target")"
        if [ ! -s "$target" ]; then
            cp "$source_path" "$target" || return 1
            echo "[INFO] Added ${target}"
            continue
        fi
        [[ "$target" == *.json ]] || continue

        # Objects merge key by key; a list stays as Obsidian saved it.
        merged="$(jq -s 'if (.[1] | type) == "object" then .[0] * .[1] else .[1] end' \
            "$source_path" "$target")" || {
            echo "[WARN] Cannot read ${target}" >&2
            return 1
        }
        if ! jq -e --argjson merged "$merged" '. == $merged' "$target" >/dev/null; then
            printf '%s\n' "$merged" >"${target}.dotfiles-tmp" || return 1
            mv "${target}.dotfiles-tmp" "$target" || return 1
            echo "[INFO] Added missing settings to ${target}"
        fi
    done < <(find "$source_dir" -type f \( -name '*.json' -o -name '*.css' \))

    local theme_dir="${target_dir}/themes/Things"
    if [ ! -f "${theme_dir}/theme.css" ]; then
        mkdir -p "$theme_dir"
        if ! curl -fsSL "${OBSIDIAN_THINGS_URL}/manifest.json" -o "${theme_dir}/manifest.json" ||
            ! curl -fsSL "${OBSIDIAN_THINGS_URL}/theme.css" -o "${theme_dir}/theme.css"; then
            rm -f "${theme_dir}/manifest.json" "${theme_dir}/theme.css"
            echo "[WARN] Failed to download the Things theme" >&2
            return 1
        fi
        echo "[INFO] Things theme installed"
    fi
    echo "[INFO] Obsidian settings are in place"
}
