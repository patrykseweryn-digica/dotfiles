#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"
CORE_TOOLS="$DOTFILES_DIR/scripts/core-tools.sh"
INVENTORY="$DOTFILES_DIR/.agents/tool-versions.json"

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

jq -e '
    all(.tools[] | select(.scope == "core");
        (.versionPolicy == "latest" or .versionPolicy == "pinned") and
        (has("github") | not) and
        (has("packages") | not) and
        (has("adapter") | not)) and
    ([.tools[] | select(.scope == "system") | .name] ==
        ["gnupg", "xclip"])
' "$INVENTORY" >/dev/null ||
    fail "core inventory is not fully provisioned by mise"
jq -e '
    def tool($name): .tools[] | select(.name == $name);
    (tool("gh") | .scope == "core" and .group == "core") and
    (tool("shellcheck") | .scope == "core" and .group == "core") and
    (tool("rust-just") | .group == "core" and .installer == "uv") and
    (tool("pnpm") | .scope == "core" and .group == "agents") and
    (tool("gnupg") | .group == "core" and .commands == ["gpg"] and
        .packages.brew == "gnupg" and .packages.apt == "gnupg")
' "$INVENTORY" >/dev/null ||
    fail "gh, shellcheck, pnpm and gnupg are not in the tool inventory"

# Tools with a zsh completion declare how to get it: a generator command or
# a file shipped in the mise install directory.
jq -e '
    def tool($name): .tools[] | select(.name == $name);
    def args($name): tool($name).zshCompletion.args;
    args("gh") == ["completion", "-s", "zsh"] and
    args("pnpm") == ["completion", "zsh"] and
    args("ripgrep") == ["--generate", "complete-zsh"] and
    args("fd") == ["--gen-completions", "zsh"] and
    args("delta") == ["--generate-completion", "zsh"] and
    args("bat") == ["--completion", "zsh"] and
    args("git-lfs") == ["completion", "zsh"] and
    tool("zoxide").zshCompletion == {"file": "completions/_zoxide"}
' "$INVENTORY" >/dev/null ||
    fail "inventory does not declare zsh completions of mise tools"

# Brewfile holds only desktop casks; CLI tools come from the inventory.
if grep -E '^brew ' "$DOTFILES_DIR/Brewfile"; then
    fail "Brewfile installs a CLI tool outside the install groups"
fi

if grep -REn 'install_github_(binary|tree)|download_release_asset' \
    "$DOTFILES_DIR/bootstrap.d" "$CORE_TOOLS" >/dev/null; then
    fail "legacy GitHub release downloader remains"
fi

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
set_smoke_base_path "$tmp_dir"
# The machine group setting must not change fixture results.
export DOTFILES_ENV_FILE="${tmp_dir}/all-groups.env"
printf 'DOTFILES_SELECTION=editors,dev,agents,apps,work\n' >"$DOTFILES_ENV_FILE"

tool_list=$(jq -r '.tools[] | select(.scope == "core") | (.mise // .name)' \
    "$INVENTORY" | paste -sd ' ' -)
tool_count=$(jq '[.tools[] | select(.scope == "core")] | length' "$INVENTORY")
system_count=$(jq '[.tools[] | select(.scope == "system")] | length' "$INVENTORY")
completion_commands=$(jq -r '.tools[] | select(.scope == "core" and
    has("zshCompletion")) | .commands[0]' "$INVENTORY")

setup_case_home() {
    local cdir="$1"
    local hdir="$cdir/home"
    mkdir -p "$hdir/.local/bin"
    cat >"$hdir/.local/bin/mise" <<'STUB'
#!/bin/bash
set -eu
case ":${MISE_TRUSTED_CONFIG_PATHS:-}:" in
*":$HOME/.config/mise/conf.d:"*) ;;
*) exit 3 ;;
esac
printf '%s\n' "$*" >>"$MISE_LOG"
action=""
for argument in "$@"; do
    case "$argument" in
    install | upgrade | which | exec | where) action="$argument"; break ;;
    esac
done
case "$action" in
install | upgrade) exit 0 ;;
exec)
    while [ "$1" != -- ]; do shift; done
    command_name="$2"
    case "$command_name" in
    git | tldr) exit 0 ;;
    esac
    # A generator prints a completion whose content follows the release.
    [ "${COMPLETION_FAIL:-}" != "$command_name" ] || exit 1
    printf '#compdef %s %s\n' "$command_name" "${COMPLETION_VERSION:-v1}"
    ;;
