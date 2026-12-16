const std = @import("std");
const j = @import("../json.zig");
const cli = @import("../cli.zig");
const buildkitd = @import("../buildkitd.zig");
const decide = @import("../decide.zig");
const registry = @import("../registry.zig");
const github = @import("../github.zig");
const ImageExport = @import("../image_export.zig");
const S = j.S;
const V = j.V;
const A = j.A;

const default_buildkit = "docker.io/moby/buildkit:v0.34.2@sha256:c5f8862f52499773af85bc07695b2379ef08e8002352b0df2c4864c91d78dabe";
pub const usage = "Usage: aigo-builder controller --namespace <namespace> --default-registry <host> --registry-token-key <namespace/name> --job-image <image> [options]";
pub const flags = [_]cli.Flag{
    .{ .name = "namespace", .env = "POD_NAMESPACE" },
    .{ .name = "default-registry", .env = "AIGO_BUILDER_DEFAULT_REGISTRY" },
    .{ .name = "registry-ca", .env = "AIGO_BUILDER_REGISTRY_CA" },
    .{ .name = "registry-ca-key", .env = "AIGO_BUILDER_REGISTRY_CA_KEY", .default = "ca.crt" },
    .{ .name = "registry-http", .env = "AIGO_BUILDER_REGISTRY_HTTP", .default = "false" },
    .{ .name = "registry-token-key", .env = "AIGO_BUILDER_REGISTRY_TOKEN_KEY" },
    .{ .name = "job-image", .env = "AIGO_BUILDER_JOB_IMAGE" },
    .{ .name = "image-gzip-level", .env = ImageExport.gzip_env },
    .{ .name = "max-concurrent-builds", .default = "1" },
    .{ .name = "max-cluster-builds", .default = "1" },
    .{ .name = "buildkitd-pending-grace", .default = "1m" },
    .{ .name = "buildkitd-namespace" },
    .{ .name = "buildkitd-image", .default = default_buildkit },
    .{ .name = "buildkitd-config", .default = "buildkitd" },
    .{ .name = "buildkitd-cache-size", .default = "20Gi" },
    .{ .name = "buildkitd-storage-class" },
    .{ .name = "buildkitd-runtime-class" },
    .{ .name = "buildkitd-cpu-request", .default = "100m" },
    .{ .name = "buildkitd-memory-request", .default = "256Mi" },
    .{ .name = "buildkitd-cpu-limit", .default = "1" },
    .{ .name = "buildkitd-memory-limit", .default = "1Gi" },
    .{ .name = "buildkitd-cpu-max" },
    .{ .name = "buildkitd-memory-max" },
    .{ .name = "build-node-selector", .multiple = true },
    .{ .name = "build-toleration", .multiple = true },
    .{ .name = "buildkitd-idle", .default = "10m" },
    .{ .name = "job-memory-request", .default = "128Mi" },
    .{ .name = "job-memory-limit", .default = "512Mi" },
    .{ .name = "job-deadline", .default = "1h" },
    .{ .name = "job-ttl", .default = "10m" },
    .{ .name = "github-app-secret", .env = "AIGO_BUILDER_GITHUB_APP_SECRET", .default = "github-app" },
    .{ .name = "github-app-grants", .default = "github-app-installations" },
    .{ .name = "namespace-role", .env = "AIGO_BUILDER_NAMESPACE_ROLE" },
    .{ .name = "webhook-addr", .env = "AIGO_BUILDER_WEBHOOK_ADDR" },
    .{ .name = "webhook-path", .default = "/hooks" },
    .{ .name = "webhook-max-body", .default = "1048576" },
    .{ .name = "webhook-rate", .default = "10" },
    .{ .name = "webhook-burst", .default = "50" },
    .{ .name = "once", .switch_flag = true },
};

