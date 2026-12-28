//! Autonomous user-triggered `/loop` runner (`#28`): continuous warm-KV multi-turn
//! goal execution controlled via `eval` (`(loop/done ...)`, `(loop/continue ...)`,
//! `(loop/status)`) with optional `--verify` command and stall/compaction guardrails.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const core = @import("root.zig");

const autonomy = protocol.autonomy;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.core);

/// Default iteration ceiling for `/loop` when `--max` is omitted.
pub const default_max_iters: u32 = 25;
/// Hard upper bound on `/loop` iterations per invocation.
pub const hard_max_iters: u32 = 200;
/// Maximum tracked sessions in `LoopManager`.
const max_tracked_sessions: usize = 32;
/// Maximum checkpoint notes retained per session loop (survive compaction).
const max_notes_per_loop: usize = 16;

/// Arena-owned snapshot of a session's `/loop` state.
pub const OwnedLoopState = struct {
    arena: std.heap.ArenaAllocator,
    info: autonomy.LoopStateResponse,

    /// Releases all cloned strings and note slices.
    pub fn deinit(self: *OwnedLoopState) void {
        self.arena.deinit();
    }
};

const LoopEntry = struct {
    session_id: []u8,
    status: autonomy.LoopStatus = .idle,
    goal: []u8,
    iter: u32 = 0,
    max_iters: u32 = default_max_iters,
    delay_sec: u32 = 0,
    verify_cmd: ?[]u8 = null,
    last_verify_output: ?[]u8 = null,
    done_requested: bool = false,
    progress_this_iter: bool = false,
    summary: ?[]u8 = null,
    evidence: ?[]u8 = null,
    notes: std.ArrayList([]u8) = .empty,
    started_ts: i64 = 0,
    updated_ts: i64 = 0,
    stop_requested: bool = false,

    fn deinit(self: *LoopEntry, gpa: Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.goal);
        if (self.verify_cmd) |v| gpa.free(v);
        if (self.last_verify_output) |v| gpa.free(v);
        if (self.summary) |v| gpa.free(v);
        if (self.evidence) |v| gpa.free(v);
        for (self.notes.items) |n| gpa.free(n);
        self.notes.deinit(gpa);
    }

    fn formatVoidViewAlloc(self: *const LoopEntry, gpa: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.print(gpa, "status: {s}\niter: {d}/{d}\n", .{ self.status.label(), self.iter, self.max_iters });
        if (self.goal.len > 0) try out.print(gpa, "goal: {s}\n", .{self.goal});
        if (self.verify_cmd) |vc| try out.print(gpa, "verify: {s}\n", .{vc});
        if (self.summary) |s| try out.print(gpa, "summary: {s}\n", .{s});
        if (self.evidence) |e| try out.print(gpa, "evidence: {s}\n", .{e});
        if (self.last_verify_output) |vo| try out.print(gpa, "last_verify_output: {s}\n", .{vo});
        if (self.notes.items.len > 0) {
            try out.appendSlice(gpa, "notes:\n");
            for (self.notes.items) |n| {
                try out.print(gpa, "  - {s}\n", .{n});
            }
        }
        return out.toOwnedSlice(gpa);
    }
};

