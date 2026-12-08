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
resolved_file=""
if ! paths_cache_valid; then
    resolved_file="$(mktemp)" || {
        rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES" \
            "$DOTFILES_OPERATION_CHANGES" "$warnings_file" "$not_run_file" "$phase_out"
        exit 1
    }
    unset DOTFILES_RESOLVED_CACHE_ENV
    export DOTFILES_RESOLVED_JSON_FILE="$resolved_file"
fi
DOTFILES_OPERATION_LOG="${DOTFILES_OPERATION_LOG:-$(operation_sync_log_path)}"
export DOTFILES_OPERATION_FAILURES DOTFILES_OPERATION_CHANGES DOTFILES_OPERATION_LOG

cleanup_update_local() {
    operation_ui_clear
    rm -f "$plan_file" "$final_file" "$DOTFILES_OPERATION_FAILURES" \
        "$DOTFILES_OPERATION_CHANGES" "$warnings_file" "$not_run_file" "$phase_out" \
        ${resolved_file:+"$resolved_file" "${resolved_file}.states"}
}
trap cleanup_update_local EXIT

if [ -n "${DOTFILES_REPO_CHANGED:-}" ]; then
    operation_record_change repo "$DOTFILES_REPO_CHANGED"
fi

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

log_plan_snapshot() {
    local label="$1" file="$2" duration="$3"
    show_plan "$label" "$file" true >"$phase_out"
    operation_log_phase "$label" 0 "$duration" "$phase_out"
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

record_warning() {
    local text="$1"
    [ -n "$text" ] || return 0
    if ! grep -Fxq -- "$text" "$warnings_file" 2>/dev/null; then
        printf '%s\n' "$text" >>"$warnings_file"
    fi
}

# Record a failure that no external operation explained.
record_unexplained_failure() {
    local element="$1" operation="$2" status="$3" before="$4"
    [ "$(failure_count)" -eq "$before" ] || return 0
    operation_record_failure "$element" "$operation" "unknown cause" \
        "$status" "Read the tool output in the log: ${DOTFILES_OPERATION_LOG}"
}

# Log cleaned phase output and extract structured warnings, cleanup items, and
# non-TTY lines without letting installers hijack the terminal.
process_phase_output() {
    local phase_label="$1" status="$2" duration="$3" output_file="$4"
    local cleaned_file line in_error_block=false

    cleaned_file="$(mktemp)" || {
        operation_log_phase "$phase_label" "$status" "$duration" "$output_file"
        return 0
    }
    if [ -s "$output_file" ]; then
        operation_clean_output "$output_file" >"$cleaned_file" 2>/dev/null || : >"$cleaned_file"
    else
        : >"$cleaned_file"
    fi
    operation_log_phase "$phase_label" "$status" "$duration" "$cleaned_file"

    while IFS= read -r line; do
        case "$line" in
        "[CLEANUP] Removed old "*)
            operation_record_change cleanup "${line#"[CLEANUP] Removed old "}"
            if [ "$verbose" = true ] || [ "${OPERATION_UI_TTY:-false}" != true ]; then
                printf '%s\n' "$line"
            fi
            in_error_block=false
            ;;
        "[WARN] Kept old "*)
            # Already recorded in DOTFILES_OPERATION_FAILURES with version, process/obstacle, and next step.
            if [ "$verbose" = true ]; then
                printf '%s\n' "$line"
            fi
            in_error_block=false
            ;;
        "[WARN] "*)
            record_warning "${line#"[WARN] "}"
            if [ "$verbose" = true ] || [ "${OPERATION_UI_TTY:-false}" != true ]; then
                printf '%s\n' "$line"
            fi
            in_error_block=false
            ;;
        "[SKIP] "*)
            if [ "$verbose" = true ] || [ "${OPERATION_UI_TTY:-false}" != true ]; then
                printf '%s\n' "$line"
            fi
            in_error_block=false
            ;;
        "[ERROR] "*)
            in_error_block=true
            if [ "$verbose" = true ] ||
                { [ "${OPERATION_UI_TTY:-false}" != true ] && [ "$status" -ne 0 ]; }; then
                printf '%s\n' "$line" >&2
            fi
            ;;
        "  cause: "* | "  exit: "* | "  tool output:" | "    | "* | "  next: "* | "  log: "*)
            if [ "$in_error_block" = true ] &&
                { [ "$verbose" = true ] ||
                    { [ "${OPERATION_UI_TTY:-false}" != true ] && [ "$status" -ne 0 ]; }; }; then
                printf '%s\n' "$line" >&2
            fi
            ;;
        *)
            in_error_block=false
            if [ "$verbose" = true ] && [ -n "$line" ]; then
                printf '%s\n' "$line"
            fi
            ;;
        esac
    done <"$cleaned_file"

    rm -f "$cleaned_file"
}

