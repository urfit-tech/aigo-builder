const std = @import("std");
const j = @import("json.zig");
const kube = @import("kube.zig");
const timing = @import("timing.zig");
const Provider = @import("webhook/delivery.zig").Provider;
const receiver = @import("webhook/receiver.zig");
const Receiver = receiver.Receiver;
const Reply = receiver.Reply;
const Io = std.Io;
const Server = std.http.Server;
const A = j.A;
const S = j.S;
const V = j.V;
const mem = std.mem;

pub const Config = receiver.Config;

const max_connections = 64;
const max_touches = 8;
const read_timeout = Io.Duration.fromSeconds(10);

const Cluster = struct {
    client: *const kube.Client,

    pub fn builds(cluster: Cluster) ![]const V {
        return cluster.client.list(.builds, "", "");
    }

    pub fn secret(cluster: Cluster, a: A, key: receiver.SecretKey) !S {
        const client = cluster.client.fork(a);
        const object = try client.get(.secrets, key.namespace, key.name);
        if (key.app) _ = try @import("github/auth.zig").App.read(a, object);
        return kube.data(a, object, key.key);
    }

    fn touch(cluster: Cluster, build: V, stamp: S) Io.Cancelable!void {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const client = cluster.client.fork(arena.allocator());
        client.touch(build, stamp) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            std.log.warn("webhook wake for {s}/{s} failed ({s})", .{
                kube.ns(build), kube.name(build), @errorName(err),
            });
        };
    }

    pub fn wake(cluster: Cluster, objects: []const V, stamp: S) !void {
        const io = cluster.client.io;
        var batches = mem.window(V, objects, max_touches, max_touches);
        while (batches.next()) |batch| {
            var group: Io.Group = .init;
            defer group.cancel(io);
            for (batch) |build| group.async(io, touch, .{ cluster, build, stamp });
            try group.await(io);
        }
    }
};

fn timedRead(io: Io, comptime T: type, comptime read: anytype, args: std.meta.ArgsTuple(@TypeOf(read))) !T {
    const Outcome = union(enum) { data: anyerror!T, timeout: Io.Cancelable!void };
    var buffer: [2]Outcome = undefined;
    var race = Io.Select(Outcome).init(io, &buffer);
    defer race.cancelDiscard();
    try race.concurrent(.data, read, args);
    try race.concurrent(.timeout, Io.sleep, .{ io, read_timeout, .awake });
    switch (try race.await()) {
        .data => |result| return result,
        .timeout => |result| {
            try result;
            return error.TimedOut;
        },
    }
}

fn readBody(a: A, request: *Server.Request, max: usize) !S {
    var buffer: [8192]u8 = undefined;
    const reader = try request.readerExpectContinue(&buffer);
    const bytes = try reader.allocRemaining(a, .limited(max));
    if (request.head.content_length) |length| {
        if (bytes.len != length) return error.TruncatedBody;
    }
    return bytes;
}

const Payload = struct {
    provider: Provider,
    headers: []const std.http.Header,
    body: S,
};

const Input = union(enum) { reply: Reply, payload: Payload };

fn readRequest(a: A, r: *Receiver, request: *Server.Request) !Input {
    const target = request.head.target;
    const path = target[0 .. mem.findScalar(u8, target, '?') orelse target.len];
    if (j.eq(path, "/healthz")) return .{ .reply = .{ .status = .ok, .text = "ok\n" } };
    const provider = Provider.route(r.cfg.prefix, path) orelse
        return .{ .reply = .{ .status = .not_found, .text = "not found\n" } };
    if (request.head.method != .POST)
        return .{ .reply = .{ .status = .method_not_allowed, .text = "POST only\n" } };
    if (!r.bucket.admit(r.io))
        return .{ .reply = .{ .status = .too_many_requests, .text = "too many deliveries\n" } };

    const oversized = Input{ .reply = .{ .status = .payload_too_large, .text = "body too large\n" } };
    const unreadable = Input{ .reply = .{ .status = .bad_request, .text = "body not read\n" } };
    if (request.head.content_length) |length| {
        if (request.head.transfer_encoding != .none) return unreadable;
        if (length > r.cfg.max_body) return oversized;
    }

    // Reading the body can overwrite the request head, including all signatures.
    var headers: std.ArrayList(std.http.Header) = .empty;
    var it = std.http.HeaderIterator.init(try a.dupe(u8, request.head_buffer));
    while (it.next()) |h| try headers.append(a, h);
    const body = timedRead(r.io, S, readBody, .{ a, request, r.cfg.max_body }) catch |err| switch (err) {
        error.StreamTooLong => return oversized,
        error.Canceled, error.OutOfMemory => return err,
        else => return unreadable,
    };
    return .{ .payload = .{ .provider = provider, .headers = headers.items, .body = body } };
}

