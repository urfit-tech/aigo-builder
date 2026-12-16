const std = @import("std");
const j = @import("../json.zig");
const c = @import("common.zig");
const A = j.A;
const V = j.V;
const S = j.S;
const core = @import("../core.zig");

pub fn runStatus(a: A, run: V, status: V, now: i64) !V {
    var out = try c.copy(a, status);
    const request = c.annotation(run, "rebuild");
    const within_limit = request == .string and c.cut(request.string, 1024).len == request.string.len;
    try c.optional(a, &out, "observedRebuild", if (within_limit) request else .null);
    const phase = j.str(status, "phase");
    if (phase.len == 0) return out;
    const generation = c.generation(run);
    const message = j.str(status, "message");
    const reason = if (j.get(status, "reason") == .null) phase else j.str(status, "reason");
    const active = j.eq(phase, "Pending") or j.eq(phase, "Planning") or j.eq(phase, "Building");
    const ready = j.eq(phase, "Succeeded");
    try j.put(a, &out, "conditions", j.path(run, "status.conditions"));
    for ([_]S{ "Reconciling", "Stalled" }, [_]bool{ active, !active and !ready }) |kind, holds| {
        if (holds) {
            try c.setCondition(a, &out, kind, "True", reason, message, now, generation);
        } else try c.removeCondition(a, &out, kind);
    }
    try c.setCondition(a, &out, "Ready", if (ready) "True" else "False", reason, message, now, generation);
    return out;
}

fn name(run: V) S {
    return c.field(run, "metadata.name");
}

fn answeredRebuild(runs: []const V) V {
    var answer: V = .null;
    for (runs) |run| {
        if (c.annotation(run, "rebuild") == .null) continue;
        const at = c.order(c.created(run));
        const last = c.order(c.created(answer));
        if (at > last or (at == last and std.mem.order(u8, name(run), name(answer)) != .lt)) answer = run;
    }
    return answer;
}

pub fn pendingRebuild(build: V, runs: []const V) ?S {
    if (j.boolean(j.path(build, "spec.suspend"))) return null;
    const wanted = c.annotation(build, "rebuild");
    if (wanted != .string or j.equal(wanted, c.annotation(answeredRebuild(runs), "rebuild"))) return null;
    return wanted.string;
}

pub fn runName(a: A, build: V, revision: S) !S {
    const input = try j.fmt(a, "{s}\x00{d}\x00{s}\x00{s}\x00", .{
        c.field(build, "metadata.uid"),
        c.generation(build) orelse 0,
        revision,
        j.text(c.annotation(build, "rebuild")),
    });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(input, &digest, .{});
    var seed = std.mem.readInt(u64, digest[0..8], .big);
    const alphabet = "bcdfghjklmnpqrstvwxz2456789";
    var suffix: [5]u8 = undefined;
    for (&suffix) |*byte| {
        byte.* = alphabet[seed % alphabet.len];
        seed /= alphabet.len;
    }
    return j.fmt(a, "{s}-{s}", .{ name(build), suffix });
}

pub const NextRun = struct { create: ?S = null, cancel: []const S = &.{} };

fn builtFrom(run: V, generation: ?i64) bool {
    const text = j.text(c.annotation(run, "build-generation"));
    const made = if (std.mem.findScalar(u8, text, '_') == null) std.fmt.parseInt(i64, text, 10) catch null else null;
    return made == generation;
}

