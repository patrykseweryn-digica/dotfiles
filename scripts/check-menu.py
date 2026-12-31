"""Exercise both public menus on a PTY without installing anything."""

import errno
import json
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
from task_menu import LABELS, Menu


def drive(root, runner, *steps, size=(24, 80), no_color=False, code=0):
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
            assert process.wait(timeout=2) == code, output[-500:]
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
    for answer in (b"n", b"y"):
        drive(
            root,
            [runner, "configure"],
            (b"Enter Review", b"\033OF \r"),
            (b"Save selection?", answer + b"\r"),
        )
        expected = original if answer == b"n" else "DOTFILES_SELECTION=apps,work\n"
        assert config.read_text() == expected
        assert not calls.read_text()
    # Direct pickers still allow only their own direction.
    drive(root, [runner, "enable"], (b"Space Enable", b"\033OF \r"))
    assert config.read_text() == "DOTFILES_SELECTION=apps,work\n"
    drive(root, [runner, "disable"], (b"Space Disable", b"\033OF \r"))
    assert config.read_text() == original
    drive(root, [runner, "disable"], (b"Space Disable", b"\033OF \r"))
    assert config.read_text() == original
    assert not calls.read_text()
    small = drive(root, runner, size=(8, 40))
    assert b"Single path:" in small and f"{runner} configure".encode() in small


def check_grouped(root, runner):
    calls = root / "calls"
    calls.write_text("")
    (root / ".env").write_text("DOTFILES_SELECTION=apps\n")
    (root / "scripts/doctor.sh").write_text("""#!/bin/bash
if [ "${DOTFILES_STATUS_FORMAT:-}" != records ]; then
    echo "status $*" >>calls
    printf 'REPORT\\texport\\tclean\\tfalse\\tapps\\nEXPORT\\tsettings\\tLocal theme\\nEND\\t1\\n' >&"${DOTFILES_STATUS_FORMAT#menu:}"
elif grep -q -- '-apps/dev/vscode' .env; then
    printf 'REPORT\\tnone\\tclean\\tfalse\\tapps,-apps/dev/vscode\\nPASS\\tsettings\\tOK\\n'
elif [ -e exported ]; then
    printf 'REPORT\\tnone\\tdirty\\tfalse\\tapps\\nPASS\\tsettings\\tOK\\n'
elif [ ! -s .env ]; then
    printf 'REPORT\\texport\\tclean\\ttrue\\t\\nEXPORT\\tsettings\\tLocal theme\\n'
else
    printf 'REPORT\\texport\\tclean\\tfalse\\tapps\\nEXPORT\\tsettings\\tLocal theme\\n'
fi
""")
    down, up, enter, esc = b"\033[B", b"\033[A", b"\r", b"\033"
    home = b"Choose a task"
    drive(
        root,
        runner,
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
        runner,
        (home, enter),
        (b"Local theme", b"\033[C"),
        (b"Settings and hooks", enter),
        (b"status finished", esc),
        (home, esc),
    )
    assert calls.read_text() == "status settings\n"
    drive(
        root,
        runner,
        (home, down + enter),
        (b"Choose components", up),
        (b"Save local changes to the repo before", enter + esc),
        (home, esc),
    )
    assert calls.read_text() == "status settings\n"
    (root / "sync-agents.sh").write_text(
        '#!/bin/sh\necho "$*" >>calls\ntouch exported\n'
    )
    # First setup must point to an export that Enter can actually run.
    (root / ".env").write_text("")
    drive(
        root,
        runner,
        (b"Next: Save local changes to the repo", enter),
        (b"Local theme", down + b"\033[C"),
        (b"Settings and hooks", enter),
        (b"Commit or stash", down + enter + esc),
        (home, esc),
    )
    assert calls.read_text() == "status settings\nexport settings\n"
    (root / "exported").unlink()
    (root / ".env").write_text("DOTFILES_SELECTION=apps\n")
    (root / "scripts/test.sh").write_text("#!/bin/sh\necho test >>calls\nexit 1\n")
    (root / "scripts/build-architecture.py").write_text(
        'with open("calls", "a") as out: print("map", file=out)\n'
    )
    drive(
        root,
        runner,
        (home, up + enter),
        (b"Run repository checks", enter),
        (b"test failed", down + enter),
        (b"architecture finished", esc),
        (home, esc),
    )
    assert calls.read_text().splitlines()[-2:] == ["test", "map"]
    drive(
        root,
        runner,
        (home, b"apps/dev/vscode?"),
        (b"disable", b"?" + enter),
        (b"Disabled apps/dev/vscode.", b"?"),
        (b"enable", b"?" + esc),
        (b"type a name", esc),
        (home, esc),
    )
    assert "-apps/dev/vscode" in (root / ".env").read_text()
    assert "install" not in calls.read_text()
    # Browsing opens one level at a time and Esc climbs back.
    output = drive(
        root,
        runner,
        (home, down + enter),
        (b"Choose components", enter),
        (b"Configure selection", up + enter),
        (b"work/identity", esc),
        (b"Configure selection", esc),
        (b"Choose components", esc),
        (home, esc),
    )
    assert b"[required]" not in output
    # With a clean plan, Enter runs the selected installer once, without a second prompt.
    (root / "scripts/doctor.sh").write_text(
        "#!/bin/bash\nprintf 'REPORT\\tnone\\tclean\\tfalse\\tapps\\nPASS\\ttools\\tOK\\n'\n"
    )
    drive(
        root,
        runner,
        (home, down + enter),
        (b"Choose components", up),
        (b"Install selected items", enter),
        (b"install finished", esc),
        (home, esc),
    )
    assert calls.read_text().splitlines().count("install") == 1
    (root / "scripts/sync-local.sh").write_text('#!/bin/sh\necho "$*" >>calls\n')
    drive(
        root,
        runner,
        (home, enter),
        (b"Matches local repo.", up + b"\033[C"),
        (b"Settings and hooks", enter),
        (b"sync finished", esc),
        (home, down + enter),
        (b"Choose components", down),
        (b"check upstream", enter),
        (b"upgrade finished", esc),
        (home, esc),
    )
    assert calls.read_text().splitlines()[-2:] == ["sync settings", "upgrade"]


