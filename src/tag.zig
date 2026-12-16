const std = @import("std");
const j = @import("json.zig");
const core = @import("core.zig");
const timing = @import("timing.zig");
const S = j.S;
const A = j.A;
const V = j.V;
const mem = std.mem;

pub const default_template = "{{.Branch}}-{{.UnixTime}}-{{.ShortSHA}}";
pub const max_length = 128;

pub const Inputs = struct {
    branch: S,
    sha: S,
    unix_time: i64,
    build_run: S,
};

fn character(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

pub fn valid(tag: S) bool {
    if (tag.len == 0 or tag.len > max_length or tag[0] == '.' or tag[0] == '-') return false;
    for (tag) |c| if (!character(c)) return false;
    return true;
}

fn sanitize(a: A, value: S) !S {
    var out: std.ArrayList(u8) = .empty;
    var iter = (try std.unicode.Utf8View.init(value)).iterator();
    while (iter.nextCodepointSlice()) |cp| {
        try out.append(a, if (character(cp[0])) cp[0] else '-');
    }
    return out.items;
}

pub fn render(a: A, template: S, in: Inputs) !S {
    var parts: std.ArrayList(?S) = .empty;
    var rest = template;
    var branch_count: usize = 0;
    while (mem.cut(u8, rest, "{{")) |start| {
        if (mem.find(u8, start[0], "}}") != null) return error.InvalidTagTemplate;
        if (start[0].len != 0) try parts.append(a, try sanitize(a, start[0]));
        const end = mem.cut(u8, start[1], "}}") orelse return error.InvalidTagTemplate;
        const field = mem.trim(u8, end[0], " \n\r\t");
        if (j.eq(field, ".Branch")) {
            try parts.append(a, null);
            branch_count += 1;
        } else if (j.eq(field, ".ShortSHA")) {
            try parts.append(a, in.sha[0..@min(in.sha.len, 7)]);
        } else if (j.eq(field, ".SHA")) {
            try parts.append(a, in.sha);
        } else if (j.eq(field, ".UnixTime")) {
            try parts.append(a, try j.fmt(a, "{d}", .{in.unix_time}));
        } else if (j.eq(field, ".BuildRun")) {
            try parts.append(a, try sanitize(a, in.build_run));
        } else {
            if (!mem.startsWith(u8, field, ".")) return error.InvalidTagTemplate;
            for (field[1..]) |c| if (!std.ascii.isAlphanumeric(c)) return error.InvalidTagTemplate;
            return error.UnknownTagField;
        }
        rest = end[1];
    }
    if (mem.find(u8, rest, "}}") != null) return error.InvalidTagTemplate;
    if (rest.len > 0) try parts.append(a, try sanitize(a, rest));

    var room: usize = max_length;
    for (parts.items) |part| if (part) |value| {
        if (value.len > room) return error.TagTooLong;
        room -= value.len;
    };
    if (branch_count > room and in.branch.len != 0) return error.TagTooLong;
    const budget = if (branch_count == 0) 0 else room / branch_count;
    const branch = try sanitize(a, in.branch);
    const shortened = mem.trimEnd(u8, branch[0..@min(budget, branch.len)], ".-");
    var result: std.ArrayList(u8) = .empty;
    for (parts.items) |part| try result.appendSlice(a, part orelse shortened);
    if (result.items.len > 0 and (result.items[0] == '-' or result.items[0] == '.')) try result.insert(a, 0, '_');
    if (!valid(result.items)) return error.TagTooLong;
    return result.items;
}

pub fn tags(a: A, build: V, run: V) ![]const S {
    const output = j.path(build, "spec.output");
    const git = j.path(build, "spec.source.git");
    const rev = j.text(j.path(run, "spec.revision"));
    const ref = j.text(j.path(run, "spec.ref"));
    const original = j.str(git, "ref");
    const template = j.get(output, "tagTemplate");
    const inputs = Inputs{
        .branch = if (git == .null) "archive" else core.shortRef(if (ref.len != 0) ref else if (original.len != 0) original else "HEAD"),
        .sha = mem.cutPrefix(u8, rev, "sha256:") orelse rev,
        .unix_time = timing.parse(j.text(j.path(run, "metadata.creationTimestamp"))) orelse 0,
        .build_run = j.text(j.path(run, "metadata.name")),
    };
    const extra = j.items(j.get(output, "extraTags"));
    const list = try a.alloc(S, extra.len + 1);
    list[0] = try render(a, if (template == .null) default_template else j.text(template), inputs);
    for (extra, 1..) |v, i| {
        if (!valid(j.text(v))) return error.InvalidTag;
        list[i] = j.text(v);
    }
    return list;
}

test "template retains the timestamp and commit when truncating branches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in: Inputs = .{ .branch = "feature/login", .sha = "3e1a9c2d4f0b5a6c7d8e9f0a1b2c3d4e5f6a7b8c", .unix_time = 1761058800, .build_run = "api-x7k2p" };
    try std.testing.expectEqualStrings("feature-login-1761058800-3e1a9c2", try render(a, default_template, in));
    try std.testing.expectEqualStrings("api-x7k2p_3e1a9c2", try render(a, "{{ .BuildRun }}_{{.ShortSHA}}", in));
    in.branch = "-.分支/v1-";
    try std.testing.expectEqualStrings("_-.---v1", try render(a, "{{.Branch}}", in));
    in.branch = &@as([300]u8, @splat('a'));
    const long = try render(a, default_template, in);
    try std.testing.expect(long.len == 128 and mem.endsWith(u8, long, "-1761058800-3e1a9c2"));
    try std.testing.expectError(error.UnknownTagField, render(a, "{{.Commit}}", in));
    try std.testing.expectError(error.InvalidTagTemplate, render(a, "{{if .Branch}}", in));
    try std.testing.expectError(error.InvalidTagTemplate, render(a, "oops}}", in));
    try std.testing.expect(!valid("a/b") and !valid("-a") and valid("_x"));
}

test "archive tags use digest hex, creation time and extra tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const build = try j.from(a, .{ .spec = .{ .source = .{ .type = "archive" }, .output = .{ .extraTags = .{ "stable", "latest" } } } });
    const run = try j.from(a, .{ .metadata = .{ .creationTimestamp = "1970-01-01T00:00:31Z" }, .spec = .{ .revision = "sha256:1111111111111111111111111111111111111111111111111111111111111111" } });
    const list = try tags(a, build, run);
    try std.testing.expectEqualStrings("archive-31-1111111", list[0]);
    try std.testing.expectEqualStrings("stable", list[1]);
    try std.testing.expectEqualStrings("latest", list[2]);
}
