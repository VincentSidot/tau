//! Shell sandbox permissions & interactive elevation approval helpers for `tau chat` (`#26`):
//! - `ApprovalEvent` delivered via SSE `approval_required`,
//! - `postApprovalAsync` (`POST /sessions/:id/approve`),
//! - `execPermsSlash` (`/perms`, `/afk [on|off]`, `/guard [ask|auto|strict]`).

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const chat = @import("chat.zig");
const chat_entry = @import("chat_entry.zig");
const chat_stream = @import("chat_stream.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);

/// Owned payload carried by `ChatAsyncEvent.approval_resolved`.
pub const ResolvedEvent = struct {
    approval_id: []u8,
    decision: chat_entry.Decision,
    /// What the person said with it.
    why: []u8,

    /// Clones an `approval_resolved` `TurnEvent` into owned strings.
    pub fn fromTurnEvent(gpa: Allocator, ev: protocol.TurnEvent) Allocator.Error!ResolvedEvent {
        const aid = try gpa.dupe(u8, ev.approval_id orelse "");
        errdefer gpa.free(aid);
        return .{ .approval_id = aid, .decision = .parse(ev.decision orelse ""), .why = try gpa.dupe(u8, ev.reason orelse "") };
    }

    /// Releases all owned strings.
    pub fn deinit(self: *ResolvedEvent, gpa: Allocator) void {
        gpa.free(self.approval_id);
        gpa.free(self.why);
    }
};

/// Owned payload carried by `ChatAsyncEvent.approval_required`.
pub const ApprovalEvent = struct {
    approval_id: []u8,
    cmd: []u8,
    needs: []u8,
    reason: []u8,
    judge_verdict: []u8,
    timeout_ms: ?u32 = null,

    /// Clones an `approval_required` `TurnEvent` into owned strings (OOM-safe).
    pub fn fromTurnEvent(gpa: Allocator, ev: protocol.TurnEvent) Allocator.Error!ApprovalEvent {
        const aid = try gpa.dupe(u8, ev.approval_id orelse "");
        errdefer gpa.free(aid);
        const cmd = try gpa.dupe(u8, ev.cmd orelse "");
        errdefer gpa.free(cmd);
        const needs = try gpa.dupe(u8, ev.needs orelse "");
        errdefer gpa.free(needs);
        const rsn = try gpa.dupe(u8, ev.reason orelse "");
        errdefer gpa.free(rsn);
        const jv = try gpa.dupe(u8, ev.judge_verdict orelse "");
        return .{ .approval_id = aid, .cmd = cmd, .needs = needs, .reason = rsn, .judge_verdict = jv, .timeout_ms = ev.timeout_ms };
    }

    /// Releases all owned strings.
    pub fn deinit(self: *ApprovalEvent, gpa: Allocator) void {
        gpa.free(self.approval_id);
        gpa.free(self.cmd);
        gpa.free(self.needs);
        gpa.free(self.reason);
        gpa.free(self.judge_verdict);
    }
};

/// The question the session of `st` waits on, with the time that is left (caller releases it).
pub fn waiting(gpa: Allocator, io: std.Io, st: *const chat.ChatState) Allocator.Error!?ApprovalEvent {
    const path = try gpa.print("/sessions/{s}/approvals", .{st.session_id});
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, st.endpoint, "GET", path, null) catch |err| {
        log.debug("pending questions not read: {t}", .{err});
        return null;
    };
    defer resp.deinit(gpa);
    const parsed = std.json.parseFromSlice(protocol.ApprovalsListResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (resp.status != 200 or parsed.value.approvals.len == 0) return null;
    const a = parsed.value.approvals[0];
    return try .fromTurnEvent(gpa, .{
        .type = .approval_required,
        .approval_id = a.approval_id,
        .cmd = a.cmd,
        .needs = a.needs,
        .reason = a.reason,
        .judge_verdict = a.judge_verdict,
        .timeout_ms = if (a.remaining_ms) |ms| std.math.lossyCast(u32, ms) else a.timeout_ms,
    });
}

/// Live sandbox/guard/AFK status tracked for the status bar badge (`sb:ws · auto · AFK`).
pub const SandboxBadgeState = struct {
    profile_buf: [16]u8 = @splat(0),
    profile_len: usize = 0,
    guard_buf: [12]u8 = @splat(0),
    guard_len: usize = 0,
    afk: bool = false,

    /// Updates cached badge strings from daemon `/sessions/:id/permissions` response.
    pub fn update(self: *SandboxBadgeState, profile: []const u8, guard: []const u8, afk: bool) void {
        const pn = @min(self.profile_buf.len, profile.len);
        @memcpy(self.profile_buf[0..pn], profile[0..pn]);
        self.profile_len = pn;
        const gn = @min(self.guard_buf.len, guard.len);
        @memcpy(self.guard_buf[0..gn], guard[0..gn]);
        self.guard_len = gn;
        self.afk = afk;
    }

    /// Returns the active guard mode slice (defaults to `"ask"`).
    pub fn guardSlice(self: *const SandboxBadgeState) []const u8 {
        return if (self.guard_len > 0) self.guard_buf[0..self.guard_len] else "ask";
    }

    /// Returns the next guard mode in the cycle (`ask -> auto -> strict -> disabled -> ask`).
    pub fn nextGuardMode(self: *const SandboxBadgeState) []const u8 {
        const cur = self.guardSlice();
        if (std.mem.eql(u8, cur, "ask")) return "auto";
        if (std.mem.eql(u8, cur, "auto")) return "strict";
        if (std.mem.eql(u8, cur, "strict")) return "disabled";
        return "ask";
    }

    /// Formats the always-visible status bar badge (`guard:ask`, `guard:auto`, `guard:strict`,
    /// `guard:OFF`, plus `·AFK` when AFK mode is enabled).
    pub fn formatBadge(self: *const SandboxBadgeState, buf: []u8) []const u8 {
        const g_raw = self.guardSlice();
        const g = if (std.mem.eql(u8, g_raw, "disabled")) "OFF" else g_raw;
        if (self.afk) {
            return std.mem.print(buf, "guard:{s}·AFK", .{g}) catch "guard:AFK";
        }
        return std.mem.print(buf, "guard:{s}", .{g}) catch "guard";
    }
};

/// Plain words for an approval decision sent on the wire.
pub fn decisionLabel(decision: []const u8) []const u8 {
    const words = [_][2][]const u8{
        .{ "allow_once", "Allowed once" },
        .{ "allow_session", "Allowed for this session" },
        .{ "allow_project", "Allowed for this project" },
        .{ "deny", "Refused" },
    };
    for (words) |w| {
        if (std.mem.eql(u8, w[0], decision)) return w[1];
    }
    return decision;
}

/// Background `std.Io` worker posting `POST /sessions/:id/approve` (`allow_once|allow_session|allow_project|deny`).
pub fn postApprovalAsync(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []u8,
    approval_id: []u8,
    decision: []u8,
    reason: []u8,
) void {
    defer gpa.free(session_id);
    defer gpa.free(approval_id);
    defer gpa.free(decision);
    defer gpa.free(reason);

    const path = gpa.print("/sessions/{s}/approve", .{session_id}) catch return;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, protocol.ApproveRequest{
        .approval_id = approval_id,
        .decision = decision,
        .reason = if (reason.len > 0) reason else null,
    }, .{ .emit_null_optional_fields = false }) catch return;
    defer gpa.free(body);
    var resp = http.requestJson(gpa, io, endpoint, "POST", path, body) catch |err| {
        log.warn("async approve POST failed: {t}", .{err});
        return;
    };
    resp.deinit(gpa);
}

