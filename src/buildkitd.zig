//! The daemon runs in the controller's namespace. The tenant Namespace owns
//! all three objects and is the only source admitted by the ingress rule.
const std = @import("std");
const j = @import("json.zig");
const core = @import("core.zig");
const pod = @import("buildkitd/pod.zig");
const quantity = @import("buildkitd/quantity.zig");
const A = j.A;
const S = j.S;
const V = j.V;

pub const Resources = pod.Resources;
pub const Inputs = pod.Inputs;
pub const APP = pod.APP;
pub const PORT = pod.PORT;
pub const REGISTRY_CA_SECRET = pod.REGISTRY_CA_SECRET;
pub const REGISTRY_CA_DIR = pod.REGISTRY_CA_DIR;
pub const tlsSecret = pod.tlsSecret;
pub const within = pod.within;
pub const exceeds = quantity.exceeds;
pub const times = quantity.times;

const ca_key = core.group ++ "/registry-ca-hash";
const hash_key = core.group ++ "/spec-hash";

pub fn cacheClaim(a: A, namespace: S) !S {
    return j.fmt(a, "cache-{s}-0", .{try core.daemonName(a, namespace)});
}

pub fn owner(a: A, namespace: S, uid: S) !V {
    return j.from(a, .{
        .apiVersion = "v1",
        .blockOwnerDeletion = false,
        .kind = "Namespace",
        .name = namespace,
        .uid = uid,
    });
}

pub fn ofDeletedNamespace(meta: V, uid: S) bool {
    for (j.items(j.get(meta, "ownerReferences"))) |ref| {
        if (j.eq(j.str(ref, "kind"), "Namespace") and
            j.eq(j.str(ref, "apiVersion"), "v1") and
            !j.eq(j.str(ref, "uid"), uid)) return true;
    }
    return false;
}

pub fn trustsRegistryCa(a: A, set: V, registry_ca: ?S) !bool {
    const ca = registry_ca orelse return true;
    const template = j.path(set, "spec.template");
    for (j.items(j.path(template, "spec.volumes"))) |volume| {
        if (j.eq(j.str(volume, "name"), REGISTRY_CA_SECRET)) {
            const hash = j.str(j.path(template, "metadata.annotations"), ca_key);
            return j.eq(hash, try core.sha256(a, ca));
        }
    }
    return false;
}

const Labels = struct {
    @"app.kubernetes.io/managed-by": ?S = null,
    @"app.kubernetes.io/name": S = APP,
    @"builder.aigo.dev/namespace": S,
};

fn selector(in: Inputs) Labels {
    return .{ .@"builder.aigo.dev/namespace" = in.namespace };
}

fn labels(in: Inputs) Labels {
    var result = selector(in);
    result.@"app.kubernetes.io/managed-by" = core.manager;
    return result;
}

fn metadata(a: A, in: Inputs, name: S, hash: ?S) !V {
    const annotations: ?V = if (hash) |value| blk: {
        var map = j.obj();
        try j.put(a, &map, hash_key, j.string(value));
        break :blk map;
    } else null;
    return j.from(a, .{
        .annotations = annotations,
        .labels = labels(in),
        .name = name,
        .namespace = in.daemon_namespace,
        .ownerReferences = .{try owner(a, in.namespace, in.uid)},
    });
}

pub fn service(a: A, in: Inputs) !V {
    return j.from(a, .{
        .apiVersion = "v1",
        .kind = "Service",
        .metadata = try metadata(a, in, try core.daemonName(a, in.namespace), null),
        .spec = .{
            .clusterIP = "None",
            .ports = .{.{ .name = "grpc", .port = PORT }},
            .selector = selector(in),
        },
    });
}

pub fn networkPolicy(a: A, in: Inputs) !V {
    const source = .{
        .namespaceSelector = .{
            .matchLabels = .{ .@"kubernetes.io/metadata.name" = in.namespace },
        },
    };
    return j.from(a, .{
        .apiVersion = "networking.k8s.io/v1",
        .kind = "NetworkPolicy",
        .metadata = try metadata(a, in, try core.daemonName(a, in.namespace), null),
        .spec = .{
            .ingress = .{.{
                .from = .{source},
                .ports = .{.{ .port = PORT, .protocol = "TCP" }},
            }},
            .podSelector = .{ .matchLabels = selector(in) },
            .policyTypes = .{"Ingress"},
        },
    });
}

