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


def token_matches_prefixes(token: str, prefixes: tuple[str, ...]) -> bool:
    if not token:
        return False
    if path_matches_prefixes(token, prefixes):
        return True
    if token.startswith("-") and "=" in token:
        _, rhs = token.split("=", 1)
        if path_matches_prefixes(rhs, prefixes):
            return True
    return False


def format_process_summary(procs: dict[int, str], limit: int = 5) -> str:
    items = sorted(procs.items(), key=lambda item: item[0])
    shown = [f"{name} (PID {pid})" for pid, name in items[:limit]]
    if len(items) > limit:
        shown.append(f"(+{len(items) - limit} more)")
    return ", ".join(shown)


def clean_field(text: str) -> str:
    return " ".join(text.replace("\t", " ").replace("\r", " ").splitlines()).strip()


def proc_ancestors(proc_root: str) -> set[int]:
    ancestors: set[int] = set()
    pid = os.getpid()
    while pid > 1 and pid not in ancestors:
        ancestors.add(pid)
        stat_path = os.path.join(proc_root, str(pid), "stat")
        try:
            stat = open(stat_path, encoding="utf-8", errors="replace").read()
        except OSError:
            break
        rparen = stat.rfind(")")
        if rparen == -1:
            break
        fields = stat[rparen + 2 :].split()
        if len(fields) < 2 or not fields[1].isdigit():
            break
        pid = int(fields[1])
    return ancestors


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

    ancestors = proc_ancestors(proc_root)
    obstacle: str | None = None

    # Verify our own-UID parent (when present) is inspectable; catches sandboxes
    # that allow /proc/self while denying sibling/parent /proc entries.
    my_ppid = os.getppid()
    if my_ppid > 1:
        ppid_dir = os.path.join(proc_root, str(my_ppid))
        try:
            if os.stat(ppid_dir).st_uid == my_uid:
                os.readlink(os.path.join(ppid_dir, "exe"))
                os.listdir(os.path.join(ppid_dir, "fd"))
        except PermissionError as exc:
            return (
                matches,
                f"cannot inspect parent process {ppid_dir}: {exc.strerror or exc}",
            )
        except OSError:
            pass

    readable_own = 0
    denied_own = 0
    first_denied: str | None = None

    for entry in entries:
        if not entry.isdigit():
            continue
        pid = int(entry)
        if pid in ancestors:
            continue
        pid_dir = os.path.join(proc_root, entry)
        try:
            pid_stat = os.stat(pid_dir)
        except OSError:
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

        # Always check cmdline when readable (catches scripts and other-UID args).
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

        if pid_stat.st_uid != my_uid:
            continue

        proc_readable = False
        proc_denied: str | None = None

        # Inspect exe and cwd. Individual non-dumpable / AppArmor-confined
        # processes (e.g. ssh-agent, systemd --user) legitimately deny readlink
        # even for the same UID; track them separately from total /proc blockage.
        for link_name in ("exe", "cwd"):
            link_path = os.path.join(pid_dir, link_name)
            try:
                resolved = os.readlink(link_path)
                proc_readable = True
            except PermissionError as exc:
                if proc_denied is None:
                    proc_denied = f"cannot inspect {link_path}: {exc.strerror or exc}"
                continue
            except OSError:
                continue
            for raw_path, prefixes in targets:
                if path_matches_prefixes(resolved, prefixes):
                    matches[raw_path][pid] = comm

        # Inspect open file descriptors.
        fd_dir = os.path.join(pid_dir, "fd")
        try:
            fd_names = os.listdir(fd_dir)
            proc_readable = True
        except PermissionError as exc:
            if proc_denied is None:
                proc_denied = f"cannot inspect {fd_dir}: {exc.strerror or exc}"
            fd_names = []
        except OSError:
            fd_names = []

        for fd_name in fd_names:
            try:
                fd_target = os.readlink(os.path.join(fd_dir, fd_name))
            except OSError:
                continue
            for raw_path, prefixes in targets:
                if path_matches_prefixes(fd_target, prefixes):
                    matches[raw_path][pid] = comm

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
            if proc_denied is None:
                proc_denied = f"cannot inspect {maps_path}: {exc.strerror or exc}"
        except OSError:
            pass

        if proc_readable:
            readable_own += 1
        elif proc_denied is not None:
            denied_own += 1
            if first_denied is None:
                first_denied = proc_denied

    if readable_own == 0 and denied_own > 0:
        obstacle = first_denied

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

    ppids, comms, args_map, ps_err = ps_info(ps_bin)
    if ps_err:
        return matches, ps_err

    ancestors: set[int] = set()
    pid = os.getpid()
    while pid > 1 and pid not in ancestors:
        ancestors.add(pid)
        pid = ppids.get(pid, 0)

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
            if cur_pid in ancestors:
                continue
            for raw_path, prefixes in targets:
                if path_matches_prefixes(val, prefixes):
                    matches[raw_path][cur_pid] = cur_comm or f"pid-{cur_pid}"

    # Also match process command lines (catches interpreted scripts after fd close).
    compiled = compile_args_patterns(targets)
    for proc_pid, cmd_args in args_map.items():
        if proc_pid in ancestors:
            continue
        for idx, (raw_path, _) in enumerate(targets):
            if any(pat.search(cmd_args) for pat in compiled[idx]):
                matches[raw_path][proc_pid] = comms.get(proc_pid, f"pid-{proc_pid}")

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
