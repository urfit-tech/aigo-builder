const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const mem = std.mem;

pub const Provider = enum {
    github,
    github_app,
    gitlab,
    gitea,
    bitbucket,
    generic,

    pub fn route(prefix: S, path: S) ?Provider {
        const suffix = mem.cutPrefix(u8, path, mem.trimEnd(u8, prefix, "/")) orelse return null;
        const segment = mem.cutPrefix(u8, suffix, "/") orelse return null;
        if (j.eq(segment, "github")) return .github;
        if (j.eq(segment, "github-app")) return .github_app;
        if (j.eq(segment, "gitlab")) return .gitlab;
        if (j.eq(segment, "gitea") or j.eq(segment, "forgejo")) return .gitea;
        if (j.eq(segment, "bitbucket")) return .bitbucket;
        if (j.eq(segment, "generic")) return .generic;
        return null;
    }

    pub fn eventHeader(provider: Provider) ?S {
        return switch (provider) {
            .github, .github_app => "x-github-event",
            .gitlab => "x-gitlab-event",
            .gitea => "x-gitea-event",
            .bitbucket => "x-event-key",
            .generic => null,
        };
    }

    pub fn deliveryHeader(provider: Provider) S {
        return switch (provider) {
            .github, .github_app => "x-github-delivery",
            .gitlab => "x-gitlab-event-uuid",
            .gitea => "x-gitea-delivery",
            .bitbucket => "x-request-uuid",
            .generic => "webhook-id",
        };
    }

    fn event(provider: Provider, name: S) Event {
        switch (provider) {
            .github, .github_app => {
                if (j.eq(name, "ping")) return .ping;
                if (j.eq(name, "push")) return .push;
            },
            .gitea => if (j.eq(name, "push")) return .push,
            .gitlab => if (j.eq(name, "Push Hook") or j.eq(name, "Tag Push Hook")) return .push,
            .bitbucket => if (j.eq(name, "repo:push")) return .push,
            .generic => return .push,
        }
        return .other;
    }
};

const Event = enum { push, ping, other };
const max_refs = 32;
const max_ref_len = 1024;
const heads = "refs/heads/";
const tags = "refs/tags/";

pub const Delivery = struct {
    event: Event,
    repositories: std.ArrayList(S) = .empty,
    refs: std.ArrayList(S) = .empty,

    fn addRepository(d: *Delivery, a: A, url: S) !void {
        const key = core.repoKey(a, url) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        if (!d.hasRepository(key)) try d.repositories.append(a, key);
    }

    pub fn hasRepository(d: *const Delivery, key: S) bool {
        for (d.repositories.items) |repo| if (j.eq(repo, key)) return true;
        return false;
    }

    fn addRef(d: *Delivery, a: A, prefix: S, name: S) !void {
        if (name.len > max_ref_len - prefix.len) return error.InvalidRef;
        const ref = if (prefix.len == 0) name else try j.fmt(a, "{s}{s}", .{ prefix, name });
        if (!mem.startsWith(u8, ref, heads) and !mem.startsWith(u8, ref, tags)) return error.InvalidRef;
        for (ref) |c| if (c <= ' ' or c == 127) return error.InvalidRef;
        try d.refs.append(a, ref);
    }

    pub fn pushed(d: *const Delivery, build: V) bool {
        const git = j.path(build, "spec.source.git");
        if (git != .object) return false;
        const followed = j.text(git.object.get("ref") orelse j.string("HEAD"));
        const resolved = j.path(build, "status.resolvedRef");
        for (d.refs.items) |ref| {
            if (j.eq(followed, "HEAD")) {
                if (resolved == .null or j.eq(j.text(resolved), ref)) return true;
            } else if (mem.startsWith(u8, followed, "refs/")) {
                if (j.eq(followed, ref)) return true;
            } else if (j.eq(followed, core.shortRef(ref))) return true;
        }
        return false;
    }

    fn bitbucket(d: *Delivery, a: A, root: V) !void {
        const repo = try optionalObject(root, "repository");
        const links = try optionalObject(repo, "links");
        const html = try optionalObject(links, "html");
        if (try optionalString(html, "href")) |url| try d.addRepository(a, url);
        if (try optionalString(repo, "full_name")) |name|
            try d.addRepository(a, try j.fmt(a, "https://bitbucket.org/{s}", .{name}));

        const push = try optionalObject(root, "push");
        if (push == .null) return;
        const changes = push.object.get("changes") orelse return;
        if (changes != .array) return error.InvalidJson;
        for (j.items(changes), 0..) |change, i| {
            if (change != .object) return error.InvalidJson;
            const new = try optionalObject(change, "new");
            const kind = try optionalString(new, "type");
            const name = try optionalString(new, "name");
            if (d.event != .push or i >= max_refs or kind == null or name == null) continue;
            if (j.eq(kind.?, "branch")) {
                try d.addRef(a, heads, name.?);
            } else if (j.eq(kind.?, "tag")) {
                try d.addRef(a, tags, name.?);
            }
        }
    }
};

