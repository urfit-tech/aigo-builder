const std = @import("std");
const j = @import("json.zig");
const core = @import("core.zig");
const kube = @import("kube.zig");
const decide = @import("decide.zig");
const timing = @import("timing.zig");
const http = @import("http.zig");
const jwt = @import("registry/jwt.zig");
const records = @import("registry/record.zig");
const docker = @import("registry/docker.zig");
const ca = @import("registry/ca.zig");
const cleanup = @import("registry/cleanup.zig");
const credentials = @import("registry/credentials.zig");
const S = j.S;
const V = j.V;

pub const Config = struct {
    namespace: S,
    default_registry: S,
    token_key: S,
    ca_ref: ?S = null,
    ca_key: S = "ca.crt",
    plain_http: bool = false,
    ca_pem: ?S = null,
    job_deadline_seconds: i64 = 3600,
};

fn secretRef(value: S) ![2]S {
    const parts = std.mem.cutScalar(u8, value, '/') orelse return error.InvalidSecretReference;
    if (parts[0].len == 0 or parts[1].len == 0 or std.mem.findScalar(u8, parts[1], '/') != null)
        return error.InvalidSecretReference;
    return parts;
}

fn signer(client: *const kube.Client, token_key: S) !jwt.Key {
    const namespace, const name = try secretRef(token_key);
    const secret = client.get(.secrets, namespace, name) catch return error.ReadKeySecret;
    if (secret == .null) return error.NoKeySecret;
    const key = kube.data(client.a, secret, "tls.key") catch return error.NoKey;
    return jwt.fromPem(key);
}

pub fn token(client: *const kube.Client, token_key: S, repositories: []const S, push: bool, delete: bool, ttl_seconds: i64, now: i64) !S {
    const key = try signer(client, token_key);
    const grants = try client.a.alloc(jwt.Grant, repositories.len);
    for (repositories, grants) |repository, *grant| grant.* = jwt.Grant.init(repository, push, delete);
    return jwt.sign(client.a, &key, grants, now, ttl_seconds);
}

pub fn syncCa(client: *const kube.Client, cfg: Config) !?S {
    const source = cfg.ca_ref orelse return null;
    const namespace, const name = try secretRef(source);
    const secret = try client.get(.secrets, namespace, name);
    const raw = kube.data(client.a, secret, cfg.ca_key) catch return cfg.ca_pem orelse error.RegistryCaUnread;
    const pem = ca.certificates(client.a, client.io, raw) catch |err| switch (err) {
        error.InvalidCertificate => return cfg.ca_pem orelse error.RegistryCaUnread,
        else => return err,
    };
    const desired = try ca.published(client.a, cfg.namespace, pem);
    const found = try client.get(.secrets, cfg.namespace, ca.name);
    if (found != .null) {
        const data = j.get(found, "data");
        if (data == .object and data.object.count() != 0 and
            (data.object.count() != 1 or j.get(data, "ca.crt") == .null)) return error.ForeignRegistryCa;
        if (j.equal(data, j.get(desired, "data"))) return pem;
    }
    const result = try client.apply(.secrets, cfg.namespace, desired);
    if (!j.equal(j.get(result, "data"), j.get(desired, "data"))) return error.ForeignRegistryCa;
    return pem;
}

fn clear(client: *const kube.Client, cfg: Config, namespace: S, name: S, now: i64) !void {
    const a = client.a;
    const cm = try client.get(.configmaps, cfg.namespace, try records.objectName(a, namespace, name));
    if (cm == .null) return;
    const record = try records.read(a, cfg.default_registry, cm, namespace, name);
    if (record.repositories.items.len != 0) {
        if (cfg.ca_ref != null and cfg.ca_pem == null) return error.RegistryCaUnread;
        const bearer = try token(client, cfg.token_key, record.repositories.items, false, true, 300, now);
        const remote = cleanup.Registry{
            .io = client.io,
            .host = decide.registryHost(cfg.default_registry),
            .plain_http = cfg.plain_http,
            .ca_pem = cfg.ca_pem,
            .authorization = try j.fmt(a, "Bearer {s}", .{bearer}),
        };
        for (record.repositories.items) |repo| try cleanup.deleteRepository(a, remote, repo);
    }
    // A push accepted during this pass can introduce a tag after the list request.
    if (decide.tokensExpired(record.tokens_until, now)) {
        client.delete(.configmaps, cfg.namespace, cm) catch |err| switch (err) {
            error.Conflict => return,
            else => return err,
        };
    }
}

