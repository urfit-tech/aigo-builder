const std = @import("std");
const j = @import("../json.zig");
const c = @import("common.zig");
const A = j.A;
const V = j.V;
const S = j.S;
const buildkitd = @import("../buildkitd.zig");
const Resources = buildkitd.Resources;

pub const Ceiling = struct { cpu: S = "", memory: S = "" };
pub const JobMemory = struct { request: S, limit: S };
pub const Limits = struct {
    concurrent: u32,
    resources: Resources,
    job_memory: JobMemory,
    clamped: []const S,
};

pub fn concurrencyLimit(annotation: S, default: u32) u32 {
    const value = std.mem.trim(u8, annotation, &std.ascii.whitespace);
    if (std.mem.findScalar(u8, value, '_') != null) return default;
    const count = std.fmt.parseInt(u32, value, 10) catch return default;
    return if (count == 0) default else count;
}

fn quantities(a: A, out: *V, key: S, cpu: S, memory: S) !void {
    if (cpu.len == 0 and memory.len == 0) return;
    try j.set(a, out, key, .{
        .cpu = if (cpu.len > 0) cpu else @as(?S, null),
        .memory = if (memory.len > 0) memory else @as(?S, null),
    });
}

pub fn clusterBuilderStatus(a: A, builder: V, defaults: Resources, ceiling: Ceiling, concurrent: u32, now: i64) !V {
    var settings = j.obj();
    try quantities(a, &settings, "requests", defaults.cpu_request, defaults.memory_request);
    try quantities(a, &settings, "limits", defaults.cpu_limit, defaults.memory_limit);
    var status = j.obj();
    try j.put(a, &status, "buildDefaults", settings);
    try quantities(a, &status, "buildCeiling", ceiling.cpu, ceiling.memory);
    try j.put(a, &status, "defaultConcurrentBuilds", .{ .integer = concurrent });
    try j.put(a, &status, "conditions", j.path(builder, "status.conditions"));
    try c.setCondition(a, &status, "Ready", "True", "Published", "the status holds the controller's build settings", now, c.generation(builder));
    return status;
}

fn asked(a: A, annotations: V, comptime key: S) !?S {
    const value = std.mem.trim(u8, j.str(annotations, c.prefix ++ key), &std.ascii.whitespace);
    _ = buildkitd.times(a, value, 1) catch |err| switch (err) {
        error.InvalidQuantity => return null,
        else => return err,
    };
    return value;
}

fn clamp(a: A, messages: *std.ArrayList(S), what: S, value: S, ceiling: S) !S {
    if (value.len == 0 or ceiling.len == 0 or !buildkitd.exceeds(value, ceiling)) return value;
    try messages.append(a, try j.fmt(a, "This build asked for {s} {s}; the cluster allows at most {s} per build, so it gets {s}.", .{ value, what, ceiling, ceiling }));
    return ceiling;
}

pub fn limits(a: A, annotations: V, concurrent: u32, resources: Resources, job: JobMemory, ceiling: Ceiling) !Limits {
    var messages: std.ArrayList(S) = .empty;
    const cpu = try asked(a, annotations, "build-cpu");
    const memory = try asked(a, annotations, "build-memory");
    var applied = resources;
    applied.cpu_limit = try clamp(a, &messages, "CPU", cpu orelse resources.cpu_limit, ceiling.cpu);
    applied.memory_limit = try clamp(a, &messages, "memory", memory orelse resources.memory_limit, ceiling.memory);
    return .{
        .concurrent = concurrencyLimit(j.str(annotations, c.prefix ++ "max-concurrent-builds"), concurrent),
        .resources = applied,
        .job_memory = .{ .request = job.request, .limit = if (memory != null) applied.memory_limit else job.limit },
        .clamped = messages.items,
    };
}

pub fn admitted(status: V) bool {
    return j.get(status, "jobRef") != .null or j.get(status, "buildkitdInstance") != .null;
}

