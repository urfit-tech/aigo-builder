const std = @import("std");
const j = @import("json.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const testing = std.testing;

const timestamp = @import("timing.zig").parseNanos;
const Events = std.ArrayList(S);

const Scanner = std.json.Scanner;
const ParseError = std.json.ParseError(Scanner);

const Status = struct {
    vertexes: []const Vertex = &.{},
    logs: []const Entry = &.{},

    pub fn jsonParse(a: A, source: *Scanner, options: std.json.ParseOptions) ParseError!Status {
        return parseObject(Status, a, source, options);
    }
};

const Vertex = struct {
    digest: S,
    name: S = "",
    cached: bool = false,
    started: ?S = null,
    completed: ?S = null,
    @"error": ?S = null,

    pub fn jsonParse(a: A, source: *Scanner, options: std.json.ParseOptions) ParseError!Vertex {
        return parseObject(Vertex, a, source, options);
    }
};

const Entry = struct {
    vertex: S,
    data: S = "",
    stream: u8 = 0,

    pub fn jsonParse(a: A, source: *Scanner, options: std.json.ParseOptions) ParseError!Entry {
        return parseObject(Entry, a, source, options);
    }
};

// std.json normally accepts byte arrays for strings and quoted or integral floats for integers.
// Keep the wire types strict and reject duplicate keys even in ignored metadata.
fn parseObject(comptime T: type, a: A, source: *Scanner, options: std.json.ParseOptions) ParseError!T {
    if (try source.next() != .object_begin) return error.UnexpectedToken;
    const fields = @typeInfo(T).@"struct";
    var result: T = undefined;
    var seen: [fields.field_names.len]bool = @splat(false);
    var extra: std.StringHashMapUnmanaged(void) = .empty;
    while (true) {
        const key = switch (try source.nextAllocMax(a, .alloc_if_needed, options.max_value_len.?)) {
            inline .string, .allocated_string => |key| key,
            .object_end => break,
            else => return error.UnexpectedToken,
        };
        inline for (fields.field_names, fields.field_types, 0..) |name, Field, i| {
            if (j.eq(key, name)) {
                if (seen[i]) return error.DuplicateField;
                seen[i] = true;
                @field(result, name) = try parseField(Field, a, source, options);
                break;
            }
        } else {
            if ((try extra.getOrPut(a, key)).found_existing) return error.DuplicateField;
            _ = try std.json.innerParse(V, a, source, options);
        }
    }
    inline for (fields.field_names, fields.field_types, fields.field_attrs, 0..) |name, Field, attrs, i| {
        if (!seen[i]) @field(result, name) = attrs.defaultValue(Field) orelse return error.MissingField;
    }
    return result;
}

fn parseField(comptime T: type, a: A, source: *Scanner, options: std.json.ParseOptions) ParseError!T {
    if (T == S or T == ?S) {
        return switch (try source.nextAllocMax(a, .alloc_if_needed, options.max_value_len.?)) {
            inline .string, .allocated_string => |value| value,
            .null => if (T == ?S) null else error.UnexpectedToken,
            else => error.UnexpectedToken,
        };
    }
    if (T == u8) {
        const token = try source.next();
        if (token != .number or token.number[0] == '-') return error.UnexpectedToken;
        return std.fmt.parseInt(u8, token.number, 10);
    }
    return std.json.innerParse(T, a, source, options);
}

fn wholeSeconds(a: A, time: S) !S {
    const dot = std.mem.findScalar(u8, time, '.') orelse return try a.dupe(u8, time);
    const suffix = std.mem.trimStart(u8, time[dot + 1 ..], "0123456789");
    return j.fmt(a, "{s}{s}", .{ time[0..dot], suffix });
}

fn elapsed(start: ?i128, end: S) ?f64 {
    const first = start orelse return null;
    const last = timestamp(end) orelse return null;
    return @as(f64, @floatFromInt(last - first)) / std.time.ns_per_s;
}

fn lossy(a: A, bytes: S) !S {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const lead = bytes[i];
        const n = if (lead == 0xc0 or lead == 0xc1 or lead > 0xf4) 0 else std.unicode.utf8ByteSequenceLength(lead) catch 0;
        var used: usize = 1;
        while (used < n and i + used < bytes.len) : (used += 1) {
            const b = bytes[i + used];
            if (b & 0xc0 != 0x80) break;
            if (used == 1 and switch (lead) {
                0xe0 => b < 0xa0,
                0xed => b >= 0xa0,
                0xf0 => b < 0x90,
                0xf4 => b >= 0x90,
                else => false,
            }) break;
        }
        if (used == n) {
            try out.appendSlice(a, bytes[i..][0..used]);
        } else try out.appendSlice(a, "�");
        i += used;
    }
    return out.items;
}

