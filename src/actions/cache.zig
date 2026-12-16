const std = @import("std");
const j = @import("../json.zig");
const Runner = @import("runner.zig").Runner;
const docker = @import("docker.zig");
const volume = @import("invocation.zig").volume;
const S = j.S;
const Dir = std.Io.Dir;

pub const state_dir = "aigo-buildkit";
const archive = state_dir ++ ".tar";

fn tar(r: *Runner, state: S, file: S, args: []const S) !void {
    const options = &[_]S{
        "run",          "--rm", "--network",      "none",     "-v",                 state,    "-v",              file,
        "--entrypoint", "tar",  docker.tar_image, "--xattrs", "--xattrs-include=*", "--acls", "--numeric-owner",
    };
    _ = try docker.run(r, try std.mem.concat(r.a, S, &.{ options, args }), .{});
}

pub fn restore(r: *Runner) !S {
    const temp = try r.temp();
    const kept = try r.join(temp, state_dir);
    Dir.cwd().createDir(r.io, kept, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
    const dir = try Dir.cwd().openDir(r.io, kept, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(r.io);
    const path = try r.join(temp, archive);
    const stat = Dir.cwd().statFile(r.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return kept,
        else => return err,
    };
    if (stat.kind != .file) return error.InvalidCacheArchive;
    var entries = dir.iterate();
    if (try entries.next(r.io) == null) {
        try tar(r, try volume(r.a, kept, "/state"), try volume(r.a, path, "/archive.tar:ro"), &.{ "--same-owner", "-p", "-C", "/state", "-xf", "/archive.tar" });
    }
    try Dir.cwd().deleteFile(r.io, path);
    return kept;
}

pub fn validate(r: *Runner, kept: S) !void {
    const expected = try r.join(try r.temp(), state_dir);
    if (!j.eq(kept, expected) or !j.eq(try r.canonical(kept), expected)) return error.InvalidCacheDirectory;
}

pub fn pack(r: *Runner, kept: S) !S {
    try validate(r, kept);
    const temp = std.fs.path.dirname(kept) orelse return error.InvalidCacheDirectory;
    try tar(r, try volume(r.a, kept, "/state:ro"), try volume(r.a, temp, "/out"), &.{ "-C", "/state", "-cf", "/out/" ++ archive, "." });
    return r.join(temp, archive);
}
