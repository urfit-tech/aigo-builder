const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const quantity = @import("quantity.zig");
const A = j.A;
const S = j.S;
const V = j.V;

pub const APP = "buildkitd";
pub const PORT = 1234;
pub const REGISTRY_CA_SECRET = "registry-ca";
pub const REGISTRY_CA_DIR = "/etc/buildkit-registry-ca";
const socket = "unix:///run/buildkit/buildkitd.sock";

/// Per-build quantities. An empty string represents an unset resource.
pub const Resources = struct {
    cpu_request: S = "100m",
    memory_request: S = "256Mi",
    cpu_limit: S = "1",
    memory_limit: S = "1Gi",
};

pub const Inputs = struct {
    namespace: S,
    uid: S,
    daemon_namespace: S,
    image: S,
    config_map: S = "buildkitd",
    cache_size: S = "20Gi",
    storage_class: ?S = null,
    runtime_class: ?S = null,
    resources: Resources = .{},
    concurrent: u32 = 1,
    registry_ca: ?S = null,
    node_selector: V = .null,
    tolerations: V = .null,
    replicas: u1 = 1,
};

pub fn tlsSecret(a: A, namespace: S) !S {
    return j.fmt(a, "{s}-tls", .{try core.daemonName(a, namespace)});
}

pub fn within(request: S, limit: S) S {
    return if (quantity.exceeds(request, limit)) limit else request;
}

const Quantities = struct { cpu: ?S, memory: ?S };
const Requirements = struct { limits: ?Quantities, requests: ?Quantities };

fn scale(a: A, value: S, count: u32) !?S {
    if (value.len == 0) return null;
    return quantity.times(a, value, count) catch |err| switch (err) {
        error.InvalidQuantity => value,
        else => return err,
    };
}

fn quantities(a: A, cpu: S, memory: S, count: u32) !?Quantities {
    if (cpu.len == 0 and memory.len == 0) return null;
    return .{
        .cpu = try scale(a, cpu, count),
        .memory = try scale(a, memory, count),
    };
}

fn requirements(a: A, resources: Resources, concurrent: u32) !Requirements {
    const count = @max(1, concurrent);
    return .{
        .limits = try quantities(a, resources.cpu_limit, resources.memory_limit, count),
        .requests = try quantities(
            a,
            within(resources.cpu_request, resources.cpu_limit),
            within(resources.memory_request, resources.memory_limit),
            count,
        ),
    };
}

const start =
    \\if iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; then
    \\  echo "RUN steps: TCP MSS clamped to the route MTU (eth0: $(cat /sys/class/net/eth0/mtu))"
    \\else
    \\  echo 'warning: cannot clamp the TCP MSS of RUN steps; they may hang where the Pod MTU is under 1500' >&2
    \\fi
    \\exec buildkitd "$@"
;

const probe = .{ .command = .{ "buildctl", "--addr", socket, "debug", "workers" } };

// runc uses session keyrings and the bridge plugin writes net.ipv4.ip_forward.
// These capabilities are scoped to the Pod's user namespace by hostUsers=false.
const security_context = .{
    .appArmorProfile = .{ .type = "Unconfined" },
    .capabilities = .{ .add = .{ "SYS_ADMIN", "NET_ADMIN", "SYS_PTRACE" } },
    .procMount = "Unmasked",
    .seccompProfile = .{ .type = "Unconfined" },
};

const volume_mounts = .{
    .{ .mountPath = "/etc/buildkit", .name = "config", .readOnly = true },
    .{ .mountPath = "/certs", .name = "certs", .readOnly = true },
    .{ .mountPath = REGISTRY_CA_DIR, .name = REGISTRY_CA_SECRET, .readOnly = true },
    .{ .mountPath = "/var/lib/buildkit", .name = "cache" },
};

const cert_items = .{
    .{ .key = "ca.pem", .path = "ca.pem" },
    .{ .key = "cert.pem", .path = "cert.pem" },
    .{ .key = "key.pem", .path = "key.pem" },
};

const KeyOrder = struct {
    keys: []const S,

    pub fn lessThan(self: KeyOrder, left: usize, right: usize) bool {
        return std.mem.lessThan(u8, self.keys[left], self.keys[right]);
    }
};

fn selector(value: V) !?V {
    if (value == .null) return null;
    if (value != .object) return error.InvalidNodeSelector;
    if (value.object.count() == 0) return null;
    for (value.object.values()) |label| {
        if (label != .string) return error.InvalidNodeSelector;
    }
    return value;
}

