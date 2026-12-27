"""Expose TypeSafe System One to local MCP clients without sharing credentials."""

import base64
import os
import stat
import subprocess
import sys
from pathlib import Path
from typing import Annotated, Any, Literal

from mcp.server import MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from pydantic import BaseModel, ConfigDict, Field, StringConstraints
from typesafe_sdk import (
    Choice,
    Image,
    Noul,
    RetryPolicy,
    Score,
    TypeSafeAPIError,
    TypeSafeClient,
    TypeSafeError,
)

server = MCPServer("jev", version="1.0.0", subscriptions=False)
Text = Annotated[str, StringConstraints(pattern=r"\S")]


class Question(BaseModel):
    model_config = ConfigDict(extra="forbid")
    instructions: Text


class Pick(Question):
    type: Literal["choice"]
    criteria: dict[Text, Text | None] = Field(min_length=2)


class Rate(Question):
    type: Literal["score"]
    criteria: list[Text] = Field(min_length=2)


class Check(Question):
    type: Literal["bool"]
    criteria: dict[Literal["true", "false"], Text] | None = None


class Picture(BaseModel):
    model_config = ConfigDict(extra="forbid")
    type: Literal["image"] = "image"
    mime_type: Literal["image/png", "image/jpeg"] = Field(alias="mimeType")
    data: str = Field(description="Base64 image bytes, not a URL or file path.")

    def image(self) -> Image:
        try:
            raw = base64.b64decode(self.data, validate=True)
        except ValueError:
            raise ToolError("Invalid image base64.") from None
        if len(raw) > 16 * 1024 * 1024:
            raise ToolError("A Jev image cannot exceed 16 MiB.")
        magic = (
            b"\x89PNG\r\n\x1a\n" if self.mime_type == "image/png" else b"\xff\xd8\xff"
        )
        if not raw.startswith(magic):
            raise ToolError("Image bytes must match the PNG or JPEG MIME type.")
        return Image(raw)


def local_key() -> str:
    if sys.platform == "darwin":
        try:
            key = subprocess.check_output(
                [
                    "/usr/bin/security",
                    "find-generic-password",
                    "-s",
                    "jev-mcp",
                    "-a",
                    "typesafe",
                    "-w",
                ],
                text=True,
                stderr=subprocess.DEVNULL,
                timeout=30,
            ).strip()
        except (OSError, subprocess.SubprocessError, UnicodeError):
            key = ""
        if not key:
            raise ToolError(
                "Unlock or add Keychain password jev-mcp, account typesafe."
            )
        return key

    path = Path.home() / ".config/jev-mcp/api-key"
    error = "Create ~/.config/jev-mcp/api-key as a private file you own (mode 600)."
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, encoding="utf-8") as file:
            info = os.fstat(fd)
            if (
                not stat.S_ISREG(info.st_mode)
                or info.st_uid != os.getuid()
                or stat.S_IMODE(info.st_mode) != 0o600
            ):
                raise ToolError(error)
            key = file.read().strip()
    except (OSError, UnicodeError):
        raise ToolError(error) from None
    if not key:
        raise ToolError(error)
    return key


def sdk_question(question: Pick | Rate | Check) -> Choice | Score | Noul:
    if isinstance(question, Pick):
        return Choice(instructions=question.instructions, criteria=question.criteria)
    if isinstance(question, Rate):
        return Score(instructions=question.instructions, criteria=question.criteria)
    criteria = question.criteria or {}
    return Noul(
        instructions=question.instructions,
        criteria={
            "true": criteria.get("true"),
            "false": criteria.get("false"),
        },
    )


@server.tool()
def jev_classify(
    state: dict[str, Any],
    questions: Annotated[dict[Text, Pick | Rate | Check], Field(min_length=1)],
    images: list[Picture] | None = None,
) -> dict[str, Any]:
    """Send public state and optional images to TypeSafe in one paid Jev request.

    Never send private data or secrets. Key questions by ID. Use choice for
    named alternatives, score for ordered levels (lowest first), or bool for
    the probability of a statement. Images are <image-1>, <image-2>, etc.
    """
    if not state and not images:
        raise ToolError("Supply state or at least one image.")
    assets = {f"<image-{i}>": p.image() for i, p in enumerate(images or [], 1)}
    try:
        with TypeSafeClient(
            api_key=local_key(),
            base_url="https://api.typesafe.ai",
            model="jev-latest",
            retry=RetryPolicy(max_retries=0),
            timeout=30,
        ) as client:
            response = client.system_one(
                state=[*assets, state] if assets else state,
                questions={k: sdk_question(q) for k, q in questions.items()},
                assets=assets or None,
                extra_headers={"TypeSafe-Danger-Zone-Images": "true"}
                if assets
                else None,
            )
    except TypeSafeAPIError as exc:
        raise ToolError(f"TypeSafe request failed (HTTP {exc.status}).") from None
    except (TypeSafeError, ValueError):
        raise ToolError(
            "Could not send the request or validate the Jev response."
        ) from None

    answers = {}
    for name, question in questions.items():
        answer = response.answers.get(name)
        expected = "noul" if question.type == "bool" else question.type
        if answer is None or answer.type != expected:
            raise ToolError("Jev returned a missing or mismatched answer.")
        if answer.type == "noul":
            answers[name] = {"type": "bool", "probability": answer.noul}
        else:
            answers[name] = answer.model_dump(mode="json", exclude={"legend"})
    return {
        "model": response.model,
        "answers": answers,
        "usage": response.usage.model_dump(),
    }


if __name__ == "__main__":
    server.run(transport="stdio")
