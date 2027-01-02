// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

const std = @import("std");
const linker_scripts = @import("src/board/linker_scripts.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Optional local checkout roots for multi-repo development (before upstream
    // PRs merge onto ra8-firmware / ra8-emulator dev branches).
    const fw_root = b.option([]const u8, "fw-root", "Path to local bsikar/ra8-firmware checkout with libs/{core,os,drivers,boards,hal,codecs,net,security}/");
    const with_emu = b.option(bool, "with-emu", "Enable ra8-emulator CustomPart/BoardRegistry integration & MCP targets") orelse false;
    const emu_bridges = b.option(
        bool,
        "emu-bridges",
        "Use emulator SPI1 EPD and CEU camera bridges (defaults to false on silicon; tracks -Dwith-emu when omitted)",
    ) orelse with_emu;

    // Resolve reusable ra8-firmware libs from -Dfw-root when provided, or fall
    // back to the pinned .ra8_firmware dependency in build.zig.zon so standalone
    // `zig build freestanding` and `zig build test` always build the full stack.
    const fw_dep = if (fw_root == null)
        b.lazyDependency("ra8_firmware", .{}) orelse return
    else
        null;
    const fw_rpc_dep = b.lazyDependency("fw_rpc", .{}) orelse return;
    const fw_rpc_mod = fw_rpc_dep.module("fw_rpc");
    const ra8_target_model_dep = b.lazyDependency("ra8_target_model", .{}) orelse return;
    const ra8_target_model_mod = ra8_target_model_dep.module("ra8_target_model");
    const fw_pdf_dep = b.lazyDependency("fw_pdf", .{}) orelse return;
    const fw_pdf_mod = fw_pdf_dep.module("fw_pdf");
    const fw_translate_dep = b.lazyDependency("fw_translate", .{}) orelse return;
    const fw_translate_mod = fw_translate_dep.module("fw_translate");

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "firmware_version", "0.1.0");
    build_options.addOption(bool, "emu_bridges", emu_bridges);
    const opts_mod = build_options.createModule();

    const test_step = b.step("test", "Run host unit and integration tests for ra8-dap-ereader");
    const mock_os_mod = b.createModule(.{
        .root_source_file = b.path("tests/mock_os.zig"),
        .target = target,
        .optimize = optimize,
    });

    const FwPathHelper = struct {
        fn resolve(builder: *std.Build, local_root: ?[]const u8, dep: ?*std.Build.Dependency, rel: []const u8) std.Build.LazyPath {
            if (local_root) |fw| {
                return .{ .cwd_relative = builder.pathJoin(&.{ fw, rel }) };
            }
            return dep.?.path(rel);
        }
    };
    const fw_ttf_mod = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/codecs/fw_ttf/src/root.zig"),
    });
    const literata_latin1_ttf = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_fonts/literata_latin1.ttf");

    // Shared concrete display-agnostic graphics/font/icon engine (ui_gfx).
    const ui_gfx_mod = b.createModule(.{
        .root_source_file = b.path("src/apps/ui_gfx/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fw_ttf", .module = fw_ttf_mod }},
    });
    ui_gfx_mod.addAnonymousImport("literata_latin1.ttf", .{ .root_source_file = literata_latin1_ttf });
    ui_gfx_mod.addImport("mock_os", mock_os_mod);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ui_gfx_mod })).step);
    const ui_gfx_fs_mod = b.createModule(.{
        .root_source_file = b.path("src/apps/ui_gfx/root.zig"),
        .imports = &.{.{ .name = "fw_ttf", .module = fw_ttf_mod }},
    });
    ui_gfx_fs_mod.addAnonymousImport("literata_latin1.ttf", .{ .root_source_file = literata_latin1_ttf });
    const fw_app_mod = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_app/src/fw_app.zig"),
    });

    const board_mod = b.createModule(.{
        .root_source_file = b.path("src/board/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "fw_app", .module = fw_app_mod },
            .{ .name = "ra8_target_model", .module = ra8_target_model_mod },
        },
    });
    const board_fs_mod = b.createModule(.{
        .root_source_file = b.path("src/board/root.zig"),
        .imports = &.{
            .{ .name = "fw_app", .module = fw_app_mod },
            .{ .name = "ra8_target_model", .module = ra8_target_model_mod },
        },
    });

    // Standalone tests (always available without external checkouts).
    const parts_ics_mod = b.addModule("parts_ics", .{
        .root_source_file = b.path("parts/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = parts_ics_mod })).step);

    const standalone_roots = [_][]const u8{
        "src/board/root.zig",
        "src/apps/dap/root.zig",
        "src/apps/camera/root.zig",
        "src/apps/settings/root.zig",
        "src/apps/launcher/root.zig",
        "src/apps/files/root.zig",
    };
    for (standalone_roots) |root_path| {
        const mod = b.createModule(.{
            .root_source_file = b.path(root_path),
            .target = target,
            .optimize = optimize,
        });
        if (std.mem.eql(u8, root_path, "src/board/root.zig")) {
            mod.addImport("fw_app", fw_app_mod);
            mod.addImport("ra8_target_model", ra8_target_model_mod);
        }
        if (std.mem.startsWith(u8, root_path, "src/apps/")) {
            mod.addImport("ui_gfx", ui_gfx_mod);
            mod.addImport("mock_os", mock_os_mod);
        }
        if (std.mem.eql(u8, root_path, "src/apps/dap/root.zig")) {
            mod.addImport("board", board_mod);
        }
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    }

    // Wire all reusable firmware libraries from -Dfw-root or pinned .ra8_firmware.
    const fw_audio_dsp_mod = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_audio/src/dsp/root.zig"),
    });
    const fw_audio_lossless_mod = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_audio/src/lossless/root.zig"),
    });
    const fw_audio_lossy_mod = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_audio/src/lossy/root.zig"),
    });
    const fw_os_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os/src/fw_os.zig"),
    });
    const fw_os_audio_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os_audio/src/root.zig"),
        .imports = &.{
            .{ .name = "fw_rpc", .module = fw_rpc_mod },
            .{ .name = "fw_audio_dsp", .module = fw_audio_dsp_mod },
            .{ .name = "fw_audio_lossless", .module = fw_audio_lossless_mod },
            .{ .name = "fw_audio_lossy", .module = fw_audio_lossy_mod },
        },
    });
    const fw_os_security_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os_security/src/root.zig"),
    });
    const fw_os_sync_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os_sync/src/root.zig"),
    });
    const fw_os_diagnostics_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/os/fw_os_diagnostics/src/root.zig"),
    });
    const fw_drv_audio_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_audio/src/root.zig"),
    });
    const fw_drv_display_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_display/src/root.zig"),
    });
    const fw_drv_power_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_power/src/root.zig"),
    });
    const fw_drv_camera_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_camera/src/root.zig"),
    });
    const fw_drv_comms_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_comms/src/root.zig"),
    });
    const fw_drv_rtc_mod: ?*std.Build.Module = b.createModule(.{
        .root_source_file = FwPathHelper.resolve(b, fw_root, fw_dep, "libs/drivers/fw_drv_rtc/src/root.zig"),
    });

    {

        // Reader app unit tests (depends on fw_os + shared ui_gfx).
        const reader_mod = b.createModule(.{
            .root_source_file = b.path("src/apps/reader/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "fw_os", .module = fw_os_mod.? },
                .{ .name = "fw_pdf", .module = fw_pdf_mod },
                .{ .name = "fw_translate", .module = fw_translate_mod },
            },
        });
        reader_mod.addImport("ui_gfx", ui_gfx_mod);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = reader_mod })).step);

        // Cross-subsystem E2E suites covering all 12 reusable libs, BSP, and apps.
        const board_e2e_mod = b.createModule(.{
            .root_source_file = b.path("src/board/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "fw_app", .module = fw_app_mod },
                .{ .name = "ra8_target_model", .module = ra8_target_model_mod },
            },
        });
        const launcher_e2e_mod = b.createModule(.{
            .root_source_file = b.path("src/apps/launcher/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        launcher_e2e_mod.addImport("ui_gfx", ui_gfx_mod);
        launcher_e2e_mod.addImport("mock_os", mock_os_mod);
        const e2e_specs = [_]struct { path: []const u8, imports: []const std.Build.Module.Import }{
            .{
                .path = "tests/board_deep_hardening.zig",
                .imports = &.{
                    .{ .name = "board", .module = board_e2e_mod },
                },
            },
            .{
                .path = "tests/reader_deep_hardening.zig",
                .imports = &.{
                    .{ .name = "reader", .module = reader_mod },
                    .{ .name = "fw_os", .module = fw_os_mod.? },
                    .{ .name = "ui_gfx", .module = ui_gfx_mod },
                },
            },
            .{
                .path = "tests/epub_fuzz.zig",
                .imports = &.{
                    .{ .name = "reader", .module = reader_mod },
                },
            },
            .{
                .path = "tests/security_ota_e2e.zig",
                .imports = &.{
                    .{ .name = "fw_os_security", .module = fw_os_security_mod.? },
                    .{ .name = "fw_os_sync", .module = fw_os_sync_mod.? },
                    .{ .name = "fw_os_diagnostics", .module = fw_os_diagnostics_mod.? },
                },
            },
            .{
                .path = "tests/library_stress.zig",
                .imports = &.{
                    .{ .name = "reader", .module = reader_mod },
                    .{ .name = "fw_drv_display", .module = fw_drv_display_mod.? },
                    .{ .name = "fw_os_sync", .module = fw_os_sync_mod.? },
                    .{ .name = "fw_os_security", .module = fw_os_security_mod.? },
                },
            },
            .{
                .path = "tests/ui_shell_e2e.zig",
                .imports = &.{
                    .{ .name = "fw_os", .module = fw_os_mod.? },
                    .{ .name = "fw_drv_display", .module = fw_drv_display_mod.? },
                    .{ .name = "launcher", .module = launcher_e2e_mod },
                },
            },
            .{
                .path = "tests/media_dsp_e2e.zig",
                .imports = &.{
                    .{ .name = "fw_drv_audio", .module = fw_drv_audio_mod.? },
                    .{ .name = "fw_drv_camera", .module = fw_drv_camera_mod.? },
                    .{ .name = "fw_drv_display", .module = fw_drv_display_mod.? },
                },
            },
            .{
                .path = "tests/comms_opds_e2e.zig",
                .imports = &.{
                    .{ .name = "fw_drv_comms", .module = fw_drv_comms_mod.? },
                    .{ .name = "fw_os_sync", .module = fw_os_sync_mod.? },
                    .{ .name = "fw_os_security", .module = fw_os_security_mod.? },
                },
            },
            .{
                .path = "tests/dual_core_ipc_e2e.zig",
                .imports = &.{
                    .{ .name = "board", .module = board_e2e_mod },
                    .{ .name = "fw_rpc", .module = fw_rpc_mod },
                    .{ .name = "fw_os_audio", .module = fw_os_audio_mod.? },
                    .{ .name = "fw_drv_power", .module = fw_drv_power_mod.? },
                    .{ .name = "fw_drv_audio", .module = fw_drv_audio_mod.? },
                    .{ .name = "fw_drv_rtc", .module = fw_drv_rtc_mod.? },
                    .{ .name = "fw_drv_comms", .module = fw_drv_comms_mod.? },
                },
            },
            .{
                .path = "tests/power_thermal_e2e.zig",
                .imports = &.{
                    .{ .name = "board", .module = board_e2e_mod },
                    .{ .name = "fw_drv_power", .module = fw_drv_power_mod.? },
                    .{ .name = "fw_os_diagnostics", .module = fw_os_diagnostics_mod.? },
                    .{ .name = "fw_drv_rtc", .module = fw_drv_rtc_mod.? },
                },
            },
        };
        for (e2e_specs) |spec| {
            const e2e_mod = b.createModule(.{
                .root_source_file = b.path(spec.path),
                .target = target,
                .optimize = optimize,
                .imports = spec.imports,
            });
            test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = e2e_mod })).step);
        }
    }

    const cpu0_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "build_options", .module = opts_mod }},
    });
    const cpu1_mod = b.createModule(.{
        .root_source_file = b.path("src/cpu1_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "build_options", .module = opts_mod }},
    });

    if (fw_os_mod) |os_m| {
        cpu0_mod.addImport("fw_os", os_m);
        cpu0_mod.addImport("fw_rpc", fw_rpc_mod);
        cpu0_mod.addImport("fw_os_audio", fw_os_audio_mod.?);
        cpu0_mod.addImport("fw_os_diagnostics", fw_os_diagnostics_mod.?);
        cpu0_mod.addImport("fw_drv_comms", fw_drv_comms_mod.?);
        cpu0_mod.addImport("ui_gfx", ui_gfx_mod);
        cpu0_mod.addImport("mock_os", mock_os_mod);
        cpu0_mod.addImport("board", board_mod);
        cpu0_mod.addImport("fw_pdf", fw_pdf_mod);
        cpu0_mod.addImport("fw_translate", fw_translate_mod);

        cpu1_mod.addImport("fw_rpc", fw_rpc_mod);
        cpu1_mod.addImport("fw_os_audio", fw_os_audio_mod.?);
        cpu1_mod.addImport("fw_drv_audio", fw_drv_audio_mod.?);
        cpu1_mod.addImport("fw_os_diagnostics", fw_os_diagnostics_mod.?);
        cpu1_mod.addImport("board", board_mod);
        cpu1_mod.addImport("ui_gfx", ui_gfx_mod);
    }

    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cpu0_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cpu1_mod })).step);

    // Third-party `.fwapp` v3 SDK example unit tests.
    const hello_fwapp_mod = b.createModule(.{
        .root_source_file = b.path("examples/hello_fwapp/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = hello_fwapp_mod })).step);

    // Freestanding Cortex-M85 (cpu0) & Cortex-M33 (cpu1) compile verification.
    const m85_target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m85 },
        .cpu_features_sub = std.Target.arm.featureSet(&.{ .mve, .mve_fp }),
    });
    const m33_target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 },
    });
    const cpu0_m85_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = m85_target,
        .optimize = .ReleaseSmall,
        .unwind_tables = .none,
        .imports = &.{.{ .name = "build_options", .module = opts_mod }},
    });
    const cpu1_m33_mod = b.createModule(.{
        .root_source_file = b.path("src/cpu1_main.zig"),
        .target = m33_target,
        .optimize = .ReleaseSmall,
        .unwind_tables = .none,
        .imports = &.{.{ .name = "build_options", .module = opts_mod }},
    });
    if (fw_os_mod) |os_m| {
        cpu0_m85_mod.addImport("fw_os", os_m);
        cpu0_m85_mod.addImport("fw_rpc", fw_rpc_mod);
        cpu0_m85_mod.addImport("fw_os_audio", fw_os_audio_mod.?);
        cpu0_m85_mod.addImport("fw_os_diagnostics", fw_os_diagnostics_mod.?);
        cpu0_m85_mod.addImport("fw_drv_comms", fw_drv_comms_mod.?);
        cpu0_m85_mod.addImport("ui_gfx", ui_gfx_fs_mod);
        cpu0_m85_mod.addImport("board", board_fs_mod);
        cpu0_m85_mod.addImport("fw_pdf", fw_pdf_mod);
        cpu0_m85_mod.addImport("fw_translate", fw_translate_mod);

        cpu1_m33_mod.addImport("fw_rpc", fw_rpc_mod);
        cpu1_m33_mod.addImport("fw_os_audio", fw_os_audio_mod.?);
        cpu1_m33_mod.addImport("fw_drv_audio", fw_drv_audio_mod.?);
        cpu1_m33_mod.addImport("fw_os_diagnostics", fw_os_diagnostics_mod.?);
        cpu1_m33_mod.addImport("board", board_fs_mod);
    }
    const ld_files = b.addWriteFiles();
    const cpu0_ld = ld_files.add("ra8p1_cpu0_m85.ld", linker_scripts.ra8p1_cpu0_m85_ld);
    const cpu1_ld = ld_files.add("ra8p1_cpu1_m33.ld", linker_scripts.ra8p1_cpu1_m33_ld);

    const cpu0_elf = b.addExecutable(.{
        .name = "ra8_dap_ereader_cpu0_m85.elf",
        .root_module = cpu0_m85_mod,
    });
    cpu0_elf.entry = .{ .symbol_name = "_start" };
    cpu0_elf.setLinkerScript(cpu0_ld);
    cpu0_elf.link_gc_sections = true;
    cpu0_elf.link_function_sections = true;
    cpu0_elf.link_data_sections = true;
    const cpu1_elf = b.addExecutable(.{
        .name = "ra8_dap_ereader_cpu1_m33.elf",
        .root_module = cpu1_m33_mod,
    });
    cpu1_elf.entry = .{ .symbol_name = "_start" };
    cpu1_elf.setLinkerScript(cpu1_ld);
    cpu1_elf.link_gc_sections = true;
    cpu1_elf.link_function_sections = true;
    cpu1_elf.link_data_sections = true;
    const fs_step = b.step("freestanding", "Build freestanding Cortex-M85 (cpu0) and Cortex-M33 (cpu1) ELFs");
    fs_step.dependOn(&b.addInstallArtifact(cpu0_elf, .{}).step);
    fs_step.dependOn(&b.addInstallArtifact(cpu1_elf, .{}).step);

    // Optional custom ra8-emulator BoardRegistry / MCP wiring (use with Zig 0.17.0 --fork).
    if (with_emu) {
        const emu_optimize = b.option(
            std.builtin.OptimizeMode,
            "emu-optimize",
            "Optimization mode for emulator integration tests and MCP server (defaults to ReleaseSafe in Debug builds to keep safety checks)",
        ) orelse (if (optimize == .debug) .safe else optimize);
        const ra8_dep = b.lazyDependency("ra8_emulator", .{
            .target = target,
            .optimize = emu_optimize,
        });
        if (ra8_dep) |dep| {
            const ra8_mod = dep.module("ra8");
            const parts_mod = b.addModule("parts", .{
                .root_source_file = b.path("parts/board.zig"),
                .target = target,
                .optimize = emu_optimize,
                .imports = &.{.{ .name = "ra8", .module = ra8_mod }},
            });
            const rbook_emu_mod = b.createModule(.{
                .root_source_file = b.path("src/board/rbook_format.zig"),
                .target = target,
                .optimize = emu_optimize,
            });
            const emu_root_mod = b.createModule(.{
                .root_source_file = b.path("emu/root.zig"),
                .target = target,
                .optimize = emu_optimize,
                .imports = &.{
                    .{ .name = "ra8", .module = ra8_mod },
                    .{ .name = "parts", .module = parts_mod },
                    .{ .name = "rbook_format", .module = rbook_emu_mod },
                },
            });
            const mcp_mod = b.createModule(.{
                .root_source_file = b.path("emu/mcp_main.zig"),
                .target = target,
                .optimize = emu_optimize,
                .imports = &.{
                    .{ .name = "ra8", .module = ra8_mod },
                    .{ .name = "parts", .module = parts_mod },
                },
            });

            const mcp_exe = b.addExecutable(.{
                .name = "ra8-dap-ereader-mcp",
                .root_module = mcp_mod,
            });
            const install_mcp = b.addInstallArtifact(mcp_exe, .{});
            b.getInstallStep().dependOn(&install_mcp.step);

            const test_emu = b.step("test-emu", "Run custom ereader emulator board integration tests");
            const run_parts_tests = b.addRunArtifact(b.addTest(.{ .root_module = parts_mod }));
            const run_emu_tests = b.addRunArtifact(b.addTest(.{ .root_module = emu_root_mod }));
            run_emu_tests.step.dependOn(fs_step);
            run_emu_tests.step.dependOn(&install_mcp.step);
            test_emu.dependOn(&run_parts_tests.step);
            test_emu.dependOn(&run_emu_tests.step);

            const mcp_step = b.step("mcp", "Run ra8-dap-ereader MCP server (stdio)");
            mcp_step.dependOn(&b.addRunArtifact(mcp_exe).step);

            const mcp_http_step = b.step("mcp-http", "Run ra8-dap-ereader MCP server (--mcp-http)");
            const run_mcp_http = b.addRunArtifact(mcp_exe);
            run_mcp_http.addArg("--mcp-http");
            mcp_http_step.dependOn(&run_mcp_http.step);

            const web_step = b.step("web", "Run Virtual Handheld Web UI server (--web)");
            const run_web = b.addRunArtifact(mcp_exe);
            run_web.addArg("--web");
            web_step.dependOn(&run_web.step);
        }
    } else {
        _ = b.addModule("parts", .{
            .root_source_file = b.path("parts/root.zig"),
            .target = target,
            .optimize = optimize,
        });
    }

    const fmt_check = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("build.zig.zon"),
            b.path("src"),
            b.path("parts"),
            b.path("emu"),
            b.path("tests"),
            b.path("examples/hello_fwapp"),
        },
        .check = true,
    });
    const fmt_step = b.step("fmt-check", "Check Zig formatting");
    fmt_step.dependOn(&fmt_check.step);
}