where)
    tool="${!#}"
    dir="$HOME/mise-installs/${tool//[:\/]/-}"
    mkdir -p "$dir/completions"
    printf '#compdef %s %s\n' "$tool" "${COMPLETION_VERSION:-v1}" \
        >"$dir/completions/_${tool}"
    printf '%s\n' "$dir"
    ;;
which)
    command_name="${!#}"
    printf '%s/bin/%s\n' "$HOME" "$command_name"
    ;;
*) exit 2 ;;
esac
STUB
    cat >"$hdir/.local/bin/uv" <<'STUB'
#!/bin/bash
printf 'uv %s\n' "$*" >>"$MISE_LOG"
exit "${UV_EXIT_CODE:-0}"
STUB
    chmod +x "$hdir/.local/bin/mise" "$hdir/.local/bin/uv"
    export HOME="$hdir"
    export MISE_BIN="$hdir/.local/bin/mise"
    export MISE_LOG="$cdir/mise.log"
    export PATH="$hdir/.local/bin:${SMOKE_BASE_PATH}"
    export XDG_CONFIG_HOME="$hdir/.config"
}

case_target() {
    local os="$1" arch="$2"
    local target="${os}:${arch}"
    local cdir="$tmp_dir/target-${os}-${arch}"
    setup_case_home "$cdir"
    local config="$cdir/core-${os}-${arch}.toml"
    local completion_dir="$HOME/.zfunc"
    local platform_lower=linux
    [ "$os" = Linux ] || platform_lower=darwin
    DOTFILES_PLATFORM="$platform_lower" HAS_SUDO=false \
        smoke_prime_selection_cache "$cdir/cache"
    : >"$MISE_LOG"

    CORE_TOOLS_OS="$os" CORE_TOOLS_ARCH="$arch" \
        CORE_TOOLS_HAS_SUDO=false \
        MISE_CORE_TOOLS_FILE="$config" "$CORE_TOOLS" plan \
        >"$cdir/plan"
    rm -rf "$completion_dir"
    [ "$(wc -l <"$cdir/plan" | tr -d ' ')" \
        -eq "$((tool_count + system_count + 1))" ] ||
        fail "public plan omitted tools for $target"
    if [ "$os" = Darwin ]; then
        grep -Fx $'SKIP\ttools\tnone\txclip (cli/utils/xclip): Linux only' \
            "$cdir/plan" >/dev/null ||
            fail "Darwin plan did not skip Linux-only xclip with platform reason"
    fi
    [ "$(grep -c 'is available through mise$' "$cdir/plan")" \
        -eq "$tool_count" ] || fail "public plan omitted mise tools for $target"
    awk -F '\t' 'NF != 4 || $2 != "tools" ||
        ($3 != "none" && $3 != "update") { exit 1 }' \
        "$cdir/plan" || fail "public plan returned an invalid row for $target"

    CORE_TOOLS_OS="$os" CORE_TOOLS_ARCH="$arch" \
        CORE_TOOLS_HAS_SUDO=false \
        MISE_CORE_TOOLS_FILE="$config" "$CORE_TOOLS" install
    grep -F -- "--cd $HOME install $tool_list" "$MISE_LOG" >/dev/null ||
        fail "install did not use the common mise path for $target"
    grep -Fx 'uv tool install rust-just' "$MISE_LOG" >/dev/null ||
        fail "core install omitted latest just through uv for $target"
    [ "$(grep -c ' = "' "$config")" -eq "$tool_count" ] ||
        fail "generated mise config omitted tools for $target"
    grep -F '[tools]' "$config" >/dev/null ||
        fail "generated mise config has no tools table"
    grep -F '"aqua:neovim/neovim" = "latest"' "$config" >/dev/null ||
        fail "generated mise config omitted the declared backend"
    local entry source version command_name
    for entry in 'aqua:crate-ci/typos 1.52.2' \
        'aqua:sharkdp/hyperfine 2.0.0' 'aqua:watchexec/watchexec 2.8.0' \
        'aqua:errata-ai/vale 3.27.0'; do
        read -r source version <<<"$entry"
        grep -Fx "\"$source\" = \"$version\"" "$config" >/dev/null ||
            fail "generated config lost the $source pin"
    done
    if grep -E '^"just" = ' "$config"; then
        fail "just must use uv, not mise"
    fi
    # The aqua zipapp lacks dependencies for the host python3, e.g. 3.10.
    grep -Fx '"pypi:pre-commit" = "latest"' "$config" >/dev/null ||
        fail "pre-commit does not install as a Python package"
    grep -Fx '"prek" = "latest"' "$config" >/dev/null ||
        fail "core install omitted prek for the repository Git hook"
    for command_name in $completion_commands; do
        [ "$(cat "$completion_dir/_${command_name}")" = \
            "#compdef ${command_name} v1" ] ||
            fail "install did not write the $command_name completion for $target"
    done
    CORE_TOOLS_OS="$os" CORE_TOOLS_ARCH="$arch" \
        CORE_TOOLS_HAS_SUDO=false \
        MISE_CORE_TOOLS_FILE="$config" "$CORE_TOOLS" plan |
        grep -Fx $'PASS\ttools\tnone\tZsh completions match installed tools' \
        >/dev/null || fail "plan did not pass written completions for $target"

    : >"$MISE_LOG"
    CORE_TOOLS_OS="$os" CORE_TOOLS_ARCH="$arch" \
        CORE_TOOLS_HAS_SUDO=false \
        MISE_CORE_TOOLS_FILE="$config" "$CORE_TOOLS" update
    grep -F -- "--cd $HOME upgrade --global --no-prune $tool_list" \
        "$MISE_LOG" >/dev/null ||
        fail "update did not use the common mise path for $target"
}

case_completions() {
    local cdir="$tmp_dir/completions"
    setup_case_home "$cdir"
    local completion_dir="$HOME/.zfunc"
    DOTFILES_PLATFORM=darwin HAS_SUDO=false \
        smoke_prime_selection_cache "$cdir/cache"
    : >"$MISE_LOG"
    CORE_TOOLS_OS=Darwin CORE_TOOLS_ARCH=arm64 CORE_TOOLS_HAS_SUDO=false \
        MISE_CORE_TOOLS_FILE="$cdir/completion.toml" "$CORE_TOOLS" install >/dev/null

    # A new release changes a completion; the plan names it and update rewrites it.
    completion_plan() {
        CORE_TOOLS_OS=Darwin CORE_TOOLS_ARCH=arm64 CORE_TOOLS_HAS_SUDO=false \
            MISE_CORE_TOOLS_FILE="$cdir/completion.toml" "$CORE_TOOLS" plan |
            awk -F '\t' '$4 ~ /^Zsh completions/ { print $1 "\t" $3 "\t" $4 }'
    }
    printf '#compdef gh v2\n' >"$cdir/gh-v2"
    COMPLETION_VERSION=v2 completion_plan >"$cdir/completion-plan"
    grep -E $'^UPDATE\tupdate\tZsh completions are missing or outdated: .*gh' \
        "$cdir/completion-plan" >/dev/null ||
        fail "plan did not name an outdated completion"
    rm "$completion_dir/_zoxide"
    [ "$(COMPLETION_VERSION=v1 completion_plan)" = \
        $'UPDATE\tupdate\tZsh completions are missing or outdated: zoxide' ] ||
        fail "plan did not name a missing shipped completion"
    COMPLETION_VERSION=v2 CORE_TOOLS_OS=Darwin CORE_TOOLS_ARCH=arm64 \
        CORE_TOOLS_HAS_SUDO=false MISE_CORE_TOOLS_FILE="$cdir/completion.toml" \
        "$CORE_TOOLS" update >/dev/null || fail "completion update failed"
    cmp -s "$cdir/gh-v2" "$completion_dir/_gh" ||
        fail "update did not rewrite an outdated completion"
    [ "$(cat "$completion_dir/_zoxide")" = '#compdef zoxide v2' ] ||
        fail "update did not copy the shipped completion"
    [ "$(COMPLETION_VERSION=v2 completion_plan)" = \
        $'PASS\tnone\tZsh completions match installed tools' ] ||
        fail "plan did not pass rewritten completions"

    # A failed generator keeps its old completion and fails the update; other
    # completions still update.
    if COMPLETION_VERSION=v3 COMPLETION_FAIL=gh CORE_TOOLS_OS=Darwin \
        CORE_TOOLS_ARCH=arm64 CORE_TOOLS_HAS_SUDO=false \
        MISE_CORE_TOOLS_FILE="$cdir/completion.toml" \
        "$CORE_TOOLS" update >"$cdir/completion-fail" 2>&1; then
        fail "update passed with a failed completion generator"
    fi
    grep -F '[ERROR] gh: could not generate the zsh completion' \
        "$cdir/completion-fail" >/dev/null ||
        fail "failed completion generator was not named"
    cmp -s "$cdir/gh-v2" "$completion_dir/_gh" ||
        fail "failed completion generator changed the old completion"
    [ "$(cat "$completion_dir/_bat")" = '#compdef bat v3' ] ||
        fail "a failed generator stopped other completions"
    local leftover
    for leftover in "$completion_dir"/.*; do
        case "${leftover##*/}" in
        . | ..) ;;
        *) [ ! -e "$leftover" ] || fail "completion update left $leftover" ;;
        esac
    done

    local invalid_completion
    for invalid_completion in \
        '(.tools[] | select(.name == "gh")).zshCompletion = {"args": ["x"], "file": "y"}' \
        '(.tools[] | select(.name == "gh")).zshCompletion = {"args": []}' \
        '(.tools[] | select(.name == "gh")).zshCompletion = {"file": "../_gh"}' \
        '(.tools[] | select(.name == "gnupg")).zshCompletion = {"args": ["x"]}'; do
        jq "$invalid_completion" "$INVENTORY" >"$cdir/invalid-completion.json"
        if TOOL_INVENTORY="$cdir/invalid-completion.json" CORE_TOOLS_OS=Darwin \
            CORE_TOOLS_ARCH=arm64 "$CORE_TOOLS" plan >/dev/null 2>&1; then
            fail "inventory accepted an invalid completion: $invalid_completion"
        fi
    done
    echo "[INFO] zsh completions: written, updated, kept on failure, validated"
}

