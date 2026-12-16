const std = @import("std");
const j = @import("../json.zig");
const http = @import("../http.zig");
const plan = @import("plan.zig");
const mask = @import("progress.zig").mask;
const A = j.A;
const S = j.S;
const V = j.V;
const Env = std.process.Environ.Map;
const Refusal = plan.Refusal;
const mem = std.mem;
const t = std.testing;

pub fn get(env: *const Env, key: S) ?S {
    const value = env.get(key) orelse return null;
    return if (value.len == 0) null else value;
}

fn required(env: *const Env, comptime key: S, refusal: *Refusal) !S {
    return get(env, key) orelse refusal.missing("set " ++ key);
}

const Grant = union(enum) {
    form: struct { subject: S, fields: V },
    openai: struct { id: S, service: S },
    anthropic: struct { rule: S, org: S, workspace: ?S, service: ?S },
};

pub const Source = struct {
    url: S,
    file: S,
    grant: Grant,

    fn vendor(self: Source) S {
        return switch (self.grant) {
            .form => "the token endpoint",
            .openai => "OpenAI",
            .anthropic => "Anthropic",
        };
    }

    fn check(self: Source) S {
        return switch (self.grant) {
            .form => "check that the token endpoint trusts the cluster's service account issuer, the token's audience and subject, and the form fields",
            .openai => "check the identity provider, its audience, its uploaded keys and the service account's mapping",
            .anthropic => "check the federation rule, its audience and the issuer's keys. The Console's authentication history has the reason",
        };
    }

    fn body(self: Source, a: A, jwt: S) !S {
        return switch (self.grant) {
            .form => |form| blk: {
                var data: std.ArrayList(u8) = .empty;
                try field(&data, a, form.subject, jwt);
                const keys = try a.dupe(S, form.fields.object.keys());
                mem.sortUnstable(S, keys, {}, less);
                for (keys) |key| try field(&data, a, key, j.str(form.fields, key));
                break :blk data.items;
            },
            .openai => |p| j.encode(a, .{
                .grant_type = "urn:ietf:params:oauth:grant-type:token-exchange",
                .subject_token_type = "urn:ietf:params:oauth:token-type:jwt",
                .subject_token = jwt,
                .identity_provider_id = p.id,
                .service_account_id = p.service,
            }),
            .anthropic => |p| j.encode(a, .{
                .grant_type = "urn:ietf:params:oauth:grant-type:jwt-bearer",
                .assertion = jwt,
                .federation_rule_id = p.rule,
                .organization_id = p.org,
                .workspace_id = p.workspace,
                .service_account_id = p.service,
            }),
        };
    }

    pub fn exchange(self: Source, a: A, io: std.Io, timeout: u32, refusal: *Refusal) !Access {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const tmp = arena.allocator();
        const raw = std.Io.Dir.cwd().readFileAlloc(io, self.file, tmp, .limited(1 << 20)) catch |err| {
            return refusal.missing(try j.fmt(a, "cannot read the service account token {s}: {s}", .{ self.file, @errorName(err) }));
        };
        const jwt = mem.trim(u8, raw, &std.ascii.whitespace);
        if (jwt.len == 0 or !std.unicode.utf8ValidateSlice(jwt)) return refusal.missing("the service account token is empty or invalid");
        const limit = @min(timeout, 30);
        const start = plan.now(io);
        const reply = http.request(tmp, io, self.url, .{
            .method = .POST,
            .headers = &.{.{ .name = "content-type", .value = if (self.grant == .form) "application/x-www-form-urlencoded" else "application/json" }},
            .body = try self.body(tmp, jwt),
            .timeout_seconds = limit,
            .max_bytes = 16 << 20,
        }) catch |err| {
            if (err == error.TimedOut) return refusal.failed(try j.fmt(a, "{s} did not answer in {d} s", .{ self.vendor(), limit }));
            return refusal.failed(try j.fmt(a, "{s}: {s}", .{ self.vendor(), @errorName(err) }));
        };
        if (!reply.success()) {
            const part = reply.body[0..@min(4096, reply.body.len)];
            const safe = try mask(tmp, &.{ .{ .name = "identity", .value = jwt }, .{ .name = "identity", .value = try http.escape(tmp, jwt) } }, part);
            const view = try std.unicode.Utf8View.init(safe);
            var it = view.iterator();
            const status: std.http.Status = @fromBackingInt(@as(u10, @intCast(reply.status)));
            const text = try j.fmt(a, "{s} refused the service account token ({d} {s}): {s}", .{
                self.vendor(),
                reply.status,
                status.phrase() orelse "",
                mem.trim(u8, it.peek(1024), &std.ascii.whitespace),
            });
            if (reply.status >= 400 and reply.status < 500) return refusal.missing(try j.fmt(a, "{s}. {s}", .{ text, self.check() }));
            return refusal.failed(text);
        }
        const reply_value = j.parse(tmp, reply.body) catch return refusal.failed(try j.fmt(a, "{s}'s token reply: invalid JSON", .{self.vendor()}));
        return self.access(a, reply_value, start, refusal);
    }

    fn access(self: Source, a: A, reply: V, start: i64, refusal: *Refusal) !Access {
        const token = j.str(reply, "access_token");
        const seconds = j.int(j.get(reply, "expires_in"), -1);
        const kind = j.get(reply, "token_type");
        if (token.len == 0 or seconds < 0 or (kind != .null and kind != .string) or mem.findAny(u8, token, "\r\n\x00") != null)
            return refusal.failed(try j.fmt(a, "{s}'s token reply: invalid access token or expiry", .{self.vendor()}));
        if (kind == .string and !std.ascii.eqlIgnoreCase(kind.string, "bearer"))
            return refusal.missing(try j.fmt(a, "{s} returned a token of type `{s}`, not a bearer token. {s}", .{ self.vendor(), kind.string, self.check() }));
        return .{ .token = try a.dupe(u8, token), .renew_at = start +| @divTrunc(seconds *| 3, 4) };
    }
};

