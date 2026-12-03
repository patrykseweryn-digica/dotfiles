"""Full-screen stdlib curses picker for the install tree."""

import curses
import os
import sys
from dataclasses import dataclass

from .contract import (
    Condition,
    ConditionUnmet,
    DependencyUnmet,
    InstallNode,
    InstallPath,
    InstallTree,
    InvalidSelection,
    MachineFacts,
    NodeResolution,
    NotSelected,
    PickerUnavailable,
    Platform,
    ResolvedTree,
    Selection,
    SelectionAction,
    TreeResolver,
    change_selection,
    resolve_tree,
)

CONDITION_TEXT: dict[Condition, str] = {
    Condition.SCREEN: "needs a screen",
    Condition.SUDO: "needs sudo",
    Condition.DARWIN: "macOS only",
    Condition.LINUX: "Linux only",
}

HELP_BAR = (
    "Arrows: move  Right/Left: expand/collapse  Space: toggle  "
    "Enter: save  q: cancel"
)


@dataclass(frozen=True)
class RenderedRow:
    path: InstallPath
    depth: int
    has_children: bool
    expanded: bool
    mark: str
    count: str
    note: str
    is_required: bool
    has_warning: bool


class PickerState:
    """Interactive tree state separated from curses rendering."""

    def __init__(
        self,
        tree: InstallTree,
        initial: Selection,
        facts: MachineFacts,
    ) -> None:
        self.tree = tree
        self.facts = facts
        self.selection = initial
        self.expanded: set[InstallPath] = set()
        self.cursor = 0
        self.scroll = 0
        self.status_message = ""

        self.children: dict[InstallPath | None, list[InstallPath]] = {None: []}
        self.parents: dict[InstallPath, InstallPath | None] = {}
        for node in tree.nodes:
            parent_str = str(node.path).rpartition("/")[0]
            parent = InstallPath(parent_str) if parent_str else None
            self.parents[node.path] = parent
            self.children.setdefault(parent, []).append(node.path)
            self.children.setdefault(node.path, [])

        self.resolver = TreeResolver(self.tree, self.selection.entries)
        self.resolved: ResolvedTree = resolve_tree(
            self.tree, self.selection, self.facts
        )
        self.by_path: dict[InstallPath, NodeResolution] = {}
        self._refresh()

    def _refresh(self) -> None:
        self.resolver = TreeResolver(self.tree, self.selection.entries)
        self.resolved = resolve_tree(self.tree, self.selection, self.facts)
        self.by_path = {res.node.path: res for res in self.resolved.nodes}
        visible = self.visible_paths()
        if visible:
            self.cursor = max(0, min(self.cursor, len(visible) - 1))
        else:
            self.cursor = 0

    def visible_paths(self) -> list[InstallPath]:
        result: list[InstallPath] = []

        def visit(parent: InstallPath | None) -> None:
            for path in self.children.get(parent, ()):
                result.append(path)
                if path in self.expanded:
                    visit(path)

        visit(None)
        return result

    def current_path(self) -> InstallPath | None:
        visible = self.visible_paths()
        if not visible:
            return None
        return visible[self.cursor]

    def move_up(self) -> None:
        self.status_message = ""
        if self.cursor > 0:
            self.cursor -= 1

    def move_down(self) -> None:
        self.status_message = ""
        visible = self.visible_paths()
        if self.cursor + 1 < len(visible):
            self.cursor += 1

    def page_up(self, step: int) -> None:
        self.status_message = ""
        self.cursor = max(0, self.cursor - max(1, step))

    def page_down(self, step: int) -> None:
        self.status_message = ""
        visible = self.visible_paths()
        if visible:
            self.cursor = min(len(visible) - 1, self.cursor + max(1, step))

    def jump_home(self) -> None:
        self.status_message = ""
        self.cursor = 0

    def jump_end(self) -> None:
        self.status_message = ""
        visible = self.visible_paths()
        if visible:
            self.cursor = len(visible) - 1

    def expand(self) -> None:
        self.status_message = ""
        path = self.current_path()
        if path is None:
            return
        kids = self.children.get(path, [])
        if not kids:
            return
        if path not in self.expanded:
            self.expanded.add(path)
        else:
            visible = self.visible_paths()
            if self.cursor + 1 < len(visible):
                self.cursor += 1

    def collapse(self) -> None:
        self.status_message = ""
        path = self.current_path()
        if path is None:
            return
        if path in self.expanded:
            self.expanded.remove(path)
            return
        parent = self.parents.get(path)
        if parent is not None:
            visible = self.visible_paths()
            if parent in visible:
                self.cursor = visible.index(parent)

    def toggle(self) -> None:
        path = self.current_path()
        if path is None:
            return
        res = self.by_path[path]
        if res.total_elements > 0:
            is_fully_selected = res.chosen_elements == res.total_elements
        else:
            is_fully_selected = self.resolver.chosen(path)
        action = (
            SelectionAction.DISABLE
            if is_fully_selected
            else SelectionAction.ENABLE
        )
        try:
            self.selection = change_selection(
                self.tree, self.selection, action, path
            )
            self.status_message = ""
            self._refresh()
        except InvalidSelection as error:
            self.status_message = str(error)

    def _unmet_conditions_for_unselected(
        self, path: InstallPath
    ) -> tuple[Condition, ...]:
        unmet: list[Condition] = []
        for condition in self.resolver.collect_conditions(path):
            if condition is Condition.SCREEN and not self.facts.screen:
                unmet.append(condition)
            elif (
                condition is Condition.DARWIN
                and self.facts.platform is not Platform.DARWIN
            ):
                unmet.append(condition)
            elif (
                condition is Condition.LINUX
                and self.facts.platform is not Platform.LINUX
            ):
                unmet.append(condition)
            elif (
                condition is Condition.SUDO
                and not self.facts.sudo
                and self.facts.platform is Platform.LINUX
            ):
                unmet.append(condition)
        if Condition.DARWIN in unmet or Condition.LINUX in unmet:
            unmet = [c for c in unmet if c is not Condition.SUDO]
        return tuple(unmet)

    def _unusable_dependency(self, path: InstallPath) -> InstallPath | None:
        for dep in self.resolver.collect_requires(path):
            if not self.resolver.usable(dep, self.facts, {path}):
                return dep
        return None

    def _describe_node(
        self, node: InstallNode, res: NodeResolution
    ) -> tuple[str, bool, bool]:
        is_required = self.resolver.required(node.path)
        state = res.state
        if isinstance(state, ConditionUnmet):
            parts = [CONDITION_TEXT[c] for c in state.conditions]
            text = ", ".join(parts)
            if state.admin_command:
                text = f"{text} (run: {state.admin_command})"
            dep = self._unusable_dependency(node.path)
            if dep is not None:
                text = f"{text}; requires {dep}"
            prefix = "required; ! " if is_required else "! "
            return f"{prefix}{text}", is_required, True
        if isinstance(state, DependencyUnmet):
            text = f"requires {state.dependency}"
            prefix = "required; ! " if is_required else "! "
            return f"{prefix}{text}", is_required, True
        if isinstance(state, NotSelected):
            hints: list[str] = []
            unmet = self._unmet_conditions_for_unselected(node.path)
            if unmet:
                hints.append(", ".join(CONDITION_TEXT[c] for c in unmet))
            dep = self._unusable_dependency(node.path)
            if dep is not None:
                hints.append(f"requires {dep}")
            if hints:
                return f"{node.label} ({'; '.join(hints)})", is_required, True
            return node.label, is_required, False
        if is_required:
            return f"required - {node.label}", True, False
        return node.label, False, False

    def rendered_rows(self) -> list[RenderedRow]:
        rows: list[RenderedRow] = []
        for path in self.visible_paths():
            res = self.by_path[path]
            node = res.node
            if res.total_elements > 0:
                if res.chosen_elements == res.total_elements:
                    mark = "[x]"
                elif res.chosen_elements > 0:
                    mark = "[~]"
                else:
                    mark = "[ ]"
                count = f"{res.chosen_elements} of {res.total_elements}"
            else:
                mark = "[x]" if self.resolver.chosen(path) else "[ ]"
                count = ""
            note, is_required, has_warning = self._describe_node(node, res)
            rows.append(
                RenderedRow(
                    path=path,
                    depth=str(path).count("/"),
                    has_children=bool(self.children.get(path)),
                    expanded=path in self.expanded,
                    mark=mark,
                    count=count,
                    note=note,
                    is_required=is_required,
                    has_warning=has_warning,
                )
            )
        return rows

    def header_text(self) -> str:
        top = self.children.get(None, ())
        chosen = sum(self.by_path[path].chosen_elements for path in top)
        total = sum(self.by_path[path].total_elements for path in top)
        return f"Install tree - {chosen} of {total} elements selected"

    def footer_text(self, rows: list[RenderedRow]) -> str:
        if self.status_message:
            return f"! {self.status_message}"
        if not rows:
            return ""
        row = rows[self.cursor]
        parts = [str(row.path)]
        if row.count:
            parts.append(f"({row.count})")
        if row.note:
            parts.append(f"- {row.note}")
        return " ".join(parts)

    def adjust_scroll(self, viewport_height: int) -> None:
        if viewport_height <= 0:
            self.scroll = 0
            return
        if self.cursor < self.scroll:
            self.scroll = self.cursor
        elif self.cursor >= self.scroll + viewport_height:
            self.scroll = self.cursor - viewport_height + 1


