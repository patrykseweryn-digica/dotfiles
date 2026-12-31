# shellcheck shell=bash
# Terminal UI, phase-output classification, and final reporting for sync-local.sh and update-local.sh.

# Initialize terminal UI state: TTY detection, width, and restrained colors.
# shellcheck disable=SC2034
operation_ui_init() {
    local cols="" stty_out=""
    OPERATION_UI_TTY=false
    OPERATION_UI_ACTIVE=false
    OPERATION_UI_COLS=80
    OP_BOLD=""
    OP_DIM=""
    OP_RED=""
    OP_GREEN=""
    OP_YELLOW=""
    OP_CYAN=""
    OP_RESET=""

    if [ -t 1 ] && [ "${TERM:-}" != dumb ]; then
        OPERATION_UI_TTY=true
        [ "${DOTFILES_UI_STATUS_ACTIVE:-0}" != 1 ] || OPERATION_UI_ACTIVE=true
        case "${COLUMNS:-}" in
        '' | *[!0-9]*)
            stty_out="$(stty size <&1 2>/dev/null || true)"
            cols="${stty_out##* }"
            case "$cols" in
            '' | *[!0-9]*)
                cols="$(tput cols 2>/dev/null || true)"
                ;;
            esac
            ;;
        *) cols="$COLUMNS" ;;
        esac
        case "$cols" in
        '' | *[!0-9]*) cols=80 ;;
        esac
        [ "$cols" -ge 20 ] || cols=20
        OPERATION_UI_COLS="$cols"

        if [ -z "${NO_COLOR:-}" ] &&
            [ "${CLICOLOR:-1}" != 0 ] &&
            [ "${JUST_COLOR:-auto}" != never ]; then
            OP_BOLD=$'\033[1m'
            OP_DIM=$'\033[2m'
            OP_RED=$'\033[31m'
            OP_GREEN=$'\033[32m'
            OP_YELLOW=$'\033[33m'
            OP_CYAN=$'\033[36m'
            OP_RESET=$'\033[0m'
        fi
    fi
}

# Truncate plain text to at most MAX_LEN characters using "...".
operation_truncate() {
    local text="$1" max_len="$2"
    if [ "$max_len" -le 0 ]; then
        printf ''
        return 0
    fi
    if [ "${#text}" -le "$max_len" ]; then
        printf '%s' "$text"
    elif [ "$max_len" -le 3 ]; then
        printf '%s' "${text:0:$max_len}"
    else
        printf '%s...' "${text:0:$((max_len - 3))}"
    fi
}

# Show current phase: single overwritten line in TTY; optional plain line otherwise.
operation_ui_phase() {
    local label="$1" non_tty_line="${2:-}" max_label short
    if [ "${OPERATION_UI_TTY:-false}" = true ] && [ "${DOTFILES_VERBOSE:-0}" != 1 ]; then
        max_label=$((OPERATION_UI_COLS - 9))
        [ "$max_label" -ge 8 ] || max_label=8
        short="$(operation_truncate "$(operation_one_line "$label")" "$max_label")"
        printf '\r\033[2K%s[PHASE]%s %s' "$OP_CYAN" "$OP_RESET" "$short"
        OPERATION_UI_ACTIVE=true
    elif [ -n "$non_tty_line" ]; then
        printf '%s\n' "$non_tty_line"
    fi
}

# Clear the active TTY status line before printing permanent output or exiting.
operation_ui_clear() {
    if [ "${OPERATION_UI_TTY:-false}" = true ] && [ "${OPERATION_UI_ACTIVE:-false}" = true ]; then
        printf '\r\033[2K'
        OPERATION_UI_ACTIVE=false
    fi
}

# Format log path compactly for TTY (using ~/ when under HOME) and full for non-TTY.
operation_display_log_path() {
    local path="$1"
    if [ "${OPERATION_UI_TTY:-false}" = true ] && [ -n "${HOME:-}" ]; then
        case "$path" in
        "${HOME}/"*)
            printf '%s/%s\n' '~' "${path#"${HOME}/"}"
            return 0
            ;;
        esac
    fi
    printf '%s\n' "$path"
}

