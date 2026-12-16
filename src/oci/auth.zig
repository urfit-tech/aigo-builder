const std = @import("std");
const j = @import("../json.zig");
const http = @import("../http.zig");
const A = j.A;
const S = j.S;
const mem = std.mem;

pub const Credentials = struct {
    basic: ?S = null,
    bearer: ?S = null,

    pub fn load(a: A, config: ?S, host: S) !Credentials {
        const root = try j.parse(a, config orelse return .{});
        if (root != .object) return error.InvalidDockerConfig;
        const auths = root.object.get("auths") orelse return .{};
        if (auths != .object) return error.InvalidDockerConfig;
        var match: ?S = null;
        var it = auths.object.iterator();
        while (it.next()) |field| {
            const key = field.key_ptr.*;
            const entry = field.value_ptr.*;
            if (entry != .object) return error.InvalidDockerConfig;
            for ([_]S{ "registrytoken", "auth", "username", "password" }) |name| {
                const value = j.get(entry, name);
                if (value != .null and value != .string) return error.InvalidDockerConfig;
            }
            const rest = mem.cutPrefix(u8, key, "https://") orelse mem.cutPrefix(u8, key, "http://") orelse key;
            const authority = mem.sliceTo(rest, '/');
            if (j.eq(host, authority) and (match == null or mem.lessThan(u8, key, match.?))) match = key;
        }
        const entry = j.get(auths, match orelse return .{});
        if (j.get(entry, "registrytoken") == .string)
            return .{ .bearer = try headerValue(a, "Bearer", j.str(entry, "registrytoken")) };
        if (j.get(entry, "auth") == .string)
            return .{ .basic = try headerValue(a, "Basic", j.str(entry, "auth")) };
        const user = j.get(entry, "username");
        const password = j.get(entry, "password");
        if (user != .string or password != .string) return .{};
        const encoded = try http.base64(a, try j.fmt(a, "{s}:{s}", .{ user.string, password.string }));
        return .{ .basic = try headerValue(a, "Basic", encoded) };
    }
};

fn headerValue(a: A, scheme: S, value: S) !S {
    if (value.len == 0) return error.InvalidCredentials;
    for (value) |c| if (c <= 0x20 or c >= 0x7f) return error.InvalidCredentials;
    return j.fmt(a, "{s} {s}", .{ scheme, value });
}

pub fn token(a: A, body: S) !S {
    const parsed = try j.parse(a, body);
    const primary = j.get(parsed, "token");
    const value = if (primary == .null) j.get(parsed, "access_token") else primary;
    if (value != .string) return error.NoToken;
    return headerValue(a, "Bearer", value.string);
}

pub const Challenge = struct {
    realm: S,
    service: ?S,

    pub fn parse(header: S) ?Challenge {
        const parts = mem.cutScalar(u8, mem.trim(u8, header, " \t"), ' ') orelse return null;
        if (!std.ascii.eqlIgnoreCase(parts[0], "bearer")) return null;
        var rest = mem.trimStart(u8, parts[1], " \t");
        var realm: ?S = null;
        var service: ?S = null;
        while (rest.len != 0) {
            const pair = mem.cutScalar(u8, rest, '=') orelse return null;
            const key = mem.trim(u8, pair[0], " \t");
            const tail = mem.trimStart(u8, pair[1], " \t");
            const val = if (mem.cutPrefix(u8, tail, "\"")) |quoted| blk: {
                const cut = mem.cutScalar(u8, quoted, '"') orelse return null;
                rest = mem.trimStart(u8, cut[1], " \t");
                if (rest.len > 0 and rest[0] != ',') return null;
                break :blk cut[0];
            } else blk: {
                const item = mem.sliceTo(tail, ',');
                rest = tail[item.len..];
                break :blk mem.trimEnd(u8, item, " \t");
            };
            if (std.ascii.eqlIgnoreCase(key, "realm")) {
                if (realm != null or val.len == 0) return null;
                realm = val;
            } else if (std.ascii.eqlIgnoreCase(key, "service")) {
                if (service != null) return null;
                service = val;
            }
            rest = mem.trimStart(u8, rest, ", \t");
        }
        return .{ .realm = realm orelse return null, .service = service };
    }

    pub fn url(self: Challenge, a: A, repository: S, push: bool) !S {
        const scope = try j.fmt(a, "repository:{s}:{s}", .{ repository, if (push) "pull,push" else "pull" });
        const service = if (self.service) |s| try j.fmt(a, "&service={s}", .{try http.escape(a, s)}) else "";
        return j.fmt(a, "{s}{s}scope={s}{s}", .{
            self.realm,                if (mem.findScalar(u8, self.realm, '?') == null) "?" else "&",
            try http.escape(a, scope), service,
        });
    }
};

test "registry credentials match exact authority and prefer bearer over basic" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config =
        \\{"auths":{
        \\ "https://registry.example/v1/":{"auth":"dTpw"},
        \\ "example:5000":{"username":"u","password":"p"},
        \\ "registry.test":{"registrytoken":"fixture","auth":"unused"}
        \\}}
    ;
    try t.expectEqualStrings("Basic dTpw", (try Credentials.load(a, config, "registry.example")).basic.?);
    try t.expectEqualStrings("Basic dTpw", (try Credentials.load(a, config, "example:5000")).basic.?);
    const bearer = try Credentials.load(a, config, "registry.test");
    try t.expectEqualStrings("Bearer fixture", bearer.bearer.?);
    try t.expect(bearer.basic == null);
    try t.expect((try Credentials.load(a, config, "example")).basic == null);
    try t.expectError(error.InvalidDockerConfig, Credentials.load(a, "{\"auths\":1}", "r"));
    try t.expectError(error.InvalidCredentials, Credentials.load(a,
        \\{"auths":{"r":{"registrytoken":"a\r\nX: b"}}}
    , "r"));
}

test "bearer scopes come from the request and support OAuth responses" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = Challenge.parse(
        \\Bearer realm="https://auth.test/token?a=1,b",service="test & co",scope="ignore"
    ).?;
    try t.expectEqualStrings("https://auth.test/token?a=1,b&scope=repository%3Ateam%2Fx%3Apull%2Cpush&service=test%20%26%20co", try c.url(a, "team/x", true));
    try t.expectEqualStrings("https://auth.test/token?scope=repository%3Ax%3Apull", try Challenge.parse("bearer realm=https://auth.test/token").?.url(a, "x", false));
    for ([_]S{ "Basic realm=x", "Bearer service=x", "Bearer realm=\"", "Bearer realm=x,realm=y" }) |invalid| try t.expect(Challenge.parse(invalid) == null);
    try t.expectEqualStrings("Bearer one", try token(a, "{\"token\":\"one\",\"access_token\":\"two\"}"));
    try t.expectEqualStrings("Bearer two", try token(a, "{\"access_token\":\"two\"}"));
    try t.expectError(error.NoToken, token(a, "{}"));
    try t.expectError(error.InvalidCredentials, token(a, "{\"token\":\"bad\\r\"}"));
}
