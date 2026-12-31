#!/bin/bash
# Employer Git identity and SSH setup for the work/identity install tree node.

WORK_IDENTITY_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_IDENTITY_DEFAULT_REPO="$(cd "${WORK_IDENTITY_SCRIPT_DIR}/.." && pwd)"

work_identity_repo_dir() {
    if [ -n "${DOTFILES_DIR:-}" ] &&
        [ -f "${DOTFILES_DIR}/config/git/config-work" ]; then
        printf '%s\n' "$DOTFILES_DIR"
    else
        printf '%s\n' "$WORK_IDENTITY_DEFAULT_REPO"
    fi
}

# Read a variable from the local env file, keeping an exported value if omitted.
work_identity_env_value() {
    local name="$1" env_file
    env_file="$(groups_env_file)"
    (
        set +eu
        if [ -f "$env_file" ]; then
            # shellcheck disable=SC1090
            . "$env_file" >/dev/null 2>&1 || exit 1
        fi
        printf '%s' "${!name:-}"
    )
}

work_identity_email() {
    work_identity_env_value WORK_EMAIL
}

work_identity_github_user() {
    work_identity_env_value WORK_GITHUB_USER
}

# Require WORK_EMAIL if and only if work/identity is active.
work_identity_require_email() {
    local email env_file
    paths_load || return 1
    if ! path_active work/identity; then
        return 0
    fi
    email="$(work_identity_email)" || return 1
    if [ -z "$email" ]; then
        env_file="$(groups_env_file)"
        echo "[ERROR] WORK_EMAIL is required for work/identity; set WORK_EMAIL in $env_file" >&2
        return 1
    fi
    WORK_EMAIL="$email"
    export WORK_EMAIL
}

work_identity_render_git_config() {
    local email="$1" repo
    repo="$(work_identity_repo_dir)"
    WORK_IDENTITY_EMAIL="$email" awk '
        /^[[:space:]]*email[[:space:]]*=/ && !replaced {
            printf "\temail = %s\n", ENVIRON["WORK_IDENTITY_EMAIL"]
            replaced = 1
            next
        }
        { print }
        END { if (!replaced) exit 1 }
    ' "${repo}/config/git/config-work"
}

work_identity_render_git_includes() {
    printf '[includeIf "gitdir:~/apps/digica/"]\n\tpath = ~/.config/git/config-work\n'
}

# gh reads the active account from its config directory. Tokens stay in the
# system keyring, which both directories share.
work_identity_render_gh_hosts() {
    printf 'github.com:\n    git_protocol: ssh\n    users:\n        %s:\n    user: %s\n' "$1" "$1"
}

# Select the gh config directory from the shell's current directory.
work_identity_render_gh_env() {
    cat <<'EOF'
[env]
GH_CONFIG_DIR = '{% if cwd ~ "/" is starting_with(pat=env.HOME ~ "/apps/digica/") %}{{ env.HOME }}/.config/gh-work{% else %}{{ env.HOME }}/.config/gh{% endif %}'
EOF
}

work_identity_file_matches() {
    local target="$1" expected="$2"
    [ -f "$target" ] && [ ! -L "$target" ] || return 1
    printf '%s\n' "$expected" | cmp -s - "$target"
}

work_identity_write_if_changed() {
    local target="$1" content="$2" tmp
    mkdir -p "$(dirname "$target")"
    tmp="$(mktemp "${target}.XXXXXX")" || return 1
    printf '%s\n' "$content" >"$tmp" || {
        rm -f "$tmp"
        return 1
    }
    if [ -f "$target" ] && [ ! -L "$target" ] && cmp -s "$tmp" "$target"; then
        rm -f "$tmp"
        return 0
    fi
    mv "$tmp" "$target"
}

