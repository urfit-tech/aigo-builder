const std = @import("std");
const j = @import("../json.zig");
const timing = @import("../timing.zig");
const V = j.V;
const A = j.A;
const S = j.S;

pub const prefix = @import("../core.zig").group ++ "/";
pub const Refusal = struct { reason: S, message: S };

pub fn copy(a: A, value: V) !V {
    return if (value == .object) .{ .object = try value.object.clone(a) } else j.obj();
}

pub fn optional(a: A, object: *V, key: S, value: V) !void {
    if (value == .null) j.remove(object, key) else try j.put(a, object, key, value);
}

pub fn annotation(object: V, comptime key: S) V {
    return j.get(j.path(object, "metadata.annotations"), prefix ++ key);
}

pub fn field(object: V, path: S) S {
    return j.text(j.path(object, path));
}

pub fn generation(object: V) ?i64 {
    const value = j.path(object, "metadata.generation");
    return if (value == .integer) value.integer else null;
}

pub fn stamp(object: V, path: S) ?i64 {
    return timing.parse(field(object, path));
}

pub fn created(object: V) ?i64 {
    return stamp(object, "metadata.creationTimestamp");
}

pub fn order(time: ?i64) i64 {
    return time orelse std.math.minInt(i64);
}

pub fn elapsed(now: i64, since: i64) u64 {
    return @abs(now - since) *| std.time.ns_per_s;
}

pub fn cut(text: S, characters: usize) S {
    var count: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte & 0xc0 == 0x80) continue;
        if (count == characters) return text[0..index];
        count += 1;
    }
    return text;
}

pub fn isFinished(phase: S) bool {
    return j.eq(phase, "Succeeded") or j.eq(phase, "Failed") or j.eq(phase, "Cancelled");
}

pub fn finished(run: V) bool {
    return isFinished(field(run, "status.phase"));
}

pub fn setCondition(a: A, status: *V, kind: S, state: S, reason: S, message: S, now: i64, gen: ?i64) !void {
    if (status.* == .null) status.* = j.obj();
    var conditions = j.arr(a);
    var transition: ?S = null;
    for (j.items(j.get(status.*, "conditions"))) |c| {
        if (!j.eq(j.str(c, "type"), kind)) {
            try j.append(&conditions, c);
        } else if (transition == null and j.eq(j.str(c, "status"), state)) {
            transition = j.str(c, "lastTransitionTime");
        }
    }
    try j.append(&conditions, try j.from(a, .{
        .type = kind,
        .status = state,
        .reason = reason,
        .message = if (message.len > 0) message else @as(?S, null),
        .lastTransitionTime = transition orelse try timing.format(a, now),
        .observedGeneration = gen,
    }));
    try j.put(a, status, "conditions", conditions);
}

pub fn removeCondition(a: A, status: *V, kind: S) !void {
    var conditions = j.arr(a);
    for (j.items(j.get(status.*, "conditions"))) |c| {
        if (!j.eq(j.str(c, "type"), kind)) try j.append(&conditions, c);
    }
    try j.put(a, status, "conditions", conditions);
}
