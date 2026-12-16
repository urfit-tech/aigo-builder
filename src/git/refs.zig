const std = @import("std");
const core = @import("../core.zig");
const j = @import("../json.zig");
const A = j.A;
const S = j.S;
const mem = std.mem;

pub const max_response = 16 << 20;
pub const Resolved = struct { commit: S, name: S };

/// A short ref prefers a branch, even if an identically named tag is advertised first.
pub const Candidates = struct {
    first: S,
    second: ?S = null,

    pub fn init(a: A, ref: S) !Candidates {
        if (ref.len == 0 or mem.findAny(u8, ref, "\x00\r\n ") != null) return error.RefNotFound;
        if (j.eq(ref, "HEAD") or mem.startsWith(u8, ref, "refs/")) return .{ .first = ref };
        return .{ .first = try j.fmt(a, "refs/heads/{s}", .{ref}), .second = try j.fmt(a, "refs/tags/{s}", .{ref}) };
    }

    pub fn request(self: Candidates, a: A) !S {
        var buf: std.ArrayList(u8) = .empty;
        try packet(a, &buf, "command=ls-refs\n");
        try buf.appendSlice(a, "0001");
        try packet(a, &buf, "peel\n");
        try packet(a, &buf, "symrefs\n");
        try packet(a, &buf, try j.fmt(a, "ref-prefix {s}\n", .{self.first}));
        if (self.second) |tag| try packet(a, &buf, try j.fmt(a, "ref-prefix {s}\n", .{tag}));
        try buf.appendSlice(a, "0000");
        return buf.items;
    }
};

fn packet(a: A, buf: *std.ArrayList(u8), data: S) !void {
    if (data.len > 65531) return error.BadPacket;
    try buf.print(a, "{x:0>4}{s}", .{ data.len + 4, data });
}

const Match = struct {
    oid: ?S = null,
    peeled: ?S = null,
    target: ?S = null,
};

const Search = struct {
    names: Candidates,
    first: Match = .{},
    second: Match = .{},

    fn find(self: *Search, name: S) ?*Match {
        if (j.eq(name, self.names.first)) return &self.first;
        if (self.names.second) |tag| if (j.eq(name, tag)) return &self.second;
        return null;
    }

    fn result(self: Search) !Resolved {
        if (self.first.oid) |oid| return .{ .commit = self.first.peeled orelse oid, .name = self.first.target orelse self.names.first };
        if (self.second.oid) |oid| return .{ .commit = self.second.peeled orelse oid, .name = self.second.target orelse self.names.second.? };
        return if (j.eq(self.names.first, "HEAD")) error.NoDefaultBranch else error.RefNotFound;
    }

    fn add(self: *Search, oid: S, ref: S, attrs: S) !void {
        if (!core.isCommit(oid) or ref.len == 0) return error.BadGitRef;
        if (mem.cutSuffix(u8, ref, "^{}")) |tag| {
            if (self.find(tag)) |match| if (match.oid != null) {
                match.peeled = oid;
            };
            return;
        }
        const match = self.find(ref) orelse return;
        match.oid = oid;
        var fields = mem.tokenizeScalar(u8, attrs, ' ');
        while (fields.next()) |field| {
            if (mem.cutPrefix(u8, field, "peeled:")) |commit| {
                if (core.isCommit(commit)) match.peeled = commit;
            } else if (mem.cutPrefix(u8, field, "symref-target:")) |target| {
                match.target = target;
            } else if (mem.cutPrefix(u8, field, "symref=HEAD:")) |target| {
                if (j.eq(ref, "HEAD")) match.target = target;
            }
        }
    }
};

pub fn fromListing(names: Candidates, listing: S) !Resolved {
    var search = Search{ .names = names };
    var lines = mem.tokenizeScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        const key, const ref = mem.cutScalar(u8, line, '\t') orelse return error.BadGitRef;
        if (mem.cutPrefix(u8, key, "ref: ")) |target| {
            if (search.find(ref)) |match| match.target = target;
        } else try search.add(key, ref, "");
    }
    return search.result();
}

