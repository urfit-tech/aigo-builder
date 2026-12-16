//! Scripted loopback Kubernetes and registry endpoints for synthetic controller tests.
const std = @import("std");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const http = @import("../http.zig");
const core = @import("../core.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const t = std.testing;

pub const Step = struct {
    method: std.http.Method = .GET,
    target: S,
    status: std.http.Status = .ok,
    response: S = "",
    body: V = .null,
    bearer: ?S = null,
};

pub const Server = struct {
    listener: std.Io.net.Server,
    arena: std.heap.ArenaAllocator,
    host: S,

    pub fn init(a: A) !Server {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(t.io, .{});
        errdefer listener.deinit(t.io);
        return .{
            .listener = listener,
            .arena = std.heap.ArenaAllocator.init(t.allocator),
            .host = try j.fmt(a, "127.0.0.1:{d}", .{listener.socket.address.getPort()}),
        };
    }

    pub fn deinit(self: *Server) void {
        self.listener.deinit(t.io);
        self.arena.deinit();
    }

    pub fn client(self: *Server, a: A) !kube.Client {
        return .{ .a = a, .io = t.io, .server = try j.fmt(a, "http://{s}", .{self.host}) };
    }

    pub fn serve(self: *Server, steps: []Step) !void {
        const a = self.arena.allocator();
        for (steps) |*step| {
            const connection = try self.listener.accept(t.io);
            defer connection.close(t.io);
            var read_buffer: [8192]u8 = undefined;
            var write_buffer: [4096]u8 = undefined;
            var in = connection.reader(t.io, &read_buffer);
            var out = connection.writer(t.io, &write_buffer);
            var server = std.http.Server.init(&in.interface, &out.interface);
            var req = try server.receiveHead();
            try t.expectEqual(step.method, req.head.method);
            try t.expectEqualStrings(step.target, req.head.target);
            var headers = req.iterateHeaders();
            while (headers.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "Authorization")) {
                    step.bearer = try a.dupe(u8, std.mem.cutPrefix(u8, h.value, "Bearer ") orelse return error.ExpectedBearer);
                }
            }
            var body: S = "";
            if ((req.head.content_length orelse 0) > 0) {
                var scratch: [1024]u8 = undefined;
                body = try req.readerExpectNone(&scratch).allocRemaining(a, .limited(1 << 20));
                step.body = try j.parse(a, body);
            }
            try req.respond(if (step.response.len == 0) body else step.response, .{ .status = step.status, .keep_alive = false });
        }
    }
};

pub const key_path = "/api/v1/namespaces/system/secrets/signer";
pub const maps = "/api/v1/namespaces/system/configmaps";
pub const secrets = "/api/v1/namespaces/team/secrets";
pub const build_path = "/apis/" ++ core.api_version ++ "/namespaces/team/builds/api";
pub const now = 1800;

pub fn keySecret(a: A) !S {
    const seed: [32]u8 = @splat(22);
    const der = "\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x70\x04\x22\x04\x20" ++ seed;
    const pem = try j.fmt(a, "-----BEGIN PRIVATE KEY-----\n{s}\n-----END PRIVATE KEY-----\n", .{try http.base64(a, der)});
    return j.encode(a, .{ .data = .{ .@"tls.key" = try http.base64(a, pem) } });
}

pub fn build(a: A, id: S) !V {
    return j.from(a, .{
        .apiVersion = core.api_version,
        .kind = "Build",
        .metadata = .{ .namespace = "team", .name = "api", .uid = "build-uid", .annotations = .{ .@"builder.aigo.dev/upload-token-request" = id } },
        .spec = .{ .source = .{ .archive = j.obj() } },
    });
}

pub fn run(a: A, namespace: S) !V {
    return j.from(a, .{
        .apiVersion = core.api_version,
        .kind = "BuildRun",
        .metadata = .{ .namespace = namespace, .name = "api-1", .uid = "run-uid" },
        .spec = .{ .buildRef = "api" },
    });
}

pub fn claims(a: A, token: S) !V {
    const parts = std.mem.cutScalar(u8, token, '.') orelse return error.NoClaims;
    const encoded = (std.mem.cutScalar(u8, parts[1], '.') orelse return error.NoSignature)[0];
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(bytes, encoded);
    return j.parse(a, bytes);
}
