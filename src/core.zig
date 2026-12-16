const std = @import("std");
const j = @import("json.zig");
const A = j.A;
const S = j.S;
const mem = std.mem;

pub const group = "builder.aigo.dev";
pub const api_version = group ++ "/v1alpha1";
pub const manager = "aigo-builder";
pub const version = "0.1.0";
pub const source_type = "application/vnd.aigo.source.v1+tar";
pub const plan_type = "application/vnd.aigo.plan.v1+tar";

pub fn isCommit(value: S) bool {
    return value.len == 40 and lowerHex(value);
}

pub fn isDigest(value: S) bool {
    return value.len == 71 and mem.startsWith(u8, value, "sha256:") and lowerHex(value[7..]);
}

fn lowerHex(value: S) bool {
    for (value) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

pub fn sha256(a: A, bytes: S) !S {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return j.fmt(a, "sha256:{s}", .{std.fmt.bytesToHex(digest, .lower)});
}

pub fn daemonName(a: A, namespace: S) !S {
    if (namespace.len <= 42) return j.fmt(a, "buildkitd-{s}", .{namespace});
    const hash = try sha256(a, namespace);
    return j.fmt(a, "buildkitd-{s}-{s}", .{ namespace[0..33], hash[7..15] });
}

pub fn daemonAddress(a: A, namespace: S, system: S) !S {
    const name = try daemonName(a, namespace);
    return j.fmt(a, "tcp://{s}-0.{s}.{s}.svc:1234", .{ name, name, system });
}

pub fn shortRef(ref: S) S {
    return mem.cutPrefix(u8, ref, "refs/heads/") orelse mem.cutPrefix(u8, ref, "refs/tags/") orelse ref;
}

/// Map HTTP, SSH and scp-style Git remotes to a common host/path for matching push events.
pub fn repoKey(a: A, remote: S) !S {
    const url = mem.trim(u8, remote, " \t\r\n");
    var authority: S = undefined;
    var path: S = undefined;
    var default_port: S = "22";
    if (mem.cut(u8, url, "://")) |parts| {
        const scheme = try std.ascii.allocLowerString(a, parts[0]);
        const address = mem.cutScalar(u8, parts[1], '/') orelse return error.IncompleteRepository;
        authority = address[0];
        path = address[1];
        default_port = if (j.eq(scheme, "https")) "443" else if (j.eq(scheme, "http")) "80" else if (j.eq(scheme, "git")) "9418" else if (j.eq(scheme, "ssh") or j.eq(scheme, "git+ssh") or j.eq(scheme, "ssh+git")) "22" else return error.UnsupportedScheme;
    } else {
        const parts = mem.cutScalar(u8, url, ':') orelse return error.UnsupportedScheme;
        if (mem.findScalar(u8, parts[0], '/') != null or mem.startsWith(u8, parts[1], ":")) return error.UnsupportedScheme;
        authority = parts[0];
        path = parts[1];
    }
    if (mem.cutScalarLast(u8, authority, '@')) |parts| authority = parts[1];
    var endpoint: S = try std.ascii.allocLowerString(a, authority);
    var host = endpoint;
    if (mem.cutScalarLast(u8, endpoint, ':')) |parts| {
        host = parts[0];
        if (j.eq(parts[1], default_port) or parts[1].len == 0) {
            endpoint = host;
        } else {
            for (parts[1]) |c| if (!std.ascii.isDigit(c)) return error.InvalidHost;
            if ((std.fmt.parseUnsigned(u16, parts[1], 10) catch return error.InvalidHost) == 0) return error.InvalidHost;
        }
    }
    if (host.len == 0) return error.IncompleteRepository;
    for (host) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-') return error.InvalidHost;
    if (mem.findAny(u8, path, "?#")) |i| path = path[0..i];
    path = mem.trim(u8, path, "/");
    path = mem.trimEnd(u8, mem.cutSuffix(u8, path, ".git") orelse path, "/");
    if (path.len == 0) return error.IncompleteRepository;
    if (j.eq(host, "github.com")) path = try std.ascii.allocLowerString(a, path);
    return j.fmt(a, "{s}/{s}", .{ endpoint, path });
}

test "commit and digest syntax and canonical SHA-256" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const digest = try sha256(arena.allocator(), "abc");
    try std.testing.expectEqualStrings("sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", digest);
    try std.testing.expect(isDigest(digest) and !isDigest("sha256:" ++ "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"));
    try std.testing.expect(isCommit("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") and !isCommit("000000000000000000000000000000000000000"));
}

test "daemon names keep collision-resistant suffix and fit pod label" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("tcp://buildkitd-team-a-0.buildkitd-team-a.builder-system.svc:1234", try daemonAddress(a, "team-a", "builder-system"));
    const left = try daemonName(a, "nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn" ++ "a");
    const right = try daemonName(a, "nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn" ++ "b");
    try std.testing.expect(left.len == 52 and !j.eq(left, right));
}

test "remote repository keys collapse transports and preserve non-default ports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{ "https://GitHub.com/Acme/api.git", "github.com:Acme/API", "https://github.com:443/acme/api/", "ssh://git@github.com:22/Acme/API.git", "git@github.com:Acme/API", "git://github.com/acme/api.git", "https://token@github.com/acme/api?view=1" }) |url| {
        try std.testing.expectEqualStrings("github.com/acme/api", try repoKey(a, url));
    }
    try std.testing.expectEqualStrings("git.example.com:2222/AcMe/App", try repoKey(a, "ssh://git@Git.Example.com:2222/AcMe/App.git"));
    for ([_]S{ "/tmp/local", "file:///local", "./app", "https:///acme/app", "https://github.com/", "ftp://example.test/app", "ext::helper", "fd::0" }) |bad| {
        if (repoKey(a, bad)) |_| return error.UnexpectedRepository else |_| {}
    }
}
