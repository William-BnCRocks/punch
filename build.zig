const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const punch = b.addModule("punch", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run the tests and the quickstart, and check wasm32-freestanding");
    addTests(b, test_step, punch, target, optimize);

    const freestanding = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm = b.addExecutable(.{ .name = "freestanding", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/freestanding.zig"),
        .target = freestanding,
        .optimize = optimize,
        .imports = &.{.{ .name = "punch", .module = punchModule(b, freestanding, optimize) }},
    }) });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    b.step("check-wasm", "Compile every module for wasm32-freestanding").dependOn(&wasm.step);
    test_step.dependOn(&wasm.step);

    const audit_step = b.step("audit", "Run the tests in Debug and ReleaseSafe, the freestanding checks, and the consumer smoke test");
    for ([_]std.builtin.Optimize{ .debug, .safe }) |mode| {
        // The module of the chosen mode is shared with the `test` step.
        const module = if (mode == optimize) punch else punchModule(b, target, mode);
        addTests(b, audit_step, module, target, mode);
    }
    audit_step.dependOn(&wasm.step);

    const bare = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none });
    const purity = b.addTest(.{
        .name = "purity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/purity.zig"),
            .target = bare,
            .optimize = optimize,
            .imports = &.{.{ .name = "punch", .module = punchModule(b, bare, optimize) }},
        }),
        .test_runner = .{ .path = b.path("examples/purity_runner.zig"), .mode = .simple },
        .emit_object = true,
    });
    // Without a request for the output, the compiler skips code generation.
    _ = purity.getEmittedBin();
    b.step("check-purity", "Compile every public declaration for x86_64-freestanding-none").dependOn(&purity.step);
    audit_step.dependOn(&purity.step);

    // A separate build, so that punch is resolved as a dependency.
    const consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run", "-j1", "--summary", "all" });
    consumer.setName("consumer smoke");
    consumer.setCwd(b.path("examples/consumer_smoke"));
    consumer.has_side_effects = true;
    b.step("consumer-smoke", "Build and run a package that depends on punch").dependOn(&consumer.step);
    audit_step.dependOn(&consumer.step);
}

fn punchModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}

/// Adds the unit tests and the quickstart to `step`.
fn addTests(
    b: *std.Build,
    step: *std.Build.Step,
    punch: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    const unit = b.addTest(.{ .name = b.fmt("unit-{t}", .{optimize}), .root_module = punch });
    const quickstart = b.addTest(.{ .name = b.fmt("quickstart-{t}", .{optimize}), .root_module = b.createModule(.{
        .root_source_file = b.path("examples/quickstart.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "punch", .module = punch }},
    }) });
    step.dependOn(&b.addRunArtifact(unit).step);
    step.dependOn(&b.addRunArtifact(quickstart).step);
}
