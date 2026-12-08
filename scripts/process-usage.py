#!/usr/bin/env python3
"""Inspect running processes using managed tool installation paths.

Prints one TSV row per input path:
  FREE<TAB><path>
  IN_USE<TAB><path><TAB><process summary>
  UNKNOWN<TAB><path><TAB><concrete obstacle>

Never kills processes or modifies the filesystem. Fails closed with UNKNOWN
whenever process usage cannot be reliably determined.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
from collections import defaultdict


def normalize_target(raw_path: str) -> tuple[str, ...]:
    candidates = []
    for value in (os.path.abspath(raw_path), os.path.realpath(raw_path)):
        cleaned = value.rstrip("/") or "/"
        if cleaned not in candidates:
            candidates.append(cleaned)
    return tuple(candidates)


def strip_deleted_suffix(path: str) -> str:
    if path.endswith(" (deleted)"):
        return path[: -len(" (deleted)")]
    return path


def path_matches_prefixes(candidate: str, prefixes: tuple[str, ...]) -> bool:
    if not candidate:
        return False
    cleaned = strip_deleted_suffix(candidate).rstrip("/") or "/"
    for prefix in prefixes:
        if cleaned == prefix or cleaned.startswith(prefix + "/"):
            return True
    return False


def compile_args_patterns(
    targets: list[tuple[str, tuple[str, ...]]],
) -> list[list[re.Pattern[str]]]:
    compiled: list[list[re.Pattern[str]]] = []
    for _, prefixes in targets:
        patterns = []
        for prefix in prefixes:
            patterns.append(
                re.compile(
                    r"(?:^|[\s=\"'(:])"
                    + re.escape(prefix)
                    + r"(?:/|$|[\s\"'):])"
                )
            )
        compiled.append(patterns)
    return compiled


def text_has_prefix(text: str, prefix: str) -> bool:
    if not text or not prefix:
        return False
    return (
        re.compile(
            r"(?:^|[\s=\"'(:])" + re.escape(prefix) + r"(?:/|$|[\s\"'):])"
        ).search(text)
        is not None
    )


def token_matches_prefixes(token: str, prefixes: tuple[str, ...]) -> bool:
    if not token:
        return False
    if path_matches_prefixes(token, prefixes):
        return True
    if token.startswith("-") and "=" in token:
        _, rhs = token.split("=", 1)
        if path_matches_prefixes(rhs, prefixes):
            return True
    return any(text_has_prefix(token, prefix) for prefix in prefixes)


def path_entries(pid_dir: str) -> list[str] | None:
    try:
        with open(os.path.join(pid_dir, "environ"), "rb") as fh:
            blob = fh.read()
    except PermissionError:
        return None
    except OSError:
        return []
    for part in blob.split(b"\0"):
        if part.startswith(b"PATH="):
            text = part[5:].decode("utf-8", "replace")
            return [item for item in text.split(":") if item]
    return []


def format_process_summary(procs: dict[int, str], limit: int = 5) -> str:
    items = sorted(procs.items(), key=lambda item: item[0])
    shown = [f"{name} (PID {pid})" for pid, name in items[:limit]]
    if len(items) > limit:
        shown.append(f"(+{len(items) - limit} more)")
    return ", ".join(shown)


def clean_field(text: str) -> str:
    return " ".join(text.replace("\t", " ").replace("\r", " ").splitlines()).strip()


def proc_is_zombie_or_gone(pid_dir: str) -> bool:
    if not os.path.isdir(pid_dir):
        return True
    try:
        with open(
            os.path.join(pid_dir, "stat"), encoding="utf-8", errors="replace"
        ) as fh:
            data = fh.read()
        rparen = data.rfind(")")
        if rparen != -1:
            state = data[rparen + 1 :].lstrip()
            if state:
                return state[0] in ("Z", "X", "x")
    except OSError:
        return not os.path.isdir(pid_dir)
    return not os.path.isdir(pid_dir)


def inspect_via_proc(
    proc_root: str, targets: list[tuple[str, tuple[str, ...]]]
) -> tuple[dict[str, dict[int, str]], str | None]:
    matches: dict[str, dict[int, str]] = defaultdict(dict)
    my_pid = os.getpid()
    my_uid = os.getuid()

    try:
        entries = os.listdir(proc_root)
    except OSError as exc:
        return matches, f"cannot read {proc_root}: {exc.strerror or exc}"

    # Verify our own process directory in /proc is actually inspectable.
    self_dir = os.path.join(proc_root, str(my_pid))
    try:
        os.readlink(os.path.join(self_dir, "exe"))
        os.listdir(os.path.join(self_dir, "fd"))
        with open(os.path.join(self_dir, "maps"), encoding="utf-8", errors="replace"):
            pass
    except OSError as exc:
        return (
            matches,
            f"cannot inspect current process under {proc_root}: {exc.strerror or exc}",
        )

    obstacle: str | None = None

    # Verify our own-UID parent (when present) is inspectable; catches sandboxes
    # that allow /proc/self while denying sibling/parent /proc entries.
    my_ppid = os.getppid()
    if my_ppid > 1:
        ppid_dir = os.path.join(proc_root, str(my_ppid))
        try:
            if (
                os.stat(ppid_dir).st_uid == my_uid
                and not proc_is_zombie_or_gone(ppid_dir)
            ):
                os.readlink(os.path.join(ppid_dir, "exe"))
                os.listdir(os.path.join(ppid_dir, "fd"))
        except PermissionError as exc:
            if not proc_is_zombie_or_gone(ppid_dir):
                return (
                    matches,
                    f"cannot inspect parent process {ppid_dir}: {exc.strerror or exc}",
                )
        except OSError:
            pass

    readable_own = 0
    denied_own = 0
    first_denied: str | None = None
    warned: dict[int, str] = {}
    opaque: dict[int, str] = {}

    def note_unreadable() -> None:
        if pid == my_pid or proc_is_zombie_or_gone(pid_dir):
            return
        warned[pid] = comm
        if same_user or os.geteuid() == 0:
            opaque[pid] = comm

    for entry in entries:
        if not entry.isdigit():
            continue
        pid = int(entry)
        pid_dir = os.path.join(proc_root, entry)
        try:
            pid_stat = os.stat(pid_dir)
        except OSError:
            continue
        if proc_is_zombie_or_gone(pid_dir):
            continue

        comm = ""
        try:
            with open(
                os.path.join(pid_dir, "comm"), encoding="utf-8", errors="replace"
            ) as fh:
                comm = clean_field(fh.read())
        except OSError:
            pass
        if not comm:
            comm = f"pid-{pid}"

        if pid != my_pid:
            try:
                with open(os.path.join(pid_dir, "cmdline"), "rb") as fh:
                    raw_cmd = fh.read()
                tokens = [
                    part.decode("utf-8", errors="replace")
                    for part in raw_cmd.split(b"\x00")
                    if part
                ]
                for raw_path, prefixes in targets:
                    if any(token_matches_prefixes(tok, prefixes) for tok in tokens):
                        matches[raw_path][pid] = comm
            except OSError:
                pass

        entries_in_path = path_entries(pid_dir)
        same_user = pid_stat.st_uid == my_uid
        if (
            entries_in_path is None
            and pid != my_pid
            and not proc_is_zombie_or_gone(pid_dir)
        ):
            warned[pid] = comm
        elif entries_in_path:
            for entry in entries_in_path:
                for raw_path, prefixes in targets:
                    if path_matches_prefixes(entry, prefixes):
                        matches[raw_path][pid] = comm

        if not same_user:
            saw_denied = False
            for link_name in ("exe", "cwd"):
                link_path = os.path.join(pid_dir, link_name)
                try:
                    resolved = os.readlink(link_path)
                except PermissionError:
                    saw_denied = True
                    continue
                except OSError:
                    continue
                for raw_path, prefixes in targets:
                    if path_matches_prefixes(resolved, prefixes):
                        matches[raw_path][pid] = comm
            fd_dir = os.path.join(pid_dir, "fd")
            try:
                fd_names = os.listdir(fd_dir)
            except PermissionError:
                saw_denied = True
                fd_names = []
            except OSError:
                fd_names = []
            for fd_name in fd_names:
                try:
                    fd_target = os.readlink(os.path.join(fd_dir, fd_name))
                except PermissionError:
                    saw_denied = True
                    continue
                except OSError:
                    continue
                for raw_path, prefixes in targets:
                    if path_matches_prefixes(fd_target, prefixes):
                        matches[raw_path][pid] = comm
            if saw_denied and pid != my_pid and not proc_is_zombie_or_gone(pid_dir):
                warned[pid] = comm
                if os.geteuid() == 0:
                    opaque[pid] = comm
            continue

        proc_readable = False
        proc_denied: str | None = None
        proc_gone = False

        # Inspect exe and cwd. Individual non-dumpable / AppArmor-confined
        # processes (e.g. ssh-agent, systemd --user) legitimately deny readlink
        # even for the same UID; track them separately from total /proc blockage.
        for link_name in ("exe", "cwd"):
            link_path = os.path.join(pid_dir, link_name)
            try:
                resolved = os.readlink(link_path)
                proc_readable = True
            except PermissionError as exc:
                if proc_is_zombie_or_gone(pid_dir):
                    proc_gone = True
                    break
                if proc_denied is None:
                    proc_denied = f"cannot inspect {link_path}: {exc.strerror or exc}"
                note_unreadable()
                continue
            except OSError:
                continue
            for raw_path, prefixes in targets:
                if path_matches_prefixes(resolved, prefixes):
                    matches[raw_path][pid] = comm

        if proc_gone:
            continue

        # Inspect open file descriptors.
        fd_dir = os.path.join(pid_dir, "fd")
        try:
            fd_names = os.listdir(fd_dir)
            proc_readable = True
        except PermissionError as exc:
            if proc_is_zombie_or_gone(pid_dir):
                continue
            if proc_denied is None:
                proc_denied = f"cannot inspect {fd_dir}: {exc.strerror or exc}"
            note_unreadable()
            fd_names = []
        except OSError:
            fd_names = []

        for fd_name in fd_names:
            try:
                fd_target = os.readlink(os.path.join(fd_dir, fd_name))
            except PermissionError:
                if proc_is_zombie_or_gone(pid_dir):
                    proc_gone = True
                    break
                note_unreadable()
                continue
            except OSError:
                continue
            for raw_path, prefixes in targets:
                if path_matches_prefixes(fd_target, prefixes):
                    matches[raw_path][pid] = comm

        if proc_gone:
            continue

        # Inspect memory-mapped files (shared libraries, binaries).
        maps_path = os.path.join(pid_dir, "maps")
        try:
            with open(maps_path, encoding="utf-8", errors="replace") as fh:
                proc_readable = True
                for line in fh:
                    # Format: addr perms offset dev inode [pathname]
                    parts = line.rstrip("\n").split(None, 5)
                    if len(parts) < 6:
                        continue
                    mapped = parts[5].strip()
                    if not mapped.startswith("/"):
                        continue
                    for raw_path, prefixes in targets:
                        if path_matches_prefixes(mapped, prefixes):
                            matches[raw_path][pid] = comm
        except PermissionError as exc:
            if proc_is_zombie_or_gone(pid_dir):
                continue
            if proc_denied is None:
                proc_denied = f"cannot inspect {maps_path}: {exc.strerror or exc}"
        except OSError:
            pass

        if pid == my_pid:
            continue

        if proc_readable:
            readable_own += 1
        elif proc_denied is not None:
            denied_own += 1
            if first_denied is None:
                first_denied = proc_denied

    for warn_pid, warn_comm in sorted(warned.items()):
        print(
            f"[WARN] unreadable process {warn_comm} (PID {warn_pid})",
            file=sys.stderr,
        )

    if obstacle is None and opaque:
        obstacle = "unreadable process " + format_process_summary(opaque)

    return matches, obstacle


def resolve_binary(override: str | None, name: str, fallbacks: tuple[str, ...]) -> str | None:
    if override:
        if os.path.isfile(override) and os.access(override, os.X_OK):
            return override
        return None
    found = shutil.which(name)
    if found:
        return found
    for path in fallbacks:
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def ps_info(
    ps_bin: str,
) -> tuple[dict[int, int], dict[int, str], dict[int, str], str | None]:
    ppids: dict[int, int] = {}
    comms: dict[int, str] = {}
    args_map: dict[int, str] = {}

    try:
        res_ppid = subprocess.run(
            [ps_bin, "-A", "-o", "pid=", "-o", "ppid="],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
    except OSError as exc:
        return ppids, comms, args_map, f"ps failed: {exc.strerror or exc}"
    except subprocess.TimeoutExpired:
        return ppids, comms, args_map, "ps timed out"
    if res_ppid.returncode != 0:
        err = clean_field(res_ppid.stderr) or f"exit {res_ppid.returncode}"
        return ppids, comms, args_map, f"ps failed: {err}"
    for line in res_ppid.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
            ppids[int(parts[0])] = int(parts[1])

    try:
        res_comm = subprocess.run(
            [ps_bin, "-A", "-o", "pid=", "-o", "comm="],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
    except OSError as exc:
        return ppids, comms, args_map, f"ps failed: {exc.strerror or exc}"
    except subprocess.TimeoutExpired:
        return ppids, comms, args_map, "ps timed out"
    if res_comm.returncode != 0:
        err = clean_field(res_comm.stderr) or f"exit {res_comm.returncode}"
        return ppids, comms, args_map, f"ps failed: {err}"
    for line in res_comm.stdout.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        parts = stripped.split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            comm_name = os.path.basename(parts[1].strip()) or parts[1].strip()
            comms[int(parts[0])] = clean_field(comm_name)

    try:
        res_args = subprocess.run(
            [ps_bin, "-A", "-o", "pid=", "-o", "args="],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
    except OSError as exc:
        return ppids, comms, args_map, f"ps failed: {exc.strerror or exc}"
    except subprocess.TimeoutExpired:
        return ppids, comms, args_map, "ps timed out"
    if res_args.returncode != 0:
        err = clean_field(res_args.stderr) or f"exit {res_args.returncode}"
        return ppids, comms, args_map, f"ps failed: {err}"
    for line in res_args.stdout.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        parts = stripped.split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            args_map[int(parts[0])] = parts[1]

    return ppids, comms, args_map, None


def inspect_via_lsof(
    lsof_override: str | None,
    ps_override: str | None,
    targets: list[tuple[str, tuple[str, ...]]],
) -> tuple[dict[str, dict[int, str]], str | None]:
    matches: dict[str, dict[int, str]] = defaultdict(dict)

    lsof_bin = resolve_binary(lsof_override, "lsof", ("/usr/sbin/lsof", "/usr/bin/lsof"))
    if not lsof_bin:
        return matches, "lsof is unavailable"

    ps_bin = resolve_binary(ps_override, "ps", ("/bin/ps", "/usr/bin/ps"))
    if not ps_bin:
        return matches, "ps is unavailable"

    _ppids, comms, args_map, ps_err = ps_info(ps_bin)
    if ps_err:
        return matches, ps_err

    try:
        res = subprocess.run(
            [lsof_bin, "-w", "-n", "-P", "-u", str(os.getuid()), "-F", "pcn"],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except OSError as exc:
        return matches, f"lsof failed: {exc.strerror or exc}"
    except subprocess.TimeoutExpired:
        return matches, "lsof timed out"

    if res.returncode != 0:
        err = clean_field(res.stderr) or f"exit {res.returncode}"
        return matches, f"lsof failed ({err})"

    cur_pid: int | None = None
    cur_comm = ""
    for line in res.stdout.splitlines():
        if not line:
            continue
        tag = line[0]
        val = line[1:]
        if tag == "p":
            cur_pid = int(val) if val.isdigit() else None
            cur_comm = comms.get(cur_pid, "") if cur_pid is not None else ""
        elif tag == "c" and cur_pid is not None:
            if not cur_comm:
                cur_comm = clean_field(val)
        elif tag == "n" and cur_pid is not None:
            for raw_path, prefixes in targets:
                if path_matches_prefixes(val, prefixes):
                    matches[raw_path][cur_pid] = cur_comm or f"pid-{cur_pid}"

    compiled = compile_args_patterns(targets)
    for proc_pid, cmd_args in args_map.items():
        if proc_pid == os.getpid():
            continue
        for idx, (raw_path, _) in enumerate(targets):
            if any(pat.search(cmd_args) for pat in compiled[idx]):
                matches[raw_path][proc_pid] = comms.get(proc_pid, f"pid-{proc_pid}")

    proc_root = os.environ.get("DOTFILES_PROC_ROOT", "/proc")
    if os.path.isdir(os.path.join(proc_root, str(os.getpid()))):
        proc_matches, proc_obstacle = inspect_via_proc(proc_root, targets)
        for raw_path, procs in proc_matches.items():
            for found_pid, found_name in procs.items():
                matches[raw_path].setdefault(found_pid, found_name)
        if proc_obstacle and proc_obstacle.startswith("unreadable process "):
            return matches, proc_obstacle

    return matches, None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(add_help=True)
    parser.add_argument(
        "--mode",
        choices=("auto", "proc", "lsof"),
        default=os.environ.get("DOTFILES_PROCESS_INSPECTOR", "auto"),
    )
    parser.add_argument(
        "--proc-root",
        default=os.environ.get("DOTFILES_PROC_ROOT", "/proc"),
    )
    parser.add_argument(
        "--lsof-bin",
        default=os.environ.get("DOTFILES_LSOF_BIN", ""),
    )
    parser.add_argument(
        "--ps-bin",
        default=os.environ.get("DOTFILES_PS_BIN", ""),
    )
    parser.add_argument("paths", nargs="*")
    args = parser.parse_args(argv)

    if not args.paths:
        return 0

    targets = [(p, normalize_target(p)) for p in args.paths]
    mode = args.mode
    lsof_override = args.lsof_bin or None
    ps_override = args.ps_bin or None

    if mode == "auto":
        if sys.platform.startswith("linux") and os.path.isdir(
            os.path.join(args.proc_root, str(os.getpid()))
        ):
            matches, obstacle = inspect_via_proc(args.proc_root, targets)
        elif sys.platform.startswith("linux"):
            # /proc is unavailable; try lsof fallback before reporting obstacle.
            matches, lsof_obstacle = inspect_via_lsof(
                lsof_override, ps_override, targets
            )
            if lsof_obstacle:
                obstacle = f"{args.proc_root} is unavailable and {lsof_obstacle}"
            else:
                obstacle = None
        else:
            matches, obstacle = inspect_via_lsof(lsof_override, ps_override, targets)
    elif mode == "proc":
        matches, obstacle = inspect_via_proc(args.proc_root, targets)
    else:
        matches, obstacle = inspect_via_lsof(lsof_override, ps_override, targets)

    for raw_path, _ in targets:
        procs = matches.get(raw_path)
        if procs:
            print(f"IN_USE\t{raw_path}\t{format_process_summary(procs)}")
        elif obstacle:
            print(f"UNKNOWN\t{raw_path}\t{clean_field(obstacle)}")
        else:
            print(f"FREE\t{raw_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
