#!/bin/bash
# Part of the disk cleanup tool. Sourced by scripts/disk-cleanup.sh.
# Works with Bash 3.2 (macOS) and Linux without GNU-only flags.

# Pure-POSIX/Bash lsof+ps process inspector fallback when python3 is absent.
disk_inspect_processes_lsof_shell() {
    local out_file="$1"
    shift
    local lsof_bin ps_bin work targets_file lsof_out ps_out ps_args err_file err_msg
    local path pref canon uid_val

    lsof_bin="$(disk_find_binary "${DOTFILES_LSOF_BIN:-}" lsof /usr/sbin/lsof /usr/bin/lsof)" || {
        disk_emit_unknown_paths "lsof is unavailable" "$@" >"$out_file"
        return 0
    }
    ps_bin="$(disk_find_binary "${DOTFILES_PS_BIN:-}" ps /bin/ps /usr/bin/ps)" || {
        disk_emit_unknown_paths "ps is unavailable" "$@" >"$out_file"
        return 0
    }

    work="$(mktemp -d)" || return 1
    targets_file="${work}/targets"
    lsof_out="${work}/lsof"
    ps_out="${work}/ps"
    ps_args="${work}/ps-args"
    err_file="${work}/err"
    : >"$targets_file"

    for path in "$@"; do
        pref="${path%/}"
        [ -n "$pref" ] || pref="/"
        printf '%s\t%s\n' "$path" "$pref" >>"$targets_file"
        canon="$(disk_canonical_path "$path" 2>/dev/null || true)"
        if [ -n "$canon" ]; then
            canon="${canon%/}"
            [ -n "$canon" ] || canon="/"
            if [ "$canon" != "$pref" ]; then
                printf '%s\t%s\n' "$path" "$canon" >>"$targets_file"
            fi
        fi
    done

    uid_val="$(id -u)"
    if ! "$lsof_bin" -w -n -P -u "$uid_val" -F pcn >"$lsof_out" 2>"$err_file"; then
        err_msg="$(tr '\t\r\n' '   ' <"$err_file" | sed 's/^ *//;s/ *$//')"
        disk_emit_unknown_paths "lsof failed (${err_msg:-exit non-zero})" "$@" >"$out_file"
        rm -rf "$work"
        return 0
    fi
    if ! "$ps_bin" -A -o pid= -o ppid= -o comm= >"$ps_out" 2>"$err_file"; then
        err_msg="$(tr '\t\r\n' '   ' <"$err_file" | sed 's/^ *//;s/ *$//')"
        disk_emit_unknown_paths "ps failed (${err_msg:-exit non-zero})" "$@" >"$out_file"
        rm -rf "$work"
        return 0
    fi
    # -ww is BSD and GNU ps. Without it, macOS truncates long command lines.
    if ! "$ps_bin" -ww -A -o pid= -o args= >"$ps_args" 2>"$err_file"; then
        err_msg="$(tr '\t\r\n' '   ' <"$err_file" | sed 's/^ *//;s/ *$//')"
        disk_emit_unknown_paths "ps failed (${err_msg:-exit non-zero})" "$@" >"$out_file"
        rm -rf "$work"
        return 0
    fi

    awk -v self_pid="$$" -v f1="$targets_file" -v f2="$ps_out" -v f3="$lsof_out" \
        -v f4="$ps_args" -v before="=\"'(:" -v after="\"'):" '
        function strip_slash(s) {
            while (length(s) > 1 && substr(s, length(s), 1) == "/") {
                s = substr(s, 1, length(s) - 1)
            }
            return s
        }
        function path_match(cand, pref) {
            cand = strip_slash(cand)
            if (cand == pref) return 1
            if (pref == "/") return substr(cand, 1, 1) == "/"
            return index(cand, pref "/") == 1
        }
        function bound_before(ch) {
            if (ch == "" || ch == " " || ch == "\t") return 1
            return index(before, ch) > 0
        }
        function bound_after(ch) {
            if (ch == "" || ch == " " || ch == "\t" || ch == "/") return 1
            return index(after, ch) > 0
        }
        function arg_match(args, pref,    n, rest, start, b, a) {
            n = length(pref)
            if (n == 0) return 0
            rest = args
            while (rest != "") {
                start = index(rest, pref)
                if (start == 0) return 0
                b = (start == 1) ? "" : substr(rest, start - 1, 1)
                a = substr(rest, start + n, 1)
                if (bound_before(b) && bound_after(a)) return 1
                rest = substr(rest, start + 1)
            }
            return 0
        }
        function record_hit(raw, pid, comm) {
            key = raw SUBSEP pid
            if (key in seen_hit) return
            seen_hit[key] = 1
            hit_count[raw]++
            hit_pid[raw, hit_count[raw]] = pid
            hit_comm[raw, hit_count[raw]] = (comm != "" ? comm : "pid-" pid)
        }
        FILENAME == f1 {
            split($0, f, "\t")
            raw = f[1]; pref = f[2]
            if (!(raw in seen_raw)) { seen_raw[raw] = 1; order[++n_raw] = raw }
            t_count[raw]++; t_pref[raw, t_count[raw]] = pref
            next
        }
        FILENAME == f2 {
            p = $1 + 0
            $1 = ""; $2 = ""; sub(/^ +/, "")
            n = split($0, parts, "/")
            comm_map[p] = parts[n]
            next
        }
        FILENAME == f3 {
            tag = substr($0, 1, 1); val = substr($0, 2)
            if (tag == "p") { cur_pid = val + 0; cur_comm = (cur_pid in comm_map ? comm_map[cur_pid] : "") }
            else if (tag == "c" && cur_comm == "") { cur_comm = val }
            else if (tag == "n" && cur_pid > 0) {
                for (i = 1; i <= n_raw; i++) {
                    raw = order[i]
                    for (j = 1; j <= t_count[raw]; j++) {
                        if (path_match(val, t_pref[raw, j])) {
                            record_hit(raw, cur_pid, cur_comm)
                            break
                        }
                    }
                }
            }
        }
        FILENAME == f4 {
            p = $1 + 0
            if (p <= 0 || p == self_pid + 0) next
            $1 = ""
            sub(/^ +/, "")
            cmd = $0
            for (i = 1; i <= n_raw; i++) {
                raw = order[i]
                for (j = 1; j <= t_count[raw]; j++) {
                    if (arg_match(cmd, t_pref[raw, j])) {
                        name = (p in comm_map ? comm_map[p] : "")
                        record_hit(raw, p, name)
                        break
                    }
                }
            }
            next
        }
        END {
            for (i = 1; i <= n_raw; i++) {
                raw = order[i]; cnt = hit_count[raw] + 0
                if (cnt > 0) {
                    summary = ""
                    limit = cnt < 5 ? cnt : 5
                    for (a = 1; a <= limit; a++) {
                        item = hit_comm[raw, a] " (PID " hit_pid[raw, a] ")"
                        summary = (summary == "" ? item : summary ", " item)
                    }
                    if (cnt > 5) summary = summary ", (+" (cnt - 5) " more)"
                    printf "IN_USE\t%s\t%s\n", raw, summary
                } else {
                    printf "FREE\t%s\n", raw
                }
            }
        }
    ' "$targets_file" "$ps_out" "$lsof_out" "$ps_args" >"$out_file"

    if [ -d "${DOTFILES_PROC_ROOT:-/proc}/$$" ]; then
        proc_merge="${work}/from-proc"
        disk_inspect_processes_proc_shell "$proc_merge" "$@"
        awk -F '\t' '
            NR == FNR { other[$2] = $0; next }
            {
                if (index(other[$2], "IN_USE\t") == 1 || index(other[$2], "UNKNOWN\t") == 1)
                    print other[$2]
                else print
            }
        ' "$proc_merge" "$out_file" >"${out_file}.merged"
        mv "${out_file}.merged" "$out_file"
    fi

    rm -rf "$work"
}

# Pure-shell process inspector dispatcher when python3 is unavailable.
disk_inspect_processes_shell() {
    local out_file="$1"
    shift
    local mode="${DOTFILES_PROCESS_INSPECTOR:-auto}"
    local proc_root="${DOTFILES_PROC_ROOT:-/proc}"
    local os_name
    os_name="$(uname -s)"

    case "$mode" in
    proc)
        disk_inspect_processes_proc_shell "$out_file" "$@"
        ;;
    lsof)
        disk_inspect_processes_lsof_shell "$out_file" "$@"
        ;;
    *)
        if [ "$os_name" = Linux ] && [ -d "${proc_root}/$$" ]; then
            disk_inspect_processes_proc_shell "$out_file" "$@"
        elif [ "$os_name" = Linux ]; then
            disk_inspect_processes_lsof_shell "$out_file" "$@"
            if grep -q $'^UNKNOWN\t' "$out_file" 2>/dev/null; then
                disk_emit_unknown_paths \
                    "${proc_root} is unavailable and lsof is unavailable" "$@" >"$out_file"
            fi
        else
            disk_inspect_processes_lsof_shell "$out_file" "$@"
        fi
        ;;
    esac
}

