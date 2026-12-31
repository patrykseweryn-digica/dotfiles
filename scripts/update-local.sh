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
# shellcheck source=scripts/sync-report.sh
source "${default_dotfiles_dir}/scripts/sync-report.sh"
# shellcheck source=scripts/groups.sh
source "${default_dotfiles_dir}/scripts/groups.sh"
# shellcheck source=scripts/disk-cleanup.sh
source "${default_dotfiles_dir}/scripts/disk-cleanup.sh"

DOTFILES_RUN_START_EPOCH="${DOTFILES_RUN_START_EPOCH:-$(operation_epoch)}"
export DOTFILES_RUN_START_EPOCH
runner="${DOTFILES_RUNNER:-just}"

operation_ui_init

plan_file="$(mktemp)" || exit 1
final_file="$(mktemp)" || {
    rm -f "$plan_file"
    exit 1
}
# Child phases append one row per failed external operation and per concrete change.
DOTFILES_OPERATION_FAILURES="$(mktemp)" || {
    rm -f "$plan_file" "$final_file"
    exit 1
}
DOTFILES_OPERATION_CHANGES="$(mktemp)" || {
    rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES"
    exit 1
}
warnings_file="$(mktemp)" || {
    rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES" "$DOTFILES_OPERATION_CHANGES"
    exit 1
}
not_run_file="$(mktemp)" || {
    rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES" "$DOTFILES_OPERATION_CHANGES" "$warnings_file"
    exit 1
}
phase_out="$(mktemp)" || {
    rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES" "$DOTFILES_OPERATION_CHANGES" "$warnings_file" "$not_run_file"
    exit 1
}
paths_init_shared_cache || {
    rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES" \
        "$DOTFILES_OPERATION_CHANGES" "$warnings_file" "$not_run_file" "$phase_out"
    exit 1
}
DOTFILES_OPERATION_LOG="${DOTFILES_OPERATION_LOG:-$(operation_sync_log_path)}"
export DOTFILES_OPERATION_FAILURES DOTFILES_OPERATION_CHANGES DOTFILES_OPERATION_LOG

cleanup_update_local() {
    operation_ui_clear
    rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES" \
        "$DOTFILES_OPERATION_CHANGES" "$warnings_file" "$not_run_file" "$phase_out"
    paths_cleanup_shared_cache
}
trap cleanup_update_local EXIT

if [ -n "${DOTFILES_REPO_CHANGED:-}" ]; then
    operation_record_change repo "$DOTFILES_REPO_CHANGED"
fi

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
        "$status" "Read the tool output in the log: ${DOTFILES_OPERATION_LOG}"
}

refresh_phase() {
    local label="$1" before phase_started status=0
    shift

    operation_ui_phase "$label" "[REFRESH] $label"
    before="$(failure_count)"
    phase_started=$SECONDS
    "$@" </dev/null >"$phase_out" 2>&1 || status=$?
    process_phase_output "$label" "$status" "$((SECONDS - phase_started))" "$phase_out" "$warnings_file"
    if [ "$status" -eq 0 ]; then
        refreshed=$((refreshed + 1))
        return 0
    fi
    if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
        printf '[ERROR] Failed to refresh %s\n' "$label" >&2
    fi
    failed=$((failed + 1))
    failed_phases+=("$label")
    record_unexplained_failure "$label" refresh "$status" "$before"
    return 1
}

# A phase of an inactive install tree path does not run; print its reason.
skip_phase() {
    local path="$1" label="$2" reason
    reason="$(path_reason "$path" 2>/dev/null || true)"
    operation_log_note "skip ${label} (${path}): ${reason:-not selected}"
    if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
        printf '[SKIP] %s (%s): %s\n' "$label" "$path" "${reason:-not selected}"
    fi
    skipped=$((skipped + 1))
}

# A dependent phase does not run after its prerequisite failed.
not_run_phase() {
    operation_log_note "not run ${1}: ${2}"
    printf '%s: %s\n' "$1" "$2" >>"$not_run_file"
    if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
        printf '[NOT RUN] %s: %s\n' "$1" "$2"
    fi
    not_run=$((not_run + 1))
}

