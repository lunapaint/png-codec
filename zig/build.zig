const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const optimize = b.standardOptimizeOption(.{});

    const wasm_module = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });

    // JavaScript calls the exported functions. There is no `_start`.
    const exe = b.addExecutable(.{
        .name = "png",
        .root_module = wasm_module,
    });
    exe.entry = .disabled;
    exe.rdynamic = true;
    exe.stack_size = 1024 * 1024;

    const install_wasm = b.addInstallFile(exe.getEmittedBin(), "png.wasm");
    const wasm_step = b.step("wasm", "Build the png codec module");
    wasm_step.dependOn(&install_wasm.step);

    b.getInstallStep().dependOn(&install_wasm.step);
}