pub const Access = struct { token: S, renew_at: i64 = std.math.maxInt(i64) };

fn less(_: void, l: S, r: S) bool {
    return mem.order(u8, l, r) == .lt;
}

fn field(out: *std.ArrayList(u8), a: A, key: S, value: S) !void {
    if (out.items.len != 0) try out.append(a, '&');
    try formEncode(out, a, key);
    try out.append(a, '=');
    try formEncode(out, a, value);
}

fn formEncode(out: *std.ArrayList(u8), a: A, input: S) !void {
    const hex = "0123456789ABCDEF";
    for (input) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', '*' => try out.append(a, c),
        ' ' => try out.append(a, '+'),
        else => try out.appendSlice(a, &.{ '%', hex[c >> 4], hex[c & 15] }),
    };
}

pub fn fromEnv(a: A, env: *const Env, vendor: S, refusal: *Refusal) !?Source {
    if (get(env, "AIGO_TOKEN_EXCHANGE_URL")) |url| {
        const subject = try required(env, "AIGO_TOKEN_EXCHANGE_SUBJECT_FIELD", refusal);
        const bad = "AIGO_TOKEN_EXCHANGE_FORM is not a JSON object of strings";
        const form = j.parse(a, get(env, "AIGO_TOKEN_EXCHANGE_FORM") orelse "{}") catch return refusal.missing(bad);
        if (form != .object) return refusal.missing(bad);
        for (form.object.values()) |v| if (v != .string) return refusal.missing(bad);
        if (form.object.contains(subject)) return refusal.missing(try j.fmt(a, "AIGO_TOKEN_EXCHANGE_FORM must not hold {s}", .{subject}));
        return .{ .url = url, .file = try required(env, "AIGO_TOKEN_EXCHANGE_TOKEN_FILE", refusal), .grant = .{ .form = .{ .subject = subject, .fields = form } } };
    }
    if (j.eq(vendor, "anthropic") and get(env, "ANTHROPIC_API_KEY") == null) {
        const rule = get(env, "ANTHROPIC_FEDERATION_RULE_ID") orelse return null;
        const org = try required(env, "ANTHROPIC_ORGANIZATION_ID", refusal);
        return .{
            .url = "https://api.anthropic.com/v1/oauth/token",
            .file = try required(env, "ANTHROPIC_IDENTITY_TOKEN_FILE", refusal),
            .grant = .{ .anthropic = .{
                .rule = rule,
                .org = org,
                .workspace = get(env, "ANTHROPIC_WORKSPACE_ID"),
                .service = get(env, "ANTHROPIC_SERVICE_ACCOUNT_ID"),
            } },
        };
    }
    if (j.eq(vendor, "openai") and get(env, "OPENAI_API_KEY") == null) {
        const id = get(env, "OPENAI_IDENTITY_PROVIDER_ID") orelse return null;
        const service = try required(env, "OPENAI_SERVICE_ACCOUNT_ID", refusal);
        return .{
            .url = "https://auth.openai.com/oauth/token",
            .file = try required(env, "OPENAI_IDENTITY_TOKEN_FILE", refusal),
            .grant = .{ .openai = .{ .id = id, .service = service } },
        };
    }
    return null;
}

