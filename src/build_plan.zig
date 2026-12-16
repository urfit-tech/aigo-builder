const std = @import("std");
const j = @import("json.zig");
const ImageExport = @import("image_export.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const testing = std.testing;

fn fields(value: V, allowed: []const S) !void {
    if (value != .object) return error.InvalidBuildPlan;
    for (value.object.keys()) |key| {
        for (allowed) |name| {
            if (j.eq(key, name)) break;
        } else return error.UnknownField;
    }
}

fn strings(value: V) !void {
    if (value != .array) return error.InvalidBuildPlan;
    for (j.items(value)) |item| if (item != .string) return error.InvalidBuildPlan;
}

fn checkBuild(build: V) !void {
    try fields(build, &.{ "command", "metadataFile", "output" });
    try strings(j.get(build, "command"));
    if (j.get(build, "metadataFile") != .string) return error.InvalidBuildPlan;
    const output = j.get(build, "output");
    try fields(output, &.{ "repository", "tags", "annotations" });
    if (j.get(output, "repository") != .string) return error.InvalidBuildPlan;
    if (output.object.get("tags")) |tags| try strings(tags);
    if (output.object.get("annotations")) |annotations| {
        if (annotations != .object) return error.InvalidBuildPlan;
        for (annotations.object.values()) |value| if (value != .string) return error.InvalidBuildPlan;
    }
}

pub fn parse(a: A, bytes: S) !V {
    const plan = try j.parse(a, bytes);
    try fields(plan, &.{ "plainHttp", "secretsHashEnv", "nonRoot", "savePlan", "builds" });
    if (plan.object.get("plainHttp")) |plain| if (plain != .bool) return error.InvalidBuildPlan;
    if (plan.object.get("secretsHashEnv")) |names| try strings(names);
    const non_root = j.get(plan, "nonRoot");
    if (non_root != .null) {
        try fields(non_root, &.{ "plan", "out" });
        if (j.get(non_root, "plan") != .string or j.get(non_root, "out") != .string) return error.InvalidBuildPlan;
    }
    const save = j.get(plan, "savePlan");
    if (save != .null) {
        try fields(save, &.{ "repository", "tag" });
        if (j.get(save, "repository") != .string or j.get(save, "tag") != .string) return error.InvalidBuildPlan;
    }
    const builds = j.get(plan, "builds");
    if (builds != .array) return error.InvalidBuildPlan;
    if (j.items(builds).len == 0) return error.NoBuild;
    for (j.items(builds)) |build| try checkBuild(build);
    return plan;
}

fn csvField(a: A, field: S) !S {
    if (std.mem.findAny(u8, field, ",\"") == null) return field;
    return j.fmt(a, "\"{s}\"", .{try std.mem.replaceOwned(u8, a, field, "\"", "\"\"")});
}

fn byName(_: void, lhs: S, rhs: S) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn csv(a: A, output: V) !S {
    const repository = j.str(output, "repository");
    const tags = j.items(j.get(output, "tags"));
    var names: S = repository;
    if (tags.len != 0) {
        const tagged = try a.alloc(S, tags.len);
        for (tags, tagged) |tag, *name| name.* = try j.fmt(a, "{s}:{s}", .{ repository, j.text(tag) });
        names = try std.mem.join(a, ",", tagged);
    }
    var record: std.ArrayList(S) = .empty;
    try record.appendSlice(a, &.{
        "type=image",
        try csvField(a, try j.fmt(a, "name={s}", .{names})),
        "push=true",
    });
    if (tags.len == 0) try record.append(a, "push-by-digest=true");
    try record.append(a, "oci-mediatypes=true");
    const annotations = j.get(output, "annotations");
    if (annotations == .object) {
        const keys = try a.dupe(S, annotations.object.keys());
        std.mem.sort(S, keys, {}, byName);
        for (keys) |key| {
            const field = try j.fmt(a, "annotation.{s}={s}", .{ key, j.str(annotations, key) });
            try record.append(a, try csvField(a, field));
        }
    }
    return std.mem.join(a, ",", record.items);
}

pub fn args(a: A, build: V, previous: ?S, image_export: ImageExport) ![]const S {
    try checkBuild(build);
    const command = j.items(j.get(build, "command"));
    const argv = try a.alloc(S, command.len + 4);
    for (command, 0..) |arg, i| {
        argv[i] = if (previous) |digest| try std.mem.replaceOwned(u8, a, j.text(arg), "{digest}", digest) else j.text(arg);
    }
    @memcpy(argv[command.len..], &[_]S{
        "--metadata-file", j.str(build, "metadataFile"),
        "--output",        try image_export.output(a, try csv(a, j.get(build, "output"))),
    });
    return argv;
}

pub fn secretsHash(a: A, names: []const S, values: []const S) !S {
    if (names.len != values.len) return error.SecretCountMismatch;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (names, values) |name, value| {
        hash.update(name);
        hash.update(&.{0});
        hash.update(value);
        hash.update(&.{0});
    }
    return a.dupe(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower));
}

