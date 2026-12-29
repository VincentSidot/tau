//! Thread-safe interactive elevation approval registry (`PendingApprovals`),
//! configurable waiting modes (`wait` | `timeout` | `deny`), session-scoped
//! resolution, and pending-list snapshots (`#26`, `#44`).

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Default approval wait timeout in milliseconds (`120 s`).
pub const default_approval_timeout_ms: u32 = 120_000;

/// Interactive user approval decision returned by `POST /sessions/:id/approve`.
pub const ApprovalDecision = enum {
    allow_once,
    allow_session,
    allow_project,
    deny,

    /// Parses wire decision string.
    pub fn parse(raw: []const u8) ?ApprovalDecision {
        if (std.mem.eql(u8, raw, "allow_once")) return .allow_once;
        if (std.mem.eql(u8, raw, "allow_session")) return .allow_session;
        if (std.mem.eql(u8, raw, "allow_project")) return .allow_project;
        if (std.mem.eql(u8, raw, "deny")) return .deny;
        return null;
    }
};

/// Per-turn approval waiting policy resolved from `TurnRequest` / `LoopStartRequest` (`#44`).
pub const ApprovalPolicy = struct {
    mode: protocol.ApprovalMode = .timeout,
    timeout_ms: u32 = default_approval_timeout_ms,

    /// Builds an `ApprovalPolicy` from optional request fields (defaults to `timeout` 120 s).
    pub fn fromRequest(approvals_opt: ?[]const u8, timeout_opt: ?u32) ApprovalPolicy {
        const mode: protocol.ApprovalMode = if (approvals_opt) |raw|
            protocol.ApprovalMode.parse(raw) orelse .timeout
        else
            .timeout;
        const tms: u32 = if (timeout_opt) |t| (if (t > 0) t else default_approval_timeout_ms) else default_approval_timeout_ms;
        return .{ .mode = mode, .timeout_ms = tms };
    }

    /// Returns the effective deadline in milliseconds, or `null` when `mode == .wait`.
    pub fn deadlineMs(self: ApprovalPolicy) ?u32 {
        return switch (self.mode) {
            .wait => null,
            .timeout => if (self.timeout_ms > 0) self.timeout_ms else default_approval_timeout_ms,
            .deny => 0,
        };
    }
};

/// How a pending approval wait terminated (`#44`).
pub const ApprovalOutcome = enum {
    decided,
    timed_out,
    cancelled,
};

/// Resolved approval decision + outcome + optional user denial explanation.
pub const ApprovalReply = struct {
    decision: ApprovalDecision = .deny,
    outcome: ApprovalOutcome = .decided,
    user_reason: []u8,

    /// Releases owned `user_reason`.
    pub fn deinit(self: *ApprovalReply, gpa: Allocator) void {
        gpa.free(self.user_reason);
    }
};

/// Owned snapshot of one pending approval for `GET /sessions/:id/approvals` (`#44`).
pub const OwnedPendingApproval = struct {
    approval_id: []u8,
    session_id: []u8,
    cmd: []u8,
    needs: []u8,
    reason: []u8,
    judge_verdict: ?[]u8 = null,
    age_ms: u64 = 0,
    timeout_ms: ?u32 = null,
    remaining_ms: ?u64 = null,

    /// Releases all owned strings.
    pub fn deinit(self: *OwnedPendingApproval, gpa: Allocator) void {
        gpa.free(self.approval_id);
        gpa.free(self.session_id);
        gpa.free(self.cmd);
        gpa.free(self.needs);
        gpa.free(self.reason);
        if (self.judge_verdict) |jv| gpa.free(jv);
    }
};

const PendingSlot = struct {
    id: []u8,
    session_id: []u8,
    cmd: []u8,
    needs: []u8,
    req_reason: []u8,
    judge_verdict: ?[]u8 = null,
    created_ns: i96 = 0,
    timeout_ms: ?u32 = null,
    resolved: bool = false,
    decision: ApprovalDecision = .deny,
    reason: []u8,

    fn deinit(self: *PendingSlot, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.session_id);
        gpa.free(self.cmd);
        gpa.free(self.needs);
        gpa.free(self.req_reason);
        if (self.judge_verdict) |jv| gpa.free(jv);
        gpa.free(self.reason);
    }
};