# Print PREFIX + BODY, wrapping cleanly to terminal width in TTY and staying plain in non-TTY.
operation_wrap_print() {
    local plain_prefix="$1" styled_prefix="$2" body="$3" indent="${4:-  }"
    local cols="${OPERATION_UI_COLS:-80}"

    if [ "${OPERATION_UI_TTY:-false}" != true ]; then
        printf '%s%s\n' "$plain_prefix" "$body"
        return 0
    fi
    awk -v cols="$cols" \
        -v plain_prefix="$plain_prefix" \
        -v styled_prefix="$styled_prefix" \
        -v indent="$indent" \
        -v body="$body" '
        BEGIN {
            plen = length(plain_prefix)
            ilen = length(indent)
            if (cols < 20) cols = 20
            max_cont = cols - ilen
            if (max_cont < 8) max_cont = 8
            if (body == "") {
                print styled_prefix
                exit
            }
            n = split(body, words, /[ \t]+/)
            first_line = 1
            cur_styled = styled_prefix
            cur_len = plen
            has_word = 0
            for (i = 1; i <= n; i++) {
                w = words[i]
                if (w == "") continue
                wlen = length(w)
                if (has_word) {
                    if (cur_len + 1 + wlen <= cols) {
                        cur_styled = cur_styled " " w
                        cur_len += 1 + wlen
                        continue
                    }
                    print cur_styled
                    first_line = 0
                    cur_styled = indent
                    cur_len = ilen
                    has_word = 0
                }
                if (cur_len + wlen <= cols) {
                    cur_styled = cur_styled w
                    cur_len += wlen
                    has_word = 1
                } else {
                    if (first_line && plen > ilen && ilen + wlen <= cols) {
                        print cur_styled
                        first_line = 0
                        cur_styled = indent w
                        cur_len = ilen + wlen
                        has_word = 1
                    } else {
                        while (w != "") {
                            avail = cols - cur_len
                            if (avail < 1) {
                                print cur_styled
                                first_line = 0
                                cur_styled = indent
                                cur_len = ilen
                                avail = max_cont
                            }
                            if (length(w) <= avail) {
                                cur_styled = cur_styled w
                                cur_len += length(w)
                                has_word = 1
                                w = ""
                            } else {
                                print cur_styled substr(w, 1, avail)
                                w = substr(w, avail + 1)
                                first_line = 0
                                cur_styled = indent
                                cur_len = ilen
                                has_word = 0
                            }
                        }
                    }
                }
            }
            if (has_word || first_line) {
                print cur_styled
            }
        }
    '
}

print_sync_fail() {
    local elapsed dur
    elapsed="$(operation_elapsed_seconds "$DOTFILES_RUN_START_EPOCH")"
    dur="$(operation_format_duration "$elapsed")"
    operation_ui_clear
    operation_log_note "result FAIL (elapsed ${dur})"
    operation_wrap_print "[RESULT] FAIL " \
        "${OP_BOLD}${OP_RED}[RESULT] FAIL${OP_RESET} " "(${dur})"
}

print_sync_error() {
    local element="$1" operation="$2" cause="$3" next="$4" log_disp
    log_disp="$(operation_display_log_path "$DOTFILES_OPERATION_LOG")"
    operation_ui_clear
    operation_wrap_print "[ERROR] " "${OP_RED}[ERROR]${OP_RESET} " \
        "${element}: ${operation} failed" "  " >&2
    operation_wrap_print "  cause: " "  cause: " "$cause" "    " >&2
    operation_wrap_print "  next: " "  next: " "$next" "    " >&2
    operation_wrap_print "  log: " "  log: " "$log_disp" "    " >&2
}

print_sync_wrapped_stderr() {
    local err_file="$1" err_line
    operation_ui_clear
    if [ "${OPERATION_UI_TTY:-false}" = true ]; then
        while IFS= read -r err_line; do
            case "$err_line" in
            "[ERROR] "*)
                operation_wrap_print "[ERROR] " "${OP_RED}[ERROR]${OP_RESET} " \
                    "${err_line#"[ERROR] "}" "  " >&2
                ;;
            "  log: "*)
                operation_wrap_print "  log: " "  log: " \
                    "$(operation_display_log_path "${err_line#"  log: "}")" "    " >&2
                ;;
            *)
                operation_wrap_print "" "" "$err_line" "    " >&2
                ;;
            esac
        done < <(operation_clean_output "$err_file")
    else
        operation_clean_output "$err_file" >&2
    fi
}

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
    local label="$1" file="$2" duration="$3" scratch_file="$4"
    show_plan "$label" "$file" true >"$scratch_file"
    operation_log_phase "$label" 0 "$duration" "$scratch_file"
}

