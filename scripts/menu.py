"""Pick one public command, then restore the terminal before running it."""

import curses
import sys
from contextlib import suppress
from textwrap import wrap

from cli_operations import Operation, execute
from install_tree.picker import init_screen, read_key


def draw(screen, palette, runner, title, page, cursor, in_dev, confirm, help_open):
    height, width = screen.getmaxyx()
    if height < 12 or width < 46:
        raise curses.error("Terminal too small")
    cols = min(width - 1, 66)
    height = min(height, 24)
    screen.erase()

    def line(y, text, style="header"):
        screen.addnstr(y, 0, text, cols, palette[style])

    line(0, title)
    rows = []
    targets = []
    focus = 0
    for item in page:
        if "|" not in item:
            if rows:
                rows.append(("", "help"))
            rows.append((item, "status"))
            continue
        label, target, detail = item.split("|")
        selected = len(targets) == cursor
        targets.append((target, detail))
        command = f"{runner} {target}" if target else "→"
        left = ("› " if selected else "  ") + label
        space = cols - 21
        if len(left) >= space:
            left = left[: space - 2] + "…"
        text = (left.ljust(space) + command).ljust(cols)
        rows.append((text, "cursor" if selected else "task"))
        if selected:
            focus = len(rows) - 1

    target, detail = targets[cursor]
    back = "Exit" if not in_dev else "Back"
    hint = f"↑↓ Move   Enter Select   ? Help   Esc {back}"
    if help_open:
        detail = (
            f"New machine? Run {runner} install, then {runner} status. "
            "Use sync for configuration or upgrade for new versions. "
            "Export local additions before syncing."
        )
        hint = "? or Esc Close help"
    elif confirm:
        hint = f"Run {runner} {target}?  y Yes   Esc No"
    lines = wrap(detail, cols)
    size = height - len(lines) - 4
    start = min(max(0, focus - size + 2), max(0, len(rows) - size))
    for y, (text, style) in enumerate(rows[start : start + size], 2):
        line(y, text, style)
    for y, text in enumerate(lines, height - 1 - len(lines)):
        line(y, text)
    line(height - 1, hint, "warn" if confirm else "help")
    screen.refresh()
    return target, len(targets)


def choose(screen, runner, title, items):
    palette = init_screen(screen)
    palette["task"] = curses.A_NORMAL
    split = items.index("Developer commands")
    developer = items[split:]
    primary = items[:split] + [
        "Developer commands||Run checks or rebuild the architecture map."
    ]
    page = primary
    previous = cursor = 0
    confirm = help_open = False

    while True:
        target, count = draw(
            screen, palette, runner, title, page, cursor, page is developer,
            confirm, help_open,
        )
        key = read_key(screen)
        if key in (-1, 3):
            return None
        if key == curses.KEY_RESIZE:
            continue
        if help_open:
            help_open = False
        elif confirm:
            if key in (ord("y"), ord("Y")):
                return target
            confirm = False
        elif key in (27, ord("q")):
            if page is primary:
                return None
            page, cursor = primary, previous
        elif key == ord("?"):
            help_open = True
        elif key in (curses.KEY_UP, ord("k")):
            cursor = (cursor - 1) % count
        elif key in (curses.KEY_DOWN, ord("j")):
            cursor = (cursor + 1) % count
        elif key in (10, 13, curses.KEY_ENTER):
            if not target:
                previous = cursor
                page, cursor = developer, 0
            elif target in ("status", "groups"):
                return target
            else:
                confirm = True


def main():
    executable, runner, title, *items = sys.argv[1:]
    with suppress(KeyboardInterrupt):
        try:
            target = curses.wrapper(choose, runner, title, items)
        except curses.error:
            return 125
        if target:
            operation = Operation(*target.split())
            print(operation.display(runner), flush=True)
            result = execute(executable, runner, operation)
            if result.error:
                print(result.error, file=sys.stderr)
            return result.exit_code
    return 0


if __name__ == "__main__":
    sys.exit(main())
