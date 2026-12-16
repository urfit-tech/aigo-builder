const std = @import("std");
const j = @import("../json.zig");
const timing = @import("../timing.zig");
const A = j.A;
const V = j.V;
const S = j.S;

pub const second = std.time.ns_per_s;
pub const digest = "sha256:" ++ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
pub const plan_digest = "sha256:" ++ "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";

pub fn run(a: A, namespace: S, name: S, at: i64, phase: ?S) !V {
    return j.from(a, .{
        .metadata = .{
            .name = name,
            .namespace = namespace,
            .creationTimestamp = try timing.format(a, at),
            .annotations = .{ .@"builder.aigo.dev/build-generation" = "1" },
        },
        .spec = .{ .revision = name },
        .status = .{ .phase = phase },
    });
}

pub fn condition(status: V, kind: S) V {
    for (j.items(j.get(status, "conditions"))) |entry| {
        if (j.eq(j.str(entry, "type"), kind)) return entry;
    }
    return .null;
}

pub fn has(text: S, substring: S) bool {
    return std.mem.find(u8, text, substring) != null;
}
