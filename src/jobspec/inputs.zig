const std = @import("std");
const j = @import("../json.zig");
const A = j.A;
const V = j.V;
const S = j.S;

pub const Inputs = struct {
    build: V,
    run: V,
    builder: V,
    builder_name: S,
    image: S,
    registry: S,
    tags: []const S,
    buildkit_addr: S,
    job_image: S,
    image_export: @import("../image_export.zig") = .{},
    registry_ca: ?S = null,
    registry_http: bool = false,
    git_secret: ?S = null,
    ssh: bool = false,
    saved_plan: ?S = null,
    review: bool = false,
    tls: bool = true,
    tls_secret: S = "aigo-builder-buildkit-client",
    registry_secret: S = "",
    deadline_seconds: i64 = 3600,
    ttl_seconds: i32 = 600,
    node_selector: V = .null,
    tolerations: V = .null,
    memory_request: S = "128Mi",
    memory_limit: S = "512Mi",

    pub fn revision(in: Inputs) S {
        return j.text(j.path(in.run, "spec.revision"));
    }

    pub fn variables(in: Inputs) []const V {
        return j.items(j.path(in.build, "spec.env"));
    }

    pub fn context(in: Inputs, a: A) !S {
        const dir = std.mem.trim(u8, j.text(j.path(in.build, "spec.source.contextDir")), "/");
        if (dir.len == 0 or j.eq(dir, ".")) return src;
        return j.fmt(a, src ++ "/{s}", .{dir});
    }
};

pub const Planner = enum { dockerfile, railpack, agent };
pub const src = "/workspace/src";
pub const plan = "/workspace/plan";
pub const tls_dir = "/etc/aigo-builder/buildkit";
pub const plan_dir = "/etc/aigo-builder/build-plan";
pub const registry_dir = "/etc/aigo-builder/registry";
pub const model_dir = "/var/run/secrets/aigo.dev/model";
pub const secret_prefix = "AIGO_SECRET_";

pub fn required(object: V, key: S) !S {
    const value = j.str(object, key);
    return if (value.len == 0) error.MissingField else value;
}

fn before(_: void, l: S, r: S) bool {
    return std.mem.lessThan(u8, l, r);
}

pub fn sortedKeys(a: A, fields: V) ![]const S {
    if (fields == .null) return &.{};
    if (fields != .object) return error.ExpectedObject;
    const keys = try a.dupe(S, fields.object.keys());
    std.mem.sort(S, keys, {}, before);
    for (keys) |key| if (j.get(fields, key) != .string) return error.ExpectedString;
    return keys;
}
