const std = @import("std");
const j = @import("../json.zig");
const spec = @import("../jobspec.zig");
const Inputs = spec.Inputs;
const V = j.V;
const S = j.S;
const A = j.A;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const sha = "3e1a9c2d4f0b5a6c7d8e9f0a1b2c3d4e5f6a7b8c";
const uid = "0b6e3f52-8c1d-4a7e-b0f9-1d2c3e4f5a6b";
const digest = "sha256:5d2a8f1c0b9e7d6a4c3b2a1f0e9d8c7b6a5f4e3d2c1b0a9f8e7d6c5b4a3f2e1d";
const agent_image = "ghcr.io/urfit-tech/aigo-builder-agent:v0.0.1";
const plan_key = "builder.aigo.dev/build-plan";
const frontend = .{ .type = "dockerfile.v0" };
const npm = .{ .name = "NPM_TOKEN", .valueFrom = .{ .secretKeyRef = .{ .name = "npm", .key = "token" } } };

fn git(a: A, url: S) !V {
    return j.from(a, .{ .type = "git", .git = .{ .url = url, .ref = "main" } });
}

fn inputs(a: A, planner: S) !Inputs {
    return .{
        .build = try j.from(a, .{
            .metadata = .{ .name = "api", .namespace = "team-a" },
            .spec = .{ .source = try git(a, "https://github.com/acme/web"), .builderRef = planner },
        }),
        .run = try j.from(a, .{
            .metadata = .{ .name = "api-x7k2p", .namespace = "team-a", .uid = "6f1c2b8e-0d7a-4c1e-9a43-2f5b7e8d9c10" },
            .spec = .{ .buildRef = "api", .revision = sha, .trigger = "webhook" },
        }),
        .builder_name = planner,
        .builder = if (j.eq(planner, "railpack"))
            try j.from(a, .{
                .type = "railpack",
                .railpack = .{ .image = "ghcr.io/urfit-tech/aigo-builder-railpack:v0.43.0" },
                .frontend = .{ .type = "gateway.v0", .source = "ghcr.io/railwayapp/railpack-frontend:v0.43.0" },
            })
        else if (j.eq(planner, "agent"))
            try j.from(a, .{
                .type = "agent",
                .agent = .{ .image = agent_image, .model = .{
                    .provider = "anthropic",
                    .model = "claude-opus-5-5",
                    .auth = .{ .type = "apiKey", .apiKey = .{ .name = "model", .key = "anthropic" } },
                } },
                .frontend = frontend,
            })
        else
            try j.from(a, .{ .type = "dockerfile", .frontend = frontend }),
        .image = "registry.internal/team-a/api",
        .registry = "registry.internal",
        .tags = &.{ "main-1761058800-3e1a9c2", "latest" },
        .buildkit_addr = "tcp://buildkitd-team-a-0.buildkitd-team-a.builder-system.svc:1234",
        .job_image = "ghcr.io/urfit-tech/aigo-builder-job:v0.0.1",
        .registry_secret = "api-x7k2p-registry",
    };
}

fn field(root: *V, path: S) *V {
    var ptr = root;
    var keys = std.mem.splitScalar(u8, path, '.');
    while (keys.next()) |key| ptr = ptr.object.getPtr(key).?;
    return ptr;
}

fn archive(a: A) !Inputs {
    var in = try inputs(a, "dockerfile");
    try j.set(a, field(&in.build, "spec"), "source", .{
        .type = "archive",
        .archive = .{ .digest = digest },
        .contextDir = "app",
    });
    try j.set(a, field(&in.run, "spec"), "revision", digest);
    in.registry_ca = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n";
    in.tags = &.{"archive-1761058800-5d2a8f1"};
    return in;
}

fn expectJson(a: A, expected: V, actual: V) !void {
    if (!j.equal(expected, actual)) try expectEqualStrings(try j.encode(a, expected), try j.encode(a, actual));
}

fn planOf(a: A, job: V) !V {
    return j.parse(a, j.str(j.path(job, "spec.template.metadata.annotations"), plan_key));
}

fn golden(a: A, comptime name: S, in: Inputs) !void {
    const expected = j.items(try j.parse(a, @embedFile("golden/" ++ name ++ ".json")));
    var job = try spec.job(a, in);
    try expectJson(a, expected[1], try planOf(a, job));
    _ = field(&job, "spec.template.metadata.annotations").object.orderedRemove(plan_key);
    try expectJson(a, expected[0], job);
}

