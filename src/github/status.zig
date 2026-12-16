const std = @import("std");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const core = @import("../core.zig");
const auth = @import("auth.zig");
const A = j.A;
const S = j.S;
const V = j.V;

pub fn truncate(value: S, limit: usize) S {
    const view = std.unicode.Utf8View.init(value) catch return "";
    var it = view.iterator();
    return it.peek(limit);
}

fn failedDescription(a: A, reason: S, step: S) !S {
    if (j.eq(reason, "BuildFailed")) {
        return if (step.len != 0) j.fmt(a, "Build failed: {s}", .{step}) else "Build failed";
    }
    const descriptions = [_][2]S{
        .{ "PlanFailed", "Planning failed" },
        .{ "SourceFailed", "Could not fetch the source" },
        .{ "OutOfMemory", "Ran out of memory" },
        .{ "Timeout", "Timed out" },
        .{ "Cancelled", "Cancelled" },
        .{ "RegistryCredentialsMissing", "Registry credentials missing" },
        .{ "ModelKeyMissing", "Model key missing" },
        .{ "BuildkitdNotStarted", "buildkitd did not start" },
    };
    for (descriptions) |pair| if (j.eq(reason, pair[0])) return pair[1];
    return "Build infrastructure failed";
}

pub fn body(a: A, build: V, status: V) !S {
    const phase = j.str(status, "phase");
    const reason = j.str(status, "reason");
    const details = kube.annotation(build, core.group ++ "/details-url");
    var state: S = "pending";
    var description: S = "Building";
    if (j.eq(phase, "Succeeded")) {
        state = "success";
        description = try j.fmt(a, "Built and pushed {s}", .{kube.name(build)});
    } else if (j.eq(phase, "Failed") or j.eq(phase, "Cancelled")) {
        state = if (j.eq(reason, "BuildFailed") or j.eq(reason, "PlanFailed")) "failure" else "error";
        description = try failedDescription(a, reason, j.text(j.path(status, "failedStep.name")));
    }
    return j.encode(a, .{
        .state = state,
        .context = try j.fmt(a, core.manager ++ "/{s}/{s}", .{ kube.ns(build), kube.name(build) }),
        .description = truncate(description, 140),
        .target_url = if (auth.webUri(details) != null) @as(?S, details) else null,
    });
}

test "pending and terminal statuses expose short descriptions and only web details URLs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const build = try j.from(a, .{ .metadata = .{
        .name = "api",
        .namespace = "team",
        .annotations = .{ .@"builder.aigo.dev/details-url" = "https://example.test/app?tab=builds" },
    } });
    const cases = [_][4]S{
        .{ "Pending", "", "pending", "Building" },
        .{ "Planning", "", "pending", "Building" },
        .{ "Succeeded", "", "success", "Built and pushed api" },
        .{ "Failed", "BuildFailed", "failure", "Build failed: run" },
        .{ "Failed", "PlanFailed", "failure", "Planning failed" },
        .{ "Failed", "SourceFailed", "error", "Could not fetch the source" },
        .{ "Failed", "OutOfMemory", "error", "Ran out of memory" },
        .{ "Failed", "Timeout", "error", "Timed out" },
        .{ "Cancelled", "Cancelled", "error", "Cancelled" },
        .{ "Failed", "RegistryCredentialsMissing", "error", "Registry credentials missing" },
        .{ "Failed", "ModelKeyMissing", "error", "Model key missing" },
        .{ "Failed", "BuildkitdNotStarted", "error", "buildkitd did not start" },
        .{ "Failed", "InfraError", "error", "Build infrastructure failed" },
    };
    for (cases) |case| {
        const status = try j.from(a, .{
            .phase = case[0],
            .reason = case[1],
            .failedStep = .{ .name = "run" },
            .message = "unused",
        });
        const actual = try j.parse(a, try body(a, build, status));
        try t.expect(j.equal(actual, try j.from(a, .{
            .state = case[2],
            .description = case[3],
            .context = "aigo-builder/team/api",
            .target_url = "https://example.test/app?tab=builds",
        })));
    }
    try t.expectEqualStrings("Build failed", try failedDescription(a, "BuildFailed", ""));
    const long = try std.mem.join(a, "", &@as([200]S, @splat("é")));
    try t.expectEqualStrings(long[0..280], truncate(long, 140));
    for ([_]S{ "", "ftp://host/app", "/app", "javascript:alert(1)", "https:///app", "http://host/\r\n" }) |bad| {
        const other = try j.from(a, .{ .metadata = .{ .annotations = .{ .@"builder.aigo.dev/details-url" = bad } } });
        try t.expect(!((try j.parse(a, try body(a, other, .null))).object.contains("target_url")));
    }
}
