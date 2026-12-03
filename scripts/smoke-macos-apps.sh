#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

tmp_dir="$(mktemp -d)"
cleanup() {
    rm -rf "$tmp_dir"
}
trap cleanup EXIT
set_smoke_base_path "$tmp_dir"

stub_dir="${tmp_dir}/stubs"
brew_prefix="${tmp_dir}/brew-prefix"
vscode_cli="${tmp_dir}/Visual Studio Code.app/Contents/Resources/app/bin/code"
brew_log="${tmp_dir}/brew.log"
brew_files_log="${tmp_dir}/brew-files.log"
code_log="${tmp_dir}/code.log"
defaults_log="${tmp_dir}/defaults.log"
brew_state="${tmp_dir}/brew.state"
code_state="${tmp_dir}/code.state"
env_all="${tmp_dir}/all.env"
env_partial="${tmp_dir}/partial.env"

mkdir -p "$stub_dir" "$(dirname "$vscode_cli")"
printf 'DOTFILES_SELECTION=editors/vscode,apps\n' >"$env_all"
printf 'DOTFILES_SELECTION=apps,-apps/media,-apps/productivity/rectangle\n' >"$env_partial"
: >"$brew_log"
: >"$brew_files_log"
: >"$code_log"
: >"$defaults_log"
: >"$code_state"

cat >"${stub_dir}/brew" <<'STUB'
#!/bin/sh
if [ "$1" = "--prefix" ]; then
    printf '%s\n' "$BREW_PREFIX"
    exit 0
fi
echo "brew $*" >> "$BREW_LOG"
file=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "--file" ]; then
        file="$arg"
        break
    fi
    prev="$arg"
done
if [ -n "$file" ] && [ -f "$file" ]; then
    cat "$file" >> "$BREW_FILES_LOG"
    printf -- '---\n' >> "$BREW_FILES_LOG"
fi
if [ "$1 $2" = "bundle check" ]; then
    [ -f "$BREW_STATE" ]
    exit
fi
if [ "$1 $2" = "bundle install" ]; then
    touch "$BREW_STATE"
fi
exit 0
STUB
chmod +x "${stub_dir}/brew"

cat >"$vscode_cli" <<'STUB'
#!/bin/sh
if [ "$1" = --list-extensions ]; then
    cat "$CODE_STATE"
    exit 0
fi
echo "code $*" >> "$CODE_LOG"
if [ "$1" = --install-extension ]; then
    printf '%s\n' "$2" >> "$CODE_STATE"
fi
exit 0
STUB
chmod +x "$vscode_cli"

cat >"${stub_dir}/defaults" <<'STUB'
#!/bin/sh
echo "defaults $*" >> "$DEFAULTS_LOG"
exit 0
STUB
chmod +x "${stub_dir}/defaults"

# Build a clean POSIX PATH so host GUI binaries (e.g. /usr/bin/code, /usr/bin/snap)
# never interfere with stubbed macOS or Linux app installs.
narrow_bin="${tmp_dir}/narrow-bin"
mkdir -p "$narrow_bin"
for cmd in bash sh cat grep sed awk tr cut head tail paste mktemp mkfifo date tee rm mkdir mv cp ln touch chmod dirname basename uname env jq sort readlink sleep kill ps wc; do
    resolved="$(PATH="$SMOKE_BASE_PATH" command -v "$cmd" 2>/dev/null || true)"
    [ -n "$resolved" ] && ln -sf "$resolved" "${narrow_bin}/${cmd}"
done
for py in python3.14 python3.13 python3.12 python3.11 python3; do
    resolved="$(PATH="$SMOKE_BASE_PATH" command -v "$py" 2>/dev/null || true)"
    [ -n "$resolved" ] && ln -sf "$resolved" "${narrow_bin}/${py}"
done

run_macos_apps_case() {
    local platform="$1" screen="$2" env_file="$3" out_log="$4"
    (
        export DOTFILES_DIR
        export DOTFILES_ENV_FILE="$env_file"
        export DOTFILES_PLATFORM="$platform"
        export DOTFILES_SCREEN="$screen"
        export HAS_SUDO=false
        IS_MACOS=false
        IS_LINUX=false
        [ "$platform" != darwin ] || IS_MACOS=true
        [ "$platform" != linux ] || IS_LINUX=true
        export IS_MACOS IS_LINUX
        export PATH="${stub_dir}:${brew_prefix}/bin:${narrow_bin}"
        export BREW_PREFIX="$brew_prefix"
        export VSCODE_CLI_PATH="$vscode_cli"
        export BREW_LOG="$brew_log"
        export BREW_FILES_LOG="$brew_files_log"
        export CODE_LOG="$code_log"
        export DEFAULTS_LOG="$defaults_log"
        export BREW_STATE="$brew_state"
        export CODE_STATE="$code_state"

        # shellcheck source=/dev/null
        source "${DOTFILES_DIR}/bootstrap.d/10-macos-apps.sh"
        install_macos_apps
    ) >"$out_log" 2>&1
}

