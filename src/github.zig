const std = @import("std");
const j = @import("json.zig");
const kube = @import("kube.zig");
const core = @import("core.zig");
const http = @import("http.zig");
const timing = @import("timing.zig");
const auth = @import("github/auth.zig");
const status_api = @import("github/status.zig");
const cache = @import("github/cache.zig");
const manifest = @import("github/manifest.zig");
const callback = @import("github/callback.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const Io = std.Io;
const t = std.testing;

pub const Config = struct {
    namespace: S,
    secret: S = "github-app",
    grants: S = "github-app-installations",
};

pub const Error = error{
    CredentialsMissing,
    InstallationNotAllowed,
    UnsupportedURL,
    GitHubAppMissing,
    ResolveFailed,
    AuthFailed,
};

pub fn granted(grant: S, namespace: S) bool {
    if (namespace.len == 0) return false;
    const view = std.unicode.Utf8View.init(grant) catch return false;
    var it = view.iterator();
    var start: usize = 0;
    while (it.i < grant.len) {
        const end = it.i;
        switch (it.nextCodepoint().?) {
            ',', 9...13, ' ', 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => {
                const name = grant[start..end];
                if (j.eq(name, "*") or j.eq(name, namespace)) return true;
                start = it.i;
            },
            else => {},
        }
    }
    return j.eq(grant[start..], "*") or j.eq(grant[start..], namespace);
}

const Access = enum { fetch, controller };

fn refuse(client: anytype, reason: Error, comptime format: S, args: anytype) Error {
    if (client.last_error) |out| out.* = j.fmt(client.a, format, args) catch @errorName(reason);
    return reason;
}

const Scope = struct {
    app: auth.App,
    repo: auth.Repository,
    installation: i64,

    fn authorize(client: anytype, cfg: Config, build: V) Error!Scope {
        const source = j.path(build, "spec.source");
        if (j.get(source, "type") != .null and !j.eq(j.str(source, "type"), "git")) return error.CredentialsMissing;
        const git = j.get(source, "git");
        const installation = j.int(j.path(git, "githubApp.installationId"), 0);
        if (installation < 1 or j.get(git, "credentialsRef") != .null) return error.CredentialsMissing;
        if (cfg.namespace.len == 0 or kube.ns(build).len == 0) return error.InstallationNotAllowed;
        const grants = client.get(.configmaps, cfg.namespace, cfg.grants) catch return error.ResolveFailed;
        const id = j.fmt(client.a, "{d}", .{installation}) catch return error.ResolveFailed;
        if (!granted(j.str(j.get(grants, "data"), id), kube.ns(build))) {
            return refuse(
                client,
                error.InstallationNotAllowed,
                "a cluster admin has not allowed namespace `{s}` to use GitHub App installation {d}",
                .{ kube.ns(build), installation },
            );
        }
        const secret = client.get(.secrets, cfg.namespace, cfg.secret) catch return error.ResolveFailed;
        const app = auth.App.read(client.a, secret) catch |err| {
            return refuse(client, error.GitHubAppMissing, "the GitHub App's Secret `{s}`: {s}", .{
                cfg.secret, if (secret == .null) "missing" else @errorName(err),
            });
        };
        const repo = auth.Repository.match(client.a, j.str(git, "url"), app.host) catch {
            return refuse(client, error.UnsupportedURL, "expected an HTTPS repository on {s}, the GitHub App's server", .{app.host});
        };
        return .{ .app = app, .repo = repo, .installation = installation };
    }

    fn cacheKey(scope: Scope, a: A) !cache.Key {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(try j.encode(a, .{ scope.app.api_url, scope.app.issuer, scope.installation, scope.repo.key }));
        hash.update(scope.app.pem);
        return hash.finalResult();
    }

    fn issue(scope: Scope, client: *const kube.Client, access: Access, now: i64, comptime send: anytype) Error!S {
        const a = client.a;
        const key = if (access == .controller) scope.cacheKey(a) catch return error.ResolveFailed else null;
        if (key) |identity| {
            if (cache.get(a, client.io, identity, now) catch return error.ResolveFailed) |cached| return cached;
        }
        const jwt = scope.app.jwt(a, client.io, now) catch |err|
            return refuse(client, error.GitHubAppMissing, "cannot sign the GitHub App JWT ({s})", .{@errorName(err)});
        const url = j.fmt(a, "{s}/app/installations/{d}/access_tokens", .{ scope.app.api_url, scope.installation }) catch return error.ResolveFailed;
        const body = tokenBody(a, scope.repo.name, access) catch return error.ResolveFailed;
        const response = try post(client, url, jwt, body, send);
        if (response.status == 404) {
            return refuse(
                client,
                error.AuthFailed,
                "GitHub could not find installation {d} for {s} (404). " ++
                    "If the App was uninstalled, remove its old grant and grant the current installation.",
                .{ scope.installation, scope.repo.key },
            );
        }
        if (response.status != 201) {
            const reason = if (response.status >= 500) error.ResolveFailed else error.AuthFailed;
            return refuse(client, reason, "GitHub refused a token of installation {d} for {s}: {d} {s}", .{
                scope.installation, scope.repo.key, response.status, githubMessage(a, response.body, jwt),
            });
        }
        const answer = try tokenAnswer(a, response.body, now);
        if (key) |identity| cache.put(client.io, identity, answer.value, answer.expires, now);
        return answer.value;
    }

    fn sendStatus(scope: Scope, client: *const kube.Client, build: V, revision: S, status: V, now: i64, comptime send: anytype) Error!void {
        if (!core.isCommit(revision)) return error.UnsupportedURL;
        const bearer = try scope.issue(client, .controller, now, send);
        const url = j.fmt(client.a, "{s}/repos/{s}/{s}/statuses/{s}", .{
            scope.app.api_url, scope.repo.owner, scope.repo.name, revision,
        }) catch return error.ResolveFailed;
        const body = status_api.body(client.a, build, status) catch return error.ResolveFailed;
        const response = try post(client, url, bearer, body, send);
        if (response.status != 201) return error.AuthFailed;
    }
};

fn tokenBody(a: A, name: S, access: Access) !S {
    return j.encode(a, .{
        .repositories = [_]S{name},
        .permissions = .{
            .contents = "read",
            .statuses = if (access == .controller) @as(?S, "write") else null,
        },
    });
}

const TokenAnswer = struct { value: S, expires: i64 };

fn tokenAnswer(a: A, body: S, now: i64) Error!TokenAnswer {
    const answer = j.parse(a, body) catch return error.ResolveFailed;
    const value = j.str(answer, "token");
    if (value.len == 0) return error.ResolveFailed;
    for (value) |byte| if (byte <= ' ' or byte >= 127) return error.ResolveFailed;
    const timestamp = j.get(answer, "expires_at");
    if (timestamp == .null) return .{ .value = value, .expires = now };
    const expires = timing.parse(j.text(timestamp)) orelse return error.ResolveFailed;
    if (expires <= now) return error.ResolveFailed;
    return .{ .value = value, .expires = expires };
}

fn githubMessage(a: A, body: S, bearer: S) S {
    const answer = j.parse(a, body) catch return "";
    const message = j.str(answer, "message");
    if (std.mem.find(u8, message, bearer) != null) return "";
    return status_api.truncate(message, 200);
}

fn post(client: *const kube.Client, url: S, bearer: S, body: S, comptime send: anytype) Error!http.Response {
    const authorization = j.fmt(client.a, "Bearer {s}", .{bearer}) catch return error.ResolveFailed;
    return send(client.a, client.io, url, http.Options{
        .method = .POST,
        .body = body,
        .headers = &.{
            .{ .name = "Accept", .value = "application/vnd.github+json" },
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "X-GitHub-Api-Version", .value = "2022-11-28" },
            .{ .name = "Authorization", .value = authorization },
        },
        .timeout_seconds = 10,
        .max_bytes = 1 << 20,
    }) catch return error.ResolveFailed;
}

