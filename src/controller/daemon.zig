const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const kube = @import("../kube.zig");
const tls = @import("../tls.zig");
const decide = @import("../decide.zig");
const buildkitd = @import("../buildkitd.zig");
const Settings = @import("config.zig").Settings;
const S = j.S;
const V = j.V;
const A = j.A;
const Client = kube.Client;

const selector = "app.kubernetes.io/managed-by=" ++ core.manager ++ ",app.kubernetes.io/name=buildkitd";
const tenant_key = core.group ++ "/namespace";
const spec_key = core.group ++ "/spec-hash";

pub const Wake = union(enum) {
    ready: V,
    waiting: S,
    short: decide.Cause,
    failed: V,
};

pub fn podName(a: A, tenant: S) !S {
    return j.fmt(a, "{s}-0", .{try core.daemonName(a, tenant)});
}

fn podReady(pod: V) bool {
    if (j.path(pod, "metadata.deletionTimestamp") != .null) return false;
    for (j.items(j.path(pod, "status.conditions"))) |c| {
        if (j.eq(j.str(c, "type"), "Ready") and j.eq(j.str(c, "status"), "True")) return true;
    }
    return false;
}

fn ready(pod: V, set: V) bool {
    const revision = j.text(j.path(set, "status.updateRevision"));
    return revision.len != 0 and kube.controlledBy(pod, kube.uid(set)) and
        j.equal(j.path(set, "status.observedGeneration"), j.path(set, "metadata.generation")) and
        j.eq(kube.label(pod, "controller-revision-hash"), revision) and podReady(pod);
}

fn inputs(cfg: Settings, tenant: V, limits: decide.Limits) buildkitd.Inputs {
    return .{
        .namespace = kube.name(tenant),
        .uid = kube.uid(tenant),
        .daemon_namespace = cfg.daemon_namespace,
        .image = cfg.daemon_image,
        .config_map = cfg.daemon_config,
        .cache_size = cfg.cache_size,
        .storage_class = cfg.storage_class,
        .runtime_class = cfg.runtime_class,
        .resources = limits.resources,
        .concurrent = limits.concurrent,
        .registry_ca = cfg.registry.ca_pem,
        .node_selector = cfg.node_selector,
        .tolerations = cfg.tolerations,
    };
}

fn warnings(client: *const Client, namespace: S) ![]const V {
    return client.selected(.events, namespace, "", "type=Warning");
}

fn blocked(client: *const Client, cfg: Settings, set: V, pod: V, pod_name: S, now: i64) !Wake {
    if (decide.unschedulable(pod)) |cause| return .{ .short = cause };
    var stamp: ?i64 = null;
    var detail: ?S = null;
    if (pod == .null) {
        if (try decide.missingPod(client.a, set, try warnings(client, cfg.daemon_namespace))) |cause| {
            stamp = cause.since;
            detail = cause.message;
        }
    } else if (decide.notReadySince(pod)) |since| {
        stamp = since;
        detail = try decide.startCause(client.a, pod, try warnings(client, cfg.daemon_namespace), since);
    }
    const since = stamp orelse return .{ .waiting = try j.fmt(client.a, "waiting for {s} to be ready", .{pod_name}) };
    const deadline = @as(u64, @intCast(cfg.deadline)) * std.time.ns_per_s;
    return switch (try decide.daemonNotReady(client.a, pod_name, since, detail, now, deadline)) {
        .waiting => |why| .{ .waiting = why },
        .failed => |status| .{ .failed = status },
    };
}

pub fn wake(client: *const Client, cfg: Settings, tenant: V, limits: decide.Limits, now: i64) !Wake {
    const a = client.a;
    const in = inputs(cfg, tenant, limits);
    const namespace = in.daemon_namespace;
    const name = try core.daemonName(a, in.namespace);
    const old = try client.get(.statefulsets, namespace, name);
    const gone = Wake{ .waiting = try j.fmt(a, "waiting for {s} from the deleted namespace to be collected", .{name}) };
    if (buildkitd.ofDeletedNamespace(j.get(old, "metadata"), in.uid)) return gone;
    const client_data = tls.ensure(client, namespace, in.namespace, in.uid) catch |err| switch (err) {
        error.NamespaceGone => return gone,
        else => return err,
    };
    const desired = try buildkitd.daemon(a, in);
    _ = try client.apply(.networkpolicies, namespace, desired.network_policy);
    _ = try client.apply(.services, namespace, desired.service);
    if (j.path(old, "metadata.deletionTimestamp") != .null) return .{ .waiting = try j.fmt(a, "waiting for the old {s} to be deleted", .{name}) };
    const changed = old != .null and !j.eq(kube.annotation(old, spec_key), kube.annotation(desired.stateful_set, spec_key));
    const set = if (changed) existing: {
        if (j.int(j.path(old, "spec.replicas"), 0) > 0 and try buildkitd.trustsRegistryCa(a, old, in.registry_ca)) break :existing old;
        client.delete(.statefulsets, namespace, old) catch |err| if (err != error.Conflict) return err;
        return .{ .waiting = try j.fmt(a, "{s} is being replaced with the new settings", .{name}) };
    } else client.apply(.statefulsets, namespace, desired.stateful_set) catch |err| switch (err) {
        error.Conflict => return .{ .waiting = try j.fmt(a, "{s} changed while being applied", .{name}) },
        else => return err,
    };
    const pod_name = try podName(a, in.namespace);
    const pod = try client.get(.pods, namespace, pod_name);
    if (!ready(pod, set)) return blocked(client, cfg, set, pod, pod_name, now);
    return .{ .ready = client_data };
}

