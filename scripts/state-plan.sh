#!/bin/bash
set -uo pipefail

default_dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTFILES_DIR="${DOTFILES_DIR:-$default_dotfiles_dir}"
AGENT_TOOLS="${AGENT_TOOLS:-${DOTFILES_DIR}/scripts/agent-tools.sh}"
CORE_TOOLS="${CORE_TOOLS:-${DOTFILES_DIR}/scripts/core-tools.sh}"
SYNC_AGENTS="${SYNC_AGENTS:-${DOTFILES_DIR}/sync-agents.sh}"
NODE_CHECK="${NODE_CHECK:-${DOTFILES_DIR}/bootstrap.d/07-node.sh}"

# shellcheck source=managed-links.sh
source "${DOTFILES_DIR}/scripts/managed-links.sh"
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
        PASS | SKIP | UPDATE | EXPORT | FAIL) ;;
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
        if [ "$status" = SKIP ] && [ "$action" != none ]; then
            echo "[ERROR] SKIP cannot request an action" >&2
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

    # Agent runtimes own these skill directories.
    local -a skill_roots=()
    if path_selected agents/skills; then
        skill_roots=(
            "${HOME}/.agents/skills"
            "${HOME}/.claude/skills"
            "${HOME}/.pi/agent/skills"
        )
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
plan_shell() {
    if mise_env_profile_current; then
        printf 'PASS\tshell\tnone\tLogin shells find mise tools\n'
    else
        printf 'UPDATE\tshell\tupdate\t%s\n' \
            'Login shells do not find mise tools; ~/.zprofile needs the dotfiles block'
    fi
}

plan_node() {
    local status=0 node_err="" reason=""

    if ! path_selected dev/runtimes/node; then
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

# Report selected element nodes skipped by an unmet machine condition when no
# tool or current-platform link row already reported them.
plan_conditions() {
    local skipped_links_json
    skipped_links_json="$(
        managed_link_rows skipped | awk -F '|' '$1 != "" { print $1 }' |
            jq -R -s 'split("\n") | map(select(length > 0)) | unique'
    )" || return 1
    jq -r --argjson link_paths "$skipped_links_json" '
        .nodes[] |
        select(.total_elements == 0 and .state == "condition_unmet") |
        select((has("tools") | not) and ((.path as $p | $link_paths | index($p)) == null)) |
        "SKIP\tconditions\tnone\t" + .label + " (" + .path + "): " + .reason
    ' <<<"$DOTFILES_RESOLVED_JSON"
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
    local tmp_dir sync_out core_out agent_out
    local sync_pid core_pid agent_pid
    local sync_rc=0 core_rc=0 agent_rc=0

    tmp_dir="$(mktemp -d)" || return 1
    sync_out="${tmp_dir}/sync"
    core_out="${tmp_dir}/core"
    agent_out="${tmp_dir}/agent"

    plan_sync >"$sync_out" &
    sync_pid=$!
    "$CORE_TOOLS" plan >"$core_out" &
    core_pid=$!
    "$AGENT_TOOLS" plan >"$agent_out" &
    agent_pid=$!

    wait "$sync_pid" || sync_rc=$?
    wait "$core_pid" || core_rc=$?
    wait "$agent_pid" || agent_rc=$?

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
    rm -rf "$tmp_dir"
    if [ "$agent_rc" -ne 0 ]; then
        return "$agent_rc"
    fi

    plan_links || return
    plan_conditions || return
    plan_groups || return
    plan_shell || return
    plan_node || return
    plan_platform
}

# Reject an invalid selection before planning any element and share one resolve.
state_plan_resolved_file=""
if ! paths_cache_valid; then
    state_plan_resolved_file="$(mktemp)" || exit 1
    export DOTFILES_RESOLVED_JSON_FILE="$state_plan_resolved_file"
    trap 'rm -f "$state_plan_resolved_file"' EXIT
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
