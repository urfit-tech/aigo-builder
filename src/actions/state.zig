const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const tag = @import("../tag.zig");
const Runner = @import("runner.zig").Runner;
const docker = @import("docker.zig");
const manifest = @import("manifest.zig");
const invocation = @import("invocation.zig");
const S = j.S;
const V = j.V;
const Dir = std.Io.Dir;
const mem = std.mem;

pub const staging = "127.0.0.1:5000/app";

pub const Built = struct {
    registry: S,
    staging: S,
    digest: S,
};

pub const State = struct {
    revision: S,
    source: S,
    builder: S,
    image: S,
    tags: []const S,
    steps: V,
    job_image: S,
    cache: ?S = null,
    save_cache: bool,
    review: bool = false,
    built: ?Built = null,

    pub fn save(state: State, r: *Runner, work: S) !void {
        const bytes = try std.json.Stringify.valueAlloc(r.a, state, .{});
        try r.write(try r.join(work, "state.json"), bytes);
    }

    fn validate(state: State, r: *Runner) !void {
        if (!j.eq(state.revision, try r.required("GITHUB_SHA")))
            return r.fail("the state belongs to another commit", .{});
        if (!core.isCommit(state.revision) or !std.fs.path.isAbsolute(state.source) or
            !invocation.validImage(state.job_image) or !j.eq(j.str(state.steps, "revision"), state.revision) or
            !j.eq(j.str(state.steps, "image"), staging)) return error.InvalidState;
        if (!j.eq(state.builder, "dockerfile") and !j.eq(state.builder, "railpack") and !j.eq(state.builder, "agent"))
            return error.InvalidState;
        if (state.tags.len == 0 or state.tags.len > manifest.max_extra_tags + 1) return error.InvalidState;
        for (state.tags) |value| if (!tag.valid(value)) return error.InvalidState;
        if (state.built) |built| {
            const endpoint = mem.cutSuffix(u8, built.staging, "/app") orelse return error.InvalidState;
            if (!loopback(endpoint) or !docker.validId(built.registry) or !core.isDigest(built.digest))
                return error.InvalidState;
        }
        const step = j.get(state.steps, "build");
        if (!j.eq(j.str(step, "image"), state.job_image) or !j.eq(j.str(step, "result"), "File") or
            !docker.needsDaemon(step)) return error.InvalidState;
        const plan = j.get(state.steps, "build_plan");
        const builds = j.items(j.get(plan, "builds"));
        if (!j.boolean(j.get(plan, "plainHttp")) or builds.len == 0 or j.get(plan, "savePlan") != .null)
            return error.InvalidState;
        for (builds) |build| {
            if (!j.eq(j.text(j.path(build, "output.repository")), staging)) return error.InvalidState;
        }
    }
};

pub const Loaded = struct { work: S, state: State };

pub fn load(r: *Runner, path: S) !Loaded {
    const work = try r.canonical(path);
    const temp = try r.temp();
    const name = std.fs.path.basename(work);
    if (!j.eq(std.fs.path.dirname(work) orelse "", temp) or !mem.startsWith(u8, name, "aigo-"))
        return r.fail("pass the state output of plan", .{});
    const bytes = try r.readRegular(.cwd(), try r.join(work, "state.json"), .unlimited);
    const state = std.json.parseFromSliceLeaky(State, r.a, bytes, .{ .ignore_unknown_fields = true }) catch
        return r.fail("pass the state output of plan", .{});
    try state.validate(r);
    return .{ .work = work, .state = state };
}

pub fn create(r: *Runner, run_id: S) !S {
    if (run_id.len == 0 or mem.findAny(u8, run_id, "/:\r\n") != null) return error.InvalidRunId;
    const temp = try r.temp();
    for (0..100) |attempt| {
        const work = try r.join(temp, try j.fmt(r.a, "aigo-{s}-{d}", .{ run_id, attempt }));
        Dir.cwd().createDir(r.io, work, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        for ([_]S{ "workspace/plan", "workspace/out", "workspace/src", "socket", "build-plan" }) |dir|
            try Dir.cwd().createDirPath(r.io, try r.join(work, dir));
        try r.write(try r.join(work, "termination"), "");
        return work;
    }
    return r.fail("cannot create a state directory", .{});
}

pub fn loopback(address: S) bool {
    const port = mem.cutPrefix(u8, address, "127.0.0.1:") orelse return false;
    if (port.len == 0) return false;
    for (port) |c| if (!std.ascii.isDigit(c)) return false;
    return (std.fmt.parseUnsigned(u16, port, 10) catch return false) != 0;
}

pub fn verifyCheckout(r: *Runner, source: S, sha: S) !void {
    if (!core.isCommit(sha) or mem.findScalar(u8, source, 0) != null)
        return r.fail("check out the event's commit", .{});
    var env = try r.childEnvironment();
    defer env.deinit();
    const out = try std.process.run(r.a, r.io, .{
        .argv = &.{ "git", "-C", source, "rev-parse", "HEAD" },
        .environ_map = &env,
    });
    if (!out.term.success() or !j.eq(mem.trim(u8, out.stdout, &std.ascii.whitespace), sha))
        return r.fail("check out the event's commit", .{});
}

fn inside(r: *Runner, root: S, path: S) !S {
    const resolved = r.canonical(path) catch return r.fail("{s} does not exist", .{path});
    if (!j.eq(resolved, root) and !mem.startsWith(u8, resolved, try r.join(root, "/")))
        return r.fail("{s} is outside the checkout", .{path});
    return resolved;
}

pub fn checkContext(r: *Runner, source: S, build: V) !void {
    const dir = j.path(build, "spec.source.contextDir");
    const context = if (dir == .string) try inside(r, source, try r.join(source, dir.string)) else source;
    const file = j.path(build, "spec.source.dockerfile");
    if (file == .string) _ = try inside(r, source, try r.join(context, file.string));
}

test "the registry must have exactly one IPv4 loopback endpoint" {
    try std.testing.expect(loopback("127.0.0.1:51432"));
    for ([_]S{ "127.0.0.1:", "0.0.0.0:5000", "127.0.0.1:0", "127.0.0.1:65536", "127.0.0.1:5\n[::]:5", "127.0.0.1:5000/tcp" }) |bad|
        try std.testing.expect(!loopback(bad));
}
