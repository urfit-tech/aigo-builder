const std = @import("std");
const j = @import("../json.zig");
const http = @import("../http.zig");
const manifest = @import("manifest.zig");
const auth = @import("auth.zig");
const Io = std.Io;
const mem = std.mem;
const A = j.A;
const S = j.S;
const V = j.V;
const Request = std.http.Server.Request;
const State = [48]u8;

fn callback(query: S, state: State) ?S {
    var code: ?S = null;
    var given: ?S = null;
    var pairs = mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const parts = mem.cutScalar(u8, pair, '=') orelse continue;
        if (j.eq(parts[0], "code")) {
            if (code != null) return null;
            code = parts[1];
        } else if (j.eq(parts[0], "state")) {
            if (given != null) return null;
            given = parts[1];
        }
    }
    const nonce = given orelse return null;
    if (nonce.len != state.len or !std.crypto.timing_safe.eql(State, nonce[0..state.len].*, state)) return null;
    const value = code orelse return null;
    if (value.len == 0) return null;
    for (value) |c| if (!std.ascii.isAlphanumeric(c)) return null;
    return value;
}

fn localRequest(req: *const Request, host: S) bool {
    if (req.head.method != .GET or req.head.expect != null or
        req.head.transfer_encoding != .none or (req.head.content_length orelse 0) != 0) return false;
    var matched = false;
    var headers = req.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "Host")) {
            if (matched or !j.eq(header.value, host)) return false;
            matched = true;
        }
    }
    return matched;
}

fn respond(req: *Request, status: std.http.Status, body: S) void {
    req.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            .{ .name = "Cache-Control", .value = "no-store" },
            .{ .name = "Referrer-Policy", .value = "no-referrer" },
            .{ .name = "Content-Security-Policy", .value = "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" },
        },
    }) catch {};
}

// Browsers may speculatively open a connection without sending a request.
fn readHead(io: Io, server: *std.http.Server) !?Request {
    const Outcome = union(enum) { head: std.http.Server.ReceiveHeadError!Request, timer: Io.Cancelable!void };
    var buffer: [2]Outcome = undefined;
    var race = Io.Select(Outcome).init(io, &buffer);
    defer race.cancelDiscard();
    try race.concurrent(.head, std.http.Server.receiveHead, .{server});
    try race.concurrent(.timer, Io.sleep, .{ io, .fromSeconds(5), .awake });
    switch (try race.await()) {
        .head => |result| return result catch null,
        .timer => |result| try result,
    }
    return null;
}

