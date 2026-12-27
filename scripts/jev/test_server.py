"""Exercise the MCP schema and the real SDK with an offline HTTP transport."""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx2
import server
import sync
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import CallToolResult
from typesafe_sdk import TypeSafeClient

QUESTION = {"monthly": {"type": "bool", "instructions": "Is the price monthly?"}}
ANSWER = {"monthly": {"type": "noul", "noul": 0.95}}
STATE = {"listing": "899 PLN per month"}
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="


class Classification(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.requests = []
        self.answers = dict(ANSWER)
        self.status = 200

        def respond(request):
            self.requests.append(request)
            return httpx2.Response(
                self.status,
                json={
                    "model": "jev-latest",
                    "answers": self.answers,
                    "usage": {"input_tokens": 40, "output_tokens": 2},
                },
            )

        transport = httpx2.MockTransport(respond)
        self.key = self.enterContext(
            patch.object(server, "local_key", return_value="offline")
        )
        self.enterContext(
            patch.object(
                server,
                "TypeSafeClient",
                side_effect=lambda **kw: TypeSafeClient(
                    transport=transport, compression=False, **kw
                ),
            )
        )

    async def call(self, questions=QUESTION, images=None):
        return await server.server.call_tool(
            "jev_classify",
            {
                "state": STATE,
                "questions": questions,
                "images": images,
            },
        )

    async def test_one_request_for_all_question_types(self):
        questions = {
            **QUESTION,
            "price": {
                "type": "choice",
                "instructions": "Price type?",
                "criteria": {"full": "total", "rate": "installment"},
            },
            "clarity": {
                "type": "score",
                "instructions": "Is it clear?",
                "criteria": ["unclear", "clear"],
            },
        }
        self.answers.update(
            {
                "price": {
                    "type": "choice",
                    "choice": "rate",
                    "confidence": 0.9,
                    "probabilities": {"full": 0.1, "rate": 0.9},
                },
                "clarity": {
                    "type": "score",
                    "score": 0.8,
                    "confidence": 0.9,
                    "legend": {"0": "unclear", "1": "clear"},
                    "probabilities": {"0": 0.2, "1": 0.8},
                },
            }
        )
        result = await self.call(questions)
        (request,) = self.requests
        self.assertEqual(str(request.url), "https://api.typesafe.ai/v1/systemone")
        self.assertNotIn("TypeSafe-Danger-Zone-Images", request.headers)
        body = json.loads(request.content)
        self.assertEqual(body["model"], "jev-latest")
        self.assertEqual(body["state"], STATE)
        self.assertEqual(body["questions"]["monthly"]["type"], "noul")
        assert isinstance(result, CallToolResult)
        data = result.structured_content
        assert data is not None
        self.assertEqual(
            data["answers"]["monthly"], {"type": "bool", "probability": 0.95}
        )
        self.assertEqual(data["answers"]["price"], self.answers["price"])
        self.assertEqual(data["answers"]["clarity"]["score"], 0.8)
        self.assertEqual(data["usage"]["input_tokens"], 40)

    async def test_image_upload(self):
        await self.call(
            images=[{"type": "image", "mimeType": "image/png", "data": PNG}]
        )
        (request,) = self.requests
        self.assertEqual(request.headers["TypeSafe-Danger-Zone-Images"], "true")
        self.assertIn(b"<image-1>", request.content)
        self.assertIn(b"\x89PNG", request.content)

    async def test_invalid_inputs_never_read_key(self):
        for questions, images in [
            ({}, None),
            ({"x": {"type": "choice", "instructions": "?"}}, None),
            (QUESTION, [{"mimeType": "image/jpeg", "data": PNG}]),
            (QUESTION, [{"mimeType": "image/png", "data": "file:///etc/hosts"}]),
        ]:
            with self.assertRaises(ToolError):
                await self.call(questions, images)
        self.key.assert_not_called()

    async def test_no_retry_or_error_body_disclosure(self):
        self.status = 429
        with self.assertRaisesRegex(
            ToolError, r"TypeSafe request failed \(HTTP 429\).$"
        ):
            await self.call()
        self.assertEqual(len(self.requests), 1)

    async def test_missing_answer_is_not_false(self):
        self.answers.clear()
        with self.assertRaisesRegex(ToolError, "missing or mismatched"):
            await self.call()


class LocalSetup(unittest.IsolatedAsyncioTestCase):
    async def test_stdio_discovery_without_credentials(self):
        params = StdioServerParameters(
            command=sys.executable, args=["-IB", server.__file__]
        )
        async with stdio_client(params) as streams, ClientSession(*streams) as client:
            await client.initialize()
            tools = (await client.list_tools()).tools
            self.assertEqual([tool.name for tool in tools], ["jev_classify"])

    def test_keychain_warning_only_checks_metadata(self):
        with (
            patch.object(sys, "platform", "darwin"),
            patch.object(sync.subprocess, "run") as lookup,
        ):
            lookup.return_value.returncode = 44
            self.assertIn("add your TypeSafe API key", sync.key_warning())
            self.assertEqual(
                lookup.call_args.args[0],
                [
                    "/usr/bin/security",
                    "find-generic-password",
                    "-s",
                    "jev-mcp",
                    "-a",
                    "typesafe",
                ],
            )
            for stream in ("stdin", "stdout", "stderr"):
                self.assertEqual(
                    lookup.call_args.kwargs[stream], sync.subprocess.DEVNULL
                )
            lookup.return_value.returncode = 0
            self.assertEqual(sync.key_warning(), "")
            lookup.return_value.returncode = 1
            self.assertIn("cannot check", sync.key_warning())
            lookup.side_effect = OSError
            self.assertIn("cannot check", sync.key_warning())

    def test_keychain(self):
        with (
            patch.object(server.sys, "platform", "darwin"),
            patch.object(
                server.subprocess, "check_output", return_value="test\n"
            ) as keychain,
        ):
            self.assertEqual(server.local_key(), "test")
            self.assertEqual(
                keychain.call_args.args[0][-5:],
                ["-s", "jev-mcp", "-a", "typesafe", "-w"],
            )
            keychain.side_effect = OSError
            with self.assertRaisesRegex(ToolError, "Keychain"):
                server.local_key()

    def test_linux_key_must_be_private_and_not_a_link(self):
        with (
            tempfile.TemporaryDirectory() as home,
            patch.dict(os.environ, HOME=home),
            patch.object(server.sys, "platform", "linux"),
        ):
            key = Path(home) / ".config/jev-mcp/api-key"
            self.assertIn("~/.config/jev-mcp/api-key", sync.key_warning())
            key.parent.mkdir(parents=True)
            key.touch(mode=0o600)
            self.assertIn("nonempty", sync.key_warning())
            key.write_text("test\n")
            key.chmod(0o644)
            self.assertIn("mode 600", sync.key_warning())
            with self.assertRaises(ToolError):
                server.local_key()
            key.chmod(0o600)
            self.assertEqual(sync.key_warning(), "")
            self.assertEqual(server.local_key(), "test")
            key.rename(key.with_suffix(".old"))
            key.symlink_to(key.with_suffix(".old"))
            self.assertIn("regular file", sync.key_warning())
            with self.assertRaises(ToolError):
                server.local_key()


if __name__ == "__main__":
    unittest.main()