ensure_node_active() {
    if activate_node >/dev/null 2>&1; then
        return 0
    fi
    if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
        echo "[ERROR] Could not activate the installed Node LTS" >&2
    fi
    failed=$((failed + 1))
    failed_phases+=("Node activation")
    operation_record_failure Node activate "Node could not be activated" 1 \
        "Run: ${runner} install"
    return 1
}

applied=0
unchanged=0
failed=0
skipped=0
not_run=0
refreshed=0
remaining=0
failed_phases=()
export DOTFILES_UPDATE_MODE="$mode"
scope="${DOTFILES_SCOPE:-all}"
in_scope() { [ "$scope" = all ] || [ "$scope" = "$1" ]; }

finish_report() {
    print_final_report "$warnings_file" "$not_run_file" \
        "$applied" "$refreshed" "$unchanged" "$skipped" "$not_run" "$failed" "$remaining" \
        ${failed_phases[@]+"${failed_phases[@]}"}
}

# Checked here, after the pull, so a machine with old scripts sees it too.
if ! selection_reject_legacy; then
    failed=1
    operation_record_failure "selection" "read install selection" \
        "DOTFILES_GROUPS is no longer read" 1 \
        "Run: ${runner} configure, then: ${runner} ${mode}"
    finish_report || exit 1
    exit 1
fi

# Reject an invalid selection before any machine change and share one resolve.
if ! paths_load; then
    failed=1
    operation_record_failure "selection" "load install selection" \
        "invalid DOTFILES_SELECTION configuration" 1 \
        "Fix DOTFILES_SELECTION, then run: ${runner} status"
    finish_report || exit 1
    exit 1
fi
groups_export_cache

operation_ui_phase "Planning local state"
phase_started=$SECONDS
plan_status_rc=0
"$STATE_PLAN" "$scope" </dev/null >"$plan_file" 2>"$phase_out" || plan_status_rc=$?
if [ "$plan_status_rc" -ne 0 ]; then
    operation_log_phase "local update plan" "$plan_status_rc" "$((SECONDS - phase_started))" "$phase_out"
    failed=1
    failed_phases+=("local update plan")
    operation_record_failure "local state" "build update plan" \
        "could not build local update plan" "$plan_status_rc" \
        "Run: ${runner} status to see which check failed"
    finish_report || exit 1
    exit 1
fi
log_plan_snapshot PLAN "$plan_file" "$((SECONDS - phase_started))" "$phase_out"

if [ "$verbose" = true ]; then
    operation_ui_clear
    echo "[INFO] Local update plan"
    show_plan PLAN "$plan_file" true
fi

# Unreadable state stops the run. A local addition stops only its own category,
# so that it cannot keep an unrelated repair from this machine.
blocked_fail=false
blocked_rows=()
export_categories=$'\n'
while IFS=$'\t' read -r status category action message; do
    case "$status:$action" in
    EXPORT:export) export_categories+="${category}"$'\n' ;;
    FAIL:none)
        blocked_fail=true
        blocked_rows+=("${category}"$'\t'"${message}")
        ;;
    esac
done <"$plan_file"

if [ "$blocked_fail" = true ]; then
    print_blocked_plan_report "$runner" "${blocked_rows[@]}"
    exit 1
fi

# Return 0 when applying the category could overwrite a local addition.
# MCP and hooks write the same files as the settings. Tool installs never
# touch other tools.
holds_local_additions() {
    case "$1" in
    tools) return 1 ;;
    settings | settings:* | mcp | hooks)
        [[ "$export_categories" != *$'\n'settings* ]] || return 0
        ;;
    esac
    [[ "$export_categories" == *$'\n'"$1"$'\n'* ]]
}

