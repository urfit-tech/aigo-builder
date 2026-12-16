const std = @import("std");
const core = @import("../core.zig");
const git = @import("../git.zig");
const github = @import("../github.zig");
const registry = @import("../registry.zig");
const timing = @import("../timing.zig");
const decide = @import("../decide.zig");
const common = @import("../decide/common.zig");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const events = @import("events.zig");
const Settings = @import("config.zig").Settings;
const A = j.A;
const S = j.S;
const V = j.V;
const Client = kube.Client;

const generation_key = core.group ++ "/build-generation";
const rebuild_key = core.group ++ "/rebuild";

pub const Snapshot = struct {
    builders: std.StringHashMapUnmanaged(void),
    by_build: std.StringHashMapUnmanaged(std.ArrayList(V)) = .empty,

    pub fn init(a: A, builders: std.StringHashMapUnmanaged(void), runs: []const V) !Snapshot {
        var out = Snapshot{ .builders = builders };
        for (runs) |run| {
            const key = try j.fmt(a, "{s}/{s}", .{ kube.ns(run), common.field(run, "spec.buildRef") });
            const entry = try out.by_build.getOrPut(a, key);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(a, run);
        }
        return out;
    }
};

fn create(client: *const Client, build: V, revision: S, ref: V, trigger: S) !V {
    const a = client.a;
    const namespace = kube.ns(build);
    const name = try decide.runName(a, build, revision);
    const generation = try j.fmt(a, "{d}", .{common.generation(build) orelse 0});
    var annotations = j.obj();
    try j.put(a, &annotations, generation_key, j.string(generation));
    const rebuild = common.annotation(build, "rebuild");
    if (rebuild == .string) try j.put(a, &annotations, rebuild_key, rebuild);
    var wanted = try j.from(a, .{
        .apiVersion = core.api_version,
        .kind = "BuildRun",
        .metadata = .{
            .name = name,
            .namespace = namespace,
            .annotations = annotations,
            .labels = .{ .@"builder.aigo.dev/build" = kube.name(build), .@"app.kubernetes.io/managed-by" = core.manager },
            .ownerReferences = .{try kube.owner(a, build)},
        },
        .spec = .{ .buildRef = kube.name(build), .revision = revision, .ref = if (ref == .string) @as(?S, ref.string) else null, .trigger = trigger },
    });
    return client.create(.buildruns, namespace, wanted) catch |err| {
        if (err != error.Conflict) return err;
        const existing = try client.get(.buildruns, namespace, name);
        if (kube.controlledBy(existing, kube.uid(build)) and
            j.eq(common.field(existing, "spec.revision"), revision) and
            j.eq(kube.annotation(existing, generation_key), generation) and
            j.equal(common.annotation(existing, "rebuild"), rebuild))
        {
            return existing;
        }
        const meta = wanted.object.getPtr("metadata").?;
        j.remove(meta, "name");
        try j.put(a, meta, "generateName", j.string(try j.fmt(a, "{s}-", .{kube.name(build)})));
        return client.create(.buildruns, namespace, wanted);
    };
}

fn cancel(client: *const Client, cfg: Settings, build: V, run: V, now: i64) !void {
    var status = try common.copy(client.a, j.get(run, "status"));
    try j.put(client.a, &status, "phase", j.string("Cancelled"));
    try j.put(client.a, &status, "reason", j.string("Cancelled"));
    try j.put(client.a, &status, "message", j.string("a newer run replaced it"));
    try j.put(client.a, &status, "completionTime", j.string(try timing.format(client.a, now)));
    try client.status(.buildruns, run, try decide.runStatus(client.a, run, status, now));
    try github.report(client, cfg.github, build, run, status, now);
    const job = try client.get(.jobs, kube.ns(run), kube.name(run));
    if (decide.controls(run, job)) try client.delete(.jobs, kube.ns(run), job);
}

fn resolveGit(client: *const Client, cfg: Settings, build: V, ref: S, status: *V, now: i64) !S {
    const started = try timing.timestamp(client.a, client.io);
    const app = j.path(build, "spec.source.git.githubApp") != .null;
    const credentials: git.Credentials = if (app) .{ .basic = .{
        .username = "x-access-token",
        .password = try github.controllerToken(client, cfg.github, build, now),
    } } else try git.load(client, build);
    const resolved = try git.resolve(client.a, client.io, common.field(build, "spec.source.git.url"), ref, credentials);
    try j.put(client.a, status, "lastResolvedAt", j.string(started));
    try j.put(client.a, status, "resolvedRef", j.string(resolved.name));
    return resolved.commit;
}

pub const Retry = struct {
    key: u64,
    after: i64 = 0,

    pub fn init(build: V) Retry {
        var hash = std.hash.Wyhash.init(0);
        hash.update(kube.uid(build));
        hash.update(std.mem.asBytes(&(common.generation(build) orelse @as(i64, 0))));
        hash.update(kube.annotation(build, rebuild_key));
        hash.update(common.field(build, "status.lastWebhookAt"));
        return .{ .key = hash.final() };
    }
};