fn logEvent(a: A, step: *const Step, stream: S, text: S) !S {
    // Reserve the fixed fields and up to 20 vertex digits. Escaped strings can grow the writer.
    var output = try std.Io.Writer.Allocating.initCapacity(a, step.name.len + text.len + 88);
    defer output.deinit();
    writeLogEvent(&output.writer, step, stream, text) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

fn writeLogEvent(writer: *std.Io.Writer, step: *const Step, stream: S, text: S) !void {
    try writer.print("{{\"event\":\"log\",\"vertex\":{d},\"name\":", .{step.number});
    try std.json.Stringify.encodeJsonString(step.name, .{}, writer);
    try writer.writeAll(",\"stream\":");
    try std.json.Stringify.encodeJsonString(stream, .{}, writer);
    try writer.writeAll(",\"text\":");
    try std.json.Stringify.encodeJsonString(text, .{}, writer);
    try writer.writeByte('}');
}

const Step = struct {
    number: usize,
    tracked: bool = false,
    name: S = "",
    start: ?i128 = null,
    start_time: ?S = null,
    completion_time: ?S = null,
    state: enum { running, succeeded, failed } = .running,
    cached: bool = false,
    message: ?S = null,

    fn wire(self: Step, a: A) !V {
        return j.from(a, .{
            .name = self.name,
            .state = @tagName(self.state),
            .cached = if (self.cached) @as(?bool, true) else null,
            .startTime = self.start_time,
            .completionTime = self.completion_time,
            .message = self.message,
        });
    }
};

pub const Log = struct {
    a: A,
    run: std.StringHashMapUnmanaged(*Step) = .empty,
    numbered: usize = 0,
    steps: std.ArrayList(*Step) = .empty,
    failed: ?*Step = null,
    last_error: ?S = null,

    pub fn init(a: A) Log {
        return .{ .a = a };
    }

    pub fn nextRun(self: *Log) void {
        self.run.clearRetainingCapacity();
    }

    fn lookup(self: *Log, digest: S) !*Step {
        const entry = try self.run.getOrPut(self.a, digest);
        if (!entry.found_existing) {
            entry.key_ptr.* = try self.a.dupe(u8, digest);
            self.numbered += 1;
            const step = try self.a.create(Step);
            step.* = .{ .number = self.numbered };
            entry.value_ptr.* = step;
        }
        return entry.value_ptr.*;
    }

    fn update(self: *Log, scratch: A, out: *Events, v: Vertex) !void {
        const step = try self.lookup(v.digest);
        if (step.state != .running) return;
        if (!step.tracked) {
            try self.steps.append(self.a, step);
            step.tracked = true;
        }
        if (v.name.len != 0 and !j.eq(step.name, v.name)) step.name = try self.a.dupe(u8, v.name);
        if (v.started) |started| {
            if (step.start == null) step.start = timestamp(started);
            if (step.start_time == null) {
                step.start_time = try wholeSeconds(self.a, started);
                try out.append(scratch, try j.encode(scratch, .{
                    .event = "started",
                    .vertex = step.number,
                    .name = step.name,
                    .time = started,
                }));
            }
        }
        const failure = v.@"error";
        step.cached = v.cached;
        if (failure == null and !step.cached and v.completed == null) return;
        if (v.completed) |completed| step.completion_time = try wholeSeconds(self.a, completed);
        step.state = if (failure != null) .failed else .succeeded;
        if (failure) |message| {
            if (self.failed == null) self.failed = step;
            if (message.len != 0) step.message = try self.a.dupe(u8, message);
            self.last_error = try j.fmt(self.a, "{s}: {s}", .{ step.name, message });
        }
        const cached = step.cached and failure == null;
        const event: S = if (failure != null) "error" else if (cached) "cached" else "done";
        try out.append(scratch, try j.encode(scratch, .{
            .event = event,
            .vertex = step.number,
            .name = step.name,
            .seconds = if (cached) null else elapsed(step.start, v.completed orelse ""),
            .message = failure,
        }));
    }

    fn output(self: *Log, scratch: A, out: *Events, entry: Entry) !void {
        const data = entry.data;
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(data) catch return;
        const bytes = try scratch.alloc(u8, size);
        decoder.decode(bytes, data) catch return;
        const step = try self.lookup(entry.vertex);
        const stream: S = if (entry.stream == 2) "stderr" else "stdout";
        var rest = try lossy(scratch, bytes);
        while (rest.len != 0) {
            const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            var text = rest[0..end];
            if (end < rest.len and std.mem.endsWith(u8, text, "\r")) text = text[0 .. text.len - 1];
            try out.append(scratch, try logEvent(scratch, step, stream, text));
            if (end == rest.len) break;
            rest = rest[end + 1 ..];
        }
    }

    pub fn line(self: *Log, bytes: S) ![]const S {
        return self.render(self.a, bytes);
    }

    /// Only the vertex state persists across lines. Callers may reset scratch after writing the events.
    pub fn render(self: *Log, scratch: A, bytes: S) ![]const S {
        var out: Events = .empty;
        const status = std.json.parseFromSliceLeaky(Status, scratch, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        if (status) |parsed| {
            for (parsed.vertexes) |vertex| try self.update(scratch, &out, vertex);
            for (parsed.logs) |entry| try self.output(scratch, &out, entry);
        } else {
            const text = try lossy(scratch, bytes);
            const prefix = "error: ";
            if (std.mem.startsWith(u8, text, prefix)) self.last_error = try self.a.dupe(u8, text[prefix.len..]);
            try out.append(scratch, try j.encode(scratch, .{ .event = "message", .text = text }));
        }
        return out.items;
    }

    pub fn finish(self: *Log, result: *V) !void {
        var steps = j.arr(self.a);
        var total: u32 = 0;
        var cached: u32 = 0;
        for (self.steps.items) |step| {
            if (step.state != .running) {
                total +|= 1;
                if (step.cached) cached +|= 1;
            }
            const wire = try step.wire(self.a);
            try j.append(&steps, wire);
            if (step == self.failed) try j.put(self.a, result, "failedStep", wire);
        }
        try j.set(self.a, result, "cache", .{ .total = total, .cached = cached });
        try j.put(self.a, result, "steps", steps);
    }
};

fn expectEvent(a: A, line: S, expected: anytype) !void {
    const actual = try j.parse(a, line);
    try testing.expect(j.equal(try j.from(a, expected), actual));
}

test "step names and failures outlive the per-line scratch arena" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    var log = Log.init(state.allocator());
    for ([_]S{
        \\{"vertexes":[{"digest":"abc","name":"compile","started":"2026-10-22T01:00:00.125Z"}]}
        ,
        \\{"logs":[{"vertex":"abc","data":"d2FybmluZwo="}]}
        ,
        \\{"vertexes":[{"digest":"abc","completed":"2026-10-22T01:00:01Z","error":"exit 2"}]}
        ,
    }) |line| {
        _ = try log.render(scratch.allocator(), try scratch.allocator().dupe(u8, line));
        _ = scratch.reset(.free_all);
    }
    var result = j.obj();
    try log.finish(&result);
    try testing.expectEqualStrings("compile", j.text(j.path(result, "failedStep.name")));
    try testing.expectEqualStrings("exit 2", j.text(j.path(result, "failedStep.message")));
    try testing.expectEqualStrings("2026-10-22T01:00:00Z", j.text(j.path(result, "failedStep.startTime")));
    try testing.expectEqualStrings("compile: exit 2", log.last_error.?);
}

test "rawjson tracks first failure and last error, suppresses duplicate completions and spans runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var log = Log.init(a);
    const first = try log.line(
        \\{"vertexes":[{"digest":"a","name":"load","started":"2026-10-22T00:00:00Z"},{"digest":"a","cached":true},{"digest":"b","name":"make","started":"2026-10-22T00:00:01.25Z"}]}
    );
    try testing.expectEqual(3, first.len);
    try expectEvent(a, first[0], .{ .event = "started", .vertex = 1, .name = "load", .time = "2026-10-22T00:00:00Z" });
    try expectEvent(a, first[1], .{ .event = "cached", .vertex = 1, .name = "load" });
    const logs = try log.line(
        \\{"logs":[{"vertex":"b","stream":1,"data":"Y2MgLW8gYXBwCg=="},{"vertex":"b","stream":2,"data":"d2FybmluZwo="}]}
    );
    try testing.expectEqual(2, logs.len);
    try expectEvent(a, logs[0], .{ .event = "log", .vertex = 2, .name = "make", .stream = "stdout", .text = "cc -o app" });
    try expectEvent(a, logs[1], .{ .event = "log", .vertex = 2, .name = "make", .stream = "stderr", .text = "warning" });
    const errors = try log.line(
        \\{"vertexes":[{"digest":"b","started":"2026-10-22T00:00:01Z","completed":"2026-10-22T01:00:03.5+01:00","error":"exit code: 2"},{"digest":"b","cached":true},{"digest":"c","name":"copy","error":"canceled"},{"digest":"d","name":"sleep"}]}
    );
    try testing.expectEqual(2, errors.len);
    try expectEvent(a, errors[0], .{ .event = "error", .vertex = 2, .name = "make", .seconds = 2.25, .message = "exit code: 2" });
    try expectEvent(a, errors[1], .{ .event = "error", .vertex = 3, .name = "copy", .message = "canceled" });
    try testing.expectEqualStrings("copy: canceled", log.last_error.?);
    const message = try log.line("error: failed to solve");
    try expectEvent(a, message[0], .{ .event = "message", .text = "error: failed to solve" });
    try testing.expectEqualStrings("failed to solve", log.last_error.?);
    log.nextRun();
    const second = try log.line(
        \\{"vertexes":[{"digest":"a","name":"load","started":"2026-10-22T01:00:00Z","completed":"2026-10-22T01:00:01Z"}]}
    );
    try testing.expectEqual(2, second.len);
    try expectEvent(a, second[1], .{ .event = "done", .vertex = 5, .name = "load", .seconds = 1.0 });
    var result = try j.from(a, .{ .result = "failed", .reason = "BuildFailed" });
    try log.finish(&result);
    const wire = @import("result.zig");
    const back = try wire.decode(a, try wire.encode(a, result));
    try testing.expectEqual(4, j.int(j.path(back, "cache.total"), 0));
    try testing.expectEqual(1, j.int(j.path(back, "cache.cached"), 0));
    const steps = j.items(j.get(back, "steps"));
    try testing.expectEqual(5, steps.len);
    try testing.expectEqualStrings("running", j.str(steps[3], "state"));
    try testing.expect(j.equal(steps[1], j.get(back, "failedStep")));
    try testing.expectEqualStrings("2026-10-22T00:00:01Z", j.str(steps[1], "startTime"));
    try testing.expectEqualStrings("2026-10-22T01:00:03+01:00", j.str(steps[1], "completionTime"));
}

