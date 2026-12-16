const std = @import("std");
const j = @import("../json.zig");
const c = @import("common.zig");
const A = j.A;
const V = j.V;
const S = j.S;
const buildkitd = @import("../buildkitd.zig");
const holdsSlot = @import("capacity.zig").holdsSlot;

pub const Cause = struct { since: i64, message: S };
pub const DaemonWait = union(enum) { waiting: S, failed: V };

pub fn unschedulable(pod: V) ?Cause {
    for (j.items(j.path(pod, "status.conditions"))) |condition| {
        if (j.eq(j.str(condition, "type"), "PodScheduled") and
            j.eq(j.str(condition, "status"), "False") and
            j.eq(j.str(condition, "reason"), "Unschedulable"))
        {
            return .{
                .since = c.stamp(condition, "lastTransitionTime") orelse return null,
                .message = j.str(condition, "message"),
            };
        }
    }
    return null;
}

pub fn notReadySince(pod: V) ?i64 {
    for (j.items(j.path(pod, "status.conditions"))) |condition| {
        if (!j.eq(j.str(condition, "type"), "Ready")) continue;
        if (j.eq(j.str(condition, "status"), "True")) return null;
        return c.stamp(condition, "lastTransitionTime") orelse c.created(pod);
    }
    return c.created(pod);
}

fn lastSeen(event: V) i64 {
    return c.stamp(event, "series.lastObservedTime") orelse c.stamp(event, "lastTimestamp") orelse
        c.stamp(event, "eventTime") orelse c.order(c.created(event));
}

fn cause(a: A, item: V) !?S {
    const reason = j.get(item, "reason");
    const message = j.get(item, "message");
    const text = if (reason == .string and message == .string)
        try j.fmt(a, "{s}: {s}", .{ reason.string, message.string })
    else if (reason == .string)
        reason.string
    else if (message == .string)
        message.string
    else
        return null;
    return c.cut(text, 1024);
}

fn aboutPod(pod: V, event: V, since: i64) bool {
    const obj = j.get(event, "involvedObject");
    const kind = j.str(obj, "kind");
    if (j.eq(kind, "Pod")) {
        const uid = j.path(pod, "metadata.uid");
        return uid == .string and j.equal(uid, j.get(obj, "uid"));
    }
    if (!j.eq(kind, "PersistentVolumeClaim") or lastSeen(event) < since or j.get(obj, "name") == .null) return false;
    for (j.items(j.path(pod, "spec.volumes"))) |volume| {
        if (j.equal(j.path(volume, "persistentVolumeClaim.claimName"), j.get(obj, "name"))) return true;
    }
    return false;
}

pub fn startCause(a: A, pod: V, events: []const V, since: i64) !?S {
    var newest: V = .null;
    for (events) |event| {
        if (!j.eq(j.str(event, "type"), "Warning") or !aboutPod(pod, event, since)) continue;
        if (lastSeen(event) >= lastSeen(newest)) newest = event;
    }
    if (newest != .null) return cause(a, newest);
    for ([_]S{ "status.initContainerStatuses", "status.containerStatuses" }) |path| {
        for (j.items(j.path(pod, path))) |container| {
            const waiting = j.path(container, "state.waiting");
            const reason = j.str(waiting, "reason");
            if (reason.len == 0 or j.eq(reason, "ContainerCreating") or j.eq(reason, "PodInitializing")) continue;
            return cause(a, waiting);
        }
    }
    return null;
}

pub fn missingPod(a: A, set: V, events: []const V) !?Cause {
    const uid = j.path(set, "metadata.uid");
    if (uid != .string) return null;
    var newest: V = .null;
    for (events) |event| {
        if (!j.eq(j.str(event, "type"), "Warning") or
            !j.eq(c.field(event, "involvedObject.kind"), "StatefulSet") or
            !j.equal(j.path(event, "involvedObject.uid"), uid)) continue;
        if (lastSeen(event) >= lastSeen(newest)) newest = event;
    }
    var since = c.stamp(newest, "firstTimestamp") orelse c.stamp(newest, "eventTime") orelse c.created(newest) orelse return null;
    for (j.items(j.path(set, "metadata.managedFields"))) |field| {
        if (j.eq(j.str(field, "manager"), @import("../core.zig").manager) and j.eq(j.str(field, "operation"), "Apply")) {
            since = @max(since, c.stamp(field, "time") orelse continue);
            break;
        }
    }
    return .{ .since = since, .message = try cause(a, newest) orelse return null };
}

fn friendly(a: A, duration: u64) !S {
    if (duration == 0) return "0s";
    var buffer: [96]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var remaining = duration;
    const units = [_]u64{ std.time.ns_per_hour, std.time.ns_per_min, std.time.ns_per_s, std.time.ns_per_ms, std.time.ns_per_us, 1 };
    for (units, [_]S{ "h", "m", "s", "ms", "µs", "ns" }) |unit, suffix| {
        if (remaining < unit) continue;
        if (remaining != duration) try writer.writeByte(' ');
        try writer.print("{d}{s}", .{ remaining / unit, suffix });
        remaining %= unit;
    }
    return a.dupe(u8, writer.buffered());
}

