//! Per-turn settings validation, storage, effective session-mode resolution,
//! and `ready` JSON serialization for `GET /sessions/:id/voice` (`#79`).
//!
//! Ensures spoken turns strictly respect `tool_mode`, `allowed_tools`,
//! `reasoning_effort`, and `branch` (with the same semantics as `TurnRequest`)
//! and never silently fall back to "all tools" on invalid input.

const std = @import("std");
const protocol = @import("protocol");
const core = @import("core");
const voice = @import("voice");
const daemon_mod = @import("root.zig");
const voice_features = @import("voice_features.zig");

const Allocator = std.mem.Allocator;

/// Validation error returned when a client sends an invalid `turn` object (`#79`).
pub const ParseError = error{
    OutOfMemory,
    BadTurnSettings,
};

/// Owned per-turn override settings configured on WebSocket `start` or `turn_settings`.
pub const TurnSettings = struct {
    tool_mode: ?[]u8 = null,
    allowed_tools: ?[][]u8 = null,
    reasoning_effort: ?[]u8 = null,
    branch: ?[]u8 = null,

    /// Releases all owned strings and arrays.
    pub fn deinit(self: *TurnSettings, gpa: Allocator) void {
        if (self.tool_mode) |tm| gpa.free(tm);
        if (self.allowed_tools) |list| {
            for (list) |item| gpa.free(item);
            gpa.free(list);
        }
        if (self.reasoning_effort) |re| gpa.free(re);
        if (self.branch) |br| gpa.free(br);
        self.* = .{};
    }

    /// Deep-clones `self` for safe snapshot handoff to a turn worker.
    pub fn clone(self: *const TurnSettings, gpa: Allocator) Allocator.Error!TurnSettings {
        var out: TurnSettings = .{};
        errdefer out.deinit(gpa);
        if (self.tool_mode) |tm| out.tool_mode = try gpa.dupe(u8, tm);
        if (self.allowed_tools) |list| {
            const copy = try gpa.alloc([]u8, list.len);
            var n: usize = 0;
            errdefer {
                for (copy[0..n]) |item| gpa.free(item);
                gpa.free(copy);
            }
            for (list, 0..) |item, i| {
                copy[i] = try gpa.dupe(u8, item);
                n = i + 1;
            }
            out.allowed_tools = copy;
        }
        if (self.reasoning_effort) |re| out.reasoning_effort = try gpa.dupe(u8, re);
        if (self.branch) |br| out.branch = try gpa.dupe(u8, br);
        return out;
    }

    /// Returns a read-only `[]const []const u8` view of `allowed_tools` if present.
    pub fn allowedToolsSlice(self: *const TurnSettings) ?[]const []const u8 {
        if (self.allowed_tools) |list| return list;
        return null;
    }

    /// Replaces only `reasoning_effort` in place, keeping all other limits intact (`#88`).
    pub fn setReasoningEffort(self: *TurnSettings, gpa: Allocator, re: []const u8) Allocator.Error!void {
        const dup = try gpa.dupe(u8, re);
        if (self.reasoning_effort) |old| gpa.free(old);
        self.reasoning_effort = dup;
    }
};

/// Returns `true` iff `tm` is a recognized `TurnRequest.tool_mode` value.
pub fn isValidToolMode(tm: []const u8) bool {
    return std.mem.eql(u8, tm, "auto") or
        std.mem.eql(u8, tm, "none") or
        std.mem.eql(u8, tm, "required");
}

/// Returns `true` iff `re` is a recognized `TurnRequest.reasoning_effort` value.
pub fn isValidReasoningEffort(re: []const u8) bool {
    return std.mem.eql(u8, re, "off") or
        std.mem.eql(u8, re, "none") or
        std.mem.eql(u8, re, "low") or
        std.mem.eql(u8, re, "medium") or
        std.mem.eql(u8, re, "high") or
        std.mem.eql(u8, re, "auto");
}

