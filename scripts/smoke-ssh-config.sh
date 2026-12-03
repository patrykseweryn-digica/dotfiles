#!/bin/bash
set -eu

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${DOTFILES_DIR}/scripts/host-tools.sh"

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

write_ssh_stubs() {
    local stub_dir="$1"

    cat > "${stub_dir}/ssh-keygen" <<'STUB'
#!/bin/sh
key_path=""
comment=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -f)
            shift
            key_path="$1"
            ;;
        -C)
            shift
            comment="$1"
            ;;
    esac
    shift
done
[ -n "$key_path" ] || exit 1
printf 'private key\n' > "$key_path"
printf 'ssh-ed25519 test %s\n' "$comment" > "${key_path}.pub"
STUB

    cat > "${stub_dir}/ssh-agent" <<'STUB'
#!/bin/sh
printf 'SSH_AUTH_SOCK=/tmp/dotfiles-smoke-agent.sock; export SSH_AUTH_SOCK;\n'
printf 'SSH_AGENT_PID=12345; export SSH_AGENT_PID;\n'
STUB

    cat > "${stub_dir}/ssh-add" <<'STUB'
#!/bin/sh
printf 'ssh-add %s\n' "$*" >> "$SSH_LOG"
STUB

    chmod +x "${stub_dir}/ssh-keygen" "${stub_dir}/ssh-agent" "${stub_dir}/ssh-add"
}

run_ssh_install() {
    local home_dir="$1"
    local mode="${2:-prepend}"
    local log_file="$3"
    local env_file="${4:-$WORK_ENV}"
    local work_email="${5-work@example.com}"

    (
        unset WORK_EMAIL
        export HOME="$home_dir"
        export PATH="${STUB_DIR}:${SMOKE_BASE_PATH}"
        export SSH_LOG="$log_file"
        export DOTFILES_SSH_CONFIG_MODE="$mode"
        export DOTFILES_ENV_FILE="$env_file"
        if [ -n "$work_email" ]; then
            "${DOTFILES_DIR}/ssh.sh" "test@example.com" "$work_email" > "${log_file}.out" 2>&1
        else
            "${DOTFILES_DIR}/ssh.sh" "test@example.com" > "${log_file}.out" 2>&1
        fi
    )
}

assert_personal_key_created() {
    local home_dir="$1"

    [ -f "${home_dir}/.ssh/id_ed25519" ] || fail "missing personal key"
    [ -f "${home_dir}/.ssh/id_ed25519.pub" ] || fail "missing personal public key"
}

assert_work_key_created() {
    local home_dir="$1"

    [ -f "${home_dir}/.ssh/id_ed25519_work" ] || fail "missing work key"
    [ -f "${home_dir}/.ssh/id_ed25519_work.pub" ] || fail "missing work public key"
}

assert_dotfiles_linked() {
    local home_dir="$1"
    local link_path="${home_dir}/.ssh/config.d/dotfiles.conf"

    [ -L "$link_path" ] || fail "missing dotfiles ssh config link"
    [ "$(readlink "$link_path")" = "${DOTFILES_DIR}/config/ssh/config" ] || fail "dotfiles ssh config link points elsewhere"
    [ -f "${home_dir}/.ssh/config.d/local.conf" ] || fail "missing local ssh config placeholder"
}

assert_work_host_linked() {
    local home_dir="$1"
    local link_path="${home_dir}/.ssh/config.d/work.conf"

    [ -L "$link_path" ] || fail "missing work ssh config link"
    [ "$(readlink "$link_path")" = "${DOTFILES_DIR}/config/ssh/work.conf" ] || fail "work ssh config link points elsewhere"
    grep -Fq "Host github-work" "$link_path" || fail "work ssh config missing Host github-work"
}

assert_no_keys_added_during_install() {
    local log_file="$1"

    [ ! -s "$log_file" ] || fail "ssh.sh should not load keys directly"
}

tmp_dir="$(mktemp -d)"
cleanup() {
    rm -rf "$tmp_dir"
}
trap cleanup EXIT
set_smoke_base_path "$tmp_dir"

STUB_DIR="${tmp_dir}/stubs"
mkdir -p "$STUB_DIR"
write_ssh_stubs "$STUB_DIR"

WORK_ENV="${tmp_dir}/work.env"
PERSONAL_ENV="${tmp_dir}/personal.env"
printf 'DOTFILES_SELECTION=work/identity\n' >"$WORK_ENV"
printf 'DOTFILES_SELECTION=\n' >"$PERSONAL_ENV"

# No existing ~/.ssh/config with work/identity selected: personal + work keys and hosts.
home_no_config="${tmp_dir}/home-no-config"
mkdir -p "$home_no_config"
run_ssh_install "$home_no_config" prepend "${tmp_dir}/no-config.log" "$WORK_ENV" "work@example.com"
assert_personal_key_created "$home_no_config"
assert_work_key_created "$home_no_config"
assert_dotfiles_linked "$home_no_config"
assert_work_host_linked "$home_no_config"
assert_no_keys_added_during_install "${tmp_dir}/no-config.log"
[ "$(cat "${home_no_config}/.ssh/config")" = "Include config.d/*.conf" ] || fail "missing generated ssh config stub"