/// Reads who decides in this session.
pub fn refreshBadge(gpa: Allocator, io: std.Io, st: *chat.ChatState, badge: *SandboxBadgeState) void {
    const out = execPermissionsSlash(gpa, io, st, badge, .perms, null) catch return;
    if (out.system_body) |b| gpa.free(b);
}

/// Executes `/perms`, `/afk [on|off]`, or `/guard [ask|auto|strict]` against `tau daemon`.
pub fn execPermissionsSlash(
    gpa: Allocator,
    io: std.Io,
    st: *chat.ChatState,
    badge: *SandboxBadgeState,
    kind: enum { perms, afk, guard },
    arg_opt: ?[]const u8,
) Allocator.Error!chat_stream.DaemonSlashOutcome {
    const path = try gpa.print("/sessions/{s}/permissions", .{st.session_id});
    defer gpa.free(path);

    var method: []const u8 = "GET";
    var body_owned: ?[]u8 = null;
    defer if (body_owned) |b| gpa.free(b);

    switch (kind) {
        .perms => {
            if (arg_opt) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t");
                if (std.mem.startsWith(u8, trimmed, "revoke ")) {
                    const cap = std.mem.trim(u8, trimmed["revoke ".len..], " \t");
                    if (cap.len > 0) {
                        method = "POST";
                        body_owned = try std.json.Stringify.valueAlloc(gpa, protocol.PermissionsUpdateRequest{ .revoke = cap }, .{ .emit_null_optional_fields = false });
                    }
                } else if (std.mem.startsWith(u8, trimmed, "grant ")) {
                    var rest = std.mem.trim(u8, trimmed["grant ".len..], " \t");
                    var persist_proj = false;
                    if (std.mem.startsWith(u8, rest, "--project ")) {
                        persist_proj = true;
                        rest = std.mem.trim(u8, rest["--project ".len..], " \t");
                    }
                    if (rest.len > 0) {
                        method = "POST";
                        body_owned = try std.json.Stringify.valueAlloc(gpa, protocol.PermissionsUpdateRequest{
                            .grant = rest,
                            .grant_project = persist_proj,
                        }, .{ .emit_null_optional_fields = false });
                    }
                }
            }
        },
        .afk => {
            const next_afk: bool = if (arg_opt) |a| blk: {
                const t = std.mem.trim(u8, a, " \t");
                if (std.ascii.eqlIgnoreCase(t, "on") or std.ascii.eqlIgnoreCase(t, "true") or std.mem.eql(u8, t, "1")) break :blk true;
                if (std.ascii.eqlIgnoreCase(t, "off") or std.ascii.eqlIgnoreCase(t, "false") or std.mem.eql(u8, t, "0")) break :blk false;
                break :blk !badge.afk;
            } else !badge.afk;
            method = "POST";
            body_owned = try std.json.Stringify.valueAlloc(gpa, protocol.PermissionsUpdateRequest{ .afk = next_afk }, .{ .emit_null_optional_fields = false });
        },
        .guard => {
            if (arg_opt) |a| {
                const t = std.mem.trim(u8, a, " \t");
                if (t.len > 0) {
                    method = "POST";
                    body_owned = try std.json.Stringify.valueAlloc(gpa, protocol.PermissionsUpdateRequest{ .guard = t }, .{ .emit_null_optional_fields = false });
                }
            }
        },
    }

    var resp = http.requestJson(gpa, io, st.endpoint, method, path, body_owned) catch
        return .{ .toast = "failed to update /permissions", .toast_level = .err };
    defer resp.deinit(gpa);
    if (resp.status != 200) {
        return .{ .toast = "permissions update rejected", .toast_level = .err, .system_body = try gpa.dupe(u8, resp.body) };
    }

    const PermsResp = struct {
        profile: []const u8 = "workspace",
        guard: []const u8 = "ask",
        afk: bool = false,
        text: []const u8 = "",
    };
    const parsed = std.json.parseFromSlice(PermsResp, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch
        return .{ .system_body = try gpa.dupe(u8, resp.body) };
    defer parsed.deinit();

    badge.update(parsed.value.profile, parsed.value.guard, parsed.value.afk);
    const toast_msg: []const u8 = switch (kind) {
        .afk => if (parsed.value.afk) "AFK mode enabled (elevations auto-denied)" else "AFK mode disabled",
        .guard => "guard policy updated",
        .perms => "loaded session permissions",
    };
    return .{
        .toast = toast_msg,
        .toast_level = .success,
        .system_body = if (kind == .perms) try gpa.dupe(u8, parsed.value.text) else null,
    };
}

