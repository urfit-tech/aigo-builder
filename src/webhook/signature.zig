const std = @import("std");
const http = @import("../http.zig");
const j = @import("../json.zig");
const Provider = @import("delivery.zig").Provider;
const A = j.A;
const S = j.S;
const mem = std.mem;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Tag = [Hmac.mac_length]u8;
const Headers = []const http.Header;
const equal = std.crypto.timing_safe.eql;
const tolerance = 5 * 60;

fn rawHeader(headers: Headers, name: S) ?S {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

pub fn header(headers: Headers, name: S) ?S {
    const raw = rawHeader(headers, name) orelse return null;
    for (raw) |c| if ((c < ' ' and c != '\t') or c > '~') return null;
    return mem.trim(u8, raw, " \t");
}

fn matchesHex(expected: Tag, value: ?S, prefix: S) bool {
    const hex = mem.cutPrefix(u8, value orelse return false, prefix) orelse return false;
    if (hex.len != 2 * expected.len) return false;
    var tag: Tag = undefined;
    _ = std.fmt.hexToBytes(&tag, hex) catch return false;
    return equal(Tag, expected, tag);
}

fn standard(a: A, secret: S, headers: Headers, body: S, now: i64) bool {
    const id = header(headers, "webhook-id") orelse return false;
    const timestamp = header(headers, "webhook-timestamp") orelse return false;
    const signatures = header(headers, "webhook-signature") orelse return false;
    if (id.len == 0 or timestamp.len == 0) return false;
    const digits = if (timestamp[0] == '-' or timestamp[0] == '+') timestamp[1..] else timestamp;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    const seconds = std.fmt.parseInt(i64, timestamp, 10) catch return false;
    if (@abs(@as(i128, now) - seconds) > tolerance) return false;

    const key = if (mem.cutPrefix(u8, secret, "whsec_")) |encoded|
        http.unbase64(a, encoded) catch return false
    else
        secret;
    if (key.len == 0) return false;
    var mac = Hmac.init(key);
    mac.update(id);
    mac.update(".");
    mac.update(timestamp);
    mac.update(".");
    mac.update(body);
    const expected = mac.finalResult();
    const decoder = std.base64.standard.Decoder;
    var parts = mem.tokenizeScalar(u8, signatures, ' ');
    while (parts.next()) |part| {
        const b64 = mem.cutPrefix(u8, part, "v1,") orelse continue;
        if ((decoder.calcSizeForSlice(b64) catch continue) != expected.len) continue;
        var tag: Tag = undefined;
        decoder.decode(&tag, b64) catch continue;
        if (equal(Tag, expected, tag)) return true;
    }
    return false;
}

pub fn verify(a: A, provider: Provider, secret: S, headers: Headers, body: S, now: i64) bool {
    if (secret.len == 0) return false;
    switch (provider) {
        .generic => return standard(a, secret, headers, body, now),
        .gitlab => {
            if (rawHeader(headers, "webhook-signature") != null)
                return standard(a, secret, headers, body, now);
            const token = header(headers, "x-gitlab-token") orelse return false;
            var received: Tag = undefined;
            var expected: Tag = undefined;
            Sha256.hash(token, &received, .{});
            Sha256.hash(secret, &expected, .{});
            return equal(Tag, expected, received);
        },
        .github, .github_app, .gitea, .bitbucket => {
            var expected: Tag = undefined;
            Hmac.create(&expected, body, secret);
            if (provider == .bitbucket)
                return matchesHex(expected, header(headers, "x-hub-signature"), "sha256=");
            if (provider == .gitea) {
                if (matchesHex(expected, header(headers, "x-gitea-signature"), "")) return true;
                if (matchesHex(expected, header(headers, "x-forgejo-signature"), "")) return true;
            }
            return matchesHex(expected, header(headers, "x-hub-signature-256"), "sha256=");
        },
    }
}

test "provider-specific headers and SHA-256 hex signatures over the unmodified body" {
    const t = std.testing;
    const body = "The quick brown fox jumps over the lazy dog";
    const digest = "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8";
    const cases = [_]struct { Provider, S, S }{
        .{ .github, "X-Hub-Signature-256", "sha256=" ++ digest },
        .{ .github_app, "x-hub-signature-256", "sha256=" ++ digest },
        .{ .bitbucket, "X-Hub-Signature", "sha256=" ++ digest },
        .{ .gitea, "X-Gitea-Signature", digest },
        .{ .gitea, "X-Forgejo-Signature", digest },
        .{ .gitea, "X-Hub-Signature-256", "sha256=" ++ digest },
    };
    for (cases) |case| {
        const headers = [_]http.Header{.{ .name = case[1], .value = case[2] }};
        try t.expect(verify(t.allocator, case[0], "key", &headers, body, 0));
        try t.expect(!verify(t.allocator, case[0], "key", &headers, body ++ "\n", 0));
        try t.expect(!verify(t.allocator, case[0], "wrong", &headers, body, 0));
        try t.expect(!verify(t.allocator, case[0], "", &headers, body, 0));
        try t.expect(!verify(t.allocator, case[0], "key", &.{}, body, 0));
    }
    for ([_]S{ "", digest, "sha1=" ++ digest, "sha256=zz", "sha256=" ++ digest ++ "0", "sha256=" ++ @as([64]u8, @splat('z')) }) |bad| {
        try t.expect(!verify(t.allocator, .github, "key", &.{.{ .name = "X-Hub-Signature-256", .value = bad }}, body, 0));
    }
    try t.expect(!verify(t.allocator, .bitbucket, "key", &.{.{ .name = "X-Hub-Signature-256", .value = "sha256=" ++ digest }}, body, 0));
}

test "GitLab never falls back to a token when a signing header is present" {
    const t = std.testing;
    const headers = [_]http.Header{
        .{ .name = "X-Gitlab-Token", .value = " token " },
        .{ .name = "webhook-signature", .value = "" },
    };
    try t.expect(verify(t.allocator, .gitlab, "token", headers[0..1], "{}", 0));
    try t.expect(!verify(t.allocator, .gitlab, "token", &headers, "{}", 0));
    try t.expect(!verify(t.allocator, .gitlab, "toke", headers[0..1], "{}", 0));
    try t.expect(!verify(t.allocator, .gitlab, "", headers[0..1], "{}", 0));
}

test "standard signatures bind id, timestamp and bytes with inclusive skew and rotating keys" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var digest: Tag = undefined;
    Hmac.create(&digest, "msg_1.1000.{}", "key");
    const tag = try http.base64(a, &digest);
    var headers = [_]http.Header{
        .{ .name = "webhook-id", .value = "msg_1" },
        .{ .name = "webhook-timestamp", .value = "1000" },
        .{ .name = "webhook-signature", .value = try j.fmt(a, "v2,bad v1,! v1,{s}", .{tag}) },
    };
    for ([_]Provider{ .generic, .gitlab }) |provider| {
        try t.expect(verify(a, provider, "key", &headers, "{}", 700));
        try t.expect(verify(a, provider, "whsec_a2V5", &headers, "{}", 1300));
        try t.expect(!verify(a, provider, "whsec_a2V5", &headers, "{}", 699));
        try t.expect(!verify(a, provider, "key", &headers, "{}", 1301));
        try t.expect(!verify(a, provider, "key", &headers, "{ }", 1000));
        try t.expect(!verify(a, provider, "key", headers[1..], "{}", 1000));
        for ([_]S{ "", "whsec_", "whsec_!", "other" }) |bad| {
            try t.expect(!verify(a, provider, bad, &headers, "{}", 1000));
        }
    }
    headers[0].value = "msg_2";
    try t.expect(!verify(a, .generic, "key", &headers, "{}", 1000));
    headers[0].value = "msg_1";
    for ([_]S{ "1001", "1_000", "bad", "", "-9223372036854775808", "9223372036854775808" }) |bad| {
        headers[1].value = bad;
        try t.expect(!verify(a, .generic, "key", &headers, "{}", 1000));
    }
}
