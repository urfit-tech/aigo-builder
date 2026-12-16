const std = @import("std");
const j = @import("../json.zig");
const http = @import("../http.zig");
const mem = std.mem;
const Io = std.Io;
const A = j.A;
const S = j.S;
const Bytes = std.ArrayList(u8);
const t = std.testing;
const max_log = 4 << 20;
const max_output = 4 << 10;

pub const Secret = struct { name: S, value: S };
pub const Failure = struct { summary: S, log: S };

const Redaction = struct { text: S, tail: S };

fn redact(a: A, secrets: []const Secret, bytes: S, more: bool) !Redaction {
    var out: Bytes = .empty;
    var rest = bytes;
    while (rest.len != 0) {
        var longest: ?Secret = null;
        for (secrets) |secret| {
            if (secret.value.len == 0) continue;
            if (more and secret.value.len > rest.len and mem.startsWith(u8, secret.value, rest)) break;
            if (mem.startsWith(u8, rest, secret.value) and (longest == null or secret.value.len > longest.?.value.len)) longest = secret;
        } else {
            if (longest) |secret| {
                try out.print(a, "[secret {s}]", .{secret.name});
                rest = rest[secret.value.len..];
            } else {
                try out.append(a, rest[0]);
                rest = rest[1..];
            }
            continue;
        }
        break;
    }
    const text = if (std.unicode.utf8ValidateSlice(out.items)) out.items else try j.fmt(a, "{f}", .{std.unicode.fmtUtf8(out.items)});
    return .{ .text = text, .tail = rest };
}

pub fn mask(a: A, secrets: []const Secret, text: S) !S {
    return (try redact(a, secrets, text, false)).text;
}

fn appendLine(a: A, list: *Bytes, line: S, max: usize) !void {
    if (list.items.len + line.len >= max) return;
    try list.appendSlice(a, line);
    try list.append(a, '\n');
}

const Step = struct {
    name: S = "",
    output: Bytes = .empty,
    pending: std.AutoHashMapUnmanaged(u8, Bytes) = .empty,
};

