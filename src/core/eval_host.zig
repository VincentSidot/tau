//! First-class host workbench primitives inside `eval` (`#35`):
//! - `(sh "cmd" {:cwd :timeout-ms :elevation})` — sandboxed shell with 2 MiB buffer
//!   (no 32 KiB kill) + automatic `/void/self/scratch/sh_<n>.log` spill for large outputs.
//! - `(fs/read path {:offset :limit :numbered})` — guarded raw file read (workspace or `/void/`).
//! - `(fs/write path content)` — guarded full file write / creation.
//! - `(fs/edit path old new)` — guarded surgical file edit (pairs cleanly with `$blob` & `#[...]#`).
//! - `(fs/glob pattern [dir])` — pure-Zig bounded workspace globbing (zero shell spawn).
//! - `(fs/grep pattern [path] {:glob :limit})` — pure-Zig linear-NFA regex search.

const std = @import("std");
const tools = @import("tools");
const lisp = @import("lisp");
const voidfs = @import("voidfs");
const eval_bridge = @import("eval_bridge.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const judge_mod = @import("judge.zig");
const file_guard_mod = @import("file_guard.zig");

const Allocator = std.mem.Allocator;
const Value = lisp.Value;
const EvalError = lisp.EvalError;
const EvalContext = eval_bridge.EvalContext;

/// Output byte threshold above which `bash` and `(sh ...)` auto-spill to `/void/self/scratch/`.
pub const sh_spill_threshold: usize = 16 * 1024;
const max_spill_file_bytes: usize = 512 * 1024;
const bash_head_bytes: usize = 2 * 1024;
const bash_tail_bytes: usize = 6 * 1024;
const max_glob_entries: usize = 500;
const max_grep_matches: usize = 200;
const max_grep_file_bytes: usize = 512 * 1024;
const max_fs_read_bytes: usize = 512 * 1024;
const max_walk_depth: usize = 10;

/// Returns true when `eval` is authorized to invoke underlying host tool `host_tool`
/// (`"bash"`, `"read"`, `"edit"`). Pure `eval-only` mode (`allowed_tools = ["eval"]`)
/// delegates workspace/sandbox enforcement to `judge` / `file_guard` / `pre_tool` hooks,
/// while narrower multi-tool scopes (e.g. `["eval", "read"]`) strictly enforce `allowed_tools`.
pub fn isEvalHostToolAllowed(
    tool_mode: ?[]const u8,
    allowed_tools: ?[]const []const u8,
    host_tool: []const u8,
) bool {
    if (tool_mode) |tm| {
        if (std.mem.eql(u8, tm, "none")) return false;
    }
    if (allowed_tools) |list| {
        if (list.len == 1 and std.mem.eql(u8, list[0], "eval")) return true;
        for (list) |item| {
            if (std.mem.eql(u8, item, host_tool)) return true;
        }
        return false;
    }
    return true;
}

/// Executes `(sh "cmd" [opts])` through the kernel sandbox, `pre_tool` hooks, and auto-spill.
pub fn handleSh(
    ctx: EvalContext,
    aa: Allocator,
    args: []const Value,
    dry_run: bool,
    sh_seq: *u32,
    prov_alloc: Allocator,
    prov_out: *voidfs.store.Provenance,
) EvalError!Value {
    if (args.len < 1 or args.len > 2 or args[0] != .string) {
        return makeErr(aa, "sh expects (sh \"cmd\") or (sh \"cmd\" {:cwd :timeout-ms :elevation})");
    }
    if (!isEvalHostToolAllowed(ctx.tool_mode, ctx.allowed_tools, "bash")) {
        return makeErr(aa, "permission denied: sh blocked by allowed_tools/tool_mode");
    }
    const cmd = args[0].string;
    var req_map: []const lisp.value.MapEntry = &.{};
    req_map = try lisp.value.mapAssoc(aa, req_map, "cmd", .{ .string = cmd });
    req_map = try lisp.value.mapAssoc(aa, req_map, "max_output_bytes", .{ .int = @intCast(tools.max_eval_output_bytes) });
    if (args.len == 2) {
        if (args[1] != .map) return makeErr(aa, "sh options must be a map {:cwd :timeout-ms :elevation}");
        if (lisp.value.mapGet(args[1].map, "cwd")) |v| {
            req_map = try lisp.value.mapAssoc(aa, req_map, "cwd", v);
        }
        if (lisp.value.mapGet(args[1].map, "timeout-ms") orelse lisp.value.mapGet(args[1].map, "timeout_ms")) |v| {
            req_map = try lisp.value.mapAssoc(aa, req_map, "timeout_ms", v);
        }
        if (lisp.value.mapGet(args[1].map, "elevation")) |v| {
            req_map = try lisp.value.mapAssoc(aa, req_map, "elevation", v);
        }
    }

    var json_buf: std.ArrayList(u8) = .empty;
    errdefer json_buf.deinit(aa);
    try lisp.value.toJson(aa, .{ .map = req_map }, &json_buf);

    if (dry_run) {
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "dry_run", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "cmd", .{ .string = cmd });
        return .{ .map = m };
    }

    if (try ctx.engine.tools_reg.checkPreToolHooks(ctx.gpa, ctx.cfg, ctx.session_id, ctx.session_cwd, "bash", json_buf.items)) |reason| {
        defer ctx.gpa.free(reason);
        return makeErr(aa, try aa.dupe(u8, reason));
    }

    var tr = if (ctx.cfg.findTool("bash") != null)
        try tool_dispatch.executeToolGuarded(ctx.engine, ctx.gpa, ctx.cfg, ctx.session_id, ctx.session_cwd, "bash", json_buf.items, ctx.client)
    else
        try judge_mod.executeSandboxedBash(ctx.engine, ctx.gpa, ctx.session_id, ctx.session_cwd, ctx.user_goal, json_buf.items, ctx.client, ctx.sink, ctx.cancel_flag, ctx.approval_policy);
    defer tr.deinit(ctx.gpa);

    if (tr.exit_code == 0) {
        ctx.vfs.notifyPostBash();
        const cdup = prov_alloc.dupe(u8, cmd) catch "";
        prov_out.* = .{ .bash = .{ .cmd = cdup } };
    }

    const split = splitCombinedOutput(tr.output);
    const out_dup = try aa.dupe(u8, tr.output);
    const stdout_dup = try aa.dupe(u8, split.stdout);
    const stderr_dup = try aa.dupe(u8, split.stderr);

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = tr.exit_code == 0 });
    m = try lisp.value.mapAssoc(aa, m, "exit", .{ .int = tr.exit_code });
    m = try lisp.value.mapAssoc(aa, m, "stdout", .{ .string = stdout_dup });
    m = try lisp.value.mapAssoc(aa, m, "stderr", .{ .string = stderr_dup });
    m = try lisp.value.mapAssoc(aa, m, "output", .{ .string = out_dup });
    m = try lisp.value.mapAssoc(aa, m, "bytes", .{ .int = @intCast(tr.output.len) });

    // Persist large raw shell logs into VoidFS scratch so the full tail stays inspectable.
    if (tr.output.len > sh_spill_threshold) {
        sh_seq.* += 1;
        const log_rel = try aa.print("/void/self/scratch/sh_{d}.log", .{sh_seq.*});
        const spill_slice = if (tr.output.len > max_spill_file_bytes)
            tr.output[tr.output.len - max_spill_file_bytes ..]
        else
            tr.output;
        if (ctx.vfs.editAlloc(ctx.agent_id, log_rel, "", spill_slice)) |*w_res| {
            var w = w_res.*;
            defer w.deinit(ctx.gpa);
            m = try lisp.value.mapAssoc(aa, m, "log_path", .{ .string = try aa.dupe(u8, w.normalized_path) });
        } else |err| {
            std.log.scoped(.core).debug("sh log spill skipped: {t}", .{err});
        }
    }
    return .{ .map = m };
}