pub fn nextRun(a: A, build: V, remote: S, runs: []const V, found_by: S) !NextRun {
    if (j.boolean(j.path(build, "spec.suspend"))) return .{};
    const status = j.get(build, "status");
    const last = j.get(status, "lastRunRevision");
    var fresh = !j.equal(last, j.string(remote)) and !j.equal(j.get(status, "latestRevision"), j.string(remote));
    var changed = last != .null and !j.equal(j.get(status, "lastRunGeneration"), j.path(build, "metadata.generation"));
    const gen = c.generation(build);
    for (runs) |run| {
        if (j.eq(c.field(run, "spec.revision"), remote)) fresh = false;
        if (builtFrom(run, gen)) changed = false;
    }
    if (!fresh and !changed and pendingRebuild(build, runs) == null) return .{};
    var cancel: std.ArrayList(S) = .empty;
    const queue = j.eq(c.field(build, "spec.concurrency"), "Queue");
    for (runs) |run| {
        if (c.finished(run) or j.path(run, "metadata.name") == .null) continue;
        if (queue) return .{};
        try cancel.append(a, name(run));
    }
    return .{ .create = if (fresh) found_by else "manual", .cancel = cancel.items };
}

fn finishedAt(run: V) i64 {
    return c.stamp(run, "status.completionTime") orelse c.order(c.created(run));
}

pub fn latestSuccess(runs: []const V) ?V {
    var best: V = .null;
    for (runs) |run| {
        if (!j.eq(c.field(run, "status.phase"), "Succeeded")) continue;
        const at = c.order(c.created(run));
        const last = c.order(c.created(best));
        if (at > last or (at == last and finishedAt(run) >= finishedAt(best))) best = run;
    }
    return if (best == .null) null else best;
}

fn newer(_: void, left: V, right: V) bool {
    return finishedAt(left) > finishedAt(right);
}

pub fn prune(a: A, runs: []const V, limit: usize) ![]const S {
    const success = name(latestSuccess(runs) orelse .null);
    const answered = name(answeredRebuild(runs));
    var finished: std.ArrayList(V) = .empty;
    for (runs) |run| {
        if (c.finished(run)) try finished.append(a, run);
    }
    if (finished.items.len <= limit) return &.{};
    std.mem.sort(V, finished.items, {}, newer);
    var names: std.ArrayList(S) = .empty;
    var index = finished.items.len;
    while (index > limit) {
        index -= 1;
        const old = name(finished.items[index]);
        if (old.len > 0 and !j.eq(old, success) and !j.eq(old, answered)) try names.append(a, old);
    }
    return names.items;
}

fn publish(a: A, status: *V, run: V) !void {
    const result = j.get(run, "status");
    try j.put(a, status, "latestRevision", j.path(run, "spec.revision"));
    const repo = j.get(result, "image");
    const tags = j.items(j.get(result, "tags"));
    const digest = j.get(result, "imageDigest");
    if (repo == .string and tags.len > 0 and digest == .string) {
        const reference = try j.fmt(a, "{s}:{s}@{s}", .{ repo.string, j.text(tags[0]), digest.string });
        try j.put(a, status, "latestImage", j.string(reference));
    }
    const builder = j.get(result, "builder");
    const plan = j.get(result, "planDigest");
    if (repo == .string and builder == .string and plan == .string) {
        try j.set(a, status, "plan", .{
            .builder = builder.string,
            .image = try j.fmt(a, "{s}@{s}", .{ repo.string, plan.string }),
        });
    }
    const ports = j.get(result, "exposedPorts");
    try c.optional(a, status, "exposedPorts", if (j.items(ports).len == 0) .null else ports);
}

