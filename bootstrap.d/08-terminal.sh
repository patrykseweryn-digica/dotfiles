#!/bin/bash

# Apply my GNOME Terminal colors and size to the default profile.
# Only values that differ from the GNOME defaults are listed; the palette
# is the default one. bootstrap.d/06-fonts.sh sets the font.
install_terminal_colors() {
    echo "[INFO] Installing terminal color scheme..."

    if ! check_installed gnome-terminal || ! check_installed gsettings; then
        echo "[INFO] GNOME Terminal not found, skipping color scheme"
        return
    fi

    # Apply once, so later changes made in the terminal preferences stay.
    local marker="${HOME}/.local/share/.terminal-colors-applied"
    if [ -f "$marker" ]; then
        echo "[INFO] Terminal color scheme already applied"
        return
    fi

    local profile_id
    profile_id=$(gsettings get org.gnome.Terminal.ProfilesList default | tr -d "'") || return 1
    if [ -z "$profile_id" ]; then
        echo "[WARN] GNOME Terminal has no default profile" >&2
        return 1
    fi

    local profile="org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:${profile_id}/"
    local key value
    while read -r key value; do
        gsettings set "$profile" "$key" "$value" || return 1
    done <<'SETTINGS'
use-theme-colors false
use-theme-transparency false
background-color 'rgb(0,43,54)'
foreground-color 'rgb(131,148,150)'
cursor-colors-set true
cursor-background-color '#bcbc67672f2f'
cursor-foreground-color '#292927272424'
default-size-columns 100
SETTINGS

    mkdir -p "$(dirname "$marker")"
    touch "$marker"
    echo "[INFO] Terminal color scheme applied"
}
