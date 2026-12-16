const std = @import("std");
const j = @import("../json.zig");
const http = @import("../http.zig");
const federation = @import("federation.zig");
const plan = @import("plan.zig");
const mask = @import("progress.zig").mask;
const A = j.A;
const S = j.S;
const Io = std.Io;
const Env = std.process.Environ.Map;
const Refusal = plan.Refusal;
const get = federation.get;
const mem = std.mem;
const t = std.testing;

pub const Protocol = enum { responses, messages, gemini, chat };

const Provider = struct {
    name: S,
    key: S,
    base: S,
    base_env: ?S = null,
    protocol: Protocol = .chat,
    path: S = "/chat/completions",
    optional: bool = false,
};

const providers = [_]Provider{
    .{
        .name = "anthropic",
        .key = "ANTHROPIC_API_KEY",
        .base = "https://api.anthropic.com",
        .base_env = "ANTHROPIC_BASE_URL",
        .protocol = .messages,
        .path = "/v1/messages",
    },
    .{ .name = "azure.openai", .key = "AZURE_API_KEY", .base = "", .base_env = "AZURE_ENDPOINT" },
    .{
        .name = "chatgpt",
        .key = "CHATGPT_ACCESS_TOKEN",
        .base = "https://chatgpt.com/backend-api/codex",
        .base_env = "CHATGPT_API_BASE",
        .protocol = .responses,
        .path = "/responses",
    },
    .{ .name = "cohere", .key = "COHERE_API_KEY", .base = "https://api.cohere.ai/compatibility/v1" },
    .{
        .name = "copilot",
        .key = "GITHUB_COPILOT_API_KEY",
        .base = "https://api.githubcopilot.com",
        .base_env = "GITHUB_COPILOT_API_BASE",
    },
    .{ .name = "deepseek", .key = "DEEPSEEK_API_KEY", .base = "https://api.deepseek.com" },
    .{
        .name = "doubleword",
        .key = "DOUBLEWORD_API_KEY",
        .base = "https://api.doubleword.ai/v1",
        .base_env = "DOUBLEWORD_BASE_URL",
    },
    .{
        .name = "gcp.gemini",
        .key = "GEMINI_API_KEY",
        .base = "https://generativelanguage.googleapis.com",
        .protocol = .gemini,
    },
    .{ .name = "groq", .key = "GROQ_API_KEY", .base = "https://api.groq.com/openai/v1" },
    .{
        .name = "huggingface",
        .key = "HUGGINGFACE_API_KEY",
        .base = "https://router.huggingface.co",
        .path = "/v1/chat/completions",
    },
    .{
        .name = "hyperbolic",
        .key = "HYPERBOLIC_API_KEY",
        .base = "https://api.hyperbolic.xyz",
        .path = "/v1/chat/completions",
    },
    .{
        .name = "llamacpp",
        .key = "LLAMACPP_API_KEY",
        .base = "http://localhost:8080/v1",
        .base_env = "LLAMACPP_API_BASE_URL",
        .optional = true,
    },
    .{
        .name = "minimax",
        .key = "MINIMAX_API_KEY",
        .base = "https://api.minimax.io/anthropic",
        .base_env = "MINIMAX_ANTHROPIC_API_BASE",
        .protocol = .messages,
        .path = "/v1/messages",
    },
    .{ .name = "mira", .key = "MIRA_API_KEY", .base = "https://api.mira.network", .path = "/v1/chat/completions" },
    .{ .name = "mistral", .key = "MISTRAL_API_KEY", .base = "https://api.mistral.ai", .path = "/v1/chat/completions" },
    .{
        .name = "moonshot",
        .key = "MOONSHOT_API_KEY",
        .base = "https://api.moonshot.ai/v1",
        .base_env = "MOONSHOT_API_BASE",
    },
    .{
        .name = "ollama",
        .key = "OLLAMA_API_KEY",
        .base = "http://localhost:11434/v1",
        .base_env = "OLLAMA_API_BASE_URL",
        .optional = true,
    },
    .{
        .name = "openai",
        .key = "OPENAI_API_KEY",
        .base = "https://api.openai.com/v1",
        .base_env = "OPENAI_BASE_URL",
        .protocol = .responses,
        .path = "/responses",
    },
    .{
        .name = "opencode",
        .key = "OPENCODE_API_KEY",
        .base = "https://opencode.ai/inference",
        .base_env = "OPENCODE_BASE_URL",
        .path = "/openai/v1/chat/completions",
    },
    .{
        .name = "opencode-go",
        .key = "OPENCODE_API_KEY",
        .base = "https://opencode.ai/inference/go",
        .base_env = "OPENCODE_GO_BASE_URL",
        .path = "/openai/v1/chat/completions",
    },
    .{ .name = "openrouter", .key = "OPENROUTER_API_KEY", .base = "https://openrouter.ai/api/v1" },
    .{ .name = "perplexity", .key = "PERPLEXITY_API_KEY", .base = "https://api.perplexity.ai" },
    .{
        .name = "together",
        .key = "TOGETHER_API_KEY",
        .base = "https://api.together.xyz",
        .path = "/v1/chat/completions",
    },
    .{
        .name = "venice",
        .key = "VENICE_API_KEY",
        .base = "https://api.venice.ai/api/v1",
        .base_env = "VENICE_BASE_URL",
    },
    .{
        .name = "xai",
        .key = "XAI_API_KEY",
        .base = "https://api.x.ai",
        .protocol = .responses,
        .path = "/v1/responses",
    },
    .{
        .name = "xiaomimimo",
        .key = "XIAOMI_MIMO_API_KEY",
        .base = "https://api.xiaomimimo.com/v1",
        .base_env = "XIAOMI_MIMO_API_BASE",
    },
    .{ .name = "zai", .key = "ZAI_API_KEY", .base = "https://api.z.ai/api/paas/v4", .base_env = "ZAI_API_BASE" },
};