pub fn isWaiting(run: V) bool {
    return !c.finished(run) and j.path(run, "status.jobRef") == .null;
}

pub fn holdsSlot(run: V) bool {
    return !c.finished(run) and admitted(j.get(run, "status"));
}

pub fn queued(run: V) bool {
    if (c.finished(run) or admitted(j.get(run, "status"))) return false;
    const reason = c.field(run, "status.reason");
    return reason.len == 0 or j.eq(reason, "QuotaExceeded") or j.eq(reason, "PreviousRunRunning") or j.eq(reason, "InsufficientResources");
}

const QueueKey = struct {
    released: bool,
    released_at: ?i64,
    created: ?i64,
    name: S,
    namespace: S,

    fn of(run: V) QueueKey {
        const released = j.eq(c.field(run, "status.reason"), "InsufficientResources") and !admitted(j.get(run, "status"));
        return .{
            .released = released,
            .released_at = if (released) c.stamp(run, "status.slotReleasedAt") else null,
            .created = c.created(run),
            .name = c.field(run, "metadata.name"),
            .namespace = c.field(run, "metadata.namespace"),
        };
    }

    fn same(self: QueueKey, other: QueueKey) bool {
        return j.eq(self.name, other.name) and j.eq(self.namespace, other.namespace);
    }

    fn before(self: QueueKey, other: QueueKey) bool {
        if (self.released != other.released) return !self.released;
        if (self.released_at != other.released_at) return c.order(self.released_at) < c.order(other.released_at);
        if (self.created != other.created) return c.order(self.created) < c.order(other.created);
        if (!j.eq(self.name, other.name)) return std.mem.lessThan(u8, self.name, other.name);
        return std.mem.lessThan(u8, self.namespace, other.namespace);
    }
};

pub const Counts = std.array_hash_map.String(struct { running: usize = 0, waiting: usize = 0 });
pub const NamespaceLimits = std.array_hash_map.String(u32);

/// The keys borrow the inventory for this pass. Only slot ownership can
/// change in place, so no entry borrows a per-run response buffer.
pub const QueueView = struct {
    entries: []Entry,

    const Entry = struct {
        key: QueueKey,
        uid: S,
        state: enum { running, waiting, blocked },
    };

    pub fn init(a: A, runs: []const V) !QueueView {
        const entries = try a.alloc(Entry, runs.len);
        for (entries, runs) |*entry, run| {
            entry.* = .{
                .key = QueueKey.of(run),
                .uid = c.field(run, "metadata.uid"),
                .state = if (holdsSlot(run)) .running else if (queued(run)) .waiting else .blocked,
            };
        }
        return .{ .entries = entries };
    }

    pub fn recordReservation(self: QueueView, run: V) bool {
        const key = QueueKey.of(run);
        const uid = c.field(run, "metadata.uid");
        if (uid.len == 0 or !holdsSlot(run)) return false;
        for (self.entries) |*other| {
            if (other.key.same(key) and j.eq(other.uid, uid)) {
                other.state = .running;
                return true;
            }
        }
        return false;
    }

    pub fn clusterFull(self: QueueView, limit: u32) bool {
        var held: usize = 0;
        for (self.entries) |entry| {
            if (entry.state != .running or entry.key.namespace.len == 0) continue;
            held += 1;
            if (held >= limit) return true;
        }
        return false;
    }

    pub fn counts(self: QueueView, a: A, run: V) !Counts {
        var result: Counts = .empty;
        const reserved = holdsSlot(run);
        const me = QueueKey.of(run);
        for (self.entries) |other| {
            const key = other.key;
            if (key.namespace.len == 0 or key.same(me)) continue;
            const entry = try result.getOrPut(a, key.namespace);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            if (other.state == .running) {
                entry.value_ptr.running += 1;
            } else if (!reserved and other.state == .waiting and key.before(me)) {
                entry.value_ptr.waiting += 1;
            }
        }
        return result;
    }
};

