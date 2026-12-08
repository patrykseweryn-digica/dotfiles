#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL_INVENTORY="${TOOL_INVENTORY:-${DOTFILES_DIR}/.agents/tool-versions.json}"
MISE_BIN="${MISE_BIN:-${HOME}/.local/bin/mise}"
MISE_CORE_TOOLS_FILE="${MISE_CORE_TOOLS_FILE:-${HOME}/.config/mise/conf.d/10-core-tools.toml}"
# .zshrc adds this directory to fpath.
ZSH_COMPLETION_DIR="${ZSH_COMPLETION_DIR:-${HOME}/.zfunc}"
export MISE_TRUSTED_CONFIG_PATHS="${HOME}/.config/mise/conf.d\
${MISE_TRUSTED_CONFIG_PATHS:+:${MISE_TRUSTED_CONFIG_PATHS}}"
# shellcheck source=scripts/operation.sh
source "${DOTFILES_DIR}/scripts/operation.sh"
# shellcheck source=scripts/groups.sh
source "${DOTFILES_DIR}/scripts/groups.sh"
# shellcheck source=scripts/disk-cleanup.sh
source "${DOTFILES_DIR}/scripts/disk-cleanup.sh"

jq_run() {
    if [ -x "${JQ_BIN:-}" ]; then
        "$JQ_BIN" "$@"
    elif command -v jq >/dev/null 2>&1; then
        jq "$@"
    else
        "$MISE_BIN" exec jq@latest -- jq "$@"
    fi
}

tool_platform() {
    local os="${CORE_TOOLS_OS:-${DOTFILES_PLATFORM:-$(uname -s)}}"
    local arch="${CORE_TOOLS_ARCH:-$(uname -m)}"

    case "$os" in
    Darwin | darwin) os=darwin ;;
    Linux | linux) os=linux ;;
    *) return 1 ;;
    esac
    case "$arch" in
    arm64 | aarch64) arch=arm64 ;;
    x86_64 | amd64) arch=x86_64 ;;
    *) return 1 ;;
    esac
    printf '%s-%s\n' "$os" "$arch"
}

