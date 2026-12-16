const std = @import("std");
const j = @import("../json.zig");
const archive = @import("archive.zig");
const manifest = @import("manifest.zig");
const A = j.A;
const S = j.S;
const Io = std.Io;
const flate = std.compress.flate;

const Bounded = struct {
    writer: Io.Writer,
    out: *Io.Writer,
    left: usize,
    exceeded: bool = false,

    fn init(out: *Io.Writer, buffer: []u8, limit: usize) Bounded {
        return .{
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
            .out = out,
            .left = limit,
        };
    }

    fn drain(w: *Io.Writer, data: []const S, splat: usize) Io.Writer.Error!usize {
        const self: *Bounded = @fieldParentPtr("writer", w);
        const count = Io.Writer.countSplat(data, splat);
        if (w.end + count > self.left) {
            self.exceeded = true;
            return error.WriteFailed;
        }
        self.left -= w.end + count;
        try self.out.writeAll(w.buffered());
        w.end = 0;
        for (data[0 .. data.len - 1]) |bytes| try self.out.writeAll(bytes);
        const last = data[data.len - 1];
        if (last.len != 0) {
            for (0..splat) |_| try self.out.writeAll(last);
        }
        return count;
    }
};

const Packer = struct {
    a: A,
    io: Io,
    tar: std.tar.Writer,
    scratch: [16384]u8 = undefined,

    fn less(_: void, left: S, right: S) bool {
        return std.mem.lessThan(u8, left, right);
    }

    fn children(self: *Packer, dir: Io.Dir) ![]const S {
        var names: std.ArrayList(S) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| try names.append(self.a, try self.a.dupe(u8, entry.name));
        std.mem.sort(S, names.items, {}, less);
        return names.items;
    }

    fn writeFile(self: *Packer, dir: Io.Dir, name: S, path: S) !void {
        const file = try dir.openFile(self.io, name, .{ .follow_symlinks = false });
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.kind != .file) return error.InvalidPlanFile;
        if (stat.size > manifest.max_unpacked) return error.PlanTooLarge;
        const executable = stat.permissions.toMode() & 0o111 != 0;
        var reader = file.reader(self.io, &self.scratch);
        try self.tar.writeFileStream(path, stat.size, &reader.interface, .{ .mode = if (executable) 0o755 else 0o644 });
    }

    fn directory(self: *Packer, dir: Io.Dir, prefix: S) !void {
        for (try self.children(dir)) |name| {
            const path = if (prefix.len == 0) name else try j.fmt(self.a, "{s}/{s}", .{ prefix, name });
            if (path.len + 2 > Io.Dir.max_path_bytes) return error.NameTooLong;
            const stat = try dir.statFile(self.io, name, .{ .follow_symlinks = false });
            switch (stat.kind) {
                .file => try self.writeFile(dir, name, path),
                .sym_link => {
                    const n = try dir.readLink(self.io, name, &self.scratch);
                    const target = self.scratch[0..n];
                    if (n > Io.Dir.max_path_bytes) return error.NameTooLong;
                    try archive.checkLink(path, target);
                    try self.tar.writeLink(path, target, .{});
                },
                .directory => {
                    const child = try dir.openDir(self.io, name, .{ .follow_symlinks = false, .iterate = true });
                    defer child.close(self.io);
                    try self.tar.writeDir(path, .{ .mode = 0o755 });
                    try self.directory(child, path);
                },
                else => return error.InvalidPlanFile,
            }
        }
    }
};

pub fn pack(a: A, io: Io, root: Io.Dir, out: *Io.Writer) !void {
    var compressed_buf: [16384]u8 = undefined;
    var compressed = Bounded.init(out, &compressed_buf, manifest.max_layer);
    packInto(a, io, root, &compressed.writer) catch |err| {
        if (compressed.exceeded) return error.LayerTooLarge;
        return err;
    };
}

fn packInto(a: A, io: Io, root: Io.Dir, out: *Io.Writer) !void {
    var window: [flate.max_window_len]u8 = undefined;
    var gzip = try flate.Compress.init(out, &window, .gzip, .default);
    var tar_buf: [16384]u8 = undefined;
    var tar = Bounded.init(&gzip.writer, &tar_buf, manifest.max_unpacked);
    var packer = Packer{ .a = a, .io = io, .tar = .{ .underlying_writer = &tar.writer } };
    writeTar(&packer, root) catch |err| {
        if (tar.exceeded) return error.PlanTooLarge;
        return err;
    };
    try gzip.finish();
    try out.flush();
}

fn writeTar(packer: *Packer, root: Io.Dir) !void {
    try packer.tar.writeDir(".", .{ .mode = 0o755 });
    packer.tar.prefix = ".";
    try packer.directory(root, "");
    try packer.tar.finishPedantically();
    try packer.tar.underlying_writer.flush();
}

test "plan size boundary includes output buffered until flush" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var buf: [16]u8 = undefined;
    var bounded = Bounded.init(&out.writer, &buf, 20);
    try bounded.writer.splatByteAll('x', 20);
    try bounded.writer.flush();
    try std.testing.expectEqual(20, out.written().len);
    try bounded.writer.writeByte('y');
    try std.testing.expectError(error.WriteFailed, bounded.writer.flush());
    try std.testing.expect(bounded.exceeded);
}
