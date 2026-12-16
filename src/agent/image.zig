const std = @import("std");
const j = @import("../json.zig");
const S = j.S;
const A = j.A;
const V = j.V;
const Io = std.Io;
const t = std.testing;

const max_blob = 1 << 20;
const max_kept = 8 << 20;
const max_depth = 4;
const Blobs = std.StringHashMapUnmanaged(S);

fn parse(a: A, blobs: Blobs, name: S) !V {
    const data = blobs.get(name) orelse return error.MissingImageBlob;
    return j.parse(a, data);
}

fn configUser(a: A, blobs: Blobs) !S {
    var index = try parse(a, blobs, "index.json");
    for (0..max_depth) |_| {
        const manifests = j.items(j.get(index, "manifests"));
        if (manifests.len == 0) return error.MissingManifest;
        const kind = j.str(manifests[0], "mediaType");
        const digest = j.str(manifests[0], "digest");
        if (j.eq(kind, "application/vnd.oci.image.index.v1+json") or
            j.eq(kind, "application/vnd.docker.distribution.manifest.list.v2+json"))
        {
            index = try parse(a, blobs, digest);
        } else if (j.eq(kind, "application/vnd.oci.image.manifest.v1+json") or
            j.eq(kind, "application/vnd.docker.distribution.manifest.v2+json"))
        {
            const manifest = try parse(a, blobs, digest);
            const descriptor = j.get(manifest, "config");
            if (j.get(descriptor, "mediaType") != .string) return error.MissingConfig;
            const image = try parse(a, blobs, j.str(descriptor, "digest"));
            const field = j.path(image, "config.User");
            if (field != .null and field != .string) return error.InvalidImageUser;
            return j.text(field);
        } else return error.UnknownManifestType;
    }
    return error.ImageIndexTooDeep;
}

fn user(a: A, reader: *Io.Reader) !S {
    var names: [4096]u8 = undefined;
    var links: [4096]u8 = undefined;
    var tar = std.tar.Iterator.init(reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    var blobs: Blobs = .empty;
    var kept: usize = 0;
    while (try tar.next()) |entry| {
        if (entry.kind != .file or entry.size == 0 or entry.size > max_blob or kept + entry.size > max_kept) continue;
        const hex = std.mem.cutPrefix(u8, entry.name, "blobs/sha256/");
        if (hex == null and !j.eq(entry.name, "index.json")) continue;
        if (try reader.peekByte() != '{') continue;
        const name = if (hex) |h| try j.fmt(a, "sha256:{s}", .{h}) else "index.json";
        const data = try a.alloc(u8, @intCast(entry.size));
        var writer = Io.Writer.fixed(data);
        try tar.streamRemaining(entry, &writer);
        if (blobs.contains(name)) return error.DuplicateImageBlob;
        try blobs.put(a, name, data);
        kept += data.len;
    }
    return configUser(a, blobs);
}

fn problem(a: A, name: S) !?S {
    const uid = if (std.mem.cutScalar(u8, name, ':')) |parts| parts[0] else name;
    const max_uid = std.math.maxInt(i32);
    const why: S = blk: {
        if (uid.len == 0) break :blk "the image sets no user, so it runs as root";
        for (uid) |c| if (!std.ascii.isDigit(c)) break :blk try j.fmt(a, "the image runs as `{s}`, a user name: Kubernetes accepts only a numeric UID", .{name});
        const number = std.fmt.parseUnsigned(u64, uid, 10) catch std.math.maxInt(u64);
        if (number == 0) break :blk "the image runs as root (UID 0)";
        if (number <= max_uid) return null;
        break :blk try j.fmt(a, "the image runs as UID {s}, which is not in 1 to {d}", .{ uid, max_uid });
    };
    return try j.fmt(a, "{s}. The service runs with `runAsNonRoot` and would not start. End the final stage with `USER <uid>`, a numeric UID other than 0 such as `USER 1000`, and give that user the files and ports it needs, or use a base image that runs as a numeric non-root UID.", .{why});
}

pub fn inspect(a: A, io: Io, file: Io.File) anyerror!?S {
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const result = user(a, &reader.interface);
    // Keep the pipe moving even after a malformed archive, until EOF or cancellation.
    if (reader.err == null) _ = try reader.interface.discardRemaining();
    return problem(a, try result);
}

test "numeric image user is mandatory within kubelet range" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]S{ "", "0", "0:0", "00", "root", "nginx", "+1000", "-1", "1_0", "2147483648", "999999999999999999999999" }) |name| {
        try t.expect(try problem(arena.allocator(), name) != null);
    }
    for ([_]S{ "1", "1000:0", "101:101", "65532:nonroot", "2147483647" }) |name| {
        try t.expect(try problem(arena.allocator(), name) == null);
    }
}

test "follows nested OCI layouts and skips layer data" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var writer = Io.Writer.Allocating.init(a);
    var tar = std.tar.Writer{ .underlying_writer = &writer.writer };
    try tar.writeFileBytes("blobs/sha256/layer", "\x1f\x8b", .{});
    try tar.writeFileBytes("blobs/sha256/c", try j.encode(a, .{ .config = .{ .User = "1000:1000" } }), .{});
    try tar.writeFileBytes("blobs/sha256/b", try j.encode(a, .{ .config = .{ .digest = "sha256:c", .mediaType = "application/vnd.oci.image.config.v1+json" } }), .{});
    try tar.writeFileBytes("blobs/sha256/a", try j.encode(a, .{ .manifests = .{.{ .digest = "sha256:b", .mediaType = "application/vnd.oci.image.manifest.v1+json" }} }), .{});
    const index = try j.encode(a, .{ .manifests = .{.{ .digest = "sha256:a", .mediaType = "application/vnd.oci.image.index.v1+json" }} });
    try tar.writeFileBytes("index.json", index, .{});
    try tar.finishPedantically();
    var reader = Io.Reader.fixed(writer.written());
    try t.expectEqualStrings("1000:1000", try user(a, &reader));
    var blobs: Blobs = .empty;
    try t.expectError(error.MissingImageBlob, configUser(a, blobs));
    try blobs.put(a, "index.json", index);
    try blobs.put(a, "sha256:a", index);
    try t.expectError(error.ImageIndexTooDeep, configUser(a, blobs));
}