pub fn contenders(a: A, runs: []const V, run: V) !Counts {
    return (try QueueView.init(a, runs)).counts(a, run);
}

fn quota(message: S) c.Refusal {
    return .{ .reason = "QuotaExceeded", .message = message };
}

pub fn admission(a: A, counts: Counts, namespace: S, namespace_limit: u32, cluster_limit: u32, other_limits: NamespaceLimits) !?c.Refusal {
    const local = if (counts.get(namespace)) |count| count.running else 0;
    if (local >= namespace_limit) {
        return quota(try j.fmt(a, "{d} of the namespace's {d} builds are running", .{ local, namespace_limit }));
    }
    var running: usize = 0;
    var ahead: usize = 0;
    for (counts.keys(), counts.values()) |ns, count| {
        const own = j.eq(ns, namespace);
        const limit = if (own) namespace_limit else other_limits.get(ns) orelse 1;
        const available = limit -| count.running;
        if (own and count.waiting >= available) {
            return quota(try j.fmt(a, "{d} earlier builds are waiting in this namespace", .{count.waiting}));
        }
        running += count.running;
        ahead += @min(count.waiting, available);
    }
    if (running + ahead >= cluster_limit) {
        return quota(try j.fmt(a, "{d} of the cluster's {d} builds are running, {d} wait ahead", .{ running, cluster_limit, ahead }));
    }
    return null;
}

pub fn releaseSlot(runs: []const V, run: V, ready: NamespaceLimits, since: i64, now: i64, grace: u64) bool {
    if (c.elapsed(now, since) < grace) return false;
    var released = QueueKey.of(run);
    released.released = true;
    released.released_at = now;
    for (runs) |other| {
        if (!queued(other)) continue;
        const key = QueueKey.of(other);
        if (key.same(released) or !key.before(released)) continue;
        const limit = ready.get(key.namespace) orelse continue;
        var holding: usize = 0;
        for (runs) |held| {
            if (j.eq(c.field(held, "metadata.namespace"), key.namespace) and holdsSlot(held)) holding += 1;
        }
        if (holding < limit) return true;
    }
    return false;
}

const testing = std.testing;
const f = @import("fixtures.zig");

test "namespace settings override valid limits, keep requests and report each clamp" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{ "0", "-1", "lots", "1_0", "4294967296", "" }) |invalid| try testing.expectEqual(3, concurrencyLimit(invalid, 3));
    const job = JobMemory{ .request = "128Mi", .limit = "512Mi" };
    const annotations = try j.parse(a,
        \\{"builder.aigo.dev/max-concurrent-builds":" 2 ","builder.aigo.dev/build-cpu":"8","builder.aigo.dev/build-memory":" 2Gi "}
    );
    const applied = try limits(a, annotations, 1, .{}, job, .{ .cpu = "4", .memory = "4096Mi" });
    try testing.expectEqual(2, applied.concurrent);
    try testing.expectEqualStrings("4", applied.resources.cpu_limit);
    try testing.expectEqualStrings("2Gi", applied.resources.memory_limit);
    try testing.expectEqualStrings("256Mi", applied.resources.memory_request);
    try testing.expectEqualStrings("2Gi", applied.job_memory.limit);
    try testing.expectEqualStrings("128Mi", applied.job_memory.request);
    try testing.expectEqual(1, applied.clamped.len);
    try testing.expectEqualStrings("This build asked for 8 CPU; the cluster allows at most 4 per build, so it gets 4.", applied.clamped[0]);
    const both = try limits(a, annotations, 1, .{}, job, .{ .cpu = "2", .memory = "1Gi" });
    try testing.expectEqual(2, both.clamped.len);
    try testing.expectEqualStrings("1Gi", both.job_memory.limit);
    const invalid = try j.parse(a,
        \\{"builder.aigo.dev/build-cpu":"lots","builder.aigo.dev/build-memory":"0"}
    );
    const fallback = try limits(a, invalid, 1, .{}, job, .{});
    try testing.expectEqualStrings("1", fallback.resources.cpu_limit);
    try testing.expectEqualStrings("1Gi", fallback.resources.memory_limit);
    try testing.expectEqualStrings("512Mi", fallback.job_memory.limit);
    try testing.expectEqual(0, fallback.clamped.len);
}

