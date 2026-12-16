const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const A = j.A;
const S = j.S;
const V = j.V;

pub const manifest_type = "application/vnd.oci.image.manifest.v1+json";
pub const image_accept = manifest_type ++ ", application/vnd.oci.image.index.v1+json, " ++
    "application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json";
pub const empty_type = "application/vnd.oci.empty.v1+json";
pub const layer_type = "application/vnd.oci.image.layer.v1.tar+gzip";
pub const max_json = 4 << 20;
pub const max_layer = 256 << 20;
pub const max_unpacked = 1 << 30;
const max_ports = 32;

pub const Descriptor = struct {
    mediaType: S,
    digest: S,
    size: usize,

    pub fn init(a: A, media_type: S, bytes: S) !Descriptor {
        return .{ .mediaType = media_type, .digest = try core.sha256(a, bytes), .size = bytes.len };
    }

    fn parse(value: V) !Descriptor {
        const media_type = j.get(value, "mediaType");
        const size = j.int(j.get(value, "size"), -1);
        if (media_type != .string or size < 0) return error.InvalidDescriptor;
        return .{
            .mediaType = media_type.string,
            .digest = try digestOf(value),
            .size = std.math.cast(usize, size) orelse return error.InvalidDescriptor,
        };
    }
};

pub fn digestOf(value: V) !S {
    const digest = j.str(value, "digest");
    if (!core.isDigest(digest)) return error.InvalidDigest;
    return digest;
}

pub fn encodePlan(a: A, config: Descriptor, layer: Descriptor) !S {
    return j.encode(a, .{
        .schemaVersion = 2,
        .mediaType = manifest_type,
        .artifactType = core.plan_type,
        .config = config,
        .layers = [1]Descriptor{layer},
    });
}

pub fn verifiedJson(a: A, bytes: S, digest: S) !V {
    if (bytes.len > max_json) return error.JsonTooLarge;
    if (!j.eq(try core.sha256(a, bytes), digest)) return error.DigestMismatch;
    const value = try j.parse(a, bytes);
    if (value != .object) return error.InvalidRegistryDocument;
    return value;
}

pub fn artifactLayer(value: V, artifact_type: S) !Descriptor {
    if (j.int(j.get(value, "schemaVersion"), 0) != 2 or
        !j.eq(j.str(value, "mediaType"), manifest_type)) return error.InvalidManifest;
    const config = try Descriptor.parse(j.get(value, "config"));
    const explicit_type = j.get(value, "artifactType");
    const found = if (explicit_type == .null) config.mediaType else j.text(explicit_type);
    if (!j.eq(found, artifact_type)) return error.ArtifactTypeMismatch;
    const layers = j.items(j.get(value, "layers"));
    if (layers.len != 1) return error.ExpectedSingleLayer;
    const layer = try Descriptor.parse(layers[0]);
    if (!j.eq(layer.mediaType, layer_type)) return error.InvalidLayerType;
    if (layer.size > max_layer) return error.LayerTooLarge;
    return layer;
}

pub fn firstImage(index: V) !S {
    for (j.items(j.get(index, "manifests"))) |entry| {
        const platform = j.get(entry, "platform");
        if (platform == .object and !j.eq(j.str(platform, "os"), "unknown"))
            return digestOf(entry);
    }
    return error.NoImage;
}

