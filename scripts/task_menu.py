"""Interactive views over the public commands. Never execute search text."""

import curses
import os
import subprocess
import sys
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from textwrap import wrap

from cli_operations import Operation, Result
from cli_workflow import CHECK_HINT, GIT_HINT, Workflow, blocker, suggestion
from install_tree import (
    ConditionUnmet,
    DependencyUnmet,
    InstallPath,
    InvalidSelection,
    InvalidTree,
    MachineFacts,
    NotSelected,
    Selected,
    SelectionAction,
    change_selection,
    load_tree,
    parse_selection,
    resolve_tree,
)
from install_tree.picker import CONDITION_TEXT, init_screen, read_key
from machine_status import Report

GROUPS = {
    "Sync": ("status", "export", "sync"),
    "Setup": ("components", "upgrade", "install"),
    "Repository": ("test", "architecture", "git"),
}
LABELS = {
    "status": "Check for changes",
    "export": "Save local changes to the repo",
    "sync": "Apply repo changes to this machine",
    "components": "Choose components",
    "upgrade": "Update installed versions",
    "install": "Set up or repair this machine",
    "test": "Run repository checks",
    "architecture": "Rebuild architecture map",
    "git": "Review Git changes",
}
PREVIEWS = {
    "Sync": "Compare this machine with the repo and choose which changes to keep.",
    "Setup": "Choose components, update versions or repair this machine.",
    "Repository": "Run checks or rebuild the architecture map.",
    "export": "Save, undo or skip each local change. Saved ones are committed and merged.",
    "sync": "Pull the whole repo, then apply the selection without upgrading versions.",
    "upgrade": "Pull the whole repo, then check upstream and upgrade selected items.",
    "install": "Install selected items and configure links, SSH and hooks.",
    "components": "Type a name to find a component, or browse by group.",
    "test": "Run pre-commit checks. This may install test dependencies.",
    "architecture": "Rewrite docs/architecture.svg and docs/architecture.json.",
    "git": "List changed files. No commit or stash.",
}
SCOPES = {
    "": "All selected",
    "settings": "Settings and hooks",
    "mcp": "MCP servers",
    "skills": "Skills",
    "plugins": "Plugins",
    "tools": "Command-line tools",
    "apps": "Applications",
}
SCOPED = ("status", "export", "sync", "upgrade")
ENTER = (10, 13, curses.KEY_ENTER)


@dataclass(frozen=True)
class Choice:
    label: str
    note: str
    operation: Operation | None = None
    page: str = ""
    keyword: str = ""
    group: str = ""


def summary(report: Report | None) -> str:
    if report is None:
        return "Status unavailable"
    counts = Counter(row.status for row in report.checks)
    if counts["FAIL"]:
        return f"{counts['FAIL']} failed"
    if report.first_install:
        return "First setup"
    if report.checkout != "clean":
        return "Review Git changes" if report.checkout == "dirty" else "Git unavailable"
    pending = counts["UPDATE"] + counts["EXPORT"]
    if pending:
        return "1 change pending" if pending == 1 else f"{pending} changes pending"
    if report.next_step != "none":
        return "Review checks"
    return "Matches local repo" if counts["PASS"] else "No active checks"


def home(report):
    target = suggestion(report)
    if target == "status" and report and report.next_step == "none":
        target = ""
    items = []
    hint = ""
    for name, actions in GROUPS.items():
        note = PREVIEWS[name]
        if target in actions:
            hint = name
            note = f"Next: {LABELS[target]}."
            if target == "git" and report and report.checkout == "unknown":
                note = "Cannot inspect the repository. Check git status."
        items.append(Choice(name, note, page=name))
    return f"Choose a task   ·   {summary(report)}", items, hint


def changes(report: Report | None) -> list[str]:
    if report is None:
        return [CHECK_HINT]
    lines = [
        f"• {r.status.title()} {r.category}: {r.message}"
        for r in report.checks
        if r.status not in ("PASS", "SKIP")
        or (r.status == "SKIP" and "run:" in r.message.lower())
    ]
    if report.checkout == "dirty":
        lines.insert(0, GIT_HINT)
    elif report.checkout == "unknown":
        lines.insert(0, "Could not inspect the Git checkout.")
    counts = Counter(r.status for r in report.checks)
    if not lines:
        lines.append(summary(report) + ". Upstream versions not checked.")
    lines.append(f"{counts['PASS']} passed  ·  {counts['SKIP']} skipped")
    return lines