fn optionalObject(value: V, key: S) !V {
    const field = j.get(value, key);
    if (field != .null and field != .object) return error.InvalidJson;
    return field;
}

fn optionalString(value: V, key: S) !?S {
    return switch (j.get(value, key)) {
        .null => null,
        .string => |s| s,
        else => error.InvalidJson,
    };
}

pub fn parse(a: A, provider: Provider, event: S, body: S) !Delivery {
    const root = j.parse(a, body) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidJson,
    };
    if (root != .object) return error.InvalidJson;
    var d = Delivery{ .event = provider.event(event) };
    switch (provider) {
        .bitbucket => try d.bitbucket(a, root),
        .generic => {
            if (try optionalString(root, "repository")) |url| try d.addRepository(a, url);
            const ref = try optionalString(root, "ref") orelse return error.InvalidRef;
            try d.addRef(a, if (mem.startsWith(u8, ref, "refs/")) "" else heads, ref);
        },
        .github, .github_app, .gitea, .gitlab => {
            const lab = provider == .gitlab;
            const repo = try optionalObject(root, if (lab) "project" else "repository");
            const fields: [3]S = if (lab)
                .{ "git_http_url", "git_ssh_url", "web_url" }
            else
                .{ "clone_url", "ssh_url", "html_url" };
            for (fields) |key| {
                if (try optionalString(repo, key)) |url| try d.addRepository(a, url);
            }
            if (d.event == .push) {
                const ref = j.get(root, "ref");
                const deleted = root.object.get("deleted") orelse V{ .bool = false };
                const after = root.object.get("after") orelse j.string("");
                if (ref != .string or deleted != .bool or after != .string) return error.InvalidRef;
                const zeros = after.string.len != 0 and mem.allEqual(u8, after.string, '0');
                if (!deleted.bool and !zeros) try d.addRef(a, "", ref.string);
            }
        },
    }
    return d;
}

test "routes are exact and the Forgejo alias shares Gitea delivery ids" {
    const t = std.testing;
    try t.expectEqual(.gitea, Provider.route("/hooks/", "/hooks/forgejo").?);
    try t.expectEqual(.github_app, Provider.route("/", "/github-app").?);
    for ([_]S{ "/hooks/", "/hooks/GitHub", "/hooks/github/", "/other/github", "/hooksx/github", "/hooks/github_app" }) |bad| {
        try t.expect(Provider.route("/hooks", bad) == null);
    }
}

test "repository transports deduplicate but nonstandard ports stay distinct" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const github = try parse(a, .github, "push",
        \\{"ref":"refs/heads/main","repository":{"clone_url":"https://github.com/Example/App.git",
        \\ "ssh_url":"git@github.com:example/app.git","html_url":"https://github.com/example/App"}}
    );
    try t.expectEqual(1, github.repositories.items.len);
    try t.expect(github.hasRepository("github.com/example/app"));
    const gitlab = try parse(a, .gitlab, "Tag Push Hook",
        \\{"ref":"refs/tags/v1","project":{"git_http_url":"https://git.example/Org/App.git",
        \\ "git_ssh_url":"git@git.example:Org/App.git","web_url":"https://git.example/Org/App"}}
    );
    try t.expectEqual(1, gitlab.repositories.items.len);
    try t.expectEqualStrings("refs/tags/v1", gitlab.refs.items[0]);
    const tea = try parse(a, .gitea, "push",
        \\{"ref":"refs/heads/main","repository":{"clone_url":"http://git.example:3000/team/api.git",
        \\ "ssh_url":"ssh://git@git.example:2222/team/api.git"}}
    );
    try t.expectEqual(2, tea.repositories.items.len);
    try t.expect(tea.hasRepository("git.example:2222/team/api"));
    try t.expect(tea.hasRepository("git.example:3000/team/api"));
    const generic = try parse(a, .generic, "",
        \\{"repository":"https://git.example/team/api.git","ref":"main"}
    );
    try t.expectEqualStrings("refs/heads/main", generic.refs.items[0]);
    try t.expect(generic.hasRepository("git.example/team/api"));
}

