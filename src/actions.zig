const std = @import("std");
const j = @import("json.zig");
const jobspec = @import("jobspec.zig");
const ImageExport = @import("image_export.zig");
const timing = @import("timing.zig");
const tag = @import("tag.zig");
const result = @import("result.zig");
const cli = @import("actions/cli.zig");
const Runner = @import("actions/runner.zig").Runner;
const manifest = @import("actions/manifest.zig");
const state_file = @import("actions/state.zig");
const docker = @import("actions/docker.zig");
const invocation = @import("actions/invocation.zig");
const cache = @import("actions/cache.zig");
const proposal = @import("actions/proposal.zig");
const publish = @import("actions/publish.zig").publish;
const S = j.S;
const V = j.V;

fn readBuild(r: *Runner, args: cli.Args, event: manifest.Event, source: S) !V {
    if (args.manifest) |path| {
        const json = try std.Io.Dir.cwd().readFileAlloc(r.io, path, r.a, .unlimited);
        return manifest.parse(r, json);
    }
    const name = if (args.review) "agent" else manifest.choose(args.mode, r.isFile(try r.join(source, "Dockerfile")));
    return manifest.defaultBuild(r.a, event, name);
}

fn plan(r: *Runner, args: cli.Args) !void {
    const event = try manifest.Event.read(r);
    const source = try r.canonical(args.source);
    try state_file.verifyCheckout(r, source, event.sha);
    var spec = try readBuild(r, args, event, source);
    const image = try manifest.check(r, &spec, event);
    try state_file.checkContext(r, source, spec);
    const name = j.text(j.path(spec, "spec.builderRef"));
    const builder = try manifest.builder(r, name, args);
    if (!invocation.validImage(args.job_image) or !invocation.validImage(args.railpack_image)) return error.InvalidStepImage;
    const run = try manifest.buildRun(r.a, spec, event, timing.now(r.io));
    const tags = try tag.tags(r.a, spec, run);
    const steps = try jobspec.steps(r.a, .{
        .build = spec,
        .run = run,
        .builder = builder,
        .builder_name = name,
        .image = state_file.staging,
        .registry = manifest.ghcr,
        .registry_http = true,
        .tags = tags,
        .buildkit_addr = "unix:///run/buildkit/buildkitd.sock",
        .tls = false,
        .job_image = args.job_image,
        .image_export = try ImageExport.fromEnv(r.env),
        .review = args.review,
    });
    const work = try state_file.create(r, event.run_id);
    const kept = if (args.cache) try cache.restore(r) else null;
    const planner = j.get(steps, "plan");
    if (planner != .null) {
        const layout = invocation.Layout{ .work = work, .source = source, .user = try docker.user(r, work) };
        docker.step(r, planner, layout, args.job_image, kept) catch |err| {
            if (docker.needsDaemon(planner)) return proposal.stopped(r, work, err);
            return err;
        };
    }
    const state = state_file.State{
        .revision = event.sha,
        .source = source,
        .builder = name,
        .image = image,
        .tags = tags,
        .steps = steps,
        .job_image = args.job_image,
        .cache = kept,
        .save_cache = kept != null and event.defaultBranch(),
        .review = args.review,
    };
    try state.save(r, work);
    try r.output("state", work);
    try proposal.outputs(r, work, name, args.review);
    if (args.review and state.save_cache) try r.output("cache", try cache.pack(r, kept.?));
    try r.output("builder", name);
}

fn buildStep(r: *Runner, loaded: state_file.Loaded, registry: S) !state_file.Built {
    const work = loaded.work;
    const state = loaded.state;
    const address = try docker.run(r, &.{ "port", registry, "5000/tcp" }, .{});
    if (!state_file.loopback(address)) return r.fail("the registry must listen only on loopback", .{});
    const layout = invocation.Layout{
        .work = work,
        .source = state.source,
        .network = try j.fmt(r.a, "container:{s}", .{registry}),
        .user = try docker.user(r, work),
    };
    {
        const auth = try r.join(work, "auth");
        try docker.signIn(r, auth);
        defer docker.signOut(r, auth);
        try docker.step(r, j.get(state.steps, "build"), layout, state.job_image, state.cache);
    }
    const termination = try r.join(work, "termination");
    const bytes = r.readRegular(.cwd(), termination, .limited(result.max_message_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return r.fail("cannot read the build result: TooLong", .{}),
        else => return err,
    };
    const report = result.decode(r.a, bytes) catch |err| return r.fail("cannot read the build result: {s}", .{@errorName(err)});
    if (!j.eq(j.str(report, "result"), "succeeded")) return r.fail("the build failed", .{});
    return .{
        .registry = registry,
        .staging = try j.fmt(r.a, "{s}/app", .{address}),
        .digest = j.str(report, "digest"),
    };
}

fn build(r: *Runner, path: S) !void {
    var loaded = try state_file.load(r, path);
    const work = loaded.work;
    const state = &loaded.state;
    if (state.built != null) return r.fail("this state was already built: run plan again", .{});
    try state_file.verifyCheckout(r, state.source, state.revision);
    if (state.cache) |kept| try cache.validate(r, kept);
    try r.write(try r.join(work, "build-plan/plan.json"), try j.encode(r.a, j.get(state.steps, "build_plan")));
    try r.write(try r.join(work, "termination"), "");
    const registry = try docker.run(r, &.{ "run", "-d", "--rm", "-p", "127.0.0.1::5000", docker.registry_image }, .{});
    if (!docker.validId(registry)) return error.InvalidContainerId;
    errdefer docker.remove(r, registry);
    const built = try buildStep(r, loaded, registry);
    try r.output("state", work);
    try r.output("image", try j.fmt(r.a, "{s}@{s}", .{ built.staging, built.digest }));
    try r.output("digest", built.digest);
    if (state.save_cache) {
        if (state.cache) |kept| try r.output("cache", try cache.pack(r, kept));
    }
    state.built = built;
    try state.save(r, work);
}

fn execute(r: *Runner, args: cli.Args) !void {
    switch (args.stage) {
        .plan => try plan(r, args),
        .build => try build(r, args.state),
        .publish => try publish(r, args),
    }
    try r.emit();
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len == 2 and (j.eq(argv[1], "--version") or j.eq(argv[1], "-V"))) {
        try std.Io.File.stdout().writeStreamingAll(init.io, "aigo-builder-actions " ++ @import("core.zig").version ++ "\n");
        return 0;
    }
    if (argv.len <= 1) {
        try std.Io.File.stderr().writeStreamingAll(init.io, cli.help(null, false));
        return 2;
    }
    const args = try a.alloc(S, argv.len - 1);
    for (argv[1..], args) |arg, *out| out.* = arg;
    const command = cli.parse(args) catch |err| {
        const stage = if (args.len == 0) null else std.meta.stringToEnum(cli.Stage, args[0]);
        const message = try j.fmt(a, "error: {s}\n\n{s}", .{ cli.message(err), cli.help(stage, true) });
        try std.Io.File.stderr().writeStreamingAll(init.io, message);
        return 2;
    };
    switch (command) {
        .help => |text| try std.Io.File.stdout().writeStreamingAll(init.io, text),
        .run => |options| {
            var r = Runner{ .a = a, .io = init.io, .env = init.environ_map };
            execute(&r, options) catch |err| {
                try r.report(err);
                return 1;
            };
        },
    }
    return 0;
}

test {
    _ = cli;
    _ = Runner;
    _ = manifest;
    _ = state_file;
    _ = docker;
    _ = invocation;
    _ = cache;
    _ = proposal;
    _ = @import("actions/publish.zig");
}
