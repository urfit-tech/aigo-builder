const std = @import("std");
const j = @import("../json.zig");
const repo = @import("repo.zig");
const image = @import("image.zig");
const logs = @import("progress.zig");
const Io = std.Io;
const A = j.A;
const S = j.S;
const t = std.testing;
const mem = std.mem;
pub const Secret = logs.Secret;
pub const Failure = logs.Failure;
pub const max_dockerfile = 64 << 10;
pub const per_build = 600;
pub const default_registries = &[_]S{ "docker.io", "ghcr.io", "quay.io", "gcr.io" };
const prefix = "AIGO_SECRET_";

pub fn validSecret(name: S) bool {
    if (name.len == 0) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}

pub fn validRegistry(name: S) bool {
    if (name.len == 0) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and mem.findScalar(u8, ".-:[]_", c) == null) return false;
    return true;
}

const Rule = struct {
    action: u8,
    selector: struct { identifier: S, match_type: u8 },

    fn allow(identifier: S, exact: bool) Rule {
        return .{ .action = 0, .selector = .{ .identifier = identifier, .match_type = @intFromBool(exact) } };
    }
};

fn policy(a: A, registries: []const S) !S {
    const rules = try a.alloc(Rule, 3 + registries.len);
    rules[0] = .{ .action = 1, .selector = .{ .identifier = "*", .match_type = 0 } };
    rules[1] = .allow("local://context", true);
    rules[2] = .allow("local://dockerfile", true);
    for (registries, 3..) |reg, i| {
        if (!validRegistry(reg)) return error.InvalidRegistry;
        rules[i] = .allow(try j.fmt(a, "docker-image://{s}/*", .{reg}), false);
    }
    return j.encode(a, .{ .version = 1, .rules = rules });
}

fn failed(summary: S) Failure {
    return .{ .summary = summary, .log = summary };
}

pub const Buildctl = struct {
    io: Io,
    env: *const std.process.Environ.Map,
    context: S,
    addr: S,
    image_export: @import("../image_export.zig") = .{},
    tlsdir: ?S = null,
    registries: []const S = default_registries,
    secrets: []const Secret = &.{},

    fn args(self: Buildctl, a: A, work: S) ![]const S {
        var argv: std.ArrayList(S) = .empty;
        try argv.appendSlice(a, &.{ "buildctl", "--addr", self.addr });
        if (self.tlsdir) |tls| try argv.appendSlice(a, &.{ "--tlsdir", tls });
        try argv.appendSlice(a, &.{
            "build",
            "--progress",
            "rawjson",
            "--frontend",
            "dockerfile.v0",
            "--opt",
            "cmdline=dockerfile.v0",
            "--opt",
            "filename=Dockerfile",
            "--output",
            try self.image_export.output(a, "type=oci,dest=-"),
            "--local",
            try j.fmt(a, "context={s}", .{self.context}),
            "--local",
            try j.fmt(a, "dockerfile={s}", .{work}),
            "--source-policy-file",
            try std.fs.path.join(a, &.{ work, "policy.json" }),
        });
        for (self.secrets) |secret| {
            if (!validSecret(secret.name)) return error.InvalidSecret;
            try argv.appendSlice(a, &.{ "--secret", try j.fmt(a, "id={s},env=" ++ prefix ++ "{s}", .{ secret.name, secret.name }) });
        }
        return argv.items;
    }

    fn environment(self: Buildctl, a: A) !std.process.Environ.Map {
        var env = std.process.Environ.Map.init(a);
        for (self.env.keys(), self.env.values()) |key, value| {
            if (mem.startsWith(u8, key, prefix) or mem.startsWith(u8, key, "AIGO_TOKEN_EXCHANGE_") or
                mem.endsWith(u8, key, "_API_KEY") or mem.endsWith(u8, key, "_IDENTITY_TOKEN_FILE") or
                j.eq(key, "AZURE_TOKEN") or j.eq(key, "CHATGPT_ACCESS_TOKEN")) continue;
            try env.put(key, value);
        }
        for (self.secrets) |secret| try env.put(try mem.concat(a, u8, &.{ prefix, secret.name }), secret.value);
        return env;
    }

    pub fn build(self: Buildctl, a: A, dockerfile: S, ignore: S, seconds: u32) !?Failure {
        if (dockerfile.len > max_dockerfile) return failed("the Dockerfile is over 65536 bytes");
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const tmp = arena.allocator();
        const result = self.attempt(tmp, dockerfile, ignore, @min(seconds, per_build)) catch |err| {
            return failed(try j.fmt(a, "cannot run buildctl: {s}", .{@errorName(err)}));
        };
        const failure = result orelse return null;
        return .{ .summary = try a.dupe(u8, failure.summary), .log = try a.dupe(u8, failure.log) };
    }

    fn attempt(self: Buildctl, a: A, dockerfile: S, ignore: S, seconds: u32) !?Failure {
        const io = self.io;
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const tmpdir = self.env.get("TMPDIR") orelse "/tmp";
        const work = try std.fs.path.join(a, &.{ tmpdir, try j.fmt(a, "aigo-builder-agent-{s}", .{std.fmt.bytesToHex(nonce, .lower)}) });
        const cwd = Io.Dir.cwd();
        try cwd.createDir(io, work, .fromMode(0o700));
        defer cwd.deleteTree(io, work) catch {};
        const dir = try cwd.openDir(io, work, .{ .follow_symlinks = false });
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "Dockerfile", .data = dockerfile });
        try dir.writeFile(io, .{ .sub_path = "Dockerfile.dockerignore", .data = try repo.dockerignore(a, ignore) });
        try dir.writeFile(io, .{ .sub_path = "policy.json", .data = try policy(a, self.registries) });
        const argv = try self.args(a, work);
        const env = try self.environment(a);
        var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
        defer child.kill(io);
        var progress = logs.Progress{ .a = a, .secrets = self.secrets };
        var blobs = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer blobs.deinit();
        const result = collect(io, &child, &progress, blobs.allocator(), .fromSeconds(seconds)) catch |err| {
            if (err != error.TimedOut) return err;
            var failure = try progress.failure();
            failure.summary = try j.fmt(a, "the build took longer than {d} s and was stopped\n{s}", .{ seconds, failure.summary });
            return failure;
        };
        if (!result.success) return try progress.failure();
        const problem = result.image_problem catch |err| return failed(try j.fmt(a, "cannot read the image config: {s}", .{@errorName(err)}));
        if (problem) |summary| return .{ .summary = try logs.mask(a, self.secrets, summary), .log = progress.log.items };
        return null;
    }
};

