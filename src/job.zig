const std = @import("std");
const core = @import("core.zig");
const j = @import("json.zig");
const plan_file = @import("build_plan.zig");
const result = @import("result.zig");
const Runner = @import("job/build.zig").Runner;
const oci = @import("oci.zig");
const Io = std.Io;
const S = j.S;
const A = j.A;
const V = j.V;

const usage =
    \\Usage: aigo-builder-job fetch archive [--plain-http] <repository> <digest> <dir>
    \\       aigo-builder-job plan restore [--plain-http] <repository> <digest> <dir>
    \\       aigo-builder-job build <plan file>
    \\
    \\AIGO_IMAGE_GZIP_LEVEL sets the gzip level for new image layers (0-9).
    \\Leave it unset to use the BuildKit default.
    \\
;

const Job = struct {
    a: A,
    io: Io,
    env: *const std.process.Environ.Map,
    workspace: S,
    termination: S,

    fn options(self: Job, plain_http: bool) !oci.Options {
        const docker_config = if (self.env.get("DOCKER_CONFIG")) |path| config: {
            const file = try j.fmt(self.a, "{s}/config.json", .{path});
            break :config Io.Dir.cwd().readFileAlloc(self.io, file, self.a, .limited(4 << 20)) catch |err| if (err == error.FileNotFound) null else return err;
        } else null;
        return .{ .plain_http = plain_http, .ca_pem = self.env.get("AIGO_REGISTRY_CA"), .docker_config = docker_config };
    }

    fn write(self: Job, path: S, bytes: S) !void {
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = bytes });
    }

    fn dir(self: Job, subdir: S) !S {
        const path = try j.fmt(self.a, "{s}/{s}", .{ self.workspace, subdir });
        try Io.Dir.cwd().createDirPath(self.io, path);
        return path;
    }

    fn restoreInfo(self: Job, path: S) !void {
        const info_file = try j.fmt(self.a, "{s}/info.json", .{path});
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, info_file, self.a, .limited(result.max_message_bytes + 1)) catch |err| if (err == error.FileNotFound) return else return err;
        var info = try result.decodeInfo(self.a, bytes);
        try j.put(self.a, &info, "source", j.string("previous"));
        try j.put(self.a, &info, "modelCalled", .{ .bool = false });
        try j.put(self.a, &info, "inputTokens", .{ .integer = 0 });
        try j.put(self.a, &info, "outputTokens", .{ .integer = 0 });
        try self.write(self.termination, try result.encodeInfo(self.a, info));
    }

    fn fetch(self: Job, args: []const S, restore: bool) !void {
        const plain = args.len > 0 and j.eq(args[0], "--plain-http");
        const rest = args[@intFromBool(plain)..];
        if (rest.len != 3) return error.InvalidArguments;
        const start = Io.Timestamp.now(self.io, .awake);
        const path = rest[2];
        const out = try self.dir("out");
        if (restore) {
            Io.Dir.cwd().deleteDir(self.io, path) catch |err| if (err != error.FileNotFound) return err;
        } else _ = try self.dir("plan");

        const artifact: S = if (restore) core.plan_type else core.source_type;
        try oci.pull(self.a, self.io, try self.options(plain), rest[0], rest[1], artifact, path);
        if (restore) try self.restoreInfo(path);
        const seconds = start.durationTo(Io.Timestamp.now(self.io, .awake)).toSeconds();
        const phase: S = if (restore) "plan" else "fetch";
        var value = j.obj();
        try j.put(self.a, &value, phase, .{ .integer = seconds });
        try self.write(try j.fmt(self.a, "{s}/{s}.json", .{ out, phase }), try j.encode(self.a, value));
    }

    fn recordPorts(self: Job, report: *V, ports_result: anyerror![]const S) !void {
        const ports = ports_result catch |err| {
            std.debug.print("cannot read the image's exposed ports: {s}\n", .{@errorName(err)});
            return;
        };
        if (ports.len > 0) try j.set(self.a, report, "exposedPorts", ports);
    }

    fn recordImage(self: Job, plan: V, report: *V) !void {
        const opts = try self.options(j.boolean(j.get(plan, "plainHttp")));
        const builds = j.items(j.get(plan, "builds"));
        const repository = j.text(j.path(builds[builds.len - 1], "output.repository"));
        const image = j.str(report.*, "digest");
        const save = j.get(plan, "savePlan");
        if (save == .null) return self.recordPorts(report, oci.ports(self.a, self.io, opts, repository, image));

        const path = try j.fmt(self.a, "{s}/plan", .{self.workspace});
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        var inspection = self.io.async(oci.ports, .{
            arena.allocator(),
            self.io,
            opts,
            repository,
            image,
        });
        const upload = oci.save(
            self.a,
            self.io,
            opts,
            j.str(save, "repository"),
            j.str(save, "tag"),
            path,
        );
        try self.recordPorts(report, inspection.await(self.io));
        const digest = upload catch |err| {
            std.debug.print("cannot push the plan: {s}\n", .{@errorName(err)});
            return;
        };
        try j.put(self.a, report, "planDigest", j.string(digest));
    }

    fn build(self: Job, args: []const S) !V {
        if (args.len != 1) return error.ExpectedPlanFile;
        const bytes = try Io.Dir.cwd().readFileAlloc(self.io, args[0], self.a, .limited(4 << 20));
        const plan = try plan_file.parse(self.a, bytes);
        var runner = try Runner.init(self.a, self.io, self.env, self.workspace);
        var report = try runner.execute(plan);
        if (j.eq(j.str(report, "result"), "succeeded")) {
            self.recordImage(plan, &report) catch |err| std.debug.print("cannot inspect the pushed image: {s}\n", .{@errorName(err)});
        }
        return report;
    }

    fn run(self: Job, args: []const S) !u8 {
        if (args.len == 1 and (j.eq(args[0], "--version") or j.eq(args[0], "-V"))) {
            try Io.File.stdout().writeStreamingAll(self.io, "aigo-builder-job " ++ core.version ++ "\n");
            return 0;
        }
        if (args.len == 1 and (j.eq(args[0], "--help") or j.eq(args[0], "-h"))) {
            try Io.File.stdout().writeStreamingAll(self.io, usage);
            return 0;
        }
        if (args.len >= 1 and j.eq(args[0], "build")) {
            const report = self.build(args[1..]) catch |err| try j.from(self.a, .{
                .result = "failed",
                .reason = "BuildFailed",
                .message = try j.fmt(self.a, "aigo-builder-job: {s}", .{@errorName(err)}),
            });
            const encoded = try result.encode(self.a, report);
            const written = self.write(self.termination, encoded);
            try Io.File.stdout().writeStreamingAll(self.io, try j.fmt(self.a, "{s}\n", .{encoded}));
            try written;
            return if (j.eq(j.str(report, "result"), "succeeded")) 0 else 1;
        }
        if (args.len >= 2 and j.eq(args[0], "fetch") and j.eq(args[1], "archive")) {
            try self.fetch(args[2..], false);
        } else if (args.len >= 2 and j.eq(args[0], "plan") and j.eq(args[1], "restore")) {
            self.fetch(args[2..], true) catch |err| {
                std.debug.print("cannot restore the saved plan: {s}. Set the Build annotation " ++ core.group ++ "/plan to fresh to plan again.\n", .{@errorName(err)});
                return 1;
            };
        } else return error.InvalidArguments;
        return 0;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const job = Job{
        .a = a,
        .io = init.io,
        .env = init.environ_map,
        .workspace = init.environ_map.get("AIGO_WORKSPACE") orelse "/workspace",
        .termination = init.environ_map.get("AIGO_TERMINATION_LOG") orelse "/dev/termination-log",
    };
    return job.run(args[1..]) catch |err| {
        if (err == error.InvalidArguments) std.debug.print("{s}", .{usage}) else std.debug.print("aigo-builder-job: {s}\n", .{@errorName(err)});
        return 1;
    };
}

test {
    _ = Runner;
    _ = oci;
}