test "Bitbucket limits changes before discarding deletions and unknown kinds" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var changes = j.arr(a);
    try j.append(&changes, try j.parse(a,
        \\{"new":null}
    ));
    try j.append(&changes, try j.from(a, .{ .new = .{ .type = "unrecognized", .name = "ignored" } }));
    try j.append(&changes, try j.from(a, .{ .new = .{ .type = "tag", .name = "v1" } }));
    const branch = try j.from(a, .{ .new = .{ .type = "branch", .name = "main" } });
    for (0..60) |_| try j.append(&changes, branch);
    const payload = try j.encode(a, .{
        .repository = .{ .full_name = "team/app", .links = .{ .html = .{ .href = "https://bitbucket.org/team/app" } } },
        .push = .{ .changes = changes },
    });
    const d = try parse(a, .bitbucket, "repo:push", payload);
    try t.expectEqual(1, d.repositories.items.len);
    try t.expectEqual(max_refs - 2, d.refs.items.len);
    try t.expectEqualStrings("refs/tags/v1", d.refs.items[0]);
    try t.expectEqualStrings("refs/heads/main", d.refs.items[1]);
}

test "deletions and non-push events carry no refs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deleted = try parse(a, .github, "push",
        \\{"ref":"refs/heads/main","deleted":true}
    );
    const zero = try parse(a, .gitlab, "Push Hook",
        \\{"ref":"refs/heads/main","after":"00000000"}
    );
    try t.expectEqual(0, deleted.refs.items.len);
    try t.expectEqual(0, zero.refs.items.len);
    try t.expectEqual(.ping, (try parse(a, .github_app, "ping", "{}")).event);
    try t.expectEqual(.other, (try parse(a, .github, "pull_request", "{}")).event);
    try t.expectEqual(.other, (try parse(a, .gitea, "", "{}")).event);
}

test "reject malformed shapes, local URLs and invalid push refs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{
        "{", "[]",
        \\{"repository":7}
        ,
        \\{"repository":{"html_url":false}}
        ,
    }) |bad| try t.expectError(error.InvalidJson, parse(a, .github, "push", bad));
    for ([_]S{
        "{}",
        \\{"ref":"main"}
        ,
        \\{"ref":"refs/heads/a b"}
        ,
        \\{"ref":"refs/heads/a\n"}
        ,
        \\{"ref":"refs/remotes/main"}
        ,
        \\{"ref":7}
        ,
        \\{"ref":"refs/heads/main","deleted":null}
        ,
        \\{"ref":"refs/heads/main","after":false}
        ,
    }) |bad| try t.expectError(error.InvalidRef, parse(a, .github, "push", bad));
    const long = try j.encode(a, .{ .ref = heads ++ @as([max_ref_len]u8, @splat('r')) });
    try t.expectError(error.InvalidRef, parse(a, .github, "push", long));
    const local = try parse(a, .github, "push",
        \\{"ref":"refs/heads/main","repository":{"clone_url":"file:///tmp","ssh_url":"ext::helper"}}
    );
    try t.expectEqual(0, local.repositories.items.len);
}

test "HEAD narrows after resolution while short refs match a branch or tag" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const branch = try parse(a, .generic, "",
        \\{"ref":"main"}
    );
    const tag = try parse(a, .generic, "",
        \\{"ref":"refs/tags/main"}
    );
    for ([_]struct { ?S, ?S, bool, bool }{
        .{ null, null, true, true },
        .{ "HEAD", "refs/heads/main", true, false },
        .{ "HEAD", "refs/heads/next", false, false },
        .{ "main", null, true, true },
        .{ "main2", null, false, false },
        .{ "feature/main", null, false, false },
        .{ "refs/heads/main", null, true, false },
        .{ "refs/tags/main", null, false, true },
    }) |case| {
        const build = try j.from(a, .{
            .spec = .{ .source = .{ .git = .{ .ref = case[0] } } },
            .status = .{ .resolvedRef = case[1] },
        });
        try t.expectEqual(case[2], branch.pushed(build));
        try t.expectEqual(case[3], tag.pushed(build));
    }
}