test "cluster settings publish nonempty fields and retain Ready transition on reapply" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var builder = try j.from(a, .{ .metadata = .{ .generation = 3 } });
    const defaults = Resources{ .memory_request = "", .cpu_request = "" };
    const first = try clusterBuilderStatus(a, builder, defaults, .{}, 3, 10);
    try testing.expect(j.path(first, "buildDefaults.requests") == .null);
    try testing.expectEqualStrings("1Gi", c.field(first, "buildDefaults.limits.memory"));
    try testing.expect(j.get(first, "buildCeiling") == .null);
    try testing.expectEqual(3, j.get(first, "defaultConcurrentBuilds").integer);
    try j.put(a, &builder, "status", first);
    const again = try clusterBuilderStatus(a, builder, defaults, .{}, 3, 20);
    try testing.expect(j.equal(first, again));
    const raised = try clusterBuilderStatus(a, builder, .{}, .{ .cpu = "4" }, 2, 25);
    try testing.expectEqualStrings("4", c.field(raised, "buildCeiling.cpu"));
    try testing.expect(j.path(raised, "buildCeiling.memory") == .null);
    try testing.expectEqual(10, c.stamp(f.condition(raised, "Ready"), "lastTransitionTime").?);
}

fn contender(a: A, namespace: S, name: S, at: i64, status: anytype) !V {
    var run = try f.run(a, namespace, name, at, null);
    try j.set(a, &run, "status", status);
    return run;
}

test "a confirmed reservation replaces exactly one waiting UID and outlives the write response" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try j.from(a, .{ .metadata = .{ .namespace = "a", .name = "first", .uid = "original" } });
    const second = try f.run(a, "a", "second", 2, null);
    const view = try QueueView.init(a, &.{ first, second });
    try testing.expect(!view.clusterFull(1));
    const waiting = (try view.counts(a, second)).get("a").?;
    try testing.expectEqual(1, waiting.waiting);
    try testing.expectEqual(0, waiting.running);
    try testing.expect(!view.recordReservation(first));
    {
        var response = std.heap.ArenaAllocator.init(testing.allocator);
        defer response.deinit();
        const tmp = response.allocator();
        const replaced = try j.from(tmp, .{
            .metadata = .{ .namespace = "a", .name = "first", .uid = "replacement" },
            .status = .{ .jobRef = "first" },
        });
        try testing.expect(!view.recordReservation(replaced));
        try testing.expectEqual(1, (try view.counts(a, second)).get("a").?.waiting);
        const reserved = try j.from(tmp, .{
            .metadata = .{ .namespace = "a", .name = "first", .uid = "original" },
            .status = .{ .buildkitdInstance = "a-0" },
        });
        try testing.expect(view.recordReservation(reserved));
        try testing.expect(view.recordReservation(reserved));
    }
    const held = (try view.counts(a, second)).get("a").?;
    try testing.expect(view.clusterFull(1));
    try testing.expect(!view.clusterFull(2));
    try testing.expectEqual(0, held.waiting);
    try testing.expectEqual(1, held.running);
}