/// Dispatches `fs/read`, `fs/write`, `fs/edit`, `fs/glob`, and `fs/grep` inside `eval`.
pub fn handleFs(
    ctx: EvalContext,
    aa: Allocator,
    name: []const u8,
    args: []const Value,
    dry_run: bool,
    prov_alloc: Allocator,
    prov_out: *voidfs.store.Provenance,
) EvalError!Value {
    if (std.mem.eql(u8, name, "fs/read")) return try handleFsRead(ctx, aa, args, prov_alloc, prov_out);
    if (std.mem.eql(u8, name, "fs/write")) return try handleFsWrite(ctx, aa, args, dry_run);
    if (std.mem.eql(u8, name, "fs/edit")) return try handleFsEdit(ctx, aa, args, dry_run);
    if (std.mem.eql(u8, name, "fs/glob")) return try handleFsGlob(ctx, aa, args);
    if (std.mem.eql(u8, name, "fs/grep")) return try handleFsGrep(ctx, aa, args);
    return makeErr(aa, "unknown fs/* function (available: fs/read, fs/write, fs/edit, fs/glob, fs/grep)");
}

fn handleFsRead(
    ctx: EvalContext,
    aa: Allocator,
    args: []const Value,
    prov_alloc: Allocator,
    prov_out: *voidfs.store.Provenance,
) EvalError!Value {
    if (args.len < 1 or args.len > 2 or args[0] != .string) {
        return makeErr(aa, "fs/read expects (fs/read path) or (fs/read path {:offset 1 :limit 200 :numbered false})");
    }
    if (!isEvalHostToolAllowed(ctx.tool_mode, ctx.allowed_tools, "read")) {
        return makeErr(aa, "permission denied: fs/read blocked by allowed_tools/tool_mode");
    }
    var offset: usize = 1;
    var limit_opt: ?usize = null;
    var numbered: bool = false;
    var req_map: []const lisp.value.MapEntry = &.{};
    req_map = try lisp.value.mapAssoc(aa, req_map, "path", args[0]);
    if (args.len == 2) {
        if (args[1] != .map) return makeErr(aa, "fs/read options must be a map {:offset :limit :numbered}");
        if (lisp.value.mapGet(args[1].map, "offset")) |v| {
            req_map = try lisp.value.mapAssoc(aa, req_map, "offset", v);
            if (v == .int and v.int > 0) offset = @intCast(v.int);
        }
        if (lisp.value.mapGet(args[1].map, "limit")) |v| {
            req_map = try lisp.value.mapAssoc(aa, req_map, "limit", v);
            if (v == .int and v.int > 0) limit_opt = @intCast(v.int);
        }
        if (lisp.value.mapGet(args[1].map, "numbered")) |v| {
            if (v == .bool) numbered = v.bool;
        }
    }
    var json_buf: std.ArrayList(u8) = .empty;
    errdefer json_buf.deinit(aa);
    try lisp.value.toJson(aa, .{ .map = req_map }, &json_buf);

    // Custom `.zon` override for `read` still takes precedence when configured.
    if (ctx.cfg.findTool("read") != null) {
        var tr = try tool_dispatch.executeToolGuarded(ctx.engine, ctx.gpa, ctx.cfg, ctx.session_id, ctx.session_cwd, "read", json_buf.items, ctx.client);
        defer tr.deinit(ctx.gpa);
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = tr.exit_code == 0 });
        m = try lisp.value.mapAssoc(aa, m, "path", args[0]);
        m = try lisp.value.mapAssoc(aa, m, "content", .{ .string = try aa.dupe(u8, tr.output) });
        return .{ .map = m };
    }

    if (try ctx.engine.tools_reg.checkPreToolHooks(ctx.gpa, ctx.cfg, ctx.session_id, ctx.session_cwd, "read", json_buf.items)) |reason| {
        defer ctx.gpa.free(reason);
        return makeErr(aa, try aa.dupe(u8, reason));
    }

    const path = args[0].string;
    var raw_data: []const u8 = "";
    if (voidfs.isVoidPath(path)) {
        const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(ctx.engine.tools_reg.io, .real).toNanoseconds(), std.time.ns_per_ms));
        const vr = ctx.vfs.readAlloc(ctx.agent_id, path, null, null, now_ms) catch |err| {
            return makeErr(aa, try aa.print("void read error: {t}", .{err}));
        };
        defer ctx.gpa.free(vr);
        raw_data = try aa.dupe(u8, vr);
        const pdup = prov_alloc.dupe(u8, path) catch "";
        prov_out.* = .{ .void_path = .{ .path = pdup, .rev = 0 } };
    } else {
        if (try file_guard_mod.checkHostFileAccess(ctx.engine, ctx.gpa, ctx.session_id, ctx.session_cwd, ctx.user_goal, "read", json_buf.items, ctx.client, ctx.sink, ctx.cancel_flag, ctx.approval_policy)) |*denied_res| {
            var d = denied_res.*;
            defer d.deinit(ctx.gpa);
            return makeErr(aa, try aa.dupe(u8, d.output));
        }
        const abs_path = try resolveSubpath(aa, ctx.session_cwd, path);
        raw_data = std.Io.Dir.cwd().readFileAlloc(ctx.engine.tools_reg.io, abs_path, aa, .limited(max_fs_read_bytes)) catch |err| {
            return makeErr(aa, try aa.print("fs/read failed: {t}", .{err}));
        };
        const pdup = prov_alloc.dupe(u8, path) catch "";
        prov_out.* = .{ .file = .{ .path = pdup } };
    }

    var total_lines: i64 = 0;
    const content = try sliceLines(aa, raw_data, offset, limit_opt, numbered, &total_lines);
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "path", args[0]);
    m = try lisp.value.mapAssoc(aa, m, "content", .{ .string = content });
    m = try lisp.value.mapAssoc(aa, m, "lines", .{ .int = total_lines });
    m = try lisp.value.mapAssoc(aa, m, "bytes", .{ .int = @intCast(raw_data.len) });
    return .{ .map = m };
}