case_system_tools_and_invalids() {
    local cdir="$tmp_dir/system-tools"
    setup_case_home "$cdir"
    : >"$MISE_LOG"

    # The host may already have xclip; a fixture command keeps the plan stable.
    local xclip_fixture="$cdir/xclip-fixture.json"
    jq '(.tools[] | select(.name == "xclip")).commands = ["xclip-fixture"]' \
        "$INVENTORY" >"$xclip_fixture"
    assert_xclip_plan() {
        local os="$1" arch="$2" has_sudo="$3" expected="$4"
        TOOL_INVENTORY="$xclip_fixture" CORE_TOOLS_OS="$os" \
            CORE_TOOLS_ARCH="$arch" CORE_TOOLS_HAS_SUDO="$has_sudo" \
            "$CORE_TOOLS" plan |
            grep -Ex "$expected" >/dev/null ||
            fail "unexpected xclip plan for $os/$arch sudo=$has_sudo"
    }

    assert_xclip_plan Linux arm64 false \
        $'SKIP\ttools\tnone\txclip \\(cli/utils/xclip\\): needs sudo \\(run: sudo .+ xclip\\)'
    assert_xclip_plan Linux x86_64 false \
        $'SKIP\ttools\tnone\txclip \\(cli/utils/xclip\\): needs sudo \\(run: sudo .+ xclip\\)'
    assert_xclip_plan Linux arm64 true \
        $'FAIL\ttools\tupdate\txclip is missing'
    assert_xclip_plan Linux x86_64 true \
        $'FAIL\ttools\tupdate\txclip is missing'

    # The host may already have gpg; a fixture command keeps installs visible.
    local brew_fixture="$cdir/brew-fixture.json"
    jq '(.tools[] | select(.name == "gnupg")).commands = ["gpg-fixture"]' \
        "$xclip_fixture" >"$brew_fixture"
    local system_bin="$cdir/system-bin"
    local system_log="$cdir/system.log"
    mkdir -p "$system_bin"
    cat >"$system_bin/apt-get" <<'STUB'
#!/bin/bash
printf 'apt-get %s\n' "$*" >>"$SYSTEM_LOG"
case "${!#}" in
gnupg) command_name=gpg-fixture ;;
xclip) command_name=xclip-fixture ;;
*) command_name="${!#}" ;;
esac
printf '#!/bin/sh\n' >"$SYSTEM_BIN/$command_name"
chmod +x "$SYSTEM_BIN/$command_name"
STUB
    cat >"$system_bin/sudo" <<'STUB'
