const std = @import("std");
const j = @import("json.zig");
const core = @import("core.zig");
const cli = @import("cli.zig");
const cfg = @import("controller/config.zig");
const controller = @import("controller.zig");
const kube = @import("kube.zig");
const registry = @import("registry.zig");
const github = @import("github.zig");
const S = j.S;

const usage =
    \\Usage: aigo-builder <command> [options]
    \\
    \\Commands
    \\  crds            Print the Kubernetes custom resource definitions
    \\  controller      Run the build controller
    \\  github-app      Create and configure a GitHub App
    \\  registry-token  Print a scoped token for the default registry
    \\
    \\Run aigo-builder <command> --help to see its options.
    \\
;
const token_usage = "Usage: aigo-builder registry-token --registry-token-key <namespace/name> --repository <path> [--push] [--delete] [--ttl <duration>]";
const token_flags = [_]cli.Flag{
    .{ .name = "repository", .multiple = true },
    .{ .name = "registry-token-key", .env = "AIGO_BUILDER_REGISTRY_TOKEN_KEY" },
    .{ .name = "push", .switch_flag = true },
    .{ .name = "delete", .switch_flag = true },
    .{ .name = "ttl", .default = "15m" },
};

fn token(init: std.process.Init, args: []const S) !u8 {
    if (cli.wantsHelp(args)) {
        try cli.help(init.io, token_usage, &token_flags);
        return 0;
    }
    const a = init.arena.allocator();
    const flags = try cli.Options.parse(a, init.environ_map, args, &token_flags);
    const key = try flags.secretRef("registry-token-key");
    _ = try flags.required("repository");
    const repos = flags.all("repository");
    for (repos) |repo| if (!@import("registry/jwt.zig").validRepository(repo)) return error.InvalidRepository;
    const ttl = try flags.duration("ttl") / std.time.ns_per_s;
    if (ttl == 0) return error.InvalidDuration;
    const client = try kube.Client.init(a, init.io, try kube.Config.fromEnv(init.environ_map));
    const value = try registry.token(&client, key, repos, try flags.boolean("push"), try flags.boolean("delete"), @intCast(ttl), @import("timing.zig").now(init.io));
    try std.Io.File.stdout().writeStreamingAll(init.io, try j.fmt(a, "{s}\n", .{value}));
    return 0;
}

fn dispatch(init: std.process.Init, args: []const S) !u8 {
    const out = std.Io.File.stdout();
    if (args.len == 0 or j.eq(args[0], "--help") or j.eq(args[0], "-h") or j.eq(args[0], "help")) {
        try out.writeStreamingAll(init.io, usage);
        return if (args.len == 0) 2 else 0;
    }
    const cmd = args[0];
    const rest = args[1..];
    if (j.eq(cmd, "--version") or j.eq(cmd, "-V")) {
        try out.writeStreamingAll(init.io, core.manager ++ " " ++ core.version ++ "\n");
    } else if (j.eq(cmd, "crds")) {
        if (cli.wantsHelp(rest)) try out.writeStreamingAll(init.io, "Usage: aigo-builder crds\n") else if (rest.len != 0) return error.InvalidArguments else try out.writeStreamingAll(init.io, @import("schema.zig").crds);
    } else if (j.eq(cmd, "github-app")) {
        return github.command(init, rest);
    } else if (j.eq(cmd, "registry-token")) {
        return token(init, rest);
    } else if (j.eq(cmd, "controller")) {
        if (cli.wantsHelp(rest)) {
            try cli.help(init.io, cfg.usage, &cfg.flags);
            return 0;
        }
        const settings = cfg.parse(init.arena.allocator(), init.environ_map, rest) catch |err| {
            std.debug.print("aigo-builder controller: {s}\n{s}\n", .{ @errorName(err), cfg.usage });
            return 2;
        };
        try controller.serve(init, settings, try kube.Config.fromEnv(init.environ_map));
    } else {
        std.debug.print("unknown command: {s}\n{s}", .{ cmd, usage });
        return 2;
    }
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    return dispatch(init, args[1..]) catch |err| {
        std.debug.print("aigo-builder: {s}\n", .{@errorName(err)});
        return switch (err) {
            error.UnknownOption, error.ExpectedOption, error.MissingArgument, error.MissingValue, error.UnexpectedValue, error.DuplicateArgument, error.InvalidSecretReference, error.InvalidRepository, error.InvalidDuration, error.InvalidArguments => 2,
            else => 1,
        };
    };
}
