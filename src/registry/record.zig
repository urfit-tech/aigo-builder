const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const kube = @import("../kube.zig");
const decide = @import("../decide.zig");
const timing = @import("../timing.zig");
const jwt = @import("jwt.zig");
const A = j.A;
const S = j.S;
const V = j.V;

const label = core.group ++ "/repositories";
pub const selector = label ++ "=true";

pub fn objectName(a: A, namespace: S, name: S) !S {
    const digest = try core.sha256(a, try j.fmt(a, "{s}/{s}", .{ namespace, name }));
    return j.fmt(a, core.manager ++ "-repositories-{s}", .{digest[7..27]});
}

fn validName(s: S) bool {
    if (s.len == 0 or !std.ascii.isAlphanumeric(s[0]) or !std.ascii.isAlphanumeric(s[s.len - 1])) return false;
    for (s) |c| switch (c) {
        'a'...'z', '0'...'9', '.', '-' => {},
        else => return false,
    };
    return true;
}

pub const Record = struct {
    namespace: S,
    name: S,
    repositories: std.ArrayList(S) = .empty,
    tokens_until: i64,

    pub fn parse(a: A, registry: S, cm: V) !Record {
        const data = j.get(cm, "data");
        for ([_]S{ "namespace", "name", "repositories", "tokensUntil" }) |key| {
            if (j.get(data, key) != .string) return error.MissingRecordField;
        }
        var result = Record{
            .namespace = j.str(data, "namespace"),
            .name = j.str(data, "name"),
            .tokens_until = timing.parse(j.str(data, "tokensUntil")) orelse return error.InvalidRecordExpiry,
        };
        if (!validName(result.namespace) or !validName(result.name) or
            !j.eq(kube.name(cm), try objectName(a, result.namespace, result.name)) or
            !j.eq(kube.label(cm, label), "true") or !j.eq(kube.label(cm, "app.kubernetes.io/managed-by"), core.manager))
            return error.ForeignRecord;
        const source, const image = try decide.repositories(a, registry, result.namespace, result.name);
        var lines = std.mem.tokenizeAny(u8, j.str(data, "repositories"), "\r\n");
        while (lines.next()) |repo| {
            if ((!j.eq(repo, source) and !j.eq(repo, image)) or !jwt.validRepository(repo)) return error.ForeignRecord;
            _ = try result.add(a, repo, result.tokens_until);
        }
        return result;
    }

    fn add(self: *Record, a: A, repo: S, until: i64) !bool {
        const extended = until > self.tokens_until;
        self.tokens_until = @max(self.tokens_until, until);
        for (self.repositories.items) |previous| if (j.eq(previous, repo)) return extended;
        var i: usize = 0;
        while (i < self.repositories.items.len and std.mem.lessThan(u8, self.repositories.items[i], repo)) i += 1;
        try self.repositories.insert(a, i, repo);
        return true;
    }

    fn asConfigMap(self: Record, a: A, version: ?S) !V {
        return j.from(a, .{
            .apiVersion = "v1",
            .kind = "ConfigMap",
            .metadata = .{
                .name = try objectName(a, self.namespace, self.name),
                .resourceVersion = version,
                .labels = .{
                    .@"builder.aigo.dev/repositories" = "true",
                    .@"app.kubernetes.io/managed-by" = core.manager,
                },
            },
            .data = .{
                .namespace = self.namespace,
                .name = self.name,
                .repositories = try std.mem.join(a, "\n", self.repositories.items),
                .tokensUntil = try timing.format(a, self.tokens_until),
            },
        });
    }
};

pub fn read(a: A, registry: S, cm: V, namespace: S, name: S) !Record {
    const record = try Record.parse(a, registry, cm);
    if (!j.eq(record.namespace, namespace) or !j.eq(record.name, name)) return error.ForeignRecord;
    return record;
}

/// An optimistic write conflict must propagate to the caller before it signs.
pub fn recordPush(client: *const kube.Client, system: S, registry: S, build: V, repo: S, until: i64) !void {
    const a = client.a;
    const namespace = kube.ns(build);
    const name = kube.name(build);
    if (!validName(namespace) or !validName(name) or !jwt.validRepository(repo)) return error.InvalidRepository;
    const source, const image = try decide.repositories(a, registry, namespace, name);
    if (!j.eq(repo, source) and !j.eq(repo, image)) return error.ForeignRepository;
    const cm = try client.get(.configmaps, system, try objectName(a, namespace, name));
    var record = if (cm == .null)
        Record{ .namespace = namespace, .name = name, .tokens_until = until }
    else
        try read(a, registry, cm, namespace, name);
    if (!try record.add(a, repo, until)) return;
    if (cm == .null) {
        _ = try client.create(.configmaps, system, try record.asConfigMap(a, null));
    } else {
        _ = try client.replace(.configmaps, system, try record.asConfigMap(a, kube.version(cm)));
    }
}

test "records preserve the longest expiry and sorted unique paths through a versioned round trip" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var record = Record{ .namespace = "team", .name = "api", .tokens_until = 100 };
    try t.expect(try record.add(a, "prefix/team/api/source", 200));
    try t.expect(try record.add(a, "prefix/team/api", 150));
    try t.expect(!try record.add(a, "prefix/team/api/source", 199));
    try t.expect(try record.add(a, "prefix/team/api", 250));
    const cm = try record.asConfigMap(a, "8");
    try t.expectEqualStrings("8", kube.version(cm));
    try t.expectEqualStrings("prefix/team/api\nprefix/team/api/source", j.text(j.path(cm, "data.repositories")));
    const decoded = try read(a, "host/prefix", cm, "team", "api");
    try t.expectEqual(250, decoded.tokens_until);
    try t.expectEqual(2, decoded.repositories.items.len);
    try t.expect(!decide.tokensExpired(decoded.tokens_until, 310));
    try t.expect(decide.tokensExpired(decoded.tokens_until, 311));
}

test "the hash, owner labels, identity and repositories all bind a record to its Build" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect(!j.eq(try objectName(a, "a-b", "c"), try objectName(a, "a", "b-c")));
    try t.expect((try objectName(a, "a", &@as([253]u8, @splat('a')))).len <= 63);
    var record = Record{ .namespace = "team", .name = "api", .tokens_until = 100 };
    _ = try record.add(a, "team/api", 100);
    const cm = try record.asConfigMap(a, null);
    try t.expectError(error.ForeignRecord, read(a, "host", cm, "other", "api"));
    var data = j.get(cm, "data");
    try j.put(a, &data, "repositories", j.string("team/api\nother/api"));
    try t.expectError(error.ForeignRecord, Record.parse(a, "host", cm));
    try j.put(a, &data, "repositories", j.string("other/api"));
    try j.put(a, &data, "namespace", j.string("other"));
    try t.expectError(error.ForeignRecord, Record.parse(a, "host", cm));
    try j.put(a, &data, "tokensUntil", j.string("bad"));
    try t.expectError(error.InvalidRecordExpiry, Record.parse(a, "host", cm));
    try t.expectError(error.MissingRecordField, Record.parse(a, "host", .null));
}
