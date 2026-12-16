"""Run the three native CLIs together, substituting local paths for Docker mounts."""

import json
import os
import subprocess
import sys
import threading
import unittest
from http.server import HTTPServer
from pathlib import Path

import agent
import job


def docker(args):
    if args[0] in ("exec", "stop", "rm"):
        return
    if args[0] == "port":
        print(os.environ["REPOSITORY"].split("/")[0])
        return
    assert args[0] == "run"
    if "--entrypoint" not in args:
        print("daemon" if "--privileged" in args else "registry")
        return
    mounts = {}
    for i, arg in enumerate(args):
        if arg == "-v":
            host, path, *_ = args[i + 1].split(":")
            mounts[path] = host
    mounts.setdefault(
        "/dev/termination-log", str(Path(mounts["/workspace"]) / "out/report")
    )
    mounts["/run/buildkit/buildkitd.sock"] = "/tmp/unused.sock"

    def mapped(value):
        for path in sorted(mounts, key=len, reverse=True):
            value = value.replace(path, mounts[path])
        return value

    index = args.index("--entrypoint")
    assert "AIGO_IMAGE_GZIP_LEVEL" in args[:index]
    assert os.environ["AIGO_IMAGE_GZIP_LEVEL"] == "1"
    command = args[index + 1]
    words = [mapped(arg) for arg in args[index + 3 :]]
    if command == "sh":
        assert "aigo-builder-agent" in words
        assert os.environ["AIGO_MODEL_API_KEY"] == "synthetic"
        words.extend(["--base-url", os.environ["PROVIDER_URL"]])
        command = "/bin/sh"
    else:
        assert command == "aigo-builder-job" and words[0] == "build"
        assert "AIGO_MODEL_API_KEY" not in os.environ
        workspace = Path(mounts["/workspace"])
        assert (workspace / "plan/Dockerfile").read_text().endswith("USER 1000\n")
        build_plan = Path(words[1])
        plan = json.loads(mapped(build_plan.read_text()))
        for step in plan["builds"]:
            assert step["output"]["repository"] == "127.0.0.1:5000/app"
            step["output"]["repository"] = os.environ["REPOSITORY"]
            assert "dockerfile=" + str(workspace / "plan") in step["command"]
        local = workspace / "test-plan.json"
        local.write_text(json.dumps(plan))
        words[1] = str(local)
        os.environ.update(
            AIGO_TERMINATION_LOG=mounts["/dev/termination-log"],
            AIGO_WORKSPACE=mounts["/workspace"],
            DOCKER_CONFIG=os.environ["FIXTURE_CONFIG"],
        )
    os.execvp(command, [command, *words])


class Pipeline(job.JobTests):
    def test_pipeline(self):
        tools = Path(sys.argv[1] if len(sys.argv) == 2 else "zig-out/bin").resolve()
        source = self.root / "source"
        source.mkdir()
        dockerfile = "FROM scratch\nUSER 1000\n"
        model = HTTPServer(("127.0.0.1", 0), agent.Provider)
        self.addCleanup(model.server_close)
        model.calls = []
        model.replies = [
            agent.turn(
                "anthropic", ("build", {"dockerfile": dockerfile, "facts": "test"})
            ),
            agent.turn("anthropic", ("finish", {"language": "test", "port": 8080})),
        ]
        thread = threading.Thread(target=model.serve_forever, args=(0.02,))
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(model.shutdown)
        git = self.root / "git"
        git.write_text('#!/bin/sh\necho "$GITHUB_SHA"\n')
        git.chmod(0o755)
        runner = self.root / "runner"
        runner.mkdir()
        outputs = runner / "outputs"
        outputs.touch()
        (self.root / "docker-cli").mkdir()
        wrapper = self.root / "docker-cli/docker"
        wrapper.write_text(
            f'#!/bin/sh\nexec "{sys.executable}" "{Path(__file__).resolve()}" docker "$@"\n'
        )
        wrapper.chmod(0o755)
        trial = Path(__file__).with_name("agent_buildctl.py").resolve()
        (self.root / "buildctl").write_text(
            "#!/bin/sh\n"
            + f'case "$*" in *--source-policy-file*) exec python3 "{trial}" "$@" ;; esac\n'
            + "exec python3 - \"$@\" <<'BUILD'\n"
            + job.BUILDCTL
            + "\nBUILD\n"
        )
        env = {
            **self.env,
            "PROVIDER_URL": f"http://127.0.0.1:{model.server_port}",
            "PATH": os.pathsep.join(
                [
                    str(self.root / "docker-cli"),
                    str(self.root),
                    str(tools),
                    "/bin",
                    "/usr/bin",
                ]
            ),
            "RUNNER_TEMP": str(runner),
            "GITHUB_OUTPUT": str(outputs),
            "GITHUB_SHA": "a" * 40,
            "GITHUB_EVENT_NAME": "push",
            "GITHUB_RUN_ID": "47",
            "GITHUB_REPOSITORY": "Test/app",
            "GITHUB_REPOSITORY_OWNER": "Test",
            "GITHUB_REF": "refs/heads/main",
            "AIGO_DEFAULT_BRANCH": "main",
            "AIGO_MODEL_KEY": "synthetic",
            "AIGO_IMAGE_GZIP_LEVEL": "1",
            "REPOSITORY": self.repo,
            "FIXTURE_CONFIG": self.env["DOCKER_CONFIG"],
        }

        def invoke(*args, code=0):
            outputs.write_text("")
            result = subprocess.run(
                [tools / "aigo-builder-actions", *args],
                env=env,
                cwd=self.root,
                capture_output=True,
                check=False,
                text=True,
                timeout=20,
            )
            self.assertEqual(result.returncode, code, result.stderr)
            self.assertNotIn("synthetic", result.stderr)
            return dict(line.split("=", 1) for line in outputs.read_text().splitlines())

        flags = (
            "plan",
            "--source",
            source,
            "--provider",
            "anthropic",
            "--model",
            "unused",
            "--job-image",
            "job:fixture",
            "--railpack-image",
            "planner:fixture",
            "--railpack-frontend",
            "frontend:v1",
        )
        plan = invoke(*flags, "--mode", "agent")
        self.assertEqual(plan["builder"], "agent")
        state = Path(plan["state"])
        self.assertEqual(len(model.calls), 2)
        self.assertEqual(Path(plan["dockerfile"]).read_text(), dockerfile)
        del env["AIGO_IMAGE_GZIP_LEVEL"]
        built = invoke("build", "--state", state)
        self.assertEqual(built["digest"], self.image)
        self.assertEqual(
            json.loads((state / "termination").read_text())["planSource"], "generated"
        )
        (source / "Dockerfile").write_text(dockerfile)
        env["AIGO_IMAGE_GZIP_LEVEL"] = "1"
        review = invoke(*flags, "--review")
        self.assertEqual(review["review"], "passed")
        invoke("publish", "--state", review["state"], code=1)


if __name__ == "__main__":
    if sys.argv[1:2] == ["docker"]:
        docker(sys.argv[2:])
    else:
        unittest.main(
            defaultTest="Pipeline.test_pipeline", argv=sys.argv[:1], verbosity=2
        )
