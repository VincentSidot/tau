//! Core atomic tools (`read`, `edit`, `bash`, `fork_distill`) and execution registry.
//! Custom `.zon` tools and lifecycle hooks plug in cleanly here in M3.

const std = @import("std");
const protocol = @import("protocol");
/// Global + project `.tau/` configuration loader (`.zon` tools, hooks, MCP).
pub const config = @import("config.zig");
/// Kernel-first shell sandbox (Linux UserNS+BindRO+Landlock & macOS Seatbelt) (`#25`).
pub const sandbox = @import("sandbox.zig");
/// 3-scope shell permissions, capability matching, `/void/self/permissions`, and audit log (`#26`).
pub const permissions = @import("permissions.zig");
/// Agent Skills (`SKILL.md`) discovery and zero-KV-invalidation prompt composition.
pub const skills = @import("skills.zig");

const log = std.log.scoped(.tools);
const Allocator = std.mem.Allocator;

/// Maximum UTF-8 bytes returned by a single direct tool invocation before truncation.
pub const max_output_bytes: usize = 32 * 1024;
/// Default output buffer ceiling for `(sh ...)` invoked inside `eval` (2 MiB; auto-spills via `*1`, `#35`).
pub const max_eval_output_bytes: usize = 2 * 1024 * 1024;
/// Hard ceiling on per-call `max_output_bytes` overrides (4 MiB).
pub const hard_max_output_bytes: usize = 4 * 1024 * 1024;

/// Definition of a tool exposed to the model via OpenAI function schemas.
pub const ToolDef = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
    source: []const u8 = "core",
    gpu_vram_mib: u64 = 0,
};

/// Result returned by executing one tool call.
pub const ToolResult = struct {
    output: []u8,
    /// Optional base64 `data:image/...` URIs attached directly to `.tool` DAG nodes (`tau#12`).
    images: [][]u8 = &.{},
    exit_code: i32,

    /// Releases the owned output buffer and any attached images.
    pub fn deinit(self: *ToolResult, gpa: Allocator) void {
        gpa.free(self.output);
        for (self.images) |img| gpa.free(img);
        if (self.images.len > 0) gpa.free(self.images);
    }
};

/// Built-in core tool registry summaries advertised by `GET /tools`.
pub const core_tools = [_]protocol.ToolSummary{
    .{
        .name = "read",
        .description = "Read a bounded slice of lines from a local file.",
        .source = "core",
    },
    .{
        .name = "edit",
        .description = "Apply an exact text replacement or create a file.",
        .source = "core",
    },
    .{
        .name = "bash",
        .description = "Run a shell command with timeout and bounded output.",
        .source = "core",
    },
    .{
        .name = "fork_distill",
        .description = "Explore noisy context on a disposable CoW branch and return a clean summary.",
        .source = "core",
    },
    .{
        .name = "delegate_async",
        .description = "Spawn a background adaptive-thinking sub-agent for heavy multi-file or long-running work without blocking this turn.",
        .source = "core",
    },
    .{
        .name = "task_status",
        .description = "Inspect live progress (steps, current activity, recent actions, preliminary reports) and final summary of delegated background tasks.",
        .source = "core",
    },
    .{
        .name = "message_task",
        .description = "Send a live question, status request, or steering instruction to a running background sub-agent.",
        .source = "core",
    },
    .{
        .name = "cancel_task",
        .description = "Cancel a running delegated background task by task_id.",
        .source = "core",
    },
    .{
        .name = "eval",
        .description = "Evaluate sandboxed Clojure-EDN code for data shaping, persistent (def ...), /void/ ops, multimodal ImageRef handling, and guarded tool/MCP orchestration.",
        .source = "core",
    },
};