fn lookup(a: A, vendor: S, refusal: *Refusal) !Provider {
    var names: [providers.len]S = undefined;
    for (providers, 0..) |provider, i| {
        if (j.eq(provider.name, vendor)) return provider;
        names[i] = provider.name;
    }
    return refusal.failed(try j.fmt(a, "unknown provider `{s}`; use one of {s}", .{ vendor, try mem.join(a, ", ", &names) }));
}

fn endpoint(a: A, p: Provider, model: S, base_url: ?S, env: *const Env, read_env: bool, refusal: *Refusal) !S {
    var configured: ?S = null;
    if (read_env and p.base_env != null) {
        configured = get(env, p.base_env.?);
        if (configured == null and j.eq(p.name, "copilot")) configured = get(env, "COPILOT_BASE_URL");
        if (configured == null and j.eq(p.name, "chatgpt")) configured = get(env, "OPENAI_CHATGPT_API_BASE");
    }
    var base = mem.trimEnd(u8, base_url orelse configured orelse p.base, "/");
    if (base.len == 0) return refusal.failed("set the model API base URL");
    if (j.eq(p.name, "ollama") and configured != null and base_url == null and !mem.endsWith(u8, base, "/v1"))
        base = try j.fmt(a, "{s}/v1", .{base});
    if (j.eq(p.name, "azure.openai")) {
        const version = get(env, "AZURE_API_VERSION") orelse "2024-10-21";
        return j.fmt(a, "{s}/openai/deployments/{s}{s}?api-version={s}", .{ base, try http.escape(a, model), p.path, try http.escape(a, version) });
    }
    if (p.protocol == .gemini) return j.fmt(a, "{s}/v1beta/models/{s}:generateContent", .{ base, try http.escape(a, model) });
    if (p.protocol == .messages) {
        for ([_]S{ "/v1/messages", "/messages", "/v1" }) |suffix| if (mem.cutSuffix(u8, base, suffix)) |trimmed| {
            base = trimmed;
            break;
        };
    }
    return mem.concat(a, u8, &.{ base, p.path });
}