pub fn claim(client: *const kube.Client, cfg: Config, build: V, now: i64) !void {
    if (j.path(build, "status.observedGeneration") != .null) return;
    if (kube.ns(build).len == 0 or kube.name(build).len == 0) return error.MissingOwner;
    try clear(client, cfg, kube.ns(build), kube.name(build), now);
}

pub fn sweep(client: *const kube.Client, cfg: Config, now: i64) !void {
    const all = try client.list(.configmaps, cfg.namespace, records.selector);
    if (all.len == 0) return;
    const a = client.a;
    var live: std.StringHashMapUnmanaged(void) = .empty;
    for (try client.list(.builds, "", "")) |build| {
        try live.put(a, try records.objectName(a, kube.ns(build), kube.name(build)), {});
    }
    for (all) |cm| {
        if (live.contains(kube.name(cm))) continue;
        const record = records.Record.parse(a, cfg.default_registry, cm) catch |err| switch (err) {
            error.ForeignRecord, error.MissingRecordField, error.InvalidRecordExpiry => {
                std.log.warn("skipping invalid repository record {s} ({s})", .{ kube.name(cm), @errorName(err) });
                continue;
            },
            else => return err,
        };
        if (try client.get(.builds, record.namespace, record.name) != .null) continue;
        try clear(client, cfg, record.namespace, record.name, now);
    }
}

pub fn upload(client: *const kube.Client, cfg: Config, build: V, now: i64) !V {
    const id = credentials.request(build) orelse return .null;
    if (kube.ns(build).len == 0 or kube.uid(build).len == 0 or kube.name(build).len == 0) return error.MissingOwner;
    const a = client.a;
    const source, _ = try decide.repositories(a, cfg.default_registry, kube.ns(build), kube.name(build));
    const key = try signer(client, cfg.token_key);
    const ttl = 15 * 60;
    const expires = try std.math.add(i64, now, ttl);
    try records.recordPush(client, cfg.namespace, cfg.default_registry, build, source, expires);
    const bearer = try jwt.sign(a, &key, &.{jwt.Grant.init(source, true, false)}, now, ttl);
    const name = try credentials.installUpload(client, build, decide.registryHost(cfg.default_registry), bearer);
    return j.from(a, .{
        .request = id,
        .secretName = name,
        .expiresAt = try timing.format(a, expires),
    });
}

pub const RunAuth = struct {
    cfg: Config,
    build: V,
    run: V,
    owned: decide.Owned,
    base: docker.Config,
    grants: []const jwt.Grant,
    key: ?jwt.Key,

    pub fn install(self: *const RunAuth, client: *const kube.Client, now: i64) !S {
        const key = self.key orelse return credentials.installRun(client, self.run, self.base.raw);
        const ttl = try std.math.add(i64, @max(0, self.cfg.job_deadline_seconds), 10 * 60);
        if (self.owned.image) |image| {
            const expires = try std.math.add(i64, now, ttl);
            try records.recordPush(client, self.cfg.namespace, self.cfg.default_registry, self.build, image, expires);
        }
        const bearer = try jwt.sign(client.a, &key, self.grants, now, ttl);
        const config = try self.base.withToken(client.a, self.owned.host, bearer);
        return credentials.installRun(client, self.run, config);
    }
};

