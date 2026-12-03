#!/bin/bash

install_zsh_from_package_manager() {
    if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get update && sudo apt-get install -y zsh
    elif command -v yum >/dev/null 2>&1; then
        sudo yum install -y zsh
    elif command -v dnf >/dev/null 2>&1; then
        sudo dnf install -y zsh
    elif command -v pacman >/dev/null 2>&1; then
        sudo pacman -S --noconfirm zsh
    elif command -v brew >/dev/null 2>&1; then
        brew install zsh
    else
        echo "[ERROR] No supported package manager found" >&2
        return 1
    fi
}

install_zsh_with_brew() {
    brew install zsh
}

install_zsh_from_source() {
    echo "[WARN] No sudo access. Installing zsh from source to ${OPT_DIR}/zsh..."

    local zsh_version="5.9"
    local zsh_tmp="/tmp/zsh-${zsh_version}"

    cd /tmp || return 1
    curl -L "https://sourceforge.net/projects/zsh/files/zsh/${zsh_version}/zsh-${zsh_version}.tar.xz/download" -o "zsh-${zsh_version}.tar.xz"
    tar -xf "zsh-${zsh_version}.tar.xz"
    cd "zsh-${zsh_version}" || return 1

    # The configure probe fails when CI has no controlling terminal.
    ./configure --prefix="${OPT_DIR}/zsh" --with-tcsetpgrp
    make
    make install

    ln -sf "${OPT_DIR}/zsh/bin/zsh" "${BIN_DIR}/zsh"

    cd "${DOTFILES_DIR}" || return 1
    rm -rf "${zsh_tmp}"

    echo "[INFO] zsh compiled and installed to ${OPT_DIR}/zsh"
}

default_shell_is_zsh() {
    [ "${SHELL:+${SHELL##*/}}" = "zsh" ]
}

set_default_shell() {
    if default_shell_is_zsh; then
        return 0
    fi

    echo "[INFO] Changing default shell to zsh (you may be prompted for your password)..."
    if chsh -s "$(which zsh)"; then
        echo "[INFO] Default shell changed to zsh"
        return 0
    fi
    echo "[WARN] Could not change the default shell"
    return 1
}

SSH_AUTO_ZSH_LEGACY_BEGIN='# Auto-start zsh for SSH sessions (dotfiles)'
SSH_AUTO_ZSH_BEGIN='# >>> dotfiles: auto-start zsh for SSH sessions >>>'
SSH_AUTO_ZSH_END='# <<< dotfiles: auto-start zsh for SSH sessions <<<'

ssh_auto_zsh_block() {
    printf '%s\n' "$SSH_AUTO_ZSH_BEGIN" \
        'if [ "${-#*i}" != "$-" ] && [ -n "${SSH_CONNECTION:-}" ] && [ -z "${ZSH_VERSION:-}" ] && command -v zsh >/dev/null 2>&1; then' \
        '  exec zsh -l' \
        'fi' \
        "$SSH_AUTO_ZSH_END"
}