pub fn daemonNotReady(a: A, pod: S, since: i64, detail: ?S, now: i64, deadline: u64) !DaemonWait {
    const suffix = if (detail) |why| try j.fmt(a, ": {s}", .{why}) else "";
    if (now >= since and c.elapsed(now, since) >= deadline) {
        const msg = try j.fmt(a, "buildkitd did not start: {s} has not been ready for {s}{s}", .{ pod, try friendly(a, deadline), suffix });
        return .{ .failed = try j.from(a, .{ .phase = "Failed", .reason = "BuildkitdNotStarted", .message = msg }) };
    }
    return .{ .waiting = try j.fmt(a, "waiting for {s} to be ready{s}", .{ pod, suffix }) };
}

pub fn oomKilled(pod: V, since: ?i64) bool {
    for ([_]S{ "status.containerStatuses", "status.initContainerStatuses" }) |path| {
        for (j.items(j.path(pod, path))) |container| {
            for ([_]S{ "state.terminated", "lastState.terminated" }) |key| {
                const term = j.path(container, key);
                if (!j.eq(j.str(term, "reason"), "OOMKilled")) continue;
                const at = c.stamp(term, "finishedAt") orelse return true;
                if (since == null or at >= since.?) return true;
            }
        }
    }
    return false;
}

pub fn daemonOutOfMemory(a: A, running: ?S, wanted: ?S, idle_after: u64) !S {
    const prefix = "buildkitd was killed for using more memory than its limit; ";
    const applies = try j.fmt(a, "A new limit applies once buildkitd has been idle for {s} and is replaced.", .{try friendly(a, idle_after)});
    if (running != null and wanted != null and buildkitd.exceeds(wanted.?, running.?)) {
        return j.fmt(a, prefix ++ "it still has the old limit of {s}, and the namespace's settings give a new buildkitd {s}. {s}", .{ running.?, wanted.?, applies });
    }
    return j.fmt(a, prefix ++ "raise " ++ c.prefix ++ "build-memory on the namespace or the controller's --buildkitd-memory-limit. {s}", .{applies});
}

fn activity(run: V) i64 {
    return @max(c.order(c.created(run)), c.order(c.stamp(run, "status.completionTime")));
}

fn quiet(last: i64, now: i64, after: u64) bool {
    return last == std.math.minInt(i64) or c.elapsed(now, last) >= after;
}

pub fn idle(runs: []const V, now: i64, after: u64) bool {
    var last: i64 = std.math.minInt(i64);
    for (runs) |run| {
        if (!c.finished(run)) return false;
        last = @max(last, activity(run));
    }
    return quiet(last, now, after);
}

pub fn idlest(up: []const S, runs: []const V, mine: S, now: i64, quiet_for: u64) ?S {
    var best: ?S = null;
    var oldest: i64 = std.math.maxInt(i64);
    namespaces: for (up) |ns| {
        if (j.eq(ns, mine)) continue;
        var last: i64 = std.math.minInt(i64);
        for (runs) |run| {
            if (!j.eq(c.field(run, "metadata.namespace"), ns)) continue;
            if (holdsSlot(run)) continue :namespaces;
            last = @max(last, activity(run));
        }
        if (last < oldest and quiet(last, now, quiet_for)) {
            best = ns;
            oldest = last;
        }
    }
    return best;
}

const testing = std.testing;
const f = @import("fixtures.zig");

test "scheduler condition, readiness transition and fallback to creation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pod = try j.parse(a,
        \\{"metadata":{"uid":"p","creationTimestamp":"1970-01-01T00:00:01Z"},
        \\ "status":{"conditions":[
        \\ {"type":"PodScheduled","status":"False","reason":"Unschedulable","message":"no capacity","lastTransitionTime":"1970-01-01T00:00:02Z"},
        \\ {"type":"Ready","status":"False","lastTransitionTime":"1970-01-01T00:00:04Z"}]}}
    );
    try testing.expectEqual(2, unschedulable(pod).?.since);
    try testing.expectEqualStrings("no capacity", unschedulable(pod).?.message);
    try testing.expectEqual(4, notReadySince(pod).?);
    try j.set(a, &pod, "status", .{ .conditions = .{.{ .type = "Ready", .status = "True" }} });
    try testing.expect(notReadySince(pod) == null and unschedulable(pod) == null);
    j.remove(&pod, "status");
    try testing.expectEqual(1, notReadySince(pod).?);
}

