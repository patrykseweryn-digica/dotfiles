"""Decide in one list whether to save, undo or skip each local change."""

import curses
import json
import os
import sys
from difflib import ndiff
from pathlib import Path
from textwrap import wrap

from install_tree.picker import init_screen, read_key

SAVE, UNDO, SKIP = "save", "undo", "skip"
KEYS = {ord("s"): SAVE, ord("u"): UNDO, ord("x"): SKIP}
GROUPS = {
    "claude": "Claude settings",
    "codex": "Codex settings",
    "pi": "Pi settings",
    "mcp": "MCP servers",
    "skills": "Skills",
    "plugins": "Plugins",
    "tools": "Command-line tools",
}
STATES = {"ADD": "new here", "REMOVE": "removed here"}
EFFECTS = {
    (SAVE, "ADD"): "Save: add it to the repo.",
    (SAVE, "REMOVE"): "Save: remove it from the repo too.",
    (SAVE, "CHANGE"): "Save: put this machine's version in the repo.",
    (UNDO, "ADD"): "Undo: remove it from this machine.",
    (UNDO, "REMOVE"): "Undo: bring it back on this machine.",
    (UNDO, "CHANGE"): "Undo: restore the repo version on this machine.",
}
HELP = "↑↓ Move   S Save   U Undo   X Skip   A Save all   Enter Review   Esc Cancel"
SHORT_HELP = "↑↓  S Save  U Undo  X Skip  A All  Enter  Esc"
ENTER = (10, 13, curses.KEY_ENTER)


class Decisions:
    """The list and its choices, without any drawing."""

    def __init__(self, changes):
        self.changes = changes
        self.choice = {change["id"]: SKIP for change in changes}
        # A group row comes first and applies a choice to its whole group.
        self.rows = []
        for kind in GROUPS:
            group = [change for change in changes if change["kind"] == kind]
            if group:
                self.rows += [kind, *group]
        self.index = 1
        self.message = ""

    def current(self):
        """Return the group name, or "" on a change, and the changes below it."""
        row = self.rows[self.index]
        if isinstance(row, str):
            return GROUPS[row], [c for c in self.changes if c["kind"] == row]
        return "", [row]

    def move(self, step):
        self.message = ""
        self.index = min(max(0, self.index + step), len(self.rows) - 1)

    def decide(self, choice):
        group, targets = self.current()
        self.message = ""
        allowed = [c for c in targets if choice != UNDO or not c["keep"]]
        for change in allowed:
            self.choice[change["id"]] = choice
        if len(allowed) < len(targets):
            blocked = next(c for c in targets if c not in allowed)
            self.message = f"Cannot undo {blocked['name']}: {blocked['keep']}"
        elif not group:
            # Never land on a group, where the next key would decide for all.
            following = range(self.index + 1, len(self.rows))
            self.index = next(
                (i for i in following if not isinstance(self.rows[i], str)), self.index
            )

    def save_all(self):
        self.message = ""
        self.choice = dict.fromkeys(self.choice, SAVE)

    def chosen(self, choice):
        return [c for c in self.changes if self.choice[c["id"]] == choice]

    def handle(self, key):
        """Return True to review, False to cancel and None to keep going."""
        if key in (-1, 3, 27, ord("q")):
            return False
        if key in ENTER:
            if len(self.chosen(SKIP)) < len(self.changes):
                return True
            self.message = "Nothing chosen yet. Press S or U on a change."
        elif key in (curses.KEY_UP, ord("k")):
            self.move(-1)
        elif key in (curses.KEY_DOWN, ord("j")):
            self.move(1)
        elif key in (curses.KEY_HOME, curses.KEY_END):
            self.move(len(self.rows) * (1 if key == curses.KEY_END else -1))
        elif key in (1, ord("a")):
            self.save_all()
        elif key in KEYS:
            self.decide(KEYS[key])
        elif key == ord(" "):
            _, targets = self.current()
            order = [SAVE, UNDO, SKIP]
            if any(change["keep"] for change in targets):
                order.remove(UNDO)
            now = self.choice[targets[0]["id"]]
            index = self.index
            self.decide(order[(order.index(now) + 1) % len(order)])
            self.index = index  # Stay, so that Space can be pressed again.
        return None

    def details(self):
        group, targets = self.current()
        if group:
            return [f"{group}: a key here applies to all {len(targets)}."]
        change = targets[0]
        choice = self.choice[change["id"]]
        lines = [
            EFFECTS.get(
                (choice, change["action"]), "Skip: leave it. Export asks again later."
            )
        ]
        before, after = change["before"], change["after"]
        if change["action"] != "CHANGE":
            text = pretty(after if change["action"] == "ADD" else before)
            return lines + text
        lines.append("- repo   + this machine")
        return lines + [
            line
            for line in ndiff(pretty(before), pretty(after))
            if line.startswith(("+ ", "- "))
        ]