test "golden dockerfile in a monorepo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "dockerfile");
    const source = field(&in.build, "spec.source");
    source.* = try git(a, "https://github.com/acme/mono");
    try j.set(a, source, "contextDir", "services/api");
    try j.set(a, source, "dockerfile", "docker/Dockerfile.prod");
    try golden(a, "dockerfile", in);
}

test "golden railpack with secrets and planner resources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "railpack");
    try j.set(a, field(&in.build, "spec"), "env", .{ .{ .name = "NODE_ENV", .value = "production" }, npm });
    try j.set(a, field(&in.builder, "railpack"), "resources", .{
        .requests = .{ .cpu = "500m" },
        .limits = .{ .memory = "2Gi" },
    });
    in.git_secret = "api-x7k2p-git";
    try golden(a, "railpack", in);
}

test "golden agent with model key and trial build secrets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "agent");
    try j.set(a, field(&in.build, "metadata"), "uid", uid);
    try j.set(a, field(&in.build, "spec"), "env", .{npm});
    try golden(a, "agent", in);
}

test "golden agent with Anthropic federation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "agent");
    try j.set(a, field(&in.build, "metadata"), "uid", uid);
    try j.set(a, field(&in.builder, "agent.model"), "auth", .{
        .type = "anthropicFederation",
        .anthropicFederation = .{
            .serviceAccountName = "builder-agent",
            .federationRuleId = "fdrl_1",
            .organizationId = "org",
            .workspaceId = "wrkspc_1",
        },
    });
    try golden(a, "agent-federation", in);
}

test "golden dockerfile over SSH" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "dockerfile");
    field(&in.build, "spec.source").* = try git(a, "git@git.example.com:team/api.git");
    in.git_secret = "deploy-key";
    in.ssh = true;
    try golden(a, "ssh", in);
}

test "golden archive with a private registry CA" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try golden(a, "archive", try archive(a));
}

fn named(array: V, name: S) V {
    for (j.items(array)) |entry| if (j.eq(j.str(entry, "name"), name)) return entry;
    return .null;
}

fn contains(array: V, word: S) bool {
    for (j.items(array)) |entry| if (j.eq(j.text(entry), word)) return true;
    return false;
}

fn hasRaw(array: V, word: S) bool {
    for (j.items(array)) |entry| if (j.eq(j.str(entry, "Raw"), word)) return true;
    return false;
}

fn podOf(job: V) V {
    return j.path(job, "spec.template.spec");
}

fn planContainer(pod: V) V {
    return named(j.get(pod, "initContainers"), "plan");
}

fn audienceOf(pod: V) S {
    const token = named(j.get(pod, "volumes"), "model-token");
    const sources = j.items(j.path(token, "projected.sources"));
    return if (sources.len == 1) j.text(j.path(sources[0], "serviceAccountToken.audience")) else "";
}

test "portable Dockerfile steps preserve serde nulls, enums, and raw and literal arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "dockerfile");
    in.registry_ca = "$(CA)";
    in.git_secret = "git";
    field(&in.run, "metadata").* = .null;
    const steps = try spec.steps(a, in);
    try expect(steps.object.count() == 8);
    for ([_]S{ "plan", "saved_plan", "model_token" }) |key| {
        try expect(steps.object.contains(key) and j.get(steps, key) == .null);
    }
    try expectEqualStrings(sha, j.str(steps, "revision"));
    try expectEqualStrings(in.image, j.str(steps, "image"));
    try expect(j.get(steps, "build_plan") == .object);
    const fetch = j.get(steps, "fetch");
    try expectEqualStrings("Logs", j.str(fetch, "result"));
    try expectJson(a, try j.from(a, .{ .{ .Value = "https://github.com/acme/web" }, .{ .Raw = sha } }), j.get(fetch, "args"));
    try expectJson(a, try j.from(a, .{"GitCredentials"}), j.get(fetch, "mounts"));
    const build = j.get(steps, "build");
    try expect(build.object.contains("resources") and j.get(build, "resources") == .null);
    try expectEqualStrings("File", j.str(build, "result"));
    try expectJson(a, try j.from(a, .{ "BuildkitTls", "RegistryAuth", "BuildPlan" }), j.get(build, "mounts"));
    try expectEqualStrings("$(CA)", j.text(j.path(named(j.get(build, "env"), "AIGO_REGISTRY_CA"), "value.Value")));
    try expect(j.get(build, "args") == .array and j.items(j.get(build, "args")).len == 0);
    try expect(hasRaw(j.get(build, "command"), "/etc/aigo-builder/build-plan/plan.json"));
}