/// Strictly parses an optional `"turn"` field from a WebSocket control JSON object.
/// Rejects unknown `tool_mode`, non-array `allowed_tools`, non-string tool names,
/// invalid `reasoning_effort`, or non-string/empty `branch` with `error.BadTurnSettings`.
pub fn parseFromControlObject(gpa: Allocator, obj: std.json.ObjectMap, required: bool) ParseError!TurnSettings {
    const turn_val = obj.get("turn") orelse {
        if (required) return error.BadTurnSettings;
        return .{};
    };
    if (turn_val == .null) return if (required) error.BadTurnSettings else .{};
    if (turn_val != .object) return error.BadTurnSettings;

    const to = turn_val.object;
    var out: TurnSettings = .{};
    errdefer out.deinit(gpa);

    if (to.get("tool_mode")) |v| {
        switch (v) {
            .null => {},
            .string => |s| {
                if (!isValidToolMode(s)) return error.BadTurnSettings;
                out.tool_mode = try gpa.dupe(u8, s);
            },
            else => return error.BadTurnSettings,
        }
    }

    if (to.get("allowed_tools")) |v| {
        switch (v) {
            .null => {},
            .array => |arr| {
                const list = try gpa.alloc([]u8, arr.items.len);
                var n: usize = 0;
                errdefer {
                    for (list[0..n]) |item| gpa.free(item);
                    gpa.free(list);
                }
                for (arr.items, 0..) |elem, i| {
                    if (elem != .string or elem.string.len == 0) return error.BadTurnSettings;
                    list[i] = try gpa.dupe(u8, elem.string);
                    n = i + 1;
                }
                out.allowed_tools = list;
            },
            else => return error.BadTurnSettings,
        }
    }

    if (to.get("reasoning_effort")) |v| {
        switch (v) {
            .null => {},
            .string => |s| {
                if (!isValidReasoningEffort(s)) return error.BadTurnSettings;
                out.reasoning_effort = try gpa.dupe(u8, s);
            },
            else => return error.BadTurnSettings,
        }
    }

    if (to.get("branch")) |v| {
        switch (v) {
            .null => {},
            .string => |s| {
                if (s.len == 0) return error.BadTurnSettings;
                out.branch = try gpa.dupe(u8, s);
            },
            else => return error.BadTurnSettings,
        }
    }

    return out;
}

/// Parsed WebSocket control message fields (borrowed from the parsed `std.json.Value` tree).
pub const ControlMsg = struct {
    type: []const u8 = "",
    lang: ?[]const u8 = null,
    voice: ?[]const u8 = null,
    effect: ?[]const u8 = null,
    hands_free: ?bool = null,
    approvals: ?[]const u8 = null,
    speed: ?f32 = null,
    thinking: ?[]const u8 = null,
    announce: ?bool = null,
    on: ?bool = null,
    ms: ?u64 = null,
};

/// Extracts typed control fields from a validated JSON object without re-parsing.
pub fn extractControlMsg(obj: std.json.ObjectMap) ControlMsg {
    var out: ControlMsg = .{};
    if (obj.get("type")) |v| if (v == .string) {
        out.type = v.string;
    };
    if (obj.get("lang")) |v| if (v == .string) {
        out.lang = v.string;
    };
    if (obj.get("voice")) |v| if (v == .string) {
        out.voice = v.string;
    };
    if (obj.get("effect")) |v| if (v == .string) {
        out.effect = v.string;
    };
    if (obj.get("hands_free")) |v| if (v == .bool) {
        out.hands_free = v.bool;
    };
    if (obj.get("approvals")) |v| if (v == .string) {
        out.approvals = v.string;
    };
    if (obj.get("speed")) |v| switch (v) {
        .float => |f| out.speed = @floatCast(f),
        .integer => |i| out.speed = @floatFromInt(i),
        else => {},
    };
    if (obj.get("thinking")) |v| if (v == .string) {
        out.thinking = v.string;
    };
    if (obj.get("announce")) |v| if (v == .bool) {
        out.announce = v.bool;
    };
    if (obj.get("on")) |v| if (v == .bool) {
        out.on = v.bool;
    };
    if (obj.get("ms")) |v| switch (v) {
        .integer => |i| if (i >= 0) {
            out.ms = @intCast(i);
        },
        .float => |f| if (f >= 0 and std.math.isFinite(f)) {
            out.ms = @intFromFloat(f);
        },
        else => {},
    };
    return out;
}

