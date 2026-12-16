const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const kube = @import("../kube.zig");
const timing = @import("../timing.zig");
const delivery = @import("delivery.zig");
const signature = @import("signature.zig");
const limits = @import("limits.zig");
const Provider = delivery.Provider;
const A = j.A;
const S = j.S;
const V = j.V;
const Io = std.Io;
const mem = std.mem;
const max_secrets = 32;

pub const Config = struct {
    addr: S,
    prefix: S = "/hooks",
    max_body: usize = 1048576,
    rate: u32 = 10,
    burst: u32 = 50,
    namespace: S,
    github_secret: S = "github-app",
};

pub const Reply = struct {
    status: std.http.Status,
    text: S,

    pub const refused = Reply{ .status = .unauthorized, .text = "signature not accepted\n" };
    pub const unavailable = Reply{ .status = .service_unavailable, .text = "service unavailable\n" };
};

pub const SecretKey = struct {
    app: bool = false,
    namespace: S,
    name: S,
    key: S,

    fn from(build: V) ?SecretKey {
        const ref = j.path(build, "spec.triggers.webhook.secretRef");
        const name = j.str(ref, "name");
        const key = j.str(ref, "key");
        if (name.len == 0 or key.len == 0) return null;
        return .{ .namespace = kube.ns(build), .name = name, .key = key };
    }

    fn less(_: void, lhs: SecretKey, rhs: SecretKey) bool {
        if (!j.eq(lhs.namespace, rhs.namespace)) return mem.lessThan(u8, lhs.namespace, rhs.namespace);
        if (!j.eq(lhs.name, rhs.name)) return mem.lessThan(u8, lhs.name, rhs.name);
        return mem.lessThan(u8, lhs.key, rhs.key);
    }

    fn same(lhs: SecretKey, rhs: SecretKey) bool {
        return j.eq(lhs.namespace, rhs.namespace) and j.eq(lhs.name, rhs.name) and j.eq(lhs.key, rhs.key);
    }
};

const Request = struct {
    provider: Provider,
    headers: []const std.http.Header,
    body: S,
    now: i64,

    fn authentic(req: Request, lookup: anytype, key: SecretKey) !bool {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const raw = lookup.secret(a, key) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (err != error.MissingKey) std.log.warn("webhook secret unavailable ({s})", .{@errorName(err)});
            return false;
        };
        const secret = if (req.provider == .github_app) blk: {
            if (!std.unicode.utf8ValidateSlice(raw)) return false;
            break :blk mem.trim(u8, raw, &std.ascii.whitespace);
        } else raw;
        return signature.verify(a, req.provider, secret, req.headers, req.body, req.now);
    }
};

fn candidate(a: A, build: V, provider: Provider, d: *const delivery.Delivery) !bool {
    if (kube.ns(build).len == 0 or kube.name(build).len == 0) return false;
    const spec = j.get(build, "spec");
    if (spec != .object) return false;
    if (spec.object.get("suspend")) |paused| {
        if (paused != .bool or paused.bool) return false;
    }
    const source = j.get(spec, "source");
    if (!j.eq(j.str(source, "type"), "git")) return false;
    const git = j.get(source, "git");
    if (git != .object) return false;
    if (git.object.get("ref")) |ref| {
        if (j.text(ref).len == 0) return false;
    }
    if (provider == .github_app) {
        if (j.int(j.path(git, "githubApp.installationId"), 0) < 1) return false;
    } else if (SecretKey.from(build) == null) return false;
    const repo = core.repoKey(a, j.str(git, "url")) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    return d.hasRepository(repo);
}

fn uniqueKeys(a: A, candidates: []const V) ![]SecretKey {
    const keys = try a.alloc(SecretKey, candidates.len);
    for (candidates, keys) |build, *key| key.* = SecretKey.from(build).?;
    mem.sortUnstable(SecretKey, keys, {}, SecretKey.less);
    var count: usize = 0;
    for (keys) |key| {
        if (count > 0 and key.same(keys[count - 1])) continue;
        keys[count] = key;
        count += 1;
    }
    return keys[0..count];
}

pub const Receiver = struct {
    io: Io,
    cfg: Config,
    bucket: limits.Bucket,
    seen: limits.Seen,
    turn: std.atomic.Value(usize) = .init(0),

    pub fn init(arena: A, io: Io, cfg: Config) !Receiver {
        return .{
            .io = io,
            .cfg = cfg,
            .bucket = .init(cfg.rate, cfg.burst, .now(io, .awake)),
            .seen = try .init(arena),
        };
    }

    fn verified(r: *Receiver, a: A, lookup: anytype, req: Request, d: *const delivery.Delivery) !?[]V {
        const app = req.provider == .github_app;
        if (app) {
            const key = SecretKey{ .app = true, .namespace = r.cfg.namespace, .name = r.cfg.github_secret, .key = "webhook-secret" };
            if (key.namespace.len == 0 or !try req.authentic(lookup, key)) return null;
        }
        var candidates: std.ArrayList(V) = .empty;
        if (d.repositories.items.len != 0) {
            for (try lookup.builds()) |build| {
                if (try candidate(a, build, req.provider, d)) try candidates.append(a, build);
            }
        }
        if (app) return candidates.items;

        const turn = r.turn.fetchAdd(max_secrets, .monotonic);
        const keys = try uniqueKeys(a, candidates.items);
        const start = if (keys.len > max_secrets) turn % keys.len else 0;
        var accepted: [max_secrets]SecretKey = undefined;
        var count: usize = 0;
        for (0..@min(keys.len, max_secrets)) |i| {
            const key = keys[(start + i) % keys.len];
            if (try req.authentic(lookup, key)) {
                accepted[count] = key;
                count += 1;
            }
        }
        if (count == 0) return null;
        var n: usize = 0;
        for (candidates.items) |build| {
            const key = SecretKey.from(build).?;
            for (accepted[0..count]) |verified_key| {
                if (!key.same(verified_key)) continue;
                candidates.items[n] = build;
                n += 1;
                break;
            }
        }
        return candidates.items[0..n];
    }

    pub fn receive(
        r: *Receiver,
        a: A,
        lookup: anytype,
        provider: Provider,
        headers: []const std.http.Header,
        body: S,
        now: i64,
    ) !Reply {
        const event = if (provider.eventHeader()) |h| signature.header(headers, h) orelse "" else "";
        const d = delivery.parse(a, provider, event, body) catch |err| switch (err) {
            error.InvalidJson => return .{ .status = .bad_request, .text = "the body is not the provider's JSON\n" },
            error.InvalidRef => return .{ .status = .bad_request, .text = "the push names no valid ref\n" },
            else => return err,
        };
        const req = Request{ .provider = provider, .headers = headers, .body = body, .now = now };
        const builds = try r.verified(a, lookup, req, &d) orelse return Reply.refused;
        const id = signature.header(headers, provider.deliveryHeader()) orelse "";
        var fresh = false;
        var count: usize = 0;
        for (builds) |build| {
            if (!r.seen.fresh(r.io, provider, id, kube.ns(build), kube.name(build))) continue;
            fresh = true;
            if (d.event == .push and d.pushed(build)) {
                builds[count] = build;
                count += 1;
            }
        }
        if (builds.len != 0 and !fresh) return .{ .status = .accepted, .text = "already received\n" };
        if (d.event != .push) return .{ .status = .accepted, .text = "ignored\n" };
        if (count != 0) try lookup.wake(builds[0..count], try timing.timestamp(a, r.io));
        return .{ .status = .accepted, .text = try j.fmt(a, "{d} woken\n", .{count}) };
    }
};
