const std = @import("std");
const j = @import("json.zig");
const http = @import("http.zig");
const core = @import("core.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const Io = std.Io;
const mem = std.mem;

pub const Resource = enum {
    builds,
    buildruns,
    clusterbuilders,
    namespaces,
    secrets,
    configmaps,
    pods,
    jobs,
    services,
    statefulsets,
    networkpolicies,
    leases,
    events,
    serviceaccounts,
    selfsubjectaccessreviews,
    recorded_events,

    fn groupPath(kind: Resource) S {
        return switch (kind) {
            .builds, .buildruns, .clusterbuilders => "/apis/" ++ core.api_version,
            .jobs => "/apis/batch/v1",
            .statefulsets => "/apis/apps/v1",
            .networkpolicies => "/apis/networking.k8s.io/v1",
            .leases => "/apis/coordination.k8s.io/v1",
            .selfsubjectaccessreviews => "/apis/authorization.k8s.io/v1",
            .recorded_events => "/apis/events.k8s.io/v1",
            else => "/api/v1",
        };
    }

    pub fn collection(kind: Resource, a: A, namespace: S) !S {
        const plural = if (kind == .recorded_events) "events" else @tagName(kind);
        if (namespace.len == 0) return j.fmt(a, "{s}/{s}", .{ kind.groupPath(), plural });
        try checkSegment(namespace);
        return j.fmt(a, "{s}/namespaces/{s}/{s}", .{ kind.groupPath(), namespace, plural });
    }

    pub fn path(kind: Resource, a: A, namespace: S, object_name: S) !S {
        try checkSegment(object_name);
        return j.fmt(a, "{s}/{s}", .{ try kind.collection(a, namespace), object_name });
    }
};

fn checkSegment(value: S) !void {
    if (value.len == 0 or j.eq(value, ".") or j.eq(value, "..")) return error.InvalidResourceName;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return error.InvalidResourceName;
}

pub fn name(obj: V) S {
    return j.text(j.path(obj, "metadata.name"));
}
pub fn ns(obj: V) S {
    return j.text(j.path(obj, "metadata.namespace"));
}
pub fn uid(obj: V) S {
    return j.text(j.path(obj, "metadata.uid"));
}
pub fn version(obj: V) S {
    return j.text(j.path(obj, "metadata.resourceVersion"));
}
pub fn annotation(obj: V, key: S) S {
    return j.str(j.path(obj, "metadata.annotations"), key);
}
pub fn label(obj: V, key: S) S {
    return j.str(j.path(obj, "metadata.labels"), key);
}

pub fn data(a: A, secret: V, key: S) !S {
    const value = j.get(j.get(secret, "data"), key);
    if (value != .string) return error.MissingKey;
    return http.unbase64(a, value.string);
}

pub fn owner(a: A, object: V) !V {
    if (uid(object).len == 0 or name(object).len == 0 or j.str(object, "kind").len == 0 or j.str(object, "apiVersion").len == 0) return error.MissingOwner;
    return j.from(a, .{ .apiVersion = j.str(object, "apiVersion"), .kind = j.str(object, "kind"), .controller = true, .name = name(object), .uid = uid(object) });
}

pub fn controlledBy(object: V, owner_uid: S) bool {
    if (owner_uid.len == 0) return false;
    for (j.items(j.path(object, "metadata.ownerReferences"))) |ref| {
        if (j.boolean(j.get(ref, "controller")) and j.eq(j.str(ref, "uid"), owner_uid)) return true;
    }
    return false;
}

pub const Config = struct {
    server: S,
    ca_file: ?S = null,
    token_file: ?S = null,

    pub fn fromEnv(env: *const std.process.Environ.Map) !Config {
        if (env.get("AIGO_BUILDER_KUBE_API")) |server| {
            const root = mem.trimEnd(u8, server, "/");
            const uri = try std.Uri.parse(root);
            const host = uri.host orelse return error.InvalidKubeServer;
            var buffer: [256]u8 = undefined;
            const hostname = try host.toRaw(&buffer);
            const loopback = j.eq(hostname, "localhost") or j.eq(hostname, "127.0.0.1") or j.eq(hostname, "[::1]");
            if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or (!j.eq(uri.scheme, "https") and !(j.eq(uri.scheme, "http") and loopback))) return error.InvalidKubeServer;
            return .{ .server = root, .ca_file = env.get("AIGO_BUILDER_KUBE_CA_FILE"), .token_file = env.get("AIGO_BUILDER_KUBE_TOKEN_FILE") };
        }
        const root = "/var/run/secrets/kubernetes.io/serviceaccount";
        return .{ .server = "https://kubernetes.default.svc", .ca_file = root ++ "/ca.crt", .token_file = root ++ "/token" };
    }
};

