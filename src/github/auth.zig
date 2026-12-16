const std = @import("std");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const core = @import("../core.zig");
const http = @import("../http.zig");
const Io = std.Io;
const mem = std.mem;
const A = j.A;
const S = j.S;
const V = j.V;

pub const default_api = "https://api.github.com";

pub fn webUri(value: S) ?std.Uri {
    for (value) |byte| if (byte <= ' ' or byte == 127 or byte == '\\') return null;
    const uri = std.Uri.parse(value) catch return null;
    if (uri.host == null or uri.user != null or uri.password != null) return null;
    if (!j.eq(uri.scheme, "https") and !j.eq(uri.scheme, "http")) return null;
    return uri;
}

fn authority(a: A, uri: std.Uri) !S {
    if (uri.port == 0) return error.InvalidServerUrl;
    const host = uri.host.?.percent_encoded;
    for (host) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-')
        return error.InvalidServerUrl;
    const lower = try std.ascii.allocLowerString(a, host);
    if (uri.port) |port| if (port != 443) return j.fmt(a, "{s}:{d}", .{ lower, port });
    return lower;
}

pub fn serverHost(a: A, url: S) !S {
    const uri = webUri(url) orelse return error.InvalidServerUrl;
    if (!j.eq(uri.scheme, "https") or uri.query != null or uri.fragment != null)
        return error.InvalidServerUrl;
    const endpoint = try authority(a, uri);
    return if (j.eq(endpoint, "api.github.com")) "github.com" else endpoint;
}

fn field(a: A, secret: V, key: S) !?S {
    const raw = kube.data(a, secret, key) catch |err| switch (err) {
        error.MissingKey => return null,
        else => return err,
    };
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidSecret;
    const value = mem.trim(u8, raw, &std.ascii.whitespace);
    return if (value.len != 0) value else null;
}

pub const App = struct {
    api_url: S,
    host: S,
    issuer: V,
    pem: S,

    pub fn read(a: A, secret: V) !App {
        const app_id = try field(a, secret, "app-id") orelse return error.MissingAppId;
        const issuer = if (try field(a, secret, "client-id")) |client_id|
            j.string(client_id)
        else blk: {
            for (app_id) |c| if (!std.ascii.isDigit(c)) return error.InvalidAppId;
            break :blk try j.from(a, try std.fmt.parseUnsigned(u64, app_id, 10));
        };
        const pem = try field(a, secret, "private-key") orelse return error.MissingPrivateKey;
        if (!mem.startsWith(u8, pem, "-----BEGIN RSA PRIVATE KEY-----") and
            !mem.startsWith(u8, pem, "-----BEGIN PRIVATE KEY-----")) return error.InvalidPem;
        const api = mem.trimEnd(u8, try field(a, secret, "api-url") orelse default_api, "/");
        return .{ .api_url = api, .host = try serverHost(a, api), .issuer = issuer, .pem = pem };
    }

    pub fn jwt(app: App, a: A, io: Io, now: i64) !S {
        const header = try base64url(a,
            \\{"alg":"RS256","typ":"JWT"}
        );
        const claims = try j.encode(a, .{
            .iat = try std.math.sub(i64, now, 60),
            .exp = try std.math.add(i64, now, 540),
            .iss = app.issuer,
        });
        const input = try j.fmt(a, "{s}.{s}", .{ header, try base64url(a, claims) });
        const signature = try sign(a, io, app.pem, input);
        return j.fmt(a, "{s}.{s}", .{ input, try base64url(a, signature) });
    }
};

pub const Repository = struct {
    key: S,
    owner: S,
    name: S,

    pub fn match(a: A, remote: S, host: S) !Repository {
        const uri = webUri(remote) orelse return error.UnsupportedURL;
        if (!j.eq(uri.scheme, "https") or !j.eq(try authority(a, uri), host)) return error.UnsupportedURL;
        const key = try core.repoKey(a, remote);
        var parts = mem.splitScalar(u8, key, '/');
        if (!j.eq(parts.next().?, host)) return error.UnsupportedURL;
        const owner = parts.next() orelse return error.UnsupportedURL;
        const name = parts.next() orelse return error.UnsupportedURL;
        if (parts.next() != null or !segment(owner) or !segment(name)) return error.UnsupportedURL;
        return .{ .key = key, .owner = owner, .name = name };
    }
};

pub fn segment(value: S) bool {
    if (value.len == 0 or j.eq(value, ".") or j.eq(value, "..")) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

fn base64url(a: A, bytes: S) !S {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    return encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

fn openssl(a: A, io: Io, dir: Io.Dir, argv: []const S) !S {
    const result = try std.process.run(a, io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .stdout_limit = .limited(16 << 10),
        .stderr_limit = .limited(16 << 10),
        .timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(10) }) },
    });
    if (result.term != .exited or result.term.exited != 0) return error.KeyRejected;
    return result.stdout;
}