fn tolerations(value: V) !?V {
    if (value == .null) return null;
    if (value != .array) return error.InvalidTolerations;
    if (value.array.items.len == 0) return null;
    for (value.array.items) |item| {
        if (item != .object) return error.InvalidTolerations;
        for (item.object.keys(), item.object.values()) |key, field| {
            if (j.eq(key, "tolerationSeconds")) {
                if (field != .integer) return error.InvalidTolerations;
            } else if (field != .string) return error.InvalidTolerations;
        }
    }
    return value;
}

pub fn render(a: A, in: Inputs) !V {
    var pod = try j.from(a, .{
        .automountServiceAccountToken = false,
        .containers = .{.{
            .args = .{
                "--config=/etc/buildkit/buildkitd.toml",
                "--addr=" ++ socket,
                std.fmt.comptimePrint("--addr=tcp://0.0.0.0:{d}", .{PORT}),
                "--tlscacert=/certs/ca.pem",
                "--tlscert=/certs/cert.pem",
                "--tlskey=/certs/key.pem",
            },
            .command = .{ "/bin/sh", "-c", start, APP },
            .image = in.image,
            .livenessProbe = .{ .exec = probe, .initialDelaySeconds = 10, .periodSeconds = 30 },
            .name = APP,
            .ports = .{.{ .containerPort = PORT, .name = "grpc" }},
            .readinessProbe = .{ .exec = probe, .initialDelaySeconds = 1, .periodSeconds = 2 },
            .resources = try requirements(a, in.resources, in.concurrent),
            .securityContext = security_context,
            .volumeMounts = volume_mounts,
        }},
        .enableServiceLinks = false,
        .hostUsers = false,
        .nodeSelector = try selector(in.node_selector),
        .runtimeClassName = in.runtime_class,
        .tolerations = try tolerations(in.tolerations),
        .volumes = .{
            .{ .configMap = .{ .name = in.config_map }, .name = "config" },
            .{
                .name = "certs",
                .secret = .{
                    .defaultMode = 0o400,
                    .items = cert_items,
                    .secretName = try tlsSecret(a, in.namespace),
                },
            },
            .{
                .name = REGISTRY_CA_SECRET,
                .secret = .{ .optional = true, .secretName = REGISTRY_CA_SECRET },
            },
        },
    });

    // Only placement comes from unordered wire objects. Sort the owned copies
    // so the spec hash is stable across equivalent configuration documents.
    if (pod.object.getPtr("nodeSelector")) |node| {
        node.object.sort(KeyOrder{ .keys = node.object.keys() });
    }
    if (pod.object.getPtr("tolerations")) |list| {
        for (list.array.items) |*item| item.object.sort(KeyOrder{ .keys = item.object.keys() });
    }
    return pod;
}

test "limits and requests scale per build, including lowered limits and idle concurrency" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scaled = try requirements(a, .{}, 3);
    try std.testing.expectEqualStrings("300m", scaled.requests.?.cpu.?);
    try std.testing.expectEqualStrings("768Mi", scaled.requests.?.memory.?);
    try std.testing.expectEqualStrings("3", scaled.limits.?.cpu.?);
    try std.testing.expectEqualStrings("3Gi", scaled.limits.?.memory.?);

    const lowered = Resources{ .cpu_limit = "50m", .memory_limit = "128Mi" };
    for ([_]u32{ 0, 1, 2 }, [_]S{ "50m", "50m", "100m" }, [_]S{ "128Mi", "128Mi", "256Mi" }) |count, cpu, memory| {
        const result = try requirements(a, lowered, count);
        for ([_]Quantities{ result.requests.?, result.limits.? }) |pair| {
            try std.testing.expectEqualStrings(cpu, pair.cpu.?);
            try std.testing.expectEqualStrings(memory, pair.memory.?);
        }
    }
    try std.testing.expectEqualStrings("1G", within("1024Mi", "1G"));
    try std.testing.expectEqualStrings("256Mi", within("256Mi", ""));
}

test "omit unset quantities and preserve invalid input for API validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const values = try requirements(a, .{
        .cpu_limit = "",
        .memory_limit = "invalid",
        .cpu_request = "",
        .memory_request = "",
    }, 2);
    try std.testing.expectEqualStrings("{\"limits\":{\"memory\":\"invalid\"}}", try j.encode(a, values));
}
