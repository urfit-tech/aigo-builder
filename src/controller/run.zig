const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const kube = @import("../kube.zig");
const registry = @import("../registry.zig");
const tls = @import("../tls.zig");
const decide = @import("../decide.zig");
const common = @import("../decide/common.zig");
const github = @import("../github.zig");
const jobspec = @import("../jobspec.zig");
const buildkitd = @import("../buildkitd.zig");
const timing = @import("../timing.zig");
const Settings = @import("config.zig").Settings;
const events = @import("events.zig");
const daemon = @import("daemon.zig");
const admission = @import("admission.zig");
const S = j.S;
const V = j.V;
const Client = kube.Client;

pub const Lookup = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator),
    publication: ?std.Io.Future(anyerror!void) = null,
    active: bool = false,
    job: anyerror!V = .null,
    build: anyerror!V = .null,
    builder_name: ?S = null,
    builder: anyerror!V = .null,
    tenant: ?(anyerror!V) = null,

    pub fn deinit(self: *Lookup, io: std.Io) void {
        if (self.publication) |*task| task.cancel(io) catch {};
        self.arena.deinit();
    }

    pub fn read(self: *Lookup, parent: *const Client, run: V, full: bool) void {
        if (j.path(run, "metadata.deletionTimestamp") != .null) return;
        const phase = common.field(run, "status.phase");
        if (phase.len != 0 and !j.eq(phase, "Pending") and !j.eq(phase, "Planning") and !j.eq(phase, "Building")) return;
        self.active = true;
        const client = parent.fork(self.arena.allocator());
        const ns = kube.ns(run);
        self.job = client.get(.jobs, ns, kube.name(run));
        if ((self.job catch return) != .null or j.path(run, "status.jobRef") != .null) return;
        self.build = client.get(.builds, ns, common.field(run, "spec.buildRef"));
        const build = self.build catch return;
        if (build == .null) return;
        self.builder_name = common.field(build, "spec.builderRef");
        if (full and decide.queued(run)) self.tenant = client.get(.namespaces, "", ns);
    }

    /// A successful ClusterBuilder read is immutable for this batch. A
    /// missing object or failed request belongs only to its own BuildRun.
    pub fn readBuilder(parent: *const Client, name: S, lookups: []Lookup) void {
        var shared: V = .null;
        for (lookups) |*lookup| {
            if (!j.eq(lookup.builder_name orelse continue, name)) continue;
            if (shared == .null) {
                const client = parent.fork(lookup.arena.allocator());
                lookup.builder = client.get(.clusterbuilders, "", name);
                shared = lookup.builder catch continue;
            } else lookup.builder = shared;
        }
    }
};

