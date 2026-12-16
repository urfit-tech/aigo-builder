const std = @import("std");
const kube = @import("../kube.zig");
const j = @import("../json.zig");
const decide = @import("../decide.zig");
const registry = @import("../registry.zig");
const timing = @import("../timing.zig");
const build = @import("build.zig");
const scheduler = @import("scheduler.zig");
const daemon = @import("daemon.zig");
const Settings = @import("config.zig").Settings;
const Signals = @import("watch.zig").Signals;
const Versions = @import("watch.zig").Versions;
const Io = std.Io;
const V = j.V;
const allocator = std.heap.smp_allocator;
const parallelism = 8;

const BuilderIndex = struct {
    arena: std.heap.ArenaAllocator = .init(allocator),
    version: j.S = "",
    names: std.StringHashMapUnmanaged(void) = .empty,

    fn refresh(self: *BuilderIndex, client: *const kube.Client, version: j.S) ![]const V {
        if (version.len != 0 and !j.eq(version, "0") and j.eq(self.version, version)) return &.{};
        const builders = try client.discover(.clusterbuilders, "", version);
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        self.names = .empty;
        for (builders) |builder| try self.names.put(a, try a.dupe(u8, kube.name(builder)), {});
        self.version = try a.dupe(u8, version);
        return builders;
    }
};

const Batch = struct {
    client: *const kube.Client,
    settings: Settings,
    snapshot: build.Snapshot,
    slots: Io.Semaphore = .{ .permits = parallelism },
    failed: std.atomic.Value(bool) = .init(false),

    fn handle(self: *Batch, object: V, retry: *build.Retry) Io.Cancelable!void {
        defer self.slots.post(self.client.io);
        if (j.path(object, "metadata.deletionTimestamp") != .null) return;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const client = self.client.fork(arena.allocator());
        build.reconcile(&client, self.settings, object, timing.now(client.io), &self.snapshot, retry) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            retry.after = 0;
            self.failed.store(true, .release);
            std.log.warn("Build {s}/{s}: {s}", .{ kube.ns(object), kube.name(object), @errorName(err) });
        };
    }
};

