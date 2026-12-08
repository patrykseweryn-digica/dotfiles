#!/bin/bash
# Verify work/identity isolation (employer Git identity and SSH key/host) and
# GUI application selection (macOS Brewfile filtering, Linux apt/snap install,
# no-sudo skip with admin command, and darwin-only skips).
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"

# Hook-local Git state must not redirect fixture repositories.
# shellcheck disable=SC2046
unset $(git -C "$DOTFILES_DIR" rev-parse --local-env-vars)
unset DOTFILES_FIRSTMATE_HOME CODEX_HOME CLAUDE_SETTINGS_FILE

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

MAKE_BIN="$(command -v make)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
set_smoke_base_path "$tmp_dir"
git_template="${tmp_dir}/git-template"
git_id_template="${tmp_dir}/git-id-template"
smoke_git_fixture_init "$git_template" master
smoke_git_fixture_init "$git_id_template" master --identity

stub_dir="${tmp_dir}/stubs"
work_fixture="${tmp_dir}/work-fixture"
work_stubs="${tmp_dir}/work-stubs"
mkdir -p "$stub_dir" "$work_fixture" "$work_stubs"

for command_name in npm curl gh; do
    cat >"${stub_dir}/${command_name}" <<'STUB'
#!/bin/bash
if [ "$(basename "$0")" = gh ] && [ "${1:-}" = dash ] &&
    [ "${2:-}" = --version ]; then
    echo "gh-dash 4.0.0"
    exit 0
fi
printf 'network %s %s\n' "$(basename "$0")" "$*" >>"$CALLS_LOG"
exit 99
STUB
    chmod +x "${stub_dir}/${command_name}"
done
for tool_cmd in yt-dlp ast-grep cmake-format pylint fallow; do
    printf '#!/bin/sh\necho "%s 1.0.0"\n' "$tool_cmd" >"${stub_dir}/${tool_cmd}"
    chmod +x "${stub_dir}/${tool_cmd}"
done
cat >"${stub_dir}/core-tools" <<'STUB'
#!/bin/bash
printf 'core-tools %s\n' "$*" >>"$CALLS_LOG"
case "$1" in
plan) printf 'PASS\ttools\tnone\tCore tool is available\n' ;;
install | update) ;;
*) exit 1 ;;
esac
STUB
cat >"${stub_dir}/mise" <<'STUB'
#!/bin/bash
set -eu
if [ "${1:-}" = --cd ]; then shift 2; fi
case "${1:-}" in
which) printf '%s\n' "$HOME/.local/bin/node" ;;
env) printf 'export PATH="%s:$PATH"\n' "$HOME/.local/bin" ;;
*) exit 0 ;;
esac
STUB
for adapter in sync-agents agent-tools; do
    case "$adapter" in
    sync-agents)
        real="${DOTFILES_DIR}/sync-agents.sh"
        rows='PASS\tsettings:codex\tnone\tCodex settings match\nPASS\thooks\tnone\tHerdr hook is available\n'
        ;;
    agent-tools)
        real="${DOTFILES_DIR}/scripts/agent-tools.sh"
        rows='PASS\ttools\tnone\tCodex is available\n'
        ;;
    esac
    cat >"${stub_dir}/${adapter}" <<STUB
#!/bin/bash
printf '%s %s\n' "$adapter" "\$*" >>"\$CALLS_LOG"
case "\$*" in
'--quiet state-plan' | plan)
    [ "\$GROUPS_CASE" = all ] || exec "$real" "\$@"
    printf '$rows'
    ;;
esac
exit 0
STUB
done
chmod +x "${stub_dir}/core-tools" "${stub_dir}/mise" "${stub_dir}/sync-agents" "${stub_dir}/agent-tools"

cp "${DOTFILES_DIR}/Makefile" "${DOTFILES_DIR}/justfile" "$work_fixture/"
cat >"${work_fixture}/install.sh" <<'STUB'
#!/bin/bash
set -eu
source "$GROUPS_TEST_REPO/install.sh"
setup_repo_git() { :; }
ensure_jq() { :; }
install_uv() { :; }
install_zsh() { :; }
install_oh_my_zsh() { :; }
install_tools() { :; }
install_fonts() { :; }
install_node() { :; }
activate_node() { :; }
install_developer_tools() { :; }
install_terminal_colors() { :; }
install_macos_apps() { :; }
install_tmux_plugins() { :; }
setup_firstmate() { :; }
configure_agent_apps() { :; }
sync_agent_config() { :; }
main
STUB
cat >"${work_stubs}/ssh-keygen" <<'STUB'
#!/bin/sh
key_path=""
comment=""
while [ "$#" -gt 0 ]; do
    case "$1" in
    -f) shift; key_path="$1" ;;
    -C) shift; comment="$1" ;;
    esac
    shift
