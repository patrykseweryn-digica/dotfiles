"""One menu session. A preview is never permission to apply a stale plan."""

from tempfile import TemporaryFile

from cli_operations import Operation, Result, execute
from machine_status import Report, inspect_machine, parse_report

GIT_HINT = (
    "Review git status. Commit or stash local changes before syncing or exporting."
)
EXPORT_HINT = "Save local changes to the repo before applying settings."
CHECK_HINT = "Check failed. Run status to see the problem."


def suggestion(report: Report | None) -> str:
    if report is None or report.next_step == "resolve":
        return "status"
    if report.first_install and not blocker(Operation("install"), report):
        return "install"
    if report.checkout != "clean":
        return "git"
    return report.next_step if report.next_step in ("sync", "export") else "status"


def blocker(operation: Operation, report: Report | None) -> str:
    if operation.name not in ("sync", "upgrade", "export", "install"):
        return ""
    if report is None:
        # A new machine may not even have the tools required to run status.
        return "" if operation.name == "install" else CHECK_HINT
    if operation.name != "install":
        if report.checkout == "unknown":
            return "Cannot inspect the repository. Check git status."
        if report.checkout == "dirty":
            return GIT_HINT
    if operation.name != "export" and any(r.status == "EXPORT" for r in report.checks):
        return EXPORT_HINT
    return ""


class Workflow:
    def __init__(self, executable: str, runner: str):
        self.executable = executable
        self.runner = runner
        self.reports: dict[str, Report | None] = {}

    def report(self, scope: str = "") -> Report | None:
        if scope not in self.reports:
            self.reports[scope] = inspect_machine(scope)
        return self.reports[scope]

    def _status(self, operation: Operation) -> Result:
        # Keep the terminal attached to the recipe. A pipe could fill up while
        # waiting for the runner, so use an anonymous file for the report.
        self.reports.clear()
        scope = operation.argument
        self.reports[scope] = None
        try:
            with TemporaryFile(mode="w+t", encoding="utf-8", errors="replace") as data:
                result = execute(
                    self.executable, self.runner, operation, report_fd=data.fileno()
                )
                data.seek(0)
                self.reports[scope] = parse_report(
                    data.read(), result.exit_code, runner=self.runner
                )
        except OSError as error:
            return Result(operation, 1, str(error))
        if self.reports[scope] is None and not result.exit_code:
            return Result(
                operation, 1, "Status report unavailable. Press Ctrl-R to refresh."
            )
        return result

    def perform(self, operation: Operation) -> Result:
        if operation.name == "status":
            return self._status(operation)
        scope = (
            operation.argument
            if operation.name in ("sync", "upgrade", "export")
            else ""
        )
        reason = blocker(operation, self.report(scope))
        if reason:
            return Result(operation, 1, reason)
        # The scripts recheck Git and replan after pulling. Even a failed command
        # can change the checkout, selection or machine, invalidating every scope.
        try:
            return execute(self.executable, self.runner, operation)
        finally:
            self.reports.clear()