/// Returns `true` when session `sid` already carries a spoken voice persona
/// (either `mode == "voice"` or a position-0 system prompt containing the spoken persona),
/// so `spoken_turn_note` is not attached a second time (`#82`).
pub fn sessionHasSpokenPersona(d: *daemon_mod.Daemon, sid: []const u8) bool {
    var refs = d.engine.store.loadRefs(sid) catch return false;
    defer refs.deinit();
    if (refs.refs.mode) |mid| {
        if (std.ascii.eqlIgnoreCase(mid, "voice")) return true;
    }
    var lin = d.engine.store.linearizeHead(sid) catch return false;
    defer lin.deinit();
    for (lin.nodes) |node| {
        if (node.kind == .system) {
            const sys = node.content orelse "";
            if (std.mem.find(u8, sys, voice.voices.default_voice_persona) != null or
                std.mem.find(u8, sys, "assistant vocal") != null or
                std.mem.find(u8, sys, "hands-free voice assistant") != null)
            {
                return true;
            }
            break;
        }
    }
    return false;
}

/// Appends the complete `{"type":"ready","voices":[...],"voice":"...","effect":"...","turn":{...}}`
/// JSON frame reflecting the effective turn settings in force (override > session mode > default).
pub fn appendReadyFrameJson(
    d: *daemon_mod.Daemon,
    gpa: Allocator,
    out: *std.ArrayList(u8),
    sid: []const u8,
    voice_name: []const u8,
    effect: voice.robot.VoiceEffect,
    override: *const TurnSettings,
) Allocator.Error!void {
    // Resolve effective turn settings identically to `core.Engine.runTurnWithClientBridge`.
    var refs_opt: ?@import("store").OwnedRefs = d.engine.store.loadRefs(sid) catch null;
    defer if (refs_opt) |*r| r.deinit();

    var owned_mode: ?core.modes_mod.OwnedMode = null;
    defer if (owned_mode) |*om| om.deinit();
    var owned_profile: ?core.modes_mod.OwnedProfile = null;
    defer if (owned_profile) |*op| op.deinit();

    if (refs_opt) |refs_val| {
        if (refs_val.refs.mode) |mid| {
            owned_mode = core.modes_mod.getMode(gpa, d.io, d.engine.tools_reg.global_config_dir, mid) catch null;
        }
        if (refs_val.refs.profile) |pid| {
            owned_profile = core.modes_mod.getProfile(gpa, d.io, d.engine.tools_reg.global_config_dir, refs_val.refs.model, pid) catch null;
        }
    }

    const eff = core.modes_mod.resolveTurnParams(
        .{
            .content = "",
            .tool_mode = override.tool_mode,
            .allowed_tools = override.allowedToolsSlice(),
            .reasoning_effort = override.reasoning_effort,
            .branch = override.branch,
        },
        if (owned_profile) |op| op.profile else null,
        if (owned_mode) |om| om.mode else null,
    );
    const is_priv = protocol.isPrivateSessionId(sid);
    var cfg_opt: ?@import("tools").config.LoadedConfig = if (refs_opt) |r|
        d.engine.tools_reg.loadConfig(gpa, r.refs.cwd) catch null
    else
        null;
    defer if (cfg_opt) |*c| c.deinit();

    var filtered_allowed: std.ArrayList([]const u8) = .empty;
    defer filtered_allowed.deinit(gpa);
    var eff_tool_mode: []const u8 = eff.tool_mode orelse "auto";
    var eff_allowed: ?[]const []const u8 = eff.allowed_tools;
    if (eff.allowed_tools) |list| {
        if (!std.ascii.eqlIgnoreCase(eff_tool_mode, "none")) {
            for (list) |name| {
                if (is_priv and core.tool_dispatch.isPrivateBlockedTool(name)) continue;
                if (std.mem.startsWith(u8, name, "mcp_")) {
                    if (cfg_opt) |cfg| {
                        if (!hasConfiguredDirectMcpForTool(cfg.mcp_servers, name)) continue;
                    }
                }
                try filtered_allowed.append(gpa, name);
            }
            eff_allowed = filtered_allowed.items;
            if (filtered_allowed.items.len == 0) eff_tool_mode = "none";
        }
    }
    const eff_branch: ?[]const u8 = override.branch orelse (if (refs_opt) |r| r.refs.active_branch else null);

    const offered = try d.voice_catalog.snapshotOffered(d.gpa, gpa, d.io, d.config.global_config_dir);
    defer voice.voices.freeVoiceEntries(gpa, offered);

    try out.appendSlice(gpa, "{\"type\":\"ready\",\"voices\":");
    const voices_json = try std.json.Stringify.valueAlloc(gpa, offered, .{});
    defer gpa.free(voices_json);
    try out.appendSlice(gpa, voices_json);
    try out.appendSlice(gpa, ",\"voice\":");
    try protocol.appendJsonString(gpa, out, voice_name);
    try out.appendSlice(gpa, ",\"effect\":");
    try protocol.appendJsonString(gpa, out, effect.wireName());

    try out.appendSlice(gpa, ",\"turn\":{\"tool_mode\":");
    try protocol.appendJsonString(gpa, out, eff_tool_mode);
    try out.appendSlice(gpa, ",\"allowed_tools\":");
    if (eff_allowed) |list| {
        try out.append(gpa, '[');
        for (list, 0..) |name, i| {
            if (i > 0) try out.append(gpa, ',');
            try protocol.appendJsonString(gpa, out, name);
        }
        try out.append(gpa, ']');
    } else {
        try out.appendSlice(gpa, "null");
    }
    if (eff.reasoning_effort) |re| {
        try out.appendSlice(gpa, ",\"reasoning_effort\":");
        try protocol.appendJsonString(gpa, out, re);
    }
    if (eff_branch) |br| {
        try out.appendSlice(gpa, ",\"branch\":");
        try protocol.appendJsonString(gpa, out, br);
    }
    try out.appendSlice(gpa, "}}");
}

