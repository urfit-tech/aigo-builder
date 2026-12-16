//! Pure reconciliation decisions. Timestamps are Unix seconds, durations are nanoseconds.
//! Pass .null for an absent wire object. Returned slices borrow the inputs or the operation arena.
const std = @import("std");
const j = @import("json.zig");
const c = @import("decide/common.zig");
const runs = @import("decide/runs.zig");
const capacity = @import("decide/capacity.zig");
const daemon = @import("decide/daemon.zig");
const job = @import("decide/job.zig");
const V = j.V;
const S = j.S;
const A = j.A;

pub const UNFINISHED = "status.phase!=Succeeded,status.phase!=Failed,status.phase!=Cancelled";
pub const DEFAULT_POLL = std.time.ns_per_min;
pub const APP_POLL = 10 * std.time.ns_per_min;
pub const WAKE_GAP = 5 * std.time.ns_per_s;
pub const MAX_BACKOFF = APP_POLL;
pub const DEFAULT_HISTORY = 10;
pub const DEFAULT_MAX_CONCURRENT = 1;
pub const DEFAULT_MAX_CLUSTER_BUILDS = 1;
pub const parseDuration = @import("timing.zig").duration;

pub fn defaultPoll(build: V, receiving: bool) u64 {
    return if (receiving and j.path(build, "spec.source.git.githubApp") != .null) APP_POLL else DEFAULT_POLL;
}

pub const Wake = union(enum) { idle, now, after: u64 };

pub fn wake(status: V, now: i64) Wake {
    const nanos = @import("timing.zig").parseNanos;
    const hook = nanos(j.str(status, "lastWebhookAt")) orelse return .idle;
    const last = nanos(j.str(status, "lastResolvedAt")) orelse return .now;
    if (last >= hook) return .idle;
    const remaining = last + WAKE_GAP - @as(i128, now) * std.time.ns_per_s;
    if (remaining <= 0) return .now;
    return .{ .after = std.math.cast(u64, remaining) orelse std.math.maxInt(u64) };
}

pub fn nextPoll(status: V, interval: u64, now: i64) u64 {
    for (j.items(j.get(status, "conditions"))) |condition| {
        if (j.eq(j.str(condition, "type"), "SourceReady") and j.eq(j.str(condition, "status"), "False")) {
            const since = c.stamp(condition, "lastTransitionTime") orelse return interval;
            return @max(interval, @min(MAX_BACKOFF, c.elapsed(now, since)));
        }
    }
    return interval;
}

pub fn tokensExpired(until: i64, now: i64) bool {
    return until +| 60 < now;
}

pub fn needsResolve(status: V, generation: ?i64, force: bool, interval: u64, now: i64) bool {
    if (force or j.get(status, "remoteRevision") == .null) return true;
    const observed = j.get(status, "observedGeneration");
    const gen: ?i64 = if (observed == .integer) observed.integer else null;
    if (gen != generation) return true;
    const last = c.stamp(status, "lastResolvedAt") orelse return true;
    return c.elapsed(now, last) >= interval;
}

pub const Readiness = struct { status: S, reason: S, message: S, digest: ?S = null };

pub fn builderReady(a: A, found: bool, name: S) !Readiness {
    if (found) return .{ .status = "True", .reason = "Found", .message = "" };
    return .{ .status = "False", .reason = "BuilderNotFound", .message = try j.fmt(a, "no ClusterBuilder `{s}`", .{name}) };
}

pub fn archiveSource(a: A, archive: V) !Readiness {
    const digest = j.get(archive, "digest");
    if (digest != .string) return .{
        .status = "False",
        .reason = "WaitingForUpload",
        .message = "set archive.digest once the archive is pushed",
    };
    return .{ .status = "True", .reason = "Archive", .message = try j.fmt(a, "archive {s}", .{digest.string}), .digest = digest.string };
}

pub const shortRef = @import("core.zig").shortRef;
pub const tags = @import("tag.zig").tags;

pub fn resolvedMessage(a: A, ref: S, resolved: ?S, sha: S) !S {
    if (resolved) |full| {
        const name = shortRef(full);
        if (!j.eq(shortRef(ref), name)) return j.fmt(a, "{s} ({s}) is {s}", .{ ref, name, sha });
    }
    return j.fmt(a, "{s} is {s}", .{ ref, sha });
}

pub const Refusal = c.Refusal;
pub const isFinished = c.isFinished;
pub const setCondition = c.setCondition;
pub const runStatus = runs.runStatus;
pub const pendingRebuild = runs.pendingRebuild;
pub const runName = runs.runName;
pub const NextRun = runs.NextRun;
pub const nextRun = runs.nextRun;
pub const latestSuccess = runs.latestSuccess;
pub const prune = runs.prune;
pub const summarise = runs.summarise;
pub const notifyDue = runs.notifyDue;
pub const KeelPayload = runs.KeelPayload;
pub const keelPayload = runs.keelPayload;
pub const image = runs.image;
pub const registryHost = runs.registryHost;
pub const repositories = runs.repositories;
pub const Owned = runs.Owned;
pub const Ownership = runs.Ownership;
pub const owned = runs.owned;
pub const reusedPlan = runs.reusedPlan;