def _safe_addnstr(
    stdscr: curses.window,
    y: int,
    x: int,
    text: str,
    width: int,
    attr: int = 0,
) -> None:
    if width <= 0 or y < 0 or x < 0:
        return
    try:
        stdscr.addnstr(y, x, text, width, attr)
    except curses.error:
        pass


def _init_colors() -> dict[str, int]:
    palette = {
        "header": curses.A_BOLD,
        "help": curses.A_DIM,
        "selected": curses.A_NORMAL,
        "partial": curses.A_NORMAL,
        "off": curses.A_DIM,
        "warn": curses.A_BOLD,
        "cursor": curses.A_REVERSE,
        "status": curses.A_BOLD,
    }
    if os.environ.get("NO_COLOR") or not curses.has_colors():
        return palette
    try:
        curses.start_color()
        curses.use_default_colors()
        curses.init_pair(1, curses.COLOR_GREEN, -1)
        curses.init_pair(2, curses.COLOR_YELLOW, -1)
        curses.init_pair(3, curses.COLOR_CYAN, -1)
        palette["selected"] = curses.color_pair(1)
        palette["partial"] = curses.color_pair(2)
        palette["warn"] = curses.color_pair(2)
        palette["status"] = curses.color_pair(3) | curses.A_BOLD
    except curses.error:
        pass
    return palette