/// Thread-safe registry of in-flight interactive elevation approvals blocked on `std.Io.Condition`.
pub const PendingApprovals = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    next_seq: u64 = 1,
    slots: std.ArrayList(PendingSlot) = .empty,

    /// Initializes an empty approval waiter registry.
    pub fn init(gpa: Allocator, io: std.Io) PendingApprovals {
        return .{ .gpa = gpa, .io = io };
    }

    /// Cancels and releases all pending approval slots.
    pub fn deinit(self: *PendingApprovals) void {
        self.mu.lockUncancelable(self.io);
        for (self.slots.items) |*s| s.deinit(self.gpa);
        self.slots.deinit(self.gpa);
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Registers a new approval slot with full metadata and returns its unique `approval_id` (caller frees).
    pub fn registerFull(
        self: *PendingApprovals,
        session_id: []const u8,
        cmd: []const u8,
        needs: []const u8,
        req_reason: []const u8,
        judge_verdict: ?[]const u8,
        timeout_ms: ?u32,
    ) Allocator.Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const seq = self.next_seq;
        self.next_seq += 1;
        const id = try self.gpa.print("apr-{d}", .{seq});
        errdefer self.gpa.free(id);
        const id_slot = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(id_slot);
        const sid_dup = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(sid_dup);
        const cmd_dup = try self.gpa.dupe(u8, cmd);
        errdefer self.gpa.free(cmd_dup);
        const needs_dup = try self.gpa.dupe(u8, needs);
        errdefer self.gpa.free(needs_dup);
        const rreq_dup = try self.gpa.dupe(u8, req_reason);
        errdefer self.gpa.free(rreq_dup);
        const jv_dup: ?[]u8 = if (judge_verdict) |jv| try self.gpa.dupe(u8, jv) else null;
        errdefer if (jv_dup) |j| self.gpa.free(j);
        const empty_r = try self.gpa.dupe(u8, "");
        errdefer self.gpa.free(empty_r);
        try self.slots.append(self.gpa, .{
            .id = id_slot,
            .session_id = sid_dup,
            .cmd = cmd_dup,
            .needs = needs_dup,
            .req_reason = rreq_dup,
            .judge_verdict = jv_dup,
            .created_ns = std.Io.Clock.awake.now(self.io).nanoseconds,
            .timeout_ms = timeout_ms,
            .reason = empty_r,
        });
        return id;
    }

    /// Resolves `approval_id` for `session_id` from `POST /sessions/:id/approve` and wakes the waiting turn.
    /// Returns `false` if unknown, belonging to a different session, or already resolved (double answer -> 404).
    pub fn resolveForSession(
        self: *PendingApprovals,
        session_id: []const u8,
        approval_id: []const u8,
        decision: ApprovalDecision,
        reason: ?[]const u8,
    ) Allocator.Error!bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.slots.items) |*s| {
            if (std.mem.eql(u8, s.id, approval_id)) {
                if (!std.mem.eql(u8, s.session_id, session_id)) return false;
                if (s.resolved) return false;
                s.decision = decision;
                const rcopy = try self.gpa.dupe(u8, reason orelse "");
                self.gpa.free(s.reason);
                s.reason = rcopy;
                s.resolved = true;
                self.cond.broadcast(self.io);
                return true;
            }
        }
        return false;
    }

    /// Resolves `approval_id` without a session check (test helper compatibility).
    pub fn resolve(
        self: *PendingApprovals,
        approval_id: []const u8,
        decision: ApprovalDecision,
        reason: ?[]const u8,
    ) Allocator.Error!bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.slots.items) |*s| {
            if (std.mem.eql(u8, s.id, approval_id)) {
                if (s.resolved) return false;
                s.decision = decision;
                const rcopy = try self.gpa.dupe(u8, reason orelse "");
                self.gpa.free(s.reason);
                s.reason = rcopy;
                s.resolved = true;
                self.cond.broadcast(self.io);
                return true;
            }
        }
        return false;
    }

    /// Returns `true` if `approval_id` is currently registered and still unresolved (`#102`).
    pub fn isPending(self: *PendingApprovals, approval_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findSlotIdxLocked(approval_id)) |idx| {
            return !self.slots.items[idx].resolved;
        }
        return false;
    }

    /// Snapshots all currently pending (unresolved) approvals belonging to `session_id`.
    pub fn listForSession(self: *PendingApprovals, gpa: Allocator, session_id: []const u8) Allocator.Error![]OwnedPendingApproval {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        var out: std.ArrayList(OwnedPendingApproval) = .empty;
        errdefer {
            for (out.items) |*item| item.deinit(gpa);
            out.deinit(gpa);
        }

        for (self.slots.items) |s| {
            if (s.resolved or !std.mem.eql(u8, s.session_id, session_id)) continue;
            const age_ms: u64 = if (now_ns > s.created_ns)
                @intCast(@divTrunc(now_ns - s.created_ns, std.time.ns_per_ms))
            else
                0;
            const rem_ms: ?u64 = if (s.timeout_ms) |tms|
                (if (age_ms >= tms) 0 else @as(u64, tms) - age_ms)
            else
                null;

            const aid = try gpa.dupe(u8, s.id);
            errdefer gpa.free(aid);
            const sid = try gpa.dupe(u8, s.session_id);
            errdefer gpa.free(sid);
            const cmd = try gpa.dupe(u8, s.cmd);
            errdefer gpa.free(cmd);
            const needs = try gpa.dupe(u8, s.needs);
            errdefer gpa.free(needs);
            const rsn = try gpa.dupe(u8, s.req_reason);
            errdefer gpa.free(rsn);
            const jv: ?[]u8 = if (s.judge_verdict) |j| try gpa.dupe(u8, j) else null;
            errdefer if (jv) |j| gpa.free(j);

            try out.append(gpa, .{
                .approval_id = aid,
                .session_id = sid,
                .cmd = cmd,
                .needs = needs,
                .reason = rsn,
                .judge_verdict = jv,
                .age_ms = age_ms,
                .timeout_ms = s.timeout_ms,
                .remaining_ms = rem_ms,
            });
        }
        return out.toOwnedSlice(gpa);
    }

    /// Blocks until `approval_id` resolves, times out (`timeout_ms == null` waits indefinitely),
    /// or `cancel_flag` trips, then removes the slot.
    pub fn awaitDecision(
        self: *PendingApprovals,
        gpa: Allocator,
        approval_id: []const u8,
        timeout_ms: ?u32,
        cancel_flag: *const std.atomic.Value(bool),
    ) Allocator.Error!ApprovalReply {
        const start_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        const timeout_ns: ?i96 = if (timeout_ms) |tms| @as(i96, @intCast(tms)) * std.time.ns_per_ms else null;

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        while (!cancel_flag.load(.acquire)) {
            if (self.findSlotIdxLocked(approval_id)) |idx| {
                if (self.slots.items[idx].resolved) {
                    const dec = self.slots.items[idx].decision;
                    const r = try gpa.dupe(u8, self.slots.items[idx].reason);
                    var removed = self.slots.orderedRemove(idx);
                    removed.deinit(self.gpa);
                    return .{ .decision = dec, .outcome = .decided, .user_reason = r };
                }
            } else break;

            var slice_ms: i64 = 50;
            if (timeout_ns) |tns| {
                const elapsed_ns = std.Io.Clock.awake.now(self.io).nanoseconds - start_ns;
                if (elapsed_ns >= tns) break;
                const rem_ns = tns - elapsed_ns;
                slice_ms = @intCast(@min(@as(i96, 50), @max(@as(i96, 1), @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms))));
            }
            self.cond.waitTimeout(self.io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => break,
            };
        }
        if (self.findSlotIdxLocked(approval_id)) |idx| {
            var removed = self.slots.orderedRemove(idx);
            removed.deinit(self.gpa);
        }
        const cancelled = cancel_flag.load(.acquire);
        return .{
            .decision = .deny,
            .outcome = if (cancelled) .cancelled else .timed_out,
            .user_reason = try gpa.dupe(u8, if (cancelled) "cancelled" else "no answer before deadline"),
        };
    }

    fn findSlotIdxLocked(self: *const PendingApprovals, approval_id: []const u8) ?usize {
        for (self.slots.items, 0..) |s, i| {
            if (std.mem.eql(u8, s.id, approval_id)) return i;
        }
        return null;
    }
};