fn deliver(a: A, r: *Receiver, cfg: kube.Config, payload: Payload) !Reply {
    const now = timing.now(r.io);
    const client = try kube.Client.init(a, r.io, cfg);
    const cluster = Cluster{ .client = &client };
    return r.receive(a, cluster, payload.provider, payload.headers, payload.body, now);
}

fn respond(request: *Server.Request, reply: Reply) !void {
    request.head.expect = null;
    try request.respond(reply.text, .{
        .status = reply.status,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
    });
}

fn connection(r: *Receiver, cfg: kube.Config, slots: *Io.Semaphore, stream: Io.net.Stream) Io.Cancelable!void {
    const io = r.io;
    defer slots.post(io);
    defer stream.close(io);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var head: [16 * 1024]u8 = undefined;
    var out: [1024]u8 = undefined;
    var reader = stream.reader(io, &head);
    var writer = stream.writer(io, &out);
    var server = Server.init(&reader.interface, &writer.interface);
    var request = timedRead(io, Server.Request, Server.receiveHead, .{&server}) catch return;
    const input = readRequest(a, r, &request) catch return;
    const reply = switch (input) {
        .reply => |reply| reply,
        .payload => |payload| deliver(a, r, cfg, payload) catch |err| blk: {
            if (err == error.Canceled) return error.Canceled;
            std.log.warn("webhook delivery unavailable ({s})", .{@errorName(err)});
            break :blk Reply.unavailable;
        },
    };
    respond(&request, reply) catch return;
}

pub fn serve(io: Io, cfg: Config, kube_cfg: kube.Config) anyerror!void {
    const endpoint = mem.cutScalarLast(u8, cfg.addr, ':') orelse return error.InvalidAddress;
    if (endpoint[1].len == 0) return error.InvalidPort;
    for (endpoint[1]) |c| if (!std.ascii.isDigit(c)) return error.InvalidPort;
    const address = try Io.net.IpAddress.parseLiteral(cfg.addr);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    var r = try Receiver.init(arena.allocator(), io, cfg);
    var slots: Io.Semaphore = .{ .permits = max_connections };
    var group: Io.Group = .init;
    defer group.cancel(io);
    while (true) {
        try slots.wait(io);
        const stream = listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted, error.ProtocolFailure => {
                slots.post(io);
                continue;
            },
            else => return err,
        };
        errdefer stream.close(io);
        try group.concurrent(io, connection, .{ &r, kube_cfg, &slots, stream });
    }
}

test "listener rejects an invalid address before any cluster work" {
    for ([_]S{ "invalid:8080", "127.0.0.1" }) |addr| {
        try std.testing.expectError(error.InvalidAddress, serve(std.testing.io, .{
            .namespace = "system",
            .addr = addr,
        }, .{ .server = "" }));
    }
    for ([_]S{ "127.0.0.1:", "127.0.0.1:80_00", "[::1]", "[::1]:65536" }) |addr| {
        try std.testing.expectError(error.InvalidPort, serve(std.testing.io, .{
            .namespace = "system",
            .addr = addr,
        }, .{ .server = "" }));
    }
}

const tests = @import("webhook/tests.zig");

fn exchange(r: *Receiver, world: *tests.World, raw: S) !S {
    var reader = Io.Reader.fixed(raw);
    var writer = Io.Writer.Allocating.init(world.a);
    var server = Server.init(&reader, &writer.writer);
    var request = try timedRead(r.io, Server.Request, Server.receiveHead, .{&server});
    const reply = switch (try readRequest(world.a, r, &request)) {
        .reply => |reply| reply,
        .payload => |p| try r.receive(world.a, world, p.provider, p.headers, p.body, 1000),
    };
    try respond(&request, reply);
    return writer.written();
}

