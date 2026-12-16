const std = @import("std");
const j = @import("json.zig");
const core = @import("core.zig");
const Registry = @import("oci/registry.zig");
const manifest = @import("oci/manifest.zig");
const archive = @import("oci/archive.zig");
const packing = @import("oci/pack.zig");
const A = j.A;
const S = j.S;
const Io = std.Io;

pub const Options = Registry.Options;

fn stagingFile(io: Io, parent: Io.Dir) !Io.File {
    var random: [16]u8 = undefined;
    io.random(&random);
    const name = std.fmt.bytesToHex(random, .lower);
    const file = try parent.createFile(io, &name, .{
        .read = true,
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    errdefer file.close(io);
    try parent.deleteFile(io, &name);
    return file;
}

pub fn pull(a: A, io: Io, opts: Options, repository: S, digest: S, artifact_type: S, dir: S) !void {
    const plan = j.eq(artifact_type, core.plan_type);
    if (!plan and !j.eq(artifact_type, core.source_type)) return error.InvalidArtifactType;
    var client = try Registry.init(a, io, opts, repository, plan);
    defer client.deinit();
    const document = try client.fetchJson(digest, manifest.manifest_type);
    const layer = try manifest.artifactLayer(document, artifact_type);
    const parent = try Io.Dir.cwd().openDir(io, std.fs.path.dirname(dir) orelse ".", .{});
    defer parent.close(io);
    const file = try stagingFile(io, parent);
    defer file.close(io);
    try client.download(layer, file);
    var buffer: [128 << 10]u8 = undefined;
    var input = file.reader(io, &buffer);
    try archive.unpack(a, io, &input.interface, parent, std.fs.path.basename(dir), manifest.max_unpacked);
}

pub fn save(a: A, io: Io, opts: Options, repository: S, tag: S, dir: S) !S {
    try Registry.checkTag(tag);
    var client = try Registry.init(a, io, opts, repository, true);
    defer client.deinit();
    const root = try Io.Dir.cwd().openDir(io, dir, .{ .follow_symlinks = false, .iterate = true });
    defer root.close(io);
    var packed_plan = Io.Writer.Allocating.init(std.heap.smp_allocator);
    defer packed_plan.deinit();
    try packing.pack(a, io, root, &packed_plan.writer);
    return client.pushPlan(tag, packed_plan.written());
}

pub fn ports(a: A, io: Io, opts: Options, repository: S, digest: S) ![]const S {
    var client = try Registry.init(a, io, opts, repository, true);
    defer client.deinit();
    var image = try client.fetchJson(digest, manifest.image_accept);
    if (j.get(image, "config") == .null) {
        image = try client.fetchJson(try manifest.firstImage(image), manifest.image_accept);
    }
    const config = j.get(image, "config");
    if (config == .null) return error.NoConfig;
    const body = try client.fetchJson(try manifest.digestOf(config), null);
    return manifest.exposedPorts(a, body);
}

test "invalid references fail before registry access" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.InvalidDigest, ports(a, t.io, .{}, "example.test/name", "invalid"));
    try t.expectError(error.InvalidDigest, pull(a, t.io, .{}, "example.test/name", "invalid", core.source_type, "source"));
    try t.expectError(error.InvalidTag, save(a, t.io, .{}, "example.test/name", "../tag", "plan"));
}
test {
    _ = @import("oci/archive_tests.zig");
}

const fixture = @import("oci/fixture.zig");

