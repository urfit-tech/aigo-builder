const std = @import("std");
const j = @import("json.zig");
const core = @import("core.zig");
const http = @import("http.zig");
const kube = @import("kube.zig");
const refs = @import("git/refs.zig");
const ssh = @import("git/ssh.zig");
const S = j.S;
const A = j.A;
const V = j.V;

pub const Credentials = union(enum) {
    anonymous,
    basic: struct { username: S, password: S },
    ssh: ssh.Credentials,

    pub fn fromSecret(a: A, secret: V) !Credentials {
        if (!j.eq(kube.label(secret, core.group ++ "/git-credentials"), "true")) return error.CredentialsMissing;
        const kind = j.str(secret, "type");
        if (j.eq(kind, "kubernetes.io/basic-auth")) return .{ .basic = .{ .username = try field(a, secret, "username"), .password = try field(a, secret, "password") } };
        if (j.eq(kind, "kubernetes.io/ssh-auth")) return .{ .ssh = .{ .private_key = try field(a, secret, "ssh-privatekey"), .known_hosts = try field(a, secret, "known_hosts") } };
        return error.CredentialsInvalid;
    }

    fn field(a: A, secret: V, key: S) !S {
        const value = kube.data(a, secret, key) catch return error.CredentialsInvalid;
        if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return error.CredentialsInvalid;
        return value;
    }

    pub fn validate(self: Credentials, url: S) !void {
        if (std.mem.findAny(u8, url, "\x00\r\n") != null) return error.UnsupportedURL;
        const https = std.mem.startsWith(u8, url, "https://");
        const plain = std.mem.startsWith(u8, url, "http://");
        if (!https and !plain) {
            if (std.mem.cut(u8, url, "://")) |pair| {
                if (!j.eq(pair[0], "ssh") and !j.eq(pair[0], "git+ssh") and !j.eq(pair[0], "ssh+git")) return error.UnsupportedURL;
            }
            return switch (self) {
                .ssh => {},
                .basic => error.CredentialsInvalid,
                .anonymous => error.CredentialsMissing,
            };
        }
        if (self == .ssh or (self == .basic and !https)) return error.CredentialsInvalid;
    }
};

pub fn load(client: *const kube.Client, build: V) !Credentials {
    const ref = j.path(build, "spec.source.git.credentialsRef");
    if (ref == .null) return .anonymous;
    const secret = client.get(.secrets, kube.ns(build), j.str(ref, "name")) catch return error.CredentialsUnreadable;
    return Credentials.fromSecret(client.a, secret);
}

pub fn reason(err: anyerror) S {
    return switch (err) {
        error.RefNotFound, error.NoDefaultBranch => "RefNotFound",
        error.CredentialsMissing, error.CredentialsUnreadable, error.CredentialsInvalid, error.HostKeyMismatch, error.AuthFailed, error.UnsupportedURL => @errorName(err),
        error.UnsupportedScheme, error.IncompleteRepository, error.InvalidHost, error.InvalidUrl => "UnsupportedURL",
        else => "ResolveFailed",
    };
}

fn request(a: A, io: std.Io, url: S, credentials: Credentials, payload: ?S) !S {
    var headers: std.ArrayList(http.Header) = .empty;
    try headers.append(a, .{ .name = "Git-Protocol", .value = "version=2" });
    try headers.append(a, .{ .name = "User-Agent", .value = "git/aigo-builder-" ++ core.version });
    if (payload != null) try headers.append(a, .{ .name = "Content-Type", .value = "application/x-git-upload-pack-request" });
    if (credentials == .basic) {
        const basic = credentials.basic;
        const auth = try http.base64(a, try j.fmt(a, "{s}:{s}", .{ basic.username, basic.password }));
        try headers.append(a, .{ .name = "Authorization", .value = try j.fmt(a, "Basic {s}", .{auth}) });
    }
    const response = try http.request(a, io, url, .{ .headers = headers.items, .method = if (payload != null) .POST else .GET, .body = payload, .max_bytes = refs.max_response });
    return switch (response.status) {
        200 => response.body,
        401, 403, 404 => error.AuthFailed,
        else => error.GitHttpFailed,
    };
}

pub fn resolve(a: A, io: std.Io, url: S, ref: S, creds: Credentials) !refs.Resolved {
    _ = try core.repoKey(a, url);
    try creds.validate(url);
    const names = try refs.Candidates.init(a, ref);
    if (creds == .ssh) return ssh.resolve(a, io, url, names, creds.ssh);
    const base = std.mem.trimEnd(u8, url, "/");
    const advertisement = try request(a, io, try j.fmt(a, "{s}/info/refs?service=git-upload-pack", .{base}), creds, null);
    if (try refs.read(names, advertisement, true)) |resolved| return resolved;
    const body = try request(a, io, try j.fmt(a, "{s}/git-upload-pack", .{base}), creds, try names.request(a));
    return try refs.read(names, body, false) orelse error.BadPacket;
}

test "credential use requires opt-in and a matching transport" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var secret = try j.from(a, .{ .type = "kubernetes.io/basic-auth", .data = .{ .username = "dXNlcg==", .password = "a2V5" } });
    try std.testing.expectError(error.CredentialsMissing, Credentials.fromSecret(a, secret));
    try j.set(a, &secret, "metadata", .{ .labels = .{ .@"builder.aigo.dev/git-credentials" = "true" } });
    const creds = try Credentials.fromSecret(a, secret);
    try creds.validate("https://example.test/org/app");
    try std.testing.expectError(error.CredentialsInvalid, creds.validate("http://example.test/org/app"));
    try std.testing.expectError(error.CredentialsInvalid, creds.validate("git@host:path"));
    try std.testing.expectError(error.CredentialsMissing, Credentials.validate(.anonymous, "git@host:path"));
}

test {
    _ = refs;
    _ = ssh;
}
