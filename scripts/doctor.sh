#!/bin/bash
set -uo pipefail
unset BASH_ENV ENV

default_dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTFILES_DIR="${DOTFILES_DIR:-$default_dotfiles_dir}"
STATE_PLAN="${STATE_PLAN:-${DOTFILES_DIR}/scripts/state-plan.sh}"
# shellcheck source=scripts/groups.sh
source "${default_dotfiles_dir}/scripts/groups.sh"
# shellcheck source=scripts/checkout.sh
source "${default_dotfiles_dir}/scripts/checkout.sh"

# shellcheck source=scripts/cli.sh
source "${default_dotfiles_dir}/scripts/cli.sh"
parse_plan_args status "$@" || exit 1
verbose=false
[ "$DOTFILES_VERBOSE" != 1 ] || verbose=true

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
    local pass_count=0 fail_count=0 warn_count=0 update_count=0 export_count=0 skip_count=0
    local need_update=false need_export=false blocked=false actionable_skip=false
    local runner="${DOTFILES_RUNNER:-just}" details="status --verbose"
    [ "$runner" != make ] || details="status ARGS=--verbose"
    local row suffix=""
    if [ "$DOTFILES_SCOPE" != all ]; then
        suffix=" $DOTFILES_SCOPE"
        details="status $DOTFILES_SCOPE --verbose"
        if [ "$runner" = make ]; then
            suffix=" ARGS=$DOTFILES_SCOPE"
            details="status ARGS='$DOTFILES_SCOPE --verbose'"
        fi
    fi

    output=$(mktemp) || {
        echo "[FAIL] Could not create the state plan file" >&2
        return 1
    }
    if ! "$STATE_PLAN" "$DOTFILES_SCOPE" >"$output" 2>&1; then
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
            if [ "$action" = none ] || [ "$category" = platform ]; then
                blocked=true
            fi
            fail_count=$((fail_count + 1))
            fail_rows+=("$row")
            ;;
        WARN)
            warn_count=$((warn_count + 1))
            warn_rows+=("$row")
            ;;
        EXPORT)
            export_count=$((export_count + 1))
            export_rows+=("$row")
            ;;
        UPDATE)
            update_count=$((update_count + 1))
            update_rows+=("$row")
            ;;
        PASS)
            pass_count=$((pass_count + 1))
            pass_rows+=("$row")
            ;;
        SKIP)
            skip_count=$((skip_count + 1))
            # Keep actionable skips visible even in the short report.
            if [[ "$message" == *[Rr]un:* ]]; then actionable_skip=true; fi
            skip_rows+=("$row")
            ;;
        esac
    done <"$output"
    rm -f "$output"

    # Choose once for both the terminal report and the interactive menu.
    local next=none checkout=clean changes
    if ! changes="$(checkout_changes "$DOTFILES_DIR" 2>/dev/null)"; then
        checkout=unknown
    elif [ -n "$changes" ]; then
        checkout=dirty
    fi
    if [ "$blocked" = true ]; then
        next=resolve
    elif [ "$need_export" = true ] || [ "$need_update" = true ]; then
        if [ "$checkout" != clean ]; then
            next=git
        elif [ "$need_export" = true ]; then
            next="export"
        else
            next=sync
        fi
    elif [ "$actionable_skip" = true ]; then
        next=review
    elif [ "$warn_count" -gt 0 ] || [ "$fail_count" -gt 0 ]; then
        next=inspect
    fi

    local headline color
    if [ "$fail_count" -gt 0 ]; then
        headline="✗ Checks failed"
        color="$COLOR_FAIL"
    elif [ "$export_count" -gt 0 ] || [ "$update_count" -gt 0 ]; then
        headline="! Changes detected"
        color="$COLOR_UPDATE"
    elif [ "$warn_count" -gt 0 ]; then
        headline="! Review warnings"
        color="$COLOR_WARN"
    else
        if [ "$pass_count" -eq 0 ]; then
            headline="No active checks"
        elif [ "$DOTFILES_SCOPE" != all ]; then
            headline="✓ $DOTFILES_SCOPE matches the local repo"
        else
            headline="✓ This machine matches the local repo"
        fi
        color="$COLOR_PASS"
    fi
    # A menu status run keeps stdout for people and sends the same plan to
    # the session through an inherited descriptor. No user-supplied paths.
    local format="${DOTFILES_STATUS_FORMAT:-text}" records_fd=""
    if [ "$format" = records ]; then
        records_fd=1
    elif [[ "$format" =~ ^menu:([3-9]|[1-9][0-9]+)$ ]]; then
        records_fd="${BASH_REMATCH[1]}"
    fi
    if [ -n "$records_fd" ]; then
        printf 'REPORT\t%s\t%s\t%s\t%s\n' "$next" "$checkout" "$SELECTION_MISSING" "$DOTFILES_SELECTION_VALUE" >&"$records_fd" || return 1
    fi
    if [ "$format" != records ]; then
        printf '%s%s%s  ·  offline\n' "$color" "$headline" "$GROUPS_RESET"
    fi

    for row in \
        ${fail_rows[@]+"${fail_rows[@]}"} \
        ${warn_rows[@]+"${warn_rows[@]}"} \
        ${export_rows[@]+"${export_rows[@]}"} \
        ${update_rows[@]+"${update_rows[@]}"} \
        ${pass_rows[@]+"${pass_rows[@]}"} \
        ${skip_rows[@]+"${skip_rows[@]}"}; do
        if [ -n "$records_fd" ]; then
            printf '%s\n' "$row" >&"$records_fd" || return 1
        fi
        [ "$format" != records ] || continue
        IFS=$'\t' read -r status category message <<<"$row"
        if [ "$verbose" = false ]; then
            [ "$status" != PASS ] || continue
            if [[ "$status" = SKIP && "$message" != *[Rr]un:* ]]; then continue; fi
        fi
        print_row "$status" "$category" "$message"
    done
    if [ "$format" = records ]; then
        [ "$fail_count" -eq 0 ]
        return
    fi

    printf '%d passed' "$pass_count"
    if [ "$fail_count" -gt 0 ]; then printf ' · %d failed' "$fail_count"; fi
    if [ "$warn_count" -gt 0 ]; then printf ' · warnings: %d' "$warn_count"; fi
    if [ "$export_count" -gt 0 ]; then printf ' · to export: %d' "$export_count"; fi
    if [ "$update_count" -gt 0 ]; then printf ' · to update: %d' "$update_count"; fi
    printf ' · %d skipped\n' "$skip_count"

    case "$next" in
    resolve) echo "Next: resolve the failures above, then run $runner status$suffix." ;;
    git)
        if [ "$checkout" = unknown ]; then
            echo "Next: git status  ·  Could not inspect the checkout."
        else
            echo "Next: $(checkout_hint)"
        fi
        ;;
    export) echo "Next: $runner export  ·  Review local additions before syncing." ;;
    sync) echo "Next: $runner sync$suffix  ·  Pull and apply the repo configuration." ;;
    review) echo "Review the skipped items above." ;;
    none) echo "No action needed." ;;
    esac
    if [ "$verbose" = false ]; then
        printf '%sDetails: %s %s%s\n' "$COLOR_SKIP" "$runner" "$details" "$GROUPS_RESET"
    fi
    if [ -n "$records_fd" ]; then
        # A partial report must not look like a successful empty check.
        printf 'END\t%d\n' "$((pass_count + fail_count + warn_count + export_count + update_count + skip_count))" >&"$records_fd" || return 1
    fi
    [ "$fail_count" -eq 0 ]
}

init_status_colors
paths_init_shared_cache || exit 1
trap 'paths_cleanup_shared_cache' EXIT
if ! selection_reject_legacy || ! paths_load; then
    echo "[ERROR] Live machine failures detected" >&2
    exit 1
fi
groups_export_cache
run_plan