while IFS=$'\t' read -r status category action message; do
    if [ "$action" = update ] && holds_local_additions "$category"; then
        not_run_phase "$category" "local additions must be exported or removed first"
        continue
    fi
    case "$status:$action" in
    EXPORT:export) ;; # The final report names it with the next step.
    PASS:none)
        unchanged=$((unchanged + 1))
        ;;
    SKIP:none)
        skipped=$((skipped + 1))
        operation_log_note "skip ${category}: ${message}"
        if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
            printf '[SKIP] %s: %s\n' "$category" "$message"
        fi
        ;;
    WARN:none)
        operation_log_note "warn ${category}: ${message}"
        record_warning "$warnings_file" "${category}: ${message}"
        if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
            printf '[WARN] %s: %s\n' "$category" "$message"
        fi
        ;;
    UPDATE:update | FAIL:update)
        case "$category" in
        tools | node | skills | plugins | apps)
            # Handled in the dedicated phases below.
            continue
            ;;
        esac
        operation_ui_phase "Applying ${category}" "[APPLY] ${category}"
        before="$(failure_count)"
        phase_started=$SECONDS
        result=0
        apply_category "$category" </dev/null >"$phase_out" 2>&1 || result=$?
        process_phase_output "apply ${category}" "$result" "$((SECONDS - phase_started))" "$phase_out" "$warnings_file"
        if [ "$result" -eq 0 ]; then
            applied=$((applied + 1))
            operation_record_change config "$category"
        else
            if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
                echo "[ERROR] Failed to update ${category}" >&2
            fi
            failed=$((failed + 1))
            failed_phases+=("$category")
            record_unexplained_failure "$category" apply "$result" "$before"
        fi
        ;;
    *)
        if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
            echo "[ERROR] Invalid plan action for ${category}" >&2
        fi
        failed=$((failed + 1))
        failed_phases+=("$category")
        operation_record_failure "$category" plan "invalid plan row" 1 \
            "Report the plan row as a dotfiles bug"
        ;;
    esac
done <"$plan_file"

if [ "$mode" = upgrade ]; then
    node_ready=true
    if in_scope tools; then
        # Core tools detect sudo themselves, as in the status check: sudo -n never
        # prompts, and a forced "no sudo" would skip system tools on every run.
        refresh_phase "core tools" "$CORE_TOOLS" update || true
        if path_active dev/runtimes/node; then
            refresh_phase "Node and agent tools" \
                env DOTFILES_JUST_HANDLED=true "$AGENT_TOOLS" update || true
            # The refresh activates Node only in its own process. Later phases and
            # the final check must use the same runtime and its global CLIs.
            ensure_node_active || node_ready=false
        else
            skip_phase dev/runtimes/node "Node and agent tools"
            node_ready=false
        fi
        if [ "$failed" -eq 0 ] && disk_has_old_versions; then
            refresh_phase "old tool versions" disk_cleanup_old_versions || true
        fi
    fi
    if { [ "$scope" = skills ] && path_active agents/skills; } ||
        { [ "$scope" = settings ] && path_active agents/config/pi-packages; }; then
        ensure_node_active || node_ready=false
    fi
    if in_scope settings; then
        if ! path_active agents/config/pi-packages; then
            skip_phase agents/config/pi-packages "Pi packages"
        elif holds_local_additions settings; then
            not_run_phase "Pi packages" "local additions must be exported or removed first"
        elif [ "$node_ready" = true ]; then
            refresh_phase "Pi packages" "$SYNC_AGENTS" pi-packages-update || true
        else
            not_run_phase "Pi packages" "requires Node, which could not be activated"
        fi
    fi
    if in_scope skills; then
        if ! path_active agents/skills; then
            skip_phase agents/skills "skills"
        elif holds_local_additions skills; then
            not_run_phase "skills" "local additions must be exported or removed first"
        elif [ "$node_ready" = true ]; then
            refresh_phase "skills" "$SYNC_AGENTS" skills-update || true
        else
            not_run_phase "skills" "requires Node, which could not be activated"
        fi
    fi
    if in_scope plugins; then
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
                refresh_phase "plugin versions" "$SYNC_AGENTS" plugins-update || true
            else
                not_run_phase "plugin versions" "requires plugin membership, which failed"
            fi
        fi
    fi
    if in_scope apps; then
        if ! path_active apps; then
            skip_phase apps "apps"
        else
            refresh_phase "apps" "$GUI_APPS" update || true
        fi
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
    ! plan_needs_update skills || holds_local_additions skills || need_skills=true
    ! plan_needs_update plugins || need_plugins=true
    ! plan_needs_update apps || need_apps=true

    if [ "$need_tools" = true ]; then
        refresh_phase "core tools" "$CORE_TOOLS" install || true
    fi
    node_ready=true
    if [ "$node_status" = FAIL ] && path_active dev/runtimes/node; then
        refresh_phase "Node LTS" install_node false || node_ready=false
        node_activated=true
    fi
    if [ "$need_tools" = true ]; then
        refresh_phase "agent tools" \
            env DOTFILES_JUST_HANDLED=true "$AGENT_TOOLS" install || true
        ensure_node_active || node_ready=false
        node_activated=true
    elif { [ "$node_status" = UPDATE ] && path_active dev/runtimes/node; } ||
        { [ "$need_skills" = true ] && path_active agents/skills; }; then
        ensure_node_active || node_ready=false
        node_activated=true
    fi

    if [ "$need_skills" = true ] && path_active agents/skills; then
        if [ "$node_ready" = true ]; then
            refresh_phase "skills" "$SYNC_AGENTS" push-skills || true
        else
            not_run_phase "skills" "requires Node, which could not be activated"
        fi
    fi
    if [ "$need_plugins" = true ] && path_active agents/plugins; then
        refresh_phase "plugin membership" "$SYNC_AGENTS" push-plugins || true
    fi
    if [ "$need_apps" = true ] && path_active apps; then
        refresh_phase "apps" "$GUI_APPS" install || true
    fi