fn sign(a: A, io: Io, pem: S, input: S) !S {
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const path = try j.fmt(a, "aigo-builder-jwt-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
    const tmp = try Io.Dir.openDirAbsolute(io, "/tmp", .{});
    defer tmp.close(io);
    try tmp.createDir(io, path, .fromMode(0o700));
    errdefer tmp.deleteTree(io, path) catch {};
    const dir = try tmp.openDir(io, path, .{ .follow_symlinks = false });
    defer dir.close(io);
    const flags = Io.Dir.CreateFileOptions{ .exclusive = true, .permissions = .fromMode(0o600) };
    try dir.writeFile(io, .{ .sub_path = "key.pem", .data = pem, .flags = flags });
    try dir.writeFile(io, .{ .sub_path = "input", .data = input, .flags = flags });
    const signature = try openssl(a, io, dir, &.{
        "openssl", "dgst",                   "-sha256", "-sign", "key.pem", "-passin", "pass:",
        "-sigopt", "rsa_padding_mode:pkcs1", "input",
    });
    try tmp.deleteTree(io, path);
    if (signature.len < 256 or signature.len > 1024) return error.KeyRejected;
    return signature;
}

const t = std.testing;

test "GitHub App server and repository match canonical HTTPS remotes only" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try serverHost(a, default_api);
    const repo = try Repository.match(a, "https://GitHub.com:443/Acme/API.git/", host);
    try t.expectEqualStrings("acme", repo.owner);
    try t.expectEqualStrings("api", repo.name);
    const enterprise = try serverHost(a, "https://GHE.example.org:8443/api/v3");
    try t.expectEqualStrings("ghe.example.org:8443", enterprise);
    const other = try Repository.match(a, "https://ghe.example.org:8443/Team/App.git", enterprise);
    try t.expectEqualStrings("Team/App", other.key[enterprise.len + 1 ..]);
    for ([_]S{
        "https://other.example?@github.com/a/b", "https://other.example#@github.com/a/b",
        "https://other.example/owner/name",      "https://github.com:8888/a/b",
        "https://github.com/a/b/c",              "https://github.com/a",
        "https://github.com/../name",            "https://github.com/a/%2e%2e",
        "https://user@github.com/a/b",           "http://github.com/a/b",
        "git@github.com:a/b",
    }) |remote| try t.expectError(error.UnsupportedURL, Repository.match(a, remote, host));
    for ([_]S{ "http://example.com/", "https:///api", "https://example.com?api", "https://a@b", "https://a#x" }) |bad|
        try t.expectError(error.InvalidServerUrl, serverHost(a, bad));
}

fn decode(a: A, value: S) !S {
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const out = try a.alloc(u8, try decoder.calcSizeForSlice(value));
    try decoder.decode(out, value);
    return out;
}

test "RS256 signatures verify with a disposable public key, issuer and lifetime match the manifest flow" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const pem = try openssl(a, t.io, tmp.dir, &.{
        "openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048",
    });
    const secret = try j.from(a, .{ .data = .{
        .@"app-id" = try http.base64(a, "42"),
        .@"client-id" = try http.base64(a, " client-id\n"),
        .@"private-key" = try http.base64(a, pem),
        .@"api-url" = try http.base64(a, "https://GHE.example.com/api/v3/"),
    } });
    const app = try App.read(a, secret);
    try t.expectEqualStrings("https://GHE.example.com/api/v3", app.api_url);
    const jwt = try app.jwt(a, t.io, 1000);
    const parts = mem.cutScalarLast(u8, jwt, '.').?;
    const input = mem.cutScalar(u8, parts[0], '.').?;
    try t.expectEqualStrings(
        \\{"alg":"RS256","typ":"JWT"}
    , try decode(a, input[0]));
    try t.expect(j.equal(try j.from(a, .{ .iat = 940, .exp = 1540, .iss = "client-id" }), try j.parse(a, try decode(a, input[1]))));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = parts[0] });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sig", .data = try decode(a, parts[1]) });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "key", .data = pem, .flags = .{ .permissions = .fromMode(0o600) } });
    _ = try openssl(a, t.io, tmp.dir, &.{ "openssl", "pkey", "-in", "key", "-pubout", "-out", "public.pem" });
    _ = try openssl(a, t.io, tmp.dir, &.{ "openssl", "dgst", "-sha256", "-verify", "public.pem", "-signature", "sig", "input" });
    const pkcs1 = try openssl(a, t.io, tmp.dir, &.{ "openssl", "rsa", "-in", "key", "-traditional" });
    const numeric = try App.read(a, try j.from(a, .{ .data = .{
        .@"app-id" = try http.base64(a, "42"),
        .@"private-key" = try http.base64(a, pkcs1),
    } }));
    try t.expectEqual(42, j.int(numeric.issuer, -1));
    _ = try numeric.jwt(a, t.io, 1000);
    const ec = try openssl(a, t.io, tmp.dir, &.{ "openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:prime256v1" });
    try t.expectError(error.KeyRejected, sign(a, t.io, ec, "input"));
    try t.expectError(error.KeyRejected, sign(a, t.io, "not a key", "input"));
}

test "Secret requires the app id, a numeric fallback issuer, and a PEM key" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.MissingAppId, App.read(a, .null));
    var data = j.obj();
    try j.put(a, &data, "app-id", j.string(try http.base64(a, "oops")));
    try t.expectError(error.InvalidAppId, App.read(a, try j.from(a, .{ .data = data })));
    try j.put(a, &data, "app-id", j.string(try http.base64(a, "42")));
    try t.expectError(error.MissingPrivateKey, App.read(a, try j.from(a, .{ .data = data })));
    try j.put(a, &data, "private-key", j.string(try http.base64(a, "bad key")));
    try t.expectError(error.InvalidPem, App.read(a, try j.from(a, .{ .data = data })));
    try j.put(a, &data, "private-key", j.string(try http.base64(a, "-----BEGIN PRIVATE KEY-----")));
    try j.put(a, &data, "api-url", j.string(try http.base64(a, "http://ghe.example/api/v3")));
    try t.expectError(error.InvalidServerUrl, App.read(a, try j.from(a, .{ .data = data })));
}