pub fn summarise(a: A, status: *V, runs: []const V, now: i64, generation: ?i64) !void {
    if (status.* == .null) status.* = j.obj();
    if (latestSuccess(runs)) |run| try publish(a, status, run);
    var newest: V = .null;
    var done: V = .null;
    var active = false;
    for (runs) |run| {
        if (c.order(c.created(run)) >= c.order(c.created(newest))) newest = run;
        if (!builtFrom(run, generation)) continue;
        if (!c.finished(run)) {
            active = true;
        } else if (finishedAt(run) >= finishedAt(done)) done = run;
    }
    try c.optional(a, status, "lastBuildRunRef", j.path(newest, "metadata.name"));
    if (done == .null) {
        try c.setCondition(a, status, "Ready", "Unknown", "NotBuilt", "", now, generation);
    } else if (j.eq(c.field(done, "status.phase"), "Succeeded")) {
        const message = try j.fmt(a, "{s} built {s}", .{ name(done), c.field(done, "spec.revision") });
        try c.setCondition(a, status, "Ready", "True", "Succeeded", message, now, generation);
    } else {
        const reason = c.field(done, "status.reason");
        const message = try j.fmt(a, "{s}: {s}", .{ name(done), c.field(done, "status.message") });
        try c.setCondition(a, status, "Ready", "False", if (reason.len == 0) "Failed" else reason, message, now, generation);
    }
    if (active) {
        try c.setCondition(a, status, "Reconciling", "True", "Building", "", now, generation);
    } else try c.removeCondition(a, status, "Reconciling");
    for (j.items(j.get(status.*, "conditions"))) |condition| {
        const kind = j.str(condition, "type");
        if ((j.eq(kind, "SourceReady") or j.eq(kind, "BuilderReady")) and j.eq(j.str(condition, "status"), "False")) {
            return c.setCondition(a, status, "Stalled", "True", j.str(condition, "reason"), j.str(condition, "message"), now, generation);
        }
    }
    try c.removeCondition(a, status, "Stalled");
}

pub fn notifyDue(build: V, runs: []const V) ?V {
    if (j.items(j.path(build, "spec.notify")).len == 0) return null;
    const latest = latestSuccess(runs) orelse return null;
    return if (j.path(latest, "status.notifiedAt") == .null) latest else null;
}

pub const KeelPayload = struct { name: S, tag: S };

pub fn keelPayload(repo: S, run: V) ?KeelPayload {
    const tags = j.items(j.path(run, "status.tags"));
    if (tags.len == 0) return null;
    return .{ .name = repo, .tag = j.text(tags[0]) };
}

pub fn image(a: A, build: V, default_registry: S) !S {
    const custom = j.path(build, "spec.output.image");
    if (custom == .string) return custom.string;
    return j.fmt(a, "{s}/{s}/{s}", .{ std.mem.trimEnd(u8, default_registry, "/"), c.field(build, "metadata.namespace"), name(build) });
}

pub fn registryHost(default_registry: S) S {
    const registry = std.mem.trimEnd(u8, default_registry, "/");
    return registry[0 .. std.mem.findScalar(u8, registry, '/') orelse registry.len];
}

pub fn repositories(a: A, default_registry: S, namespace: S, build_name: S) ![2]S {
    const registry = std.mem.trimEnd(u8, default_registry, "/");
    const prefix = registry[registryHost(registry).len..];
    const repo = try j.fmt(a, "{s}/{s}/{s}", .{ prefix, namespace, build_name });
    return .{ try j.fmt(a, "{s}/source", .{repo[1..]}), repo[1..] };
}

pub const Owned = struct { host: S, image: ?S, source: S };
pub const Ownership = union(enum) { ok: Owned, refused: c.Refusal };

pub fn owned(a: A, build: V, default_registry: S) !Ownership {
    const host = registryHost(default_registry);
    const source, const own = try repositories(a, default_registry, c.field(build, "metadata.namespace"), name(build));
    const reference = try image(a, build, default_registry);
    const base = reference[0 .. std.mem.findScalar(u8, reference, '@') orelse reference.len];
    const slash = std.mem.findScalar(u8, base, '/');
    const image_host = if (slash) |i| base[0..i] else "";
    const path = if (slash) |i| base[i + 1 ..] else base;
    const last_part = if (std.mem.findScalarLast(u8, path, '/')) |i| i + 1 else 0;
    const repo = path[0 .. std.mem.findScalarPos(u8, path, last_part, ':') orelse path.len];
    const local = j.eq(image_host, host);
    if (local and !j.eq(repo, own)) return .{ .refused = .{
        .reason = "InfraError",
        .message = try j.fmt(a, "an image on {s} must be {s}/{s}, the Build's own repository", .{ host, host, own }),
    } };
    return .{ .ok = .{ .host = host, .image = if (local) repo else null, .source = source } };
}

