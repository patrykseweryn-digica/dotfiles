#!/bin/bash
set -uo pipefail

default_dotfiles_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTFILES_DIR="${DOTFILES_DIR:-$default_dotfiles_dir}"
STATE_PLAN="${STATE_PLAN:-${DOTFILES_DIR}/scripts/state-plan.sh}"
SYNC_AGENTS="${SYNC_AGENTS:-${DOTFILES_DIR}/sync-agents.sh}"
INSTALL_SCRIPT="${INSTALL_SCRIPT:-${DOTFILES_DIR}/install.sh}"
AGENT_TOOLS="${AGENT_TOOLS:-${DOTFILES_DIR}/scripts/agent-tools.sh}"
CORE_TOOLS="${CORE_TOOLS:-${DOTFILES_DIR}/scripts/core-tools.sh}"
if [ -z "${GUI_APPS:-}" ]; then
    if [ -x "${DOTFILES_DIR}/scripts/apps.sh" ]; then
        GUI_APPS="${DOTFILES_DIR}/scripts/apps.sh"
    else
        GUI_APPS="${default_dotfiles_dir}/scripts/apps.sh"
    fi
fi

mode=sync
verbose=false
[ "${DOTFILES_VERBOSE:-0}" != 1 ] || verbose=true

while [ "$#" -gt 0 ]; do
    case "$1" in
    --mode)
        [ "$#" -ge 2 ] || {
            echo "Usage: $0 [--mode sync|upgrade] [--verbose]" >&2
            exit 1
        }
        mode="$2"
        shift
        ;;
    --upgrade) mode=upgrade ;;
    -v | --verbose) verbose=true ;;
    *)
        echo "Usage: $0 [--mode sync|upgrade] [--verbose]" >&2
        exit 1
        ;;
    esac
    shift
done

case "$mode" in
sync | upgrade) ;;
*)
    echo "[ERROR] Unknown update mode: $mode" >&2
    exit 1
    ;;
esac

export DOTFILES_VERBOSE
[ "$verbose" = true ] && DOTFILES_VERBOSE=1 || DOTFILES_VERBOSE=0

# shellcheck source=/dev/null
source "$INSTALL_SCRIPT"
# shellcheck source=scripts/operation.sh
source "${default_dotfiles_dir}/scripts/operation.sh"
# shellcheck source=scripts/groups.sh
source "${default_dotfiles_dir}/scripts/groups.sh"
# shellcheck source=scripts/disk-cleanup.sh
source "${default_dotfiles_dir}/scripts/disk-cleanup.sh"

plan_file="$(mktemp)" || exit 1
final_file="$(mktemp)" || {
    rm -f "$plan_file"
    exit 1
}
# Child phases append one row per failed external operation.
DOTFILES_OPERATION_FAILURES="$(mktemp)" || {
    rm -f "$plan_file" "$final_file"
    exit 1
}
resolved_file=""
if ! paths_cache_valid; then
    resolved_file="$(mktemp)" || {
        rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES"
        exit 1
    }
    unset DOTFILES_RESOLVED_CACHE_ENV
    export DOTFILES_RESOLVED_JSON_FILE="$resolved_file"
fi
DOTFILES_OPERATION_LOG="${DOTFILES_OPERATION_LOG:-$(operation_sync_log_path)}"
export DOTFILES_OPERATION_FAILURES DOTFILES_OPERATION_LOG
trap 'rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES" ${resolved_file:+"$resolved_file" "${resolved_file}.states"}' EXIT

show_plan() {
    local label="$1" file="$2" show_all="${3:-false}"
    local status category action message

    while IFS=$'\t' read -r status category action message; do
        if [ "$show_all" = true ] ||
            { [ "$status" != PASS ] && [ "$status" != SKIP ]; }; then
            printf '[%s] [%s] %s: %s\n' \
                "$label" "$status" "$category" "$message"
        fi
    done <"$file"
}

apply_category() {
    local category="$1"

    case "$category" in
    settings:*)
        "$SYNC_AGENTS" settings-install "${category#settings:}"
        ;;
    mcp)
        "$SYNC_AGENTS" push-mcp
        ;;
    links)
        update_managed_links
        ;;
    work)
        work_identity_apply_all
        ;;
    shell)
        configure_mise_env_profile
        ;;
    shell:auto-zsh)
        configure_ssh_auto_zsh
        ;;
    hooks)
        configure_herdr_hook
        ;;
    *)
        return 2
        ;;
    esac
}