done
[ -n "$key_path" ] || exit 1
printf 'private key\n' >"$key_path"
printf 'ssh-ed25519 stub %s\n' "$comment" >"${key_path}.pub"
STUB
chmod +x "${work_fixture}/install.sh" "${work_stubs}/ssh-keygen"
public_recipe_command "$work_fixture"

# Shared base Git remote + checkout (cloned per parallel sync case).
base_git="${tmp_dir}/base-git"
mkdir -p "$base_git"
git init --bare --quiet --initial-branch=master "${base_git}/remote.git"
smoke_git_fixture_clone "$git_id_template" "${base_git}/checkout"
touch "${base_git}/checkout/base"
git -C "${base_git}/checkout" add base
git -C "${base_git}/checkout" commit --quiet -m "test: initialize fixture"
git -C "${base_git}/checkout" remote add origin "${base_git}/remote.git"
git -C "${base_git}/checkout" push --quiet --set-upstream origin master

apps_narrow_bin="${tmp_dir}/apps-narrow-bin"
mkdir -p "$apps_narrow_bin"
for cmd in bash sh cat grep sed awk tr cut head tail paste mktemp mkfifo date tee rm mkdir mv cp ln touch chmod dirname basename uname env jq sort readlink sleep kill ps wc git make cmp diff find; do
    resolved="$(PATH="$SMOKE_BASE_PATH" command -v "$cmd" 2>/dev/null || true)"
    [ -n "$resolved" ] && ln -sf "$resolved" "${apps_narrow_bin}/${cmd}"
done
for py in python3.14 python3.13 python3.12 python3.11 python3; do
    resolved="$(PATH="$SMOKE_BASE_PATH" command -v "$py" 2>/dev/null || true)"
    [ -n "$resolved" ] && ln -sf "$resolved" "${apps_narrow_bin}/${py}"
done
cp "${stub_dir}/yt-dlp" "${stub_dir}/gh" "$apps_narrow_bin"/

write_env() {
    local file="$1"
    shift
    printf '%s\n' 'EMAIL=test@example.com' 'WORK_EMAIL=work@example.com' \
        'EDITOR=vim' "$@" >"$file"
}

expect_log_file() {
    grep -F -- "$2" "$1" >/dev/null ||
        fail "$3 (missing '$2' in $1)"
}

run_work_install() {
    local home="$1" env_file="$2" log_file="$3"
    env -u WORK_EMAIL -u XDG_CONFIG_HOME \
        HOME="$home" \
        PATH="${work_stubs}:${SMOKE_BASE_PATH}" \
        GROUPS_TEST_REPO="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$env_file" \
        DOTFILES_SCREEN=yes \
        DOTFILES_SKIP_SSH=false \
        "${PUBLIC_RECIPE[@]}" install \
        >"$log_file" 2>&1
}

run_work_status() {
    local home="$1" env_file="$2" log_file="$3" calls="$4"
    mkdir -p "${home}/.local/bin"
    ln -sf "${stub_dir}/mise" "${home}/.local/bin/mise"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${home}/.local/bin/node"
    chmod +x "${home}/.local/bin/node"
    env -u WORK_EMAIL -u XDG_CONFIG_HOME \
        HOME="$home" \
        PATH="${home}/.local/bin:${work_stubs}:${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=work \
        DOTFILES_ENV_FILE="$env_file" \
        DOTFILES_VERBOSE=1 \
        DOTFILES_SKIP_SSH=false \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" status \
        >"$log_file" 2>&1
}

run_work_sync() {
    local home="$1" env_file="$2" log_file="$3" calls="$4" checkout="$5"
    env -u WORK_EMAIL -u XDG_CONFIG_HOME \
        HOME="$home" \
        PATH="${home}/.local/bin:${work_stubs}:${stub_dir}:${SMOKE_BASE_PATH}" \
        CALLS_LOG="$calls" GROUPS_CASE=work \
        DOTFILES_DIR="$checkout" \
        DOTFILES_ENV_FILE="$env_file" \
        DOTFILES_SKIP_SSH=false \
        UPDATE_SCRIPT="${DOTFILES_DIR}/scripts/update-local.sh" \
        INSTALL_SCRIPT="${DOTFILES_DIR}/install.sh" \
        STATE_PLAN="${DOTFILES_DIR}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" sync \
        >"$log_file" 2>&1
}

