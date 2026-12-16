const std = @import("std");
const core = @import("core.zig");
const j = @import("json.zig");
const Io = std.Io;
const A = j.A;
const S = j.S;

pub const Header = std.http.Header;

pub const Stream = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, Io, *Io.Reader) anyerror!void,
};

pub const Options = struct {
    method: std.http.Method = .GET,
    headers: []const Header = &.{},
    body: ?S = null,
    max_bytes: usize = 4 << 20,
    timeout_seconds: u32 = 30,
    ca_pem: ?S = null,
    only_ca: bool = false,
    stream: ?Stream = null,
};

pub const Response = struct {
    status: u16,
    body: S,
    headers: []const Header,

    pub fn header(self: Response, name: S) ?S {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn success(self: Response) bool {
        return self.status >= 200 and self.status < 300;
    }
};

pub fn escape(a: A, s: S) !S {
    const value = std.Uri.Component{ .raw = s };
    return j.fmt(a, "{f}", .{std.fmt.alt(value, .formatEscaped)});
}

pub fn base64(a: A, s: S) !S {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try a.alloc(u8, encoder.calcSize(s.len)), s);
}

pub fn unbase64(a: A, s: S) !S {
    const decoder = std.base64.standard.Decoder;
    const out = try a.alloc(u8, try decoder.calcSizeForSlice(s));
    try decoder.decode(out, s);
    return out;
}

pub fn configureRoots(client: *std.http.Client, options: Options) !void {
    const pem = options.ca_pem orelse {
        if (options.only_ca) return error.MissingRootCertificate;
        return;
    };
    const now = Io.Timestamp.now(client.io, .real);
    const a = client.allocator;
    const roots = &client.ca_bundle;
    if (!options.only_ca) try roots.rescan(a, client.io, now);
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    var remaining = pem;
    var found = false;
    while (std.mem.cut(u8, remaining, "-----BEGIN CERTIFICATE-----")) |begin| {
        const parts = std.mem.cut(u8, begin[1], "-----END CERTIFICATE-----") orelse return error.InvalidCertificate;
        const start: u32 = @intCast(roots.bytes.items.len);
        const space = try roots.bytes.addManyAsSlice(a, decoder.calcSizeUpperBound(parts[0].len));
        roots.bytes.items.len = start + try decoder.decode(space, parts[0]);
        try roots.parseCert(a, start, now.toSeconds());
        found = true;
        remaining = parts[1];
    }
    if (!found or roots.map.count() == 0) return error.InvalidCertificate;
    client.now = now;
}

fn validate(url: S, options: Options) !std.Uri {
    if (std.mem.findAny(u8, url, "\r\n\x00 \t") != null) return error.InvalidUrl;
    const uri = try std.Uri.parse(url);
    if (uri.host == null or uri.user != null or uri.password != null) return error.InvalidUrl;
    if (!j.eq(uri.scheme, "http") and !j.eq(uri.scheme, "https")) return error.UnsupportedUriScheme;
    for (options.headers) |h| {
        if (h.name.len == 0 or std.mem.findAny(u8, h.name, ":\r\n\t \x00") != null or std.mem.findAny(u8, h.value, "\r\n\x00") != null) return error.InvalidHeader;
    }
    return uri;
}

pub fn newClient(io: Io) std.http.Client {
    return .{ .allocator = std.heap.smp_allocator, .io = io, .read_buffer_size = 64 * 1024 };
}

const Exchange = struct {
    keep_alive: bool,
    stream_started: bool = false,
};

fn receive(a: A, io: Io, uri: std.Uri, options: Options, shared: ?*std.http.Client) anyerror!Response {
    var state = Exchange{ .keep_alive = shared != null };
    if (shared) |client| {
        return exchange(a, client, uri, options, &state) catch |err| {
            // A stale idle socket is retryable until the consumer sees the stream.
            if (options.method != .GET or state.stream_started) return err;
            switch (err) {
                error.HttpConnectionClosing, error.ReadFailed, error.WriteFailed => return exchange(a, client, uri, options, &state),
                else => return err,
            }
        };
    }
    var client = newClient(io);
    defer client.deinit();
    if (j.eq(uri.scheme, "https")) try configureRoots(&client, options);
    return exchange(a, &client, uri, options, &state);
}

