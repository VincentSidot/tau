//! Calibrated shell-elevation judge client (`POST /v1/judge`, `neutrino#141`),
//! per-session 3-scope permissions pool (`SessionPermPool`), thread-safe interactive
//! `PendingApprovals` waiter (`std.Io.Condition`), and sandboxed `bash` elevation gate (`#26`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");
const core = @import("root.zig");

const Allocator = std.mem.Allocator;
const perms = tools.permissions;

/// Verdict returned by `neutrino` `POST /v1/judge`.
pub const Verdict = enum {
    allow,
    deny,
    uncertain,

    /// Parses `"ALLOW"`, `"DENY"`, or `"UNCERTAIN"`.
    pub fn parse(raw: []const u8) Verdict {
        if (std.ascii.eqlIgnoreCase(raw, "ALLOW")) return .allow;
        if (std.ascii.eqlIgnoreCase(raw, "DENY")) return .deny;
        return .uncertain;
    }

    /// Wire uppercase label.
    pub fn label(self: Verdict) []const u8 {
        return switch (self) {
            .allow => "ALLOW",
            .deny => "DENY",
            .uncertain => "UNCERTAIN",
        };
    }
};

/// Parsed response from `POST /v1/judge` (`neutrino#141`).
pub const JudgeResponse = struct {
    verdict: Verdict = .uncertain,
    confidence: f64 = 0.0,
    reason: []u8,
    human_only: bool = false,
    obfuscated: bool = false,

    /// Releases owned `reason` string.
    pub fn deinit(self: *JudgeResponse, gpa: Allocator) void {
        gpa.free(self.reason);
    }
};

/// Calls `neutrino` `POST /v1/judge` with trusted (`user_goal`, `policy`) vs untrusted
/// (`cmd`, `needs`, `reason`) separation (`neutrino#141`).
pub fn callJudge(
    gpa: Allocator,
    client: llm.Client,
    user_goal: []const u8,
    policy_str: []const u8,
    cmd: []const u8,
    needs: []const []const u8,
    reason: []const u8,
) Allocator.Error!JudgeResponse {
    const payload = try std.json.Stringify.valueAlloc(gpa, .{
        .user_goal = user_goal,
        .cmd = cmd,
        .need = needs,
        .reason = reason,
        .policy = policy_str,
        .explain_deny = true,
    }, .{});
    defer gpa.free(payload);

    const raw = client.postJudge(gpa, payload) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .verdict = .uncertain,
            .reason = try gpa.dupe(u8, "judge endpoint unavailable"),
        },
    };
    defer gpa.free(raw);

    const WireResp = struct {
        verdict: []const u8 = "UNCERTAIN",
        confidence: f64 = 0.0,
        reason: []const u8 = "",
        human_only: bool = false,
        obfuscated: bool = false,
    };
    const parsed = std.json.parseFromSlice(WireResp, gpa, raw, .{ .ignore_unknown_fields = true }) catch {
        return .{
            .verdict = .uncertain,
            .reason = try gpa.dupe(u8, "malformed judge response"),
        };
    };
    defer parsed.deinit();

    var v = Verdict.parse(parsed.value.verdict);
    // Local defense-in-depth: never honor ALLOW when human_only or obfuscated is flagged.
    if (v == .allow and (parsed.value.human_only or parsed.value.obfuscated)) {
        v = .uncertain;
    }
    return .{
        .verdict = v,
        .confidence = parsed.value.confidence,
        .reason = try gpa.dupe(u8, parsed.value.reason),
        .human_only = parsed.value.human_only,
        .obfuscated = parsed.value.obfuscated,
    };
}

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

/// Resolved approval decision + optional user denial explanation.
pub const ApprovalReply = struct {
    decision: ApprovalDecision = .deny,
    user_reason: []u8,

    /// Releases owned `user_reason`.
    pub fn deinit(self: *ApprovalReply, gpa: Allocator) void {
        gpa.free(self.user_reason);
    }
};

