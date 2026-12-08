#!/bin/bash
# Check Pi types, lint and regressions. Install the locked development
# dependencies first when they are missing or do not match the lockfile.
set -euo pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pi_dir="${DOTFILES_DIR}/config/pi"
stamp="${pi_dir}/node_modules/.dotfiles-lock-sum"

lock_sum="$(cat "${pi_dir}/package.json" "${pi_dir}/package-lock.json" |
    cksum)"
if [ ! -f "$stamp" ] || [ "$(cat "$stamp")" != "$lock_sum" ]; then
    echo "[INFO] Installing Pi development dependencies from package-lock.json"
    npm --prefix "$pi_dir" ci --ignore-scripts --no-audit --no-fund
    printf '%s\n' "$lock_sum" >"$stamp"
fi

# Run typecheck, lint, formatting, and the three Node smoke suites in parallel.
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
bin_dir="${pi_dir}/node_modules/.bin"

pids=()
labels=()
logs=()

run_check() {
    local label="$1"
    shift
    local idx="${#pids[@]}"
    local log_file="${tmp_dir}/${idx}.log"
    labels+=("$label")
    logs+=("$log_file")
    (
        cd "$DOTFILES_DIR"
        "$@"
    ) >"$log_file" 2>&1 &
    pids+=("$!")
}

run_check "tsc" "$bin_dir/tsc" --project "${pi_dir}/tsconfig.json" --noEmit
run_check "eslint" "$bin_dir/eslint" --config config/pi/eslint.config.mjs \
    config/pi/extensions config/pi/eslint.config.mjs scripts/smoke-pi-*.mjs
run_check "prettier" "$bin_dir/prettier" --check \
    'config/pi/*.{json,mjs}' '!config/pi/settings.json' \
    'config/pi/extensions/*.ts' 'config/pi/themes/*.json' 'scripts/smoke-pi-*.mjs'
run_check "smoke-pi-title" node scripts/smoke-pi-title.mjs
run_check "smoke-pi-config" node scripts/smoke-pi-config.mjs
run_check "smoke-pi-pr-ci-watch" node scripts/smoke-pi-pr-ci-watch.mjs

status=0
for ((i = 0; i < ${#pids[@]}; i++)); do
    rc=0
    wait "${pids[$i]}" || rc=$?
    if [ "$rc" -ne 0 ]; then
        [ "$status" -ne 0 ] || status="$rc"
        echo "[ERROR] Pi check '${labels[$i]}' failed (exit ${rc}):" >&2
        cat "${logs[$i]}" >&2
    elif [ -s "${logs[$i]}" ]; then
        cat "${logs[$i]}"
    fi
done
exit "$status"