fn sliceLines(
    aa: Allocator,
    raw: []const u8,
    offset: usize,
    limit_opt: ?usize,
    numbered: bool,
    total_lines_out: *i64,
) Allocator.Error![]const u8 {
    if (!numbered and offset <= 1 and limit_opt == null) {
        var cnt: i64 = if (raw.len == 0) 0 else 1;
        for (raw) |c| {
            if (c == '\n') cnt += 1;
        }
        if (raw.len > 0 and raw[raw.len - 1] == '\n') cnt -= 1;
        total_lines_out.* = cnt;
        return raw;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(aa);
    var line_no: usize = 0;
    var emitted: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        line_no += 1;
        if (line_no == 1 and raw.len == 0) {
            line_no = 0;
            break;
        }
        if (line_no < offset) continue;
        if (limit_opt) |lim| {
            if (emitted >= lim) continue;
        }
        if (emitted > 0) try out.append(aa, '\n');
        if (numbered) {
            var nbuf: [24]u8 = undefined;
            const prefix = std.mem.print(&nbuf, "{d}: ", .{line_no}) catch "";
            try out.appendSlice(aa, prefix);
        }
        try out.appendSlice(aa, line);
        emitted += 1;
    }
    total_lines_out.* = @intCast(line_no);
    return try out.toOwnedSlice(aa);
}

