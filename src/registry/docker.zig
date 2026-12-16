const std = @import("std");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const core = @import("../core.zig");
const http = @import("../http.zig");
const A = j.A;
const V = j.V;
const S = j.S;

pub const secret_type = "kubernetes.io/dockerconfigjson";
pub const file = ".dockerconfigjson";
const opt_in = core.group ++ "/push-credentials";

pub const Config = struct {
    raw: S,
    value: V,

    pub fn empty() Config {
        return .{ .raw = "{\"auths\":{}}", .value = j.obj() };
    }

    pub fn fromSecret(a: A, secret: V) !Config {
        if (secret == .null) return error.NoPushSecret;
        if (!j.eq(kube.label(secret, opt_in), "true")) return error.PushLabel;
        if (!j.eq(j.str(secret, "type"), secret_type)) return error.PushType;
        const raw = kube.data(a, secret, file) catch return error.PushNoConfig;
        const value = j.parse(a, raw) catch return error.PushNotConfig;
        if (value != .object) return error.PushNotConfig;
        if (value.object.get("auths")) |auths| {
            if (auths != .object) return error.PushNotConfig;
            for (auths.object.values()) |auth| {
                if (auth != .object) return error.PushNotConfig;
                const token = j.get(auth, "registrytoken");
                if (token != .null and token != .string) return error.PushNotConfig;
            }
        }
        return .{ .raw = raw, .value = value };
    }

    pub fn withToken(self: Config, a: A, host: S, token: S) !S {
        var result = j.obj();
        var auths = j.obj();
        var fields = self.value.object.iterator();
        while (fields.next()) |field| {
            if (!j.eq(field.key_ptr.*, "auths")) {
                try j.put(a, &result, field.key_ptr.*, field.value_ptr.*);
                continue;
            }
            var entries = field.value_ptr.object.iterator();
            while (entries.next()) |entry| {
                const key = entry.key_ptr.*;
                const address = if (std.ascii.startsWithIgnoreCase(key, "https://"))
                    key[8..]
                else if (std.ascii.startsWithIgnoreCase(key, "http://"))
                    key[7..]
                else
                    key;
                const authority = address[0 .. std.mem.findScalar(u8, address, '/') orelse address.len];
                if (!std.ascii.eqlIgnoreCase(authority, host))
                    try j.put(a, &auths, key, entry.value_ptr.*);
            }
        }
        try j.set(a, &auths, host, .{ .registrytoken = token });
        try j.put(a, &result, "auths", auths);
        return j.encode(a, result);
    }
};

fn fixture(a: A, raw: S, label: S, kind: S) !V {
    return j.from(a, .{
        .type = kind,
        .metadata = .{ .labels = .{ .@"builder.aigo.dev/push-credentials" = label } },
        .data = .{ .@".dockerconfigjson" = try http.base64(a, raw) },
    });
}

test "push credentials require opt-in, type and a structurally valid Docker config" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.NoPushSecret, Config.fromSecret(a, .null));
    try t.expectError(error.PushLabel, Config.fromSecret(a, try fixture(a, "{}", "false", secret_type)));
    try t.expectError(error.PushType, Config.fromSecret(a, try fixture(a, "{}", "true", "Opaque")));
    var missing = try fixture(a, "{}", "true", secret_type);
    j.remove(&missing, "data");
    try t.expectError(error.PushNoConfig, Config.fromSecret(a, missing));
    for ([_]S{ "[]", "null", "{\"auths\":null}", "{\"auths\":{\"host\":[]}}", "{\"auths\":{\"host\":{\"registrytoken\":false}}}" }) |raw| {
        try t.expectError(error.PushNotConfig, Config.fromSecret(a, try fixture(a, raw, "true", secret_type)));
    }
}

test "merging replaces all aliases of the default host and preserves external fields" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\{"auths":{"http://local:5000/v1/":{"auth":"a"},"https://LOCAL:5000":{"auth":"b"},
        \\ "local:5000":{"registrytoken":"c"},"other":{"auth":"d","extra":[1]}},
        \\ "credHelpers":{"other":"fixture"}}
    ;
    const base = try Config.fromSecret(a, try fixture(a, raw, "true", secret_type));
    try t.expectEqualStrings(raw, base.raw);
    const merged = try j.parse(a, try base.withToken(a, "local:5000", "signed"));
    try t.expect(j.equal(merged, try j.parse(a,
        \\{"auths":{"local:5000":{"registrytoken":"signed"},"other":{"auth":"d","extra":[1]}},
        \\ "credHelpers":{"other":"fixture"}}
    )));
    try t.expectEqualStrings("{\"auths\":{\"host\":{\"registrytoken\":\"t\"}}}", try Config.empty().withToken(a, "host", "t"));
}