fn exchange(a: A, client: *std.http.Client, uri: std.Uri, options: Options, state: *Exchange) !Response {
    var defaults: std.http.Client.Request.Headers = .{
        .accept_encoding = .{ .override = "identity" },
        .user_agent = .{ .override = core.manager ++ "/" ++ core.version },
        .authorization = .omit,
    };
    for (options.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) defaults.user_agent = .omit;
        if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) defaults.accept_encoding = .omit;
    }
    var req = try client.request(options.method, uri, .{
        .redirect_behavior = .unhandled,
        .headers = defaults,
        .extra_headers = options.headers,
        .keep_alive = state.keep_alive,
    });
    defer req.deinit();
    return transferRequest(a, &req, options, state) catch |err| {
        if (req.connection) |connection| {
            connection.closing = true;
            // The HTTP reader and writer wrap cancellation as ReadFailed or
            // WriteFailed. Recover it before deciding whether to retry a GET.
            if (connection.stream_reader.err) |cause| {
                if (cause == error.Canceled) return error.Canceled;
            }
            if (connection.stream_writer.err) |cause| {
                if (cause == error.Canceled) return error.Canceled;
            }
        }
        return err;
    };
}

fn transferRequest(a: A, req: *std.http.Client.Request, options: Options, state: *Exchange) !Response {
    if (state.keep_alive and comptime @import("builtin").os.tag == .linux) {
        // TLS may emit separate records for the request headers and body.
        const enabled: c_int = 1;
        const fd = req.connection.?.stream_writer.stream.socket.handle;
        std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&enabled)) catch {};
    }
    if (options.body) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        try req.connection.?.flush();
    } else try req.sendBodiless();
    var res = try req.receiveHead(&.{});
    var headers: std.ArrayList(Header) = .empty;
    var it = res.head.iterateHeaders();
    while (it.next()) |h| {
        try headers.append(a, .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) });
    }
    var response = Response{ .status = @backingInt(res.head.status), .headers = headers.items, .body = "" };
    if (options.method == .HEAD or response.status == 204 or response.status == 304) return response;
    var transfer: [8192]u8 = undefined;
    const reader = res.reader(&transfer);
    if (response.success() and options.stream != null) {
        const stream = options.stream.?;
        state.stream_started = true;
        try stream.read(stream.context, req.client.io, reader);
    } else {
        response.body = try reader.allocRemaining(a, .limited(options.max_bytes));
    }
    return response;
}

pub fn request(a: A, io: Io, url: S, options: Options) !Response {
    return requestWith(a, io, url, options, null);
}

pub fn requestWith(a: A, io: Io, url: S, options: Options, client: ?*std.http.Client) !Response {
    const uri = try validate(url, options);
    const Outcome = union(enum) { response: anyerror!Response, timer: Io.Cancelable!void };
    var buffer: [2]Outcome = undefined;
    var race = Io.Select(Outcome).init(io, &buffer);
    defer race.cancelDiscard();
    try race.concurrent(.response, receive, .{ a, io, uri, options, client });
    try race.concurrent(.timer, Io.sleep, .{ io, .fromSeconds(options.timeout_seconds), .awake });
    switch (try race.await()) {
        .response => |result| return result,
        .timer => |result| {
            try result;
            return error.TimedOut;
        },
    }
}

test "HTTP wire encoding and local validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("app%2Ftest%20%26%2B%3D", try escape(a, "app/test &+="));
    try std.testing.expectEqualStrings("build:token", try unbase64(a, try base64(a, "build:token")));
    try std.testing.expectError(error.InvalidUrl, request(a, std.testing.io, "https://user@example.test/app", .{}));
    try std.testing.expectError(error.InvalidHeader, request(a, std.testing.io, "http://localhost", .{ .headers = &.{.{ .name = "X-Fixture", .value = "line\n2" }} }));
    try std.testing.expectError(error.InvalidCertificate, request(a, std.testing.io, "https://localhost", .{ .only_ca = true, .ca_pem = "bad root" }));
}
