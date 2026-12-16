"""Stand-in for buildctl. Invoked only inside the temporary test workspace."""

import base64
import io
import json
import os
import sys
import tarfile
from pathlib import Path


def emit(**status):
    print(json.dumps(status), file=sys.stderr)


def blob(archive, path, data):
    if isinstance(data, dict):
        data = json.dumps(data).encode()
    entry = tarfile.TarInfo(path)
    entry.size = len(data)
    archive.addfile(entry, io.BytesIO(data))


def image(user):
    with tarfile.open(mode="w|", fileobj=sys.stdout.buffer) as archive:
        blob(archive, "blobs/sha256/layer", b"x" * (2 << 20))
        blob(archive, "blobs/sha256/c", {"config": {"User": user}})
        blob(
            archive,
            "blobs/sha256/m",
            {
                "config": {
                    "mediaType": "application/vnd.oci.image.config.v1+json",
                    "digest": "sha256:c",
                },
            },
        )
        blob(
            archive,
            "index.json",
            {
                "manifests": [
                    {
                        "mediaType": "application/vnd.oci.image.manifest.v1+json",
                        "digest": "sha256:m",
                    }
                ]
            },
        )


args = sys.argv[1:]
work = Path(next(arg.split("=", 1)[1] for arg in args if arg.startswith("dockerfile=")))
dockerfile = (work / "Dockerfile").read_text()
secret = os.getenv("AIGO_SECRET_PKG", "")
snapshot = {
    "args": args,
    "policy": json.loads(
        Path(args[args.index("--source-policy-file") + 1]).read_text()
    ),
    "dockerfile": dockerfile,
    "ignore": (work / "Dockerfile.dockerignore").read_text(),
    "secret": secret == "fixture-build-value",
    "model_key": "AIGO_MODEL_API_KEY" in os.environ,
}
with open("builds.jsonl", "a", encoding="utf-8") as log:
    log.write(json.dumps(snapshot) + "\n")

if "FAIL" in dockerfile:
    emit(vertexes=[{"digest": "b", "name": "RUN install " + secret}])
    for stream, text in [
        (1, "missing dependency " + secret[:9]),
        (2, "warning\n"),
        (1, secret[9:] + "\n"),
    ]:
        emit(
            logs=[
                {
                    "vertex": "b",
                    "stream": stream,
                    "data": base64.b64encode(text.encode()).decode(),
                }
            ]
        )
    emit(vertexes=[{"digest": "b", "error": "exit code: 1 " + secret}])
    sys.exit(1)
if "INVALID" in dockerfile:
    sys.stdout.buffer.write(b"invalid tar" * 200000)
    sys.exit(0)
if "NOISY" in dockerfile:
    for _ in range(60):
        emit(
            logs=[{"vertex": "a", "data": base64.b64encode(b"output" * 1024).decode()}]
        )
image(
    next((line[5:] for line in dockerfile.splitlines() if line.startswith("USER ")), "")
)