def check_status_refresh(root, runner):
    # Use the real doctor and both dispatchers. Only the second read fails.
    calls = root / "plan-calls"
    calls.write_text("")
    (root / "scripts/checkout.sh").write_text("checkout_changes() { :; }\n")
    doctor = root / "scripts/doctor.sh"
    doctor.unlink()
    doctor.symlink_to(Path("scripts/doctor.sh").resolve())
    plan = root / "scripts/state-plan.sh"
    plan.write_text(r"""#!/bin/bash
echo "$1" >>plan-calls
if [ "$(wc -l <plan-calls)" -eq 2 ]; then
    printf 'FAIL\twork\tnone\tWORK_EMAIL missing\n'
fi
printf 'PASS\ttools\tnone\tReady\nSKIP\tapps\tnone\tLinux only\n'
""")
    plan.chmod(0o700)
    output = drive(
        root,
        runner,
        (b"Choose a task", b"\r"),
        (b"Esc Back", b"\r"),
        # Repaint details after help: curses may skip unchanged count lines.
        (b"status failed", b"?"),
        (b"Close help", b"?"),
        (b"1 skipped", b"\033"),
        (b"Choose a task", b"\033"),
    )
    assert calls.read_text().splitlines() == ["all", "all"], calls.read_text()
    terminal, menu = re.sub(rb"\033\[[0-9;]*m", b"", output).split(b"status failed", 1)
    assert b"[FAIL] work: WORK_EMAIL missing" in terminal
    assert b"[PASS]" not in terminal and b"[SKIP]" not in terminal
    assert b"WORK_EMAIL missing" in menu and b"Matches local repo" not in menu
    assert b"1 passed" in menu and b"1 skipped" in menu
    assert b"REPORT\t" not in output

    # Moving to settings, Enter and Ctrl-R each get one fresh settings plan.
    # Returning home must not reuse the original whole-machine preview.
    drive(
        root,
        runner,
        (b"Choose a task", b"\r"),
        (b"Esc Back", b"\033[C"),
        (b"Settings and hooks", b"\r"),
        (b"status finished", b"\x12"),
        (b"Checking local state", b"\033"),
        (b"Choose a task", b"\033"),
    )
    assert calls.read_text().splitlines()[2:] == [
        "all",
        "settings",
        "settings",
        "settings",
        "all",
    ]


def check_browse():
    menu = Menu(Workflow("just", "just"))
    menu.workflow.reports[""] = Report("none", "clean", False, "agents", ())
    menu.open("components")
    top = menu.choices(None)[1]
    seen = set()

    def walk(items):
        for item in items:
            if item.group:
                menu.open(item.page, item.group)
                walk(menu.choices(None)[1])
                assert menu.back()
            elif item.operation.argument:
                seen.add(item.operation.argument)

    walk(top)
    # Every component that can change is reachable; search also finds the rest.
    assert menu.components
    leaves = menu.components.leaves.values()
    assert seen == {c.operation.argument for c in leaves if c.operation}
    assert not any(item.label.startswith("shell") for item in top)
    menu.query = "shell/zsh/zshrc"
    assert menu.choices(None)[1][0].label.startswith("[required]")