/// Thread-safe daemon-lifetime registry tracking `/loop` runs across sessions.
pub const LoopManager = struct {
    gpa: Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    entries: std.ArrayList(LoopEntry) = .empty,

    /// Initializes an empty `LoopManager`.
    pub fn init(gpa: Allocator, io: std.Io) LoopManager {
        return .{ .gpa = gpa, .io = io };
    }

    /// Releases all tracked session loop records.
    pub fn deinit(self: *LoopManager) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |*e| e.deinit(self.gpa);
        self.entries.deinit(self.gpa);
    }

    /// Requests graceful stop of an active `/loop` on `session_id`. Returns `true` if one was running.
    pub fn requestStop(self: *LoopManager, session_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.findMutLocked(session_id) orelse return false;
        if (e.status != .running) return false;
        e.stop_requested = true;
        return true;
    }

    /// Returns `true` when `session_id` currently has a running `/loop`.
    pub fn isRunning(self: *LoopManager, session_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.findMutLocked(session_id) orelse return false;
        return e.status == .running;
    }

    /// Removes any loop state associated with `session_id` (called on `DELETE /sessions/:id`).
    pub fn removeSession(self: *LoopManager, session_id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items, 0..) |*e, i| {
            if (std.mem.eql(u8, e.session_id, session_id)) {
                var removed = self.entries.swapRemove(i);
                removed.deinit(self.gpa);
                return;
            }
        }
    }

    /// Called by `(loop/done {:summary ... :evidence ...})` inside `eval`.
    pub fn markDone(
        self: *LoopManager,
        session_id: []const u8,
        summary: ?[]const u8,
        evidence: ?[]const u8,
    ) Allocator.Error!bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.findMutLocked(session_id) orelse return false;
        if (e.status != .running) return false;
        e.done_requested = true;
        if (summary) |s| {
            const dup = try self.gpa.dupe(u8, s);
            if (e.summary) |old| self.gpa.free(old);
            e.summary = dup;
        }
        if (evidence) |ev| {
            const dup = try self.gpa.dupe(u8, ev);
            if (e.evidence) |old| self.gpa.free(old);
            e.evidence = dup;
        }
        e.updated_ts = nowSec(self.io);
        return true;
    }

    /// Called by `(loop/continue {:note ...})` inside `eval` to persist a checkpoint note.
    pub fn recordNote(self: *LoopManager, session_id: []const u8, note: []const u8) Allocator.Error!bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.findMutLocked(session_id) orelse return false;
        if (e.notes.items.len >= max_notes_per_loop) {
            const dropped = e.notes.orderedRemove(0);
            self.gpa.free(dropped);
        }
        try e.notes.append(self.gpa, try self.gpa.dupe(u8, note));
        e.progress_this_iter = true;
        e.updated_ts = nowSec(self.io);
        return true;
    }

    fn resetProgressSignal(self: *LoopManager, session_id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findMutLocked(session_id)) |e| e.progress_this_iter = false;
    }

    fn consumeProgressSignal(self: *LoopManager, session_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.findMutLocked(session_id) orelse return false;
        if (!e.progress_this_iter) return false;
        e.progress_this_iter = false;
        return true;
    }

    /// Returns an arena-owned `LoopStateResponse` snapshot for `session_id`.
    pub fn snapshot(self: *LoopManager, gpa: Allocator, session_id: []const u8) Allocator.Error!OwnedLoopState {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const sid_dup = try a.dupe(u8, session_id);
        const e = self.findMutLocked(session_id) orelse return .{
            .arena = arena,
            .info = .{ .session_id = sid_dup, .status = .idle },
        };

        const notes = try a.alloc([]const u8, e.notes.items.len);
        for (e.notes.items, 0..) |n, i| notes[i] = try a.dupe(u8, n);
        return .{
            .arena = arena,
            .info = .{
                .session_id = sid_dup,
                .status = e.status,
                .goal = try a.dupe(u8, e.goal),
                .iter = e.iter,
                .max_iters = e.max_iters,
                .delay_sec = e.delay_sec,
                .verify_cmd = if (e.verify_cmd) |v| try a.dupe(u8, v) else null,
                .last_verify_output = if (e.last_verify_output) |v| try a.dupe(u8, v) else null,
                .summary = if (e.summary) |v| try a.dupe(u8, v) else null,
                .evidence = if (e.evidence) |v| try a.dupe(u8, v) else null,
                .notes = notes,
                .started_ts = e.started_ts,
                .updated_ts = e.updated_ts,
            },
        };
    }

    /// Synchronizes `/void/self/loop` inside `engine.workspaces` for `session_id`.
    pub fn syncVoidView(self: *LoopManager, engine: *core.Engine, session_id: []const u8) void {
        const vfs = engine.workspaces.getExisting(session_id) orelse return;
        self.mu.lockUncancelable(self.io);
        const text = if (self.findMutLocked(session_id)) |e|
            e.formatVoidViewAlloc(self.gpa) catch null
        else
            self.gpa.dupe(u8, "status: idle\n") catch null;
        self.mu.unlock(self.io);
        if (text) |t| {
            defer self.gpa.free(t);
            vfs.setAgentAutonomyView("main", false, t) catch |err| {
                log.debug("syncVoidView /void/self/loop failed: {t}", .{err});
            };
        }
    }

    /// Executes a continuous warm-KV `/loop` session run until `(loop/done ...)` passes
    /// verification, `max_iters` is reached, stall trips, or `cancel_flag`/stop triggers.
    pub fn runLoop(
        self: *LoopManager,
        engine: *core.Engine,
        gpa: Allocator,
        session_id: []const u8,
        req: autonomy.LoopStartRequest,
        client: llm.Client,
        sink: ?core.EventSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) core.Error!OwnedLoopState {
        const max_iters: u32 = @max(@as(u32, 1), @min(req.max_iters orelse default_max_iters, hard_max_iters));
        const delay_sec: u32 = @min(req.delay_sec orelse 0, 3600);
        try self.beginSessionLoop(session_id, req.goal, max_iters, delay_sec, req.verify_cmd);
        self.syncVoidView(engine, session_id);

        // Fetch optional upstream context ceiling once so we can trigger gentle auto-compaction at ~80%.
        var max_ctx: u32 = 0;
        if (client.fetchCapabilities(gpa)) |raw_caps| {
            defer gpa.free(raw_caps);
            max_ctx = llm.parseCapabilities(gpa, raw_caps).max_ctx;
        }

        var consecutive_no_progress: u32 = 0;
        var next_prompt_owned: ?[]u8 = null;
        defer if (next_prompt_owned) |p| gpa.free(p);

        var iter: u32 = 1;
        while (iter <= max_iters) : (iter += 1) {
            if (cancel_flag.load(.acquire) or self.isStopRequested(session_id)) {
                self.finishSessionLoop(session_id, .stopped);
                break;
            }
            self.setIter(session_id, iter);
            self.syncVoidView(engine, session_id);

            const prompt: []const u8 = if (next_prompt_owned) |p| p else if (iter == 1) blk: {
                const p1 = try gpa.print(
                    "[loop 1/{d}] Goal: {s}\nWork autonomously until complete, then call (loop/done {{:summary \"...\"}}) inside eval (or read /void/manual/loop).",
                    .{ max_iters, req.goal },
                );
                next_prompt_owned = p1;
                break :blk p1;
            } else blk: {
                const pn = try gpa.print(
                    "[loop {d}/{d}] Goal not marked done yet. Continue working or call (loop/done {{:summary \"...\"}}) inside eval when finished.",
                    .{ iter, max_iters },
                );
                next_prompt_owned = pn;
                break :blk pn;
            };

            self.resetProgressSignal(session_id);
            var outcome = engine.runTurn(gpa, session_id, .{
                .content = prompt,
                .images = if (iter == 1) req.images else &.{},
                .branch = req.branch,
                .tool_mode = req.tool_mode,
                .allowed_tools = req.allowed_tools,
                .reasoning_effort = req.reasoning_effort,
                .max_tokens = req.max_tokens,
                .approvals = req.approvals,
                .approval_timeout_ms = req.approval_timeout_ms,
            }, client, sink, cancel_flag) catch |err| {
                self.finishSessionLoop(session_id, if (err == error.Cancelled) .stopped else .failed);
                self.syncVoidView(engine, session_id);
                return err;
            };
            defer outcome.deinit(gpa);

            if (next_prompt_owned) |p| {
                gpa.free(p);
                next_prompt_owned = null;
            }

            // Check if the model called `(loop/done ...)` during this turn.
            if (self.consumeDoneRequest(session_id)) {
                if (req.verify_cmd) |vcmd| {
                    const vres = try self.runVerifyCmd(engine, gpa, session_id, vcmd, client);
                    defer gpa.free(vres.output);
                    self.setVerifyOutput(session_id, vres.output);
                    if (vres.exit_code == 0) {
                        self.finishSessionLoop(session_id, .done);
                        break;
                    }
                    // Verification failed: reject done and feed output back to next iteration.
                    next_prompt_owned = try gpa.print(
                        "[loop {d}/{d}] Verification command `{s}` failed (exit={d}). Fix the failure and call (loop/done ...) again:\n{s}",
                        .{ iter + 1, max_iters, vcmd, vres.exit_code, clipTail(vres.output, 2400) },
                    );
                    consecutive_no_progress = 0;
                    self.syncVoidView(engine, session_id);
                    continue;
                }
                self.finishSessionLoop(session_id, .done);
                break;
            }

            // Stall detection: 1-step turn with no tools (and no loop/continue or loop/done) twice in a row.
            const noted_progress = self.consumeProgressSignal(session_id);
            if (!noted_progress and outcome.steps <= 1 and outcome.stop_reason != .tool_calls) {
                consecutive_no_progress += 1;
                if (consecutive_no_progress >= 2) {
                    self.finishSessionLoop(session_id, .stalled);
                    break;
                }
                next_prompt_owned = try gpa.print(
                    "[loop {d}/{d}] No tool call or (loop/done ...) detected. Take the next concrete action or call (loop/done {{:summary \"...\"}}) in eval to finish.",
                    .{ iter + 1, max_iters },
                );
            } else {
                consecutive_no_progress = 0;
            }

            // Gentle auto-compaction past 80% max_ctx, preserving goal + /void/self/loop notes.
            if (max_ctx > 0 and outcome.prompt_tokens > 0 and (@as(u64, outcome.prompt_tokens) * 5 >= @as(u64, max_ctx) * 4)) {
                const instr = try gpa.print(
                    "Preserve active /loop goal (`{s}`), exact progress, remaining tasks, and /void/self/loop checkpoints.",
                    .{req.goal},
                );
                defer gpa.free(instr);
                if (engine.runCompact(gpa, session_id, .{ .instructions = instr }, client, cancel_flag)) |*comp_c| {
                    var comp = comp_c.*;
                    comp.deinit(gpa);
                } else |err| {
                    log.warn("/loop auto-compact skipped: {t}", .{err});
                }
            }

            if (iter < max_iters and delay_sec > 0) {
                self.sleepCancelable(session_id, delay_sec, cancel_flag);
            }
        }

        if (self.isRunning(session_id)) {
            self.finishSessionLoop(session_id, .max_iters);
        }
        self.syncVoidView(engine, session_id);
        return self.snapshot(gpa, session_id);
    }

    fn beginSessionLoop(
        self: *LoopManager,
        session_id: []const u8,
        goal: []const u8,
        max_iters: u32,
        delay_sec: u32,
        verify_cmd: ?[]const u8,
    ) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        for (self.entries.items, 0..) |*e, i| {
            if (std.mem.eql(u8, e.session_id, session_id)) {
                var old = self.entries.swapRemove(i);
                old.deinit(self.gpa);
                break;
            }
        }
        if (self.entries.items.len >= max_tracked_sessions) {
            var evicted = self.entries.orderedRemove(0);
            evicted.deinit(self.gpa);
        }

        const now = nowSec(self.io);
        const sid_dup = try self.gpa.dupe(u8, session_id);
        errdefer self.gpa.free(sid_dup);
        const goal_dup = try self.gpa.dupe(u8, goal);
        errdefer self.gpa.free(goal_dup);
        const vcmd_dup = if (verify_cmd) |v| try self.gpa.dupe(u8, v) else null;
        errdefer if (vcmd_dup) |v| self.gpa.free(v);

        try self.entries.append(self.gpa, .{
            .session_id = sid_dup,
            .status = .running,
            .goal = goal_dup,
            .iter = 0,
            .max_iters = max_iters,
            .delay_sec = delay_sec,
            .verify_cmd = vcmd_dup,
            .started_ts = now,
            .updated_ts = now,
        });
    }

    fn setIter(self: *LoopManager, session_id: []const u8, iter: u32) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findMutLocked(session_id)) |e| {
            e.iter = iter;
            e.updated_ts = nowSec(self.io);
        }
    }

    fn isStopRequested(self: *LoopManager, session_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.findMutLocked(session_id) orelse return true;
        return e.stop_requested;
    }

    fn consumeDoneRequest(self: *LoopManager, session_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.findMutLocked(session_id) orelse return false;
        const was = e.done_requested;
        e.done_requested = false;
        return was;
    }

    fn setVerifyOutput(self: *LoopManager, session_id: []const u8, out: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const e = self.findMutLocked(session_id) orelse return;
        const dup = self.gpa.dupe(u8, clipTail(out, 1024)) catch return;
        if (e.last_verify_output) |old| self.gpa.free(old);
        e.last_verify_output = dup;
        e.updated_ts = nowSec(self.io);
    }

    fn finishSessionLoop(self: *LoopManager, session_id: []const u8, status: autonomy.LoopStatus) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findMutLocked(session_id)) |e| {
            e.status = status;
            e.updated_ts = nowSec(self.io);
        }
    }

    fn runVerifyCmd(
        _: *LoopManager,
        engine: *core.Engine,
        gpa: Allocator,
        session_id: []const u8,
        cmd: []const u8,
        client: llm.Client,
    ) core.Error!struct { exit_code: i32, output: []u8 } {
        var refs = try engine.store.loadRefs(session_id);
        defer refs.deinit();
        var cfg = try engine.tools_reg.loadConfig(gpa, refs.refs.cwd);
        defer cfg.deinit();
        const Payload = struct { cmd: []const u8 };
        const args = try std.json.Stringify.valueAlloc(gpa, Payload{ .cmd = cmd }, .{});
        defer gpa.free(args);
        const tr = try engine.executeToolGuarded(gpa, &cfg, session_id, refs.refs.cwd, "bash", args, client);
        defer {
            for (tr.images) |im| gpa.free(im);
            if (tr.images.len > 0) gpa.free(tr.images);
        }
        return .{ .exit_code = tr.exit_code, .output = tr.output };
    }

    fn sleepCancelable(self: *LoopManager, session_id: []const u8, delay_sec: u32, cancel_flag: *const std.atomic.Value(bool)) void {
        var rem_ms: u64 = @as(u64, delay_sec) * 1000;
        while (rem_ms > 0) {
            if (cancel_flag.load(.acquire) or self.isStopRequested(session_id)) return;
            const step = @min(rem_ms, 100);
            self.io.sleep(.fromMilliseconds(@intCast(step)), .awake) catch return;
            rem_ms -= step;
        }
    }

    fn findMutLocked(self: *LoopManager, session_id: []const u8) ?*LoopEntry {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.session_id, session_id)) return e;
        }
        return null;
    }
};

fn clipTail(s: []const u8, max_len: usize) []const u8 {
    return if (s.len > max_len) s[s.len - max_len ..] else s;
}

fn nowSec(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}
