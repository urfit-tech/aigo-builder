const std = @import("std");
const core = @import("core.zig");
const j = @import("json.zig");

pub const crds = @embedFile("crds");

test "chart installs the three v1alpha1 resources with status subresources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var documents = std.mem.splitSequence(u8, crds, "---\n");
    try std.testing.expectEqualStrings("", documents.next().?);
    const expected = [_]struct { kind: j.S, plural: j.S, scope: j.S }{
        .{ .kind = "ClusterBuilder", .plural = "clusterbuilders", .scope = "Cluster" },
        .{ .kind = "Build", .plural = "builds", .scope = "Namespaced" },
        .{ .kind = "BuildRun", .plural = "buildruns", .scope = "Namespaced" },
    };
    for (expected) |resource| {
        const doc = try j.parse(arena.allocator(), documents.next() orelse return error.MissingCRD);
        const spec = j.get(doc, "spec");
        try std.testing.expectEqualStrings("CustomResourceDefinition", j.str(doc, "kind"));
        try std.testing.expectEqualStrings(core.group, j.str(spec, "group"));
        try std.testing.expectEqualStrings(resource.scope, j.str(spec, "scope"));
        try std.testing.expectEqualStrings(resource.kind, j.text(j.path(spec, "names.kind")));
        try std.testing.expectEqualStrings(resource.plural, j.text(j.path(spec, "names.plural")));
        const versions = j.items(j.get(spec, "versions"));
        try std.testing.expectEqual(1, versions.len);
        const v = versions[0];
        try std.testing.expectEqualStrings("v1alpha1", j.str(v, "name"));
        try std.testing.expect(j.boolean(j.get(v, "served")) and j.boolean(j.get(v, "storage")));
        try std.testing.expect(j.path(v, "subresources.status") == .object);
        const fields = j.path(v, "schema.openAPIV3Schema.properties.spec");
        try std.testing.expect(j.items(j.get(fields, "required")).len >= 2);
        if (j.eq(resource.kind, "BuildRun")) {
            const rules = j.items(j.get(fields, "x-kubernetes-validations"));
            try std.testing.expectEqualStrings("self == oldSelf", j.str(rules[0], "rule"));
        }
    }
    try std.testing.expect(documents.next() == null);
}