test "Actions socket steps use secret references and optional review without cluster credentials" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{ "railpack", "agent" }) |planner| {
        var in = try inputs(a, planner);
        const is_agent = j.eq(planner, "agent");
        try j.set(a, field(&in.build, "spec"), "env", .{ .{ .name = "PATH", .value = "sample-$(HOME)" }, npm });
        in.tls = false;
        in.buildkit_addr = "unix:///run/buildkit/buildkitd.sock";
        in.registry_http = true;
        const normal = try spec.steps(a, in);
        try expect(!hasRaw(j.path(normal, "plan.args"), "--review"));
        in.review = true;
        const steps = try spec.steps(a, in);
        for ([_]S{ "fetch", "plan", "build" }) |key| {
            const mounts = j.get(j.get(steps, key), "mounts");
            try expect(!contains(mounts, "BuildkitTls"));
            try expect(!contains(mounts, "GitCredentials"));
            try expect(contains(mounts, "BuildkitSocket") == (j.eq(key, "build") or (is_agent and j.eq(key, "plan"))));
        }
        const args = j.path(steps, "plan.args");
        try expect(!hasRaw(args, "--tlsdir"));
        try expect(hasRaw(args, "--review") == is_agent);
        const plan = j.get(steps, "build_plan");
        try expect(j.boolean(j.get(plan, "plainHttp")));
        for (j.items(j.get(plan, "builds"))) |build| {
            const command = j.items(j.get(build, "command"));
            try expectEqualStrings("buildctl", j.text(command[0]));
            try expectEqualStrings("--addr", j.text(command[1]));
            try expectEqualStrings(in.buildkit_addr, j.text(command[2]));
            try expectEqualStrings("build", j.text(command[3]));
        }
        try expect(std.mem.find(u8, try j.encode(a, .{ args, plan }), "sample-") == null);
        const env = j.path(steps, "plan.env");
        try expectEqualStrings("sample-$(HOME)", j.text(j.path(named(env, "AIGO_SECRET_PATH"), "value.Raw")));
        try expectJson(a, try j.from(a, .{ .name = "npm", .key = "token" }), j.path(named(env, "AIGO_SECRET_NPM_TOKEN"), "value.Secret"));
        if (is_agent) {
            try expect(hasRaw(args, "--secret") and hasRaw(args, "PATH"));
            try expectEqualStrings("model", j.text(j.path(named(env, "AIGO_MODEL_API_KEY"), "value.Secret.name")));
        } else {
            try expectJson(a, try j.from(a, .{ .Env = .{
                .prefix = "PATH=",
                .@"var" = "AIGO_SECRET_PATH",
            } }), j.items(args)[8]);
        }

        in.buildkit_addr = "tcp://daemon:1234";
        const pod = podOf(try spec.job(a, in));
        const kube_args = j.get(planContainer(pod), "args");
        try expect(!contains(kube_args, "--review"));
        try expect(contains(kube_args, "--tlsdir") == is_agent);
        const build = named(j.get(pod, "containers"), "build");
        try expect(named(j.get(build, "volumeMounts"), "buildkit-client-tls") != .null);
    }
}

