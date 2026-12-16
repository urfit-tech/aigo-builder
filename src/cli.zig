const std = @import("std");
const j = @import("json.zig");
const S = j.S;
const A = j.A;

pub const Flag = struct {
    name: S,
    env: ?S = null,
    default: ?S = null,
    multiple: bool = false,
    switch_flag: bool = false,
};

pub const Options = struct {
    values: std.array_hash_map.String(std.ArrayList(S)) = .empty,
    pub fn parse(a: A, env: *const std.process.Environ.Map, args: []const S, allowed: []const Flag) !Options {
        var out = Options{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const raw = std.mem.cutPrefix(u8, args[i], "--") orelse return error.ExpectedOption;
            const pair = std.mem.cutScalar(u8, raw, '=');
            const key = if (pair) |kv| kv[0] else raw;
            const option = for (allowed) |f| {
                if (j.eq(f.name, key)) break f;
            } else {
                std.debug.print("unknown option --{s}\n", .{key});
                return error.UnknownOption;
            };
            const value: S = if (option.switch_flag) flag: {
                if (pair != null) return error.UnexpectedValue;
                break :flag "true";
            } else if (pair) |kv| kv[1] else arg: {
                i += 1;
                if (i == args.len or std.mem.startsWith(u8, args[i], "--")) return error.MissingValue;
                break :arg args[i];
            };
            const entry = try out.values.getOrPut(a, key);
            if (!entry.found_existing) entry.value_ptr.* = .empty else if (!option.multiple) return error.DuplicateArgument;
            try entry.value_ptr.append(a, value);
        }
        for (allowed) |f| {
            if (out.values.contains(f.name)) continue;
            const inherited = if (f.env) |key| env.get(key) else null;
            const value = inherited orelse f.default orelse continue;
            const list = try out.values.getOrPut(a, f.name);
            list.value_ptr.* = .empty;
            try list.value_ptr.append(a, value);
        }
        return out;
    }

    pub fn all(self: Options, key: S) []const S {
        return if (self.values.get(key)) |values| values.items else &.{};
    }
    pub fn optional(self: Options, key: S) ?S {
        const values = self.all(key);
        return if (values.len == 0) null else values[0];
    }
    pub fn valueOf(self: Options, key: S) S {
        return self.optional(key) orelse "";
    }
    pub fn required(self: Options, key: S) !S {
        const v = self.valueOf(key);
        if (v.len != 0) return v;
        std.debug.print("missing required option --{s}\n", .{key});
        return error.MissingArgument;
    }
    pub fn number(self: Options, key: S) !u32 {
        const v = try self.required(key);
        for (v) |c| if (!std.ascii.isDigit(c)) return error.InvalidNumber;
        return std.fmt.parseUnsigned(u32, v, 10) catch return error.InvalidNumber;
    }
    pub fn boolean(self: Options, key: S) !bool {
        const v = self.optional(key) orelse return false;
        if (j.eq(v, "true")) return true;
        if (j.eq(v, "false")) return false;
        return error.InvalidBoolean;
    }
    pub fn duration(self: Options, key: S) !u64 {
        const v = try self.required(key);
        return @import("timing.zig").duration(v) orelse {
            std.debug.print("--{s} requires a duration with units, such as 90s, 10m or 1h\n", .{key});
            return error.InvalidDuration;
        };
    }
    pub fn secretRef(self: Options, key: S) !S {
        const v = try self.required(key);
        const namespace, const name = std.mem.cutScalar(u8, v, '/') orelse return error.InvalidSecretReference;
        if (namespace.len == 0 or name.len == 0 or std.mem.findScalar(u8, name, '/') != null) return error.InvalidSecretReference;
        return v;
    }
};

pub fn help(io: std.Io, usage: S, flags: []const Flag) !void {
    var buf: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &file.interface;
    try out.print("{s}\n\nOptions\n", .{usage});
    for (flags) |flag| {
        try out.print("  --{s}", .{flag.name});
        if (!flag.switch_flag) try out.writeAll(" <value>");
        if (flag.multiple) try out.writeAll("...");
        if (flag.default) |default| try out.print("  [default {s}]", .{default});
        if (flag.env) |env| try out.print("  [env {s}]", .{env});
        try out.writeByte('\n');
    }
    try out.writeAll("  -h, --help\n");
    try out.flush();
}

pub fn wantsHelp(args: []const S) bool {
    for (args) |arg| if (j.eq(arg, "-h") or j.eq(arg, "--help")) return true;
    return false;
}

test "CLI repeats, flags and environment defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("POD_NAMESPACE", "builder-system");
    const flags = &[_]Flag{ .{ .name = "namespace", .env = "POD_NAMESPACE" }, .{ .name = "push", .switch_flag = true }, .{ .name = "repository", .multiple = true }, .{ .name = "ttl", .default = "15m" } };
    const opts = try Options.parse(a, &env, &.{ "--repository=one", "--repository", "two", "--push" }, flags);
    try std.testing.expectEqualStrings("builder-system", try opts.required("namespace"));
    try std.testing.expectEqualStrings("two", opts.all("repository")[1]);
    try std.testing.expect(try opts.boolean("push"));
    try std.testing.expectEqual(15 * std.time.ns_per_min, try opts.duration("ttl"));
    try std.testing.expectError(error.MissingValue, Options.parse(a, &env, &.{ "--ttl", "--push" }, flags));
    try std.testing.expectError(error.DuplicateArgument, Options.parse(a, &env, &.{ "--ttl=1m", "--ttl=1s" }, flags));
}
