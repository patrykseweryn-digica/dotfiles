#!/usr/bin/env -S uv run --no-project --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Exercise the real sync interface in an isolated HOME, without Codex."""

import json
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import tomllib

DEFAULT_TEMPLATE = """model = "repo-model"
model_reasoning_effort = "medium"
service_tier = "default"
[tui]
status_line = ["model", "git-branch"]
[shell_environment_policy.set]
MANAGED = "repo"
[desktop]
enabled = true
"""

COMPLEX_CONFIG = """sandbox_mode = "workspace-write"
model = "local-model"
model_reasoning_effort = "high"
service_tier = "priority"
"quoted.root" = "keep"
[shell_environment_policy]
inherit = "all"
[shell_environment_policy.set]
MANAGED = "live"
LOCAL = "keep"
[tui]
status_line = ["git-branch", "model"]
local = true
[desktop]
enabled = false
local = "keep"
[desktop.local_nested]
keep = true
[projects."/tmp/project.with.dot"]
trust_level = "trusted"
[notice]
hide = true
[hooks]
approved_hookhash = "local-hash"
[mcp_servers.local]
command = "local-server"
[mcp_servers."remote.with.dot"]
url = "https://old.test/mcp"
bearer_token_env_var = "LOCAL_TOKEN"
"""


def prime_selection_cache(repo: Path, cache_root: Path, python_bin: str) -> dict[str, str]:
    env_file = cache_root / "all.env"
    env_file.write_text("DOTFILES_SELECTION=editors,dev,agents,apps,work\n")
    resolved_file = cache_root / "resolved.json"
    probe = subprocess.check_output(
        [
            "bash",
            "-eu",
            "-c",
            """
            export DOTFILES_DIR="$1"
            export DOTFILES_ENV_FILE="$2"
            export DOTFILES_RESOLVED_JSON_FILE="$3"
            export DOTFILES_PYTHON="$4"
            unset DOTFILES_GROUPS_CACHE_ENV DOTFILES_GROUPS_CACHE_SIG \
                DOTFILES_GROUPS_CACHE_GROUPS DOTFILES_GROUPS_CACHE_VALUE \
                DOTFILES_GROUPS_CACHE_MIGRATE DOTFILES_GROUPS_CACHE_OLD \
                DOTFILES_RESOLVED_STATES_FILE DOTFILES_RESOLVED_CACHE_ENV
            source "${DOTFILES_DIR}/scripts/groups.sh"
            paths_load
            groups_export_cache
            "$DOTFILES_PYTHON" -c '
import json, os
keys = [
    "DOTFILES_ENV_FILE",
    "DOTFILES_GROUPS_CACHE_ENV",
    "DOTFILES_GROUPS_CACHE_SIG",
    "DOTFILES_GROUPS_CACHE_GROUPS",
    "DOTFILES_GROUPS_CACHE_VALUE",
    "DOTFILES_GROUPS_CACHE_MIGRATE",
    "DOTFILES_GROUPS_CACHE_OLD",
    "DOTFILES_RESOLVED_JSON_FILE",
    "DOTFILES_RESOLVED_STATES_FILE",
    "DOTFILES_RESOLVED_CACHE_ENV",
]
print(json.dumps({k: os.environ.get(k, "") for k in keys}))
'
            """,
            "prime-cache",
            str(repo),
            str(env_file),
            str(resolved_file),
            python_bin,
        ],
        text=True,
    )
    return json.loads(probe)


def make_fixture(sync: Path, base_env: dict[str, str], root: Path):
    home = root / "home"
    config = home / ".codex/config.toml"
    config.parent.mkdir(parents=True)
    template = home / "settings.toml"
    mcp = home / "mcp.json"
    template.write_text(DEFAULT_TEMPLATE)
    mcp.write_text(
        json.dumps(
            {"remote.with.dot": {"type": "http", "url": "https://example.test/mcp"}}
        )
    )
    env = {
        **base_env,
        "HOME": str(home),
        "CODEX_HOME": str(config.parent),
        "CODEX_CONFIG": str(config),
        "CODEX_SETTINGS_TEMPLATE": str(template),
        "MCP_SERVERS": str(mcp),
    }

    def run(command, answer="", success=True):
        result = subprocess.run(
            [str(sync), "--quiet", command],
            env=env,
            input=answer,
            capture_output=True,
            text=True,
            check=False,
        )
        assert (result.returncode == 0) == success, (
            command,
            result.returncode,
            result.stdout,
            result.stderr,
        )
        return result.stdout + result.stderr

    def read(path=config):
        return tomllib.loads(path.read_text())

    return home, config, template, mcp, run, read


def case_install_and_symlink(sync: Path, base_env: dict[str, str], root: Path):
    home, config, _template, _mcp, run, read = make_fixture(sync, base_env, root)
    missing = run("codex-check", success=False)
    assert str(config) in missing and "codex-install" in missing
    assert not config.exists()
    run("codex-install")
    run("codex-check")

    target = home / "symlink-target.toml"
    target.write_text('sandbox_mode = "workspace-write"\n')
    target_before = target.read_bytes()
    config.unlink()
    config.symlink_to(target)
    run("codex-install")
    assert not config.is_symlink()
    assert target.read_bytes() == target_before
    assert read()["sandbox_mode"] == "workspace-write"


