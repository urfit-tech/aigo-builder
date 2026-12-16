const std = @import("std");
const j = @import("json.zig");
const ImageExport = @This();

pub const gzip_env = "AIGO_IMAGE_GZIP_LEVEL";

gzip_level: ?u8 = null,

pub fn parse(value: ?j.S) !ImageExport {
    const text = value orelse return .{};
    if (text.len != 1 or !std.ascii.isDigit(text[0])) return error.InvalidImageGzipLevel;
    return .{ .gzip_level = text[0] - '0' };
}

pub fn fromEnv(env: *const std.process.Environ.Map) !ImageExport {
    return parse(env.get(gzip_env));
}

pub fn output(self: ImageExport, a: j.A, base: j.S) !j.S {
    const level = self.gzip_level orelse return base;
    return j.fmt(a, "{s},compression-level={d}", .{ base, level });
}

test "image export keeps the BuildKit default unless given one gzip digit" {
    const t = std.testing;
    const base = "type=oci,dest=-";
    try t.expectEqualStrings(base, try (try parse(null)).output(t.failing_allocator, base));
    for (0..10) |level| {
        const digit = [1]u8{'0' + @as(u8, @intCast(level))};
        const options = try parse(&digit);
        try t.expectEqual(level, options.gzip_level.?);
    }
    for ([_]j.S{ "", "-1", "+1", "10", "01", "a", "1 ", "1,push=false" }) |invalid| {
        try t.expectError(error.InvalidImageGzipLevel, parse(invalid));
    }
}
