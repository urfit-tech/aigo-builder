const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const tag = @import("../tag.zig");
const timing = @import("../timing.zig");
const cli = @import("cli.zig");
const runner = @import("runner.zig");
const Runner = runner.Runner;
const S = j.S;
const V = j.V;
const A = j.A;
const mem = std.mem;

pub const ghcr = "ghcr.io";
pub const max_extra_tags = 8;
pub const Event = struct {
    repository: S,
    owner: S,
    sha: S,
    git_ref: S,
    default_branch: S,
    run_id: S,
    name: S,

    pub fn read(r: *Runner) !Event {
        const event = Event{
            .repository = try r.required("GITHUB_REPOSITORY"),
            .owner = try r.required("GITHUB_REPOSITORY_OWNER"),
            .sha = try r.required("GITHUB_SHA"),
            .git_ref = try r.required("GITHUB_REF"),
            .default_branch = try r.required("AIGO_DEFAULT_BRANCH"),
            .run_id = try r.required("GITHUB_RUN_ID"),
            .name = try r.required("GITHUB_EVENT_NAME"),
        };
        if (!j.eq(event.name, "push") and !j.eq(event.name, "schedule") and !j.eq(event.name, "workflow_dispatch"))
            return r.fail("run on a push, a schedule or a manual run, never on a pull request", .{});
        return event;
    }

    pub fn defaultBranch(event: Event) bool {
        const branch = mem.cutPrefix(u8, event.git_ref, "refs/heads/") orelse return false;
        return j.eq(branch, event.default_branch);
    }

    fn remote(event: Event, a: A) !S {
        return j.fmt(a, "https://github.com/{s}", .{event.repository});
    }
};

pub fn choose(mode: cli.Mode, dockerfile: bool) S {
    return switch (mode) {
        .dockerfile => "dockerfile",
        .railpack => "railpack",
        .auto => if (dockerfile) "dockerfile" else "railpack",
        .agent => if (dockerfile) "dockerfile" else "agent",
    };
}

pub fn defaultBuild(a: A, event: Event, name: S) !V {
    const repo = try std.ascii.allocLowerString(a, event.repository);
    return j.from(a, .{
        .apiVersion = core.api_version,
        .kind = "Build",
        .metadata = .{ .name = "app" },
        .spec = .{
            .builderRef = name,
            .source = .{ .type = "git", .git = .{
                .url = try event.remote(a),
                .ref = event.git_ref,
            } },
            .output = .{
                .image = try j.fmt(a, ghcr ++ "/{s}", .{repo}),
                .extraTags = .{"latest"},
            },
        },
    });
}

pub fn parse(r: *Runner, json: S) !V {
    const build = j.parse(r.a, json) catch |err| return r.fail("the manifest is not valid JSON or YAML converted to JSON: {s}", .{@errorName(err)});
    if (!j.eq(j.str(build, "apiVersion"), core.api_version) or !j.eq(j.str(build, "kind"), "Build"))
        return r.fail("expected a " ++ core.api_version ++ " Build", .{});
    return build;
}

fn lowerOrDigit(c: u8) bool {
    return std.ascii.isLower(c) or std.ascii.isDigit(c);
}

fn repositoryPath(text: S, single: bool) bool {
    if (text.len == 0 or !lowerOrDigit(text[0])) return false;
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        if (lowerOrDigit(text[i])) continue;
        switch (text[i]) {
            '.' => {},
            '/' => if (single) return false,
            '_' => if (!single and i + 1 < text.len and text[i + 1] == '_') {
                i += 1;
            },
            '-' => if (!single) {
                while (i + 1 < text.len and text[i + 1] == '-') i += 1;
            },
            else => return false,
        }
        i += 1;
        if (i == text.len or !lowerOrDigit(text[i])) return false;
    }
    return true;
}

fn relativePath(text: S) bool {
    if (text.len > 1024) return false;
    var parts = mem.splitScalar(u8, text, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.') return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and mem.findScalar(u8, "._@+-", c) == null) return false;
    }
    return true;
}

