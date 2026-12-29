//! In-memory Art-Director session guardrails (`DirectorTracker`): duplicate
//! `(prompt, seed, W, H)` detection, request-relative anti-drift edit-depth
//! guard (`<= 2` full edits per user request, `region` edits exempt, `#113`),
//! cumulative wear depth tracking, 2-reject stop rule, and 2-same-error loop
//! breaker (`#74.4`).

const std = @import("std");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");

const Allocator = std.mem.Allocator;

/// Maximum linear full-image edit retries within one user request before
/// enforcing an anti-drift fork back to the request's starting source.
pub const max_edit_depth: u32 = 2;

/// Recorded metadata for one generated or edited iteration in the current session.
pub const IterRecord = struct {
    n: u32,
    prompt_hash: u64,
    seed: u64,
    width: u32,
    height: u32,
    parent_source: ?u32 = null,
    /// Cumulative edit depth since the original image (wear metadata, `#113`).
    edit_depth: u32 = 0,
    /// True for operations that do not increment edit depth (`region`, `fit`, `compose`, `#113`).
    exempt_from_depth: bool = false,
    /// True once this iteration was marked `status == "final"` (accepted/finished by user, `#113`).
    is_final: bool = false,
    /// True if this iteration already existed before the current user request began (`#113`).
    from_prior_request: bool = false,
    accepted: bool = false,
    aspect_buf: [16]u8 = @splat(0),
    aspect_len: u8 = 0,

    /// Returns the stored aspect ratio label (e.g. `"16:9"`), or `null` if unknown.
    pub fn aspectSlice(self: *const IterRecord) ?[]const u8 {
        if (self.aspect_len == 0) return null;
        return self.aspect_buf[0..self.aspect_len];
    }
};

/// Result of walking the current user request's non-region edit chain back to its anchor (`#113`).
pub const RequestEditChain = struct {
    /// Non-region edits already chained in this request up to and including `parent_iter`.
    current_depth: u32,
    /// Request-relative depth that a new non-region edit onto `parent_iter` would reach.
    next_depth: u32,
    /// Starting source ID for this request (`0` for `base.png`, or iteration `N`), if numeric.
    anchor_iter: ?u32,
};

/// Parameters for recording a tracked iteration with full lineage and guardrail metadata (`#113`).
pub const RecordOpts = struct {
    n: u32,
    prompt: []const u8,
    seed: u64,
    width: u32,
    height: u32,
    parent_iter: ?u32 = null,
    depth: u32 = 0,
    aspect: ?[]const u8 = null,
    exempt_from_depth: bool = false,
    is_final: bool = false,
};

/// One previously inspected `(source, bbox)` recorded for anti-re-zoom (`IoU > 0.6`).
pub const InspectRecord = struct {
    source: []u8,
    bbox: [4]u32,

    /// Releases owned source string.
    pub fn deinit(self: *InspectRecord, gpa: Allocator) void {
        gpa.free(self.source);
    }
};

