"""Run with python3 tests/job.py [path-to-aigo-builder-job]."""

import base64
import csv
import gzip
import hashlib
import io
import json
import random
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
import zlib
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

MANIFEST = "application/vnd.oci.image.manifest.v1+json"
LAYER = "application/vnd.oci.image.layer.v1.tar+gzip"
AUTH = base64.b64encode(b"fixture:local").decode()
REPO = "/v2/team/app"
BUILD = ["buildctl", "build", "--progress", "rawjson"]

BUILDCTL = r"""#!/usr/bin/env python3
import base64
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
metadata = Path(args[args.index("--metadata-file") + 1])
metadata.with_suffix(".args").write_text(json.dumps(args))
intermediate = "gateway.v0" in args
digest = os.environ["INTERMEDIATE" if intermediate else "IMAGE"]
vertex = {"digest": "compile", "name": "compile", "started": "2026-01-01T12:00:00.250Z"}
print(json.dumps({"vertexes": [{"digest": "base", "name": "base", "cached": True}, vertex]}), file=sys.stderr)
data = base64.b64encode(b"building\r\nlinking\n").decode()
print(json.dumps({"logs": [{"vertex": "compile", "stream": 2, "data": data}]}), file=sys.stderr)
end = {"digest": "compile", "completed": "2026-01-01T12:00:02.500Z"}
if os.environ.get("FAIL"):
    end["error"] = "compiler exited 7"
print(json.dumps({"vertexes": [end]}), file=sys.stderr)
metadata.write_text(json.dumps({"containerimage.digest": digest}))
if "error" in end:
    print("error: failed to solve", file=sys.stderr)
    sys.exit(7)
"""


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def descriptor(media, data):
    return {"mediaType": media, "digest": digest(data), "size": len(data)}


