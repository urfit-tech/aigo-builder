"""Opt-in OCI interop test. Requires a local registry:3 Docker image."""

import http.client
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import urlsplit

from job import LAYER, MANIFEST, descriptor, digest


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=20).strip()


def request(host, method, path, body=b"", media="application/octet-stream"):
    connection = http.client.HTTPConnection(host, timeout=5)
    try:
        connection.request(method, path, body, {"Content-Type": media})
        response = connection.getresponse()
        message = response.read()
        if not 200 <= response.status < 300:
            raise RuntimeError(method, path, response.status, message)
        return response.headers
    finally:
        connection.close()


def artifact(host, repo, tag, config, archive=None):
    base = f"/v2/{repo}"

    def upload(kind, content):
        start = request(host, "POST", f"{base}/blobs/uploads/")
        location = urlsplit(start["location"])
        query = f"{location.query}&digest={digest(content)}"
        request(host, "PUT", f"{location.path}?{query}", content)
        return descriptor(kind, content)

    manifest = {
        "mediaType": MANIFEST,
        "schemaVersion": 2,
        "config": upload(
            "application/vnd.oci.image.config.v1+json", json.dumps(config).encode()
        ),
        "layers": [],
    }
    if archive:
        manifest["artifactType"] = "application/vnd.aigo.source.v1+tar"
        manifest["layers"].append(upload(LAYER, archive))
    raw = json.dumps(manifest).encode()
    response = request(host, "PUT", f"{base}/manifests/{tag}", raw, MANIFEST)
    assert response["docker-content-digest"] == digest(raw)
    return digest(raw)


def check(host, binary, workspace):
    root = workspace / "plan"
    root.mkdir()
    dockerfile = b"FROM scratch\n"
    (root / "Dockerfile").write_bytes(dockerfile)
    packed = io.BytesIO()
    with tarfile.open(fileobj=packed, mode="w:gz") as tar:
        tar.add(root / "Dockerfile", arcname="Dockerfile")
    source = artifact(host, "test/app/source", "latest", {}, packed.getvalue())
    image = artifact(
        host,
        "test/app",
        "demo",
        {
            "architecture": "amd64",
            "os": "linux",
            "rootfs": {"type": "layers", "diff_ids": []},
            "config": {"ExposedPorts": {"8080/tcp": {}}},
        },
    )
    env = {
        "AIGO_WORKSPACE": str(workspace),
        "AIGO_TERMINATION_LOG": str(workspace / "result"),
        "PATH": os.environ["PATH"],
    }

    def invoke(*args):
        return subprocess.check_output(
            [binary, *args], cwd=workspace, env=env, timeout=15
        )

    invoke(
        "fetch", "archive", "--plain-http", f"{host}/test/app/source", source, "repo"
    )
    assert (workspace / "repo/Dockerfile").read_bytes() == dockerfile
    repo = f"{host}/test/app"
    plan = {
        "plainHttp": True,
        "savePlan": {"repository": repo, "tag": "aigo-plan-fixture"},
        "builds": [
            {
                "command": ["/usr/bin/true"],
                "metadataFile": "metadata.json",
                "output": {"repository": repo, "tags": ["demo"]},
            }
        ],
    }
    (workspace / "metadata.json").write_text(
        json.dumps({"containerimage.digest": image})
    )
    (workspace / "build.json").write_text(json.dumps(plan))
    result = json.loads(invoke("build", "build.json"))
    assert result["exposedPorts"] == ["8080/tcp"]
    assert result["digest"] == image
    invoke("plan", "restore", "--plain-http", repo, result["planDigest"], "restored")
    assert (workspace / "restored/Dockerfile").read_bytes() == dockerfile


@contextmanager
def local_registry():
    endpoint = os.environ.get("DOCKER_HOST") or docker(
        "context", "inspect", "--format", "{{.Endpoints.docker.Host}}"
    )
    if not endpoint.startswith("unix://"):
        raise RuntimeError("select a local Docker daemon on a Unix socket")
    container = docker(
        "run",
        "--rm",
        "--pull=never",
        "-d",
        "--read-only",
        "--cap-drop=ALL",
        "--security-opt=no-new-privileges",
        "--user=1000:1000",
        "--tmpfs=/var/lib/registry:rw,mode=1777",
        "--publish=127.0.0.1::5000",
        "registry:3",
    )
    try:
        host = docker("port", container, "5000/tcp")
        assert host.startswith("127.0.0.1:")
        for _ in range(100):
            try:
                request(host, "GET", "/v2/")
                break
            except (ConnectionError, http.client.RemoteDisconnected):
                time.sleep(0.05)
        else:
            raise RuntimeError("registry startup timed out")
        yield host
    finally:
        docker("stop", "-t", "2", container)


if __name__ == "__main__":
    binary = Path(
        sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/aigo-builder-job"
    ).resolve(strict=True)
    with local_registry() as endpoint, tempfile.TemporaryDirectory() as work:
        check(endpoint, binary, Path(work))
    print("OCI registry accepted the plan, archive and image configuration")
