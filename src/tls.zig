const std = @import("std");
const j = @import("json.zig");
const core = @import("core.zig");
const kube = @import("kube.zig");
const buildkitd = @import("buildkitd.zig");
const issue = @import("tls/issue.zig");
const A = j.A;
const V = j.V;
const S = j.S;

fn clientData(a: A, secret: V) !V {
    const data = j.get(secret, "data");
    for ([_]S{ "ca.pem", "cert.pem", "key.pem", "client-cert.pem", "client-key.pem" }) |key| {
        const decoded = kube.data(a, secret, key) catch return error.InvalidTlsSecret;
        if (decoded.len == 0 or !std.unicode.utf8ValidateSlice(decoded)) return error.InvalidTlsSecret;
    }
    return j.from(a, .{
        .@"ca.pem" = j.str(data, "ca.pem"),
        .@"cert.pem" = j.str(data, "client-cert.pem"),
        .@"key.pem" = j.str(data, "client-key.pem"),
    });
}

fn needsOwner(secret: V, tenant: S, tenant_uid: S) !bool {
    const meta = j.get(secret, "metadata");
    if (buildkitd.ofDeletedNamespace(meta, tenant_uid) or j.get(meta, "deletionTimestamp") != .null)
        return error.NamespaceGone;
    const refs = j.items(j.get(meta, "ownerReferences"));
    for (refs) |ref| {
        if (j.eq(j.str(ref, "kind"), "Namespace") and j.eq(j.str(ref, "apiVersion"), "v1") and
            j.eq(j.str(ref, "uid"), tenant_uid) and j.eq(j.str(ref, "name"), tenant)) return false;
    }
    if (refs.len != 0 or !j.eq(kube.label(secret, "app.kubernetes.io/managed-by"), core.manager) or
        !j.eq(kube.label(secret, core.group ++ "/namespace"), tenant)) return error.ForeignTlsSecret;
    return true;
}

/// A single create decides which CA both sides use, even when several runs start at once.
pub fn ensure(client: *const kube.Client, daemon_namespace: S, tenant: S, tenant_uid: S) !V {
    if (tenant_uid.len == 0 or tenant.len == 0 or daemon_namespace.len == 0) return error.MissingOwner;
    const a = client.a;
    const name = try buildkitd.tlsSecret(a, tenant);
    const owner = try buildkitd.owner(a, tenant, tenant_uid);
    var secret = try client.get(.secrets, daemon_namespace, name);
    if (secret == .null) {
        const wanted = try j.from(a, .{
            .apiVersion = "v1",
            .kind = "Secret",
            .metadata = .{
                .name = name,
                .namespace = daemon_namespace,
                .labels = .{
                    .@"app.kubernetes.io/managed-by" = core.manager,
                    .@"builder.aigo.dev/namespace" = tenant,
                },
                .ownerReferences = .{owner},
            },
            .data = try issue.generate(a, client.io, try core.daemonName(a, tenant), daemon_namespace),
        });
        secret = client.create(.secrets, daemon_namespace, wanted) catch |err| switch (err) {
            error.Conflict => try client.get(.secrets, daemon_namespace, name),
            else => return err,
        };
        if (secret == .null) return error.Conflict;
    }
    if (try needsOwner(secret, tenant, tenant_uid)) {
        _ = try clientData(a, secret);
        secret = try client.merge(.secrets, daemon_namespace, try j.from(a, .{
            .metadata = .{
                .name = name,
                .resourceVersion = kube.version(secret),
                .ownerReferences = .{owner},
            },
        }));
        if (try needsOwner(secret, tenant, tenant_uid)) return error.ForeignTlsSecret;
    }
    return clientData(a, secret);
}

fn runSecret(a: A, run: V, data: V) !V {
    if (kube.ns(run).len == 0) return error.MissingOwner;
    var selected = j.obj();
    for ([_]S{ "ca.pem", "cert.pem", "key.pem" }) |key| {
        const encoded = j.str(data, key);
        if (encoded.len == 0) return error.InvalidTlsSecret;
        try j.put(a, &selected, key, j.string(encoded));
    }
    return j.from(a, .{
        .apiVersion = "v1",
        .kind = "Secret",
        .metadata = .{
            .name = try j.fmt(a, "{s}-buildkit-client", .{kube.name(run)}),
            .namespace = kube.ns(run),
            .labels = .{ .@"app.kubernetes.io/managed-by" = core.manager },
            .ownerReferences = .{try kube.owner(a, run)},
        },
        .data = selected,
    });
}

