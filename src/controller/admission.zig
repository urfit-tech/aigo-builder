const std = @import("std");
const j = @import("../json.zig");
const kube = @import("../kube.zig");
const core = @import("../core.zig");
const decide = @import("../decide.zig");
const git = @import("../git.zig");
const github = @import("../github.zig");
const http = @import("../http.zig");
const Settings = @import("config.zig").Settings;
const V = j.V;
const S = j.S;
const Client = kube.Client;

pub fn model(client: *const Client, auth: V, namespace: S) !?decide.Refusal {
    if (auth == .null) return null;
    const kind = j.str(auth, "type");
    const spec = j.get(auth, kind);
    if (j.eq(kind, "apiKey")) {
        const found = try client.get(.secrets, namespace, j.str(spec, "name"));
        return decide.modelKey(client.a, spec, namespace, found);
    }
    const name = j.str(spec, "serviceAccountName");
    const service_account = try client.get(.serviceaccounts, namespace, name);
    return decide.modelServiceAccount(client.a, name, namespace, service_account != .null);
}

/// A pass can refuse a slot from its inventory. Every grant still requires
/// a fresh list and a matching, live candidate.
pub const Queue = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator),
    snapshot: ?decide.QueueView = null,

    pub fn deinit(self: *Queue) void {
        self.arena.deinit();
    }

    pub fn seed(self: *Queue, runs: []const V) !void {
        self.snapshot = try decide.QueueView.init(self.arena.allocator(), runs);
    }

    pub fn saved(self: *Queue, before: V, current: V) void {
        const view = self.snapshot orelse return;
        if (j.eq(kube.version(before), kube.version(current))) return;
        if (view.recordReservation(current)) return;
        if (decide.queued(before) and j.eq(j.text(j.path(current, "status.reason")), "QuotaExceeded")) return;
        self.snapshot = null;
    }

    pub fn refusal(self: *const Queue, client: *const Client, cfg: Settings, run: V, limits: decide.Limits) !?decide.Refusal {
        const snapshot = self.snapshot orelse return null;
        return quota(client, cfg, run, limits, snapshot);
    }

    fn check(self: *Queue, client: *const Client, cfg: Settings, run: V, limits: decide.Limits) !?decide.Refusal {
        if (try self.refusal(client, cfg, run, limits)) |why| return why;
        self.snapshot = null;
        _ = self.arena.reset(.retain_capacity);
        const reader = client.fork(self.arena.allocator());
        const current = try reader.selected(.buildruns, "", "", decide.UNFINISHED);
        // The previous Build may have cancelled this run while it was waiting.
        // A missing or replaced candidate cannot claim a newly freed slot.
        for (current) |candidate| {
            if (!j.eq(kube.ns(candidate), kube.ns(run)) or !j.eq(kube.name(candidate), kube.name(run))) continue;
            if (!j.eq(kube.uid(candidate), kube.uid(run)) or !j.eq(kube.version(candidate), kube.version(run)) or
                j.path(candidate, "metadata.deletionTimestamp") != .null) return error.RunChanged;
            break;
        } else return error.RunChanged;
        try self.seed(current);
        return quota(client, cfg, run, limits, self.snapshot.?);
    }
};

fn quota(client: *const Client, cfg: Settings, run: V, limits: decide.Limits, unfinished: decide.QueueView) !?decide.Refusal {
    const a = client.a;
    const ns = kube.ns(run);
    const counts = try unfinished.counts(a, run);
    var overrides: decide.NamespaceLimits = .empty;
    var held: usize = 0;
    for (counts.values()) |count| held += count.running;
    const local = counts.get(ns);
    if (held < cfg.max_cluster and (local == null or local.?.running + local.?.waiting < limits.concurrent)) {
        for (counts.keys(), counts.values()) |other, count| {
            if (j.eq(other, ns) or count.waiting == 0 or count.running + count.waiting <= 1) continue;
            const other_limits = try cfg.limits(a, try client.get(.namespaces, "", other));
            try overrides.put(a, other, other_limits.concurrent);
        }
    }
    return decide.admission(a, counts, ns, limits.concurrent, cfg.max_cluster, overrides);
}

pub fn capacity(client: *const Client, cfg: Settings, queue: *Queue, build: V, run: V, limits: decide.Limits) !?decide.Refusal {
    if (try queue.check(client, cfg, run, limits)) |full| return full;
    const a = client.a;
    const ns = kube.ns(build);
    const selector = try j.fmt(a, core.group ++ "/build={s}", .{kube.name(build)});
    const jobs = try client.list(.jobs, ns, selector);
    const pods = try client.list(.pods, ns, selector);
    if (decide.previousRunning(jobs, pods, kube.name(run))) |previous| return .{
        .reason = "PreviousRunRunning",
        .message = try j.fmt(a, "waiting for the previous run {s} to stop", .{previous}),
    };
    return null;
}

pub fn gitCredentials(client: *const Client, build: V) !git.Credentials {
    const source = j.path(build, "spec.source.git");
    if (source == .null) return .anonymous;
    const url = j.str(source, "url");
    _ = try core.repoKey(client.a, url);
    if (j.get(source, "githubApp") != .null) return .anonymous;
    const creds = try git.load(client, build);
    try creds.validate(url);
    return creds;
}

pub fn installToken(client: *const Client, cfg: Settings, build: V, run: V, now: i64) !S {
    const a = client.a;
    const ns = kube.ns(run);
    const name = try j.fmt(a, "{s}-git", .{kube.name(run)});
    const token = try github.token(client, cfg.github, build, now);
    const secret = try j.from(a, .{
        .apiVersion = "v1",
        .kind = "Secret",
        .type = "kubernetes.io/basic-auth",
        .metadata = .{
            .name = name,
            .namespace = ns,
            .labels = .{ .@"app.kubernetes.io/managed-by" = core.manager, .@"builder.aigo.dev/buildrun" = kube.name(run) },
            .ownerReferences = .{try kube.owner(a, run)},
        },
        .data = .{ .username = try http.base64(a, "x-access-token"), .password = try http.base64(a, token) },
    });
    _ = client.create(.secrets, ns, secret) catch |err| {
        if (err != error.Conflict) return err;
        const found = try client.get(.secrets, ns, name);
        if (!kube.controlledBy(found, kube.uid(run))) return error.ForeignGitSecret;
        return name;
    };
    return name;
}
