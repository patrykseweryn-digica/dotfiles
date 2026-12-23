"""Run public recipes with the caller's terminal, not through a shell."""

import os
import shlex
import subprocess
from dataclasses import dataclass


@dataclass(frozen=True)
class Operation:
    name: str
    argument: str = ""

    def args(self, runner: str) -> list[str]:
        if not self.argument:
            return [self.name]
        if runner == "make":
            if self.name == "export":
                return [f"export-{self.argument}"]
            key = "path" if self.name in ("enable", "disable", "groups") else "ARGS"
            return [self.name, f"{key}={self.argument}"]
        return [self.name, self.argument]

    def display(self, runner: str) -> str:
        return shlex.join([runner, *self.args(runner)])


@dataclass(frozen=True)
class Result:
    operation: Operation
    exit_code: int
    error: str = ""


def execute(
    executable: str, runner: str, operation: Operation, *, report_fd: int | None = None
) -> Result:
    # Inherit all three streams: installers and export own their native prompts.
    try:
        child = subprocess.run(
            [executable, *operation.args(runner)],
            check=False,
            env=None
            if report_fd is None
            else {**os.environ, "DOTFILES_STATUS_FORMAT": f"menu:{report_fd}"},
            pass_fds=() if report_fd is None else (report_fd,),
        )
    except KeyboardInterrupt:
        return Result(operation, 130, "Interrupted")
    except OSError as error:
        return Result(operation, 127, str(error))
    code = child.returncode
    return Result(operation, code if code >= 0 else 128 - code)