/// A null result advertises v2 and needs the ls-refs POST. v0 and v1 include the refs directly.
pub fn read(names: Candidates, body: S, advertisement: bool) !?Resolved {
    if (body.len > max_response) return error.ResponseTooLarge;
    var search = Search{ .names = names };
    var rest = body;
    var capabilities = false;
    var first = advertisement;
    while (rest.len != 0) {
        if (rest.len < 4) return error.BadPacket;
        for (rest[0..4]) |ch| if (!std.ascii.isHex(ch)) return error.BadPacket;
        const size = std.fmt.parseUnsigned(usize, rest[0..4], 16) catch return error.BadPacket;
        if (size < 3) {
            rest = rest[4..];
            continue;
        }
        if (size == 3 or size > rest.len) return error.BadPacket;
        const line = mem.trimEnd(u8, rest[4..size], "\n");
        rest = rest[size..];
        if (mem.startsWith(u8, line, "ERR ")) return error.GitRemoteError;
        if (first and mem.startsWith(u8, line, "# service=")) continue;
        if (first and j.eq(line, "version 2")) capabilities = true;
        if (first and j.eq(line, "version 1")) {
            first = false;
            continue;
        }
        first = false;
        if (capabilities) continue;
        const oid, const named = mem.cutScalar(u8, line, ' ') orelse return error.BadGitRef;
        const pos = mem.findAny(u8, named, "\x00 ") orelse named.len;
        try search.add(oid, named[0..pos], if (pos == named.len) "" else named[pos + 1 ..]);
    }
    if (capabilities) return null;
    return try search.result();
}

const first_sha = "0123456789abcdef0123456789abcdef01234567";
const second_sha = "123456789abcdef0123456789abcdef012345678";

test "smart HTTP v2 asks precisely for branch and tag and prefers branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try Candidates.init(a, "main");
    try std.testing.expect(try read(names, "000eversion 2\n0000", true) == null);
    try std.testing.expectEqualStrings("0014command=ls-refs\n00010009peel\n000csymrefs\n001fref-prefix refs/heads/main\n001eref-prefix refs/tags/main\n0000", try names.request(a));
    var buf: std.ArrayList(u8) = .empty;
    try packet(a, &buf, first_sha ++ " refs/tags/main peeled:" ++ second_sha ++ "\n");
    try packet(a, &buf, first_sha ++ " refs/heads/main\n");
    const found = (try read(names, buf.items, false)).?;
    try std.testing.expectEqualStrings("refs/heads/main", found.name);
    try std.testing.expectEqualStrings(first_sha, found.commit);
    try std.testing.expectEqualStrings(second_sha, (try read(try Candidates.init(a, "refs/tags/main"), buf.items, false)).?.commit);
}

test "advertisements and SSH listings resolve HEAD and peeled tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = try Candidates.init(a, "HEAD");
    const tag = try Candidates.init(a, "v1");
    var buf: std.ArrayList(u8) = .empty;
    try packet(a, &buf, "# service=git-upload-pack\n");
    try buf.appendSlice(a, "0000");
    try packet(a, &buf, first_sha ++ " HEAD\x00thin-pack symref=HEAD:refs/heads/trunk\n");
    try packet(a, &buf, first_sha ++ " refs/tags/v1\n");
    try packet(a, &buf, second_sha ++ " refs/tags/v1^{}\n");
    try std.testing.expectEqualStrings("refs/heads/trunk", (try read(head, buf.items, true)).?.name);
    try std.testing.expectEqualStrings(second_sha, (try read(tag, buf.items, true)).?.commit);
    const ls = "ref: refs/heads/trunk\tHEAD\n" ++ first_sha ++ "\tHEAD\n";
    try std.testing.expectEqualStrings("refs/heads/trunk", (try fromListing(head, ls)).name);
    try std.testing.expectError(error.RefNotFound, fromListing(tag, ls));
    try std.testing.expectError(error.NoDefaultBranch, read(head, "0000", true));
    for ([_]S{ "1", "0003", "fffg", "000aHi" }) |bad| try std.testing.expectError(error.BadPacket, read(head, bad, true));
    try std.testing.expectError(error.GitRemoteError, read(head, "0008ERR ", true));
}
