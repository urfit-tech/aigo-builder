const std = @import("std");
const j = @import("../json.zig");
const result = @import("../result.zig");
const Runner = @import("runner.zig").Runner;
const S = j.S;
const A = j.A;
const Dir = std.Io.Dir;

pub const not_published = "a review proposes a Dockerfile and publishes nothing: " ++
    "commit the plan's `dockerfile` output into the build context, then build it";
const still_builds = "## Dockerfile review\n\nThe repository's Dockerfile still builds. Nothing to propose.\n";
const proposed = "## Proposed Dockerfile\n\n" ++
    "The repository's Dockerfile no longer builds, or it has none. The agent wrote and " ++
    "trial-built this one. Nothing was published: review it and commit it to the build context.\n";
const unreviewed = "## Dockerfile written by the agent\n\n" ++
    "> [!WARNING]\n> This run publishes an image built from an unreviewed Dockerfile. " ++
    "Use review mode to inspect the proposed Dockerfile in the job summary before publishing.\n";

fn planFile(r: *Runner, work: S, name: S) !?S {
    const plan = try Dir.cwd().openDir(r.io, try r.join(work, "workspace/plan"), .{ .follow_symlinks = false });
    defer plan.close(r.io);
    const content = r.readRegular(plan, name, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.ExpectedRegularFile => return r.fail("the agent's {s} is not a file", .{name}),
        else => return err,
    };
    if (!std.unicode.utf8ValidateSlice(content)) return error.InvalidUtf8;
    return content;
}

fn info(r: *Runner, work: S) !j.V {
    const bytes = try planFile(r, work, "info.json") orelse "";
    return result.decodeInfo(r.a, std.mem.trim(u8, bytes, &std.ascii.whitespace)) catch |err|
        return r.fail("cannot read the agent's info.json: {s}", .{@errorName(err)});
}

pub fn stopped(r: *Runner, work: S, original: anyerror) anyerror {
    const previous = r.failure;
    const details = info(r, work) catch {
        r.failure = previous;
        return original;
    };
    const reason = j.str(details, "reason");
    if (reason.len == 0) return original;
    return r.fail("the agent stopped ({s}): {s}", .{ reason, j.str(details, "detail") });
}

fn appendFile(a: A, text: *std.ArrayList(u8), name: S, content: S) !void {
    var longest: usize = 2;
    var run: usize = 0;
    for (content) |byte| {
        run = if (byte == '`') run + 1 else 0;
        longest = @max(longest, run);
    }
    try text.print(a, "\n### `{s}`\n\n", .{name});
    try text.appendNTimes(a, '`', longest + 1);
    if (j.eq(name, "Dockerfile")) try text.appendSlice(a, "dockerfile");
    try text.append(a, '\n');
    try text.appendSlice(a, content);
    if (!std.mem.endsWith(u8, content, "\n")) try text.append(a, '\n');
    try text.appendNTimes(a, '`', longest + 1);
    try text.append(a, '\n');
}

pub fn outputs(r: *Runner, work: S, builder: S, review: bool) !void {
    if (review and j.eq(j.str(try info(r, work), "source"), "repository")) {
        try r.summarize(still_builds);
        return r.output("review", "passed");
    }
    if (!j.eq(builder, "agent")) return;
    const out = try r.join(work, "proposal");
    try Dir.cwd().createDir(r.io, out, .fromMode(0o700));
    var summary: std.ArrayList(u8) = .empty;
    try summary.appendSlice(r.a, if (review) proposed else unreviewed);
    for ([_]S{ "Dockerfile", "Dockerfile.dockerignore" }, 0..) |name, index| {
        const content = try planFile(r, work, name) orelse {
            if (index == 0) return r.fail("the agent wrote no Dockerfile", .{});
            continue;
        };
        try r.write(try r.join(out, name), content);
        try appendFile(r.a, &summary, name, content);
    }
    try r.summarize(summary.items);
    try r.output("dockerfile", try r.join(out, "Dockerfile"));
    if (review) try r.output("review", "proposed");
}

test "each proposal file has a separate fence longer than every embedded backtick run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try appendFile(a, &text, "Dockerfile", "FROM node:24\nRUN echo ````\n# heading");
    try appendFile(a, &text, "Dockerfile.dockerignore", ".git\n");
    try std.testing.expectEqualStrings("\n### `Dockerfile`\n\n`````dockerfile\n" ++
        "FROM node:24\nRUN echo ````\n# heading\n`````\n" ++
        "\n### `Dockerfile.dockerignore`\n\n```\n.git\n```\n", text.items);
}
