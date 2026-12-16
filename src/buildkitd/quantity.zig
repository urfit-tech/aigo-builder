const std = @import("std");
const A = std.mem.Allocator;
const S = []const u8;

const Unit = struct {
    suffix: S,
    nanos: u96,
};

const units = [_]Unit{
    .{ .suffix = "Ki", .nanos = 1_000_000_000 << 10 },
    .{ .suffix = "Mi", .nanos = 1_000_000_000 << 20 },
    .{ .suffix = "Gi", .nanos = 1_000_000_000 << 30 },
    .{ .suffix = "Ti", .nanos = 1_000_000_000 << 40 },
    .{ .suffix = "Pi", .nanos = 1_000_000_000 << 50 },
    .{ .suffix = "Ei", .nanos = 1_000_000_000 << 60 },
    .{ .suffix = "n", .nanos = 1 },
    .{ .suffix = "u", .nanos = 1_000 },
    .{ .suffix = "m", .nanos = 1_000_000 },
    .{ .suffix = "k", .nanos = 1_000_000_000_000 },
    .{ .suffix = "M", .nanos = 1_000_000_000_000_000 },
    .{ .suffix = "G", .nanos = 1_000_000_000_000_000_000 },
    .{ .suffix = "T", .nanos = 1_000_000_000_000_000_000_000 },
    .{ .suffix = "P", .nanos = 1_000_000_000_000_000_000_000_000 },
    .{ .suffix = "E", .nanos = 1_000_000_000_000_000_000_000_000_000 },
    .{ .suffix = "", .nanos = 1_000_000_000 },
};

const Quantity = struct {
    negative: bool,
    coefficient: u96,
    places: u8,
    unit: Unit,

    fn parse(input: S) ?Quantity {
        if (input.len == 0) return null;
        const unit = for (units) |unit| {
            if (std.mem.endsWith(u8, input, unit.suffix)) break unit;
        } else unreachable;
        const start: usize = @intFromBool(input[0] == '+' or input[0] == '-');
        const number = input[start .. input.len - unit.suffix.len];
        const end = std.mem.findAny(u8, number, "eE") orelse number.len;
        const exponent = if (end < number.len) blk: {
            const exp = number[end + 1 ..];
            if (std.mem.findScalar(u8, exp, '_') != null) return null;
            break :blk std.fmt.parseInt(i32, exp, 10) catch return null;
        } else 0;

        var coefficient: u96 = 0;
        var point: ?usize = null;
        for (number[0..end], 0..) |c, i| {
            if (c == '.' and point == null) {
                point = i;
                continue;
            }
            if (!std.ascii.isDigit(c)) return null;
            coefficient = std.math.mul(u96, coefficient, 10) catch return null;
            coefficient = std.math.add(u96, coefficient, c - '0') catch return null;
        }
        if (end == 0 or (end == 1 and point != null)) return null;
        const fraction = if (point) |i| end - i - 1 else 0;
        var places = @as(i64, @intCast(fraction)) - exponent;
        if (coefficient == 0) places = 0;
        while (places > 0 and coefficient % 10 == 0) : (places -= 1) coefficient /= 10;
        if (places < -28 or places > 28) return null;
        while (places < 0) : (places += 1) {
            coefficient = std.math.mul(u96, coefficient, 10) catch return null;
        }
        return .{
            .negative = input[0] == '-',
            .coefficient = coefficient,
            .places = @intCast(places),
            .unit = unit,
        };
    }

    // The common denominator is 10^28 nanos. Even the largest coefficient
    // times the Ei multiplier and 10^28 fits in 281 bits.
    fn comparable(self: Quantity) i288 {
        var value = @as(i288, self.coefficient) * self.unit.nanos;
        for (self.places..28) |_| value *= 10;
        return if (self.negative) -value else value;
    }
};

pub fn exceeds(first: S, second: S) bool {
    const left = Quantity.parse(first) orelse return false;
    const right = Quantity.parse(second) orelse return false;
    return left.comparable() > right.comparable();
}

pub fn times(a: A, quantity: S, count: u32) !S {
    const parsed = Quantity.parse(quantity) orelse return error.InvalidQuantity;
    if (parsed.negative or parsed.coefficient == 0 or count == 0) return error.InvalidQuantity;

    var product = @as(u128, parsed.coefficient) * count;
    var places = parsed.places;
    while (places > 0 and product % 10 == 0) : (places -= 1) product /= 10;
    if (product > std.math.maxInt(u96)) return error.InvalidQuantity;

    var buffer: [29]u8 = undefined;
    const digits = std.fmt.bufPrint(&buffer, "{d}", .{product}) catch unreachable;
    const suffix = parsed.unit.suffix;
    if (places == 0) return std.fmt.allocPrint(a, "{s}{s}", .{ digits, suffix });
    if (places >= digits.len) {
        const zeros: [28]u8 = @splat('0');
        return std.fmt.allocPrint(a, "0.{s}{s}{s}", .{ zeros[0 .. places - digits.len], digits, suffix });
    }
    const split = digits.len - places;
    return std.fmt.allocPrint(a, "{s}.{s}{s}", .{ digits[0..split], digits[split..], suffix });
}

test "multiply positive quantities without changing the unit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { S, u32, S }{
        .{ "1", 2, "2" },
        .{ "1.5Gi", 2, "3Gi" },
        .{ "250m", 3, "750m" },
        .{ "1e3", 2, "2000" },
        .{ "01.0250Ki", 2, "2.05Ki" },
        .{ "+.03", 3, "0.09" },
        .{ "1.2E-3", 4, "0.0048" },
        .{ "1e-28", 1, "0.0000000000000000000000000001" },
        .{ "0.3", 10, "3" },
        .{ "1m", std.math.maxInt(u32), "4294967295m" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[2], try times(a, case[0], case[1]));
    }
}

test "reject malformed, nonpositive and overflowing quantities" {
    const invalid = [_]S{
        "",   "0",     "0.0Gi", "-1",    "abc", "1Xi",         "1Gi ",         "m",                             "--2", "+",   ".",     "+.m",
        " 1", "1.2.3", "1_2",   "1e1_0", "1e+", "1e999999999", "1e-999999999", "79228162514264337593543950336", "nan", "inf", "1MiKi",
    };
    for (invalid) |bad| {
        try std.testing.expectError(error.InvalidQuantity, times(std.testing.allocator, bad, 2));
    }
    try std.testing.expectError(error.InvalidQuantity, times(std.testing.allocator, "1", 0));
    try std.testing.expectError(error.InvalidQuantity, times(std.testing.allocator, "4e28", 2));
}

test "compare decimal, binary, fractional and signed quantities exactly" {
    const expect = std.testing.expect;
    try expect(exceeds("250m", "0.249"));
    try expect(exceeds("1Gi", "1G"));
    try expect(exceeds("1Ei", "1E"));
    try expect(exceeds("79228162514264337593543950335Ei", "1e-28n"));
    try expect(exceeds("-1", "-1001m"));
    try expect(exceeds("9007199254740993", "9007199254740992"));
    try expect(!exceeds("1.5Gi", "1536Mi"));
    try expect(!exceeds("1Gi", "1073741824"));
    try expect(!exceeds("1e+3", "1k"));
    try expect(!exceeds("1000u", "1m"));
    try expect(!exceeds("bad", "1"));
    try expect(!exceeds("1", "m"));
}