test_work_identity_selected_sets_employer_git_and_ssh() {
    local cdir="${tmp_dir}/work-selected"
    local home="${cdir}/home"
    local env_file="${cdir}/work-selected.env"
    local calls="${cdir}/calls.log"
    local work_repo="${home}/apps/digica/project"
    local personal_repo="${home}/apps/personal/project"
    local migrated_home="${cdir}/migrated-home"

    mkdir -p "$home" "$migrated_home/.config"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    printf '%s\n' \
        'EMAIL=personal@example.com' \
        'WORK_EMAIL=work.alice@digica.test' \
        'EDITOR=vim' \
        'DOTFILES_SELECTION="work/identity"' >"$env_file"

    run_work_install "$home" "$env_file" "${cdir}/install.log" || {
        cat "${cdir}/install.log" >&2
        fail "install with work/identity selected failed"
    }

    smoke_git_fixture_clone "$git_template" "$work_repo"
    smoke_git_fixture_clone "$git_template" "$personal_repo"
    [ "$(env -u XDG_CONFIG_HOME HOME="$home" GIT_CONFIG_NOSYSTEM=1 \
        git -C "$work_repo" config user.email)" = 'work.alice@digica.test' ] ||
        fail "git config user.email in employer directory did not print WORK_EMAIL"
    [ "$(env -u XDG_CONFIG_HOME HOME="$home" GIT_CONFIG_NOSYSTEM=1 \
        git -C "$work_repo" config core.sshCommand)" = \
        'ssh -i ~/.ssh/id_ed25519_work -o IdentitiesOnly=yes' ] ||
        fail "git config core.sshCommand in employer directory did not use work key"
    [ "$(env -u XDG_CONFIG_HOME HOME="$home" GIT_CONFIG_NOSYSTEM=1 \
        git -C "$personal_repo" config user.email)" != 'work.alice@digica.test' ] ||
        fail "personal directory unexpectedly inherited WORK_EMAIL"

    [ -f "${home}/.ssh/id_ed25519" ] || fail "missing personal SSH key"
    [ -f "${home}/.ssh/id_ed25519_work" ] || fail "missing employer SSH key"
    grep -Fq 'work.alice@digica.test' "${home}/.ssh/id_ed25519_work.pub" ||
        fail "employer SSH public key missing WORK_EMAIL comment"
    [ -L "${home}/.ssh/config.d/work.conf" ] || fail "missing employer SSH host link"
    [ "$(readlink "${home}/.ssh/config.d/work.conf")" = "${DOTFILES_DIR}/config/ssh/work.conf" ] ||
        fail "employer SSH host link points elsewhere"
    grep -Fq 'Host github-work' "${home}/.ssh/config.d/work.conf" ||
        fail "employer SSH host config missing Host github-work"
    grep -Fq 'Include config.d/*.conf' "${home}/.ssh/config" ||
        fail "main SSH config missing config.d include"

    run_work_status "$home" "$env_file" "${cdir}/status.log" "$calls" || {
        cat "${cdir}/status.log" >&2
        fail "status failed for configured work/identity"
    }
    expect_log_file "${cdir}/status.log" '[PASS] work: Employer identity matches repository intent' \
        "status did not pass configured work/identity"

    rm -f "${home}/.config/git/config-work" "${home}/.ssh/config.d/work.conf"
    run_work_status "$home" "$env_file" "${cdir}/drift-status.log" "$calls" || {
        cat "${cdir}/drift-status.log" >&2
        fail "status failed on work/identity drift"
    }
    expect_log_file "${cdir}/drift-status.log" '[UPDATE] work: Employer identity needs repository state: employer Git identity, employer SSH host' \
        "status did not report missing employer Git and SSH host"

    run_work_sync "$home" "$env_file" "${cdir}/drift-sync.log" "$calls" "$checkout" || {
        cat "${cdir}/drift-sync.log" >&2
        fail "sync failed to restore drifted work/identity"
    }
    expect_log_file "${cdir}/drift-sync.log" '[RESULT] PASS' "sync did not pass after restoring work/identity"
    [ -f "${home}/.config/git/config-work" ] || fail "sync did not restore employer Git config"
    [ -L "${home}/.ssh/config.d/work.conf" ] || fail "sync did not restore employer SSH host link"

    # Existing machines with the retired ~/.config/git directory symlink migrate cleanly.
    ln -s "${DOTFILES_DIR}/config/git" "${migrated_home}/.config/git"
    run_work_install "$migrated_home" "$env_file" "${cdir}/migrated-install.log" || {
        cat "${cdir}/migrated-install.log" >&2
        fail "install failed migrating retired ~/.config/git symlink"
    }
    [ -d "${migrated_home}/.config/git" ] && [ ! -L "${migrated_home}/.config/git" ] ||
        fail "retired ~/.config/git directory symlink was not replaced with a real directory"
    [ -L "${migrated_home}/.config/git/config" ] ||
        fail "migrated ~/.config/git/config symlink missing"
    [ -f "${migrated_home}/.config/git/includes" ] ||
        fail "migrated ~/.config/git/includes missing"
    [ ! -e "${DOTFILES_DIR}/config/git/includes" ] ||
        fail "migration wrote includes into the dotfiles checkout"
    echo "[INFO] work/identity: selected sets employer Git identity and SSH key/host"
}