/// One session per controller loop. Finish all forks of a batch before calling
/// open again so the trust store can be replaced without interrupting requests.
pub const Session = struct {
    transport: ?std.http.Client = null,
    ca_digest: ?[32]u8 = null,

    pub fn deinit(self: *Session) void {
        if (self.transport) |*transport| transport.deinit();
        self.* = .{};
    }

    pub fn open(self: *Session, a: A, io: Io, cfg: Config) !Client {
        var client = try Client.init(a, io, cfg);
        var digest: ?[32]u8 = null;
        if (client.ca_pem) |pem| {
            var bytes: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(pem, &bytes, .{});
            digest = bytes;
        }
        if (!std.meta.eql(self.ca_digest, digest)) self.deinit();
        if (self.transport == null) {
            self.transport = http.newClient(io);
            errdefer self.deinit();
            if (mem.startsWith(u8, cfg.server, "https://")) {
                if (client.ca_pem) |pem| {
                    try http.configureRoots(&self.transport.?, .{ .ca_pem = pem, .only_ca = true });
                } else {
                    const now = Io.Timestamp.now(io, .real);
                    try self.transport.?.ca_bundle.rescan(self.transport.?.allocator, io, now);
                    self.transport.?.now = now;
                }
            }
            self.ca_digest = digest;
        } else if (self.transport.?.now != null) {
            self.transport.?.now = Io.Timestamp.now(io, .real);
        }
        client.transport = &self.transport.?;
        return client;
    }
};

