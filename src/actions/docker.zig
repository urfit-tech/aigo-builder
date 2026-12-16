const std = @import("std");
const builtin = @import("builtin");
const j = @import("../json.zig");
const Runner = @import("runner.zig").Runner;
const invocation = @import("invocation.zig");
const S = j.S;
const V = j.V;
const Dir = std.Io.Dir;

pub const registry_image = "docker.io/library/registry:3@sha256:478f5cb50b0be69cec368703677c25cfc92f69b47dc35ad0d79f797f461f00d2";
pub const crane_image = "gcr.io/go-containerregistry/crane:v0.22.1@sha256:1f968817b95790bed063f71175aa6b8ff879fa17064020415f3e18bb6e6a36e1";
pub const tar_image = "docker.io/library/debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0";

const Options = struct {
    env: []const invocation.Variable = &.{},
    stdin: ?S = null,
    stream: bool = false,
};

pub fn run(r: *Runner, args: []const S, options: Options) !S {
    const argv = try std.mem.concat(r.a, S, &.{ &.{"docker"}, args });
    for (argv) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgument;
    var env = try r.childEnvironment();
    defer env.deinit();
    for (options.env) |entry| {
        if (std.mem.findScalar(u8, entry.value, 0) != null) return error.InvalidVariable;
        if (j.eq(entry.name, "AIGO_GITHUB_TOKEN") or j.eq(entry.name, "AIGO_MODEL_KEY") or j.eq(entry.name, "AIGO_BUILD_SECRETS"))
            return error.ReservedVariable;
        try env.put(entry.name, entry.value);
    }
    var child = try std.process.spawn(r.io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = if (options.stdin != null) .pipe else .ignore,
        .stdout = if (options.stream) .{ .file = .stderr() } else if (options.stdin != null) .ignore else .pipe,
    });
    defer child.kill(r.io);
    if (options.stdin) |data| {
        try child.stdin.?.writeStreamingAll(r.io, data);
        child.stdin.?.close(r.io);
        child.stdin = null;
    }
    const output: S = if (child.stdout) |pipe| blk: {
        var buf: [4096]u8 = undefined;
        var reader = pipe.readerStreaming(r.io, &buf);
        break :blk try reader.interface.allocRemaining(r.a, .limited(1 << 20));
    } else "";
    const term = try child.wait(r.io);
    if (!term.success()) {
        if (term == .exited) return r.fail("docker {s} failed (exit status: {d})", .{ args[0], term.exited });
        return r.fail("docker {s} failed ({f})", .{ args[0], term });
    }
    return std.mem.trim(u8, output, &std.ascii.whitespace);
}

fn cleanup(r: *Runner, args: []const S) void {
    const previous = r.failure;
    defer r.failure = previous;
    _ = run(r, args, .{}) catch {};
}

pub fn remove(r: *Runner, id: S) void {
    cleanup(r, &.{ "rm", "-f", id });
}

pub fn signIn(r: *Runner, dir: S) !void {
    try Dir.cwd().createDir(r.io, dir, .fromMode(0o700));
    errdefer signOut(r, dir);
    const token = r.env.get("AIGO_GITHUB_TOKEN") orelse "";
    if (token.len == 0) {
        try r.write(try r.join(dir, "config.json"), "{}");
    } else {
        const actor = try r.required("GITHUB_ACTOR");
        _ = try run(r, &.{ "--config", dir, "login", "ghcr.io", "-u", actor, "--password-stdin" }, .{ .stdin = token });
    }
}

pub fn signOut(r: *Runner, dir: S) void {
    Dir.cwd().deleteTree(r.io, dir) catch {};
}

pub fn user(r: *Runner, work: S) !S {
    const dir = try Dir.cwd().openDir(r.io, work, .{ .follow_symlinks = false });
    defer dir.close(r.io);
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .GID = true }, &stat);
        if (linux.errno(rc) != .SUCCESS or !stat.mask.UID or !stat.mask.GID) return error.DirectoryOwner;
        return j.fmt(r.a, "{d}:{d}", .{ stat.uid, stat.gid });
    }
    var stat: std.posix.Stat = undefined;
    if (std.c.fstat(dir.handle, &stat) != 0) return error.DirectoryOwner;
    return j.fmt(r.a, "{d}:{d}", .{ stat.uid, stat.gid });
}

