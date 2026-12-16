"""Run with python3 tests/agent.py [path-to-aigo-builder-agent]."""

import json
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        data = self.rfile.read(int(self.headers["Content-Length"])).decode()
        is_token = self.path == "/token"
        body = parse_qs(data) if is_token else json.loads(data)
        self.server.calls.append((self.path, self.headers, body))
        queue = self.server.tokens if is_token else self.server.replies
        status, reply = (
            queue.pop(0) if queue else (500, {"error": "unexpected request"})
        )
        encoded = json.dumps(reply).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        if status == 302:
            self.send_header("Location", "/redirect")
        self.end_headers()
        self.wfile.write(encoded)


def turn(provider, *calls, tokens=10):
    parts = [(str(i), name, args) for i, (name, args) in enumerate(calls, 1)]
    usage = {"input_tokens": tokens, "output_tokens": 2}
    if provider == "anthropic":
        content = [
            {"type": "tool_use", "name": n, "id": i, "input": a} for i, n, a in parts
        ]
        return 200, {
            "content": content or [{"type": "text", "text": "looking"}],
            "usage": usage,
        }
    if provider == "openai":
        output = [
            {
                "type": "function_call",
                "call_id": i,
                "name": n,
                "arguments": json.dumps(a),
            }
            for i, n, a in parts
        ]
        return 200, {"output": output, "usage": usage}
    if provider == "gcp.gemini":
        content = {
            "parts": [
                {
                    "functionCall": {"name": n, "args": a},
                    "thoughtSignature": "signature",
                }
                for _, n, a in parts
            ]
        }
        return 200, {
            "candidates": [{"content": content}],
            "usageMetadata": {
                "promptTokenCount": tokens,
                "candidatesTokenCount": 1,
                "thoughtsTokenCount": 1,
            },
        }
    tool_calls = [
        {
            "id": i,
            "type": "function",
            "function": {"name": n, "arguments": json.dumps(a)},
        }
        for i, n, a in parts
    ]
    return 200, {
        "choices": [{"message": {"role": "assistant", "tool_calls": tool_calls}}],
        "usage": {"prompt_tokens": tokens, "completion_tokens": 2},
    }


STOP = ("stop", {"reason": "NoAppFound", "detail": "empty"})
LIST = ("list", {"path": "."})
GOOD = "FROM busybox:1.37\nUSER 1000:0\n"
FAIL = ("build", {"dockerfile": "FROM FAIL\n", "facts": "node 24.9"})
MODEL_KEY = {"AIGO_MODEL_API_KEY": "fixture-model-key"}