/// In-memory session guardrails for an Art-Director run (rebuilt from disk every turn, `#54`).
pub const DirectorTracker = struct {
    iters: std.ArrayList(IterRecord) = .empty,
    stale_reject_streak: u32 = 0,
    last_issue_hash: u64 = 0,
    audit_rounds: u32 = 0,
    limits: dstore.PlanLimits = .{},
    /// Hard ceiling chosen by the user (`#57.4`); model may choose less, never more.
    user_limits: dstore.PlanLimits = .{},
    /// True when the user explicitly provided `limits` (so `drafts` is exact on round 1; when false, director chooses `n`, `#72.2`).
    user_drafts_explicit: bool = false,
    /// Latest stop reason determined by audit/stop-rule (`accepted|no_progress|round_limit`, `#68`).
    stop_reason: ?[]const u8 = null,
    /// Latest finished/kept iteration from a prior request, captured at `beginRequest` (`#119`).
    prior_kept_source: ?u32 = null,
    /// Explicit starting source recorded by `set_plan` for the current request (`#119`).
    plan_starting_source: ?u32 = null,
    /// Consecutive identical tool-error tracking to block 3rd repeat retries (`#74.4`).
    last_error_op_hash: u64 = 0,
    last_error_cause_hash: u64 = 0,
    same_error_streak: u32 = 0,
    /// User-chosen image orders (`#60`) persisted in `plan.json`.
    image_prefs_owned: ?iprefs.OwnedImagePrefs = null,

    /// Releases tracked iteration records and image preferences.
    pub fn deinit(self: *DirectorTracker, gpa: Allocator) void {
        self.iters.deinit(gpa);
        if (self.image_prefs_owned) |*p| p.deinit();
    }

    /// Resets tracked state while keeping capacity for cross-turn rebuild.
    pub fn reset(self: *DirectorTracker) void {
        self.iters.clearRetainingCapacity();
        self.stale_reject_streak = 0;
        self.last_issue_hash = 0;
        self.audit_rounds = 0;
        self.limits = .{};
        self.user_limits = .{};
        self.user_drafts_explicit = false;
        self.stop_reason = null;
        self.prior_kept_source = null;
        self.plan_starting_source = null;
        self.last_error_op_hash = 0;
        self.last_error_cause_hash = 0;
        self.same_error_streak = 0;
        if (self.image_prefs_owned) |*p| {
            p.deinit();
            self.image_prefs_owned = null;
        }
    }

    /// Marks every currently tracked iteration as belonging to a previous user request and
    /// resets per-request audit, stop-rule, and error counters so each new user request starts
    /// with a fresh round budget and edit depth 0 (`#113`, `#117`, `#119`).
    pub fn beginRequest(self: *DirectorTracker) void {
        for (self.iters.items) |*it| {
            it.from_prior_request = true;
        }
        self.audit_rounds = 0;
        self.stale_reject_streak = 0;
        self.last_issue_hash = 0;
        self.stop_reason = null;
        self.clearErrorStreak();
        self.prior_kept_source = self.latestFinalIter();
        self.plan_starting_source = null;
    }

    /// Returns the highest iteration index marked `final` (kept at end of a request), if any (`#119`).
    pub fn latestFinalIter(self: *const DirectorTracker) ?u32 {
        var latest: ?u32 = null;
        for (self.iters.items) |it| {
            if (it.is_final) {
                if (latest == null or it.n > latest.?) latest = it.n;
            }
        }
        return latest;
    }

    /// Returns the active starting source for the current request (`set_plan.starting_source`
    /// if recorded, else the kept picture from the previous request, `#119`).
    pub fn requestStartingSource(self: *const DirectorTracker) ?u32 {
        return self.plan_starting_source orelse self.prior_kept_source;
    }

    /// Looks up recorded `(width, height)` for the most recently tracked iteration, if any (`#118`).
    pub fn latestIterDims(self: *const DirectorTracker) ?struct { w: u32, h: u32 } {
        var i: usize = self.iters.items.len;
        while (i > 0) {
            i -= 1;
            const it = self.iters.items[i];
            if (it.width > 0 and it.height > 0) return .{ .w = it.width, .h = it.height };
        }
        return null;
    }

    /// Marks iteration `iter_n` as finished/accepted (`status == "final"`) in memory (`#113`).
    pub fn markFinal(self: *DirectorTracker, iter_n: u32) void {
        for (self.iters.items) |*it| {
            if (it.n == iter_n) it.is_final = true;
        }
    }

    /// Returns `true` for version ops that do not increment edit depth (`region`, `fit`, `compose`, `#113`).
    pub fn isDepthExemptOp(op: []const u8) bool {
        return std.mem.eql(u8, op, "region") or
            std.mem.eql(u8, op, "fit") or
            std.mem.eql(u8, op, "compose");
    }

    /// Resolves a source artifact label (`"0"`, `"base"`, `"final"`, `"2"`, `"iter_02"`) to its
    /// numeric iteration ID (`0` for `base.png`, `1..N` for an iteration), or `null` for refs/paths (`#113`).
    pub fn resolveSourceIter(self: *const DirectorTracker, source: []const u8) ?u32 {
        const s = std.mem.trim(u8, source, " \t\r\n");
        if (s.len == 0) return null;
        if (std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "base") or std.mem.eql(u8, s, "base.png")) {
            return 0;
        }
        if (std.mem.eql(u8, s, "final") or std.mem.eql(u8, s, "final.png")) {
            var latest_final: ?u32 = null;
            for (self.iters.items) |it| {
                if (it.is_final) {
                    if (latest_final == null or it.n > latest_final.?) latest_final = it.n;
                }
            }
            return latest_final;
        }
        if (std.mem.startsWith(u8, s, "iter_")) {
            var rest = s["iter_".len..];
            if (std.mem.endsWith(u8, rest, ".png")) rest = rest[0 .. rest.len - ".png".len];
            return std.fmt.parseInt(u32, rest, 10) catch null;
        }
        return std.fmt.parseInt(u32, s, 10) catch null;
    }

    /// Looks up recorded `(width, height)` for iteration `n`, if present.
    pub fn iterDims(self: *const DirectorTracker, n: u32) ?struct { w: u32, h: u32 } {
        for (self.iters.items) |it| {
            if (it.n == n and it.width > 0 and it.height > 0) return .{ .w = it.width, .h = it.height };
        }
        return null;
    }

    /// Resets consecutive identical tool-error tracking after a successful draw (`#74.4`).
    pub fn clearErrorStreak(self: *DirectorTracker) void {
        self.last_error_op_hash = 0;
        self.last_error_cause_hash = 0;
        self.same_error_streak = 0;
    }

    /// True if `op_hash` already failed twice in a row for the same cause (blocks 3rd call, `#74.4`).
    pub fn isErrorLoopBlocked(self: *const DirectorTracker, op_hash: u64) bool {
        return self.same_error_streak >= 2 and self.last_error_op_hash == op_hash;
    }

    /// Records a tool failure cause; returns `true` when the same cause has now repeated twice (`#74.4`).
    pub fn recordToolError(self: *DirectorTracker, op_hash: u64, cause_key: []const u8) bool {
        const ch = std.hash.Wyhash.hash(0x74_74, cause_key);
        if (self.last_error_op_hash == op_hash and self.last_error_cause_hash == ch) {
            self.same_error_streak += 1;
        } else {
            self.last_error_op_hash = op_hash;
            self.last_error_cause_hash = ch;
            self.same_error_streak = 1;
        }
        return self.same_error_streak >= 2;
    }

    /// Returns the active user `ImagePrefs` (all-null/auto when unset).
    pub fn imagePrefs(self: *const DirectorTracker) iprefs.ImagePrefs {
        if (self.image_prefs_owned) |p| return p.prefs;
        return .{};
    }

    /// Replaces the stored user `ImagePrefs` with an owned deep copy.
    pub fn setImagePrefs(self: *DirectorTracker, gpa: Allocator, next: iprefs.ImagePrefs) Allocator.Error!void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const cloned = try iprefs.clonePrefs(arena.allocator(), next);
        if (self.image_prefs_owned) |*old| old.deinit();
        self.image_prefs_owned = .{ .arena = arena, .prefs = cloned };
    }

    /// Looks up the recorded aspect ratio of iteration `n`, if present.
    pub fn aspectForIter(self: *const DirectorTracker, n: u32) ?[]const u8 {
        for (self.iters.items) |*it| {
            if (it.n == n) return it.aspectSlice();
        }
        return null;
    }

    /// Computes a stable 64-bit hash of `(prompt, seed, width, height)` for duplicate detection.
    pub fn signatureHash(prompt: []const u8, seed: u64, width: u32, height: u32) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(prompt);
        h.update(std.mem.asBytes(&seed));
        h.update(std.mem.asBytes(&width));
        h.update(std.mem.asBytes(&height));
        return h.final();
    }

    /// Returns the existing iteration number if `(prompt, seed, width, height)` was already rendered.
    pub fn findDuplicate(self: *const DirectorTracker, prompt: []const u8, seed: u64, width: u32, height: u32) ?u32 {
        const sig = signatureHash(prompt, seed, width, height);
        for (self.iters.items) |it| {
            if (it.prompt_hash == sig and it.seed == seed and it.width == width and it.height == height) {
                return it.n;
            }
        }
        return null;
    }

    /// Returns the cumulative wear depth of `parent_iter` itself (`0` for `null` or base `"0"`).
    pub fn parentCumulativeDepth(self: *const DirectorTracker, parent_iter: ?u32) u32 {
        const pid = parent_iter orelse return 0;
        if (pid == 0) return 0;
        if (self.findIter(pid)) |it| return it.edit_depth;
        return 0;
    }

    /// Computes the next cumulative edit depth since the original image (`0` = base -> `1`; `iter N` -> `depth(N) + 1`).
    pub fn nextEditDepth(self: *const DirectorTracker, parent_iter: ?u32) u32 {
        const pid = parent_iter orelse return 0;
        if (pid == 0) return 1;
        if (self.findIter(pid)) |it| return it.edit_depth + 1;
        return 1;
    }

    /// Computes the next cumulative depth for an operation, leaving depth unchanged when `exempt` (`region`/`fit`, `#113`).
    pub fn nextEditDepthForOp(self: *const DirectorTracker, parent_iter: ?u32, exempt: bool) u32 {
        if (exempt) return self.parentCumulativeDepth(parent_iter);
        return self.nextEditDepth(parent_iter);
    }

    /// Walks back along `parent_source` from `parent_iter` until reaching the starting picture
    /// of the current user request (`base.png`, a `final` picture, a prior-request picture,
    /// or a root generated image), counting only non-region edits in this request (`#113`).
    pub fn inspectRequestEditChain(self: *const DirectorTracker, parent_iter: ?u32) RequestEditChain {
        const pid = parent_iter orelse return .{ .current_depth = 0, .next_depth = 0, .anchor_iter = null };
        if (pid == 0) return .{ .current_depth = 0, .next_depth = 1, .anchor_iter = 0 };

        var cur: u32 = pid;
        var edits: u32 = 0;
        var steps: usize = 0;
        const max_steps = self.iters.items.len + 1;

        while (steps < max_steps) : (steps += 1) {
            if (cur == 0) {
                return .{ .current_depth = edits, .next_depth = edits + 1, .anchor_iter = 0 };
            }
            const rec = self.findIter(cur) orelse {
                return .{ .current_depth = edits, .next_depth = edits + 1, .anchor_iter = cur };
            };
            if (rec.is_final or rec.from_prior_request or
                (self.plan_starting_source != null and cur == self.plan_starting_source.?) or
                (rec.parent_source == null and !rec.exempt_from_depth))
            {
                return .{ .current_depth = edits, .next_depth = edits + 1, .anchor_iter = cur };
            }
            if (!rec.exempt_from_depth) {
                edits += 1;
            }
            if (rec.parent_source) |next_parent| {
                cur = next_parent;
            } else {
                return .{ .current_depth = edits, .next_depth = edits + 1, .anchor_iter = cur };
            }
        }
        return .{ .current_depth = edits, .next_depth = edits + 1, .anchor_iter = cur };
    }

    /// True if chaining another full-image edit onto `parent_iter` would violate `max_edit_depth`
    /// (`<= 2` retries within the current user request, `#113`).
    pub fn exceedsEditDepth(self: *const DirectorTracker, parent_iter: ?u32) bool {
        return self.exceedsEditDepthForOp(parent_iter, false);
    }

    /// True if chaining an edit onto `parent_iter` would violate `max_edit_depth` within this request;
    /// always `false` for `region` edits (`is_region == true`, `#113`).
    pub fn exceedsEditDepthForOp(self: *const DirectorTracker, parent_iter: ?u32, is_region: bool) bool {
        if (is_region) return false;
        return self.inspectRequestEditChain(parent_iter).next_depth > max_edit_depth;
    }

    /// Resolves the starting reference source (`0` for `base.png`, or iteration `N`) for auditing
    /// an edited iteration `iter_n`, reusing `inspectRequestEditChain` (`#113`, `#115`).
    pub fn requestAnchorForIter(self: *const DirectorTracker, iter_n: u32) u32 {
        const rec = self.findIter(iter_n) orelse return 0;
        const pid = rec.parent_source orelse return 0;
        return self.inspectRequestEditChain(pid).anchor_iter orelse 0;
    }

    /// Returns the direct numeric parent source recorded for iteration `iter_n`, if any (`#115`).
    pub fn parentSourceForIter(self: *const DirectorTracker, iter_n: u32) ?u32 {
        const rec = self.findIter(iter_n) orelse return null;
        return rec.parent_source;
    }

    /// Records a newly saved iteration.
    pub fn record(
        self: *DirectorTracker,
        gpa: Allocator,
        n: u32,
        prompt: []const u8,
        seed: u64,
        width: u32,
        height: u32,
        parent_iter: ?u32,
    ) Allocator.Error!void {
        const depth = self.nextEditDepth(parent_iter);
        try self.recordWithDepth(gpa, n, prompt, seed, width, height, parent_iter, depth);
    }

    /// Records an iteration with an explicit restored `depth` (used when rebuilding from disk).
    pub fn recordWithDepth(
        self: *DirectorTracker,
        gpa: Allocator,
        n: u32,
        prompt: []const u8,
        seed: u64,
        width: u32,
        height: u32,
        parent_iter: ?u32,
        depth: u32,
    ) Allocator.Error!void {
        try self.recordWithMeta(gpa, n, prompt, seed, width, height, parent_iter, depth, null);
    }

    /// Records an iteration with explicit `depth` and optional `aspect` label (`#60`).
    pub fn recordWithMeta(
        self: *DirectorTracker,
        gpa: Allocator,
        n: u32,
        prompt: []const u8,
        seed: u64,
        width: u32,
        height: u32,
        parent_iter: ?u32,
        depth: u32,
        aspect_opt: ?[]const u8,
    ) Allocator.Error!void {
        try self.recordFull(gpa, .{
            .n = n,
            .prompt = prompt,
            .seed = seed,
            .width = width,
            .height = height,
            .parent_iter = parent_iter,
            .depth = depth,
            .aspect = aspect_opt,
        });
    }

    /// Records an iteration with complete lineage, region-exemption, and final status metadata (`#113`).
    pub fn recordFull(self: *DirectorTracker, gpa: Allocator, opts: RecordOpts) Allocator.Error!void {
        var rec: IterRecord = .{
            .n = opts.n,
            .prompt_hash = signatureHash(opts.prompt, opts.seed, opts.width, opts.height),
            .seed = opts.seed,
            .width = opts.width,
            .height = opts.height,
            .parent_source = opts.parent_iter,
            .edit_depth = opts.depth,
            .exempt_from_depth = opts.exempt_from_depth,
            .is_final = opts.is_final,
        };
        if (opts.aspect) |asp| {
            const len = @min(asp.len, rec.aspect_buf.len);
            @memcpy(rec.aspect_buf[0..len], asp[0..len]);
            rec.aspect_len = @intCast(len);
        }
        try self.iters.append(gpa, rec);
    }

    /// Records an audit outcome using a canonical hash of the failed checklist ID set (`#54`),
    /// returning `true` when the stop rule triggers (2 consecutive rejects on the same failed ID set).
    pub fn recordAuditHash(self: *DirectorTracker, iter_n: u32, accepted: bool, failed_set_hash: u64) bool {
        self.audit_rounds += 1;
        for (self.iters.items) |*it| {
            if (it.n == iter_n) it.accepted = accepted;
        }
        if (accepted) {
            self.stale_reject_streak = 0;
            self.last_issue_hash = 0;
            return false;
        }
        if (failed_set_hash != 0 and failed_set_hash == self.last_issue_hash) {
            self.stale_reject_streak += 1;
        } else {
            self.last_issue_hash = failed_set_hash;
            self.stale_reject_streak = 1;
        }
        return self.stale_reject_streak >= 2;
    }

    /// True if `self.limits.rounds` is finite and has been reached on a rejected audit (`#68`).
    pub fn roundsLimitReached(self: *const DirectorTracker, accepted: bool) bool {
        if (accepted) return false;
        const lim_r = self.limits.rounds orelse return false;
        return lim_r == 0 or self.audit_rounds >= lim_r;
    }

    /// Updates `self.stop_reason` after recording an audit verdict (`#68`).
    pub fn updateStopReason(self: *DirectorTracker, accepted: bool, stop_triggered: bool) void {
        if (accepted) {
            self.stop_reason = "accepted";
        } else if (stop_triggered) {
            self.stop_reason = "no_progress";
        } else if (self.roundsLimitReached(accepted)) {
            self.stop_reason = "round_limit";
        } else {
            self.stop_reason = null;
        }
    }

    /// Convenience wrapper hashing raw text (kept for legacy tests).
    pub fn recordAudit(self: *DirectorTracker, iter_n: u32, accepted: bool, issues_text: []const u8) bool {
        const h = if (issues_text.len > 0) std.hash.Wyhash.hash(0, issues_text) else 0;
        return self.recordAuditHash(iter_n, accepted, h);
    }

    fn findIter(self: *const DirectorTracker, n: u32) ?IterRecord {
        for (self.iters.items) |it| {
            if (it.n == n) return it;
        }
        return null;
    }
};