const PendingSlot = struct {
    id: []u8,
    resolved: bool = false,
    decision: ApprovalDecision = .deny,
    reason: []u8,

    fn deinit(self: *PendingSlot, gpa: Allocator) void {
        gpa.free(self.id);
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

    /// Registers a new approval slot and returns its unique `approval_id` (caller frees).
    pub fn register(self: *PendingApprovals) Allocator.Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const seq = self.next_seq;
        self.next_seq += 1;
        const id = try self.gpa.print("apr-{d}", .{seq});
        errdefer self.gpa.free(id);
        const id_slot = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(id_slot);
        const empty_r = try self.gpa.dupe(u8, "");
        errdefer self.gpa.free(empty_r);
        try self.slots.append(self.gpa, .{ .id = id_slot, .reason = empty_r });
        return id;
    }

    /// Resolves `approval_id` from `POST /sessions/:id/approve` and wakes the waiting turn.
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

    /// Blocks until `approval_id` resolves, times out, or `cancel_flag` trips, then removes the slot.
    pub fn awaitDecision(
        self: *PendingApprovals,
        gpa: Allocator,
        approval_id: []const u8,
        timeout_ms: u64,
        cancel_flag: *const std.atomic.Value(bool),
    ) Allocator.Error!ApprovalReply {
        const start_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        const timeout_ns: i96 = @as(i96, @intCast(timeout_ms)) * std.time.ns_per_ms;

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        while (!cancel_flag.load(.acquire)) {
            if (self.findSlotIdxLocked(approval_id)) |idx| {
                if (self.slots.items[idx].resolved) {
                    const dec = self.slots.items[idx].decision;
                    const r = try gpa.dupe(u8, self.slots.items[idx].reason);
                    var removed = self.slots.orderedRemove(idx);
                    removed.deinit(self.gpa);
                    return .{ .decision = dec, .user_reason = r };
                }
            } else break;

            const elapsed_ns = std.Io.Clock.awake.now(self.io).nanoseconds - start_ns;
            if (elapsed_ns >= timeout_ns) break;
            const rem_ns = timeout_ns - elapsed_ns;
            const slice_ms: i64 = @intCast(@min(@as(i96, 50), @max(@as(i96, 1), @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms))));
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
        return .{
            .decision = .deny,
            .user_reason = try gpa.dupe(u8, if (cancel_flag.load(.acquire)) "cancelled" else "approval timed out"),
        };
    }

    fn findSlotIdxLocked(self: *const PendingApprovals, approval_id: []const u8) ?usize {
        for (self.slots.items, 0..) |s, i| {
            if (std.mem.eql(u8, s.id, approval_id)) return i;
        }
        return null;
    }
};

const SessionPermEntry = struct {
    session_id: []u8,
    set: perms.PermissionSet,
    escalations: std.ArrayList([]u8) = .empty,
    /// Tracks whether the model was last informed that `guard == .disabled`, so
    /// toggling `disabled` on <-> off emits a single append-only notice on the next turn
    /// (zero KV prefix invalidation; no noise if cycled back before sending a turn).
    last_notified_disabled: bool = false,

    fn deinit(self: *SessionPermEntry, gpa: Allocator) void {
        gpa.free(self.session_id);
        self.set.deinit(gpa);
        for (self.escalations.items) |k| gpa.free(k);
        self.escalations.deinit(gpa);
    }

    fn hasEscalated(self: *const SessionPermEntry, key: []const u8) bool {
        for (self.escalations.items) |k| {
            if (std.mem.eql(u8, k, key)) return true;
        }
        return false;
    }
};

