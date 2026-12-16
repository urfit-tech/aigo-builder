"""Black-box tests for aigo-builder using only synthetic, loopback endpoints."""

import base64
import hashlib
import hmac
import http.client
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import contextmanager
from pathlib import Path

from cluster import API, GROUP, Cluster, Handler, encoded, timestamp

BINARY = Path(
    sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/aigo-builder"
).resolve()
DIGEST = "sha256:" + "a" * 64
PLAN = "sha256:" + "b" * 64
OWNER = "aigo-builder"
SYSTEM = "system"
TENANT = "dev"


def claims(token):
    part = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(part + "=="))


def condition(obj, name):
    return next(c for c in obj["status"]["conditions"] if c["type"] == name)


def archive(digest=DIGEST):
    return {"type": "archive", "archive": {"digest": digest} if digest else {}}


def controller_args(*extra):
    return [
        BINARY,
        "controller",
        "--namespace",
        SYSTEM,
        "--job-image",
        "job:fixture",
        "--registry-token-key=system/key",
        "--default-registry=registry.test/apps",
        "--buildkitd-idle=10m",
        "--build-node-selector=pool=build",
        *extra,
    ]


class Controller(unittest.TestCase):
    def setUp(self):
        self.cluster = Cluster()
        self.addCleanup(self.cluster.close)
        self.env = {
            "PATH": os.environ["PATH"],
            "AIGO_BUILDER_KUBE_API": self.cluster.url,
            "POD_NAME": "test-controller",
        }
        key = subprocess.check_output(["openssl", "genpkey", "-algorithm", "ED25519"])
        self.secret("key", SYSTEM, {"tls.key": key})
        self.cluster.put(
            "namespaces", TENANT, {"apiVersion": "v1", "kind": "Namespace"}
        )
        self.builder = self.cluster.put(
            "clusterbuilders",
            "dockerfile",
            {
                "apiVersion": API,
                "kind": "ClusterBuilder",
                "spec": {"type": "dockerfile", "frontend": {"type": "dockerfile.v0"}},
            },
        )

    def secret(self, name, ns, data):
        return self.cluster.put(
            "secrets",
            name,
            {
                "apiVersion": "v1",
                "kind": "Secret",
                "data": {k: encoded(v) for k, v in data.items()},
            },
            ns,
        )

    def build(self, name="sample", source=None, *, namespace=TENANT, **extra):
        return self.cluster.put(
            "builds",
            name,
            {
                "apiVersion": API,
                "kind": "Build",
                "spec": {
                    "source": source or archive(),
                    "builderRef": "dockerfile",
                    **extra,
                },
            },
            namespace,
        )

    def git(self):
        return {
            "type": "git",
            "git": {"url": self.cluster.url + "/repo/api.git", "ref": "main"},
        }

    def test_git_upload_pack_and_checkout_at_resolved_commit(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            remote = work / "remote"
            remote.mkdir()
            env = {
                "HOME": tmp,
                "PATH": os.environ["PATH"],
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_TERMINAL_PROMPT": "0",
                "GIT_PROTOCOL": "version=2",
            }

            def git(*args, data=b""):
                return subprocess.check_output(
                    ["git", "-C", str(remote), *args],
                    env=env,
                    input=data,
                    timeout=10,
                )

            def upload(method, raw):
                flags = ["--advertise-refs"] if method == "GET" else []
                return git("upload-pack", "--stateless-rpc", *flags, ".", data=raw)

            git("init", "-q", "-b", "main")
            git("config", "user.email", "test@example.test")
            git("config", "user.name", "Fixture")
            (remote / "Dockerfile").write_text("FROM scratch\n")
            git("add", "Dockerfile")
            git("commit", "-qm", "initial")
            revision = git("rev-parse", "HEAD").strip().decode()
            self.cluster.git_rpc = upload
            source = self.git()
            del source["git"]["ref"]
            self.build(source=source)
            self.once()
            (run,) = self.cluster.items("buildruns")
            self.assertEqual(run["spec"]["ref"], "refs/heads/main")
            self.assertEqual(run["spec"]["revision"], revision)
            git("commit", "--allow-empty", "-qm", "new HEAD")
            self.ready()
            self.once()
            (job,) = self.cluster.items("jobs")
            fetch = job["spec"]["template"]["spec"]["initContainers"][0]
            command = fetch["command"]
            command[2] = (
                command[2]
                .replace("/workspace/", "./")
                .replace("/etc/aigo-builder/git/", "./credentials/")
            )
            subprocess.run(
                [*command, *fetch["args"]], cwd=work, env=env, check=True, timeout=15
            )
            checked_out = git("-C", str(work / "src"), "rev-parse", "HEAD")
            self.assertEqual(checked_out.strip().decode(), revision)
            self.assertEqual(
                (work / "src" / "Dockerfile").read_text(), "FROM scratch\n"
            )
            self.assertIn(
                "fetch", json.loads((work / "out" / "fetch.json").read_text())
            )

    def invoke(self, argv, expected=0):
        result = subprocess.run(
            argv, check=False, capture_output=True, env=self.env, timeout=20, text=True
        )
        if self.cluster.errors:
            raise self.cluster.errors[0]
        self.assertEqual(result.returncode, expected, result.stderr)
        return result

    def once(self, *args, expected=0):
        return self.invoke(controller_args("--once", *args), expected)

    def ready(self, daemon=None):
        if daemon is None:
            (daemon,) = self.cluster.items("statefulsets")
        meta = daemon["metadata"]
        labels = {**meta["labels"], "controller-revision-hash": "current"}
        return self.cluster.put(
            "pods",
            meta["name"] + "-0",
            {
                "metadata": {
                    "ownerReferences": [{"uid": meta["uid"], "controller": True}],
                    "labels": labels,
                },
                "status": {"conditions": [{"type": "Ready", "status": "True"}]},
            },
            SYSTEM,
        )

    def test_git_job_and_publication(self):
        self.secret("notify", TENANT, {"username": "alice", "password": "test-only"})
        self.cluster.put(
            "clusterbuilders",
            "railpack",
            {
                "apiVersion": API,
                "kind": "ClusterBuilder",
                "spec": {
                    "type": "railpack",
                    "railpack": {"image": "planner:fixture"},
                    "frontend": {"type": "gateway.v0", "source": "frontend:fixture"},
                },
            },
        )
        build = self.build(
            builderRef="railpack",
            source=self.git(),
            notify=[
                {
                    "type": "keel",
                    "url": self.cluster.url + "/notify",
                    "secretRef": {"name": "notify"},
                }
            ],
        )
        self.once()
        self.assertEqual(condition(self.builder, "Ready")["status"], "True")
        self.assertEqual(condition(build, "SourceReady")["reason"], "Resolved")
        self.assertEqual(build["status"]["sourceMode"], "PlainGit")
        self.assertEqual(len(self.cluster.git_requests), 2)
        (run,) = self.cluster.items("buildruns")
        self.assertEqual(
            run["spec"],
            {
                "buildRef": "sample",
                "revision": self.cluster.sha,
                "ref": "refs/heads/main",
                "trigger": "poll",
            },
        )
        self.assertEqual(
            run["metadata"]["ownerReferences"][0]["uid"], build["metadata"]["uid"]
        )
        self.assertEqual(run["status"]["reason"], "BuildkitdStarting")
        self.assertEqual(len(self.cluster.items("networkpolicies", SYSTEM)), 1)
        self.assertEqual(len(self.cluster.items("jobs")), 0)
        pod = self.ready()
        self.assertEqual(pod["metadata"]["name"], run["status"]["buildkitdInstance"])
        self.once()
        self.assertEqual(run["status"]["phase"], "Pending")
        self.assertNotIn("reason", run["status"])
        (job,) = self.cluster.items("jobs")
        self.assertEqual(run["status"]["jobRef"], job["metadata"]["name"])
        self.assertEqual(
            job["metadata"]["ownerReferences"][0]["uid"], run["metadata"]["uid"]
        )
        template = job["spec"]["template"]
        self.assertFalse(template["spec"]["automountServiceAccountToken"])
        self.assertEqual(template["spec"]["nodeSelector"], {"pool": "build"})
        self.assertIn(self.cluster.sha, template["spec"]["initContainers"][0]["args"])
        tls = self.cluster.get(
            "secrets", run["metadata"]["name"] + "-buildkit-client", TENANT
        )
        self.assertEqual(set(tls["data"]), {"ca.pem", "key.pem", "cert.pem"})
        auth = self.cluster.get(
            "secrets", run["metadata"]["name"] + "-registry", TENANT
        )
        config = json.loads(base64.b64decode(auth["data"][".dockerconfigjson"]))
        grants = claims(config["auths"]["registry.test"]["registrytoken"])["access"]
        self.assertEqual(
            grants,
            [
                {
                    "type": "repository",
                    "name": "apps/dev/sample",
                    "actions": ["pull", "push"],
                }
            ],
        )
        progress = self.cluster.put(
            "pods",
            "worker",
            {
                "metadata": {
                    "labels": {
                        "batch.kubernetes.io/controller-uid": job["metadata"]["uid"]
                    }
                },
                "status": {
                    "phase": "Running",
                    "containerStatuses": [{"name": "build", "state": {"running": {}}}],
                },
            },
            TENANT,
        )
        self.once()
        self.assertEqual(run["status"]["phase"], "Building")
        result = {
            "result": "succeeded",
            "digest": DIGEST,
            "tags": ["main"],
            "planDigest": PLAN,
            "planSource": "generated",
            "exposedPorts": ["8080/tcp"],
            "cache": {"total": 4, "cached": 3},
        }
        job["status"] = {"conditions": [{"type": "Complete", "status": "True"}]}
        progress["status"]["phase"] = "Succeeded"
        progress["status"]["containerStatuses"][0]["state"] = {
            "terminated": {"exitCode": 0, "message": json.dumps(result)}
        }
        self.once()
        self.assertEqual(run["status"]["phase"], "Succeeded")
        self.assertEqual(run["status"]["imageDigest"], DIGEST)
        self.assertEqual(run["status"]["cacheStats"], result["cache"])
        self.once()
        self.assertEqual(
            build["status"]["latestImage"],
            "registry.test/apps/dev/sample:main@" + DIGEST,
        )
        self.assertEqual(
            build["status"]["plan"]["image"], "registry.test/apps/dev/sample@" + PLAN
        )
        self.assertEqual(build["status"]["exposedPorts"], ["8080/tcp"])
        self.assertEqual(condition(build, "Ready")["status"], "True")
        self.assertIn("notifiedAt", run["status"])
        self.once()
        self.assertEqual(
            self.cluster.notifications,
            [
                (
                    {"name": "registry.test/apps/dev/sample", "tag": "main"},
                    "Basic " + encoded("alice:test-only"),
                )
            ],
        )
        self.assertEqual(len(self.cluster.git_requests), 2)
        self.assertEqual(len(self.cluster.items("buildruns")), 1)
        self.assertEqual(len(self.cluster.items("jobs")), 1)
        build["metadata"]["annotations"] = {GROUP + "/rebuild": "again"}
        self.once()
        new_run = next(r for r in self.cluster.items("buildruns") if r is not run)
        self.assertEqual(new_run["spec"]["trigger"], "manual")
        self.assertEqual(new_run["status"]["observedRebuild"], "again")
        saved = self.cluster.get("jobs", new_run["metadata"]["name"], TENANT)
        self.assertEqual(saved["metadata"]["annotations"][GROUP + "/saved-plan"], PLAN)
        self.once()
        self.assertEqual(len(self.cluster.items("buildruns")), 2)

    def test_archive_and_registry_token(self):
        build = self.build(source=archive(None))
        build["metadata"]["annotations"] = {GROUP + "/upload-token-request": "first"}
        self.once()
        self.assertFalse(self.cluster.items("buildruns"))
        self.assertEqual(condition(build, "SourceReady")["reason"], "WaitingForUpload")
        name = build["status"]["uploadToken"]["secretName"]
        secret = self.cluster.get("secrets", name, TENANT)
        token = base64.b64decode(secret["data"]["token"]).decode()
        self.assertEqual(
            claims(token)["access"],
            [
                {
                    "type": "repository",
                    "name": "apps/dev/sample/source",
                    "actions": ["pull", "push"],
                }
            ],
        )
        old = secret["metadata"]["resourceVersion"]
        self.once()
        self.assertEqual(secret["metadata"]["resourceVersion"], old)
        result = self.invoke(
            [
                BINARY,
                "registry-token",
                "--repository",
                "apps/dev/sample",
                "--repository=apps/dev/other",
                "--delete",
                "--ttl=1m30s",
                "--registry-token-key=system/key",
            ]
        )
        self.assertFalse(result.stderr)
        payload = claims(result.stdout.strip())
        self.assertEqual(payload["iss"], OWNER)
        self.assertEqual(payload["exp"] - payload["iat"], 90)
        self.assertEqual(
            [g["actions"] for g in payload["access"]], [["pull", "delete"]] * 2
        )
        build["spec"]["source"] = archive()
        build["metadata"]["generation"] += 1
        self.once()
        (run,) = self.cluster.items("buildruns")
        self.assertEqual(run["spec"]["revision"], DIGEST)
        self.assertNotIn("ref", run["spec"])
        self.ready()
        self.once()
        self.assertEqual(len(self.cluster.items("jobs")), 1)

    def test_lease_conflicts_and_foreign_owner(self):
        build = self.build()
        lease = self.cluster.put(
            "leases",
            OWNER,
            {
                "spec": {
                    "holderIdentity": "other",
                    "renewTime": timestamp(),
                    "leaseDurationSeconds": 60,
                }
            },
            SYSTEM,
        )
        self.once()
        self.assertEqual(lease["spec"]["holderIdentity"], "other")
        self.assertNotIn("status", build)
        lease["spec"]["renewTime"] = "2000-01-01T00:00:00Z"
        self.cluster.conflict = ("PATCH", "leases")
        self.once()
        self.assertNotIn("status", build)
        self.once()
        self.assertEqual(lease["spec"]["holderIdentity"], "")
        (run,) = self.cluster.items("buildruns")
        foreign = self.cluster.put(
            "jobs",
            run["metadata"]["name"],
            {
                "metadata": {
                    "ownerReferences": [{"uid": "another-uid", "controller": True}]
                },
                "status": {"conditions": [{"type": "Complete", "status": "True"}]},
            },
            TENANT,
        )
        self.once()
        self.assertEqual(run["status"]["reason"], "BuildkitdStarting")
        build["spec"]["source"] = archive(PLAN)
        build["metadata"]["generation"] += 1
        self.once()
        self.assertEqual(run["status"]["phase"], "Cancelled")
        self.assertEqual(self.cluster.items("jobs"), [foreign])

    def test_permissions_denied(self):
        self.build()
        self.once()
        (first,) = self.cluster.items("buildruns")
        self.ready()
        self.cluster.deny = ("POST", "jobs")
        self.cluster.access = False
        self.once("--namespace-role=tenant-builder")
        self.assertEqual(first["status"]["phase"], "Failed")
        self.assertEqual(first["status"]["reason"], "InfraError")
        self.assertIn("tenant-builder", first["status"]["message"])

    def timeout_job(self, name, namespace=TENANT):
        with self.cluster.lock:
            job = self.cluster.get("jobs", name, namespace)
            job["status"] = {
                "conditions": [
                    {"type": "Failed", "status": "True", "reason": "DeadlineExceeded"}
                ]
            }
            self.cluster.put("jobs", name, job, namespace)

    def test_image_gzip_level_only_reaches_image_exporters(self):
        self.build()
        self.once("--image-gzip-level=1")
        self.ready()
        self.once("--image-gzip-level=1")
        (job,) = self.cluster.items("jobs")
        pod = job["spec"]["template"]["spec"]
        setting = {"name": "AIGO_IMAGE_GZIP_LEVEL", "value": "1"}
        self.assertIn(setting, pod["containers"][0]["env"])
        self.assertNotIn(setting, pod["initContainers"][0]["env"])

    def test_namespace_queue_and_slot_release(self):
        self.cluster.page_size = 1
        self.build("one")
        self.build("two")
        self.once()
        runs = self.cluster.items("buildruns")
        self.assertEqual(len(runs), 2)
        self.assertTrue(any("continue" in q for _, _, _, q in self.cluster.calls))
        first = next(r for r in runs if r["status"].get("buildkitdInstance"))
        second = next(r for r in runs if r is not first)
        self.assertEqual(second["status"]["reason"], "QuotaExceeded")
        self.ready()
        self.once()
        self.timeout_job(first["metadata"]["name"])
        self.once()
        self.assertEqual(first["status"]["reason"], "Timeout")
        self.once()
        self.assertEqual(second["status"]["jobRef"], second["metadata"]["name"])
        del self.cluster.resources["jobs", TENANT, second["metadata"]["name"]]
        self.once()
        self.assertEqual(second["status"]["phase"], "Cancelled")

    def test_queue_reuses_refusals_and_rechecks_before_grant(self):
        for i in range(10):
            self.build(f"app-{i}")
        self.once()
        runs = self.cluster.items("buildruns")
        held = [r for r in runs if r["status"].get("buildkitdInstance")]
        self.assertEqual(len(held), 1)
        self.assertTrue(
            all(
                r["status"].get("reason") == "QuotaExceeded"
                for r in runs
                if r not in held
            )
        )
        reads = [
            query
            for method, key, _, query in self.cluster.calls
            if method == "GET" and key[0] == "buildruns" and "fieldSelector" in query
        ]
        self.assertLessEqual(len(reads), 4)
        self.assertTrue(all("resourceVersion" not in q for q in reads))

    def test_run_cancelled_before_admission_does_not_reclaim_a_slot(self):
        cluster = self.cluster

        class CancelDuringLookup(Handler):
            def route(self):
                if self.command == "GET" and f"/namespaces/{TENANT}/jobs/" in self.path:
                    (run,) = cluster.items("buildruns")
                    run["status"] = {"phase": "Cancelled"}
                    cluster.put("buildruns", run["metadata"]["name"], run, TENANT)
                return super().route()

        cluster.RequestHandlerClass = CancelDuringLookup
        self.build()
        self.once()
        (run,) = cluster.items("buildruns")
        self.assertEqual(run["status"], {"phase": "Cancelled"})
        self.assertFalse(cluster.items("statefulsets"))
        self.assertFalse(cluster.items("jobs"))
        self.assertFalse(
            any(
                key[0] == "buildruns" and suffix == "status"
                for _, key, suffix, _ in cluster.calls
            )
        )

    def test_cached_quota_refusal_cannot_overwrite_cancellation(self):
        cluster = self.cluster
        self.build("active")
        self.once()
        self.build("first-waiter")
        self.build("second-waiter")

        class CancelQueuedRun(Handler):
            def route(self):
                if self.command == "GET" and f"/namespaces/{TENANT}/jobs/" in self.path:
                    for run in cluster.items("buildruns"):
                        if run["spec"]["buildRef"] != "second-waiter":
                            continue
                        name = run["metadata"]["name"]
                        if self.path.endswith("/" + name):
                            run["status"] = {"phase": "Cancelled"}
                            cluster.put("buildruns", name, run, TENANT)
                return super().route()

        cluster.RequestHandlerClass = CancelQueuedRun
        self.once()
        statuses = {
            run["spec"]["buildRef"]: run["status"] for run in cluster.items("buildruns")
        }
        self.assertEqual(statuses["first-waiter"]["reason"], "QuotaExceeded")
        self.assertEqual(statuses["second-waiter"], {"phase": "Cancelled"})

    def test_watch_overlaps_job_reads_but_admits_only_one_run(self):
        cluster = self.cluster
        for i in range(10):
            self.build(f"app-{i}")
        self.once()
        self.ready()
        runs = cluster.items("buildruns")
        names = {run["metadata"]["name"] for run in runs}
        (holder,) = [r for r in runs if r["status"].get("buildkitdInstance")]
        overlap = threading.Event()
        seen = set()

        class ConcurrentReads(Handler):
            def do_GET(self):
                if f"/namespaces/{TENANT}/jobs/" in self.path:
                    with cluster.lock:
                        seen.add(self.path.rsplit("/", 1)[-1])
                        first = len(seen) == 1
                        if len(seen) > 1:
                            overlap.set()
                    if first:
                        overlap.wait(timeout=3)
                super().do_GET()

        cluster.RequestHandlerClass = ConcurrentReads
        with self.watching() as process:
            self.assertTrue(overlap.wait(timeout=2))
            self.wait_for(process, lambda: seen == names and cluster.items("jobs"))
            (job,) = cluster.items("jobs")
            self.assertEqual(job["metadata"]["name"], holder["metadata"]["name"])

    def start_active_job(self):
        self.build("active")
        self.once()
        self.ready()
        self.once()

    def active_and_waiters(self, *names):
        self.start_active_job()
        for name in names:
            self.build(name)
        self.once()
        runs = {r["spec"]["buildRef"]: r for r in self.cluster.items("buildruns")}
        for name in names:
            run = runs[name]
            self.assertEqual(run.pop("status")["reason"], "QuotaExceeded")
            self.cluster.put("buildruns", run["metadata"]["name"], run, TENANT)
        return runs

    def test_watch_waiters_progress_during_pod_lookup_and_reclaim_released_slot(self):
        cluster = self.cluster
        runs = self.active_and_waiters("waiting")
        (job,) = cluster.items("jobs")
        started = threading.Event()
        release = threading.Event()

        class SlowPodList(Handler):
            def do_GET(self):
                if (
                    f"/namespaces/{TENANT}/pods?" in self.path
                    and "controller-uid" in self.path
                ):
                    started.set()
                    release.wait(timeout=8)
                super().do_GET()

        cluster.RequestHandlerClass = SlowPodList
        with self.watching() as process:
            try:
                self.assertTrue(started.wait(timeout=3))
                self.wait_for(process, lambda: "status" in runs["waiting"])
                self.assertEqual(runs["waiting"]["status"]["reason"], "QuotaExceeded")
                self.assertEqual(cluster.items("jobs"), [job])
                self.timeout_job(job["metadata"]["name"])
            finally:
                release.set()
            self.wait_for(process, lambda: runs["waiting"]["status"].get("jobRef"))
            self.assertEqual(runs["active"]["status"]["reason"], "Timeout")
            self.assertEqual(len(cluster.items("jobs")), 2)

    def test_watch_delayed_quota_patch_loses_to_cancellation(self):
        cluster = self.cluster
        runs = self.active_and_waiters("first", "second")
        target = runs["first"]
        name = target["metadata"]["name"]
        path = f"/buildruns/{name}/status"
        started = threading.Event()
        release = threading.Event()
        results = []

        class SlowPatch(Handler):
            def do_PATCH(self):
                if path in self.path:
                    started.set()
                    release.wait(timeout=8)
                super().do_PATCH()

            def route(self):
                result = super().route()
                if self.command == "PATCH" and path in self.path:
                    results.append(result[0])
                return result

        cluster.RequestHandlerClass = SlowPatch
        with self.watching() as process:
            try:
                self.assertTrue(started.wait(timeout=3))
                self.wait_for(process, lambda: "status" in runs["second"])
                self.assertEqual(runs["second"]["status"]["reason"], "QuotaExceeded")
                with cluster.lock:
                    target["status"] = {"phase": "Cancelled"}
                    cluster.put("buildruns", name, target, TENANT)
            finally:
                release.set()
            self.wait_for(process, lambda: results)
            self.assertEqual(results, [409])
            self.assertEqual(target["status"], {"phase": "Cancelled"})
            self.assertEqual(len(cluster.items("jobs")), 1)

    def test_watch_shutdown_cancels_inflight_observation_and_quota_write(self):
        cluster = self.cluster
        runs = self.active_and_waiters("waiting")
        name = runs["waiting"]["metadata"]["name"]
        reading = threading.Event()
        writing = threading.Event()
        release = threading.Event()

        class BlockResponses(Handler):
            def do_GET(self):
                if "controller-uid" in self.path:
                    reading.set()
                    release.wait(timeout=8)
                    return
                super().do_GET()

            def do_PATCH(self):
                if f"/buildruns/{name}/status" in self.path:
                    writing.set()
                    release.wait(timeout=8)
                    return
                super().do_PATCH()

        cluster.RequestHandlerClass = BlockResponses
        try:
            with self.watching():
                self.assertTrue(reading.wait(timeout=3))
                self.assertTrue(writing.wait(timeout=3))
        finally:
            release.set()
            cluster.RequestHandlerClass = Handler
        self.assertEqual(
            cluster.get("leases", OWNER, SYSTEM)["spec"]["holderIdentity"], ""
        )
        self.once()
        self.assertEqual(runs["waiting"]["status"]["reason"], "QuotaExceeded")
        self.assertEqual(len(cluster.items("jobs")), 1)

    def test_watch_cluster_limit_skips_a_full_namespace_after_release(self):
        cluster = self.cluster
        flag = "--max-cluster-builds=3"
        for ns in ("other", "third"):
            cluster.put("namespaces", ns, {"apiVersion": "v1", "kind": "Namespace"})
        cluster.get("namespaces", TENANT)["metadata"]["annotations"] = {
            GROUP + "/max-concurrent-builds": "2"
        }
        for i in range(3):
            self.build(f"a-{i}")
        self.build("b", namespace="other")
        self.build("c", namespace="third")
        self.once(flag)
        runs = {r["spec"]["buildRef"]: r for r in cluster.items("buildruns")}
        holders = {
            name for name, run in runs.items() if run["status"].get("buildkitdInstance")
        }
        self.assertEqual(holders, {"a-0", "a-1", "b"})
        inventories = [
            q
            for method, key, _, q in cluster.calls
            if method == "GET" and key[0] == "buildruns" and "fieldSelector" in q
        ]
        self.assertGreaterEqual(len(inventories), 4)
        self.assertTrue(all("resourceVersion" not in q for q in inventories))
        for daemon in cluster.items("statefulsets"):
            self.ready(daemon)
        with self.watching(flag) as process:
            self.wait_for(
                process, lambda: all(runs[n]["status"].get("jobRef") for n in holders)
            )
            self.assertEqual(len(cluster.items("jobs")), 3)
            self.assertEqual(runs["c"]["status"]["reason"], "QuotaExceeded")
            self.timeout_job(runs["b"]["status"]["jobRef"], "other")
            self.wait_for(process, lambda: runs["c"]["status"].get("buildkitdInstance"))
            self.assertEqual(runs["b"]["status"]["reason"], "Timeout")
            self.assertEqual(runs["a-2"]["status"]["reason"], "QuotaExceeded")
            self.assertEqual(len(cluster.items("jobs", TENANT)), 2)
            self.assertEqual(
                sum(
                    r["status"]["phase"] == "Pending"
                    and "buildkitdInstance" in r["status"]
                    for r in runs.values()
                ),
                3,
            )

    def test_watch_shared_builder_reloads_and_checks_each_tenants_model_key(self):
        cluster = self.cluster
        self.start_active_job()
        cluster.put("namespaces", "other", {"apiVersion": "v1", "kind": "Namespace"})
        self.secret("first", TENANT, {"key": "fixture"})
        self.secret("second", "other", {"key": "fixture"})
        auth = {"type": "apiKey", "apiKey": {"name": "first", "key": "key"}}
        builder = cluster.put(
            "clusterbuilders",
            "agent",
            {
                "apiVersion": API,
                "kind": "ClusterBuilder",
                "spec": {"type": "agent", "agent": {"model": {"auth": auth}}},
            },
        )
        for ns in (TENANT, "other"):
            self.build("queued", namespace=ns, builderRef="agent")
        self.once()
        runs = {
            r["metadata"]["namespace"]: r
            for r in cluster.items("buildruns")
            if r["spec"]["buildRef"] == "queued"
        }
        for ns, run in runs.items():
            run.pop("status")
            cluster.put("buildruns", run["metadata"]["name"], run, ns)

        def reasons():
            return {ns: run.get("status", {}).get("reason") for ns, run in runs.items()}

        with self.watching() as process:
            self.wait_for(
                process,
                lambda: (
                    reasons() == {TENANT: "QuotaExceeded", "other": "ModelKeyMissing"}
                ),
            )
            with cluster.lock:
                auth["apiKey"]["name"] = "second"
                cluster.put("clusterbuilders", "agent", builder)
            self.wait_for(
                process,
                lambda: (
                    reasons() == {TENANT: "ModelKeyMissing", "other": "QuotaExceeded"}
                ),
            )
            self.assertEqual(len(cluster.items("jobs")), 1)

    def test_keep_alive_reuses_connections_and_recovers_a_dropped_get(self):
        sockets = []

        class DropSecondGet(Handler):
            protocol_version = "HTTP/1.1"

            def do_GET(self):
                if "/leases/" in self.path:
                    return super().do_GET()
                sockets.append((self.client_address, self.path))
                if len(sockets) == 2:
                    self.close_connection = True
                    return
                super().do_GET()

        self.cluster.RequestHandlerClass = DropSecondGet
        self.once()
        self.assertEqual(sockets[0][0], sockets[1][0])
        self.assertNotEqual(sockets[1][0], sockets[2][0])
        self.assertEqual(sockets[1][1], sockets[2][1])
        self.assertEqual(condition(self.builder, "Ready")["status"], "True")

    def test_uncertain_writes_are_not_replayed(self):
        posts = []

        class DropCreateReply(Handler):
            protocol_version = "HTTP/1.1"

            def do_POST(self):
                if self.path.endswith("/buildruns"):
                    posts.append(self.path)
                    with self.server.lock:
                        self.route()
                    self.close_connection = True
                    return
                super().do_POST()

        self.cluster.RequestHandlerClass = DropCreateReply
        self.build()
        self.once(expected=1)
        self.assertEqual(len(posts), 1)
        self.assertEqual(len(self.cluster.items("buildruns")), 1)

    def test_invalid_signing_key_does_not_reserve_capacity(self):
        self.secret("key", SYSTEM, {"tls.key": "invalid-key"})
        self.build()
        self.once()
        (run,) = self.cluster.items("buildruns")
        self.assertEqual(run["status"]["reason"], "RegistryCredentialsMissing")
        self.assertNotIn("buildkitdInstance", run["status"])
        self.assertFalse(self.cluster.items("statefulsets"))
        self.assertFalse(self.cluster.items("configmaps"))

    def test_absent_or_unlabelled_credentials(self):
        source = self.git()
        source["git"]["credentialsRef"] = {"name": "git-key"}
        self.secret("git-key", TENANT, {"username": "a", "password": "b"})
        build = self.build(source=source)
        self.once()
        self.assertEqual(
            condition(build, "SourceReady")["reason"], "CredentialsMissing"
        )
        self.assertEqual(self.cluster.git_requests, [])
        self.assertEqual(self.cluster.items("buildruns"), [])
        build["spec"]["source"] = archive()
        build["metadata"]["generation"] += 1
        build["spec"]["output"] = {"pushSecretRef": {"name": "git-key"}}
        self.once()
        (run,) = self.cluster.items("buildruns")
        self.assertEqual(run["status"]["reason"], "RegistryCredentialsMissing")
        self.assertFalse(self.cluster.items("statefulsets"))

    @contextmanager
    def watching(self, *args):
        process = subprocess.Popen(
            controller_args(*args),
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            yield process
        finally:
            process.terminate()
            try:
                _, stderr = process.communicate(timeout=4)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                raise
            finally:
                self.cluster.allow_git.set()
        self.assertEqual(process.returncode, 0, stderr)

    def wait_for(self, process, predicate):
        for _ in range(200):
            with self.cluster.lock:
                if predicate():
                    return
            if process.poll() is not None:
                self.fail(process.communicate())
            time.sleep(0.02)
        self.fail("controller did not observe change")

    def test_watch_refreshes_builder_names_and_reloads_token(self):
        cluster = self.cluster
        cluster.page_size = 1
        pending = self.build(builderRef="added")
        tokens = []

        class TokenHandler(Handler):
            def route(self):
                tokens.append(self.headers.get("Authorization"))
                return super().route()

        cluster.RequestHandlerClass = TokenHandler
        with tempfile.TemporaryDirectory() as tmp:
            token = Path(tmp) / "token"
            token.write_text("first")
            self.env["AIGO_BUILDER_KUBE_TOKEN_FILE"] = str(token)
            with self.watching() as process:
                self.wait_for(
                    process,
                    lambda: (
                        "status" in pending
                        and condition(pending, "BuilderReady")["status"] == "False"
                        and any(
                            key[0] == "clusterbuilders" and "watch" in q
                            for _, key, _, q in cluster.calls
                        )
                    ),
                )
                self.assertFalse(cluster.items("buildruns"))
                replacement = Path(tmp) / "next"
                replacement.write_text("second")
                replacement.replace(token)
                with cluster.lock:
                    cluster.put(
                        "clusterbuilders",
                        "added",
                        {
                            "apiVersion": API,
                            "kind": "ClusterBuilder",
                            "spec": self.builder["spec"],
                        },
                    )
                self.wait_for(
                    process,
                    lambda: (
                        condition(pending, "BuilderReady")["status"] == "True"
                        and len(cluster.items("buildruns")) == 1
                    ),
                )
                self.assertIn("Bearer first", tokens)
                self.assertIn("Bearer second", tokens)
                self.assertTrue(
                    any(
                        q.get("resourceVersionMatch") == ["NotOlderThan"]
                        for _, key, _, q in cluster.calls
                        if key[0] == "clusterbuilders"
                    )
                )

    def test_watches_and_shutdown_during_slow_git(self):
        cluster = self.cluster
        self.build("slow", source=self.git())
        self.build("fast")
        cluster.allow_git.clear()
        with self.watching() as process:
            self.assertTrue(cluster.git_started.wait(3))
            self.wait_for(process, lambda: len(cluster.items("statefulsets")) == 1)
            watched = {
                key[0]
                for _, key, _, query in cluster.calls
                if query.get("watch") == ["true"]
            }
            self.assertEqual(
                watched,
                {
                    "builds",
                    "buildruns",
                    "clusterbuilders",
                    "jobs",
                    "pods",
                    "statefulsets",
                },
            )
            (run,) = cluster.items("buildruns")
            self.assertEqual(run["spec"]["buildRef"], "fast")
            with cluster.lock:
                self.ready()
            self.wait_for(process, lambda: "jobRef" in run.get("status", {}))
            self.assertFalse(cluster.allow_git.is_set())
        self.assertEqual(
            cluster.get("leases", OWNER, SYSTEM)["spec"]["holderIdentity"], ""
        )
        self.assertNotIn("status", cluster.get("builds", "slow", TENANT))

    def test_issuer_and_webhook_separate_from_leadership(self):
        self.cluster.put(
            "leases",
            OWNER,
            {
                "spec": {
                    "holderIdentity": "other",
                    "renewTime": timestamp(),
                    "leaseDurationSeconds": 60,
                }
            },
            SYSTEM,
        )
        build = self.build(
            source=self.git(),
            triggers={"webhook": {"secretRef": {"name": "hook", "key": "key"}}},
        )
        self.secret("hook", TENANT, {"key": "sample-hook"})
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        process = subprocess.Popen(
            controller_args("--webhook-addr", f"127.0.0.1:{port}"),
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            data = json.dumps(
                {
                    "ref": "refs/heads/main",
                    "repository": {"clone_url": self.git()["git"]["url"]},
                }
            ).encode()

            def deliver(key):
                connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
                try:
                    headers = {
                        "Content-Type": "application/json",
                        "X-GitHub-Event": "push",
                        "X-GitHub-Delivery": "id",
                        "X-Hub-Signature-256": "sha256="
                        + hmac.new(key, data, hashlib.sha256).hexdigest(),
                    }
                    connection.request("POST", "/hooks/github", data, headers)
                    response = connection.getresponse()
                    return response.status, response.read()
                finally:
                    connection.close()

            for _ in range(100):
                try:
                    self.assertEqual(deliver(b"wrong")[0], 401)
                    break
                except ConnectionRefusedError:
                    if process.poll() is not None:
                        self.fail(process.communicate())
                    time.sleep(0.03)
            else:
                self.fail("receiver startup timed out")
            self.assertNotIn("status", build)
            self.assertEqual(deliver(b"sample-hook")[1], b"1 woken\n")
            self.assertEqual(deliver(b"sample-hook")[1], b"already received\n")
            self.assertEqual(list(build["status"]), ["lastWebhookAt"])
            self.assertFalse(self.cluster.items("buildruns"))
        finally:
            process.terminate()
            try:
                _, stderr = process.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                raise
        self.assertEqual(process.returncode, 0, stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