class Components:
    def __init__(self, report):
        self.rows = []
        self.leaves = {}
        self.actions = [
            Choice(
                "Review install groups",
                "List the selection and skipped items.",
                Operation("groups"),
            ),
            Choice(
                "Configure selection",
                "Review and save without installing.",
                Operation("configure"),
            ),
        ]
        if report is None:
            self.actions.append(Choice("Cannot load components", CHECK_HINT))
            return
        self.tree = load_tree(Path(__file__).resolve().parents[1])
        self.selection = parse_selection(self.tree, report.selection, "local selection")
        self.facts = MachineFacts.detect(os.environ)
        self.rows = resolve_tree(self.tree, self.selection, self.facts).nodes
        for row in self.rows:
            node = row.node
            if node.branch:
                continue
            if row.required:
                mark, op = "required", None
            elif isinstance(row.state, NotSelected):
                mark, op = "off", Operation("enable", node.path)
            else:
                mark = "on" if isinstance(row.state, Selected) else "skip"
                op = Operation("disable", node.path)
            note = node.label
            if isinstance(row.state, ConditionUnmet):
                note += ": " + ", ".join(
                    CONDITION_TEXT[c] for c in row.state.conditions
                )
            if isinstance(row.state, DependencyUnmet):
                note += f": requires {row.state.dependency}"
            self.leaves[node.path] = Choice(
                f"[{mark}] {node.path}",
                note,
                op,
                keyword=f"{node.path} {node.label}".casefold(),
            )

    def search(self, query):
        return [c for c in self.leaves.values() if query.casefold() in c.keyword]

    def browse(self, group):
        """List one level of the tree, without components that cannot change."""
        optional = [r for r in self.rows if not r.node.branch and not r.required]
        level = []
        for row in self.rows:
            path = row.node.path
            if path.rpartition("/")[0] != group:
                continue
            inside = [r for r in optional if f"{r.node.path}/".startswith(f"{path}/")]
            if inside:
                level.append((row.node, inside))
        width = max((len(node.path) for node, _ in level if node.branch), default=0)
        items = [] if group else list(self.actions)
        for node, inside in level:
            if not node.branch:
                items.append(self.leaves[node.path])
                continue
            on = sum(isinstance(r.state, Selected) for r in inside)
            items.append(
                Choice(
                    f"{node.path:<{width}}   {on} of {len(inside)} on",
                    node.label,
                    page="components",
                    group=node.path,
                )
            )
        return items

    def preview(self, op):
        after = change_selection(
            self.tree,
            self.selection,
            SelectionAction(op.name),
            InstallPath(op.argument),
            dependencies=True,
        )
        rows = resolve_tree(self.tree, after, self.facts).nodes
        lines = []
        if op.name == "disable":
            lines.append("Stop managing this component. Installed files stay in place.")
        for before, row in zip(self.rows, rows, strict=True):
            if (
                row.node.branch
                or before.state == row.state
                or isinstance(row.state, NotSelected)
            ):
                continue
            action = "Install" if isinstance(row.state, Selected) else "Skip"
            lines.append(f"• {action} {row.node.path}")
        return "\n".join(lines)


def git_changes():
    result = subprocess.run(
        ["git", "--no-optional-locks", "status", "--short"],
        env={**os.environ, "GIT_NO_LAZY_FETCH": "1"},
        capture_output=True,
        text=True,
        errors="replace",
        check=False,
    )
    if result.returncode:
        return ["Could not inspect Git. Check the checkout and permissions."]
    return (
        [GIT_HINT, *result.stdout.splitlines()]
        if result.stdout
        else ["Checkout clean. Press r to refresh."]
    )


