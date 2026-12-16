const std = @import("std");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const core = @import("../core.zig");
const http = @import("../http.zig");
const openssl = @import("../tls/openssl.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const Io = std.Io;

pub const name = @import("../buildkitd.zig").REGISTRY_CA_SECRET;
const begin = "-----BEGIN CERTIFICATE-----";
const end = "-----END CERTIFICATE-----";

/// Parse before publishing. The DER round trip also rejects trailing non-certificate bytes.
pub fn certificates(a: A, io: Io, pem: S) !S {
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    var rest = pem;
    var output: std.ArrayList(u8) = .empty;
    const workspace = try openssl.Workspace.init(a, io);
    defer workspace.close(io);
    const dir = workspace.dir;
    while (std.mem.cut(u8, rest, begin)) |start| {
        const block = std.mem.cut(u8, start[1], end) orelse return error.InvalidCertificate;
        const bytes = try a.alloc(u8, decoder.calcSizeUpperBound(block[0].len));
        const size = decoder.decode(bytes, block[0]) catch return error.InvalidCertificate;
        const der = bytes[0..size];
        if (size == 0 or der[0] != 0x30) return error.InvalidCertificate;
        try dir.writeFile(io, .{ .sub_path = "input.der", .data = der });
        openssl.run(a, io, dir, &.{
            "openssl",  "x509", "-inform", "DER",        "-in", "input.der",
            "-outform", "DER",  "-out",    "output.der",
        }) catch |err| switch (err) {
            error.OpenSslFailed => return error.InvalidCertificate,
            else => return err,
        };
        const canonical = try dir.readFileAlloc(io, "output.der", a, .limited(1 << 20));
        if (!j.eq(der, canonical)) return error.InvalidCertificate;
        _ = std.crypto.Certificate.parse(.{ .buffer = canonical, .index = 0 }) catch return error.InvalidCertificate;

        const encoded = try http.base64(a, canonical);
        try output.appendSlice(a, begin ++ "\n");
        var lines = std.mem.window(u8, encoded, 64, 64);
        while (lines.next()) |line| {
            try output.appendSlice(a, line);
            try output.append(a, '\n');
        }
        try output.appendSlice(a, end ++ "\n");
        rest = block[1];
    }
    if (output.items.len == 0) return error.InvalidCertificate;
    return output.items;
}

pub fn published(a: A, namespace: S, pem: S) !V {
    return j.from(a, .{
        .apiVersion = "v1",
        .kind = "Secret",
        .metadata = .{
            .name = name,
            .namespace = namespace,
            .labels = .{ .@"app.kubernetes.io/managed-by" = core.manager },
        },
        .data = .{ .@"ca.crt" = try http.base64(a, pem) },
    });
}

test "CA publication strips adjacent private keys, preserves bundles and rejects partial or malformed certificates" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try @import("../tls/issue.zig").generate(a, t.io, "registry", "test");
    const pem = try http.unbase64(a, j.str(data, "ca.pem"));
    const key = try http.unbase64(a, j.str(data, "key.pem"));
    const mixed = try j.fmt(a, "{s}{s}{s}{s}", .{ key, pem, key, pem });
    const cleaned = try certificates(a, t.io, mixed);
    try t.expectEqualStrings(try j.fmt(a, "{s}{s}", .{ pem, pem }), cleaned);
    const output = try published(a, "system", cleaned);
    try t.expectEqualStrings("registry-ca", kube.name(output));
    try t.expectEqual(1, j.get(output, "data").object.count());
    try t.expectEqualStrings(cleaned, try kube.data(a, output, "ca.crt"));
    for ([_]S{ "", key, begin, begin ++ "\nMA==\n" ++ end, begin ++ "\nAA==\n" ++ end }) |invalid| {
        try t.expectError(error.InvalidCertificate, certificates(a, t.io, invalid));
    }
    try t.expectError(error.InvalidCertificate, certificates(a, t.io, try j.fmt(a, "{s}{s}", .{ pem, begin ++ "\nMA==\n" ++ end })));
}