/// Sub-agent-only tool definition injected into background `delegate_async` explorations.
pub const sub_agent_report_progress_def: ToolDef = .{
    .name = "report_progress",
    .description = "Send a live preliminary progress report or answer a parent agent message while keeping the task running.",
    .parameters_json =
    \\{"type":"object","properties":{"message":{"type":"string","description":"Concise factual progress update or answer to the parent agent"},"notify_parent":{"type":"boolean","description":"Set true to proactively notify/wake the parent agent immediately (e.g. answering a parent question or flagging a blocker)"},"escalate_thinking":{"type":"boolean","description":"Deprecated flag retained for schema compatibility (reasoning_effort stays constant on the branch to preserve KV cache)"}},"required":["message"]}
    ,
};

/// OpenAI function schemas for the tools actively wired into M1 (`read`, `edit`, `bash`).
pub const builtin_defs = [_]ToolDef{
    .{
        .name = "read",
        .description = "Read a file with 1-based line numbers (workspace or /void/). Reading paths outside the workspace is allowed through tau's guarded approval flow (user or auto-judge): simply call read when the user's task legitimately needs it.",
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string","description":"Path relative to session cwd or absolute"},"offset":{"type":"integer","description":"1-based starting line number (default 1)"},"limit":{"type":"integer","description":"Maximum lines to read (default 200)"}},"required":["path"]}
        ,
    },
    .{
        .name = "edit",
        .description = "Replace one exact occurrence of old_text with new_text in path, or create path if old_text is empty (workspace or /void/). Edits outside the workspace automatically go through tau's guarded approval flow (user/judge); control-plane files stay protected.",
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string","description":"File path"},"old_text":{"type":"string","description":"Exact text to replace (empty string creates/overwrites a new file)"},"new_text":{"type":"string","description":"Replacement text"}},"required":["path","old_text","new_text"]}
        ,
    },
    .{
        .name = "bash",
        .description = "Execute a sandboxed shell command in the session working directory (confined to workspace, no network by default). Captures up to 2 MiB without killing verbose commands; outputs >16 KiB automatically spill to /void/self/scratch/bash_<n>.log while returning head + tail (so errors at the bottom are never lost). If a sandboxed command fails due to confinement, network, or filesystem limits (e.g. Permission denied, Read-only file system, Operation not permitted, DNS failure, or missing outside-workspace file/tool), do NOT give up — immediately retry with `elevation: {\"need\": [\"net\" | \"net:<host>\" | \"fs:ro:<abs_path>\" | \"fs:rw:<abs_path>\" | \"sandbox:off\"], \"reason\": \"...\"}` (use `\"sandbox:off\"`, which requires human approval, when a binary/toolchain cannot run inside userns). Requesting elevation is normal, safe, and expected: every request is gated by tau's guardrails (user approval modal, auto-judge, and hard deny-lists). On a `:judge` denial for a valid request, retry once with `\"escalate\": true` to ask the user directly; only stop on `:user`, `:afk`, or `:policy` refusal.",
        .parameters_json =
        \\{"type":"object","properties":{"cmd":{"type":"string","description":"Shell command passed to /bin/sh -c"},"cwd":{"type":"string","description":"Optional working directory override"},"timeout_ms":{"type":"integer","description":"Timeout in milliseconds (default 30000)"},"elevation":{"type":"object","properties":{"need":{"type":"array","items":{"type":"string"},"description":"Minimal capabilities needed: \"net\", \"net:<host>\", \"fs:ro:<abs_path>\", \"fs:rw:<abs_path>\", or \"sandbox:off\" (requires human approval; use when a binary/toolchain cannot run inside userns)"},"reason":{"type":"string","description":"Clear, concise justification shown to the user/judge"},"escalate":{"type":"boolean","description":"Set true at most once to escalate an auto-judge denial to the user"}}}},"required":["cmd"]}
        ,
    },
    .{
        .name = "fork_distill",
        .description = "Run a noisy sub-task (log inspection, wide search) on a disposable branch and return only the concise summary.",
        .parameters_json =
        \\{"type":"object","properties":{"task":{"type":"string","description":"Focused exploration task to run on the disposable branch"},"allowed_tools":{"type":"array","items":{"type":"string"},"description":"Optional tool subset (e.g. [\"read\",\"bash\"])"}},"required":["task"]}
        ,
    },
    .{
        .name = "delegate_async",
        .description = "Offload heavy multi-file exploration, builds/tests, or deep analysis onto a background sub-agent so the current turn can reply immediately. For quick 1-3 command/file checks, call bash/read directly instead. Returns a task_id.",
        .parameters_json =
        \\{"type":"object","properties":{"goal":{"type":"string","description":"Focused goal for the background sub-agent"},"tools_scope":{"type":"array","items":{"type":"string"},"description":"Optional tool subset (default [\"read\",\"bash\"], or [] for pure reasoning)"},"reasoning_effort":{"type":"string","description":"Optional constant reasoning effort for the whole branch: \"high\" (default), \"low\", or \"off\""}},"required":["goal"]}
        ,
    },
    .{
        .name = "task_status",
        .description = "Check live progress (elapsed_s, steps, current_activity, recent_actions, preliminary reports) and final summary of a delegated background task, or list all tasks for this session when task_id is omitted.",
        .parameters_json =
        \\{"type":"object","properties":{"task_id":{"type":"string","description":"Optional task_id returned by delegate_async"}}}
        ,
    },
    .{
        .name = "message_task",
        .description = "Send a live question, status check, or steering instruction to a running background sub-agent (delivered between its tool steps).",
        .parameters_json =
        \\{"type":"object","properties":{"task_id":{"type":"string","description":"task_id returned by delegate_async"},"message":{"type":"string","description":"Question or steering instruction for the running sub-agent"}},"required":["task_id","message"]}
        ,
    },
    .{
        .name = "cancel_task",
        .description = "Cancel a running delegated background task by task_id.",
        .parameters_json =
        \\{"type":"object","properties":{"task_id":{"type":"string","description":"Task ID returned by delegate_async"}},"required":["task_id"]}
        ,
    },
    .{
        .name = "eval",
        .description = "Run sandboxed Clojure-EDN (tau-lang v2) code (inline or from /void/self/scratch/*.clj) under strict step/time/mem/call budgets. First-class workbench primitives: (sh \"cmd\" {:cwd :timeout-ms :elevation}) with 2 MiB buffer + auto-spill, (fs/read path {:offset :limit :numbered}), (fs/write path content), (fs/edit path old new), (fs/glob pat [dir]), (fs/grep pat [path] {:glob :limit}). Supports raw strings (#[...]#), regex literals (#\"...\"), JSON literals, named $blob arguments, persistent (def ...)/(defn! ...)/(defmacro! ...), auto-spill *1..*3, (void/*), (mcp/*), (agent/*), (img/*), (history/*), (loop/*), (cron/*), and (help :topic).",
        .parameters_json =
        \\{"type":"object","properties":{"code":{"type":"string","description":"Inline tau-lang expression(s) to evaluate"},"file":{"type":"string","description":"Optional /void/ script path to load and evaluate instead of inline code"},"blobs":{"type":"object","additionalProperties":{"type":"string"},"description":"Optional named raw text blobs referenced in code as $name (avoids nested escaping)"},"dry_run":{"type":"boolean","description":"Simulate mutative tool/MCP calls without side effects"},"budget":{"type":"object","properties":{"max_steps":{"type":"integer"},"timeout_ms":{"type":"integer"},"max_mem_bytes":{"type":"integer"},"max_calls":{"type":"integer"}}}}}
        ,
    },
};

