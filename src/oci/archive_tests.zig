const std = @import("std");
const j = @import("../json.zig");
const archive = @import("archive.zig");
const packing = @import("pack.zig");
const t = std.testing;
const io = t.io;
const Io = std.Io;
const A = j.A;
const S = j.S;
const flate = std.compress.flate;

const Entry = struct {
    name: S,
    kind: u8 = '0',
    link: S = "",
    data: S = "",
    mode: u32 = 0o644,
};

fn rawTar(a: A, entries: []const Entry) ![]u8 {
    var out = Io.Writer.Allocating.init(a);
    const w = &out.writer;
    for (entries) |entry| {
        var header: std.tar.Writer.Header = .{};
        try header.setPath("", entry.name);
        try header.setLinkname(entry.link);
        try header.setSize(entry.data.len);
        try header.setMode(entry.mode);
        var bytes: [512]u8 = std.mem.asBytes(&header).*;
        bytes[156] = entry.kind;
        @memset(bytes[148..156], ' ');
        var checksum: usize = 0;
        for (bytes) |c| checksum += c;
        _ = try std.fmt.bufPrint(bytes[148..156], "{o:0>6}\x00 ", .{checksum});
        try w.writeAll(&bytes);
        try w.writeAll(entry.data);
        try w.splatByteAll(0, (512 - entry.data.len % 512) % 512);
    }
    try w.splatByteAll(0, 1024);
    return out.written();
}

fn compress(a: A, raw: S) ![]u8 {
    var out = try Io.Writer.Allocating.initCapacity(a, 1024);
    var window: [flate.max_window_len]u8 = undefined;
    var gzip = try flate.Compress.init(&out.writer, &window, .gzip, .fastest);
    try gzip.writer.writeAll(raw);
    try gzip.finish();
    return out.written();
}

fn extract(a: A, dir: Io.Dir, name: S, bytes: S, limit: usize) !void {
    var input = Io.Reader.fixed(bytes);
    try archive.unpack(a, io, &input, dir, name, limit);
}

test "deterministic plans restore executable, long filenames and links without following them" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const plan = try tmp.dir.createDirPathOpen(io, "plan", .{ .open_options = .{ .iterate = true } });
    defer plan.close(io);
    try plan.createDir(io, "sub", .default_dir);
    try plan.writeFile(io, .{ .sub_path = "info.json", .data = "{}" });
    const long: [128]u8 = @splat('p');
    const payload = try a.alloc(u8, 150000);
    for (payload, 0..) |*b, i| b.* = @truncate(i);
    try plan.writeFile(io, .{ .sub_path = "sub/" ++ long, .data = payload, .flags = .{ .permissions = .fromMode(0o755) } });
    try plan.symLink(io, "../info.json", "sub/info", .{});
    try plan.symLink(io, "sub/" ++ long, "run", .{});
    var first = Io.Writer.Allocating.init(a);
    var second = Io.Writer.Allocating.init(a);
    try packing.pack(a, io, plan, &first.writer);
    try packing.pack(a, io, plan, &second.writer);
    try t.expectEqualSlices(u8, first.written(), second.written());
    try extract(a, tmp.dir, "out", first.written(), 1 << 20);
    try t.expectEqualStrings("{}", try tmp.dir.readFileAlloc(io, "out/sub/info", a, .limited(100)));
    try t.expectEqualSlices(u8, payload, try tmp.dir.readFileAlloc(io, "out/run", a, .limited(200000)));
    const mode = (try tmp.dir.statFile(io, "out/run", .{})).permissions.toMode();
    try t.expect(mode & 0o111 != 0);
    try t.expectEqual(.sym_link, (try tmp.dir.statFile(io, "out/run", .{ .follow_symlinks = false })).kind);
    try t.expectError(error.PathAlreadyExists, extract(a, tmp.dir, "out", first.written(), 1 << 20));
}

test "concatenated gzip members preserve hard links, strip special modes and skip devices" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const raw = try rawTar(a, &.{
        .{ .name = "./", .kind = '5' },
        .{ .name = "./a/b", .data = "abc", .mode = 0o7777 },
        .{ .name = "copy", .kind = '1', .link = "a/./b" },
        .{ .name = "another", .kind = '1', .link = "copy" },
        .{ .name = "pipe", .kind = '6' },
        .{ .name = "dev", .kind = '3' },
        .{ .name = "contiguous", .kind = '7', .data = "hello" },
        .{ .name = "later", .kind = '2', .link = "copy" },
        .{ .name = "later", .data = "replacement" },
    });
    const gz = try std.mem.concat(a, u8, &.{ try compress(a, raw[0..275]), try compress(a, raw[275..]) });
    try extract(a, tmp.dir, "out", gz, raw.len);
    const original = try tmp.dir.statFile(io, "out/a/b", .{});
    try t.expectEqual(original.inode, (try tmp.dir.statFile(io, "out/another", .{})).inode);
    try t.expect(original.permissions.toMode() & 0o7022 == 0);
    try t.expectEqualStrings("abc", try tmp.dir.readFileAlloc(io, "out/copy", a, .limited(20)));
    try t.expectEqualStrings("hello", try tmp.dir.readFileAlloc(io, "out/contiguous", a, .limited(20)));
    try t.expectEqualStrings("replacement", try tmp.dir.readFileAlloc(io, "out/later", a, .limited(20)));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/pipe", .{}));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/dev", .{}));
    try t.expectError(error.UnpackLimitExceeded, extract(a, tmp.dir, "short", gz, raw.len - 1));
}