test "token exchange uses literal, sorted form fields and projects only the requested token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "agent");
    const model = field(&in.builder, "agent.model");
    try j.set(a, model, "auth", .{
        .type = "tokenExchange",
        .tokenExchange = .{
            .serviceAccountName = "builder-agent",
            .audience = "api://AzureADTokenExchange",
            .url = "https://login.example/token",
            .subjectField = "client_assertion",
            .form = .{ .grant_type = "client_credentials", .client_id = "$(HOME)" },
        },
    });
    const pod = podOf(try spec.job(a, in));
    try expectEqualStrings("builder-agent", j.str(pod, "serviceAccountName"));
    try expectEqualStrings("api://AzureADTokenExchange", audienceOf(pod));
    const env = j.get(planContainer(pod), "env");
    try expectEqualStrings("https://login.example/token", j.str(named(env, "AIGO_TOKEN_EXCHANGE_URL"), "value"));
    try expectEqualStrings("client_assertion", j.str(named(env, "AIGO_TOKEN_EXCHANGE_SUBJECT_FIELD"), "value"));
    try expectEqualStrings(
        \\{"client_id":"$$(HOME)","grant_type":"client_credentials"}
    , j.str(named(env, "AIGO_TOKEN_EXCHANGE_FORM"), "value"));
    try expectEqualStrings("/var/run/secrets/aigo.dev/model/token", j.str(named(env, "AIGO_TOKEN_EXCHANGE_TOKEN_FILE"), "value"));
    const exchange = field(model, "auth.tokenExchange");
    try j.set(a, exchange, "url", "http://login.example/token");
    try expectError(error.InvalidTokenExchange, spec.job(a, in));
    try j.set(a, exchange, "url", "https://login.example/token");
    try j.set(a, exchange, "subjectField", "grant_type");
    try expectError(error.InvalidTokenExchange, spec.job(a, in));
}

test "OpenAI federation mounts only on the active planner, restore uses the run's own image" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "agent");
    try j.set(a, field(&in.build, "metadata"), "uid", uid);
    const model = field(&in.builder, "agent.model");
    try j.set(a, model, "auth", .{
        .type = "openaiFederation",
        .openaiFederation = .{
            .serviceAccountName = "model-client",
            .identityProviderId = "idp",
            .serviceAccountId = "svc",
        },
    });
    try expectError(error.InvalidModelAuth, spec.job(a, in));
    try j.set(a, model, "provider", "openai");
    in.saved_plan = "not-a-digest";
    const steps = try spec.steps(a, in);
    try expectEqualStrings("model-client", j.text(j.path(steps, "model_token.service_account")));
    try expectEqualStrings("https://api.openai.com/v1", j.text(j.path(steps, "model_token.audience")));
    const fresh_job = try spec.job(a, in);
    const fresh = podOf(fresh_job);
    try expectEqualStrings("https://api.openai.com/v1", audienceOf(fresh));
    try expectEqualStrings("model-client", j.str(fresh, "serviceAccountName"));
    const planner = planContainer(fresh);
    try expectEqualStrings(agent_image, j.str(planner, "image"));
    try expect(named(j.get(planner, "volumeMounts"), "registry-auth") == .null);
    try expect(named(j.get(planner, "volumeMounts"), "model-token") != .null);
    for ([_]V{ named(j.get(fresh, "initContainers"), "fetch"), named(j.get(fresh, "containers"), "build") }) |other| {
        try expect(named(j.get(other, "volumeMounts"), "model-token") == .null);
    }
    const env = j.get(planner, "env");
    try expectEqualStrings("idp", j.str(named(env, "OPENAI_IDENTITY_PROVIDER_ID"), "value"));
    try expectEqualStrings("svc", j.str(named(env, "OPENAI_SERVICE_ACCOUNT_ID"), "value"));
    try expectEqualStrings("/var/run/secrets/aigo.dev/model/token", j.str(named(env, "OPENAI_IDENTITY_TOKEN_FILE"), "value"));
    try expectEqualStrings("aigo-plan-" ++ uid, j.text(j.path(try planOf(a, fresh_job), "savePlan.tag")));
    try expect(j.get(j.path(fresh_job, "metadata.annotations"), "builder.aigo.dev/saved-plan") == .null);

    in.saved_plan = digest;
    const restored_job = try spec.job(a, in);
    const restored = podOf(restored_job);
    try expect(j.get(restored, "serviceAccountName") == .null);
    try expect(named(j.get(restored, "volumes"), "model-token") == .null);
    try expect(j.items(j.get(restored, "initContainers")).len == 2);
    const restore = planContainer(restored);
    try expectJson(a, try j.from(a, .{ "aigo-builder-job", "plan", "restore", in.image, digest, "/workspace/plan" }), j.get(restore, "command"));
    try expect(named(j.get(restore, "volumeMounts"), "registry-auth") != .null);
    try expect(j.get(try planOf(a, restored_job), "savePlan") == .null);
    for ([_]S{ "metadata.annotations", "spec.template.metadata.annotations" }) |path| {
        try expectEqualStrings(digest, j.str(j.path(restored_job, path), "builder.aigo.dev/saved-plan"));
    }
}