refresh_phase() {
    local label="$1" before phase_started status=0
    shift

    operation_ui_phase "$label" "[REFRESH] $label"
    before="$(failure_count)"
    phase_started=$SECONDS
    "$@" </dev/null >"$phase_out" 2>&1 || status=$?
    process_phase_output "$label" "$status" "$((SECONDS - phase_started))" "$phase_out"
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

# Record fallback changes for categories that converged from UPDATE/FAIL to PASS
# when a stubbed phase did not record fine-grained items itself.
record_converged_plan_changes() {
    local status category action message group item
    [ -s "$plan_file" ] && [ -s "$final_file" ] || return 0
    while IFS=$'\t' read -r status category action message; do
        case "$status:$action" in
        UPDATE:update | FAIL:update) ;;
        *) continue ;;
        esac
        case "$category" in
        tools) group=tools item="tools" ;;
        node) group=tools item="Node LTS" ;;
        skills) group=skills item="skills" ;;
        plugins) group=plugins item="plugins" ;;
        apps) group=apps item="apps" ;;
        *) continue ;;
        esac
        if awk -F '\t' -v cat="$category" '
            $2 == cat && $1 != "PASS" && $1 != "SKIP" { bad = 1; exit }
            $2 == cat && $1 == "PASS" { seen = 1 }
            END { exit((seen && !bad) ? 0 : 1) }
        ' "$final_file"; then
            if ! awk -F '\t' -v g="$group" '$1 == g { found = 1; exit } END { exit(found ? 0 : 1) }' \
                "$DOTFILES_OPERATION_CHANGES"; then
                operation_record_change "$group" "$item"
            fi
        fi
    done <"$plan_file"
}

render_changes_summary() {
    local rows group body
    [ -s "$DOTFILES_OPERATION_CHANGES" ] || return 0
    rows="$(awk -F '\t' '
        BEGIN {
            order[1] = "repo"
            order[2] = "config"
            order[3] = "tools"
            order[4] = "skills"
            order[5] = "plugins"
            order[6] = "pi-packages"
            order[7] = "apps"
            order[8] = "cleanup"
            order_count = 8
            cap = 8
        }
        NF >= 2 && $1 != "" && $2 != "" {
            g = $1
            item = $2
            key = g SUBSEP item
            if (seen[key]++) next
            if (!(g in gcount)) {
                known = 0
                for (i = 1; i <= order_count; i++) {
                    if (order[i] == g) { known = 1; break }
                }
                if (!known) order[++order_count] = g
            }
            c = ++gcount[g]
            items[g, c] = item
        }
        END {
            for (i = 1; i <= order_count; i++) {
                g = order[i]
                c = gcount[g]
                if (!c) continue
                limit = (c > cap) ? cap : c
                list = items[g, 1]
                for (j = 2; j <= limit; j++) {
                    list = list ", " items[g, j]
                }
                if (c > cap) {
                    list = list " (+" (c - cap) " more; see log)"
                    printf "%s (%d)\t%s\n", g, c, list
                } else {
                    printf "%s\t%s\n", g, list
                }
            }
        }
    ' "$DOTFILES_OPERATION_CHANGES")"
    [ -n "$rows" ] || return 0
    operation_wrap_print "[CHANGES]" "${OP_BOLD}${OP_CYAN}[CHANGES]${OP_RESET}" ""
    while IFS=$'\t' read -r group body; do
        [ -n "$group" ] || continue
        operation_wrap_print "  ${group}: " "  ${OP_BOLD}${group}:${OP_RESET} " "$body" "    "
    done <<<"$rows"
}