test "log-only vertices receive numbers, invalid data is skipped, UTF-8 and CRLF are rendered" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var log = Log.init(a);
    const lines = try log.line(
        \\{"logs":[{"vertex":"x","data":"bad!"},{"vertex":"y","data":"b25lDQoK/3R3bwo="}]}
    );
    try testing.expectEqual(3, lines.len);
    for (lines, [_]S{ "one", "", "�two" }) |event, text| {
        try expectEvent(a, event, .{ .event = "log", .name = "", .vertex = 1, .stream = "stdout", .text = text });
    }
    try testing.expectEqualStrings("��x�", try lossy(a, "\xc0\x80x\xe2\x82"));
    const next = try log.line(
        \\{"vertexes":[{"digest":"z","name":"step","completed":"unknown"}]}
    );
    try expectEvent(a, next[0], .{ .event = "done", .name = "step", .vertex = 2 });
    var result = j.obj();
    try log.finish(&result);
    try testing.expectEqual(1, j.items(j.get(result, "steps")).len);
    try testing.expect(j.get(result, "failedStep") == .null);
}

test "malformed lines become messages without partial updates, status-only lines are silent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var log = Log.init(a);
    const invalid =
        \\{"vertexes":[{"digest":"a","cached":true}],"logs":[{"stream":256,"vertex":"a"}]}
    ;
    for ([_]S{ invalid, "not JSON", "[]", "{\"vertexes\":[{}]}" }) |text| {
        const lines = try log.line(text);
        try testing.expectEqual(1, lines.len);
        try expectEvent(a, lines[0], .{ .event = "message", .text = text });
    }
    try testing.expectEqual(0, (try log.line("{\"statuses\":[]}")).len);
    try testing.expectEqual(0, log.numbered);
}

