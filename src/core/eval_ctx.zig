//! Model-aware compaction primitives (`(ctx/status)` and `(ctx/compact {...})`),
//! bounded per-session context telemetry tracker, and append-only threshold nudges (`#36`).

const std = @import("std");
const protocol = @import("protocol");
const lisp = @import("lisp");
const eval_bridge = @import("eval_bridge.zig");

const Allocator = std.mem.Allocator;
const Value = lisp.Value;
const EvalError = lisp.EvalError;
const EvalContext = eval_bridge.EvalContext;

/// Soft context threshold (%) for first append-only compaction nudge.
pub const nudge_warn_pct: u64 = 70;
/// Urgent context threshold (%) for second append-only compaction nudge.
pub const nudge_urgent_pct: u64 = 85;
/// Safety-net threshold (%) triggering hardened automatic fallback compaction.
pub const auto_fallback_pct: u64 = 92;
/// Soft image count threshold triggering a compaction nudge (zero rolling KV invalidation).
pub const nudge_warn_images: usize = 6;
/// Urgent image count threshold triggering a compaction nudge.
pub const nudge_urgent_images: usize = 10;

/// Threshold tier crossed during a turn (monotonically advances until compaction resets it).
pub const NudgeTier = enum(u8) {
    none = 0,
    warn_70 = 1,
    urgent_85 = 2,
};

/// Snapshot of tracked per-session context usage.
pub const CtxMetrics = struct {
    prompt_tokens: u64 = 0,
    max_ctx: u64 = 0,
    compactions: u32 = 0,
    last_nudge_tier: NudgeTier = .none,

    /// Integer percentage `[0..100]` of `max_ctx` used (`0` when `max_ctx == 0`).
    pub fn usedPct(self: CtxMetrics) u64 {
        if (self.max_ctx == 0) return 0;
        return @min(@as(u64, 100), (self.prompt_tokens * 100) / self.max_ctx);
    }
};

const SessionCtxEntry = struct {
    session_id: []u8,
    metrics: CtxMetrics = .{},

    fn deinit(self: *SessionCtxEntry, gpa: Allocator) void {
        gpa.free(self.session_id);
    }
};

/// Bounded, thread-safe per-session context tracker (`<= 32` sessions) on `core.Engine`.
pub const SessionCtxTracker = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    entries: std.ArrayList(SessionCtxEntry) = .empty,

    const max_sessions: usize = 32;

    /// Initializes an empty context tracker.
    pub fn init(gpa: Allocator, io: std.Io) SessionCtxTracker {
        return .{ .gpa = gpa, .io = io };
    }

    /// Releases all tracked session entries.
    pub fn deinit(self: *SessionCtxTracker) void {
        self.mu.lockUncancelable(self.io);
        for (self.entries.items) |*e| e.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.mu.unlock(self.io);
    }

    /// Returns the latest metrics snapshot for `session_id`.
    pub fn snapshot(self: *SessionCtxTracker, session_id: []const u8) CtxMetrics {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.session_id, session_id)) return e.metrics;
        }
        return .{};
    }

    /// Updates latest prompt tokens and optional upstream `max_ctx` ceiling for `session_id`.
    pub fn recordUsage(self: *SessionCtxTracker, session_id: []const u8, prompt_tokens: u64, max_ctx_opt: ?u64) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.ensureLocked(session_id) catch return;
        if (prompt_tokens > 0) e.metrics.prompt_tokens = prompt_tokens;
        if (max_ctx_opt) |mc| {
            if (mc > 0) e.metrics.max_ctx = mc;
        }
    }

    /// Evaluates whether the session crossed into a higher compaction nudge tier (fires at most once per tier).
    pub fn checkAndAdvanceNudge(
        self: *SessionCtxTracker,
        session_id: []const u8,
        prompt_tokens: u64,
        max_ctx: u64,
        image_count: usize,
    ) ?NudgeTier {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.ensureLocked(session_id) catch return null;
        if (prompt_tokens > 0) e.metrics.prompt_tokens = prompt_tokens;
        if (max_ctx > 0) e.metrics.max_ctx = max_ctx;

        const pct = e.metrics.usedPct();
        const target: NudgeTier = if ((max_ctx > 0 and pct >= nudge_urgent_pct) or image_count >= nudge_urgent_images)
            .urgent_85
        else if ((max_ctx > 0 and pct >= nudge_warn_pct) or image_count >= nudge_warn_images)
            .warn_70
        else
            .none;

        if (@backingInt(target) > @backingInt(e.metrics.last_nudge_tier)) {
            e.metrics.last_nudge_tier = target;
            return target;
        }
        return null;
    }

    /// Records a completed compaction, resetting nudge tier and prompt token watermark.
    pub fn recordCompaction(self: *SessionCtxTracker, session_id: []const u8) u32 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.ensureLocked(session_id) catch return 1;
        e.metrics.compactions += 1;
        e.metrics.prompt_tokens = 0;
        e.metrics.last_nudge_tier = .none;
        return e.metrics.compactions;
    }

    /// Removes any tracked state for `session_id` (e.g. on session delete).
    pub fn remove(self: *SessionCtxTracker, session_id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.session_id, session_id)) {
                var removed = self.entries.swapRemove(i);
                removed.deinit(self.gpa);
                return;
            }
        }
    }

    fn ensureLocked(self: *SessionCtxTracker, session_id: []const u8) Allocator.Error!*SessionCtxEntry {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.session_id, session_id)) return e;
        }
        if (self.entries.items.len >= max_sessions) {
            var oldest = self.entries.orderedRemove(0);
            oldest.deinit(self.gpa);
        }
        const sid = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(sid);
        try self.entries.append(self.gpa, .{ .session_id = sid });
        return &self.entries.items[self.entries.items.len - 1];
    }
};