test_work_identity_excluded_allows_missing_work_email() {
    local cdir="${tmp_dir}/work-excluded"
    local home="${cdir}/home"
    local env_file="${cdir}/work-excluded.env"
    local calls="${cdir}/calls.log"
    local work_repo="${home}/apps/digica/project"

    mkdir -p "$home"
    printf '%s\n' \
        'EMAIL=personal@example.com' \
        'EDITOR=vim' \
        'DOTFILES_SELECTION=""' >"$env_file"

    run_work_install "$home" "$env_file" "${cdir}/install.log" || {
        cat "${cdir}/install.log" >&2
        fail "install failed when work/identity was excluded and WORK_EMAIL unset"
    }

    [ -L "${home}/.config/git/config" ] || fail "personal git config missing"
    [ -f "${home}/.ssh/id_ed25519" ] || fail "personal SSH key missing"
    [ -L "${home}/.ssh/config.d/dotfiles.conf" ] || fail "personal SSH config missing"

    [ ! -e "${home}/.ssh/id_ed25519_work" ] || fail "unexpected employer SSH key"
    [ ! -e "${home}/.ssh/id_ed25519_work.pub" ] || fail "unexpected employer SSH public key"
    [ ! -e "${home}/.ssh/config.d/work.conf" ] && [ ! -L "${home}/.ssh/config.d/work.conf" ] ||
        fail "unexpected employer SSH host link"
    if grep -Rq 'github-work\|id_ed25519_work' "${home}/.ssh"; then
        fail "employer SSH host or key reference present when work/identity excluded"
    fi

    [ ! -e "${home}/.config/git/config-work" ] || fail "unexpected employer Git config-work"
    [ ! -e "${home}/.config/git/includes" ] || fail "unexpected employer Git includes"
    if grep -Rq 'config-work\|digica' "${home}/.config/git"; then
        fail "employer Git work include present when work/identity excluded"
    fi

    smoke_git_fixture_clone "$git_template" "$work_repo"
    [ "$(env -u XDG_CONFIG_HOME HOME="$home" GIT_CONFIG_NOSYSTEM=1 \
        git -C "$work_repo" config user.email)" = 'patryk.seweryn@gmail.com' ] ||
        fail "employer directory did not fall back to personal email when work/identity excluded"

    run_work_status "$home" "$env_file" "${cdir}/status.log" "$calls" || {
        cat "${cdir}/status.log" >&2
        fail "status failed when work/identity was excluded and WORK_EMAIL unset"
    }
    expect_log_file "${cdir}/status.log" \
        '[SKIP] work: Employer Git identity, SSH key and host (work/identity): not selected' \
        "status did not report unselected work/identity as SKIP"
    echo "[INFO] work/identity: excluded allows missing WORK_EMAIL and omits employer Git/SSH"
}