print_final_report() {
    local elapsed dur log_disp element operation cause status next
    local warn_line nr_line phases_text="" phase_name has_changes=false

    elapsed="$(operation_elapsed_seconds "$DOTFILES_RUN_START_EPOCH")"
    dur="$(operation_format_duration "$elapsed")"
    operation_ui_clear

    [ ! -s "$DOTFILES_OPERATION_CHANGES" ] || has_changes=true

    operation_log_note "summary applied=${applied} refreshed=${refreshed} unchanged=${unchanged} skipped=${skipped} not_run=${not_run} failed=${failed} remaining=${remaining} elapsed=${dur}"

    if [ "$failed" -eq 0 ] && [ "$remaining" -eq 0 ] &&
        [ "$has_changes" = false ] && [ ! -s "$DOTFILES_OPERATION_FAILURES" ] &&
        [ ! -s "$warnings_file" ] && [ ! -s "$not_run_file" ] &&
        [ "$verbose" = false ]; then
        operation_log_note "result PASS (no changes, elapsed ${dur})"
        operation_wrap_print "[RESULT] PASS " \
            "${OP_BOLD}${OP_GREEN}[RESULT] PASS${OP_RESET} " \
            "- no changes (${dur})"
        return 0
    fi

    if [ "$has_changes" = true ]; then
        render_changes_summary
    fi

    if [ -s "$warnings_file" ] && [ "${OPERATION_UI_TTY:-false}" = true ]; then
        while IFS= read -r warn_line; do
            [ -n "$warn_line" ] || continue
            operation_wrap_print "[WARN] " "${OP_YELLOW}[WARN]${OP_RESET} " "$warn_line" "  "
        done <"$warnings_file"
    fi

    if [ -s "$not_run_file" ] && [ "${OPERATION_UI_TTY:-false}" = true ]; then
        while IFS= read -r nr_line; do
            [ -n "$nr_line" ] || continue
            operation_wrap_print "[NOT RUN] " "${OP_YELLOW}[NOT RUN]${OP_RESET} " "$nr_line" "  "
        done <"$not_run_file"
    fi

    if [ "$verbose" = true ]; then
        operation_wrap_print "[SUMMARY] " "${OP_DIM}[SUMMARY]${OP_RESET} " \
            "applied=${applied} refreshed=${refreshed} unchanged=${unchanged} skipped=${skipped} not_run=${not_run} failed=${failed} remaining=${remaining} elapsed=${dur}" "  "
    fi

    if [ "${#failed_phases[@]}" -gt 0 ]; then
        for phase_name in "${failed_phases[@]}"; do
            phases_text="${phases_text} ${phase_name};"
        done
        operation_wrap_print "[FAILED] phases: " \
            "${OP_RED}[FAILED]${OP_RESET} phases: " "${phases_text# }" "  "
    fi

    while IFS=$'\t' read -r element operation cause status next; do
        [ -n "$element" ] || continue
        operation_wrap_print "[PROBLEM] " "${OP_RED}[PROBLEM]${OP_RESET} " \
            "${element}: ${operation} - ${cause} (exit ${status})" "  "
        operation_wrap_print "  Next: " "  ${OP_DIM}Next:${OP_RESET} " "$next" "    "
    done <"$DOTFILES_OPERATION_FAILURES"

    if [ -s "$DOTFILES_OPERATION_FAILURES" ]; then
        log_disp="$(operation_display_log_path "$DOTFILES_OPERATION_LOG")"
        operation_wrap_print "[LOG] " "${OP_DIM}[LOG]${OP_RESET} " "$log_disp" "  "
    fi

    if [ "$failed" -ne 0 ] || [ "$remaining" -ne 0 ]; then
        operation_log_note "result FAIL (elapsed ${dur})"
        operation_wrap_print "[RESULT] FAIL " \
            "${OP_BOLD}${OP_RED}[RESULT] FAIL${OP_RESET} " "(${dur})"
        return 1
    fi

    operation_log_note "result PASS (elapsed ${dur})"
    if [ "$has_changes" = false ]; then
        operation_wrap_print "[RESULT] PASS " \
            "${OP_BOLD}${OP_GREEN}[RESULT] PASS${OP_RESET} " \
            "- no changes (${dur})"
    else
        operation_wrap_print "[RESULT] PASS " \
            "${OP_BOLD}${OP_GREEN}[RESULT] PASS${OP_RESET} " "(${dur})"
    fi
    return 0
}