/// Image retention policy requested by `(ctx/compact {:keep-images ...})`.
pub const KeepImagesMode = union(enum) {
    none,
    last_1,
    all,
    explicit: [][]u8,

    /// Releases owned explicit image reference strings.
    pub fn deinit(self: *KeepImagesMode, gpa: Allocator) void {
        switch (self.*) {
            .explicit => |list| {
                for (list) |s| gpa.free(s);
                gpa.free(list);
            },
            else => {},
        }
    }

    /// Human-readable label for tool output and `/void/self/compaction`.
    pub fn label(self: KeepImagesMode) []const u8 {
        return switch (self) {
            .none => "none",
            .last_1 => "last-1",
            .all => "all",
            .explicit => "explicit",
        };
    }
};

/// Model-requested compaction staged during an `eval` call and committed atomically
/// by `Engine.runTurnWithClientBridge` once the current tool batch completes (preventing
/// orphan `tool` results while preserving 100% pre-compaction history in `/void/self/history/`).
pub const PendingCompact = struct {
    summary: []u8,
    keep_last: u32 = 0,
    keep_images: KeepImagesMode = .none,
    pin_vars: [][]u8 = &.{},

    /// Releases all owned buffers.
    pub fn deinit(self: *PendingCompact, gpa: Allocator) void {
        gpa.free(self.summary);
        self.keep_images.deinit(gpa);
        for (self.pin_vars) |v| gpa.free(v);
        if (self.pin_vars.len > 0) gpa.free(self.pin_vars);
    }
};

/// Formats the append-only 1-line threshold nudge appended to a tool output (`#36`).
pub fn formatNudgeFooterAlloc(
    gpa: Allocator,
    tier: NudgeTier,
    prompt_tokens: u64,
    max_ctx: u64,
    image_count: usize,
) Allocator.Error![]u8 {
    var pt_buf: [20]u8 = undefined;
    var mc_buf: [20]u8 = undefined;
    const pt_s = protocol.fmt.formatTokensCompact(&pt_buf, prompt_tokens);
    const mc_s = if (max_ctx > 0) protocol.fmt.formatTokensCompact(&mc_buf, max_ctx) else "?";
    const pct: u64 = if (max_ctx > 0) @min(@as(u64, 100), (prompt_tokens * 100) / max_ctx) else 0;
    const tag: []const u8 = if (tier == .urgent_85) "URGENT" else "notice";
    return gpa.print(
        "\n[ctx {s}: {d}% context ({s}/{s} tok, {d} images). At a clean breakpoint, call (ctx/compact {{:summary \"...\" :keep-images :last-1}}) in eval to reset context cleanly while keeping 100% KV cache until then.]",
        .{ tag, pct, pt_s, mc_s, image_count },
    );
}

/// Counts total images and user/assistant turns currently active on a linearized branch.
pub fn countBranchStats(nodes: []const protocol.SessionNode) struct { images: usize, turns: usize } {
    var imgs: usize = 0;
    var turns: usize = 0;
    for (nodes) |n| {
        imgs += n.images.len;
        if (n.kind == .user) turns += 1;
    }
    return .{ .images = imgs, .turns = turns };
}