/// Fetches `/sessions/:id/void` RAM & staleness metrics into `snap` (best-effort).
pub fn fetchVoidStatsInto(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []const u8,
    snap: *chat_stream.TelemetrySnapshot,
) void {
    const path = gpa.print("/sessions/{s}/void", .{session_id}) catch return;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, endpoint, "GET", path, null) catch return;
    defer resp.deinit(gpa);
    if (resp.status != 200) return;
    const VoidJson = struct {
        stats: ?struct {
            scratch_bytes: u64 = 0,
            media_bytes: u64 = 0,
            value_bindings: u32 = 0,
            stale_bindings: u32 = 0,
            group_count: u32 = 0,
        } = null,
    };
    const parsed = std.json.parseFromSlice(VoidJson, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    if (parsed.value.stats) |st| {
        snap.void_scratch_bytes = st.scratch_bytes;
        snap.void_media_bytes = st.media_bytes;
        snap.void_bindings = st.value_bindings;
        snap.void_stale_bindings = st.stale_bindings;
        snap.void_groups = st.group_count;
    }
}

/// Executes `/void` or `/void promote <scratch_path> [name]` against `tau daemon` (`#24`).
pub fn execVoidSlash(
    gpa: Allocator,
    io: std.Io,
    st: *chat.ChatState,
    arg_opt: ?[]const u8,
) Allocator.Error!chat_stream.DaemonSlashOutcome {
    if (arg_opt) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (std.mem.startsWith(u8, trimmed, "promote ")) {
            const rest = std.mem.trim(u8, trimmed["promote ".len..], " \t");
            const sp = std.mem.findAny(u8, rest, " \t");
            const src = if (sp) |i| rest[0..i] else rest;
            const name_opt: ?[]const u8 = if (sp) |i| blk: {
                const n = std.mem.trim(u8, rest[i + 1 ..], " \t");
                break :blk if (n.len > 0) n else null;
            } else null;
            const path = try gpa.print("/sessions/{s}/void/promote", .{st.session_id});
            defer gpa.free(path);
            const body = try std.json.Stringify.valueAlloc(gpa, .{
                .scratch_path = src,
                .name = name_opt,
            }, .{ .emit_null_optional_fields = false });
            defer gpa.free(body);
            var resp = http.requestJson(gpa, io, st.endpoint, "POST", path, body) catch
                return .{ .toast = "failed to promote /void/ script", .toast_level = .err };
            defer resp.deinit(gpa);
            if (resp.status != 200) return .{ .toast = "promote failed", .toast_level = .err, .system_body = try gpa.dupe(u8, resp.body) };
            return .{ .toast = "script promoted to .tau/scripts/", .toast_level = .success, .system_body = try gpa.dupe(u8, resp.body) };
        }
    }
    const path = try gpa.print("/sessions/{s}/void", .{st.session_id});
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, st.endpoint, "GET", path, null) catch
        return .{ .toast = "failed to query /void", .toast_level = .err };
    defer resp.deinit(gpa);
    const VoidResp = struct {
        summary: []const u8 = "",
        scratch: []const u8 = "",
        scripts: []const u8 = "",
        groups: []const u8 = "",
    };
    const parsed = std.json.parseFromSlice(VoidResp, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch
        return .{ .system_body = try gpa.dupe(u8, resp.body) };
    defer parsed.deinit();
    const v = parsed.value;
    const formatted = try gpa.print("{s}\n[scratch]\n{s}\n[scripts]\n{s}\n[groups]\n{s}", .{
        std.mem.trimEnd(u8, v.summary, "\n"),
        if (v.scratch.len > 0) std.mem.trimEnd(u8, v.scratch, "\n") else "(empty)",
        std.mem.trimEnd(u8, v.scripts, "\n"),
        if (v.groups.len > 0) std.mem.trimEnd(u8, v.groups, "\n") else "(none)",
    });
    return .{ .system_body = formatted };
}
