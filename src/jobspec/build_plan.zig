const std = @import("std");
const j = @import("../json.zig");
const config = @import("inputs.zig");
const Inputs = config.Inputs;
const Planner = config.Planner;
const A = j.A;
const V = j.V;
const S = j.S;
const Command = std.ArrayList(S);
const non_root = "/workspace/out/non-root";

fn buildctl(a: A, in: Inputs) !Command {
    var cmd: Command = .empty;
    try cmd.appendSlice(a, &.{ "buildctl", "--addr", in.buildkit_addr });
    if (in.tls) try cmd.appendSlice(a, &.{ "--tlsdir", config.tls_dir });
    try cmd.appendSlice(a, &.{ "build", "--progress", "rawjson" });
    return cmd;
}

fn dockerfile(a: A, cmd: *Command, in: Inputs, planner: Planner, context: S) !void {
    var dir: S = config.plan;
    var filename: S = "Dockerfile";
    if (planner == .dockerfile) {
        dir = context;
        const path = j.path(in.build, "spec.source.dockerfile");
        if (path == .string) {
            filename = path.string;
            if (std.mem.findScalarLast(u8, filename, '/')) |slash| {
                dir = try j.fmt(a, "{s}/{s}", .{ context, filename[0..slash] });
                filename = filename[slash + 1 ..];
            }
        }
    }
    try cmd.appendSlice(a, &.{
        "--local", try j.fmt(a, "dockerfile={s}", .{dir}),
        "--opt",   try j.fmt(a, "filename={s}", .{filename}),
    });
}

fn frontendArgs(a: A, cmd: *Command, in: Inputs, planner: Planner, context: S) !bool {
    const frontend = j.get(in.builder, "frontend");
    const kind = j.str(frontend, "type");
    const gateway = j.eq(kind, "gateway.v0");
    if (!gateway and !j.eq(kind, "dockerfile.v0")) return error.InvalidFrontend;
    try cmd.appendSlice(a, &.{ "--frontend", kind });
    if (gateway) {
        const source = try config.required(frontend, "source");
        try cmd.appendSlice(a, &.{ "--opt", try j.fmt(a, "source={s}", .{source}) });
    }
    const rewrite = planner == .railpack and gateway;
    if (rewrite) {
        const meta = j.get(in.build, "metadata");
        const cache = try j.fmt(a, "build-arg:cache-key={s}/{s}", .{ j.str(meta, "namespace"), j.str(meta, "name") });
        try cmd.appendSlice(a, &.{ "--local", "dockerfile=" ++ non_root, "--opt", cache });
    } else {
        try dockerfile(a, cmd, in, planner, context);
    }
    const opts = j.get(frontend, "opts");
    for (try config.sortedKeys(a, opts)) |key| {
        try cmd.appendSlice(a, &.{ "--opt", try j.fmt(a, "{s}={s}", .{ key, j.str(opts, key) }) });
    }
    return rewrite;
}

const Build = struct {
    command: []const S,
    metadataFile: S,
    output: struct {
        repository: S,
        tags: ?[]const S,
        annotations: V,
    },
};

fn build(in: Inputs, cmd: Command, annotations: V, digest_only: bool) Build {
    return .{
        .command = cmd.items,
        .metadataFile = if (digest_only) "/workspace/out/railpack-metadata.json" else "/workspace/out/metadata.json",
        .output = .{
            .repository = in.image,
            .tags = if (digest_only) null else in.tags,
            .annotations = annotations,
        },
    };
}

fn nonRootBuild(a: A, in: Inputs, annotations: V) !Build {
    var cmd = try buildctl(a, in);
    try cmd.appendSlice(a, &.{
        "--frontend", "dockerfile.v0",
        "--local",    "context=" ++ non_root,
        "--local",    "dockerfile=" ++ non_root,
        "--opt",      try j.fmt(a, "context:app=docker-image://{s}@{{digest}}", .{in.image}),
    });
    return build(in, cmd, annotations, false);
}

pub fn render(a: A, in: Inputs, planner: Planner, context: S, repo: ?S, restore: bool) !V {
    var annotations = j.obj();
    try j.put(a, &annotations, "org.opencontainers.image.revision", j.string(in.revision()));
    if (repo) |key| {
        const source = try j.fmt(a, "https://{s}", .{key});
        try j.put(a, &annotations, "org.opencontainers.image.source", j.string(source));
    }

    var cmd = try buildctl(a, in);
    try cmd.appendSlice(a, &.{ "--local", try j.fmt(a, "context={s}", .{context}) });
    const rewrite = try frontendArgs(a, &cmd, in, planner, context);
    var hash_env: std.ArrayList(S) = .empty;
    for (in.variables()) |variable| {
        const name = j.str(variable, "name");
        const env = try j.fmt(a, config.secret_prefix ++ "{s}", .{name});
        if (rewrite) try hash_env.append(a, env);
        try cmd.appendSlice(a, &.{ "--secret", try j.fmt(a, "id={s},env={s}", .{ name, env }) });
    }

    var result = j.obj();
    if (in.registry_http) try j.set(a, &result, "plainHttp", true);
    if (hash_env.items.len != 0) try j.set(a, &result, "secretsHashEnv", hash_env.items);
    if (rewrite) try j.set(a, &result, "nonRoot", .{ .plan = config.plan, .out = non_root });
    const uid = j.text(j.path(in.build, "metadata.uid"));
    if (planner != .dockerfile and !restore and uid.len != 0) {
        try j.set(a, &result, "savePlan", .{
            .repository = in.image,
            .tag = try j.fmt(a, "aigo-plan-{s}", .{uid}),
        });
    }
    var builds: std.ArrayList(Build) = .empty;
    try builds.append(a, build(in, cmd, annotations, rewrite));
    if (rewrite) try builds.append(a, try nonRootBuild(a, in, annotations));
    try j.set(a, &result, "builds", builds.items);
    return result;
}