pub const Engine = struct {
    cfg: Settings,
    io: Io,
    api: kube.Config,
    signals: Signals = .{},
    ca: ?j.S = null,
    ca_mutex: Io.Mutex = .init,
    sweep_at: i64 = 0,
    builders: BuilderIndex = .{},
    retries: std.AutoHashMapUnmanaged(u64, i64) = .empty,

    pub fn deinit(self: *Engine) void {
        self.builders.arena.deinit();
        if (self.ca) |ca| allocator.free(ca);
        self.retries.deinit(allocator);
    }

    fn newClient(self: *Engine, a: j.A, session: *kube.Session) !kube.Client {
        var client = try session.open(a, self.io, self.api);
        client.stopping = &self.signals.stopping;
        return client;
    }

    fn settings(self: *Engine, a: j.A) !Settings {
        var copy = self.cfg;
        try self.ca_mutex.lock(self.io);
        defer self.ca_mutex.unlock(self.io);
        if (self.ca) |pem| copy.registry.ca_pem = try a.dupe(u8, pem);
        return copy;
    }

    fn refreshCa(self: *Engine, client: *const kube.Client) !void {
        if (self.cfg.registry.ca_ref == null) return;
        var config = (try self.settings(client.a)).registry;
        config.namespace = self.cfg.daemon_namespace;
        const next = try registry.syncCa(client, config) orelse return;
        if (config.ca_pem) |old| if (j.eq(next, old)) return;
        try self.ca_mutex.lock(self.io);
        defer self.ca_mutex.unlock(self.io);
        const copy = try allocator.dupe(u8, next);
        if (self.ca) |old| allocator.free(old);
        self.ca = copy;
    }

    fn prepare(self: *Engine, session: *kube.Session) !void {
        if (self.cfg.registry.ca_ref == null) return;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const client = try self.newClient(arena.allocator(), session);
        try self.refreshCa(&client);
    }

    fn publish(self: *Engine, client: *const kube.Client, builder: V) !void {
        const cfg = self.cfg;
        const status = try decide.clusterBuilderStatus(client.a, builder, cfg.resources, cfg.ceiling, cfg.concurrent, timing.now(self.io));
        try client.status(.clusterbuilders, builder, status);
    }

    fn builds(self: *Engine, client: *const kube.Client, cfg: Settings, versions: Versions) !i64 {
        errdefer self.builders.version = "";
        const builders = try self.builders.refresh(client, versions.clusterbuilders.slice());
        const objects = try client.discover(.builds, "", versions.builds.slice());
        const history = try client.discover(.buildruns, "", versions.buildruns.slice());
        var batch = Batch{
            .client = client,
            .settings = cfg,
            .snapshot = try build.Snapshot.init(client.a, self.builders.names, history),
        };
        for (builders) |builder| {
            if (j.path(builder, "metadata.deletionTimestamp") != .null) continue;
            self.publish(client, builder) catch |err| {
                if (err == error.Canceled) return err;
                batch.failed.store(true, .release);
                std.log.warn("ClusterBuilder {s}: {s}", .{ kube.name(builder), @errorName(err) });
            };
        }
        var delay: i64 = 30;
        const retries = try client.a.alloc(build.Retry, objects.len);
        var group: Io.Group = .init;
        defer group.cancel(self.io);
        for (objects, retries) |object, *retry| {
            retry.* = build.Retry.init(object);
            retry.after = self.retries.get(retry.key) orelse 0;
            const status = j.get(object, "status");
            const now = timing.now(self.io);
            if (decide.wake(status, now) == .after) delay = 1;
            if (j.path(object, "spec.source.git") != .null) {
                const override = j.text(j.path(object, "spec.triggers.pollInterval"));
                const interval = timing.duration(override) orelse decide.defaultPoll(object, cfg.webhook_addr != null);
                const seconds: i64 = @intCast(@max(1, interval / std.time.ns_per_s));
                const last = timing.parse(j.str(status, "lastResolvedAt")) orelse now;
                const due = if (retry.after > now) retry.after - now else if (last + seconds > now) last + seconds - now else seconds;
                delay = @min(delay, due);
            }
            try batch.slots.wait(self.io);
            if (cfg.once) try batch.handle(object, retry) else try group.concurrent(self.io, Batch.handle, .{ &batch, object, retry });
        }
        try group.await(self.io);
        self.retries.clearRetainingCapacity();
        for (retries) |retry| if (retry.after != 0) try self.retries.put(allocator, retry.key, retry.after);
        if (batch.failed.load(.acquire)) return error.ReconciliationFailed;
        return delay;
    }

    fn candidates(client: *const kube.Client, version: j.S) ![]const V {
        if (version.len != 0 and !j.eq(version, "0")) {
            // Use watch data only to find work. Re-read the actual object
            // before acting on it, or get a current snapshot for a whole queue.
            const visible = try client.discover(.buildruns, decide.UNFINISHED, version);
            if (visible.len == 0) return &.{};
            if (visible.len == 1) {
                const hint = visible[0];
                const current = try client.get(.buildruns, kube.ns(hint), kube.name(hint));
                if (current == .null or !j.eq(kube.uid(hint), kube.uid(current)) or
                    decide.isFinished(j.text(j.path(current, "status.phase")))) return &.{};
                const result = try client.a.alloc(V, 1);
                result[0] = current;
                return result;
            }
        }
        return client.selected(.buildruns, "", "", decide.UNFINISHED);
    }

    fn runs(self: *Engine, client: *const kube.Client, cfg: Settings, versions: Versions) !i64 {
        const now = timing.now(self.io);
        var failed = false;
        if (now >= self.sweep_at) {
            daemon.sweep(client, cfg, now) catch |err| {
                if (err == error.Canceled) return err;
                std.log.warn("daemon cleanup: {s}", .{@errorName(err)});
                failed = true;
            };
            self.sweep_at = now + 30;
        }
        const objects = try candidates(client, versions.buildruns.slice());
        if (try scheduler.reconcile(client, cfg, objects) or failed) return error.ReconciliationFailed;
        return if (objects.len > 0) 5 else 30;
    }

    const Work = enum { builds, runs, housekeeping };

    fn cycle(self: *Engine, work: Work, session: *kube.Session, versions: Versions) !i64 {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const client = try self.newClient(a, session);
        if (work == .housekeeping) {
            if (!self.cfg.once) try self.refreshCa(&client);
            try registry.sweep(&client, (try self.settings(a)).registry, timing.now(self.io));
            return 30;
        }
        const cfg = try self.settings(a);
        return if (work == .runs) self.runs(&client, cfg, versions) else self.builds(&client, cfg, versions);
    }

    fn process(self: *Engine, work: Work, signal: *Io.Event) Io.Cancelable!void {
        var session = kube.Session{};
        defer session.deinit();
        var triggered = false;
        while (!self.signals.stopping.load(.acquire)) {
            signal.reset();
            const versions = if (triggered) self.signals.snapshot(self.io) else Versions{};
            triggered = false;
            const delay = self.cycle(work, &session, versions) catch |err| retry: {
                if (err == error.Canceled) return error.Canceled;
                std.log.warn("resync {s}: {s}", .{ @tagName(work), @errorName(err) });
                break :retry 5;
            };
            if (self.signals.stopping.load(.acquire)) return;
            signal.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(delay) } }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => continue,
            };
            triggered = true;
            // Merge bursts of related watch events before taking the next snapshot.
            try Io.sleep(self.io, .fromMilliseconds(4), .awake);
        }
    }

    pub fn workLoop(self: *Engine) anyerror!void {
        var session = kube.Session{};
        defer session.deinit();
        try self.prepare(&session);
        if (self.cfg.once) {
            var failed = false;
            for ([_]Work{ .housekeeping, .builds, .runs }) |work| {
                _ = self.cycle(work, &session, .{}) catch |err| {
                    if (err == error.Canceled) return err;
                    std.log.warn("{s}: {s}", .{ @tagName(work), @errorName(err) });
                    failed = true;
                    continue;
                };
            }
            if (failed) return error.ReconciliationFailed;
            return;
        }
        var group: Io.Group = .init;
        defer {
            self.signals.stopping.store(true, .release);
            group.cancel(self.io);
        }
        try self.signals.start(self.io, &group, self.api, self.cfg.daemon_namespace);
        try group.concurrent(self.io, process, .{ self, .builds, &self.signals.builds });
        try group.concurrent(self.io, process, .{ self, .runs, &self.signals.runs });
        try group.concurrent(self.io, process, .{ self, .housekeeping, &self.signals.housekeeping });
        try group.await(self.io);
    }
};