fn invalid(r: *Runner, field: S) error{Failure} {
    return r.fail("the manifest is not valid JSON or YAML converted to JSON: invalid {s}", .{field});
}

fn defaultFields(r: *Runner, spec: V) !void {
    if (spec != .object or j.get(spec, "builderRef") != .string) return invalid(r, "spec.builderRef");
    const triggers = j.get(spec, "triggers");
    if (spec.object.contains("triggers") and triggers != .object) return invalid(r, "spec.triggers");
    const notify = j.get(spec, "notify");
    if (spec.object.contains("notify") and notify != .array) return invalid(r, "spec.notify");
    const suspend_ = j.get(spec, "suspend");
    if (spec.object.contains("suspend") and suspend_ != .bool) return invalid(r, "spec.suspend");
    const configured = [_]bool{
        j.get(triggers, "webhook") != .null or j.get(triggers, "pollInterval") != .null,
        spec.object.contains("concurrency") and !j.eq(j.str(spec, "concurrency"), "Replace"),
        j.get(spec, "historyLimit") != .null,
        j.items(notify).len != 0,
        j.boolean(suspend_),
    };
    for ([_]S{ "triggers", "concurrency", "historyLimit", "notify", "suspend" }, configured) |field, set| {
        if (set) return r.fail("{s} is configured in the workflow, not in this Build", .{field});
    }
}

fn checkSource(r: *Runner, source: V, event: Event) !void {
    if (!j.eq(j.str(source, "type"), "git"))
        return r.fail("build from the checked-out commit: source.type must be git", .{});
    const git = j.get(source, "git");
    if (git != .object or j.get(git, "url") != .string) return invalid(r, "source.git.url");
    if (git.object.contains("ref") and j.get(git, "ref") != .string) return invalid(r, "source.git.ref");
    for ([_]S{ "credentialsRef", "githubApp" }) |field| {
        if (j.get(git, field) != .null) return r.fail("actions/checkout provides the credentials. Remove source.git.{s}", .{field});
    }
    const remote = try event.remote(r.a);
    const expected = try core.repoKey(r.a, remote);
    const url = j.str(git, "url");
    const actual = core.repoKey(r.a, url) catch "";
    if (!j.eq(expected, actual)) return r.fail("source.git.url must be this repository, {s}", .{event.repository});
    // The checkout replaces fetch. Never serialize URL credentials into the unused fetch step.
    const absolute = mem.cut(u8, url, "://");
    if (mem.findAny(u8, url, "?#") != null or
        (absolute != null and mem.findScalar(u8, absolute.?[1], '@') != null))
    {
        git.object.getPtr("url").?.* = j.string(remote);
    }
    const ref = j.str(git, "ref");
    const matches = if (ref.len == 0 or j.eq(ref, "HEAD"))
        event.defaultBranch()
    else
        j.eq(ref, event.git_ref) or j.eq(ref, core.shortRef(event.git_ref));
    if (!matches) return r.fail("source.git.ref must be the event's ref, {s}", .{event.git_ref});
    for ([_]S{ "contextDir", "dockerfile" }) |field| {
        const path = j.get(source, field);
        if (path != .null and !relativePath(j.text(path)))
            return r.fail("source.{s} must be a relative path inside the repository", .{field});
    }
}

fn checkOutput(r: *Runner, output: V, owner: S, name: S) !S {
    if (output != .null and output != .object) return invalid(r, "spec.output");
    if (j.get(output, "pushSecretRef") != .null)
        return r.fail("github.token publishes to GHCR. Remove output.pushSecretRef", .{});
    const prefix = try j.fmt(r.a, ghcr ++ "/{s}/", .{owner});
    const image = if (j.get(output, "image") == .null)
        try j.fmt(r.a, "{s}{s}", .{ prefix, name })
    else
        j.str(output, "image");
    if (!repositoryPath(mem.cutPrefix(u8, image, prefix) orelse "", false))
        return r.fail("output.image must be an untagged repository under ghcr.io/{s}/", .{owner});
    const template = j.get(output, "tagTemplate");
    if (template != .null and template != .string) return invalid(r, "output.tagTemplate");
    if (j.text(template).len > 256) return r.fail("invalid output.tagTemplate: too long", .{});
    const extra = j.get(output, "extraTags");
    if (output == .object and output.object.contains("extraTags") and extra != .array) return invalid(r, "output.extraTags");
    const tag_error = "output.extraTags holds at most 8 tags of letters, digits and . _ -";
    if (j.items(extra).len > max_extra_tags) return r.fail(tag_error, .{});
    for (j.items(extra)) |value| if (!tag.valid(j.text(value))) return r.fail(tag_error, .{});
    return image;
}