fn isPortKey(key: S) bool {
    const pair = std.mem.cutScalar(u8, key, '/') orelse return false;
    if (pair[1].len == 0 or pair[1].len > 8) return false;
    for (pair[1]) |c| if (!std.ascii.isLower(c)) return false;
    var parts = std.mem.splitScalar(u8, pair[0], '-');
    var count: usize = 0;
    while (parts.next()) |n| {
        count += 1;
        if (count > 2 or n.len == 0 or n.len > 5) return false;
        for (n) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn before(_: void, lhs: S, rhs: S) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

pub fn exposedPorts(a: A, image: V) ![]const S {
    const config = j.get(image, "config");
    if (config == .null) return &.{};
    if (config != .object) return error.InvalidImageConfig;
    const ports = j.get(config, "ExposedPorts");
    if (ports == .null) return &.{};
    if (ports != .object) return error.InvalidImageConfig;
    var result: std.ArrayList(S) = .empty;
    for (ports.object.keys()) |key| {
        if (isPortKey(key)) try result.append(a, key);
    }
    std.mem.sort(S, result.items, {}, before);
    return result.items[0..@min(result.items.len, max_ports)];
}

test "artifact manifest pins exact bytes, type, one compressed layer and size" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try Descriptor.init(a, empty_type, "{}");
    const layer = try Descriptor.init(a, layer_type, "foo");
    const wire = try encodePlan(a, config, layer);
    try t.expectError(error.DigestMismatch, verifiedJson(a, wire, layer.digest));
    var value = try verifiedJson(a, wire, try core.sha256(a, wire));
    try t.expectEqualStrings(layer.digest, (try artifactLayer(value, core.plan_type)).digest);
    try t.expectError(error.ArtifactTypeMismatch, artifactLayer(value, core.source_type));
    try j.set(a, &value, "artifactType", core.source_type);
    try t.expectError(error.ArtifactTypeMismatch, artifactLayer(value, core.plan_type));
    try j.put(a, &value, "artifactType", .null);
    var legacy = config;
    legacy.mediaType = core.source_type;
    try j.set(a, &value, "config", legacy);
    try t.expectEqual(3, (try artifactLayer(value, core.source_type)).size);

    var bad = layer;
    bad.size = max_layer + 1;
    try j.set(a, &value, "layers", .{bad});
    try t.expectError(error.LayerTooLarge, artifactLayer(value, core.source_type));
    bad.mediaType = "application/vnd.oci.image.layer.v1.tar";
    try j.set(a, &value, "layers", .{bad});
    try t.expectError(error.InvalidLayerType, artifactLayer(value, core.source_type));
    bad.digest = "sha256:invalid";
    try j.set(a, &value, "layers", .{bad});
    try t.expectError(error.InvalidDigest, artifactLayer(value, core.source_type));
    try j.set(a, &value, "layers", .{ layer, layer });
    try t.expectError(error.ExpectedSingleLayer, artifactLayer(value, core.source_type));
    try j.put(a, &value, "layers", j.arr(a));
    try t.expectError(error.ExpectedSingleLayer, artifactLayer(value, core.source_type));
    try j.set(a, &value, "schemaVersion", 1);
    try t.expectError(error.InvalidManifest, artifactLayer(value, core.source_type));
}

test "image index skips attestations and ports are filtered, sorted then capped" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const digest = try core.sha256(a, "image");
    const index = try j.from(a, .{ .manifests = .{
        .{ .digest = "missing" },
        .{ .digest = "ignored", .platform = .{ .os = "unknown" } },
        .{ .digest = digest, .platform = .{ .os = "linux" } },
    } });
    try t.expectEqualStrings(digest, try firstImage(index));
    try t.expectError(error.NoImage, firstImage(j.obj()));
    const image = try j.parse(a,
        \\{"config":{"ExposedPorts":{"53/udp":{},"8000-8010/tcp":{},"3000/tcp":{},"../x":{},"80":{}}}}
    );
    const ports = try exposedPorts(a, image);
    try t.expectEqual(3, ports.len);
    for (ports, [_]S{ "3000/tcp", "53/udp", "8000-8010/tcp" }) |actual, expected|
        try t.expectEqualStrings(expected, actual);
    for ([_]S{ "-1/tcp", "1-2-3/tcp", "0/TCP", "8080/", "123456/udp", "1/tcp/x", "1/abcdefghi" }) |key|
        try t.expect(!isPortKey(key));
    try t.expectEqual(0, (try exposedPorts(a, j.obj())).len);
    try t.expectEqual(0, (try exposedPorts(a, try j.parse(a, "{\"config\":{\"ExposedPorts\":null}}"))).len);
    var many = j.obj();
    for (0..50) |i| try j.put(a, &many, try j.fmt(a, "{d}/tcp", .{150 - i}), .null);
    const keys = try exposedPorts(a, try j.from(a, .{ .config = .{ .ExposedPorts = many } }));
    try t.expectEqual(max_ports, keys.len);
    try t.expectEqualStrings("101/tcp", keys[0]);
    try t.expectEqualStrings("132/tcp", keys[max_ports - 1]);
}