plan_status() {
    awk -F '\t' -v category="$1" '
        $2 == category {
            if ($1 != "SKIP") { print $1; found = 1; exit }
            if (!seen_skip) { skip = $1; seen_skip = 1 }
        }
        END { if (!found && seen_skip) print skip }
    ' "$plan_file"
}

plan_needs_update() {
    awk -F '\t' -v category="$1" \
        '$2 == category && ($1 == "UPDATE" || $1 == "FAIL") && $3 == "update" { found = 1; exit }
         END { exit(found ? 0 : 1) }' "$plan_file"
}

failure_count() {
    wc -l <"$DOTFILES_OPERATION_FAILURES" | tr -d ' '
}

# Record a failure that no external operation explained.
record_unexplained_failure() {
    local element="$1" operation="$2" status="$3" before="$4"
    [ "$(failure_count)" -eq "$before" ] || return 0
    operation_record_failure "$element" "$operation" "unknown cause" \
        "$status" "Read the output above and the log: ${DOTFILES_OPERATION_LOG}"
}

refresh_phase() {
    local label="$1" before status=0
    shift

    echo "[REFRESH] $label"
    before="$(failure_count)"
    "$@" || status=$?
    if [ "$status" -eq 0 ]; then
        refreshed=$((refreshed + 1))
        return 0
    fi
    echo "[ERROR] Failed to refresh $label" >&2
    failed=$((failed + 1))
    failed_phases+=("$label")
    record_unexplained_failure "$label" refresh "$status" "$before"
    return 1
}

# A phase of an inactive install tree path does not run; print its reason.
skip_phase() {
    local path="$1" label="$2" reason
    reason="$(path_reason "$path" 2>/dev/null || true)"
    echo "[SKIP] ${label} (${path}): ${reason:-not selected}"
    skipped=$((skipped + 1))
}

# A dependent phase does not run after its prerequisite failed.
not_run_phase() {
    echo "[NOT RUN] $1: $2"
    not_run=$((not_run + 1))
}

ensure_node_active() {
    if activate_node >/dev/null; then
        return 0
    fi
    echo "[ERROR] Could not activate the installed Node LTS" >&2
    failed=$((failed + 1))
    failed_phases+=("Node activation")
    operation_record_failure Node activate "Node could not be activated" 1 \
        "Run: ${DOTFILES_RUNNER:-just} install"
    return 1
}

# Reject an invalid selection before any machine change and share one resolve.
if ! paths_load; then
    echo "[RESULT] FAIL"
    exit 1
fi
groups_export_cache

if ! "$STATE_PLAN" all >"$plan_file"; then
    echo "[ERROR] Could not build local update plan" >&2
    echo "Run: ${DOTFILES_RUNNER:-just} status to see which check failed" >&2
    echo "[RESULT] FAIL"
    exit 1
fi

if [ "$verbose" = true ]; then
    echo "[INFO] Local update plan"
    show_plan PLAN "$plan_file" true
else
    show_plan PLAN "$plan_file" false
fi

# Stop before changes if the plan cannot authorize them.
blocked_export=false
blocked_fail=false
while IFS=$'\t' read -r status category action message; do
    case "$status:$action" in
    EXPORT:export) blocked_export=true ;;
    FAIL:none) blocked_fail=true ;;
    *) continue ;;
    esac
    echo "[BLOCKED] ${category}: ${message}"
done <"$plan_file"
if [ "$blocked_fail" = true ]; then
    echo "Fix the reported local state, then run: ${DOTFILES_RUNNER:-just} status"
    echo "[RESULT] FAIL"
    exit 1
fi
if [ "$blocked_export" = true ]; then
    echo "Run: ${DOTFILES_RUNNER:-just} export to keep the additions, or remove them; then run: ${DOTFILES_RUNNER:-just} sync"
    echo "[RESULT] EXPORT"
    exit 1
fi

applied=0
unchanged=0
failed=0
skipped=0
not_run=0
refreshed=0
failed_phases=()
cleanup_done=false

has_pending_work=false
if [ "$mode" = upgrade ] || awk -F '\t' \
    '($1 == "UPDATE" || $1 == "FAIL") && $3 == "update" { found = 1; exit }
     END { exit(found ? 0 : 1) }' "$plan_file"; then
    has_pending_work=true
fi