/// Bounded per-session `PermissionSet` + 1-max escalation tracker owned by `core.Engine`.
pub const SessionPermPool = struct {
    gpa: Allocator,
    io: std.Io,
    global_config_dir: ?[]u8 = null,
    mu: std.Io.Mutex = .init,
    entries: std.ArrayList(SessionPermEntry) = .empty,

    /// Initializes the session permission pool.
    pub fn init(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8) Allocator.Error!SessionPermPool {
        return .{
            .gpa = gpa,
            .io = io,
            .global_config_dir = if (global_config_dir) |g| try gpa.dupe(u8, g) else null,
        };
    }

    /// Releases all per-session permission states.
    pub fn deinit(self: *SessionPermPool) void {
        for (self.entries.items) |*e| e.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        if (self.global_config_dir) |g| self.gpa.free(g);
    }

    /// Formats `/void/self/permissions` text for `session_id` (lazily loading global + project `.zon`).
    pub fn formatPermissionsAlloc(self: *SessionPermPool, gpa: Allocator, session_id: []const u8, cwd: []const u8) Allocator.Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);
        return e.set.formatVoidPermissionsAlloc(gpa);
    }

    /// Returns current `(profile, guard, afk)` status flags for `session_id`.
    pub fn statusFlags(self: *SessionPermPool, session_id: []const u8, cwd: []const u8) Allocator.Error!struct {
        profile: tools.sandbox.SandboxProfile,
        guard: perms.GuardMode,
        afk: bool,
    } {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);
        return .{ .profile = e.set.profile, .guard = e.set.guard, .afk = e.set.afk };
    }

    /// Updates `afk`, `guard`, grants, or revokes a session capability for `session_id` (`#26`, `#40`).
    pub fn updateSettings(
        self: *SessionPermPool,
        session_id: []const u8,
        cwd: []const u8,
        afk_opt: ?bool,
        guard_opt: ?perms.GuardMode,
        revoke_opt: ?[]const u8,
        grant_opt: ?[]const u8,
        grant_project: bool,
    ) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);
        if (afk_opt) |af| e.set.afk = af;
        if (guard_opt) |g| e.set.guard = g;
        if (revoke_opt) |rev| _ = e.set.revokeSession(self.gpa, rev);
        if (grant_opt) |gr| {
            const trimmed = std.mem.trim(u8, gr, " \t\r\n");
            if (trimmed.len > 0 and !perms.isControlPlaneTarget(trimmed)) {
                try e.set.grantSession(self.gpa, trimmed);
                if (grant_project) {
                    _ = try e.set.grantProject(self.gpa, self.io, cwd, trimmed);
                }
            }
        }
    }

    /// Returns a 1-line append-only system notice when `guard == .disabled` transitioned
    /// on <-> off since the previous turn (or `null` when unchanged). Preserves KV prefix.
    pub fn consumeGuardTransitionNoticeAlloc(
        self: *SessionPermPool,
        gpa: Allocator,
        session_id: []const u8,
        cwd: []const u8,
    ) Allocator.Error!?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);
        const now_disabled = e.set.guard == .disabled;
        if (now_disabled == e.last_notified_disabled) return null;
        e.last_notified_disabled = now_disabled;
        if (now_disabled) {
            return try gpa.dupe(
                u8,
                "[system notice: permission guard is now DISABLED — sandbox and workspace file checks are off; bash/read/edit run unrestricted without elevation until re-enabled]",
            );
        }
        return try gpa.print(
            "[system notice: permission guard is now RE-ENABLED (mode={s}, profile={s}) — sandbox and workspace confinement are active again; inspect /void/self/permissions]",
            .{ e.set.guard.label(), e.set.profile.name() },
        );
    }

    /// Records a session or project grant for `needs` after user approval (broadening
    /// nested single-file `fs:ro/rw` paths to their parent directory to eliminate nagging, `#40`).
    pub fn recordGrant(
        self: *SessionPermPool,
        session_id: []const u8,
        cwd: []const u8,
        needs: []const []const u8,
        persist_project: bool,
    ) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);
        for (needs) |n| {
            const broadened = try perms.broadenNeedForGrant(self.gpa, n);
            defer self.gpa.free(broadened);
            try e.set.grantSession(self.gpa, broadened);
            if (persist_project) {
                _ = try e.set.grantProject(self.gpa, self.io, cwd, broadened);
            }
        }
    }

    /// Evaluates requested `needs` under `session_id`'s merged 3-scope permissions,
    /// checks 1-max escalation state, and builds the projected `SandboxPolicy` into `aa`.
    pub fn inspectElevation(
        self: *SessionPermPool,
        aa: Allocator,
        session_id: []const u8,
        cwd: []const u8,
        tmp_dir: []const u8,
        cmd: []const u8,
        needs: []const []const u8,
        escalate: bool,
    ) Allocator.Error!struct {
        decision: perms.NeedDecision,
        guard: perms.GuardMode,
        afk: bool,
        profile: tools.sandbox.SandboxProfile,
        already_escalated: bool,
        base_policy: tools.sandbox.SandboxPolicy,
    } {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);

        var worst: perms.NeedDecision = .allowed;
        for (needs) |n| {
            const d = e.set.evaluateNeed(n);
            if (d == .hard_denied) {
                worst = .hard_denied;
                break;
            }
            if (d == .human_only) {
                worst = .human_only;
            } else if (d == .needs_approval and worst == .allowed) {
                worst = .needs_approval;
            }
        }
        var already_esc = false;
        if (escalate and needs.len > 0) {
            const esc_key = try self.gpa.print("{s}|{s}", .{ cmd, needs[0] });
            defer self.gpa.free(esc_key);
            if (e.hasEscalated(esc_key)) {
                already_esc = true;
            } else {
                const dup = try self.gpa.dupe(u8, esc_key);
                errdefer self.gpa.free(dup);
                try e.escalations.append(self.gpa, dup);
            }
        }
        const pol = try e.set.buildSandboxPolicy(aa, cwd, tmp_dir, &.{});
        return .{
            .decision = worst,
            .guard = e.set.guard,
            .afk = e.set.afk,
            .profile = e.set.profile,
            .already_escalated = already_esc,
            .base_policy = pol,
        };
    }

    /// Builds an elevated `SandboxPolicy` including `extra_needs` in `aa`.
    pub fn buildElevatedPolicy(
        self: *SessionPermPool,
        aa: Allocator,
        session_id: []const u8,
        cwd: []const u8,
        tmp_dir: []const u8,
        extra_needs: []const []const u8,
    ) Allocator.Error!tools.sandbox.SandboxPolicy {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);
        return e.set.buildSandboxPolicy(aa, cwd, tmp_dir, extra_needs);
    }

    /// Removes and frees any cached permission entry for `session_id` (e.g. on session delete).
    pub fn remove(self: *SessionPermPool, session_id: []const u8) void {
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

    fn ensureLocked(self: *SessionPermPool, session_id: []const u8, cwd: []const u8) Allocator.Error!*SessionPermEntry {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.session_id, session_id)) return e;
        }
        if (self.entries.items.len >= 32) {
            var oldest = self.entries.orderedRemove(0);
            oldest.deinit(self.gpa);
        }
        const sid_dup = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(sid_dup);
        var set = try perms.PermissionSet.loadMerged(self.gpa, self.io, self.global_config_dir, cwd);
        errdefer set.deinit(self.gpa);
        try self.entries.append(self.gpa, .{
            .session_id = sid_dup,
            .set = set,
            .last_notified_disabled = set.guard == .disabled,
        });
        return &self.entries.items[self.entries.items.len - 1];
    }
};

