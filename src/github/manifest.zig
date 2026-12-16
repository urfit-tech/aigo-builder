const std = @import("std");
const j = @import("../json.zig");
const auth = @import("auth.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const mem = std.mem;
const t = std.testing;

pub const usage =
    \\Usage: aigo-builder github-app manifest --webhook-url <url> [--name <name>] [--redirect-url <url>]
    \\       aigo-builder github-app create --webhook-url <url> [options]
    \\
    \\  --webhook-url <url>   Public receiver URL ending in /hooks/github-app
    \\  --name <name>         App name (default AIGO Builder)
    \\  --redirect-url <url>  Callback URL (create defaults to a loopback listener)
    \\
    \\Create options
    \\  --organization <org>  Register for this organization instead of your account
    \\  --github-url <url>    GitHub server (default https://github.com)
    \\  --api-url <url>       GitHub REST API (default https://api.github.com)
    \\  --secret <name>       Secret name (default github-app)
    \\  --namespace <name>    Controller namespace (default builder-system)
    \\
;

pub const Options = struct {
    mode: enum { manifest, create },
    webhook_url: S = "",
    name: S = "AIGO Builder",
    redirect_url: ?S = null,
    organization: ?S = null,
    github_url: S = "https://github.com",
    api_url: S = auth.default_api,
    secret: S = "github-app",
    namespace: S = "builder-system",

    pub fn parse(a: A, args: []const S) !Options {
        if (args.len == 0) return error.MissingSubcommand;
        var options = Options{
            .mode = if (j.eq(args[0], "manifest")) .manifest else if (j.eq(args[0], "create")) .create else return error.InvalidSubcommand,
        };
        const flags = [_][2]S{
            .{ "--webhook-url", "webhook_url" },
            .{ "--name", "name" },
            .{ "--redirect-url", "redirect_url" },
            .{ "--organization", "organization" },
            .{ "--github-url", "github_url" },
            .{ "--api-url", "api_url" },
            .{ "--secret", "secret" },
            .{ "--namespace", "namespace" },
        };
        var seen: [flags.len]bool = @splat(false);
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const pair = mem.cutScalar(u8, args[i], '=');
            const key = if (pair) |kv| kv[0] else args[i];
            const value = if (pair) |kv| kv[1] else blk: {
                i += 1;
                if (i == args.len or mem.startsWith(u8, args[i], "-")) return error.MissingOptionValue;
                break :blk args[i];
            };
            if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidOptionValue;
            inline for (flags, 0..) |flag, index| {
                if (j.eq(key, flag[0])) {
                    if (options.mode == .manifest and index >= 3) return error.InvalidOption;
                    if (seen[index]) return error.DuplicateOption;
                    seen[index] = true;
                    @field(options, flag[1]) = value;
                    break;
                }
            } else return error.InvalidOption;
        }
        if (options.webhook_url.len == 0) return error.MissingWebhookUrl;
        if (auth.webUri(options.webhook_url) == null) return error.InvalidWebhookUrl;
        if (options.redirect_url) |url| if (auth.webUri(url) == null) return error.InvalidRedirectUrl;
        if (options.organization) |org| if (!auth.segment(org)) return error.InvalidOrganization;
        if (options.mode == .create) {
            _ = try auth.serverHost(a, options.github_url);
            _ = try auth.serverHost(a, options.api_url);
        }
        return options;
    }

    pub fn manifest(options: Options, a: A, redirect: ?S) !V {
        return j.from(a, .{
            .name = options.name,
            .url = "https://github.com/urfit-tech/aigo-builder",
            .description = "Builds container images of pushed commits with AIGO Builder.",
            .hook_attributes = .{ .url = options.webhook_url, .active = true },
            .redirect_url = redirect,
            .public = false,
            .default_permissions = .{ .contents = "read", .metadata = "read", .statuses = "write" },
            .default_events = .{"push"},
        });
    }

    pub fn form(options: Options, a: A, host: S, state: S) !S {
        const github = mem.trimEnd(u8, options.github_url, "/");
        const owner = if (options.organization) |org| try j.fmt(a, "/organizations/{s}", .{org}) else "";
        const action = try j.fmt(a, "{s}{s}/settings/apps/new?state={s}", .{ github, owner, state });
        const redirect = options.redirect_url orelse try j.fmt(a, "http://{s}/callback", .{host});
        const value = try options.manifest(a, redirect);
        const page =
            \\<!doctype html><meta charset=utf-8><title>Create the GitHub App</title>
            \\<form method=post action="{s}"><input type=hidden name=manifest value="{s}">
            \\<p>AIGO Builder will ask GitHub to create the App below.</p>
            \\<pre>{s}</pre><button type=submit>Create on GitHub</button></form>
        ;
        return j.fmt(a, page, .{
            try escape(a, action),
            try escape(a, try j.encode(a, value)),
            try escape(a, try pretty(a, value)),
        });
    }

    pub fn makeSecret(options: Options, a: A, converted: V) !V {
        const id = j.get(converted, "id");
        const app_id = switch (id) {
            .integer => |n| if (n > 0) try j.fmt(a, "{d}", .{n}) else return error.InvalidConversion,
            .number_string => |s| blk: {
                _ = std.fmt.parseUnsigned(u64, s, 10) catch return error.InvalidConversion;
                break :blk s;
            },
            else => return error.InvalidConversion,
        };
        for ([_]S{ "client_id", "pem", "webhook_secret" }) |key| {
            if (mem.trim(u8, j.str(converted, key), &std.ascii.whitespace).len == 0) return error.InvalidConversion;
        }
        const api: ?S = if (j.eq(mem.trimEnd(u8, options.api_url, "/"), auth.default_api)) null else options.api_url;
        return j.from(a, .{
            .apiVersion = "v1",
            .kind = "Secret",
            .metadata = .{
                .name = options.secret,
                .namespace = options.namespace,
                .annotations = .{ .@"builder.aigo.dev/github-app" = j.str(converted, "html_url") },
            },
            .type = "Opaque",
            .stringData = .{
                .@"app-id" = app_id,
                .@"client-id" = j.str(converted, "client_id"),
                .@"private-key" = j.str(converted, "pem"),
                .@"webhook-secret" = j.str(converted, "webhook_secret"),
                .@"api-url" = api,
            },
        });
    }
};

pub fn pretty(a: A, value: V) !S {
    return std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2 });
}

