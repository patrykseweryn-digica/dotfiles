"""Exercise both public menus on a PTY without installing anything."""

import errno
import os
import pty
import re
import select
import signal
import subprocess
import sys
import tempfile
import termios
import time
from contextlib import suppress
from pathlib import Path
from unittest.mock import patch

from cli_operations import Operation, Result, execute
from cli_workflow import Workflow, suggestion
from machine_status import Check, Report


def drive(root, runner, *steps, size=(24, 80), no_color=False):
    env = {
        "PATH": os.environ["PATH"],
        "HOME": str(root),
        "TERM": "xterm-256color",
        "DOTFILES_PYTHON": sys.executable,
        "DOTFILES_ENV_FILE": str(root / ".env"),
        "HAS_SUDO": "false",
        "DOTFILES_SCREEN": "no",
        "PYTHONUTF8": "1",
    }
    if no_color:
        env["NO_COLOR"] = "1"
    master, slave = pty.openpty()
    termios.tcsetwinsize(slave, size)
    deadline = time.monotonic() + 10
    output = b""
    try:
        process = subprocess.Popen(
            runner,
            cwd=root,
            env=env,
            start_new_session=True,
            stdin=slave,
            stdout=slave,
            stderr=slave,
        )
        os.close(slave)
        try:
            for prompt, keys in (*steps, (None, None)):
                start = len(output)
                while prompt is None or prompt not in output[start:]:
                    remaining = max(0, deadline - time.monotonic())
                    if not select.select([master], [], [], remaining)[0]:
                        raise AssertionError((runner, "timeout", prompt, output[-500:]))
                    try:
                        chunk = os.read(master, 8192)
                    except OSError as exc:
                        if exc.errno != errno.EIO:
                            raise
                        chunk = b""
                    if not chunk:
                        assert prompt is None, (runner, prompt, output[-500:])
                        break
                    output += chunk
                if keys:
                    os.write(master, keys)
            assert process.wait(timeout=2) == 0, output[-500:]
        finally:
            with suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            process.wait()
    finally:
        os.close(master)
    if no_color:
        # Allow emphasis and resets, but no foreground/background colors.
        for sgr in re.findall(rb"\033\[([\d;]*)m", output):
            for code in map(int, filter(None, sgr.split(b";"))):
                assert not (
                    30 <= code <= 38 or 40 <= code <= 48 or 90 <= code <= 107
                ), sgr
    return output


def check(root, runner):
    calls = root / "calls"
    config = root / ".env"
    original = "DOTFILES_SELECTION=apps\n"
    config.write_text(original)
    calls.write_text("")
    preview = b"Compare with the local repo"
    drive(
        root,
        runner,
        (preview, b"\033[B"),
        (b"explain skipped items", b"?"),
        (b"New machine?", b"?"),
        (b"explain skipped items", b"kk\r"),
        (b"pre-commit checks", b"\033"),
        (b"rebuild the architecture", b"j\r"),
        no_color=True,
    )
    assert calls.read_text() == "status\n"
    install = [(preview, b"jj\r"), (f"Run {runner} install?".encode(), b"\033")]
    drive(root, runner, *install, (b"Select", b"q"))
    assert calls.read_text() == "status\n"
    drive(root, runner, install[0], (install[1][0], b"y"))
    assert calls.read_text() == "status\ninstall\n"
    # Category selection must reach the same exporter through both runners.
    drive(root, runner, (preview, b"jjjjjj\r"), (b"y Yes", b"y"))
    assert calls.read_text().splitlines()[-1] == "export settings"
    calls.write_text("status\ninstall\n")

    for answer in (b"n", b"y"):
        drive(
            root,
            [runner, "configure"],
            (b"Enter Review", b"\033OF \r"),
            (b"Save selection?", answer + b"\r"),
        )
        expected = original if answer == b"n" else "DOTFILES_SELECTION=apps,work\n"
        assert config.read_text() == expected
        assert calls.read_text() == "status\ninstall\n"
    # A directional picker must not invert the requested operation.
    drive(
        root,
        runner,
        (preview, b"kkk\r"),
        (f"Run {runner} enable?".encode(), b"y"),
        (b"Space Enable", b"\033OF \r"),
    )
    assert config.read_text() == "DOTFILES_SELECTION=apps,work\n"
    assert calls.read_text() == "status\ninstall\n"
    drive(
        root,
        runner,
        (preview, b"kk\r"),
        (f"Run {runner} disable?".encode(), b"y"),
        (b"Space Disable", b"\033OF \r"),
    )
    assert config.read_text() == original
    drive(root, [runner, "disable"], (b"Space Disable", b"\033OF \r"))
    assert config.read_text() == original
    assert calls.read_text() == "status\ninstall\n"
    small = drive(root, runner, size=(8, 40))
    assert b"Single path:" in small and f"{runner} configure".encode() in small


