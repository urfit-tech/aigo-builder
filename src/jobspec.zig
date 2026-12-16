const std = @import("std");
const j = @import("json.zig");
const portable = @import("jobspec/steps.zig");
const container = @import("jobspec/container.zig");
const ModelToken = @import("jobspec/environment.zig").ModelToken;
const A = j.A;
const S = j.S;
const V = j.V;

pub const Inputs = @import("jobspec/inputs.zig").Inputs;

pub fn steps(a: A, in: Inputs) !V {
    const resolved = try portable.resolve(a, in);
    // The portable format represents absent steps, resources and tokens as explicit nulls.
    return j.parse(a, try std.json.Stringify.valueAlloc(a, resolved, .{}));
}

fn secretVolume(a: A, name: S, secret: S) !V {
    var source = try j.from(a, .{
        .secretName = secret,
        .defaultMode = 0o440,
        .optional = false,
    });
    if (j.eq(name, "registry-auth")) {
        try j.set(a, &source, "items", .{.{ .key = ".dockerconfigjson", .path = "config.json" }});
    }
    return j.from(a, .{ .name = name, .secret = source });
}

fn volumes(a: A, in: Inputs, token: ?ModelToken) !V {
    var result = j.arr(a);
    for ([_]S{ "workspace", "tmp" }) |name| {
        try j.append(&result, try j.from(a, .{ .name = name, .emptyDir = j.obj() }));
    }
    if (in.git_secret) |secret| try j.append(&result, try secretVolume(a, "git-credentials", secret));
    try j.append(&result, try secretVolume(a, "buildkit-client-tls", in.tls_secret));
    try j.append(&result, try secretVolume(a, "registry-auth", in.registry_secret));
    try j.append(&result, try j.from(a, .{
        .name = "build-plan",
        .downwardAPI = .{ .items = .{.{
            .path = "plan.json",
            .fieldRef = .{ .fieldPath = "metadata.annotations['builder.aigo.dev/build-plan']" },
        }} },
    }));
    if (token) |model| {
        try j.append(&result, try j.from(a, .{
            .name = "model-token",
            .projected = .{
                .defaultMode = 0o440,
                .sources = .{.{ .serviceAccountToken = .{
                    .audience = model.audience,
                    .expirationSeconds = 3600,
                    .path = "token",
                } }},
            },
        }));
    }
    return result;
}

fn podSpec(a: A, in: Inputs, resolved: portable.Steps) !V {
    var init = j.arr(a);
    try j.append(&init, try container.render(a, in, "fetch", resolved.fetch));
    if (resolved.plan) |plan| try j.append(&init, try container.render(a, in, "plan", plan));
    const selector = in.node_selector;
    return j.from(a, .{
        .restartPolicy = "Never",
        .automountServiceAccountToken = false,
        .serviceAccountName = if (resolved.model_token) |model| model.service_account else null,
        .enableServiceLinks = false,
        .securityContext = .{
            .runAsNonRoot = true,
            .runAsUser = 1000,
            .runAsGroup = 1000,
            .fsGroup = 1000,
            .seccompProfile = .{ .type = "RuntimeDefault" },
        },
        .initContainers = init,
        .containers = .{try container.render(a, in, "build", resolved.build)},
        .volumes = try volumes(a, in, resolved.model_token),
        .nodeSelector = if (selector == .object and selector.object.count() > 0) selector else null,
        .tolerations = if (j.items(in.tolerations).len > 0) in.tolerations else null,
    });
}

fn annotations(a: A, resolved: portable.Steps, pod: bool) !V {
    return j.from(a, .{
        .@"builder.aigo.dev/image" = resolved.image,
        .@"builder.aigo.dev/revision" = resolved.revision,
        .@"builder.aigo.dev/saved-plan" = resolved.saved_plan,
        .@"builder.aigo.dev/build-plan" = if (pod) try j.encode(a, resolved.build_plan) else null,
    });
}

pub fn job(a: A, in: Inputs) !V {
    const meta = j.get(in.run, "metadata");
    const name = j.str(meta, "name");
    const namespace = j.str(meta, "namespace");
    const uid = j.str(meta, "uid");
    if (name.len == 0 or namespace.len == 0 or uid.len == 0) return error.Metadata;
    if (name.len > 63) return error.Name;

    // A Pod always connects with client TLS. Review is reserved for Actions.
    var cluster = in;
    cluster.tls = true;
    cluster.review = false;
    const resolved = try portable.resolve(a, cluster);
    const labels = .{
        .@"app.kubernetes.io/managed-by" = "aigo-builder",
        .@"builder.aigo.dev/build" = j.text(j.path(in.run, "spec.buildRef")),
        .@"builder.aigo.dev/builder" = in.builder_name,
        .@"builder.aigo.dev/buildrun" = name,
    };
    return j.from(a, .{
        .apiVersion = "batch/v1",
        .kind = "Job",
        .metadata = .{
            .name = name,
            .namespace = namespace,
            .labels = labels,
            .annotations = try annotations(a, resolved, false),
            .ownerReferences = .{.{
                .apiVersion = "builder.aigo.dev/v1alpha1",
                .kind = "BuildRun",
                .name = name,
                .uid = uid,
                .controller = true,
                .blockOwnerDeletion = true,
            }},
        },
        .spec = .{
            .backoffLimit = 0,
            .activeDeadlineSeconds = in.deadline_seconds,
            .ttlSecondsAfterFinished = in.ttl_seconds,
            .template = .{
                .metadata = .{ .labels = labels, .annotations = try annotations(a, resolved, true) },
                .spec = try podSpec(a, cluster, resolved),
            },
        },
    });
}

test {
    _ = @import("jobspec/tests.zig");
}
