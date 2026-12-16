const std = @import("std");
const j = @import("../json.zig");
const S = j.S;
const A = j.A;
const Dir = std.Io.Dir;
const File = std.Io.File;

pub const Runner = struct {
    a: A,
    io: std.Io,
    env: *const std.process.Environ.Map,
    failure: ?S = null,
    outputs: std.ArrayList(u8) = .empty,

    pub fn fail(r: *Runner, comptime format: S, args: anytype) error{Failure} {
        r.failure = j.fmt(r.a, format, args) catch "out of memory";
        return error.Failure;
    }

    pub fn report(r: *Runner, err: anyerror) !void {
        const text = if (err == error.Failure) r.failure orelse @errorName(err) else @errorName(err);
        const escaped = try std.mem.replaceOwned(u8, r.a, text, "%", "%25");
        const single = try std.mem.replaceOwned(u8, r.a, escaped, "\r", "%0D");
        const line = try std.mem.replaceOwned(u8, r.a, single, "\n", "%0A");
        try File.stderr().writeStreamingAll(r.io, try j.fmt(r.a, "::error::{s}\n", .{line}));
    }

    pub fn required(r: *Runner, name: S) !S {
        return r.env.get(name) orelse r.fail("{s} is not set", .{name});
    }

    pub fn childEnvironment(r: *Runner) !std.process.Environ.Map {
        var env = try r.env.clone(r.a);
        for ([_]S{ "AIGO_GITHUB_TOKEN", "AIGO_MODEL_KEY", "AIGO_BUILD_SECRETS" }) |name| {
            _ = env.swapRemove(name);
        }
        return env;
    }

    pub fn canonical(r: *Runner, path: S) !S {
        if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
        return Dir.cwd().realPathFileAlloc(r.io, path, r.a);
    }

    pub fn temp(r: *Runner) !S {
        return r.canonical(try r.required("RUNNER_TEMP"));
    }

    pub fn join(r: *Runner, dir: S, path: S) !S {
        return std.fs.path.join(r.a, &.{ dir, path });
    }

    pub fn isFile(r: *Runner, path: S) bool {
        const stat = Dir.cwd().statFile(r.io, path, .{}) catch return false;
        return stat.kind == .file;
    }

    pub fn write(r: *Runner, path: S, bytes: S) !void {
        var file = try Dir.cwd().createFileAtomic(r.io, path, .{
            .replace = true,
            .permissions = .fromMode(0o600),
        });
        defer file.deinit(r.io);
        try file.file.writeStreamingAll(r.io, bytes);
        try file.replace(r.io);
    }

    pub fn readRegular(r: *Runner, dir: Dir, path: S, limit: std.Io.Limit) !S {
        const stat = try dir.statFile(r.io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.ExpectedRegularFile;
        const file = try dir.openFile(r.io, path, .{ .follow_symlinks = false, .allow_directory = false });
        defer file.close(r.io);
        var reader = file.reader(r.io, &.{});
        return reader.interface.allocRemaining(r.a, limit);
    }

    fn append(r: *Runner, path: S, bytes: S) !void {
        const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{
            .ACCMODE = .WRONLY,
            .APPEND = true,
            .CLOEXEC = true,
        }, 0);
        const file: File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer file.close(r.io);
        try file.writeStreamingAll(r.io, bytes);
    }

    pub fn summarize(r: *Runner, text: S) !void {
        if (r.env.get("GITHUB_STEP_SUMMARY")) |path| try r.append(path, text);
    }

    pub fn output(r: *Runner, key: S, value: S) !void {
        if (std.mem.findAny(u8, value, "\r\n") != null) return r.fail("an output holds a line break", .{});
        try r.outputs.print(r.a, "{s}={s}\n", .{ key, value });
    }

    pub fn emit(r: *Runner) !void {
        if (r.env.get("GITHUB_OUTPUT")) |path| {
            try r.append(path, r.outputs.items);
        } else {
            try File.stdout().writeStreamingAll(r.io, r.outputs.items);
        }
    }
};

pub fn shellName(value: S) bool {
    if (value.len == 0 or std.ascii.isDigit(value[0])) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

test "runner strips credentials and rejects multiline outputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    for ([_]S{ "AIGO_GITHUB_TOKEN", "AIGO_BUILD_SECRETS", "AIGO_MODEL_KEY", "PATH" }) |key| try env.put(key, "fixture");
    var r = Runner{ .a = a, .io = std.testing.io, .env = &env };
    const child = try r.childEnvironment();
    try std.testing.expectEqual(1, child.count());
    try std.testing.expect(child.contains("PATH"));
    try std.testing.expectError(error.Failure, r.output("state", "/tmp/foo\nbuilder=agent"));
    try std.testing.expectError(error.Failure, r.output("state", "foo\rbar"));
    try std.testing.expectEqual(0, r.outputs.items.len);
}
