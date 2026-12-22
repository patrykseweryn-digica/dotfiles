#!/bin/bash

# Check if a font is installed (cross-platform)
font_is_installed() {
    local name="$1"
    if command -v fc-list >/dev/null 2>&1; then
        fc-list 2>/dev/null | grep -qi "$name"
    elif [ "$IS_MACOS" = true ]; then
        find "${HOME}/Library/Fonts" /Library/Fonts -iname "*${name}*" -print -quit 2>/dev/null | grep -q .
    else
        return 1
    fi
}

install_font() {
    local name="$1" url="$2"
    local font_dir
    if [ "$IS_MACOS" = true ]; then
        font_dir="${HOME}/Library/Fonts"
    else
        font_dir="${HOME}/.local/share/fonts"
    fi
    local tmp_dir

    mkdir -p "$font_dir"
    tmp_dir="$(mktemp -d)"

    echo "[INFO] Downloading ${name}..."
    if ! curl -fsSL "$url" -o "${tmp_dir}/font.zip"; then
        echo "[WARN] Failed to download ${name}" >&2
        rm -rf "$tmp_dir"
        return 1
    fi

    unzip -qo "${tmp_dir}/font.zip" -d "${tmp_dir}/extracted"

    # Copy only font files (ttf/otf), skip Windows-specific formats
    find "${tmp_dir}/extracted" \( -name "*.ttf" -o -name "*.otf" \) -type f \
        -exec cp {} "$font_dir/" \;

    rm -rf "$tmp_dir"
    echo "[INFO] ${name} installed to ${font_dir}"
}

# Figtree has no release archive; take both variable files from Google Fonts.
install_figtree() {
    local base="https://raw.githubusercontent.com/google/fonts/979fa3c1cbe8271f2e435dc57a78d35e46944159/ofl/figtree"
    local font_dir="${HOME}/.local/share/fonts"
    [ "$IS_MACOS" != true ] || font_dir="${HOME}/Library/Fonts"

    mkdir -p "$font_dir"
    echo "[INFO] Downloading Figtree..."
    if ! curl -fsSL "${base}/Figtree%5Bwght%5D.ttf" -o "${font_dir}/Figtree.ttf" ||
        ! curl -fsSL "${base}/Figtree-Italic%5Bwght%5D.ttf" -o "${font_dir}/Figtree-Italic.ttf"; then
        rm -f "${font_dir}/Figtree.ttf" "${font_dir}/Figtree-Italic.ttf"
        echo "[WARN] Failed to download Figtree" >&2
        return 1
    fi
    echo "[INFO] Figtree installed to ${font_dir}"
}

install_fonts() {
    local fonts_changed=false

    echo "[INFO] Installing fonts..."

    # JetBrains Mono Nerd Font (required by powerlevel10k)
    if font_is_installed "JetBrainsMono Nerd"; then
        echo "[INFO] JetBrains Mono Nerd Font is already installed"
    else
        install_font "JetBrains Mono Nerd Font" \
            "https://github.com/ryanoasis/nerd-fonts/releases/download/v3.4.0/JetBrainsMono.zip"
        fonts_changed=true
    fi

    # Maple Mono NF (GNOME Terminal font, includes powerlevel10k icons)
    if font_is_installed "Maple Mono NF"; then
        echo "[INFO] Maple Mono NF is already installed"
    else
        install_font "Maple Mono NF" \
            "https://github.com/subframe7536/maple-font/releases/download/v7.9/MapleMono-NF.zip"
        fonts_changed=true
    fi

    # Figtree (Obsidian text and interface font)
    if font_is_installed "Figtree"; then
        echo "[INFO] Figtree is already installed"
    else
        install_figtree
        fonts_changed=true
    fi

    # JetBrains Mono (clean monospace, no Nerd Font icons)
    if font_is_installed "JetBrains Mono"; then
        echo "[INFO] JetBrains Mono is already installed"
    else
        install_font "JetBrains Mono" \
            "https://github.com/JetBrains/JetBrainsMono/releases/download/v2.304/JetBrainsMono-2.304.zip"
        fonts_changed=true
    fi

    # FiraCode (programming font with ligatures)
    if font_is_installed "Fira Code"; then
        echo "[INFO] FiraCode is already installed"
    else
        install_font "FiraCode" \
            "https://github.com/tonsky/FiraCode/releases/download/6.2/Fira_Code_v6.2.zip"
        fonts_changed=true
    fi

    # Source Code Pro (Adobe)
    if font_is_installed "Source Code Pro"; then
        echo "[INFO] Source Code Pro is already installed"
    else
        install_font "Source Code Pro" \
            "https://github.com/adobe-fonts/source-code-pro/releases/download/2.042R-u%2F1.062R-i%2F1.026R-vf/TTF-source-code-pro-2.042R-u_1.062R-i.zip"
        fonts_changed=true
    fi

    # Cascadia Code (Microsoft, with Mono variant without ligatures)
    if font_is_installed "Cascadia"; then
        echo "[INFO] Cascadia Code is already installed"
    else
        install_font "Cascadia Code" \
            "https://github.com/microsoft/cascadia-code/releases/download/v2407.24/CascadiaCode-2407.24.zip"
        fonts_changed=true
    fi

    # Iosevka (ultra-configurable, narrow monospace)
    if font_is_installed "Iosevka"; then
        echo "[INFO] Iosevka is already installed"
    else
        install_font "Iosevka" \
            "https://github.com/be5invis/Iosevka/releases/download/v34.1.0/PkgTTF-Iosevka-34.1.0.zip"
        fonts_changed=true
    fi

    # Monaspace (GitHub, 5 stylistic variants with texture healing)
    if font_is_installed "Monaspace"; then
        echo "[INFO] Monaspace is already installed"
    else
        install_font "Monaspace" \
            "https://github.com/githubnext/monaspace/releases/download/v1.301/monaspace-static-v1.301.zip"
        fonts_changed=true
    fi

    # Rebuild font cache (Linux only — macOS handles this automatically)
    if [ "$fonts_changed" = true ] && command -v fc-cache >/dev/null 2>&1; then
        echo "[INFO] Rebuilding font cache..."
        fc-cache -f
    fi

    # Configure GNOME Terminal default font (Linux/GNOME only)
    if command -v gsettings >/dev/null 2>&1 && font_is_installed "Maple Mono NF"; then
        local profile_id
        profile_id=$(gsettings get org.gnome.Terminal.ProfilesList default 2>/dev/null | tr -d "'") || true
        if [ -n "$profile_id" ]; then
            local profile_path="org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:${profile_id}/"
            local current_font
            current_font=$(gsettings get "$profile_path" font 2>/dev/null | tr -d "'") || true
            if [ "$current_font" = "Maple Mono NF 16" ]; then
                echo "[INFO] GNOME Terminal font already set"
            else
                gsettings set "$profile_path" use-system-font false
                gsettings set "$profile_path" font 'Maple Mono NF 16'
                echo "[INFO] GNOME Terminal font set to Maple Mono NF 16"
            fi
        fi
    fi
}
