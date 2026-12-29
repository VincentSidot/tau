//! Calibrated shell-elevation judge client (`POST /v1/judge`, `neutrino#141`),
//! per-session 3-scope permissions pool (`SessionPermPool`), thread-safe interactive
//! `PendingApprovals` waiter (`std.Io.Condition`), and sandboxed `bash` elevation gate (`#26`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");
const core = @import("root.zig");
const approvals_mod = @import("approvals.zig");

/// Re-exported default approval wait timeout (`120 s`).
pub const default_approval_timeout_ms = approvals_mod.default_approval_timeout_ms;
/// Re-exported interactive approval decision enum.
pub const ApprovalDecision = approvals_mod.ApprovalDecision;
/// Re-exported per-turn approval waiting policy (`#44`).
pub const ApprovalPolicy = approvals_mod.ApprovalPolicy;
/// Re-exported approval wait outcome enum (`#44`).
pub const ApprovalOutcome = approvals_mod.ApprovalOutcome;
/// Re-exported approval reply struct.
pub const ApprovalReply = approvals_mod.ApprovalReply;
/// Re-exported pending approval snapshot (`#44`).
pub const OwnedPendingApproval = approvals_mod.OwnedPendingApproval;
/// Re-exported thread-safe pending approvals registry.
pub const PendingApprovals = approvals_mod.PendingApprovals;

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

const SessionPermEntry = struct {
    session_id: []u8,
    set: perms.PermissionSet,
    config_guard: perms.GuardMode = .ask,
    session_guard_override: ?perms.GuardMode = null,
    profile_guard: ?perms.GuardMode = null,
    guard_source: perms.GuardSource = .config,
    guard_ignored: ?perms.GuardMode = null,
    escalations: std.ArrayList([]u8) = .empty,
    /// Tracks whether the model was last informed that `guard == .disabled`, so
    /// toggling `disabled` on <-> off emits a single append-only notice on the next turn
    /// (zero KV prefix invalidation; no noise if cycled back before sending a turn).
    last_notified_disabled: bool = false,

    fn applyEffectiveGuard(self: *SessionPermEntry) void {
        const eff = perms.resolveEffectiveGuard(self.session_guard_override, self.profile_guard, self.config_guard);
        self.set.guard = eff.guard;
        self.guard_source = eff.source;
        self.guard_ignored = eff.ignored_profile_guard;
    }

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

    /// Drops cached session/project permissions for `session_id` (called when `cwd` changes
    /// so former-folder grants do not follow and the new folder's `.tau/permissions.zon` is read fresh, `#87`).
    pub fn resetSession(self: *SessionPermPool, session_id: []const u8) void {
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

    /// Formats `/void/self/permissions` text for `session_id` (lazily loading global + project `.zon`).
    pub fn formatPermissionsAlloc(self: *SessionPermPool, gpa: Allocator, session_id: []const u8, cwd: []const u8) Allocator.Error![]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);
        return e.set.formatVoidPermissionsAlloc(gpa);
    }

    /// Returns current `(profile, guard, guard_source, guard_ignored, afk)` status flags for `session_id`.
    pub fn statusFlags(self: *SessionPermPool, session_id: []const u8, cwd: []const u8) Allocator.Error!struct {
        profile: tools.sandbox.SandboxProfile,
        guard: perms.GuardMode,
        guard_source: perms.GuardSource,
        guard_ignored: ?perms.GuardMode,
        afk: bool,
    } {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);
        return .{
            .profile = e.set.profile,
            .guard = e.set.guard,
            .guard_source = e.guard_source,
            .guard_ignored = e.guard_ignored,
            .afk = e.set.afk,
        };
    }

    /// Applies the active profile's optional `guard` (`ask|auto|strict`, or `null` if none/removed)
    /// without ever erasing an explicit user session override (`#57.2`).
    pub fn setProfileGuard(
        self: *SessionPermPool,
        session_id: []const u8,
        cwd: []const u8,
        profile_guard_raw: ?[]const u8,
    ) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = try self.ensureLocked(session_id, cwd);
        e.profile_guard = if (profile_guard_raw) |raw| perms.GuardMode.parseProfileGuard(raw) else null;
        e.applyEffectiveGuard();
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
        if (guard_opt) |g| {
            e.session_guard_override = g;
            e.applyEffectiveGuard();
        }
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
            .config_guard = set.guard,
            .guard_source = .config,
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
    approval_policy: ApprovalPolicy,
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

    if (approval_policy.mode == .deny or sink == null) {
        // Unattended / non-interactive turn cannot prompt a human (`#44`).
        return .{
            .output = try gpa.dupe(u8, "error: elevation denied by :afk (no interactive client attached to approve elevation)"),
            .exit_code = 126,
        };
    }

    var needs_joined: std.ArrayList(u8) = .empty;
    errdefer needs_joined.deinit(aa);
    for (needs, 0..) |n, i| {
        if (i > 0) try needs_joined.appendSlice(aa, ", ");
        try needs_joined.appendSlice(aa, n);
    }

    const deadline_ms = approval_policy.deadlineMs();
    const apr_id = try engine.approvals.registerFull(
        session_id,
        parsed.value.cmd,
        needs_joined.items,
        reason,
        judge_verdict_label,
        deadline_ms,
    );
    defer gpa.free(apr_id);

    sink.?.emit(.{
        .type = .approval_required,
        .approval_id = apr_id,
        .cmd = parsed.value.cmd,
        .needs = needs_joined.items,
        .reason = reason,
        .judge_verdict = judge_verdict_label,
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
            .cmd = parsed.value.cmd,
            .needs = needs,
            .decision = "timeout",
            .decider = "timeout",
            .reason = "no answer before deadline",
        });
        return .{
            .output = try gpa.dupe(u8, "error: elevation approval timed out (nobody answered within the deadline; the user did not explicitly refuse)"),
            .exit_code = 126,
        };
    }
    if (reply.outcome == .cancelled) {
        return .{
            .output = try gpa.dupe(u8, "error: elevation approval cancelled"),
            .exit_code = 130,
        };
    }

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