pub const Client = struct {
    a: A,
    io: Io,
    protocol: Protocol,
    vendor: S,
    model: S,
    url: S,
    source: ?federation.Source,
    access: federation.Access,
    azure_key: bool,

    pub fn connect(a: A, io: Io, env: *const Env, vendor: S, model: S, base_url: ?S, refusal: *Refusal) !Client {
        const p = try lookup(a, vendor, refusal);
        const override = mem.trim(u8, get(env, "AIGO_MODEL_API_KEY") orelse "", &std.ascii.whitespace);
        const source = if (override.len == 0) try federation.fromEnv(a, env, vendor, refusal) else null;
        const azure = j.eq(vendor, "azure.openai");
        const key = if (override.len != 0) override else get(env, p.key);
        const token = key orelse if (azure) get(env, "AZURE_TOKEN") orelse "" else "";
        if (source == null and token.len == 0 and !p.optional)
            return refusal.missing(try j.fmt(a, "set {s}", .{if (azure) "AZURE_API_KEY or AZURE_TOKEN" else p.key}));
        const url = try endpoint(a, p, model, base_url, env, override.len == 0 and source == null, refusal);
        return .{
            .a = a,
            .io = io,
            .protocol = p.protocol,
            .vendor = vendor,
            .model = model,
            .url = url,
            .source = source,
            .access = if (source) |s| try s.exchange(a, io, 30, refusal) else .{ .token = token },
            .azure_key = azure and key != null,
        };
    }

    fn headers(self: Client, a: A) ![]const http.Header {
        var list: std.ArrayList(http.Header) = .empty;
        try list.append(a, .{ .name = "content-type", .value = "application/json" });
        if (self.protocol == .messages) try list.append(a, .{ .name = "anthropic-version", .value = "2023-06-01" });
        const token = self.access.token;
        if (token.len != 0) {
            const key: S = if (self.source != null) "authorization" else if (self.azure_key) "api-key" else switch (self.protocol) {
                .messages => "x-api-key",
                .gemini => "x-goog-api-key",
                else => "authorization",
            };
            try list.append(a, .{ .name = key, .value = if (j.eq(key, "authorization")) try j.fmt(a, "Bearer {s}", .{token}) else token });
        }
        return list.items;
    }

    pub fn call(self: *Client, tmp: A, body: S, budget: plan.Budget, refusal: *Refusal) !j.V {
        if (self.source) |source| {
            if (plan.now(self.io) >= self.access.renew_at) {
                self.access = source.exchange(self.a, self.io, budget.remaining(self.io), refusal) catch |err| {
                    if (err == error.ModelRefused) refusal.reason = "ModelFailed";
                    return err;
                };
            }
        }
        const remaining = budget.remaining(self.io);
        if (remaining == 0) return refusal.reject("BudgetSpent", "ran for 1200 s");
        const reply = http.request(tmp, self.io, self.url, .{
            .method = .POST,
            .headers = try self.headers(tmp),
            .body = body,
            .max_bytes = 16 << 20,
            .timeout_seconds = remaining,
        }) catch |err| {
            if (err == error.TimedOut) return refusal.reject("BudgetSpent", "ran for 1200 s");
            return refusal.failed(try j.fmt(self.a, "model request failed: {s}", .{@errorName(err)}));
        };
        if (!reply.success()) {
            const safe = try mask(tmp, &.{.{ .name = "model", .value = self.access.token }}, reply.body);
            const n = @import("repo.zig").floor(safe, 1024);
            return refusal.failed(try j.fmt(self.a, "model API returned HTTP {d}: {s}", .{ reply.status, safe[0..n] }));
        }
        return j.parse(self.a, reply.body) catch return refusal.failed("the model reply is not valid JSON");
    }
};

test "provider credentials and endpoints match the selected protocol" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Env.init(a);
    var refusal: Refusal = undefined;
    try t.expectError(error.ModelRefused, Client.connect(a, t.io, &env, "gemini", "future", null, &refusal));
    try t.expect(mem.find(u8, refusal.detail, "gcp.gemini") != null);
    try t.expectError(error.ModelRefused, Client.connect(a, t.io, &env, "hyperbolic", "future", null, &refusal));
    try t.expectEqualStrings("set HYPERBOLIC_API_KEY", refusal.detail);
    try env.put("ANTHROPIC_BASE_URL", "https://example.test/proxy/v1/");
    try env.put("ANTHROPIC_API_KEY", "fixture");
    const messages = try Client.connect(a, t.io, &env, "anthropic", "future", null, &refusal);
    try t.expectEqualStrings("https://example.test/proxy/v1/messages", messages.url);
    try t.expectEqualStrings("x-api-key", (try messages.headers(a))[2].name);
    try env.put("AIGO_MODEL_API_KEY", " override ");
    try env.put("AIGO_TOKEN_EXCHANGE_URL", "must-not-run");
    const openai = try Client.connect(a, t.io, &env, "openai", "future", null, &refusal);
    try t.expectEqualStrings("https://api.openai.com/v1/responses", openai.url);
    try t.expectEqualStrings("Bearer override", (try openai.headers(a))[1].value);
    const gemini = try Client.connect(a, t.io, &env, "gcp.gemini", "new:model", "https://example.test/", &refusal);
    try t.expectEqualStrings("https://example.test/v1beta/models/new%3Amodel:generateContent", gemini.url);
    try t.expectEqualStrings("x-goog-api-key", (try gemini.headers(a))[1].name);
}
