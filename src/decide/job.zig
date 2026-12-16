const std = @import("std");
const j = @import("../json.zig");
const c = @import("common.zig");
const A = j.A;
const V = j.V;
const S = j.S;
const core = @import("../core.zig");
const result = @import("../result.zig");
const report = @import("report.zig");

pub fn controls(run: V, job: V) bool {
    const uid = j.path(run, "metadata.uid");
    if (uid == .null) return false;
    for (j.items(j.path(job, "metadata.ownerReferences"))) |owner| {
        if (j.boolean(j.get(owner, "controller")) and j.equal(uid, j.get(owner, "uid"))) return true;
    }
    return false;
}

pub fn recorded(a: A, status: V, job: V) !V {
    var out = try c.copy(a, status);
    if (j.get(status, "jobRef") != .null) return out;
    try c.optional(a, &out, "jobRef", j.path(job, "metadata.name"));
    try c.optional(a, &out, "startTime", j.path(job, "metadata.creationTimestamp"));
    return out;
}

fn condition(job: V, kind: S) ?S {
    for (j.items(j.path(job, "status.conditions"))) |entry| {
        if (j.eq(j.str(entry, "type"), kind) and j.eq(j.str(entry, "status"), "True")) return j.str(entry, "reason");
    }
    return null;
}

pub fn previousRunning(jobs: []const V, pods: []const V, run: S) ?S {
    for (jobs) |job| {
        const name = c.field(job, "metadata.name");
        if (name.len != 0 and !j.eq(name, run) and condition(job, "Complete") == null and condition(job, "Failed") == null) return name;
    }
    for (pods) |pod| {
        const name = j.str(j.path(pod, "metadata.labels"), c.prefix ++ "buildrun");
        const phase = c.field(pod, "status.phase");
        if (name.len != 0 and !j.eq(name, run) and !j.eq(phase, "Failed") and !j.eq(phase, "Succeeded")) return name;
    }
    return null;
}

pub fn fromJob(a: A, status: V, job: V) !V {
    var out = try c.copy(a, status);
    try c.optional(a, &out, "builder", j.get(j.path(job, "metadata.labels"), c.prefix ++ "builder"));
    try c.optional(a, &out, "image", c.annotation(job, "image"));
    const digest = c.annotation(job, "saved-plan");
    if (core.isDigest(j.text(digest))) {
        try j.put(a, &out, "planDigest", digest);
        try j.put(a, &out, "planSource", j.string("saved"));
    }
    return out;
}

pub fn modelAuth(builder_spec: V, restores_plan: bool) V {
    if (restores_plan or !j.eq(j.str(builder_spec, "type"), "agent")) return .null;
    return j.path(builder_spec, "agent.model.auth");
}

pub fn modelKey(a: A, ref: V, namespace: S, secret: V) !?c.Refusal {
    const name = j.str(ref, "name");
    const key = j.str(ref, "key");
    if (secret == .null) return .{
        .reason = "ModelKeyMissing",
        .message = try j.fmt(a, "no Secret `{s}` in `{s}` for the model API key", .{ name, namespace }),
    };
    if (j.str(j.get(secret, "data"), key).len == 0) return .{
        .reason = "ModelKeyMissing",
        .message = try j.fmt(a, "Secret `{s}` has no key `{s}` with the model API key", .{ name, key }),
    };
    return null;
}

pub fn modelServiceAccount(a: A, name: S, namespace: S, found: bool) !?c.Refusal {
    if (found) return null;
    return .{
        .reason = "ModelKeyMissing",
        .message = try j.fmt(a, "no ServiceAccount `{s}` in `{s}` for the model token", .{ name, namespace }),
    };
}

pub const Observed = union(enum) { running: S, finished: V };

fn containerState(containers: []const V, name: S) V {
    for (containers) |container| {
        if (j.eq(j.str(container, "name"), name)) return j.get(container, "state");
    }
    return .null;
}

fn started(state: V) bool {
    return j.get(state, "running") != .null or j.get(state, "terminated") != .null;
}