def pretty(value):
    # A JSON comma would mark an unchanged last item as different.
    text = json.dumps(value, indent=2, ensure_ascii=False)
    return [line.rstrip(",") for line in text.splitlines()]


def draw(screen, palette, state):
    height, width = screen.getmaxyx()
    cols = width - 1
    if height < 10 or width < 46:
        raise curses.error("small terminal")
    screen.erase()

    def line(y, text, style=curses.A_NORMAL):
        # Values can hold control characters, which would move the cursor.
        text = "".join(char if char.isprintable() else "?" for char in text)
        screen.addnstr(y, 0, text, cols, style)

    counts = "   ".join(f"{len(state.chosen(c))} {c}" for c in (SAVE, UNDO, SKIP))
    line(0, f"What to do with each local change?   {counts}", palette["header"])
    detail = [
        part
        for text in state.details()
        for part in (wrap(text, cols, drop_whitespace=False) or [""])
    ]
    room = max(3, min(len(detail), (height - 5) // 2))
    count = height - room - 5
    start = min(max(0, state.index - count // 2), max(0, len(state.rows) - count))
    styles = {SAVE: "selected", UNDO: "warn", SKIP: "off"}
    for y, row in enumerate(state.rows[start : start + count], 2):
        selected = start + y - 2 == state.index
        if isinstance(row, str):
            text, style = GROUPS[row], palette["header"]
        else:
            choice = state.choice[row["id"]]
            note = STATES.get(row["action"], "changed")
            text = f"  [{choice:^4}] {row['name']}  ({note})"
            style = palette[styles[choice]]
        text = ("› " if selected else "  ") + text
        line(y, text.ljust(cols), palette["cursor"] if selected else style)
    for y, text in enumerate(detail[:room], height - room - 2):
        style = curses.A_NORMAL
        if text.startswith("+ "):
            style = palette["selected"]
        elif text.startswith("- "):
            style = palette["warn"]
        if y == height - 3 and len(detail) > room:
            text = f"… {len(detail) - room + 1} more lines in the review"
        line(y, text, style)
    if state.message:
        line(height - 1, f"! {state.message}", palette["warn"])
    else:
        line(height - 1, HELP if cols >= len(HELP) else SHORT_HELP, palette["help"])
    screen.refresh()


def choose(screen, state):
    palette = init_screen(screen)
    curses.raw()  # Ctrl+C arrives as a key, so it cancels like Esc.
    while True:
        draw(screen, palette, state)
        result = state.handle(read_key(screen))
        if result is not None:
            return result


def main():
    root = Path(sys.argv[1])
    state = Decisions(json.loads((root / "rows.json").read_text()))
    os.environ.setdefault("ESCDELAY", "25")
    try:
        accepted = curses.wrapper(choose, state)
    except curses.error:
        print(
            "[ERROR] The export menu needs a terminal of at least 46x10",
            file=sys.stderr,
        )
        return 1
    if not accepted:
        return 130
    for name, choice in (("selected", SAVE), ("undone", UNDO)):
        rows = [
            "\t".join(change[key] for key in ("id", "action", "kind", "name")) + "\n"
            for change in state.chosen(choice)
        ]
        (root / name).write_text("".join(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