test_work_identity_selected_without_work_email_fails_clearly() {
    local cdir="${tmp_dir}/work-missing-email"
    local home="${cdir}/home"
    local env_file="${cdir}/work-missing-email.env"
    local calls="${cdir}/calls.log"

    mkdir -p "$home"
    printf '%s\n' \
        'EMAIL=personal@example.com' \
        'EDITOR=vim' \
        'DOTFILES_SELECTION="work/identity"' >"$env_file"

    if run_work_install "$home" "$env_file" "${cdir}/install.log"; then
        fail "install succeeded with work/identity selected and WORK_EMAIL unset"
    fi
    expect_log_file "${cdir}/install.log" 'WORK_EMAIL is required for work/identity' \
        "install did not explain that WORK_EMAIL is required for work/identity"
    [ -z "$(ls -A "$home")" ] ||
        fail "install modified HOME despite missing WORK_EMAIL for work/identity"

    if run_work_status "$home" "$env_file" "${cdir}/status.log" "$calls"; then
        fail "status passed with work/identity selected and WORK_EMAIL unset"
    fi
    expect_log_file "${cdir}/status.log" '[FAIL] work: WORK_EMAIL is required for work/identity' \
        "status did not fail clearly when WORK_EMAIL is missing for work/identity"
    echo "[INFO] work/identity: selected without WORK_EMAIL fails clearly"
}

make_linux_app_stubs() {
    local dir="$1"
    mkdir -p "$dir"
    cat >"${dir}/sudo" <<'STUB'
#!/bin/bash
printf 'sudo %s\n' "$*" >>"$APPS_LINUX_LOG"
"$@"
STUB
    cat >"${dir}/dpkg-query" <<'STUB'
#!/bin/bash
pkg="${@: -1}"
if [ -f "${APPS_LINUX_STATE}/apt-${pkg}" ]; then
    echo "install ok installed"
    exit 0
fi
exit 1
STUB
    cat >"${dir}/apt-get" <<'STUB'
#!/bin/bash
pkg="${@: -1}"
printf 'apt-get %s\n' "$*" >>"$APPS_LINUX_LOG"
touch "${APPS_LINUX_STATE}/apt-${pkg}"
STUB
    cat >"${dir}/apt-cache" <<'STUB'
#!/bin/bash
[ "$1" = show ] || exit 1
case "$2" in
code | docker.io | google-chrome-stable | brave-browser | telegram-desktop | obsidian | spotify-client)
    exit 0
    ;;
esac
exit 1
STUB
    cat >"${dir}/snap" <<'STUB'
#!/bin/bash
if [ "$1" = list ]; then
    [ -f "${APPS_LINUX_STATE}/snap-${2}" ]
    exit
fi
pkg="${@: -1}"
printf 'snap %s\n' "$*" >>"$APPS_LINUX_LOG"
touch "${APPS_LINUX_STATE}/snap-${pkg}"
STUB
    chmod +x "${dir}/sudo" "${dir}/dpkg-query" "${dir}/apt-get" \
        "${dir}/apt-cache" "${dir}/snap"
}

prepare_apps_home() {
    local home="$1" platform="$2" env_file="$3"
    mkdir -p "${home}/.local/bin"
    ln -sf "${stub_dir}/mise" "${home}/.local/bin/mise"
    printf '#!/bin/sh\necho "v24.0.0"\n' >"${home}/.local/bin/node"
    chmod +x "${home}/.local/bin/node"
    env HOME="$home" DOTFILES_ENV_FILE="$env_file" DOTFILES_DIR="$DOTFILES_DIR" \
        DOTFILES_PLATFORM="$platform" DOTFILES_SCREEN=yes HAS_SUDO=true \
        PATH="${home}/.local/bin:${apps_narrow_bin}" \
        bash -c '
            source "$1/install.sh" &&
                update_managed_links >/dev/null &&
                configure_mise_env_profile >/dev/null
        ' _ "$DOTFILES_DIR"
}