pub fn prepareAuth(client: *const kube.Client, cfg: Config, build: V, run: V) !RunAuth {
    const a = client.a;
    if (kube.ns(build).len == 0 or kube.name(build).len == 0 or kube.uid(run).len == 0) return error.MissingOwner;
    if (!j.eq(kube.ns(build), kube.ns(run)) or !j.eq(kube.name(build), j.text(j.path(run, "spec.buildRef"))))
        return error.ForeignRepository;
    const owned = switch (try decide.owned(a, build, cfg.default_registry)) {
        .ok => |result| result,
        .refused => return error.ForeignRepository,
    };
    const base = try credentials.pushConfig(client, build);
    const grants = try credentials.grants(a, build, owned);
    return .{
        .cfg = cfg,
        .build = build,
        .run = run,
        .owned = owned,
        .base = base,
        .grants = grants,
        .key = if (grants.len > 0) try signer(client, cfg.token_key) else null,
    };
}

test {
    _ = jwt;
    _ = records;
    _ = docker;
    std.testing.refAllDecls(@This());
}

const fixture = @import("registry/fixture.zig");
const test_config = Config{ .namespace = "system", .default_registry = "host/prefix", .token_key = "system/signer" };

fn auth(client: *const kube.Client, cfg: Config, build: V, run: V, now: i64) !S {
    const prepared = try prepareAuth(client, cfg, build, run);
    return prepared.install(client, now);
}

test "upload records source before issuance, rejects record conflicts and skips handled requests" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    const cm = try j.fmt(a, fixture.maps ++ "/{s}", .{try records.objectName(a, "team", "api")});
    const key = try fixture.keySecret(a);
    var steps = [_]fixture.Step{
        .{ .target = fixture.key_path, .response = key },
        .{ .target = cm, .status = .not_found },
        .{ .target = fixture.maps, .method = .POST, .status = .conflict },
        .{ .target = fixture.key_path, .response = key },
        .{ .target = cm, .status = .not_found },
        .{ .target = fixture.maps, .method = .POST },
        .{ .target = fixture.secrets ++ "/api-upload", .status = .not_found },
        .{ .target = fixture.secrets, .method = .POST },
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    var build = try fixture.build(a, "request-1");
    try t.expectError(error.Conflict, upload(&client, test_config, build, fixture.now));
    const status = try upload(&client, test_config, build, fixture.now);
    try serving.await(t.io);
    const record = try records.Record.parse(a, test_config.default_registry, steps[5].body);
    try t.expectEqual(2700, record.tokens_until);
    try t.expectEqual(1, record.repositories.items.len);
    try t.expectEqualStrings("prefix/team/api/source", record.repositories.items[0]);
    try t.expectEqualStrings("api-upload", j.str(status, "secretName"));
    try t.expectEqualStrings("request-1", j.str(status, "request"));
    try t.expectEqualStrings(try timing.format(a, 2700), j.str(status, "expiresAt"));
    const secret = steps[7].body;
    const bare = try kube.data(a, secret, "token");
    const config = try j.parse(a, try kube.data(a, secret, docker.file));
    try t.expectEqualStrings(bare, j.text(j.path(config, "auths.host.registrytoken")));
    const claims = try fixture.claims(a, bare);
    try t.expectEqual(2700, j.int(j.get(claims, "exp"), 0));
    try t.expect(j.equal(j.get(claims, "access"), try j.from(a, .{jwt.Grant.init("prefix/team/api/source", true, false)})));
    try j.set(a, &build, "status", .{ .uploadToken = status });
    try t.expect(try upload(&client, test_config, build, fixture.now) == .null);
    for ([_]S{ "", &@as([64]u8, @splat('x')) }) |id| try t.expect(credentials.request(try fixture.build(a, id)) == null);
}