fn hasConfiguredDirectMcpForTool(servers: []const @import("tools").config.McpServerSpec, tool_name: []const u8) bool {
    if (!std.mem.startsWith(u8, tool_name, "mcp_")) return true;
    const rest = tool_name["mcp_".len..];
    for (servers) |srv| {
        if (srv.mode == .eval) continue;
        if (std.mem.startsWith(u8, rest, srv.name) and rest.len > srv.name.len and rest[srv.name.len] == '_') {
            return true;
        }
    }
    return false;
}

/// Refcounted tap bridging a detached `SessionRun` worker thread to `VoiceSession`
/// so dropping the WebSocket detaches speech cleanly while the run finishes writing (`#77`).
pub const VoiceTap = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    ref_count: std.atomic.Value(u32) = .init(2),
    detached: bool = false,
    finished: bool = false,
    cb: voice.backend.TurnCallback,
    /// Optional active voice WebSocket receiving `{"type":"progress",...}` frames live (`#100`).
    progress_conn: ?*voice_features.ActiveVoiceConn = null,

    /// Allocates a new refcounted tap with initial refcount 2 (caller + run worker).
    pub fn create(
        gpa: Allocator,
        io: std.Io,
        cb: voice.backend.TurnCallback,
        progress_conn: ?*voice_features.ActiveVoiceConn,
    ) Allocator.Error!*VoiceTap {
        const self = try gpa.create(VoiceTap);
        self.* = .{ .gpa = gpa, .io = io, .cb = cb, .progress_conn = progress_conn };
        return self;
    }

    /// Decrements the refcount and frees the tap when the last holder releases it.
    pub fn release(self: *VoiceTap) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.gpa.destroy(self);
        }
    }

    /// Wraps `self` as a `core.EventSink` forwarding turn events while attached.
    pub fn asEventSink(self: *VoiceTap) core.EventSink {
        return .{ .ctx = self, .emitFn = onEvent };
    }

    fn onEvent(raw: *anyopaque, ev: protocol.TurnEvent) void {
        const self: *VoiceTap = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        const attached = !self.detached;
        const conn = if (attached) self.progress_conn else null;
        if (attached) self.cb.onEventFn(self.cb.ctx, ev);
        self.mu.unlock(self.io);

        if (ev.type == .progress) {
            if (conn) |c| {
                if (std.json.Stringify.valueAlloc(self.gpa, ev, .{ .emit_null_optional_fields = false }) catch null) |json| {
                    defer self.gpa.free(json);
                    _ = c.sendText(json);
                }
            }
        }
    }

    /// Completion callback invoked by the detached `SessionRun` worker thread.
    pub fn onRunDone(raw: *anyopaque) void {
        const self: *VoiceTap = @ptrCast(@alignCast(raw));
        self.mu.lockUncancelable(self.io);
        self.finished = true;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
        self.release();
    }
};