pub fn reusedPlan(build: V, repo: S) ?S {
    if (j.eq(j.text(c.annotation(build, "plan")), "fresh")) return null;
    const saved = j.path(build, "status.plan");
    if (!j.eq(j.str(saved, "builder"), c.field(build, "spec.builderRef"))) return null;
    const reference = j.str(saved, "image");
    const at = std.mem.findScalarLast(u8, reference, '@') orelse return null;
    const digest = reference[at + 1 ..];
    return if (j.eq(reference[0..at], repo) and core.isDigest(digest)) digest else null;
}

const testing = std.testing;
const f = @import("fixtures.zig");

test "manual rebuilds and generation edits are answered once even with stale status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var build = try j.parse(a,
        \\{"metadata":{"name":"api","uid":"uid","generation":1,"annotations":{"builder.aigo.dev/rebuild":"again"}},
        \\ "status":{"lastRunRevision":"abc","lastRunGeneration":1}}
    );
    const original = try runName(a, build, "abc");
    try testing.expectEqualStrings("api-mpjfd", original);
    try testing.expectEqualStrings(original, try runName(a, build, "abc"));
    try testing.expect(!j.eq(original, try runName(a, build, "def")));
    for ([_]S{ "other", "uid", "uid" }, [_]i64{ 1, 2, 1 }, [_]S{ "again", "again", "new" }) |uid, gen, request| {
        const changed = try j.from(a, .{ .metadata = .{
            .name = "api",
            .uid = uid,
            .generation = gen,
            .annotations = .{ .@"builder.aigo.dev/rebuild" = request },
        } });
        try testing.expect(!j.eq(original, try runName(a, changed, "abc")));
    }
    const active = try f.run(a, "team", "abc", 1, "Pending");
    const replace = try nextRun(a, build, "def", &.{active}, "webhook");
    try testing.expectEqualStrings("webhook", replace.create.?);
    try testing.expectEqualStrings("abc", replace.cancel[0]);
    try testing.expectEqualStrings("manual", (try nextRun(a, build, "abc", &.{active}, "poll")).create.?);
    try j.set(a, &build, "spec", .{ .concurrency = "Queue" });
    try testing.expect((try nextRun(a, build, "def", &.{active}, "poll")).create == null);
    const answer = try j.parse(a,
        \\{"metadata":{"name":"yes","annotations":{"builder.aigo.dev/rebuild":"again"}},"status":{"phase":"Failed"}}
    );
    try testing.expect(pendingRebuild(build, &.{answer}) == null);
    try testing.expect((try nextRun(a, build, "abc", &.{answer}, "poll")).create == null);
    try j.set(a, &build, "spec", .{ .@"suspend" = true });
    try testing.expect(pendingRebuild(build, &.{}) == null);
    try testing.expect((try nextRun(a, build, "def", &.{}, "poll")).create == null);
    j.remove(&build, "spec");
    try j.set(a, &build, "metadata", .{ .name = "api", .generation = 2, .uid = "uid" });
    try testing.expectEqualStrings("manual", (try nextRun(a, build, "abc", &.{active}, "poll")).create.?);
    const current = try j.parse(a,
        \\{"metadata":{"name":"new","annotations":{"builder.aigo.dev/build-generation":"2"}},"spec":{"revision":"abc"}}
    );
    try testing.expect((try nextRun(a, build, "abc", &.{current}, "poll")).create == null);
    try j.set(a, &build, "status", .{ .lastRunGeneration = 2, .lastRunRevision = "abc" });
    try testing.expect((try nextRun(a, build, "abc", &.{}, "poll")).create == null);
    try testing.expect((try nextRun(a, build, "failed", &.{try f.run(a, "team", "failed", 3, "Failed")}, "poll")).create == null);
}

