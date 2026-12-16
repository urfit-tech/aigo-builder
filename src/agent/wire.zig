const std = @import("std");
const j = @import("../json.zig");
const prompt = @import("prompt.zig");
const Protocol = @import("providers.zig").Protocol;
const Budget = @import("plan.zig").Budget;
const A = j.A;
const S = j.S;
const V = j.V;
const t = std.testing;

pub const Call = struct { id: S, name: S, args: V };
pub const Answer = struct { text: S, failed: bool = false };

fn maxTokens(vendor: S, model: S) u32 {
    if (!j.eq(vendor, "anthropic")) return 4096;
    for ([_]S{ "claude-opus-4-0", "claude-opus-4-1", "claude-opus-4-20250514" }) |prefix|
        if (std.mem.startsWith(u8, model, prefix)) return 32000;
    for ([_]S{
        "claude-fable-5",
        "claude-haiku-5",
        "claude-opus-5",
        "claude-sonnet-5",
        "claude-opus-4-6",
        "claude-opus-4-7",
        "claude-opus-4-8",
        "claude-sonnet-4-6",
    }) |prefix|
        if (std.mem.startsWith(u8, model, prefix)) return 128000;
    for ([_]S{ "claude-opus-4", "claude-sonnet-4", "claude-haiku-4-5" }) |prefix|
        if (std.mem.startsWith(u8, model, prefix)) return 64000;
    return 4096;
}

fn count(value: V, key: S) !u64 {
    const field = j.get(value, key);
    if (field == .null) return 0;
    return std.math.cast(u64, j.int(field, -1)) orelse error.BadUsage;
}

fn record(protocol: Protocol, response: V, budget: *Budget) !void {
    const usage = j.get(response, if (protocol == .gemini) "usageMetadata" else "usage");
    const input = switch (protocol) {
        .responses => try count(usage, "input_tokens"),
        .messages => try count(usage, "input_tokens") +| try count(usage, "cache_read_input_tokens") +| try count(usage, "cache_creation_input_tokens"),
        .chat => try count(usage, "prompt_tokens"),
        .gemini => try count(usage, "promptTokenCount") +| try count(usage, "toolUsePromptTokenCount"),
    };
    const output = switch (protocol) {
        .messages, .responses => try count(usage, "output_tokens"),
        .chat => try count(usage, "completion_tokens"),
        .gemini => try count(usage, "candidatesTokenCount") +| try count(usage, "thoughtsTokenCount"),
    };
    budget.input_tokens +|= input;
    budget.output_tokens +|= output;
    budget.turns += 1;
}

fn arguments(a: A, value: V) V {
    return switch (value) {
        .string => j.parse(a, value.string) catch .null,
        .object => value,
        else => .null,
    };
}

fn first(array: V) !V {
    const items = j.items(array);
    if (items.len == 0) return error.MissingMessage;
    return items[0];
}

