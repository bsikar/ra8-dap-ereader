//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Standalone Zig 0.17 build script for `examples/hello_fwapp`:
//! - `zig build` emits `zig-out/bin/hello_fwapp.elf` and flat `zig-out/bin/hello_fwapp.bin`
//!   (linked with `fwapp.ld` so `.text` and `.rodata` stay intact).
//! - `zig build test` runs the host unit tests for `main.zig`.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m85 },
    });

    const app_mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .pic = true,
        .strip = true,
    });

    const elf = b.addExecutable(.{
        .name = "hello_fwapp.elf",
        .root_module = app_mod,
    });
    elf.setLinkerScript(b.path("fwapp.ld"));
    elf.entry = .{ .symbol_name = "fwapp_main" };
    elf.link_gc_sections = true;
    b.installArtifact(elf);

    const bin = elf.addObjCopy(.{ .format = .binary });
    const install_bin = b.addInstallBinFile(bin.getOutput(), "hello_fwapp.bin");
    b.getInstallStep().dependOn(&install_bin.step);

    const host_mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const tests = b.addTest(.{ .root_module = host_mod });
    const test_step = b.step("test", "Run host unit tests for hello_fwapp");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