test "run credentials record only image pushes and reject cross-namespace or foreign repositories" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    const build = try fixture.build(a, "");
    const run = try fixture.run(a, "team");
    try t.expectError(error.ForeignRepository, auth(&client, test_config, build, try fixture.run(a, "other"), fixture.now));
    const cm = try j.fmt(a, fixture.maps ++ "/{s}", .{try records.objectName(a, "team", "api")});
    var steps = [_]fixture.Step{
        .{ .target = fixture.key_path, .response = try fixture.keySecret(a) },
        .{ .target = cm, .status = .not_found },
        .{ .target = fixture.maps, .method = .POST },
        .{ .target = fixture.secrets, .method = .POST },
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    try t.expectEqualStrings("api-1-registry", try auth(&client, test_config, build, run, fixture.now));
    try serving.await(t.io);
    const record = try records.Record.parse(a, test_config.default_registry, steps[2].body);
    try t.expectEqual(6000, record.tokens_until);
    try t.expectEqual(1, record.repositories.items.len);
    try t.expectEqualStrings("prefix/team/api", record.repositories.items[0]);
    const config = try j.parse(a, try kube.data(a, steps[3].body, docker.file));
    const claims = try fixture.claims(a, j.text(j.path(config, "auths.host.registrytoken")));
    try t.expectEqual(6000, j.int(j.get(claims, "exp"), 0));
    try t.expect(j.equal(j.get(claims, "access"), try j.from(a, .{
        jwt.Grant.init("prefix/team/api", true, false),
        jwt.Grant.init("prefix/team/api/source", false, false),
    })));
    var foreign = try fixture.build(a, "");
    try j.set(a, &foreign, "spec", .{ .output = .{ .image = "host/prefix/other/api" } });
    try t.expectError(error.ForeignRepository, auth(&client, test_config, foreign, run, fixture.now));
}

test "claim cleans only recorded paths, sweep rechecks absence and retains the record through clock skew" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    var cfg = test_config;
    cfg.default_registry = server.host;
    cfg.plain_http = true;
    const name = try records.objectName(a, "team", "api");
    const cm = try j.from(a, .{
        .metadata = .{
            .name = name,
            .uid = "cm-uid",
            .resourceVersion = "9",
            .labels = .{ .@"builder.aigo.dev/repositories" = "true", .@"app.kubernetes.io/managed-by" = core.manager },
        },
        .data = .{
            .namespace = "team",
            .name = "api",
            .repositories = "team/api",
            .tokensUntil = try timing.format(a, fixture.now),
        },
    });
    const list = fixture.Step{
        .target = try j.fmt(a, fixture.maps ++ "?limit=100&labelSelector={s}", .{try http.escape(a, records.selector)}),
        .response = try j.encode(a, .{ .items = .{cm} }),
    };
    const builds = fixture.Step{ .target = "/apis/" ++ core.api_version ++ "/builds?limit=100", .response = "{\"items\":[]}" };
    const get = fixture.Step{ .target = try j.fmt(a, fixture.maps ++ "/{s}", .{name}), .response = try j.encode(a, cm) };
    const key = fixture.Step{ .target = fixture.key_path, .response = try fixture.keySecret(a) };
    const tags = fixture.Step{ .target = "/v2/team/api/tags/list", .status = .not_found };
    var build = try fixture.build(a, "");
    var steps = [_]fixture.Step{
        get,                                                               key,    tags,
        list,                                                              builds, .{ .target = fixture.build_path, .response = try j.encode(a, build) },
        list,                                                              builds, .{ .target = fixture.build_path, .status = .not_found },
        get,                                                               key,    tags,
        .{ .target = get.target, .method = .DELETE, .status = .conflict },
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    try claim(&client, cfg, build, fixture.now + 60);
    try j.set(a, &build, "status", .{ .observedGeneration = 1 });
    try claim(&client, cfg, build, fixture.now + 61);
    try sweep(&client, cfg, fixture.now + 61);
    try sweep(&client, cfg, fixture.now + 61);
    try serving.await(t.io);
    const claims = try fixture.claims(a, steps[2].bearer.?);
    try t.expectEqual(2160, j.int(j.get(claims, "exp"), 0));
    try t.expect(j.equal(j.get(claims, "access"), try j.from(a, .{jwt.Grant.init("team/api", false, true)})));
    const preconditions = j.get(steps[12].body, "preconditions");
    try t.expectEqualStrings("cm-uid", j.str(preconditions, "uid"));
    try t.expectEqualStrings("9", j.str(preconditions, "resourceVersion"));
}

