const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const version = b.option([]const u8, "version", "version string baked into the binary") orelse "0.0.0-dev";
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "tssi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            },
        }),
    });
    exe.root_module.addOptions("build_options", options);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run tssi").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);

    const integration = b.addSystemCommand(&.{"bash"});
    integration.addFileArg(b.path("tests/integration.sh"));
    integration.addArtifactArg(exe);
    integration.has_side_effects = true;
    b.step("integration", "Run the end-to-end test against a throwaway tmux server").dependOn(&integration.step);
}