def check_grouped(root, runner):
    # Exercise the new menu with the real dispatcher and isolated recipe stubs.
    start = [
        sys.executable,
        "-c",
        (
            "import sys; sys.path.insert(0, 'scripts'); "
            "from task_menu import run_menu; sys.exit(run_menu(sys.argv[1], sys.argv[1]))"
        ),
        runner,
    ]
    calls = root / "calls"
    calls.write_text("")
    (root / ".env").write_text("DOTFILES_SELECTION=apps\n")
    (root / "scripts/doctor.sh").write_text("""#!/bin/bash
if [ "${DOTFILES_STATUS_FORMAT:-}" != records ]; then
    echo "status $*" >>calls
elif [ -e exported ]; then
    printf 'REPORT\\tnone\\tdirty\\tfalse\\tapps\\nPASS\\tsettings\\tOK\\n'
else
    printf 'REPORT\\texport\\tclean\\tfalse\\tapps\\nEXPORT\\tsettings\\tLocal theme\\n'
fi
""")
    down, up, enter, esc = b"\033[B", b"\033[A", b"\r", b"\033"
    home = b"Choose a task"
    drive(
        root,
        start,
        (home, b"exa"),
        (b"agents/mcp/exa", b"?"),
        (b"enable", b"?"),
        (b"Enter Enable", esc),
        (b"type a name", esc),
        (home, esc),
        no_color=True,
    )
    assert not calls.read_text()
    drive(
        root,
        start,
        (home, enter),
        (b"Local theme", b"\033[C"),
        (b"Settings and hooks", enter),
        (b"status finished", esc),
        (home, esc),
    )
    assert calls.read_text() == "status settings\n"
    drive(
        root,
        start,
        (home, down + enter),
        (b"Choose components", up),
        (b"Save local changes to the repo before", enter + esc),
        (home, esc),
    )
    assert calls.read_text() == "status settings\n"
    (root / "sync-agents.sh").write_text(
        '#!/bin/sh\necho "$*" >>calls\ntouch exported\n'
    )
    drive(
        root,
        start,
        (home, enter),
        (b"Local theme", down + b"\033[C"),
        (b"Settings and hooks", enter),
        (b"Commit or stash", down + enter + esc),
        (home, esc),
    )
    assert calls.read_text() == "status settings\nexport settings\n"
    (root / "exported").unlink()
    (root / "scripts/test.sh").write_text("#!/bin/sh\necho test >>calls\nexit 1\n")
    (root / "scripts/build-architecture.py").write_text(
        'with open("calls", "a") as out: print("map", file=out)\n'
    )
    drive(
        root,
        start,
        (home, up + enter),
        (b"Run repository checks", enter),
        (b"test failed", down + enter),
        (b"architecture finished", esc),
        (home, esc),
    )
    assert calls.read_text().splitlines()[-2:] == ["test", "map"]
    drive(
        root,
        start,
        (home, b"apps/dev/vscode?"),
        (b"disable", b"?" + enter),
        (b"disable finished", esc),
        (b"type a name", esc),
        (home, esc),
    )
    assert "-apps/dev/vscode" in (root / ".env").read_text()
    assert "install" not in calls.read_text()


def check_workflow():
    addition = Check("EXPORT", "settings", "Local theme")
    pending = Report("export", "clean", False, "", (addition,))
    dirty = Report("none", "dirty", False, "", ())
    ready = Report("sync", "clean", False, "", ())
    export = Operation("export", "settings")
    sync = Operation("sync")
    session = Workflow("just", "just")
    with (
        patch("cli_workflow.inspect_machine") as inspect,
        patch("cli_workflow.execute") as run,
    ):
        inspect.return_value = pending
        assert suggestion(session.report()) == "export"
        assert session.perform(sync).error
        run.assert_not_called()
        run.return_value = Result(export, 0)
        assert session.perform(export).exit_code == 0
        run.assert_called_once_with("just", "just", export)
        inspect.return_value = dirty
        assert suggestion(session.report()) == "git"
        assert session.perform(sync).error
        assert session.perform(export).error
        assert run.call_count == 1
        # Refresh after the user handles Git outside the menu.
        inspect.return_value = ready
        run.return_value = Result(Operation("status"), 0)
        session.perform(Operation("status"))
        assert suggestion(session.report()) == "sync"
        run.return_value = Result(sync, 1)
        assert session.perform(sync).exit_code == 1
        inspect.return_value = None
        assert session.report() is None and session.perform(sync).error
        assert run.call_count == 3


check_workflow()
for action, argument, make_arg in (
    ("status", "tools", "ARGS=tools"),
    ("disable", "agents/mcp/exa", "path=agents/mcp/exa"),
):
    op = Operation(action, argument)
    assert op.args("just") == [action, argument]
    assert op.args("make") == [action, make_arg]
assert Operation("export", "settings").args("make") == ["export-settings"]
assert execute("/usr/bin/false", "just", Operation("status")).exit_code != 0

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / "scripts").mkdir()
    for name in (
        "Makefile",
        "justfile",
        "scripts/cli.sh",
        "scripts/menu.sh",
        "scripts/menu.py",
        "scripts/cli_operations.py",
        "scripts/cli_workflow.py",
        "scripts/machine_status.py",
        "scripts/task_menu.py",
        "scripts/groups.sh",
        "scripts/install-tree.py",
        "scripts/install_tree",
    ):
        (root / name).symlink_to(Path(name).resolve())
    for name, action in (
        ("install.sh", "install"),
        ("scripts/doctor.sh", "status"),
        ("scripts/sync-local.sh", "sync"),
        ("sync-agents.sh", '"$*"'),
    ):
        script = root / name
        script.write_text(f"#!/bin/sh\necho {action} >> calls\n")
        script.chmod(0o700)
    for runner in ("just", "make"):
        check(root, runner)
        print(f"{runner} menu passed")
    for runner in ("just", "make"):
        check_grouped(root, runner)
        print(f"{runner} grouped menu passed")