test "CA sync publishes only certificates, then retains the last good CA on a bad rotation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    var cfg = test_config;
    try t.expect(try syncCa(&client, cfg) == null);
    cfg.ca_ref = "registry/tls";
    cfg.ca_key = "bundle";
    const pair = try @import("tls/issue.zig").generate(a, t.io, "registry", "system");
    const cert = try http.unbase64(a, j.str(pair, "ca.pem"));
    const key = try http.unbase64(a, j.str(pair, "key.pem"));
    const combined = try http.base64(a, try j.fmt(a, "{s}{s}", .{ key, cert }));
    const input = "/api/v1/namespaces/registry/secrets/tls";
    const output = "/api/v1/namespaces/system/secrets/registry-ca";
    const invalid = fixture.Step{ .target = input, .response = "{\"data\":{\"bundle\":\"eA==\"}}" };
    var steps = [_]fixture.Step{
        invalid,
        .{ .target = input, .response = try j.encode(a, .{ .data = .{ .bundle = combined, .@"tls.key" = j.str(pair, "key.pem") } }) },
        .{ .target = output, .status = .not_found },
        .{ .target = output ++ "?fieldManager=aigo-builder&force=true", .method = .PATCH },
        invalid,
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    try t.expectError(error.RegistryCaUnread, syncCa(&client, cfg));
    cfg.ca_pem = try syncCa(&client, cfg);
    try t.expectEqualStrings(cert, cfg.ca_pem.?);
    try t.expectEqualStrings(cert, (try syncCa(&client, cfg)).?);
    try serving.await(t.io);
    const published = steps[3].body;
    try t.expectEqual(1, j.get(published, "data").object.count());
    try t.expectEqualStrings(cert, try kube.data(a, published, "ca.crt"));
}

test "external image credentials are namespace-local and archive access is pull-only" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try fixture.Server.init(a);
    defer server.deinit();
    const client = try server.client(a);
    const raw =
        \\{"auths":{"https://host/v1/":{"auth":"old"},"external":{"auth":"fixture"}}}
    ;
    const push = fixture.Step{ .target = fixture.secrets ++ "/push", .response = try j.encode(a, .{
        .metadata = .{ .labels = .{ .@"builder.aigo.dev/push-credentials" = "true" } },
        .type = docker.secret_type,
        .data = .{ .@".dockerconfigjson" = try http.base64(a, raw) },
    }) };
    const post = fixture.Step{ .method = .POST, .target = fixture.secrets };
    var steps = [_]fixture.Step{
        push, post,
        push, .{ .target = fixture.key_path, .response = try fixture.keySecret(a) },
        post, .{ .target = push.target, .status = .not_found },
    };
    var serving = try t.io.concurrent(fixture.Server.serve, .{ &server, &steps });
    defer serving.cancel(t.io) catch {};
    const run = try fixture.run(a, "team");
    var build = try fixture.build(a, "");
    const output = .{ .image = "external/team/api", .pushSecretRef = .{ .name = "push" } };
    try j.set(a, &build, "spec", .{ .output = output, .source = .{ .git = j.obj() } });
    _ = try auth(&client, test_config, build, run, fixture.now);
    try j.set(a, &build, "spec", .{ .output = output, .source = .{ .archive = j.obj() } });
    _ = try auth(&client, test_config, build, run, fixture.now);
    try t.expectError(error.NoPushSecret, auth(&client, test_config, build, run, fixture.now));
    try serving.await(t.io);
    try t.expectEqualStrings(raw, try kube.data(a, steps[1].body, docker.file));
    const config = try j.parse(a, try kube.data(a, steps[4].body, docker.file));
    try t.expectEqualStrings("fixture", j.text(j.path(config, "auths.external.auth")));
    try t.expectEqual(2, j.get(config, "auths").object.count());
    const claims = try fixture.claims(a, j.text(j.path(config, "auths.host.registrytoken")));
    try t.expect(j.equal(j.get(claims, "access"), try j.from(a, .{jwt.Grant.init("prefix/team/api/source", false, false)})));
}