fn buildkitdToml(loopback: bool, kept: bool) S {
    const registry = "[registry.\"127.0.0.1:5000\"]\n  http = true\n";
    const worker = "[worker.oci]\n  snapshotter = \"native\"\n  gc = true\n" ++
        "  [[worker.oci.gcpolicy]]\n    all = true\n    maxUsedSpace = \"2GB\"\n";
    if (loopback) return if (kept) registry ++ worker else registry;
    return if (kept) worker else "";
}

pub fn validId(id: S) bool {
    if (id.len == 0 or !std.ascii.isAlphanumeric(id[0])) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

fn start(r: *Runner, layout: invocation.Layout, image: S, kept: ?S) !S {
    if (!invocation.validImage(image)) return error.InvalidStepImage;
    const config = try r.join(layout.work, "buildkitd.toml");
    try r.write(config, buildkitdToml(layout.network != null, kept != null));
    var args: std.ArrayList(S) = .empty;
    try args.appendSlice(r.a, &.{
        "run", "-d",                                                                  "--privileged",
        "-v",  try invocation.volume(r.a, config, "/etc/buildkit/buildkitd.toml:ro"),
    });
    if (layout.network) |network| try args.appendSlice(r.a, &.{ "--network", network });
    if (kept) |cache| try args.appendSlice(r.a, &.{ "-v", try invocation.volume(r.a, cache, "/var/lib/buildkit") });
    const group = (std.mem.cutScalar(u8, layout.user, ':') orelse return error.DirectoryOwner)[1];
    try args.appendSlice(r.a, &.{
        "-v",  try invocation.volume(r.a, try r.join(layout.work, "socket"), "/run/buildkit"),
        image, "--group",
        group,
    });
    const id = try run(r, args.items, .{});
    if (!validId(id)) return error.InvalidContainerId;
    errdefer stop(r, id);
    for (0..30) |_| {
        _ = run(r, &.{ "exec", id, "buildctl", "debug", "workers" }, .{}) catch {
            try std.Io.sleep(r.io, .fromSeconds(1), .awake);
            continue;
        };
        return id;
    }
    return r.fail("buildkitd did not start", .{});
}

fn stop(r: *Runner, id: S) void {
    cleanup(r, &.{ "stop", "-t", "30", id });
    remove(r, id);
}

pub fn needsDaemon(spec: V) bool {
    for (j.items(j.get(spec, "mounts"))) |mount| if (j.eq(j.text(mount), "BuildkitSocket")) return true;
    return false;
}

pub fn step(r: *Runner, spec: V, layout: invocation.Layout, job_image: S, cache: ?S) !void {
    const command = try invocation.render(r, spec, layout, try invocation.secrets(r));
    const id = if (needsDaemon(spec)) try start(r, layout, job_image, cache) else null;
    defer if (id) |daemon| stop(r, daemon);
    _ = try run(r, command.args, .{ .env = command.env, .stream = true });
}

test "loopback plain HTTP and native snapshotter GC apply independently" {
    const t = std.testing;
    try t.expectEqualStrings(
        "[registry.\"127.0.0.1:5000\"]\n  http = true\n[worker.oci]\n  snapshotter = \"native\"\n  gc = true\n" ++
            "  [[worker.oci.gcpolicy]]\n    all = true\n    maxUsedSpace = \"2GB\"\n",
        buildkitdToml(true, true),
    );
    try t.expectEqualStrings("", buildkitdToml(false, false));
    try t.expect(std.mem.find(u8, buildkitdToml(true, false), "worker") == null);
    try t.expect(std.mem.find(u8, buildkitdToml(false, true), "registry") == null);
}