test "HTTP routes, declared and streamed body limits, framing and admission" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Receiver.init(a, t.io, .{
        .addr = "127.0.0.1:0",
        .namespace = "system",
        .max_body = 4,
        .burst = 5,
        .rate = 0,
    });
    var w = try tests.fixture(a);
    const post = "POST /hooks/github HTTP/1.1\r\n";
    const cases = [_]struct { S, S }{
        .{ "GET /hooks/github HTTP/1.1\r\n\r\n", "405" },
        .{ "POST /hooks/unknown HTTP/1.1\r\n\r\n", "404" },
        .{ post ++ "Content-Length: 5\r\nExpect: 100-continue\r\n\r\n", "413" },
        .{ post ++ "Transfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n3\r\nabc\r\n0\r\n\r\n", "413" },
        .{ post ++ "Content-Length: 4\r\n\r\n{}", "400" },
        .{ post ++ "Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n", "400" },
        .{ post ++ "Content-Length: 4\r\n\r\n{}  ", "401" },
        .{ post ++ "Content-Length: 1\r\n\r\n{", "429" },
        .{ "GET /healthz?probe HTTP/1.1\r\n\r\n", "200" },
    };
    for (cases) |case| {
        const response = try exchange(&r, &w, case[0]);
        try t.expectEqualStrings(case[1], response[9..12]);
        try t.expect(mem.find(u8, response, "connection: close\r\n") != null);
        try t.expect(mem.find(u8, response, "content-type: text/plain; charset=utf-8\r\n") != null);
    }
    try t.expectEqual(0, w.reads);
    try t.expectEqual(0, w.touched.items.len);
}

test "signed HTTP pushes on every route wake only the intended Build and reject replays" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Receiver.init(a, t.io, .{
        .addr = "127.0.0.1:0",
        .prefix = "/events/",
        .namespace = "system",
    });
    var w = try tests.fixture(a);
    const push =
        \\{"ref":"refs/heads/main","repository":{"html_url":"https://github.com/team/api"}}
    ;
    const lab =
        \\{"ref":"refs/heads/main","project":{"web_url":"https://github.com/team/api"}}
    ;
    const bucket =
        \\{"repository":{"links":{"html":{"href":"https://github.com/team/api"}}},"push":{"changes":[{"new":{"type":"branch","name":"main"}}]}}
    ;
    const generic =
        \\{"ref":"main","repository":"https://github.com/team/api"}
    ;
    const std_sig = try tests.signStandard(a, "team-a-fixture", "msg.1000." ++ generic);
    const github_headers = "X-GitHub-Event: push\r\nX-GitHub-Delivery: id\r\nX-Hub-Signature-256: ";
    const tea_headers = "X-Gitea-Event: push\r\nX-Gitea-Delivery: ";
    const sig = try tests.sign(a, "team-a-fixture", push);
    const cases = [_]struct { S, S, S, S }{
        .{ "github", push, github_headers, sig },
        .{ "github-app", push, github_headers, try tests.sign(a, "app-fixture", push) },
        .{ "gitlab", lab, "X-Gitlab-Event: Push Hook\r\nX-Gitlab-Event-UUID: id\r\nX-Gitlab-Token: ", "team-a-fixture" },
        .{ "bitbucket", bucket, "X-Event-Key: repo:push\r\nX-Request-UUID: id\r\nX-Hub-Signature: ", try tests.sign(a, "team-a-fixture", bucket) },
        .{ "gitea", push, tea_headers ++ "id\r\nX-Gitea-Signature: ", sig[7..] },
        .{ "forgejo", push, tea_headers ++ "other\r\nX-Forgejo-Signature: ", sig[7..] },
        .{ "generic", generic, "Webhook-Id: msg\r\nWebhook-Timestamp: 1000\r\nWebhook-Signature: v1,", std_sig },
    };
    for (cases) |case| {
        const raw = try j.fmt(a, "POST /events/{s}?ref=other HTTP/1.1\r\n{s}{s}\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{
            case[0], case[2], case[3], case[1].len, case[1],
        });
        const first = try exchange(&r, &w, raw);
        try t.expectEqualStrings("202", first[9..12]);
        if (j.eq(case[0], "github-app")) {
            try w.check(&.{"team-a/via-app"});
        } else {
            try w.check(&.{ "team-a/api", "team-a/head" });
        }
        const second = try exchange(&r, &w, raw);
        try t.expect(mem.endsWith(u8, second, "\r\n\r\nalready received\n"));
        try w.check(&.{});
    }
}

test "bind errors propagate and a concurrent owner can cancel the listener" {
    const t = std.testing;
    const io = t.io;
    const ip: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var reserved = try ip.listen(io, .{});
    defer reserved.deinit(io);
    var buffer: [32]u8 = undefined;
    const addr = try std.fmt.bufPrint(&buffer, "127.0.0.1:{d}", .{reserved.socket.address.getPort()});
    const no_cluster = kube.Config{ .server = "" };
    try t.expectError(error.AddressInUse, serve(io, .{ .addr = addr, .namespace = "system" }, no_cluster));
    var server = try io.concurrent(serve, .{ io, .{ .addr = "127.0.0.1:0", .namespace = "system" }, no_cluster });
    try t.expectError(error.Canceled, server.cancel(io));
}
