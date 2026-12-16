const std = @import("std");
const j = @import("../json.zig");
const A = j.A;
const S = j.S;
const mem = std.mem;
const Io = std.Io;
const t = std.testing;

pub const max_result = 12 * 1024;
const max_grep_file = 1 << 20;
const hidden_dirs = [_]S{
    ".hg",         ".svn",        "node_modules",  "bower_components", ".venv", "venv",
    "__pycache__", ".mypy_cache", ".pytest_cache", ".next",            ".nuxt", ".turbo",
    ".cache",      "target",      "vendor",
};

const Rule = union(enum) {
    exact: S,
    prefix: S,
    extension: S,
    keep: S,

    fn matches(self: Rule, name: S) bool {
        return switch (self) {
            .exact, .keep => |n| j.eq(name, n),
            .prefix => |p| mem.startsWith(u8, name, p),
            .extension => |e| if (mem.cutScalarLast(u8, name, '.')) |parts| std.ascii.eqlIgnoreCase(parts[1], e) else false,
        };
    }

    fn pattern(comptime self: Rule) S {
        return switch (self) {
            .exact => |n| "**/" ++ n,
            .keep => |n| "!**/" ++ n,
            .prefix => |p| "**/" ++ p ++ "*",
            .extension => |ext| blk: {
                comptime var glob: S = "**/*.";
                inline for (ext) |c| glob = glob ++ [_]u8{ '[', c, std.ascii.toUpper(c), ']' };
                break :blk glob;
            },
        };
    }
};

const rules = [_]Rule{
    .{ .prefix = ".env." },  .{ .keep = ".env.example" },      .{ .keep = ".env.sample" },  .{ .keep = ".env.template" },
    .{ .exact = ".git" },    .{ .exact = ".env" },             .{ .exact = ".npmrc" },      .{ .exact = ".netrc" },
    .{ .exact = ".pypirc" }, .{ .exact = ".git-credentials" }, .{ .extension = "pem" },     .{ .extension = "key" },
    .{ .prefix = "id_rsa" }, .{ .prefix = "id_ecdsa" },        .{ .prefix = "id_ed25519" },
};

const mandatory = blk: {
    var text: S = "";
    for (rules) |rule| text = text ++ rule.pattern() ++ "\n";
    break :blk text;
};

pub fn dockerignore(a: A, extra: S) !S {
    return j.fmt(a, "{s}\n{s}", .{ mem.trim(u8, extra, &std.ascii.whitespace), mandatory });
}

pub fn rulesOf(contents: S) S {
    return mem.trim(u8, mem.cutSuffix(u8, contents, mandatory) orelse contents, &std.ascii.whitespace);
}

fn hidden(name: S) bool {
    for (hidden_dirs) |dir| if (j.eq(dir, name)) return true;
    var exclude = false;
    for (rules) |rule| if (rule.matches(name)) {
        exclude = rule != .keep;
    };
    return exclude;
}

fn check(path: S) !void {
    if (mem.startsWith(u8, path, "/") or mem.findScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) return error.Denied;
    var parts = mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |name| if (j.eq(name, "..") or hidden(name)) return error.Denied;
}