class Agent(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), Provider)
        cls.base = "http://127.0.0.1:" + str(cls.server.server_port)
        cls.thread = threading.Thread(target=cls.server.serve_forever)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.thread.join()
        cls.server.server_close()

    def setUp(self):
        self.server.calls = []
        self.server.tokens = []
        self.server.replies = []
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.repo = self.root / "context"
        self.out = self.root / "out"
        self.previous = self.root / "previous"
        for path in (self.repo, self.out, self.previous):
            path.mkdir()
        mock = self.root / "buildctl"
        fixture = Path(__file__).with_name("agent_buildctl.py").read_text()
        mock.write_text(f"#!{sys.executable} -I\n" + fixture)
        mock.chmod(0o700)

    def invoke(self, *args, env=None):
        return subprocess.run(
            [AGENT, *args],
            cwd=self.root,
            env={"PATH": str(self.root), "TMPDIR": str(self.root), **(env or {})},
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )

    def agent(self, *args, provider="anthropic", env=None, code=2):
        result = self.invoke(
            "--context",
            self.repo,
            "--buildkit=unix:///mock",
            "--out",
            self.out,
            "--provider",
            provider,
            "--model",
            "future",
            "--base-url",
            self.base,
            *args,
            env=MODEL_KEY if env is None else env,
        )
        self.assertEqual(result.returncode, code, (result.stdout, result.stderr))
        self.assertEqual(result.stderr, "")
        encoded = (self.out / "info.json").read_text()
        self.assertEqual(result.stdout.splitlines()[-1], encoded)
        self.assertLessEqual(len(encoded.encode()), 4096)
        if code == 0:
            self.assertEqual(
                result.stdout,
                (self.out / "Dockerfile").read_text().rstrip() + "\n" + encoded + "\n",
            )
        self.assertFalse(list(self.root.glob("aigo-builder-agent-*")))
        return json.loads(encoded)

    def builds(self):
        path = self.root / "builds.jsonl"
        return (
            [json.loads(line) for line in path.read_text().splitlines()]
            if path.exists()
            else []
        )

    def test_cli(self):
        self.assertIn("aigo-builder-agent", self.invoke("--version").stdout)
        self.assertIn("--review", self.invoke("--help").stdout)
        self.assertEqual(self.invoke("--unknown").returncode, 2)
        result = self.invoke(
            "--context",
            "missing",
            "--buildkit",
            "mock",
            "--model",
            "m",
            "--provider",
            "p",
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("aigo-builder-agent", result.stderr)

    def test_repository_precedes_previous_and_never_calls_model(self):
        (self.repo / "Dockerfile").write_text("FROM scratch\n\n")
        (self.previous / "Dockerfile").write_text(GOOD)
        (self.out / "Dockerfile.dockerignore").write_text("stale")
        info = self.agent(
            "--previous", self.previous, provider="unknown", env={}, code=0
        )
        self.assertEqual(
            info,
            {
                "source": "repository",
                "modelCalled": False,
                "inputTokens": 0,
                "outputTokens": 0,
            },
        )
        self.assertFalse((self.out / "Dockerfile.dockerignore").exists())
        (self.repo / "Dockerfile.dockerignore").write_text("secrets/\n")
        self.agent(code=0)
        self.assertEqual(
            (self.out / "Dockerfile.dockerignore").read_text(), "secrets/\n"
        )
        self.assertFalse(self.builds())
        self.assertFalse(self.server.calls)

    def test_previous_policy_and_single_mandatory_suffix(self):
        (self.previous / "Dockerfile").write_text(GOOD + "# NOISY\n")
        (self.previous / "Dockerfile.dockerignore").write_text("dist\n!.env\n")
        info = self.agent(
            "--previous",
            self.previous,
            "--registry",
            "example.test:5000",
            "--tlsdir",
            "/tls",
            code=0,
        )
        self.assertEqual(info["source"], "previous")
        (build,) = self.builds()
        args = build["args"]
        self.assertEqual(args[:4], ["--addr", "unix:///mock", "--tlsdir", "/tls"])
        self.assertNotIn("--allow", args)
        self.assertIn("cmdline=dockerfile.v0", args)
        self.assertIn("type=oci,dest=-", args)
        self.assertEqual(
            build["policy"],
            {
                "version": 1,
                "rules": [
                    {"action": 1, "selector": {"identifier": "*", "match_type": 0}},
                    {
                        "action": 0,
                        "selector": {"identifier": "local://context", "match_type": 1},
                    },
                    {
                        "action": 0,
                        "selector": {
                            "identifier": "local://dockerfile",
                            "match_type": 1,
                        },
                    },
                    {
                        "action": 0,
                        "selector": {
                            "identifier": "docker-image://example.test:5000/*",
                            "match_type": 0,
                        },
                    },
                ],
            },
        )
        self.assertTrue(build["ignore"].startswith("dist\n!.env\n**/.env.*"))
        self.assertEqual(
            (self.out / "Dockerfile.dockerignore").read_text(), build["ignore"]
        )
        self.agent("--previous", self.out, code=0)
        self.assertEqual(self.builds()[1]["ignore"], build["ignore"])
        self.assertFalse(self.server.calls)

    def test_review_applies_gzip_level_to_the_oci_export(self):
        (self.repo / "Dockerfile").write_text(GOOD)
        self.agent("--review", env={"AIGO_IMAGE_GZIP_LEVEL": "1"}, code=0)
        (build,) = self.builds()
        self.assertIn("type=oci,dest=-,compression-level=1", build["args"])
        self.assertFalse(self.server.calls)

    def test_review_uses_root_ignore_and_skips_previous(self):
        (self.previous / "Dockerfile").write_text("FROM FAIL")
        (self.repo / "Dockerfile").write_text(GOOD)
        (self.repo / ".dockerignore").write_text("node_modules\n")
        info = self.agent("--review", "--previous", self.previous, code=0)
        self.assertEqual(info["source"], "repository")
        self.assertEqual(
            (self.out / "Dockerfile.dockerignore").read_text(), "node_modules\n"
        )
        self.assertTrue(self.builds()[0]["ignore"].startswith("node_modules\n**/.env."))
        (self.repo / "Dockerfile").unlink()
        self.server.replies = [turn("anthropic", STOP)]
        self.assertEqual(
            self.agent("--review", "--previous", self.previous)["reason"], "NoAppFound"
        )
        self.assertEqual(len(self.builds()), 1)

    def test_root_invalid_and_failed_trials_are_hints(self):
        for dockerfile, expected, review in [
            ("FROM example\n", "no user", True),
            ("USER 0:0", "UID 0", False),
            ("USER nobody", "numeric UID", True),
            ("USER 2147483648", "not in 1 to", False),
            ("INVALID", "cannot read the image config", True),
            ("FROM FAIL", "missing dependency", False),
        ]:
            with self.subTest(dockerfile=dockerfile):
                (self.repo / "Dockerfile").unlink(missing_ok=True)
                folder = self.repo if review else self.previous
                (folder / "Dockerfile").write_text(dockerfile)
                self.server.replies = [turn("anthropic", STOP)]
                options = ["--review"] if review else ["--previous", self.previous]
                info = self.agent(*options)
                self.assertEqual(info["reason"], "NoAppFound")
                text = self.server.calls[-1][2]["messages"][0]["content"]
                self.assertIn("no longer builds", text)
                self.assertIn(dockerfile, text)
                self.assertIn(expected, text)

    def test_provider_round_trips(self):
        (self.repo / "app").write_text("port = 3000\n")
        (self.repo / ".env").write_text("never-read")
        (self.root / "outside").write_text("outside-content")
        (self.repo / "link").symlink_to(self.root / "outside")
        for provider, path, key, header in [
            ("anthropic", "/v1/messages", "ANTHROPIC_API_KEY", "x-api-key"),
            ("openai", "/responses", "OPENAI_API_KEY", "Authorization"),
            (
                "gcp.gemini",
                "/v1beta/models/future:generateContent",
                "GEMINI_API_KEY",
                "x-goog-api-key",
            ),
            ("openrouter", "/chat/completions", "OPENROUTER_API_KEY", "Authorization"),
            (
                "hyperbolic",
                "/v1/chat/completions",
                "HYPERBOLIC_API_KEY",
                "Authorization",
            ),
        ]:
            with self.subTest(provider=provider):
                self.server.calls.clear()
                self.server.replies = [
                    turn(
                        provider,
                        LIST,
                        ("grep", {"path": ".", "pattern": "port"}),
                        ("read", {"path": "link"}),
                    ),
                    turn(provider, STOP),
                ]
                info = self.agent(provider=provider, env={key: "fixture"})
                self.assertEqual(
                    info,
                    {
                        "reason": "NoAppFound",
                        "detail": "empty",
                        "modelCalled": True,
                        "inputTokens": 20,
                        "outputTokens": 4,
                    },
                )
                first, last = self.server.calls
                self.assertEqual(first[0], path)
                self.assertEqual(
                    first[1][header],
                    "Bearer fixture" if header == "Authorization" else "fixture",
                )
                self.assertNotIn("tool_choice", first[2])
                tools = first[2]["tools"]
                self.assertEqual(
                    len(
                        tools[0]["functionDeclarations"]
                        if provider == "gcp.gemini"
                        else tools
                    ),
                    7,
                )
                sent = json.dumps(last[2])
                for value in [
                    "app (12 B)",
                    "app:1: port = 3000",
                    "outside the repository or hidden",
                ]:
                    self.assertIn(value, sent)
                for value in ["outside-content", "never-read"]:
                    self.assertNotIn(value, sent)
                if provider == "gcp.gemini":
                    self.assertIn("signature", sent)
                    self.assertEqual(
                        last[2]["contents"][-1]["parts"][0]["functionResponse"]["name"],
                        "list",
                    )
                elif provider == "openai":
                    self.assertEqual(last[2]["input"][-1]["call_id"], "3")
                elif provider == "anthropic":
                    self.assertTrue(last[2]["messages"][-1]["content"][-1]["is_error"])
                else:
                    self.assertEqual(last[2]["messages"][-1]["tool_call_id"], "3")

    def test_retries_redact_streams_and_finish_only_the_built_files(self):
        finish = ("finish", {"port": 3000, "language": "node", "notes": ["uses pnpm"]})
        self.server.replies = [
            turn("anthropic"),
            turn(
                "anthropic",
                finish,
                ("stop", {"reason": "BudgetSpent", "detail": "forged"}),
            ),
            turn("anthropic", FAIL),
            turn("anthropic", ("read_build_log", {"page": 0})),
            turn(
                "anthropic",
                (
                    "build",
                    {"dockerfile": GOOD, "dockerignore": "dist", "facts": "node"},
                ),
            ),
            turn("anthropic", finish),
        ]
        info = self.agent(
            "--secret",
            "PKG",
            env={**MODEL_KEY, "AIGO_SECRET_PKG": "fixture-build-value"},
            code=0,
        )
        self.assertEqual(info["source"], "agent")
        self.assertEqual(
            info["details"],
            {
                "port": 3000,
                "language": "node",
                "version": "",
                "versionSource": "",
                "notes": ["uses pnpm"],
                "buildVariables": [],
                "runtimeVariables": [],
            },
        )
        self.assertEqual(info["inputTokens"], 60)
        self.assertEqual((self.out / "Dockerfile").read_text(), GOOD)
        failure, success = self.builds()
        self.assertEqual(
            (self.out / "Dockerfile.dockerignore").read_text(), success["ignore"]
        )
        self.assertEqual(success["dockerfile"], GOOD)
        self.assertTrue(failure["secret"])
        self.assertFalse(failure["model_key"])
        self.assertIn("id=PKG,env=AIGO_SECRET_PKG", failure["args"])
        self.assertNotIn("fixture-build-value", str(failure))
        messages = json.dumps(self.server.calls[-1][2]["messages"])
        for value in [
            "Reply with a tool call",
            "call build first",
            "not one stop takes",
            "missing dependency",
            "Facts kept",
            "node 24.9",
            "page 0 of 1",
            "[secret PKG]",
            "Call finish",
        ]:
            self.assertIn(value, messages)
        self.assertNotIn("fixture-", messages)
        self.assertNotIn("uild-value", messages)

    def test_host_budgets(self):
        self.server.replies = [turn("openai", FAIL, FAIL, FAIL, FAIL, FAIL)]
        failure = self.agent(provider="openai")
        self.assertEqual(failure["reason"], "BuildKeepsFailing")
        self.assertIn("exit code: 1", failure["detail"])
        self.assertEqual(len(self.builds()), 4)

        for replies, expected in [
            ([turn("openai", LIST, tokens=1_000_000)], "input tokens"),
            ([turn("openai", ("unknown", {"padding": "z" * 205000}))], "conversation"),
            ([turn("openai", LIST)] * 40, "40 model calls"),
        ]:
            with self.subTest(expected=expected):
                self.server.calls.clear()
                self.server.replies = list(replies)
                info = self.agent(provider="openai")
                self.assertEqual(info["reason"], "BudgetSpent")
                self.assertIn(expected, info["detail"])
                self.assertEqual(len(self.server.calls), len(replies))

    def test_connection_and_model_errors(self):
        info = self.agent(provider="openai", env={})
        self.assertEqual(info["reason"], "ModelKeyMissing")
        self.assertEqual(info["detail"], "set OPENAI_API_KEY")
        self.assertFalse(info["modelCalled"])
        info = self.agent(provider="gemini", env={})
        self.assertEqual(info["reason"], "ModelFailed")
        self.assertIn("gcp.gemini", info["detail"])
        self.assertFalse(self.server.calls)
        for status, body in [
            (502, "fixture-model-key"),
            (302, {}),
            (200, {"missing": "message"}),
        ]:
            with self.subTest(status=status):
                self.server.calls.clear()
                self.server.replies = [(status, body)]
                info = self.agent()
                self.assertEqual(info["reason"], "ModelFailed")
                self.assertNotIn("fixture-model-key", info["detail"])
                self.assertTrue(info["modelCalled"])
                self.assertEqual(len(self.server.calls), 1)
        self.server.replies = [
            turn(
                "anthropic",
                ("stop", {"reason": "SeveralApps", "detail": "\x01" + "模" * 2048}),
            )
        ]
        info = self.agent()
        self.assertNotIn("\x01", info["detail"])
        self.assertLessEqual(len(info["detail"].encode()), 1024)

    def exchange(self):
        token = self.root / "token"
        token.write_text("projected+/=\n")
        return {
            "AIGO_TOKEN_EXCHANGE_URL": self.base + "/token",
            "AIGO_TOKEN_EXCHANGE_SUBJECT_FIELD": "client_assertion",
            "AIGO_TOKEN_EXCHANGE_FORM": json.dumps(
                {"scope": "a b/.default", "grant_type": "x&y=z"}
            ),
            "AIGO_TOKEN_EXCHANGE_TOKEN_FILE": str(token),
            "ANTHROPIC_API_KEY": "unused",
        }

    def test_exchange_priority_renewal_and_bearer_headers(self):
        self.server.tokens = [
            (200, {"access_token": "expired", "expires_in": 0}),
            (
                200,
                {"access_token": "fresh", "expires_in": 3600, "token_type": "bEaReR"},
            ),
        ]
        self.server.replies = [turn("anthropic", LIST), turn("anthropic", STOP)]
        info = self.agent(env=self.exchange())
        self.assertEqual(info["reason"], "NoAppFound")
        self.assertEqual(
            [call[0] for call in self.server.calls],
            ["/token", "/token", "/v1/messages", "/v1/messages"],
        )
        for _, headers, body in self.server.calls[:2]:
            self.assertEqual(
                headers["content-type"], "application/x-www-form-urlencoded"
            )
            self.assertEqual(
                body,
                {
                    "client_assertion": ["projected+/="],
                    "scope": ["a b/.default"],
                    "grant_type": ["x&y=z"],
                },
            )
            self.assertNotIn("Authorization", headers)
        for _, headers, body in self.server.calls[2:]:
            self.assertEqual(headers["Authorization"], "Bearer fresh")
            self.assertNotIn("x-api-key", headers)
            self.assertNotIn("projected", str(body))
        self.server.calls.clear()
        self.server.replies = [turn("anthropic", STOP)]
        self.agent(env={**self.exchange(), **MODEL_KEY})
        (only,) = self.server.calls
        self.assertEqual(only[1]["x-api-key"], "fixture-model-key")

    def test_exchange_failure_never_calls_model(self):
        for status, body, reason in [
            (401, "Authentication failed projected+/=", "ModelKeyMissing"),
            (502, "unavailable", "ModelFailed"),
            (302, {}, "ModelFailed"),
            (
                200,
                {"access_token": "fake", "expires_in": 12, "token_type": "N_A"},
                "ModelKeyMissing",
            ),
            (200, {"access_token": "bad\nkey", "expires_in": 12}, "ModelFailed"),
            (200, {"expires_in": 12}, "ModelFailed"),
        ]:
            with self.subTest(status=status, body=body):
                self.server.calls.clear()
                self.server.tokens = [(status, body)]
                info = self.agent(env=self.exchange())
                self.assertEqual(info["reason"], reason)
                self.assertFalse(info["modelCalled"])
                self.assertNotIn("projected+/=", info["detail"])
                if status == 401:
                    self.assertIn("401 Unauthorized", info["detail"])
                    self.assertIn("Authentication failed", info["detail"])
                self.assertEqual(len(self.server.calls), 1)


if __name__ == "__main__":
    path = (
        sys.argv.pop(1)
        if len(sys.argv) > 1 and not sys.argv[1].startswith("-")
        else "zig-out/bin/aigo-builder-agent"
    )
    AGENT = str(Path(path).resolve())
    unittest.main()
