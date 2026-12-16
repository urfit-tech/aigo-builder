const std = @import("std");
const j = @import("../json.zig");
const Io = std.Io;
const A = j.A;
const S = j.S;

pub const Key = [32]u8;

const Entry = struct {
    key: Key = @splat(0),
    expires: i64 = 0,
    len: usize = 0,
    bytes: [1024]u8 = @splat(0),
};

/// Only controller tokens outlive a reconciliation arena. Collisions cause a fresh issuance.
var entries: [64]Entry = @splat(.{});
var mutex: Io.Mutex = .init;

fn slot(key: Key) *Entry {
    return &entries[key[0] % entries.len];
}

pub fn get(a: A, io: Io, key: Key, now: i64) !?S {
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const entry = slot(key);
    if (entry.len == 0 or !j.eq(&entry.key, &key)) return null;
    if (entry.expires <= now +| 300) {
        std.crypto.secureZero(u8, &entry.bytes);
        entry.len = 0;
        return null;
    }
    return try a.dupe(u8, entry.bytes[0..entry.len]);
}

pub fn put(io: Io, key: Key, value: S, expires: i64, now: i64) void {
    const entry = slot(key);
    if (value.len > entry.bytes.len or expires <= now +| 300) return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    std.crypto.secureZero(u8, &entry.bytes);
    entry.key = key;
    entry.len = value.len;
    entry.expires = @min(now +| 3600, expires);
    @memcpy(entry.bytes[0..value.len], value);
}

test "controller cache checks the entire identity, caps lifetime and refreshes five minutes early" {
    const t = std.testing;
    const key: Key = @splat(1);
    var other = key;
    other[31] = 2;
    put(t.io, key, "one", 10000, 0);
    try t.expect(try get(t.allocator, t.io, other, 0) == null);
    const value = (try get(t.allocator, t.io, key, 3299)).?;
    defer t.allocator.free(value);
    try t.expect(try get(t.allocator, t.io, key, 3300) == null);
    try t.expectEqualStrings("one", value);
    put(t.io, other, "two", 300, 0);
    try t.expect(try get(t.allocator, t.io, other, 0) == null);
}