fn finishedStatus(a: A, failed: ?S, init: []const V, message: V, info: V) !V {
    if (failed) |reason| {
        if (j.eq(reason, "DeadlineExceeded")) return report.failure(a, "Timeout", "the build ran past its deadline");
        for ([_]S{ "fetch", "plan" }) |name| {
            const term = j.get(containerState(init, name), "terminated");
            if (j.int(j.get(term, "exitCode"), 0) == 0) continue;
            return report.initFailed(a, name, term, if (j.eq(name, "plan")) j.get(info, "detail") else .null);
        }
    }
    if (message == .string) return report.build(a, message.string);
    const why = if (failed) |reason| try j.fmt(a, "the Job failed: {s}", .{reason}) else "the Job completed but its Pod and result are gone";
    return report.failure(a, "InfraError", why);
}

pub fn observe(a: A, job: V, pod: V) !Observed {
    const init = j.items(j.path(pod, "status.initContainerStatuses"));
    const build = containerState(j.items(j.path(pod, "status.containerStatuses")), "build");
    const complete = condition(job, "Complete") != null;
    const failed = if (complete) null else condition(job, "Failed");
    if (!complete and failed == null) {
        if (started(build)) return .{ .running = "Building" };
        for (init) |container| {
            if (started(j.get(container, "state"))) return .{ .running = "Planning" };
        }
        return .{ .running = "Pending" };
    }
    const plan = j.path(containerState(init, "plan"), "terminated.message");
    const info: V = if (plan == .string) result.decodeInfo(a, plan.string) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => .null,
    } else .null;
    var status = try finishedStatus(a, failed, init, j.path(build, "terminated.message"), info);
    if (info != .null) try j.put(a, &status, "plan", try report.plan(a, info));
    return .{ .finished = status };
}

const testing = std.testing;
const f = @import("fixtures.zig");

test "controller UID governs adoption, status recording and saved-plan metadata" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const job = try j.from(a, .{ .metadata = .{
        .name = "api-1",
        .creationTimestamp = "1970-01-01T00:00:03Z",
        .ownerReferences = .{ .{ .uid = "old", .controller = false }, .{ .uid = "current", .controller = true } },
        .annotations = .{ .@"builder.aigo.dev/image" = "host/team/api", .@"builder.aigo.dev/saved-plan" = f.plan_digest },
        .labels = .{ .@"builder.aigo.dev/builder" = "agent" },
    } });
    try testing.expect(controls(try j.from(a, .{ .metadata = .{ .uid = "current" } }), job));
    try testing.expect(!controls(try j.from(a, .{ .metadata = .{ .uid = "old" } }), job));
    try testing.expect(!controls(.null, job));
    const adopted = try recorded(a, .null, job);
    try testing.expectEqualStrings("api-1", j.str(adopted, "jobRef"));
    try testing.expectEqual(3, c.stamp(adopted, "startTime").?);
    const existing = try j.from(a, .{ .jobRef = "api-1", .buildkitdInstance = "daemon-0" });
    try testing.expect(j.equal(existing, try recorded(a, existing, job)));
    const status = try fromJob(a, adopted, job);
    try testing.expectEqualStrings("agent", j.str(status, "builder"));
    try testing.expectEqualStrings("host/team/api", j.str(status, "image"));
    try testing.expectEqualStrings("saved", j.str(status, "planSource"));
    try testing.expectEqualStrings(f.plan_digest, j.str(status, "planDigest"));
    try testing.expect(j.get(adopted, "planDigest") == .null);
}

test "replacement waits for the previous Job and Pod to stop" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var previous = try j.parse(a,
        \\{"metadata":{"name":"old","labels":{"builder.aigo.dev/buildrun":"old"}}}
    );
    try testing.expect(previousRunning(&.{previous}, &.{previous}, "old") == null);
    try testing.expectEqualStrings("old", previousRunning(&.{previous}, &.{}, "new").?);
    try j.set(a, &previous, "status", .{ .conditions = .{.{ .type = "Complete", .status = "True" }} });
    try testing.expect(previousRunning(&.{previous}, &.{}, "new") == null);
    try testing.expectEqualStrings("old", previousRunning(&.{}, &.{previous}, "new").?);
    try j.set(a, &previous, "status", .{ .phase = "Failed" });
    try testing.expect(previousRunning(&.{}, &.{previous}, "new") == null);
}

