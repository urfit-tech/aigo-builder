const std = @import("std");
const core = @import("../core.zig");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const timing = @import("../timing.zig");
const S = j.S;
const V = j.V;
const Io = std.Io;

const duration = 60;

fn available(spec: V, identity: S, now: i64) bool {
    const holder = j.str(spec, "holderIdentity");
    if (holder.len == 0 or j.eq(holder, identity)) return true;
    const renewed = timing.parse(j.str(spec, "renewTime")) orelse timing.parse(j.str(spec, "acquireTime")) orelse return false;
    return renewed +| j.int(j.get(spec, "leaseDurationSeconds"), duration) <= now;
}

pub const Election = struct {
    io: Io,
    cfg: kube.Config,
    session: *kube.Session,
    namespace: S,
    identity: S,

    pub fn claim(self: Election) !bool {
        return self.change(false) catch |err| switch (err) {
            error.Conflict, error.NotFound => false,
            else => return err,
        };
    }

    pub fn release(self: Election) void {
        _ = self.change(true) catch |err| {
            std.log.warn("lease release failed ({s})", .{@errorName(err)});
            return;
        };
    }

    fn change(self: Election, releasing: bool) !bool {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const client = try self.session.open(a, self.io, self.cfg);
        const lease = try client.get(.leases, self.namespace, core.manager);
        const spec = j.get(lease, "spec");
        const own = j.eq(j.str(spec, "holderIdentity"), self.identity);
        const now = timing.now(self.io);
        if (releasing and !own) return false;
        if (!available(spec, self.identity, now)) return false;
        const stamp = try timing.format(a, now);
        const microtime = try j.fmt(a, "{s}.000000Z", .{stamp[0 .. stamp.len - 1]});
        var desired = try j.from(a, .{
            .holderIdentity = if (releasing) @as(S, "") else self.identity,
            .leaseDurationSeconds = duration,
            .renewTime = microtime,
        });
        if (!own) {
            try j.put(a, &desired, "acquireTime", j.string(microtime));
            try j.put(a, &desired, "leaseTransitions", .{ .integer = j.int(j.get(spec, "leaseTransitions"), -1) +| 1 });
        }
        if (lease == .null) {
            _ = try client.create(.leases, self.namespace, try j.from(a, .{
                .apiVersion = "coordination.k8s.io/v1",
                .kind = "Lease",
                .metadata = .{ .name = core.manager, .namespace = self.namespace },
                .spec = desired,
            }));
        } else {
            _ = try client.merge(.leases, self.namespace, try j.from(a, .{
                .metadata = .{ .name = core.manager, .resourceVersion = kube.version(lease) },
                .spec = desired,
            }));
        }
        return true;
    }

    pub fn renew(self: Election) anyerror!void {
        while (true) {
            try Io.sleep(self.io, .fromSeconds(10), .awake);
            if (!try self.claim()) return error.LeadershipLost;
        }
    }
};

test "lease changes holders only on release or expiry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const spec = try j.from(arena.allocator(), .{
        .holderIdentity = "primary",
        .renewTime = "1970-01-01T00:00:05.000000Z",
        .leaseDurationSeconds = 15,
    });
    try std.testing.expect(available(.null, "secondary", 10));
    try std.testing.expect(available(spec, "primary", 10));
    try std.testing.expect(!available(spec, "secondary", 19));
    try std.testing.expect(available(spec, "secondary", 20));
}
