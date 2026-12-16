const std = @import("std");
const j = @import("json.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const testing = std.testing;

const core = @import("core.zig");

pub const artifact_type: S = "application/vnd.aigo.plan.v1+tar";
pub const max_message_bytes = 4096;
const max_detail_bytes = 1024;
const max_steps = 20;
const max_step_text = 120;

pub fn savedTag(a: A, build_uid: S) !S {
    return j.fmt(a, "aigo-plan-{s}", .{build_uid});
}

fn oneOf(value: S, names: []const S) bool {
    for (names) |name| if (j.eq(value, name)) return true;
    return false;
}

fn unsigned(comptime T: type, value: V) !T {
    return switch (value) {
        .integer => |i| std.math.cast(T, i) orelse error.InvalidReport,
        .number_string => |s| std.fmt.parseInt(T, s, 10) catch error.InvalidReport,
        else => error.InvalidReport,
    };
}

fn strings(value: V) !void {
    if (value != .array) return error.InvalidReport;
    for (j.items(value)) |item| if (item != .string) return error.InvalidReport;
}

fn optionalStrings(a: A, out: *V, input: V, keys: []const S) !void {
    for (keys) |key| {
        const value = j.get(input, key);
        if (value == .null) continue;
        if (value != .string) return error.InvalidReport;
        try j.put(a, out, key, value);
    }
}

fn stepText(text: S, bounded: bool) !S {
    if (!bounded) return text;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    return it.peek(max_step_text);
}

fn step(a: A, input: V, bounded: bool) !V {
    var out = j.obj();
    if (j.get(input, "name") != .string or !oneOf(j.str(input, "state"), &.{ "running", "succeeded", "failed" })) return error.InvalidReport;
    try j.put(a, &out, "name", j.string(try stepText(j.str(input, "name"), bounded)));
    try j.put(a, &out, "state", j.get(input, "state"));
    if (input.object.get("cached")) |cached| {
        if (cached != .bool) return error.InvalidReport;
        if (cached.bool) try j.put(a, &out, "cached", cached);
    }
    try optionalStrings(a, &out, input, &.{ "startTime", "completionTime" });
    if (input.object.get("message")) |msg| {
        if (msg != .string) return error.InvalidReport;
        if (msg.string.len != 0) try j.put(a, &out, "message", j.string(try stepText(msg.string, bounded)));
    }
    return out;
}

fn truncate(text: S) S {
    if (text.len <= max_detail_bytes) return text;
    var end: usize = max_detail_bytes;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

fn normalize(a: A, input: V, bounded: bool) !V {
    var out = j.obj();
    if (!oneOf(j.str(input, "result"), &.{ "failed", "succeeded" })) return error.InvalidReport;
    try j.put(a, &out, "result", j.get(input, "result"));
    try optionalStrings(a, &out, input, &.{"reason"});
    if (j.get(out, "reason") != .null and !oneOf(j.str(out, "reason"), &.{ "SourceFailed", "PlanFailed", "BuildFailed" })) return error.InvalidReport;
    if (input.object.get("message")) |msg| {
        if (msg != .string) return error.InvalidReport;
        if (msg.string.len != 0) try j.put(a, &out, "message", j.string(if (bounded) truncate(msg.string) else msg.string));
    }
    try optionalStrings(a, &out, input, &.{ "digest", "planDigest", "planSource" });
    if (j.get(out, "planSource") != .null and !oneOf(j.str(out, "planSource"), &.{ "generated", "none" })) return error.InvalidReport;
    for ([_]S{ "tags", "baseImages", "exposedPorts" }, [_]usize{ std.math.maxInt(usize), 10, 32 }) |key, limit| {
        var list = input.object.get(key) orelse continue;
        try strings(list);
        if (bounded) list.array.items.len = @min(list.array.items.len, limit);
        if (list.array.items.len != 0) try j.put(a, &out, key, list);
    }
    if (input.object.get("phases")) |phases| {
        if (phases != .object) return error.InvalidReport;
        for (phases.object.values()) |v| switch (v) {
            .integer, .float => {},
            .number_string => |s| if (!std.math.isFinite(std.fmt.parseFloat(f64, s) catch return error.InvalidReport)) return error.InvalidReport,
            else => return error.InvalidReport,
        };
        if (phases.object.count() != 0) try j.put(a, &out, "phases", phases);
    }
    const cache = j.get(input, "cache");
    if (cache != .null) try j.set(a, &out, "cache", .{
        .total = try unsigned(u32, j.get(cache, "total")),
        .cached = try unsigned(u32, j.get(cache, "cached")),
    });
    var omitted: u32 = try unsigned(u32, input.object.get("omittedSteps") orelse .{ .integer = 0 });
    if (input.object.get("steps")) |steps| {
        if (steps != .array) return error.InvalidReport;
        const all = j.items(steps);
        const extra = if (bounded) all.len -| max_steps else 0;
        omitted +|= std.math.cast(u32, extra) orelse std.math.maxInt(u32);
        var list = j.arr(a);
        for (all[extra..]) |item| try j.append(&list, try step(a, item, bounded));
        if (j.items(list).len != 0) try j.put(a, &out, "steps", list);
    }
    if (omitted != 0) try j.put(a, &out, "omittedSteps", .{ .integer = omitted });
    const failed = j.get(input, "failedStep");
    if (failed != .null) try j.put(a, &out, "failedStep", try step(a, failed, bounded));
    return out;
}

pub fn decode(a: A, message: S) !V {
    if (message.len > max_message_bytes) return error.TooLong;
    const out = try normalize(a, try j.parse(a, message), false);
    if (j.eq(j.str(out, "result"), "succeeded")) {
        if (!core.isDigest(j.str(out, "digest"))) return error.Digest;
    } else if (j.get(out, "reason") == .null) return error.Reason;
    return out;
}

fn fits(a: A, out: V) !?S {
    var buf: [max_message_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    std.json.Stringify.value(out, .{}, &writer) catch return null;
    return try a.dupe(u8, writer.buffered());
}

fn shorten(out: *V, key: S, oldest: bool) bool {
    const list = out.object.getPtr(key) orelse return false;
    const items = j.items(list.*);
    if (items.len == 1) {
        j.remove(out, key);
    } else if (oldest) {
        _ = list.array.orderedRemove(0);
    } else {
        list.array.items.len -= 1;
    }
    return true;
}

pub fn encode(a: A, value: V) !S {
    var out = try normalize(a, value, true);
    while (true) {
        if (try fits(a, out)) |text| return text;
        if (shorten(&out, "steps", true)) {
            const omitted = j.int(j.get(out, "omittedSteps"), 0);
            try j.put(a, &out, "omittedSteps", .{ .integer = @min(omitted + 1, std.math.maxInt(u32)) });
            continue;
        }
        if (shorten(&out, "baseImages", false) or shorten(&out, "exposedPorts", false)) continue;
        if (j.items(j.get(out, "tags")).len > 1) {
            out.object.getPtr("tags").?.array.items.len = 1;
            continue;
        }
        if (out.object.orderedRemove("message")) continue;
        j.remove(&out, "phases");
        j.remove(&out, "tags");
        return try fits(a, out) orelse error.TooLong;
    }
}

fn planDetails(a: A, input: V) !V {
    const keys = [_]S{ "port", "language", "version", "versionSource", "buildVariables", "runtimeVariables", "notes" };
    if (input != .object) return error.InvalidReport;
    for (input.object.keys()) |key| if (!oneOf(key, &keys)) return error.UnknownField;
    var out = j.obj();
    const port = j.get(input, "port");
    if (port != .null) _ = try unsigned(u16, port);
    try j.put(a, &out, "port", port);
    for (keys[1..4]) |key| {
        const value = input.object.get(key) orelse j.string("");
        if (value != .string) return error.InvalidReport;
        try j.put(a, &out, key, value);
    }
    for (keys[4..]) |key| {
        const list = input.object.get(key) orelse j.arr(a);
        try strings(list);
        try j.put(a, &out, key, list);
    }
    return out;
}

fn info(a: A, input: V) !V {
    var out = j.obj();
    try optionalStrings(a, &out, input, &.{"source"});
    if (j.get(out, "source") != .null and !oneOf(j.str(out, "source"), &.{ "repository", "previous", "agent" })) return error.InvalidReport;
    const details = j.get(input, "details");
    if (details != .null) try j.put(a, &out, "details", try planDetails(a, details));
    try optionalStrings(a, &out, input, &.{ "reason", "detail" });
    if (j.get(out, "reason") != .null and !oneOf(j.str(out, "reason"), &.{
        "ModelKeyMissing",        "ModelFailed",         "NoAppFound",  "SeveralApps",       "NeedsBuildVariable",
        "NeedsPrivateDependency", "UnsupportedPlatform", "BudgetSpent", "BuildKeepsFailing",
    })) return error.InvalidReport;
    if (j.get(input, "modelCalled") != .bool) return error.InvalidReport;
    try j.put(a, &out, "modelCalled", j.get(input, "modelCalled"));
    for ([_]S{ "inputTokens", "outputTokens" }) |key| {
        const value = j.get(input, key);
        _ = try unsigned(u64, value);
        try j.put(a, &out, key, value);
    }
    return out;
}

pub fn decodeInfo(a: A, message: S) !V {
    if (message.len > max_message_bytes) return error.TooLong;
    return info(a, try j.parse(a, std.mem.trim(u8, message, &std.ascii.whitespace)));
}

fn printable(a: A, text: S) !S {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var buf: [max_detail_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    while (it.nextCodepointSlice()) |bytes| {
        const c = try std.unicode.utf8Decode(bytes);
        const control = (c < 32 and c != '\n' and c != '\t') or (c >= 127 and c <= 159);
        const part = if (control) " " else bytes;
        if (writer.end + part.len > buf.len) break;
        try writer.writeAll(part);
    }
    return a.dupe(u8, writer.buffered());
}

pub fn encodeInfo(a: A, value: V) !S {
    var out = try info(a, value);
    if (out.object.getPtr("detail")) |detail| detail.* = j.string(try printable(a, detail.string));
    if (try fits(a, out)) |text| return text;
    if (out.object.getPtr("details")) |details| {
        try j.put(a, details, "notes", j.arr(a));
        if (try fits(a, out)) |text| return text;
        try j.put(a, details, "buildVariables", j.arr(a));
        try j.put(a, details, "runtimeVariables", j.arr(a));
        if (try fits(a, out)) |text| return text;
        j.remove(&out, "details");
    }
    return try fits(a, out) orelse error.TooLong;
}

fn repeat(comptime str: S, comptime n: usize) S {
    return comptime blk: {
        @setEvalBranchQuota(20000);
        var bytes: [str.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(bytes[i * str.len ..][0..str.len], str);
        const out = bytes;
        break :blk &out;
    };
}

const digest = "sha256:" ++ repeat("0123456789abcdef", 4);

test "result round trip, consistent outcomes and exact byte limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const success = try j.from(a, .{ .result = "succeeded", .digest = digest, .planSource = "generated", .phases = .{ .build = 0.2 }, .cache = .{ .total = 2, .cached = 1 } });
    try testing.expect(j.equal(success, try decode(a, try encode(a, success))));
    try testing.expectError(error.Digest, decode(a, "{\"result\":\"succeeded\",\"digest\":\"sha256:abc\"}"));
    try testing.expectError(error.Reason, decode(a, "{\"result\":\"failed\"}"));
    try testing.expectError(error.InvalidReport, decode(a, "{\"result\":\"failed\",\"reason\":\"Timeout\"}"));
    try testing.expectError(error.InvalidReport, decode(a,
        \\{"result":"failed","reason":"SourceFailed","cache":{"total":-1,"cached":0}}
    ));
    try testing.expectError(error.InvalidReport, decode(a,
        \\{"result":"failed","reason":"BuildFailed","steps":[{"name":"x","state":"stopped"}]}
    ));
    const body = "{\"result\":\"failed\",\"reason\":\"PlanFailed\"}";
    const full = body ++ comptime repeat(" ", (4096 - body.len));
    _ = try decode(a, full);
    try testing.expectError(error.TooLong, decode(a, full ++ " "));
}

test "result caps lists and counts oldest omitted steps without modifying input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input = try j.from(a, .{ .result = "failed", .reason = "BuildFailed", .message = repeat("錯", 500), .omittedSteps = 2 });
    var steps = j.arr(a);
    var images = j.arr(a);
    for (0..40) |i| {
        try j.append(&images, j.string("x"));
        try j.append(&steps, try j.from(a, .{ .name = try j.fmt(a, "step {d}", .{i}), .state = "succeeded", .cached = false }));
    }
    try j.put(a, &input, "steps", steps);
    try j.put(a, &input, "baseImages", images);
    try j.put(a, &input, "exposedPorts", images);
    const back = try decode(a, try encode(a, input));
    try testing.expectEqual(1023, j.str(back, "message").len);
    try testing.expectEqual(10, j.items(j.get(back, "baseImages")).len);
    try testing.expectEqual(32, j.items(j.get(back, "exposedPorts")).len);
    try testing.expectEqual(22, j.int(j.get(back, "omittedSteps"), 0));
    try testing.expectEqualStrings("step 20", j.str(j.items(j.get(back, "steps"))[0], "name"));
    try testing.expectEqual(40, j.items(j.get(input, "steps")).len);
}

test "byte pressure preserves failure and newest steps, then drops other fields in order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const failed = try j.from(a, .{ .name = repeat("錯", 200), .message = repeat("模", 200), .state = "failed" });
    var value = try j.from(a, .{ .result = "failed", .reason = "BuildFailed", .failedStep = failed, .message = "oops", .cache = .{ .total = 30, .cached = 0 } });
    var steps = j.arr(a);
    for (0..30) |i| try j.append(&steps, try j.from(a, .{ .name = try j.fmt(a, "{d}", .{i}), .message = repeat("模", 200), .state = "succeeded" }));
    try j.put(a, &value, "steps", steps);
    const back = try decode(a, try encode(a, value));
    const kept = j.items(j.get(back, "steps"));
    try testing.expect(kept.len > 0 and kept.len < 20);
    try testing.expectEqualStrings("29", j.str(kept[kept.len - 1], "name"));
    try testing.expectEqual(@as(i64, @intCast(30 - kept.len)), j.int(j.get(back, "omittedSteps"), 0));
    try testing.expectEqualStrings(repeat("錯", 120), j.text(j.path(back, "failedStep.name")));
    try testing.expectEqualStrings(repeat("模", 120), j.text(j.path(back, "failedStep.message")));
    try j.set(a, &value, "tags", [_]S{ "first", repeat("t", 4096) });
    try j.set(a, &value, "baseImages", [_]S{"image"});
    try j.set(a, &value, "exposedPorts", [_]S{"80/tcp"});
    const smaller = try decode(a, try encode(a, value));
    try testing.expect(j.get(smaller, "steps") == .null and j.get(smaller, "baseImages") == .null and j.get(smaller, "exposedPorts") == .null);
    try testing.expectEqual(30, j.int(j.get(smaller, "omittedSteps"), 0));
    try testing.expectEqual(1, j.items(j.get(smaller, "tags")).len);
    try testing.expectEqualStrings("oops", j.str(smaller, "message"));
    try testing.expectEqual(30, j.int(j.path(smaller, "cache.total"), 0));
}

test "planner info normalizes details, sanitizes controls and sheds notes before variable names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input = try j.from(a, .{
        .source = "agent",
        .modelCalled = true,
        .inputTokens = 41000,
        .outputTokens = 2300,
        .details = .{ .port = 3000, .language = "node", .runtimeVariables = [_]S{"DATABASE_URL"}, .notes = [_]S{repeat("n", 5000)} },
        .detail = "\x01\r\n\t\u{85}" ++ comptime repeat("模", 1000),
    });
    const back = try decodeInfo(a, try encodeInfo(a, input));
    try testing.expectEqualStrings("  \n\t " ++ comptime repeat("模", 339), j.str(back, "detail"));
    try testing.expectEqual(0, j.items(j.path(back, "details.notes")).len);
    try testing.expectEqual(1, j.items(j.path(back, "details.runtimeVariables")).len);
    try testing.expectEqual(1, j.items(j.path(input, "details.notes")).len);
    try j.set(a, input.object.getPtr("details").?, "buildVariables", [_]S{repeat("v", 4096)});
    const reduced = try decodeInfo(a, try encodeInfo(a, input));
    try testing.expectEqual(0, j.items(j.path(reduced, "details.runtimeVariables")).len);
    try testing.expectEqualStrings("node", j.text(j.path(reduced, "details.language")));
    try j.put(a, input.object.getPtr("details").?, "version", j.string(repeat("v", 4096)));
    try testing.expect(j.get(try decodeInfo(a, try encodeInfo(a, input)), "details") == .null);
    try testing.expectError(error.TooLong, decodeInfo(a, repeat(" ", 4097)));
    try testing.expectError(error.UnknownField, decodeInfo(a,
        \\{"modelCalled":false,"inputTokens":0,"outputTokens":0,"details":{"unknown":1}}
    ));
    try testing.expectError(error.InvalidReport, decodeInfo(a,
        \\{"modelCalled":false,"inputTokens":0,"outputTokens":0,"details":{"port":65536}}
    ));
    try testing.expectError(error.InvalidReport, decodeInfo(a,
        \\{"reason":"BuildFailed","modelCalled":false,"inputTokens":0,"outputTokens":0}
    ));
    try testing.expectEqualStrings("aigo-plan-123", try savedTag(a, "123"));
}
