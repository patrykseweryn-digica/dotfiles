#!/bin/bash
set -uo pipefail

default_dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTFILES_DIR="${DOTFILES_DIR:-$default_dotfiles_dir}"
AGENT_TOOLS="${AGENT_TOOLS:-${DOTFILES_DIR}/scripts/agent-tools.sh}"
CORE_TOOLS="${CORE_TOOLS:-${DOTFILES_DIR}/scripts/core-tools.sh}"
if [ -z "${GUI_APPS:-}" ]; then
    if [ -x "${DOTFILES_DIR}/scripts/apps.sh" ]; then
        GUI_APPS="${DOTFILES_DIR}/scripts/apps.sh"
    else
        GUI_APPS="${default_dotfiles_dir}/scripts/apps.sh"
    fi
fi
SYNC_AGENTS="${SYNC_AGENTS:-${DOTFILES_DIR}/sync-agents.sh}"
NODE_CHECK="${NODE_CHECK:-${DOTFILES_DIR}/bootstrap.d/07-node.sh}"

# shellcheck source=managed-links.sh
source "${DOTFILES_DIR}/scripts/managed-links.sh"
# shellcheck source=work-identity.sh
source "${DOTFILES_DIR}/scripts/work-identity.sh"
# shellcheck source=disk-cleanup.sh
source "${DOTFILES_DIR}/scripts/disk-cleanup.sh"
# shellcheck source=bootstrap.d/02-zsh.sh
source "${DOTFILES_DIR}/bootstrap.d/02-zsh.sh"

