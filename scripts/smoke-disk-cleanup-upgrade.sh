#!/bin/bash
# Upgrade and disk-space cases. Sourced by scripts/smoke-disk-cleanup.sh.
# shellcheck disable=SC2154
# 1. Success: launch check runs BEFORE deletion, only current version remains, unmanaged items stay.
home_ok="${tmp_dir}/home-success"
setup_home "$home_ok"
: >"$action_log"
: >"$download_log"
: >"$order_log"
if [ "$live_opaque" = true ]; then
    if run_public "$home_ok" upgrade; then
        fail "upgrade exited 0 while a same-uid process was unreadable"
    fi
    grep -F 'unreadable process' "${tmp_dir}/run.log" >/dev/null ||
        fail "upgrade did not name the unreadable process"
    grep -Eq '^\[RESULT\] FAIL( |$)' "${tmp_dir}/run.log" >/dev/null ||
        fail "opaque upgrade omitted [RESULT] FAIL"
else
    run_public "$home_ok" upgrade || {
        cat "${tmp_dir}/run.log" >&2
        fail "successful upgrade with old-version cleanup failed"
    }
    grep -Eq '^\[RESULT\] PASS( |$)' "${tmp_dir}/run.log" >/dev/null ||
        fail "successful upgrade omitted [RESULT] PASS"
fi
for removed in \
    "${home_ok}/.local/share/mise/installs/node/24.11.1" \
    "${home_ok}/.local/share/mise/installs/bat/0.24.0" \
    "${home_ok}/.local/share/mise/installs/npm-steipete-summarize/0.1.0" \
    "${home_ok}/.local/share/claude/versions/2.1.330" \
    "${home_ok}/.local/share/cursor-agent/versions/2026.10.14-aaa"; do
    expect_old_gone "$removed" "old version"
done
for kept in \
    "${home_ok}/.local/share/mise/installs/node/26.13.0/bin/node" \
    "${home_ok}/.local/share/mise/installs/bat/0.25.0/bin/bat" \
    "${home_ok}/.local/share/mise/installs/npm-steipete-summarize/0.2.0/bin/summarize" \
    "${home_ok}/.local/share/claude/versions/2.1.336" \
    "${home_ok}/.local/share/cursor-agent/versions/2026.11.22-bbb/cursor-agent" \
    "${home_ok}/.local/share/mise/installs/java/17.0.0/bin/java" \
    "${home_ok}/.local/share/mise/installs/java/21.0.0/bin/java" \
    "${home_ok}/.local/share/claude/versions/user-notes.txt" \
    "${home_ok}/.local/share/my-custom-app/1.0.0/data.txt"; do
    [ -e "$kept" ] || fail "current or unmanaged path was unexpectedly deleted: $kept"
done
# Verify launch check happened strictly BEFORE uninstall for Node, bat, Summarize.
if [ "$live_opaque" = false ]; then
    for pair in 'launch:node:v26.13.0|uninstall:node@24.11.1' \
        'launch:bat:bat 0.25.0|uninstall:bat@0.24.0' \
        'launch:summarize:0.2.0|uninstall:npm:@steipete/summarize@0.1.0'; do
        first="${pair%%|*}"
        second="${pair#*|}"
        l1="$(grep -Fn "$first" "$order_log" | head -n 1 | cut -d: -f1)"
        l2="$(grep -Fn "$second" "$order_log" | head -n 1 | cut -d: -f1)"
        [ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ] ||
            fail "launch check ($first @ $l1) did not precede uninstall ($second @ $l2)"
    done
fi
grep -Fx 'launch:claude:2.1.336' "$order_log" >/dev/null ||
    fail "active Claude Code was not launch-checked before cleanup"
grep -Fx 'launch:agent:2026.11.22-bbb' "$order_log" >/dev/null ||
    fail "active Cursor CLI was not launch-checked before cleanup"

# 2a. Failed upgrade keeps previous working installation intact.
home_fail="${tmp_dir}/home-failed-upgrade"
setup_home "$home_fail"
: >"$action_log"
if run_public "$home_fail" upgrade FAIL_AGENT_UPGRADE=true; then
    fail "upgrade passed despite failed agent tool upgrade"