test "model references apply to fresh agent plans and require a nonempty key or existing service account" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const builder = try j.parse(a,
        \\{"type":"agent","agent":{"model":{"auth":{"type":"apiKey","apiKey":{"name":"model","key":"api.key"}}}}}
    );
    try testing.expect(modelAuth(builder, true) == .null);
    try testing.expect(modelAuth(try j.from(a, .{ .type = "dockerfile" }), false) == .null);
    const ref = j.get(modelAuth(builder, false), "apiKey");
    try testing.expectEqualStrings("ModelKeyMissing", (try modelKey(a, ref, "team", .null)).?.reason);
    try testing.expect(try modelKey(a, ref, "team", try j.from(a, .{ .data = .{ .@"api.key" = "" } })) != null);
    try testing.expect(try modelKey(a, ref, "team", try j.from(a, .{ .data = .{ .@"api.key" = "YQ==" } })) == null);
    try testing.expect(try modelServiceAccount(a, "actor", "team", true) == null);
    try testing.expectEqualStrings("ModelKeyMissing", (try modelServiceAccount(a, "actor", "team", false)).?.reason);
}

fn jobWith(a: A, kind: S, reason: S) !V {
    return j.from(a, .{ .status = .{ .conditions = .{.{ .type = kind, .status = "True", .reason = reason }} } });
}

fn podWith(a: A, name: S, code: i32, message: ?S) !V {
    const container = .{ .name = name, .state = .{ .terminated = .{
        .exitCode = code,
        .message = message,
        .startedAt = "1970-01-01T00:00:01Z",
        .finishedAt = "1970-01-01T00:00:02Z",
    } } };
    if (j.eq(name, "build")) return j.from(a, .{ .status = .{ .containerStatuses = .{container} } });
    return j.from(a, .{ .status = .{ .initContainerStatuses = .{container} } });
}

test "running phases wait for terminal Job conditions and classify missing or invalid results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const complete = try jobWith(a, "Complete", "");
    const failed = try jobWith(a, "Failed", "BackoffLimitExceeded");
    try testing.expectEqualStrings("Pending", (try observe(a, .null, .null)).running);
    const fetch = try podWith(a, "fetch", 1, "no source");
    try testing.expectEqualStrings("Planning", (try observe(a, .null, fetch)).running);
    const build = try podWith(a, "build", 1,
        \\{"result":"failed","reason":"BuildFailed","message":"denied"}
    );
    try testing.expectEqualStrings("Building", (try observe(a, .null, build)).running);
    const failure = (try observe(a, failed, build)).finished;
    try testing.expectEqualStrings("BuildFailed", j.str(failure, "reason"));
    try testing.expectEqualStrings("denied", j.str(failure, "message"));
    const timeout = try jobWith(a, "Failed", "DeadlineExceeded");
    try testing.expectEqualStrings("Timeout", j.str((try observe(a, timeout, fetch)).finished, "reason"));
    try testing.expectEqualStrings("InfraError", j.str((try observe(a, failed, .null)).finished, "reason"));
    try testing.expectEqualStrings("InfraError", j.str((try observe(a, complete, .null)).finished, "reason"));
    const invalid = try podWith(a, "build", 0,
        \\{"result":"succeeded"}
    );
    try testing.expect(f.has(j.str((try observe(a, complete, invalid)).finished, "message"), "valid sha256 digest"));
    const malformed = try podWith(a, "build", 0, "bad result");
    try testing.expectEqualStrings("InfraError", j.str((try observe(a, complete, malformed)).finished, "reason"));
}

test "init failures preserve failed step and report planner detail in place of raw JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const failed = try jobWith(a, "Failed", "BackoffLimitExceeded");
    const fetch = (try observe(a, failed, try podWith(a, "fetch", 1, "no source"))).finished;
    try testing.expectEqualStrings("SourceFailed", j.str(fetch, "reason"));
    try testing.expectEqualStrings("Failed", c.field(fetch, "failedStep.state"));
    try testing.expectEqualStrings("no source", c.field(fetch, "failedStep.message"));
    try testing.expectEqual(1, c.stamp(fetch, "failedStep.startTime").?);
    try testing.expect(j.equal(j.get(fetch, "failedStep"), j.items(j.get(fetch, "steps"))[0]));
    const plan = try podWith(a, "plan", 1,
        \\{"reason":"NeedsBuildVariable","detail":"set NAME","modelCalled":true,"inputTokens":12,"outputTokens":20}
    );
    const stopped = (try observe(a, failed, plan)).finished;
    try testing.expectEqualStrings("PlanFailed", j.str(stopped, "reason"));
    try testing.expectEqualStrings("NeedsBuildVariable", c.field(stopped, "plan.stopped"));
    try testing.expectEqualStrings("set NAME", c.field(stopped, "failedStep.message"));
    try testing.expectEqualStrings("set NAME", j.str(stopped, "message"));
    const missing = (try observe(a, failed, try podWith(a, "plan", 2, null))).finished;
    try testing.expectEqualStrings("exit code 2", j.str(missing, "message"));
    try testing.expect(j.get(missing, "plan") == .null);
}