fn handleFsWrite(ctx: EvalContext, aa: Allocator, args: []const Value, dry_run: bool) EvalError!Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string) {
        return makeErr(aa, "fs/write expects (fs/write path content)");
    }
    if (!isEvalHostToolAllowed(ctx.tool_mode, ctx.allowed_tools, "edit")) {
        return makeErr(aa, "permission denied: fs/write blocked by allowed_tools/tool_mode");
    }
    const path = args[0].string;
    const content = args[1].string;
    if (dry_run and !voidfs.isVoidPath(path)) {
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "dry_run", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "path", args[0]);
        m = try lisp.value.mapAssoc(aa, m, "bytes", .{ .int = @intCast(content.len) });
        return .{ .map = m };
    }

    var req_map: []const lisp.value.MapEntry = &.{};
    req_map = try lisp.value.mapAssoc(aa, req_map, "path", args[0]);
    req_map = try lisp.value.mapAssoc(aa, req_map, "old_text", .{ .string = "" });
    req_map = try lisp.value.mapAssoc(aa, req_map, "new_text", args[1]);
    var json_buf: std.ArrayList(u8) = .empty;
    errdefer json_buf.deinit(aa);
    try lisp.value.toJson(aa, .{ .map = req_map }, &json_buf);

    if (try ctx.engine.tools_reg.checkPreToolHooks(ctx.gpa, ctx.cfg, ctx.session_id, ctx.session_cwd, "edit", json_buf.items)) |reason| {
        defer ctx.gpa.free(reason);
        return makeErr(aa, try aa.dupe(u8, reason));
    }

    if (voidfs.isVoidPath(path)) {
        var w = ctx.vfs.editAlloc(ctx.agent_id, path, "", content) catch |err| {
            return makeErr(aa, try aa.print("void write error: {t}", .{err}));
        };
        defer w.deinit(ctx.gpa);
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "path", .{ .string = try aa.dupe(u8, w.normalized_path) });
        m = try lisp.value.mapAssoc(aa, m, "bytes", .{ .int = @intCast(content.len) });
        return .{ .map = m };
    }

    if (try file_guard_mod.checkHostFileAccess(ctx.engine, ctx.gpa, ctx.session_id, ctx.session_cwd, ctx.user_goal, "edit", json_buf.items, ctx.client, ctx.sink, ctx.cancel_flag, ctx.approval_policy)) |*denied_res| {
        var d = denied_res.*;
        defer d.deinit(ctx.gpa);
        return makeErr(aa, try aa.dupe(u8, d.output));
    }

    const abs_path = try resolveSubpath(aa, ctx.session_cwd, path);
    if (std.Io.Dir.path.dirname(abs_path)) |parent| {
        std.Io.Dir.cwd().createDirPath(ctx.engine.tools_reg.io, parent) catch |err| {
            return makeErr(aa, try aa.print("fs/write mkdir failed: {t}", .{err}));
        };
    }
    std.Io.Dir.cwd().writeFile(ctx.engine.tools_reg.io, .{ .sub_path = abs_path, .data = content }) catch |err| {
        return makeErr(aa, try aa.print("fs/write failed: {t}", .{err}));
    };

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "path", args[0]);
    m = try lisp.value.mapAssoc(aa, m, "bytes", .{ .int = @intCast(content.len) });
    return .{ .map = m };
}

