const std = @import("std");
const j = @import("../json.zig");
const S = j.S;
const A = j.A;
const V = j.V;
const Secret = @import("trial.zig").Secret;
const Protocol = @import("providers.zig").Protocol;

pub const system =
    \\You write a Dockerfile that builds and runs the app in this repository.
    \\
    \\Work in this order:
    \\1. Look at the repository with `list`, `read` and `grep`. Find the language, its version (from version files such as .nvmrc, .python-version, .tool-versions, package.json engines, go.mod, pyproject.toml), the package manager, and the build and start commands.
    \\2. Call `build` with a whole Dockerfile. A failure returns the failing step and its output; `read_build_log` pages through the full log. Fix the cause and build again. Cached steps are reused, so a new attempt is cheap.
    \\3. When a build succeeds, call `finish` with what you learned.
    \\
    \\Rules for the Dockerfile:
    \\- Use official images from Docker Hub or GHCR, pinned to a minor version such as node:24.9-alpine, never a bare major or `latest`. Use a multi-stage build with a small runtime stage.
    \\- The app listens on the port in the PORT variable when it reads one; EXPOSE that port.
    \\- The image runs as a numeric UID other than 0: end the final stage with `USER 1000` or the UID of a user the base image has, not a user name. Give that user the files it writes, and listen on a port above 1023. A build whose image runs as root fails.
    \\- Never copy credentials. A value the build needs is a secret: RUN --mount=type=secret,id=NAME,env=NAME. Trial builds have the values of the Build's variables the task names, so a step that needs any other variable is a reason to stop.
    \\- No `# syntax` line, no RUN --network or --security: the build refuses them.
    \\
    \\Call `stop` instead of guessing when the repository has no app, holds several apps (name them), needs a build variable or a private dependency, or needs a platform BuildKit cannot build. Every reply calls a tool.
;

pub fn task(a: A, hint: ?S, secrets: []const Secret) !S {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "Write a Dockerfile for this repository and build it.");
    if (secrets.len != 0) {
        try text.appendSlice(a, "\n\nThe Build's variables, as secrets: ");
        for (secrets, 0..) |secret, i| {
            if (i != 0) try text.appendSlice(a, ", ");
            try text.appendSlice(a, secret.name);
        }
    }
    if (hint) |failure| try text.print(a, "\n\nThe last Dockerfile of this service no longer builds:\n\n{s}", .{failure});
    return text.items;
}

pub const user_reasons = [_]S{ "NoAppFound", "SeveralApps", "NeedsBuildVariable", "NeedsPrivateDependency", "UnsupportedPlatform" };
pub const Tool = enum { list, read, grep, build, read_build_log, finish, stop };

const Property = struct {
    name: S,
    kind: enum { string, integer, array } = .string,
    description: ?S = null,
    required: bool = false,
};

const path = Property{ .name = "path", .description = "A path relative to the repository root. Use `.` for the root.", .required = true };

pub const Definition = struct {
    tool: Tool,
    description: S,
    args: []const Property,

    fn schema(self: Definition, a: A) !V {
        var properties = j.obj();
        var required = j.arr(a);
        for (self.args) |arg| {
            var property = try j.from(a, .{ .type = @tagName(arg.kind), .description = arg.description });
            if (arg.kind == .array) try j.set(a, &property, "items", .{ .type = "string" });
            if (j.eq(arg.name, "reason")) try j.set(a, &property, "enum", user_reasons);
            try j.put(a, &properties, arg.name, property);
            if (arg.required) try j.append(&required, j.string(arg.name));
        }
        return j.from(a, .{ .type = "object", .properties = properties, .required = required });
    }

    pub fn valid(self: Definition, values: V) bool {
        if (values != .object) return false;
        for (self.args) |arg| {
            const value = values.object.get(arg.name) orelse {
                // The wire requests facts and language, but accepts their empty defaults.
                if (arg.required and !j.eq(arg.name, "facts") and !j.eq(arg.name, "language")) return false;
                continue;
            };
            switch (arg.kind) {
                .string => if (value != .string) return false,
                .integer => {
                    if (value == .null and (j.eq(arg.name, "port") or j.eq(arg.name, "depth"))) continue;
                    const n = j.int(value, -1);
                    if (n < 0 or (j.eq(arg.name, "port") and n > 65535) or
                        (j.eq(arg.name, "depth") and n > std.math.maxInt(u32))) return false;
                },
                .array => {
                    if (value != .array) return false;
                    for (j.items(value)) |item| if (item != .string) return false;
                },
            }
        }
        if (self.tool == .finish) {
            for (values.object.keys()) |key| {
                for (self.args) |arg| {
                    if (j.eq(arg.name, key)) break;
                } else return false;
            }
        }
        return true;
    }
};