fn source(client: *const Client, cfg: Settings, build: V, status: *V, force: bool, now: i64, retry: *Retry) !?S {
    const a = client.a;
    const generation = common.generation(build);
    const src = j.path(build, "spec.source");
    if (j.eq(j.str(src, "type"), "archive")) {
        const ready = try decide.archiveSource(a, j.get(src, "archive"));
        try j.put(a, status, "sourceMode", j.string("Archive"));
        try common.optional(a, status, "remoteRevision", if (ready.digest) |d| j.string(d) else .null);
        j.remove(status, "resolvedRef");
        try decide.setCondition(a, status, "SourceReady", ready.status, ready.reason, ready.message, now, generation);
        return ready.digest;
    }
    const app = j.path(src, "git.githubApp") != .null;
    try j.put(a, status, "sourceMode", j.string(if (app) "GitHubApp" else "PlainGit"));
    const original = j.get(build, "status");
    const poll = timing.duration(common.field(build, "spec.triggers.pollInterval")) orelse decide.defaultPoll(build, cfg.webhook_addr != null);
    if (now < retry.after) return null;
    retry.after = 0;
    const ref_field = j.path(src, "git.ref");
    const ref = if (ref_field == .string) ref_field.string else "HEAD";
    const current = if (decide.needsResolve(original, generation, force, poll, now))
        resolveGit(client, cfg, build, ref, status, now) catch |err| {
            if (err == error.Canceled) return err;
            const reason = switch (err) {
                error.InstallationNotAllowed, error.GitHubAppMissing => @errorName(err),
                else => git.reason(err),
            };
            const message = try j.fmt(a, "cannot resolve {s}: {s}", .{ ref, @errorName(err) });
            try decide.setCondition(a, status, "SourceReady", "False", reason, message, now, generation);
            retry.after = now + @as(i64, @intCast(@max(1, decide.nextPoll(status.*, poll, now) / std.time.ns_per_s)));
            return null;
        }
    else
        j.str(original, "remoteRevision");
    const resolved = j.get(status.*, "resolvedRef");
    const message = try decide.resolvedMessage(a, ref, if (resolved == .string) resolved.string else null, current);
    try j.put(a, status, "remoteRevision", j.string(current));
    try decide.setCondition(a, status, "SourceReady", "True", "Resolved", message, now, generation);
    return current;
}

fn prune(client: *const Client, runs: *std.ArrayList(V), limit: usize) !void {
    for (try decide.prune(client.a, runs.items, limit)) |name| {
        for (runs.items, 0..) |run, i| {
            if (!j.eq(kube.name(run), name)) continue;
            try client.delete(.buildruns, kube.ns(run), run);
            _ = runs.orderedRemove(i);
            break;
        }
    }
}

pub fn reconcile(client: *const Client, cfg: Settings, build: V, now: i64, snapshot: *const Snapshot, retry: *Retry) !void {
    const a = client.a;
    const namespace = kube.ns(build);
    const gen = common.generation(build);
    try registry.claim(client, cfg.registry, build, now);
    const old = try common.copy(a, j.get(build, "status"));
    var status = try common.copy(a, old);
    j.remove(&status, "lastWebhookAt");
    const builder_name = common.field(build, "spec.builderRef");
    const found = snapshot.builders.contains(builder_name);
    const ready = try decide.builderReady(a, found, builder_name);
    try decide.setCondition(a, &status, "BuilderReady", ready.status, ready.reason, ready.message, now, gen);

    const key = try j.fmt(a, "{s}/{s}", .{ namespace, kube.name(build) });
    var runs: std.ArrayList(V) = .empty;
    if (snapshot.by_build.get(key)) |known| try runs.appendSlice(a, known.items);
    const woken = decide.wake(old, now) == .now;
    const force = decide.pendingRebuild(build, runs.items) != null or woken;
    const revision = try source(client, cfg, build, &status, force, now, retry);
    if (revision != null and found) {
        const sha = revision.?;
        const next = try decide.nextRun(a, build, sha, runs.items, if (woken) "webhook" else "poll");
        for (next.cancel) |name| {
            for (runs.items) |run| if (j.eq(name, kube.name(run))) try cancel(client, cfg, build, run, now);
        }
        if (next.create) |trigger| {
            const run = try create(client, build, sha, j.get(status, "resolvedRef"), trigger);
            try j.put(a, &status, "lastRunRevision", j.string(sha));
            if (gen) |g| try j.put(a, &status, "lastRunGeneration", .{ .integer = g });
            for (runs.items) |known| {
                if (j.eq(kube.name(known), kube.name(run))) break;
            } else try runs.append(a, run);
        }
    }
    const history = j.int(j.path(build, "spec.historyLimit"), decide.DEFAULT_HISTORY);
    try prune(client, &runs, std.math.cast(usize, history) orelse decide.DEFAULT_HISTORY);
    const upload = try registry.upload(client, cfg.registry, build, now);
    if (upload != .null) try j.put(a, &status, "uploadToken", upload);
    try decide.summarise(a, &status, runs.items, now, gen);
    if (gen) |g| try j.put(a, &status, "observedGeneration", .{ .integer = g });
    var previous = old;
    j.remove(&previous, "lastWebhookAt");
    if (!j.equal(previous, status)) try client.status(.builds, build, status);
    if (decide.notifyDue(build, runs.items)) |run| {
        try events.notify(client, build, run, try decide.image(a, build, cfg.registry.default_registry), now);
    }
}
