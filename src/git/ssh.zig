const std = @import("std");
const j = @import("../json.zig");
const refs = @import("refs.zig");
const mem = std.mem;
const S = j.S;
const A = j.A;
const Io = std.Io;

pub const Credentials = struct { private_key: S, known_hosts: S };

const Remote = struct {
    host: S,
    port: u16,
    user: S,

    fn parse(a: A, url: S) !Remote {
        var authority: S = undefined;
        var port: u16 = 22;
        if (mem.cut(u8, url, "://")) |parts| {
            if (!j.eq(parts[0], "ssh") and !j.eq(parts[0], "ssh+git") and !j.eq(parts[0], "git+ssh")) return error.UnsupportedURL;
            const pair = mem.cutScalar(u8, parts[1], '/') orelse return error.UnsupportedURL;
            if (mem.trim(u8, pair[1], "/").len == 0) return error.UnsupportedURL;
            authority = pair[0];
            if (mem.cutScalarLast(u8, authority, ':')) |with_port| {
                if (!mem.endsWith(u8, authority, "]")) {
                    port = if (with_port[1].len == 0) 22 else std.fmt.parseUnsigned(u16, with_port[1], 10) catch return error.UnsupportedURL;
                    authority = with_port[0];
                }
            }
        } else {
            const pair = mem.cutScalar(u8, url, ':') orelse return error.UnsupportedURL;
            if (mem.findScalar(u8, pair[0], '/') != null or mem.startsWith(u8, pair[1], ":") or pair[1].len == 0) return error.UnsupportedURL;
            authority = pair[0];
        }
        var user: S = "git";
        if (mem.cutScalarLast(u8, authority, '@')) |pair| {
            if (pair[0].len > 0) user = pair[0];
            authority = pair[1];
        }
        const host = try std.ascii.allocLowerString(a, mem.trim(u8, authority, "[]"));
        if (host.len == 0 or port == 0 or host[0] == '-' or user[0] == '-') return error.UnsupportedURL;
        for (host) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != ':') return error.UnsupportedURL;
        for (user) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') return error.UnsupportedURL;
        return .{ .host = host, .port = port, .user = user };
    }

    fn knownHosts(self: Remote, a: A, entries: S) !S {
        const qualified = try j.fmt(a, "[{s}]:{d}", .{ self.host, self.port });
        const name = if (self.port == 22) self.host else qualified;
        var found: std.ArrayList(u8) = .empty;
        var lines = mem.tokenizeScalar(u8, entries, '\n');
        outer: while (lines.next()) |line| {
            var fields = mem.tokenizeAny(u8, line, " \r\t");
            const patterns = fields.next() orelse continue;
            if (patterns[0] == '#' or patterns[0] == '@') continue;
            const algorithm = fields.next() orelse continue;
            const key = fields.next() orelse continue;
            var candidates = mem.tokenizeScalar(u8, patterns, ',');
            var matched = false;
            while (candidates.next()) |item| {
                const pattern = mem.cutPrefix(u8, item, "!") orelse item;
                if (std.ascii.eqlIgnoreCase(pattern, qualified) or std.ascii.eqlIgnoreCase(pattern, name)) {
                    if (item[0] == '!') continue :outer;
                    matched = true;
                }
            }
            if (matched) try found.print(a, "{s} {s} {s}\n", .{ name, algorithm, key });
        }
        if (found.items.len == 0) return error.HostKeyMismatch;
        return found.items;
    }
};

pub fn resolve(a: A, io: Io, url: S, names: refs.Candidates, creds: Credentials) !refs.Resolved {
    const remote = try Remote.parse(a, url);
    const entries = try remote.knownHosts(a, creds.known_hosts);
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const path = try j.fmt(a, "/tmp/aigo-builder-git-{s}", .{std.fmt.bytesToHex(random, .lower)});
    const cwd = Io.Dir.cwd();
    try cwd.createDir(io, path, .fromMode(0o700));
    defer cwd.deleteTree(io, path) catch |err| std.log.err("cannot remove Git workspace: {s}", .{@errorName(err)});
    const files = try cwd.openDir(io, path, .{ .follow_symlinks = false });
    defer files.close(io);
    for ([_]S{ "identity", "known_hosts" }, [_]S{ creds.private_key, entries }) |filename, contents| {
        try files.writeFile(io, .{ .sub_path = filename, .data = contents, .flags = .{ .permissions = .fromMode(0o600), .exclusive = true } });
    }
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", path);
    try env.put("PATH", "/usr/bin:/bin:/usr/local/bin");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_ALLOW_PROTOCOL", "ssh");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_SSH_VARIANT", "ssh");
    try env.put("GIT_SSH_COMMAND", try j.fmt(a, "ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null -o UserKnownHostsFile={s}/known_hosts -i {s}/identity -l {s}", .{ path, path, remote.user }));
    const args = [_]S{ "git", "ls-remote", "--symref", "--", url, names.first, try j.fmt(a, "{s}^{{}}", .{names.first}), names.second orelse "", try j.fmt(a, "{s}^{{}}", .{names.second orelse ""}) };
    const out = try std.process.run(a, io, .{
        .argv = args[0..if (names.second != null) @as(usize, 9) else 7],
        .environ_map = &env,
        .cwd = .{ .dir = files },
        .stdout_limit = .limited(refs.max_response),
        .stderr_limit = .limited(64 << 10),
        .timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(30) }) },
    });
    if (!out.term.success()) {
        if (mem.find(u8, out.stderr, "Host key verification failed") != null) return error.HostKeyMismatch;
        if (mem.find(u8, out.stderr, "Permission denied") != null) return error.AuthFailed;
        if (mem.find(u8, out.stderr, "Load key") != null) return error.CredentialsInvalid;
        return error.SshResolutionFailed;
    }
    return refs.fromListing(names, out.stdout);
}

test "SSH known hosts respect explicit login, port, aliases and negation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const remote = try Remote.parse(a, "ssh://deploy@Git.Example:2222/owner/repo.git");
    try std.testing.expectEqualStrings("deploy", remote.user);
    try std.testing.expectEqual(2222, remote.port);
    try std.testing.expectError(error.HostKeyMismatch, remote.knownHosts(a, "git.example ssh-ed25519 AA==\n"));
    const entries = "*.example ssh-ed25519 A\n[git.example]:2222,![git.example]:2222 ssh-ed25519 B\nhost,[Git.Example]:2222 ssh-ed25519 C\n";
    try std.testing.expectEqualStrings("[git.example]:2222 ssh-ed25519 C\n", try remote.knownHosts(a, entries));
    const scp = try Remote.parse(a, "git@host:path");
    try std.testing.expectEqualStrings("host ssh-ed25519 C\n", try scp.knownHosts(a, entries));
    try std.testing.expectError(error.UnsupportedURL, Remote.parse(a, "file:///tmp/root"));
}