const Run = struct {
    client: Client,
    cfg: Settings,
    run: V,
    now: i64,

    fn save(self: *Run, status: V) !void {
        const updated = try decide.runStatus(self.client.a, self.run, status, self.now);
        self.run = try self.client.updateRun(self.run, updated);
    }

    fn finish(self: *Run, result: V) !void {
        const client = &self.client;
        const a = client.a;
        var status = try common.copy(a, result);
        try j.put(a, &status, "completionTime", j.string(try timing.format(a, self.now)));
        try self.save(status);
        const success = j.eq(j.str(status, "phase"), "Succeeded");
        const note = if (success) try j.fmt(a, "pushed {s}", .{j.str(status, "imageDigest")}) else try j.fmt(a, "{s}: {s}", .{ j.str(status, "reason"), j.str(status, "message") });
        events.record(client, self.run, success, if (success) "BuildSucceeded" else "BuildFailed", "Build", note);
        const build = try client.get(.builds, kube.ns(self.run), common.field(self.run, "spec.buildRef"));
        if (build != .null) try github.report(client, self.cfg.github, build, self.run, status, self.now);
    }

    fn fail(self: *Run, reason: S, message: S) !void {
        return self.finish(try j.from(self.client.a, .{ .phase = "Failed", .reason = reason, .message = common.cut(message, 1024) }));
    }

    fn pendingStatus(self: *const Run, status: V, why: S, message: S) !V {
        const a = self.client.a;
        var next = try common.copy(a, status);
        const released = j.eq(common.field(self.run, "status.reason"), "InsufficientResources");
        const reason = if (released and (j.eq(why, "QuotaExceeded") or j.eq(why, "PreviousRunRunning"))) "InsufficientResources" else why;
        try j.put(a, &next, "phase", j.string("Pending"));
        try j.put(a, &next, "reason", j.string(reason));
        try j.put(a, &next, "message", j.string(common.cut(message, 1024)));
        return next;
    }

    fn pending(self: *Run, status: V, why: S, message: S) !void {
        try self.save(try self.pendingStatus(status, why, message));
    }

    fn startError(self: *Run, err: anyerror) !void {
        if (err != error.Forbidden) return err;
        const message = try events.missingRights(&self.client, kube.ns(self.run), self.cfg.namespace_role) orelse return err;
        return self.fail("InfraError", message);
    }

    fn publishRefusal(run: Run, updated: V) anyerror!void {
        var ctx = run;
        _ = ctx.client.updateRun(ctx.run, updated) catch |err| return ctx.startError(err);
    }

    fn refused(self: *Run, lookup: *Lookup, status: V, why: decide.Refusal) !void {
        const next = try self.pendingStatus(status, why.reason, why.message);
        // Only a waiter that keeps its place can publish outside the admission
        // loop. A release or a change in priority must be visible first.
        if (self.cfg.once or !decide.queued(self.run) or !j.eq(j.str(next, "reason"), "QuotaExceeded"))
            return self.save(next);
        const updated = try decide.runStatus(self.client.a, self.run, next, self.now);
        if (j.equal(j.get(self.run, "status"), updated)) return;
        lookup.publication = self.client.io.concurrent(publishRefusal, .{ self.*, updated }) catch {
            self.run = try self.client.updateRun(self.run, updated);
            return;
        };
    }

    fn memoryFailure(self: Run, status: V, pod: V) !?S {
        if (!j.eq(j.str(status, "phase"), "Failed")) return null;
        if (decide.oomKilled(pod, null)) return "the build Job was killed for using more memory than its limit. Raise " ++ core.group ++ "/build-memory on the namespace or the controller's --job-memory-limit";
        const reason = j.str(status, "reason");
        if (!j.eq(reason, "BuildFailed") and !j.eq(reason, "InfraError")) return null;
        const name = j.str(status, "buildkitdInstance");
        if (name.len == 0) return null;
        const client = &self.client;
        const instance = try client.get(.pods, self.cfg.daemon_namespace, name);
        if (!decide.oomKilled(instance, common.stamp(status, "startTime"))) return null;
        const limits = try self.cfg.limits(client.a, try client.get(.namespaces, "", kube.ns(self.run)));
        const expected = try buildkitd.times(client.a, limits.resources.memory_limit, limits.concurrent);
        for (j.items(j.path(instance, "spec.containers"))) |container| {
            if (j.eq(j.str(container, "name"), "buildkitd")) {
                return try decide.daemonOutOfMemory(client.a, common.field(container, "resources.limits.memory"), expected, self.cfg.idle_after);
            }
        }
        return try decide.daemonOutOfMemory(client.a, null, expected, self.cfg.idle_after);
    }

    fn observe(self: *Run, job: V) !void {
        const client = &self.client;
        const a = client.a;
        const recorded = try decide.recorded(a, j.get(self.run, "status"), job);
        const labels = try j.fmt(a, "batch.kubernetes.io/controller-uid={s}", .{kube.uid(job)});
        var pod: V = .null;
        if (kube.uid(job).len != 0) {
            for (try client.list(.pods, kube.ns(self.run), labels)) |candidate| {
                if (pod == .null or common.order(common.created(candidate)) > common.order(common.created(pod))) pod = candidate;
            }
        }
        switch (try decide.observe(a, job, pod)) {
            .running => |phase| {
                var status = recorded;
                try j.put(a, &status, "phase", j.string(phase));
                j.remove(&status, "reason");
                j.remove(&status, "message");
                try self.save(status);
            },
            .finished => |result| {
                var status = try decide.fromJob(a, result, job);
                for ([_]S{ "jobRef", "buildkitdInstance", "startTime" }) |key| try common.optional(a, &status, key, j.get(recorded, key));
                if (try self.memoryFailure(status, pod)) |message| {
                    try j.put(a, &status, "reason", j.string("OutOfMemory"));
                    try j.put(a, &status, "message", j.string(message));
                }
                try self.finish(status);
            },
        }
    }

    fn start(self: *Run, queue: *admission.Queue, lookup: *Lookup) !void {
        const run = self.run;
        const cfg = self.cfg;
        const client = &self.client;
        const a = client.a;
        const ns = kube.ns(run);
        const name = kube.name(run);
        var status = try common.copy(a, j.get(run, "status"));
        j.remove(&status, "buildkitdInstance");
        const build_name = common.field(run, "spec.buildRef");
        const build = try lookup.build;
        if (build == .null) return self.pending(status, "InfraError", try j.fmt(a, "no Build '{s}'", .{build_name}));
        const builder_name = common.field(build, "spec.builderRef");
        const builder = try lookup.builder;
        if (builder == .null) return self.pending(status, "InfraError", try j.fmt(a, "no ClusterBuilder '{s}'", .{builder_name}));
        const spec = j.get(builder, "spec");
        const tags = decide.tags(a, build, run) catch |err| return self.fail("InfraError", @errorName(err));
        switch (try decide.owned(a, build, cfg.registry.default_registry)) {
            .ok => {},
            .refused => |why| return self.fail(why.reason, why.message),
        }
        const creds = admission.gitCredentials(client, build) catch |err| switch (err) {
            error.CredentialsUnreadable => return self.pending(status, "InfraError", @errorName(err)),
            else => return self.fail("SourceFailed", @errorName(err)),
        };
        const image = try decide.image(a, build, cfg.registry.default_registry);
        const saved = decide.reusedPlan(build, image);
        if (try admission.model(client, decide.modelAuth(spec, saved != null), ns)) |why| return self.pending(status, why.reason, why.message);
        // A prefetched namespace can explain a refusal. An available slot
        // still requires the current namespace and a fresh admission check.
        if (lookup.tenant) |result| {
            const tenant = try result;
            if (tenant == .null or kube.uid(tenant).len == 0) return error.MissingNamespace;
            if (try queue.refusal(client, cfg, run, try cfg.limits(a, tenant))) |why|
                return self.refused(lookup, status, why);
        }
        const tenant = try client.get(.namespaces, "", ns);
        if (tenant == .null or kube.uid(tenant).len == 0) return error.MissingNamespace;
        const limits = try cfg.limits(a, tenant);
        if (try admission.capacity(client, cfg, queue, build, run, limits)) |why| return self.refused(lookup, status, why);
        const auth = registry.prepareAuth(client, cfg.registry, build, run) catch |err| switch (err) {
            error.NoPushSecret,
            error.PushLabel,
            error.PushType,
            error.PushNoConfig,
            error.PushNotConfig,
            error.NoKeySecret,
            error.NoKey,
            error.ReadKeySecret,
            error.NotPkcs8,
            error.NotEd25519,
            => return self.pending(status, "RegistryCredentialsMissing", @errorName(err)),
            else => return err,
        };

        const pod = try daemon.podName(a, ns);
        try j.put(a, &status, "buildkitdInstance", j.string(pod));
        if (j.path(run, "status.buildkitdInstance") == .null) {
            j.remove(&status, "reason");
            j.remove(&status, "message");
            try self.save(status);
        }
        const wake = daemon.wake(client, cfg, tenant, limits, self.now) catch |err| switch (err) {
            error.InvalidObject => return self.fail("InfraError", "the buildkitd configuration was rejected by the API server"),
            else => return err,
        };
        const client_cert = switch (wake) {
            .ready => |data| data,
            .waiting => |message| return self.pending(status, "BuildkitdStarting", message),
            .failed => |result| return self.finish(result),
            .short => |cause| {
                if (try daemon.release(client, cfg, run, cause.since, self.now)) {
                    j.remove(&status, "buildkitdInstance");
                    try j.put(a, &status, "slotReleasedAt", j.string(try timing.format(a, self.now)));
                }
                return self.pending(status, "InsufficientResources", try j.fmt(a, "{s} cannot be scheduled: {s}", .{ pod, cause.message }));
            },
        };
        var git_secret: ?S = if (creds == .anonymous) null else common.field(build, "spec.source.git.credentialsRef.name");
        if (j.path(build, "spec.source.git.githubApp") != .null) {
            git_secret = admission.installToken(client, cfg, build, run, self.now) catch |err| switch (err) {
                error.ResolveFailed => return self.pending(status, "InfraError", @errorName(err)),
                error.GitHubAppMissing, error.InstallationNotAllowed, error.UnsupportedURL, error.CredentialsMissing, error.AuthFailed => return self.fail("SourceFailed", @errorName(err)),
                else => return err,
            };
        }
        const tls_secret = try tls.install(client, run, client_cert);
        const registry_secret = try auth.install(client, timing.now(client.io));
        const job = jobspec.job(a, .{
            .run = run,
            .build = build,
            .builder_name = builder_name,
            .builder = spec,
            .image = image,
            .registry = cfg.registry.default_registry,
            .registry_ca = cfg.registry.ca_pem,
            .registry_http = cfg.registry.plain_http,
            .tags = tags,
            .buildkit_addr = try core.daemonAddress(a, ns, cfg.daemon_namespace),
            .job_image = cfg.job_image,
            .image_export = cfg.image_export,
            .git_secret = git_secret,
            .ssh = creds == .ssh,
            .tls_secret = tls_secret,
            .registry_secret = registry_secret,
            .deadline_seconds = cfg.deadline,
            .ttl_seconds = cfg.ttl,
            .saved_plan = saved,
            .node_selector = cfg.node_selector,
            .tolerations = cfg.tolerations,
            .memory_request = limits.job_memory.request,
            .memory_limit = limits.job_memory.limit,
        }) catch |err| return self.fail("InfraError", @errorName(err));
        _ = client.create(.jobs, ns, job) catch |err| switch (err) {
            error.Conflict => return,
            error.InvalidObject => return self.fail("InfraError", "the build Job was rejected by the API server"),
            else => return err,
        };
        j.remove(&status, "reason");
        j.remove(&status, "message");
        try j.put(a, &status, "phase", j.string("Pending"));
        try j.put(a, &status, "jobRef", j.string(name));
        try j.put(a, &status, "startTime", j.string(try timing.format(a, self.now)));
        try j.set(a, &status, "tags", tags);
        try self.save(status);
        for (limits.clamped) |note| events.record(client, run, false, "ResourcesClamped", "Build", note);
        try github.report(client, cfg.github, build, run, status, self.now);
    }
};

pub fn reconcile(parent: *const Client, cfg: Settings, queue: *admission.Queue, run: V, now: i64, lookup: *Lookup) !void {
    if (!lookup.active) return;
    const client = parent.fork(lookup.arena.allocator());
    var ctx = Run{ .client = client, .cfg = cfg, .run = run, .now = now };
    defer queue.saved(run, ctx.run);
    const job = try lookup.job;
    if (job != .null) {
        if (decide.controls(run, job)) try ctx.observe(job);
        return;
    }
    if (j.path(run, "status.jobRef") != .null) {
        var status = try common.copy(client.a, j.get(run, "status"));
        try j.put(client.a, &status, "phase", j.string("Cancelled"));
        try j.put(client.a, &status, "reason", j.string("Cancelled"));
        try j.put(client.a, &status, "message", j.string("the Job was deleted"));
        return ctx.finish(status);
    }
    ctx.start(queue, lookup) catch |err| return ctx.startError(err);
}
