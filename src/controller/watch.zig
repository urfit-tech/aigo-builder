const std = @import("std");
const core = @import("../core.zig");
const kube = @import("../kube.zig");
const http = @import("../http.zig");
const j = @import("../json.zig");
const Io = std.Io;
const S = j.S;

const Version = struct {
    bytes: [512]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Version) S {
        return self.bytes[0..self.len];
    }
};

pub const Versions = struct {
    clusterbuilders: Version = .{},
    builds: Version = .{},
    buildruns: Version = .{},
};

pub const Signals = struct {
    builds: Io.Event = .unset,
    runs: Io.Event = .unset,
    housekeeping: Io.Event = .unset,
    mutex: Io.Mutex = .init,
    versions: Versions = .{},
    stopping: std.atomic.Value(bool) = .init(false),

    pub fn snapshot(self: *Signals, io: Io) Versions {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.versions;
    }

    fn record(self: *Signals, io: Io, kind: kube.Resource, id: S) void {
        const version = switch (kind) {
            .clusterbuilders => &self.versions.clusterbuilders,
            .builds => &self.versions.builds,
            .buildruns => &self.versions.buildruns,
            else => return,
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        @memcpy(version.bytes[0..id.len], id);
        version.len = id.len;
    }

    fn changed(self: *Signals, io: Io, kind: kube.Resource, deleted: bool) void {
        switch (kind) {
            .builds => {
                self.builds.set(io);
                if (deleted) self.housekeeping.set(io);
            },
            .clusterbuilders, .buildruns => {
                self.builds.set(io);
                self.runs.set(io);
            },
            .jobs, .pods, .statefulsets => self.runs.set(io),
            else => unreachable,
        }
    }

    fn event(self: *Signals, io: Io, kind: kube.Resource, tag: S, object: j.V) void {
        if (j.eq(tag, "BOOKMARK")) return;
        // A Build summarises its immutable runs as active or finished. Progress
        // within an active run only needs the run controller.
        if (kind == .buildruns and j.eq(tag, "MODIFIED") and j.path(object, "metadata.deletionTimestamp") == .null) {
            const phase = j.text(j.path(object, "status.phase"));
            if (j.eq(phase, "Pending") or j.eq(phase, "Planning") or j.eq(phase, "Building")) {
                self.runs.set(io);
                return;
            }
        }
        self.changed(io, kind, j.eq(tag, "DELETED"));
    }

    pub fn start(self: *Signals, io: Io, group: *Io.Group, cfg: kube.Config, daemon_namespace: S) !void {
        for ([_]kube.Resource{ .clusterbuilders, .builds, .buildruns, .jobs, .pods, .statefulsets }) |kind| {
            try group.concurrent(io, follow, .{ self, io, cfg, kind, daemon_namespace });
        }
    }
};

fn follow(signals: *Signals, io: Io, cfg: kube.Config, kind: kube.Resource, daemon_namespace: S) Io.Cancelable!void {
    var cursor = Cursor{ .signals = signals, .kind = kind };
    while (!signals.stopping.load(.acquire)) {
        const started = Io.Timestamp.now(io, .awake);
        cursor.watch(io, cfg, daemon_namespace) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Gone => cursor.len = 0,
            else => std.log.warn("watch {s}: {s}", .{ @tagName(kind), @errorName(err) }),
        };
        if (signals.stopping.load(.acquire)) return;
        if (started.durationTo(Io.Timestamp.now(io, .awake)).toSeconds() < 1) try Io.sleep(io, .fromSeconds(2), .awake);
    }
}

