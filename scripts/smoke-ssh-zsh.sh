#!/bin/bash
set -euo pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${DOTFILES_DIR}/scripts/host-tools.sh"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# shellcheck source=/dev/null
source "$DOTFILES_DIR/bootstrap.d/02-zsh.sh"
mkdir -p "$tmp_dir/home" "$tmp_dir/bin"
HOME="$tmp_dir/home" add_ssh_auto_zsh_snippet
grep -Fx "$SSH_AUTO_ZSH_BEGIN" "$tmp_dir/home/.profile" >/dev/null
grep -Fx "$SSH_AUTO_ZSH_END" "$tmp_dir/home/.profile" >/dev/null
cp "$tmp_dir/home/.profile" "$tmp_dir/expected"
HOME="$tmp_dir/home" add_ssh_auto_zsh_snippet
cmp "$tmp_dir/expected" "$tmp_dir/home/.profile"

# Substitute only Zsh; exercise the generated startup files in real Bash.
printf '#!/bin/sh\nprintf "ZSH_STARTED\\n"\n' > "$tmp_dir/bin/zsh"
chmod +x "$tmp_dir/bin/zsh"
for file in .profile .bashrc; do
    for flags in -c -ic; do
        output="$(env -u ZSH_VERSION HOME="$tmp_dir/home" \
            PATH="$tmp_dir/bin:$PATH" SSH_CONNECTION=test \
            bash --noprofile --norc "$flags" \
            '. "$HOME/$1"; printf "COMMAND_REACHED\n"' _ "$file" \
            </dev/null 2>"$tmp_dir/stderr")"
        if [ "$flags" = -ic ]; then
            [ "$output" = ZSH_STARTED ]
        else
            [ "$output" = COMMAND_REACHED ]
        fi
    done
done

# Legacy auto-zsh block without an interactive check breaks `bash -lc` over SSH.
# Repairing it replaces only the managed block and preserves surrounding content.
legacy_home="$tmp_dir/legacy-home"
mkdir -p "$legacy_home"
for file in .profile .bashrc; do
    cat >"$legacy_home/$file" <<EOF
# User header
export PATH="$tmp_dir/bin:\$PATH"
export USER_BEFORE=kept

# Auto-start zsh for SSH sessions (dotfiles)
if [ -n "\$SSH_CONNECTION" ] && [ -z "\$ZSH_VERSION" ] && command -v zsh >/dev/null 2>&1; then
  exec zsh -l
fi

# User footer
export USER_AFTER=kept
EOF
done

# Reproduce the Raspberry Pi failure before repair.
before_output="$(env -u ZSH_VERSION HOME="$legacy_home" SSH_CONNECTION=test \
    bash -lc 'echo ok' </dev/null 2>"$tmp_dir/stderr")"
[ "$before_output" = ZSH_STARTED ] || {
    echo "[ERROR] expected legacy block to hijack bash -lc; got: $before_output" >&2
    exit 1
}

stale="$(SHELL=/bin/bash HOME="$legacy_home" ssh_auto_zsh_outdated_files)"
grep -Fx "$legacy_home/.profile" <<<"$stale" >/dev/null
grep -Fx "$legacy_home/.bashrc" <<<"$stale" >/dev/null

SHELL=/bin/bash HOME="$legacy_home" configure_ssh_auto_zsh
[ -z "$(SHELL=/bin/bash HOME="$legacy_home" ssh_auto_zsh_outdated_files)" ]

for file in .profile .bashrc; do
    grep -Fx "$SSH_AUTO_ZSH_BEGIN" "$legacy_home/$file" >/dev/null
    grep -Fx "$SSH_AUTO_ZSH_END" "$legacy_home/$file" >/dev/null
    if grep -Fq "$SSH_AUTO_ZSH_LEGACY_BEGIN" "$legacy_home/$file"; then
        echo "[ERROR] legacy auto-zsh marker survived in $file" >&2
        exit 1
    fi
    grep -Fx '# User header' "$legacy_home/$file" >/dev/null
    grep -Fx 'export USER_BEFORE=kept' "$legacy_home/$file" >/dev/null
    grep -Fx '# User footer' "$legacy_home/$file" >/dev/null
    grep -Fx 'export USER_AFTER=kept' "$legacy_home/$file" >/dev/null
done

after_output="$(env -u ZSH_VERSION HOME="$legacy_home" SSH_CONNECTION=test \
    bash -lc 'printf "%s:%s:%s\n" ok "${USER_BEFORE:-missing}" "${USER_AFTER:-missing}"' \
    </dev/null 2>"$tmp_dir/stderr")"
[ "$after_output" = "ok:kept:kept" ] || {
    echo "[ERROR] repaired .profile did not run bash -lc cleanly; got: $after_output" >&2
    exit 1
}

