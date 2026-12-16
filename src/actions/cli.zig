const std = @import("std");
const j = @import("../json.zig");
const S = j.S;

pub const Mode = enum { auto, dockerfile, railpack, agent };
pub const Auth = enum { github, docker };
pub const Stage = enum { plan, build, publish };

pub const Args = struct {
    stage: Stage,
    source: S = ".",
    manifest: ?S = null,
    mode: Mode = .auto,
    job_image: S = "",
    railpack_image: S = "",
    railpack_frontend: S = "",
    provider: S = "",
    model: S = "",
    review: bool = false,
    cache: bool = false,
    state: S = "",
    image: ?S = null,
    auth: ?Auth = null,
};

const Option = enum {
    source,
    manifest,
    mode,
    @"job-image",
    @"railpack-image",
    @"railpack-frontend",
    provider,
    model,
    review,
    cache,
    state,
    image,
    auth,

    fn allowed(option: Option, stage: Stage) bool {
        return switch (option) {
            .state => stage != .plan,
            .image, .auth => stage == .publish,
            else => stage == .plan,
        };
    }
};

pub const Command = union(enum) {
    run: Args,
    help: S,
};

fn isHelp(s: S) bool {
    return j.eq(s, "-h") or j.eq(s, "--help");
}

pub fn parse(argv: []const S) !Command {
    if (argv.len == 0) return error.ExpectedCommand;
    if (isHelp(argv[0]) or (j.eq(argv[0], "help") and argv.len == 1)) return .{ .help = usage.top };
    if (j.eq(argv[0], "help")) {
        if (argv.len != 2) return error.UnknownCommand;
        const stage = std.meta.stringToEnum(Stage, argv[1]) orelse return error.UnknownCommand;
        return .{ .help = help(stage, false) };
    }
    const stage = std.meta.stringToEnum(Stage, argv[0]) orelse return error.UnknownCommand;
    var out = Args{ .stage = stage };
    var seen = std.enums.EnumSet(Option).empty;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        if (isHelp(argv[i])) return .{ .help = help(stage, j.eq(argv[i], "-h")) };
        const arg = std.mem.cutPrefix(u8, argv[i], "--") orelse return error.UnexpectedArgument;
        const parts = std.mem.cutScalar(u8, arg, '=');
        const option = std.meta.stringToEnum(Option, if (parts) |p| p[0] else arg) orelse return error.UnknownOption;
        if (!option.allowed(stage)) return error.UnknownOption;
        if (seen.contains(option)) return error.DuplicateOption;
        seen.insert(option);
        if (option == .cache or option == .review) {
            if (parts != null) return error.UnexpectedArgument;
            if (option == .cache) out.cache = true else out.review = true;
            continue;
        }
        const value = if (parts) |p| p[1] else blk: {
            i += 1;
            if (i == argv.len or std.mem.startsWith(u8, argv[i], "-")) return error.MissingValue;
            break :blk argv[i];
        };
        switch (option) {
            .source => out.source = value,
            .manifest => out.manifest = value,
            .mode => out.mode = std.meta.stringToEnum(Mode, value) orelse return error.InvalidMode,
            .@"job-image" => out.job_image = value,
            .@"railpack-image" => out.railpack_image = value,
            .@"railpack-frontend" => out.railpack_frontend = value,
            .provider => out.provider = value,
            .model => out.model = value,
            .state => out.state = value,
            .image => out.image = value,
            .auth => out.auth = std.meta.stringToEnum(Auth, value) orelse return error.InvalidAuth,
            .cache, .review => unreachable,
        }
    }
    if (stage == .plan) {
        if (out.review and (seen.contains(.mode) or seen.contains(.manifest))) return error.ReviewConflict;
        if (out.job_image.len == 0 or out.railpack_image.len == 0 or out.railpack_frontend.len == 0)
            return error.MissingReleaseImages;
    } else if (out.state.len == 0) return error.MissingState;
    return .{ .run = out };
}

pub fn message(err: anyerror) S {
    return switch (err) {
        error.ExpectedCommand => "expected a command",
        error.UnknownCommand => "unknown command",
        error.DuplicateOption => "an option was specified more than once",
        error.InvalidMode => "--mode must be auto, dockerfile, railpack or agent",
        error.InvalidAuth => "--auth must be github or docker",
        error.ReviewConflict => "--review cannot be used with --mode or --manifest",
        error.MissingReleaseImages => "--job-image, --railpack-image and --railpack-frontend are required",
        error.MissingState => "--state is required",
        error.MissingValue => "missing option value",
        error.UnknownOption => "unknown option",
        else => "unexpected argument",
    };
}

const usage = @import("help.zig");

pub fn help(stage: ?Stage, short: bool) S {
    return switch (stage orelse return usage.top) {
        .plan => if (short) usage.plan_short else usage.plan,
        .build => usage.build,
        .publish => if (short) usage.publish_short else usage.publish,
    };
}

test "review cannot be selected by a mode or combined with a mode or manifest" {
    const base = [_]S{ "plan", "--job-image", "job", "--railpack-image", "railpack", "--railpack-frontend", "frontend" };
    const t = std.testing;
    try t.expect((try parse(&(base ++ .{"--review"}))).run.review);
    try t.expectEqual(Mode.agent, (try parse(&(base ++ .{ "--mode", "agent" }))).run.mode);
    try t.expectError(error.InvalidMode, parse(&(base ++ .{"--mode=review"})));
    try t.expectError(error.ReviewConflict, parse(&(base ++ .{ "--review", "--mode", "auto" })));
    try t.expectError(error.ReviewConflict, parse(&(base ++ .{ "--review", "--manifest=build.json" })));
    try t.expectError(error.DuplicateOption, parse(&(base ++ .{ "--cache", "--cache" })));
    try t.expectError(error.MissingReleaseImages, parse(&.{"plan"}));
    try t.expectError(error.MissingState, parse(&.{"build"}));
    try t.expectError(error.UnknownOption, parse(&.{ "build", "--auth", "docker" }));
    try t.expectError(error.InvalidAuth, parse(&.{ "publish", "--state=s", "--auth=anonymous" }));
    try t.expectEqual(Auth.docker, (try parse(&.{ "publish", "--state=s", "--auth=docker" })).run.auth.?);
}