#!/bin/bash
printf 'sudo %s\n' "$*" >>"$SYSTEM_LOG"
[ "${1:-}" != -n ] || shift
"$@"
STUB
    chmod +x "$system_bin/apt-get" "$system_bin/sudo"
    : >"$system_log"
    TOOL_INVENTORY="$brew_fixture" \
        PATH="$system_bin:$PATH" SYSTEM_BIN="$system_bin" \
        SYSTEM_LOG="$system_log" \
        CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=arm64 \
        CORE_TOOLS_HAS_SUDO=true "$CORE_TOOLS" install >/dev/null
    grep -Fx 'sudo apt-get install -y xclip' "$system_log" >/dev/null ||
        fail "sudo-aware install omitted xclip"
    grep -Fx 'sudo apt-get install -y gnupg' "$system_log" >/dev/null ||
        fail "sudo-aware install omitted gnupg"
    # Sync passes no sudo setting, like the machine check: core tools detect
    # passwordless sudo with sudo -n. Install and update share the detection.
    rm -f "$system_bin/xclip-fixture" "$system_bin/gpg-fixture"
    : >"$system_log"
    TOOL_INVENTORY="$brew_fixture" \
        PATH="$system_bin:$PATH" SYSTEM_BIN="$system_bin" \
        SYSTEM_LOG="$system_log" \
        CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=arm64 \
        "$CORE_TOOLS" install >/dev/null
    grep -Fx 'sudo -n true' "$system_log" >/dev/null ||
        fail "core tools did not detect sudo without a setting"
    grep -Fx 'sudo apt-get install -y xclip' "$system_log" >/dev/null ||
        fail "install with detected sudo omitted xclip"
    PATH="$system_bin:${SMOKE_BASE_PATH}" assert_xclip_plan Linux arm64 false \
        $'PASS\ttools\tnone\txclip is available'

    # Homebrew needs no sudo; Linux package managers do.
    rm "$system_bin/gpg-fixture"
    cat >"$system_bin/brew" <<'STUB'
