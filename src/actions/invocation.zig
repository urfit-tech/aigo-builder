const std = @import("std");
const j = @import("../json.zig");
const runner = @import("runner.zig");
const Runner = runner.Runner;
const S = j.S;
const A = j.A;
const V = j.V;
const Args = std.ArrayList(S);

pub const Layout = struct {
    work: S,
    source: S,
    user: S,
    network: ?S = null,
};

pub const Variable = struct { name: S, value: S };

pub const Invocation = struct {
    args: []const S,
    env: []const Variable,
};

pub fn secrets(r: *Runner) !V {
    const bad = "secrets-json must map secret names to keys to values";
    const json = std.mem.trim(u8, r.env.get("AIGO_BUILD_SECRETS") orelse "", &std.ascii.whitespace);
    var values = if (json.len == 0) j.obj() else j.parse(r.a, json) catch return r.fail(bad, .{});
    if (values != .object) return r.fail(bad, .{});
    for (values.object.values()) |fields| {
        if (fields != .object) return r.fail(bad, .{});
        for (fields.object.values()) |value| {
            if (value != .string or std.mem.findScalar(u8, value.string, 0) != null) return r.fail(bad, .{});
        }
    }
    const key = r.env.get("AIGO_MODEL_KEY") orelse "";
    if (key.len != 0) {
        var model = values.object.get("model") orelse j.obj();
        try j.put(r.a, &model, "key", j.string(key));
        try j.put(r.a, &values, "model", model);
    }
    return values;
}

fn literal(value: V) ?S {
    if (value != .object or value.object.count() != 1) return null;
    for ([_]S{ "Raw", "Value" }) |key| {
        const v = j.get(value, key);
        if (v == .string) return v.string;
    }
    return null;
}

fn variable(r: *Runner, entry: V, values: V) !Variable {
    const name = j.str(entry, "name");
    if (!runner.shellName(name)) return error.InvalidVariable;
    const value = j.get(entry, "value");
    if (literal(value)) |v| return .{ .name = name, .value = v };
    const secret = j.get(value, "Secret");
    if (secret != .object or value.object.count() != 1) return error.InvalidVariable;
    const ref = j.str(secret, "name");
    const key = j.str(secret, "key");
    if (ref.len == 0 or key.len == 0) return error.InvalidSecretReference;
    const resolved = j.get(j.get(values, ref), key);
    if (resolved != .string) return r.fail("no value for secret {s} key {s}: pass it in secrets-json", .{ ref, key });
    return .{ .name = name, .value = resolved.string };
}

pub fn volume(a: A, host: S, path: S) !S {
    if (host.len == 0 or std.mem.findAny(u8, host, ":\r\n\x00") != null) return error.InvalidVolume;
    return j.fmt(a, "{s}:{s}", .{ host, path });
}

fn mounts(r: *Runner, args: *Args, step: V, layout: Layout) !void {
    const a = r.a;
    try args.appendSlice(a, &.{
        "-v", try volume(a, try r.join(layout.work, "workspace"), "/workspace"),
        "-v", try volume(a, layout.source, "/workspace/src:ro"),
    });
    const result = j.str(step, "result");
    if (j.eq(result, "File")) {
        try args.appendSlice(a, &.{ "-v", try volume(a, try r.join(layout.work, "termination"), "/dev/termination-log") });
    } else if (!j.eq(result, "Logs")) return error.InvalidStep;
    const list = j.get(step, "mounts");
    if (list != .array) return error.InvalidStep;
    for (j.items(list)) |mount| {
        const name = j.text(mount);
        const pair: [2]S = if (j.eq(name, "RegistryAuth"))
            .{ "auth", "/etc/aigo-builder/registry:ro" }
        else if (j.eq(name, "BuildPlan"))
            .{ "build-plan", "/etc/aigo-builder/build-plan:ro" }
        else if (j.eq(name, "BuildkitSocket"))
            .{ "socket", "/run/buildkit" }
        else
            return r.fail("a step reads {s}, which a runner does not provide", .{name});
        try args.appendSlice(a, &.{ "-v", try volume(a, try r.join(layout.work, pair[0]), pair[1]) });
    }
}

fn command(r: *Runner, args: *Args, step: V) !void {
    const image = j.str(step, "image");
    if (!validImage(image)) return error.InvalidStepImage;
    const cmd = j.get(step, "command");
    const extra = j.get(step, "args");
    if (cmd != .array or extra != .array or j.items(cmd).len == 0) return error.InvalidStep;
    const words = try std.mem.concat(r.a, V, &.{ j.items(cmd), j.items(extra) });
    const text = try r.a.alloc(S, words.len);
    var wrapped = false;
    for (words, text) |word, *out| {
        if (literal(word)) |v| {
            out.* = v;
        } else {
            const env = j.get(word, "Env");
            if (env != .object or word.object.count() != 1 or j.get(env, "prefix") != .string)
                return error.InvalidStep;
            wrapped = true;
            out.* = j.str(env, "prefix");
        }
    }
    if (!wrapped) {
        try args.appendSlice(r.a, &.{ "--entrypoint", text[0], image });
        try args.appendSlice(r.a, text[1..]);
        return;
    }
    // The shell expands only positional parameters and validated variable names.
    var script: std.ArrayList(u8) = .empty;
    try script.appendSlice(r.a, "set --");
    for (words, 1..) |word, index| {
        try script.print(r.a, " \"${{{d}}}", .{index});
        const env = j.get(word, "Env");
        if (env != .null) {
            const name = j.str(env, "var");
            if (!runner.shellName(name)) return r.fail("variable `{s}` is not a shell name", .{name});
            try script.print(r.a, "${{{s}}}", .{name});
        }
        try script.append(r.a, '"');
    }
    try script.appendSlice(r.a, "\nexec \"$@\"\n");
    try args.appendSlice(r.a, &.{ "--entrypoint", "sh", image, "-c", script.items, "aigo" });
    try args.appendSlice(r.a, text);
}

