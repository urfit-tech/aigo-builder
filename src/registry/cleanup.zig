const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const http = @import("../http.zig");
const jwt = @import("jwt.zig");
const A = j.A;
const S = j.S;

const manifest = "application/vnd.oci.image.manifest.v1+json";
const docker_manifest = "application/vnd.docker.distribution.manifest.v2+json";
const index = "application/vnd.oci.image.index.v1+json";
const docker_index = "application/vnd.docker.distribution.manifest.list.v2+json";
const accept = manifest ++ ", " ++ docker_manifest ++ ", " ++ index ++ ", " ++ docker_index;

pub const Registry = struct {
    io: std.Io,
    host: S,
    plain_http: bool,
    ca_pem: ?S,
    authorization: S,

    fn send(self: Registry, a: A, method: std.http.Method, repository: S, path: S) !http.Response {
        if (self.host.len == 0 or std.mem.findAny(u8, self.host, "/?#@\\") != null) return error.InvalidRegistryHost;
        const scheme: S = if (self.plain_http) "http" else "https";
        const url = try j.fmt(a, "{s}://{s}/v2/{s}/{s}", .{ scheme, self.host, repository, path });
        return http.request(a, self.io, url, .{
            .method = method,
            .ca_pem = self.ca_pem,
            .headers = &.{
                .{ .name = "Authorization", .value = self.authorization },
                .{ .name = "Accept", .value = accept },
            },
        });
    }
};

fn isIndex(kind: S) bool {
    return j.eq(kind, index) or j.eq(kind, docker_index);
}

fn validTag(tag: S) bool {
    if (tag.len == 0 or tag.len > 128 or tag[0] == '.' or tag[0] == '-') return false;
    for (tag) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') return false;
    return true;
}

fn children(a: A, response: http.Response) ![]const S {
    const body = j.parse(a, response.body) catch return error.ManifestAnswer;
    if (body != .object) return error.ManifestAnswer;
    const kind = j.get(body, "mediaType");
    if (kind != .null and kind != .string) return error.ManifestAnswer;
    const content_type = if (kind == .string) kind.string else response.header("content-type") orelse "";
    const descriptors = body.object.get("manifests") orelse return &.{};
    if (descriptors != .array) return error.ManifestAnswer;
    var result: std.ArrayList(S) = .empty;
    for (j.items(descriptors)) |child| {
        const media = j.get(child, "mediaType");
        const digest = j.str(child, "digest");
        if ((media != .null and media != .string) or !core.isDigest(digest)) return error.ManifestAnswer;
        const child_type = j.text(media);
        if (isIndex(content_type) and (isIndex(child_type) or j.eq(child_type, manifest) or j.eq(child_type, docker_manifest))) {
            try result.append(a, digest);
        }
    }
    return result.items;
}

fn deleteManifest(a: A, remote: anytype, repository: S, digest: S) !void {
    if (!core.isDigest(digest)) return error.InvalidDigest;
    const response = try remote.send(a, .DELETE, repository, try j.fmt(a, "manifests/{s}", .{digest}));
    if (!response.success() and response.status != 404) return error.DeleteStatus;
}

/// The caller passes only repositories from a checked record. Neither tags nor
/// child descriptors may change the target repository.
pub fn deleteRepository(a: A, remote: anytype, repository: S) !void {
    if (!jwt.validRepository(repository)) return error.InvalidRepository;
    const list = try remote.send(a, .GET, repository, "tags/list");
    if (list.status == 404) return;
    if (list.status != 200) return error.ListStatus;
    const body = j.parse(a, list.body) catch return error.ListAnswer;
    if (body != .object) return error.ListAnswer;
    const tags = j.get(body, "tags");
    if (tags == .null) return;
    if (tags != .array) return error.ListAnswer;
    for (j.items(tags)) |tag| if (!validTag(j.text(tag))) return error.ListAnswer;

    var deleted: std.StringHashMapUnmanaged(void) = .empty;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for (j.items(tags)) |tag| {
        defer _ = scratch.reset(.retain_capacity);
        const temp = scratch.allocator();
        const path = try j.fmt(temp, "manifests/{s}", .{j.text(tag)});
        const response = try remote.send(temp, .GET, repository, path);
        if (response.status == 404) continue;
        if (response.status != 200) return error.ReadStatus;
        const digest = response.header("docker-content-digest") orelse return error.NoDigest;
        if (!core.isDigest(digest)) return error.InvalidDigest;
        if (deleted.contains(digest)) continue;
        const child_digests = try children(temp, response);
        try deleteManifest(temp, remote, repository, digest);
        for (child_digests) |child| try deleteManifest(temp, remote, repository, child);
        try deleted.put(a, try a.dupe(u8, digest), {});
    }
}