test "complete Job carries plan report, digest, durations, ports and cache statistics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const message = try j.encode(a, .{
        .result = "succeeded",
        .digest = f.digest,
        .planDigest = f.plan_digest,
        .planSource = "generated",
        .tags = .{"v1"},
        .exposedPorts = .{"3000/tcp"},
        .baseImages = .{"base"},
        .phases = .{ .fetch = 2, .build = 3.76 },
        .cache = .{ .total = 3, .cached = 2 },
    });
    const main = try podWith(a, "build", 0, message);
    const plan = try podWith(a, "plan", 0,
        \\{"source":"agent","modelCalled":true,"inputTokens":18446744073709551615,"outputTokens":12,
        \\ "details":{"language":"node","version":"24","port":3000,"buildVariables":["X"],"runtimeVariables":["Y"]}}
    );
    var pod_status = j.obj();
    try j.put(a, &pod_status, "containerStatuses", j.path(main, "status.containerStatuses"));
    try j.put(a, &pod_status, "initContainerStatuses", j.path(plan, "status.initContainerStatuses"));
    const pod = try j.from(a, .{ .status = pod_status });
    const status = (try observe(a, try jobWith(a, "Complete", ""), pod)).finished;
    try testing.expectEqualStrings("Succeeded", j.str(status, "phase"));
    try testing.expectEqualStrings(f.digest, j.str(status, "imageDigest"));
    try testing.expectEqualStrings(f.plan_digest, j.str(status, "planDigest"));
    try testing.expectEqualStrings("generated", j.str(status, "planSource"));
    try testing.expectEqualStrings("agent", c.field(status, "plan.dockerfile"));
    try testing.expectEqualStrings("node", c.field(status, "plan.language"));
    try testing.expectEqual(3000, j.path(status, "plan.port").integer);
    try testing.expectEqual(std.math.maxInt(i64), j.path(status, "plan.inputTokens").integer);
    try testing.expectEqualStrings("X", j.text(j.items(j.path(status, "plan.buildVariables"))[0]));
    try testing.expectEqualStrings("3000/tcp", j.text(j.items(j.get(status, "exposedPorts"))[0]));
    try testing.expectEqualStrings("2.0s", c.field(status, "phaseDurations.fetch"));
    try testing.expectEqualStrings("3.8s", c.field(status, "phaseDurations.build"));
    try testing.expectEqual(2, j.path(status, "cacheStats.cached").integer);
}

test "result keeps last twenty steps and bounds multibyte step text independently of failed step" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var steps = j.arr(a);
    for (0..25) |index| {
        try j.append(&steps, try j.from(a, .{ .name = try j.fmt(a, "{d}", .{index}), .state = "succeeded", .cached = true }));
    }
    var long: [450]u8 = undefined;
    for (0..150) |i| @memcpy(long[i * 3 ..][0..3], "錯");
    const text: S = &long;
    const message = try j.encode(a, .{
        .result = "failed",
        .reason = "BuildFailed",
        .steps = steps,
        .omittedSteps = 3,
        .failedStep = .{ .name = text, .message = text, .state = "failed", .startTime = "invalid" },
    });
    const status = (try observe(a, try jobWith(a, "Failed", ""), try podWith(a, "build", 1, message))).finished;
    const kept = j.items(j.get(status, "steps"));
    try testing.expectEqual(20, kept.len);
    try testing.expectEqualStrings("5", j.str(kept[0], "name"));
    try testing.expectEqualStrings("Succeeded", j.str(kept[0], "state"));
    try testing.expect(j.boolean(j.get(kept[0], "cached")));
    try testing.expectEqual(8, j.get(status, "omittedSteps").integer);
    try testing.expectEqualStrings(text[0..360], c.field(status, "failedStep.name"));
    try testing.expectEqualStrings(text[0..360], c.field(status, "failedStep.message"));
    try testing.expect(j.path(status, "failedStep.startTime") == .null);
}