fn checkEnv(r: *Runner, spec: V) !void {
    const env = j.get(spec, "env");
    if (spec.object.contains("env") and env != .array) return invalid(r, "spec.env");
    const env_error = "spec.env holds at most 128 variables with unique names";
    if (j.items(env).len > 128) return r.fail(env_error, .{});
    var names = std.StringHashMap(void).init(r.a);
    for (j.items(env)) |variable| {
        const name = j.str(variable, "name");
        if (name.len > 128 or !runner.shellName(name) or (try names.getOrPut(name)).found_existing)
            return r.fail(env_error, .{});
        const value = j.get(variable, "value");
        const from = j.get(variable, "valueFrom");
        if ((value == .null) == (from == .null))
            return r.fail("spec.env `{s}` needs exactly one of value and valueFrom", .{name});
        if (value != .null) {
            if (value != .string or mem.findScalar(u8, value.string, 0) != null) return invalid(r, "spec.env.value");
        } else {
            const secret = j.get(from, "secretKeyRef");
            if (j.str(secret, "name").len == 0 or j.str(secret, "key").len == 0)
                return invalid(r, "spec.env.valueFrom.secretKeyRef");
        }
    }
}

pub fn check(r: *Runner, build: *V, event: Event) !S {
    const owner = try std.ascii.allocLowerString(r.a, event.owner);
    var meta = j.get(build.*, "metadata");
    const name = j.str(meta, "name");
    if (name.len > 63 or !repositoryPath(name, true))
        return r.fail("metadata.name must be lowercase letters, digits and . _ -", .{});
    try j.put(r.a, &meta, "namespace", j.string(owner));
    j.remove(&meta, "uid");
    try j.put(r.a, build, "metadata", meta);
    const spec = j.get(build.*, "spec");
    try defaultFields(r, spec);
    try checkSource(r, j.get(spec, "source"), event);
    const image = try checkOutput(r, j.get(spec, "output"), owner, name);
    try checkEnv(r, spec);
    return image;
}

pub fn buildRun(a: A, build: V, event: Event, created: i64) !V {
    const name = j.text(j.path(build, "metadata.name"));
    return j.from(a, .{
        .apiVersion = core.api_version,
        .kind = "BuildRun",
        .metadata = .{
            .name = try j.fmt(a, "{s}-{s}", .{ name[0..@min(38, name.len)], event.run_id }),
            .namespace = j.text(j.path(build, "metadata.namespace")),
            .uid = event.run_id,
            .creationTimestamp = try timing.format(a, created),
        },
        .spec = .{
            .buildRef = name,
            .revision = event.sha,
            .ref = event.git_ref,
            .trigger = @as(S, if (j.eq(event.name, "push")) "webhook" else "manual"),
        },
    });
}

pub fn builder(r: *Runner, name: S, args: cli.Args) !V {
    const dockerfile = .{ .type = "dockerfile.v0" };
    if (j.eq(name, "dockerfile")) return j.from(r.a, .{ .type = name, .frontend = dockerfile });
    if (j.eq(name, "railpack")) return j.from(r.a, .{
        .type = name,
        .railpack = .{ .image = args.railpack_image },
        .frontend = .{ .type = "gateway.v0", .source = args.railpack_frontend },
    });
    if (!j.eq(name, "agent")) return r.fail("unknown builder `{s}`: use dockerfile, railpack or agent", .{name});
    if (args.provider.len == 0 or args.model.len == 0) return r.fail("the agent needs a provider and a model", .{});
    return j.from(r.a, .{
        .type = name,
        .agent = .{
            .image = args.job_image,
            .model = .{
                .provider = args.provider,
                .model = args.model,
                .auth = .{ .type = "apiKey", .apiKey = .{ .name = "model", .key = "key" } },
            },
        },
        .frontend = dockerfile,
    });
}

