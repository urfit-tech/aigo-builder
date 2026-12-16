const std = @import("std");
const j = @import("../json.zig");
const Io = std.Io;
const t = std.testing;
const io = t.io;
const S = j.S;
const Header = std.http.Header;

pub const Step = struct {
    method: std.http.Method = .GET,
    target: S,
    auth: ?S = null,
    upload: ?S = null,
    media: ?S = null,
    status: std.http.Status = .ok,
    headers: []const Header = &.{},
    body: S = "",
    storage: bool = false,
};

pub fn listen() !Io.net.Server {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    return address.listen(io, .{});
}

fn exchange(listener: *Io.net.Server, step: Step) !void {
    const conn = try listener.accept(io);
    defer conn.close(io);
    var read_buf: [8192]u8 = undefined;
    var write_buf: [4096]u8 = undefined;
    var in = conn.reader(io, &read_buf);
    var out = conn.writer(io, &write_buf);
    var server = std.http.Server.init(&in.interface, &out.interface);
    var req = try server.receiveHead();
    try t.expectEqual(step.method, req.head.method);
    try t.expectEqualStrings(step.target, req.head.target);
    var it = req.iterateHeaders();
    var auth: ?S = null;
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Authorization")) {
            try t.expect(auth == null);
            auth = h.value;
        }
    }
    if (step.auth) |expected| {
        try t.expectEqualStrings(expected, auth orelse return error.MissingAuthorization);
    } else try t.expect(auth == null);
    if (step.media) |media| try t.expectEqualStrings(media, req.head.content_type orelse return error.MissingContentType);
    if (step.upload) |expected| {
        var buf: [1024]u8 = undefined;
        const body = try req.readerExpectNone(&buf).allocRemaining(t.allocator, .limited(1 << 20));
        defer t.allocator.free(body);
        try t.expectEqualSlices(u8, expected, body);
    }
    try req.respond(step.body, .{ .status = step.status, .extra_headers = step.headers, .keep_alive = false });
}

pub fn serve(registry: *Io.net.Server, storage: ?*Io.net.Server, steps: []const Step) !void {
    for (steps) |step| try exchange(if (step.storage) storage.? else registry, step);
}
