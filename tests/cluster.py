"""Loopback Kubernetes REST fixture with field selection and versioned writes."""

import json
import threading
from base64 import b64encode
from copy import deepcopy
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

API = "builder.aigo.dev/v1alpha1"
GROUP = API.split("/")[0]


def encoded(value):
    return b64encode(value if isinstance(value, bytes) else value.encode()).decode()


def timestamp():
    return datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def unpack(path):
    parts = path.strip("/").split("/")
    parts = parts[2 if parts[0] == "api" else 3 :]
    namespace = ""
    if len(parts) >= 3 and parts[0] == "namespaces":
        _, namespace, *parts = parts
    resource, name, suffix = (parts + ["", ""])[:3]
    return (resource, namespace, name), suffix


def selected(obj, query):
    for selector in ["labelSelector", "fieldSelector"]:
        for requirement in query.get(selector, [""])[0].split(","):
            if not requirement:
                continue
            if selector == "labelSelector" and "=" not in requirement:
                if requirement not in obj["metadata"].get("labels", {}):
                    return False
                continue
            op = "!=" if "!=" in requirement else "="
            key, wanted = requirement.split(op)
            if selector == "labelSelector":
                value = obj["metadata"].get("labels", {}).get(key)
            else:
                value = obj
                for field in key.split("."):
                    value = value.get(field, {})
            if (value == wanted) != (op == "="):
                return False
    return True


def merge(target, patch):
    for field, value in patch.items():
        if isinstance(value, dict):
            merge(target.setdefault(field, {}), value)
        elif value is None:
            target.pop(field, None)
        else:
            target[field] = value
    return target