pub fn floor(text: S, index: usize) usize {
    var n = @min(index, text.len);
    while (n != 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    return n;
}

const Bounded = struct {
    bytes: [max_result]u8 = undefined,
    len: usize = 0,
    full: bool = false,

    fn push(self: *Bounded, comptime format: S, args: anytype) void {
        const line = std.fmt.bufPrint(self.bytes[self.len..], format, args) catch {
            self.full = true;
            return;
        };
        self.len += line.len;
    }

    fn finish(self: *Bounded, a: A, more: S) !S {
        const data = self.bytes[0..self.len];
        if (self.full) return j.fmt(a, "{s}[cut at {d} bytes; {s}]", .{ data, max_result, more });
        if (data.len == 0) return "(nothing)";
        return a.dupe(u8, data);
    }
};

pub const Repo = struct {
    io: Io,
    root: S,

    pub fn init(a: A, io: Io, path: S) !Repo {
        const root = try Io.Dir.cwd().realPathFileAlloc(io, path, a);
        const dir = try Io.Dir.openDirAbsolute(io, root, .{});
        dir.close(io);
        return .{ .io = io, .root = root };
    }

    fn relative(self: Repo, absolute: S) !S {
        const suffix = mem.cutPrefix(u8, absolute, self.root) orelse return error.Denied;
        const path = if (suffix.len == 0 or j.eq(self.root, "/")) suffix else mem.cutPrefix(u8, suffix, "/") orelse return error.Denied;
        try check(path);
        return path;
    }

    fn resolve(self: Repo, a: A, path: S) !S {
        try check(path);
        const abs = try std.fs.path.join(a, &.{ self.root, path });
        const real = Io.Dir.cwd().realPathFileAlloc(self.io, abs, a) catch return error.NotFound;
        _ = try self.relative(real);
        return real;
    }

    fn open(self: Repo, absolute: S) !Io.File {
        const stat = try Io.Dir.cwd().statFile(self.io, absolute, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.NotFound;
        const f = try Io.Dir.openFileAbsolute(self.io, absolute, .{ .follow_symlinks = false, .allow_directory = false });
        errdefer f.close(self.io);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        _ = try self.relative(buf[0..try f.realPath(self.io, &buf)]);
        return f;
    }

    const Text = struct {
        file_handle: Io.File,
        map: ?Io.File.MemoryMap,
        bytes: S,

        fn close(self: *Text, io: Io) void {
            if (self.map) |*map| map.destroy(io);
            self.file_handle.close(io);
        }
    };

    fn text(self: Repo, absolute: S) !Text {
        const f = try self.open(absolute);
        errdefer f.close(self.io);
        const size = (try f.stat(self.io)).size;
        if (size == 0) return .{ .file_handle = f, .map = null, .bytes = "" };
        var map = try Io.File.MemoryMap.create(self.io, f, .{
            .len = std.math.cast(usize, size) orelse return error.FileTooBig,
            .protection = .{ .read = true },
            .populate = false,
        });
        errdefer map.destroy(self.io);
        if (!std.unicode.utf8ValidateSlice(map.memory)) return error.Binary;
        return .{ .file_handle = f, .map = map, .bytes = map.memory };
    }

    pub fn file(self: Repo, a: A, path: S) ?S {
        const resolved = self.resolve(a, path) catch return null;
        var contents = self.text(resolved) catch return null;
        defer contents.close(self.io);
        return a.dupe(u8, contents.bytes) catch null;
    }

    pub fn read(self: Repo, a: A, path: S, offset: usize) !S {
        var contents = try self.text(try self.resolve(a, path));
        defer contents.close(self.io);
        const bytes = contents.bytes;
        const start = floor(bytes, offset);
        const end = floor(bytes, start +| max_result);
        const chunk = bytes[start..end];
        if (end < bytes.len) return j.fmt(a, "{s}\n[{d} of {d} bytes; read on with offset={d}]", .{ chunk, chunk.len, bytes.len, end });
        return a.dupe(u8, chunk);
    }

    pub fn list(self: Repo, a: A, path: S, depth: usize) !S {
        return self.walk(a, path, std.math.clamp(depth, 1, 4), null);
    }

    pub fn grep(self: Repo, a: A, pattern: S, path: S) !S {
        if (pattern.len == 0) return error.EmptyPattern;
        return self.walk(a, path, std.math.maxInt(usize), pattern);
    }

    const Entry = struct {
        absolute: S,
        depth: usize,

        fn descending(_: void, l: Entry, r: Entry) bool {
            return mem.order(u8, l.absolute, r.absolute) == .gt;
        }
    };

    fn walk(self: Repo, a: A, path: S, depth: usize, pattern: ?S) !S {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        var out: Bounded = .{};
        var stack: std.ArrayList(Entry) = .empty;
        try stack.append(tmp, .{ .absolute = try self.resolve(tmp, path), .depth = 0 });
        while (stack.pop()) |entry| {
            if (out.full) break;
            const name = try self.relative(entry.absolute);
            const stat = Io.Dir.cwd().statFile(self.io, entry.absolute, .{ .follow_symlinks = false }) catch continue;
            switch (stat.kind) {
                .directory => {
                    if (entry.depth != 0 and pattern == null) out.push("{s}/\n", .{name});
                    if (entry.depth == depth) continue;
                    const dir = Io.Dir.openDirAbsolute(self.io, entry.absolute, .{ .iterate = true, .follow_symlinks = false }) catch continue;
                    defer dir.close(self.io);
                    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                    _ = try self.relative(buf[0..try dir.realPath(self.io, &buf)]);
                    const first = stack.items.len;
                    var it = dir.iterate();
                    while (try it.next(self.io)) |child| {
                        if (child.kind == .sym_link or hidden(child.name) or !std.unicode.utf8ValidateSlice(child.name)) continue;
                        try stack.append(tmp, .{ .absolute = try std.fs.path.join(tmp, &.{ entry.absolute, child.name }), .depth = entry.depth + 1 });
                    }
                    mem.sortUnstable(Entry, stack.items[first..], {}, Entry.descending);
                },
                .file => if (pattern) |needle| {
                    if (entry.depth != 0 and stat.size > max_grep_file) continue;
                    var contents = self.text(entry.absolute) catch continue;
                    defer contents.close(self.io);
                    var lines = mem.splitScalar(u8, contents.bytes, '\n');
                    var n: usize = 0;
                    while (lines.next()) |line| {
                        n += 1;
                        const cleaned = mem.cutSuffix(u8, line, "\r") orelse line;
                        if (mem.find(u8, cleaned, needle) != null) out.push("{s}:{d}: {s}\n", .{ if (entry.depth == 0) path else name, n, cleaned });
                        if (out.full) break;
                    }
                } else if (entry.depth != 0) out.push("{s} ({d} B)\n", .{ name, stat.size }),
                else => continue,
            }
        }
        return out.finish(a, if (pattern == null) "list a subdirectory to see more" else "search a subdirectory to see more");
    }
};

test "tools and trial builds share mandatory credential rules" {
    const data = try dockerignore(t.allocator, "dist\n!**\n!.env\n");
    defer t.allocator.free(data);
    try t.expectEqualStrings("dist\n!**\n!.env", rulesOf(data));
    try t.expect(mem.endsWith(u8, data, "**/id_ed25519*\n"));
    try t.expect(mem.find(u8, data, "**/*.[pP][eE][mM]") != null);
    for ([_]S{
        "id_rsa",
        "a/id_ecdsa.pub",
        ".env.local",
        "nested/.env.template/.env",
        ".env.example/key.KEY",
        "a/.git/config",
        "tls.Pem",
        ".npmrc",
        ".netrc",
        ".pypirc",
        ".git-credentials",
        "node_modules/app",
        "../other",
        "/root",
        "a\x00b",
    }) |p| try t.expectError(error.Denied, check(p));
    for ([_]S{ ".env.template", "app/.env.sample", ".env.example", "app/example.env" }) |p| try check(p);
}

test "walk skips symlinks and hidden entries, direct access checks the resolved path" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/src");
    for ([_]S{ "repo/src/a", "repo/.env", "repo/z", "outside" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "port\n" });
    try tmp.dir.symLink(io, "../outside", "repo/out", .{});
    try tmp.dir.symLink(io, ".env", "repo/key", .{});
    try tmp.dir.symLink(io, "src/a", "repo/ok", .{});
    const repo = try Repo.init(a, io, try tmp.dir.realPathFileAlloc(io, "repo", a));
    try t.expectEqualStrings("src/\nsrc/a (5 B)\nz (5 B)\n", try repo.list(a, ".", 2));
    try t.expectEqualStrings("src/a:1: port\nz:1: port\n", try repo.grep(a, "port", "."));
    try t.expectEqualStrings("port\n", try repo.read(a, "ok", 0));
    for ([_]S{ "out", "key", ".env", "../outside" }) |name| {
        try t.expectError(error.Denied, repo.read(a, name, 0));
        try t.expectError(error.Denied, repo.grep(a, "port", name));
    }
    try t.expectError(error.EmptyPattern, repo.grep(a, "", "."));
    const long = try a.alloc(u8, 2 * max_result);
    for (0..max_result) |i| @memcpy(long[2 * i ..][0..2], "é");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/long", .data = long });
    try t.expect(mem.endsWith(u8, try repo.read(a, "long", 1), "offset=12288]"));
    try t.expectEqualStrings(long[max_result..], try repo.read(a, "long", max_result));
    try t.expect(mem.endsWith(u8, try repo.grep(a, "é", "long"), "search a subdirectory to see more]"));
    long[long.len - 1] = 0xff;
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/binary", .data = long });
    try t.expectError(error.Binary, repo.read(a, "binary", 0));
    try t.expectEqualStrings("(nothing)", try repo.grep(a, "é", "binary"));
}
