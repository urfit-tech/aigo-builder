const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols from installed executables");
    const sha2: ?*std.Build.Step.Compile = if (target.result.os.tag == .linux and
        target.result.cpu.arch == .aarch64 and !target.result.cpu.has(.aarch64, .sha2))
    blk: {
        var query = target.query;
        const feature = @backingInt(std.Target.aarch64.Feature.sha2);
        query.cpu_features_sub.removeFeature(feature);
        query.cpu_features_add.addFeature(feature);
        break :blk b.addObject(.{
            .name = "sha2",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/oci/checksum/sha2.zig"),
                .target = b.resolveTargetQuery(query),
                .optimize = optimize,
            }),
        });
    } else null;
    const test_step = b.step("test", "Run unit and contract tests");
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const crds: std.Build.Module.CreateOptions = .{ .root_source_file = b.path("deploy/chart/crds/crds.yaml") };
    test_module.addAnonymousImport("crds", crds);
    if (sha2) |object| test_module.addObject(object);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_module })).step);
    const tools = [_]struct { name: []const u8, file: []const u8, layers: bool = false }{
        .{ .name = "aigo-builder", .file = "src/main.zig" },
        .{ .name = "aigo-builder-job", .file = "src/job.zig", .layers = true },
        .{ .name = "aigo-builder-agent", .file = "src/agent.zig" },
        .{ .name = "aigo-builder-actions", .file = "src/actions.zig" },
    };
    const integration = b.addSystemCommand(&.{"bash"});
    integration.addFileArg(b.path("scripts/test-cli.sh"));
    for (tools, 0..) |tool, index| {
        const exe = b.addExecutable(.{
            .name = tool.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool.file),
                .target = target,
                .optimize = optimize,
                .strip = strip,
                .link_libc = true,
            }),
        });
        if (tool.layers) {
            if (sha2) |object| exe.root_module.addObject(object);
        }
        b.installArtifact(exe);
        integration.addArtifactArg(exe);
        if (index == 0) {
            exe.root_module.addAnonymousImport("crds", crds);
            const run = b.addRunArtifact(exe);
            run.addPassthruArgs();
            b.step("run", "Run aigo-builder").dependOn(&run.step);
        }
    }
    b.step("integration", "Test the four CLIs using isolated local fixtures").dependOn(&integration.step);
}