class Menu:
    def __init__(self, workflow):
        self.workflow = workflow
        self.page = self.group = ""
        self.index = self.scope_index = 0
        self.history = []
        self.query = self.result = ""
        self.offset = 0
        self.help = False
        self.components = None

    def open(self, page, group=""):
        self.history.append((self.page, self.group, self.index, self.scope_index))
        self.page, self.group, self.index, self.scope_index = page, group, 0, 0

    def back(self):
        if self.query:
            self.query, self.index = "", 0
        elif self.history:
            self.page, self.group, self.index, self.scope_index = self.history.pop()
        else:
            return False
        return True

    def snapshot(self, screen, scope=""):
        if scope not in self.workflow.reports:
            screen.erase()
            screen.addstr(0, 0, "Checking local state…")
            screen.refresh()
        return self.workflow.report(scope)

    def choices(self, screen):
        if self.page == "components":
            if self.components is None:
                self.components = Components(self.snapshot(screen))
            if self.query:
                matches = self.components.search(self.query)
                return f"Find: {self.query}  ({len(matches)})", matches, ""
            title = f"{self.group}   ·   " if self.group else ""
            return f"{title}Find: type a name", self.components.browse(self.group), ""
        if not self.page:
            return home(self.snapshot(screen))
        actions = GROUPS[self.page]
        title = self.page
        scope = ""
        if actions[self.index] in SCOPED:
            scope = list(SCOPES)[self.scope_index % len(SCOPES)]
            title += f"   ·   ← {SCOPES[scope]} →"
        report = self.snapshot(screen, scope)
        # Only upgrade is scoped in Setup. Installation always covers the machine.
        page_report = self.snapshot(screen) if self.page == "Setup" and scope else report
        items = []
        for name in actions:
            label = LABELS[name]
            if name in ("components", "git"):
                items.append(Choice(label, PREVIEWS[name], page=name))
                continue
            if name == "export" and scope == "apps":
                items.append(
                    Choice(label, "Apps cannot be exported. Change scope with ← →.")
                )
                continue
            op = Operation(name, scope if name in SCOPED else "")
            preview = report if name in SCOPED else page_report
            reason = blocker(op, preview)
            note = reason or PREVIEWS.get(name, "")
            if name == "status" or (
                not reason and name in ("sync", "upgrade", "install")
            ):
                note = "\n".join(filter(None, [note, *changes(preview)]))
            if name == "export" and report and not reason:
                additions = [r for r in report.checks if r.status == "EXPORT"]
                if additions:
                    note += "\n" + "\n".join(
                        f"• {r.category}: {r.message}" for r in additions
                    )
            items.append(Choice(label, note, None if reason else op))
        hint = LABELS.get(suggestion(page_report), "")
        if page_report and page_report.next_step == "none" and hint == LABELS["status"]:
            hint = ""
        return title, items, hint

    def refresh(self):
        self.workflow.reports.clear()
        self.components = None
        self.index = self.offset = 0

    def handle(self, key, items, choice):
        if key in (-1, 3):
            return False
        if key == curses.KEY_RESIZE:
            return True
        if self.help or key == ord("?"):
            self.help = not self.help
            return True
        if key in (curses.KEY_NPAGE, curses.KEY_PPAGE):
            self.offset += 3 if key == curses.KEY_NPAGE else -3
            return True
        self.offset = 0
        self.result = ""
        if key == 27 or (key == ord("q") and self.page != "components"):
            return self.back()
        if key in (curses.KEY_UP, curses.KEY_DOWN) and items:
            step = 1 if key == curses.KEY_DOWN else -1
            self.index = (self.index + step) % len(items)
        elif (
            key in (curses.KEY_LEFT, curses.KEY_RIGHT)
            and self.page in GROUPS
            and GROUPS[self.page][self.index] in SCOPED
        ):
            self.scope_index += 1 if key == curses.KEY_RIGHT else -1
        elif key in ENTER:
            if choice.page == "git":
                self.result = "\n".join(git_changes())
            elif choice.page:
                self.open(choice.page, choice.group)
            elif choice.operation:
                return choice.operation
        elif key == 18 or (key == ord("r") and self.page not in ("", "components")):
            self.refresh()
        elif self.page == "components" and key in (8, 127, curses.KEY_BACKSPACE):
            self.query, self.index = self.query[:-1], 0
        elif self.page in ("", "components") and 32 <= key < 127:
            if not self.page:
                self.open("components")
            self.query, self.index = (self.query + chr(key))[:40], 0
        return True

    def choose(self, screen):
        palette = init_screen(screen)
        palette["normal"] = curses.A_NORMAL
        while True:
            height, width = screen.getmaxyx()
            if width < 48 or height < 14:
                raise curses.error("small terminal")
            title, items, hint = self.choices(screen)
            self.index = min(self.index, max(0, len(items) - 1))
            choice = (
                items[self.index]
                if items
                else Choice("", "No matches. Esc clears the search.")
            )
            self.draw(screen, palette, title, items, hint, choice)
            action = self.handle(read_key(screen), items, choice)
            if action is not True:
                return action

    def details(self, choice, cols):
        op = choice.operation
        note = choice.note
        if op and op.name in ("enable", "disable") and self.components:
            note += "\n" + self.components.preview(op)
        if self.result and choice.page == "git":
            note = ""
        text = "\n".join(filter(None, (self.result, note)))
        return [
            part
            for row in text.splitlines()
            for part in wrap(row, cols, subsequent_indent="  ")
        ]

    def draw(self, screen, palette, title, items, hint, choice):
        height, width = screen.getmaxyx()
        cols = min(width - 1, 84)
        screen.erase()

        def line(y, text, style="normal"):
            screen.addnstr(y, 0, text, cols, palette[style])

        line(0, "Dotfiles   ·   This machine", "status")
        line(2, title, "header")
        op = choice.operation
        if self.help:
            lines = [
                "↑↓ Choose a task. ← → Change scope.",
                "Type a component name on the first screen.",
                "Ctrl-R refreshes. PgUp/PgDn scroll details.",
                "Esc clears search, goes back or exits.",
            ]
            if op:
                lines += ["Command: " + op.display(self.workflow.runner)]
            for y, part in enumerate(
                (p for text in lines for p in wrap(text, cols)), 4
            ):
                line(y, part)
            line(height - 1, "? or Esc  Close help", "help")
            screen.refresh()
            return
        detail = self.details(choice, cols)
        count = min(max(1, len(items)), max(3, height - 7 - min(len(detail), 6)))
        start = min(max(0, self.index - count // 2), max(0, len(items) - count))
        for i in range(start, min(start + count, len(items))):
            label = items[i].label
            if label == hint:
                label += "  ·  Next"
            if len(label) > cols - 3:
                label = label[:7] + "…" + label[-(cols - 11) :]
            selected = i == self.index
            line(
                4 + i - start,
                ((" › " if selected else "   ") + label).ljust(cols),
                "cursor" if selected else "normal",
            )
        top = 5 + count
        room = height - top - 2
        self.offset = min(max(0, self.offset), max(0, len(detail) - room))
        for y, part in enumerate(detail[self.offset : self.offset + room], top):
            line(y, part)
        if len(detail) > room:
            line(
                height - 2,
                f"PgUp/PgDn  {self.offset + 1}-{self.offset + room}/{len(detail)}",
                "help",
            )
        verb = op.name.title() if op else ("Open" if choice.page else "")
        back = "Clear" if self.query else ("Back" if self.page else "Exit")
        enter = f"Enter {verb}   " if verb else ""
        search = "   Type to search" if not self.page and cols >= 62 else ""
        line(height - 1, f"↑↓ Move   {enter}? Help   Esc {back}{search}", "help")
        screen.refresh()


def outcome(result: Result):
    if result.error:
        return result.error
    if result.exit_code:
        return f"{result.operation.name} failed (exit {result.exit_code}). See terminal output on exit."
    op = result.operation
    if op.name in ("enable", "disable"):
        return f"{op.name.title()}d {op.argument}."
    return f"{op.name} finished."


def run_menu(executable, runner):
    menu = Menu(Workflow(executable, runner))
    try:
        while operation := curses.wrapper(menu.choose):
            print(operation.display(runner), flush=True)
            result = menu.workflow.perform(operation)
            menu.components = None
            menu.result = outcome(result)
    except KeyboardInterrupt:
        return 130
    except curses.error:
        return 125
    except (InvalidTree, InvalidSelection, OSError) as error:
        print(f"Cannot load menu: {error}", file=sys.stderr)
        return 1
    return 0
