const std = @import("std");
const j = @import("json.zig");
const core = @import("core.zig");
const result = @import("result.zig");
const cli = @import("agent/cli.zig");
const plan = @import("agent/plan.zig");
const repository = @import("agent/repo.zig");
const trial = @import("agent/trial.zig");
const ImageExport = @import("image_export.zig");
const session = @import("agent/session.zig");
const Io = std.Io;
const A = j.A;
const S = j.S;

fn previous(a: A, io: Io, path: S) ?plan.Files {
    const repo = repository.Repo.init(a, io, path) catch return null;
    return .{
        .dockerfile = repo.file(a, "Dockerfile") orelse return null,
        .ignore = repository.rulesOf(repo.file(a, "Dockerfile.dockerignore") orelse ""),
    };
}

fn ready(source: plan.Source, files: plan.Files) session.Run {
    return .{ .outcome = .{ .ready = .{ .source = source, .files = files } } };
}

fn choose(a: A, repo: repository.Repo, builder: trial.Buildctl, args: cli.Args) !session.Run {
    var candidate: ?plan.Files = null;
    var source: plan.Source = .repository;
    if (repo.file(a, "Dockerfile")) |dockerfile| {
        const ignore = repo.file(a, "Dockerfile.dockerignore");
        if (!args.review) return ready(.repository, .{ .dockerfile = dockerfile, .ignore = ignore orelse "" });
        candidate = .{ .dockerfile = dockerfile, .ignore = ignore orelse repo.file(a, ".dockerignore") orelse "" };
    } else if (!args.review and args.previous != null) {
        candidate = previous(a, repo.io, args.previous.?);
        source = .previous;
    }
    var hint: ?S = null;
    if (candidate) |files| {
        const failure = try builder.build(a, files.dockerfile, files.ignore, trial.per_build) orelse return ready(source, files);
        hint = try j.fmt(a, "```dockerfile\n{s}\n```\n\n{s}", .{ files.dockerfile, failure.summary });
    }
    return session.ask(a, repo, builder, .{ .vendor = args.provider, .name = args.model, .base_url = args.base_url }, hint);
}

fn write(dir: Io.Dir, io: Io, name: S, bytes: S) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn report(a: A, io: Io, out: S, run: session.Run) !u8 {
    const dir = try Io.Dir.cwd().createDirPathOpen(io, out, .{});
    defer dir.close(io);
    var info = j.obj();
    switch (run.outcome) {
        .ready => |p| {
            try write(dir, io, "Dockerfile", p.files.dockerfile);
            if (p.source != .repository) {
                try write(dir, io, "Dockerfile.dockerignore", try repository.dockerignore(a, p.files.ignore));
            } else if (p.files.ignore.len != 0) {
                try write(dir, io, "Dockerfile.dockerignore", p.files.ignore);
            } else {
                dir.deleteFile(io, "Dockerfile.dockerignore") catch |err| if (err != error.FileNotFound) return err;
            }
            try j.put(a, &info, "source", j.string(@tagName(p.source)));
            if (p.source == .agent) try j.put(a, &info, "details", p.details);
        },
        .stopped => |stop| {
            try j.put(a, &info, "reason", j.string(stop.reason));
            try j.put(a, &info, "detail", j.string(stop.detail));
        },
    }
    try j.set(a, &info, "modelCalled", run.budget != null);
    try j.set(a, &info, "inputTokens", if (run.budget) |b| b.input_tokens else 0);
    try j.set(a, &info, "outputTokens", if (run.budget) |b| b.output_tokens else 0);
    const json = try result.encodeInfo(a, info);
    try write(dir, io, "info.json", json);
    const stdout = Io.File.stdout();
    if (run.outcome == .ready) {
        try stdout.writeStreamingAll(io, std.mem.trimEnd(u8, run.outcome.ready.files.dockerfile, &std.ascii.whitespace));
        try stdout.writeStreamingAll(io, "\n");
    }
    try stdout.writeStreamingAll(io, json);
    try stdout.writeStreamingAll(io, "\n");
    return if (run.outcome == .ready) 0 else 2;
}

fn execute(a: A, io: Io, env: *const std.process.Environ.Map, args: cli.Args) !u8 {
    const repo = try repository.Repo.init(a, io, args.context);
    const secrets = try a.alloc(trial.Secret, args.secrets.len);
    for (args.secrets, secrets) |name, *secret| {
        const key = try j.fmt(a, "AIGO_SECRET_{s}", .{name});
        secret.* = .{ .name = name, .value = env.get(key) orelse "" };
    }
    const builder = trial.Buildctl{
        .io = io,
        .env = env,
        .image_export = try ImageExport.fromEnv(env),
        .context = args.context,
        .addr = args.buildkit,
        .tlsdir = args.tlsdir,
        .registries = args.registries,
        .secrets = secrets,
    };
    return report(a, io, args.out, try choose(a, repo, builder, args));
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const raw = try init.minimal.args.toSlice(a);
    const args = try a.alloc(S, raw.len - 1);
    for (raw[1..], args) |arg, *slot| slot.* = arg;
    const command = cli.parse(a, args) catch |err| {
        try Io.File.stderr().writeStreamingAll(io, try j.fmt(a, "aigo-builder-agent: {s}\n\n{s}", .{ @errorName(err), cli.help }));
        return 2;
    };
    switch (command) {
        .help => try Io.File.stdout().writeStreamingAll(io, cli.help),
        .version => try Io.File.stdout().writeStreamingAll(io, "aigo-builder-agent " ++ core.version ++ "\n"),
        .run => |options| return execute(a, io, init.environ_map, options) catch |err| {
            try Io.File.stderr().writeStreamingAll(io, try j.fmt(a, "aigo-builder-agent: {s}\n", .{@errorName(err)}));
            return 1;
        },
    }
    return 0;
}

test {
    _ = cli;
    _ = session;
    _ = trial;
    _ = repository;
    _ = @import("agent/image.zig");
    _ = @import("agent/progress.zig");
    _ = @import("agent/federation.zig");
    _ = @import("agent/providers.zig");
    _ = @import("agent/prompt.zig");
    _ = @import("agent/wire.zig");
}
