const std = @import("std");
const zlinter = @import("zlinter");

/// Builds the single static `tau` kernel binary (`daemon` + CLI/TUI `chat`),
/// standalone suite binaries in `apps/` (`tau-assistant`, `tau-imagine`),
/// unit tests, cross-compile checks, `fmt`, and `lint` steps.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        // Default to pure static ELF (no libc dependency) on Linux.
        .default_target = .{ .abi = .none },
    });
    const is_macos = target.result.os.tag == .macos;
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info from built binaries") orelse (optimize != .debug);

    // ---- Shared client modules (reused by `tau` and `apps/*`) -----------------
    const protocol_mod = b.createModule(.{
        .root_source_file = b.path("src/protocol/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const http_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/http.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "protocol", .module = protocol_mod }},
    });
    const tui_mod = b.createModule(.{
        .root_source_file = b.path("src/tui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "protocol", .module = protocol_mod }},
    });
    const voice_mod = b.createModule(.{
        .root_source_file = b.path("src/voice/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "protocol", .module = protocol_mod }},
    });

    const devices_mod = b.createModule(.{
        .root_source_file = b.path("src/devices/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "voice", .module = voice_mod }},
    });

    // ---- `tau` kernel modules (`src/` NEVER imports `apps/*`) -----------------
    const store_mod = b.createModule(.{
        .root_source_file = b.path("src/store/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "protocol", .module = protocol_mod }},
    });
    const llm_mod = b.createModule(.{
        .root_source_file = b.path("src/llm/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "protocol", .module = protocol_mod }},
    });
    const tools_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "protocol", .module = protocol_mod }},
    });
    const mcp_mod = b.createModule(.{
        .root_source_file = b.path("src/mcp/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "protocol", .module = protocol_mod }},
    });
    const lisp_mod = b.createModule(.{
        .root_source_file = b.path("src/lisp/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const voidfs_mod = b.createModule(.{
        .root_source_file = b.path("src/voidfs/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "lisp", .module = lisp_mod },
        },
    });
    const core_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "store", .module = store_mod },
            .{ .name = "llm", .module = llm_mod },
            .{ .name = "tools", .module = tools_mod },
            .{ .name = "mcp", .module = mcp_mod },
            .{ .name = "lisp", .module = lisp_mod },
            .{ .name = "voidfs", .module = voidfs_mod },
        },
    });
    const daemon_mod = b.createModule(.{
        .root_source_file = b.path("src/daemon/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "store", .module = store_mod },
            .{ .name = "llm", .module = llm_mod },
            .{ .name = "tools", .module = tools_mod },
            .{ .name = "core", .module = core_mod },
            .{ .name = "voice", .module = voice_mod },
        },
    });
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "daemon", .module = daemon_mod },
            .{ .name = "http", .module = http_mod },
            .{ .name = "tui", .module = tui_mod },
            .{ .name = "voice", .module = voice_mod },
            .{ .name = "devices", .module = devices_mod },
        },
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = if (is_macos) true else null,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "cli", .module = cli_mod },
            .{ .name = "daemon", .module = daemon_mod },
            .{ .name = "tui", .module = tui_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "tau",
        .root_module = exe_mod,
        .linkage = if (is_macos) .dynamic else .static,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run tau").dependOn(&run_cmd.step);

    // ---- Standalone suite apps (`apps/*`, client-only over `tau daemon`) ------
    const assistant_mod = b.createModule(.{
        .root_source_file = b.path("apps/tau-assistant/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = if (is_macos) true else null,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "http", .module = http_mod },
            .{ .name = "tui", .module = tui_mod },
            .{ .name = "voice", .module = voice_mod },
            .{ .name = "devices", .module = devices_mod },
        },
    });
    const assistant_lib_mod = b.createModule(.{
        .root_source_file = b.path("apps/tau-assistant/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "http", .module = http_mod },
            .{ .name = "tui", .module = tui_mod },
            .{ .name = "voice", .module = voice_mod },
            .{ .name = "devices", .module = devices_mod },
        },
    });
    const assistant_exe = b.addExecutable(.{
        .name = "tau-assistant",
        .root_module = assistant_mod,
        .linkage = if (is_macos) .dynamic else .static,
    });
    const install_assistant = b.addInstallArtifact(assistant_exe, .{});
    const assistant_step = b.step("tau-assistant", "Build and install standalone tau-assistant binary");
    assistant_step.dependOn(&install_assistant.step);

    const imagine_mod = b.createModule(.{
        .root_source_file = b.path("apps/tau-imagine/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = if (is_macos) true else null,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "http", .module = http_mod },
        },
    });
    const imagine_exe = b.addExecutable(.{
        .name = "tau-imagine",
        .root_module = imagine_mod,
        .linkage = if (is_macos) .dynamic else .static,
    });
    const install_imagine = b.addInstallArtifact(imagine_exe, .{});
    const imagine_step = b.step("tau-imagine", "Build and install standalone tau-imagine binary");
    imagine_step.dependOn(&install_imagine.step);

    const lang_mod = b.createModule(.{
        .root_source_file = b.path("apps/tau-lang/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = if (is_macos) true else null,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "lisp", .module = lisp_mod },
            .{ .name = "voidfs", .module = voidfs_mod },
            .{ .name = "tui", .module = tui_mod },
        },
    });
    const lang_exe = b.addExecutable(.{
        .name = "tau-lang",
        .root_module = lang_mod,
        .linkage = if (is_macos) .dynamic else .static,
    });
    const install_lang = b.addInstallArtifact(lang_exe, .{});
    const lang_step = b.step("tau-lang", "Build and install standalone tau-lang CLI & REPL binary");
    lang_step.dependOn(&install_lang.step);

    const desktop_mod = b.createModule(.{
        .root_source_file = b.path("apps/tau-desktop/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = if (is_macos) true else null,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "http", .module = http_mod },
        },
    });
    const desktop_exe = b.addExecutable(.{
        .name = "tau-desktop",
        .root_module = desktop_mod,
        .linkage = if (is_macos) .dynamic else .static,
    });
    const install_desktop = b.addInstallArtifact(desktop_exe, .{});
    const desktop_step = b.step("tau-desktop", "Build and install standalone tau-desktop Computer Use binary");
    desktop_step.dependOn(&install_desktop.step);

    const apps_step = b.step("apps", "Build and install all standalone tau-* suite apps");
    apps_step.dependOn(&install_assistant.step);
    apps_step.dependOn(&install_imagine.step);
    apps_step.dependOn(&install_lang.step);
    apps_step.dependOn(&install_desktop.step);

    const run_assistant = b.addRunArtifact(assistant_exe);
    run_assistant.step.dependOn(&install_assistant.step);
    run_assistant.addPassthruArgs();
    b.step("run-assistant", "Run tau-assistant").dependOn(&run_assistant.step);

    const run_imagine = b.addRunArtifact(imagine_exe);
    run_imagine.step.dependOn(&install_imagine.step);
    run_imagine.addPassthruArgs();
    b.step("run-imagine", "Run tau-imagine").dependOn(&run_imagine.step);

    const run_lang = b.addRunArtifact(lang_exe);
    run_lang.step.dependOn(&install_lang.step);
    run_lang.addPassthruArgs();
    b.step("run-lang", "Run tau-lang").dependOn(&run_lang.step);

    const run_desktop = b.addRunArtifact(desktop_exe);
    run_desktop.step.dependOn(&install_desktop.step);
    run_desktop.addPassthruArgs();
    b.step("run-desktop", "Run tau-desktop").dependOn(&run_desktop.step);

    // A tool of the developer: it is built when asked for, and never installed.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("tools/bench_talk.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (is_macos) true else null,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
            .{ .name = "http", .module = http_mod },
        },
    });
    const run_bench = b.addRunArtifact(b.addExecutable(.{ .name = "bench-talk", .root_module = bench_mod }));
    run_bench.addPassthruArgs();
    b.step("bench-talk", "Measure a spoken turn on a running daemon (--text or --wav)").dependOn(&run_bench.step);

    // ---- Unit tests -----------------------------------------------------------
    const test_step = b.step("test", "Run all unit tests (tau kernel + suite apps)");
    const test_modules = [_]struct { name: []const u8, mod: *std.Build.Module }{
        .{ .name = "protocol", .mod = protocol_mod },
        .{ .name = "store", .mod = store_mod },
        .{ .name = "llm", .mod = llm_mod },
        .{ .name = "tools", .mod = tools_mod },
        .{ .name = "mcp", .mod = mcp_mod },
        .{ .name = "lisp", .mod = lisp_mod },
        .{ .name = "voidfs", .mod = voidfs_mod },
        .{ .name = "core", .mod = core_mod },
        .{ .name = "voice", .mod = voice_mod },
        .{ .name = "devices", .mod = devices_mod },
        .{ .name = "daemon", .mod = daemon_mod },
        .{ .name = "http", .mod = http_mod },
        .{ .name = "tui", .mod = tui_mod },
        .{ .name = "cli", .mod = cli_mod },
        .{ .name = "tau-assistant-lib", .mod = assistant_lib_mod },
        .{ .name = "tau-assistant-cli", .mod = assistant_mod },
        .{ .name = "tau-imagine", .mod = imagine_mod },
        .{ .name = "tau-lang", .mod = lang_mod },
        .{ .name = "tau-desktop", .mod = desktop_mod },
        .{ .name = "bench-talk", .mod = bench_mod },
    };
    for (test_modules) |tm| {
        const t = b.addTest(.{ .name = tm.name, .root_module = tm.mod });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // ---- Cross-platform compile check & QA steps ------------------------------
    const check_targets_step = b.step(
        "check-targets",
        "Verify compilation for x86_64-linux-none (static) and aarch64-macos (tau + suite apps)",
    );
    const target_queries = [_]struct { suffix: []const u8, query: std.Target.Query, macos: bool }{
        .{ .suffix = "linux", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none }, .macos = false },
        .{ .suffix = "macos", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .macos = true },
    };
    for (target_queries) |tq| {
        const rt = b.resolveTargetQuery(tq.query);
        const p_mod = b.createModule(.{ .root_source_file = b.path("src/protocol/root.zig"), .target = rt, .optimize = optimize });
        const s_mod = b.createModule(.{ .root_source_file = b.path("src/store/root.zig"), .target = rt, .optimize = optimize, .imports = &.{.{ .name = "protocol", .module = p_mod }} });
        const l_mod = b.createModule(.{ .root_source_file = b.path("src/llm/root.zig"), .target = rt, .optimize = optimize, .imports = &.{.{ .name = "protocol", .module = p_mod }} });
        const tl_mod = b.createModule(.{ .root_source_file = b.path("src/tools/root.zig"), .target = rt, .optimize = optimize, .imports = &.{.{ .name = "protocol", .module = p_mod }} });
        const m_mod = b.createModule(.{
            .root_source_file = b.path("src/mcp/root.zig"),
            .target = rt,
            .optimize = optimize,
            .imports = &.{.{ .name = "protocol", .module = p_mod }},
        });
        const lisp_rt_mod = b.createModule(.{ .root_source_file = b.path("src/lisp/root.zig"), .target = rt, .optimize = optimize });
        const chk_lisp = b.addObject(.{ .name = b.fmt("tau-lisp-{s}", .{tq.suffix}), .root_module = lisp_rt_mod });
        check_targets_step.dependOn(&chk_lisp.step);
        const voidfs_rt_mod = b.createModule(.{
            .root_source_file = b.path("src/voidfs/root.zig"),
            .target = rt,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = p_mod },
                .{ .name = "lisp", .module = lisp_rt_mod },
            },
        });
        const chk_voidfs = b.addObject(.{ .name = b.fmt("tau-voidfs-{s}", .{tq.suffix}), .root_module = voidfs_rt_mod });
        check_targets_step.dependOn(&chk_voidfs.step);
        const c_mod = b.createModule(.{
            .root_source_file = b.path("src/core/root.zig"),
            .target = rt,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = p_mod },
                .{ .name = "store", .module = s_mod },
                .{ .name = "llm", .module = l_mod },
                .{ .name = "tools", .module = tl_mod },
                .{ .name = "mcp", .module = m_mod },
                .{ .name = "lisp", .module = lisp_rt_mod },
                .{ .name = "voidfs", .module = voidfs_rt_mod },
            },
        });
        const v_mod = b.createModule(.{ .root_source_file = b.path("src/voice/root.zig"), .target = rt, .optimize = optimize, .imports = &.{.{ .name = "protocol", .module = p_mod }} });
        const d_mod = b.createModule(.{
            .root_source_file = b.path("src/daemon/root.zig"),
            .target = rt,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = p_mod },
                .{ .name = "store", .module = s_mod },
                .{ .name = "llm", .module = l_mod },
                .{ .name = "tools", .module = tl_mod },
                .{ .name = "core", .module = c_mod },
                .{ .name = "voice", .module = v_mod },
            },
        });
        const h_mod = b.createModule(.{ .root_source_file = b.path("src/cli/http.zig"), .target = rt, .optimize = optimize, .imports = &.{.{ .name = "protocol", .module = p_mod }} });
        const dev_mod = b.createModule(.{ .root_source_file = b.path("src/devices/root.zig"), .target = rt, .optimize = optimize, .imports = &.{.{ .name = "voice", .module = v_mod }} });
        const tu_mod = b.createModule(.{ .root_source_file = b.path("src/tui/root.zig"), .target = rt, .optimize = optimize, .imports = &.{.{ .name = "protocol", .module = p_mod }} });
        const cl_mod = b.createModule(.{
            .root_source_file = b.path("src/cli/root.zig"),
            .target = rt,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = p_mod },
                .{ .name = "daemon", .module = d_mod },
                .{ .name = "http", .module = h_mod },
                .{ .name = "tui", .module = tu_mod },
                .{ .name = "voice", .module = v_mod },
                .{ .name = "devices", .module = dev_mod },
            },
        });
        const chk_tau = b.addExecutable(.{
            .name = b.fmt("tau-{s}", .{tq.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = rt,
                .optimize = optimize,
                .link_libc = if (tq.macos) true else null,
                .imports = &.{
                    .{ .name = "protocol", .module = p_mod },
                    .{ .name = "cli", .module = cl_mod },
                    .{ .name = "tui", .module = tu_mod },
                    .{ .name = "daemon", .module = d_mod },
                },
            }),
            .linkage = if (tq.macos) .dynamic else .static,
        });
        check_targets_step.dependOn(&chk_tau.step);

        const chk_assistant = b.addExecutable(.{
            .name = b.fmt("tau-assistant-{s}", .{tq.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("apps/tau-assistant/src/main.zig"),
                .target = rt,
                .optimize = optimize,
                .link_libc = if (tq.macos) true else null,
                .imports = &.{
                    .{ .name = "protocol", .module = p_mod },
                    .{ .name = "http", .module = h_mod },
                    .{ .name = "tui", .module = tu_mod },
                    .{ .name = "voice", .module = v_mod },
                    .{ .name = "devices", .module = dev_mod },
                },
            }),
            .linkage = if (tq.macos) .dynamic else .static,
        });
        check_targets_step.dependOn(&chk_assistant.step);

        const chk_imagine = b.addExecutable(.{
            .name = b.fmt("tau-imagine-{s}", .{tq.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("apps/tau-imagine/src/main.zig"),
                .target = rt,
                .optimize = optimize,
                .link_libc = if (tq.macos) true else null,
                .imports = &.{
                    .{ .name = "protocol", .module = p_mod },
                    .{ .name = "http", .module = h_mod },
                },
            }),
            .linkage = if (tq.macos) .dynamic else .static,
        });
        check_targets_step.dependOn(&chk_imagine.step);

        const chk_lang = b.addExecutable(.{
            .name = b.fmt("tau-lang-{s}", .{tq.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("apps/tau-lang/src/main.zig"),
                .target = rt,
                .optimize = optimize,
                .link_libc = if (tq.macos) true else null,
                .imports = &.{
                    .{ .name = "protocol", .module = p_mod },
                    .{ .name = "lisp", .module = lisp_rt_mod },
                    .{ .name = "voidfs", .module = voidfs_rt_mod },
                    .{ .name = "tui", .module = tu_mod },
                },
            }),
            .linkage = if (tq.macos) .dynamic else .static,
        });
        check_targets_step.dependOn(&chk_lang.step);

        const chk_desktop = b.addExecutable(.{
            .name = b.fmt("tau-desktop-{s}", .{tq.suffix}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("apps/tau-desktop/src/main.zig"),
                .target = rt,
                .optimize = optimize,
                .link_libc = if (tq.macos) true else null,
                .imports = &.{
                    .{ .name = "protocol", .module = p_mod },
                    .{ .name = "http", .module = h_mod },
                },
            }),
            .linkage = if (tq.macos) .dynamic else .static,
        });
        check_targets_step.dependOn(&chk_desktop.step);
    }

    const qa_fast = b.addSystemCommand(&.{ "python3", "tools/qa.py", "--fast" });
    qa_fast.has_side_effects = true;
    qa_fast.addPassthruArgs();
    b.step("qa", "Run fast QA suite (lint, tests, Linux+macOS cross-compile, file-size budget)").dependOn(&qa_fast.step);

    const qa_full = b.addSystemCommand(&.{ "python3", "tools/qa.py", "--full" });
    qa_full.has_side_effects = true;
    qa_full.addPassthruArgs();
    b.step("qa-full", "Run full QA suite (fast checks + ReleaseSafe static builds)").dependOn(&qa_full.step);

    // ---- Formatting and lint --------------------------------------------------
    const fmt_step = b.step("fmt", "Format sources in place");
    fmt_step.dependOn(&b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("build"), b.path("src"), b.path("apps") },
    }).step);

    const lint_step = b.step("lint", "Lint sources (zlinter)");
    lint_step.dependOn(lint: {
        var lint = zlinter.builder(b, .{});
        lint.addPaths(.{ .exclude_dirs = &.{b.path(".worktrees")} });
        lint.addRule(.{ .builtin = .require_fmt }, .{});
        lint.addRule(.{ .builtin = .build_zig_zon }, .{});
        lint.addRule(.{ .builtin = .field_naming }, .{
            .struct_field_min_len = .off,
            .enum_field_min_len = .off,
            .union_field_min_len = .off,
        });
        lint.addRule(.{ .builtin = .declaration_naming }, .{
            .decl_name_min_len = .off,
        });
        lint.addRule(.{ .builtin = .function_naming }, .{});
        lint.addRule(.{ .builtin = .file_naming }, .{});
        lint.addRule(.{ .builtin = .no_unused }, .{});
        lint.addRule(.{ .builtin = .no_deprecated }, .{});
        lint.addRule(.{ .builtin = .no_swallow_error }, .{});
        lint.addRule(.{ .builtin = .no_orelse_unreachable }, .{});
        lint.addRule(.{ .builtin = .no_empty_block }, .{});
        lint.addRule(.{ .builtin = .no_comment_out_code }, .{});
        lint.addRule(.{ .builtin = .require_exhaustive_enum_switch }, .{});
        lint.addRule(.{ .builtin = .no_inferred_error_unions }, .{});
        lint.addRule(.{ .builtin = .require_doc_comment }, .{});
        lint.addRule(.{ .builtin = .no_hidden_allocations }, .{ .severity = .@"error" });
        lint.addRule(.{ .builtin = .require_errdefer_dealloc }, .{ .severity = .@"error" });
        lint.addRule(.{ .builtin = .no_panic }, .{
            .severity = .@"error",
            .exclude_panic_with_content = &.{"OOM"},
        });
        lint.addRule(.{ .builtin = .no_literal_only_bool_expression }, .{ .severity = .@"error" });
        lint.addRule(.{ .builtin = .no_redundant_comptime }, .{ .severity = .@"error" });
        lint.addRule(.{ .builtin = .no_global_vars }, .{ .severity = .@"error" });
        lint.addCustomRule("no_debug_print", b.path("build/lint_rules/no_debug_print.zig"), .{});
        lint.addCustomRule("no_sse_json_value", b.path("build/lint_rules/no_sse_json_value.zig"), .{});
        break :lint lint.build();
    });
}