applied=0
unchanged=0
failed=0
skipped=0
not_run=0
refreshed=0
remaining=0
failed_phases=()
cleanup_done=false

# Reject an invalid selection before any machine change and share one resolve.
if ! paths_load; then
    failed=1
    operation_record_failure "selection" "load install selection" \
        "invalid DOTFILES_SELECTION configuration" 1 \
        "Fix DOTFILES_SELECTION, then run: ${runner} status"
    print_final_report || exit 1
    exit 1
fi
groups_export_cache

operation_ui_phase "Planning local state"
phase_started=$SECONDS
plan_status_rc=0
"$STATE_PLAN" all </dev/null >"$plan_file" 2>"$phase_out" || plan_status_rc=$?
if [ "$plan_status_rc" -ne 0 ]; then
    operation_log_phase "local update plan" "$plan_status_rc" "$((SECONDS - phase_started))" "$phase_out"
    failed=1
    failed_phases+=("local update plan")
    operation_record_failure "local state" "build update plan" \
        "could not build local update plan" "$plan_status_rc" \
        "Run: ${runner} status to see which check failed"
    print_final_report || exit 1
    exit 1
fi
log_plan_snapshot PLAN "$plan_file" "$((SECONDS - phase_started))"

if [ "$verbose" = true ]; then
    operation_ui_clear
    echo "[INFO] Local update plan"
    show_plan PLAN "$plan_file" true
fi

# Stop before changes if the plan cannot authorize them.
blocked_export=false
blocked_fail=false
blocked_rows=()
while IFS=$'\t' read -r status category action message; do
    case "$status:$action" in
    EXPORT:export) blocked_export=true ;;
    FAIL:none) blocked_fail=true ;;
    *) continue ;;
    esac
    blocked_rows+=("${category}"$'\t'"${message}")
done <"$plan_file"

if [ "$blocked_fail" = true ] || [ "$blocked_export" = true ]; then
    operation_ui_clear
    elapsed="$(operation_elapsed_seconds "$DOTFILES_RUN_START_EPOCH")"
    dur="$(operation_format_duration "$elapsed")"
    for row in "${blocked_rows[@]}"; do
        IFS=$'\t' read -r b_cat b_msg <<<"$row"
        operation_log_note "blocked ${b_cat}: ${b_msg}"
        if [ "$blocked_fail" = true ]; then
            operation_wrap_print "[BLOCKED] " "${OP_RED}[BLOCKED]${OP_RESET} " \
                "${b_cat}: ${b_msg}" "  "
        else
            operation_wrap_print "[BLOCKED] " "${OP_YELLOW}[BLOCKED]${OP_RESET} " \
                "${b_cat}: ${b_msg}" "  "
        fi
    done
    if [ "$blocked_fail" = true ]; then
        operation_wrap_print "Fix " "Fix " \
            "the reported local state, then run: ${runner} status" "  "
        log_disp="$(operation_display_log_path "$DOTFILES_OPERATION_LOG")"
        operation_wrap_print "[LOG] " "${OP_DIM}[LOG]${OP_RESET} " "$log_disp" "  "
        operation_log_note "result FAIL (blocked, elapsed ${dur})"
        operation_wrap_print "[RESULT] FAIL " \
            "${OP_BOLD}${OP_RED}[RESULT] FAIL${OP_RESET} " "(${dur})"
        exit 1
    fi
    operation_wrap_print "Run: " "Run: " \
        "${runner} export to keep the additions, or remove them; then run: ${runner} sync" "  "
    operation_log_note "result EXPORT (blocked, elapsed ${dur})"
    operation_wrap_print "[RESULT] EXPORT " \
        "${OP_BOLD}${OP_YELLOW}[RESULT] EXPORT${OP_RESET} " "(${dur})"
    exit 1
fi

