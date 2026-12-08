#!/bin/bash
set -uo pipefail
unset BASH_ENV ENV

default_dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTFILES_DIR="${DOTFILES_DIR:-$default_dotfiles_dir}"
STATE_PLAN="${STATE_PLAN:-${DOTFILES_DIR}/scripts/state-plan.sh}"
# shellcheck source=scripts/groups.sh
source "${default_dotfiles_dir}/scripts/groups.sh"

verbose=false
[ "${DOTFILES_VERBOSE:-0}" != 1 ] || verbose=true
while [ "$#" -gt 0 ]; do
    case "$1" in
    -v | --verbose)
        verbose=true
        shift
        ;;
    -h | --help)
        echo "Usage: $0 [--verbose|-v]"
        exit 0
        ;;
    *)
        echo "[ERROR] Unknown option: $1" >&2
        echo "Usage: $0 [--verbose|-v]" >&2
        exit 1
        ;;
    esac
done

failed=false
unaligned=false

init_status_colors() {
    groups_colors
    COLOR_PASS="" COLOR_FAIL="" COLOR_WARN="" COLOR_UPDATE="" COLOR_EXPORT="" COLOR_SKIP=""
    [ -n "$GROUPS_BOLD" ] || return 0
    COLOR_PASS=$'\033[32m'
    COLOR_FAIL=$'\033[31m'
    COLOR_WARN=$'\033[33m'
    COLOR_UPDATE=$'\033[33m'
    COLOR_EXPORT=$'\033[36m'
    COLOR_SKIP=$'\033[2m'
}

print_row() {
    local status="$1" category="$2" message="$3" color=""
    case "$status" in
    PASS) color="$COLOR_PASS" ;;
    FAIL) color="$COLOR_FAIL" ;;
    WARN) color="$COLOR_WARN" ;;
    UPDATE) color="$COLOR_UPDATE" ;;
    EXPORT) color="$COLOR_EXPORT" ;;
    SKIP) color="$COLOR_SKIP" ;;
    esac
    if [ -n "$color" ]; then
        printf '%s[%s]%s %s: %s\n' \
            "$color" "$status" "$GROUPS_RESET" "$category" "$message"
    else
        printf '[%s] %s: %s\n' "$status" "$category" "$message"
    fi
}

run_plan() {
    local output status category action message
    local -a fail_rows=() warn_rows=() export_rows=() update_rows=() pass_rows=() skip_rows=()
    local -a tool_pass_rows=()
    local pass_count=0 fail_count=0 warn_count=0 update_count=0 export_count=0 skip_count=0
    local need_update=false need_export=false
    local row

    output=$(mktemp) || {
        echo "[FAIL] Could not create the state plan file" >&2
        return 1
    }
    if ! "$STATE_PLAN" all >"$output" 2>&1; then
        sed -n -E '/^\[(ERROR|WARN|FAIL)\]/p' "$output" | sed -n '1,20p'
        echo "[FAIL] state plan" >&2
        rm -f "$output"
        return 1
    fi

    while IFS=$'\t' read -r status category action message; do
        row="${status}"$'\t'"${category}"$'\t'"${message}"
        case "$action" in
        update) need_update=true ;;
        export) need_export=true ;;
        esac
        case "$status" in
        FAIL)
            failed=true
            fail_count=$((fail_count + 1))
            fail_rows+=("$row")
            ;;
        WARN)
            warn_count=$((warn_count + 1))
            warn_rows+=("$row")
            ;;
        EXPORT)
            unaligned=true
            export_count=$((export_count + 1))
            export_rows+=("$row")
            ;;
        UPDATE)
            unaligned=true
            update_count=$((update_count + 1))
            update_rows+=("$row")
            ;;
        PASS)
            pass_count=$((pass_count + 1))
            if [ "$category" = tools ]; then
                tool_pass_rows+=("$row")
            else
                pass_rows+=("$row")
            fi
            ;;
        SKIP)
            skip_count=$((skip_count + 1))
            skip_rows+=("$row")
            ;;
        esac
    done <"$output"
    rm -f "$output"

    for row in \
        ${fail_rows[@]+"${fail_rows[@]}"} \
        ${warn_rows[@]+"${warn_rows[@]}"} \
        ${export_rows[@]+"${export_rows[@]}"} \
        ${update_rows[@]+"${update_rows[@]}"}; do
        IFS=$'\t' read -r status category message <<<"$row"
        print_row "$status" "$category" "$message"
    done

    for row in ${pass_rows[@]+"${pass_rows[@]}"}; do
        IFS=$'\t' read -r status category message <<<"$row"
        print_row "$status" "$category" "$message"
    done

    if [ "${#tool_pass_rows[@]}" -gt 0 ]; then
        if [ "$verbose" = true ] || [ "${#tool_pass_rows[@]}" -eq 1 ]; then
            for row in "${tool_pass_rows[@]}"; do
                IFS=$'\t' read -r status category message <<<"$row"
                print_row "$status" "$category" "$message"
            done
        else
            print_row PASS tools "${#tool_pass_rows[@]} checks passed"
        fi
    fi

    for row in ${skip_rows[@]+"${skip_rows[@]}"}; do
        IFS=$'\t' read -r status category message <<<"$row"
        print_row "$status" "$category" "$message"
    done

    if [ "$warn_count" -gt 0 ]; then
        printf 'Summary: %d passed, %d failed, %d warn, %d update, %d export, %d skipped\n' \
            "$pass_count" "$fail_count" "$warn_count" "$update_count" "$export_count" "$skip_count"
    else
        printf 'Summary: %d passed, %d failed, %d update, %d export, %d skipped\n' \
            "$pass_count" "$fail_count" "$update_count" "$export_count" "$skip_count"
    fi
    if [ "$need_export" = true ]; then
        echo "Run: ${DOTFILES_RUNNER:-just} export"
    fi
    if [ "$need_update" = true ]; then
        echo "Run: ${DOTFILES_RUNNER:-just} sync"
    fi
}

init_status_colors
resolved_file=""
if ! paths_cache_valid; then
    resolved_file="$(mktemp)" || exit 1
    unset DOTFILES_RESOLVED_CACHE_ENV
    export DOTFILES_RESOLVED_JSON_FILE="$resolved_file"
    trap 'rm -f "$resolved_file" "${resolved_file}.states"' EXIT
fi
if ! paths_load; then
    echo "[ERROR] Live machine failures detected" >&2
    exit 1
fi
groups_export_cache
if ! run_plan || [ "$failed" = true ]; then
    echo "[ERROR] Live machine failures detected" >&2
    exit 1
fi

if [ "$unaligned" = true ]; then
    echo "[INFO] Live machine differs from repository intent"
else
    echo "[INFO] Live machine matches repository intent"
fi