record_warning() {
    local warn_file="$1" text="$2"
    [ -n "$text" ] || return 0
    if ! grep -Fxq -- "$text" "$warn_file" 2>/dev/null; then
        printf '%s\n' "$text" >>"$warn_file"
    fi
}

# Log cleaned phase output and extract structured warnings, cleanup items, and
# non-TTY lines without letting installers hijack the terminal.
process_phase_output() {
    local phase_label="$1" status="$2" duration="$3" output_file="$4" warn_file="$5"
    local cleaned_file line in_error_block=false is_verbose=false
    [ "${DOTFILES_VERBOSE:-0}" != 1 ] || is_verbose=true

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
            if [ "$is_verbose" = true ] || [ "${OPERATION_UI_TTY:-false}" != true ]; then
                printf '%s\n' "$line"
            fi
            in_error_block=false
            ;;
        "[WARN] "*)
            record_warning "$warn_file" "${line#"[WARN] "}"
            if [ "$is_verbose" = true ] || [ "${OPERATION_UI_TTY:-false}" != true ]; then
                printf '%s\n' "$line"
            fi
            in_error_block=false
            ;;
        "[SKIP] "*)
            if [ "$is_verbose" = true ] || [ "${OPERATION_UI_TTY:-false}" != true ]; then
                printf '%s\n' "$line"
            fi
            in_error_block=false
            ;;
        "[ERROR] "*)
            in_error_block=true
            if [ "$is_verbose" = true ] ||
                { [ "${OPERATION_UI_TTY:-false}" != true ] && [ "$status" -ne 0 ]; }; then
                printf '%s\n' "$line" >&2
            fi
            ;;
        "  cause: "* | "  exit: "* | "  tool output:" | "    | "* | "  next: "* | "  log: "*)
            if [ "$in_error_block" = true ] &&
                { [ "$is_verbose" = true ] ||
                    { [ "${OPERATION_UI_TTY:-false}" != true ] && [ "$status" -ne 0 ]; }; }; then
                printf '%s\n' "$line" >&2
            fi
            ;;
        *)
            in_error_block=false
            if [ "$is_verbose" = true ] && [ -n "$line" ]; then
                printf '%s\n' "$line"
            fi
            ;;
        esac
    done <"$cleaned_file"

    rm -f "$cleaned_file"
}

