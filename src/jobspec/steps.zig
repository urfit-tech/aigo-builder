const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const config = @import("inputs.zig");
const environment = @import("environment.zig");
const build_plan = @import("build_plan.zig");
const Inputs = config.Inputs;
const A = j.A;
const S = j.S;
const V = j.V;

pub const Steps = struct {
    fetch: Step,
    plan: ?Step,
    build: Step,
    build_plan: V,
    revision: S,
    image: S,
    saved_plan: ?S,
    model_token: ?environment.ModelToken,
};

pub const Step = struct {
    image: S,
    command: []const Arg,
    args: []const Arg = &.{},
    env: []const environment.Env,
    mounts: []const Mount = &.{},
    result: enum { Logs, File } = .Logs,
    resources: V = .null,
};

pub const Arg = union(enum) {
    Raw: S,
    Value: S,
    Env: struct { prefix: S, @"var": S },
};

pub const Mount = enum {
    GitCredentials,
    BuildkitTls,
    BuildkitSocket,
    RegistryAuth,
    BuildPlan,
    ModelToken,

    pub fn path(mount: Mount) S {
        return switch (mount) {
            .GitCredentials => "/etc/aigo-builder/git",
            .BuildkitTls => config.tls_dir,
            .BuildkitSocket => "/run/buildkit",
            .RegistryAuth => config.registry_dir,
            .BuildPlan => config.plan_dir,
            .ModelToken => config.model_dir,
        };
    }
};

fn raw(text: S) Arg {
    return .{ .Raw = text };
}

fn value(text: S) Arg {
    return .{ .Value = text };
}

fn fetchGit(a: A, in: Inputs, url: S) !Step {
    return .{
        .image = in.job_image,
        .command = comptime &.{ raw("sh"), raw("-c"), raw(@embedFile("fetch.sh")), raw("fetch") },
        .args = try a.dupe(Arg, &.{ value(url), raw(in.revision()) }),
        .env = comptime &.{
            environment.raw("HOME", "/tmp"),
            environment.raw("GIT_TERMINAL_PROMPT", "0"),
            environment.raw("GIT_CONFIG_NOSYSTEM", "1"),
            environment.raw("GIT_ALLOW_PROTOCOL", "https:http:ssh:git"),
        },
        .mounts = if (in.git_secret != null) &.{.GitCredentials} else &.{},
    };
}

fn readArtifact(a: A, in: Inputs, restore: ?S) !Step {
    var command: std.ArrayList(Arg) = .empty;
    try command.append(a, raw("aigo-builder-job"));
    if (restore != null) {
        try command.appendSlice(a, &.{ raw("plan"), raw("restore") });
    } else {
        try command.appendSlice(a, &.{ raw("fetch"), raw("archive") });
    }
    if (in.registry_http) try command.append(a, raw("--plain-http"));
    if (restore) |digest| {
        try command.appendSlice(a, &.{ value(in.image), raw(digest), raw(config.plan) });
    } else {
        const namespace = j.text(j.path(in.run, "metadata.namespace"));
        const name = j.text(j.path(in.run, "spec.buildRef"));
        for ([_]S{ namespace, name }) |part| {
            if (part.len == 0 or j.eq(part, ".") or j.eq(part, "..") or std.mem.findScalar(u8, part, '/') != null)
                return error.Metadata;
        }
        const repository = try j.fmt(a, "{s}/{s}/{s}/source", .{
            std.mem.trimEnd(u8, in.registry, "/"), namespace, name,
        });
        try command.appendSlice(a, &.{ value(repository), raw(in.revision()), raw(config.src) });
    }
    return .{
        .image = in.job_image,
        .command = command.items,
        .env = (try environment.registry(a, in)).items,
        .mounts = &.{.RegistryAuth},
    };
}

fn resources(a: A, planner: V) !V {
    const spec = j.get(planner, "resources");
    if (spec == .null) return .null;
    var result = j.obj();
    for ([_]S{ "requests", "limits" }) |kind| {
        const list = j.get(spec, kind);
        if (list == .null) continue;
        var quantities = j.obj();
        for ([_]S{ "cpu", "memory" }) |key| {
            const quantity = j.get(list, key);
            const text = switch (quantity) {
                .null => continue,
                .string => quantity.string,
                .integer => try j.fmt(a, "{d}", .{quantity.integer}),
                .float => try j.fmt(a, "{d}", .{quantity.float}),
                else => return error.InvalidQuantity,
            };
            try j.put(a, &quantities, key, j.string(text));
        }
        try j.put(a, &result, kind, quantities);
    }
    return result;
}