fn handleFsEdit(ctx: EvalContext, aa: Allocator, args: []const Value, dry_run: bool) EvalError!Value {
    if (args.len != 3 or args[0] != .string or args[1] != .string or args[2] != .string) {
        return makeErr(aa, "fs/edit expects (fs/edit path old_text new_text)");
    }
    if (!isEvalHostToolAllowed(ctx.tool_mode, ctx.allowed_tools, "edit")) {
        return makeErr(aa, "permission denied: fs/edit blocked by allowed_tools/tool_mode");
    }
    if (dry_run and !voidfs.isVoidPath(args[0].string)) {
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "dry_run", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "path", args[0]);
        return .{ .map = m };
    }
    var req_map: []const lisp.value.MapEntry = &.{};
    req_map = try lisp.value.mapAssoc(aa, req_map, "path", args[0]);
    req_map = try lisp.value.mapAssoc(aa, req_map, "old_text", args[1]);
    req_map = try lisp.value.mapAssoc(aa, req_map, "new_text", args[2]);

    var json_buf: std.ArrayList(u8) = .empty;
    errdefer json_buf.deinit(aa);
    try lisp.value.toJson(aa, .{ .map = req_map }, &json_buf);

    if (ctx.cfg.findTool("edit") == null) {
        if (try file_guard_mod.checkHostFileAccess(ctx.engine, ctx.gpa, ctx.session_id, ctx.session_cwd, ctx.user_goal, "edit", json_buf.items, ctx.client, ctx.sink, ctx.cancel_flag, ctx.approval_policy)) |*denied_res| {
            var d = denied_res.*;
            defer d.deinit(ctx.gpa);
            return makeErr(aa, try aa.dupe(u8, d.output));
        }
    }
    var tr = try tool_dispatch.executeToolGuarded(ctx.engine, ctx.gpa, ctx.cfg, ctx.session_id, ctx.session_cwd, "edit", json_buf.items, ctx.client);
    defer tr.deinit(ctx.gpa);

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = tr.exit_code == 0 });
    m = try lisp.value.mapAssoc(aa, m, "path", args[0]);
    m = try lisp.value.mapAssoc(aa, m, "output", .{ .string = try aa.dupe(u8, tr.output) });
    return .{ .map = m };
}

fn handleFsGlob(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len < 1 or args.len > 2 or args[0] != .string) {
        return makeErr(aa, "fs/glob expects (fs/glob pattern [dir])");
    }
    if (!isEvalHostToolAllowed(ctx.tool_mode, ctx.allowed_tools, "read")) {
        return makeErr(aa, "permission denied: fs/glob blocked by allowed_tools/tool_mode");
    }
    const pattern = args[0].string;
    const rel_dir: []const u8 = if (args.len == 2 and args[1] == .string) args[1].string else ".";
    const base_dir = try resolveSubpath(aa, ctx.session_cwd, rel_dir);
    if (try checkReadPathGuard(ctx, aa, base_dir)) |err_val| return err_val;

    var files: std.ArrayList(Value) = .empty;
    errdefer files.deinit(aa);
    var truncated = false;
    try walkGlob(ctx.engine.tools_reg.io, aa, base_dir, "", pattern, 0, &files, &truncated);

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "files", .{ .vec = try files.toOwnedSlice(aa) });
    m = try lisp.value.mapAssoc(aa, m, "truncated", .{ .bool = truncated });
    return .{ .map = m };
}