/// A fresh, single-repository token for a Job's x-access-token credentials.
pub fn token(client: *const kube.Client, cfg: Config, build: V, now: i64) Error!S {
    const scope = try Scope.authorize(client, cfg, build);
    return scope.issue(client, .fetch, now, http.request);
}

/// For controller ref resolution and commit statuses only. Never mount this in a Job.
pub fn controllerToken(client: *const kube.Client, cfg: Config, build: V, now: i64) Error!S {
    const scope = try Scope.authorize(client, cfg, build);
    return scope.issue(client, .controller, now, http.request);
}

/// Commit statuses are best effort, including after an installation grant is revoked.
pub fn report(client: *const kube.Client, cfg: Config, build: V, run: V, status: V, now: i64) !void {
    if (j.path(build, "spec.source.git.githubApp") == .null) return;
    const scope = Scope.authorize(client, cfg, build) catch return;
    const revision = j.text(j.path(run, "spec.revision"));
    scope.sendStatus(client, build, revision, status, now, http.request) catch |err| {
        std.log.warn("commit status not set for {s} ({s})", .{ scope.repo.key, @errorName(err) });
    };
}

pub fn command(init: std.process.Init, args: []const S) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    for (args) |arg| {
        if (j.eq(arg, "-h") or j.eq(arg, "--help")) {
            try Io.File.stdout().writeStreamingAll(io, manifest.usage);
            return 0;
        }
    }
    const options = manifest.Options.parse(a, args) catch |err| {
        try Io.File.stderr().writeStreamingAll(io, try j.fmt(a, "github-app: {s}\n{s}", .{ @errorName(err), manifest.usage }));
        return 2;
    };
    const output = switch (options.mode) {
        .manifest => try j.encode(a, try options.manifest(a, options.redirect_url)),
        .create => callback.create(a, io, options) catch |err| {
            const message = switch (err) {
                error.FlowTimedOut => "GitHub's manifest flow takes at most an hour",
                error.ListenFailed => "cannot listen on 127.0.0.1",
                error.ConversionRefused => "GitHub refused the manifest conversion",
                error.InvalidConversion => "GitHub's answer is not the App's conversion",
                else => @errorName(err),
            };
            try Io.File.stderr().writeStreamingAll(io, try j.fmt(a, "github-app: {s}\n", .{message}));
            return 1;
        },
    };
    try Io.File.stdout().writeStreamingAll(io, output);
    try Io.File.stdout().writeStreamingAll(io, "\n");
    return 0;
}