pub const History = struct {
    a: A,
    protocol: Protocol,
    tools: V,
    messages: V,
    vendor: S,
    model: S,

    pub fn init(a: A, protocol: Protocol, vendor: S, model: S, task: S) !History {
        var self = History{
            .a = a,
            .protocol = protocol,
            .vendor = vendor,
            .model = model,
            .tools = try prompt.tools(a, protocol),
            .messages = j.arr(a),
        };
        if (protocol == .chat or j.eq(vendor, "xai")) try j.append(&self.messages, try j.from(a, .{ .role = "system", .content = prompt.system }));
        try j.append(&self.messages, try self.user(task));
        return self;
    }

    fn user(self: History, text: S) !V {
        return switch (self.protocol) {
            .gemini => j.from(self.a, .{ .role = "user", .parts = .{.{ .text = text }} }),
            .responses => j.from(self.a, .{ .type = "message", .role = "user", .content = .{.{ .type = "input_text", .text = text }} }),
            .chat, .messages => j.from(self.a, .{ .role = "user", .content = text }),
        };
    }

    pub fn request(self: History, a: A) !S {
        return switch (self.protocol) {
            .messages => j.encode(a, .{
                .model = self.model,
                .max_tokens = maxTokens(self.vendor, self.model),
                .system = prompt.system,
                .messages = self.messages,
                .tools = self.tools,
            }),
            .responses => j.encode(a, .{
                .model = self.model,
                .instructions = if (j.eq(self.vendor, "xai")) @as(?S, null) else prompt.system,
                .input = self.messages,
                .tools = self.tools,
            }),
            .chat => j.encode(a, .{
                .model = if (j.eq(self.vendor, "azure.openai")) @as(?S, null) else self.model,
                .messages = self.messages,
                .tools = self.tools,
            }),
            .gemini => j.encode(a, .{
                .systemInstruction = .{ .role = "model", .parts = .{.{ .text = prompt.system }} },
                .contents = self.messages,
                .tools = self.tools,
            }),
        };
    }

    fn add(self: *History, msg: V, budget: *Budget) !void {
        const bytes = try j.encode(self.a, msg);
        budget.prompt_bytes +|= bytes.len;
        try j.append(&self.messages, msg);
    }

    pub fn receive(self: *History, reply: V, budget: *Budget) ![]const Call {
        if (j.get(reply, "error") != .null or j.eq(j.str(reply, "status"), "failed")) return error.ModelError;
        const a = self.a;
        var calls: std.ArrayList(Call) = .empty;
        switch (self.protocol) {
            .messages => {
                const content = j.get(reply, "content");
                if (content != .array) return error.MissingMessage;
                for (j.items(content)) |part| {
                    if (!j.eq(j.str(part, "type"), "tool_use")) continue;
                    try calls.append(a, .{ .id = j.str(part, "id"), .name = j.str(part, "name"), .args = j.get(part, "input") });
                }
                try self.add(try j.from(a, .{ .role = "assistant", .content = content }), budget);
            },
            .chat => {
                const message = j.get(try first(j.get(reply, "choices")), "message");
                if (message != .object or !j.eq(j.str(message, "role"), "assistant")) return error.MissingMessage;
                for (j.items(j.get(message, "tool_calls"))) |tool| {
                    const func = j.get(tool, "function");
                    try calls.append(a, .{ .id = j.str(tool, "id"), .name = j.str(func, "name"), .args = arguments(a, j.get(func, "arguments")) });
                }
                try self.add(message, budget);
            },
            .responses => {
                const output = j.get(reply, "output");
                if (output != .array) return error.MissingMessage;
                for (j.items(output)) |item| {
                    const kind = j.str(item, "type");
                    if (j.eq(kind, "function_call")) {
                        try calls.append(a, .{ .id = j.str(item, "call_id"), .name = j.str(item, "name"), .args = arguments(a, j.get(item, "arguments")) });
                    } else if (!j.eq(kind, "reasoning") and !(j.eq(kind, "message") and j.eq(j.str(item, "role"), "assistant"))) continue;
                    try self.add(item, budget);
                }
            },
            .gemini => {
                const content = j.get(try first(j.get(reply, "candidates")), "content");
                const parts = j.get(content, "parts");
                if (parts != .array) return error.MissingMessage;
                for (j.items(parts)) |part| {
                    const func = j.get(part, "functionCall");
                    if (func == .null) continue;
                    try calls.append(a, .{ .id = j.str(func, "id"), .name = j.str(func, "name"), .args = j.get(func, "args") });
                }
                try self.add(try j.from(a, .{ .role = "model", .parts = parts }), budget);
            },
        }
        for (calls.items) |call| if (call.name.len == 0 or (self.protocol != .gemini and call.id.len == 0)) return error.InvalidToolCall;
        try record(self.protocol, reply, budget);
        if (calls.items.len == 0) try self.add(try self.user("Reply with a tool call: build, finish or stop."), budget);
        return calls.items;
    }

    pub fn respond(self: *History, calls: []const Call, answers: []const Answer, budget: *Budget) !void {
        const a = self.a;
        var parts = j.arr(a);
        for (calls, answers) |call, answer| switch (self.protocol) {
            .chat => try self.add(try j.from(a, .{ .role = "tool", .tool_call_id = call.id, .content = answer.text }), budget),
            .responses => try self.add(try j.from(a, .{ .type = "function_call_output", .call_id = call.id, .output = answer.text, .status = "completed" }), budget),
            .messages => try j.append(&parts, try j.from(a, .{ .type = "tool_result", .tool_use_id = call.id, .is_error = answer.failed, .content = answer.text })),
            .gemini => {
                var response = j.obj();
                try j.put(a, &response, if (answer.failed) "error" else "result", j.string(answer.text));
                try j.append(&parts, try j.from(a, .{
                    .functionResponse = .{
                        .name = call.name,
                        .id = if (call.id.len == 0) @as(?S, null) else call.id,
                        .response = response,
                    },
                }));
            },
        };
        if (self.protocol == .messages) try self.add(try j.from(a, .{ .role = "user", .content = parts }), budget);
        if (self.protocol == .gemini) try self.add(try j.from(a, .{ .role = "user", .parts = parts }), budget);
    }
};

test "cache usage and Gemini reasoning count toward totals" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{ .started = 0 };
    try record(.messages, try j.from(a, .{ .usage = .{ .input_tokens = 8, .cache_creation_input_tokens = 7, .cache_read_input_tokens = 2, .output_tokens = 1 } }), &budget);
    try record(.gemini, try j.from(a, .{ .usageMetadata = .{ .promptTokenCount = 10, .toolUsePromptTokenCount = 3, .candidatesTokenCount = 4, .thoughtsTokenCount = 5 } }), &budget);
    try t.expectEqual(30, budget.input_tokens);
    try t.expectEqual(10, budget.output_tokens);
    try t.expectEqual(2, budget.turns);
}

test "invalid arguments stay tool errors and text replies get a nudge" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{ .started = 0 };
    var history = try History.init(a, .responses, "openai", "next", "task");
    const reply = try j.from(a, .{ .output = .{.{ .type = "function_call", .name = "read", .call_id = "id", .arguments = "{" }} });
    const calls = try history.receive(reply, &budget);
    try t.expect(calls[0].args == .null);
    try history.respond(calls, &.{.{ .text = "invalid", .failed = true }}, &budget);
    const text = try j.from(a, .{ .output = .{.{ .type = "message", .role = "assistant", .content = "looking" }} });
    try t.expectEqual(0, (try history.receive(text, &budget)).len);
    const request = try history.request(a);
    try t.expect(std.mem.find(u8, request, "Reply with a tool call") != null);
    try t.expect(std.mem.find(u8, request, "tool_choice") == null);
}