# Detect, replace, or remove managed and legacy auto-zsh SSH blocks.
ssh_auto_zsh_awk() {
    local mode="$1" file="$2" block=""
    if [ "$mode" = replace ]; then
        block="$(ssh_auto_zsh_block)" || return 1
    fi
    SSH_AUTO_ZSH_MODE="$mode" \
        SSH_AUTO_ZSH_BEGIN="$SSH_AUTO_ZSH_BEGIN" \
        SSH_AUTO_ZSH_END="$SSH_AUTO_ZSH_END" \
        SSH_AUTO_ZSH_LEGACY_BEGIN="$SSH_AUTO_ZSH_LEGACY_BEGIN" \
        SSH_AUTO_ZSH_BLOCK="$block" \
        awk '
        BEGIN {
            mode = ENVIRON["SSH_AUTO_ZSH_MODE"]
            begin = ENVIRON["SSH_AUTO_ZSH_BEGIN"]
            end = ENVIRON["SSH_AUTO_ZSH_END"]
            legacy = ENVIRON["SSH_AUTO_ZSH_LEGACY_BEGIN"]
            block = ENVIRON["SSH_AUTO_ZSH_BLOCK"]
            state = 0
            buf = ""
            buf_lines = 0
            found = 0
            emitted = 0
        }
        function emit_line(line) {
            if (mode != "has-block") print line
        }
        function flush_buf() {
            if (buf_lines > 0) {
                emit_line(buf)
                buf = ""
                buf_lines = 0
            }
        }
        function complete_block() {
            found = 1
            buf = ""
            buf_lines = 0
            state = 0
            if (mode == "replace" && !emitted) {
                print block
                emitted = 1
            }
        }
        {
            trimmed = $0
            sub(/[[:space:]]+$/, "", trimmed)
            if (state == 1) {
                buf = buf "\n" $0
                buf_lines++
                if (trimmed == end) {
                    complete_block()
                }
                next
            }
            if (state == 2) {
                if (buf_lines == 1 && $0 !~ /^[[:space:]]*if[[:space:]]/) {
                    flush_buf()
                    state = 0
                } else {
                    buf = buf "\n" $0
                    buf_lines++
                    if ($0 ~ /^[[:space:]]*fi[[:space:]]*$/) {
                        complete_block()
                    }
                    next
                }
            }
            if (trimmed == begin) {
                state = 1
                buf = $0
                buf_lines = 1
                next
            }
            if (trimmed == legacy) {
                state = 2
                buf = $0
                buf_lines = 1
                next
            }
            emit_line($0)
        }
        END {
            flush_buf()
            if (mode == "has-block") {
                exit(found ? 0 : 1)
            }
        }
        ' "$file"
}

ssh_auto_zsh_file_has_block() {
    local file="$1"
    [ -f "$file" ] || return 1
    ssh_auto_zsh_awk has-block "$file"
}

ssh_auto_zsh_file_current() {
    local file="$1" mode
    ssh_auto_zsh_file_has_block "$file" || return 0
    if default_shell_is_zsh; then
        mode=remove
    else
        mode=replace
    fi
    ssh_auto_zsh_awk "$mode" "$file" | diff -q "$file" - >/dev/null 2>&1
}

ssh_auto_zsh_outdated_files() {
    local file
    for file in "$HOME/.profile" "$HOME/.bashrc"; do
        if ! ssh_auto_zsh_file_current "$file"; then
            printf '%s\n' "$file"
        fi
    done
}

ssh_auto_zsh_apply_file() {
    local file="$1" mode="$2" tmp
    tmp="$(mktemp)" || return 1
    if ! ssh_auto_zsh_awk "$mode" "$file" >"$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if ! cmp -s "$file" "$tmp"; then
        # Write into the file so its mode and any symlink stay unchanged.
        cat "$tmp" >"$file" || {
            rm -f "$tmp"
            return 1
        }
    fi
    rm -f "$tmp"
}

# Repair outdated auto-zsh blocks or remove them when zsh is the default shell.
configure_ssh_auto_zsh() {
    local file mode
    if default_shell_is_zsh; then
        mode=remove
    else
        mode=replace
    fi

    for file in "$HOME/.profile" "$HOME/.bashrc"; do
        ssh_auto_zsh_file_has_block "$file" || continue
        ssh_auto_zsh_file_current "$file" && continue
        ssh_auto_zsh_apply_file "$file" "$mode" || return 1
        if [ "$mode" = remove ]; then
            echo "[INFO] Removed unneeded auto-zsh SSH block from $file"
        else
            echo "[INFO] Updated auto-zsh SSH block in $file"
        fi
    done
}

remove_ssh_auto_zsh_snippet() {
    local file
    for file in "$HOME/.profile" "$HOME/.bashrc"; do
        ssh_auto_zsh_file_has_block "$file" || continue
        ssh_auto_zsh_apply_file "$file" remove || return 1
        echo "[INFO] Removed unneeded auto-zsh SSH block from $file"
    done
}