fn handleFsGrep(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len < 1 or args.len > 3 or args[0] != .string) {
        return makeErr(aa, "fs/grep expects (fs/grep pattern [path] [{:glob :limit}])");
    }
    if (!isEvalHostToolAllowed(ctx.tool_mode, ctx.allowed_tools, "read")) {
        return makeErr(aa, "permission denied: fs/grep blocked by allowed_tools/tool_mode");
    }
    const re = lisp.regex.Regex.compile(args[0].string) catch {
        return makeErr(aa, "fs/grep invalid regex pattern");
    };
    const rel_target: []const u8 = if (args.len >= 2 and args[1] == .string) args[1].string else ".";
    var glob_filter: ?[]const u8 = null;
    var limit: usize = 60;
    const opt_val: ?Value = if (args.len == 3) args[2] else if (args.len == 2 and args[1] == .map) args[1] else null;
    if (opt_val) |ov| {
        if (ov != .map) return makeErr(aa, "fs/grep options must be a map {:glob :limit}");
        if (lisp.value.mapGet(ov.map, "glob")) |gv| {
            if (gv == .string) glob_filter = gv.string;
        }
        if (lisp.value.mapGet(ov.map, "limit")) |lv| {
            if (lv == .int and lv.int > 0) limit = @min(@as(usize, @intCast(lv.int)), max_grep_matches);
        }
    }

    const full_target = try resolveSubpath(aa, ctx.session_cwd, rel_target);
    if (try checkReadPathGuard(ctx, aa, full_target)) |err_val| return err_val;

    var matches: std.ArrayList(Value) = .empty;
    errdefer matches.deinit(aa);
    var truncated = false;
    const io = ctx.engine.tools_reg.io;

    if (std.Io.Dir.cwd().openDir(io, full_target, .{ .iterate = true })) |d_val| {
        var d = d_val;
        d.close(io);
        try walkGrep(io, aa, full_target, "", &re, glob_filter, limit, 0, &matches, &truncated);
    } else |_| {
        try grepSingleFile(io, aa, full_target, rel_target, &re, limit, &matches, &truncated);
    }

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "matches", .{ .vec = try matches.toOwnedSlice(aa) });
    m = try lisp.value.mapAssoc(aa, m, "truncated", .{ .bool = truncated });
    return .{ .map = m };
}

fn checkReadPathGuard(ctx: EvalContext, aa: Allocator, abs_path: []const u8) EvalError!?Value {
    var req_map: []const lisp.value.MapEntry = &.{};
    req_map = try lisp.value.mapAssoc(aa, req_map, "path", .{ .string = abs_path });
    var json_buf: std.ArrayList(u8) = .empty;
    errdefer json_buf.deinit(aa);
    try lisp.value.toJson(aa, .{ .map = req_map }, &json_buf);
    if (try file_guard_mod.checkHostFileAccess(ctx.engine, ctx.gpa, ctx.session_id, ctx.session_cwd, ctx.user_goal, "read", json_buf.items, ctx.client, ctx.sink, ctx.cancel_flag, ctx.approval_policy)) |*denied_res| {
        var d = denied_res.*;
        defer d.deinit(ctx.gpa);
        return try makeErr(aa, try aa.dupe(u8, d.output));
    }
    return null;
}

fn walkGlob(
    io: std.Io,
    aa: Allocator,
    base_dir: []const u8,
    rel_prefix: []const u8,
    pattern: []const u8,
    depth: usize,
    out: *std.ArrayList(Value),
    truncated: *bool,
) Allocator.Error!void {
    if (depth > max_walk_depth or out.items.len >= max_glob_entries) {
        if (out.items.len >= max_glob_entries) truncated.* = true;
        return;
    }
    const dir_path = if (rel_prefix.len == 0) base_dir else try aa.print("{s}/{s}", .{ base_dir, rel_prefix });
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (shouldSkipEntry(ent.name)) continue;
        const rel = if (rel_prefix.len == 0) try aa.dupe(u8, ent.name) else try aa.print("{s}/{s}", .{ rel_prefix, ent.name });
        if (ent.kind == .directory) {
            try walkGlob(io, aa, base_dir, rel, pattern, depth + 1, out, truncated);
            if (truncated.*) return;
        } else if (ent.kind == .file) {
            if (matchGlob(pattern, rel) or (std.mem.findScalar(u8, pattern, '/') == null and matchGlob(pattern, ent.name))) {
                if (out.items.len >= max_glob_entries) {
                    truncated.* = true;
                    return;
                }
                try out.append(aa, .{ .string = rel });
            }
        }
    }
}

fn walkGrep(
    io: std.Io,
    aa: Allocator,
    base_dir: []const u8,
    rel_prefix: []const u8,
    re: *const lisp.regex.Regex,
    glob_filter: ?[]const u8,
    limit: usize,
    depth: usize,
    out: *std.ArrayList(Value),
    truncated: *bool,
) Allocator.Error!void {
    if (depth > max_walk_depth or out.items.len >= limit) {
        if (out.items.len >= limit) truncated.* = true;
        return;
    }
    const dir_path = if (rel_prefix.len == 0) base_dir else try aa.print("{s}/{s}", .{ base_dir, rel_prefix });
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (shouldSkipEntry(ent.name)) continue;
        const rel = if (rel_prefix.len == 0) try aa.dupe(u8, ent.name) else try aa.print("{s}/{s}", .{ rel_prefix, ent.name });
        if (ent.kind == .directory) {
            try walkGrep(io, aa, base_dir, rel, re, glob_filter, limit, depth + 1, out, truncated);
            if (truncated.*) return;
        } else if (ent.kind == .file) {
            if (glob_filter) |gf| {
                if (!matchGlob(gf, rel) and !matchGlob(gf, ent.name)) continue;
            }
            const full = try aa.print("{s}/{s}", .{ base_dir, rel });
            try grepSingleFile(io, aa, full, rel, re, limit, out, truncated);
            if (truncated.*) return;
        }
    }
}