test "archive and restore always use the run's own repositories and plain-http opt-in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try archive(a);
    in.registry = "registry.internal///";
    in.registry_http = true;
    in.builder = (try inputs(a, "railpack")).builder;
    in.builder_name = "railpack";
    in.saved_plan = digest;
    try j.set(a, field(&in.run, "metadata"), "namespace", "team-b");
    try j.set(a, field(&in.run, "spec"), "buildRef", "web");
    try j.set(a, field(&in.build, "spec.source.archive"), "digest", "ignored");
    const job = try spec.job(a, in);
    const pod = podOf(job);
    const fetch = named(j.get(pod, "initContainers"), "fetch");
    try expectJson(a, try j.from(a, .{
        "aigo-builder-job", "fetch", "archive", "--plain-http", "registry.internal/team-b/web/source", digest, "/workspace/src",
    }), j.get(fetch, "command"));
    try expectJson(a, try j.from(a, .{
        "aigo-builder-job", "plan", "restore", "--plain-http", in.image, digest, "/workspace/plan",
    }), j.get(planContainer(pod), "command"));
    try expectEqualStrings(in.registry_secret, j.text(j.path(named(j.get(pod, "volumes"), "registry-auth"), "secret.secretName")));
    const plan = try planOf(a, job);
    try expect(j.boolean(j.get(plan, "plainHttp")));
    try expect(j.items(j.get(plan, "builds")).len == 2);
    try expect(j.get(plan, "savePlan") == .null);
    for (j.items(j.get(plan, "builds"))) |build| {
        try expect(j.get(j.path(build, "output.annotations"), "org.opencontainers.image.source") == .null);
    }
    try j.set(a, field(&in.run, "spec"), "buildRef", "../other");
    try expectError(error.Metadata, spec.steps(a, in));
    try j.set(a, field(&in.run, "spec"), "buildRef", "web");
    field(&in.run, "metadata.namespace").* = .null;
    try expectError(error.Metadata, spec.steps(a, in));
}

test "only fresh planners with a Build UID save their plan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{ "agent", "railpack", "dockerfile" }) |planner| {
        var in = try inputs(a, planner);
        try expect(j.path(try spec.steps(a, in), "build_plan.savePlan") == .null);
        try j.set(a, field(&in.build, "metadata"), "uid", uid);
        const dockerfile = j.eq(planner, "dockerfile");
        const save = j.path(try spec.steps(a, in), "build_plan.savePlan");
        if (dockerfile) {
            try expect(save == .null);
        } else {
            try expectEqualStrings(in.image, j.str(save, "repository"));
            try expectEqualStrings("aigo-plan-" ++ uid, j.str(save, "tag"));
        }
        in.saved_plan = digest;
        const steps = try spec.steps(a, in);
        try expect(j.path(steps, "build_plan.savePlan") == .null);
        try expect((j.get(steps, "plan") == .null) == dockerfile);
        try expect((j.get(steps, "saved_plan") == .null) == dockerfile);
    }
}

test "gateway Dockerfile location follows the planner, frontend options are sorted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{ "dockerfile", "agent" }) |planner| {
        var in = try inputs(a, planner);
        const source = field(&in.build, "spec.source");
        try j.set(a, source, "contextDir", "/api/");
        try j.set(a, source, "dockerfile", "docker/Dockerfile.prod");
        try j.set(a, &in.builder, "frontend", .{
            .type = "gateway.v0",
            .source = "docker/dockerfile:1",
            .opts = .{ .z = "last", .a = "first" },
        });
        const steps = try spec.steps(a, in);
        const builds = j.items(j.path(steps, "build_plan.builds"));
        try expect(builds.len == 1);
        const command = j.get(builds[0], "command");
        try expect(contains(command, "context=/workspace/src/api"));
        try expect(contains(command, "gateway.v0") and contains(command, "source=docker/dockerfile:1"));
        const repo = j.eq(planner, "dockerfile");
        try expect(contains(command, if (repo) "dockerfile=/workspace/src/api/docker" else "dockerfile=/workspace/plan"));
        try expect(contains(command, if (repo) "filename=Dockerfile.prod" else "filename=Dockerfile"));
        const words = j.items(command);
        try expectEqualStrings("a=first", j.text(words[words.len - 3]));
        try expectEqualStrings("z=last", j.text(words[words.len - 1]));
    }
}

