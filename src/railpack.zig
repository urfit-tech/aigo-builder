const std = @import("std");
const j = @import("json.zig");
const A = j.A;
const S = j.S;
const V = j.V;
const testing = std.testing;

pub const dockerfile: S =
    \\FROM app
    \\RUN set -eu; \
    \\    for dir in /app /root; do \
    \\      if [ -e "$dir" ]; then find "$dir" -xdev -user 0 -exec chown -h 1000:1000 {} +; fi; \
    \\    done; \
    \\    grep -q '^[^:]*:[^:]*:1000:' /etc/passwd || echo 'app:x:1000:1000::/root:/bin/sh' >> /etc/passwd; \
    \\    grep -q '^[^:]*:[^:]*:1000:' /etc/group || echo 'app:x:1000:' >> /etc/group
    \\ENV HOME=/root
    \\USER 1000:1000
    \\
;

const own_command =
    \\sh -c 'command -v find >/dev/null || exit 0; for d in /app /root; do if [ -e "$d" ]; then find "$d" -xdev -exec chown -h 1000:1000 {} +; fi; done'
;

fn deployInputs(a: A, result: *V) !std.StringHashMapUnmanaged(void) {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    const deploy = result.object.getPtr("deploy") orelse return names;
    if (deploy.* == .null) {
        j.remove(result, "deploy");
        return names;
    }
    if (deploy.* != .object) return error.InvalidRailpackPlan;
    const inputs = deploy.object.get("inputs") orelse return names;
    if (inputs != .array) return error.InvalidRailpackPlan;
    if (inputs.array.items.len == 0) j.remove(deploy, "inputs");
    for (inputs.array.items) |*layer| {
        if (layer.* != .object) return error.InvalidRailpackPlan;
        if (layer.object.get("local")) |local| {
            if (local != .bool) return error.InvalidRailpackPlan;
            if (!local.bool) j.remove(layer, "local");
        }
        const step = j.get(layer.*, "step");
        if (step == .null) {
            j.remove(layer, "step");
            continue;
        }
        if (step != .string) return error.InvalidRailpackPlan;
        if (!j.boolean(j.get(layer.*, "local"))) try names.put(a, step.string, {});
    }
    return names;
}

pub fn rewrite(a: A, plan: V) !V {
    if (plan != .object) return error.InvalidRailpackPlan;
    var result = try j.parse(a, try j.encode(a, plan));
    const names = try deployInputs(a, &result);
    const steps = result.object.get("steps") orelse return result;
    if (steps != .array) return error.InvalidRailpackPlan;
    if (steps.array.items.len == 0) j.remove(&result, "steps");
    const own = try j.from(a, .{ .cmd = own_command, .customName = "give /app and /root to uid 1000" });
    for (steps.array.items) |*step| {
        const name = j.get(step.*, "name");
        if (name != .string) return error.InvalidRailpackPlan;
        var commands = j.get(step.*, "commands");
        if (commands == .null) {
            j.remove(step, "commands");
            commands = j.arr(a);
        }
        if (commands != .array) return error.InvalidRailpackPlan;
        const items = j.items(commands);
        for (commands.array.items) |*item| {
            if (item.* != .object) return error.InvalidRailpackPlan;
            if (item.object.count() == 2 and j.get(item.*, "cmd") == .string and j.get(item.*, "customName") == .null) j.remove(item, "customName");
        }
        if (!names.contains(name.string)) continue;
        if (items.len != 0 and j.equal(items[items.len - 1], own)) continue;
        try j.append(&commands, own);
        try j.put(a, step, "commands", commands);
    }
    return result;
}

test "own only nonlocal deploy inputs once while preserving plan extensions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan = try j.parse(a,
        \\{"steps":[{"name":"mise"},{"name":"install","commands":[{"cmd":"npm ci"}]},
        \\ {"name":"build","commands":[{"path":"/app"}]},{"name":"runtime"}],
        \\ "deploy":{"inputs":[{"step":"build"},{"step":"build"},{"local":true,"step":"install"},
        \\ {"step":"mise"},{"image":"base"}],"base":{"step":"runtime"},"startCmd":"node ."},
        \\ "caches":{"npm":{"type":"shared"}}}
    );
    const result = try rewrite(a, plan);
    try testing.expect(j.equal(result, try rewrite(a, result)));
    try testing.expect(j.equal(j.get(result, "deploy"), j.get(plan, "deploy")));
    try testing.expect(j.equal(j.get(result, "caches"), j.get(plan, "caches")));
    const before = j.items(j.get(plan, "steps"));
    const steps = j.items(j.get(result, "steps"));
    try testing.expect(j.get(before[0], "commands") == .null);
    try testing.expectEqualStrings(own_command, j.str(j.items(j.get(steps[0], "commands"))[0], "cmd"));
    try testing.expect(j.equal(steps[1], before[1]));
    try testing.expect(j.equal(steps[3], before[3]));
    const commands = j.items(j.get(steps[2], "commands"));
    try testing.expectEqual(2, commands.len);
    try testing.expectEqualStrings("/app", j.str(commands[0], "path"));
    try testing.expectEqualStrings(own_command, j.str(commands[1], "cmd"));
}

test "no deploy input leaves plan alone and invalid wire types fail" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan = try j.parse(a, "{\"deploy\":{\"startCmd\":\"x\"}}");
    try testing.expect(j.equal(plan, try rewrite(a, plan)));
    try testing.expectError(error.InvalidRailpackPlan, rewrite(a, try j.parse(a,
        \\{"steps":[{"name":"build","commands":["run"]}]}
    )));
    try testing.expectError(error.InvalidRailpackPlan, rewrite(a, try j.parse(a,
        \\{"deploy":{"inputs":[{"local":1}]}}
    )));
}

test "second build sets the numeric user and keeps HOME" {
    try testing.expect(std.mem.startsWith(u8, dockerfile, "FROM app\n"));
    try testing.expect(std.mem.endsWith(u8, dockerfile, "ENV HOME=/root\nUSER 1000:1000\n"));
    try testing.expect(std.mem.find(u8, dockerfile, "-xdev -user 0 -exec chown -h 1000:1000 {} +") != null);
}

test "omit only defaults in recognized fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan = try j.parse(a,
        \\{"steps":[{"name":"a","commands":null},{"name":"b","commands":[{"cmd":"x","customName":null},{"path":"x","customName":null}]}],"deploy":{"inputs":[{"step":null,"local":false,"image":"base"}]}}
    );
    try testing.expect(j.equal(try rewrite(a, plan), try j.parse(a,
        \\{"steps":[{"name":"a"},{"name":"b","commands":[{"cmd":"x"},{"path":"x","customName":null}]}],"deploy":{"inputs":[{"image":"base"}]}}
    )));
    try testing.expect(j.equal(try rewrite(a, try j.parse(a, "{\"steps\":[],\"deploy\":null}")), j.obj()));
}
