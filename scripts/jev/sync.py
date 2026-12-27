# /// script
# requires-python = ">=3.11"
# dependencies = ["tomlkit==0.13.2"]
# ///
"""Install the local Jev runtime and merge only Jev into Grok and Kimi."""

import json
import os
import stat
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

SOURCE = Path(__file__).resolve().parent
INSTALL = Path.home() / ".local/share/jev-mcp"
VENV = INSTALL / ".venv"
SERVER = INSTALL / "server.py"
LOCK = VENV / "requirements.txt"


def key_warning() -> str:
    """Check local metadata only. Never fetch the password or contact TypeSafe."""
    if sys.platform == "darwin":
        unavailable = "Jev: cannot check Keychain item jev-mcp (account typesafe)."
        try:
            result = subprocess.run(
                [
                    "/usr/bin/security",
                    "find-generic-password",
                    "-s",
                    "jev-mcp",
                    "-a",
                    "typesafe",
                ],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=3,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            return unavailable
        if result.returncode == 44:  # errSecItemNotFound
            return (
                "Jev: add your TypeSafe API key in Keychain Access "
                "as jev-mcp (account typesafe)."
            )
        return "" if result.returncode == 0 else unavailable

    path = Path.home() / ".config/jev-mcp/api-key"
    try:
        info = path.lstat()
    except FileNotFoundError:
        return (
            "Jev: save your TypeSafe API key in ~/.config/jev-mcp/api-key (mode 600)."
        )
    except OSError:
        return "Jev: cannot check ~/.config/jev-mcp/api-key. Check its permissions."
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_uid != os.getuid()
        or stat.S_IMODE(info.st_mode) != 0o600
        or not info.st_size
    ):
        return (
            "Jev: ~/.config/jev-mcp/api-key must be a nonempty regular file "
            "you own (mode 600)."
        )
    return ""


def write_atomic(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
        tmp = Path(file.name)
        file.write(data)
    try:
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)


def runtime(apply: bool) -> bool:
    """Compare local copies without invoking uv or contacting a registry on status."""
    if any(path.is_symlink() for path in (INSTALL, VENV, SERVER, LOCK)):
        raise ValueError("Unexpected Jev install symlink")
    if (VENV.exists() or SERVER.exists()) and not LOCK.is_file():
        raise ValueError("Refusing to overwrite an unmanaged Jev installation")
    requirements = SOURCE / "requirements.txt"
    python = VENV / "bin/python"
    try:
        script = (SOURCE / "server.py").read_bytes()
        pins = requirements.read_bytes()
        deps = not (
            os.access(python, os.X_OK) and LOCK.is_file() and LOCK.read_bytes() == pins
        )
        code = not SERVER.is_file() or SERVER.read_bytes() != script
    except OSError:
        sys.exit("Cannot read Jev server or dependency files")
    if not apply or not (deps or code):
        return deps or code
    INSTALL.mkdir(parents=True, exist_ok=True, mode=0o700)
    if deps:
        if not python.is_file():
            subprocess.run(
                ["uv", "venv", "--quiet", "--python", "3.13", VENV], check=True
            )
        # A failed first sync must remain repairable on the next run.
        write_atomic(LOCK, b"")
        subprocess.run(
            [
                "uv",
                "pip",
                "sync",
                "--quiet",
                "--python",
                python,
                "--require-hashes",
                "--only-binary",
                ":all:",
                requirements,
            ],
            check=True,
        )
        write_atomic(LOCK, pins)
    if code:
        write_atomic(SERVER, script)
    return False


def config_change(path: Path, command: dict, apply: bool) -> bytes | None:
    if path.is_symlink():
        raise ValueError("Refusing to replace a symlink")
    is_toml = path.suffix == ".toml"
    try:
        raw = path.read_text() if path.exists() else ("" if is_toml else "{}")
        config = tomllib.loads(raw) if is_toml else json.loads(raw)
    except (OSError, ValueError):
        sys.exit(f"Cannot read or parse {path.name}")
    servers = config.setdefault("mcp_servers" if is_toml else "mcpServers", {})
    live = servers.get("jev", {})
    if not isinstance(live, dict):
        raise TypeError("Invalid Jev server")
    desired = dict(live)
    for key in ("url", "type", "transport"):
        desired.pop(key, None)
    desired.update(command)
    if is_toml:
        desired.setdefault("enabled", True)
    if desired == live:
        return None
    if not apply:
        return b""
    servers["jev"] = desired
    if is_toml:
        import tomlkit

        doc = tomlkit.loads(raw)
        doc.setdefault("mcp_servers", {})["jev"] = desired
        rendered = tomlkit.dumps(doc)
        if tomllib.loads(rendered) != config:
            raise ValueError("Grok configuration changed during serialization")
        return rendered.encode()
    return (json.dumps(config, indent=2, ensure_ascii=False) + "\n").encode()


def main() -> int:
    action, inventory, *targets = sys.argv[1:]
    apply = action == "install"
    if action == "plan" and (warning := key_warning()):
        print(warning)
    try:
        entry = json.loads(Path(inventory).read_text())["jev"]
        command = {"command": entry["command"], "args": entry["args"]}
    except (OSError, ValueError, KeyError, TypeError):
        sys.exit("Invalid Jev MCP inventory")
    files = {
        "grok": Path(os.environ.get("GROK_HOME") or Path.home() / ".grok")
        / "config.toml",
        "kimi": Path(os.environ.get("KIMI_CODE_HOME") or Path.home() / ".kimi-code")
        / "mcp.json",
    }
    changes = {}
    for name in targets:
        if name in files:
            try:
                data = config_change(files[name], command, apply)
            except (OSError, ValueError, AttributeError, TypeError):
                print(f"Invalid or unreadable {name} MCP config", file=sys.stderr)
                return 1
            if data is not None:
                changes[name] = data
    if runtime(apply) or (changes and not apply):
        return 2
    for name, data in changes.items():
        write_atomic(files[name], data)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(
            f"Jev setup failed ({type(error).__name__}). Check the install directory and inventory."
        )