pub const Client = struct {
    a: A,
    io: Io,
    server: S,
    authorization: ?S = null,
    ca_pem: ?S = null,
    transport: ?*std.http.Client = null,
    last_error: ?*S = null,
    stopping: ?*const std.atomic.Value(bool) = null,

    pub fn init(a: A, io: Io, cfg: Config) !Client {
        const dir = Io.Dir.cwd();
        var client = Client{ .a = a, .io = io, .server = cfg.server };
        if (cfg.ca_file) |path| client.ca_pem = try dir.readFileAlloc(io, path, a, .limited(2 << 20));
        if (cfg.token_file) |path| {
            const token = mem.trim(u8, try dir.readFileAlloc(io, path, a, .limited(1 << 20)), " \r\n\t");
            if (token.len == 0) return error.EmptyServiceAccountToken;
            client.authorization = try j.fmt(a, "Bearer {s}", .{token});
        }
        return client;
    }

    pub fn fork(self: *const Client, a: A) Client {
        var child = self.*;
        child.a = a;
        child.last_error = null;
        return child;
    }

    pub fn call(self: *const Client, method: std.http.Method, path: S, value: V, content_type: S) !V {
        if (self.stopping) |stopping| if (stopping.load(.acquire)) return error.Canceled;
        if (self.last_error) |previous| previous.* = "";
        const headers = [_]http.Header{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Content-Type", .value = content_type },
            .{ .name = "Authorization", .value = self.authorization orelse "" },
        };
        const url = try j.fmt(self.a, "{s}{s}", .{ self.server, path });
        const response = try http.requestWith(self.a, self.io, url, .{
            .method = method,
            .headers = headers[0..if (self.authorization == null) @as(usize, 2) else 3],
            .body = if (value == .null) null else try j.encode(self.a, value),
            .ca_pem = self.ca_pem,
            .only_ca = self.ca_pem != null,
            .max_bytes = 32 << 20,
            .timeout_seconds = 20,
        }, self.transport);
        if (!response.success()) {
            if (self.last_error) |out| {
                const status_obj = j.parse(self.a, response.body) catch V.null;
                const message = j.str(status_obj, "message");
                out.* = if (message.len != 0) message else try j.fmt(self.a, "Kubernetes returned HTTP {d}", .{response.status});
            }
            return switch (response.status) {
                401 => error.Unauthorized,
                403 => error.Forbidden,
                404 => error.NotFound,
                409 => error.Conflict,
                410 => error.Gone,
                422 => error.InvalidObject,
                429 => error.TooManyRequests,
                else => error.KubernetesRequestFailed,
            };
        }
        return if (response.body.len == 0) .null else try j.parse(self.a, response.body);
    }

    pub fn get(self: *const Client, resource: Resource, namespace: S, object_name: S) !V {
        const path = try resource.path(self.a, namespace, object_name);
        return self.call(.GET, path, .null, "application/json") catch |err| if (err == error.NotFound) .null else return err;
    }

    pub fn list(self: *const Client, resource: Resource, namespace: S, selector: S) ![]const V {
        return self.selected(resource, namespace, selector, "");
    }

    pub fn selected(self: *const Client, resource: Resource, namespace: S, labels: S, fields: S) ![]const V {
        return self.pages(resource, namespace, labels, fields, "");
    }

    /// A watch-triggered inventory must include the event that woke the loop.
    /// Admission, ownership checks and periodic resyncs still read current state.
    pub fn discover(self: *const Client, resource: Resource, fields: S, minimum: S) ![]const V {
        if (minimum.len == 0 or j.eq(minimum, "0")) return self.selected(resource, "", "", fields);
        return self.pages(resource, "", "", fields, minimum) catch |err| switch (err) {
            error.Gone, error.InvalidObject => self.selected(resource, "", "", fields),
            else => return err,
        };
    }

    fn pages(self: *const Client, resource: Resource, namespace: S, labels: S, fields: S, minimum: S) ![]const V {
        const a = self.a;
        const path = try resource.collection(a, namespace);
        var base = try j.fmt(a, "{s}?limit=100", .{path});
        if (labels.len > 0) base = try j.fmt(a, "{s}&labelSelector={s}", .{ base, try http.escape(a, labels) });
        if (fields.len > 0) base = try j.fmt(a, "{s}&fieldSelector={s}", .{ base, try http.escape(a, fields) });
        const first = if (minimum.len == 0) base else try j.fmt(a, "{s}&resourceVersion={s}&resourceVersionMatch=NotOlderThan", .{ base, try http.escape(a, minimum) });
        var all: std.ArrayList(V) = .empty;
        var cursor: S = "";
        while (true) {
            const url = if (cursor.len == 0) first else try j.fmt(a, "{s}&continue={s}", .{ base, try http.escape(a, cursor) });
            const page = try self.call(.GET, url, .null, "application/json");
            const objects = j.get(page, "items");
            if (objects != .array) return error.InvalidResourceList;
            for (j.items(objects)) |item| {
                var object = item;
                const kind: ?S = switch (resource) {
                    .clusterbuilders => "ClusterBuilder",
                    .builds => "Build",
                    .buildruns => "BuildRun",
                    else => null,
                };
                if (kind) |k| {
                    if (j.get(item, "apiVersion") == .null) try j.put(a, &object, "apiVersion", j.string(core.api_version));
                    if (j.get(item, "kind") == .null) try j.put(a, &object, "kind", j.string(k));
                }
                try all.append(a, object);
            }
            const next = j.text(j.path(page, "metadata.continue"));
            if (next.len == 0) return all.items;
            if (j.eq(cursor, next)) return error.InvalidPagination;
            cursor = next;
        }
    }

    pub fn create(self: *const Client, resource: Resource, namespace: S, value: V) !V {
        return self.call(.POST, try resource.collection(self.a, namespace), value, "application/json");
    }

    pub fn apply(self: *const Client, resource: Resource, namespace: S, value: V) !V {
        const path = try resource.path(self.a, namespace, name(value));
        return self.patchApply(path, core.manager, value);
    }

    fn patchApply(self: *const Client, path: S, manager: S, value: V) !V {
        const url = try j.fmt(self.a, "{s}?fieldManager={s}&force=true", .{ path, manager });
        return self.call(.PATCH, url, value, "application/apply-patch+yaml");
    }

    pub fn replace(self: *const Client, resource: Resource, namespace: S, value: V) !V {
        if (version(value).len == 0) return error.MissingResourceVersion;
        return self.call(.PUT, try resource.path(self.a, namespace, name(value)), value, "application/json");
    }

    pub fn merge(self: *const Client, resource: Resource, namespace: S, value: V) !V {
        if (version(value).len == 0) return error.MissingResourceVersion;
        return self.call(.PATCH, try resource.path(self.a, namespace, name(value)), value, "application/merge-patch+json");
    }

    pub fn delete(self: *const Client, resource: Resource, namespace: S, value: V) !void {
        if (version(value).len == 0 or uid(value).len == 0) return error.MissingDeletePrecondition;
        const args = try j.from(self.a, .{
            .propagationPolicy = if (resource == .statefulsets) @as(S, "Foreground") else "Background",
            .preconditions = .{ .uid = uid(value), .resourceVersion = version(value) },
        });
        _ = self.call(.DELETE, try resource.path(self.a, namespace, name(value)), args, "application/json") catch |err| if (err == error.NotFound) return else return err;
    }

    pub fn status(self: *const Client, resource: Resource, object: V, new_status: V) !void {
        if (j.equal(j.get(object, "status"), new_status)) return;
        _ = try self.writeStatus(resource, object, new_status, core.manager, null);
    }

    pub fn updateRun(self: *const Client, run: V, new_status: V) !V {
        if (j.equal(j.get(run, "status"), new_status)) return run;
        return self.writeStatus(.buildruns, run, new_status, core.manager, version(run)) catch |err| switch (err) {
            error.Conflict => error.RunChanged,
            else => err,
        };
    }

    pub fn touch(self: *const Client, build: V, stamp: S) !void {
        const changes = try j.from(self.a, .{ .lastWebhookAt = stamp });
        _ = try self.writeStatus(.builds, build, changes, core.manager ++ "-webhook", null);
    }

    fn writeStatus(self: *const Client, resource: Resource, object: V, new_status: V, manager: S, expected: ?S) !V {
        const url = try j.fmt(self.a, "{s}/status", .{try resource.path(self.a, ns(object), name(object))});
        const patch = try j.from(self.a, .{
            .apiVersion = core.api_version,
            .kind = switch (resource) {
                .builds => @as(S, "Build"),
                .buildruns => "BuildRun",
                .clusterbuilders => "ClusterBuilder",
                else => return error.InvalidResource,
            },
            .metadata = .{
                .name = name(object),
                .uid = if (uid(object).len != 0) @as(?S, uid(object)) else null,
                .resourceVersion = expected,
            },
            .status = new_status,
        });
        return self.patchApply(url, manager, patch);
    }
};