test "reordered progress fields, escaped names and log bytes keep the wire format" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var log = Log.init(arena.allocator());
    const events = try log.line(
        \\{"logs":[{"data":"77yIIlwJAPCfmIUK","timestamp":"now","stream":255,"vertex":"x"}],
        \\ "vertexes":[{"started":null,"name":"\u96ea\"\\","digest":"\u0078","error":null,"completed":null}],
        \\ "metadata":[{"count":1}]}
    );
    try testing.expectEqual(1, events.len);
    try testing.expectEqualStrings(
        \\{"event":"log","vertex":1,"name":"雪\"\\","stream":"stdout","text":"（\"\\\t\u0000😅"}
    , events[0]);
}

test "strict fields and duplicate keys reject the entire progress update" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var log = Log.init(a);
    for ([_]S{
        \\{"vertexes":[{"digest":"a","name":[97]}]}
        ,
        \\{"vertexes":[{"digest":"a","started":[98]}]}
        ,
        \\{"logs":[{"vertex":"a","data":null}]}
        ,
        \\{"logs":[{"vertex":"a","stream":"2"}]}
        ,
        \\{"logs":[{"vertex":"a","stream":2.0}]}
        ,
        \\{"logs":[{"vertex":"a","stream":-0}]}
        ,
        \\{"logs":[{"vertex":"a","\u0076ertex":"b"}]}
        ,
        \\{"logs":[{"vertex":"a","extra":1,"extra":2}]}
        ,
        \\{"logs":[{"vertex":"a"}],"extra":{"x":1,"x":2}}
        ,
    }) |line| {
        const events = try log.line(line);
        try testing.expectEqual(1, events.len);
        try expectEvent(a, events[0], .{ .event = "message", .text = line });
    }
    try testing.expectEqual(0, log.numbered);
}
