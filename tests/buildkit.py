"""Build a local scratch image through the default Docker Buildx driver."""

import gzip
import http.client
import io
import json
import os
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
from contextlib import contextmanager
from pathlib import Path

from job import LAYER, MANIFEST, digest
from registry import local_registry

# RFC 1952 section 2.3.1, DEFLATE extra flags in the gzip header.
XFL_OFFSET = 8
XFL_FASTEST = 4
XFL_MAXIMUM = 2


class Bridge(socketserver.BaseRequestHandler):
    def handle(self):
        # Buildx exits when buildctl closes its side of the Unix socket.
        subprocess.run(
            ["docker", "buildx", "dial-stdio", "--builder", "default"],
            stdin=self.request,
            stdout=self.request,
            timeout=60,
            check=False,
        )


@contextmanager
def buildkit(work):
    path = str(work / "builder.sock")
    with socketserver.ThreadingUnixStreamServer(path, Bridge) as server:
        thread = threading.Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        try:
            yield "unix://" + path
        finally:
            server.shutdown()
            thread.join()


def check_image(registry, result, expected, expected_xfl):
    def read(path, checksum):
        conn = http.client.HTTPConnection(registry, timeout=5)
        try:
            conn.request("GET", "/v2/test/app/" + path, headers={"Accept": MANIFEST})
            response = conn.getresponse()
            data = response.read()
            assert response.status == 200 and digest(data) == checksum
            return data
        finally:
            conn.close()

    image = result["digest"]
    manifest = json.loads(read(f"manifests/{image}", image))
    for tag in result["tags"]:
        read(f"manifests/{tag}", image)
    config_digest = manifest["config"]["digest"]
    config = json.loads(read(f"blobs/{config_digest}", config_digest))
    assert config["config"]["User"] == "1000:1000"
    (layer,) = manifest["layers"]
    assert layer["mediaType"] == LAYER
    blob = read("blobs/" + layer["digest"], layer["digest"])
    assert len(blob) == layer["size"]
    raw = gzip.decompress(blob)
    if expected_xfl is not None:
        xfl = blob[XFL_OFFSET]
        assert xfl == expected_xfl, f"gzip XFL {xfl}, expected {expected_xfl}"
    assert config["rootfs"]["diff_ids"] == [digest(raw)]
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as archive:
        assert archive.extractfile("example").read() == expected


def check(work, tools, addr, registry):
    context = work / "src"
    context.mkdir()
    plan = work / "plan"
    dockerfile = "FROM scratch\nCOPY example /example\nUSER 1000:1000\nEXPOSE 8070\n"
    (context / "example").write_text("AIGO Builder")
    env = {
        "HOME": str(work),
        "PATH": os.environ["PATH"],
        "DOCKER_CONFIG": str(work / "auth"),
        "AIGO_WORKSPACE": str(work),
        "AIGO_TERMINATION_LOG": str(work / "termination"),
    }

    def invoke(tool, *args, expected=0):
        result = subprocess.run(
            [tools / tool, *args],
            cwd=work,
            env=env,
            stdout=subprocess.PIPE,
            timeout=60,
            check=False,
            text=True,
        )
        if result.returncode != expected:
            raise RuntimeError(tool, result.returncode, result.stdout[-1024:])
        return result.stdout

    def review(body, expected):
        (context / "Dockerfile").write_text(body)
        invoke(
            "aigo-builder-agent",
            "--context",
            context,
            "--buildkit",
            addr,
            "--out",
            plan,
            "--review",
            "--provider",
            "offline",
            "--model",
            "unused",
            expected=expected,
        )
        return json.loads((plan / "info.json").read_text())

    rejected = review(dockerfile.replace("USER 1000:1000", "USER 0"), 2)
    assert "source" not in rejected
    reviewed = review(dockerfile, 0)
    assert reviewed["source"] == "repository" and not reviewed["modelCalled"]
    assert (plan / "Dockerfile").read_text() == dockerfile

    repo = f"{registry}/test/app"
    args = [
        "buildctl",
        "--addr",
        addr,
        "build",
        "--progress",
        "rawjson",
        "--frontend",
        "dockerfile.v0",
        "--local",
        f"context={context}",
        "--local",
        f"dockerfile={plan}",
    ]
    spec = {
        "plainHttp": True,
        "savePlan": {"repository": repo, "tag": "aigo-plan-live"},
        "builds": [
            {
                "command": args,
                "metadataFile": str(work / "metadata.json"),
                "output": {"repository": repo, "tags": ["demo", "latest"]},
            }
        ],
    }
    (work / "build.json").write_text(json.dumps(spec))

    def build(expected_xfl=None):
        output = invoke("aigo-builder-job", "build", "build.json")
        events = [json.loads(line) for line in output.splitlines()]
        assert any(row.get("event") == "started" for row in events)
        result = json.loads((work / "termination").read_text())
        assert result == events[-1]
        assert result["tags"] == ["demo", "latest"] and result["result"] == "succeeded"
        metadata = json.loads((work / "metadata.json").read_text())
        assert result["digest"] == metadata["containerimage.digest"]
        assert result["exposedPorts"] == ["8070/tcp"]
        check_image(registry, result, (context / "example").read_bytes(), expected_xfl)
        return result

    original = build()
    for level, xfl in (("9", XFL_MAXIMUM), ("1", XFL_FASTEST)):
        env["AIGO_IMAGE_GZIP_LEVEL"] = level
        # BuildKit can reuse a cached layer without applying a new compression level.
        (context / "example").write_bytes(os.urandom(64 * 1024))
        changed = build(expected_xfl=xfl)
        assert changed["digest"] != original["digest"]
        assert changed["planDigest"] == original["planDigest"]
        cached = build(expected_xfl=xfl)
        assert cached["cache"]["cached"] > 0
        assert cached["digest"] == changed["digest"]
        assert cached["planDigest"] == original["planDigest"]
    invoke(
        "aigo-builder-job",
        "plan",
        "restore",
        "--plain-http",
        repo,
        original["planDigest"],
        "restored",
    )
    assert (work / "restored/Dockerfile").read_text() == dockerfile
    assert json.loads((work / "restored/info.json").read_text()) == reviewed
    assert json.loads((work / "termination").read_text())["source"] == "previous"
    print(
        "Verified Agent review, gzip levels 9 and 1, cached layers, tags, ports and restored plan"
    )


if __name__ == "__main__":
    tools = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin").resolve(
        strict=True
    )
    with (
        local_registry() as registry,
        tempfile.TemporaryDirectory(dir="/tmp") as directory,
    ):
        work = Path(directory)
        with buildkit(work) as addr:
            check(work, tools, addr, registry)
