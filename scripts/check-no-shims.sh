#!/bin/bash
# Dotfiles run tools from their install paths, never through mise shims.
# Only the code that strips or resolves shims and its smoke fixtures may
# name them. Usage: check-no-shims.sh FILE...
set -eu

allowed='^(sync-agents\.sh|bootstrap\.d/07-node\.sh|scripts/smoke-[^/]+|scripts/check-no-shims\.sh)$'
status=0
for file in "$@"; do
    [[ $file =~ $allowed ]] && continue
    [ -f "$file" ] || continue
    grep -nHIE 'mise/shims|--shims' "$file" || continue
    status=1
done
if [ "$status" -ne 0 ]; then
    echo "[ERROR] Shims are banned; run tools from their install paths (AGENTS.md)." >&2
fi
exit "$status"