class Registry(BaseHTTPRequestHandler):
    timeout = 3

    def log_message(self, *args):
        pass

    def reply(self, code, data=b"", **headers):
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        for name, value in headers.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.headers.get("Authorization") != "Basic " + AUTH:
            return self.reply(401)
        data = self.server.objects.get(self.path)
        if data is None:
            return self.reply(404)
        self.reply(200, data)

    def do_POST(self):
        self.server.uploads.append(self.path)
        if self.path != REPO + "/blobs/uploads/":
            return self.reply(404)
        self.reply(202, Location="/upload")

    def do_PUT(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        url = urlsplit(self.path)
        requested = parse_qs(url.query).get("digest")
        if url.path == "/upload" and requested == [digest(data)]:
            self.server.objects[REPO + "/blobs/" + digest(data)] = data
        elif url.path == REPO + "/manifests/aigo-plan-test":
            self.server.objects[url.path] = data
            self.server.objects[REPO + "/manifests/" + digest(data)] = data
        else:
            return self.reply(400)
        self.reply(201)


class PersistentRegistry(Registry):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def setup(self):
        super().setup()
        self.server.connections += 1


class JobTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="aigo-builder-job-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.workspace = self.root / "workspace"
        self.workspace.mkdir()
        self.termination = self.root / "termination"
        self.plan = self.workspace / "plan"
        self.out = self.workspace / "out"
        fake = self.root / "buildctl"
        fake.write_text(BUILDCTL)
        fake.chmod(0o755)
        (self.root / "python3").symlink_to(sys.executable)

        server = HTTPServer(("127.0.0.1", 0), Registry)
        self.server = server
        server.connections = 0
        self.addCleanup(server.server_close)
        self.objects = server.objects = {}
        self.uploads = server.uploads = []
        thread = threading.Thread(target=server.serve_forever, args=(0.02,))
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        host = f"127.0.0.1:{server.server_port}"
        self.repo = host + "/team/app"
        docker = self.root / "docker"
        docker.mkdir()
        (docker / "config.json").write_text(
            json.dumps({"auths": {host: {"auth": AUTH}}})
        )
        config = b'{"config":{"ExposedPorts":{"8080/tcp":{},"bad":{},"53/udp":{}}}}'
        self.config_path = REPO + "/blobs/" + digest(config)
        self.objects[self.config_path] = config
        self.image = self.manifest(
            config=descriptor("application/vnd.oci.image.config.v1+json", config),
            layers=[],
        )
        self.env = {
            "HOME": str(self.root),
            "PATH": str(self.root),
            "DOCKER_CONFIG": str(docker),
            "AIGO_WORKSPACE": str(self.workspace),
            "AIGO_TERMINATION_LOG": str(self.termination),
            "INTERMEDIATE": digest(b"intermediate"),
            "IMAGE": self.image,
        }
        self.step = {
            "command": BUILD.copy(),
            "metadataFile": str(self.root / "image.json"),
            "output": {"repository": self.repo, "tags": ["main", "latest"]},
        }

    def manifest(self, **fields):
        data = json.dumps(
            {"schemaVersion": 2, "mediaType": MANIFEST, **fields}
        ).encode()
        self.objects[REPO + "/manifests/" + digest(data)] = data
        return digest(data)

    def invoke(self, *args, expected=0):
        self.termination.unlink(missing_ok=True)
        proc = subprocess.run(
            [BINARY, *args],
            check=False,
            cwd=self.root,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(
            proc.returncode, expected, f"{args}\n{proc.stdout}\n{proc.stderr}"
        )
        return proc

    def build(self, *steps, expected=0, **options):
        path = self.root / "build.json"
        path.write_text(json.dumps({"plainHttp": True, "builds": steps, **options}))
        proc = self.invoke("build", path, expected=expected)
        lines = proc.stdout.splitlines()
        self.assertTrue(lines, proc.stderr)
        self.assertEqual(self.termination.read_text(), lines[-1])
        self.assertLessEqual(self.termination.stat().st_size, 4096)
        self.events = [json.loads(line) for line in lines[:-1]]
        self.stderr = proc.stderr
        report = json.loads(lines[-1])
        self.assertEqual(
            report["result"], "failed" if expected else "succeeded", report
        )
        if expected:
            self.assertEqual(report["reason"], "BuildFailed")
        else:
            self.assertEqual(report["digest"], self.image)
            self.assertEqual(report["tags"], self.step["output"]["tags"])
        return report

    def test_gzip_level_applies_to_each_image_and_keeps_csv_fields(self):
        self.env["AIGO_IMAGE_GZIP_LEVEL"] = "1"
        first = {
            "command": [*BUILD, "--frontend", "gateway.v0"],
            "metadataFile": str(self.root / "base.json"),
            "output": {"repository": self.repo},
        }
        self.step["output"]["annotations"] = {"description": 'first, "second"'}
        self.build(first, self.step)
        for name in ("base", "image"):
            args = json.loads((self.root / f"{name}.args").read_text())
            fields = next(csv.reader([args[-1]], strict=True))
            self.assertEqual(fields.count("compression-level=1"), 1)
            self.assertIn("push=true", fields)
            self.assertNotIn("force-compression=true", fields)
            if name == "base":
                self.assertIn("push-by-digest=true", fields)
            else:
                self.assertIn(f"name={self.repo}:main,{self.repo}:latest", fields)
                self.assertIn('annotation.description=first, "second"', fields)

    def test_invalid_gzip_level_stops_before_buildctl(self):
        self.env["AIGO_IMAGE_GZIP_LEVEL"] = "1,push=false"
        report = self.build(self.step, expected=1)
        self.assertIn("InvalidImageGzipLevel", report["message"])
        self.assertFalse((self.root / "image.args").exists())

    def test_progress_output_and_ports(self):
        self.step["output"]["annotations"] = {"z": 'say "hello", world', "a": "first"}
        report = self.build(self.step)
        args = json.loads((self.root / "image.args").read_text())
        self.assertEqual(
            args[:-1],
            BUILD[1:] + ["--metadata-file", self.step["metadataFile"], "--output"],
        )
        self.assertEqual(
            next(csv.reader([args[-1]], strict=True)),
            [
                "type=image",
                f"name={self.repo}:main,{self.repo}:latest",
                "push=true",
                "oci-mediatypes=true",
                "annotation.a=first",
                'annotation.z=say "hello", world',
            ],
        )
        self.assertEqual(
            [e["event"] for e in self.events],
            ["cached", "started", "log", "log", "done"],
        )
        self.assertEqual(
            [(e["vertex"], e["stream"], e["text"]) for e in self.events[2:4]],
            [(2, "stderr", "building"), (2, "stderr", "linking")],
        )
        self.assertEqual(self.events[-1]["seconds"], 2.25)
        self.assertEqual(report["cache"], {"total": 2, "cached": 1})
        self.assertTrue(report["steps"][0]["cached"])
        self.assertEqual(report["steps"][1]["state"], "succeeded")
        self.assertEqual(report["planSource"], "none")
        self.assertGreaterEqual(report["phases"]["build"], 0)
        self.assertEqual(
            report.get("exposedPorts"), ["53/udp", "8080/tcp"], self.stderr
        )

    def test_child_failure_stops_chain(self):
        self.env["FAIL"] = "1"
        second = {**self.step, "metadataFile": str(self.root / "second.json")}
        report = self.build(self.step, second, expected=1)
        self.assertFalse((self.root / "second.args").exists())
        self.assertNotIn("digest", report)
        self.assertEqual(report["message"], "failed to solve")
        self.assertEqual(report["failedStep"], report["steps"][-1])
        self.assertEqual(
            report["failedStep"],
            {
                "name": "compile",
                "state": "failed",
                "message": "compiler exited 7",
                "startTime": "2026-01-01T12:00:00Z",
                "completionTime": "2026-01-01T12:00:02Z",
            },
        )
        self.assertEqual(self.events[-2]["event"], "error")
        self.assertEqual(
            self.events[-1], {"event": "message", "text": "error: failed to solve"}
        )

    def test_invalid_metadata_digest(self):
        self.env["IMAGE"] = "sha256:short"
        report = self.build(self.step, expected=1)
        self.assertIn("digest", report["message"])
        self.assertNotIn("digest", report)

    def test_railpack_chain(self):
        self.plan.mkdir()
        source = self.plan / "railpack-plan.json"
        original = {
            "steps": [{"name": "build", "commands": [{"cmd": "make"}]}],
            "deploy": {"inputs": [{"step": "build"}]},
        }
        source.write_text(json.dumps(original))
        dest = self.out / "non-root"
        first = {
            "command": BUILD
            + ["--frontend", "gateway.v0", "--local", f"dockerfile={dest}"],
            "metadataFile": str(self.root / "railpack.json"),
            "output": {"repository": self.repo},
        }
        context = f"context:app=docker-image://{self.repo}@"
        self.step["command"] += [
            "--frontend",
            "dockerfile.v0",
            "--opt",
            context + "{digest}",
        ]
        self.env["AIGO_SECRET_Z"] = "synthetic-value"
        report = self.build(
            first,
            self.step,
            nonRoot={"plan": str(self.plan), "out": str(dest)},
            secretsHashEnv=["AIGO_SECRET_Z", "AIGO_SECRET_A"],
        )
        self.assertEqual(json.loads(source.read_text()), original)
        commands = json.loads((dest / source.name).read_text())["steps"][0]["commands"]
        self.assertEqual(commands[0], {"cmd": "make"})
        self.assertIn("1000:1000", commands[1]["cmd"])
        self.assertIn("USER 1000:1000", (dest / "Dockerfile").read_text())
        secret_hash = hashlib.sha256(
            b"AIGO_SECRET_Z\0synthetic-value\0AIGO_SECRET_A\0\0"
        ).hexdigest()
        args = json.loads((self.root / "railpack.args").read_text())
        self.assertEqual(
            args[:-4],
            first["command"][1:] + ["--opt", "build-arg:secrets-hash=" + secret_hash],
        )
        self.assertEqual(
            args[-1],
            f"type=image,name={self.repo},push=true,push-by-digest=true,oci-mediatypes=true",
        )
        final = json.loads((self.root / "image.args").read_text())
        self.assertEqual(
            final[:-4],
            self.step["command"][1:-1] + [context + self.env["INTERMEDIATE"]],
        )
        self.assertEqual(report["cache"], {"total": 4, "cached": 2})
        self.assertEqual(
            [e["vertex"] for e in self.events if e["event"] == "done"], [2, 4]
        )

    def test_port_lookup_and_plan_upload_fail_independently(self):
        self.plan.mkdir()
        (self.plan / "Dockerfile").write_text("FROM scratch\n")
        save = {"repository": self.repo, "tag": "aigo-plan-test"}
        config = self.objects.pop(self.config_path)
        report = self.build(self.step, savePlan=save)
        self.assertNotIn("exposedPorts", report)
        self.assertIn("cannot read the image's exposed ports", self.stderr)
        plan = self.objects[REPO + "/manifests/aigo-plan-test"]
        self.assertEqual(report["planDigest"], digest(plan))

        self.objects[self.config_path] = config
        save["repository"] = self.repo + "/unavailable"
        report = self.build(self.step, savePlan=save)
        self.assertEqual(report.get("exposedPorts"), ["53/udp", "8080/tcp"])
        self.assertNotIn("planDigest", report)
        self.assertIn("cannot push the plan", self.stderr)

    def test_best_effort_image_and_plan(self):
        self.objects[self.config_path] = b'{"config":{"ExposedPorts":{"9999/tcp":{}}}}'
        self.plan.mkdir()
        report = self.build(
            self.step,
            savePlan={
                "repository": self.repo + "/unavailable",
                "tag": "aigo-plan-test",
            },
        )
        self.assertNotIn("exposedPorts", report)
        self.assertNotIn("planDigest", report)
        self.assertIn("cannot read the image's exposed ports", self.stderr)
        self.assertIn("DigestMismatch", self.stderr)
        self.assertEqual(self.uploads, [REPO + "/unavailable/blobs/uploads/"])
        self.assertIn("cannot push the plan", self.stderr)

    def archive(self, data=b"fixture source\n", *, split=False):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            entry = tarfile.TarInfo("app/main.txt")
            entry.size = len(data)
            tar.addfile(entry, io.BytesIO(data))
        raw = buf.getvalue()
        if split:
            fixed = zlib.compressobj(wbits=31, strategy=zlib.Z_FIXED)
            layer = (
                gzip.compress(raw[:357], mtime=0)
                + fixed.compress(raw[357:150013])
                + fixed.flush()
                + gzip.compress(raw[150013:-317], compresslevel=6, mtime=0)
                + gzip.compress(raw[-317:], compresslevel=0, mtime=0)
            )
        else:
            layer = gzip.compress(raw, mtime=0)
        path = REPO + "/blobs/" + digest(layer)
        self.objects[path] = layer
        ref = self.manifest(
            artifactType="application/vnd.aigo.source.v1+tar",
            config=descriptor("application/vnd.oci.empty.v1+json", b"{}"),
            layers=[descriptor(LAYER, layer)],
        )
        return ref, path

    def test_streaming_mixed_blocks_across_gzip_members(self):
        rng = random.Random(496)
        repeated = b"".join(
            rng.randbytes(7) + b"some repeating text\n" * 9 for _ in range(4096)
        )
        data = b"abc" * 65536 + repeated + rng.randbytes(325001)
        ref, path = self.archive(data, split=True)
        self.assertGreater(len(self.objects[path]), 256 * 1024)
        source = self.workspace / "src"
        self.invoke("fetch", "archive", "--plain-http", self.repo, ref, source)
        self.assertEqual((source / "app/main.txt").read_bytes(), data)

    def test_layer_retries_a_dropped_connection_before_response(self):
        ref, path = self.archive()
        attempts = []

        class DroppedConnection(PersistentRegistry):
            def do_GET(self):
                if self.path == path:
                    attempts.append(self.client_address)
                    if len(attempts) == 1:
                        self.close_connection = True
                        return
                super().do_GET()

        self.server.RequestHandlerClass = DroppedConnection
        source = self.workspace / "src"
        self.invoke("fetch", "archive", "--plain-http", self.repo, ref, source)
        self.assertEqual((source / "app/main.txt").read_bytes(), b"fixture source\n")
        self.assertEqual(len(attempts), 2)
        self.assertEqual(self.server.connections, 2)

    def test_interrupted_layer_is_not_replayed_or_extracted(self):
        ref, path = self.archive(random.Random(19).randbytes(300000))
        attempts = []

        class InterruptedStream(PersistentRegistry):
            def do_GET(self):
                if self.path != path:
                    return super().do_GET()
                attempts.append(self.client_address)
                data = self.server.objects[path]
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data[:160000])
                self.close_connection = True

        self.server.RequestHandlerClass = InterruptedStream
        source = self.workspace / "src"
        self.invoke(
            "fetch", "archive", "--plain-http", self.repo, ref, source, expected=1
        )
        self.assertEqual(len(attempts), 1)
        self.assertEqual(self.server.connections, 1)
        self.assertFalse(source.exists())
        self.assertFalse((self.out / "fetch.json").exists())

    def test_wrong_artifact_and_corrupt_archive(self):
        ref, path = self.archive()
        proc = self.invoke(
            "plan", "restore", "--plain-http", self.repo, ref, self.plan, expected=1
        )
        self.assertIn("ArtifactTypeMismatch", proc.stderr)
        self.assertIn("builder.aigo.dev/plan", proc.stderr)
        self.assertFalse((self.out / "plan.json").exists())
        source = self.workspace / "src"
        self.objects[path] = b"x" + self.objects[path][1:]
        proc = self.invoke(
            "fetch", "archive", "--plain-http", self.repo, ref, source, expected=1
        )
        self.assertIn("LayerDigestMismatch", proc.stderr)
        self.assertFalse(source.exists())
        self.assertFalse((self.out / "fetch.json").exists())

    def test_save_fetch_restore_build(self):
        self.server.RequestHandlerClass = PersistentRegistry
        self.plan.mkdir()
        info = {
            "source": "agent",
            "modelCalled": True,
            "inputTokens": 11,
            "outputTokens": 17,
            "details": {"language": "python", "port": 8080},
        }
        (self.plan / "info.json").write_text(json.dumps(info))
        (self.plan / "Dockerfile").write_text("FROM scratch\n")
        report = self.build(
            self.step, savePlan={"repository": self.repo, "tag": "aigo-plan-test"}
        )
        saved = self.objects.get(REPO + "/manifests/aigo-plan-test")
        self.assertIsNotNone(saved, self.stderr)
        self.assertEqual(report["planDigest"], digest(saved))
        self.assertEqual(self.server.connections, 2)
        self.assertEqual(
            json.loads(saved)["artifactType"], "application/vnd.aigo.plan.v1+tar"
        )
        self.plan.rename(self.root / "original")
        source = self.workspace / "src"
        ref, _ = self.archive()
        self.invoke("fetch", "archive", "--plain-http", self.repo, ref, source)
        self.assertEqual((source / "app/main.txt").read_bytes(), b"fixture source\n")
        self.assertTrue(self.plan.is_dir())
        self.invoke(
            "plan",
            "restore",
            "--plain-http",
            self.repo,
            report["planDigest"],
            self.plan,
        )
        self.assertEqual((self.plan / "Dockerfile").read_text(), "FROM scratch\n")
        self.assertEqual(json.loads((self.plan / "info.json").read_text()), info)
        previous = json.loads(self.termination.read_text())
        self.assertEqual(previous["source"], "previous")
        self.assertIs(previous["modelCalled"], False)
        self.assertEqual((previous["inputTokens"], previous["outputTokens"]), (0, 0))
        self.assertEqual(previous["details"]["port"], 8080)
        report = self.build(self.step)
        self.assertEqual(report["planSource"], "generated")
        for phase in ("fetch", "plan"):
            elapsed = json.loads((self.out / f"{phase}.json").read_text())[phase]
            self.assertGreaterEqual(elapsed, 0)
            self.assertEqual(report["phases"][phase], elapsed)


if __name__ == "__main__":
    if len(sys.argv) > 2:
        sys.exit(__doc__)
    BINARY = Path(
        sys.argv[1] if len(sys.argv) == 2 else "zig-out/bin/aigo-builder-job"
    ).resolve()
    unittest.main(argv=sys.argv[:1], verbosity=2)