test_excluding_apps_media_macos() {
    local cdir="${tmp_dir}/apps-macos"
    local calls="${cdir}/calls.log"
    local apps_env="${cdir}/apps-no-media.env"
    local apps_home="${cdir}/home"
    local stubs="${cdir}/stubs"
    local brew_log="${cdir}/brew.log"
    local brew_files="${cdir}/brew-files.log"
    local brew_state="${cdir}/brew.state"
    mkdir -p "$stubs"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    write_env "$apps_env" 'DOTFILES_SELECTION=apps,-apps/media'
    cat >"${stubs}/brew" <<'STUB'
#!/bin/bash
if [ "$1" = --prefix ]; then
    printf '%s/.local\n' "$HOME"
    exit 0
fi
printf 'brew %s\n' "$*" >>"$APPS_BREW_LOG"
file="" prev=""
for arg in "$@"; do
    if [ "$prev" = --file ]; then
        file="$arg"
        break
    fi
    prev="$arg"
done
if [ -n "$file" ] && [ -f "$file" ]; then
    cat "$file" >>"$APPS_BREW_FILES"
    printf -- '---\n' >>"$APPS_BREW_FILES"
fi
if [ "$1 $2" = "bundle check" ]; then
    [ -f "$APPS_BREW_STATE" ]
    exit
fi
if [ "$1 $2" = "bundle install" ]; then
    touch "$APPS_BREW_STATE"
fi
exit 0
STUB
    printf '#!/bin/sh\nexit 0\n' >"${stubs}/defaults"
    chmod +x "${stubs}/brew" "${stubs}/defaults"
    prepare_apps_home "$apps_home" darwin "$apps_env"
    local recipe
    for recipe in sync upgrade; do
        rm -f "$brew_state"
        : >"$brew_log"
        : >"$brew_files"
        env HOME="$apps_home" \
            PATH="${apps_home}/.local/bin:${stubs}:${apps_narrow_bin}" \
            CALLS_LOG="$calls" GROUPS_CASE=apps \
            APPS_BREW_LOG="$brew_log" \
            APPS_BREW_FILES="$brew_files" \
            APPS_BREW_STATE="$brew_state" \
            DOTFILES_PLATFORM=darwin DOTFILES_SCREEN=yes HAS_SUDO=true \
            DOTFILES_DIR="$checkout" DOTFILES_ENV_FILE="$apps_env" \
            UPDATE_SCRIPT="${DOTFILES_DIR}/scripts/update-local.sh" \
            INSTALL_SCRIPT="${DOTFILES_DIR}/install.sh" \
            STATE_PLAN="${DOTFILES_DIR}/scripts/state-plan.sh" \
            CORE_TOOLS="${stub_dir}/core-tools" \
            SYNC_AGENTS="${stub_dir}/sync-agents" \
            AGENT_TOOLS="${stub_dir}/agent-tools" \
            GUI_APPS="${DOTFILES_DIR}/scripts/apps.sh" \
            "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" "$recipe" \
            >"${cdir}/${recipe}.log" 2>&1 || {
            cat "${cdir}/${recipe}.log" >&2
            fail "macOS ${recipe} with apps,-apps/media failed"
        }
        expect_log_file "${cdir}/${recipe}.log" '[RESULT] PASS' "macOS ${recipe} did not pass"
        expect_log_file "${cdir}/${recipe}.log" 'apps/media/spotify' "macOS ${recipe} did not name apps/media/spotify"
        expect_log_file "${cdir}/${recipe}.log" 'not selected' "macOS ${recipe} did not report not selected for Spotify"
        grep -Fx 'cask "visual-studio-code"' "$brew_files" >/dev/null ||
            fail "macOS ${recipe} omitted visual-studio-code from Brewfile"
        if grep -Fx 'cask "spotify"' "$brew_files" >/dev/null; then
            fail "macOS ${recipe} passed excluded spotify cask to brew bundle"
        fi
    done
}