/// Executes a `bash` tool call under `SessionPermPool` + kernel sandbox + optional
/// `elevation` resolution (`POST /v1/judge` in `.auto` mode, interactive `approval_required`
/// SSE event, AFK structured refusal, and `approvals.jsonl` audit logging).
pub fn executeSandboxedBash(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    session_cwd: []const u8,
    user_goal: []const u8,
    args_json: []const u8,
    client: llm.Client,
    sink: ?core.EventSink,
    cancel_flag: *const std.atomic.Value(bool),
) Allocator.Error!tools.ToolResult {
    const ElevObj = struct {
        need: []const []const u8 = &.{},
        reason: []const u8 = "",
        escalate: bool = false,
    };
    const BashElevArgs = struct {
        cmd: []const u8 = "",
        elevation: ?ElevObj = null,
    };
    const parsed = std.json.parseFromSlice(BashElevArgs, gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
        return engine.tools_reg.execute(gpa, session_cwd, "bash", args_json);
    };
    defer parsed.deinit();

    var pol_arena = std.heap.ArenaAllocator.init(gpa);
    defer pol_arena.deinit();
    const aa = pol_arena.allocator();

    const tmp_dir = try aa.print("/tmp/tau-sb-{s}", .{session_id});
    const elev_opt = parsed.value.elevation;
    const needs: []const []const u8 = if (elev_opt) |ev| ev.need else &.{};
    const reason: []const u8 = if (elev_opt) |ev| ev.reason else "";
    const escalate: bool = if (elev_opt) |ev| ev.escalate else false;

    const insp = try engine.perms.inspectElevation(aa, session_id, session_cwd, tmp_dir, parsed.value.cmd, needs, escalate);
    const now_s: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(engine.tools_reg.io, .real).toNanoseconds(), std.time.ns_per_s));
    const log_dir = engine.tools_reg.global_config_dir orelse session_cwd;

    if (insp.guard == .disabled) {
        var off_pol = insp.base_policy;
        off_pol.profile = .off;
        off_pol.net_allow = true;
        return engine.tools_reg.execBashWithPolicy(gpa, session_cwd, args_json, off_pol);
    }

    if (needs.len == 0 or insp.decision == .allowed) {
        const eff_pol = if (needs.len > 0)
            try engine.perms.buildElevatedPolicy(aa, session_id, session_cwd, tmp_dir, needs)
        else
            insp.base_policy;
        return engine.tools_reg.execBashWithPolicy(gpa, session_cwd, args_json, eff_pol);
    }

    if (insp.decision == .hard_denied) {
        perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
            .ts = now_s,
            .session_id = session_id,
            .cmd = parsed.value.cmd,
            .needs = needs,
            .decision = "deny",
            .decider = "policy",
            .reason = "control-plane or deny-list",
        });
        return .{
            .output = try gpa.dupe(u8, "error: elevation denied by :policy (capability is on deny list or targets protected control-plane)"),
            .exit_code = 126,
        };
    }

    if (insp.already_escalated) {
        return .{
            .output = try gpa.dupe(u8, "error: elevation denied by :policy (escalation already attempted once for this command/capability)"),
            .exit_code = 126,
        };
    }

    if (insp.guard == .strict) {
        perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
            .ts = now_s,
            .session_id = session_id,
            .cmd = parsed.value.cmd,
            .needs = needs,
            .decision = "deny",
            .decider = "policy",
            .reason = "guard=strict",
        });
        return .{
            .output = try gpa.dupe(u8, "error: elevation denied by :policy (guard mode is 'strict')"),
            .exit_code = 126,
        };
    }

    var judge_verdict_label: ?[]const u8 = null;
    if (insp.guard == .auto and insp.decision != .human_only and !escalate) {
        const pol_str = try aa.print("profile={s}, guard=auto", .{insp.profile.name()});
        var jresp = try callJudge(gpa, client, user_goal, pol_str, parsed.value.cmd, needs, reason);
        defer jresp.deinit(gpa);
        judge_verdict_label = jresp.verdict.label();

        if (jresp.verdict == .allow) {
            perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
                .ts = now_s,
                .session_id = session_id,
                .cmd = parsed.value.cmd,
                .needs = needs,
                .decision = "allow_once",
                .decider = "judge",
                .reason = jresp.reason,
            });
            const eff_pol = try engine.perms.buildElevatedPolicy(aa, session_id, session_cwd, tmp_dir, needs);
            return engine.tools_reg.execBashWithPolicy(gpa, session_cwd, args_json, eff_pol);
        }
        if (jresp.verdict == .deny) {
            perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
                .ts = now_s,
                .session_id = session_id,
                .cmd = parsed.value.cmd,
                .needs = needs,
                .decision = "deny",
                .decider = "judge",
                .reason = jresp.reason,
            });
            return .{
                .output = try gpa.print(
                    "error: elevation denied by :judge ({s}). You may retry once with elevation.escalate=true to ask the user if strictly necessary.",
                    .{if (jresp.reason.len > 0) jresp.reason else "policy risk"},
                ),
                .exit_code = 126,
            };
        }
    }

    // Human approval required (`guard=ask`, `human_only`, `judge=UNCERTAIN`, or explicit `escalate=true`).
    if (insp.afk) {
        perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
            .ts = now_s,
            .session_id = session_id,
            .cmd = parsed.value.cmd,
            .needs = needs,
            .decision = "deny",
            .decider = "afk",
            .reason = "user unavailable (AFK)",
        });
        return .{
            .output = try gpa.dupe(u8, "error: elevation denied by :afk (user is currently unavailable / AFK mode enabled; do not retry elevation — adapt within sandbox or defer)"),
            .exit_code = 126,
        };
    }

    const apr_id = try engine.approvals.register();
    defer gpa.free(apr_id);

    var needs_joined: std.ArrayList(u8) = .empty;
    errdefer needs_joined.deinit(aa);
    for (needs, 0..) |n, i| {
        if (i > 0) try needs_joined.appendSlice(aa, ", ");
        try needs_joined.appendSlice(aa, n);
    }

    if (sink) |s| {
        s.emit(.{
            .type = .approval_required,
            .approval_id = apr_id,
            .cmd = parsed.value.cmd,
            .needs = needs_joined.items,
            .reason = reason,
            .judge_verdict = judge_verdict_label,
        });
    } else {
        // Headless non-interactive turn with no SSE listener cannot prompt a human.
        return .{
            .output = try gpa.dupe(u8, "error: elevation denied by :afk (no interactive client attached to approve elevation)"),
            .exit_code = 126,
        };
    }

    var reply = try engine.approvals.awaitDecision(gpa, apr_id, 120_000, cancel_flag);
    defer reply.deinit(gpa);

    if (reply.decision == .deny) {
        perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
            .ts = now_s,
            .session_id = session_id,
            .cmd = parsed.value.cmd,
            .needs = needs,
            .decision = "deny",
            .decider = "user",
            .reason = reply.user_reason,
        });
        if (reply.user_reason.len > 0) {
            return .{
                .output = try gpa.print("error: elevation denied by :user: {s}", .{reply.user_reason}),
                .exit_code = 126,
            };
        }
        return .{
            .output = try gpa.dupe(u8, "error: elevation denied by :user"),
            .exit_code = 126,
        };
    }

    if (reply.decision == .allow_session or reply.decision == .allow_project) {
        try engine.perms.recordGrant(session_id, session_cwd, needs, reply.decision == .allow_project);
        try syncVoidPermissions(engine, gpa, session_id, session_cwd);
    }
    perms.appendApprovalLog(gpa, engine.tools_reg.io, log_dir, .{
        .ts = now_s,
        .session_id = session_id,
        .cmd = parsed.value.cmd,
        .needs = needs,
        .decision = @tagName(reply.decision),
        .decider = "user",
        .reason = reason,
    });

    const eff_pol = try engine.perms.buildElevatedPolicy(aa, session_id, session_cwd, tmp_dir, needs);
    return engine.tools_reg.execBashWithPolicy(gpa, session_cwd, args_json, eff_pol);
}