#!/bin/bash
printf 'brew %s\n' "$*" >>"$SYSTEM_LOG"
printf '#!/bin/sh\n' >"$SYSTEM_BIN/gpg-fixture"
chmod +x "$SYSTEM_BIN/gpg-fixture"
STUB
    chmod +x "$system_bin/brew"
    gnupg_plan() {
        TOOL_INVENTORY="$brew_fixture" CORE_TOOLS_OS="$1" CORE_TOOLS_ARCH=arm64 \
            CORE_TOOLS_HAS_SUDO=false PATH="$system_bin:${SMOKE_BASE_PATH}" \
            "$CORE_TOOLS" plan | awk -F '\t' '$4 ~ /^gnupg / { print $1 "\t" $4 }'
    }
    [ "$(gnupg_plan Darwin)" = "$(printf 'FAIL\tgnupg is missing')" ] ||
        fail "macOS plan skipped gnupg without sudo"
    [ "$(TOOL_INVENTORY="$brew_fixture" CORE_TOOLS_OS=Darwin CORE_TOOLS_ARCH=arm64 \
        PATH="${SMOKE_BASE_PATH}" "$CORE_TOOLS" plan |
        awk -F '\t' '$4 ~ /^gnupg / { print $1 "\t" $4 }')" = \
        "$(printf 'SKIP\tgnupg requires brew on darwin-arm64')" ] ||
        fail "macOS plan without Homebrew did not skip gnupg"
    gnupg_plan Linux | grep -Ex $'SKIP\tgnupg \\(cli/utils/gnupg\\): needs sudo \\(run: sudo .+ gnupg2?\\)' >/dev/null ||
        fail "Linux plan did not require sudo with admin command for gnupg"
    : >"$system_log"
    TOOL_INVENTORY="$brew_fixture" PATH="$system_bin:$PATH" \
        SYSTEM_BIN="$system_bin" SYSTEM_LOG="$system_log" \
        CORE_TOOLS_OS=Darwin CORE_TOOLS_ARCH=arm64 \
        CORE_TOOLS_HAS_SUDO=false "$CORE_TOOLS" install >/dev/null
    grep -Fx 'brew install gnupg' "$system_log" >/dev/null ||
        fail "macOS install without sudo omitted gnupg"
    [ "$(gnupg_plan Darwin)" = "$(printf 'PASS\tgnupg is available')" ] ||
        fail "installed gnupg did not pass the plan"

    local platform invalid_system os arch
    for platform in darwin-arm64 darwin-x86_64 linux-arm64 linux-x86_64; do
        invalid_system="$cdir/invalid-${platform}.json"
        jq --arg platform "$platform" '
            (.tools[] | select(.name == "xclip")) |=
                (del(.requires) | .platforms = [$platform])
        ' "$INVENTORY" >"$invalid_system"
        case "$platform" in
        darwin-*) os=Darwin; arch="${platform#darwin-}" ;;
        linux-*) os=Linux; arch="${platform#linux-}" ;;
        esac
        if TOOL_INVENTORY="$invalid_system" CORE_TOOLS_OS="$os" \
            CORE_TOOLS_ARCH="$arch" "$CORE_TOOLS" plan >/dev/null 2>&1; then
            fail "inventory accepted $platform without a no-sudo source or requirement"
        fi
    done

    local invalid="$cdir/invalid.json"
    jq '.tools[0].github = {"repo":"example/demo"}' "$INVENTORY" >"$invalid"
    if TOOL_INVENTORY="$invalid" CORE_TOOLS_OS=Darwin CORE_TOOLS_ARCH=arm64 \
        "$CORE_TOOLS" plan >/dev/null 2>&1; then
        fail "core inventory accepted a custom GitHub source"
    fi

    local missing_group="$cdir/missing-group.json"
    jq 'del(.tools[0].group)' "$INVENTORY" >"$missing_group"
    if TOOL_INVENTORY="$missing_group" CORE_TOOLS_OS=Darwin CORE_TOOLS_ARCH=arm64 \
        "$CORE_TOOLS" plan >/dev/null 2>&1; then
        fail "core inventory accepted a tool without a group"
    fi
}

