const std = @import("std");
const j = @import("../json.zig");
const Io = std.Io;
const A = j.A;
const S = j.S;

pub const Workspace = struct {
    tmp: Io.Dir,
    dir: Io.Dir,
    path: S,

    pub fn init(a: A, io: Io) !Workspace {
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const path = try j.fmt(a, "aigo-builder-tls-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
        const tmp = try Io.Dir.openDirAbsolute(io, "/tmp", .{});
        errdefer tmp.close(io);
        try tmp.createDir(io, path, .fromMode(0o700));
        errdefer tmp.deleteDir(io, path) catch {};
        const dir = try tmp.openDir(io, path, .{ .follow_symlinks = false });
        return .{ .tmp = tmp, .dir = dir, .path = path };
    }

    pub fn close(self: Workspace, io: Io) void {
        self.dir.close(io);
        self.tmp.deleteTree(io, self.path) catch |err| {
            std.log.err("failed to remove TLS workspace ({s})", .{@errorName(err)});
        };
        self.tmp.close(io);
    }
};

pub fn run(a: A, io: Io, dir: Io.Dir, argv: []const S) !void {
    const result = try std.process.run(a, io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .stdout_limit = .limited(16 << 10),
        .stderr_limit = .limited(16 << 10),
        .timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(30) }) },
    });
    if (!result.term.success()) return error.OpenSslFailed;
}
