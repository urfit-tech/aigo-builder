const std = @import("std");
const j = @import("../json.zig");
const portable = @import("steps.zig");
const environment = @import("environment.zig");
const Inputs = @import("inputs.zig").Inputs;
const exceeds = @import("../buildkitd.zig").exceeds;
const A = j.A;
const V = j.V;
const S = j.S;

fn literal(a: A, text: S) !S {
    if (std.mem.findScalar(u8, text, '$') == null) return text;
    return std.mem.replaceOwned(u8, a, text, "$", "$$");
}

fn arguments(a: A, args: []const portable.Arg) ![]const S {
    const rendered = try a.alloc(S, args.len);
    for (rendered, args) |*word, arg| {
        word.* = switch (arg) {
            .Raw => |text| text,
            .Value => |text| try literal(a, text),
            .Env => |ref| try j.fmt(a, "{s}$({s})", .{ ref.prefix, ref.@"var" }),
        };
    }
    return rendered;
}

fn variables(a: A, env: []const environment.Env) !V {
    var result = j.arr(a);
    for (env) |entry| {
        var variable = j.obj();
        try j.put(a, &variable, "name", j.string(entry.name));
        switch (entry.value) {
            .Raw => |text| try j.put(a, &variable, "value", j.string(text)),
            .Value => |text| try j.put(a, &variable, "value", j.string(try literal(a, text))),
            .Secret => |ref| try j.set(a, &variable, "valueFrom", .{ .secretKeyRef = .{
                .name = ref.name,
                .key = ref.key,
                .optional = false,
            } }),
        }
        try j.append(&result, variable);
    }
    return result;
}

fn volumeName(mount: portable.Mount) S {
    return switch (mount) {
        .GitCredentials => "git-credentials",
        .BuildkitTls => "buildkit-client-tls",
        .BuildkitSocket => unreachable,
        .RegistryAuth => "registry-auth",
        .BuildPlan => "build-plan",
        .ModelToken => "model-token",
    };
}

fn mounts(a: A, extra: []const portable.Mount) !V {
    var result = j.arr(a);
    try j.append(&result, try j.from(a, .{ .name = "workspace", .mountPath = "/workspace" }));
    try j.append(&result, try j.from(a, .{ .name = "tmp", .mountPath = "/tmp" }));
    for (extra) |mount| {
        try j.append(&result, try j.from(a, .{
            .name = volumeName(mount),
            .mountPath = mount.path(),
            .readOnly = true,
        }));
    }
    return result;
}

fn resources(a: A, in: Inputs, planner: V) !V {
    var requirements = j.obj();
    const use_default = j.path(planner, "requests.memory") == .null and j.path(planner, "limits.memory") == .null;
    for ([_]S{ "requests", "limits" }) |key| {
        const values = j.get(planner, key);
        if (use_default) {
            const request = j.eq(key, "requests") and !exceeds(in.memory_request, in.memory_limit);
            var list = j.obj();
            const cpu = j.get(values, "cpu");
            if (cpu != .null) try j.put(a, &list, "cpu", cpu);
            try j.put(a, &list, "memory", j.string(if (request) in.memory_request else in.memory_limit));
            try j.put(a, &requirements, key, list);
        } else if (values == .object and values.object.count() > 0) {
            try j.put(a, &requirements, key, values);
        }
    }
    return requirements;
}

pub fn render(a: A, in: Inputs, name: S, step: portable.Step) !V {
    const file = step.result == .File;
    return j.from(a, .{
        .name = name,
        .image = step.image,
        .command = try arguments(a, step.command),
        .args = if (step.args.len == 0) null else try arguments(a, step.args),
        .env = try variables(a, step.env),
        .volumeMounts = try mounts(a, step.mounts),
        .resources = try resources(a, in, step.resources),
        .terminationMessagePolicy = if (file) @as(S, "File") else "FallbackToLogsOnError",
        .terminationMessagePath = if (file) @as(?S, "/dev/termination-log") else null,
        .securityContext = .{
            .allowPrivilegeEscalation = false,
            .readOnlyRootFilesystem = true,
            .capabilities = .{ .drop = .{"ALL"} },
        },
    });
}