# Headless Linux skips apps completely without touching brew, code, or defaults.
run_macos_apps_case linux no "$env_all" "${tmp_dir}/linux-headless.log"
[ ! -s "$brew_log" ] || fail "headless Linux should not run brew"
[ ! -s "$code_log" ] || fail "headless Linux should not install VS Code extensions"
[ ! -s "$defaults_log" ] || fail "headless Linux should not write Rectangle defaults"
grep -F '[SKIP] Applications (apps): needs a screen' "${tmp_dir}/linux-headless.log" >/dev/null ||
    fail "headless Linux did not report screen skip"

# Full macOS selection uses Brewfile with --no-upgrade, links code CLI, installs extensions, and sets Rectangle defaults.
run_macos_apps_case darwin yes "$env_all" "${tmp_dir}/macos-all-1.log"
grep -F "brew bundle install --no-upgrade --file ${DOTFILES_DIR}/Brewfile" \
    "$brew_log" >/dev/null 2>&1 || fail "Brewfile install may upgrade existing packages"
[ -L "${brew_prefix}/bin/code" ] || fail "VS Code CLI symlink was not created"
[ "$(readlink "${brew_prefix}/bin/code")" = "$vscode_cli" ] || fail "VS Code CLI symlink points at wrong target"
grep -F "code --install-extension " "$code_log" >/dev/null 2>&1 || fail "VS Code extensions were not installed on macOS"
grep -F "defaults write com.knollsoft.Rectangle" "$defaults_log" >/dev/null 2>&1 || fail "Rectangle defaults were not applied on macOS"

# Repeat run skips already-installed Brewfile casks and VS Code extensions.
: >"$brew_log"
: >"$code_log"
run_macos_apps_case darwin yes "$env_all" "${tmp_dir}/macos-all-2.log"
grep -F "brew bundle check --no-upgrade --file ${DOTFILES_DIR}/Brewfile" \
    "$brew_log" >/dev/null 2>&1 || fail "Brewfile check included outdated packages"
if grep -F "brew bundle install" "$brew_log" >/dev/null 2>&1; then
    fail "matching Brewfile dependencies were reinstalled"
fi
[ ! -s "$code_log" ] || fail "installed VS Code extensions were reinstalled"

# Partial macOS selection filters Brewfile, skips Spotify with path/reason, and skips Rectangle defaults.
rm -f "$brew_state"
: >"$brew_log"
: >"$brew_files_log"
: >"$defaults_log"
run_macos_apps_case darwin yes "$env_partial" "${tmp_dir}/macos-partial.log"
grep -F '[SKIP] Spotify (apps/media/spotify): not selected' "${tmp_dir}/macos-partial.log" >/dev/null ||
    fail "partial macOS install did not skip Spotify with apps/media/spotify and not selected"
grep -Fx 'cask "visual-studio-code"' "$brew_files_log" >/dev/null ||
    fail "partial macOS install omitted selected visual-studio-code cask"
if grep -Fx 'cask "spotify"' "$brew_files_log" >/dev/null; then
    fail "partial macOS install included excluded spotify cask"
fi
if grep -Fx 'cask "rectangle"' "$brew_files_log" >/dev/null; then
    fail "partial macOS install included excluded rectangle cask"
fi
[ ! -s "$defaults_log" ] || fail "partial macOS install applied Rectangle defaults although rectangle was excluded"

# Linux screened apps: apt, snap (--classic), no-sudo skip with admin command, and darwin-only skip.
linux_env="${tmp_dir}/linux-vscode.env"
printf 'DOTFILES_SELECTION=apps/dev/vscode,apps/dev/ghostty,apps/hardware/qmk-toolbox\n' >"$linux_env"
linux_apt_stubs="${tmp_dir}/linux-apt-stubs"
linux_snap_stubs="${tmp_dir}/linux-snap-stubs"
linux_log="${tmp_dir}/linux-pkg.log"
mkdir -p "$linux_apt_stubs" "$linux_snap_stubs"

