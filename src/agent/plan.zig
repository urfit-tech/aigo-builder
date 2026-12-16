const std = @import("std");
const j = @import("../json.zig");
const S = j.S;
const A = j.A;
const Io = std.Io;

pub const Files = struct { dockerfile: S, ignore: S = "" };
pub const Source = enum { repository, previous, agent };
pub const Plan = struct { source: Source, files: Files, details: j.V = .null };
pub const Outcome = union(enum) {
    ready: Plan,
    stopped: Refusal,
};
pub const Refusal = struct {
    reason: S,
    detail: S,

    pub fn reject(self: *Refusal, reason: S, detail: S) error{ModelRefused} {
        self.* = .{ .reason = reason, .detail = detail };
        return error.ModelRefused;
    }

    pub fn failed(self: *Refusal, detail: S) error{ModelRefused} {
        return self.reject("ModelFailed", detail);
    }

    pub fn missing(self: *Refusal, detail: S) error{ModelRefused} {
        return self.reject("ModelKeyMissing", detail);
    }
};

pub fn now(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toSeconds();
}

pub const Budget = struct {
    pub const per_run = 1200;
    pub const max_failed = 4;
    const max_turns = 40;
    const max_tokens = 1_000_000;
    pub const max_prompt = 200 << 10;

    started: i64,
    turns: u32 = 0,
    failed_builds: u32 = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    prompt_bytes: usize = 0,

    pub fn remaining(self: Budget, io: Io) u32 {
        return @intCast(@max(0, per_run - (now(io) - self.started)));
    }

    pub fn exceeded(self: Budget, a: A, io: Io) !?Refusal {
        if (self.failed_builds >= max_failed) return .{ .reason = "BuildKeepsFailing", .detail = try j.fmt(a, "{d} trial builds failed", .{self.failed_builds}) };
        const detail = if (self.turns >= max_turns)
            "used all 40 model calls"
        else if (self.input_tokens >= max_tokens)
            try j.fmt(a, "used {d} input tokens", .{self.input_tokens})
        else if (self.prompt_bytes >= max_prompt)
            try j.fmt(a, "the conversation reached {d} bytes", .{self.prompt_bytes})
        else if (self.remaining(io) == 0)
            "ran for 1200 s"
        else
            return null;
        return .{ .reason = "BudgetSpent", .detail = detail };
    }
};

test "host checks each budget independently" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start = now(t.io);
    try t.expect(try (Budget{ .started = start }).exceeded(a, t.io) == null);
    for ([_]Budget{
        .{ .started = start, .turns = 40 },
        .{ .started = start, .input_tokens = 1_000_000 },
        .{ .started = start, .prompt_bytes = 200 << 10 },
        .{ .started = start - 1200 },
        .{ .started = start, .failed_builds = 4 },
    }, [_]S{ "model calls", "input tokens", "bytes", "ran for", "trial builds" }) |budget, text| {
        const stop = (try budget.exceeded(a, t.io)).?;
        try t.expect(std.mem.find(u8, stop.detail, text) != null);
        try t.expectEqualStrings(if (budget.failed_builds != 0) "BuildKeepsFailing" else "BudgetSpent", stop.reason);
    }
}
