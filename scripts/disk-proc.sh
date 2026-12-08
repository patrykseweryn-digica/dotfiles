#!/bin/bash
# Part of the disk cleanup tool. Sourced by scripts/disk-cleanup.sh.
# Works with Bash 3.2 (macOS) and Linux without GNU-only flags.

# Emit UNKNOWN<TAB>path<TAB>obstacle for every input path.
disk_emit_unknown_paths() {
    local obstacle="$1"
    shift
    local clean_obs path
    clean_obs="$(printf '%s' "$obstacle" | tr '\t\r\n' '   ' | sed 's/^ *//;s/ *$//')"
    for path in "$@"; do
        printf 'UNKNOWN\t%s\t%s\n' "$path" "${clean_obs:-process inspection failed}"
    done
}

# Resolve a binary from override, PATH, or standard fallback paths.
disk_find_binary() {
    local override="$1" name="$2"
    shift 2
    local candidate
    if [ -n "$override" ]; then
        [ -f "$override" ] && [ -x "$override" ] && printf '%s\n' "$override"
        return $?
    fi
    if candidate="$(command -v "$name" 2>/dev/null)"; then
        printf '%s\n' "$candidate"
        return 0
    fi
    for candidate in "$@"; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# Return 0 when a Linux /proc/<pid> entry vanished or is zombie/dead.
disk_proc_is_zombie_or_gone() {
    local pid_dir="$1"
    local line rest
    [ -d "$pid_dir" ] || return 0
    if [ -r "${pid_dir}/stat" ] &&
        IFS= read -r line <"${pid_dir}/stat" 2>/dev/null; then
        case "$line" in
        *')'*)
            rest="${line##*)}"
            rest="${rest#"${rest%%[![:space:]]*}"}"
            case "$rest" in
            Z* | X* | x*) return 0 ;;
            *) return 1 ;;
            esac
            ;;
        esac
    fi
    [ ! -d "$pid_dir" ]
}