for dir in "$linux_apt_stubs" "$linux_snap_stubs"; do
    cat >"${dir}/sudo" <<'STUB'
#!/bin/bash
printf 'sudo %s\n' "$*" >>"$LINUX_PKG_LOG"
"$@"
STUB
    cat >"${dir}/dpkg-query" <<'STUB'
#!/bin/sh
exit 1
STUB
    chmod +x "${dir}/sudo" "${dir}/dpkg-query"
done

cat >"${linux_apt_stubs}/apt-get" <<'STUB'
#!/bin/bash
printf 'apt-get %s\n' "$*" >>"$LINUX_PKG_LOG"
STUB
cat >"${linux_apt_stubs}/apt-cache" <<'STUB'
#!/bin/bash
[ "$1" = show ] && [ "$2" = code ]
STUB
chmod +x "${linux_apt_stubs}/apt-get" "${linux_apt_stubs}/apt-cache"

cat >"${linux_snap_stubs}/snap" <<'STUB'
#!/bin/bash
if [ "$1" = list ]; then
    exit 1
fi
printf 'snap %s\n' "$*" >>"$LINUX_PKG_LOG"
STUB
chmod +x "${linux_snap_stubs}/snap"

# 1) Screened Linux with sudo + apt-get installs VS Code via apt-get and skips darwin-only apps.
: >"$linux_log"
env DOTFILES_DIR="$DOTFILES_DIR" DOTFILES_ENV_FILE="$linux_env" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
    LINUX_PKG_LOG="$linux_log" \
    PATH="${linux_apt_stubs}:${narrow_bin}" \
    "${DOTFILES_DIR}/scripts/apps.sh" install >"${tmp_dir}/linux-apt.log" 2>&1 || {
    cat "${tmp_dir}/linux-apt.log" >&2
    fail "Linux apt app install failed"
}
grep -Fx 'sudo apt-get install -y code' "$linux_log" >/dev/null ||
    fail "Linux apt app install did not run sudo apt-get install -y code"
grep -F '[SKIP] Ghostty (apps/dev/ghostty): macOS only' "${tmp_dir}/linux-apt.log" >/dev/null ||
    fail "Linux apt app install did not skip Ghostty with macOS only"
grep -F '[SKIP] QMK Toolbox (apps/hardware/qmk-toolbox): macOS only' "${tmp_dir}/linux-apt.log" >/dev/null ||
    fail "Linux apt app install did not skip QMK Toolbox with macOS only"

# 2) Screened Linux with sudo + snap installs VS Code via snap --classic.
: >"$linux_log"
env DOTFILES_DIR="$DOTFILES_DIR" DOTFILES_ENV_FILE="$linux_env" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
    LINUX_PKG_LOG="$linux_log" \
    PATH="${linux_snap_stubs}:${narrow_bin}" \
    "${DOTFILES_DIR}/scripts/apps.sh" install >"${tmp_dir}/linux-snap.log" 2>&1 || {
    cat "${tmp_dir}/linux-snap.log" >&2
    fail "Linux snap app install failed"
}
grep -Fx 'sudo snap install --classic code' "$linux_log" >/dev/null ||
    fail "Linux snap app install did not run sudo snap install --classic code"

# 3) Screened Linux without sudo skips VS Code with the administrator command and never runs sudo.
: >"$linux_log"
env DOTFILES_DIR="$DOTFILES_DIR" DOTFILES_ENV_FILE="$linux_env" \
    DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
    LINUX_PKG_LOG="$linux_log" \
    PATH="${linux_snap_stubs}:${narrow_bin}" \
    "${DOTFILES_DIR}/scripts/apps.sh" install >"${tmp_dir}/linux-nosudo.log" 2>&1 || {
    cat "${tmp_dir}/linux-nosudo.log" >&2
    fail "Linux no-sudo app install failed"
}
[ ! -s "$linux_log" ] || fail "Linux no-sudo app install invoked sudo/snap: $(cat "$linux_log")"
grep -F '[SKIP] VS Code (apps/dev/vscode): needs sudo (run: sudo snap install --classic code)' \
    "${tmp_dir}/linux-nosudo.log" >/dev/null ||
    fail "Linux no-sudo app install omitted the administrator command"
grep -F '[SKIP] Ghostty (apps/dev/ghostty): macOS only' "${tmp_dir}/linux-nosudo.log" >/dev/null ||
    fail "Linux no-sudo app install did not skip Ghostty with macOS only"

echo "[INFO] GUI apps smoke test passed"
