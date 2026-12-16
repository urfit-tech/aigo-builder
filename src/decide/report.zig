const std = @import("std");
const j = @import("../json.zig");
const c = @import("common.zig");
const A = j.A;
const V = j.V;
const S = j.S;
const core = @import("../core.zig");
const result = @import("../result.zig");

pub fn plan(a: A, info: V) !V {
    var report = j.obj();
    try c.optional(a, &report, "dockerfile", j.get(info, "source"));
    try c.optional(a, &report, "stopped", j.get(info, "reason"));
    if (j.get(info, "detail") == .string) try j.put(a, &report, "detail", j.string(c.cut(j.str(info, "detail"), 1024)));
    try j.put(a, &report, "modelCalled", j.get(info, "modelCalled"));
    for ([_]S{ "inputTokens", "outputTokens" }) |key| {
        const count = j.get(info, key);
        try j.put(a, &report, key, .{ .integer = j.int(count, std.math.maxInt(i64)) });
    }
    const details = j.get(info, "details");
    const port = j.get(details, "port");
    if (j.int(port, 0) > 0) try j.put(a, &report, "port", port);
    for ([_]S{ "language", "version" }) |key| {
        const value = j.str(details, key);
        if (value.len != 0) try j.put(a, &report, key, j.string(c.cut(value, 64)));
    }
    for ([_]S{ "buildVariables", "runtimeVariables" }) |key| {
        var names = j.arr(a);
        for (j.items(j.get(details, key))) |item| {
            const name = j.text(item);
            if (c.cut(name, 256).len == name.len) try j.append(&names, item);
            if (j.items(names).len == 64) break;
        }
        if (j.items(names).len > 0) try j.put(a, &report, key, names);
    }
    return report;
}

fn step(a: A, input: V) !V {
    const state = j.str(input, "state");
    const phase: S = if (j.eq(state, "running")) "Running" else if (j.eq(state, "succeeded")) "Succeeded" else "Failed";
    var out = j.obj();
    try j.put(a, &out, "name", j.string(c.cut(j.str(input, "name"), 120)));
    try j.put(a, &out, "state", j.string(phase));
    if (j.boolean(j.get(input, "cached"))) try j.put(a, &out, "cached", .{ .bool = true });
    for ([_]S{ "startTime", "completionTime" }) |key| {
        if (c.stamp(input, key) != null) try j.put(a, &out, key, j.get(input, key));
    }
    const message = j.str(input, "message");
    if (message.len != 0) try j.put(a, &out, "message", j.string(c.cut(message, 120)));
    return out;
}

pub fn failure(a: A, reason: S, message: S) !V {
    return j.from(a, .{ .phase = "Failed", .reason = reason, .message = message });
}

pub fn initFailed(a: A, name: S, term: V, detail: V) !V {
    const message = if (detail == .string)
        detail.string
    else if (j.get(term, "message") == .string)
        j.str(term, "message")
    else if (j.get(term, "reason") == .string)
        j.str(term, "reason")
    else
        try j.fmt(a, "exit code {d}", .{j.int(j.get(term, "exitCode"), 0)});
    var status = try failure(a, if (j.eq(name, "fetch")) "SourceFailed" else "PlanFailed", message);
    const failed = try step(a, try j.from(a, .{
        .name = name,
        .state = "failed",
        .message = message,
        .startTime = j.get(term, "startedAt"),
        .completionTime = j.get(term, "finishedAt"),
    }));
    var steps = j.arr(a);
    try j.append(&steps, failed);
    try j.put(a, &status, "steps", steps);
    try j.put(a, &status, "failedStep", failed);
    return status;
}

pub fn build(a: A, message: S) !V {
    const data = result.decode(a, message) catch |err| {
        const why = switch (err) {
            error.OutOfMemory => return err,
            error.TooLong => "the termination message is longer than 4096 bytes",
            error.Digest => "the termination message reports success without a valid sha256 digest",
            error.Reason => "the termination message reports a failure without a reason",
            else => try j.fmt(a, "the termination message is not a build result: {s}", .{@errorName(err)}),
        };
        return failure(a, "InfraError", why);
    };
    var status = j.obj();
    if (j.eq(j.str(data, "result"), "succeeded")) {
        try j.put(a, &status, "phase", j.string("Succeeded"));
    } else {
        try j.put(a, &status, "phase", j.string("Failed"));
        try j.put(a, &status, "reason", j.get(data, "reason"));
    }
    for ([_]S{ "message", "tags", "planSource", "baseImages", "exposedPorts" }) |key| {
        try c.optional(a, &status, key, j.get(data, key));
    }
    try c.optional(a, &status, "imageDigest", j.get(data, "digest"));
    try c.optional(a, &status, "cacheStats", j.get(data, "cache"));
    if (core.isDigest(j.str(data, "planDigest"))) try j.put(a, &status, "planDigest", j.get(data, "planDigest"));
    const phases = j.get(data, "phases");
    if (phases == .object) {
        var durations = j.obj();
        for (phases.object.keys(), phases.object.values()) |key, value| {
            const seconds: f64 = switch (value) {
                .integer => |n| @floatFromInt(n),
                .float => |n| n,
                .number_string => |s| try std.fmt.parseFloat(f64, s),
                else => unreachable,
            };
            try j.put(a, &durations, key, j.string(try j.fmt(a, "{d:.1}s", .{seconds})));
        }
        try j.put(a, &status, "phaseDurations", durations);
    }
    const all = j.items(j.get(data, "steps"));
    const extra = all.len -| 20;
    const omitted = j.int(j.get(data, "omittedSteps"), 0) + @as(i64, @intCast(extra));
    if (omitted > 0) try j.put(a, &status, "omittedSteps", .{ .integer = omitted });
    if (all.len > 0) {
        var steps = j.arr(a);
        for (all[extra..]) |item| try j.append(&steps, try step(a, item));
        try j.put(a, &status, "steps", steps);
    }
    const failed = j.get(data, "failedStep");
    if (failed != .null) try j.put(a, &status, "failedStep", try step(a, failed));
    return status;
}

test "planner report drops oversized names, limits variable count and omits port zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [1025]u8 = @splat('x');
    var names = j.arr(a);
    try j.append(&names, j.string(long[0..257]));
    for (0..66) |_| try j.append(&names, j.string("APP"));
    const info = try result.decodeInfo(a, try j.encode(a, .{
        .modelCalled = false,
        .inputTokens = 0,
        .outputTokens = 0,
        .detail = @as(S, &long),
        .details = .{
            .port = 0,
            .version = @as(S, long[0..65]),
            .buildVariables = names,
        },
    }));
    const report = try plan(a, info);
    try std.testing.expectEqual(1024, j.str(report, "detail").len);
    try std.testing.expectEqual(64, j.str(report, "version").len);
    try std.testing.expect(j.get(report, "port") == .null);
    const kept = j.items(j.get(report, "buildVariables"));
    try std.testing.expectEqual(64, kept.len);
    try std.testing.expectEqualStrings("APP", j.text(kept[0]));
}
