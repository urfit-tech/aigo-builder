const std = @import("std");
const Provider = @import("delivery.zig").Provider;
const Io = std.Io;
const S = []const u8;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Bucket = struct {
    mutex: Io.Mutex = .init,
    tokens: f64,
    burst: f64,
    rate: f64,
    at: Io.Timestamp,

    pub fn init(rate: u32, burst: u32, now: Io.Timestamp) Bucket {
        return .{
            .tokens = @floatFromInt(burst),
            .burst = @floatFromInt(burst),
            .rate = @floatFromInt(rate),
            .at = now,
        };
    }

    pub fn admit(bucket: *Bucket, io: Io) bool {
        bucket.mutex.lockUncancelable(io);
        defer bucket.mutex.unlock(io);
        return bucket.take(.now(io, .awake));
    }

    fn take(bucket: *Bucket, now: Io.Timestamp) bool {
        const ns: f64 = @floatFromInt(@max(0, bucket.at.durationTo(now).toNanoseconds()));
        bucket.tokens = @min(bucket.burst, @mulAdd(f64, ns / std.time.ns_per_s, bucket.rate, bucket.tokens));
        bucket.at = now;
        if (bucket.tokens < 1) return false;
        bucket.tokens -= 1;
        return true;
    }
};

const capacity = 4096;
const Digest = [Sha256.digest_length]u8;

pub const Seen = struct {
    mutex: Io.Mutex = .init,
    order: []Digest,
    next: usize = 0,
    keys: std.AutoHashMapUnmanaged(Digest, void) = .empty,

    pub fn init(arena: std.mem.Allocator) !Seen {
        var seen = Seen{ .order = try arena.alloc(Digest, capacity) };
        try seen.keys.ensureTotalCapacity(arena, capacity);
        return seen;
    }

    // GitLab can assign one delivery id to multiple hooks. Keep a bounded
    // digest per verified Build, independent of the delivery arena's lifetime.
    pub fn fresh(seen: *Seen, io: Io, provider: Provider, id: S, namespace: S, name: S) bool {
        if (id.len == 0) return true;
        var hash = Sha256.init(.{});
        for ([_]S{ @tagName(provider), id, namespace, name }) |field| {
            hash.update(field);
            hash.update("\x00");
        }
        const digest = hash.finalResult();
        seen.mutex.lockUncancelable(io);
        defer seen.mutex.unlock(io);
        if (seen.keys.contains(digest)) return false;
        if (seen.keys.count() == capacity) _ = seen.keys.remove(seen.order[seen.next]);
        seen.order[seen.next] = digest;
        seen.next = (seen.next + 1) % capacity;
        seen.keys.putAssumeCapacityNoClobber(digest, {});
        return true;
    }
};

test "rate limit admits a burst then refills at fractional intervals" {
    const t = std.testing;
    var bucket = Bucket.init(2, 2, .zero);
    try t.expect(bucket.take(.zero));
    try t.expect(bucket.take(.zero));
    try t.expect(!bucket.take(.zero));
    try t.expect(!bucket.take(.fromNanoseconds(250_000_000)));
    try t.expect(bucket.take(.fromNanoseconds(500_000_000)));
    try t.expect(!bucket.take(.fromNanoseconds(500_000_000)));
}

test "verified ids expire oldest first, scoped by provider, namespace and build" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var seen = try Seen.init(arena.allocator());
    try t.expect(seen.fresh(t.io, .github, "id", "team", "api"));
    try t.expect(!seen.fresh(t.io, .github, "id", "team", "api"));
    try t.expect(seen.fresh(t.io, .github_app, "id", "team", "api"));
    try t.expect(seen.fresh(t.io, .github, "id", "other", "api"));
    try t.expect(seen.fresh(t.io, .github, "id", "team", "docs"));
    for (0..capacity - 3) |i| {
        var buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try t.expect(seen.fresh(t.io, .github, id, "team", "api"));
    }
    try t.expect(!seen.fresh(t.io, .github_app, "id", "team", "api"));
    try t.expect(seen.fresh(t.io, .github, "id", "team", "api"));
    try t.expectEqual(capacity, seen.keys.count());
}