fn railpack(a: A, in: Inputs, context: S, variables: []const environment.Env) !Step {
    const planner = j.get(in.builder, "railpack");
    var args: std.ArrayList(Arg) = .empty;
    try args.appendSlice(a, &.{
        raw("railpack"),                           raw("prepare"),                            value(context),
        raw("--plan-out"),                         raw(config.plan ++ "/railpack-plan.json"), raw("--info-out"),
        raw(config.plan ++ "/railpack-info.json"),
    });
    var env: environment.List = .empty;
    try env.append(a, environment.raw("HOME", "/tmp"));
    for (in.variables(), variables) |variable, entry| {
        try args.append(a, raw("--env"));
        try args.append(a, .{ .Env = .{
            .prefix = try j.fmt(a, "{s}=", .{j.str(variable, "name")}),
            .@"var" = entry.name,
        } });
        try env.append(a, entry);
    }
    return .{
        .image = try config.required(planner, "image"),
        .command = comptime &.{ raw("sh"), raw("-c"), raw(@embedFile("plan.sh")), raw("plan") },
        .args = args.items,
        .env = env.items,
        .resources = try resources(a, planner),
    };
}

fn buildkitMount(in: Inputs) Mount {
    return if (in.tls) .BuildkitTls else .BuildkitSocket;
}

fn agent(a: A, in: Inputs, context: S, variables: []const environment.Env, token: *?environment.ModelToken) !Step {
    const planner = j.get(in.builder, "agent");
    const model = j.get(planner, "model");
    var args: std.ArrayList(Arg) = .empty;
    try args.appendSlice(a, &.{
        raw("aigo-builder-agent"), raw("--context"),      value(context),
        raw("--buildkit"),         raw(in.buildkit_addr),
    });
    if (in.tls) try args.appendSlice(a, &.{ raw("--tlsdir"), raw(config.tls_dir) });
    try args.appendSlice(a, &.{
        raw("--out"),      raw(config.plan),
        raw("--provider"), value(try config.required(model, "provider")),
        raw("--model"),    value(try config.required(model, "model")),
    });
    if (j.get(model, "baseUrl") != .null)
        try args.appendSlice(a, &.{ raw("--base-url"), value(j.str(model, "baseUrl")) });
    if (in.review) try args.append(a, raw("--review"));
    for (in.variables()) |variable| {
        try args.appendSlice(a, &.{ raw("--secret"), raw(j.str(variable, "name")) });
    }
    var env: environment.List = .empty;
    try env.append(a, environment.raw("HOME", "/tmp"));
    try environment.imageExport(a, &env, in.image_export);
    token.* = try environment.signIn(a, &env, model);
    try env.appendSlice(a, variables);
    var mounts: std.ArrayList(Mount) = .empty;
    try mounts.append(a, buildkitMount(in));
    if (token.* != null) try mounts.append(a, .ModelToken);
    return .{
        .image = try config.required(planner, "image"),
        .command = comptime &.{ raw("sh"), raw("-c"), raw(@embedFile("agent-plan.sh")), raw("plan") },
        .args = args.items,
        .env = env.items,
        .mounts = mounts.items,
        .resources = try resources(a, planner),
    };
}

fn buildStep(a: A, in: Inputs, variables: []const environment.Env) !Step {
    var env = try environment.registry(a, in);
    try environment.imageExport(a, &env, in.image_export);
    try env.appendSlice(a, variables);
    return .{
        .image = in.job_image,
        .command = comptime &.{ raw("aigo-builder-job"), raw("build"), raw(config.plan_dir ++ "/plan.json") },
        .env = env.items,
        .mounts = try a.dupe(Mount, &.{ buildkitMount(in), .RegistryAuth, .BuildPlan }),
        .result = .File,
    };
}

pub fn resolve(a: A, in: Inputs) !Steps {
    if (in.tags.len == 0) return error.NoTags;
    const source = j.path(in.build, "spec.source");
    const kind = j.str(source, "type");
    const revision = in.revision();
    var repo: ?S = null;
    const fetch = if (j.eq(kind, "git") and core.isCommit(revision)) blk: {
        const url = j.text(j.path(source, "git.url"));
        repo = try core.repoKey(a, url);
        break :blk try fetchGit(a, in, url);
    } else if (j.eq(kind, "archive") and core.isDigest(revision))
        try readArtifact(a, in, null)
    else
        return error.Revision;

    const planner = std.meta.stringToEnum(config.Planner, j.str(in.builder, "type")) orelse return error.InvalidPlanner;
    const context = try in.context(a);
    const saved = if (planner != .dockerfile and core.isDigest(in.saved_plan orelse "")) in.saved_plan else null;
    const variables = try environment.buildVariables(a, in);
    var token: ?environment.ModelToken = null;
    const plan: ?Step = if (saved != null) try readArtifact(a, in, saved) else switch (planner) {
        .dockerfile => null,
        .railpack => try railpack(a, in, context, variables),
        .agent => try agent(a, in, context, variables, &token),
    };
    return .{
        .fetch = fetch,
        .plan = plan,
        .build = try buildStep(a, in, variables),
        .build_plan = try build_plan.render(a, in, planner, context, repo, saved != null),
        .revision = revision,
        .image = in.image,
        .saved_plan = saved,
        .model_token = token,
    };
}