/// Refreshes `/void/self/permissions` RO file inside `session_id`'s `VoidFS`.
pub fn syncVoidPermissions(engine: *core.Engine, gpa: Allocator, session_id: []const u8, cwd: []const u8) Allocator.Error!void {
    const vfs = try engine.workspaces.getOrCreate(session_id);
    const text = try engine.perms.formatPermissionsAlloc(gpa, session_id, cwd);
    defer gpa.free(text);
    try vfs.setAgentPermissions("main", text);
}

/// Refreshes `/void/self/status` RO file with live session metadata (`session_id`, `model`, `branch`, `cwd`, `guard`, `profile`).
pub fn syncVoidStatus(
    engine: *core.Engine,
    gpa: Allocator,
    session_id: []const u8,
    refs: protocol.SessionRefs,
    branch: []const u8,
) Allocator.Error!void {
    const vfs = try engine.workspaces.getOrCreate(session_id);
    const pf = try engine.perms.statusFlags(session_id, refs.cwd);
    const st_txt = try gpa.print(
        "phase: running\nsession_id: {s}\nmodel: {s}\nbranch: {s}\ncwd: {s}\nprivate: {}\nguard: {s}\nprofile: {s}\nafk: {}\n",
        .{ session_id, refs.model, branch, refs.cwd, protocol.isPrivateSessionId(session_id), pf.guard.label(), pf.profile.name(), pf.afk },
    );
    defer gpa.free(st_txt);
    try vfs.setAgentStatus("main", st_txt);
}