test "startup quotes newest relevant Pod or current claim warning, then fails exactly at deadline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pod = try j.parse(a,
        \\{"metadata":{"uid":"p"},"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"cache"}}]},
        \\ "status":{"initContainerStatuses":[{"state":{"waiting":{"reason":"PodInitializing"}}}],
        \\ "containerStatuses":[{"state":{"waiting":{"reason":"ImagePullBackOff","message":"denied"}}}]}}
    );
    const events = j.items(try j.parse(a,
        \\[{"type":"Warning","reason":"Stale","involvedObject":{"kind":"PersistentVolumeClaim","name":"cache"},"eventTime":"1970-01-01T00:00:01Z"},
        \\ {"type":"Warning","reason":"Unrelated","involvedObject":{"kind":"Pod","uid":"old"},"lastTimestamp":"1970-01-01T00:00:10Z"},
        \\ {"type":"Normal","reason":"OK","involvedObject":{"kind":"Pod","uid":"p"},"lastTimestamp":"1970-01-01T00:00:09Z"},
        \\ {"type":"Warning","reason":"FailedAttachVolume","message":"busy","involvedObject":{"kind":"Pod","uid":"p"},"lastTimestamp":"1970-01-01T00:00:05Z"},
        \\ {"type":"Warning","reason":"FailedMount","involvedObject":{"kind":"PersistentVolumeClaim","name":"cache"},"series":{"lastObservedTime":"1970-01-01T00:00:06Z"}}]
    ));
    try testing.expectEqualStrings("ImagePullBackOff: denied", (try startCause(a, pod, events[0..3], 2)).?);
    try testing.expectEqualStrings("FailedMount", (try startCause(a, pod, events, 2)).?);
    const reason = (try startCause(a, pod, events[0..4], 2)).?;
    try testing.expectEqualStrings("FailedAttachVolume: busy", reason);
    const wait = try daemonNotReady(a, "daemon-0", 2, reason, 5401, 5400 * f.second);
    try testing.expectEqualStrings("waiting for daemon-0 to be ready: FailedAttachVolume: busy", wait.waiting);
    const failed = (try daemonNotReady(a, "daemon-0", 2, reason, 5402, 5400 * f.second)).failed;
    try testing.expectEqualStrings("BuildkitdNotStarted", j.str(failed, "reason"));
    try testing.expect(f.has(j.str(failed, "message"), "1h 30m: FailedAttachVolume: busy"));
}

test "missing Pod counts from later of first warning or most recent controller apply" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try j.parse(a,
        \\{"metadata":{"uid":"s","managedFields":[
        \\ {"manager":"another","operation":"Apply","time":"1970-01-01T00:00:59Z"},
        \\ {"manager":"aigo-builder","operation":"Apply","time":"1970-01-01T00:00:04Z"}]}}
    );
    var warning = try j.parse(a,
        \\{"type":"Warning","reason":"FailedCreate","message":"quota","involvedObject":{"kind":"StatefulSet","uid":"s"},"firstTimestamp":"1970-01-01T00:00:01Z"}
    );
    try testing.expect(try missingPod(a, set, &.{}) == null);
    try testing.expectEqual(4, (try missingPod(a, set, &.{warning})).?.since);
    try j.set(a, &warning, "firstTimestamp", "1970-01-01T00:00:10Z");
    const why = (try missingPod(a, set, &.{warning})).?;
    try testing.expectEqual(10, why.since);
    try testing.expectEqualStrings("FailedCreate: quota", why.message);
}

test "idle requires all finished but pressure may free a quiet namespace with unadmitted waiters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const queued = try f.run(a, "a", "a", 2, "Pending");
    const fresh = try f.run(a, "b", "b", 19, "Cancelled");
    var done = try f.run(a, "c", "c", 1, "Failed");
    try j.set(a, &done, "status", .{ .phase = "Failed", .completionTime = "1970-01-01T00:00:10Z" });
    var held = try f.run(a, "d", "d", 1, "Pending");
    try j.set(a, &held, "status", .{ .buildkitdInstance = "d-0" });
    const runs = [_]V{ queued, fresh, done, held };
    const after = 10 * f.second;
    try testing.expect(idle(&.{}, 20, after));
    try testing.expect(!idle(&.{queued}, 20, after));
    try testing.expect(!idle(&.{done}, 19, after));
    try testing.expect(idle(&.{done}, 20, after));
    try testing.expectEqualStrings("a", idlest(&.{ "b", "c", "a", "d" }, &runs, "mine", 20, after).?);
    try testing.expectEqualStrings("c", idlest(&.{ "a", "b", "c", "d" }, &runs, "a", 20, after).?);
    try testing.expect(idlest(&.{ "a", "b", "d" }, &runs, "a", 20, after) == null);
}

test "OOM detection checks previous init state and compares current with desired daemon limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pod = try j.parse(a,
        \\{"status":{"initContainerStatuses":[{"lastState":{"terminated":{"reason":"OOMKilled","finishedAt":"1970-01-01T00:00:05Z"}}}]}}
    );
    try testing.expect(!oomKilled(pod, 6));
    try testing.expect(oomKilled(pod, 5) and oomKilled(pod, null));
    const old = try daemonOutOfMemory(a, "2Gi", "4Gi", 600 * f.second);
    try testing.expect(f.has(old, "old limit of 2Gi") and f.has(old, "idle for 10m"));
    try testing.expect(f.has(try daemonOutOfMemory(a, "4Gi", "2Gi", 600 * f.second), "builder.aigo.dev/build-memory"));
}