validate_inventory() {
    jq_run -e --arg names "$DOTFILES_GROUP_NAMES" '
        def valid_platforms:
            type == "array" and length > 0 and
            all(.[]; test("^(darwin|linux)-(arm64|x86_64)$"));
        def command_name:
            type == "string" and
            test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$");
        def nonempty: type == "string" and length > 0;
        def package_source($tool; $platform):
            if ($platform | startswith("darwin-")) then
                (($tool.packages.brew // "") | nonempty)
            else
                (["apt", "dnf", "pacman"] |
                    any(. as $manager |
                        (($tool.packages[$manager] // "") | nonempty)))
            end;
        def no_sudo_source($tool; $platform):
            ($platform | startswith("darwin-")) and
            (($tool.packages.brew // "") | nonempty);
        # A generator command or a file relative to the mise install directory.
        def valid_completion:
            type == "object" and
            ((keys == ["args"] and (.args | type == "array" and
                length > 0 and all(.[]; nonempty))) or
             (keys == ["file"] and (.file | nonempty and
                (startswith("/") | not) and
                (split("/") | index("..") == null))));
        (.tools | type == "array" and length > 0) and
        all(.tools[]; '"$GROUP_VALID_JQ"') and
        all(.tools[] | select(.scope == "core");
            (.name | command_name) and
            (.commands | type == "array" and length > 0 and
                all(.[]; command_name)) and
            ((.platforms // ["darwin-arm64", "darwin-x86_64",
                "linux-arm64", "linux-x86_64"]) | valid_platforms) and
            ((.versionPolicy == "latest" and (has("version") | not)) or
             (.versionPolicy == "pinned" and
              (.version | type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$")))) and
            ((.mise // .name) | nonempty and test("^[^[:space:]]+$")) and
            (has("github") | not) and (has("packages") | not) and
            (has("adapter") | not) and
            ((has("zshCompletion") | not) or (.zshCompletion | valid_completion))
        ) and
        all(.tools[] | select(.scope == "system");
            . as $tool |
            ($tool.name | command_name) and
            ($tool.commands | type == "array" and length > 0 and
                all(.[]; command_name)) and
            ($tool.versionPolicy == "system") and
            ($tool | has("zshCompletion") | not) and
            ($tool.packages | type == "object" and length > 0) and
            (($tool.platforms // ["darwin-arm64", "darwin-x86_64",
                "linux-arm64", "linux-x86_64"]) | valid_platforms) and
            (($tool.platforms // ["darwin-arm64", "darwin-x86_64",
                "linux-arm64", "linux-x86_64"]) as $platforms |
                all($platforms[]; package_source($tool; .)) and
                if all($platforms[]; no_sudo_source($tool; .)) then
                    ($tool | has("requires") | not)
                else
                    $tool.requires == "sudo"
                end)
        )
    ' "$TOOL_INVENTORY" >/dev/null || {
        echo "[ERROR] Invalid core tool inventory: $TOOL_INVENTORY" >&2
        return 1
    }
}

system_tool_rows() {
    local platform="$1"
    jq_run -r --arg platform "$platform" \
        --arg groups "$DOTFILES_SELECTED_GROUPS" \
        --argjson resolved "$DOTFILES_RESOLVED_JSON" '
        '"$TOOL_TREE_JQ"'
        .tools[] | select(.scope == "system") |
        select(((.platforms // ["darwin-arm64", "darwin-x86_64",
            "linux-arm64", "linux-x86_64"]) | index($platform)) != null) |
        select(tool_active or
            (tool_node != null and tool_node.state == "condition_unmet" and
             tool_node.admin_command != null)) |
        [.name, (.commands | join(" ")), (.packages.apt // "-"),
         (.packages.dnf // "-"), (.packages.pacman // "-"),
         (.packages.brew // "-"),
         # macOS needs Homebrew, not sudo; Linux package managers need sudo.
         (if ($platform | startswith("darwin-")) then "brew"
          else (.requires // "-") end),
         (tool_node.path // "-"),
         (if (tool_node.reason // "") != "" then tool_node.reason else "-" end)] | @tsv
    ' "$TOOL_INVENTORY"
}

mise_tool_rows() {
    local platform="$1"
    jq_run -r --arg platform "$platform" \
        --arg groups "$DOTFILES_SELECTED_GROUPS" \
        --argjson resolved "$DOTFILES_RESOLVED_JSON" '
        '"$TOOL_TREE_JQ"'
        .tools[] | select(.scope == "core") |
        select(((.platforms // ["darwin-arm64", "darwin-x86_64",
            "linux-arm64", "linux-x86_64"]) | index($platform)) != null) |
        select(tool_active) |
        [.name, (.mise // .name), .commands[0]] | @tsv
    ' "$TOOL_INVENTORY"
}

write_mise_config() {
    local platform="$1" candidate
    mkdir -p "$(dirname "$MISE_CORE_TOOLS_FILE")"
    candidate=$(mktemp "${MISE_CORE_TOOLS_FILE}.XXXXXX") || return 1
    jq_run -r --arg platform "$platform" \
        --arg groups "$DOTFILES_SELECTED_GROUPS" \
        --argjson resolved "$DOTFILES_RESOLVED_JSON" '
        '"$TOOL_TREE_JQ"'
        (["[tools]"] + [
            .tools[] | select(.scope == "core") |
            select(((.platforms // ["darwin-arm64", "darwin-x86_64",
                "linux-arm64", "linux-x86_64"]) | index($platform)) != null) |
            select(tool_active) |
            (((.mise // .name) | @json) + " = " +
                ((.version // "latest") | @json))
        ])[]
    ' "$TOOL_INVENTORY" >"$candidate" || {
        rm -f "$candidate"
        return 1
    }
    if [ -f "$MISE_CORE_TOOLS_FILE" ] &&
        cmp -s "$candidate" "$MISE_CORE_TOOLS_FILE"; then
        rm -f "$candidate"
    else
        mv "$candidate" "$MISE_CORE_TOOLS_FILE"
    fi
}

retire_bitwarden() {
    # The old managed config marks ownership and lets a failed removal retry.
    local tool='aqua:bitwarden/clients'
    if [ -f "$MISE_CORE_TOOLS_FILE" ] &&
        grep -Fxq "\"$tool\" = \"latest\"" "$MISE_CORE_TOOLS_FILE"; then
        operation_run "Bitwarden CLI" "uninstall retired tool" install -- \
            env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
            uninstall --all "$tool" || return 1
        rm -f "${ZSH_COMPLETION_DIR}/_bw"
    fi
}

run_mise_tools() {
    local action="$1" platform="$2" name source command_name
    local -a tools=()

    while IFS=$'\t' read -r name source command_name; do
        [ -n "$source" ] && tools+=("$source")
    done < <(mise_tool_rows "$platform")
    retire_bitwarden || return 1
    [ "${#tools[@]}" -gt 0 ] || return 0
    write_mise_config "$platform" || return 1
    case "$action" in
    install)
        operation_run "core tools" "install with mise" install -- \
            env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
            install "${tools[@]}"
        ;;
    update)
        operation_run "core tools" "upgrade with mise" install -- \
            env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
            upgrade --global --no-prune "${tools[@]}"
        ;;
    esac
    env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
        exec -- git lfs install --skip-repo >/dev/null
    # Refresh tldr pages at most once every 24 hours; a failed refresh keeps old pages.
    local tldr_stamp="${XDG_STATE_HOME:-${HOME}/.local/state}/dotfiles/tldr-updated"
    if [ ! -f "$tldr_stamp" ] ||
        [ -z "$(find "$tldr_stamp" -mmin -1440 2>/dev/null)" ]; then
        if operation_run "tldr pages" "update cache" fetch --optional -- \
            env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
            exec -- tldr --update; then
            mkdir -p "$(dirname "$tldr_stamp")" 2>/dev/null || true
            touch "$tldr_stamp" 2>/dev/null || true
        else
            echo "[WARN] Could not update tldr pages; see $(operation_log_path)" >&2
        fi
    fi
}

MISE_PLAN_CACHED=false
MISE_PLAN_FULL_PATH=""
MISE_PLAN_ONLY_PATH=""
MISE_PLAN_ACTIVE_SOURCES=""
MISE_PLAN_INSTALL_DIRS=""
MISE_PLAN_AVAILABLE_CMDS=""

# Capture mise PATH and active installs once so show_plan avoids dozens of
# sequential mise subprocesses. Falls back cleanly on minimal mise stubs.
load_mise_plan_cache() {
    local env_json ls_json parsed
    MISE_PLAN_CACHED=false
    MISE_PLAN_FULL_PATH=""
    MISE_PLAN_ONLY_PATH=""
    MISE_PLAN_ACTIVE_SOURCES=""
    MISE_PLAN_INSTALL_DIRS=""
    MISE_PLAN_AVAILABLE_CMDS=""

    env_json="$(env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
        env --json 2>/dev/null)" || return 0
    ls_json="$(env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
        ls --current --offline --json 2>/dev/null)" || return 0

    parsed="$(jq -r -n --argjson env "$env_json" --argjson ls "$ls_json" '
        ($env | type == "object" and (.PATH | type == "string")) and
        ($ls | type == "object") |
        if not then error("invalid mise json") else
        ($ls | to_entries | map(
            .key as $k |
            (.value | map(select(.installed == true and .active == true)) | .[0]) as $a |
            select($a != null and ($a.install_path | type == "string")) |
            {key: $k, path: $a.install_path}
        )) as $active |
        ($active | map(.path | split("/") | .[:-2] | join("/")) | unique) as $roots |
        ($env.PATH | split(":") | map(
            . as $dir |
            select(any($roots[]; . as $r | ($dir | startswith($r + "/"))))
        ) | join(":")) as $only |
        "FULL\t" + $env.PATH,
        "ONLY\t" + $only,
        ($active[] | "SRC\t" + .key + "\t" + .path)
        end
    ' 2>/dev/null)" || return 0

    local kind field1 field2
    while IFS=$'\t' read -r kind field1 field2; do
        case "$kind" in
        FULL) MISE_PLAN_FULL_PATH="$field1" ;;
        ONLY) MISE_PLAN_ONLY_PATH="$field1" ;;
        SRC)
            MISE_PLAN_ACTIVE_SOURCES+=$'\n'"${field1}"$'\n'
            MISE_PLAN_INSTALL_DIRS+="${field1}"$'\t'"${field2}"$'\n'
            ;;
        esac
    done <<<"$parsed"
    [ -n "$MISE_PLAN_FULL_PATH" ] || return 0
    MISE_PLAN_CACHED=true
}

mise_plan_install_dir() {
    local source="$1" key path
    while IFS=$'\t' read -r key path; do
        if [ "$key" = "$source" ]; then
            printf '%s\n' "$path"
            return 0
        fi
    done <<<"$MISE_PLAN_INSTALL_DIRS"
    return 1
}

mise_command_available() {
    local source="$1" command_name="$2"
    if [ "$MISE_PLAN_CACHED" = true ]; then
        case "$MISE_PLAN_ACTIVE_SOURCES" in
        *$'\n'"$source"$'\n'*)
            [ -n "$MISE_PLAN_ONLY_PATH" ] &&
                PATH="$MISE_PLAN_ONLY_PATH" command -v "$command_name" >/dev/null 2>&1
            return $?
            ;;
        *) return 1 ;;
        esac
    fi
    env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
        which "$command_name" >/dev/null 2>&1
}

# Print name, command and completion source (args or file) of selected mise
# tools that declare a zsh completion. Args are joined by unit separator (\037).
completion_rows() {
    local platform="$1"
    jq_run -r --arg platform "$platform" \
        --arg groups "$DOTFILES_SELECTED_GROUPS" \
        --argjson resolved "$DOTFILES_RESOLVED_JSON" '
        '"$TOOL_TREE_JQ"'
        .tools[] | select(.scope == "core" and has("zshCompletion")) |
        select(((.platforms // ["darwin-arm64", "darwin-x86_64",
            "linux-arm64", "linux-x86_64"]) | index($platform)) != null) |
        select(tool_active) |
        (.zshCompletion | to_entries[0]) as $entry |
        [.name, (.mise // .name), .commands[0], $entry.key,
         (if $entry.key == "args" then ($entry.value | join("\u001f"))
          else $entry.value end)] | @tsv
    ' "$TOOL_INVENTORY"
}

# Write the zsh completion of one tool into a file.
render_completion() {
    local source="$1" command_name="$2" kind="$3" value="$4" output="$5"
    local dir
    local -a args=()

    case "$kind" in
    args)
        IFS=$'\037' read -r -a args <<<"$value"
        if [ "$MISE_PLAN_CACHED" = true ]; then
            env -u MISE_NODE_VERSION PATH="$MISE_PLAN_FULL_PATH" \
                "$command_name" "${args[@]}" >"$output" 2>/dev/null ||
                return 1
        else
            env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
                exec -- "$command_name" "${args[@]}" >"$output" 2>/dev/null ||
                return 1
        fi
        ;;
    file)
        if [ "$MISE_PLAN_CACHED" = true ]; then
            dir="$(mise_plan_install_dir "$source")" || return 1
        else
            dir="$(env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
                where "$source" 2>/dev/null)" || return 1
        fi
        cp "${dir}/${value}" "$output" 2>/dev/null ||
            return 1
        ;;
    *) return 1 ;;
    esac
    head -n 1 "$output" | grep -q '^#compdef '
}

# Print the names of tools whose completion file is missing or outdated.
outdated_completions() {
    local platform="$1" name source command_name kind value candidate
    candidate="$(mktemp)" || return 1
    while IFS=$'\t' read -r name source command_name kind value; do
        [ -n "$name" ] || continue
        # A missing tool already has its own plan row.
        if [ -n "$MISE_PLAN_AVAILABLE_CMDS" ]; then
            case "$MISE_PLAN_AVAILABLE_CMDS" in
            *$'\n'"$command_name"$'\n'*) ;;
            *) continue ;;
            esac
        else
            mise_command_available "$source" "$command_name" || continue
        fi
        if ! render_completion "$source" "$command_name" "$kind" "$value" \
            "$candidate" ||
            ! cmp -s "$candidate" "${ZSH_COMPLETION_DIR}/_${command_name}"; then
            printf '%s\n' "$name"
        fi
    done < <(completion_rows "$platform")
    rm -f "$candidate"
}

# Write each changed completion; keep the old file when generation fails.
write_completions() {
    local platform="$1" failed=false name source command_name kind value
    local target candidate

    mkdir -p "$ZSH_COMPLETION_DIR" || return 1
    while IFS=$'\t' read -r name source command_name kind value; do
        [ -n "$name" ] || continue
        target="${ZSH_COMPLETION_DIR}/_${command_name}"
        candidate="$(mktemp "${ZSH_COMPLETION_DIR}/.${command_name}.XXXXXX")" ||
            return 1
        if ! render_completion "$source" "$command_name" "$kind" "$value" \
            "$candidate"; then
            echo "[ERROR] ${name}: could not generate the zsh completion" >&2
            rm -f "$candidate"
            failed=true
            continue
        fi
        if cmp -s "$candidate" "$target"; then
            rm -f "$candidate"
        else
            mv "$candidate" "$target" || failed=true
        fi
    done < <(completion_rows "$platform")
    [ "$failed" = false ]
}

# HAS_SUDO wins over the CORE_TOOLS_HAS_SUDO test seam, as in the install
# tree resolver, so a node it skips for sudo never installs.
sudo_available() {
    if [ -n "${HAS_SUDO:-}" ]; then
        [ "$HAS_SUDO" = true ]
    elif [ -n "${CORE_TOOLS_HAS_SUDO:-}" ]; then
        [ "$CORE_TOOLS_HAS_SUDO" = true ]
    else
        command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null
    fi
}

tool_available() {
    local command_name
    for command_name in $1; do
        command -v "$command_name" >/dev/null 2>&1 && return 0
    done
    return 1
}

# A system tool needs sudo on Linux and Homebrew on macOS.
requirement_met() {
    case "$1" in
    sudo) sudo_available ;;
    brew) command -v brew >/dev/null 2>&1 ;;
    *) return 0 ;;
    esac
}

system_package_manager() {
    local platform="$1" manager
    if [[ "$platform" == darwin-* ]]; then
        command -v brew >/dev/null 2>&1 && printf '%s\n' brew
        return
    fi
    for manager in apt-get dnf pacman; do
        if command -v "$manager" >/dev/null 2>&1; then
            printf '%s\n' "$manager"
            return
        fi
    done
    return 1
}

run_system_tools() {
    local platform="$1" failed=false manager package
    local name commands apt dnf pacman brew requires node_path reason

    while IFS=$'\t' read -r name commands apt dnf pacman brew requires node_path reason; do
        [ -n "$name" ] || continue
        if tool_available "$commands"; then
            [ "${DOTFILES_VERBOSE:-0}" != 1 ] ||
                echo "[INFO] $name is already installed"
            continue
        fi
        if ! requirement_met "$requires"; then
            if [ "$node_path" != - ] && [ "$reason" != - ]; then
                echo "[SKIP] $name ($node_path): $reason"
            else
                echo "[SKIP] $name: requires $requires on $platform"
            fi
            continue
        fi
        manager="$(system_package_manager "$platform")" || {
            echo "[ERROR] $name: no supported package manager" >&2
            failed=true
            continue
        }
        case "$manager" in
        brew) package="$brew" ;;
        apt-get) package="$apt" ;;
        dnf) package="$dnf" ;;
        pacman) package="$pacman" ;;
        esac
        if [ "$package" = - ]; then
            echo "[ERROR] $name: no package for $manager" >&2
            failed=true
            continue
        fi
        case "$manager" in
        brew) set -- brew install "$package" ;;
        apt-get) set -- sudo apt-get install -y "$package" ;;
        dnf) set -- sudo dnf install -y "$package" ;;
        pacman) set -- sudo pacman -S --noconfirm "$package" ;;
        esac
        operation_run "$name" "install with $manager" install -- "$@" ||
            failed=true
        if ! tool_available "$commands"; then
            echo "[ERROR] $name: package installed without its command" >&2
            failed=true
        fi
    done < <(system_tool_rows "$platform")
    [ "$failed" = false ]
}