test "builder selection, relative paths and repository components" {
    const t = std.testing;
    try t.expectEqualStrings("dockerfile", choose(.agent, true));
    try t.expectEqualStrings("agent", choose(.agent, false));
    try t.expectEqualStrings("dockerfile", choose(.auto, true));
    try t.expectEqualStrings("railpack", choose(.auto, false));
    try t.expectEqualStrings("railpack", choose(.railpack, true));
    try t.expectEqualStrings("dockerfile", choose(.dockerfile, false));
    for ([_]S{ "../etc", "/abs", "a/../../b", "app/.git", "a//b", "a/", "", "a b", "app\\b" }) |bad|
        try t.expect(!relativePath(bad));
    try t.expect(relativePath("apps/@team/web-1.0+demo/Containerfile"));
    for ([_]S{ "a--b", "app__2", "one/two" }) |path| {
        try t.expect(repositoryPath(path, false));
        try t.expect(!repositoryPath(path, true));
    }
    for ([_]S{ "", "App", ".app", "a_-b", "app.", "app___x", "app//x", "a..b", "app:latest" }) |bad|
        try t.expect(!repositoryPath(bad, false));
}

const fixture = Event{
    .repository = "Acme/Shop",
    .owner = "Acme",
    .sha = "3e1a9c2d4f0b5a6c7d8e9f0a1b2c3d4e5f6a7b8c",
    .git_ref = "refs/heads/main",
    .default_branch = "main",
    .run_id = "123",
    .name = "push",
};

test "default and manifest builds adopt the owner and event and generate their own tags" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);
    var r = Runner{ .a = a, .io = t.io, .env = &env };
    var build = try defaultBuild(a, fixture, "railpack");
    try t.expectEqualStrings("ghcr.io/acme/shop", try check(&r, &build, fixture));
    const run = try buildRun(a, build, fixture, 1765643000);
    try t.expectEqualStrings("app-123", j.text(j.path(run, "metadata.name")));
    const tags = try tag.tags(a, build, run);
    try t.expectEqualStrings("main-1765643000-3e1a9c2", tags[0]);
    try t.expectEqualStrings("latest", tags[1]);

    build = try parse(&r,
        \\{"apiVersion":"builder.aigo.dev/v1alpha1","kind":"Build",
        \\"metadata":{"name":"web","namespace":"other","uid":"bad"},"spec":{
        \\"builderRef":"dockerfile","source":{"type":"git","git":{"url":"git@github.com:acme/shop.git"},"contextDir":"apps/web"},
        \\"triggers":{},"suspend":false,"concurrency":"Replace","notify":[],
        \\"output":{"tagTemplate":"web-{{.ShortSHA}}","extraTags":["latest"]}}}
    );
    try t.expectEqualStrings("ghcr.io/acme/web", try check(&r, &build, fixture));
    try t.expectEqualStrings("acme", j.text(j.path(build, "metadata.namespace")));
    try t.expect(j.path(build, "metadata.uid") == .null);
    const custom = try tag.tags(a, build, try buildRun(a, build, fixture, 0));
    try t.expectEqualStrings("web-3e1a9c2", custom[0]);
    try t.expectEqualStrings("latest", custom[1]);
    var event = fixture;
    try t.expect(event.defaultBranch());
    event.git_ref = "refs/heads/feature";
    try t.expect(!event.defaultBranch());
    try t.expectError(error.Failure, check(&r, &build, event));
    event.git_ref = "refs/tags/main";
    try t.expect(!event.defaultBranch());
}

