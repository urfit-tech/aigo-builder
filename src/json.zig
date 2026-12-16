const std = @import("std");

pub const V = std.json.Value;
pub const S = []const u8;
pub const A = std.mem.Allocator;

pub fn eq(left: S, right: S) bool {
    return std.mem.eql(u8, left, right);
}

pub fn get(value: V, key: S) V {
    if (value != .object) return .null;
    return value.object.get(key) orelse .null;
}

pub fn path(root: V, keys: S) V {
    var value = root;
    var names = std.mem.splitScalar(u8, keys, '.');
    while (names.next()) |key| value = get(value, key);
    return value;
}

pub fn text(value: V) S {
    return if (value == .string) value.string else "";
}

pub fn str(value: V, key: S) S {
    return text(get(value, key));
}

pub fn int(value: V, fallback: i64) i64 {
    return if (value == .integer) value.integer else fallback;
}

pub fn boolean(value: V) bool {
    return value == .bool and value.bool;
}

pub fn items(value: V) []const V {
    return if (value == .array) value.array.items else &.{};
}

pub fn parse(a: A, bytes: S) !V {
    return std.json.parseFromSliceLeaky(V, a, bytes, .{});
}

pub fn encode(a: A, value: anytype) !S {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

pub fn from(a: A, value: anytype) !V {
    if (@TypeOf(value) == V) return value;
    return parse(a, try encode(a, value));
}

pub fn obj() V {
    return .{ .object = .empty };
}

pub fn arr(a: A) V {
    return .{ .array = std.json.Array.init(a) };
}

pub fn string(value: S) V {
    return .{ .string = value };
}

pub fn put(a: A, object: *V, key: S, value: V) !void {
    if (object.* != .object) return error.ExpectedObject;
    try object.object.put(a, key, value);
}

pub fn set(a: A, object: *V, key: S, value: anytype) !void {
    try put(a, object, key, try from(a, value));
}

pub fn remove(object: *V, key: S) void {
    if (object.* == .object) _ = object.object.orderedRemove(key);
}

pub fn append(array: *V, value: V) !void {
    if (array.* != .array) return error.ExpectedArray;
    try array.array.append(value);
}

pub fn fmt(a: A, comptime format: S, args: anytype) !S {
    return std.fmt.allocPrint(a, format, args);
}

pub fn equal(left: V, right: V) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    switch (left) {
        .null => return true,
        .bool => |v| return v == right.bool,
        .integer => |v| return v == right.integer,
        .float => |v| return v == right.float,
        .string => |v| return eq(v, right.string),
        .number_string => |v| return eq(v, right.number_string),
        .array => |values| {
            if (values.items.len != right.array.items.len) return false;
            for (values.items, right.array.items) |l, r| if (!equal(l, r)) return false;
        },
        .object => |fields| {
            if (fields.count() != right.object.count()) return false;
            var it = fields.iterator();
            while (it.next()) |e| {
                const other = right.object.get(e.key_ptr.*) orelse return false;
                if (!equal(e.value_ptr.*, other)) return false;
            }
        },
    }
    return true;
}

test "wire objects compare by fields, lists compare by position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var job = try from(a, .{ .spec = .{ .retries = 0 }, .name = "app", .optional = @as(?S, null) });
    try std.testing.expect(equal(job, try parse(a, "{\"name\":\"app\",\"spec\":{\"retries\":0}}")));
    try std.testing.expectEqual(0, int(path(job, "spec.retries"), -1));
    var tags = arr(a);
    try append(&tags, string("current"));
    try put(a, &job, "tags", tags);
    try std.testing.expectEqualStrings("current", text(items(get(job, "tags"))[0]));
    try std.testing.expectError(error.DuplicateField, parse(a, "{\"v\":1,\"v\":2}"));
}
