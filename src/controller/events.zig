const std = @import("std");
const j = @import("../json.zig");
const common = @import("../decide/common.zig");
const kube = @import("../kube.zig");
const core = @import("../core.zig");
const http = @import("../http.zig");
const timing = @import("../timing.zig");
const decide = @import("../decide.zig");
const S = j.S;
const V = j.V;
const Client = kube.Client;

pub fn record(client: *const Client, obj: V, normal: bool, reason: S, action: S, note: S) void {
    write(client, obj, normal, reason, action, note) catch |err| {
        std.log.warn("cannot record {s} for {s}/{s}: {s}", .{ reason, kube.ns(obj), kube.name(obj), @errorName(err) });
    };
}

fn write(client: *const Client, obj: V, normal: bool, reason: S, action: S, note: S) !void {
    const a = client.a;
    const stamp = try timing.format(a, timing.now(client.io));
    const event = try j.from(a, .{
        .apiVersion = "events.k8s.io/v1",
        .kind = "Event",
        .metadata = .{ .generateName = try j.fmt(a, "{s}-", .{kube.name(obj)}), .namespace = kube.ns(obj) },
        .regarding = .{ .apiVersion = j.str(obj, "apiVersion"), .kind = j.str(obj, "kind"), .namespace = kube.ns(obj), .name = kube.name(obj), .uid = kube.uid(obj) },
        .action = action,
        .reason = reason,
        .note = common.cut(note, 1000),
        .type = if (normal) @as(S, "Normal") else "Warning",
        .eventTime = try j.fmt(a, "{s}.000000Z", .{stamp[0 .. stamp.len - 1]}),
        .reportingController = core.group ++ "/controller",
        .reportingInstance = core.manager,
    });
    _ = try client.create(.recorded_events, kube.ns(obj), event);
}

fn send(client: *const Client, ns: S, target: V, repo: S, run: V) !void {
    if (!j.eq(j.str(target, "type"), "keel")) return error.UnknownNotifyTarget;
    const payload = decide.keelPayload(repo, run) orelse return error.NoTag;
    const value = try j.encode(client.a, payload);
    var headers: std.ArrayList(http.Header) = .empty;
    try headers.append(client.a, .{ .name = "Content-Type", .value = "application/json" });
    if (j.get(target, "secretRef") != .null) {
        const secret = try client.get(.secrets, ns, j.text(j.path(target, "secretRef.name")));
        if (secret == .null) return error.NoSecret;
        const pair = try j.fmt(client.a, "{s}:{s}", .{ try kube.data(client.a, secret, "username"), try kube.data(client.a, secret, "password") });
        try headers.append(client.a, .{ .name = "Authorization", .value = try j.fmt(client.a, "Basic {s}", .{try http.base64(client.a, pair)}) });
    }
    for ([_]i64{ 0, 1, 4 }) |backoff| {
        if (backoff > 0) {
            var random: [1]u8 = undefined;
            client.io.random(&random);
            try std.Io.sleep(client.io, .fromMilliseconds(backoff * (1000 + @as(i64, random[0]) * 4)), .awake);
        }
        const response = http.request(client.a, client.io, j.str(target, "url"), .{ .method = .POST, .body = value, .headers = headers.items, .timeout_seconds = 10 }) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        if (response.success()) return;
    }
    return error.NotificationFailed;
}

pub fn notify(client: *const Client, build: V, run: V, repo: S, now: i64) !void {
    for (j.items(j.path(build, "spec.notify"))) |target| {
        send(client, kube.ns(build), target, repo, run) catch |err| {
            record(client, build, false, "NotifyFailed", "Notify", @errorName(err));
            continue;
        };
        record(client, build, true, "BuildNotified", "Notify", repo);
    }
    var status = try common.copy(client.a, j.get(run, "status"));
    try j.put(client.a, &status, "notifiedAt", j.string(try timing.format(client.a, now)));
    try client.status(.buildruns, run, try decide.runStatus(client.a, run, status, now));
}

pub fn missingRights(client: *const Client, namespace: S, role: ?S) !?S {
    var missing: std.ArrayList(S) = .empty;
    const Right = struct { group: S = "", resource: S, verb: S };
    const rights = [_]Right{
        .{ .resource = "secrets", .verb = "get" },
        .{ .resource = "secrets", .verb = "create" },
        .{ .resource = "secrets", .verb = "patch" },
        .{ .group = "batch", .resource = "jobs", .verb = "create" },
        .{ .group = "batch", .resource = "jobs", .verb = "delete" },
    };
    for (rights) |right| {
        const review = try client.create(.selfsubjectaccessreviews, "", try j.from(client.a, .{
            .apiVersion = "authorization.k8s.io/v1",
            .kind = "SelfSubjectAccessReview",
            .spec = .{ .resourceAttributes = .{ .namespace = namespace, .group = right.group, .resource = right.resource, .verb = right.verb } },
        }));
        if (!j.boolean(j.path(review, "status.allowed"))) try missing.append(client.a, try j.fmt(client.a, "{s} {s}", .{ right.verb, right.resource }));
    }
    if (missing.items.len == 0) return null;
    return try j.fmt(client.a, "the controller may not {s} in {s}. Bind the ClusterRole {s} to its ServiceAccount with a RoleBinding in that namespace", .{ try std.mem.join(client.a, ", ", missing.items), namespace, role orelse "for builds" });
}