# When fast sync has no pending installs, let old-version cleanup reclaim space first.
if [ "$has_pending_work" = false ] && disk_has_old_versions; then
    refresh_phase "old tool versions" disk_cleanup_old_versions
    cleanup_done=true
fi

# Verify free space on target filesystems before starting installs or upgrades.
if ! disk_preflight_check; then
    failed=$((failed + 1))
    failed_phases+=("disk space preflight")
    printf '[SUMMARY] applied=%s refreshed=%s unchanged=%s skipped=%s not_run=%s failed=%s remaining=%s\n' \
        "$applied" "$refreshed" "$unchanged" "$skipped" "$not_run" "$failed" 0
    printf '[FAILED] phases:'
    printf ' %s;' "${failed_phases[@]}"
    printf '\n'
    while IFS=$'\t' read -r element operation cause status next; do
        printf '[PROBLEM] %s: %s - %s (exit %s). Next: %s\n' \
            "$element" "$operation" "$cause" "$status" "$next"
    done <"$DOTFILES_OPERATION_FAILURES"
    if [ -s "$DOTFILES_OPERATION_FAILURES" ]; then
        echo "[LOG] ${DOTFILES_OPERATION_LOG}"
    fi
    echo "[RESULT] FAIL"
    exit 1
fi
export DOTFILES_DISK_CHECKED=1

while IFS=$'\t' read -r status category action message; do
    case "$status:$action" in
    PASS:none)
        unchanged=$((unchanged + 1))
        ;;
    SKIP:none)
        skipped=$((skipped + 1))
        echo "[SKIP] ${category}: ${message}"
        ;;
    WARN:none)
        echo "[WARN] ${category}: ${message}"
        ;;
    UPDATE:update | FAIL:update)
        case "$category" in
        tools | node | skills | plugins | apps)
            # Handled in the dedicated phases below.
            continue
            ;;
        esac
        echo "[APPLY] ${category}"
        before="$(failure_count)"
        result=0
        apply_category "$category" || result=$?
        if [ "$result" -eq 0 ]; then
            applied=$((applied + 1))
        else
            echo "[ERROR] Failed to update ${category}" >&2
            failed=$((failed + 1))
            record_unexplained_failure "$category" apply "$result" "$before"
        fi
        ;;
    *)
        echo "[ERROR] Invalid plan action for ${category}" >&2
        failed=$((failed + 1))
        operation_record_failure "$category" plan "invalid plan row" 1 \
            "Report the plan row as a dotfiles bug"
        ;;
    esac
done <"$plan_file"

if [ "$mode" = upgrade ]; then
    # Core tools detect sudo themselves, as in the status check: sudo -n never
    # prompts, and a forced "no sudo" would skip system tools on every run.
    refresh_phase "core tools" "$CORE_TOOLS" update
    node_ready=true
    if path_active dev/runtimes/node; then
        refresh_phase "Node and agent tools" \
            env DOTFILES_JUST_HANDLED=true "$AGENT_TOOLS" update
        # The refresh activates Node only in its own process. Later phases and
        # the final check must use the same runtime and its global CLIs.
        ensure_node_active || node_ready=false
    else
        skip_phase dev/runtimes/node "Node and agent tools"
        node_ready=false
    fi

    if disk_has_old_versions; then
        refresh_phase "old tool versions" disk_cleanup_old_versions
        cleanup_done=true
    fi

    if ! path_active agents/config/pi-packages; then
        skip_phase agents/config/pi-packages "Pi packages"
    elif [ "$node_ready" = true ]; then
        refresh_phase "Pi packages" "$SYNC_AGENTS" pi-packages-update
    else
        not_run_phase "Pi packages" "requires Node, which could not be activated"
    fi

    if ! path_active agents/skills; then
        skip_phase agents/skills "skills"
    elif [ "$node_ready" = true ]; then
        refresh_phase "skills" "$SYNC_AGENTS" skills-update
    else
        not_run_phase "skills" "requires Node, which could not be activated"
    fi

    if ! path_active agents/plugins; then
        skip_phase agents/plugins "plugin membership"
        skip_phase agents/plugins "plugin versions"
    else
        membership_ok=true
        plugins_status="$(plan_status plugins)"
        if [ "$plugins_status" = UPDATE ] || [ "$plugins_status" = FAIL ]; then
            refresh_phase "plugin membership" "$SYNC_AGENTS" push-plugins ||
                membership_ok=false
        fi
        if [ "$membership_ok" = true ]; then
            refresh_phase "plugin versions" "$SYNC_AGENTS" plugins-update
        else
            not_run_phase "plugin versions" "requires plugin membership, which failed"
        fi
    fi

    if ! path_active apps; then
        skip_phase apps "apps"
    else
        refresh_phase "apps" "$GUI_APPS" update
    fi