# Configure employer Git identity only when work/identity is active.
work_identity_apply_git() {
    local config_work includes
    paths_load || return 1
    if ! path_active work/identity; then
        echo "[SKIP] Employer Git identity (work/identity): $(path_reason work/identity)"
        return 0
    fi
    work_identity_require_email || return 1
    prepare_git_config_dir || return 1
    config_work="$(work_identity_render_git_config "$WORK_EMAIL")" || return 1
    includes="$(work_identity_render_git_includes)"
    work_identity_write_if_changed "${HOME}/.config/git/config-work" "$config_work" || return 1
    work_identity_write_if_changed "${HOME}/.config/git/includes" "$includes" || return 1
    echo "[INFO] Configured employer Git identity"
}

# Use the employer GitHub account in ~/apps/digica when WORK_GITHUB_USER is set.
work_identity_apply_gh() {
    local user
    user="$(work_identity_github_user)" || return 1
    [ -n "$user" ] || return 0
    work_identity_write_if_changed "${HOME}/.config/gh-work/hosts.yml" \
        "$(work_identity_render_gh_hosts "$user")" || return 1
    work_identity_write_if_changed "${HOME}/.config/mise/conf.d/30-work-gh.toml" \
        "$(work_identity_render_gh_env)" || return 1
    echo "[INFO] Configured employer GitHub account for ~/apps/digica"
}

# Apply employer Git identity and (unless skipped) employer SSH setup.
work_identity_apply_all() {
    local repo
    work_identity_apply_git || return 1
    if ! path_active work/identity; then
        return 0
    fi
    work_identity_apply_gh || return 1
    if [ "${DOTFILES_SKIP_SSH:-false}" = true ]; then
        return 0
    fi
    repo="$(work_identity_repo_dir)"
    "${repo}/ssh.sh" --work-only "$WORK_EMAIL"
}

# Plan row for work/identity in scripts/state-plan.sh.
work_identity_plan() {
    local email repo config_work includes github_user missing=""

    if ! path_active work/identity; then
        path_skip_row work "Employer Git identity, SSH key and host" work/identity
        return 0
    fi

    email="$(work_identity_email)"
    if [ -z "$email" ]; then
        printf 'FAIL\twork\tnone\tWORK_EMAIL is required for work/identity; set WORK_EMAIL in %s\n' \
            "$(short_home_path "$(groups_env_file)")"
        return 0
    fi

    config_work="$(work_identity_render_git_config "$email")" || {
        printf 'FAIL\twork\tnone\tCould not render employer Git config template\n'
        return 0
    }
    includes="$(work_identity_render_git_includes)"
    if ! work_identity_file_matches "${HOME}/.config/git/config-work" "$config_work" ||
        ! work_identity_file_matches "${HOME}/.config/git/includes" "$includes"; then
        missing="employer Git identity"
    fi

    github_user="$(work_identity_github_user)"
    if [ -n "$github_user" ] &&
        { ! work_identity_file_matches "${HOME}/.config/gh-work/hosts.yml" \
            "$(work_identity_render_gh_hosts "$github_user")" ||
            ! work_identity_file_matches "${HOME}/.config/mise/conf.d/30-work-gh.toml" \
                "$(work_identity_render_gh_env)"; }; then
        missing="${missing:+${missing}, }employer GitHub account"
    fi

    if [ "${DOTFILES_SKIP_SSH:-false}" != true ]; then
        repo="$(work_identity_repo_dir)"
        if [ ! -f "${HOME}/.ssh/id_ed25519_work" ] ||
            [ ! -f "${HOME}/.ssh/id_ed25519_work.pub" ]; then
            missing="${missing:+${missing}, }employer SSH key"
        fi
        if [ ! -L "${HOME}/.ssh/config.d/work.conf" ] ||
            [ "$(readlink "${HOME}/.ssh/config.d/work.conf" 2>/dev/null)" != "${repo}/config/ssh/work.conf" ]; then
            missing="${missing:+${missing}, }employer SSH host"
        fi
    fi

    if [ -n "$missing" ]; then
        printf 'UPDATE\twork\tupdate\tEmployer identity needs repository state: %s\n' \
            "$missing"
    else
        printf 'PASS\twork\tnone\tEmployer identity matches repository intent\n'
    fi
}
