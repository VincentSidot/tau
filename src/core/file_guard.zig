//! Unified `PermissionSet` confinement & elevation gate for host `read` and `edit` tools
//! so native file tools cannot bypass the kernel shell sandbox (`#26`).

const std = @import("std");
const llm = @import("llm");
const tools = @import("tools");
const voidfs = @import("voidfs");
const core = @import("root.zig");
const judge = @import("judge.zig");

const Allocator = std.mem.Allocator;
const perms = tools.permissions;

/// Checks whether a host `read` or `edit` path is allowed under the session's
/// `PermissionSet`, running `guard=ask|auto|strict` / `POST /v1/judge` / `ApprovalModal`
/// when outside the workspace (or hard-denying control-plane writes).
/// Returns `null` when authorized to execute, or a denial `ToolResult` when blocked.
pub fn checkHostFileAccess(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    session_cwd: []const u8,
    user_goal: []const u8,
    tool_name: []const u8,
    args_json: []const u8,
    client: llm.Client,
    sink: ?core.EventSink,
    cancel_flag: *const std.atomic.Value(bool),
    approval_policy: judge.ApprovalPolicy,
) Allocator.Error!?tools.ToolResult {
    const is_edit = std.mem.eql(u8, tool_name, "edit");
    const is_read = std.mem.eql(u8, tool_name, "read");
    if (!is_edit and !is_read) return null;

    const PathArgs = struct { path: []const u8 = "" };
    const parsed = std.json.parseFromSlice(PathArgs, gpa, args_json, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const raw_path = parsed.value.path;
    if (raw_path.len == 0 or voidfs.isVoidPath(raw_path)) return null;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const full_path = try resolveCanonicalish(aa, session_cwd, raw_path);
    const cwd_norm = try normalizeAbsPath(aa, session_cwd);
    const in_workspace = pathWithinDir(cwd_norm, full_path);

    // Default workspace policy: bypass when guard=disabled or profile=off.
    const flags = try engine.perms.statusFlags(session_id, session_cwd);
    if (flags.guard == .disabled or flags.profile == .off) return null;

    // Control-plane targets (`.tau/permissions.zon`, `.git/hooks`, etc.) are ALWAYS write-protected when guard is active.
    if (is_edit and perms.isControlPlaneTarget(full_path)) {
        return .{
            .output = try gpa.dupe(u8, "error: edit denied by :policy (control-plane or git hooks are write-protected)"),
            .exit_code = 126,
        };
    }

    if (in_workspace) {
        if (is_read or flags.profile == .workspace) return null;
    }
    if (is_read and isSystemRoPath(full_path)) return null;

    // Outside default workspace bounds -> evaluate capability `fs:ro:<path>` or `fs:rw:<path>`.
    const need_cap = try aa.print("{s}{s}", .{ if (is_edit) "fs:rw:" else "fs:ro:", full_path });
    const needs = [_][]const u8{need_cap};
    const tmp_dir = try aa.print("/tmp/tau-sb-{s}", .{session_id});
    const cmd_desc = try aa.print("{s} {s}", .{ tool_name, full_path });

    const insp = try engine.perms.inspectElevation(aa, session_id, session_cwd, tmp_dir, cmd_desc, &needs, false);
    if (insp.decision == .allowed) return null;

    const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(engine.tools_reg.io, .real).toNanoseconds(), std.time.ns_per_s));
    const log_dir = engine.tools_reg.global_config_dir orelse session_cwd;

    if (insp.decision == .hard_denied) {
        perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
            .ts = now_s,
            .session_id = session_id,
            .cmd = cmd_desc,
            .needs = &needs,
            .decision = "deny",
            .decider = "policy",
            .reason = "deny-list or control-plane",
        });
        return .{
            .output = try gpa.print("error: {s} denied by :policy ({s})", .{ tool_name, need_cap }),
            .exit_code = 126,
        };
    }

    if (insp.guard == .strict) {
        return .{
            .output = try gpa.print("error: {s} outside workspace denied by :policy (guard=strict, need={s})", .{ tool_name, need_cap }),
            .exit_code = 126,
        };
    }

    var judge_label: ?[]const u8 = null;
    if (insp.guard == .auto and insp.decision != .human_only) {
        const pol_str = try aa.print("profile={s}, guard=auto", .{insp.profile.name()});
        var jresp = try judge.callJudge(gpa, client, user_goal, pol_str, cmd_desc, &needs, "host file tool access outside workspace");
        defer jresp.deinit(gpa);
        judge_label = jresp.verdict.label();
        if (jresp.verdict == .allow) {
            perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
                .ts = now_s,
                .session_id = session_id,
                .cmd = cmd_desc,
                .needs = &needs,
                .decision = "allow_once",
                .decider = "judge",
                .reason = jresp.reason,
            });
            return null;
        }
        if (jresp.verdict == .deny) {
            perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
                .ts = now_s,
                .session_id = session_id,
                .cmd = cmd_desc,
                .needs = &needs,
                .decision = "deny",
                .decider = "judge",
                .reason = jresp.reason,
            });
            return .{
                .output = try gpa.print("error: {s} denied by :judge ({s})", .{ tool_name, jresp.reason }),
                .exit_code = 126,
            };
        }
    }

    if (insp.afk or approval_policy.mode == .deny or sink == null) {
        return .{
            .output = try gpa.print("error: {s} outside workspace denied by :afk (need={s})", .{ tool_name, need_cap }),
            .exit_code = 126,
        };
    }

    const req_reason: []const u8 = if (is_edit) "edit file outside workspace" else "read file outside workspace";
    const deadline_ms = approval_policy.deadlineMs();
    const apr_id = try engine.approvals.registerFull(
        session_id,
        cmd_desc,
        need_cap,
        req_reason,
        judge_label,
        deadline_ms,
    );
    defer gpa.free(apr_id);
    sink.?.emit(.{
        .type = .approval_required,
        .approval_id = apr_id,
        .cmd = cmd_desc,
        .needs = need_cap,
        .reason = req_reason,
        .judge_verdict = judge_label,
        .timeout_ms = deadline_ms,
    });
    var reply = try engine.approvals.awaitDecision(gpa, apr_id, deadline_ms, cancel_flag);
    defer reply.deinit(gpa);

    const decider_label: []const u8 = switch (reply.outcome) {
        .decided => "user",
        .timed_out => "timeout",
        .cancelled => "cancel",
    };
    sink.?.emit(.{
        .type = .approval_resolved,
        .approval_id = apr_id,
        .decision = @tagName(reply.decision),
        .decider = decider_label,
        .reason = if (reply.user_reason.len > 0) reply.user_reason else null,
    });

    if (reply.outcome == .timed_out) {
        perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
            .ts = now_s,
            .session_id = session_id,
            .cmd = cmd_desc,
            .needs = &needs,
            .decision = "timeout",
            .decider = "timeout",
            .reason = "no answer before deadline",
        });
        return .{
            .output = try gpa.print("error: {s} approval timed out (nobody answered within the deadline; the user did not explicitly refuse)", .{tool_name}),
            .exit_code = 126,
        };
    }
    if (reply.outcome == .cancelled) {
        return .{ .output = try gpa.print("error: {s} approval cancelled", .{tool_name}), .exit_code = 130 };
    }

    if (reply.decision == .deny) {
        perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
            .ts = now_s,
            .session_id = session_id,
            .cmd = cmd_desc,
            .needs = &needs,
            .decision = "deny",
            .decider = "user",
            .reason = reply.user_reason,
        });
        if (reply.user_reason.len > 0) {
            return .{ .output = try gpa.print("error: {s} denied by :user: {s}", .{ tool_name, reply.user_reason }), .exit_code = 126 };
        }
        return .{ .output = try gpa.print("error: {s} denied by :user", .{tool_name}), .exit_code = 126 };
    }

    if (reply.decision == .allow_session or reply.decision == .allow_project) {
        try engine.perms.recordGrant(session_id, session_cwd, &needs, reply.decision == .allow_project);
        try judge.syncVoidPermissions(engine, gpa, session_id, session_cwd);
    }
    return null;
}

