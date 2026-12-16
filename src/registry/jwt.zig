const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const A = j.A;
const S = j.S;
const Ed25519 = std.crypto.sign.Ed25519;

pub const Key = Ed25519.KeyPair;
pub const Grant = struct {
    type: S = "repository",
    name: S,
    actions: []const S,

    pub fn init(name: S, push: bool, delete: bool) Grant {
        const actions: []const S = if (push and delete)
            &.{ "pull", "push", "delete" }
        else if (push)
            &.{ "pull", "push" }
        else if (delete)
            &.{ "pull", "delete" }
        else
            &.{"pull"};
        return .{ .name = name, .actions = actions };
    }
};

pub fn validRepository(name: S) bool {
    var components = std.mem.splitScalar(u8, name, '/');
    while (components.next()) |part| {
        if (part.len == 0 or !std.ascii.isAlphanumeric(part[0]) or !std.ascii.isAlphanumeric(part[part.len - 1])) return false;
        for (part) |c| switch (c) {
            'a'...'z', '0'...'9', '.', '_', '-' => {},
            else => return false,
        };
    }
    return true;
}

// RFC 8410 Ed25519 has a fixed algorithm OID and a nested 32-byte OCTET STRING.
const algorithm_seed = "\x30\x05\x06\x03\x2b\x65\x70\x04\x22\x04\x20";
const seed_only = "\x30\x2e\x02\x01\x00" ++ algorithm_seed;
const with_public = "\x30\x51\x02\x01\x01" ++ algorithm_seed;
const explicit_public = "\x30\x53\x02\x01\x01" ++ algorithm_seed;

pub fn fromPem(pem: S) !Key {
    const start = std.mem.cut(u8, pem, "-----BEGIN PRIVATE KEY-----") orelse return error.NotPkcs8;
    const block = std.mem.cut(u8, start[1], "-----END PRIVATE KEY-----") orelse return error.NotPkcs8;
    const decoder = std.base64.standard.decoderWithIgnore(" \n\r\t");
    var bytes: [85]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    const size = decoder.decode(&bytes, block[0]) catch return error.NotPkcs8;
    const der = bytes[0..size];
    const public: ?S = if (size == 48 and std.mem.startsWith(u8, der, seed_only))
        null
    else if (size == 83 and std.mem.startsWith(u8, der, with_public) and j.eq(der[48..51], "\x81\x21\x00"))
        der[51..]
    else if (size == 85 and std.mem.startsWith(u8, der, explicit_public) and j.eq(der[48..53], "\xa1\x23\x03\x21\x00"))
        der[53..]
    else
        return error.NotEd25519;
    const key = Key.generateDeterministic(bytes[16..48].*) catch return error.NotEd25519;
    if (public) |expected| if (!j.eq(expected, &key.public_key.toBytes())) return error.NotEd25519;
    return key;
}

fn encode(a: A, bytes: S) !S {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    return encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

pub fn sign(a: A, key: *const Key, grants: []const Grant, now: i64, ttl: i64) !S {
    if (ttl <= 0) return error.InvalidTokenLifetime;
    if (grants.len == 0) return error.InvalidRepository;
    for (grants) |grant| if (!validRepository(grant.name)) return error.InvalidRepository;
    const header = try encode(a, "{\"alg\":\"EdDSA\",\"typ\":\"JWT\"}");
    const claims = try j.encode(a, .{
        .iss = core.manager,
        .aud = "zot",
        .iat = now,
        .nbf = now -| 60,
        .exp = try std.math.add(i64, now, ttl),
        .access = grants,
    });
    const input = try j.fmt(a, "{s}.{s}", .{ header, try encode(a, claims) });
    const signature = try key.sign(input, null);
    return j.fmt(a, "{s}.{s}", .{ input, try encode(a, &signature.toBytes()) });
}

fn testPem(a: A, der: S) !S {
    const encoded = try @import("../http.zig").base64(a, der);
    return j.fmt(a, "-----BEGIN PRIVATE KEY-----\n{s}\n-----END PRIVATE KEY-----\n", .{encoded});
}

fn decode(a: A, s: S) !S {
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const out = try a.alloc(u8, try decoder.calcSizeForSlice(s));
    try decoder.decode(out, s);
    return out;
}

test "PKCS8 seed and public halves must agree and identify Ed25519" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const seed: [32]u8 = @splat(7);
    const key = try fromPem(try testPem(a, seed_only ++ seed));
    const pubkey = key.public_key.toBytes();
    const pair = try fromPem(try testPem(a, with_public ++ seed ++ "\x81\x21\x00" ++ pubkey));
    try t.expectEqual(pubkey, pair.public_key.toBytes());
    _ = try fromPem(try testPem(a, explicit_public ++ seed ++ "\xa1\x23\x03\x21\x00" ++ pubkey));
    try t.expectError(error.NotEd25519, fromPem(try testPem(a, with_public ++ seed ++ "\x81\x21\x00" ++ seed)));
    try t.expectError(error.NotEd25519, fromPem(try testPem(a, seed_only ++ seed ++ "trailing")));
    try t.expectError(error.NotPkcs8, fromPem("not a key"));
    try t.expectError(error.NotPkcs8, fromPem(try testPem(a, &@as([128]u8, @splat(120)))));
}

test "EdDSA JWT signature, time window, and distinct image, source and cleanup grants" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const seed: [32]u8 = @splat(19);
    const key = try fromPem(try testPem(a, seed_only ++ seed));
    const signed = try sign(a, &key, &.{
        Grant.init("team/api", true, false),
        Grant.init("team/api/source", false, false),
    }, 1800, 600);
    var parts = std.mem.splitScalar(u8, signed, '.');
    const header = try decode(a, parts.next().?);
    const claims = try j.parse(a, try decode(a, parts.next().?));
    const input = signed[0 .. parts.index.? - 1];
    const raw = try decode(a, parts.next().?);
    try t.expect(parts.next() == null);
    try t.expectEqual(64, raw.len);
    const signature = Ed25519.Signature.fromBytes(raw[0..64].*);
    try signature.verifyStrict(input, key.public_key);
    if (signature.verifyStrict("wrong input", key.public_key)) |_| return error.UnexpectedSignature else |_| {}
    try t.expectEqualStrings("{\"alg\":\"EdDSA\",\"typ\":\"JWT\"}", header);
    try t.expect(j.equal(claims, try j.parse(a,
        \\{"iss":"aigo-builder","aud":"zot","iat":1800,"nbf":1740,"exp":2400,
        \\ "access":[{"type":"repository","name":"team/api","actions":["pull","push"]},
        \\           {"type":"repository","name":"team/api/source","actions":["pull"]}]}
    )));
    try t.expectEqualStrings("[\"pull\",\"delete\"]", try j.encode(a, Grant.init("team/api", false, true).actions));
    try t.expectEqualStrings("[\"pull\",\"push\",\"delete\"]", try j.encode(a, Grant.init("team/api", true, true).actions));
    for ([_]S{ "", "team/*", "team/../api", "team//api", "team/api:tag", "team/api\nother" }) |name| {
        try t.expectError(error.InvalidRepository, sign(a, &key, &.{Grant.init(name, true, false)}, 1800, 600));
    }
    try t.expectError(error.InvalidTokenLifetime, sign(a, &key, &.{Grant.init("team/api", true, false)}, 1800, 0));
}