pub const Progress = struct {
    a: A,
    secrets: []const Secret,
    steps: std.StringHashMapUnmanaged(Step) = .empty,
    failed: ?struct { digest: S, message: S } = null,
    messages: Bytes = .empty,
    log: Bytes = .empty,

    fn step(self: *Progress, digest: S) !*Step {
        const result = try self.steps.getOrPut(self.a, digest);
        if (!result.found_existing) {
            result.key_ptr.* = try self.a.dupe(u8, digest);
            result.value_ptr.* = .{};
        }
        return result.value_ptr;
    }

    fn push(self: *Progress, vertex: *Step, text: S) !void {
        if (text.len == 0) return;
        try appendLine(self.a, &self.log, mem.trimEnd(u8, text, &std.ascii.whitespace), max_log);
        const out = &vertex.output;
        if (text.len >= max_output) out.clearRetainingCapacity();
        var cut = text.len -| max_output;
        while (cut < text.len and text[cut] & 0xc0 == 0x80) cut += 1;
        try out.appendSlice(self.a, text[cut..]);
        cut = out.items.len -| max_output;
        while (cut < out.items.len and out.items[cut] & 0xc0 == 0x80) cut += 1;
        if (cut != 0) try out.replaceRange(self.a, 0, cut, "");
    }

    fn line(self: *Progress, tmp: A, raw: S) !void {
        const status = j.parse(tmp, raw) catch j.V.null;
        if (status != .object) {
            const text = try mask(tmp, self.secrets, raw);
            try appendLine(self.a, &self.messages, text, max_output);
            try appendLine(self.a, &self.log, text, max_log);
            return;
        }
        for (j.items(j.get(status, "vertexes"))) |v| {
            const digest = j.str(v, "digest");
            const vertex = try self.step(digest);
            const name = j.str(v, "name");
            if (name.len != 0 and vertex.name.len == 0) {
                vertex.name = try mask(self.a, self.secrets, name);
                try appendLine(self.a, &self.log, try j.fmt(tmp, "#{s}", .{vertex.name}), max_log);
            }
            if (self.failed == null and j.get(v, "error") == .string) self.failed = .{
                .digest = try self.a.dupe(u8, digest),
                .message = try mask(self.a, self.secrets, j.str(v, "error")),
            };
        }
        for (j.items(j.get(status, "logs"))) |record| {
            const stream = std.math.cast(u8, j.int(j.get(record, "stream"), 0)) orelse continue;
            const data = http.unbase64(tmp, j.str(record, "data")) catch continue;
            const vertex = try self.step(j.str(record, "vertex"));
            const result = try vertex.pending.getOrPut(self.a, stream);
            const pending = result.value_ptr;
            if (!result.found_existing) pending.* = .empty;
            const joined = if (pending.items.len == 0) data else try mem.concat(tmp, u8, &.{ pending.items, data });
            const cleaned = try redact(tmp, self.secrets, joined, true);
            pending.clearRetainingCapacity();
            try pending.appendSlice(self.a, cleaned.tail);
            try self.push(vertex, cleaned.text);
        }
    }

    pub fn read(self: *Progress, io: Io, file: Io.File) anyerror!void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const buffer = try std.heap.page_allocator.alloc(u8, 8 << 20);
        defer std.heap.page_allocator.free(buffer);
        var reader = file.readerStreaming(io, buffer);
        while (try reader.interface.takeDelimiter('\n')) |raw| {
            _ = arena.reset(.retain_capacity);
            try self.line(arena.allocator(), mem.trimEnd(u8, raw, "\r"));
        }
    }

    pub fn failure(self: *Progress) !Failure {
        var it = self.steps.valueIterator();
        while (it.next()) |vertex| {
            var streams = vertex.pending.valueIterator();
            while (streams.next()) |bytes| if (bytes.items.len != 0) {
                try self.push(vertex, try mask(self.a, self.secrets, bytes.items));
                bytes.clearRetainingCapacity();
            };
        }
        const summary = if (self.failed) |failed| blk: {
            const vertex = self.steps.get(failed.digest).?;
            const suffix = if (vertex.output.items.len == 0) "" else try j.fmt(self.a, "last output:\n{s}", .{mem.trimEnd(u8, vertex.output.items, &std.ascii.whitespace)});
            break :blk try j.fmt(self.a, "failed step: {s}\nerror: {s}\n{s}", .{ if (vertex.name.len == 0) "(unnamed)" else vertex.name, failed.message, suffix });
        } else try j.fmt(self.a, "buildctl failed:\n{s}", .{mem.trimEnd(u8, self.messages.items, &std.ascii.whitespace)});
        return .{ .summary = summary, .log = self.log.items };
    }
};

test "redacts longest match across records without joining streams" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secrets = &[_]Secret{ .{ .name = "SHORT", .value = "alpha" }, .{ .name = "LONG", .value = "alpha-beta" }, .{ .name = "EMPTY", .value = "" } };
    var progress = Progress{ .a = a, .secrets = secrets };
    for ([_]S{ "401 for alpha-b", "warning\n", "eta\n", "next line\n" }, [_]u8{ 1, 2, 1, 1 }) |part, stream| {
        try progress.line(a, try j.encode(a, .{ .logs = .{.{ .vertex = "b", .stream = stream, .data = try http.base64(a, part) }} }));
    }
    try progress.line(a, try j.encode(a, .{ .vertexes = .{.{ .digest = "b", .name = "RUN alpha", .@"error" = "exit code: 1 alpha-beta" }} }));
    const failure = try progress.failure();
    try t.expectEqualStrings("failed step: RUN [secret SHORT]\nerror: exit code: 1 [secret LONG]\nlast output:\n401 for warning\n[secret LONG]\nnext line", failure.summary);
    try t.expect(mem.find(u8, failure.log, "alpha") == null);
    try t.expect(mem.find(u8, failure.log, "[secret LONG]") != null);
}

test "buildctl messages and bounded tail stay printable" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var progress = Progress{ .a = a, .secrets = &.{.{ .name = "TOKEN", .value = "hide" }} };
    try progress.line(a, "denied by policy: hide");
    try t.expectEqualStrings("buildctl failed:\ndenied by policy: [secret TOKEN]", (try progress.failure()).summary);
    const vertex = try progress.step("x");
    for (0..3000) |_| try progress.push(vertex, "é");
    try progress.push(vertex, "!");
    try t.expect(vertex.output.items.len <= max_output);
    try t.expect(std.unicode.utf8ValidateSlice(vertex.output.items));
}