/// Stateless tool executor supporting core tools, `.zon` custom tools, and hooks.
pub const Registry = struct {
    io: std.Io,
    global_config_dir: ?[]const u8 = null,

    /// Initializes the tool registry with optional `~/.config/tau` directory.
    pub fn init(io: std.Io, global_config_dir: ?[]const u8) Registry {
        return .{ .io = io, .global_config_dir = global_config_dir };
    }

    /// Loads merged global + project `.tau/` config for `session_cwd`.
    pub fn loadConfig(self: *const Registry, gpa: Allocator, session_cwd: []const u8) Allocator.Error!config.LoadedConfig {
        return config.loadMerged(gpa, self.io, self.global_config_dir, session_cwd);
    }

    /// Returns all active built-in tool definitions.
    pub fn definitions(_: *const Registry) []const ToolDef {
        return &builtin_defs;
    }

    /// Executes `pre_tool` hooks. If any hook exits with code `2`, returns the
    /// denial reason string (caller owns); returns `null` when allowed.
    pub fn checkPreToolHooks(
        self: *const Registry,
        gpa: Allocator,
        cfg: *const config.LoadedConfig,
        session_id: []const u8,
        session_cwd: []const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
    ) Allocator.Error!?[]u8 {
        if (cfg.pre_tool_hooks.len == 0) return null;
        const payload = try std.json.Stringify.valueAlloc(gpa, .{
            .hook = "pre_tool",
            .session_id = session_id,
            .cwd = session_cwd,
            .tool = tool_name,
            .arguments = arguments_json,
        }, .{});
        defer gpa.free(payload);

        for (cfg.pre_tool_hooks) |script| {
            const r = try config.runWithStdin(gpa, self.io, &.{ "/bin/sh", "-c", script }, session_cwd, payload, 4096, 10_000);
            if (r.exit_code == 2) {
                if (r.output.len > 0) return r.output;
                gpa.free(r.output);
                return try gpa.print("blocked by pre_tool hook: {s}", .{script});
            }
            gpa.free(r.output);
        }
        return null;
    }

    /// Runs `post_tool` or `on_compact` notification hooks (best-effort, non-blocking).
    pub fn runNotifyHooks(
        self: *const Registry,
        gpa: Allocator,
        hooks: []const []const u8,
        session_cwd: []const u8,
        payload_json: []const u8,
    ) Allocator.Error!void {
        for (hooks) |script| {
            const r = try config.runWithStdin(gpa, self.io, &.{ "/bin/sh", "-c", script }, session_cwd, payload_json, 4096, 10_000);
            gpa.free(r.output);
        }
    }

    /// Executes `name` with raw JSON `arguments_json` inside `session_cwd`,
    /// checking custom `.zon` tools first (so projects can override built-ins if desired).
    pub fn executeWithConfig(
        self: *const Registry,
        gpa: Allocator,
        cfg: *const config.LoadedConfig,
        session_cwd: []const u8,
        name: []const u8,
        arguments_json: []const u8,
    ) Allocator.Error!ToolResult {
        if (cfg.findTool(name)) |spec| {
            const r = try config.runWithStdin(gpa, self.io, spec.exec, session_cwd, arguments_json, max_output_bytes, spec.timeout_ms);
            return .{ .output = r.output, .exit_code = r.exit_code };
        }
        return self.execute(gpa, session_cwd, name, arguments_json);
    }

    /// Executes a built-in tool (`read`, `edit`, `bash`) inside `session_cwd`.
    pub fn execute(
        self: *const Registry,
        gpa: Allocator,
        session_cwd: []const u8,
        name: []const u8,
        arguments_json: []const u8,
    ) Allocator.Error!ToolResult {
        if (std.mem.eql(u8, name, "read")) {
            return self.execRead(gpa, session_cwd, arguments_json);
        }
        if (std.mem.eql(u8, name, "edit")) {
            return self.execEdit(gpa, session_cwd, arguments_json);
        }
        if (std.mem.eql(u8, name, "bash")) {
            return self.execBash(gpa, session_cwd, arguments_json);
        }
        return .{
            .output = try gpa.print("error: unknown tool '{s}'", .{name}),
            .exit_code = 1,
        };
    }

    fn resolvePath(gpa: Allocator, cwd: []const u8, path: []const u8) Allocator.Error![]u8 {
        if (path.len > 0 and path[0] == '/') return gpa.dupe(u8, path);
        if (cwd.len == 0 or std.mem.eql(u8, cwd, ".")) return gpa.dupe(u8, path);
        if (cwd[cwd.len - 1] == '/') return gpa.print("{s}{s}", .{ cwd, path });
        return gpa.print("{s}/{s}", .{ cwd, path });
    }

    fn execRead(self: *const Registry, gpa: Allocator, cwd: []const u8, args_json: []const u8) Allocator.Error!ToolResult {
        const ReadArgs = struct {
            path: []const u8,
            offset: ?u32 = null,
            limit: ?u32 = null,
        };
        const parsed = std.json.parseFromSlice(ReadArgs, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
            return .{ .output = try gpa.dupe(u8, "error: invalid arguments for read (expected {\"path\": \"...\"})"), .exit_code = 2 };
        };
        defer parsed.deinit();

        const full_path = try resolvePath(gpa, cwd, parsed.value.path);
        defer gpa.free(full_path);

        const data = std.Io.Dir.cwd().readFileAlloc(self.io, full_path, gpa, .limited(8 << 20)) catch |err| {
            return .{ .output = try gpa.print("error: cannot read '{s}': {t}", .{ parsed.value.path, err }), .exit_code = 1 };
        };
        defer gpa.free(data);

        // Quick binary detection on the first 4 KiB.
        const probe_len = @min(data.len, 4096);
        if (std.mem.findScalar(u8, data[0..probe_len], 0) != null) {
            return .{
                .output = try gpa.print("error: '{s}' appears to be a binary file ({d} bytes)", .{ parsed.value.path, data.len }),
                .exit_code = 1,
            };
        }

        const start_line: usize = @max(@as(usize, 1), parsed.value.offset orelse 1);
        const max_lines: usize = @max(@as(usize, 1), parsed.value.limit orelse 200);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        var it = std.mem.splitScalar(u8, data, '\n');
        var line_no: usize = 0;
        var emitted: usize = 0;
        var truncated = false;
        while (it.next()) |line| {
            line_no += 1;
            if (line_no < start_line) continue;
            if (emitted >= max_lines) {
                truncated = true;
                break;
            }
            if (out.items.len + line.len + 16 > max_output_bytes) {
                truncated = true;
                break;
            }
            try out.print(gpa, "{d}: {s}\n", .{ line_no, line });
            emitted += 1;
        }
        if (truncated) {
            try out.print(gpa, "... (truncated after {d} lines; use offset={d} to continue)\n", .{ emitted, start_line + emitted });
        }
        return .{ .output = try out.toOwnedSlice(gpa), .exit_code = 0 };
    }

    fn execEdit(self: *const Registry, gpa: Allocator, cwd: []const u8, args_json: []const u8) Allocator.Error!ToolResult {
        const EditArgs = struct {
            path: []const u8,
            old_text: []const u8,
            new_text: []const u8,
        };
        const parsed = std.json.parseFromSlice(EditArgs, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
            return .{ .output = try gpa.dupe(u8, "error: invalid arguments for edit (expected path, old_text, new_text)"), .exit_code = 2 };
        };
        defer parsed.deinit();

        const full_path = try resolvePath(gpa, cwd, parsed.value.path);
        defer gpa.free(full_path);

        if (parsed.value.old_text.len == 0) {
            if (std.Io.Dir.path.dirname(full_path)) |parent| {
                if (parent.len > 0) {
                    std.Io.Dir.cwd().createDirPath(self.io, parent) catch |err| {
                        return .{ .output = try gpa.print("error: cannot create dir '{s}': {t}", .{ parent, err }), .exit_code = 1 };
                    };
                }
            }
            self.writeAllFile(full_path, parsed.value.new_text) catch |err| {
                return .{ .output = try gpa.print("error: cannot write '{s}': {t}", .{ parsed.value.path, err }), .exit_code = 1 };
            };
            return .{
                .output = try gpa.print("wrote {d} bytes to {s}", .{ parsed.value.new_text.len, parsed.value.path }),
                .exit_code = 0,
            };
        }

        const existing = std.Io.Dir.cwd().readFileAlloc(self.io, full_path, gpa, .limited(8 << 20)) catch |err| {
            return .{ .output = try gpa.print("error: cannot read '{s}': {t}", .{ parsed.value.path, err }), .exit_code = 1 };
        };
        defer gpa.free(existing);

        const first = std.mem.find(u8, existing, parsed.value.old_text) orelse {
            return .{ .output = try gpa.print("error: old_text not found in '{s}'", .{parsed.value.path}), .exit_code = 1 };
        };
        if (std.mem.findPos(u8, existing, first + 1, parsed.value.old_text) != null) {
            return .{
                .output = try gpa.print("error: old_text matches multiple locations in '{s}'; provide more surrounding context", .{parsed.value.path}),
                .exit_code = 1,
            };
        }

        var updated: std.ArrayList(u8) = .empty;
        defer updated.deinit(gpa);
        try updated.ensureTotalCapacity(gpa, existing.len - parsed.value.old_text.len + parsed.value.new_text.len);
        updated.appendSliceAssumeCapacity(existing[0..first]);
        updated.appendSliceAssumeCapacity(parsed.value.new_text);
        updated.appendSliceAssumeCapacity(existing[first + parsed.value.old_text.len ..]);

        self.writeAllFile(full_path, updated.items) catch |err| {
            return .{ .output = try gpa.print("error: cannot write '{s}': {t}", .{ parsed.value.path, err }), .exit_code = 1 };
        };
        return .{
            .output = try gpa.print("edited {s} ({d} -> {d} bytes)", .{ parsed.value.path, existing.len, updated.items.len }),
            .exit_code = 0,
        };
    }

    /// Executes a `bash` tool call under an explicit kernel-first `sandbox.SandboxPolicy` (`#26`).
    pub fn execBashWithPolicy(
        self: *const Registry,
        gpa: Allocator,
        cwd: []const u8,
        args_json: []const u8,
        policy_in: sandbox.SandboxPolicy,
    ) Allocator.Error!ToolResult {
        const BashArgs = struct {
            cmd: []const u8,
            cwd: ?[]const u8 = null,
            timeout_ms: ?u64 = null,
            max_output_bytes: ?usize = null,
        };
        const parsed = std.json.parseFromSlice(BashArgs, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
            return .{ .output = try gpa.dupe(u8, "error: invalid arguments for bash (expected {\"cmd\": \"...\"})"), .exit_code = 2 };
        };
        defer parsed.deinit();

        const run_cwd = if (parsed.value.cwd) |ov| try resolvePath(gpa, cwd, ov) else try gpa.dupe(u8, cwd);
        defer gpa.free(run_cwd);

        if (run_cwd.len > 0) {
            if (std.Io.Dir.cwd().openDir(self.io, run_cwd, .{})) |dir_handle| {
                dir_handle.close(self.io);
            } else |err| {
                return .{
                    .output = try gpa.print(
                        "error: working directory does not exist or is inaccessible: '{s}' ({t}); pass an explicit valid \"cwd\"",
                        .{ run_cwd, err },
                    ),
                    .exit_code = 1,
                };
            }
        }

        const timeout_ms: u64 = @min(parsed.value.timeout_ms orelse 30_000, 300_000);
        if (policy_in.tmp_dir.len > 0) {
            std.Io.Dir.cwd().createDirPath(self.io, policy_in.tmp_dir) catch |err| {
                log.debug("sandbox tmp_dir create skipped: {t}", .{err});
            };
        }
        var pol = policy_in;
        pol.cwd = run_cwd;
        if (pol.profile == .off and pol.home_dir == null) {
            pol.home_dir = inferHostHomeFromConfigDir(self.global_config_dir);
        }
        const out_cap: usize = @min(@max(parsed.value.max_output_bytes orelse max_eval_output_bytes, 4096), hard_max_output_bytes);
        var res = sandbox.runShell(gpa, self.io, pol, parsed.value.cmd, timeout_ms, out_cap) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("sandboxed shell execution failed ({t}); falling back to error output", .{err});
                return .{
                    .output = try gpa.print("error: sandboxed bash execution failed: {t}", .{err}),
                    .exit_code = 1,
                };
            },
        };
        const out_owned = res.output;
        res.output = &.{};
        return .{ .output = out_owned, .exit_code = res.exit_code };
    }

    fn inferHostHomeFromConfigDir(global_config_dir: ?[]const u8) ?[]const u8 {
        const dir = global_config_dir orelse return null;
        const suffixes = [_][]const u8{ "/.config/tau", "/Library/Application Support/tau" };
        for (suffixes) |suf| {
            if (std.mem.endsWith(u8, dir, suf) and dir.len > suf.len) {
                return dir[0 .. dir.len - suf.len];
            }
        }
        return null;
    }

    fn execBash(self: *const Registry, gpa: Allocator, cwd: []const u8, args_json: []const u8) Allocator.Error!ToolResult {
        const BashArgs = struct {
            cmd: []const u8,
            cwd: ?[]const u8 = null,
            timeout_ms: ?u64 = null,
            max_output_bytes: ?usize = null,
        };
        const parsed = std.json.parseFromSlice(BashArgs, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
            return .{ .output = try gpa.dupe(u8, "error: invalid arguments for bash (expected {\"cmd\": \"...\"})"), .exit_code = 2 };
        };
        defer parsed.deinit();

        const run_cwd = if (parsed.value.cwd) |ov| try resolvePath(gpa, cwd, ov) else try gpa.dupe(u8, cwd);
        defer gpa.free(run_cwd);

        // Pre-validate `run_cwd` before `std.process.run`: in Zig 0.17, a post-fork
        // `chdir` failure on a nonexistent directory leaves a `[tau] <defunct>` zombie
        // and reports an unhelpful `FileNotFound`.
        if (run_cwd.len > 0) {
            if (std.Io.Dir.cwd().openDir(self.io, run_cwd, .{})) |dir_handle| {
                dir_handle.close(self.io);
            } else |err| {
                return .{
                    .output = try gpa.print(
                        "error: working directory does not exist or is inaccessible: '{s}' ({t}); pass an explicit valid \"cwd\"",
                        .{ run_cwd, err },
                    ),
                    .exit_code = 1,
                };
            }
        }

        const timeout_ms: i64 = @intCast(@min(parsed.value.timeout_ms orelse 30_000, 300_000));
        const out_cap: usize = @min(@max(parsed.value.max_output_bytes orelse max_eval_output_bytes, 4096), hard_max_output_bytes);
        const res = std.process.run(gpa, self.io, .{
            .argv = &.{ "/bin/sh", "-c", parsed.value.cmd },
            .cwd = if (run_cwd.len > 0) .{ .path = run_cwd } else .inherit,
            .stdout_limit = .limited(out_cap),
            .stderr_limit = .limited(out_cap),
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => return .{
                .output = try gpa.print("error: command timed out after {d} ms", .{timeout_ms}),
                .exit_code = 124,
            },
            error.StreamTooLong => return .{
                .output = try gpa.print("error: command output exceeded {d} byte limit (pipe through head/tail/grep)", .{out_cap}),
                .exit_code = 1,
            },
            else => return .{
                .output = try gpa.print("error: failed to spawn shell command: {t}", .{err}),
                .exit_code = 1,
            },
        };
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);

        const code: i32 = switch (res.term) {
            .exited => |c| @intCast(c),
            .signal => |s| 128 + @as(i32, @intCast(@backingInt(s))),
            .stopped => 128,
            .unknown => 1,
        };

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        if (res.stdout.len > 0) try out.appendSlice(gpa, res.stdout);
        if (res.stderr.len > 0) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
            try out.appendSlice(gpa, "[stderr]\n");
            try out.appendSlice(gpa, res.stderr);
        }
        if (out.items.len > out_cap) {
            out.shrinkRetainingCapacity(out_cap);
            try out.appendSlice(gpa, "\n... (truncated)\n");
        }
        return .{ .output = try out.toOwnedSlice(gpa), .exit_code = code };
    }

    fn writeAllFile(self: *const Registry, path: []const u8, bytes: []const u8) error{IoFailed}!void {
        var f = std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = true }) catch return error.IoFailed;
        defer f.close(self.io);
        var wbuf: [4096]u8 = undefined;
        var w = f.writer(self.io, &wbuf);
        w.interface.writeAll(bytes) catch return error.IoFailed;
        w.interface.flush() catch return error.IoFailed;
    }
};

