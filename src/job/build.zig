const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const railpack = @import("../railpack.zig");
const builder = @import("../build_plan.zig");
const ImageExport = @import("../image_export.zig");
const progress = @import("../progress.zig");
const Io = std.Io;
const A = j.A;
const S = j.S;
const V = j.V;

pub const Runner = struct {
    a: A,
    io: Io,
    env: *const std.process.Environ.Map,
    workspace: S,
    image_export: ImageExport,
    log: progress.Log,
    message: ?S = null,

    pub fn init(a: A, io: Io, env: *const std.process.Environ.Map, workspace: S) !Runner {
        return .{
            .a = a,
            .io = io,
            .env = env,
            .workspace = workspace,
            .image_export = try ImageExport.fromEnv(env),
            .log = progress.Log.init(a),
        };
    }

    pub fn execute(self: *Runner, plan: V) !V {
        const a = self.a;
        const builds = j.items(j.get(plan, "builds"));
        var phases = try self.phaseTimes();
        var report = try j.from(a, .{
            .result = "failed",
            .planSource = if (j.get(phases, "plan") != .null) @as(S, "generated") else "none",
        });
        const non_root = j.get(plan, "nonRoot");
        if (non_root != .null) try self.prepareNonRoot(non_root);

        const start = Io.Timestamp.now(self.io, .awake);
        var previous: ?S = null;
        for (builds, 0..) |build, i| {
            const hash_env = if (i == 0) j.items(j.get(plan, "secretsHashEnv")) else &.{};
            previous = self.step(build, previous, hash_env) catch |err| {
                try j.put(a, &report, "reason", j.string("BuildFailed"));
                try j.put(a, &report, "message", j.string(self.message orelse self.log.last_error orelse @errorName(err)));
                break;
            };
        } else {
            try j.put(a, &report, "result", j.string("succeeded"));
            try j.put(a, &report, "digest", j.string(previous orelse return error.NoBuild));
            const tags = j.path(builds[builds.len - 1], "output.tags");
            if (tags != .null) try j.put(a, &report, "tags", tags);
        }
        const ns = start.durationTo(Io.Timestamp.now(self.io, .awake)).toNanoseconds();
        try j.put(a, &phases, "build", .{ .float = @as(f64, @floatFromInt(ns)) / std.time.ns_per_s });
        try j.put(a, &report, "phases", phases);
        try self.log.finish(&report);
        return report;
    }

    fn phaseTimes(self: Runner) !V {
        var phases = j.obj();
        for ([_]S{ "fetch", "plan" }) |phase| {
            const path = try j.fmt(self.a, "{s}/out/{s}.json", .{ self.workspace, phase });
            const bytes = Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(4096)) catch continue;
            const value = j.get(j.parse(self.a, bytes) catch continue, phase);
            if (value == .float or value == .integer) try j.put(self.a, &phases, phase, value);
        }
        return phases;
    }

    fn prepareNonRoot(self: Runner, non_root: V) !void {
        const source = try j.fmt(self.a, "{s}/railpack-plan.json", .{j.str(non_root, "plan")});
        const out = j.str(non_root, "out");
        const dir = Io.Dir.cwd();
        const plan = try j.parse(self.a, try dir.readFileAlloc(self.io, source, self.a, .limited(16 << 20)));
        const rewritten = try railpack.rewrite(self.a, plan);
        var dest = try dir.createDirPathOpen(self.io, out, .{});
        defer dest.close(self.io);
        try dest.writeFile(self.io, .{ .sub_path = "railpack-plan.json", .data = try j.encode(self.a, rewritten) });
        try dest.writeFile(self.io, .{ .sub_path = "Dockerfile", .data = railpack.dockerfile });
    }

    fn command(self: Runner, build: V, previous: ?S, vars: []const V) ![]const S {
        if (j.items(j.get(build, "command")).len == 0) return error.MissingBuildCommand;
        const argv = try builder.args(self.a, build, previous, self.image_export);
        if (vars.len == 0) return argv;
        const names = try self.a.alloc(S, vars.len);
        const values = try self.a.alloc(S, vars.len);
        for (vars, 0..) |v, i| {
            names[i] = j.text(v);
            values[i] = self.env.get(names[i]) orelse "";
        }
        const hash = try builder.secretsHash(self.a, names, values);
        const args = try self.a.alloc(S, argv.len + 2);
        const split = argv.len - 4;
        @memcpy(args[0..split], argv[0..split]);
        args[split] = "--opt";
        args[split + 1] = try j.fmt(self.a, "build-arg:secrets-hash={s}", .{hash});
        @memcpy(args[split + 2 ..], argv[split..]);
        return args;
    }

    fn step(self: *Runner, build: V, previous: ?S, vars: []const V) !S {
        const argv = try self.command(build, previous, vars);
        for (argv) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgument;
        self.log.nextRun();
        self.log.last_error = null;
        var child = std.process.spawn(self.io, .{ .argv = argv, .stdin = .ignore, .stderr = .pipe }) catch |err| {
            self.message = try j.fmt(self.a, "cannot run {s}: {s}", .{ argv[0], @errorName(err) });
            return err;
        };
        defer child.kill(self.io);
        const buffer = try self.a.alloc(u8, 2 << 20);
        defer self.a.free(buffer);
        var reader = child.stderr.?.readerStreaming(self.io, buffer);
        var stdout = Io.File.stdout().writerStreaming(self.io, &.{});
        var lines = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer lines.deinit();
        while (try reader.interface.takeDelimiter('\n')) |line| {
            defer _ = lines.reset(.{ .retain_with_limit = 128 << 10 });
            const events = try self.log.render(lines.allocator(), std.mem.trimEnd(u8, line, "\r"));
            for (events) |event| {
                var parts = [_]S{ event, "\n" };
                stdout.interface.writeVecAll(&parts) catch continue;
            }
        }
        const term = try child.wait(self.io);
        if (!term.success()) {
            self.message = self.log.last_error orelse try j.fmt(self.a, "buildctl failed: {f}", .{term});
            return error.BuildFailed;
        }
        const path = j.str(build, "metadataFile");
        const metadata = Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(4 << 20)) catch "";
        const value = j.parse(self.a, metadata) catch V.null;
        const digest = j.str(value, "containerimage.digest");
        if (!core.isDigest(digest)) {
            self.message = "buildctl succeeded but reported no valid image digest";
            return error.InvalidDigest;
        }
        return digest;
    }
};