def check_first_setup():
    addition = Check("EXPORT", "settings", "Local theme")
    pending = Report("export", "clean", True, "", (addition,))
    ready = Report("none", "clean", True, "", ())
    assert suggestion(pending) == "export"
    assert suggestion(ready) == "install"
    assert suggestion(Report("git", "dirty", True, "", (addition,))) == "git"
    assert suggestion(Report("resolve", "clean", True, "", (addition,))) == "status"

    # A scoped upgrade preview cannot authorize a whole-machine install.
    menu = Menu(Workflow("just", "just"))
    menu.workflow.reports.update({"": pending, "mcp": ready})
    menu.open("Setup")
    menu.index, menu.scope_index = 1, 2
    _, items, hint = menu.choices(None)
    assert items[1].operation == Operation("upgrade", "mcp")
    assert items[2].operation is None and hint != LABELS["install"]


def check_missing_report():
    session = Workflow("just", "just")
    status = Operation("status", "settings")
    for data in (
        b"",
        b"REPORT\tnone\tclean\tfalse\t\n",
        b"REPORT\tnone\tclean\tfalse\t\nEND\t1\n",
    ):
        session.reports["settings"] = Report("none", "clean", False, "", ())

        def incomplete(_executable, _runner, operation, *, report_fd, payload=data):
            os.write(report_fd, payload)
            return Result(operation, 0)

        with (
            patch("cli_workflow.execute", incomplete),
            patch("cli_workflow.inspect_machine") as inspect,
        ):
            assert session.perform(status).error
            assert session.report("settings") is None
            inspect.assert_not_called()


def check_workflow():
    addition = Check("EXPORT", "settings", "Local theme")
    pending = Report("export", "clean", False, "", (addition,))
    dirty = Report("none", "dirty", False, "", ())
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
        def refreshed(_executable, _runner, operation, *, report_fd):
            os.write(
                report_fd,
                b"REPORT\tsync\tclean\tfalse\t\nUPDATE\ttools\tMissing\nEND\t1\n",
            )
            return Result(operation, 0)

        run.side_effect = refreshed
        session.perform(Operation("status"))
        assert suggestion(session.report()) == "sync"
        assert "settings" not in session.reports
        run.side_effect = None
        run.return_value = Result(sync, 1)
        assert session.perform(sync).exit_code == 1
        inspect.return_value = None
        assert session.report() is None and session.perform(sync).error
        assert run.call_count == 3


def check_export_menu(root):
    """Decide on each change, then on a group, and cancel without a trace."""

    def change(row, action, kind, keep=""):
        return {
            "id": row,
            "action": action,
            "kind": kind,
            "name": row,
            "keep": keep,
            "before": None if action == "ADD" else ["old"],
            "after": None if action == "REMOVE" else ["new", "\033[2J"],
        }

    rows = [
        change("model", "CHANGE", "pi"),
        change("theme", "CHANGE", "pi"),
        change("draw", "ADD", "skills"),
        change("remote", "ADD", "plugins", keep="belongs to your account."),
    ]
    (root / "rows.json").write_text(json.dumps(rows))
    command = [sys.executable, "-B", str(Path("scripts/export_menu.py").resolve())]
    command.append(str(root))

    def chosen(name):
        lines = (root / name).read_text().splitlines()
        return [line.split("\t")[0] for line in lines]

    # Save, undo, then skip over the group name. A blocked undo stays skipped.
    output = drive(
        root,
        command,
        (b"0 save", b"susu"),
        (b"Cannot undo remote", b"\r"),
    )
    assert b"\033[2J\"" not in output  # Values never reach the terminal raw.
    assert (chosen("selected"), chosen("undone")) == (["model", "draw"], ["theme"])
    # A key on a group name decides for the whole group.
    drive(root, command, (b"0 save", b"\033OAu\r"))
    assert (chosen("selected"), chosen("undone")) == ([], ["model", "theme"])
    # Enter without a decision does nothing. A saves everything.
    drive(root, command, (b"0 save", b"\r"), (b"Nothing chosen", b"a\r"))
    assert len(chosen("selected")) == 4
    for name in ("selected", "undone"):
        (root / name).unlink()
    for key in (b"\033", b"\003"):
        drive(root, command, (b"0 save", b"s" + key), code=130)
        assert not (root / "selected").exists()


check_browse()
check_first_setup()
check_missing_report()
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
    check_export_menu(Path(tmp))
    print("Export menu passed")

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
    for runner in ("just", "make"):
        check_status_refresh(root, runner)
        print(f"{runner} status refresh passed")
