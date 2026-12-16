const std = @import("std");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const timing = @import("../timing.zig");
const admission = @import("admission.zig");
const run = @import("run.zig");
const Settings = @import("config.zig").Settings;
const Io = std.Io;
const V = j.V;

const parallelism = 12;

fn readBuilders(client: *const kube.Client, lookups: []run.Lookup) !void {
    var reads: Io.Group = .init;
    defer reads.cancel(client.io);
    for (lookups, 0..) |*lookup, i| {
        const name = lookup.builder_name orelse continue;
        for (lookups[0..i]) |*earlier| {
            if (j.eq(earlier.builder_name orelse continue, name)) break;
        } else {
            if (lookups.len == 1) {
                run.Lookup.readBuilder(client, name, lookups);
            } else {
                reads.concurrent(client.io, run.Lookup.readBuilder, .{ client, name, lookups[i..] }) catch
                    run.Lookup.readBuilder(client, name, lookups[i..]);
            }
        }
    }
    try reads.await(client.io);
}

pub fn reconcile(client: *const kube.Client, cfg: Settings, objects: []const V) !bool {
    if (cfg.once or objects.len < 2) return process(client, cfg, objects, objects);

    // Runs with a recorded Job can only observe or finish it. Only the
    // remaining runs participate in the serial admission loop.
    var active: std.ArrayList(V) = .empty;
    var waiting: std.ArrayList(V) = .empty;
    for (objects) |object| {
        const list = if (j.path(object, "status.jobRef") != .null) &active else &waiting;
        try list.append(client.a, object);
    }
    if (active.items.len == 0) return process(client, cfg, objects, objects);
    if (waiting.items.len == 0) return process(client, cfg, objects, &.{});

    const io = client.io;
    var observations = io.concurrent(process, .{ client, cfg, active.items, &.{} }) catch
        return process(client, cfg, objects, objects);
    errdefer _ = observations.cancel(io) catch {};
    const waiting_failed = try process(client, cfg, waiting.items, objects);
    const active_failed = try observations.await(io);
    return waiting_failed or active_failed;
}

fn process(client: *const kube.Client, cfg: Settings, items: []const V, inventory: []const V) !bool {
    var queue = admission.Queue{};
    defer queue.deinit();
    if (inventory.len > 1) try queue.seed(inventory);

    const io = client.io;
    const width: usize = if (cfg.once) 1 else parallelism;
    var failed = false;
    var batches = std.mem.window(V, items, width, width);
    while (batches.next()) |batch| {
        var storage: [parallelism]run.Lookup = @splat(.{});
        const lookups = storage[0..batch.len];
        defer for (lookups) |*lookup| lookup.deinit(io);
        var reads: Io.Group = .init;
        defer reads.cancel(io);
        const full = batch.len > 1 and queue.snapshot != null and queue.snapshot.?.clusterFull(cfg.max_cluster);
        for (batch, lookups) |object, *lookup| {
            if (batch.len == 1) {
                lookup.read(client, object, false);
            } else {
                reads.concurrent(io, run.Lookup.read, .{ lookup, client, object, full }) catch
                    lookup.read(client, object, full);
            }
        }
        try reads.await(io);
        try readBuilders(client, lookups);
        for (batch, lookups) |object, *lookup| {
            run.reconcile(client, cfg, &queue, object, timing.now(io), lookup) catch |err|
                try report(&queue, object, err, &failed);
        }
        for (batch, lookups) |object, *lookup| {
            if (lookup.publication) |*task| task.await(io) catch |err|
                try report(&queue, object, err, &failed);
        }
    }
    return failed;
}

fn report(queue: *admission.Queue, object: V, err: anyerror, failed: *bool) Io.Cancelable!void {
    queue.snapshot = null;
    if (err == error.RunChanged) return;
    if (err == error.Canceled) return error.Canceled;
    std.log.warn("BuildRun {s}/{s}: {s}", .{ kube.ns(object), kube.name(object), @errorName(err) });
    failed.* = true;
}

test "only a successful builder lookup is shared and only within the batch" {
    const t = std.testing;
    const fixture = @import("../registry/fixture.zig");
    const core = @import("../core.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    const path = "/apis/" ++ core.api_version ++ "/clusterbuilders/shared";
    var steps = [_]fixture.Step{
        .{ .target = path, .status = .not_found },
        .{ .target = path, .status = .forbidden },
        .{ .target = path, .response = "{\"metadata\":{\"resourceVersion\":\"12\"}}" },
        .{ .target = path, .response = "{\"metadata\":{\"resourceVersion\":\"17\"}}" },
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    var lookups: [5]run.Lookup = @splat(.{ .builder_name = "shared" });
    defer for (&lookups) |*lookup| lookup.deinit(t.io);
    try readBuilders(&client, lookups[0..4]);
    try t.expect((try lookups[0].builder) == .null);
    try t.expectError(error.Forbidden, lookups[1].builder);
    try t.expectEqualStrings("12", kube.version(try lookups[2].builder));
    try t.expectEqualStrings("12", kube.version(try lookups[3].builder));
    try readBuilders(&client, lookups[4..]);
    try t.expectEqualStrings("17", kube.version(try lookups[4].builder));
    try serving.await(t.io);
}
