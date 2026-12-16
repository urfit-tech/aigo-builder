const std = @import("std");
const webhook = @import("webhook.zig");
const kube = @import("kube.zig");
const j = @import("json.zig");
const core = @import("core.zig");
const Engine = @import("controller/engine.zig").Engine;
const Election = @import("controller/lease.zig").Election;
const Settings = @import("controller/config.zig").Settings;
const Io = std.Io;

const Loop = struct {
    election: Election,
    cfg: Settings,

    fn lead(self: *Loop) !void {
        var engine = Engine{ .cfg = self.cfg, .io = self.election.io, .api = self.election.cfg };
        defer engine.deinit();
        const Done = union(enum) { worker: anyerror!void, renew: anyerror!void };
        var buffer: [2]Done = undefined;
        var tasks = Io.Select(Done).init(self.election.io, &buffer);
        defer {
            engine.signals.stopping.store(true, .release);
            tasks.cancelDiscard();
        }
        try tasks.concurrent(.renew, Election.renew, .{self.election});
        try tasks.concurrent(.worker, Engine.workLoop, .{&engine});
        switch (try tasks.await()) {
            .worker => |r| try r,
            .renew => |r| try r,
        }
    }

    fn elect(self: *Loop) anyerror!void {
        const io = self.election.io;
        while (true) {
            const acquired = self.election.claim() catch |err| retry: {
                if (self.cfg.once or err == error.Canceled) return err;
                std.log.warn("lease acquisition: {s}", .{@errorName(err)});
                break :retry false;
            };
            if (acquired) {
                defer self.election.release();
                std.log.info("controller leading in {s}", .{self.election.namespace});
                self.lead() catch |err| {
                    if (self.cfg.once or err == error.Canceled) return err;
                    std.log.warn("lease renewal: {s}", .{@errorName(err)});
                };
            }
            if (self.cfg.once) return;
            try Io.sleep(io, .fromSeconds(5), .awake);
        }
    }
};

var stopped = std.atomic.Value(bool).init(false);

fn stop(_: std.posix.SIG) callconv(.c) void {
    stopped.store(true, .release);
}

fn waitSignal(io: Io) anyerror!void {
    while (!stopped.load(.acquire)) try Io.sleep(io, .fromMilliseconds(200), .awake);
}

pub fn serve(init: std.process.Init, cfg: Settings, kube_cfg: kube.Config) !void {
    const io = init.io;
    const act = std.posix.Sigaction{ .handler = .{ .handler = stop }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const identity = try j.fmt(init.arena.allocator(), "{s}-{x}", .{ init.environ_map.get("POD_NAME") orelse core.manager, &nonce });
    var election_session = kube.Session{};
    defer election_session.deinit();
    var loop = Loop{ .election = .{
        .io = io,
        .identity = identity,
        .namespace = cfg.namespace,
        .cfg = kube_cfg,
        .session = &election_session,
    }, .cfg = cfg };

    const Outcome = union(enum) { controller: anyerror!void, webhooks: anyerror!void, signal: anyerror!void };
    var buffer: [3]Outcome = undefined;
    var services = Io.Select(Outcome).init(io, &buffer);
    defer services.cancelDiscard();
    try services.concurrent(.signal, waitSignal, .{io});
    if (cfg.webhook_addr) |addr| {
        const options = webhook.Config{
            .addr = addr,
            .prefix = cfg.webhook_path,
            .namespace = cfg.namespace,
            .max_body = cfg.webhook_max_body,
            .rate = cfg.webhook_rate,
            .burst = cfg.webhook_burst,
            .github_secret = cfg.github.secret,
        };
        if (!cfg.once) try services.concurrent(.webhooks, webhook.serve, .{ io, options, kube_cfg });
    }
    try services.concurrent(.controller, Loop.elect, .{&loop});
    switch (try services.await()) {
        inline else => |result| try result,
    }
}