pub fn install(client: *const kube.Client, run: V, client_data: V) !S {
    const secret = try runSecret(client.a, run, client_data);
    _ = try client.apply(.secrets, kube.ns(run), secret);
    return kube.name(secret);
}

test "client projection and run ownership exclude daemon keys" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secret = try j.from(a, .{ .data = .{
        .@"ca.pem" = "Y2E=",
        .@"cert.pem" = "YQ==",
        .@"key.pem" = "Yg==",
        .@"client-cert.pem" = "Yw==",
        .@"client-key.pem" = "ZA==",
    } });
    var data = try clientData(a, secret);
    try t.expectEqual(3, data.object.count());
    try t.expectEqualStrings("Yw==", j.str(data, "cert.pem"));
    try t.expectEqualStrings("ZA==", j.str(data, "key.pem"));
    try t.expectError(error.InvalidTlsSecret, clientData(a, .null));
    const run = try j.from(a, .{
        .apiVersion = core.api_version,
        .kind = "BuildRun",
        .metadata = .{ .name = "api-1", .namespace = "team", .uid = "run-uid" },
    });
    try j.put(a, &data, "extra", j.string("ignored"));
    const installed = try runSecret(a, run, data);
    try t.expectEqualStrings("api-1-buildkit-client", kube.name(installed));
    try t.expectEqualStrings("team", kube.ns(installed));
    try t.expect(kube.controlledBy(installed, "run-uid"));
    try t.expectEqual(3, j.get(installed, "data").object.count());
}

test "reused namespace names cannot inherit the deleted namespace CA" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secret = try j.from(a, .{ .metadata = .{
        .ownerReferences = .{try buildkitd.owner(a, "team", "old")},
    } });
    try t.expectError(error.NamespaceGone, needsOwner(secret, "team", "new"));
    try t.expectError(error.ForeignTlsSecret, needsOwner(secret, "other", "old"));
    try t.expect(!try needsOwner(secret, "team", "old"));
    const legacy = try j.from(a, .{ .metadata = .{ .labels = .{
        .@"app.kubernetes.io/managed-by" = core.manager,
        .@"builder.aigo.dev/namespace" = "team",
    } } });
    try t.expect(try needsOwner(legacy, "team", "old"));
    try t.expectError(error.ForeignTlsSecret, needsOwner(legacy, "other", "new"));
}

test {
    _ = issue;
    std.testing.refAllDecls(@This());
}

test "a create conflict installs the winning client pair and rechecks namespace ownership" {
    const t = std.testing;
    const fixture = @import("registry/fixture.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    const data = try issue.generate(a, t.io, "buildkitd-team", "system");
    const winner = try j.from(a, .{
        .metadata = .{
            .name = "buildkitd-team-tls",
            .namespace = "system",
            .ownerReferences = .{try buildkitd.owner(a, "team", "uid")},
        },
        .data = data,
    });
    const collection = "/api/v1/namespaces/system/secrets";
    const path = collection ++ "/buildkitd-team-tls";
    const existing = fixture.Step{ .target = path, .response = try j.encode(a, winner) };
    var steps = [_]fixture.Step{
        .{ .target = path, .status = .not_found },
        .{ .method = .POST, .target = collection, .status = .conflict },
        existing,
        .{ .method = .PATCH, .target = fixture.secrets ++ "/api-1-buildkit-client?fieldManager=aigo-builder&force=true" },
        existing,
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    const selected = try ensure(&client, "system", "team", "uid");
    try t.expect(j.equal(selected, try clientData(a, winner)));
    const installed = try install(&client, try fixture.run(a, "team"), selected);
    try t.expectEqualStrings("api-1-buildkit-client", installed);
    try t.expectError(error.NamespaceGone, ensure(&client, "system", "team", "new"));
    try serving.await(t.io);
    const attempted = steps[1].body;
    try t.expectEqual(5, j.get(attempted, "data").object.count());
    try t.expect(!j.eq(j.str(j.get(attempted, "data"), "ca.pem"), j.str(data, "ca.pem")));
    try t.expect(j.equal(j.get(steps[3].body, "data"), selected));
    try t.expect(kube.controlledBy(steps[3].body, "run-uid"));
}