test "#79: parseFromControlObject validates tool_mode, allowed_tools, reasoning_effort, and branch strictly" {
    const gpa = std.testing.allocator;

    // Valid full turn object
    var p1 = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"type\":\"start\",\"turn\":{\"tool_mode\":\"auto\",\"allowed_tools\":[\"mcp_kerr_knowledge\"],\"reasoning_effort\":\"low\",\"branch\":\"main\"}}",
        .{},
    );
    defer p1.deinit();
    var ts1 = try parseFromControlObject(gpa, p1.value.object, false);
    defer ts1.deinit(gpa);
    try std.testing.expectEqualStrings("auto", ts1.tool_mode.?);
    try std.testing.expectEqual(@as(usize, 1), ts1.allowed_tools.?.len);
    try std.testing.expectEqualStrings("mcp_kerr_knowledge", ts1.allowed_tools.?[0]);
    try std.testing.expectEqualStrings("low", ts1.reasoning_effort.?);
    try std.testing.expectEqualStrings("main", ts1.branch.?);

    // Invalid tool_mode
    var p_bad_mode = try std.json.parseFromSlice(std.json.Value, gpa, "{\"type\":\"start\",\"turn\":{\"tool_mode\":\"everything\"}}", .{});
    defer p_bad_mode.deinit();
    try std.testing.expectError(error.BadTurnSettings, parseFromControlObject(gpa, p_bad_mode.value.object, false));

    // allowed_tools not a list
    var p_bad_list = try std.json.parseFromSlice(std.json.Value, gpa, "{\"type\":\"start\",\"turn\":{\"allowed_tools\":\"bash\"}}", .{});
    defer p_bad_list.deinit();
    try std.testing.expectError(error.BadTurnSettings, parseFromControlObject(gpa, p_bad_list.value.object, false));

    // allowed_tools list containing non-string
    var p_bad_elem = try std.json.parseFromSlice(std.json.Value, gpa, "{\"type\":\"start\",\"turn\":{\"allowed_tools\":[42]}}", .{});
    defer p_bad_elem.deinit();
    try std.testing.expectError(error.BadTurnSettings, parseFromControlObject(gpa, p_bad_elem.value.object, false));

    // turn_settings missing required turn field
    var p_missing = try std.json.parseFromSlice(std.json.Value, gpa, "{\"type\":\"turn_settings\"}", .{});
    defer p_missing.deinit();
    try std.testing.expectError(error.BadTurnSettings, parseFromControlObject(gpa, p_missing.value.object, true));
}