test "fair admission ignores ineligible waiters and counts only available slots per namespace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const me = try f.run(a, "mine", "new", 10, null);
    const old = try f.run(a, "other", "old", 1, "Pending");
    const running = try contender(a, "other", "active", 2, .{ .jobRef = "active" });
    const blocked = try contender(a, "mine", "blocked", 3, .{ .reason = "ModelKeyMissing" });
    const counts = try contenders(a, &.{ me, old, running, blocked }, me);
    try testing.expectEqual(1, counts.get("other").?.waiting);
    try testing.expectEqual(1, counts.get("other").?.running);
    try testing.expectEqual(0, counts.get("mine").?.waiting);
    try testing.expect(try admission(a, counts, "mine", 1, 2, .empty) == null);
    var custom: NamespaceLimits = .empty;
    try custom.put(a, "other", 2);
    const refusal = (try admission(a, counts, "mine", 1, 2, custom)).?;
    try testing.expectEqualStrings("QuotaExceeded", refusal.reason);
    try testing.expectEqualStrings("1 of the cluster's 2 builds are running, 1 wait ahead", refusal.message);
    const earlier = try contender(a, "mine", "earlier", 10, .{ .reason = "PreviousRunRunning" });
    const queue = try contenders(a, &.{ earlier, me }, me);
    try testing.expect(f.has((try admission(a, queue, "mine", 1, 3, .empty)).?.message, "earlier builds"));
    try testing.expect(try admission(a, queue, "mine", 2, 3, .empty) == null);
    try testing.expect(try admission(a, try contenders(a, &.{ earlier, me }, earlier), "mine", 1, 1, .empty) == null);
}

test "reservation while starting survives requeue until the run finishes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const reserved = try contender(a, "n", "held", 3, .{ .buildkitdInstance = "daemon-0", .reason = "InsufficientResources" });
    const older = try f.run(a, "n", "old", 1, "Pending");
    const list = [_]V{ older, reserved };
    try testing.expect(holdsSlot(reserved) and isWaiting(reserved));
    try testing.expect(try admission(a, try contenders(a, &list, reserved), "n", 1, 1, .empty) == null);
    const full = (try admission(a, try contenders(a, &list, older), "n", 1, 2, .empty)).?;
    try testing.expectEqualStrings("1 of the namespace's 1 builds are running", full.message);
    const done = try contender(a, "n", "held", 3, .{ .phase = "Cancelled", .buildkitdInstance = "daemon-0" });
    try testing.expect(!holdsSlot(done) and !isWaiting(done));
    try testing.expect(try admission(a, try contenders(a, &.{ done, older }, older), "n", 1, 1, .empty) == null);
}

test "released runs rotate behind eligible waiters and only yield after grace to a ready namespace with room" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try contender(a, "a", "held", 1, .{ .buildkitdInstance = "a-0", .reason = "InsufficientResources" });
    const early = try contender(a, "b", "early", 4, .{ .reason = "InsufficientResources", .slotReleasedAt = "1970-01-01T00:00:05Z" });
    const late = try contender(a, "c", "late", 2, .{ .reason = "InsufficientResources", .slotReleasedAt = "1970-01-01T00:00:08Z" });
    const fresh = try f.run(a, "d", "fresh", 10, "Pending");
    try testing.expect(try admission(a, try contenders(a, &.{early}, late), "c", 1, 1, .empty) != null);
    try testing.expect(try admission(a, try contenders(a, &.{late}, early), "b", 1, 1, .empty) == null);
    try testing.expect(try admission(a, try contenders(a, &.{ early, late }, fresh), "d", 1, 1, .empty) == null);
    const list = [_]V{ held, early, late };
    var ready: NamespaceLimits = .empty;
    try testing.expect(!releaseSlot(&list, held, ready, 0, 10, 5 * f.second));
    try ready.put(a, "b", 1);
    try testing.expect(!releaseSlot(&list, held, ready, 6, 10, 5 * f.second));
    try testing.expect(releaseSlot(&list, held, ready, 5, 10, 5 * f.second));
    const busy = try contender(a, "b", "busy", 0, .{ .jobRef = "busy" });
    try testing.expect(!releaseSlot(&.{ held, early, busy }, held, ready, 0, 10, 5 * f.second));
    try testing.expect(!releaseSlot(&list, held, ready, 0, 4, f.second));
}