case_groups_uv_and_bootstrap() {
    local cdir="$tmp_dir/groups-uv"
    setup_case_home "$cdir"
    : >"$MISE_LOG"

    # A core-scope tool of an unselected group is skipped by name and group.
    local grouped="$cdir/grouped.json"
    jq '.tools += [{"commands": ["demo-viewer"], "group": "desktop",
        "name": "demo-viewer", "scope": "core", "versionPolicy": "latest"}]' \
        "$INVENTORY" >"$grouped"
    printf 'DOTFILES_SELECTION=\n' >"$cdir/core.env"
    (
        export DOTFILES_ENV_FILE="$cdir/core.env"
        DOTFILES_PLATFORM=linux HAS_SUDO=false \
            smoke_prime_selection_cache "$cdir/core-cache"
        TOOL_INVENTORY="$grouped" \
            CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=arm64 CORE_TOOLS_HAS_SUDO=false \
            "$CORE_TOOLS" plan >"$cdir/grouped-plan"
        grep -Fx $'SKIP\ttools\tnone\tdemo-viewer skipped: group desktop is not selected' \
            "$cdir/grouped-plan" >/dev/null ||
            fail "core-only plan did not skip a desktop tool by group"
        grep -F $'gh is available through mise' "$cdir/grouped-plan" \
            >/dev/null || fail "core-only plan omitted gh"
        : >"$MISE_LOG"
        TOOL_INVENTORY="$grouped" \
            CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=arm64 CORE_TOOLS_HAS_SUDO=false \
            MISE_CORE_TOOLS_FILE="$cdir/grouped.toml" \
            ZSH_COMPLETION_DIR="$cdir/core-zfunc" \
            "$CORE_TOOLS" install >/dev/null
        if grep -F demo-viewer "$MISE_LOG" "$cdir/grouped.toml"; then
            fail "core-only install provisioned a desktop tool"
        fi
        grep -Fx '"gh" = "latest"' "$cdir/grouped.toml" \
            >/dev/null || fail "core-only install omitted gh"
        grep -Fx 'uv tool install rust-just' "$MISE_LOG" >/dev/null ||
            fail "core-only install omitted latest just through uv"
        : >"$MISE_LOG"
        TOOL_INVENTORY="$grouped" \
            CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=x86_64 CORE_TOOLS_HAS_SUDO=false \
            "$CORE_TOOLS" update >/dev/null
        grep -Fx 'uv tool install --upgrade rust-just' "$MISE_LOG" >/dev/null ||
            fail "core-only update did not upgrade just through uv"
        if grep -Fx 'uv self update' "$MISE_LOG" >/dev/null; then
            fail "update ran uv self update without an official installer receipt"
        fi

        # Only a uv from the official installer updates itself, and only on update.
        local uv_receipt="$XDG_CONFIG_HOME/uv/uv-receipt.json"
        mkdir -p "$(dirname "$uv_receipt")"
        write_uv_receipt() {
            jq -n --arg prefix "$1" --arg layout "$2" \
                '{install_prefix: $prefix, install_layout: $layout}' >"$uv_receipt"
        }
        run_core_uv_update() {
            TOOL_INVENTORY="$grouped" \
                CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=x86_64 CORE_TOOLS_HAS_SUDO=false \
                "$CORE_TOOLS" "$@" >"$cdir/uv-update.log" 2>&1
        }
        write_uv_receipt "$HOME/.local/bin" flat
        : >"$MISE_LOG"
        run_core_uv_update update || fail "update failed with an official uv"
        grep -Fx 'uv self update' "$MISE_LOG" >/dev/null ||
            fail "update did not run uv self update for an official uv"
        [ "$(head -n 1 "$MISE_LOG")" = 'uv self update' ] ||
            fail "uv self update did not run before uv installed just"
        : >"$MISE_LOG"
        run_core_uv_update install || fail "install failed with an official uv"
        if grep -Fx 'uv self update' "$MISE_LOG" >/dev/null; then
            fail "install ran uv self update"
        fi
        write_uv_receipt "$HOME/.local" hierarchical
        : >"$MISE_LOG"
        run_core_uv_update update || fail "update failed with a hierarchical receipt"
        grep -Fx 'uv self update' "$MISE_LOG" >/dev/null ||
            fail "update ignored the bin directory of a hierarchical receipt"
        mkdir -p "$HOME/.cargo/bin"
        write_uv_receipt "$HOME/.cargo/bin" flat
        : >"$MISE_LOG"
        run_core_uv_update update || fail "update failed with another uv receipt"
        if grep -Fx 'uv self update' "$MISE_LOG" >/dev/null; then
            fail "update ran uv self update for a uv outside the receipt"
        fi
        grep -F 'does not come from the official uv installer' \
            "$cdir/uv-update.log" >/dev/null ||
            fail "skipped uv self update did not warn"
        write_uv_receipt "$HOME/.local/bin" flat
        : >"$MISE_LOG"
        if DOTFILES_RUNNER=make UV_EXIT_CODE=29 run_core_uv_update update; then
            fail "update ignored a failed uv self update"
        fi
        grep -F 'uv: self update failed' "$cdir/uv-update.log" >/dev/null ||
            fail "failed uv self update did not name its element and operation"
        grep -F -- "--cd $HOME upgrade --global" "$MISE_LOG" >/dev/null ||
            fail "failed uv self update stopped the mise tools"
        rm "$uv_receipt"
        : >"$MISE_LOG"
        local action
        for action in install update; do
            DOTFILES_RUNNER=make UV_EXIT_CODE=29 \
                TOOL_INVENTORY="$grouped" CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=x86_64 \
                CORE_TOOLS_HAS_SUDO=false "$CORE_TOOLS" "$action" >/dev/null
        done
        if grep -F rust-just "$MISE_LOG"; then
            fail "Make provisioned just through core tools"
        fi
        [ -f "$cdir/core-zfunc/_gh" ] && [ -f "$cdir/core-zfunc/_pnpm" ] ||
            fail "required-only install omitted gh or pnpm completions"
        grep -Fx $'SKIP\ttools\tnone\tshellcheck (dev/lint/shellcheck): not selected' \
            "$cdir/grouped-plan" >/dev/null ||
            fail "required-only plan did not skip dev/lint/shellcheck by install tree path"
        if grep -F '"shellcheck"' "$cdir/grouped.toml"; then
            fail "required-only install provisioned optional dev/lint/shellcheck"
        fi
    )

    if UV_EXIT_CODE=29 "$CORE_TOOLS" install >"$cdir/uv-failure" 2>&1; then
        fail "core install ignored a failed just install"
    fi
    printf 'DOTFILES_SELECTION=dev,-dev/lint/shellcheck\n' >"$cdir/no-shellcheck.env"
    : >"$MISE_LOG"
    DOTFILES_ENV_FILE="$cdir/no-shellcheck.env" \
        CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=arm64 CORE_TOOLS_HAS_SUDO=false \
        MISE_CORE_TOOLS_FILE="$cdir/no-shellcheck.toml" \
        ZSH_COMPLETION_DIR="$cdir/no-shellcheck-zfunc" \
        "$CORE_TOOLS" install >"$cdir/no-shellcheck.log"
    grep -Fx '[SKIP] shellcheck (dev/lint/shellcheck): not selected' \
        "$cdir/no-shellcheck.log" >/dev/null ||
        fail "single excluded core tool did not report its install tree path"
    if grep -F '"shellcheck"' "$cdir/no-shellcheck.toml"; then
        fail "single excluded core tool was written to mise config"
    fi
    grep -Fx '"shfmt" = "latest"' "$cdir/no-shellcheck.toml" >/dev/null ||
        fail "sibling core tool shfmt was dropped by single exclusion"
    TOOL_INVENTORY="$grouped" \
        CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=arm64 CORE_TOOLS_HAS_SUDO=false \
        "$CORE_TOOLS" plan | grep -F 'demo-viewer is available through mise' \
        >/dev/null || fail "plan with all groups skipped a desktop tool"

    if CORE_TOOLS_OS=Plan9 CORE_TOOLS_ARCH=arm64 \
        "$CORE_TOOLS" plan >/dev/null 2>&1; then
        fail "core plan accepted an unsupported platform"
    fi

    # A machine provisioned before mise must still get a plan and a bootstrap.
    local absent_mise="$cdir/absent/bin/mise"
    MISE_BIN="$absent_mise" CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=arm64 \
        "$CORE_TOOLS" plan >"$cdir/plan-without-mise" ||
        fail "plan failed on a machine without mise"
    [ "$(cat "$cdir/plan-without-mise")" = \
        $'FAIL\ttools\tupdate\tmise is missing' ] ||
        fail "plan without mise did not request an update"

    local stub_bin="$cdir/stub-bin"
    mkdir -p "$stub_bin"
    cat >"$stub_bin/curl" <<'STUB'