pub const JobMemory = capacity.JobMemory;
pub const Ceiling = capacity.Ceiling;
pub const Limits = capacity.Limits;
pub const concurrencyLimit = capacity.concurrencyLimit;
pub const clusterBuilderStatus = capacity.clusterBuilderStatus;
pub const limits = capacity.limits;
pub const admitted = capacity.admitted;
pub const isWaiting = capacity.isWaiting;
pub const holdsSlot = capacity.holdsSlot;
pub const queued = capacity.queued;
pub const Counts = capacity.Counts;
pub const NamespaceLimits = capacity.NamespaceLimits;
pub const QueueView = capacity.QueueView;
pub const contenders = capacity.contenders;
pub const admission = capacity.admission;
pub const releaseSlot = capacity.releaseSlot;

pub const Cause = daemon.Cause;
pub const DaemonWait = daemon.DaemonWait;
pub const unschedulable = daemon.unschedulable;
pub const notReadySince = daemon.notReadySince;
pub const startCause = daemon.startCause;
pub const missingPod = daemon.missingPod;
pub const daemonNotReady = daemon.daemonNotReady;
pub const idlest = daemon.idlest;
pub const idle = daemon.idle;
pub const oomKilled = daemon.oomKilled;
pub const daemonOutOfMemory = daemon.daemonOutOfMemory;

pub const controls = job.controls;
pub const recorded = job.recorded;
pub const previousRunning = job.previousRunning;
pub const fromJob = job.fromJob;
pub const modelAuth = job.modelAuth;
pub const modelKey = job.modelKey;
pub const modelServiceAccount = job.modelServiceAccount;
pub const Observed = job.Observed;
pub const observe = job.observe;

const testing = std.testing;
const f = @import("decide/fixtures.zig");

test "a later push in the same second wakes the build after the minimum gap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const status = try j.from(arena.allocator(), .{
        .lastResolvedAt = "1970-01-01T00:00:10.2Z",
        .lastWebhookAt = "1970-01-01T00:00:10.3Z",
    });
    try testing.expectEqual(200 * std.time.ns_per_ms, wake(status, 15).after);
    try testing.expect(wake(status, 16) == .now);
}

test "poll, webhook and backoff intervals use stored status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const build = try j.parse(a,
        \\{"spec":{"source":{"git":{"githubApp":{"installationId":1}}}}}
    );
    try testing.expectEqual(APP_POLL, defaultPoll(build, true));
    try testing.expectEqual(DEFAULT_POLL, defaultPoll(build, false));
    try testing.expectEqual(DEFAULT_POLL, defaultPoll(.null, true));
    try testing.expectEqual(90 * f.second, parseDuration("1m30s").?);
    try testing.expect(parseDuration("-1s") == null);
    var status: V = .null;
    try testing.expect(wake(status, 12) == .idle);
    try testing.expect(needsResolve(status, 1, false, DEFAULT_POLL, 12));
    try setCondition(a, &status, "SourceReady", "Unknown", "NotBuilt", "", 1, 1);
    try j.set(a, &status, "lastWebhookAt", "1970-01-01T00:00:11Z");
    try testing.expect(wake(status, 12) == .now);
    try j.set(a, &status, "lastResolvedAt", "1970-01-01T00:00:10Z");
    try testing.expectEqual(3 * f.second, wake(status, 12).after);
    try testing.expect(wake(status, 15) == .now);
    try j.set(a, &status, "lastResolvedAt", "1970-01-01T00:00:11Z");
    try testing.expect(wake(status, 12) == .idle);
    try j.set(a, &status, "remoteRevision", "abc");
    try j.set(a, &status, "observedGeneration", 1);
    try testing.expect(!needsResolve(status, 1, false, DEFAULT_POLL, 70));
    try testing.expect(needsResolve(status, 1, false, DEFAULT_POLL, 71));
    try testing.expect(needsResolve(status, 2, false, DEFAULT_POLL, 12));
    try testing.expect(needsResolve(status, 1, true, DEFAULT_POLL, 12));
    try setCondition(a, &status, "SourceReady", "False", "RefNotFound", "", 10, 1);
    try setCondition(a, &status, "SourceReady", "False", "AuthFailed", "denied", 70, 2);
    try testing.expectEqual(90 * f.second, nextPoll(status, DEFAULT_POLL, 100));
    try testing.expectEqual(MAX_BACKOFF, nextPoll(status, DEFAULT_POLL, 1000));
    try setCondition(a, &status, "SourceReady", "True", "Resolved", "", 101, 2);
    try testing.expectEqual(DEFAULT_POLL, nextPoll(status, DEFAULT_POLL, 1000));
    try testing.expect(!tokensExpired(20, 80));
    try testing.expect(tokensExpired(20, 81));
}

test "source, builder and tag decisions use the resolved branch and archive digest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("Found", (try builderReady(a, true, "dockerfile")).reason);
    try testing.expectEqualStrings("BuilderNotFound", (try builderReady(a, false, "missing")).reason);
    try testing.expectEqualStrings("WaitingForUpload", (try archiveSource(a, .null)).reason);
    try testing.expectEqualStrings(f.digest, (try archiveSource(a, try j.from(a, .{ .digest = f.digest }))).digest.?);
    try testing.expectEqualStrings("HEAD (main) is abc", try resolvedMessage(a, "HEAD", "refs/heads/main", "abc"));
    try testing.expectEqualStrings("v1 is abc", try resolvedMessage(a, "v1", "refs/tags/v1", "abc"));
    const run = try f.run(a, "team", f.digest, 100, null);
    try testing.expectEqualStrings("archive-100-0123456", (try tags(a, j.obj(), run))[0]);
}

test {
    _ = runs;
    _ = capacity;
    _ = daemon;
    _ = job;
}