def case_pull_drift_and_mcp(sync: Path, base_env: dict[str, str], root: Path):
    _home, config, template, mcp, run, read = make_fixture(sync, base_env, root)
    config.write_text(COMPLEX_CONFIG)
    before = config.read_bytes()
    original_template = template.read_bytes()
    run("pull-codex-settings", "n\n", success=False)
    assert template.read_bytes() == original_template
    run("pull-codex-settings", "y\n")
    imported = read(template)
    assert imported["model"] == "local-model"
    assert imported["service_tier"] == "priority"
    assert imported["tui"] == {"status_line": ["git-branch", "model"]}
    assert imported["shell_environment_policy"] == {"set": {"MANAGED": "live"}}
    assert imported["desktop"] == {"enabled": False}
    assert set(imported) == {
        "model",
        "model_reasoning_effort",
        "service_tier",
        "tui",
        "shell_environment_policy",
        "desktop",
    }
    assert config.read_bytes() == before
    run("codex-install")
    actual = read()
    assert actual["sandbox_mode"] == "workspace-write"
    assert "sandbox_mode" not in actual["desktop"]
    assert actual["quoted.root"] == "keep"
    assert actual["desktop"]["local_nested"] == {"keep": True}
    assert actual["shell_environment_policy"]["set"]["LOCAL"] == "keep"
    assert actual["projects"]["/tmp/project.with.dot"]["trust_level"] == "trusted"
    assert actual["hooks"]["approved_hookhash"] == "local-hash"
    assert actual["notice"] == {"hide": True}
    assert (
        actual["mcp_servers"]["remote.with.dot"]["bearer_token_env_var"]
        == "LOCAL_TOKEN"
    )
    run("codex-check")
    before = config.read_bytes()
    run("codex-install")
    assert config.read_bytes() == before

    text = (
        config.read_text()
        .replace(
            'model = "local-model"\nmodel_reasoning_effort = "high"',
            "model_reasoning_effort='low'\nmodel='interactive-model'",
        )
        .replace("[desktop]", "\n\n[desktop] # harmless formatting")
    )
    tier = 'service_tier = "priority"\n'
    text = tier + text.replace(tier, "")
    config.write_text(text)
    run("codex-check")
    before = config.read_bytes()
    run("codex-check")
    assert config.read_bytes() == before
    config.write_text(
        text.replace('service_tier = "priority"', 'service_tier = "default"')
    )
    assert "drift" in run("codex-check", success=False)
    run("codex-install")
    assert read()["service_tier"] == "priority"
    assert read()["model"] == "local-model"
    text = config.read_text()
    config.write_text(
        text.replace('["git-branch", "model"]', '["model", "git-branch"]')
    )
    run("codex-check", success=False)
    run("codex-install")

    # Old managed names disappear; unrelated servers remain local.
    mcp.write_text("{}")
    run("codex-install")
    assert read()["mcp_servers"] == {"local": {"command": "local-server"}}
    run("codex-check")


def case_invalid_toml(sync: Path, base_env: dict[str, str], root: Path):
    _home, config, template, _mcp, run, _read = make_fixture(sync, base_env, root)
    config.write_text(COMPLEX_CONFIG)
    valid_config = config.read_bytes()
    valid_template = template.read_bytes()
    for broken in (config, template):
        broken.write_text("[invalid\n")
        before_config, before_template = config.read_bytes(), template.read_bytes()
        for command in ("codex-install", "codex-check", "pull-codex-settings"):
            message = run(command, "y\n", success=False)
            assert "TOML" in message and str(broken) in message
            assert config.read_bytes() == before_config
            assert template.read_bytes() == before_template
        config.write_bytes(valid_config)
        template.write_bytes(valid_template)


def case_quoted_dotted(sync: Path, base_env: dict[str, str], root: Path):
    _home, config, template, mcp, run, _read = make_fixture(sync, base_env, root)
    mcp.write_text("{}")
    config.write_text(COMPLEX_CONFIG)
    # Equivalent quoted/dotted syntax must retain its structural meaning.
    template.write_text('"desktop"."enabled" = false\n')
    run("codex-install")
    run("codex-check")
    before = template.read_bytes()
    run("pull-codex-settings")
    assert template.read_bytes() == before


def main():
    repo = Path(__file__).resolve().parents[1]
    sync = repo / "sync-agents.sh"
    cache = os.environ.get("UV_CACHE_DIR") or subprocess.check_output(
        ["uv", "cache", "dir"], text=True
    ).strip()
    python_dir = os.environ.get("UV_PYTHON_INSTALL_DIR") or subprocess.check_output(
        ["uv", "python", "dir"], text=True
    ).strip()
    python_bin = os.environ.get("DOTFILES_PYTHON") or sys.executable
    with tempfile.TemporaryDirectory(prefix="codex-settings-") as temporary:
        temp_root = Path(temporary)
        cache_env = prime_selection_cache(repo, temp_root, python_bin)
        base_env = {
            **os.environ,
            **cache_env,
            "DOTFILES_PYTHON": python_bin,
            "UV_CACHE_DIR": cache,
            "UV_PYTHON_INSTALL_DIR": python_dir,
        }
        cases = [
            ("install_and_symlink", case_install_and_symlink),
            ("pull_drift_and_mcp", case_pull_drift_and_mcp),
            ("invalid_toml", case_invalid_toml),
            ("quoted_dotted", case_quoted_dotted),
        ]
        with ThreadPoolExecutor(max_workers=len(cases)) as pool:
            futures = [
                pool.submit(fn, sync, base_env, temp_root / name)
                for name, fn in cases
            ]
            for future in futures:
                future.result()
    print("[INFO] Codex settings smoke test passed")


if __name__ == "__main__":
    main()