#!/bin/bash
output=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = -o ]; then output="$2"; fi
    shift
done
printf '%s\n' 'cp "$MISE_STUB" "$MISE_INSTALL_PATH"' >"$output"
STUB
    chmod +x "$stub_bin/curl"
    : >"$MISE_LOG"
    MISE_STUB="$HOME/.local/bin/mise" MISE_BIN="$absent_mise" \
        PATH="$stub_bin:$PATH" CORE_TOOLS_OS=Linux CORE_TOOLS_ARCH=arm64 \
        CORE_TOOLS_HAS_SUDO=false \
        MISE_CORE_TOOLS_FILE="$cdir/core-bootstrap.toml" \
        "$CORE_TOOLS" update || fail "update failed on a machine without mise"
    [ -x "$absent_mise" ] || fail "update did not bootstrap mise"
    grep -F -- "upgrade --global --no-prune $tool_list" "$MISE_LOG" >/dev/null ||
        fail "update did not continue after the mise bootstrap"
}

smoke_parallel_init "$tmp_dir/parallel" 6
smoke_parallel_add "target-darwin-arm64" case_target Darwin arm64
smoke_parallel_add "target-linux-x86_64" case_target Linux x86_64
smoke_parallel_add "target-linux-arm64" case_target Linux arm64
smoke_parallel_add "completions" case_completions
smoke_parallel_add "system-tools-and-invalids" case_system_tools_and_invalids
smoke_parallel_add "groups-uv-and-bootstrap" case_groups_uv_and_bootstrap
smoke_parallel_wait

echo "[OK] core tool provisioning smoke test passed"