short_home_path() {
    case "$1" in
    "$HOME"/*) printf '%s/%s\n' '~' "${1#"$HOME"/}" ;;
    *) printf '%s\n' "$1" ;;
    esac
}

# Deduplicate newline-separated items, strip control characters, and cap length.
format_plan_list() {
    local raw="$1" limit="${2:-5}"
    local -a items=()
    local item shown="" count=0 idx=0

    while IFS= read -r item; do
        [ -n "$item" ] || continue
        items+=("$item")
    done < <(printf '%s\n' "$raw" | LC_ALL=C tr -d '\000-\011\013-\037\177' |
        LC_ALL=C sort -u)
    count="${#items[@]}"
    [ "$count" -gt 0 ] || return 0
    for item in "${items[@]}"; do
        if [ "$idx" -lt "$limit" ]; then
            shown="${shown:+${shown}, }${item}"
        fi
        idx=$((idx + 1))
    done
    if [ "$count" -gt "$limit" ]; then
        printf '%s (+%d more)\n' "$shown" "$((count - limit))"
    else
        printf '%s\n' "$shown"
    fi
}

validate_plan() {
    local status category action message extra failed=false

    while IFS=$'\t' read -r status category action message extra; do
        if [ -n "${extra:-}" ] || [ -z "$message" ]; then
            echo "[ERROR] Invalid state plan row" >&2
            failed=true
            continue
        fi
        case "$status" in
        PASS | SKIP | WARN | UPDATE | EXPORT | FAIL) ;;
        *)
            echo "[ERROR] Invalid state plan status" >&2
            failed=true
            continue
            ;;
        esac
        case "$action" in
        none | update | export) ;;
        *)
            echo "[ERROR] Invalid state plan action" >&2
            failed=true
            continue
            ;;
        esac
        if { [ "$status" = SKIP ] || [ "$status" = WARN ]; } && [ "$action" != none ]; then
            echo "[ERROR] ${status} cannot request an action" >&2
            failed=true
            continue
        fi
        if [ -z "$category" ]; then
            echo "[ERROR] Invalid state plan content" >&2
            failed=true
            continue
        fi
        printf '%s\t%s\t%s\t%s\n' \
            "$status" "$category" "$action" "$message"
    done

    [ "$failed" = false ]
}

plan_sync() {
    "$SYNC_AGENTS" --quiet state-plan
}

plan_tools() {
    local tmp_dir core_out agent_out core_pid agent_pid core_rc=0 agent_rc=0
    tmp_dir="$(mktemp -d)" || return 1
    core_out="${tmp_dir}/core"
    agent_out="${tmp_dir}/agent"

    "$CORE_TOOLS" plan >"$core_out" &
    core_pid=$!
    "$AGENT_TOOLS" plan >"$agent_out" &
    agent_pid=$!

    wait "$core_pid" || core_rc=$?
    wait "$agent_pid" || agent_rc=$?

    cat "$core_out"
    if [ "$core_rc" -ne 0 ]; then
        rm -rf "$tmp_dir"
        return "$core_rc"
    fi
    cat "$agent_out"
    rm -rf "$tmp_dir"
    return "$agent_rc"
}

plan_links() {
    local rows skipped source target path root link retired
    local broken_managed="" broken_skills="" managed_list="" skills_list=""
    local retired_list=""

    rows="$(managed_link_rows selected)" || return 1
    skipped="$(managed_link_rows skipped)" || return 1
    while IFS='|' read -r source target; do
        [ -n "$target" ] || continue
        if [ ! -L "$target" ] || [ "$(readlink "$target")" != "$source" ]; then
            broken_managed="${broken_managed:+${broken_managed}$'\n'}$(short_home_path "$target")"
        fi
    done <<<"$rows"
    while IFS='|' read -r path target; do
        [ -z "$target" ] || path_skip_row links "$target" "$path"
    done <<<"$skipped"

    # agents/skills owns the shared store; each harness owns its directory.
    local -a skill_roots=()
    if path_active agents/skills; then
        skill_roots=("${HOME}/.agents/skills")
        ! path_active agents/harness/claude-code ||
            skill_roots+=("${HOME}/.claude/skills")
        ! path_active agents/harness/pi ||
            skill_roots+=("${HOME}/.pi/agent/skills")
    fi
    for root in ${skill_roots[@]+"${skill_roots[@]}"}; do
        # Pi links directly to ~/.agents/skills; avoid reporting the same broken entries twice.
        if [ "$root" = "${HOME}/.pi/agent/skills" ] && [ -L "$root" ] &&
            [ "$(readlink "$root")" = "${HOME}/.agents/skills" ]; then
            continue
        fi
        if [ -L "$root" ] && [ ! -e "$root" ]; then
            broken_skills="${broken_skills:+${broken_skills}$'\n'}$(short_home_path "$root")"
            continue
        fi
        [ -d "$root" ] || continue
        for link in "$root"/*; do
            [ -L "$link" ] && [ ! -e "$link" ] || continue
            broken_skills="${broken_skills:+${broken_skills}$'\n'}$(short_home_path "$link")"
        done
    done

    managed_list="$(format_plan_list "$broken_managed")"
    skills_list="$(format_plan_list "$broken_skills")"
    retired="$(retired_link_targets)" || return 1
    while IFS= read -r link; do
        [ -n "$link" ] || continue
        retired_list="${retired_list:+${retired_list}$'\n'}$(short_home_path "$link")"
    done <<<"$retired"
    retired_list="$(format_plan_list "$retired_list")"
    if [ -n "$retired_list" ] && [ -z "$managed_list" ] && [ -z "$skills_list" ]; then
        printf 'UPDATE\tlinks\tupdate\tRetired links to remove: %s\n' "$retired_list"
        return 0
    fi
    if [ -n "$managed_list" ] && [ -n "$skills_list" ]; then
        printf 'FAIL\tlinks\tupdate\tManaged links missing or broken (%s); stale skill links: %s\n' \
            "$managed_list" "$skills_list"
    elif [ -n "$managed_list" ]; then
        printf 'FAIL\tlinks\tupdate\tManaged links are missing or broken: %s\n' \
            "$managed_list"
    elif [ -n "$skills_list" ]; then
        printf 'FAIL\tlinks\tupdate\tStale skill links: %s\n' "$skills_list"
    else
        printf 'PASS\tlinks\tnone\tManaged links match repository intent\n'
    fi
}

# Name each unselected install tree path whose managed links are still
# installed, and the command that selects it again.
plan_groups() {
    local installed path

    installed="$(managed_link_rows installed)" || return 1
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        printf 'SKIP\tgroups\tnone\t%s: installed but not selected; dotfiles do not update it. Run: %s\n' \
            "$path" "$(dotfiles_command enable "$path")"
    done < <(awk '!seen[$0]++' <<<"$installed")
}

# Login shells that skip .zshrc find mise tools through ~/.zprofile.
# Managed auto-zsh blocks in bash startup files stay current or are removed
# once zsh is the default login shell.
plan_shell() {
    local stale_files="" file list=""

    if mise_env_profile_current; then
        printf 'PASS\tshell\tnone\tLogin shells find mise tools\n'
    else
        printf 'UPDATE\tshell\tupdate\t%s\n' \
            'Login shells do not find mise tools; ~/.zprofile needs the dotfiles block'
    fi

    stale_files="$(ssh_auto_zsh_outdated_files)" || return 1
    if [ -z "$stale_files" ]; then
        printf 'PASS\tshell:auto-zsh\tnone\tSSH auto-zsh startup files match repository intent\n'
        return 0
    fi

    while IFS= read -r file; do
        [ -n "$file" ] || continue
        list="${list:+${list}$'\n'}$(short_home_path "$file")"
    done <<<"$stale_files"
    list="$(format_plan_list "$list")"
    if default_shell_is_zsh; then
        printf 'UPDATE\tshell:auto-zsh\tupdate\tUnneeded auto-zsh block to remove: %s\n' \
            "$list"
    else
        printf 'UPDATE\tshell:auto-zsh\tupdate\tOutdated auto-zsh block to update: %s\n' \
            "$list"
    fi
}

plan_node() {
    local status=0 node_err="" reason=""

    if ! path_active dev/runtimes/node; then
        path_skip_row node "Node" dev/runtimes/node
        return 0
    fi
    node_err="$(bash "$NODE_CHECK" check 2>&1 >/dev/null)" || status=$?
    reason="$(sed -n 's/^\[ERROR\] //p' <<<"$node_err" |
        LC_ALL=C tr -d '\000-\011\013-\037\177' | head -n 1)"
    case "$status" in
    0) printf 'PASS\tnode\tnone\tNode matches the local version policy\n' ;;
    2) printf 'UPDATE\tnode\tupdate\t%s\n' \
        "${reason:-Active Node needs the local repository state}" ;;
    *) printf 'FAIL\tnode\tupdate\t%s\n' \
        "${reason:-Node is missing, invalid, or unreadable}" ;;
    esac
}

# Report each selected element node that an unmet machine condition
# (conditions) or an unusable dependency (dependencies) skips, unless a SKIP
# row of the given plan files already names its path as "(<path>): ". The
# tool plans own tool nodes: a sudo-only tool may be installed already.
plan_node_skips() {
    local reported
    reported="$(
        awk -F '\t' '$1 == "SKIP" && match($4, /\([^()]*\): /) {
            print substr($4, RSTART + 1, RLENGTH - 4)
        }' "$@" | jq -R -s 'split("\n") | map(select(length > 0)) | unique'
    )" || return 1
    jq -r --argjson reported "$reported" '
        {condition_unmet: "conditions", dependency_unmet: "dependencies"}
            as $category |
        .nodes[] |
        select(.total_elements == 0 and $category[.state] != null) |
        select((has("tools") or (has("casks") and .admin_command != null)) | not) |
        select(.path as $path | $reported | index($path) | not) |
        "SKIP\t" + $category[.state] + "\tnone\t" + .label + " (" + .path +
            "): " + .reason
    ' <<<"$DOTFILES_RESOLVED_JSON"
}

plan_work_identity() {
    work_identity_plan
}

plan_platform() {
    local os arch
    os="$(uname -s)"
    arch="$(uname -m)"

    case "$os:$arch" in
    Darwin:arm64 | Darwin:x86_64 | Linux:arm64 | Linux:aarch64 | Linux:x86_64)
        printf 'PASS\tplatform\tnone\t%s %s is supported\n' "$os" "$arch"
        ;;
    *)
        printf 'FAIL\tplatform\tupdate\t%s %s is not supported\n' "$os" "$arch"
        ;;
    esac
}

plan_all() {
    local tmp_dir sync_out core_out agent_out apps_out links_out
    local sync_pid core_pid agent_pid apps_pid
    local sync_rc=0 core_rc=0 agent_rc=0 apps_rc=0

    tmp_dir="$(mktemp -d)" || return 1
    sync_out="${tmp_dir}/sync"
    core_out="${tmp_dir}/core"
    agent_out="${tmp_dir}/agent"
    apps_out="${tmp_dir}/apps"
    links_out="${tmp_dir}/links"

    plan_sync >"$sync_out" &
    sync_pid=$!
    "$CORE_TOOLS" plan >"$core_out" &
    core_pid=$!
    "$AGENT_TOOLS" plan >"$agent_out" &
    agent_pid=$!
    "$GUI_APPS" plan >"$apps_out" &
    apps_pid=$!

    wait "$sync_pid" || sync_rc=$?
    wait "$core_pid" || core_rc=$?
    wait "$agent_pid" || agent_rc=$?
    wait "$apps_pid" || apps_rc=$?

    cat "$sync_out"
    if [ "$sync_rc" -ne 0 ]; then
        rm -rf "$tmp_dir"
        return "$sync_rc"
    fi
    cat "$core_out"
    if [ "$core_rc" -ne 0 ]; then
        rm -rf "$tmp_dir"
        return "$core_rc"
    fi
    cat "$agent_out"
    if [ "$agent_rc" -ne 0 ]; then
        rm -rf "$tmp_dir"
        return "$agent_rc"
    fi
    cat "$apps_out"
    if [ "$apps_rc" -ne 0 ]; then
        rm -rf "$tmp_dir"
        return "$apps_rc"
    fi

    if ! plan_links >"$links_out"; then
        rm -rf "$tmp_dir"
        return 1
    fi
    cat "$links_out"
    if ! plan_node_skips "$sync_out" "$core_out" "$agent_out" "$apps_out" "$links_out"; then
        rm -rf "$tmp_dir"
        return 1
    fi
    rm -rf "$tmp_dir"
    plan_groups || return
    plan_work_identity || return
    plan_shell || return
    plan_node || return
    plan_disk_space || return
    plan_platform
}

# Reject an invalid selection before planning any element and share one resolve.
state_plan_resolved_file=""
if ! paths_cache_valid; then
    state_plan_resolved_file="$(mktemp)" || exit 1
    unset DOTFILES_RESOLVED_CACHE_ENV
    export DOTFILES_RESOLVED_JSON_FILE="$state_plan_resolved_file"
    trap 'rm -f "$state_plan_resolved_file" "${state_plan_resolved_file}.states"' EXIT
fi
paths_load || exit 1
groups_export_cache

case "${1:-all}" in
all)
    plan_all 2>/dev/null | validate_plan
    ;;
tools)
    plan_tools 2>/dev/null | validate_plan
    ;;
*)
    echo "Usage: $0 [all|tools]" >&2
    exit 1
    ;;
esac