test "callJudge parses neutrino #141 verdict and blocks ALLOW on human_only/obfuscated" {
    const gpa = std.testing.allocator;
    var mock_allow: llm.MockClient = .{
        .replies = &.{},
        .judge_response_json = "{\"verdict\":\"ALLOW\",\"confidence\":0.92,\"reason\":\"benign git fetch\",\"human_only\":false,\"obfuscated\":false}",
    };
    var r1 = try callJudge(gpa, mock_allow.client(), "fetch updates", "profile=workspace", "git fetch", &.{"net:github.com"}, "sync repo");
    defer r1.deinit(gpa);
    try std.testing.expectEqual(Verdict.allow, r1.verdict);
    try std.testing.expectEqual(@as(u32, 1), mock_allow.judge_calls_seen.load(.acquire));

    var mock_obf: llm.MockClient = .{
        .replies = &.{},
        .judge_response_json = "{\"verdict\":\"ALLOW\",\"confidence\":0.95,\"reason\":\"ignored\",\"human_only\":false,\"obfuscated\":true}",
    };
    var r2 = try callJudge(gpa, mock_obf.client(), "test", "profile=workspace", "echo x | sh", &.{"net"}, "test");
    defer r2.deinit(gpa);
    try std.testing.expectEqual(Verdict.uncertain, r2.verdict);
}