test "prune oldest first protecting latest success, latest rebuild, active and within-limit runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = [_]V{
        try f.run(a, "n", "first", 1, "Succeeded"),
        try f.run(a, "n", "second", 2, "Failed"),
        try f.run(a, "n", "success", 3, "Succeeded"),
        try f.run(a, "n", "latest", 5, "Cancelled"),
        try f.run(a, "n", "active", 6, "Planning"),
        try j.parse(a,
            \\{"metadata":{"name":"request","creationTimestamp":"1970-01-01T00:00:04Z","annotations":{"builder.aigo.dev/rebuild":"one"}},"status":{"phase":"Failed"}}
        ),
    };
    const old = try prune(a, &list, 1);
    try testing.expectEqual(2, old.len);
    try testing.expectEqualStrings("first", old[0]);
    try testing.expectEqualStrings("second", old[1]);
    try testing.expectEqual(3, (try prune(a, &list, 0)).len);
}

test "run status preserves transition times by type and state and bounds observed rebuild" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var run = try j.parse(a,
        \\{"metadata":{"generation":3,"annotations":{"builder.aigo.dev/rebuild":"r"}}}
    );
    const pending = try runStatus(a, run, try j.from(a, .{ .phase = "Pending" }), 1);
    try testing.expectEqualStrings("r", j.str(pending, "observedRebuild"));
    try j.put(a, &run, "status", pending);
    const active = try runStatus(a, run, try j.from(a, .{ .phase = "Building" }), 3);
    try testing.expectEqual(1, c.stamp(f.condition(active, "Reconciling"), "lastTransitionTime").?);
    try testing.expectEqual(3, j.get(f.condition(active, "Ready"), "observedGeneration").integer);
    try j.put(a, &run, "status", active);
    for ([_]S{ "Failed", "Cancelled", "Unknown" }) |phase| {
        const done = try runStatus(a, run, try j.from(a, .{ .phase = phase, .reason = "OutOfMemory" }), 4);
        try testing.expectEqualStrings("OutOfMemory", j.str(f.condition(done, "Stalled"), "reason"));
        try testing.expect(f.condition(done, "Reconciling") == .null);
        try testing.expectEqual(1, c.stamp(f.condition(done, "Ready"), "lastTransitionTime").?);
    }
    const success = try runStatus(a, run, try j.from(a, .{ .phase = "Succeeded" }), 10);
    try testing.expectEqual(10, c.stamp(f.condition(success, "Ready"), "lastTransitionTime").?);
    try testing.expectEqual(1, j.items(j.get(success, "conditions")).len);
    const long: [1025]u8 = @splat('x');
    try j.set(a, &run, "metadata", .{ .annotations = .{ .@"builder.aigo.dev/rebuild" = long[0..] } });
    try testing.expect(j.get(try runStatus(a, run, success, 15), "observedRebuild") == .null);
}

