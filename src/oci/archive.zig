const std = @import("std");
const j = @import("../json.zig");
const Tar = @import("tar.zig");
const Io = std.Io;
const A = j.A;
const S = j.S;
const mem = std.mem;
const PathBuffer = [Io.Dir.max_path_bytes]u8;
const dir_mode: Io.File.Permissions = .fromMode(0o755);

fn entryPath(name: S, dst: *PathBuffer) !S {
    if (mem.startsWith(u8, name, "/") or mem.findScalar(u8, name, 0) != null) return error.ArchivePathOutside;
    var parts = mem.tokenizeScalar(u8, name, '/');
    var out = Io.Writer.fixed(dst);
    while (parts.next()) |part| {
        if (j.eq(part, ".")) continue;
        if (j.eq(part, "..")) return error.ArchivePathOutside;
        if (out.end > 0) try out.writeByte('/');
        try out.writeAll(part);
    }
    return out.buffered();
}

pub fn checkLink(path: S, target: S) !void {
    if (target.len == 0) return error.MissingLinkTarget;
    if (target[0] == '/' or mem.findScalar(u8, target, 0) != null) return error.LinkOutside;
    var depth = mem.countScalar(u8, path, '/');
    var parts = mem.tokenizeScalar(u8, target, '/');
    while (parts.next()) |part| {
        if (j.eq(part, ".")) continue;
        if (j.eq(part, "..")) {
            if (depth == 0) return error.LinkOutside;
            depth -= 1;
        } else {
            // Once a name could itself be a symlink, no later ".." is safe.
            depth = 0;
        }
    }
}

const Parent = struct {
    dir: Io.Dir,
    close_dir: bool,
    name: S,

    fn open(root: Io.Dir, io: Io, path: S, create: bool) !Parent {
        var current = Parent{ .dir = root, .close_dir = false, .name = std.fs.path.basename(path) };
        errdefer current.close(io);
        var parts = mem.tokenizeScalar(u8, std.fs.path.dirname(path) orelse "", '/');
        while (parts.next()) |part| {
            if (create) current.dir.createDir(io, part, dir_mode) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            const child = current.dir.openDir(io, part, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.NotDir, error.SymLinkLoop => return error.ArchiveParentNotDirectory,
                else => return err,
            };
            current.close(io);
            current.dir = child;
            current.close_dir = true;
        }
        return current;
    }

    fn close(self: Parent, io: Io) void {
        if (self.close_dir) self.dir.close(io);
    }

    fn clear(self: Parent, io: Io, directory: bool) !void {
        const stat = self.dir.statFile(io, self.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (stat) |info| {
            if (info.kind == .directory) {
                if (directory) return;
                return error.ReplacesDirectory;
            }
            try self.dir.deleteFile(io, self.name);
        }
        if (directory) try self.dir.createDir(io, self.name, dir_mode);
    }
};

const Extraction = struct {
    a: A,
    io: Io,
    root: Io.Dir,
    files: std.StringHashMapUnmanaged(void) = .empty,

    parent: ?Parent = null,
    directory: PathBuffer = undefined,
    directory_len: usize = 0,

    fn close(self: *Extraction) void {
        if (self.parent) |previous| previous.close(self.io);
        self.parent = null;
    }

    fn destination(self: *Extraction, path: S) !Parent {
        const directory = std.fs.path.dirname(path) orelse "";
        if (self.parent) |previous| {
            if (j.eq(directory, self.directory[0..self.directory_len])) {
                return .{ .dir = previous.dir, .close_dir = false, .name = std.fs.path.basename(path) };
            }
            self.close();
        }
        const parent = try Parent.open(self.root, self.io, path, true);
        self.directory_len = directory.len;
        @memcpy(self.directory[0..directory.len], directory);
        self.parent = .{ .dir = parent.dir, .close_dir = parent.close_dir, .name = "" };
        return parent;
    }

    fn record(self: *Extraction, path: S) !void {
        const entry = try self.files.getOrPut(self.a, path);
        if (!entry.found_existing) entry.key_ptr.* = try self.a.dupe(u8, path);
    }

    fn hardLink(self: *Extraction, dest: Parent, path: S, link: S) !void {
        var buffer: PathBuffer = undefined;
        const target = try entryPath(link, &buffer);
        if (j.eq(path, target) or !self.files.contains(target)) return error.InvalidHardLink;
        const from = try Parent.open(self.root, self.io, target, false);
        defer from.close(self.io);
        const stat = try from.dir.statFile(self.io, from.name, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.InvalidHardLink;
        try dest.clear(self.io, false);
        try from.dir.hardLink(from.name, dest.dir, dest.name, self.io, .{ .follow_symlinks = false });
        try self.record(path);
    }

    fn write(self: *Extraction, tar: *Tar, entry: Tar.Entry) !void {
        var buffer: PathBuffer = undefined;
        const path = try entryPath(entry.name, &buffer);
        if (path.len == 0 and entry.kind != .directory) return error.MissingEntryName;
        if (entry.kind == .skip or path.len == 0) return tar.copy(entry.size, null);
        const dest = try self.destination(path);
        switch (entry.kind) {
            .file => {
                const options = Io.Dir.CreateFileOptions{
                    .exclusive = true,
                    .permissions = .fromMode(if (entry.executable) 0o755 else 0o644),
                };
                const file = dest.dir.createFile(self.io, dest.name, options) catch |err| switch (err) {
                    error.PathAlreadyExists, error.IsDir => retry: {
                        try dest.clear(self.io, false);
                        break :retry try dest.dir.createFile(self.io, dest.name, options);
                    },
                    else => return err,
                };
                defer file.close(self.io);
                var file_writer = file.writerStreaming(self.io, &.{});
                try tar.copy(entry.size, &file_writer.interface);
                try self.record(path);
                return;
            },
            .directory => {
                try dest.clear(self.io, true);
                _ = self.files.remove(path);
            },
            .symlink => {
                try checkLink(path, entry.link);
                try dest.clear(self.io, false);
                try dest.dir.symLink(self.io, entry.link, dest.name, .{});
                _ = self.files.remove(path);
            },
            .hardlink => try self.hardLink(dest, path, entry.link),
            .skip => unreachable,
        }
        try tar.copy(entry.size, null);
    }
};

pub fn unpack(a: A, io: Io, input: *Io.Reader, parent: Io.Dir, name: S, limit: usize) !void {
    try parent.createDir(io, name, dir_mode);
    const root = try parent.openDir(io, name, .{ .follow_symlinks = false });
    defer root.close(io);
    var extraction = Extraction{ .a = a, .io = io, .root = root };
    defer extraction.close();
    var window: [std.compress.flate.history_len + (128 << 10)]u8 = undefined;
    var tar = Tar.init(input, &window, limit);
    while (try tar.next()) |entry| {
        try extraction.write(&tar, entry);
        try tar.padding(entry.size);
    }
}

test "normalize archive entries and allow only leading climbs within link depth" {
    const t = std.testing;
    var buffer: PathBuffer = undefined;
    try t.expectEqualStrings("a/b", try entryPath("./a//./b/", &buffer));
    try t.expectEqualStrings("", try entryPath("./", &buffer));
    for ([_]S{ "/tmp/x", "../x", "a/../b", "a/../../b", "a\x00b" }) |bad|
        try t.expectError(error.ArchivePathOutside, entryPath(bad, &buffer));
    try checkLink("a/b/link", "../../c");
    try checkLink("link", "./a");
    for ([_]S{ "../../b", "./a/../b", "/etc", "a\x00b" }) |bad|
        try t.expectError(error.LinkOutside, checkLink("a/link", bad));
}