const Flow = struct {
    a: A,
    io: Io,
    options: manifest.Options,
    listener: Io.net.Server,
    state: State,
    host: S,
    page: S,
    send: *const fn (A, Io, S, http.Options) anyerror!http.Response = http.request,

    fn init(a: A, io: Io, options: manifest.Options) !Flow {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = address.listen(io, .{}) catch return error.ListenFailed;
        errdefer listener.deinit(io);
        var nonce: [24]u8 = undefined;
        try io.randomSecure(&nonce);
        const state = std.fmt.bytesToHex(nonce, .lower);
        const host = try j.fmt(a, "127.0.0.1:{d}", .{listener.socket.address.getPort()});
        return .{
            .a = a,
            .io = io,
            .options = options,
            .listener = listener,
            .state = state,
            .host = host,
            .page = try options.form(a, host, &state),
        };
    }

    fn convert(flow: *Flow, code: S) !V {
        const api_url = mem.trimEnd(u8, flow.options.api_url, "/");
        const url = try j.fmt(flow.a, "{s}/app-manifests/{s}/conversions", .{ api_url, code });
        const answer = try flow.send(flow.a, flow.io, url, .{
            .method = .POST,
            .headers = &.{.{ .name = "Accept", .value = "application/vnd.github+json" }},
            .body = "",
            .timeout_seconds = 30,
            .max_bytes = 1 << 20,
        });
        if (answer.status != 201) return error.ConversionRefused;
        const converted = j.parse(flow.a, answer.body) catch return error.InvalidConversion;
        return flow.options.makeSecret(flow.a, converted);
    }

    fn serve(flow: *Flow) anyerror!V {
        while (true) {
            const stream = try flow.listener.accept(flow.io);
            defer stream.close(flow.io);
            var read_buffer: [8192]u8 = undefined;
            var write_buffer: [4096]u8 = undefined;
            var reader = stream.reader(flow.io, &read_buffer);
            var writer = stream.writer(flow.io, &write_buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try readHead(flow.io, &server) orelse continue;
            if (!localRequest(&request, flow.host)) {
                respond(&request, .bad_request, "Invalid request.");
                continue;
            }
            const target = request.head.target;
            const path, const query = mem.cutScalar(u8, target, '?') orelse .{ target, "" };
            if (j.eq(path, "/")) {
                respond(&request, .ok, flow.page);
                continue;
            }
            if (!j.eq(path, "/callback")) {
                respond(&request, .not_found, "Not found.");
                continue;
            }
            const code = callback(query, flow.state) orelse {
                respond(&request, .bad_request, "The code or state is missing or wrong.");
                continue;
            };
            const secret = flow.convert(code) catch |err| {
                respond(&request, .ok, "Could not create the App. Check the terminal.");
                return err;
            };
            respond(&request, .ok, "The App is created. Its Secret is on the terminal. Close this tab.");
            return secret;
        }
    }

    fn wait(flow: *Flow, limit: Io.Duration) anyerror!V {
        const Outcome = union(enum) { secret: anyerror!V, timer: Io.Cancelable!void };
        var buffer: [2]Outcome = undefined;
        var race = Io.Select(Outcome).init(flow.io, &buffer);
        defer race.cancelDiscard();
        try race.concurrent(.secret, serve, .{flow});
        try race.concurrent(.timer, Io.sleep, .{ flow.io, limit, .awake });
        switch (try race.await()) {
            .secret => |result| return result,
            .timer => |result| {
                try result;
                return error.FlowTimedOut;
            },
        }
    }
};

pub fn create(a: A, io: Io, options: manifest.Options) !S {
    var flow = try Flow.init(a, io, options);
    defer flow.listener.deinit(io);
    try Io.File.stderr().writeStreamingAll(io, try j.fmt(a, "Open http://{s}/ in a browser signed in to GitHub.\n", .{flow.host}));
    const secret = try flow.wait(.fromSeconds(3600));
    const url = j.str(j.path(secret, "metadata.annotations"), "builder.aigo.dev/github-app");
    const app = if (auth.webUri(url) != null) url else "the App";
    try Io.File.stderr().writeStreamingAll(io, try j.fmt(a, "Created {s}. Install it on the accounts whose repositories you build, then allow namespaces in the ConfigMap github-app-installations.\n", .{app}));
    return manifest.pretty(a, secret);
}

const t = std.testing;

fn mockConvert(_: A, _: Io, url: S, options: http.Options) !http.Response {
    try t.expectEqualStrings("https://ghe.example/api/v3/app-manifests/abc123/conversions", url);
    try t.expectEqual(std.http.Method.POST, options.method);
    try t.expectEqual(1, options.headers.len);
    try t.expectEqualStrings("Accept", options.headers[0].name);
    try t.expectEqualStrings("", options.body.?);
    try t.expectEqual(1 << 20, options.max_bytes);
    try t.expectEqual(30, options.timeout_seconds);
    return .{
        .status = 201,
        .headers = &.{},
        .body =
        \\{"id":42,"client_id":"id","webhook_secret":"example-webhook","pem":"example-pem"}
        ,
    };
}

test "loopback form, missing and wrong state, callback and conversion without a browser or GitHub" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var browser = std.heap.ArenaAllocator.init(t.allocator);
    defer browser.deinit();
    const b = browser.allocator();
    var flow = try Flow.init(a, t.io, .{
        .mode = .create,
        .webhook_url = "https://hooks.example/hooks/github-app",
        .github_url = "https://ghe.example",
        .api_url = "https://ghe.example/api/v3/",
    });
    defer flow.listener.deinit(t.io);
    flow.send = mockConvert;
    var future = try t.io.concurrent(Flow.wait, .{ &flow, .fromSeconds(10) });
    defer _ = future.cancel(t.io) catch {};
    const root = try j.fmt(b, "http://{s}/", .{flow.host});
    const wrong_host = try http.request(b, t.io, root, .{
        .headers = &.{.{ .name = "Host", .value = "other.example" }},
        .timeout_seconds = 3,
    });
    try t.expectEqual(400, wrong_host.status);
    const wrong_method = try http.request(b, t.io, root, .{ .method = .POST, .body = "", .timeout_seconds = 3 });
    try t.expectEqual(400, wrong_method.status);
    const unknown = try http.request(b, t.io, try j.fmt(b, "{s}favicon.ico", .{root}), .{ .timeout_seconds = 3 });
    try t.expectEqual(404, unknown.status);
    const form = try http.request(b, t.io, root, .{ .timeout_seconds = 3 });
    try t.expectEqual(200, form.status);
    try t.expectEqualStrings("no-store", form.header("Cache-Control").?);
    const suffix = mem.cut(u8, form.body, "https://ghe.example/settings/apps/new?state=").?[1];
    const state = mem.cutScalar(u8, suffix, '"').?[0];
    try t.expectEqualStrings(&flow.state, state);
    const invalid = [_]S{
        "code=abc123",
        "code=abc123&state=x",
        "code=abc123&state=" ++ @as(State, @splat('z')),
        "state={s}",
        "state={s}&code=",
        "state={s}&code=../x",
        "state={s}&code=abc123&code=abc",
        "state={s}&state=x&code=abc123",
    };
    for (invalid) |pattern| {
        const query = try mem.replaceOwned(u8, b, pattern, "{s}", state);
        const url = try j.fmt(b, "{s}callback?{s}", .{ root, query });
        const response = try http.request(b, t.io, url, .{ .timeout_seconds = 3 });
        try t.expectEqual(400, response.status);
    }
    const valid = try j.fmt(b, "{s}callback?code=abc123&state={s}", .{ root, state });
    const success = try http.request(b, t.io, valid, .{ .timeout_seconds = 3 });
    try t.expectEqual(200, success.status);
    try t.expect(mem.find(u8, success.body, "example-") == null);
    const secret = try future.await(t.io);
    try t.expectEqualStrings("example-pem", j.text(j.path(secret, "stringData.private-key")));
    try t.expectEqualStrings("example-webhook", j.text(j.path(secret, "stringData.webhook-secret")));
}

test "callback deadline cancels a waiting listener" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var flow = try Flow.init(arena.allocator(), t.io, .{ .mode = .create, .webhook_url = "https://hooks.example" });
    defer flow.listener.deinit(t.io);
    flow.send = mockConvert;
    try t.expectError(error.FlowTimedOut, flow.wait(.fromMilliseconds(5)));
}
