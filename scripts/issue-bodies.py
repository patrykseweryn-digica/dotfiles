#!/usr/bin/env -S uv run --no-project --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Check and publish GitHub issue bodies stored in issues/<number>.md.

  issue-bodies.py check    Reject a harness list that names an unknown tool.
  issue-bodies.py publish  Write each issue file to GitHub.

The install tree owns the harness names. CI on master runs publish.
Do not ask the operator to paste an issue body.
"""

import argparse
import json
import os
import re
import sys
import tomllib
import urllib.error
import urllib.request
from pathlib import Path

TREE = "config/install-tree.toml"
REPO = "p-severin/dotfiles"
# The removed OpenCode list, kept so the check still fails on that text.
PAST_LABELS = ("Claude Code", "Codex", "Pi", "Cursor CLI", "Grok Build")
PAST_LIST = (
    "wszystkich agentów: Claude Code, Codex, Pi, OpenCode, Cursor CLI "
    "i Grok Build."
)
PAST_SIZES = (
    "Fakty z Raspberry Pi (2026-11-11): Claude Code zajmuje 651 MB, "
    "Cursor CLI 638 MB, Codex 392 MB, OpenCode 202 MB, Pi 179 MB, a Grok "
    "Build 165 MB."
)
CAMEL = re.compile(r"\b[A-Z][a-z]+(?:[A-Z][A-Za-z0-9]*)+\b")


def harness_labels(root):
    """Return harness tool names in install-tree order."""
    declared = tomllib.loads((root / TREE).read_text())
    labels = []
    for path, spec in declared.items():
        parent, _, _ = path.rpartition("/")
        if parent == "agents/harness":
            labels.extend(spec.get("tools", []))
    return tuple(labels)


def unknown_names(text, labels):
    """Return CamelCase names in a paragraph that already lists two harnesses."""
    found = []
    for label in sorted(labels, key=len, reverse=True):
        pattern = re.compile(rf"(?<!\w){re.escape(label)}(?!\w)")
        if pattern.search(text):
            found.append(label)
            text = pattern.sub(" ", text)
    if len(found) < 2:
        return []
    return sorted(set(CAMEL.findall(text)))


def prove_past_mistake(labels):
    """Fail if the removed OpenCode paragraphs would now pass."""
    errors = []
    if "OpenCode" not in unknown_names(PAST_LIST, PAST_LABELS):
        errors.append("past agent list no longer rejects OpenCode")
    if "OpenCode" not in unknown_names(PAST_SIZES, PAST_LABELS):
        errors.append("past size sentence no longer rejects OpenCode")
    kept = "wszystkich agentów: " + ", ".join(labels[:-1]) + f" i {labels[-1]}."
    if unknown_names(kept, labels):
        errors.append("current harness list was rejected")
    if unknown_names("tylko Claude Code i Codex.", labels):
        errors.append("an example of two harnesses was rejected")
    if unknown_names("Codex skills never install without Codex.", labels):
        errors.append("one harness mention was rejected")
    return errors


def check(root):
    labels = harness_labels(root)
    errors = prove_past_mistake(labels)
    for path in sorted((root / "issues").glob("[0-9]*.md")):
        # One line. A whole spec paragraph also names fonts and apps.
        for line in path.read_text().splitlines():
            for name in unknown_names(line, labels):
                errors.append(
                    f"{path.relative_to(root)}: names {name}, which is not an "
                    "agents/harness tool. Edit the issue file. CI publishes it."
                )
    return errors


def issue_files(root):
    files = sorted((root / "issues").glob("[0-9]*.md"))
    if not files:
        raise SystemExit("issues/: no numbered issue body")
    return files


def github_json(token, method, url, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    request = urllib.request.Request(url, data=data, method=method)
    request.add_header("Authorization", f"Bearer {token}")
    request.add_header("Accept", "application/vnd.github+json")
    request.add_header("X-GitHub-Api-Version", "2022-11-28")
    try:
        with urllib.request.urlopen(request) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        if error.code == 403:
            raise SystemExit(
                "GitHub refused the issue write. Push the issue file to "
                "master. The publish workflow writes it."
            ) from error
        detail = error.read().decode()
        raise SystemExit(f"GitHub {error.code} for {url}: {detail}") from error


def publish(root):
    token = os.environ.get("GITHUB_TOKEN", "")
    if not token:
        raise SystemExit("Set GITHUB_TOKEN. The publish workflow on master sets it.")
    repo = os.environ.get("GITHUB_REPOSITORY", REPO)
    for path in issue_files(root):
        number = path.stem
        url = f"https://api.github.com/repos/{repo}/issues/{number}"
        body = path.read_text().strip() + "\n"
        live = github_json(token, "GET", url)["body"] or ""
        if live.strip() == body.strip():
            print(f"issue {number}: already published")
            continue
        github_json(token, "PATCH", url, {"body": body})
        print(f"issue {number}: published")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("check", "publish"))
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    args = parser.parse_args()
    if args.command == "check":
        errors = check(args.root)
        if errors:
            sys.exit("\n".join(errors))
        print("Issue bodies match the install tree.")
        return
    publish(args.root)


if __name__ == "__main__":
    main()