class Cluster(ThreadingHTTPServer):
    request_queue_size = 32

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server_port}"
        self.resources = {}
        self.revision = 0
        self.sha = "1" * 40
        self.calls = []
        self.git_requests = []
        self.git_rpc = None
        self.git_started = threading.Event()
        self.allow_git = threading.Event()
        self.allow_git.set()
        self.notifications = []
        self.errors = []
        self.deny = None
        self.access = True
        self.page_size = 100
        self.conflict = None
        self.lock = threading.Lock()
        self.changed = threading.Condition()
        self.changes = []
        self.closing = False
        self.thread = threading.Thread(target=self.serve_forever, args=(0.02,))
        self.thread.start()

    def close(self):
        with self.changed:
            self.closing = True
            self.changed.notify_all()
        self.shutdown()
        self.server_close()
        self.thread.join()
        if self.errors:
            raise self.errors[0]

    def put(self, resource, name, obj, ns=""):
        self.revision += 1
        meta = obj.setdefault("metadata", {})
        meta.update(name=name, resourceVersion=str(self.revision))
        meta.setdefault("uid", f"uid-{self.revision}")
        meta.setdefault("creationTimestamp", timestamp())
        meta.setdefault("generation", 1)
        if ns:
            meta["namespace"] = ns
        self.resources[resource, ns, name] = obj
        with self.changed:
            self.changes.append((resource, ns, self.revision))
            self.changed.notify_all()
        return obj

    def get(self, resource, name, ns=""):
        return self.resources[resource, ns, name]

    def items(self, resource, ns=""):
        return [
            o
            for (k, n, _), o in self.resources.items()
            if k == resource and (not ns or n == ns)
        ]

    def dispatch(self, method, url, value):
        key, suffix = unpack(url.path)
        resource, ns, name = key
        query = parse_qs(url.query)
        self.calls.append((method, key, suffix, query))
        previous = self.resources.get(key)
        if self.deny == (method, resource):
            return 403, {"message": "fixture denial"}
        if self.conflict == (method, resource):
            self.conflict = None
            return 409, {"message": "fixture conflict"}
        if resource == "selfsubjectaccessreviews":
            return 201, {"status": {"allowed": self.access}}
        if method == "GET":
            if name:
                return (200, previous) if previous else (404, {})
            items = [v for v in self.items(resource, ns) if selected(v, query)]
            start = int(query.get("continue", ["0"])[0])
            end = start + self.page_size
            return 200, {
                "items": [
                    {k: v for k, v in item.items() if k not in {"apiVersion", "kind"}}
                    for item in items[start:end]
                ],
                "metadata": {
                    "resourceVersion": str(self.revision),
                    "continue": str(end) if end < len(items) else "",
                },
            }
        if method == "POST":
            meta = value["metadata"]
            name = meta.get("name") or f"{meta['generateName']}{self.revision}"
            if (resource, ns, name) in self.resources:
                return 409, {}
            return 201, self.put(resource, name, value, ns)
        if method == "DELETE":
            if not previous:
                return 404, {}
            if any(
                previous["metadata"][k] != value["preconditions"][k]
                for k in ("uid", "resourceVersion")
            ):
                return 409, {}
            del self.resources[key]
            return 200, {}
        assert method in ("PATCH", "PUT")
        meta = value.get("metadata", {})
        assert meta.get("name", name) == name
        if previous:
            for guard in ("uid", "resourceVersion"):
                if guard in meta and meta[guard] != previous["metadata"][guard]:
                    return 409, {}
        if suffix == "status":
            if not previous:
                return 404, {}
            assert value["apiVersion"] == API
            assert value["kind"] == previous["kind"]
            manager = query["fieldManager"][0]
            if manager == "aigo-builder-webhook":
                assert list(value["status"]) == ["lastWebhookAt"]
                previous.setdefault("status", {}).update(value["status"])
            else:
                assert manager == "aigo-builder"
                assert "lastWebhookAt" not in value["status"]
                hook = previous.get("status", {}).get("lastWebhookAt")
                previous["status"] = value["status"]
                if hook:
                    previous["status"]["lastWebhookAt"] = hook
            obj = previous
        elif suffix == "scale":
            assert resource == "statefulsets"
            obj = merge(previous, value)
        else:
            assert not suffix
            obj = value if method == "PUT" else merge(previous or {}, value)
        if resource == "statefulsets":
            obj["status"] = {"observedGeneration": 1, "updateRevision": "current"}
        return 200, self.put(resource, name, obj, ns)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def route(self):
        raw = self.rfile.read(int(self.headers.get("content-length", "0")))
        url = urlsplit(self.path)
        cluster = self.server
        if url.path.startswith("/repo/"):
            cluster.git_requests.append((self.command, url.path, raw))
            assert not self.headers.get("Authorization")
            assert self.headers["Git-Protocol"] == "version=2"
            if cluster.git_rpc:
                return 200, cluster.git_rpc(self.command, raw)
            if url.path.endswith("/info/refs"):
                return 200, b"000eversion 2\n0000"
            assert url.path.endswith("/git-upload-pack") and b"command=ls-refs" in raw
            line = f"{cluster.sha} refs/heads/main\n"
            return 200, f"{len(line) + 4:04x}{line}0000".encode()
        if url.path == "/notify":
            cluster.notifications.append(
                (json.loads(raw), self.headers.get("Authorization"))
            )
            return 204, b""
        return cluster.dispatch(self.command, url, json.loads(raw) if raw else None)

    def watch(self, url, query):
        cluster = self.server
        key, _ = unpack(url.path)
        resource, ns, _ = key
        since = int(query["resourceVersion"][0])
        with cluster.lock:
            cluster.calls.append(("GET", key, "", query))
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        with cluster.changed:
            while not cluster.closing:
                for changed, namespace, version in cluster.changes:
                    if (
                        changed != resource
                        or version <= since
                        or (ns and ns != namespace)
                    ):
                        continue
                    since = version
                    obj = {"metadata": {"resourceVersion": str(version)}}
                    event = {"type": "MODIFIED", "object": obj}
                    try:
                        self.wfile.write(json.dumps(event).encode() + b"\n")
                    except (BrokenPipeError, ConnectionResetError):
                        return
                cluster.changed.wait(timeout=2)

    def handle_request(self):
        url = urlsplit(self.path)
        query = parse_qs(url.query)
        if query.get("watch") == ["true"]:
            self.watch(url, query)
            return
        if self.path.startswith("/repo/") and self.command == "GET":
            self.server.git_started.set()
            self.server.allow_git.wait(timeout=5)
        with self.server.lock:
            try:
                code, value = self.route()
                data = (
                    value
                    if isinstance(value, bytes)
                    else json.dumps(deepcopy(value)).encode()
                )
            except (AssertionError, KeyError, TypeError, ValueError) as err:
                self.server.errors.append(err)
                code, data = 500, b"{}"
        self.send_response(code)
        content_type = "application/json"
        if url.path.startswith("/repo/"):
            kind = "advertisement" if self.command == "GET" else "result"
            content_type = f"application/x-git-upload-pack-{kind}"
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    do_GET = do_POST = do_PATCH = do_DELETE = do_PUT = handle_request
