const std = @import("std");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const http = @import("../http.zig");
const receiver = @import("receiver.zig");
const Provider = @import("delivery.zig").Provider;
const A = j.A;
const S = j.S;
const V = j.V;
const t = std.testing;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Receiver = receiver.Receiver;
const Reply = receiver.Reply;
const body =
    \\{"ref":"refs/heads/main","repository":{"clone_url":"https://github.com/team/api.git"}}
;
const url = "https://github.com/team/api";
const key_a = "team-a-fixture";
const key_b = "team-b-fixture";
const key_app = "app-fixture";
const cfg = receiver.Config{ .namespace = "system", .addr = "127.0.0.1:0" };

pub const World = struct {
    a: A,
    objects: []const V,
    reads: usize = 0,
    app_reads: usize = 0,
    fail_reads: bool = false,
    touched: std.ArrayList(S) = .empty,
    stamp: S = "",

    pub fn builds(world: *World) ![]const V {
        return world.objects;
    }

    pub fn secret(world: *World, _: A, key: receiver.SecretKey) anyerror!S {
        if (world.fail_reads) return error.MissingKey;
        if (j.eq(key.namespace, "system") and j.eq(key.name, "github-app") and j.eq(key.key, "webhook-secret")) {
            world.app_reads += 1;
            return key_app ++ "\n";
        }
        if (!j.eq(key.name, "hook") or !j.eq(key.key, "key")) return error.MissingKey;
        world.reads += 1;
        return if (j.eq(key.namespace, "team-b")) key_b else key_a;
    }

    pub fn wake(world: *World, objects: []const V, stamp: S) !void {
        world.stamp = stamp;
        for (objects) |obj| {
            try world.touched.append(world.a, try j.fmt(world.a, "{s}/{s}", .{ kube.ns(obj), kube.name(obj) }));
        }
    }

    pub fn check(world: *World, expected: []const S) !void {
        try t.expectEqual(expected.len, world.touched.items.len);
        for (expected, world.touched.items) |want, got| try t.expectEqualStrings(want, got);
        world.touched.clearRetainingCapacity();
    }
};

const Build = struct {
    ns: S = "team-a",
    name: S = "api",
    repo: S = url,
    ref: S = "main",
    suspend_build: bool = false,
    app: bool = false,

    pub fn make(b: Build, a: A) !V {
        const trigger = if (b.app) j.obj() else try j.from(a, .{
            .webhook = .{ .secretRef = .{ .name = "hook", .key = "key" } },
        });
        return j.from(a, .{
            .metadata = .{ .namespace = b.ns, .name = b.name },
            .spec = .{
                .@"suspend" = b.suspend_build,
                .source = .{ .type = "git", .git = .{
                    .url = b.repo,
                    .ref = b.ref,
                    .githubApp = if (b.app) @as(?V, try j.from(a, .{ .installationId = 7 })) else null,
                } },
                .triggers = trigger,
            },
        });
    }
};

pub fn fixture(a: A) !World {
    const builds = [_]Build{
        .{},
        .{ .ns = "team-b", .repo = "git@github.com:Team/API.git" },
        .{ .name = "docs", .ref = "pages" },
        .{ .name = "head", .ref = "HEAD" },
        .{ .name = "paused", .suspend_build = true },
        .{ .name = "other", .repo = "https://github.com/team/other" },
        .{ .name = "via-app", .app = true },
    };
    const objects = try a.alloc(V, builds.len);
    for (builds, objects) |b, *obj| obj.* = try b.make(a);
    return .{ .a = a, .objects = objects };
}

pub fn sign(a: A, key: S, payload: S) !S {
    var digest: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&digest, payload, key);
    return j.fmt(a, "sha256={s}", .{std.fmt.bytesToHex(digest, .lower)});
}

