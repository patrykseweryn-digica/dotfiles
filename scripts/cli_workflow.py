"""One menu session. A preview is never permission to apply a stale plan."""

from cli_operations import Operation, Result, execute
from machine_status import Report, inspect_machine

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

    def perform(self, operation: Operation) -> Result:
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