/// Dispatches `(ctx/status)` and `(ctx/compact ...)` inside `eval`.
pub fn handleCtx(ctx: EvalContext, aa: Allocator, name: []const u8, args: []const Value) EvalError!Value {
    if (std.mem.eql(u8, name, "ctx/status")) return try handleCtxStatus(ctx, aa);
    if (std.mem.eql(u8, name, "ctx/compact")) return try handleCtxCompact(ctx, aa, args);
    return makeErr(aa, "unknown ctx/* function (available: ctx/status, ctx/compact)");
}

fn handleCtxStatus(ctx: EvalContext, aa: Allocator) EvalError!Value {
    const metrics = ctx.engine.ctx_tracker.snapshot(ctx.session_id);
    var images: usize = 0;
    var turns: usize = 0;
    if (ctx.engine.store.linearizeHead(ctx.session_id)) |*branch_val| {
        var branch = branch_val.*;
        defer branch.deinit();
        const st = countBranchStats(branch.nodes);
        images = st.images;
        turns = st.turns;
    } else |err| {
        std.log.scoped(.core).debug("ctx/status linearize skipped: {t}", .{err});
    }

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "prompt-tokens", .{ .int = @intCast(metrics.prompt_tokens) });
    m = try lisp.value.mapAssoc(aa, m, "max-ctx", .{ .int = @intCast(metrics.max_ctx) });
    m = try lisp.value.mapAssoc(aa, m, "pct", .{ .int = @intCast(metrics.usedPct()) });
    m = try lisp.value.mapAssoc(aa, m, "images", .{ .int = @intCast(images) });
    m = try lisp.value.mapAssoc(aa, m, "turns", .{ .int = @intCast(turns) });
    m = try lisp.value.mapAssoc(aa, m, "compactions", .{ .int = @intCast(metrics.compactions) });
    return .{ .map = m };
}

fn handleCtxCompact(ctx: EvalContext, aa: Allocator, args: []const Value) EvalError!Value {
    const slot = ctx.pending_compact orelse {
        return makeErr(aa, "ctx/compact is only available inside an active main session turn");
    };
    if (args.len != 1) {
        return makeErr(aa, "ctx/compact expects {:summary \"...\" :keep-last N :keep-images :none|:last-1|[...] :pin-vars ['v]}");
    }

    var summary_raw: []const u8 = "";
    var keep_last: u32 = 0;
    var keep_images: KeepImagesMode = .none;
    errdefer keep_images.deinit(ctx.gpa);
    var pin_vars_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (pin_vars_list.items) |v| ctx.gpa.free(v);
        pin_vars_list.deinit(ctx.gpa);
    }

    switch (args[0]) {
        .string => |s| summary_raw = std.mem.trim(u8, s, " \t\r\n"),
        .map => |mp| {
            if (lisp.value.mapGet(mp, "summary")) |sv| {
                if (sv == .string) summary_raw = std.mem.trim(u8, sv.string, " \t\r\n");
            }
            if (lisp.value.mapGet(mp, "keep-last") orelse lisp.value.mapGet(mp, "keep_last")) |kv| {
                if (kv == .int and kv.int >= 0) {
                    keep_last = @intCast(@min(kv.int, 6));
                } else {
                    return makeErr(aa, ":keep-last must be a non-negative integer (0..6)");
                }
            }
            if (lisp.value.mapGet(mp, "keep-images") orelse lisp.value.mapGet(mp, "keep_images")) |iv| {
                keep_images = try parseKeepImages(ctx.gpa, aa, iv) orelse {
                    return makeErr(aa, ":keep-images must be :none, :last-1, :all, or a vector of image refs/paths");
                };
            }
            if (lisp.value.mapGet(mp, "pin-vars") orelse lisp.value.mapGet(mp, "pin_vars")) |pv| {
                if (pv != .vec and pv != .list) return makeErr(aa, ":pin-vars must be a vector of symbols");
                const items = if (pv == .vec) pv.vec else pv.list;
                for (items) |it| {
                    const name_s: []const u8 = switch (it) {
                        .symbol => |s| s,
                        .keyword => |s| s,
                        .string => |s| s,
                        else => continue,
                    };
                    if (name_s.len == 0) continue;
                    try pin_vars_list.append(ctx.gpa, try ctx.gpa.dupe(u8, name_s));
                    if (pin_vars_list.items.len >= 16) break;
                }
            }
        },
        else => return makeErr(aa, "ctx/compact expects a map {:summary \"...\"} or summary string"),
    }

    if (summary_raw.len == 0) {
        return makeErr(aa, "ctx/compact requires a non-empty :summary string");
    }

    const summary_dup = try ctx.gpa.dupe(u8, summary_raw);
    errdefer ctx.gpa.free(summary_dup);
    const pin_owned = try pin_vars_list.toOwnedSlice(ctx.gpa);
    errdefer {
        for (pin_owned) |v| ctx.gpa.free(v);
        ctx.gpa.free(pin_owned);
    }

    if (slot.*) |*prev| prev.deinit(ctx.gpa);
    slot.* = .{
        .summary = summary_dup,
        .keep_last = keep_last,
        .keep_images = keep_images,
        .pin_vars = pin_owned,
    };

    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "staged", .{ .bool = true });
    m = try lisp.value.mapAssoc(aa, m, "keep-last", .{ .int = @intCast(keep_last) });
    m = try lisp.value.mapAssoc(aa, m, "keep-images", .{ .string = keep_images.label() });
    m = try lisp.value.mapAssoc(aa, m, "pin-vars", .{ .int = @intCast(pin_owned.len) });
    m = try lisp.value.mapAssoc(aa, m, "note", .{ .string = "compaction staged; commits atomically after this tool batch onto a fresh KV cache" });
    return .{ .map = m };
}