test "archive rejects traversal, writes through links, directory replacement and invalid hard links" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = Entry{ .name = "f", .data = "data" };
    const link = Entry{ .name = "f", .kind = '2', .link = "." };
    const hard = Entry{ .name = "h", .kind = '1', .link = "f" };
    const child = Entry{ .name = "f/x", .data = "x" };
    const cases = [_]struct { entries: []const Entry, failure: anyerror }{
        .{ .entries = &.{.{ .name = "/invalid" }}, .failure = error.ArchivePathOutside },
        .{ .entries = &.{.{ .name = "a/../../outside" }}, .failure = error.ArchivePathOutside },
        .{ .entries = &.{.{ .name = "a/l", .kind = '2', .link = "../../outside" }}, .failure = error.LinkOutside },
        .{ .entries = &.{.{ .name = "l", .kind = '2', .link = "/invalid" }}, .failure = error.LinkOutside },
        .{ .entries = &.{ link, child }, .failure = error.ArchiveParentNotDirectory },
        .{ .entries = &.{.{ .name = "h", .kind = '1', .link = "../outside" }}, .failure = error.ArchivePathOutside },
        .{ .entries = &.{ link, hard }, .failure = error.InvalidHardLink },
        .{ .entries = &.{ hard, file }, .failure = error.InvalidHardLink },
        .{ .entries = &.{ file, link, hard }, .failure = error.InvalidHardLink },
        .{ .entries = &.{ child, link }, .failure = error.ReplacesDirectory },
        .{ .entries = &.{ child, file }, .failure = error.ReplacesDirectory },
        .{ .entries = &.{.{ .name = ".", .data = "x" }}, .failure = error.MissingEntryName },
        .{ .entries = &.{ .{ .name = "meta", .kind = 'L', .data = "../outside\x00" }, file }, .failure = error.ArchivePathOutside },
        .{ .entries = &.{ .{ .name = "meta", .kind = 'x', .data = "19 path=../outside\n" }, file }, .failure = error.ArchivePathOutside },
        .{ .entries = &.{ .{ .name = "meta", .kind = 'x', .data = "0 path=x\n" }, file }, .failure = error.InvalidPaxRecord },
    };
    for (cases, 0..) |case, i| {
        const name = try j.fmt(a, "case-{d}", .{i});
        const gz = try compress(a, try rawTar(a, case.entries));
        try t.expectError(case.failure, extract(a, tmp.dir, name, gz, 1 << 20));
    }
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside", .{}));
}

test "unpack checks gzip footer, tar checksum, truncation and streaming expansion limit" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const data = try a.alloc(u8, 64 * 1024);
    @memset(data, 'a');
    const raw = try rawTar(a, &.{ .{ .name = "first", .data = "1" }, .{ .name = "big", .data = data } });
    const gz = try compress(a, raw);
    try t.expectError(error.UnpackLimitExceeded, extract(a, tmp.dir, "limit", gz, 16 << 10));
    try t.expectEqual(1, (try tmp.dir.statFile(io, "limit/first", .{})).size);
    try t.expect((try tmp.dir.statFile(io, "limit/big", .{})).size < 16 << 10);
    try t.expectError(error.EndOfStream, extract(a, tmp.dir, "truncated", gz[0 .. gz.len - 1], raw.len));
    gz[gz.len - 8] ^= 1;
    try t.expectError(error.WrongGzipChecksum, extract(a, tmp.dir, "crc", gz, raw.len));
    raw[0] ^= 1;
    try t.expectError(error.InvalidTarChecksum, extract(a, tmp.dir, "sum", try compress(a, raw), raw.len));
    try t.expectError(error.TruncatedTar, extract(a, tmp.dir, "short", try compress(a, raw[0..100]), raw.len));
}

test "PAX names and link targets override the following header" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const raw = try rawTar(a, &.{
        .{ .name = "meta", .kind = 'x', .data = "12 path=abc\n9 size=3\n" },
        .{ .name = "unused", .data = "xyz" },
        .{ .name = "sparse", .kind = 'S', .data = "skip" },
        .{ .name = "meta", .kind = 'x', .data = "16 linkpath=abc\n" },
        .{ .name = "alias", .kind = '2', .link = "ignored" },
    });
    try extract(a, tmp.dir, "out", try compress(a, raw), raw.len);
    try t.expectEqualStrings("xyz", try tmp.dir.readFileAlloc(io, "out/alias", a, .limited(10)));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/unused", .{}));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/sparse", .{}));
    try t.expectError(error.EndOfStream, extract(a, tmp.dir, "empty", "", 512));
}