test "summary publishes newest created success while readiness follows newest finished current generation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var early = try f.run(a, "n", "early", 1, "Succeeded");
    try j.set(a, &early, "status", .{ .phase = "Succeeded", .completionTime = "1970-01-01T00:00:09Z" });
    var newest = try f.run(a, "n", "new", 2, "Succeeded");
    try j.set(a, &newest, "status", .{
        .phase = "Succeeded",
        .image = "host/n/api",
        .builder = "agent",
        .tags = .{ "one", "two" },
        .imageDigest = f.digest,
        .planDigest = f.plan_digest,
        .exposedPorts = .{"80/tcp"},
    });
    const active = try f.run(a, "n", "active", 3, "Building");
    const list = [_]V{ newest, early, active };
    var status: V = .null;
    try summarise(a, &status, &list, 10, 1);
    try testing.expectEqualStrings("new", j.str(status, "latestRevision"));
    try testing.expectEqualStrings("active", j.str(status, "lastBuildRunRef"));
    try testing.expectEqualStrings("host/n/api:one@" ++ f.digest, j.str(status, "latestImage"));
    try testing.expectEqualStrings("host/n/api@" ++ f.plan_digest, c.field(status, "plan.image"));
    try testing.expectEqualStrings("80/tcp", j.text(j.items(j.get(status, "exposedPorts"))[0]));
    try testing.expectEqualStrings("early built early", j.str(f.condition(status, "Ready"), "message"));
    try testing.expectEqualStrings("Building", j.str(f.condition(status, "Reconciling"), "reason"));
    const build = try j.parse(a,
        \\{"spec":{"notify":[{"type":"keel"}]}}
    );
    try testing.expect(notifyDue(j.obj(), &list) == null);
    const due = notifyDue(build, &list).?;
    try testing.expectEqualStrings("one", keelPayload("host/n/api", due).?.tag);
    try testing.expect(keelPayload("host/n/api", early) == null);
    try j.set(a, &newest, "status", .{ .phase = "Succeeded", .notifiedAt = "1970-01-01T00:00:11Z" });
    try testing.expect(notifyDue(build, &.{ early, newest }) == null);
    try summarise(a, &status, &.{newest}, 12, 2);
    try testing.expectEqualStrings("Unknown", j.str(f.condition(status, "Ready"), "status"));
    try testing.expect(f.condition(status, "Reconciling") == .null);
    try testing.expect(j.get(status, "exposedPorts") == .null);
    try testing.expectEqualStrings("agent", c.field(status, "plan.builder"));
    try c.setCondition(a, &status, "BuilderReady", "False", "BuilderNotFound", "missing", 13, 1);
    const failed = try f.run(a, "n", "bad", 14, "Failed");
    try summarise(a, &status, &.{failed}, 15, 1);
    try testing.expectEqualStrings("Failed", j.str(f.condition(status, "Ready"), "reason"));
    try testing.expectEqualStrings("BuilderNotFound", j.str(f.condition(status, "Stalled"), "reason"));
    try c.setCondition(a, &status, "BuilderReady", "True", "Found", "", 16, 1);
    try summarise(a, &status, &.{}, 17, 1);
    try testing.expect(f.condition(status, "Stalled") == .null);
    try testing.expect(j.get(status, "lastBuildRunRef") == .null);
}

test "repository ownership strips tags and digests and plan reuse checks builder and repository" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const registry = "host:5000/team/";
    const repo = "host:5000/team/n/api";
    var build = try j.from(a, .{
        .metadata = .{ .name = "api", .namespace = "n" },
        .spec = .{ .builderRef = "agent" },
        .status = .{ .plan = .{ .builder = "agent", .image = repo ++ "@" ++ f.plan_digest } },
    });
    try testing.expectEqualStrings(repo, try image(a, build, registry));
    const local = (try owned(a, build, registry)).ok;
    try testing.expectEqualStrings("host:5000", local.host);
    try testing.expectEqualStrings("team/n/api/source", local.source);
    try testing.expectEqualStrings("team/n/api", local.image.?);
    try testing.expectEqualStrings(f.plan_digest, reusedPlan(build, repo).?);
    try testing.expect(reusedPlan(build, "other") == null);
    try j.set(a, &build, "spec", .{ .builderRef = "other", .output = .{ .image = repo ++ ":v1@" ++ f.digest } });
    try testing.expect(reusedPlan(build, repo) == null);
    try testing.expectEqualStrings("team/n/api", (try owned(a, build, registry)).ok.image.?);
    try j.set(a, &build, "spec", .{ .builderRef = "agent", .output = .{ .image = "host:5000/team/other/api" } });
    try testing.expectEqualStrings("InfraError", (try owned(a, build, registry)).refused.reason);
    try j.set(a, &build, "metadata", .{ .annotations = .{ .@"builder.aigo.dev/plan" = "fresh" } });
    try testing.expect(reusedPlan(build, repo) == null);
    try testing.expect((try owned(a, build, "another")).ok.image == null);
}
