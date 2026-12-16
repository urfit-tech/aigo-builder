const std = @import("std");
const j = @import("../json.zig");
const plan = @import("plan.zig");
const providers = @import("providers.zig");
const trial = @import("trial.zig");
const repository = @import("repo.zig");
const prompt = @import("prompt.zig");
const wire = @import("wire.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const t = std.testing;
const page_bytes = 8192;

fn page(a: A, log: S, index: usize) !S {
    if (log.len == 0) return "No build has failed yet.";
    const pages = std.math.divCeil(usize, log.len, page_bytes) catch unreachable;
    if (index >= pages) return j.fmt(a, "There are {d} pages, from 0.", .{pages});
    const start = repository.floor(log, index * page_bytes);
    const end = repository.floor(log, (index + 1) * page_bytes);
    return j.fmt(a, "{s}\n[page {d} of {d}]", .{ log[start..end], index, pages });
}

const Step = union(enum) {
    answer: wire.Answer,
    done: plan.Outcome,

    fn ok(text: S) Step {
        return .{ .answer = .{ .text = text } };
    }

    fn fail(text: S) Step {
        return .{ .answer = .{ .text = text, .failed = true } };
    }

    fn stop(reason: S, detail: S) Step {
        return .{ .done = .{ .stopped = .{ .reason = reason, .detail = detail } } };
    }
};

fn number(value: V, name: S, fallback: i64) usize {
    return @intCast(j.int(j.get(value, name), fallback));
}

const Session = struct {
    a: A,
    repo: repository.Repo,
    builder: trial.Buildctl,
    budget: *plan.Budget,
    built: ?plan.Files = null,
    log: S = "",

    fn search(self: *Session, tool: prompt.Tool, args: V) !Step {
        const path = j.str(args, "path");
        const answer = switch (tool) {
            .list => self.repo.list(self.a, path, number(args, "depth", 1)),
            .read => self.repo.read(self.a, path, number(args, "offset", 0)),
            .grep => self.repo.grep(self.a, j.str(args, "pattern"), path),
            else => unreachable,
        } catch |err| {
            const message: S = switch (err) {
                error.Denied => "outside the repository or hidden",
                error.EmptyPattern => return .fail("the pattern is empty"),
                error.Binary => "not a text file",
                error.OutOfMemory => return err,
                else => "not found",
            };
            return .fail(try j.fmt(self.a, "{s}: {s}", .{ path, message }));
        };
        return .ok(answer);
    }

    fn build(self: *Session, args: V) !Step {
        const io = self.repo.io;
        const a = self.a;
        if (try self.budget.exceeded(a, io)) |stop| return .{ .done = .{ .stopped = stop } };
        const files = plan.Files{ .dockerfile = j.str(args, "dockerfile"), .ignore = j.str(args, "dockerignore") };
        const facts = j.str(args, "facts");
        const failure = try self.builder.build(a, files.dockerfile, files.ignore, self.budget.remaining(io));
        if (self.budget.remaining(io) == 0) return .stop("BudgetSpent", "ran for 1200 s");
        if (failure) |failed| {
            self.log = failed.log;
            self.budget.failed_builds += 1;
            if (self.budget.failed_builds >= plan.Budget.max_failed) return .stop("BuildKeepsFailing", failed.summary);
            return .fail(try j.fmt(a, "The build failed ({d} of {d} failures allowed).\n{s}\n\nFacts kept:\n{s}", .{
                self.budget.failed_builds, plan.Budget.max_failed, failed.summary, facts,
            }));
        }
        self.built = files;
        return .ok(try j.fmt(a, "The build succeeded. Call finish.\n\nFacts kept:\n{s}", .{facts}));
    }

    fn dispatch(self: *Session, call: wire.Call) !Step {
        const def = prompt.byName(call.name) orelse return .fail(try j.fmt(self.a, "There is no tool {s}.", .{call.name}));
        const args = call.args;
        if (args != .object) return .fail("The arguments are not a JSON object.");
        if (!def.valid(args)) return .fail(try j.fmt(self.a, "Invalid arguments: check the required fields and types for {s}.", .{call.name}));
        switch (def.tool) {
            .list, .read, .grep => return self.search(def.tool, args),
            .build => return self.build(args),
            .read_build_log => return .ok(try page(self.a, self.log, number(args, "page", 0))),
            .finish => {
                const files = self.built orelse return .fail("No build has succeeded yet: call build first.");
                return .{ .done = .{ .ready = .{ .source = .agent, .files = files, .details = args } } };
            },
            .stop => {
                const reason = j.str(args, "reason");
                for (prompt.user_reasons) |allowed| if (j.eq(reason, allowed)) return .stop(reason, j.str(args, "detail"));
                return .fail("That reason is not one stop takes.");
            },
        }
    }

    fn converse(self: *Session, client: *providers.Client, hint: ?S) !plan.Outcome {
        const a = self.a;
        const io = self.repo.io;
        var history = try wire.History.init(a, client.protocol, client.vendor, client.model, try prompt.task(a, hint, self.builder.secrets));
        while (true) {
            if (try self.budget.exceeded(a, io)) |stop| return .{ .stopped = stop };
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const tmp = arena.allocator();
            var refusal: plan.Refusal = undefined;
            const response = client.call(tmp, try history.request(tmp), self.budget.*, &refusal) catch |err| {
                if (err == error.ModelRefused) return .{ .stopped = refusal };
                return err;
            };
            const calls = history.receive(response, self.budget) catch |err| {
                return .{ .stopped = .{ .reason = "ModelFailed", .detail = try j.fmt(a, "invalid model reply: {s}", .{@errorName(err)}) } };
            };
            if (calls.len == 0) continue;
            const answers = try tmp.alloc(wire.Answer, calls.len);
            var total: usize = 0;
            for (calls, answers) |call, *answer| {
                switch (try self.dispatch(call)) {
                    .done => |outcome| return outcome,
                    .answer => |result| {
                        answer.* = result;
                        total +|= result.text.len;
                    },
                }
                if (total >= plan.Budget.max_prompt) {
                    self.budget.prompt_bytes +|= total;
                    return .{ .stopped = (try self.budget.exceeded(a, io)).? };
                }
            }
            try history.respond(calls, answers, self.budget);
        }
    }
};

pub const Model = struct { vendor: S, name: S, base_url: ?S };
pub const Run = struct { outcome: plan.Outcome, budget: ?plan.Budget = null };

pub fn ask(a: A, repo: repository.Repo, builder: trial.Buildctl, model: Model, hint: ?S) !Run {
    var refusal: plan.Refusal = undefined;
    var client = providers.Client.connect(a, repo.io, builder.env, model.vendor, model.name, model.base_url, &refusal) catch |err| {
        if (err == error.ModelRefused) return .{ .outcome = .{ .stopped = refusal } };
        return err;
    };
    var budget = plan.Budget{ .started = plan.now(repo.io) };
    var session = Session{ .a = a, .repo = repo, .builder = builder, .budget = &budget };
    const outcome = try session.converse(&client, hint);
    return .{ .outcome = outcome, .budget = budget };
}

test "dispatch protects host reasons and the last built Dockerfile" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);
    var budget = plan.Budget{ .started = plan.now(t.io) };
    var session = Session{ .a = a, .repo = .{ .io = t.io, .root = "/unused" }, .builder = .{ .env = &env, .addr = "", .context = "", .io = t.io }, .budget = &budget };
    const finish = wire.Call{ .id = "1", .name = "finish", .args = try j.from(a, .{ .language = "node" }) };
    try t.expect((try session.dispatch(finish)).answer.failed);
    const forged = wire.Call{ .id = "2", .name = "stop", .args = try j.from(a, .{ .reason = "BudgetSpent", .detail = "tired" }) };
    try t.expect((try session.dispatch(forged)).answer.failed);
    session.built = .{ .dockerfile = "FROM example" };
    try t.expectEqualStrings("FROM example", (try session.dispatch(finish)).done.ready.files.dockerfile);
    budget.turns = 40;
    const build = wire.Call{ .id = "3", .name = "build", .args = try j.from(a, .{ .dockerfile = "" }) };
    try t.expectEqualStrings("BudgetSpent", (try session.dispatch(build)).done.stopped.reason);
}

test "build logs page on UTF-8 boundaries" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const log = try a.alloc(u8, page_bytes + 2);
    @memset(log, 'x');
    @memcpy(log[page_bytes - 1 ..], "模");
    try t.expect(std.mem.endsWith(u8, try page(a, log, 0), "[page 0 of 2]"));
    try t.expectEqualStrings("模\n[page 1 of 2]", try page(a, log, 1));
    try t.expectEqualStrings("There are 2 pages, from 0.", try page(a, log, 2));
    try t.expectEqualStrings("No build has failed yet.", try page(a, "", 0));
}