test "installation grants are exact and require a namespace" {
    try t.expect(granted("team-a, team-b", "team-b"));
    try t.expect(granted("team-a\nteam-b\tteam-c", "team-c"));
    try t.expect(granted("team-a\u{3000}team-b\u{a0}team-c", "team-b"));
    try t.expect(granted("*", "team-a"));
    try t.expect(!granted("team-a", "team-ab"));
    try t.expect(!granted("", "team-a"));
    try t.expect(!granted("*", ""));
}

test {
    _ = auth;
    _ = manifest;
    _ = callback;
    std.testing.refAllDecls(@This());
}

const TestCluster = struct {
    a: A,
    last_error: ?*S = null,
    grants: V = .null,
    secret: V = .null,
    reads: usize = 0,
    unavailable: bool = false,

    fn get(self: *TestCluster, kind: kube.Resource, namespace: S, name: S) !V {
        if (self.unavailable) return error.Unavailable;
        try t.expectEqualStrings("builder-system", namespace);
        switch (kind) {
            .configmaps => {
                try t.expectEqualStrings("github-app-installations", name);
                return self.grants;
            },
            .secrets => {
                try t.expectEqualStrings("github-app", name);
                self.reads += 1;
                return self.secret;
            },
            else => return error.UnexpectedResource,
        }
    }
};

const test_revision = "1234567890123456789012345678901234567890";

fn mockPost(a: A, _: Io, url: S, options: http.Options) !http.Response {
    try t.expectEqual(std.http.Method.POST, options.method);
    try t.expectEqual(10, options.timeout_seconds);
    try t.expectEqual(1 << 20, options.max_bytes);
    var bearer: S = "";
    for (options.headers) |header| {
        if (j.eq(header.name, "Authorization")) bearer = header.value;
    }
    const data = try j.parse(a, options.body.?);
    if (j.eq(url, "https://ghe.example/api/v3/repos/team/api/statuses/" ++ test_revision)) {
        try t.expectEqualStrings("Bearer controller", bearer);
        try t.expectEqualStrings("success", j.str(data, "state"));
        return .{ .status = 201, .headers = &.{}, .body = "{}" };
    }
    try t.expectEqualStrings("https://ghe.example/api/v3/app/installations/7/access_tokens", url);
    try t.expect(std.mem.startsWith(u8, bearer, "Bearer ey"));
    const controller = j.get(j.get(data, "permissions"), "statuses") != .null;
    const want = if (controller) try j.from(a, .{
        .repositories = .{"api"},
        .permissions = .{ .contents = "read", .statuses = "write" },
    }) else try j.from(a, .{
        .repositories = .{"api"},
        .permissions = .{ .contents = "read" },
    });
    try t.expect(j.equal(want, data));
    return .{
        .status = 201,
        .headers = &.{},
        .body = try j.encode(a, .{ .token = if (controller) @as(S, "controller") else "job", .expires_at = "1970-01-01T01:00:00Z" }),
    };
}

fn mockUnavailable(_: A, _: Io, _: S, _: http.Options) !http.Response {
    return .{ .status = 503, .headers = &.{}, .body = "" };
}

fn mockMissing(_: A, _: Io, _: S, _: http.Options) !http.Response {
    return .{ .status = 404, .headers = &.{}, .body = "" };
}