fi

remaining=0
export_rows=()
if [ "$applied" -eq 0 ] && [ "$refreshed" -eq 0 ] && [ "$failed" -eq 0 ] &&
    [ "${node_activated:-false}" = false ]; then
    cp "$plan_file" "$final_file"
    final_status=0
else
    operation_ui_phase "Checking final state"
    before="$(failure_count)"
    phase_started=$SECONDS
    final_status=0
    "$STATE_PLAN" "$scope" </dev/null >"$final_file" 2>"$phase_out" || final_status=$?
    if [ "$final_status" -eq 0 ]; then
        log_plan_snapshot FINAL "$final_file" "$((SECONDS - phase_started))" "$phase_out"
    else
        operation_log_phase "final check" "$final_status" "$((SECONDS - phase_started))" "$phase_out"
    fi
fi

if [ "$final_status" -eq 0 ]; then
    record_converged_plan_changes "$plan_file" "$final_file"
    if [ "$verbose" = true ]; then
        operation_ui_clear
        echo "[INFO] Final local state"
        show_plan FINAL "$final_file" true
    fi
    while IFS=$'\t' read -r status category action message; do
        case "$status" in
        PASS | SKIP | WARN) ;;
        EXPORT) export_rows+=("${category}"$'\t'"${message}") ;;
        *)
            ! holds_local_additions "$category" || continue
            remaining=$((remaining + 1))
            if [ ! -s "$DOTFILES_OPERATION_FAILURES" ]; then
                operation_record_failure "$category" converge \
                    "${message:-unknown cause}" 1 \
                    "Inspect the log and run: ${runner} status"
            fi
            ;;
        esac
    done <"$final_file"
else
    if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
        echo "[ERROR] Could not run final local check" >&2
    fi
    failed=$((failed + 1))
    failed_phases+=("final check")
    record_unexplained_failure "final check" plan "$final_status" "$before"
fi

if [ "$failed" -eq 0 ] && [ "$remaining" -eq 0 ] && [ "${#export_rows[@]}" -gt 0 ]; then
    print_export_report "$runner" "$mode" "${export_rows[@]}"
    exit 1
fi
finish_report