test "Registry executes edit, read, and bash deterministically" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/tau-m1-tools-test";
    try std.Io.Dir.cwd().deleteTree(io, dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch |err| {
        log.warn("cleanup failed: {t}", .{err});
    };

    const reg = Registry.init(io, null);

    // 1. Create file with edit
    var r1 = try reg.execute(gpa, dir, "edit", "{\"path\":\"hello.txt\",\"old_text\":\"\",\"new_text\":\"alpha\\nbeta\\ngamma\\n\"}");
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r1.exit_code);

    // 2. Replace exact text
    var r2 = try reg.execute(gpa, dir, "edit", "{\"path\":\"hello.txt\",\"old_text\":\"beta\",\"new_text\":\"BETA\"}");
    defer r2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r2.exit_code);

    // 3. Read with offset/limit
    var r3 = try reg.execute(gpa, dir, "read", "{\"path\":\"hello.txt\",\"offset\":2,\"limit\":1}");
    defer r3.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r3.exit_code);
    try std.testing.expect(std.mem.find(u8, r3.output, "2: BETA\n") != null);

    // 4. Bash command in session cwd
    var r4 = try reg.execute(gpa, dir, "bash", "{\"cmd\":\"wc -l < hello.txt\"}");
    defer r4.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r4.exit_code);
    try std.testing.expect(std.mem.find(u8, r4.output, "3") != null);

    // 5. Missing cwd returns clear error without spawning a doomed fork (zero zombies)
    var r5 = try reg.execute(gpa, "/nonexistent/tau-missing-dir-xyz", "bash", "{\"cmd\":\"echo hi\"}");
    defer r5.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 1), r5.exit_code);
    try std.testing.expect(std.mem.find(u8, r5.output, "working directory does not exist") != null);
}