interactive_output="$(env -u ZSH_VERSION HOME="$legacy_home" SSH_CONNECTION=test \
    bash -lic 'echo ok' </dev/null 2>"$tmp_dir/stderr")"
[ "$interactive_output" = ZSH_STARTED ] || {
    echo "[ERROR] repaired .profile did not start zsh for interactive login; got: $interactive_output" >&2
    exit 1
}

cp "$legacy_home/.profile" "$tmp_dir/repaired-profile"
SHELL=/bin/bash HOME="$legacy_home" configure_ssh_auto_zsh
cmp -s "$tmp_dir/repaired-profile" "$legacy_home/.profile"

# A stale block between explicit markers is also updated in place.
cat >"$legacy_home/.profile" <<'EOF'
# Custom before
# >>> dotfiles: auto-start zsh for SSH sessions >>>
if [ -n "$SSH_CONNECTION" ]; then
  exec zsh -l
fi
# <<< dotfiles: auto-start zsh for SSH sessions <<<
# Custom after
EOF
[ -n "$(SHELL=/bin/bash HOME="$legacy_home" ssh_auto_zsh_outdated_files)" ]
SHELL=/bin/bash HOME="$legacy_home" configure_ssh_auto_zsh
[ -z "$(SHELL=/bin/bash HOME="$legacy_home" ssh_auto_zsh_outdated_files)" ]
grep -Fx '# Custom before' "$legacy_home/.profile" >/dev/null
grep -Fx '# Custom after' "$legacy_home/.profile" >/dev/null

# When the default login shell is zsh, both legacy and managed blocks are removed.
zsh_home="$tmp_dir/zsh-home"
mkdir -p "$zsh_home"
cat >"$zsh_home/.profile" <<EOF
# Keep before
export PATH="$tmp_dir/bin:\$PATH"
# Auto-start zsh for SSH sessions (dotfiles)
if [ -n "\$SSH_CONNECTION" ] && [ -z "\$ZSH_VERSION" ] && command -v zsh >/dev/null 2>&1; then
  exec zsh -l
fi
# Keep after
EOF
cat >"$zsh_home/.bashrc" <<'EOF'
# Keep bashrc before
# >>> dotfiles: auto-start zsh for SSH sessions >>>
if [ "${-#*i}" != "$-" ] && [ -n "${SSH_CONNECTION:-}" ] && [ -z "${ZSH_VERSION:-}" ] && command -v zsh >/dev/null 2>&1; then
  exec zsh -l
fi
# <<< dotfiles: auto-start zsh for SSH sessions <<<
# Keep bashrc after
EOF

stale_zsh="$(SHELL=/bin/zsh HOME="$zsh_home" ssh_auto_zsh_outdated_files)"
grep -Fx "$zsh_home/.profile" <<<"$stale_zsh" >/dev/null
grep -Fx "$zsh_home/.bashrc" <<<"$stale_zsh" >/dev/null
SHELL=/bin/zsh HOME="$zsh_home" configure_ssh_auto_zsh
[ -z "$(SHELL=/bin/zsh HOME="$zsh_home" ssh_auto_zsh_outdated_files)" ]

printf '# Keep before\nexport PATH="%s:$PATH"\n# Keep after\n' "$tmp_dir/bin" >"$tmp_dir/expected-zsh-profile"
printf '# Keep bashrc before\n# Keep bashrc after\n' >"$tmp_dir/expected-zsh-bashrc"
cmp -s "$tmp_dir/expected-zsh-profile" "$zsh_home/.profile"
cmp -s "$tmp_dir/expected-zsh-bashrc" "$zsh_home/.bashrc"
[ "$(env -u ZSH_VERSION HOME="$zsh_home" SSH_CONNECTION=test bash -lc 'echo ok' </dev/null 2>"$tmp_dir/stderr")" = ok ]
[ "$(env -u ZSH_VERSION HOME="$zsh_home" SSH_CONNECTION=test bash -lic 'echo ok' </dev/null 2>"$tmp_dir/stderr")" = ok ]

# A block-only file becomes empty cleanly when removed under default zsh.
ssh_auto_zsh_block >"$zsh_home/.profile"
SHELL=/bin/zsh HOME="$zsh_home" configure_ssh_auto_zsh
[ ! -s "$zsh_home/.profile" ]
[ -z "$(SHELL=/bin/zsh HOME="$zsh_home" ssh_auto_zsh_outdated_files)" ]

# Unrelated files (even without a trailing newline) and stray comments stay untouched.
safe_home="$tmp_dir/safe-home"
mkdir -p "$safe_home"
printf 'export CUSTOM_ONLY=1' >"$safe_home/.profile"
cat >"$safe_home/.bashrc" <<'EOF'
# Auto-start zsh for SSH sessions (dotfiles)
export NOT_A_BLOCK=1
EOF
cp "$safe_home/.profile" "$tmp_dir/safe-profile.before"
cp "$safe_home/.bashrc" "$tmp_dir/safe-bashrc.before"
[ -z "$(SHELL=/bin/bash HOME="$safe_home" ssh_auto_zsh_outdated_files)" ]
[ -z "$(SHELL=/bin/zsh HOME="$safe_home" ssh_auto_zsh_outdated_files)" ]
SHELL=/bin/zsh HOME="$safe_home" configure_ssh_auto_zsh
cmp -s "$tmp_dir/safe-profile.before" "$safe_home/.profile"
cmp -s "$tmp_dir/safe-bashrc.before" "$safe_home/.bashrc"