test "resource paths keep API groups and namespace scopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/apis/builder.aigo.dev/v1alpha1/namespaces/dev/builds/api", try Resource.builds.path(a, "dev", "api"));
    try std.testing.expectEqualStrings("/api/v1/namespaces/team", try Resource.namespaces.path(a, "", "team"));
    try std.testing.expectEqualStrings("/apis/apps/v1/namespaces/ops/statefulsets", try Resource.statefulsets.collection(a, "ops"));
    try std.testing.expectError(error.InvalidResourceName, Resource.secrets.path(a, "tenant", "../another"));
}

test "versioned writes and deletes require the object read from the server" {
    const client = Client{ .a = std.testing.allocator, .io = std.testing.io, .server = "http://localhost" };
    try std.testing.expectError(error.MissingDeletePrecondition, client.delete(.jobs, "dev", j.obj()));
    try std.testing.expectError(error.MissingResourceVersion, client.replace(.configmaps, "ops", j.obj()));
    try std.testing.expectError(error.MissingResourceVersion, client.merge(.leases, "ops", j.obj()));
    try std.testing.expectError(error.MissingOwner, owner(std.testing.allocator, j.obj()));
}

test "a session reloads projected tokens and replaces the trust store on CA rotation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var session = Session{};
    defer session.deinit();
    const issued = try @import("tls/issue.zig").generate(a, t.io, "fixture", "test");
    const ca = try http.unbase64(a, j.str(issued, "ca.pem"));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ca", .data = ca });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "token", .data = "one\n" });
    const cfg = Config{
        .server = "https://localhost",
        .ca_file = try tmp.dir.realPathFileAlloc(t.io, "ca", a),
        .token_file = try tmp.dir.realPathFileAlloc(t.io, "token", a),
    };
    const first = try session.open(a, t.io, cfg);
    try t.expectEqualStrings("Bearer one", first.authorization.?);
    const roots = first.transport.?.ca_bundle.bytes.items.ptr;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "token", .data = "two" });
    const second = try session.open(a, t.io, cfg);
    try t.expectEqualStrings("Bearer two", second.authorization.?);
    try t.expect(roots == second.transport.?.ca_bundle.bytes.items.ptr);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ca", .data = "broken rotation" });
    try t.expectError(error.InvalidCertificate, session.open(a, t.io, cfg));
    try t.expect(session.transport == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "ca", .data = ca });
    const restored = try session.open(a, t.io, cfg);
    try t.expect(restored.transport.?.ca_bundle.map.count() > 0);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "token", .data = "\n" });
    try t.expectError(error.EmptyServiceAccountToken, session.open(a, t.io, cfg));
}

test "discovery pins only the first page and retries expired versions with a current list" {
    const t = std.testing;
    const fixture = @import("registry/fixture.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    const path = "/apis/" ++ core.api_version ++ "/buildruns?limit=100&fieldSelector=status.phase%21%3DFailed";
    const bounded = path ++ "&resourceVersion=v%2F1&resourceVersionMatch=NotOlderThan";
    const page = "{\"items\":[{}]}";
    var steps = [_]fixture.Step{
        .{ .target = bounded, .response = "{\"items\":[{}],\"metadata\":{\"continue\":\"next\"}}" },
        .{ .target = path ++ "&continue=next", .response = page },
        .{ .target = bounded, .status = .gone },
        .{ .target = path, .response = page },
        .{ .target = path, .response = page },
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    const fields = "status.phase!=Failed";
    try t.expectEqual(2, (try client.discover(.buildruns, fields, "v/1")).len);
    try t.expectEqual(1, (try client.discover(.buildruns, fields, "v/1")).len);
    try t.expectEqual(1, (try client.discover(.buildruns, fields, "0")).len);
    try serving.await(t.io);
}