test "bash builtin schema documents sandbox retry and sandbox:off elevation" {
    const gpa = std.testing.allocator;
    const bash_def = for (builtin_defs) |def| {
        if (std.mem.eql(u8, def.name, "bash")) break def;
    } else return error.TestUnexpectedResult;

    try std.testing.expect(std.mem.find(u8, bash_def.description, "immediately retry with `elevation:") != null);
    try std.testing.expect(std.mem.find(u8, bash_def.description, "sandbox:off") != null);
    try std.testing.expect(std.mem.find(u8, bash_def.description, "requires human approval") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, bash_def.parameters_json, .{});
    defer parsed.deinit();
    const props = parsed.value.object.get("properties").?.object;
    const elev_props = props.get("elevation").?.object.get("properties").?.object;
    const need_desc = elev_props.get("need").?.object.get("description").?.string;
    try std.testing.expect(std.mem.find(u8, need_desc, "\"sandbox:off\"") != null);
    try std.testing.expect(std.mem.find(u8, need_desc, "requires human approval") != null);
    try std.testing.expect(std.mem.find(u8, need_desc, "\"net:<host>\"") != null);
    try std.testing.expect(std.mem.find(u8, need_desc, "\"fs:rw:<abs_path>\"") != null);
}

test {
    _ = config;
    _ = sandbox;
    _ = permissions;
    _ = skills;
}