pub fn statefulSet(a: A, in: Inputs) !V {
    const name = try core.daemonName(a, in.namespace);
    const claim = .{
        .apiVersion = "v1",
        .kind = "PersistentVolumeClaim",
        .metadata = .{ .name = "cache" },
        .spec = .{
            .accessModes = .{"ReadWriteOnce"},
            .resources = .{ .requests = .{ .storage = in.cache_size } },
            .storageClassName = in.storage_class,
        },
    };
    var spec = try j.from(a, .{
        .persistentVolumeClaimRetentionPolicy = .{ .whenDeleted = "Delete", .whenScaled = "Retain" },
        .podManagementPolicy = "Parallel",
        .replicas = in.replicas,
        .selector = .{ .matchLabels = selector(in) },
        .serviceName = name,
        .template = .{
            .metadata = .{ .labels = labels(in) },
            .spec = try pod.render(a, in),
        },
        .volumeClaimTemplates = .{claim},
    });

    // Registry CA rotation rolls the Pod without replacing the cache-bearing set.
    const hash = try core.sha256(a, try j.encode(a, spec));
    if (in.registry_ca) |ca| {
        const template_meta = spec.object.getPtr("template").?.object.getPtr("metadata").?;
        var annotations = j.obj();
        try j.put(a, &annotations, ca_key, j.string(try core.sha256(a, ca)));
        try j.put(a, template_meta, "annotations", annotations);
    }
    return j.from(a, .{
        .apiVersion = "apps/v1",
        .kind = "StatefulSet",
        .metadata = try metadata(a, in, name, hash),
        .spec = spec,
    });
}

pub const Daemon = struct {
    service: V,
    stateful_set: V,
    network_policy: V,
};

pub fn daemon(a: A, in: Inputs) !Daemon {
    return .{
        .service = try service(a, in),
        .stateful_set = try statefulSet(a, in),
        .network_policy = try networkPolicy(a, in),
    };
}

const example = Inputs{
    .namespace = "team-a",
    .uid = "0b9c2f4e-team-a",
    .daemon_namespace = "builder-system",
    .image = "docker.io/moby/buildkit:v0.34.2",
};

test "daemon matches the adapted Service, StatefulSet and NetworkPolicy golden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const objects = try daemon(a, example);
    const actual = [_]V{ objects.service, objects.stateful_set, objects.network_policy };
    const encoded = try std.json.Stringify.valueAlloc(a, actual, .{ .whitespace = .indent_2 });
    try std.testing.expectEqualStrings(@embedFile("buildkitd/buildkitd.json"), try j.fmt(a, "{s}\n", .{encoded}));
}

test "a recreated tenant does not inherit an old daemon, service or policy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const objects = try daemon(a, example);
    for ([_]V{ objects.service, objects.stateful_set, objects.network_policy }) |object| {
        const meta = j.get(object, "metadata");
        try std.testing.expect(!ofDeletedNamespace(meta, example.uid));
        try std.testing.expect(ofDeletedNamespace(meta, "replacement-uid"));
    }
    const unrelated = try j.from(a, .{ .ownerReferences = .{
        .{ .apiVersion = "v1", .kind = "Pod", .uid = "other" },
        .{ .apiVersion = "example/v1", .kind = "Namespace", .uid = "other" },
    } });
    try std.testing.expect(!ofDeletedNamespace(unrelated, example.uid));
    try std.testing.expect(!ofDeletedNamespace(j.obj(), example.uid));
}

test "tenant names bind ingress, selectors, TLS and the cache even for long namespaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = example;
    in.namespace = "team-with-a-long-namespace-that-needs-a-hashed-daemon-name";
    const objects = try daemon(a, in);
    const name = try core.daemonName(a, in.namespace);
    try std.testing.expectEqualStrings(try j.fmt(a, "cache-{s}-0", .{name}), try cacheClaim(a, in.namespace));
    const volumes = j.items(j.path(objects.stateful_set, "spec.template.spec.volumes"));
    const secret = j.path(volumes[1], "secret");
    try std.testing.expectEqualStrings(try tlsSecret(a, in.namespace), j.str(secret, "secretName"));
    try std.testing.expectEqualStrings(try j.fmt(a, "{s}-tls", .{name}), j.str(secret, "secretName"));
    try std.testing.expectEqual(0o400, j.int(j.get(secret, "defaultMode"), -1));
    try std.testing.expectEqual(3, j.items(j.get(secret, "items")).len);
    const target = j.path(objects.service, "spec.selector");
    try std.testing.expectEqualStrings(in.namespace, j.str(target, "builder.aigo.dev/namespace"));
    try std.testing.expect(j.equal(target, j.path(objects.stateful_set, "spec.selector.matchLabels")));
    try std.testing.expect(j.equal(target, j.path(objects.network_policy, "spec.podSelector.matchLabels")));
    const ingress = j.items(j.path(objects.network_policy, "spec.ingress"));
    try std.testing.expectEqual(1, ingress.len);
    const sources = j.items(j.get(ingress[0], "from"));
    try std.testing.expectEqual(1, sources.len);
    const match = j.path(sources[0], "namespaceSelector.matchLabels");
    try std.testing.expectEqualStrings(in.namespace, j.str(match, "kubernetes.io/metadata.name"));
    try std.testing.expect(j.get(sources[0], "podSelector") == .null);
}

fn specHash(set: V) S {
    return j.str(j.path(set, "metadata.annotations"), hash_key);
}