test "reject workflow fields, impersonated sources, invalid images, tags and variable references" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);
    var r = Runner{ .a = a, .io = t.io, .env = &env };
    try t.expectError(error.Failure, parse(&r, "not json"));
    try t.expectError(error.Failure, parse(&r, "{\"kind\":\"Build\",\"apiVersion\":\"v1\"}"));
    const Case = struct { field: S, value: S, reason: S };
    const cases = [_]Case{
        .{ .field = "triggers", .value = "{\"pollInterval\":\"5m\"}", .reason = "triggers" },
        .{ .field = "concurrency", .value = "\"Queue\"", .reason = "concurrency" },
        .{ .field = "historyLimit", .value = "3", .reason = "historyLimit" },
        .{ .field = "notify", .value = "[{}]", .reason = "notify" },
        .{ .field = "suspend", .value = "true", .reason = "suspend" },
        .{ .field = "source", .value = "{\"type\":\"archive\"}", .reason = "source.type" },
        .{ .field = "source", .value = "{\"type\":\"git\",\"git\":{\"url\":\"https://github.com/other/shop\"}}", .reason = "git.url" },
        .{ .field = "source", .value = "{\"type\":\"git\",\"git\":{\"url\":\"https://github.com/acme/shop\",\"ref\":\"other\"}}", .reason = "git.ref" },
        .{ .field = "source", .value = "{\"type\":\"git\",\"git\":{\"url\":\"x\",\"credentialsRef\":{}}}", .reason = "credentialsRef" },
        .{ .field = "source", .value = "{\"type\":\"git\",\"git\":{\"url\":\"x\",\"githubApp\":{}}}", .reason = "githubApp" },
        .{ .field = "output", .value = "{\"image\":\"ghcr.io/other/web\"}", .reason = "output.image" },
        .{ .field = "output", .value = "{\"image\":\"ghcr.io/acme/web:tag\"}", .reason = "output.image" },
        .{ .field = "output", .value = "{\"extraTags\":[\"not a tag\"]}", .reason = "extraTags" },
        .{ .field = "output", .value = "{\"pushSecretRef\":{}}", .reason = "pushSecretRef" },
        .{ .field = "env", .value = "[{\"name\":\"A\",\"value\":\"1\"},{\"name\":\"A\",\"value\":\"\"}]", .reason = "unique" },
        .{ .field = "env", .value = "[{\"name\":\"BAD-NAME\",\"value\":\"1\"}]", .reason = "unique" },
        .{ .field = "env", .value = "[{\"name\":\"A\",\"value\":\"\",\"valueFrom\":{}}]", .reason = "exactly one" },
        .{ .field = "env", .value = "[{\"name\":\"A\",\"valueFrom\":{}}]", .reason = "secretKeyRef" },
        .{ .field = "env", .value = "[{\"name\":\"A\",\"value\":false}]", .reason = "env.value" },
    };
    for (cases) |case| {
        var build = try defaultBuild(a, fixture, "dockerfile");
        try j.put(a, build.object.getPtr("spec").?, case.field, try j.parse(a, case.value));
        try t.expectError(error.Failure, check(&r, &build, fixture));
        try t.expect(mem.find(u8, r.failure.?, case.reason) != null);
    }
}

test "agent requires a model and uses a secret reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);
    var r = Runner{ .a = a, .io = std.testing.io, .env = &env };
    var args = cli.Args{ .stage = .plan, .job_image = "job", .railpack_image = "railpack", .railpack_frontend = "frontend" };
    try std.testing.expectError(error.Failure, builder(&r, "agent", args));
    try std.testing.expectError(error.Failure, builder(&r, "unknown", args));
    args.model = "sample";
    args.provider = "openai";
    const agent = try builder(&r, "agent", args);
    try std.testing.expectEqualStrings("job", j.text(j.path(agent, "agent.image")));
    try std.testing.expectEqualStrings("model", j.text(j.path(agent, "agent.model.auth.apiKey.name")));
    try std.testing.expectEqualStrings("key", j.text(j.path(agent, "agent.model.auth.apiKey.key")));
    const railpack = try builder(&r, "railpack", args);
    try std.testing.expectEqualStrings("frontend", j.text(j.path(railpack, "frontend.source")));
}
