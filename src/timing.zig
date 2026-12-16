const std = @import("std");
const j = @import("json.zig");
const S = j.S;
const A = j.A;
const epoch = std.time.epoch;

pub fn now(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

pub fn timestamp(a: A, io: std.Io) !S {
    const instant = std.Io.Timestamp.now(io, .real);
    const base = try format(a, instant.toSeconds());
    const nanos: u32 = @intCast(@mod(instant.toNanoseconds(), std.time.ns_per_s));
    return j.fmt(a, "{s}.{d:0>9}Z", .{ base[0 .. base.len - 1], nanos });
}

fn digits(input: S) ?u64 {
    if (input.len == 0) return null;
    for (input) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseUnsigned(u64, input, 10) catch null;
}

/// Parses compound CLI intervals into nanoseconds without rounding fractional seconds.
pub fn duration(input: S) ?u64 {
    var rest = std.mem.trim(u8, input, " \t");
    if (rest.len == 0) return null;
    var total: u64 = 0;
    while (rest.len != 0) {
        var n: usize = 0;
        while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
        const whole = digits(rest[0..n]) orelse return null;
        rest = rest[n..];
        var frac: u64 = 0;
        var divisor: u64 = 1;
        if (std.mem.cutPrefix(u8, rest, ".")) |tail| {
            n = 0;
            while (n < tail.len and std.ascii.isDigit(tail[n])) n += 1;
            if (n == 0 or n > 9) return null;
            frac = digits(tail[0..n]) orelse return null;
            for (0..n) |_| divisor *= 10;
            rest = tail[n..];
        }
        rest = std.mem.trimStart(u8, rest, " \t");
        var unit_len: usize = 0;
        while (unit_len < rest.len and std.ascii.isAlphabetic(rest[unit_len])) unit_len += 1;
        const unit = rest[0..unit_len];
        const scale: u64 = if (j.eq(unit, "h") or j.eq(unit, "hour") or j.eq(unit, "hours")) std.time.ns_per_hour else if (j.eq(unit, "m") or j.eq(unit, "min") or j.eq(unit, "minutes") or j.eq(unit, "minute")) std.time.ns_per_min else if (j.eq(unit, "s") or j.eq(unit, "sec") or j.eq(unit, "second") or j.eq(unit, "seconds")) std.time.ns_per_s else if (j.eq(unit, "ms")) std.time.ns_per_ms else if (j.eq(unit, "us")) std.time.ns_per_us else if (j.eq(unit, "ns")) 1 else return null;
        const ns = @as(u128, whole) * scale + (@as(u128, frac) * scale) / divisor;
        total = std.math.add(u64, total, std.math.cast(u64, ns) orelse return null) catch return null;
        rest = std.mem.trimStart(u8, rest[unit_len..], " \t");
    }
    return total;
}

fn daysBefore(year: u16) i64 {
    const last: i64 = @as(i64, year) - 1;
    return 365 * last + @divFloor(last, 4) - @divFloor(last, 100) + @divFloor(last, 400);
}

/// Kubernetes timestamps may have a fractional part and an explicit UTC offset.
pub fn parse(value: S) ?i64 {
    return @intCast(@divFloor(parseNanos(value) orelse return null, std.time.ns_per_s));
}

pub fn parseNanos(value: S) ?i128 {
    if (value.len < 20 or value[4] != '-' or value[7] != '-' or (value[10] != 'T' and value[10] != 't' and value[10] != ' ') or value[13] != ':' or value[16] != ':') return null;
    const year: u16 = @intCast(digits(value[0..4]) orelse return null);
    const month = digits(value[5..7]) orelse return null;
    const day = digits(value[8..10]) orelse return null;
    const hour = digits(value[11..13]) orelse return null;
    const min = digits(value[14..16]) orelse return null;
    const sec = digits(value[17..19]) orelse return null;
    if (year == 0 or month == 0 or month > 12 or day == 0 or hour >= 24 or min >= 60 or sec > 60) return null;
    if (day > epoch.getDaysInMonth(year, @fromBackingInt(@as(u4, @intCast(month))))) return null;
    var days = daysBefore(year) - daysBefore(1970);
    for (1..@intCast(month)) |m| days += epoch.getDaysInMonth(year, @fromBackingInt(@as(u4, @intCast(m))));
    days += @intCast(day - 1);
    var rest = value[19..];
    var nanos: u64 = 0;
    if (rest[0] == '.') {
        var end: usize = 1;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        if (end == 1 or end > 10) return null;
        nanos = digits(rest[1..end]) orelse return null;
        for (end..10) |_| nanos *= 10;
        rest = rest[end..];
    }
    var offset: i64 = 0;
    if (!j.eq(rest, "Z") and !j.eq(rest, "z")) {
        if (rest.len != 6 or (rest[0] != '-' and rest[0] != '+') or rest[3] != ':') return null;
        const h = digits(rest[1..3]) orelse return null;
        const m = digits(rest[4..]) orelse return null;
        if (h >= 24 or m >= 60) return null;
        offset = @intCast(h * 3600 + m * 60);
        if (rest[0] == '-') offset = -offset;
    }
    const seconds = days * 86400 + @as(i64, @intCast(hour * 3600 + min * 60 + @min(sec, 59))) - offset;
    return @as(i128, seconds) * std.time.ns_per_s + nanos;
}

test "elapsed crosses leap day and time zones with nanosecond precision" {
    const start = parseNanos("2024-02-29T23:59:59.999999999-01:00").?;
    const end = parseNanos("2024-03-01T01:00:00Z").?;
    try std.testing.expectEqual(1, end - start);
    try std.testing.expect(parseNanos("2023-02-29T01:00:00Z") == null);
    try std.testing.expect(parseNanos("2023-02-28T00:00:00.123") == null);
    try std.testing.expectEqual(-1, parse("1969-12-31T23:59:59.999Z").?);
}

pub fn format(a: A, seconds: i64) !S {
    if (seconds < 0 or seconds > 253402300799) return error.TimestampOutOfRange;
    const instant = epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const date = instant.getEpochDay().calculateYearDay();
    const md = date.calculateMonthDay();
    const time = instant.getDaySeconds();
    return j.fmt(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        date.year, md.month.numeric(), md.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
}

test "RFC 3339 conversion validates calendar and offsets" {
    const t = std.testing;
    try t.expectEqual(0, parse("1970-01-01T00:00:00Z").?);
    try t.expectEqual(0, parse("1970-01-01T08:00:00.999+08:00").?);
    try t.expect(parse("2026-02-29T01:02:03Z") == null);
    try t.expect(parse("2024-02-29T01:02:03+2:00") == null);
    for ([_]S{ "2000-02-29T01:02:03Z", "2026-12-31T23:59:59Z", "1970-01-01T00:00:00Z" }) |v| {
        const encoded = try format(t.allocator, parse(v).?);
        defer t.allocator.free(encoded);
        try t.expectEqualStrings(v, encoded);
    }
}

test "compound and fractional durations require units and bounds" {
    try std.testing.expectEqual(90 * std.time.ns_per_s, duration("1m30s").?);
    try std.testing.expectEqual(5400 * std.time.ns_per_s, duration("1.5h").?);
    try std.testing.expectEqual(1230000, duration("1.23ms").?);
    try std.testing.expectEqual(0, duration("0s").?);
    for ([_]S{ "", "1", "-1m", "soon", "3.s", "3m1", "18446744073709551615h" }) |s| try std.testing.expect(duration(s) == null);
}