test "invalid run metadata, revisions, URLs, variable names, planners, and missing tags fail closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{ "uid", "namespace", "name" }) |key| {
        var in = try inputs(a, "dockerfile");
        _ = field(&in.run, "metadata").object.orderedRemove(key);
        try expectError(error.Metadata, spec.job(a, in));
    }
    var in = try inputs(a, "dockerfile");
    try j.set(a, field(&in.run, "metadata"), "name", &@as([64]u8, @splat('a')));
    try expectError(error.Name, spec.job(a, in));
    try j.set(a, field(&in.run, "metadata"), "name", &@as([63]u8, @splat('a')));
    _ = try spec.job(a, in);
    in.tags = &.{};
    try expectError(error.NoTags, spec.job(a, in));
    in = try archive(a);
    try j.set(a, field(&in.run, "spec"), "revision", sha);
    try expectError(error.Revision, spec.job(a, in));
    in = try inputs(a, "dockerfile");
    for ([_]S{ digest, "main" }) |revision| {
        try j.set(a, field(&in.run, "spec"), "revision", revision);
        try expectError(error.Revision, spec.job(a, in));
    }
    try j.set(a, field(&in.run, "spec"), "revision", sha);
    for ([_]S{ "ext::sh -c id", "file:///etc", "/srv/git/api", "--upload-pack=id" }) |url| {
        field(&in.build, "spec.source").* = try git(a, url);
        if (spec.job(a, in)) |_| return error.UnexpectedRepository else |err| {
            try expect(err == error.UnsupportedScheme or err == error.IncompleteRepository or err == error.InvalidHost);
        }
    }
    in = try inputs(a, "railpack");
    try j.set(a, field(&in.build, "spec"), "env", .{.{ .name = "$(HOME)", .value = "ignored" }});
    try expectError(error.InvalidVariable, spec.job(a, in));
    in = try inputs(a, "dockerfile");
    try j.set(a, &in.builder, "type", "invalid");
    try expectError(error.InvalidPlanner, spec.job(a, in));
    try j.set(a, &in.builder, "type", "dockerfile");
    try j.set(a, field(&in.builder, "frontend"), "type", "invalid");
    try expectError(error.InvalidFrontend, spec.job(a, in));
}

test "URL stays positional, kubelet literals are escaped and OCI annotations use canonical repo keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "agent");
    field(&in.build, "spec.source").* = try git(a, "https://user@GitHub.com/acme/a$(id)b.git");
    try j.set(a, field(&in.builder, "agent.model"), "baseUrl", "https://api.example/$(HOME)");
    in.registry_ca = "$(HOME)";
    const job = try spec.job(a, in);
    const pod = podOf(job);
    const fetch = named(j.get(pod, "initContainers"), "fetch");
    try expectEqualStrings(@embedFile("fetch.sh"), j.text(j.items(j.get(fetch, "command"))[2]));
    try expectEqualStrings("https://user@GitHub.com/acme/a$$(id)b.git", j.text(j.items(j.get(fetch, "args"))[0]));
    const build = j.items(j.get(try planOf(a, job), "builds"))[0];
    try expectEqualStrings("https://github.com/acme/a$(id)b", j.str(j.path(build, "output.annotations"), "org.opencontainers.image.source"));
    try expect(contains(j.get(planContainer(pod), "args"), "https://api.example/$$(HOME)"));
    const env = j.get(named(j.get(pod, "containers"), "build"), "env");
    try expectEqualStrings("$$(HOME)", j.str(named(env, "AIGO_REGISTRY_CA"), "value"));
}