fn escape(a: A, value: S) !S {
    var out: std.ArrayList(u8) = .empty;
    for (value) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&#39;"),
        else => try out.append(a, c),
    };
    return out.items;
}

test "manifest CLI emits least privilege push only and omits unset redirect" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts = try Options.parse(a, &.{ "manifest", "--webhook-url=https://hooks.example/hooks/github-app" });
    try t.expect(j.equal(try opts.manifest(a, opts.redirect_url), try j.parse(a,
        \\{"name":"AIGO Builder","url":"https://github.com/urfit-tech/aigo-builder",
        \\"description":"Builds container images of pushed commits with AIGO Builder.",
        \\"hook_attributes":{"url":"https://hooks.example/hooks/github-app","active":true},"public":false,
        \\"default_permissions":{"contents":"read","metadata":"read","statuses":"write"},"default_events":["push"]}
    )));
    const custom = try Options.parse(a, &.{ "manifest", "--name", "App", "--webhook-url", "https://example.test/hooks", "--redirect-url", "http://127.0.0.1:8/callback" });
    const value = try custom.manifest(a, custom.redirect_url);
    try t.expectEqualStrings("App", j.str(value, "name"));
    try t.expectEqualStrings("http://127.0.0.1:8/callback", j.str(value, "redirect_url"));
    try t.expectError(error.MissingWebhookUrl, Options.parse(a, &.{"create"}));
    try t.expectError(error.InvalidOption, Options.parse(a, &.{ "manifest", "--secret", "other" }));
    try t.expectError(error.DuplicateOption, Options.parse(a, &.{ "manifest", "--name=a", "--name=b" }));
    try t.expectError(error.InvalidServerUrl, Options.parse(a, &.{ "create", "--webhook-url=https://example.test", "--api-url=http://example.test" }));
}

test "organization form escapes attributes, redirect and visible JSON" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts = try Options.parse(a, &.{
        "create",         "--name",  "<x\" onload=\"&'>", "--webhook-url",        "https://h.example/hook",
        "--organization", "example", "--github-url",      "https://git.example/",
    });
    const page = try opts.form(a, "127.0.0.1:7", "s&x=1");
    try t.expect(mem.find(u8, page, "<x") == null and mem.find(u8, page, "\" onload") == null);
    try t.expect(mem.find(u8, page, "https://git.example/organizations/example/settings/apps/new?state=s&amp;x=1") != null);
    try t.expect(mem.find(u8, page, "http://127.0.0.1:7/callback") != null);
}

test "conversion allowlists only the Secret fields the controller reads" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var opts = Options{ .mode = .create, .api_url = "https://api.github.com/" };
    var converted = try j.from(a, .{
        .id = 42,
        .client_id = "id",
        .client_secret = "unused",
        .webhook_secret = "hook",
        .pem = "key",
        .html_url = "https://example.test/app",
    });
    const actual = try opts.makeSecret(a, converted);
    try t.expect(j.equal(actual, try j.parse(a,
        \\{"apiVersion":"v1","kind":"Secret","type":"Opaque",
        \\"metadata":{"name":"github-app","namespace":"builder-system","annotations":{"builder.aigo.dev/github-app":"https://example.test/app"}},
        \\"stringData":{"app-id":"42","client-id":"id","private-key":"key","webhook-secret":"hook"}}
    )));
    opts.api_url = "https://git.example/api/v3/";
    opts.namespace = "system";
    opts.secret = "custom";
    const other = try opts.makeSecret(a, converted);
    try t.expectEqualStrings(opts.api_url, j.text(j.path(other, "stringData.api-url")));
    try t.expectEqualStrings("system", j.text(j.path(other, "metadata.namespace")));
    try t.expectEqualStrings("custom", j.text(j.path(other, "metadata.name")));
    try j.put(a, &converted, "webhook_secret", .null);
    try t.expectError(error.InvalidConversion, opts.makeSecret(a, converted));
}
