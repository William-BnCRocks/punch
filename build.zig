const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const punch = b.addModule("punch", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const unit_tests = b.addTest(.{ .root_module = punch });

    const quickstart_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("examples/quickstart.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "punch", .module = punch }},
    }) });

    const test_step = b.step("test", "Run the tests and the quickstart, and check wasm32-freestanding");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(quickstart_tests).step);

    const freestanding = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm = b.addExecutable(.{ .name = "freestanding", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/freestanding.zig"),
        .target = freestanding,
        .optimize = optimize,
        .imports = &.{.{ .name = "punch", .module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = freestanding,
            .optimize = optimize,
        }) }},
    }) });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    b.step("check-wasm", "Compile every module for wasm32-freestanding").dependOn(&wasm.step);
    test_step.dependOn(&wasm.step);
}