fn isSystemRoPath(abs: []const u8) bool {
    const sys_dirs = [_][]const u8{ "/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/proc/self" };
    for (sys_dirs) |d| {
        if (pathWithinDir(d, abs)) return true;
    }
    return false;
}

fn pathWithinDir(base: []const u8, target: []const u8) bool {
    const b = std.mem.trimEnd(u8, base, "/");
    if (b.len == 0) return false;
    if (std.mem.eql(u8, b, target)) return true;
    return std.mem.startsWith(u8, target, b) and target.len > b.len and target[b.len] == '/';
}

fn resolveCanonicalish(aa: Allocator, cwd: []const u8, raw: []const u8) Allocator.Error![]const u8 {
    const joined = if (raw.len > 0 and raw[0] == '/')
        raw
    else if (cwd.len > 0)
        try aa.print("{s}/{s}", .{ std.mem.trimEnd(u8, cwd, "/"), raw })
    else
        raw;
    return normalizeAbsPath(aa, joined);
}

fn normalizeAbsPath(aa: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var segs: std.ArrayList([]const u8) = .empty;
    errdefer segs.deinit(aa);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0) _ = segs.pop();
        } else {
            try segs.append(aa, seg);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(aa);
    if (path.len > 0 and path[0] == '/') try out.append(aa, '/');
    for (segs.items, 0..) |s, i| {
        if (i > 0) try out.append(aa, '/');
        try out.appendSlice(aa, s);
    }
    return out.toOwnedSlice(aa);
}
