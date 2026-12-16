const std = @import("std");
const j = @import("../json.zig");
const cli = @import("cli.zig");
const Runner = @import("runner.zig").Runner;
const state_file = @import("state.zig");
const docker = @import("docker.zig");
const invocation = @import("invocation.zig");
const manifest = @import("manifest.zig");
const proposal = @import("proposal.zig");
const S = j.S;

fn registryHost(repository: S) ?S {
    const host, const path = std.mem.cutScalar(u8, repository, '/') orelse return null;
    if (host.len == 0 or host[0] == '-' or path.len == 0) return null;
    if (std.mem.findAny(u8, host, ".:") == null and !j.eq(host, "localhost")) return null;
    for (host) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and std.mem.findScalar(u8, ".-:", c) == null) return null;
    }
    if (!std.ascii.isAlphanumeric(path[0]) or !std.ascii.isAlphanumeric(path[path.len - 1])) return null;
    for (path) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and std.mem.findScalar(u8, "._/-", c) == null) return null;
    }
    return host;
}

fn copy(r: *Runner, loaded: state_file.Loaded, built: state_file.Built, target: S, method: cli.Auth) !void {
    const auth = switch (method) {
        .github => blk: {
            const dir = try r.join(loaded.work, "publish-auth");
            try docker.signIn(r, dir);
            break :blk dir;
        },
        .docker => r.env.get("DOCKER_CONFIG") orelse try r.join(r.env.get("HOME") orelse "", ".docker"),
    };
    defer if (method == .github) docker.signOut(r, auth);
    const crane = [_]S{
        "run",              "--rm",      "--network", "host",                "--user", try docker.user(r, loaded.work),
        "-e",               "HOME=/tmp", "-e",        "DOCKER_CONFIG=/auth", "-v",     try invocation.volume(r.a, auth, "/auth:ro"),
        docker.crane_image,
    };
    const source = try j.fmt(r.a, "{s}@{s}", .{ built.staging, built.digest });
    for (loaded.state.tags) |tag| {
        const reference = try j.fmt(r.a, "{s}:{s}", .{ target, tag });
        _ = try docker.run(r, &(crane ++ .{ "copy", source, reference }), .{ .stream = true });
        const digest = try docker.run(r, &(crane ++ .{ "digest", reference }), .{});
        if (!j.eq(digest, built.digest)) return r.fail("the registry changed the digest of {s}", .{reference});
    }
}

pub fn publish(r: *Runner, args: cli.Args) !void {
    const loaded = try state_file.load(r, args.state);
    const state = loaded.state;
    if (state.review) return r.fail(proposal.not_published, .{});
    const built = state.built orelse return r.fail("run build first", .{});
    const target = args.image orelse state.image;
    const host = registryHost(target) orelse return r.fail("expected a registry host and repository, without a tag", .{});
    const ghcr = j.eq(host, manifest.ghcr);
    const method: cli.Auth = args.auth orelse if (ghcr) .github else .docker;
    if (method == .github and !ghcr) return r.fail("github.token publishes only to ghcr.io", .{});
    try copy(r, loaded, built, target, method);
    docker.remove(r, built.registry);
    try r.output("image", try j.fmt(r.a, "{s}@{s}", .{ target, built.digest }));
    try r.output("digest", built.digest);
    try r.output("tag", try j.fmt(r.a, "{s}:{s}", .{ target, state.tags[0] }));
}

test "publish needs a registry and untagged repository" {
    try std.testing.expectEqualStrings("ghcr.io", registryHost("ghcr.io/acme/web").?);
    try std.testing.expectEqualStrings("localhost", registryHost("localhost/one").?);
    try std.testing.expectEqualStrings("registry:5000", registryHost("registry:5000/one/two").?);
    for ([_]S{ "", "app", "acme/web", "ghcr.io/", "ghcr.io/Acme", "ghcr.io/app:tag", "ghcr.io/app@sha256:dead", "-x.io/app", "ghcr.io/_bad", "ghcr.io/evil\npath" }) |bad|
        try std.testing.expect(registryHost(bad) == null);
}