const definitions = [_]Definition{
    .{
        .tool = .list,
        .description = "List files and directories under a path, `depth` levels down (1 to 4).",
        .args = &.{ path, .{ .name = "depth", .kind = .integer } },
    },
    .{
        .tool = .read,
        .description = "Read a text file, 12 KiB at a time from byte `offset`.",
        .args = &.{ path, .{ .name = "offset", .kind = .integer } },
    },
    .{
        .tool = .grep,
        .description = "Find the lines that contain `pattern` (plain text, case-sensitive) under a path.",
        .args = &.{ .{ .name = "pattern", .required = true }, path },
    },
    .{
        .tool = .build,
        .description = "Build a Dockerfile against the repository. `facts` is what you now know about the app " ++
            "(runtime, version and where it came from, package manager, build and start commands). It is kept and returned with every result.",
        .args = &.{
            .{ .name = "dockerfile", .required = true },
            .{ .name = "dockerignore", .description = "Lines of a .dockerignore. It replaces the repository's own. Credentials and .git are always ignored." },
            .{ .name = "facts", .required = true },
        },
    },
    .{
        .tool = .read_build_log,
        .description = "Read the full log of the last failed build, 8 KiB per page from page 0.",
        .args = &.{.{ .name = "page", .kind = .integer, .required = true }},
    },
    .{
        .tool = .finish,
        .description = "Finish after a build succeeded. The last Dockerfile that built is the result.",
        .args = &.{
            .{ .name = "port", .kind = .integer },
            .{ .name = "language", .required = true },
            .{ .name = "version" },
            .{ .name = "versionSource", .description = "The file the version came from. Empty for a default." },
            .{ .name = "buildVariables", .kind = .array },
            .{ .name = "runtimeVariables", .kind = .array },
            .{ .name = "notes", .kind = .array },
        },
    },
    .{
        .tool = .stop,
        .description = "Stop without a Dockerfile and tell the user what to do.",
        .args = &.{ .{ .name = "reason", .required = true }, .{ .name = "detail", .required = true } },
    },
};

pub fn byName(name: S) ?Definition {
    for (definitions) |def| if (j.eq(name, @tagName(def.tool))) return def;
    return null;
}

pub fn tools(a: A, protocol: Protocol) !V {
    var result = j.arr(a);
    for (definitions) |def| {
        const schema = try def.schema(a);
        const name = @tagName(def.tool);
        const description = def.description;
        try j.append(&result, switch (protocol) {
            .messages => try j.from(a, .{ .name = name, .description = description, .input_schema = schema }),
            .responses => try j.from(a, .{ .type = "function", .name = name, .description = description, .parameters = schema, .strict = false }),
            .gemini => try j.from(a, .{ .name = name, .description = description, .parametersJsonSchema = schema }),
            .chat => try j.from(a, .{ .type = "function", .function = .{ .name = name, .description = description, .parameters = schema } }),
        });
    }
    if (protocol == .gemini) return j.from(a, .{.{ .functionDeclarations = result }});
    return result;
}

test "schemas and dispatch enforce the same argument types" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(7, j.items(try tools(a, .responses)).len);
    try t.expect(byName("finish").?.valid(try j.from(a, .{ .port = 3000, .language = "node" })));
    for ([_]S{ "{\"port\":65536}", "{\"version\":1}", "{\"notes\":[1]}", "{\"dockerfile\":\"fake\"}" }) |s| try t.expect(!byName("finish").?.valid(try j.parse(a, s)));
    try t.expect(!byName("read").?.valid(try j.from(a, .{ .path = ".", .offset = -1 })));
    try t.expect(!byName("build").?.valid(j.obj()));
    try t.expect(byName("build").?.valid(try j.from(a, .{ .dockerfile = "FROM scratch" })));
    const text = try task(a, "old", &.{.{ .name = "TOKEN", .value = "fixture-value" }});
    try t.expect(std.mem.find(u8, text, "TOKEN") != null);
    try t.expect(std.mem.find(u8, text, "fixture-value") == null);
}