else
    # Fast sync mode: converge only missing or drifted repository items.
    need_tools=false
    node_status="$(plan_status node)"
    need_skills=false
    need_plugins=false
    need_apps=false
    node_activated=false
    ! plan_needs_update tools || need_tools=true
    ! plan_needs_update skills || need_skills=true
    ! plan_needs_update plugins || need_plugins=true
    ! plan_needs_update apps || need_apps=true

    if [ "$need_tools" = true ]; then
        refresh_phase "core tools" "$CORE_TOOLS" install
    fi
    node_ready=true
    if [ "$node_status" = FAIL ] && path_active dev/runtimes/node; then
        refresh_phase "Node LTS" install_node false || node_ready=false
        node_activated=true
    fi
    if [ "$need_tools" = true ]; then
        refresh_phase "agent tools" \
            env DOTFILES_JUST_HANDLED=true "$AGENT_TOOLS" install
        ensure_node_active || node_ready=false
        node_activated=true
    elif { [ "$node_status" = UPDATE ] && path_active dev/runtimes/node; } ||
        { [ "$need_skills" = true ] && path_active agents/skills; }; then
        ensure_node_active || node_ready=false
        node_activated=true
    fi

    if [ "$need_skills" = true ] && path_active agents/skills; then
        if [ "$node_ready" = true ]; then
            refresh_phase "skills" "$SYNC_AGENTS" push-skills
        else
            not_run_phase "skills" "requires Node, which could not be activated"
        fi
    fi
    if [ "$need_plugins" = true ] && path_active agents/plugins; then
        refresh_phase "plugin membership" "$SYNC_AGENTS" push-plugins
    fi
    if [ "$need_apps" = true ] && path_active apps; then
        refresh_phase "apps" "$GUI_APPS" install
    fi
    if [ "$cleanup_done" = false ] && disk_has_old_versions; then
        refresh_phase "old tool versions" disk_cleanup_old_versions
        cleanup_done=true
    fi
fi

remaining=0
if [ "$applied" -eq 0 ] && [ "$refreshed" -eq 0 ] && [ "$failed" -eq 0 ] &&
    [ "${node_activated:-false}" = false ]; then
    cp "$plan_file" "$final_file"
    final_status=0
else
    before="$(failure_count)"
    final_status=0
    "$STATE_PLAN" all >"$final_file" || final_status=$?
fi

if [ "$final_status" -eq 0 ]; then
    if [ "$verbose" = true ]; then
        echo "[INFO] Final local state"
        show_plan FINAL "$final_file" true
    else
        show_plan FINAL "$final_file" false
    fi
    while IFS=$'\t' read -r status category action message; do
        case "$status" in
        PASS | SKIP | WARN) ;;
        *) remaining=$((remaining + 1)) ;;
        esac
    done <"$final_file"
else
    echo "[ERROR] Could not run final local check" >&2
    failed=$((failed + 1))
    failed_phases+=("final check")
    record_unexplained_failure "final check" plan "$final_status" "$before"
fi

printf '[SUMMARY] applied=%s refreshed=%s unchanged=%s skipped=%s not_run=%s failed=%s remaining=%s\n' \
    "$applied" "$refreshed" "$unchanged" "$skipped" "$not_run" "$failed" \
    "$remaining"
if [ "${#failed_phases[@]}" -gt 0 ]; then
    printf '[FAILED] phases:'
    printf ' %s;' "${failed_phases[@]}"
    printf '\n'
fi
while IFS=$'\t' read -r element operation cause status next; do
    printf '[PROBLEM] %s: %s - %s (exit %s). Next: %s\n' \
        "$element" "$operation" "$cause" "$status" "$next"
done <"$DOTFILES_OPERATION_FAILURES"
if [ -s "$DOTFILES_OPERATION_FAILURES" ]; then
    echo "[LOG] ${DOTFILES_OPERATION_LOG}"
fi

if [ "$failed" -ne 0 ] || [ "$remaining" -ne 0 ]; then
    echo "[RESULT] FAIL"
    exit 1
fi

echo "[RESULT] PASS"