# Pure-POSIX/Bash Linux /proc process inspector (used when python3 is absent).
disk_inspect_processes_proc_shell() {
    local out_file="$1"
    shift
    local proc_root="${DOTFILES_PROC_ROOT:-/proc}"
    local work targets_file prefixes_file hits_file opaque_file
    local path canon pref scope_root=false scope_proc
    local pid_dir pid comm own_uid readable_own=0 denied_own=0 first_denied=""
    local proc_readable proc_denied exe_target cwd_target fd_list
    local path_val comp old_ifs

    if [ ! -d "$proc_root" ] || [ ! -r "$proc_root" ] ||
        [ ! -d "${proc_root}/$$" ]; then
        disk_emit_unknown_paths "${proc_root} is unavailable" "$@" >"$out_file"
        return 0
    fi
    if ! readlink "${proc_root}/$$/exe" >/dev/null 2>&1 ||
        ! ls "${proc_root}/$$/fd" >/dev/null 2>&1 ||
        [ ! -r "${proc_root}/$$/maps" ]; then
        disk_emit_unknown_paths \
            "cannot inspect current process under ${proc_root}" "$@" >"$out_file"
        return 0
    fi
    if [ "${PPID:-0}" -gt 1 ] && [ -O "${proc_root}/${PPID}" ] &&
        ! disk_proc_is_zombie_or_gone "${proc_root}/${PPID}"; then
        if ! readlink "${proc_root}/${PPID}/exe" >/dev/null 2>&1 ||
            ! ls "${proc_root}/${PPID}/fd" >/dev/null 2>&1; then
            if ! disk_proc_is_zombie_or_gone "${proc_root}/${PPID}"; then
                disk_emit_unknown_paths \
                    "cannot inspect parent process ${proc_root}/${PPID}: Permission denied" \
                    "$@" >"$out_file"
                return 0
            fi
        fi
    fi

    work="$(mktemp -d)" || return 1
    targets_file="${work}/targets"
    prefixes_file="${work}/prefixes"
    hits_file="${work}/hits"
    opaque_file="${work}/opaque"
    : >"$targets_file"
    : >"$prefixes_file"
    : >"$hits_file"
    : >"$opaque_file"
    [ "$(id -u)" -eq 0 ] && scope_root=true

    for path in "$@"; do
        pref="${path%/}"
        [ -n "$pref" ] || pref="/"
        printf '%s\t%s\n' "$path" "$pref" >>"$targets_file"
        printf '%s\n' "$pref" >>"$prefixes_file"
        canon="$(disk_canonical_path "$path" 2>/dev/null || true)"
        if [ -n "$canon" ]; then
            canon="${canon%/}"
            [ -n "$canon" ] || canon="/"
            if [ "$canon" != "$pref" ]; then
                printf '%s\t%s\n' "$path" "$canon" >>"$targets_file"
                printf '%s\n' "$canon" >>"$prefixes_file"
            fi
        fi
    done

    for pid_dir in "${proc_root}"/[0-9]*; do
        [ -d "$pid_dir" ] || continue
        if disk_proc_is_zombie_or_gone "$pid_dir"; then
            continue
        fi
        pid="${pid_dir##*/}"
        comm=""
        exe_target=""
        if [ -r "${pid_dir}/comm" ]; then
            IFS= read -r comm <"${pid_dir}/comm" 2>/dev/null || comm=""
        fi
        comm="$(printf '%s' "$comm" | tr '\t\r\n' '   ')"
        [ -n "$comm" ] || comm="pid-${pid}"

        if [ "$pid" != "$$" ] && [ -r "${pid_dir}/cmdline" ]; then
            tr '\0' '\n' <"${pid_dir}/cmdline" 2>/dev/null |
                grep -F -f "$prefixes_file" 2>/dev/null |
                while IFS= read -r tok; do
                    [ -n "$tok" ] || continue
                    printf '%s\t%s\t%s\n' "$pid" "$comm" "$tok" >>"$hits_file"
                done || true
        fi

        if [ -r "${pid_dir}/environ" ]; then
            path_val="$(tr '\0' '\n' <"${pid_dir}/environ" 2>/dev/null |
                sed -n 's/^PATH=//p' | head -n 1)"
            if [ -n "$path_val" ]; then
                old_ifs=$IFS
                IFS=:
                # shellcheck disable=SC2086
                for comp in $path_val; do
                    [ -n "$comp" ] || continue
                    printf '%s\t%s\t%s\n' "$pid" "$comm" "$comp" >>"$hits_file"
                done
                IFS=$old_ifs
            fi
        fi

        own_uid=false
        [ ! -O "$pid_dir" ] || own_uid=true
        scope_proc=false
        if [ "$own_uid" = true ] || [ "$scope_root" = true ]; then
            scope_proc=true
        fi
        proc_readable=false
        proc_denied=""
        if exe_target="$(readlink "${pid_dir}/exe" 2>/dev/null)"; then
            printf '%s\t%s\t%s\n' "$pid" "$comm" "$exe_target" >>"$hits_file"
            if [ "$own_uid" = true ]; then
                proc_readable=true
            fi
        elif [ -L "${pid_dir}/exe" ]; then
            if disk_proc_is_zombie_or_gone "$pid_dir"; then
                continue
            fi
            printf '[WARN] unreadable process %s (PID %s)\n' "$comm" "$pid" >&2
            proc_denied="cannot inspect ${pid_dir}/exe: Permission denied"
            if [ "$scope_proc" = true ] && [ "$pid" != "$$" ]; then
                printf '%s\t%s\n' "$pid" "$comm" >>"$opaque_file"
            fi
        fi

        if cwd_target="$(readlink "${pid_dir}/cwd" 2>/dev/null)"; then
            proc_readable=true
            printf '%s\t%s\t%s\n' "$pid" "$comm" "$cwd_target" >>"$hits_file"
        elif [ -L "${pid_dir}/cwd" ]; then
            if disk_proc_is_zombie_or_gone "$pid_dir"; then
                continue
            fi
            if [ -z "$proc_denied" ]; then
                proc_denied="cannot inspect ${pid_dir}/cwd: Permission denied"
            fi
            if [ "$scope_proc" = true ] && [ "$pid" != "$$" ]; then
                printf '%s\t%s\n' "$pid" "$comm" >>"$opaque_file"
            fi
        fi

        if fd_list="$(ls -l "${pid_dir}/fd" 2>/dev/null)"; then
            proc_readable=true
            if printf '%s\n' "$fd_list" | grep -Fq -f "$prefixes_file" 2>/dev/null; then
                printf '%s\n' "$fd_list" | awk -v pid="$pid" -v comm="$comm" '
                    {
                        idx = index($0, " -> ")
                        if (idx > 0) {
                            printf "%s\t%s\t%s\n", pid, comm, substr($0, idx + 4)
                        }
                    }
                ' >>"$hits_file"
            fi
        elif [ -d "${pid_dir}/fd" ]; then
            if disk_proc_is_zombie_or_gone "$pid_dir"; then
                continue
            fi
            proc_denied="cannot inspect ${pid_dir}/fd: Permission denied"
            if [ "$pid" != "$$" ]; then
                printf '[WARN] unreadable process %s (PID %s)\n' "$comm" "$pid" >&2
            fi
            if [ "$scope_proc" = true ] && [ "$pid" != "$$" ]; then
                printf '%s\t%s\n' "$pid" "$comm" >>"$opaque_file"
            fi
        fi
        [ "$own_uid" = true ] || continue

        if [ -r "${pid_dir}/maps" ]; then
            proc_readable=true
            if grep -Fq -f "$prefixes_file" "${pid_dir}/maps" 2>/dev/null; then
                grep -F -f "$prefixes_file" "${pid_dir}/maps" 2>/dev/null |
                    awk -v pid="$pid" -v comm="$comm" '
                        {
                            idx = index($0, "/")
                            if (idx > 0) {
                                printf "%s\t%s\t%s\n", pid, comm, substr($0, idx)
                            }
                        }
                    ' >>"$hits_file"
            fi
        elif [ -e "${pid_dir}/maps" ] && [ -z "$proc_denied" ]; then
            if disk_proc_is_zombie_or_gone "$pid_dir"; then
                continue
            fi
            proc_denied="cannot inspect ${pid_dir}/maps: Permission denied"
        fi

        # The inspector is readable even when every other process is hidden.
        if [ "$pid" = "$$" ]; then
            continue
        fi

        if [ "$proc_readable" = true ]; then
            readable_own=$((readable_own + 1))
        elif [ -n "$proc_denied" ]; then
            denied_own=$((denied_own + 1))
            [ -n "$first_denied" ] || first_denied="$proc_denied"
        fi
    done

    local obstacle=""
    if [ -s "$opaque_file" ]; then
        obstacle="$(awk -F '\t' '
            !seen[$1]++ {
                n++
                opid[n] = $1
                ocomm[n] = $2
            }
            END {
                if (n < 1) exit
                limit = n < 5 ? n : 5
                s = ""
                for (i = 1; i <= limit; i++) {
                    item = ocomm[i] " (PID " opid[i] ")"
                    s = (s == "" ? item : s ", " item)
                }
                if (n > 5) s = s ", (+" (n - 5) " more)"
                printf "unreadable process %s", s
            }
        ' "$opaque_file")"
    fi
    awk -F '\t' -v obstacle="$obstacle" '
        function strip_deleted(s) {
            if (length(s) > 10 && substr(s, length(s) - 9) == " (deleted)") {
                return substr(s, 1, length(s) - 10)
            }
            return s
        }
        function strip_slash(s) {
            while (length(s) > 1 && substr(s, length(s), 1) == "/") {
                s = substr(s, 1, length(s) - 1)
            }
            return s
        }
        function path_match(cand, pref) {
            cand = strip_slash(strip_deleted(cand))
            if (cand == pref) return 1
            if (pref == "/") return substr(cand, 1, 1) == "/"
            return index(cand, pref "/") == 1
        }
        function contains_prefix(tok, pref,    n, rest, start, b, a) {
            n = length(pref)
            if (n < 1) return 0
            rest = tok
            while (rest != "") {
                start = index(rest, pref)
                if (start == 0) return 0
                b = (start == 1) ? "" : substr(rest, start - 1, 1)
                a = substr(rest, start + n, 1)
                if ((b == "" || index(" \t=\"(:", b) > 0) &&
                    (a == "" || a == "/" || index(" \t=\"):", a) > 0))
                    return 1
                rest = substr(rest, start + 1)
            }
            return 0
        }
        function token_match(tok, pref, eq) {
            if (path_match(tok, pref) || contains_prefix(tok, pref)) return 1
            if (substr(tok, 1, 1) == "-") {
                eq = index(tok, "=")
                if (eq > 0 && path_match(substr(tok, eq + 1), pref)) return 1
            }
            return 0
        }
        NR == FNR {
            raw = $1
            pref = $2
            if (!(raw in seen_raw)) {
                seen_raw[raw] = 1
                order[++n_raw] = raw
            }
            t_count[raw]++
            t_pref[raw, t_count[raw]] = pref
            next
        }
        {
            pid = $1
            comm = $2
            cand = $3
            for (i = 1; i <= n_raw; i++) {
                raw = order[i]
                for (j = 1; j <= t_count[raw]; j++) {
                    if (token_match(cand, t_pref[raw, j])) {
                        key = raw SUBSEP pid
                        if (!(key in seen_hit)) {
                            seen_hit[key] = 1
                            hit_count[raw]++
                            hit_pid[raw, hit_count[raw]] = pid + 0
                            hit_comm[raw, hit_count[raw]] = comm
                        }
                        break
                    }
                }
            }
        }
        END {
            for (i = 1; i <= n_raw; i++) {
                raw = order[i]
                cnt = hit_count[raw] + 0
                if (cnt > 0) {
                    # Sort matched PIDs ascending (small array insertion sort).
                    for (a = 2; a <= cnt; a++) {
                        kp = hit_pid[raw, a]; kc = hit_comm[raw, a]
                        b = a - 1
                        while (b >= 1 && hit_pid[raw, b] > kp) {
                            hit_pid[raw, b + 1] = hit_pid[raw, b]
                            hit_comm[raw, b + 1] = hit_comm[raw, b]
                            b--
                        }
                        hit_pid[raw, b + 1] = kp; hit_comm[raw, b + 1] = kc
                    }
                    summary = ""
                    limit = cnt < 5 ? cnt : 5
                    for (a = 1; a <= limit; a++) {
                        item = hit_comm[raw, a] " (PID " hit_pid[raw, a] ")"
                        summary = (summary == "" ? item : summary ", " item)
                    }
                    if (cnt > 5) summary = summary ", (+" (cnt - 5) " more)"
                    printf "IN_USE\t%s\t%s\n", raw, summary
                } else if (obstacle != "") {
                    printf "UNKNOWN\t%s\t%s\n", raw, obstacle
                } else {
                    printf "FREE\t%s\n", raw
                }
            }
        }
    ' "$targets_file" "$hits_file" >"$out_file"

    rm -rf "$work"
}