fn github(r: *Receiver, w: *World, provider: Provider, key: S, payload: S, event: S, id: S) !Reply {
    return r.receive(w.a, w, provider, &.{
        .{ .name = "X-GitHub-Event", .value = event },
        .{ .name = "X-GitHub-Delivery", .value = id },
        .{ .name = "X-Hub-Signature-256", .value = try sign(w.a, key, payload) },
    }, payload, 1000);
}

test "only a verified Build is marked seen and woken, independently per namespace" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Receiver.init(a, t.io, cfg);
    var w = try fixture(a);
    const unknown =
        \\{"ref":"refs/heads/main","repository":{"clone_url":"https://github.com/team/unknown"}}
    ;
    const refused = try github(&r, &w, .github, key_a, unknown, "push", "d");
    try t.expectEqual(.unauthorized, refused.status);
    try t.expectEqual(0, w.reads);
    try t.expectEqualDeep(refused, try github(&r, &w, .github, "wrong", body, "push", "d"));
    try t.expectEqual(2, w.reads);
    try w.check(&.{});
    const ok = try github(&r, &w, .github, key_a, body, "push", "d");
    try t.expectEqual(.accepted, ok.status);
    try t.expectEqualStrings("2 woken\n", ok.text);
    try t.expect(@import("../timing.zig").parseNanos(w.stamp) != null);
    try w.check(&.{ "team-a/api", "team-a/head" });
    try t.expectEqualStrings("already received\n", (try github(&r, &w, .github, key_a, body, "push", "d")).text);
    try w.check(&.{});
    _ = try github(&r, &w, .github, key_b, body, "push", "d");
    try w.check(&.{"team-b/api"});
    _ = try github(&r, &w, .github, key_a, body, "push", "new");
    try w.check(&.{ "team-a/api", "team-a/head" });
    try t.expectEqual(0, w.app_reads);
}

test "App endpoint authenticates repository-free ping and isolates the App Secret" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Receiver.init(a, t.io, cfg);
    var w = try fixture(a);
    try t.expectEqual(.unauthorized, (try github(&r, &w, .github_app, key_a, body, "push", "1")).status);
    try t.expectEqualStrings("ignored\n", (try github(&r, &w, .github_app, key_app, "{}", "ping", "2")).text);
    try w.check(&.{});
    try t.expectEqualStrings("1 woken\n", (try github(&r, &w, .github_app, key_app, body, "push", "1")).text);
    try w.check(&.{"team-a/via-app"});
    try t.expectEqualStrings("already received\n", (try github(&r, &w, .github_app, key_app, body, "push", "1")).text);
    try t.expectEqual(4, w.app_reads);
    try t.expectEqual(0, w.reads);
    try t.expectEqual(.unauthorized, (try github(&r, &w, .github, key_app, body, "push", "3")).status);
    try w.check(&.{});
}

test "bad bodies, inaccessible secrets, ping and deleted refs never write wakes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Receiver.init(a, t.io, cfg);
    var w = try fixture(a);
    const deleted =
        \\{"ref":"refs/heads/main","deleted":true,"repository":{"clone_url":"https://github.com/team/api"}}
    ;
    try t.expectEqual(.bad_request, (try github(&r, &w, .github, key_a, "{", "push", "d")).status);
    try t.expectEqual(.bad_request, (try github(&r, &w, .github, key_a, "{}", "push", "d")).status);
    try t.expectEqual(0, w.reads);
    try t.expectEqualStrings("ignored\n", (try github(&r, &w, .github, key_a, body, "ping", "p")).text);
    try t.expectEqualStrings("0 woken\n", (try github(&r, &w, .github, key_a, deleted, "push", "d")).text);
    w.fail_reads = true;
    try t.expectEqual(.unauthorized, (try github(&r, &w, .github, key_a, body, "push", "n")).status);
    try w.check(&.{});
}