fn grepSingleFile(
    io: std.Io,
    aa: Allocator,
    full_path: []const u8,
    display_path: []const u8,
    re: *const lisp.regex.Regex,
    limit: usize,
    out: *std.ArrayList(Value),
    truncated: *bool,
) Allocator.Error!void {
    const data = std.Io.Dir.cwd().readFileAlloc(io, full_path, aa, .limited(max_grep_file_bytes)) catch return;
    // Skip obvious binary files.
    const probe = @min(data.len, 512);
    if (std.mem.findScalar(u8, data[0..probe], 0) != null) return;

    var line_no: i64 = 1;
    var lit = std.mem.splitScalar(u8, data, '\n');
    while (lit.next()) |line| : (line_no += 1) {
        if (re.find(line, 0) != null) {
            if (out.items.len >= limit) {
                truncated.* = true;
                return;
            }
            var m: []const lisp.value.MapEntry = &.{};
            m = try lisp.value.mapAssoc(aa, m, "file", .{ .string = display_path });
            m = try lisp.value.mapAssoc(aa, m, "line", .{ .int = line_no });
            m = try lisp.value.mapAssoc(aa, m, "text", .{ .string = std.mem.trimEnd(u8, line, "\r") });
            try out.append(aa, .{ .map = m });
        }
    }
}

fn shouldSkipEntry(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, "target");
}

fn resolveSubpath(aa: Allocator, cwd: []const u8, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, raw, "/")) return try aa.dupe(u8, raw);
    if (std.mem.eql(u8, raw, ".") or raw.len == 0) return try aa.dupe(u8, cwd);
    return try aa.print("{s}/{s}", .{ std.mem.trimEnd(u8, cwd, "/"), raw });
}

/// Bounded glob matcher supporting `*`, `?`, and `**` (zero heap allocation, step-capped).
pub fn matchGlob(pattern: []const u8, text: []const u8) bool {
    var budget: usize = 8192;
    return matchGlobInner(pattern, text, &budget);
}

fn matchGlobInner(pat: []const u8, txt: []const u8, budget: *usize) bool {
    if (budget.* == 0) return false;
    budget.* -= 1;

    var pi: usize = 0;
    var ti: usize = 0;
    while (pi < pat.len) {
        if (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*') {
            var next_pi = pi + 2;
            while (next_pi < pat.len and pat[next_pi] == '*') next_pi += 1;
            // `**/` matches zero or more directory prefixes (so `**/*.zig` matches both `a.zig` and `x/y/a.zig`).
            const skip_slash: usize = if (next_pi < pat.len and pat[next_pi] == '/') 1 else 0;
            const after = pat[next_pi + skip_slash ..];
            if (after.len == 0) return true;
            var k = ti;
            while (true) {
                if (skip_slash == 0 or k == ti or (k > 0 and txt[k - 1] == '/')) {
                    if (matchGlobInner(after, txt[k..], budget)) return true;
                }
                if (k >= txt.len) break;
                k += 1;
            }
            return false;
        }
        if (pat[pi] == '*') {
            var next_pi = pi + 1;
            while (next_pi < pat.len and pat[next_pi] == '*') next_pi += 1;
            const after = pat[next_pi..];
            var k = ti;
            while (true) {
                if (matchGlobInner(after, txt[k..], budget)) return true;
                if (k >= txt.len or txt[k] == '/') break;
                k += 1;
            }
            return false;
        }
        if (ti >= txt.len) return false;
        if (pat[pi] == '?') {
            if (txt[ti] == '/') return false;
        } else if (pat[pi] != txt[ti]) {
            return false;
        }
        pi += 1;
        ti += 1;
    }
    return ti == txt.len;
}

const SplitOutput = struct {
    stdout: []const u8,
    stderr: []const u8,
};

fn splitCombinedOutput(raw: []const u8) SplitOutput {
    if (std.mem.startsWith(u8, raw, "[stderr]\n")) {
        return .{ .stdout = "", .stderr = raw["[stderr]\n".len..] };
    }
    if (std.mem.find(u8, raw, "\n[stderr]\n")) |idx| {
        return .{ .stdout = raw[0..idx], .stderr = raw[idx + "\n[stderr]\n".len ..] };
    }
    return .{ .stdout = raw, .stderr = "" };
}

fn makeErr(aa: Allocator, msg: []const u8) EvalError!Value {
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = false });
    m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = msg });
    return .{ .map = m };
}