# Record fallback changes for categories that converged from UPDATE/FAIL to PASS
# when a stubbed phase did not record fine-grained items itself.
record_converged_plan_changes() {
    local before_plan="$1" after_plan="$2"
    local status category action message group item
    [ -s "$before_plan" ] && [ -s "$after_plan" ] || return 0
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
        ' "$after_plan"; then
            if ! awk -F '\t' -v g="$group" '$1 == g { found = 1; exit } END { exit(found ? 0 : 1) }' \
                "$DOTFILES_OPERATION_CHANGES"; then
                operation_record_change "$group" "$item"
            fi
        fi
    done <"$before_plan"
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

print_blocked_rows() {
    local color="$1" row b_cat b_msg
    shift
    for row in "$@"; do
        IFS=$'\t' read -r b_cat b_msg <<<"$row"
        operation_log_note "blocked ${b_cat}: ${b_msg}"
        operation_wrap_print "[BLOCKED] " "${color}[BLOCKED]${OP_RESET} " \
            "${b_cat}: ${b_msg}" "  "
    done
}

print_blocked_plan_report() {
    local run_cmd="$1" dur log_disp
    shift
    operation_ui_clear
    dur="$(operation_format_duration "$(operation_elapsed_seconds "$DOTFILES_RUN_START_EPOCH")")"
    print_blocked_rows "$OP_RED" "$@"
    operation_wrap_print "Fix " "Fix " \
        "the reported local state, then run: ${run_cmd} status" "  "
    log_disp="$(operation_display_log_path "$DOTFILES_OPERATION_LOG")"
    operation_wrap_print "[LOG] " "${OP_DIM}[LOG]${OP_RESET} " "$log_disp" "  "
    operation_log_note "result FAIL (blocked, elapsed ${dur})"
    operation_wrap_print "[RESULT] FAIL " \
        "${OP_BOLD}${OP_RED}[RESULT] FAIL${OP_RESET} " "(${dur})"
}

# Everything else is applied. Only the categories with local additions wait.
print_export_report() {
    local run_cmd="$1" mode="$2" dur
    shift 2
    operation_ui_clear
    dur="$(operation_format_duration "$(operation_elapsed_seconds "$DOTFILES_RUN_START_EPOCH")")"
    [ ! -s "$DOTFILES_OPERATION_CHANGES" ] || render_changes_summary
    print_blocked_rows "$OP_YELLOW" "$@"
    operation_wrap_print "Run: " "Run: " \
        "${run_cmd} export to keep the additions, or remove them; then run: ${run_cmd} ${mode}" "  "
    operation_log_note "result EXPORT (elapsed ${dur})"
    operation_wrap_print "[RESULT] EXPORT " \
        "${OP_BOLD}${OP_YELLOW}[RESULT] EXPORT${OP_RESET} " "- the rest is applied (${dur})"
}

print_final_report() {
    local warn_file="$1" nr_file="$2"
    local applied_n="$3" refreshed_n="$4" unchanged_n="$5"
    local skipped_n="$6" not_run_n="$7" failed_n="$8" remaining_n="$9"
    shift 9
    local elapsed dur log_disp element operation cause status next
    local warn_line nr_line phases_text="" phase_name has_changes=false is_verbose=false
    [ "${DOTFILES_VERBOSE:-0}" != 1 ] || is_verbose=true

    elapsed="$(operation_elapsed_seconds "$DOTFILES_RUN_START_EPOCH")"
    dur="$(operation_format_duration "$elapsed")"
    operation_ui_clear

    [ ! -s "$DOTFILES_OPERATION_CHANGES" ] || has_changes=true

    operation_log_note "summary applied=${applied_n} refreshed=${refreshed_n} unchanged=${unchanged_n} skipped=${skipped_n} not_run=${not_run_n} failed=${failed_n} remaining=${remaining_n} elapsed=${dur}"

    if [ "$failed_n" -eq 0 ] && [ "$remaining_n" -eq 0 ] &&
        [ "$has_changes" = false ] && [ ! -s "$DOTFILES_OPERATION_FAILURES" ] &&
        [ ! -s "$warn_file" ] && [ ! -s "$nr_file" ] &&
        [ "$is_verbose" = false ]; then
        operation_log_note "result PASS (no changes, elapsed ${dur})"
        operation_wrap_print "[RESULT] PASS " \
            "${OP_BOLD}${OP_GREEN}[RESULT] PASS${OP_RESET} " \
            "- no changes (${dur})"
        return 0
    fi

    if [ "$has_changes" = true ]; then
        render_changes_summary
    fi

    if [ -s "$warn_file" ] && [ "${OPERATION_UI_TTY:-false}" = true ]; then
        while IFS= read -r warn_line; do
            [ -n "$warn_line" ] || continue
            operation_wrap_print "[WARN] " "${OP_YELLOW}[WARN]${OP_RESET} " "$warn_line" "  "
        done <"$warn_file"
    fi

    if [ -s "$nr_file" ] && [ "${OPERATION_UI_TTY:-false}" = true ]; then
        while IFS= read -r nr_line; do
            [ -n "$nr_line" ] || continue
            operation_wrap_print "[NOT RUN] " "${OP_YELLOW}[NOT RUN]${OP_RESET} " "$nr_line" "  "
        done <"$nr_file"
    fi

    if [ "$is_verbose" = true ]; then
        operation_wrap_print "[SUMMARY] " "${OP_DIM}[SUMMARY]${OP_RESET} " \
            "applied=${applied_n} refreshed=${refreshed_n} unchanged=${unchanged_n} skipped=${skipped_n} not_run=${not_run_n} failed=${failed_n} remaining=${remaining_n} elapsed=${dur}" "  "
    fi

    if [ "$#" -gt 0 ]; then
        for phase_name in "$@"; do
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

    if [ "$failed_n" -ne 0 ] || [ "$remaining_n" -ne 0 ]; then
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
