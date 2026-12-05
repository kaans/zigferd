const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // XML writer dependency (pure Zig, writes to std.Io.Writer).
    const xml_mod = b.dependency("xml", .{}).module("xml");

    // Core library module (target-agnostic so it can be reused for wasm).
    const mod = b.addModule("zigferd", .{
        .root_source_file = b.path("src/root.zig"),
        .imports = &.{.{ .name = "xml", .module = xml_mod }},
    });

    // --- Native CLI (for local testing) ---
    const exe = b.addExecutable(.{
        .name = "zigferd",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigferd", .module = mod }},
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the zigferd CLI").dependOn(&run_cmd.step);

    // --- WebAssembly build for the website ---
    const wasm = b.addExecutable(.{
        .name = "zigferd",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
            .imports = &.{.{ .name = "zigferd", .module = mod }},
        }),
    });
    // Freestanding wasm: no default entry point, expose only our exports.
    wasm.entry = .disabled;
    wasm.rdynamic = true;

    // Place zigferd.wasm next to the website in web/.
    const install_wasm = b.addInstallArtifact(wasm, .{
        .dest_dir = .{ .override = .{ .custom = "../web" } },
    });
    const wasm_step = b.step("wasm", "Build the WebAssembly module into web/");
    wasm_step.dependOn(&install_wasm.step);
    b.getInstallStep().dependOn(&install_wasm.step);

    // --- Tests ---
    const mod_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "xml", .module = xml_mod }},
        }),
    });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(mod_tests).step);
}
