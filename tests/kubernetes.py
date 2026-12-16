"""Run against disposable envtest binaries. No existing kubeconfig or nodes are used."""

import json
import os
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack, contextmanager
from http.client import HTTPSConnection
from pathlib import Path

from cluster import API, encoded, timestamp

ROOT = Path(__file__).resolve().parents[1]
SYSTEM = "builder-system"
TEAM = "example-team"
DIGEST = "sha256:" + "e" * 64


def free_ports():
    with ExitStack() as sockets:
        ports = []
        for _ in range(3):
            probe = sockets.enter_context(socket.socket())
            probe.bind(("127.0.0.1", 0))
            ports.append(probe.getsockname()[1])
        return ports


@contextmanager
def service(binary, env, directory, options):
    log_file = directory / f"{binary.name}.log"
    with log_file.open("wb") as log:
        proc = subprocess.Popen(
            [binary, *options], env=env, cwd=directory, stdout=log, stderr=log
        )
        try:
            yield proc
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)
            if proc.returncode not in (0, -15):
                print(log_file.read_text()[-1600:], file=sys.stderr)


class Sandbox:
    def __init__(self, tools, binary, directory):
        self.tools = tools
        self.binary = binary
        self.directory = directory
        self.env = {
            "HOME": str(directory),
            "PATH": os.environ["PATH"],
            "KUBECONFIG": str(directory / "config"),
        }
        client, peer, self.port = free_ports()
        self.client = f"http://127.0.0.1:{client}"
        self.peer = f"http://127.0.0.1:{peer}"
        self.server = f"https://localhost:{self.port}"
        self.admin = secrets.token_hex(32)
        self.controller = secrets.token_hex(32)

    def run(self, *args, stdin=None, expected=0, env=None):
        result = subprocess.run(
            args,
            cwd=self.directory,
            input=stdin,
            env=env or self.env,
            timeout=30,
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != expected:
            raise RuntimeError(str(args[0]), result.returncode, result.stderr[-2000:])
        return result.stdout if expected == 0 else result.stderr

    def kubectl(self, *args, **kwargs):
        return self.run(
            self.tools / "kubectl",
            "--server=" + self.server,
            "--request-timeout=15s",
            *args,
            **kwargs,
        )

    def files(self):
        self.run(
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-noenc",
            "-days",
            "1",
            "-subj",
            "/CN=localhost",
            "-addext",
            "subjectAltName=DNS:localhost,IP:127.0.0.1",
            "-keyout",
            "api.key",
            "-out",
            "api.crt",
        )
        self.run(
            "openssl",
            "genpkey",
            "-algorithm",
            "RSA",
            "-pkeyopt",
            "rsa_keygen_bits:2048",
            "-out",
            "signing.key",
        )
        self.run(
            "openssl", "pkey", "-in", "signing.key", "-pubout", "-out", "signing.pub"
        )
        (self.directory / "controller.token").write_text(self.controller)
        (self.directory / "tokens.csv").write_text(
            f'{self.admin},fixture-admin,1,"system:masters"\n'
            f'{self.controller},system:serviceaccount:{SYSTEM}:aigo-builder,2,"system:serviceaccounts,system:serviceaccounts:{SYSTEM},system:authenticated"\n'
        )
        self.ca = self.directory / "api.crt"
        config = {
            "apiVersion": "v1",
            "kind": "Config",
            "current-context": "fixture",
            "clusters": [
                {
                    "name": "fixture",
                    "cluster": {
                        "certificate-authority": str(self.ca),
                        "server": self.server,
                    },
                }
            ],
            "users": [{"name": "fixture", "user": {"token": self.admin}}],
            "contexts": [
                {
                    "name": "fixture",
                    "context": {
                        "cluster": "fixture",
                        "user": "fixture",
                        "namespace": SYSTEM,
                    },
                }
            ],
        }
        (self.directory / "config").write_text(json.dumps(config))

    @contextmanager
    def running(self):
        self.files()
        with ExitStack() as stack:
            etcd = stack.enter_context(
                service(
                    self.tools / "etcd",
                    self.env,
                    self.directory,
                    [
                        "--name=fixture",
                        "--data-dir=etcd-data",
                        "--log-level=error",
                        "--listen-client-urls=" + self.client,
                        "--advertise-client-urls=" + self.client,
                        "--listen-peer-urls=" + self.peer,
                        "--initial-advertise-peer-urls=" + self.peer,
                        "--initial-cluster=fixture=" + self.peer,
                    ],
                )
            )
            api = stack.enter_context(
                service(
                    self.tools / "kube-apiserver",
                    self.env,
                    self.directory,
                    [
                        "--bind-address=127.0.0.1",
                        "--advertise-address=127.0.0.1",
                        "--endpoint-reconciler-type=none",
                        f"--secure-port={self.port}",
                        "--etcd-servers=" + self.client,
                        "--service-cluster-ip-range=10.0.0.0/24",
                        "--authorization-mode=RBAC",
                        "--anonymous-auth=false",
                        "--token-auth-file=tokens.csv",
                        "--tls-cert-file=api.crt",
                        "--tls-private-key-file=api.key",
                        "--cert-dir=certs",
                        "--service-account-issuer=https://issuer.example.test",
                        "--service-account-signing-key-file=signing.key",
                        "--service-account-key-file=signing.pub",
                    ],
                )
            )
            context = ssl.create_default_context(cafile=str(self.ca))
            for _ in range(180):
                if api.poll() is not None or etcd.poll() is not None:
                    raise RuntimeError("envtest service exited")
                conn = HTTPSConnection(
                    "127.0.0.1", self.port, timeout=1, context=context
                )
                try:
                    conn.request(
                        "GET",
                        "/readyz",
                        headers={"Authorization": "Bearer " + self.admin},
                    )
                    if conn.getresponse().status == 200:
                        break
                except (ConnectionError, TimeoutError):
                    pass
                finally:
                    conn.close()
                time.sleep(0.1)
            else:
                raise RuntimeError("envtest readiness deadline exceeded")
            yield

    def get(self, kind, name=None, ns=TEAM):
        result = json.loads(
            self.kubectl("get", kind, *([name] if name else []), "-n", ns, "-o", "json")
        )
        return result if name else result["items"]

    def patch(self, kind, name, changes, ns=TEAM, status=False):
        return self.kubectl(
            "patch",
            kind,
            name,
            "-n",
            ns,
            "--type=merge",
            "-p",
            json.dumps(changes),
            *(["--subresource=status"] if status else []),
        )

    def insert(self, document, ns=TEAM, expected=0):
        return self.kubectl(
            "create", "-n", ns, "-f", "-", stdin=json.dumps(document), expected=expected
        )

    def build(self, name, builder="dockerfile"):
        self.insert(
            {
                "apiVersion": API,
                "kind": "Build",
                "metadata": {"name": name},
                "spec": {
                    "builderRef": builder,
                    "source": {"type": "archive", "archive": {"digest": DIGEST}},
                },
            }
        )

    def install(self):
        for ns in (SYSTEM, TEAM):
            self.kubectl("create", "namespace", ns)
            self.kubectl("create", "serviceaccount", "default", "-n", ns)
        chart = ROOT / "deploy/chart"
        self.kubectl("apply", "--server-side", "-f", str(chart / "crds/crds.yaml"))
        self.kubectl(
            "wait", "--for=condition=Established", "crd", "--all", "--timeout=15s"
        )
        self.run("openssl", "genpkey", "-algorithm", "ED25519", "-out", "registry.key")
        self.kubectl(
            "create", "secret", "generic", "signer", "--from-file=tls.key=registry.key"
        )
        self.kubectl(
            "create", "secret", "generic", "registry-cert", "--from-file=ca.crt=api.crt"
        )
        yaml = self.run(
            "helm",
            "template",
            "fixture",
            str(chart),
            "-n",
            SYSTEM,
            "--set",
            f"registry.host=registry.example.test,registry.tokenSecretRef.namespace={SYSTEM},registry.tokenSecretRef.name=signer",
            "--set",
            f"registry.caSecretRef.namespace={SYSTEM},registry.caSecretRef.name=registry-cert",
        )
        self.kubectl("apply", "--server-side", "-f", "-", stdin=yaml)
        pod = self.get("deployment", "aigo-builder", SYSTEM)["spec"]["template"]["spec"]
        container = pod["containers"][0]
        self.args = container["args"]
        self.controller_env = {
            **self.env,
            "POD_NAMESPACE": SYSTEM,
            "POD_NAME": "fixture",
            "AIGO_BUILDER_KUBE_API": self.server,
            "AIGO_BUILDER_KUBE_CA_FILE": str(self.ca),
            "AIGO_BUILDER_KUBE_TOKEN_FILE": str(self.directory / "controller.token"),
        }
        for entry in container["env"]:
            if "value" in entry:
                self.controller_env[entry["name"]] = entry["value"]

    def once(self):
        self.run(self.binary, *self.args, "--once", env=self.controller_env)

    def check(self):
        self.install()
        for memory in ("2Gi", "lots"):
            builder = {
                "apiVersion": API,
                "kind": "ClusterBuilder",
                "metadata": {"name": "quantity-probe"},
                "spec": {
                    "type": "railpack",
                    "railpack": {
                        "image": "planner:local",
                        "resources": {"limits": {"memory": memory}},
                    },
                    "frontend": {"type": "dockerfile.v0"},
                },
            }
            answer = self.kubectl(
                "create",
                "--dry-run=server",
                "-f",
                "-",
                stdin=json.dumps(builder),
                expected=int(memory == "lots"),
            )
            if memory == "lots":
                assert "memory" in answer and "invalid" in answer, answer
        self.build("app")
        self.once()
        (run,) = self.get("buildruns")
        assert run["status"]["reason"] == "BuildkitdStarting", run["status"]
        authority = self.get("secret", "registry-ca", SYSTEM)
        assert set(authority["data"]) == {"ca.crt"}
        self.run(
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-noenc",
            "-days",
            "1",
            "-subj",
            "/CN=rotated",
            "-keyout",
            "rotated.key",
            "-out",
            "rotated.pem",
        )
        new_ca = encoded((self.directory / "rotated.pem").read_bytes())
        self.patch("secret", "registry-cert", {"data": {"ca.crt": new_ca}}, SYSTEM)
        self.once()
        assert self.get("secret", "registry-ca", SYSTEM)["data"] == {"ca.crt": new_ca}
        print("CRDs, Helm admission, service account and daemon creation verified")
        self.ready()
        self.once()
        (job,) = self.get("jobs")
        assert job["metadata"]["ownerReferences"][0]["uid"] == run["metadata"]["uid"]
        print("Job accepted under chart RBAC and admission policies")
        self.finish(job)
        self.once()
        self.once()
        build = self.get("builds", "app")
        assert (
            build["status"]["latestImage"]
            == "registry.example.test/example-team/app:demo@" + DIGEST
        ), build["status"]
        assert any(
            event["reason"] == "BuildSucceeded"
            for event in self.get("events.events.k8s.io")
        )
        self.once()
        assert (
            self.get("builds", "app")["metadata"]["resourceVersion"]
            == build["metadata"]["resourceVersion"]
        )
        print("BuildRun result, event, stable status and Build image verified")
        self.watch()

    def watch(self):
        with service(
            self.binary, self.controller_env, self.directory, self.args
        ) as proc:
            for _ in range(40):
                if self.get("lease", "aigo-builder", SYSTEM)["spec"].get(
                    "holderIdentity"
                ):
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError("controller did not acquire lease")
            self.build("auto", "railpack")
            for _ in range(50):
                assert proc.poll() is None
                jobs = self.get("jobs")
                planned = [
                    job for job in jobs if job["metadata"]["name"].startswith("auto-")
                ]
                if planned:
                    steps = planned[0]["spec"]["template"]["spec"]["initContainers"]
                    assert [step["name"] for step in steps] == ["fetch", "plan"]
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError(
                    "no Railpack Job",
                    self.get("buildruns"),
                    (self.directory / "aigo-builder.log").read_text()[-600:],
                )
            self.check_queue(proc, planned[0])
        assert proc.returncode == 0, proc.returncode
        assert not self.get("lease", "aigo-builder", SYSTEM)["spec"].get(
            "holderIdentity"
        )
        print(
            "Watch delivery, Railpack Job admission and graceful lease release verified"
        )

    def check_queue(self, proc, holder):
        self.build("cancel-me")
        self.build("next")
        for _ in range(50):
            assert proc.poll() is None
            waiting = {
                run["spec"]["buildRef"]: run
                for run in self.get("buildruns")
                if run.get("status", {}).get("reason") == "QuotaExceeded"
            }
            if waiting.keys() == {"cancel-me", "next"}:
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("expected two queued BuildRuns", list(waiting))
        for run in waiting.values():
            assert run["status"]["phase"] == "Pending"
            assert not run["status"].get("jobRef")
            assert not run["status"].get("buildkitdInstance")
        cancelled = waiting["cancel-me"]["metadata"]["name"]
        self.patch(
            "buildruns",
            cancelled,
            {"status": {"phase": "Cancelled", "reason": "Cancelled"}},
            status=True,
        )
        self.finish(holder)
        following = waiting["next"]["metadata"]
        for _ in range(50):
            assert proc.poll() is None
            current = self.get("buildruns", following["name"])
            if current.get("status", {}).get("jobRef") == following["name"]:
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("the remaining BuildRun did not acquire the free slot")
        jobs = {job["metadata"]["name"]: job for job in self.get("jobs")}
        assert len(jobs) == 3 and cancelled not in jobs
        owner = jobs[following["name"]]["metadata"]["ownerReferences"][0]
        assert owner["uid"] == following["uid"]
        assert self.get("buildruns", cancelled)["status"]["phase"] == "Cancelled"
        print("Queued cancellation, slot release and Job ownership verified")

    def ready(self):
        (daemon,) = self.get("statefulsets", ns=SYSTEM)
        meta = daemon["metadata"]
        revision = "fixture-sha"
        self.patch(
            "statefulset",
            meta["name"],
            {
                "status": {
                    "observedGeneration": meta["generation"],
                    "replicas": 1,
                    "currentRevision": revision,
                    "updateRevision": revision,
                }
            },
            SYSTEM,
            status=True,
        )
        name = meta["name"] + "-0"
        self.insert(
            {
                "apiVersion": "v1",
                "kind": "Pod",
                "metadata": {
                    "name": name,
                    "labels": {**meta["labels"], "controller-revision-hash": revision},
                    "ownerReferences": [
                        {
                            "apiVersion": "apps/v1",
                            "kind": "StatefulSet",
                            "name": meta["name"],
                            "uid": meta["uid"],
                            "controller": True,
                        }
                    ],
                },
                "spec": {
                    "containers": [{"name": "buildkitd", "image": "fixture:local"}]
                },
            },
            SYSTEM,
        )
        self.patch(
            "pod",
            name,
            {
                "status": {
                    "phase": "Running",
                    "conditions": [
                        {
                            "type": "Ready",
                            "status": "True",
                            "lastTransitionTime": timestamp(),
                        }
                    ],
                }
            },
            SYSTEM,
            status=True,
        )

    def finish(self, job):
        meta = job["metadata"]
        worker = "worker-" + meta["name"]
        self.insert(
            {
                "apiVersion": "v1",
                "kind": "Pod",
                "metadata": {
                    "name": worker,
                    "labels": {"batch.kubernetes.io/controller-uid": meta["uid"]},
                },
                "spec": {"containers": [{"name": "build", "image": "fixture:local"}]},
            }
        )
        message = json.dumps(
            {
                "result": "succeeded",
                "tags": ["demo"],
                "digest": DIGEST,
                "exposedPorts": ["8080/tcp"],
            }
        )
        self.patch(
            "pod",
            worker,
            {
                "status": {
                    "phase": "Succeeded",
                    "containerStatuses": [
                        {
                            "name": "build",
                            "image": "fixture:local",
                            "imageID": "fixture",
                            "restartCount": 0,
                            "ready": False,
                            "state": {
                                "terminated": {
                                    "exitCode": 0,
                                    "reason": "Completed",
                                    "message": message,
                                }
                            },
                        }
                    ],
                }
            },
            status=True,
        )
        conditions = [
            {"type": t, "status": "True", "lastTransitionTime": timestamp()}
            for t in ("SuccessCriteriaMet", "Complete")
        ]
        self.patch(
            "job",
            meta["name"],
            {
                "status": {
                    "succeeded": 1,
                    "startTime": meta["creationTimestamp"],
                    "conditions": conditions,
                    "completionTime": timestamp(),
                }
            },
            status=True,
        )


def main():
    if len(sys.argv) not in (2, 3):
        raise SystemExit(
            "usage: python3 tests/kubernetes.py <envtest-bin-dir> [aigo-builder]"
        )
    tools = Path(sys.argv[1]).resolve(strict=True)
    binary = Path(
        sys.argv[2] if len(sys.argv) == 3 else ROOT / "zig-out/bin/aigo-builder"
    ).resolve(strict=True)
    with tempfile.TemporaryDirectory() as work:
        sandbox = Sandbox(tools, binary, Path(work))
        with sandbox.running():
            sandbox.check()


if __name__ == "__main__":
    main()
