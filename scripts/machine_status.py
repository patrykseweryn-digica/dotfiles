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
    header, _, body = process.stdout.partition("\n")
    fields = header.split("\t")
    if len(fields) != 5 or fields[0] != "REPORT":
        return None
    _, next_step, checkout, first, selection = fields
    checks = []
    for line in body.splitlines():
        parts = line.split("\t", 2)
        if len(parts) != 3:
            return None
        checks.append(Check(*parts))
    if process.returncode != int(any(row.status == "FAIL" for row in checks)):
        return None
    return Report(next_step, checkout, first == "true", selection, tuple(checks))