test "node placement, timeouts, resource merging, and clamping apply to the intended containers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = try inputs(a, "railpack");
    in.memory_request = "1Gi";
    in.memory_limit = "256Mi";
    in.node_selector = try j.from(a, .{ .@"builder.aigo.dev/builds" = "true" });
    in.tolerations = try j.from(a, .{.{
        .key = "builder.aigo.dev/builds",
        .operator = "Equal",
        .value = "true",
        .effect = "NoSchedule",
    }});
    in.ttl_seconds = 240;
    in.deadline_seconds = 345;
    try j.set(a, field(&in.builder, "railpack"), "resources", .{ .limits = .{ .cpu = 2 } });
    const job = try spec.job(a, in);
    const pod = podOf(job);
    try expect(j.int(j.path(job, "spec.activeDeadlineSeconds"), 0) == 345);
    try expect(j.int(j.path(job, "spec.ttlSecondsAfterFinished"), 0) == 240);
    try expectJson(a, in.node_selector, j.get(pod, "nodeSelector"));
    try expectJson(a, in.tolerations, j.get(pod, "tolerations"));
    for ([_]S{ "initContainers", "containers" }) |group| {
        for (j.items(j.get(pod, group))) |entry| {
            try expectEqualStrings("256Mi", j.text(j.path(entry, "resources.requests.memory")));
            try expectEqualStrings("256Mi", j.text(j.path(entry, "resources.limits.memory")));
            const expected: S = if (j.eq(j.str(entry, "name"), "plan")) "2" else "";
            try expectEqualStrings(expected, j.text(j.path(entry, "resources.limits.cpu")));
        }
    }
    in.node_selector = j.obj();
    in.tolerations = j.arr(a);
    try j.set(a, field(&in.builder, "railpack"), "resources", .{ .limits = .{ .memory = "2Gi" } });
    const custom = podOf(try spec.job(a, in));
    try expect(!custom.object.contains("nodeSelector") and !custom.object.contains("tolerations"));
    try expectJson(a, try j.from(a, .{ .limits = .{ .memory = "2Gi" } }), j.get(planContainer(custom), "resources"));
}

test {
    _ = @import("fetch_tests.zig");
}

test "largest admitted Railpack builds fit annotation and single argument limits" {
    for ([_]S{ "\u{1d54f}", "\"", "\\", "\x01" }) |filler| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var in = try inputs(a, "railpack");
        const url = "https://github.com/acme/" ++ @as([2048 - 30]u8, @splat('a'));
        const source = field(&in.build, "spec.source");
        source.* = try git(a, url);
        try j.set(a, source, "contextDir", &@as([1024]u8, @splat('c')));
        var env = j.arr(a);
        for (0..128) |i| {
            try j.append(&env, try j.from(a, .{ .name = try j.fmt(a, "A{d:0>127}", .{i}), .value = "" }));
        }
        try j.put(a, field(&in.build, "spec"), "env", env);
        const key_suffix = try std.mem.join(a, "", &@as([125]S, @splat(filler)));
        const value = try std.mem.join(a, "", &@as([512]S, @splat(filler)));
        var opts = j.obj();
        for (0..32) |i| {
            const key = try j.fmt(a, "{d:0>3}{s}", .{ i, key_suffix });
            try j.put(a, &opts, key, j.string(value));
        }
        try j.put(a, field(&in.builder, "frontend"), "opts", opts);
        var tags: [9]S = undefined;
        for (&tags, 0..) |*tag, i| tag.* = try j.fmt(a, "{d}{s}", .{ i, &@as([127]u8, @splat('t')) });
        in.tags = &tags;
        in.image = "registry.internal/" ++ @as([512 - 18]u8, @splat('i'));
        const job = try spec.job(a, in);
        const first = j.items(j.get(try planOf(a, job), "builds"))[0];
        for (j.items(j.get(first, "command"))) |word| {
            if (std.mem.endsWith(u8, j.text(word), value)) break;
        } else return error.MissingOption;
        const annotations = j.path(job, "spec.template.metadata.annotations");
        var size: usize = 0;
        for (annotations.object.keys(), annotations.object.values()) |key, v| size += key.len + j.text(v).len;
        try expect(size < 256 * 1024);
        for ([_]S{ "initContainers", "containers" }) |group| {
            for (j.items(j.get(podOf(job), group))) |step| {
                for ([_]S{ "command", "args" }) |key| {
                    for (j.items(j.get(step, key))) |word| try expect(j.text(word).len < 128 * 1024);
                }
            }
        }
    }
}