test "distinct keys rotate after 32 reads and a shared key needs just one read" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Receiver.init(a, t.io, cfg);
    var builds: [40]V = undefined;
    var w = World{ .a = a, .objects = &builds };
    for (&builds, 0..) |*build, i| {
        const spec = Build{ .ns = try j.fmt(a, "ns-{d}", .{i}) };
        build.* = try spec.make(a);
    }
    _ = try github(&r, &w, .github, key_a, body, "push", "d");
    try t.expectEqual(32, w.reads);
    try t.expectEqual(32, w.touched.items.len);
    _ = try github(&r, &w, .github, key_a, body, "push", "d");
    try t.expectEqual(64, w.reads);
    try t.expectEqual(40, w.touched.items.len);
    w.touched.clearRetainingCapacity();
    for (&builds, 0..) |*build, i| {
        const spec = Build{ .name = try j.fmt(a, "app-{d}", .{i}) };
        build.* = try spec.make(a);
    }
    _ = try github(&r, &w, .github, key_a, body, "push", "e");
    try t.expectEqual(65, w.reads);
    try t.expectEqual(40, w.touched.items.len);
}

pub fn signStandard(a: A, key: S, payload: S) !S {
    var digest: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&digest, payload, key);
    return http.base64(a, &digest);
}

test "malformed or non-Git Builds cannot participate in a delivery" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Receiver.init(a, t.io, cfg);
    var objects: [5]V = undefined;
    for (&objects, 0..) |*obj, i| {
        const spec = Build{ .name = try j.fmt(a, "invalid-{d}", .{i}), .app = i == 4 };
        obj.* = try spec.make(a);
    }
    try j.put(a, objects[0].object.getPtr("spec").?, "suspend", j.string("false"));
    var archive = j.path(objects[1], "spec.source");
    try j.put(a, &archive, "type", j.string("archive"));
    var git = j.path(objects[2], "spec.source.git");
    try j.put(a, &git, "ref", .null);
    var secret = j.path(objects[3], "spec.triggers.webhook.secretRef");
    try j.put(a, &secret, "key", j.string(""));
    var installation = j.path(objects[4], "spec.source.git.githubApp");
    try j.put(a, &installation, "installationId", .null);
    var w = World{ .a = a, .objects = &objects };
    try t.expectEqual(.unauthorized, (try github(&r, &w, .github, key_a, body, "push", "d")).status);
    try t.expectEqual(0, w.reads);
    try t.expectEqualStrings("0 woken\n", (try github(&r, &w, .github_app, key_app, body, "push", "d")).text);
    try w.check(&.{});
}

test "a GitLab signing token binds the body and blocks token fallback before a wake" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Receiver.init(a, t.io, cfg);
    var w = try fixture(a);
    const lab =
        \\{"ref":"refs/tags/main","project":{"git_ssh_url":"git@github.com:team/api.git"}}
    ;
    const sig = try signStandard(a, key_a, "msg.1000." ++ lab);
    const headers = [_]std.http.Header{
        .{ .name = "X-Gitlab-Event", .value = "Tag Push Hook" },
        .{ .name = "X-Gitlab-Token", .value = key_b },
        .{ .name = "X-Gitlab-Event-UUID", .value = "event" },
        .{ .name = "webhook-id", .value = "msg" },
        .{ .name = "webhook-timestamp", .value = "1000" },
        .{ .name = "webhook-signature", .value = try j.fmt(a, "v1,{s}", .{sig}) },
    };
    try t.expectEqual(.unauthorized, (try r.receive(a, &w, .gitlab, &headers, lab, 1301)).status);
    try t.expectEqual(.unauthorized, (try r.receive(a, &w, .gitlab, &headers, lab ++ " ", 1000)).status);
    try w.check(&.{});
    try t.expectEqual(.accepted, (try r.receive(a, &w, .gitlab, &headers, lab, 1000)).status);
    try w.check(&.{ "team-a/api", "team-a/head" });
    try t.expectEqualStrings("already received\n", (try r.receive(a, &w, .gitlab, &headers, lab, 1000)).text);
    try w.check(&.{});
}