test "CA rotation changes the Pod annotation alone and trust requires a matching volume and hash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unset = try statefulSet(a, example);
    var in = example;
    in.registry_ca = "first";
    var first = try statefulSet(a, in);
    in.registry_ca = "second";
    const second = try statefulSet(a, in);
    try std.testing.expectEqualStrings(specHash(unset), specHash(first));
    try std.testing.expectEqualStrings(specHash(first), specHash(second));
    try std.testing.expect(j.path(unset, "spec.template.metadata.annotations") == .null);
    try std.testing.expect(try trustsRegistryCa(a, unset, null));
    try std.testing.expect(!try trustsRegistryCa(a, unset, "first"));
    try std.testing.expect(try trustsRegistryCa(a, first, "first"));
    try std.testing.expect(!try trustsRegistryCa(a, first, "second"));
    try std.testing.expect(try trustsRegistryCa(a, second, "second"));
    try std.testing.expectEqualStrings(
        try core.sha256(a, "second"),
        j.str(j.path(second, "spec.template.metadata.annotations"), "builder.aigo.dev/registry-ca-hash"),
    );
    const template = first.object.getPtr("spec").?.object.getPtr("template").?;
    try j.put(a, template.object.getPtr("spec").?, "volumes", j.arr(a));
    try std.testing.expect(!try trustsRegistryCa(a, first, "first"));
    try std.testing.expect(try trustsRegistryCa(a, first, null));
}

test "sandbox and storage settings survive scale to zero and retain isolation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = example;
    in.replicas = 0;
    in.runtime_class = "kata";
    in.cache_size = "40Gi";
    in.storage_class = "fast";
    in.config_map = "daemon-config";
    in.concurrent = 2;
    in.resources = .{ .cpu_limit = "50m", .memory_limit = "128Mi" };
    const set = try statefulSet(a, in);
    const spec = j.get(set, "spec");
    try std.testing.expectEqual(0, j.int(j.get(spec, "replicas"), -1));
    const claim = j.items(j.get(spec, "volumeClaimTemplates"))[0];
    try std.testing.expectEqualStrings("fast", j.text(j.path(claim, "spec.storageClassName")));
    try std.testing.expectEqualStrings("40Gi", j.text(j.path(claim, "spec.resources.requests.storage")));
    const template = j.path(spec, "template.spec");
    try std.testing.expectEqualStrings("kata", j.str(template, "runtimeClassName"));
    for ([_]S{ "hostUsers", "automountServiceAccountToken", "enableServiceLinks" }) |key| {
        try std.testing.expect(j.equal(j.get(template, key), .{ .bool = false }));
    }
    const config = j.items(j.get(template, "volumes"))[0];
    try std.testing.expectEqualStrings("daemon-config", j.text(j.path(config, "configMap.name")));
    const container = j.items(j.get(template, "containers"))[0];
    try std.testing.expect(j.path(container, "securityContext.privileged") == .null);
    const resources = j.get(container, "resources");
    try std.testing.expectEqualStrings("100m", j.text(j.path(resources, "limits.cpu")));
    try std.testing.expectEqualStrings("256Mi", j.text(j.path(resources, "limits.memory")));
    try std.testing.expect(j.equal(j.get(resources, "requests"), j.get(resources, "limits")));
}

test "placement hashes ignore object key order and empty placement, preserving the caller's data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = example;
    in.node_selector = j.obj();
    in.tolerations = j.arr(a);
    const empty = try statefulSet(a, in);
    try std.testing.expect(j.equal(empty, try statefulSet(a, example)));

    in.node_selector = try j.from(a, .{ .pool = "build", .arch = "arm64" });
    in.tolerations = try j.from(a, .{.{ .operator = "Exists", .key = "build", .effect = "NoSchedule" }});
    const placed = try statefulSet(a, in);
    try std.testing.expect(!j.eq(specHash(empty), specHash(placed)));
    try std.testing.expect(j.equal(in.node_selector, j.path(placed, "spec.template.spec.nodeSelector")));
    try std.testing.expect(j.equal(in.tolerations, j.path(placed, "spec.template.spec.tolerations")));
    try std.testing.expectEqualStrings("pool", in.node_selector.object.keys()[0]);
    try std.testing.expectEqualStrings("operator", j.items(in.tolerations)[0].object.keys()[0]);

    in.node_selector = try j.from(a, .{ .arch = "arm64", .pool = "build" });
    in.tolerations = try j.from(a, .{.{ .effect = "NoSchedule", .key = "build", .operator = "Exists" }});
    try std.testing.expectEqualStrings(specHash(placed), specHash(try statefulSet(a, in)));
    in.node_selector = try j.from(a, .{ .pool = true });
    try std.testing.expectError(error.InvalidNodeSelector, statefulSet(a, in));
    in.node_selector = .null;
    in.tolerations = try j.from(a, .{.{ .tolerationSeconds = "forever" }});
    try std.testing.expectError(error.InvalidTolerations, statefulSet(a, in));
}