const first = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const second = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const Script = struct {
    const Step = struct {
        method: std.http.Method = .GET,
        path: S,
        status: u16 = 200,
        body: S = "{}",
        digest: ?S = null,
    };
    steps: []const Step,
    pos: usize = 0,

    fn send(self: *Script, a: A, method: std.http.Method, repository: S, path: S) !http.Response {
        try std.testing.expectEqualStrings("tenant/app", repository);
        if (self.pos >= self.steps.len) return error.UnexpectedRequest;
        const step = self.steps[self.pos];
        self.pos += 1;
        try std.testing.expectEqual(step.method, method);
        try std.testing.expectEqualStrings(step.path, path);
        const headers = try a.alloc(http.Header, if (step.digest == null) 0 else 2);
        if (step.digest) |digest| {
            headers[0] = .{ .name = "Docker-Content-Digest", .value = try a.dupe(u8, digest) };
            headers[1] = .{ .name = "Content-Type", .value = docker_index };
        }
        return .{ .status = step.status, .headers = headers, .body = step.body };
    }
};

test "cleanup deletes an index and known children by digest, once across duplicate tags" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var remote = Script{ .steps = &.{
        .{ .path = "tags/list", .body = "{\"tags\":[\"old\",\"stable\",\"alias\"]}" },
        .{ .path = "manifests/old", .status = 404 },
        .{ .path = "manifests/stable", .digest = first, .body = "{\"manifests\":[{\"digest\":\"" ++ second ++ "\",\"mediaType\":\"" ++ manifest ++ "\"}," ++
            "{\"digest\":\"" ++ first ++ "\",\"mediaType\":\"unrelated\"}]}" },
        .{ .method = .DELETE, .path = "manifests/" ++ first, .status = 202 },
        .{ .method = .DELETE, .path = "manifests/" ++ second, .status = 404 },
        .{ .path = "manifests/alias", .digest = first },
    } };
    try deleteRepository(arena.allocator(), &remote, "tenant/app");
    try t.expectEqual(remote.steps.len, remote.pos);
    var missing = Script{ .steps = &.{.{ .path = "tags/list", .status = 404 }} };
    try deleteRepository(arena.allocator(), &missing, "tenant/app");
}

test "invalid paths, tags, descriptors, redirects and missing digests never trigger deletion" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tags = Script.Step{ .path = "tags/list", .body = "{\"tags\":[\"a\"]}" };
    var remote = Script{ .steps = &.{} };
    try t.expectError(error.InvalidRepository, deleteRepository(a, &remote, "../app"));
    remote = .{ .steps = &.{.{ .path = "tags/list", .status = 307 }} };
    try t.expectError(error.ListStatus, deleteRepository(a, &remote, "tenant/app"));
    remote = .{ .steps = &.{.{ .path = "tags/list", .body = "{\"tags\":[\"../other\"]}" }} };
    try t.expectError(error.ListAnswer, deleteRepository(a, &remote, "tenant/app"));
    remote = .{ .steps = &.{ tags, .{ .path = "manifests/a" } } };
    try t.expectError(error.NoDigest, deleteRepository(a, &remote, "tenant/app"));
    remote = .{ .steps = &.{ tags, .{ .path = "manifests/a", .digest = "../other" } } };
    try t.expectError(error.InvalidDigest, deleteRepository(a, &remote, "tenant/app"));
    remote = .{ .steps = &.{ tags, .{ .path = "manifests/a", .digest = first, .body = "{\"manifests\":[{\"digest\":\"bad\"}]}" } } };
    try t.expectError(error.ManifestAnswer, deleteRepository(a, &remote, "tenant/app"));
}
