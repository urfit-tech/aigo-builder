const std = @import("std");
const j = @import("../json.zig");
const http = @import("../http.zig");
const openssl = @import("openssl.zig");
const A = j.A;
const S = j.S;
const Io = std.Io;

const files = [_]S{ "ca.pem", "cert.pem", "key.pem", "client-cert.pem", "client-key.pem" };

fn validLabel(s: S) bool {
    if (s.len == 0 or s.len > 63 or s[0] == '-' or s[s.len - 1] == '-') return false;
    for (s) |c| switch (c) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

const request = [_]S{ "openssl", "req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-sha256" };

fn leaf(a: A, io: Io, dir: Io.Dir, subject: S, key: S, cert: S, extensions: S) !void {
    try openssl.run(a, io, dir, &(request ++ [_]S{
        "-subj", subject, "-keyout", key, "-out", "leaf.csr",
    }));
    try dir.writeFile(io, .{
        .sub_path = "leaf.ext",
        .data = try j.fmt(a, "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n{s}\n", .{extensions}),
    });
    try openssl.run(a, io, dir, &.{
        "openssl",  "x509",   "-req",   "-in",    "leaf.csr",        "-sha256",
        "-CA",      "ca.pem", "-CAkey", "ca.key", "-CAcreateserial", "-extfile",
        "leaf.ext", "-days",  "36500",  "-out",   cert,
    });
}

/// Issue both pairs together. The CA private key never leaves this directory.
pub fn generate(a: A, io: Io, service: S, namespace: S) !j.V {
    if (!validLabel(service) or !validLabel(namespace)) return error.InvalidTlsName;
    const workspace = try openssl.Workspace.init(a, io);
    defer workspace.close(io);
    const dir = workspace.dir;

    const ca_subject = try j.fmt(a, "/CN=AIGO CA {s}", .{service});
    try openssl.run(a, io, dir, &(request ++ [_]S{
        "-x509",
        "-days",
        "36500",
        "-subj",
        ca_subject,
        "-keyout",
        "ca.key",
        "-out",
        "ca.pem",
        "-addext",
        "basicConstraints=critical,CA:TRUE,pathlen:0",
        "-addext",
        "keyUsage=critical,keyCertSign,cRLSign",
    }));
    const domain = try j.fmt(a, "*.{s}.{s}.svc", .{ service, namespace });
    const server_ext = try j.fmt(a, "extendedKeyUsage=serverAuth\nsubjectAltName=DNS:{s},DNS:{s}.cluster.local", .{ domain, domain });
    try leaf(a, io, dir, try j.fmt(a, "/CN={s}", .{service}), "key.pem", "cert.pem", server_ext);
    try leaf(a, io, dir, "/CN=aigo-builder-job", "client-key.pem", "client-cert.pem", "extendedKeyUsage=clientAuth");
    try dir.deleteFile(io, "ca.key");

    var data = j.obj();
    for (files) |key| {
        const contents = try dir.readFileAlloc(io, key, a, .limited(64 << 10));
        try j.put(a, &data, key, j.string(try http.base64(a, contents)));
    }
    return data;
}

fn parseCert(a: A, data: j.V, name: S) !std.crypto.Certificate.Parsed {
    const pem = try http.unbase64(a, j.str(data, name));
    const decoder = std.base64.standard.decoderWithIgnore(" \n\r\t");
    const block = std.mem.cut(u8, pem, "-----BEGIN CERTIFICATE-----").?[1];
    const encoded = std.mem.cut(u8, block, "-----END CERTIFICATE-----").?[0];
    const der = try a.alloc(u8, decoder.calcSizeUpperBound(encoded.len));
    const len = try decoder.decode(der, encoded);
    return std.crypto.Certificate.parse(.{ .buffer = der[0..len], .index = 0 });
}

test "independent namespace chains, daemon DNS names and no exported CA key" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try generate(a, t.io, "buildkitd-team-a", "builder-system");
    try t.expectEqual(5, data.object.count());
    try t.expect(j.get(data, "ca.key") == .null);
    try t.expect(!j.eq(j.str(data, "key.pem"), j.str(data, "client-key.pem")));
    const ca = try parseCert(a, data, "ca.pem");
    const client = try parseCert(a, data, "client-cert.pem");
    const server = try parseCert(a, data, "cert.pem");
    const now = @import("../timing.zig").now(t.io);
    try server.verify(ca, now);
    try client.verify(ca, now);
    try server.verifyHostName("buildkitd-team-a-0.buildkitd-team-a.builder-system.svc");
    try server.verifyHostName("buildkitd-team-a-0.buildkitd-team-a.builder-system.svc.cluster.local");
    const other = try generate(a, t.io, "buildkitd-team-b", "builder-system");
    const other_ca = try parseCert(a, other, "ca.pem");
    try t.expectError(error.CertificateIssuerMismatch, client.verify(other_ca, now));
    try t.expectError(error.InvalidTlsName, generate(a, t.io, "bad/name", "builder-system"));
    try t.expectError(error.InvalidTlsName, generate(a, t.io, "service", "name\nother"));
}
