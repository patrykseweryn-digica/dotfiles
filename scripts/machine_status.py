"""Read the same offline recommendation as the public status command."""

import os
import subprocess
from dataclasses import dataclass


@dataclass(frozen=True)
class Check:
    status: str
    category: str
    message: str


@dataclass(frozen=True)
class Report:
    next_step: str
    checkout: str
    first_install: bool
    selection: str
    checks: tuple[Check, ...]


def inspect_machine(scope: str = "") -> Report | None:
    # A FAIL row exits 1 but is still a usable report. A planner failure isn't.
    command = ["bash", "scripts/doctor.sh", "--verbose"]
    if scope:
        command.append(scope)
    process = subprocess.run(
        command,
        env={**os.environ, "DOTFILES_STATUS_FORMAT": "records", "NO_COLOR": "1"},
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        errors="replace",
        check=False,
    )
    return parse_report(process.stdout, process.returncode)


def parse_report(
    text: str, exit_code: int, *, runner: str | None = None
) -> Report | None:
    header, _, body = text.partition("\n")
    fields = header.split("\t")
    if len(fields) != 5 or fields[0] != "REPORT":
        return None
    _, next_step, checkout, first, selection = fields
    if not text.endswith("\n"):
        return None
    rows = body.splitlines()
    if runner is not None:
        footer = rows.pop() if rows else ""
        if footer != f"END\t{len(rows)}":
            return None
    checks = []
    for line in rows:
        parts = line.split("\t", 2)
        if len(parts) != 3 or not all(parts):
            return None
        checks.append(Check(*parts))
    # Make maps the doctor's exit 1 to 2. A failed check is still a report.
    failed = any(row.status == "FAIL" for row in checks)
    failure_code = 2 if runner == "make" else 1
    if exit_code != (failure_code if failed else 0):
        return None
    return Report(next_step, checkout, first == "true", selection, tuple(checks))