fi
[ -x "${home_fail}/.local/share/mise/installs/node/24.11.1/bin/node" ] ||
    fail "failed upgrade removed previous working Node"
[ -x "${home_fail}/.local/share/claude/versions/2.1.330" ] ||
    fail "failed upgrade removed previous working Claude Code"
[ "$(readlink "${home_fail}/.local/bin/claude")" = "${home_fail}/.local/share/claude/versions/2.1.330" ] ||
    fail "failed upgrade broke previous Claude symlink"
# Independent core tool (bat) still upgraded and cleaned up its unused old version.
[ -x "${home_fail}/.local/share/mise/installs/bat/0.25.0/bin/bat" ] ||
    fail "independent core tool did not upgrade"
expect_old_gone "${home_fail}/.local/share/mise/installs/bat/0.24.0" \
    "independent core tool old version"

# 2b. Broken new binary fails launch check and keeps previous working installation.
home_broken="${tmp_dir}/home-broken-new"
setup_home "$home_broken"
if run_public "$home_broken" upgrade BREAK_NEW_BAT=true BREAK_NEW_CLAUDE=true; then
    fail "upgrade passed when new binaries failed launch check"
fi
[ -x "${home_broken}/.local/share/mise/installs/bat/0.24.0/bin/bat" ] ||
    fail "old bat was deleted even though new bat failed launch check"
[ -x "${home_broken}/.local/share/claude/versions/2.1.330" ] ||
    fail "old Claude Code was deleted even though new Claude failed launch check"
grep -F 'failed launch check' "${tmp_dir}/run.log" >/dev/null ||
    fail "broken new version launch failure was not reported"
# Healthy tools (Node) still cleaned up normally.
expect_old_gone "${home_broken}/.local/share/mise/installs/node/24.11.1" \
    "healthy tool"

# 3. Insufficient disk space in temp HOME blocks BOTH sync and upgrade before any install.
home_full="${tmp_dir}/home-full-fs"
setup_home "$home_full"
cat >"${tmp_dir}/full-df" <<'STUB'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake-full 29000000 29000000 0 100%% /mnt/full-home\n'
STUB
chmod +x "${tmp_dir}/full-df"

for recipe in sync upgrade; do
    : >"$action_log"
    : >"$download_log"
    if run_public "$home_full" "$recipe" PENDING_TOOLS=true DOTFILES_DF_BIN="${tmp_dir}/full-df"; then
        fail "$recipe passed on a full filesystem"
    fi
    [ ! -s "$action_log" ] || fail "$recipe invoked installers on a full filesystem: $(cat "$action_log")"
    [ ! -s "$download_log" ] || fail "$recipe downloaded packages on a full filesystem"
    grep -F '/mnt/full-home' "${tmp_dir}/run.log" >/dev/null ||
        fail "$recipe omitted the full mountpoint"
    grep -F '/dev/fake-full' "${tmp_dir}/run.log" >/dev/null ||
        fail "$recipe omitted the full filesystem"
    grep -F '0 MB available' "${tmp_dir}/run.log" >/dev/null ||
        fail "$recipe omitted available MB on full filesystem"
    grep -Eq '^\[RESULT\] FAIL( |$)' "${tmp_dir}/run.log" >/dev/null ||
        fail "$recipe omitted [RESULT] FAIL on full filesystem"
done

# Also verify real host `df -Pk` parser against actual temp HOME filesystem.
real_df_mount="$(df -Pk "$home_full" | awk 'NR == 2 { m = $6; for (i = 7; i <= NF; i++) m = m " " $i; print m }')"
real_df_kb="$(df -Pk "$home_full" | awk 'NR == 2 { print $4 }')"
real_df_too_high=$(( (real_df_kb / 1024) + 5000 ))
: >"$action_log"
if run_public "$home_full" sync PENDING_TOOLS=true DOTFILES_MIN_FREE_MB="$real_df_too_high"; then
    fail "sync passed when real df -Pk free space was below DOTFILES_MIN_FREE_MB"
fi
[ ! -s "$action_log" ] || fail "sync invoked installers despite insufficient real free space"
grep -F "$real_df_mount" "${tmp_dir}/run.log" >/dev/null ||
    fail "real df -Pk preflight did not report mountpoint $real_df_mount"