# Print name, install tree path, reason, and legacy group for skipped tools.
skipped_tool_rows() {
    local platform="$1"
    jq_run -r --arg platform "$platform" \
        --arg groups "$DOTFILES_SELECTED_GROUPS" \
        --argjson resolved "$DOTFILES_RESOLVED_JSON" '
        '"$TOOL_TREE_JQ"'
        .tools[] | select(.scope == "core" or .scope == "system") |
        if .scope == "system" and tool_node != null and
            tool_node.state == "condition_unmet" and
            tool_node.admin_command == null then
            [.name, tool_node.path, tool_node.reason, .group] | @tsv
        else
            select(((.platforms // ["darwin-arm64", "darwin-x86_64",
                "linux-arm64", "linux-x86_64"]) | index($platform)) != null) |
            select((tool_active | not) and
                ((.scope == "system" and tool_node != null and
                  tool_node.state == "condition_unmet" and
                  tool_node.admin_command != null) | not)) |
            [.name, (tool_node.path // "-"),
             (if (tool_node.reason // "") != "" then tool_node.reason else "-" end),
             .group] | @tsv
        end
    ' "$TOOL_INVENTORY"
}

log_skipped_tools() {
    local platform="$1" name node_path reason group
    while IFS=$'\t' read -r name node_path reason group; do
        [ -n "$name" ] || continue
        if [ "$node_path" != - ]; then
            [ "$reason" != - ] || reason="not selected"
            printf '[SKIP] %s (%s): %s\n' "$name" "$node_path" "$reason"
        else
            printf '[SKIP] %s: %s\n' "$name" "$(group_skip_reason "$group")"
        fi
    done < <(skipped_tool_rows "$platform")
}

show_plan() {
    local platform="$1" name source command_name status group outdated
    local node_path reason
    local commands apt dnf pacman brew requires
    load_mise_plan_cache
    MISE_PLAN_AVAILABLE_CMDS=$'\n'
    while IFS=$'\t' read -r name node_path reason group; do
        [ -n "$name" ] || continue
        if [ "$node_path" != - ]; then
            [ "$reason" != - ] || reason="not selected"
            printf 'SKIP\ttools\tnone\t%s (%s): %s\n' \
                "$name" "$node_path" "$reason"
        else
            group_skip_row tools "$name" "$group"
        fi
    done < <(skipped_tool_rows "$platform")
    while IFS=$'\t' read -r name source command_name; do
        status=INSTALL
        if mise_command_available "$source" "$command_name"; then
            status=PASS
            MISE_PLAN_AVAILABLE_CMDS+="${command_name}"$'\n'
        fi
        if [ "$status" = PASS ]; then
            printf 'PASS\ttools\tnone\t%s is available through mise\n' "$name"
        else
            printf 'FAIL\ttools\tupdate\t%s is missing from mise\n' "$name"
        fi
    done < <(mise_tool_rows "$platform")
    outdated="$(outdated_completions "$platform" | paste -sd ',' - |
        sed 's/,/, /g')" || return 1
    if [ -n "$outdated" ]; then
        printf 'UPDATE\ttools\tupdate\tZsh completions are missing or outdated: %s\n' \
            "$outdated"
    else
        printf 'PASS\ttools\tnone\tZsh completions match installed tools\n'
    fi
    while IFS=$'\t' read -r name commands apt dnf pacman brew requires node_path reason; do
        [ -n "$name" ] || continue
        if tool_available "$commands"; then
            printf 'PASS\ttools\tnone\t%s is available\n' "$name"
        elif ! requirement_met "$requires"; then
            if [ "$node_path" != - ] && [ "$reason" != - ]; then
                printf 'SKIP\ttools\tnone\t%s (%s): %s\n' \
                    "$name" "$node_path" "$reason"
            else
                printf 'SKIP\ttools\tnone\t%s requires %s on %s\n' \
                    "$name" "$requires" "$platform"
            fi
        else
            printf 'FAIL\ttools\tupdate\t%s is missing\n' "$name"
        fi
    done < <(system_tool_rows "$platform")
}

check_tools() {
    local platform="$1" failed=false name source command_name
    local commands apt dnf pacman brew requires node_path reason
    while IFS=$'\t' read -r name source command_name; do
        if ! env -u MISE_NODE_VERSION "$MISE_BIN" --cd "$HOME" \
            which "$command_name" >/dev/null 2>&1; then
            echo "[ERROR] $name is unavailable through mise" >&2
            failed=true
        fi
    done < <(mise_tool_rows "$platform")
    while IFS=$'\t' read -r name commands apt dnf pacman brew requires node_path reason; do
        [ -n "$name" ] || continue
        if tool_available "$commands"; then
            continue
        fi
        if ! requirement_met "$requires"; then
            if [ "$node_path" != - ] && [ "$reason" != - ]; then
                echo "[SKIP] $name ($node_path): $reason"
            else
                echo "[SKIP] $name: requires $requires on $platform"
            fi
        else
            echo "[ERROR] $name is unavailable" >&2
            failed=true
        fi
    done < <(system_tool_rows "$platform")
    [ "$failed" = false ]
}

main() {
    local action="${1:-}" platform completions just_version just_spec uv_update
    local -a just_args
    case "$action" in
    plan | install | update | check) ;;
    *)
        echo "Usage: $0 [plan|install|update|check]" >&2
        return 1
        ;;
    esac
    if [ -n "${CORE_TOOLS_OS:-}" ] && [ -z "${DOTFILES_PLATFORM:-}" ]; then
        case "$CORE_TOOLS_OS" in
        Darwin | darwin) export DOTFILES_PLATFORM=darwin ;;
        Linux | linux) export DOTFILES_PLATFORM=linux ;;
        esac
    fi
    if [ -n "${CORE_TOOLS_HAS_SUDO:-}" ] && [ -z "${HAS_SUDO:-}" ]; then
        export HAS_SUDO="$CORE_TOOLS_HAS_SUDO"
    fi
    # Reject an invalid selection before installing mise.
    paths_load || return 1
    if [ ! -x "$MISE_BIN" ]; then
        # A machine provisioned before mise must still plan and converge.
        case "$action" in
        plan)
            printf 'FAIL\ttools\tupdate\tmise is missing\n'
            return 0
            ;;
        install | update)
            disk_preflight_check || return 1
            # shellcheck source=bootstrap.d/07-node.sh
            source "$DOTFILES_DIR/bootstrap.d/07-node.sh"
            MISE_BIN="$MISE_BIN" install_mise || return 1
            ;;
        *)
            echo "[ERROR] mise is unavailable: $MISE_BIN" >&2
            return 1
            ;;
        esac
    fi
    platform="$(tool_platform)" || {
        echo "[ERROR] Unsupported platform" >&2
        return 1
    }
    validate_inventory || return 1
    case "$action" in
    plan) show_plan "$platform" ;;
    install | update)
        disk_preflight_check || return 1
        # A failed uv update must not stop the tools; report it after.
        uv_update=0
        if [ "$action" = update ]; then
            # shellcheck source=bootstrap.d/01-uv.sh
            source "$DOTFILES_DIR/bootstrap.d/01-uv.sh"
            update_uv || uv_update=1
        fi
        if [ "${DOTFILES_RUNNER:-just}" != make ] &&
            path_active cli/utils/just; then
            just_version=$(jq_run -er '.tools[] |
                select(.package == "rust-just") | .channel' "$TOOL_INVENTORY") ||
                return 1
            just_spec=rust-just
            [ "$just_version" = latest ] || just_spec="rust-just==$just_version"
            just_args=()
            [ "$action" != update ] || just_args+=(--upgrade)
            operation_run just "install with uv" install -- \
                uv tool install ${just_args[@]+"${just_args[@]}"} \
                "$just_spec" || return 1
        fi
        log_skipped_tools "$platform"
        run_mise_tools "$action" "$platform" || return 1
        # A failed completion must not stop system tools; report it after.
        completions=0
        write_completions "$platform" || completions=1
        run_system_tools "$platform" || return 1
        [ "$uv_update" -eq 0 ] || return "$uv_update"
        return "$completions"
        ;;
    check) check_tools "$platform" ;;
    esac
}

main "$@"