pub const Settings = struct {
    namespace: S,
    daemon_namespace: S,
    daemon_image: S,
    daemon_config: S,
    cache_size: S,
    storage_class: ?S,
    runtime_class: ?S,
    resources: buildkitd.Resources,
    ceiling: decide.Ceiling,
    memory: decide.JobMemory,
    node_selector: V,
    tolerations: V,
    concurrent: u32,
    max_cluster: u32,
    pending_grace: u64,
    idle_after: u64,
    job_image: S,
    image_export: ImageExport,
    deadline: i64,
    ttl: i32,
    registry: registry.Config,
    github: github.Config,
    namespace_role: ?S,
    webhook_addr: ?S,
    webhook_path: S,
    webhook_max_body: usize,
    webhook_rate: u32,
    webhook_burst: u32,
    once: bool,

    pub fn limits(self: Settings, a: A, namespace: V) !decide.Limits {
        return decide.limits(a, j.path(namespace, "metadata.annotations"), self.concurrent, self.resources, self.memory, self.ceiling);
    }
};

pub fn parse(a: A, env: *const std.process.Environ.Map, args: []const S) !Settings {
    const opts = try cli.Options.parse(a, env, args, &flags);
    const ns = try opts.required("namespace");
    const host = try opts.required("default-registry");
    const token_key = try opts.secretRef("registry-token-key");
    const ca_ref = if (opts.optional("registry-ca") != null) try opts.secretRef("registry-ca") else null;
    const job_image = try opts.required("job-image");
    const deadline = try opts.duration("job-deadline");
    const ttl = try opts.duration("job-ttl");
    if (deadline < std.time.ns_per_s or deadline % std.time.ns_per_s != 0 or ttl % std.time.ns_per_s != 0) return error.InvalidJobDuration;
    const deadline_seconds: i64 = @intCast(deadline / std.time.ns_per_s);

    const resources = buildkitd.Resources{
        .cpu_request = opts.valueOf("buildkitd-cpu-request"),
        .cpu_limit = opts.valueOf("buildkitd-cpu-limit"),
        .memory_request = opts.valueOf("buildkitd-memory-request"),
        .memory_limit = opts.valueOf("buildkitd-memory-limit"),
    };
    const ceiling = decide.Ceiling{ .cpu = opts.valueOf("buildkitd-cpu-max"), .memory = opts.valueOf("buildkitd-memory-max") };
    const memory = decide.JobMemory{ .request = opts.valueOf("job-memory-request"), .limit = opts.valueOf("job-memory-limit") };
    const quantities = [_]S{
        memory.request,
        memory.limit,
        resources.cpu_request,
        resources.cpu_limit,
        resources.memory_request,
        resources.memory_limit,
        opts.valueOf("buildkitd-cache-size"),
    };
    for (quantities) |v| _ = try buildkitd.times(a, v, 1);
    for ([_]S{ "cpu", "memory" }, [_]S{ ceiling.cpu, ceiling.memory }, [_]S{ resources.cpu_request, resources.memory_request }) |key, max, request| {
        if (max.len == 0) continue;
        _ = try buildkitd.times(a, max, 1);
        if (buildkitd.exceeds(request, max)) {
            std.debug.print("--buildkitd-{s}-max={s} is below --buildkitd-{s}-request={s}\n", .{ key, max, key, request });
            return error.CeilingBelowRequest;
        }
    }
    var labels = j.obj();
    for (opts.all("build-node-selector")) |label| {
        const key, const value = std.mem.cutScalar(u8, label, '=') orelse return error.InvalidNodeSelector;
        if (key.len == 0) return error.InvalidNodeSelector;
        try j.put(a, &labels, key, j.string(value));
    }
    var tolerations = j.arr(a);
    for (opts.all("build-toleration")) |toleration| {
        const value = j.parse(a, toleration) catch return error.InvalidToleration;
        if (value != .object) return error.InvalidToleration;
        for ([_]S{ "key", "operator", "value", "effect" }) |k| if (j.get(value, k) != .null and j.get(value, k) != .string) return error.InvalidToleration;
        if (j.get(value, "tolerationSeconds") != .null and j.get(value, "tolerationSeconds") != .integer) return error.InvalidToleration;
        try j.append(&tolerations, value);
    }
    return .{
        .namespace = ns,
        .daemon_namespace = opts.optional("buildkitd-namespace") orelse ns,
        .daemon_image = opts.valueOf("buildkitd-image"),
        .daemon_config = opts.valueOf("buildkitd-config"),
        .cache_size = opts.valueOf("buildkitd-cache-size"),
        .storage_class = opts.optional("buildkitd-storage-class"),
        .runtime_class = opts.optional("buildkitd-runtime-class"),
        .resources = resources,
        .ceiling = ceiling,
        .memory = memory,
        .node_selector = labels,
        .tolerations = tolerations,
        .concurrent = try opts.number("max-concurrent-builds"),
        .max_cluster = try opts.number("max-cluster-builds"),
        .pending_grace = try opts.duration("buildkitd-pending-grace"),
        .idle_after = try opts.duration("buildkitd-idle"),
        .job_image = job_image,
        .image_export = try ImageExport.parse(opts.optional("image-gzip-level")),
        .deadline = deadline_seconds,
        .ttl = @intCast(@min(ttl / std.time.ns_per_s, std.math.maxInt(i32))),
        .registry = .{
            .namespace = ns,
            .default_registry = host,
            .token_key = token_key,
            .ca_ref = ca_ref,
            .ca_key = opts.valueOf("registry-ca-key"),
            .plain_http = try opts.boolean("registry-http"),
            .job_deadline_seconds = deadline_seconds,
        },
        .github = .{
            .namespace = ns,
            .secret = opts.valueOf("github-app-secret"),
            .grants = opts.valueOf("github-app-grants"),
        },
        .namespace_role = opts.optional("namespace-role"),
        .webhook_addr = opts.optional("webhook-addr"),
        .webhook_path = opts.valueOf("webhook-path"),
        .webhook_max_body = try opts.number("webhook-max-body"),
        .webhook_rate = try opts.number("webhook-rate"),
        .webhook_burst = try opts.number("webhook-burst"),
        .once = try opts.boolean("once"),
    };
}