# Login shells that skip .zshrc, such as `zsh -lc` from agents, find mise
# tools via `mise env` placed after Homebrew in ~/.zprofile (no shims).
if command -v zsh >/dev/null 2>&1; then
    zsh_bin="$(command -v zsh)"
    home="$tmp_dir/login-home"
    tool_bin="$home/.local/share/mise/installs/demo/1.0.0/bin"
    brew_bin="$tmp_dir/brew/bin"
    mkdir -p "$home/.local/bin" "$tool_bin" "$brew_bin"
    cat >"$home/.local/bin/mise" <<'STUB'
#!/bin/sh
[ "$*" = 'env -s zsh' ] || exit 1
case ":${MISE_TRUSTED_CONFIG_PATHS:-}:" in
*":$HOME/.config/mise/conf.d:"*) ;;
*) exit 2 ;;
esac
printf 'export PATH="%s/.local/share/mise/installs/demo/1.0.0/bin:$PATH"\n' "$HOME"
STUB
    printf '#!/bin/sh\necho mise-demo\n' >"$tool_bin/demo"
    printf '#!/bin/sh\necho brew-demo\n' >"$brew_bin/demo"
    printf '#!/bin/sh\necho "export PATH=\\"%s:\\$PATH\\""\n' "$brew_bin" \
        >"$brew_bin/brew"
    chmod +x "$home/.local/bin/mise" "$tool_bin/demo" "$brew_bin/demo" \
        "$brew_bin/brew"
    login_demo() {
        env -i HOME="$home" PATH=/usr/bin:/bin "$zsh_bin" -lc demo 2>&1
    }
    # Start with a legacy shims block to verify clean migration to mise env.
    cat >"$home/.zprofile" <<EOF
# local setting
eval "\$($brew_bin/brew shellenv zsh)"
# >>> dotfiles: mise shims for login shells >>>
eval "\$("\$HOME/.local/bin/mise" activate zsh --shims)"
# <<< dotfiles: mise shims for login shells <<<
EOF
    if HOME="$home" mise_env_profile_current; then
        echo "[ERROR] status accepted a legacy mise shims profile" >&2
        exit 1
    fi
    HOME="$home" configure_mise_env_profile
    if grep -F 'mise shims' "$home/.zprofile" >/dev/null; then
        echo "[ERROR] configure left legacy mise shims block in ~/.zprofile" >&2
        exit 1
    fi
    [ "$(login_demo)" = mise-demo ] || {
        echo "[ERROR] zsh -lc did not find the mise tool first" >&2
        exit 1
    }
    head -n 1 "$home/.zprofile" | grep -Fx '# local setting' >/dev/null || {
        echo "[ERROR] configure changed local profile lines" >&2
        exit 1
    }
    HOME="$home" mise_env_profile_current || {
        echo "[ERROR] status rejected a configured profile" >&2
        exit 1
    }
    cp "$home/.zprofile" "$tmp_dir/zprofile-once"
    HOME="$home" configure_mise_env_profile
    cmp -s "$tmp_dir/zprofile-once" "$home/.zprofile" || {
        echo "[ERROR] a second configure changed ~/.zprofile" >&2
        exit 1
    }
    # A Homebrew line added after the block puts Homebrew first again.
    printf 'eval "$(%s shellenv zsh)"\n' "$brew_bin/brew" >>"$home/.zprofile"
    if HOME="$home" mise_env_profile_current; then
        echo "[ERROR] status accepted Homebrew after the mise block" >&2
        exit 1
    fi
    HOME="$home" configure_mise_env_profile
    [ "$(login_demo)" = mise-demo ] || {
        echo "[ERROR] configure did not move the block after Homebrew" >&2
        exit 1
    }
    [ "$(grep -c 'dotfiles: mise env' "$home/.zprofile")" -eq 2 ] || {
        echo "[ERROR] configure duplicated the mise block" >&2
        exit 1
    }
    # Without mise the block does nothing and login still works.
    mv "$home/.local/bin/mise" "$tmp_dir/mise-away"
    [ "$(login_demo)" = brew-demo ] || {
        echo "[ERROR] the block failed without mise" >&2
        exit 1
    }
    printf '[INFO] zsh -lc finds mise tools ahead of Homebrew via mise env\n'
fi
printf '[INFO] SSH Zsh startup smoke test passed\n'