# Without work/identity selected and without WORK_EMAIL: personal only, no work key or host.
home_personal="${tmp_dir}/home-personal"
mkdir -p "$home_personal"
run_ssh_install "$home_personal" prepend "${tmp_dir}/personal.log" "$PERSONAL_ENV" ""
assert_personal_key_created "$home_personal"
assert_dotfiles_linked "$home_personal"
assert_no_keys_added_during_install "${tmp_dir}/personal.log"
[ ! -e "${home_personal}/.ssh/id_ed25519_work" ] || fail "unexpected work key without work/identity"
[ ! -e "${home_personal}/.ssh/id_ed25519_work.pub" ] || fail "unexpected work public key without work/identity"
[ ! -e "${home_personal}/.ssh/config.d/work.conf" ] && [ ! -L "${home_personal}/.ssh/config.d/work.conf" ] ||
    fail "unexpected work.conf without work/identity"
if grep -Rq "github-work\|id_ed25519_work" "${home_personal}/.ssh"; then
    fail "unexpected employer SSH host or key reference without work/identity"
fi
grep -Fq "[SKIP] Employer SSH key and host (work/identity): not selected" "${tmp_dir}/personal.log.out" ||
    fail "missing skip reason for unselected work/identity"

# With work/identity selected and WORK_EMAIL missing: fail clearly.
home_missing_email="${tmp_dir}/home-missing-email"
mkdir -p "$home_missing_email"
if run_ssh_install "$home_missing_email" prepend "${tmp_dir}/missing-email.log" "$WORK_ENV" ""; then
    fail "ssh.sh succeeded with work/identity selected and WORK_EMAIL unset"
fi
grep -Fq "WORK_EMAIL is required for work/identity" "${tmp_dir}/missing-email.log.out" ||
    fail "ssh.sh did not explain that WORK_EMAIL is required for work/identity"
[ ! -e "${home_missing_email}/.ssh" ] || fail "ssh.sh wrote ~/.ssh despite missing WORK_EMAIL"

# Existing config with Include: preserve it.
home_include="${tmp_dir}/home-include"
mkdir -p "${home_include}/.ssh"
cat > "${home_include}/.ssh/config" <<'EOF'
Host example
  HostName example.com
Include config.d/*.conf
EOF
run_ssh_install "$home_include" prepend "${tmp_dir}/include.log" "$WORK_ENV" "work@example.com"
assert_no_keys_added_during_install "${tmp_dir}/include.log"
grep -q "Host example" "${home_include}/.ssh/config" || fail "existing include config was not preserved"
if ls "${home_include}/.ssh"/config.backup.* >/dev/null 2>&1; then
    fail "existing include config should not be backed up"
fi

# Existing config without Include: default mode prepends Include and backs up old config.
home_prepend="${tmp_dir}/home-prepend"
mkdir -p "${home_prepend}/.ssh"
cat > "${home_prepend}/.ssh/config" <<'EOF'
Host legacy
  HostName legacy.example.com
EOF
run_ssh_install "$home_prepend" prepend "${tmp_dir}/prepend.log" "$WORK_ENV" "work@example.com"
assert_no_keys_added_during_install "${tmp_dir}/prepend.log"
grep -Fq "Include config.d/*.conf" "${home_prepend}/.ssh/config" || fail "default mode did not add config.d include"
grep -q "Host legacy" "${home_prepend}/.ssh/config" || fail "default mode did not preserve existing config body"
ls "${home_prepend}/.ssh"/config.backup.* >/dev/null 2>&1 || fail "default mode did not back up old config"

# Explicit preserve: leave existing config inactive, but only when requested.
home_preserve="${tmp_dir}/home-preserve"
mkdir -p "${home_preserve}/.ssh"
cat > "${home_preserve}/.ssh/config" <<'EOF'
Host legacy
  HostName legacy.example.com
EOF
run_ssh_install "$home_preserve" preserve "${tmp_dir}/preserve.log" "$WORK_ENV" "work@example.com"
assert_no_keys_added_during_install "${tmp_dir}/preserve.log"
grep -q "Host legacy" "${home_preserve}/.ssh/config" || fail "preserve mode should preserve existing config"
if grep -Fq "Include config.d/*.conf" "${home_preserve}/.ssh/config"; then
    fail "preserve mode should not add config.d include"
fi
if ls "${home_preserve}/.ssh"/config.backup.* >/dev/null 2>&1; then
    fail "preserve mode should not back up existing config"
fi
grep -q "Dotfiles SSH config is linked but not active" "${tmp_dir}/preserve.log.out" || fail "preserve mode should warn about inactive config"

# Explicit replace: back up old config and write include stub.
home_replace="${tmp_dir}/home-replace"
mkdir -p "${home_replace}/.ssh"
cat > "${home_replace}/.ssh/config" <<'EOF'
Host old
  HostName old.example.com
EOF
run_ssh_install "$home_replace" replace "${tmp_dir}/replace.log" "$WORK_ENV" "work@example.com"
assert_no_keys_added_during_install "${tmp_dir}/replace.log"
[ "$(cat "${home_replace}/.ssh/config")" = "Include config.d/*.conf" ] || fail "replace mode did not write ssh config stub"
ls "${home_replace}/.ssh"/config.backup.* >/dev/null 2>&1 || fail "replace mode did not back up old ssh config"

echo "[INFO] ssh config smoke test passed"