const Collected = struct { success: bool, image_problem: anyerror!?S };

fn collect(io: Io, child: *std.process.Child, progress: *logs.Progress, blobs: A, limit: Io.Duration) !Collected {
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = limit });
    const Event = union(enum) { image: anyerror!?S, logs: anyerror!void, timeout: Io.Cancelable!void };
    var buffer: [3]Event = undefined;
    var race = Io.Select(Event).init(io, &buffer);
    defer race.cancelDiscard();
    errdefer if (child.id) |pid| std.posix.kill(pid, .KILL) catch {};
    try race.concurrent(.timeout, Io.Clock.Timestamp.wait, .{ deadline, io });
    try race.concurrent(.image, image.inspect, .{ blobs, io, child.stdout.? });
    try race.concurrent(.logs, logs.Progress.read, .{ progress, io, child.stderr.? });
    var problem: anyerror!?S = error.NoImage;
    for (0..2) |_| switch (try race.await()) {
        .image => |res| problem = res,
        .logs => |res| try res,
        .timeout => |res| {
            try res;
            return error.TimedOut;
        },
    };
    // Both pipes can reach EOF before the child exits. Keep the same deadline while reaping it.
    while (true) {
        var status: c_int = 0;
        const pid = std.c.waitpid(child.id.?, &status, std.c.W.NOHANG);
        if (pid > 0) {
            child.id = null;
            child.stdout.?.close(io);
            child.stderr.?.close(io);
            child.stdout = null;
            child.stderr = null;
            return .{ .success = status == 0, .image_problem = problem };
        }
        if (pid < 0 and std.posix.errno(pid) != .INTR) return error.WaitFailed;
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.TimedOut;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "source policy denies first, pins frontend, and passes only named secrets" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("AIGO_MODEL_API_KEY", "test-model");
    try env.put("AIGO_SECRET_HIDDEN", "test-hidden");
    try env.put("AZURE_TOKEN", "fixture");
    try env.put("CHATGPT_ACCESS_TOKEN", "fixture");
    const ctl = Buildctl{
        .io = t.io,
        .env = &env,
        .addr = "tcp://builder:1234",
        .context = "/workspace/src",
        .tlsdir = "/tls",
        .secrets = &.{.{ .name = "PKG_TOKEN", .value = "test-token" }},
    };
    const args = try ctl.args(a, "/tmp/work");
    const joined = try mem.join(a, " ", args);
    try t.expect(mem.find(u8, joined, "--frontend dockerfile.v0 --opt cmdline=dockerfile.v0") != null);
    try t.expect(mem.find(u8, joined, "--allow") == null);
    try t.expect(mem.find(u8, joined, "--secret id=PKG_TOKEN,env=AIGO_SECRET_PKG_TOKEN") != null);
    try t.expect(mem.find(u8, joined, "test-token") == null);
    const child_env = try ctl.environment(a);
    try t.expectEqualStrings("test-token", child_env.get("AIGO_SECRET_PKG_TOKEN").?);
    try t.expectEqual(1, child_env.count());
    const rules = j.items(j.get(try j.parse(a, try policy(a, &.{"docker.io"})), "rules"));
    try t.expectEqual(4, rules.len);
    for (rules, [_]S{ "*", "local://context", "local://dockerfile", "docker-image://docker.io/*" }, 0..) |rule, identifier, i| {
        try t.expectEqualStrings(identifier, j.text(j.path(rule, "selector.identifier")));
        try t.expectEqual(@as(i64, @intFromBool(i == 0)), j.int(j.get(rule, "action"), -1));
        try t.expectEqual(@as(i64, @intFromBool(i == 1 or i == 2)), j.int(j.path(rule, "selector.match_type"), -1));
    }
    try t.expectError(error.InvalidRegistry, policy(a, &.{"*"}));
    try t.expect(!validSecret("ID,src=/file"));
    const huge = try a.alloc(u8, max_dockerfile + 1);
    try t.expect((try ctl.build(a, huge, "", 1)) != null);
}

test "timeout stops a stalled trial with open or already closed pipes" {
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);
    for ([_]S{ "read line", "exec 1>&- 2>&-; read line" }) |script| {
        var progress = logs.Progress{ .a = a, .secrets = &.{} };
        var child = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", script, "mock-buildctl" },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(io);
        try t.expectError(error.TimedOut, collect(io, &child, &progress, a, .fromMilliseconds(75)));
        const term = try child.wait(io);
        try t.expect(!term.success());
    }
}
