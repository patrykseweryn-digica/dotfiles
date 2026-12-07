#!/usr/bin/env python3
"""Run prek --all-files and report sorted per-hook wall-clock timings."""

from __future__ import annotations

import re
import subprocess
import sys
import time

HEADER_RE = re.compile(
    r"^(\S.*?)\.{2,}(?:\([^)]*\))?(Passed|Failed|Skipped)$"
)
DURATION_PART_RE = re.compile(r"(\d+(?:\.\d+)?)\s*(ms|s|m|h)")
DURATION_UNITS = {
    "ms": 0.001,
    "s": 1.0,
    "m": 60.0,
    "h": 3600.0,
}


def parse_duration(text: str) -> float:
    """Parse a prek duration string (e.g. '0.51s', '125ms', '1m 2.34s') into seconds."""
    stripped = text.strip()
    if not stripped:
        raise ValueError("empty duration")
    pos = 0
    total = 0.0
    matched = False
    for match in DURATION_PART_RE.finditer(stripped):
        if stripped[pos : match.start()].strip():
            raise ValueError(f"unsupported duration format: {text!r}")
        total += float(match.group(1)) * DURATION_UNITS[match.group(2)]
        pos = match.end()
        matched = True
    if not matched or stripped[pos:].strip():
        raise ValueError(f"unsupported duration format: {text!r}")
    return total


class TimingParser:
    """Incrementally parse prek --verbose --color never output."""

    def __init__(self) -> None:
        self.results: list[tuple[str, str, float]] = []
        self.skipped = 0
        self._current_status: str | None = None
        self._current_name: str | None = None
        self._current_id: str | None = None
        self._current_duration: float | None = None
        self._in_metadata = False

    def _flush(self) -> None:
        if self._current_status is None:
            return
        hook_id = self._current_id or self._current_name or "<unknown>"
        duration = (
            self._current_duration if self._current_duration is not None else 0.0
        )
        self.results.append((hook_id, self._current_status, duration))
        self._current_status = None
        self._current_name = None
        self._current_id = None
        self._current_duration = None
        self._in_metadata = False

    def feed(self, raw_line: str) -> None:
        line = raw_line.rstrip("\r\n")
        if self._in_metadata:
            if line.startswith("- hook id: "):
                self._current_id = line[len("- hook id: ") :].strip()
                return
            if line.startswith("- duration: "):
                self._current_duration = parse_duration(
                    line[len("- duration: ") :].strip()
                )
                return
            if line.startswith("- "):
                return
            self._in_metadata = False

        if not line or line[0].isspace() or line.startswith("- "):
            return

        match = HEADER_RE.match(line)
        if not match:
            return

        self._flush()
        name, raw_status = match.group(1).strip(), match.group(2)
        if raw_status == "Skipped":
            self.skipped += 1
            return
        self._current_name = name
        self._current_status = "PASS" if raw_status == "Passed" else "FAIL"
        self._current_id = None
        self._current_duration = None
        self._in_metadata = True

    def finish(self) -> None:
        self._flush()


def format_summary(
    results: list[tuple[str, str, float]],
    wall_seconds: float,
    skipped: int = 0,
) -> tuple[str, list[str]]:
    ordered = sorted(results, key=lambda item: (-item[2], item[0]))
    lines = [
        "Hook timings (slowest first):",
        "DURATION  STATUS  HOOK",
    ]
    failed: list[str] = []
    for hook_id, status, duration in ordered:
        lines.append(f"{duration:7.2f}s  {status:<6}  {hook_id}")
        if status != "PASS":
            failed.append(hook_id)
    total_hook_time = sum(item[2] for item in ordered)
    noun = "hook" if len(ordered) == 1 else "hooks"
    detail = f"sum of {len(ordered)} {noun}: {total_hook_time:.2f}s"
    if skipped:
        detail += f", {skipped} skipped"
    lines.append("")
    lines.append(f"Total wall time: {wall_seconds:.2f}s ({detail})")
    return "\n".join(lines), failed


def main(argv: list[str]) -> int:
    cmd = [
        "prek",
        "run",
        "--all-files",
        "--verbose",
        "--color",
        "never",
        "--no-hide-status",
        "--no-progress",
        *argv,
    ]
    parser = TimingParser()
    start = time.monotonic()
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    assert proc.stdout is not None
    try:
        for line in proc.stdout:
            sys.stdout.write(line)
            sys.stdout.flush()
            parser.feed(line)
    finally:
        proc.stdout.close()
        returncode = proc.wait()
    wall_seconds = time.monotonic() - start
    parser.finish()

    if not parser.results and returncode != 0:
        print(
            f"[ERROR] prek exited with code {returncode} before reporting hook timings.",
            file=sys.stderr,
        )
        return returncode

    summary, failed = format_summary(
        parser.results, wall_seconds, skipped=parser.skipped
    )
    sys.stdout.write("\n" + summary + "\n")
    sys.stdout.flush()

    if failed:
        print(f"[ERROR] Failed hooks: {', '.join(failed)}", file=sys.stderr)
        return returncode if returncode != 0 else 1
    return returncode


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