add_ssh_auto_zsh_snippet() {
    local file
    for file in "$HOME/.profile" "$HOME/.bashrc"; do
        if ssh_auto_zsh_file_has_block "$file"; then
            if ! ssh_auto_zsh_awk replace "$file" | diff -q "$file" - >/dev/null 2>&1; then
                ssh_auto_zsh_apply_file "$file" replace || return 1
                echo "[INFO] Updated auto-zsh SSH block in $file"
            fi
            continue
        fi
        if [ -s "$file" ] && [ -n "$(tail -c 1 "$file")" ]; then
            printf '\n' >>"$file" || return 1
        fi
        ssh_auto_zsh_block >>"$file" || return 1
        echo "[INFO] Added auto-zsh SSH block to $file"
    done
}

MISE_SHIMS_LEGACY_BEGIN='# >>> dotfiles: mise shims for login shells >>>'
MISE_SHIMS_LEGACY_END='# <<< dotfiles: mise shims for login shells <<<'
MISE_ENV_BEGIN='# >>> dotfiles: mise env for login shells >>>'
MISE_ENV_END='# <<< dotfiles: mise env for login shells <<<'

# Print the managed ~/.zprofile block. Login shells that skip .zshrc, such
# as `zsh -lc` from agents, put real mise tool directories on PATH via mise env.
mise_env_block() {
    printf '%s\n' "$MISE_ENV_BEGIN" \
        '# Keep this block after Homebrew so mise tools come first.' \
        'if [ -x "$HOME/.local/bin/mise" ]; then' \
        '  case ":${MISE_TRUSTED_CONFIG_PATHS:-}:" in' \
        '    *":$HOME/.config/mise/conf.d:"*) ;;' \
        '    *) export MISE_TRUSTED_CONFIG_PATHS="$HOME/.config/mise/conf.d${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}" ;;' \
        '  esac' \
        '  eval "$("$HOME/.local/bin/mise" env -s zsh)"' \
        'fi' \
        "$MISE_ENV_END"
}

# Print ~/.zprofile without the current or legacy managed mise block.
zprofile_without_mise_env() {
    local profile="$HOME/.zprofile"
    [ -f "$profile" ] || return 0
    awk -v begin="$MISE_ENV_BEGIN" -v end="$MISE_ENV_END" \
        -v legacy_begin="$MISE_SHIMS_LEGACY_BEGIN" \
        -v legacy_end="$MISE_SHIMS_LEGACY_END" '
        $0 == begin || $0 == legacy_begin { skip = 1; next }
        $0 == end || $0 == legacy_end { skip = 0; next }
        !skip { print }
    ' "$profile"
}

# Succeed when ~/.zprofile ends with the current managed block.
mise_env_profile_current() {
    local profile="$HOME/.zprofile" expected
    [ -f "$profile" ] || return 1
    expected="$(zprofile_without_mise_env; mise_env_block)" || return 1
    [ "$(cat "$profile")" = "$expected" ]
}

# Move or add the managed block to the end of ~/.zprofile; other lines stay.
configure_mise_env_profile() {
    local profile="$HOME/.zprofile" content
    mise_env_profile_current && return 0
    content="$(zprofile_without_mise_env; mise_env_block)" || return 1
    # Write into the file so its mode and any symlink stay unchanged.
    printf '%s\n' "$content" >"$profile" || return 1
    echo "[INFO] Login shells find mise tools: updated $profile"
}

install_zsh() {
    echo "[INFO] Checking zsh installation..."

    if check_installed zsh; then
        echo "[INFO] zsh is already installed"
        zsh --version
    else
        if command -v brew >/dev/null 2>&1; then
            echo "[INFO] Installing zsh via Homebrew..."
            install_zsh_with_brew
        elif [ "$HAS_SUDO" = true ]; then
            echo "[INFO] Installing zsh via package manager..."
            install_zsh_from_package_manager
        else
            install_zsh_from_source
        fi
    fi

    if ! check_installed zsh; then
        echo "[ERROR] Failed to install zsh" >&2
        return 1
    fi

    zsh --version
    echo "[INFO] zsh installed successfully"

    if set_default_shell; then
        remove_ssh_auto_zsh_snippet
    else
        add_ssh_auto_zsh_snippet
    fi
}