const Cursor = struct {
    signals: *Signals,
    kind: kube.Resource,
    version: [512]u8 = undefined,
    len: usize = 0,

    fn remember(self: *Cursor, io: Io, id: S) !void {
        if (id.len == 0 or id.len > self.version.len) return error.BadWatchVersion;
        @memcpy(self.version[0..id.len], id);
        self.len = id.len;
        self.signals.record(io, self.kind, id);
    }

    fn consume(context: *anyopaque, io: Io, reader: *Io.Reader) anyerror!void {
        const self: *Cursor = @ptrCast(@alignCast(context));
        while (!self.signals.stopping.load(.acquire)) {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var line = Io.Writer.Allocating.init(a);
            _ = try reader.streamDelimiterLimit(&line.writer, '\n', .limited(4 << 20));
            _ = reader.takeByte() catch |err| if (err == error.EndOfStream) return else return err;
            if (line.written().len == 0) continue;
            const event = try j.parse(a, line.written());
            const tag = j.str(event, "type");
            if (j.eq(tag, "ERROR")) return error.Gone;
            const object = j.get(event, "object");
            try self.remember(io, kube.version(object));
            self.signals.event(io, self.kind, tag, object);
        }
    }

    fn watch(self: *Cursor, io: Io, cfg: kube.Config, daemon_namespace: S) !void {
        defer self.signals.record(io, self.kind, "");
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const client = try kube.Client.init(a, io, cfg);
        const ns = if (self.kind == .statefulsets) daemon_namespace else "";
        const path = try self.kind.collection(a, ns);
        const selector = switch (self.kind) {
            .jobs => "app.kubernetes.io/managed-by=" ++ core.manager,
            .pods, .statefulsets => core.group ++ "/namespace",
            else => @as(S, ""),
        };
        const filter = if (selector.len != 0) try j.fmt(a, "&labelSelector={s}", .{try http.escape(a, selector)}) else "";
        if (self.len == 0) {
            const page = try client.call(.GET, try j.fmt(a, "{s}?limit=1{s}", .{ path, filter }), .null, "application/json");
            try self.remember(io, kube.version(page));
            self.signals.changed(io, self.kind, false);
        }
        const url = try j.fmt(a, "{s}{s}?watch=true&allowWatchBookmarks=true&timeoutSeconds=60&resourceVersion={s}{s}", .{
            client.server, path, try http.escape(a, self.version[0..self.len]), filter,
        });
        const headers = [_]http.Header{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Authorization", .value = client.authorization orelse "" },
        };
        const response = try http.request(a, io, url, .{
            .headers = headers[0..if (client.authorization == null) @as(usize, 1) else 2],
            .ca_pem = client.ca_pem,
            .only_ca = client.ca_pem != null,
            .timeout_seconds = 75,
            .stream = .{ .context = self, .read = consume },
        });
        if (response.status == 410) return error.Gone;
        if (!response.success()) return error.WatchFailed;
    }
};

test "bookmarks advance the watch cursor and only changes trigger work" {
    const t = std.testing;
    var signals = Signals{};
    var cursor = Cursor{ .signals = &signals, .kind = .buildruns };
    var bookmark = Io.Reader.fixed("{\"type\":\"BOOKMARK\",\"object\":{\"metadata\":{\"resourceVersion\":\"r1\"}}}\n");
    try Cursor.consume(&cursor, t.io, &bookmark);
    try t.expectEqualStrings("r1", cursor.version[0..cursor.len]);
    try t.expect(!signals.builds.isSet());
    var events = Io.Reader.fixed("{\"type\":\"MODIFIED\",\"object\":{\"metadata\":{\"resourceVersion\":\"r2\"}}}\n{\"type\":\"ERROR\",\"object\":{\"code\":410}}\n");
    try t.expectError(error.Gone, Cursor.consume(&cursor, t.io, &events));
    try t.expectEqualStrings("r2", cursor.version[0..cursor.len]);
    try t.expect(signals.builds.isSet() and signals.runs.isSet());
}

test "only active progress is local to runs and watch floors stay separate" {
    const t = std.testing;
    var signals = Signals{};
    var cursor = Cursor{ .signals = &signals, .kind = .buildruns };
    var progress = Io.Reader.fixed(
        \\{"type":"MODIFIED","object":{"metadata":{"resourceVersion":"r-2"},"status":{"phase":"Pending"}}}
        \\
    );
    try Cursor.consume(&cursor, t.io, &progress);
    try t.expect(!signals.builds.isSet() and signals.runs.isSet());
    const seen = signals.snapshot(t.io);
    try t.expectEqualStrings("r-2", seen.buildruns.slice());
    try t.expectEqualStrings("", seen.builds.slice());
    signals.runs.reset();
    var complete = Io.Reader.fixed(
        \\{"type":"MODIFIED","object":{"metadata":{"resourceVersion":"r-3"},"status":{"phase":"Succeeded"}}}
        \\
    );
    try Cursor.consume(&cursor, t.io, &complete);
    try t.expect(signals.builds.isSet() and signals.runs.isSet());
    signals.record(t.io, .buildruns, "");
    try t.expectEqualStrings("", signals.snapshot(t.io).buildruns.slice());
    try t.expectEqualStrings("r-2", seen.buildruns.slice());
}