test "plan save and restore negotiate scoped tokens and drop auth on storage redirects" {
    const t = std.testing;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const plan = try tmp.dir.createDirPathOpen(io, "plan", .{ .open_options = .{ .iterate = true } });
    defer plan.close(io);
    try plan.writeFile(io, .{ .sub_path = "info.json", .data = "{}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dir = try j.fmt(a, "{s}/plan", .{base});
    const restored = try j.fmt(a, "{s}/restored", .{base});
    var tar = Io.Writer.Allocating.init(a);
    try packing.pack(a, io, plan, &tar.writer);
    const empty = try manifest.Descriptor.init(a, manifest.empty_type, "{}");
    const layer = try manifest.Descriptor.init(a, manifest.layer_type, tar.written());
    const document = try manifest.encodePlan(a, empty, layer);
    const digest = try core.sha256(a, document);
    var registry = try fixture.listen();
    defer registry.deinit(io);
    var storage = try fixture.listen();
    defer storage.deinit(io);
    const host = try j.fmt(a, "127.0.0.1:{d}", .{registry.socket.address.getPort()});
    const repo = try j.fmt(a, "{s}/team/app", .{host});
    const opts: Options = .{ .plain_http = true, .docker_config = try j.fmt(a,
        \\{{"auths":{{"{s}":{{"auth":"dTpw"}}}}}}
    , .{host}) };
    const basic = "Basic dTpw";
    const bearer = "Bearer fixture";
    const challenge = [_]std.http.Header{.{ .name = "WWW-Authenticate", .value = try j.fmt(a,
        \\Bearer realm="http://{s}/token",service="test",scope="ignored"
    , .{host}) }};
    const upload = [_]std.http.Header{.{ .name = "Location", .value = "/upload?id=fixture" }};
    const redirect = [_]std.http.Header{.{ .name = "Location", .value = try j.fmt(a, "http://127.0.0.1:{d}/storage", .{storage.socket.address.getPort()}) }};
    const start = "/v2/team/app/blobs/uploads/";
    const get_manifest = try j.fmt(a, "/v2/team/app/manifests/{s}", .{digest});
    const get_layer = try j.fmt(a, "/v2/team/app/blobs/{s}", .{layer.digest});
    const put_empty = try j.fmt(a, "/upload?id=fixture&digest=sha256%3A{s}", .{empty.digest[7..]});
    const put_layer = try j.fmt(a, "/upload?id=fixture&digest=sha256%3A{s}", .{layer.digest[7..]});
    const steps = [_]fixture.Step{
        .{ .method = .POST, .target = start, .auth = basic, .status = .unauthorized, .headers = &challenge },
        .{ .target = "/token?scope=repository%3Ateam%2Fapp%3Apull%2Cpush&service=test", .auth = basic, .body = "{\"token\":\"fixture\"}" },
        .{ .method = .POST, .target = start, .auth = bearer, .status = .accepted, .headers = &upload },
        .{ .method = .PUT, .target = put_empty, .auth = bearer, .media = "application/octet-stream", .upload = "{}", .status = .created },
        .{ .method = .POST, .target = start, .auth = bearer, .status = .accepted, .headers = &upload },
        .{ .method = .PUT, .target = put_layer, .auth = bearer, .media = "application/octet-stream", .upload = tar.written(), .status = .created },
        .{ .method = .PUT, .target = "/v2/team/app/manifests/aigo-plan-1", .auth = bearer, .media = manifest.manifest_type, .upload = document, .status = .created },
        .{ .target = get_manifest, .auth = basic, .status = .unauthorized, .headers = &challenge },
        .{ .target = "/token?scope=repository%3Ateam%2Fapp%3Apull&service=test", .auth = basic, .body = "{\"access_token\":\"fixture\"}" },
        .{ .target = get_manifest, .auth = bearer, .body = document },
        .{ .target = get_layer, .auth = bearer, .status = .temporary_redirect, .headers = &redirect },
        .{ .target = "/storage", .storage = true, .body = tar.written() },
        .{ .method = .POST, .target = start, .auth = basic, .status = .accepted, .headers = &redirect },
    };
    var server = try io.concurrent(fixture.serve, .{ &registry, &storage, &steps });
    defer server.cancel(io) catch {};
    try t.expectEqualStrings(digest, try save(a, io, opts, repo, "aigo-plan-1", dir));
    try pull(a, io, opts, repo, digest, core.plan_type, restored);
    try t.expectEqualStrings("{}", try tmp.dir.readFileAlloc(io, "restored/info.json", a, .limited(20)));
    try t.expectError(error.ForeignUpload, save(a, io, opts, repo, "tag", dir));
    try server.await(io);
}

test "ports verifies each index, selected image and config before reporting" {
    const t = std.testing;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config =
        \\{"config":{"ExposedPorts":{"8080/tcp":{},"53/udp":{},"invalid":{}}}}
    ;
    const config_digest = try core.sha256(a, config);
    const image = try j.encode(a, .{ .config = .{ .digest = config_digest, .size = config.len } });
    const image_digest = try core.sha256(a, image);
    const index = try j.encode(a, .{ .manifests = .{
        .{ .digest = try core.sha256(a, "attestation"), .platform = .{ .os = "unknown" } },
        .{ .digest = image_digest, .platform = .{ .os = "linux" } },
    } });
    const digest = try core.sha256(a, index);
    const get_index = try j.fmt(a, "/v2/test/manifests/{s}", .{digest});
    const get_image = try j.fmt(a, "/v2/test/manifests/{s}", .{image_digest});
    const get_config = try j.fmt(a, "/v2/test/blobs/{s}", .{config_digest});
    const steps = [_]fixture.Step{
        .{ .target = get_index, .body = index },
        .{ .target = get_image, .body = image },
        .{ .target = get_config, .body = config },
        .{ .target = get_image, .body = image },
        .{ .target = get_config, .body = "{}" },
        .{ .target = get_index, .body = index },
        .{ .target = get_image, .body = "{}" },
        .{ .target = get_index, .body = "{}" },
    };
    var registry = try fixture.listen();
    defer registry.deinit(io);
    const repo = try j.fmt(a, "127.0.0.1:{d}/test", .{registry.socket.address.getPort()});
    var server = try io.concurrent(fixture.serve, .{ &registry, null, &steps });
    defer server.cancel(io) catch {};
    const opts: Options = .{ .plain_http = true };
    const results = try ports(a, io, opts, repo, digest);
    try t.expectEqual(2, results.len);
    try t.expectEqualStrings("53/udp", results[0]);
    try t.expectEqualStrings("8080/tcp", results[1]);
    try t.expectError(error.DigestMismatch, ports(a, io, opts, repo, image_digest));
    try t.expectError(error.DigestMismatch, ports(a, io, opts, repo, digest));
    try t.expectError(error.DigestMismatch, ports(a, io, opts, repo, digest));
    try server.await(io);
}

test "archive pull never extracts unverified bytes or leaves a staging file" {
    const t = std.testing;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try j.fmt(a, "{s}/src", .{try tmp.dir.realPathFileAlloc(io, ".", a)});
    const layer = try manifest.Descriptor.init(a, manifest.layer_type, "blob");
    const document = try j.encode(a, .{
        .schemaVersion = 2,
        .mediaType = manifest.manifest_type,
        .artifactType = core.source_type,
        .config = try manifest.Descriptor.init(a, manifest.empty_type, "{}"),
        .layers = .{layer},
    });
    const digest = try core.sha256(a, document);
    const get_manifest = try j.fmt(a, "/v2/test/manifests/{s}", .{digest});
    const get_blob = try j.fmt(a, "/v2/test/blobs/{s}", .{layer.digest});
    const steps = [_]fixture.Step{
        .{ .target = get_manifest, .body = document },
        .{ .target = get_blob, .body = "BLOB" },
        .{ .target = get_manifest, .body = document },
        .{ .target = get_blob, .body = "blo" },
        .{ .target = get_manifest, .body = document },
        .{ .target = get_blob, .body = "blob+" },
    };
    var registry = try fixture.listen();
    defer registry.deinit(io);
    const repo = try j.fmt(a, "127.0.0.1:{d}/test", .{registry.socket.address.getPort()});
    var server = try io.concurrent(fixture.serve, .{ &registry, null, &steps });
    defer server.cancel(io) catch {};
    for ([_]anyerror{ error.LayerDigestMismatch, error.LayerSizeMismatch, error.StreamTooLong }) |expected|
        try t.expectError(expected, pull(a, io, .{ .plain_http = true }, repo, digest, core.source_type, dir));
    try server.await(io);
    var iter = tmp.dir.iterate();
    try t.expect(try iter.next(io) == null);
}