test "custom exchange overrides vendor, form is sorted and cannot override subject" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var refusal: Refusal = undefined;
    var env = Env.init(a);
    try env.put("ANTHROPIC_API_KEY", "fixture");
    try env.put("AIGO_TOKEN_EXCHANGE_URL", "https://login.example/token");
    try t.expectError(error.ModelRefused, fromEnv(a, &env, "anthropic", &refusal));
    try t.expectEqualStrings("set AIGO_TOKEN_EXCHANGE_SUBJECT_FIELD", refusal.detail);
    try env.put("AIGO_TOKEN_EXCHANGE_SUBJECT_FIELD", "client_assertion");
    try env.put("AIGO_TOKEN_EXCHANGE_TOKEN_FILE", "projected");
    for ([_]S{ "[]", "bad", "{\"n\":1}", "{\"client_assertion\":\"x\"}" }) |bad| {
        try env.put("AIGO_TOKEN_EXCHANGE_FORM", bad);
        try t.expectError(error.ModelRefused, fromEnv(a, &env, "anthropic", &refusal));
    }
    try env.put("AIGO_TOKEN_EXCHANGE_FORM", "{\"scope\":\"a b/.default\",\"grant_type\":\"x&y=z\"}");
    const source = (try fromEnv(a, &env, "anthropic", &refusal)).?;
    try t.expectEqualStrings("client_assertion=jwt%2B%2F%3D&grant_type=x%26y%3Dz&scope=a+b%2F.default", try source.body(a, "jwt+/="));
}

test "vendor grants, key precedence, token type and renewal at three quarters" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var refusal: Refusal = undefined;
    var env = Env.init(a);
    try env.put("OPENAI_IDENTITY_PROVIDER_ID", "id");
    try t.expectError(error.ModelRefused, fromEnv(a, &env, "openai", &refusal));
    try t.expectEqualStrings("set OPENAI_SERVICE_ACCOUNT_ID", refusal.detail);
    try env.put("OPENAI_SERVICE_ACCOUNT_ID", "service");
    try env.put("OPENAI_IDENTITY_TOKEN_FILE", "projected");
    const openai = (try fromEnv(a, &env, "openai", &refusal)).?;
    const body = try j.parse(a, try openai.body(a, "jwt"));
    try t.expectEqualStrings("jwt", j.str(body, "subject_token"));
    try t.expectEqualStrings("urn:ietf:params:oauth:grant-type:token-exchange", j.str(body, "grant_type"));
    try env.put("OPENAI_API_KEY", "fixture");
    try t.expect(try fromEnv(a, &env, "openai", &refusal) == null);
    try env.put("ANTHROPIC_FEDERATION_RULE_ID", "rule");
    try env.put("ANTHROPIC_ORGANIZATION_ID", "org");
    try env.put("ANTHROPIC_IDENTITY_TOKEN_FILE", "projected");
    const anthropic = (try fromEnv(a, &env, "anthropic", &refusal)).?;
    const grant = try j.parse(a, try anthropic.body(a, "jwt"));
    try t.expectEqualStrings("jwt", j.str(grant, "assertion"));
    try t.expectEqualStrings("rule", j.str(grant, "federation_rule_id"));
    try t.expect(!grant.object.contains("workspace_id"));
    var reply = try j.from(a, .{ .access_token = "fixture", .expires_in = 3600, .token_type = "BEARER" });
    const access = try anthropic.access(a, reply, 100, &refusal);
    try t.expectEqual(2800, access.renew_at);
    try j.set(a, &reply, "token_type", "N_A");
    try t.expectError(error.ModelRefused, anthropic.access(a, reply, 0, &refusal));
    try t.expectEqualStrings("ModelKeyMissing", refusal.reason);
}