test "controller defaults, placement and explicit limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("POD_NAMESPACE", "system");
    try env.put("AIGO_BUILDER_DEFAULT_REGISTRY", "registry:5000");
    try env.put("AIGO_BUILDER_REGISTRY_TOKEN_KEY", "registry/signing");
    try env.put("AIGO_BUILDER_JOB_IMAGE", "job:dev");
    const settings = try parse(a, &env, &.{ "--build-node-selector=worker=build", "--build-toleration", "{\"operator\":\"Exists\"}", "--once" });
    try std.testing.expectEqual(3600, settings.deadline);
    try std.testing.expectEqual(600, settings.ttl);
    try std.testing.expectEqualStrings("system", settings.daemon_namespace);
    try std.testing.expectEqualStrings("build", j.str(settings.node_selector, "worker"));
    try std.testing.expectEqual(1, j.items(settings.tolerations).len);
    try std.testing.expect(settings.once);
    try std.testing.expect(settings.image_export.gzip_level == null);
    try env.put(ImageExport.gzip_env, "1");
    try std.testing.expectEqual(1, (try parse(a, &env, &.{})).image_export.gzip_level.?);
    try std.testing.expectEqual(3, (try parse(a, &env, &.{"--image-gzip-level=3"})).image_export.gzip_level.?);
    try std.testing.expectError(error.InvalidImageGzipLevel, parse(a, &env, &.{"--image-gzip-level=10"}));
    try std.testing.expectError(error.InvalidJobDuration, parse(a, &env, &.{"--job-deadline=0s"}));
    try std.testing.expectError(error.InvalidJobDuration, parse(a, &env, &.{"--job-ttl=0.5s"}));
    try std.testing.expectError(error.InvalidSecretReference, parse(a, &env, &.{"--registry-ca=bad"}));
    try std.testing.expectError(error.InvalidToleration, parse(a, &env, &.{"--build-toleration=[]"}));
}
