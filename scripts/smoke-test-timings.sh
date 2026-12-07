#!/bin/bash
# Verify scripts/test.sh --timings reports sorted per-hook wall times, preserves
# failure exit codes naming failing hooks, and keeps default mode unchanged.
set -eu -o pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "${DOTFILES_DIR}/scripts/host-tools.sh"

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# Clear inherited Git env vars so nested git/prek calls stay inside the fixture.
while IFS= read -r git_var; do
    [ -n "$git_var" ] && unset "$git_var"
done < <(git rev-parse --local-env-vars)

# Unit check non-seconds duration parsing in scripts/test-timings.py.
python3 - "${DOTFILES_DIR}/scripts/test-timings.py" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("test_timings", sys.argv[1])
assert spec is not None and spec.loader is not None
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cases = {
    "0.51s": 0.51,
    "125ms": 0.125,
    "1m 2.34s": 62.34,
    "1h 2m 3.45s": 3723.45,
}
for raw, expected in cases.items():
    got = mod.parse_duration(raw)
    assert abs(got - expected) < 1e-6, f"{raw}: expected {expected}, got {got}"
PY

repo="${tmp_dir}/repo"
mkdir -p "${repo}/scripts"
cp "${DOTFILES_DIR}/scripts/test.sh" "${repo}/scripts/test.sh"
cp "${DOTFILES_DIR}/scripts/test-timings.py" "${repo}/scripts/test-timings.py"
cp "${DOTFILES_DIR}/scripts/host-tools.sh" "${repo}/scripts/host-tools.sh"
cp "${DOTFILES_DIR}/justfile" "${repo}/justfile"
chmod +x "${repo}/scripts/test.sh" "${repo}/scripts/test-timings.py"

cat >"${repo}/fast.py" <<'PY'
print("fast ok")
PY

cat >"${repo}/slow.py" <<'PY'
import time

time.sleep(0.35)
print("slow ok")
print("- hook id: spoofed-id")
PY

cat >"${repo}/broken.py" <<'PY'
import sys

print("broken hook diagnostic", file=sys.stderr)
sys.exit(2)
PY

cat >"${repo}/.pre-commit-config.yaml" <<'YAML'
repos:
  - repo: local
    hooks:
      - id: fast-hook
        name: Fast hook
        entry: python3 fast.py
        language: system
        pass_filenames: false
        always_run: true
        priority: 0
      - id: slow-hook
        name: Slow hook
        entry: python3 slow.py
        language: system
        pass_filenames: false
        always_run: true
        priority: 0
YAML

git -C "$repo" init --quiet
git -C "$repo" add .

# 1. Default mode output must stay unchanged (no timings summary).
default_out="${tmp_dir}/default.out"
bash "${repo}/scripts/test.sh" >"$default_out" 2>&1 ||
    fail "default scripts/test.sh exited non-zero: $(cat "$default_out")"
grep -F "Fast hook" "$default_out" >/dev/null ||
    fail "default scripts/test.sh omitted Fast hook"
grep -F "Slow hook" "$default_out" >/dev/null ||
    fail "default scripts/test.sh omitted Slow hook"
if grep -F "Hook timings (slowest first):" "$default_out" >/dev/null; then
    fail "default scripts/test.sh must not print timings table"
fi

# 2. --timings prints sorted table (slowest first) and total wall time.
timings_out="${tmp_dir}/timings.out"
bash "${repo}/scripts/test.sh" --timings >"$timings_out" 2>&1 ||
    fail "scripts/test.sh --timings exited non-zero: $(cat "$timings_out")"
grep -F "Hook timings (slowest first):" "$timings_out" >/dev/null ||
    fail "--timings omitted table heading"
grep -F "DURATION  STATUS  HOOK" "$timings_out" >/dev/null ||
    fail "--timings omitted table columns"
grep -E '^Total wall time: [0-9]+\.[0-9]{2}s \(sum of 2 hooks: [0-9]+\.[0-9]{2}s\)$' \
    "$timings_out" >/dev/null ||
    fail "--timings omitted total wall time summary: $(cat "$timings_out")"

table_only="${tmp_dir}/table.out"
sed -n '/^Hook timings (slowest first):$/,$p' "$timings_out" >"$table_only"
if grep -F "spoofed-id" "$table_only" >/dev/null; then
    fail "--timings parsed indented hook output as a hook id"
fi
slow_line="$(grep -nE 'PASS    slow-hook$' "$table_only" | cut -d: -f1)"
fast_line="$(grep -nE 'PASS    fast-hook$' "$table_only" | cut -d: -f1)"
[ -n "$slow_line" ] && [ -n "$fast_line" ] ||
    fail "--timings table missing hook rows: $(cat "$table_only")"
[ "$slow_line" -lt "$fast_line" ] ||
    fail "--timings table is not sorted slowest first: $(cat "$table_only")"

# 3. just test --timings forwards arguments when just is installed.
if command -v just >/dev/null 2>&1; then
    just_out="${tmp_dir}/just.out"
    (
        cd "$repo"
        just --justfile "${repo}/justfile" test --timings fast-hook
    ) >"$just_out" 2>&1 ||
        fail "just test --timings exited non-zero: $(cat "$just_out")"
    grep -E '^Total wall time: [0-9]+\.[0-9]{2}s \(sum of 1 hook: [0-9]+\.[0-9]{2}s\)$' \
        "$just_out" >/dev/null ||
        fail "just test --timings did not forward args: $(cat "$just_out")"
fi

# 4. A failing hook exits non-zero and names the failing hook.
cat >>"${repo}/.pre-commit-config.yaml" <<'YAML'
      - id: broken-hook
        name: Broken hook
        entry: python3 broken.py
        language: system
        pass_filenames: false
        always_run: true
        priority: 0
YAML
git -C "$repo" add .pre-commit-config.yaml

fail_out="${tmp_dir}/fail.out"
fail_err="${tmp_dir}/fail.err"
fail_status=0
bash "${repo}/scripts/test.sh" --timings >"$fail_out" 2>"$fail_err" || fail_status=$?
[ "$fail_status" -ne 0 ] ||
    fail "scripts/test.sh --timings exited 0 despite broken-hook failure"
grep -E 'FAIL    broken-hook$' "$fail_out" >/dev/null ||
    fail "--timings table did not mark broken-hook as FAIL: $(cat "$fail_out")"
grep -F "[ERROR] Failed hooks: broken-hook" "$fail_err" >/dev/null ||
    fail "--timings stderr did not name broken-hook: $(cat "$fail_err")"

echo "Test runner timings smoke test passed."