def _draw(
    stdscr: curses.window, state: PickerState, palette: dict[str, int]
) -> None:
    stdscr.erase()
    height, width = stdscr.getmaxyx()
    max_cols = max(0, width - 1)
    if height <= 0 or max_cols <= 0:
        stdscr.refresh()
        return

    _safe_addnstr(stdscr, 0, 0, state.header_text(), max_cols, palette["header"])
    if height > 1:
        _safe_addnstr(stdscr, 1, 0, HELP_BAR, max_cols, palette["help"])

    rows = state.rendered_rows()
    viewport_top = 2
    viewport_height = max(0, height - viewport_top - 1)
    state.adjust_scroll(viewport_height)

    visible_slice = rows[state.scroll : state.scroll + viewport_height]
    if visible_slice:
        lefts = [
            f"{'  ' * row.depth}{'-' if (row.has_children and row.expanded) else ('+' if row.has_children else ' ')} {row.mark} {row.path}"
            for row in visible_slice
        ]
        name_width = max(len(left) for left in lefts)
        count_width = max((len(row.count) for row in visible_slice), default=0)

        for offset, (row, left) in enumerate(
            zip(visible_slice, lefts, strict=True)
        ):
            idx = state.scroll + offset
            y = viewport_top + offset
            is_cursor = idx == state.cursor
            pointer = ">" if is_cursor else " "
            if count_width:
                line = f"{pointer} {left:<{name_width}}  {row.count:<{count_width}}  {row.note}".rstrip()
            else:
                line = f"{pointer} {left:<{name_width}}  {row.note}".rstrip()
            if is_cursor:
                attr = palette["cursor"]
                if len(line) < max_cols:
                    line = line.ljust(max_cols)
            elif row.has_warning:
                attr = palette["warn"]
            elif row.mark == "[~]":
                attr = palette["partial"]
            elif row.mark == "[x]":
                attr = palette["selected"]
            else:
                attr = palette["off"]
            _safe_addnstr(stdscr, y, 0, line, max_cols, attr)

    if height > 2:
        footer = state.footer_text(rows)
        footer_attr = palette["warn"] if state.status_message else palette["status"]
        _safe_addnstr(stdscr, height - 1, 0, footer, max_cols, footer_attr)

    stdscr.refresh()