test "build arguments preserve placeholder until a digest is available and quote CSV fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan = try parse(a,
        \\{"plainHttp":true,"secretsHashEnv":["AIGO_SECRET_A"],"nonRoot":{"plan":"p","out":"o"},
        \\ "savePlan":{"repository":"r/a","tag":"aigo-plan-1"},
        \\ "builds":[{"command":["buildctl","--opt","app@{digest}/{digest}"],"metadataFile":"m",
        \\ "output":{"repository":"r:5000/a","tags":["main","latest"],"annotations":{"z":"a,\"b\"","a":"1"}}},
        \\ {"command":["buildctl"],"metadataFile":"m2","output":{"repository":"r/a"}}]}
    );
    const builds = j.items(j.get(plan, "builds"));
    try testing.expectEqualStrings("app@{digest}/{digest}", (try args(a, builds[0], null, .{}))[2]);
    const argv = try args(a, builds[0], "sha256:abc", .{});
    try testing.expectEqualStrings("app@sha256:abc/sha256:abc", argv[2]);
    try testing.expectEqualStrings("--metadata-file", argv[3]);
    try testing.expectEqualStrings("m", argv[4]);
    try testing.expectEqualStrings("--output", argv[5]);
    try testing.expectEqualStrings(
        \\type=image,"name=r:5000/a:main,r:5000/a:latest",push=true,oci-mediatypes=true,annotation.a=1,"annotation.z=a,""b"""
    , argv[6]);
    const by_digest = try args(a, builds[1], null, .{});
    try testing.expectEqualStrings("type=image,name=r/a,push=true,push-by-digest=true,oci-mediatypes=true", by_digest[4]);
}

test "build plans require builds, strict nested fields and typed string lists" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.NoBuild, parse(a, "{\"builds\":[]}"));
    try testing.expectError(error.UnknownField, parse(a, "{\"builds\":[],\"extra\":1}"));
    try testing.expectError(error.UnknownField, parse(a,
        \\{"builds":[{"command":[],"metadataFile":"m","output":{"repository":"r","extra":true}}]}
    ));
    try testing.expectError(error.InvalidBuildPlan, parse(a,
        \\{"builds":[{"command":[1],"metadataFile":"m","output":{"repository":"r"}}]}
    ));
    try testing.expectError(error.InvalidBuildPlan, parse(a,
        \\{"builds":[{"command":[],"metadataFile":"m","output":{"repository":"r","annotations":{"x":null}}}]}
    ));
}

test "secret hash includes names, order and NUL separators" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = try secretsHash(a, &.{ "A", "B" }, &.{ "1", "" });
    try testing.expectEqualStrings("a5930fa2b079c9c0a99523f7e9f56496351d3cef637eb85531d1171fafb525fd", hash);
    try testing.expect(!j.eq(hash, try secretsHash(a, &.{ "A1", "B" }, &.{ "", "" })));
    try testing.expect(!j.eq(hash, try secretsHash(a, &.{ "B", "A" }, &.{ "", "1" })));
}