has_pending_work=false
if [ "$mode" = upgrade ] || awk -F '\t' \
    '($1 == "UPDATE" || $1 == "FAIL") && $3 == "update" { found = 1; exit }
     END { exit(found ? 0 : 1) }' "$plan_file"; then
    has_pending_work=true
fi

# When fast sync has no pending installs, let old-version cleanup reclaim space first.
if [ "$has_pending_work" = false ] && disk_has_old_versions; then
    refresh_phase "old tool versions" disk_cleanup_old_versions || true
    cleanup_done=true
fi

# Verify free space on target filesystems before starting installs or upgrades.
operation_ui_phase "Checking disk space"
phase_started=$SECONDS
disk_rc=0
disk_preflight_check </dev/null >"$phase_out" 2>&1 || disk_rc=$?
process_phase_output "disk space preflight" "$disk_rc" "$((SECONDS - phase_started))" "$phase_out"
if [ "$disk_rc" -ne 0 ]; then
    failed=$((failed + 1))
    failed_phases+=("disk space preflight")
    print_final_report || exit 1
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
        operation_log_note "skip ${category}: ${message}"
        if [ "${OPERATION_UI_TTY:-false}" != true ] || [ "$verbose" = true ]; then
            printf '[SKIP] %s: %s\n' "$category" "$message"
        fi
        ;;
    WARN:none)
        operation_log_note "warn ${category}: ${message}"
        record_warning "${category}: ${message}"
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
        process_phase_output "apply ${category}" "$result" "$((SECONDS - phase_started))" "$phase_out"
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
    # Core tools detect sudo themselves, as in the status check: sudo -n never
    # prompts, and a forced "no sudo" would skip system tools on every run.
    refresh_phase "core tools" "$CORE_TOOLS" update || true
    node_ready=true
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

    if disk_has_old_versions; then
        refresh_phase "old tool versions" disk_cleanup_old_versions || true
        cleanup_done=true
    fi

    if ! path_active agents/config/pi-packages; then
        skip_phase agents/config/pi-packages "Pi packages"
    elif [ "$node_ready" = true ]; then
        refresh_phase "Pi packages" "$SYNC_AGENTS" pi-packages-update || true
    else
        not_run_phase "Pi packages" "requires Node, which could not be activated"
    fi

    if ! path_active agents/skills; then
        skip_phase agents/skills "skills"
    elif [ "$node_ready" = true ]; then
        refresh_phase "skills" "$SYNC_AGENTS" skills-update || true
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
            refresh_phase "plugin versions" "$SYNC_AGENTS" plugins-update || true
        else
            not_run_phase "plugin versions" "requires plugin membership, which failed"
        fi
    fi

    if ! path_active apps; then
        skip_phase apps "apps"
    else
        refresh_phase "apps" "$GUI_APPS" update || true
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
    if [ "$cleanup_done" = false ] && disk_has_old_versions; then
        refresh_phase "old tool versions" disk_cleanup_old_versions || true
        cleanup_done=true
    fi
fi

remaining=0
if [ "$applied" -eq 0 ] && [ "$refreshed" -eq 0 ] && [ "$failed" -eq 0 ] &&
    [ "${node_activated:-false}" = false ]; then
    cp "$plan_file" "$final_file"
    final_status=0
else
    operation_ui_phase "Checking final state"
    before="$(failure_count)"
    phase_started=$SECONDS
    final_status=0
    "$STATE_PLAN" all </dev/null >"$final_file" 2>"$phase_out" || final_status=$?
    if [ "$final_status" -eq 0 ]; then
        log_plan_snapshot FINAL "$final_file" "$((SECONDS - phase_started))"
    else
        operation_log_phase "final check" "$final_status" "$((SECONDS - phase_started))" "$phase_out"
    fi
fi

if [ "$final_status" -eq 0 ]; then
    record_converged_plan_changes
    if [ "$verbose" = true ]; then
        operation_ui_clear
        echo "[INFO] Final local state"
        show_plan FINAL "$final_file" true
    fi
    while IFS=$'\t' read -r status category action message; do
        case "$status" in
        PASS | SKIP | WARN) ;;
        *)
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

print_final_report