/// Spills verbose direct `bash` output (> `sh_spill_threshold`) into `/void/self/scratch/bash_<seq>.log`
/// and returns a compact head + tail + log-path summary so errors at the bottom are never lost
/// while context tokens stay bounded. Returns `null` when `raw` fits under the threshold.
pub fn spillBashOutputIfNeeded(
    gpa: Allocator,
    vfs: *voidfs.VoidFS,
    raw: []const u8,
    seq: u32,
) Allocator.Error!?[]u8 {
    if (raw.len <= sh_spill_threshold) return null;

    var path_buf: [64]u8 = undefined;
    const log_path = std.mem.print(&path_buf, "/void/self/scratch/bash_{d}.log", .{seq}) catch "/void/self/scratch/bash.log";
    const spill_slice = if (raw.len > max_spill_file_bytes)
        raw[raw.len - max_spill_file_bytes ..]
    else
        raw;

    var saved_path: ?[]u8 = null;
    defer if (saved_path) |sp| gpa.free(sp);
    if (vfs.editAlloc("main", log_path, "", spill_slice)) |*w_res| {
        var w = w_res.*;
        defer w.deinit(gpa);
        saved_path = try gpa.dupe(u8, w.normalized_path);
    } else |err| {
        std.log.scoped(.core).debug("bash log spill skipped: {t}", .{err});
    }

    var head_end: usize = @min(bash_head_bytes, raw.len);
    while (head_end > 0 and (raw[head_end] & 0xC0) == 0x80) head_end -= 1;
    if (std.mem.findScalarLast(u8, raw[0..head_end], '\n')) |nl| {
        if (nl >= head_end / 2) head_end = nl;
    }

    var tail_start = if (raw.len > bash_tail_bytes) raw.len - bash_tail_bytes else 0;
    while (tail_start < raw.len and (raw[tail_start] & 0xC0) == 0x80) tail_start += 1;
    if (std.mem.findScalar(u8, raw[tail_start..], '\n')) |nl| {
        if (nl < bash_tail_bytes / 4 and tail_start + nl + 1 < raw.len) {
            tail_start = tail_start + nl + 1;
        }
    }
    if (tail_start <= head_end) return null;

    const omitted = tail_start - head_end;
    if (saved_path) |sp| {
        return try gpa.print(
            "{s}\n\n... [omitted {d} bytes of {d} total — full log saved to {s}; inspect with read or eval] ...\n\n{s}",
            .{ raw[0..head_end], omitted, raw.len, sp, raw[tail_start..] },
        );
    }
    return try gpa.print(
        "{s}\n\n... [omitted {d} bytes of {d} total] ...\n\n{s}",
        .{ raw[0..head_end], omitted, raw.len, raw[tail_start..] },
    );
}

test "matchGlob handles *, ?, and ** patterns cleanly" {
    try std.testing.expect(matchGlob("*.zig", "main.zig"));
    try std.testing.expect(!matchGlob("*.zig", "src/main.zig"));
    try std.testing.expect(matchGlob("**/*.zig", "src/core/eval_host.zig"));
    try std.testing.expect(matchGlob("src/**/eval_*.zig", "src/core/eval_host.zig"));
    try std.testing.expect(matchGlob("a?c.txt", "abc.txt"));
    try std.testing.expect(!matchGlob("a?c.txt", "a/c.txt"));
}

test "spillBashOutputIfNeeded spills >16KiB output to VoidFS and preserves head + tail" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var vfs = try voidfs.VoidFS.init(gpa, io, null);
    defer vfs.deinit();

    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.appendSlice(gpa, "HEAD_MARKER_LINE\n");
    for (0..1200) |i| {
        const line = try gpa.print("[noise {d:04}] xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", .{i});
        defer gpa.free(line);
        try big.appendSlice(gpa, line);
    }
    try big.appendSlice(gpa, "[stderr]\nFAIL: TAIL_ASSERTION_MARKER\n");

    const spilled = (try spillBashOutputIfNeeded(gpa, &vfs, big.items, 1)).?;
    defer gpa.free(spilled);
    try std.testing.expect(spilled.len < 10 * 1024);
    try std.testing.expect(std.mem.find(u8, spilled, "HEAD_MARKER_LINE") != null);
    try std.testing.expect(std.mem.find(u8, spilled, "TAIL_ASSERTION_MARKER") != null);
    try std.testing.expect(std.mem.find(u8, spilled, "/void/self/scratch/bash_1.log") != null);

    const saved = try vfs.readAlloc("main", "/void/self/scratch/bash_1.log", null, null, 0);
    defer gpa.free(saved);
    try std.testing.expectEqualStrings(big.items, saved);
}
