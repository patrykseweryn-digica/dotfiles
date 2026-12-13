#!/bin/bash
# Exercise the real export transaction, not the live settings or checkout.
set -euo pipefail
unset CDPATH
DOTFILES_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/agents/export.sh
source "$DOTFILES_DIR/scripts/agents/export.sh"
sandbox="$(mktemp -d)"
trap 'rm -rf "$sandbox"' EXIT
export HOME="$sandbox"
cd "$sandbox"

# Replay the successful path with one failed write at a time.
inject() {
    step=$((step + 1))
    [ "$step" -eq "$fault" ] || return 1
    injected="$*"
}

mkdir() {
    if inject mkdir "$@"; then return 1; fi
    command mkdir "$@"
}

cp() {
    if [ "$1" = -p ] && [ "$fail_restore" = true ]; then
        if [ "$3" = "target 0" ]; then return 1; fi
        if [ "$3" = "target 2" ] && [[ "$injected" = mkdir* ]]; then
            fail 'restored an untouched target'
        fi
    fi
    if inject cp "$@"; then
        # A failed copy can leave a truncated or newly created file.
        printf 'partial' >"${!#}" || exit 1
        return 1
    fi
    command cp "$@"
}

fail() {
    echo "FAIL targets=$count present=$mask step=$fault ($injected): $*" >&2
    exit 1
}

cases=0
check_case() {
    local fault="$1" fail_restore="${2:-false}" injected=none step=0 rc=0 i target expected backups=0
    cases=$((cases + 1))
    command mkdir "$cases"
    cd "$cases"
    EXPORT_TARGETS=()
    EXPORT_CANDIDATES=()
    for ((i = 0; i < count; i++)); do
        EXPORT_TARGETS+=("target $i")
        EXPORT_CANDIDATES+=("new$i")
        printf 'new %s\n' "$i" >"new$i"
        if ((mask & (1 << i))); then
            backups=$((backups + 1))
            printf 'old %s\n' "$i" >"old$i"
            command cp "old$i" "target $i"
        fi
    done

    command mkdir plan
    apply_export_candidates "$PWD/plan" 2>log || rc=$?
    # Both callers delete the staging directory, even on failure.
    rm -rf plan
    if ((fault == 0)); then
        [ "$rc" -eq 0 ] || { cat log >&2; fail 'clean export failed'; }
        # Do not silently lose coverage if the implementation changes tools.
        steps=$((1 + backups + 2 * count))
        [ "$step" -eq "$steps" ] || fail "expected $steps mkdir/cp calls, got $step"
    else
        [ "$injected" != none ] || fail 'fault not reached'
        [ "$rc" -ne 0 ] || fail 'export reported success'
    fi
    if [ "$fail_restore" = true ]; then
        grep -Fq 'Export rollback incomplete' log || fail 'missing rollback warning'
        grep -Fq "target 0" log || fail 'missing recovery target'
        grep -Fq "$PWD/plan.backups/0" log || fail 'missing recovery path'
        cmp -s old0 plan.backups/0 || fail 'original backup lost'
    else
        [ ! -e plan.backups ] || fail 'unneeded backups retained'
    fi
    for ((i = 0; i < count; i++)); do
        target="target $i"
        if [ "$fail_restore" = true ] && ((i == 0)); then
            cmp -s new0 "$target" || fail 'restore fault not reached'
            continue
        fi
        expected="new$i"
        if ((fault != 0)); then
            if ((!(mask & (1 << i)))); then
                [ ! -e "$target" ] && [ ! -L "$target" ] || fail "$target should be absent"
                continue
            fi
            expected="old$i"
        fi
        cmp -s "$expected" "$target" || fail "$target should match $expected"
    done
    cd ..
}

# cmd_export can select seven files. Exhaust mixed layouts for small plans.
for ((count = 1; count <= 7; count++)); do
    full=$(((1 << count) - 1))
    first=0
    if ((count > 3)); then first=$full; fi
    for ((mask = first; mask <= full; mask++)); do
        check_case 0
        for ((n = 1; n <= steps; n++)); do check_case "$n"; done
    done
done
# Fail the third target's mkdir or copy, then fail the first restore.
count=3
mask=7
check_case 9 true
check_case 10 true
echo "Export transaction: $cases cases passed"