test_excluding_apps_media_linux() {
    local cdir="${tmp_dir}/apps-linux"
    local calls="${cdir}/calls.log"
    local apps_env="${cdir}/apps-no-media.env"
    local apps_home="${cdir}/home"
    local stubs="${cdir}/stubs"
    local linux_log="${cdir}/linux.log"
    local linux_state="${cdir}/state"
    mkdir -p "$linux_state"
    make_linux_app_stubs "$stubs"
    smoke_copy_tree "$base_git" "${cdir}/git"
    local checkout="${cdir}/git/checkout"
    git -C "$checkout" remote set-url origin "${cdir}/git/remote.git"
    write_env "$apps_env" 'DOTFILES_SELECTION=apps,-apps/media'
    prepare_apps_home "$apps_home" linux "$apps_env"
    local recipe
    for recipe in sync upgrade; do
        rm -f "${linux_state}"/*
        : >"$linux_log"
        env HOME="$apps_home" \
            PATH="${apps_home}/.local/bin:${stubs}:${apps_narrow_bin}" \
            CALLS_LOG="$calls" GROUPS_CASE=apps \
            APPS_LINUX_LOG="$linux_log" \
            APPS_LINUX_STATE="$linux_state" \
            DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
            DOTFILES_DIR="$checkout" DOTFILES_ENV_FILE="$apps_env" \
            UPDATE_SCRIPT="${DOTFILES_DIR}/scripts/update-local.sh" \
            INSTALL_SCRIPT="${DOTFILES_DIR}/install.sh" \
            STATE_PLAN="${DOTFILES_DIR}/scripts/state-plan.sh" \
            CORE_TOOLS="${stub_dir}/core-tools" \
            SYNC_AGENTS="${stub_dir}/sync-agents" \
            AGENT_TOOLS="${stub_dir}/agent-tools" \
            GUI_APPS="${DOTFILES_DIR}/scripts/apps.sh" \
            "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" "$recipe" \
            >"${cdir}/${recipe}.log" 2>&1 || {
            cat "${cdir}/${recipe}.log" >&2
            fail "Linux ${recipe} with apps,-apps/media failed"
        }
        expect_log_file "${cdir}/${recipe}.log" '[RESULT] PASS' "Linux ${recipe} did not pass"
        expect_log_file "${cdir}/${recipe}.log" 'apps/media/spotify' "Linux ${recipe} did not name apps/media/spotify"
        expect_log_file "${cdir}/${recipe}.log" 'not selected' "Linux ${recipe} did not report not selected for Spotify"
        grep -Fx 'sudo apt-get install -y code' "$linux_log" >/dev/null ||
            fail "Linux ${recipe} did not install VS Code via apt-get"
        grep -Fx 'sudo snap install slack' "$linux_log" >/dev/null ||
            fail "Linux ${recipe} did not install Slack via snap"
        if grep -F 'spotify' "$linux_log" >/dev/null; then
            fail "Linux ${recipe} installed excluded Spotify"
        fi
        expect_log_file "${cdir}/${recipe}.log" 'apps/dev/ghostty' "Linux ${recipe} did not skip darwin-only Ghostty"
        expect_log_file "${cdir}/${recipe}.log" 'macOS only' "Linux ${recipe} did not report macOS only reason"
    done
    echo "[INFO] apps: excluding apps/media skips Spotify with apps/media/spotify and not selected on macOS and Linux"
}

test_linux_apps_install_and_nosudo() {
    # test_linux_apps_install_via_apt_or_snap_and_skip_without_sudo
    local cdir="${tmp_dir}/apps-linux-nosudo"
    local calls="${cdir}/calls.log"
    local linux_apps_env="${cdir}/linux-apps-only.env"
    local apps_home="${cdir}/home"
    local stubs="${cdir}/stubs"
    local snap_only="${cdir}/snap-only"
    local linux_log="${cdir}/linux.log"
    local linux_state="${cdir}/state"
    mkdir -p "$linux_state" "$snap_only"
    make_linux_app_stubs "$stubs"
    cp "${stubs}/sudo" "${stubs}/dpkg-query" "${stubs}/snap" "$snap_only"/
    write_env "$linux_apps_env" 'DOTFILES_SELECTION=apps/dev/vscode,apps/dev/ghostty,apps/hardware/qmk-toolbox'
    prepare_apps_home "$apps_home" linux "$linux_apps_env"

    rm -f "${linux_state}"/*
    : >"$linux_log"
    env HOME="$apps_home" DOTFILES_DIR="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$linux_apps_env" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
        APPS_LINUX_LOG="$linux_log" APPS_LINUX_STATE="$linux_state" \
        PATH="${stubs}:${apps_narrow_bin}" \
        bash -c 'source "$1/bootstrap.d/10-macos-apps.sh" && IS_LINUX=true install_macos_apps' \
        _ "$DOTFILES_DIR" >"${cdir}/apt-install.log" 2>&1 || {
        cat "${cdir}/apt-install.log" >&2
        fail "Linux apt install of apps/dev/vscode failed"
    }
    grep -Fx 'sudo apt-get install -y code' "$linux_log" >/dev/null ||
        fail "Linux apt install did not install VS Code via apt-get"
    expect_log_file "${cdir}/apt-install.log" '[SKIP] Ghostty (apps/dev/ghostty): macOS only' \
        "Linux apt install did not skip darwin-only Ghostty"
    expect_log_file "${cdir}/apt-install.log" '[SKIP] QMK Toolbox (apps/hardware/qmk-toolbox): macOS only' \
        "Linux apt install did not skip darwin-only QMK Toolbox"

    rm -f "${linux_state}"/*
    : >"$linux_log"
    env HOME="$apps_home" DOTFILES_DIR="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$linux_apps_env" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
        APPS_LINUX_LOG="$linux_log" APPS_LINUX_STATE="$linux_state" \
        PATH="${snap_only}:${apps_narrow_bin}" \
        bash -c 'source "$1/bootstrap.d/10-macos-apps.sh" && IS_LINUX=true install_macos_apps' \
        _ "$DOTFILES_DIR" >"${cdir}/snap-install.log" 2>&1 || {
        cat "${cdir}/snap-install.log" >&2
        fail "Linux snap install of apps/dev/vscode failed"
    }
    grep -Fx 'sudo snap install --classic code' "$linux_log" >/dev/null ||
        fail "Linux snap install did not install VS Code via snap --classic"

    rm -f "${linux_state}"/*
    : >"$linux_log"
    env HOME="$apps_home" DOTFILES_DIR="$DOTFILES_DIR" \
        DOTFILES_ENV_FILE="$linux_apps_env" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
        APPS_LINUX_LOG="$linux_log" APPS_LINUX_STATE="$linux_state" \
        PATH="${stubs}:${apps_narrow_bin}" \
        bash -c 'source "$1/bootstrap.d/10-macos-apps.sh" && IS_LINUX=true install_macos_apps' \
        _ "$DOTFILES_DIR" >"${cdir}/nosudo-install.log" 2>&1 || {
        cat "${cdir}/nosudo-install.log" >&2
        fail "Linux no-sudo install of apps/dev/vscode failed"
    }
    [ ! -s "$linux_log" ] || fail "Linux no-sudo install ran sudo: $(cat "$linux_log")"
    expect_log_file "${cdir}/nosudo-install.log" \
        '[SKIP] VS Code (apps/dev/vscode): needs sudo (run: sudo apt-get install -y code)' \
        "Linux no-sudo install did not print the administrator command"
    expect_log_file "${cdir}/nosudo-install.log" '[SKIP] Ghostty (apps/dev/ghostty): macOS only' \
        "Linux no-sudo install did not skip darwin-only Ghostty"
    expect_log_file "${cdir}/nosudo-install.log" '[SKIP] QMK Toolbox (apps/hardware/qmk-toolbox): macOS only' \
        "Linux no-sudo install did not skip darwin-only QMK Toolbox"

    env HOME="$apps_home" \
        PATH="${apps_home}/.local/bin:${stubs}:${apps_narrow_bin}" \
        CALLS_LOG="$calls" GROUPS_CASE=apps \
        APPS_LINUX_STATE="$linux_state" \
        DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=false \
        DOTFILES_DIR="$DOTFILES_DIR" DOTFILES_ENV_FILE="$linux_apps_env" \
        STATE_PLAN="${DOTFILES_DIR}/scripts/state-plan.sh" \
        CORE_TOOLS="${stub_dir}/core-tools" \
        SYNC_AGENTS="${stub_dir}/sync-agents" \
        AGENT_TOOLS="${stub_dir}/agent-tools" \
        GUI_APPS="${DOTFILES_DIR}/scripts/apps.sh" \
        "$MAKE_BIN" --no-print-directory -C "$DOTFILES_DIR" status \
        >"${cdir}/nosudo-status.log" 2>&1 || {
        cat "${cdir}/nosudo-status.log" >&2
        fail "Linux no-sudo status for apps failed"
    }
    expect_log_file "${cdir}/nosudo-status.log" \
        '[SKIP] apps: VS Code (apps/dev/vscode): needs sudo (run: sudo apt-get install -y code)' \
        "Linux no-sudo status did not report the VS Code administrator command"
    expect_log_file "${cdir}/nosudo-status.log" \
        '[SKIP] conditions: Ghostty (apps/dev/ghostty): macOS only' \
        "Linux no-sudo status did not skip darwin-only Ghostty"
    expect_log_file "${cdir}/nosudo-status.log" \
        '[SKIP] conditions: QMK Toolbox (apps/hardware/qmk-toolbox): macOS only' \
        "Linux no-sudo status did not skip darwin-only QMK Toolbox"
    echo "[INFO] apps: Linux apps install via apt or snap with sudo, skip with admin command without sudo, and skip darwin-only apps"
}

smoke_parallel_init "${tmp_dir}/parallel" 6
smoke_parallel_add "work-selected" test_work_identity_selected_sets_employer_git_and_ssh
smoke_parallel_add "work-excluded" test_work_identity_excluded_allows_missing_work_email
smoke_parallel_add "work-missing-email" test_work_identity_selected_without_work_email_fails_clearly
smoke_parallel_add "apps-macos" test_excluding_apps_media_macos
smoke_parallel_add "apps-linux" test_excluding_apps_media_linux
smoke_parallel_add "apps-linux-nosudo" test_linux_apps_install_and_nosudo
smoke_parallel_wait

echo "[INFO] Install group work identity and apps smoke test passed"
