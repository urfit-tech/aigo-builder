const std = @import("std");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const core = @import("../core.zig");
const http = @import("../http.zig");
const docker = @import("docker.zig");
const jwt = @import("jwt.zig");
const decide = @import("../decide.zig");
const A = j.A;
const S = j.S;
const V = j.V;

pub fn request(build: V) ?S {
    if (j.path(build, "spec.source.archive") != .object) return null;
    const id = kube.annotation(build, core.group ++ "/upload-token-request");
    if (id.len == 0 or id.len > 63 or j.eq(id, j.text(j.path(build, "status.uploadToken.request")))) return null;
    return id;
}

pub fn pushConfig(client: *const kube.Client, build: V) !docker.Config {
    const ref = j.path(build, "spec.output.pushSecretRef");
    if (ref == .null) return docker.Config.empty();
    const name = j.str(ref, "name");
    if (name.len == 0) return error.NoPushSecret;
    const found = try client.get(.secrets, kube.ns(build), name);
    return docker.Config.fromSecret(client.a, found);
}

pub fn grants(a: A, build: V, owned: decide.Owned) ![]const jwt.Grant {
    var result: std.ArrayList(jwt.Grant) = .empty;
    if (owned.image) |image| try result.append(a, jwt.Grant.init(image, true, false));
    if (j.path(build, "spec.source.archive") == .object) try result.append(a, jwt.Grant.init(owned.source, false, false));
    return result.items;
}

fn secret(a: A, owner: V, name: S, config: S, token: ?S) !V {
    var labels = try j.from(a, .{ .@"app.kubernetes.io/managed-by" = core.manager });
    const label: S = if (token == null) core.group ++ "/buildrun" else core.group ++ "/build";
    try j.put(a, &labels, label, j.string(kube.name(owner)));
    return j.from(a, .{
        .apiVersion = "v1",
        .kind = "Secret",
        .type = docker.secret_type,
        .metadata = .{
            .name = name,
            .namespace = kube.ns(owner),
            .labels = labels,
            .ownerReferences = .{try kube.owner(a, owner)},
        },
        .data = .{
            .@".dockerconfigjson" = try http.base64(a, config),
            .token = if (token) |bearer| try http.base64(a, bearer) else @as(?S, null),
        },
    });
}

pub fn installRun(client: *const kube.Client, run: V, config: S) !S {
    const namespace = kube.ns(run);
    const name = try j.fmt(client.a, "{s}-registry", .{kube.name(run)});
    const wanted = try secret(client.a, run, name, config, null);
    _ = client.create(.secrets, namespace, wanted) catch |err| switch (err) {
        error.Conflict => blk: {
            const found = try client.get(.secrets, namespace, name);
            if (found == .null) return error.Conflict;
            if (!kube.controlledBy(found, kube.uid(run)) or !j.eq(kube.label(found, core.group ++ "/buildrun"), kube.name(run)) or
                !j.eq(j.str(found, "type"), docker.secret_type)) return error.RegistrySecretForeign;
            break :blk found;
        },
        else => return err,
    };
    return name;
}

pub fn installUpload(client: *const kube.Client, build: V, host: S, token: S) !S {
    const a = client.a;
    const namespace = kube.ns(build);
    const name = try j.fmt(a, "{s}-upload", .{kube.name(build)});
    const config = try docker.Config.empty().withToken(a, host, token);
    const wanted = try secret(a, build, name, config, token);
    const found = try client.get(.secrets, namespace, name);
    if (found == .null) {
        _ = try client.create(.secrets, namespace, wanted);
    } else {
        if (!j.eq(kube.label(found, core.group ++ "/build"), kube.name(build))) return error.UploadSecretForeign;
        _ = try client.merge(.secrets, namespace, try j.from(a, .{
            .metadata = .{ .name = name, .resourceVersion = kube.version(found) },
            .data = j.get(wanted, "data"),
        }));
    }
    return name;
}

test "upload Secret carries only the Docker config and bare token, run Secret only the config" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const build = try j.from(a, .{
        .apiVersion = core.api_version,
        .kind = "Build",
        .metadata = .{ .name = "api", .namespace = "team", .uid = "build-uid" },
    });
    const uploaded = try secret(a, build, "api-upload", "{}", "token");
    try t.expectEqualStrings("team", kube.ns(uploaded));
    try t.expectEqualStrings("api", kube.label(uploaded, core.group ++ "/build"));
    try t.expect(kube.controlledBy(uploaded, "build-uid"));
    try t.expectEqual(2, j.get(uploaded, "data").object.count());
    try t.expectEqualStrings("token", try kube.data(a, uploaded, "token"));
    const run = try j.from(a, .{
        .apiVersion = core.api_version,
        .kind = "BuildRun",
        .metadata = .{ .name = "api-1", .namespace = "team", .uid = "run-uid" },
    });
    const installed = try secret(a, run, "api-1-registry", "{}", null);
    try t.expectEqualStrings("api-1", kube.label(installed, core.group ++ "/buildrun"));
    try t.expect(kube.controlledBy(installed, "run-uid"));
    try t.expectEqual(1, j.get(installed, "data").object.count());
    try t.expectEqualStrings("{}", try kube.data(a, installed, docker.file));
}

test "upload renewal checks the Build label and preserves the read resource version" {
    const t = std.testing;
    const fixture = @import("fixture.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    const build = try fixture.build(a, "renew");
    const target = fixture.secrets ++ "/api-upload";
    var steps = [_]fixture.Step{
        .{ .target = target, .response = "{\"metadata\":{\"labels\":{\"builder.aigo.dev/build\":\"other\"}}}" },
        .{ .target = target, .response = "{\"metadata\":{\"resourceVersion\":\"7\",\"labels\":{\"builder.aigo.dev/build\":\"api\"}}}" },
        .{ .method = .PATCH, .target = target },
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    try t.expectError(error.UploadSecretForeign, installUpload(&client, build, "host", "fixture"));
    try t.expectEqualStrings("api-upload", try installUpload(&client, build, "host", "renewed"));
    try serving.await(t.io);
    try t.expectEqualStrings("7", kube.version(steps[2].body));
    try t.expectEqualStrings("renewed", try kube.data(a, steps[2].body, "token"));
}