fn parseKeepImages(gpa: Allocator, aa: Allocator, v: Value) Allocator.Error!?KeepImagesMode {
    _ = aa;
    switch (v) {
        .keyword, .string => |s| {
            if (std.mem.eql(u8, s, "none")) return .none;
            if (std.mem.eql(u8, s, "last-1") or std.mem.eql(u8, s, "last_1")) return .last_1;
            if (std.mem.eql(u8, s, "all")) return .all;
            return null;
        },
        .vec, .list => |items| {
            var refs: std.ArrayList([]u8) = .empty;
            errdefer {
                for (refs.items) |r| gpa.free(r);
                refs.deinit(gpa);
            }
            for (items) |it| {
                const raw: ?[]const u8 = switch (it) {
                    .string => |s| s,
                    .image => |im| im.path,
                    .map => |mp| if (lisp.value.mapGet(mp, "path")) |pv| (if (pv == .string) pv.string else null) else null,
                    else => null,
                };
                if (raw) |r| {
                    if (r.len > 0) try refs.append(gpa, try gpa.dupe(u8, r));
                    if (refs.items.len >= 4) break;
                }
            }
            if (refs.items.len == 0) {
                refs.deinit(gpa);
                return .none;
            }
            return .{ .explicit = try refs.toOwnedSlice(gpa) };
        },
        else => return null,
    }
}

fn makeErr(aa: Allocator, msg: []const u8) EvalError!Value {
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = false });
    m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = msg });
    return .{ .map = m };
}

test "SessionCtxTracker advances nudge tiers once and resets on compaction (#36)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tracker = SessionCtxTracker.init(gpa, io);
    defer tracker.deinit();

    // Below 70% -> no nudge
    try std.testing.expect(tracker.checkAndAdvanceNudge("s-1", 60_000, 100_000, 2) == null);
    // Crossing 70% -> fires warn_70 once
    try std.testing.expectEqual(NudgeTier.warn_70, tracker.checkAndAdvanceNudge("s-1", 72_000, 100_000, 2).?);
    try std.testing.expect(tracker.checkAndAdvanceNudge("s-1", 78_000, 100_000, 3) == null);
    // Crossing 85% -> fires urgent_85 once
    try std.testing.expectEqual(NudgeTier.urgent_85, tracker.checkAndAdvanceNudge("s-1", 86_000, 100_000, 3).?);
    try std.testing.expect(tracker.checkAndAdvanceNudge("s-1", 90_000, 100_000, 4) == null);

    // Compaction resets tier and increments compaction count
    try std.testing.expectEqual(@as(u32, 1), tracker.recordCompaction("s-1"));
    const snap = tracker.snapshot("s-1");
    try std.testing.expectEqual(@as(u32, 1), snap.compactions);
    try std.testing.expectEqual(@as(u64, 0), snap.prompt_tokens);
    try std.testing.expectEqual(NudgeTier.none, snap.last_nudge_tier);

    // Image threshold also triggers warn_70 / urgent_85 without rolling KV invalidation
    try std.testing.expectEqual(NudgeTier.warn_70, tracker.checkAndAdvanceNudge("s-1", 10_000, 100_000, 6).?);
    try std.testing.expectEqual(NudgeTier.urgent_85, tracker.checkAndAdvanceNudge("s-1", 10_000, 100_000, 10).?);
}