fn scaleDown(client: *const Client, cfg: Settings, set: V) !void {
    const path = try kube.Resource.statefulsets.path(client.a, cfg.daemon_namespace, kube.name(set));
    const value = try j.from(client.a, .{ .spec = .{ .replicas = 0 } });
    _ = try client.call(.PATCH, try j.fmt(client.a, "{s}/scale", .{path}), value, "application/merge-patch+json");
}

fn activeSets(client: *const Client, cfg: Settings) ![]const V {
    var result: std.ArrayList(V) = .empty;
    for (try client.list(.statefulsets, cfg.daemon_namespace, selector)) |set| {
        const tenant = kube.label(set, tenant_key);
        if (tenant.len == 0 or j.int(j.path(set, "spec.replicas"), 0) == 0) continue;
        if (!j.eq(kube.name(set), try core.daemonName(client.a, tenant))) continue;
        try result.append(client.a, set);
    }
    return result.items;
}

pub fn sweep(client: *const Client, cfg: Settings, now: i64) !void {
    for (try activeSets(client, cfg)) |set| {
        const runs = try client.list(.buildruns, kube.label(set, tenant_key), "");
        if (decide.idle(runs, now, cfg.idle_after)) try scaleDown(client, cfg, set);
    }
}

fn freeOne(client: *const Client, cfg: Settings, runs: []const V, mine: S, now: i64) !void {
    const sets = try activeSets(client, cfg);
    const up = try client.a.alloc(S, sets.len);
    for (sets, up) |set, *ns| ns.* = kube.label(set, tenant_key);
    const candidate = decide.idlest(up, runs, mine, now, cfg.pending_grace) orelse return;
    for (try client.list(.buildruns, candidate, "")) |other| if (decide.holdsSlot(other)) return;
    for (sets, up) |set, tenant| if (j.eq(tenant, candidate)) try scaleDown(client, cfg, set);
}

pub fn release(client: *const Client, cfg: Settings, run: V, since: i64, now: i64) !bool {
    const runs = try client.list(.buildruns, "", "");
    try freeOne(client, cfg, runs, kube.ns(run), now);
    if (now < since or @abs(now - since) *| std.time.ns_per_s < cfg.pending_grace) return false;
    var available: decide.NamespaceLimits = .empty;
    for (try client.list(.pods, cfg.daemon_namespace, selector)) |pod| {
        const tenant = kube.label(pod, tenant_key);
        if (tenant.len == 0 or !podReady(pod)) continue;
        const limits = try cfg.limits(client.a, try client.get(.namespaces, "", tenant));
        try available.put(client.a, tenant, limits.concurrent);
    }
    return decide.releaseSlot(runs, run, available, since, now, cfg.pending_grace);
}

test "only the current observed StatefulSet revision makes its pod available" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try j.from(a, .{ .metadata = .{ .uid = "one", .generation = 2 }, .status = .{ .observedGeneration = 2, .updateRevision = "latest" } });
    var pod = try j.from(a, .{
        .metadata = .{ .ownerReferences = .{.{ .uid = "one", .controller = true }}, .labels = .{ .@"controller-revision-hash" = "latest" } },
        .status = .{ .conditions = .{.{ .type = "Ready", .status = "True" }} },
    });
    try std.testing.expect(ready(pod, set));
    const meta = pod.object.getPtr("metadata").?;
    try j.set(a, meta, "labels", .{ .@"controller-revision-hash" = "old" });
    try std.testing.expect(!ready(pod, set));
    try j.set(a, meta, "labels", .{ .@"controller-revision-hash" = "latest" });
    try j.set(a, meta, "ownerReferences", .{.{ .uid = "previous", .controller = true }});
    try std.testing.expect(!ready(pod, set));
    try j.set(a, meta, "ownerReferences", .{.{ .uid = "one", .controller = true }});
    try j.set(a, meta, "deletionTimestamp", "2026-01-01T00:00:00Z");
    try std.testing.expect(!ready(pod, set));
}