test "grant before Secret, repository scope, separate controller and job credentials and grant revocation" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: S = "";
    var cluster = TestCluster{ .a = a, .last_error = &message };
    const cfg = Config{ .namespace = "builder-system" };
    const build = try j.from(a, .{
        .metadata = .{ .namespace = "team", .name = "api" },
        .spec = .{ .source = .{ .type = "git", .git = .{
            .url = "https://ghe.example/team/api.git",
            .githubApp = .{ .installationId = 7 },
        } } },
    });
    try t.expectError(error.CredentialsMissing, Scope.authorize(&cluster, cfg, .null));
    const archive = try j.from(a, .{ .spec = .{ .source = .{
        .type = "archive",
        .git = j.path(build, "spec.source.git"),
    } } });
    try t.expectError(error.CredentialsMissing, Scope.authorize(&cluster, cfg, archive));
    try t.expectError(error.InstallationNotAllowed, Scope.authorize(&cluster, cfg, build));
    try t.expect(std.mem.find(u8, message, "namespace `team`") != null);
    cluster.grants = try j.from(a, .{ .data = .{ .@"8" = "*", .@"7" = "other" } });
    try t.expectError(error.InstallationNotAllowed, Scope.authorize(&cluster, cfg, build));
    try t.expectEqual(0, cluster.reads);
    cluster.grants = try j.from(a, .{ .data = .{ .@"7" = "team" } });
    try t.expectError(error.GitHubAppMissing, Scope.authorize(&cluster, cfg, build));
    const result = try std.process.run(a, t.io, .{
        .argv = &.{ "openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048" },
        .timeout = .{ .deadline = .fromNow(t.io, .{ .clock = .awake, .raw = .fromSeconds(10) }) },
    });
    var secret_data = try j.from(a, .{
        .@"app-id" = try http.base64(a, "42"),
        .@"private-key" = try http.base64(a, result.stdout),
    });
    cluster.secret = try j.from(a, .{ .data = secret_data });
    try t.expectError(error.UnsupportedURL, Scope.authorize(&cluster, cfg, build));
    try j.put(a, &secret_data, "api-url", j.string(try http.base64(a, "https://ghe.example/api/v3")));
    cluster.secret = try j.from(a, .{ .data = secret_data });
    const scope = try Scope.authorize(&cluster, cfg, build);
    const client = kube.Client{ .a = a, .io = t.io, .server = "", .last_error = &message };
    try t.expectEqualStrings("controller", try scope.issue(&client, .controller, 0, mockPost));
    try t.expectEqualStrings("controller", try scope.issue(&client, .controller, 100, mockUnavailable));
    try t.expectEqualStrings("job", try scope.issue(&client, .fetch, 100, mockPost));
    try t.expectError(error.AuthFailed, scope.issue(&client, .fetch, 100, mockMissing));
    try t.expect(std.mem.find(u8, message, "remove its old grant") != null);
    try scope.sendStatus(&client, build, test_revision, try j.from(a, .{ .phase = "Succeeded" }), 101, mockPost);
    try t.expectError(error.UnsupportedURL, scope.sendStatus(&client, build, "../", .null, 101, mockPost));
    cluster.grants = .null;
    try t.expectError(error.InstallationNotAllowed, Scope.authorize(&cluster, cfg, build));
    cluster.unavailable = true;
    try t.expectError(error.ResolveFailed, Scope.authorize(&cluster, cfg, build));
    try t.expectError(error.ResolveFailed, scope.issue(&client, .controller, 3300, mockUnavailable));
}

test "GitHub token answers validate header safety and expiry, errors omit bearer and bound messages" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const no_expiry = try tokenAnswer(a, try j.encode(a, .{ .token = "example" }), 22);
    try t.expectEqual(22, no_expiry.expires);
    for ([_]S{
        "",
        "{}",
        "not json",
        try j.encode(a, .{ .token = "a\r\nb" }),
        try j.encode(a, .{ .token = "" }),
        try j.encode(a, .{ .token = "a", .expires_at = "never" }),
        try j.encode(a, .{ .token = "a", .expires_at = "1970-01-01T00:00:00Z" }),
    }) |bad| try t.expectError(error.ResolveFailed, tokenAnswer(a, bad, 22));
    const long = try std.mem.join(a, "", &@as([300]S, @splat("é")));
    try t.expectEqualStrings(long[0..400], githubMessage(a, try j.encode(a, .{ .message = long }), "example"));
    try t.expectEqualStrings("", githubMessage(a, try j.encode(a, .{ .message = "unexpected example" }), "example"));
    try t.expectEqualStrings("", githubMessage(a, "not json", "example"));
}