def _read_key(stdscr: curses.window) -> int:
    ch = stdscr.getch()
    if ch != 27:
        return ch
    stdscr.timeout(50)
    try:
        second = stdscr.getch()
        if second == -1:
            return 27
        if second in (ord("["), ord("O")):
            third = stdscr.getch()
            return {
                ord("A"): curses.KEY_UP,
                ord("B"): curses.KEY_DOWN,
                ord("C"): curses.KEY_RIGHT,
                ord("D"): curses.KEY_LEFT,
                ord("H"): curses.KEY_HOME,
                ord("F"): curses.KEY_END,
            }.get(third, -2)
        return -2
    finally:
        stdscr.timeout(-1)


def _run_loop(stdscr: curses.window, state: PickerState) -> Selection | None:
    try:
        curses.curs_set(0)
    except curses.error:
        pass
    if hasattr(curses, "set_escdelay"):
        try:
            curses.set_escdelay(25)
        except curses.error:
            pass
    curses.raw()
    stdscr.keypad(True)
    palette = _init_colors()

    try:
        while True:
            _draw(stdscr, state, palette)
            ch = _read_key(stdscr)
            if ch in (-1, ord("q"), ord("Q"), 3):
                return None
            if ch in (curses.KEY_ENTER, 10, 13):
                return state.selection
            if ch in (curses.KEY_UP, ord("k")):
                state.move_up()
            elif ch in (curses.KEY_DOWN, ord("j")):
                state.move_down()
            elif ch in (curses.KEY_RIGHT, ord("l")):
                state.expand()
            elif ch in (curses.KEY_LEFT, ord("h")):
                state.collapse()
            elif ch == ord(" "):
                state.toggle()
            elif ch == curses.KEY_PPAGE:
                height, _ = stdscr.getmaxyx()
                state.page_up(max(1, height - 4))
            elif ch == curses.KEY_NPAGE:
                height, _ = stdscr.getmaxyx()
                state.page_down(max(1, height - 4))
            elif ch == curses.KEY_HOME:
                state.jump_home()
            elif ch == curses.KEY_END:
                state.jump_end()
            elif ch == curses.KEY_RESIZE:
                continue
    finally:
        try:
            curses.noraw()
        except curses.error:
            pass


def _terminal_uses_stderr() -> bool:
    if not sys.stdin.isatty():
        raise PickerUnavailable(
            "Terminal picker requires an interactive terminal (stdin is not a TTY)"
        )
    if sys.stdout.isatty():
        return False
    if sys.stderr.isatty():
        return True
    raise PickerUnavailable(
        "Terminal picker requires a terminal output (stdout is not a TTY)"
    )


def pick_selection(
    tree: InstallTree, initial: Selection, facts: MachineFacts
) -> Selection | None:
    """Open the full-screen terminal picker and return Selection or None."""
    use_stderr = _terminal_uses_stderr()
    state = PickerState(tree, initial, facts)
    sys.stdout.flush()
    sys.stderr.flush()
    saved_stdout = os.dup(1) if use_stderr else None
    if use_stderr:
        os.dup2(2, 1)
    try:
        return curses.wrapper(lambda stdscr: _run_loop(stdscr, state))
    except KeyboardInterrupt:
        return None
    except curses.error as error:
        raise PickerUnavailable(
            f"Terminal picker requires full-screen terminal support: {error}"
        ) from None
    finally:
        if saved_stdout is not None:
            os.dup2(saved_stdout, 1)
            os.close(saved_stdout)