pub fn validImage(image: S) bool {
    return image.len != 0 and image[0] != '-' and std.mem.findAny(u8, image, "\x00 \t\r\n") == null;
}

pub fn render(r: *Runner, step: V, layout: Layout, values: V) !Invocation {
    const a = r.a;
    var args: Args = .empty;
    try args.appendSlice(a, &.{
        "run",        "--rm", "--user",         layout.user,         "--read-only", "--tmpfs", "/tmp:exec",
        "--cap-drop", "ALL",  "--security-opt", "no-new-privileges",
    });
    if (layout.network) |network| try args.appendSlice(a, &.{ "--network", network });
    const entries = j.get(step, "env");
    if (entries != .array) return error.InvalidStep;
    const env = try a.alloc(Variable, j.items(entries).len);
    for (j.items(entries), env) |entry, *item| {
        item.* = try variable(r, entry, values);
        try args.appendSlice(a, &.{ "-e", item.name });
    }
    try mounts(r, &args, step, layout);
    try command(r, &args, step);
    return .{ .args = args.items, .env = env };
}

const fixture = Layout{
    .work = "/runner/aigo-1",
    .source = "/runner/app",
    .user = "1001:118",
    .network = "container:registry",
};

test "values reach the step by name only and the runner provides isolated mounts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = Runner{ .a = a, .io = t.io, .env = &env };
    var step = try j.parse(a,
        \\{"image":"planner","command":[{"Raw":"aigo-builder-job"},{"Raw":"build"}],
        \\"args":[{"Value":"$(HOME)"}],"result":"File",
        \\"env":[{"name":"HOME","value":{"Raw":"/tmp"}},
        \\{"name":"AIGO_SECRET_TOKEN","value":{"Secret":{"name":"npm","key":"token"}}}],
        \\"mounts":["BuildkitSocket","RegistryAuth","BuildPlan"]}
    );
    try t.expectError(error.Failure, render(&r, step, fixture, j.obj()));
    try t.expectEqualStrings("no value for secret npm key token: pass it in secrets-json", r.failure.?);
    try env.put("AIGO_BUILD_SECRETS", "{\"npm\":{\"token\":\"synthetic\"},\"model\":{\"key\":\"old\"}}");
    try env.put("AIGO_MODEL_KEY", "override");
    const values = try secrets(&r);
    try t.expectEqualStrings("override", j.text(j.path(values, "model.key")));
    const invocation = try render(&r, step, fixture, values);
    try t.expectEqualStrings("synthetic", invocation.env[1].value);
    const actual = try std.mem.join(a, " ", invocation.args);
    try t.expectEqualStrings("run --rm --user 1001:118 --read-only --tmpfs /tmp:exec --cap-drop ALL --security-opt " ++
        "no-new-privileges --network container:registry -e HOME -e AIGO_SECRET_TOKEN " ++
        "-v /runner/aigo-1/workspace:/workspace -v /runner/app:/workspace/src:ro " ++
        "-v /runner/aigo-1/termination:/dev/termination-log " ++
        "-v /runner/aigo-1/socket:/run/buildkit " ++
        "-v /runner/aigo-1/auth:/etc/aigo-builder/registry:ro " ++
        "-v /runner/aigo-1/build-plan:/etc/aigo-builder/build-plan:ro " ++
        "--entrypoint aigo-builder-job planner build $(HOME)", actual);
    for ([_]S{ "GitCredentials", "BuildkitTls", "ModelToken" }) |mount| {
        try j.set(a, &step, "mounts", [_]S{mount});
        try t.expectError(error.Failure, render(&r, step, fixture, values));
    }
    for ([_]S{ "[]", "null", "{", "{\"key\":1}", "{\"s\":{\"k\":2}}", "{\"s\":{\"k\":\"\\u0000\"}}" }) |bad| {
        try env.put("AIGO_BUILD_SECRETS", bad);
        try t.expectError(error.Failure, secrets(&r));
    }
}

test "the wrapper expands references once and rejects invalid shell names" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = Runner{ .a = a, .io = t.io, .env = &env };
    var step = try j.parse(a,
        \\{"image":"planner","command":[{"Raw":"printf"},{"Raw":"[%s]"}],
        \\"args":[{"Value":"a b"},{"Env":{"prefix":"NODE_ENV=","var":"AIGO_SECRET_NODE_ENV"}}],
        \\"result":"Logs","mounts":[],"env":[]}
    );
    const args = (try render(&r, step, fixture, j.obj())).args;
    const pos = for (args, 0..) |arg, i| {
        if (j.eq(arg, "planner")) break i;
    } else return error.NoImage;
    try t.expectEqualStrings("sh", args[pos - 1]);
    try t.expectEqualStrings("-c", args[pos + 1]);
    try t.expectEqualStrings("aigo", args[pos + 3]);
    try env.put("AIGO_SECRET_NODE_ENV", "production $(printf value) \"*\"");
    const result = try std.process.run(a, t.io, .{
        .argv = try std.mem.concat(a, S, &.{ &.{"/bin/sh"}, args[pos + 1 ..] }),
        .environ_map = &env,
    });
    try t.expect(result.term.success());
    try t.expectEqualStrings("[a b][NODE_ENV=production $(printf value) \"*\"]", result.stdout);
    try j.set(a, &step, "args", .{.{ .Env = .{ .prefix = "", .@"var" = "A;bad" } }});
    try t.expectError(error.Failure, render(&r, step, fixture, j.obj()));
}