test "watch discovery cannot admit a cancelled, deleted or replaced BuildRun" {
    const t = std.testing;
    const fixture = @import("../registry/fixture.zig");
    const core = @import("../core.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    const collection = try kube.Resource.buildruns.collection(a, "");
    const selector = try @import("../http.zig").escape(a, decide.UNFINISHED);
    const path = try j.fmt(a, "{s}?limit=100&fieldSelector={s}", .{ collection, selector });
    const lookup = "/apis/" ++ core.api_version ++ "/namespaces/team/buildruns/run";
    const hint = fixture.Step{
        .target = try j.fmt(a, "{s}&resourceVersion=13&resourceVersionMatch=NotOlderThan", .{path}),
        .response =
        \\{"items":[{"metadata":{"namespace":"team","name":"run","uid":"original"},"status":{"phase":"Pending"}}]}
        ,
    };
    var steps = [_]fixture.Step{
        hint,
        .{ .target = lookup, .response =
        \\{"metadata":{"uid":"original"},"status":{"phase":"Cancelled"}}
        },
        hint,
        .{ .target = lookup, .status = .not_found },
        hint,
        .{ .target = lookup, .response =
        \\{"metadata":{"uid":"replacement"}}
        },
        hint,
        .{ .target = lookup, .response =
        \\{"metadata":{"uid":"original","resourceVersion":"15"},"status":{"phase":"Building"}}
        },
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    for (0..3) |_| try t.expectEqual(0, (try Engine.candidates(&client, "13")).len);
    const actual = try Engine.candidates(&client, "13");
    try t.expectEqual(1, actual.len);
    try t.expectEqualStrings("15", kube.version(actual[0]));
    try serving.await(t.io);
}
