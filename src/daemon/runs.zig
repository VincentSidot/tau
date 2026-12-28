//! Daemon-owned session runs (`RunRegistry`) with bounded replayable event rings,
//! delta/reasoning coalescing on replay, multi-subscriber SSE attach/detach,
//! slow-subscriber resync eviction, and RAM-only vault-lock scrubbing (`#47`).

const std = @import("std");
const protocol = @import("protocol");
const core = @import("core");
const client_tools = @import("client_tools.zig");

const Allocator = std.mem.Allocator;

/// Default maximum buffered events per run (matches tau-studio TurnHub reference).
pub const default_ring_capacity: usize = 8_000;
/// Maximum retained finished runs in RAM before oldest finished runs are evicted.
pub const max_finished_runs: usize = 100;
/// Retention TTL (seconds) for finished runs after completion.
pub const finished_ttl_s: i64 = 120;
/// SSE keepalive comment interval (milliseconds).
pub const sse_ping_interval_ms: i64 = 15_000;
/// Default grace period (ms) when `client_tool` has `timeout_ms == 0` and 0 subscribers.
pub const default_no_sub_grace_ms: u32 = 15_000;

const RingEntry = struct {
    seq: u64 = 0,
    kind: protocol.EventKind = .delta,
    /// For `.delta`/`.reasoning`: raw UTF-8 text (zero JSON overhead in ring, coalesced on replay).
    /// For all other kinds: pre-serialized `TurnEvent` JSON bytes.
    payload: []u8 = &.{},
    /// For `.tool_call_request` / `.image_step`: `call_id` for dedup/skip on replay.
    call_id: []u8 = &.{},
    /// For `.image_step`: 0-based image index so replay keeps only the latest preview per image (`#55`).
    image_idx: u32 = 0,

    fn deinit(self: *RingEntry, gpa: Allocator) void {
        if (self.payload.len > 0) gpa.free(self.payload);
        if (self.call_id.len > 0) gpa.free(self.call_id);
        self.* = .{};
    }
};

/// One daemon-owned run (turn, loop, or cron) with a refcounted lifecycle so
/// concurrent subscribers never use-after-free even if the finished run is evicted.
pub const SessionRun = struct {
    gpa: Allocator,
    io: std.Io,
    run_id: []u8,
    session_id: []u8,
    kind: protocol.RunKind,
    prompt: []u8,
    detach: bool,
    encrypted_or_private: bool,
    started_ts: i64,
    ring_cap: usize,

    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    status: protocol.RunStatus = .running,
    finished_ts: ?i64 = null,
    dropped_for_lock: bool = false,

    cancel_flag: std.atomic.Value(bool) = .init(false),
    subscribers: std.atomic.Value(u32) = .init(0),
    ref_count: std.atomic.Value(u32) = .init(1),

    ring: []RingEntry,
    ring_head: usize = 0,
    ring_len: usize = 0,
    last_seq: u64 = 0,
    oldest_seq: u64 = 1,

    thread: ?std.Thread = null,
    thread_joined: bool = false,
    last_phase: ?[]const u8 = null,
    on_event_ctx: ?*anyopaque = null,
    onPhaseFn: ?*const fn (ctx: *anyopaque, session_id: []const u8, run_id: []const u8, phase: []const u8) void = null,
    onApprovalFn: ?*const fn (ctx: *anyopaque, session_id: []const u8, run_id: []const u8, approval_id_opt: ?[]const u8, cmd_opt: ?[]const u8) void = null,
    onApprovalResolvedFn: ?*const fn (ctx: *anyopaque, session_id: []const u8, run_id: []const u8, approval_id_opt: ?[]const u8, status_opt: ?[]const u8) void = null,

    /// Allocates and initializes a new `SessionRun` with `ref_count = 1`.
    pub fn create(
        gpa: Allocator,
        io: std.Io,
        run_id: []const u8,
        session_id: []const u8,
        kind: protocol.RunKind,
        prompt: []const u8,
        detach: bool,
        encrypted_or_private: bool,
        ring_cap: usize,
    ) Allocator.Error!*SessionRun {
        const cap = @max(@as(usize, 8), ring_cap);
        const self = try gpa.create(SessionRun);
        errdefer gpa.destroy(self);

        const rid = try gpa.dupe(u8, run_id);
        errdefer gpa.free(rid);
        const sid = try gpa.dupe(u8, session_id);
        errdefer gpa.free(sid);
        const pclip = protocol.truncateUtf8(prompt, 256);
        const pdup = try gpa.dupe(u8, pclip);
        errdefer gpa.free(pdup);
        const ring = try gpa.alloc(RingEntry, cap);
        @memset(ring, .{});

        self.* = .{
            .gpa = gpa,
            .io = io,
            .run_id = rid,
            .session_id = sid,
            .kind = kind,
            .prompt = pdup,
            .detach = detach,
            .encrypted_or_private = encrypted_or_private,
            .started_ts = nowUnixSec(io),
            .ring_cap = cap,
            .ring = ring,
        };
        return self;
    }

    /// Increments the atomic reference count.
    pub fn retain(self: *SessionRun) void {
        _ = self.ref_count.fetchAdd(1, .acq_rel);
    }

    /// Decrements the reference count and destroys the run when it reaches zero.
    pub fn release(self: *SessionRun) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.joinThreadIfNeeded();
            for (self.ring) |*e| e.deinit(self.gpa);
            self.gpa.free(self.ring);
            self.gpa.free(self.run_id);
            self.gpa.free(self.session_id);
            self.gpa.free(self.prompt);
            self.gpa.destroy(self);
        }
    }

    /// Joins the worker thread exactly once if one was attached.
    pub fn joinThreadIfNeeded(self: *SessionRun) void {
        self.mu.lockUncancelable(self.io);
        const th = if (!self.thread_joined) self.thread else null;
        if (th != null) {
            self.thread_joined = true;
            self.thread = null;
        }
        self.mu.unlock(self.io);
        if (th) |t| t.join();
    }

    /// Returns a generic `core.EventSink` pushing every event into this run's ring.
    pub fn asEventSink(self: *SessionRun) core.EventSink {
        return .{ .ctx = self, .emitFn = emitSinkCallback };
    }

    fn emitSinkCallback(raw: *anyopaque, ev: protocol.TurnEvent) void {
        const self: *SessionRun = @ptrCast(@alignCast(raw));
        self.pushEvent(ev);
    }

    /// Appends one `TurnEvent` to the bounded ring and wakes all waiting subscribers.
    /// Never blocks on slow subscribers.
    pub fn pushEvent(self: *SessionRun, ev: protocol.TurnEvent) void {
        // Prepare payload outside the lock so JSON serialization never contends with readers.
        var payload: []u8 = &.{};
        var cid: []u8 = &.{};
        if (ev.type == .delta or ev.type == .reasoning) {
            const t = ev.text orelse "";
            if (t.len == 0) return;
            payload = self.gpa.dupe(u8, t) catch return;
        } else {
            payload = std.json.Stringify.valueAlloc(self.gpa, ev, .{ .emit_null_optional_fields = false }) catch return;
            if (ev.type == .tool_call_request or ev.type == .image_step) {
                if (ev.call_id) |c| {
                    cid = self.gpa.dupe(u8, c) catch {
                        self.gpa.free(payload);
                        return;
                    };
                }
            }
        }

        self.mu.lockUncancelable(self.io);
        if (self.dropped_for_lock) {
            self.mu.unlock(self.io);
            if (payload.len > 0) self.gpa.free(payload);
            if (cid.len > 0) self.gpa.free(cid);
            return;
        }

        // For `image_step`, compact any previous buffered entry for the same `(call_id, image)`
        // so replay retains ONLY the latest preview per image and never floods the ring (`#55`).
        const img_key: u32 = ev.image orelse 0;
        if (ev.type == .image_step and self.ring_len > 0) {
            var pos: usize = 0;
            while (pos < self.ring_len) : (pos += 1) {
                const idx = (self.ring_head + pos) % self.ring_cap;
                const slot = &self.ring[idx];
                if (slot.kind == .image_step and slot.image_idx == img_key and std.mem.eql(u8, slot.call_id, cid)) {
                    slot.deinit(self.gpa);
                    var k = pos;
                    while (k + 1 < self.ring_len) : (k += 1) {
                        const dst = (self.ring_head + k) % self.ring_cap;
                        const src = (self.ring_head + k + 1) % self.ring_cap;
                        self.ring[dst] = self.ring[src];
                    }
                    const tail = (self.ring_head + self.ring_len - 1) % self.ring_cap;
                    self.ring[tail] = .{};
                    self.ring_len -= 1;
                    break;
                }
            }
        }

        self.last_seq += 1;
        const seq = self.last_seq;
        const slot_idx = if (self.ring_len < self.ring_cap) blk: {
            const idx = (self.ring_head + self.ring_len) % self.ring_cap;
            self.ring_len += 1;
            break :blk idx;
        } else blk: {
            const idx = self.ring_head;
            self.ring[idx].deinit(self.gpa);
            self.ring_head = (self.ring_head + 1) % self.ring_cap;
            self.oldest_seq = self.ring[self.ring_head].seq;
            break :blk idx;
        };

        self.ring[slot_idx] = .{
            .seq = seq,
            .kind = ev.type,
            .payload = payload,
            .call_id = cid,
            .image_idx = img_key,
        };
        if (self.oldest_seq == 0) self.oldest_seq = seq;

        const next_phase: ?[]const u8 = switch (ev.type) {
            .reasoning => "thinking",
            .delta => "answering",
            .tool_start, .tool_call_request => "tool",
            .approval_required => "waiting_approval",
            .image_stage => if (ev.stage) |stg|
                (if (std.mem.eql(u8, stg, "waiting") or std.mem.eql(u8, stg, "queued")) "waiting_vram" else "image")
            else
                "image",
            .image_step => "image",
            .progress => ev.phase,
            .steer_applied, .usage, .approval_resolved, .tool_end, .turn_done, .task_progress, .task_done, .resync, .image_plan, .image_version, .image_audit, .image_kept, .@"error" => null,
        };
        var emit_phase: ?[]const u8 = null;
        if (next_phase) |ph| {
            const changed = if (self.last_phase) |prev| !std.mem.eql(u8, prev, ph) else true;
            if (changed) {
                self.last_phase = ph;
                emit_phase = ph;
            }
        }

        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);

        if (emit_phase) |ph| {
            if (self.onPhaseFn) |cb| {
                if (self.on_event_ctx) |ctx| cb(ctx, self.session_id, self.run_id, ph);
            }
        }
        if (ev.type == .approval_required) {
            if (self.onApprovalFn) |cb| {
                if (self.on_event_ctx) |ctx| {
                    cb(ctx, self.session_id, self.run_id, ev.approval_id, ev.cmd orelse ev.reason);
                }
            }
        } else if (ev.type == .approval_resolved) {
            // User approvals are emitted immediately by `POST /sessions/:id/approve`;
            // timeout & cancel resolutions are emitted here with `run_id` and `approval_id` (`#64`).
            const is_non_user = if (ev.decider) |dec|
                std.mem.eql(u8, dec, "timeout") or std.mem.eql(u8, dec, "cancel")
            else
                false;
            if (is_non_user) {
                if (self.onApprovalResolvedFn) |cb| {
                    if (self.on_event_ctx) |ctx| {
                        const st = if (std.mem.eql(u8, ev.decider.?, "cancel")) "cancelled" else "timeout";
                        cb(ctx, self.session_id, self.run_id, ev.approval_id, st);
                    }
                }
            }
        }
    }

    /// Marks the run finished with `final_status` and wakes all waiting subscribers.
    pub fn finish(self: *SessionRun, final_status: protocol.RunStatus) void {
        self.mu.lockUncancelable(self.io);
        self.status = final_status;
        self.finished_ts = nowUnixSec(self.io);
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Requests cancellation and wakes waiting subscribers.
    pub fn cancel(self: *SessionRun) void {
        self.cancel_flag.store(true, .release);
        self.mu.lockUncancelable(self.io);
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Scrubs all buffered ring events from RAM (called on vault lock, `#47`).
    pub fn scrubRingForVaultLock(self: *SessionRun) void {
        self.cancel_flag.store(true, .release);
        self.mu.lockUncancelable(self.io);
        self.dropped_for_lock = true;
        for (self.ring) |*e| e.deinit(self.gpa);
        self.ring_head = 0;
        self.ring_len = 0;
        self.oldest_seq = self.last_seq + 1;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Snapshots `RunInfo` into `arena` (for `GET /sessions/:id/run`).
    pub fn snapshotInfo(self: *SessionRun, arena: Allocator) Allocator.Error!protocol.RunInfo {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return .{
            .run_id = try arena.dupe(u8, self.run_id),
            .session_id = try arena.dupe(u8, self.session_id),
            .kind = self.kind,
            .status = self.status,
            .prompt = try arena.dupe(u8, self.prompt),
            .last_seq = self.last_seq,
            .started_ts = self.started_ts,
            .finished_ts = self.finished_ts,
            .detach = self.detach,
            .subscribers = self.subscribers.load(.acquire),
        };
    }

    /// Attaches one SSE subscriber to this run, replaying from `after_seq` (merging
    /// consecutive `delta`/`reasoning` tokens and skipping answered `tool_call_request`s)
    /// then streaming live until completion, disconnect, or slow-subscriber `resync`.
    pub fn streamToWriter(
        self: *SessionRun,
        gpa: Allocator,
        writer: *std.Io.Writer,
        flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
        flush_ctx: ?*anyopaque,
        client_fd: ?std.posix.fd_t,
        after_seq: u64,
        cancel_on_disconnect: bool,
        pending_calls: ?*client_tools.PendingClientCalls,
    ) void {
        _ = self.subscribers.fetchAdd(1, .acq_rel);
        var finished_cleanly = false;
        defer {
            _ = self.subscribers.fetchSub(1, .acq_rel);
            if (cancel_on_disconnect and !finished_cleanly) {
                self.cancel();
                if (pending_calls) |pc| pc.wakeAll(self.io);
            }
        }

        const BatchItem = struct {
            seq: u64,
            kind: protocol.EventKind,
            data: []u8,
            is_raw_text: bool,
        };

        var cursor: u64 = after_seq;
        var batch: std.ArrayList(BatchItem) = .empty;
        defer {
            for (batch.items) |it| gpa.free(it.data);
            batch.deinit(gpa);
        }

        var last_ping_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        const ping_ns: i96 = sse_ping_interval_ms * std.time.ns_per_ms;

        while (true) {
            for (batch.items) |it| gpa.free(it.data);
            batch.clearRetainingCapacity();

            var need_resync = false;
            var is_done = false;
            var is_replay = false;

            self.mu.lockUncancelable(self.io);
            if (self.dropped_for_lock) {
                need_resync = true;
            } else if (self.ring_len > 0 and cursor + 1 < self.oldest_seq and (cursor > 0 or self.oldest_seq > 1)) {
                // Cursor fell behind ring start (either initial `after` too old, or slow subscriber).
                need_resync = true;
            } else if (self.last_seq > cursor) {
                is_replay = (self.last_seq - cursor) > 1;
                var pos: usize = 0;
                while (pos < self.ring_len and self.ring[(self.ring_head + pos) % self.ring_cap].seq <= cursor) : (pos += 1) {}

                var drained: usize = 0;
                while (pos < self.ring_len and drained < 256) {
                    const idx = (self.ring_head + pos) % self.ring_cap;
                    const entry = &self.ring[idx];

                    // Coalesce consecutive `.delta` or `.reasoning` events keeping highest `seq`.
                    if (entry.kind == .delta or entry.kind == .reasoning) {
                        const kind = entry.kind;
                        var merged: std.ArrayList(u8) = .empty;
                        var high_seq = entry.seq;
                        while (pos < self.ring_len and drained < 256) {
                            const e2 = &self.ring[(self.ring_head + pos) % self.ring_cap];
                            if (e2.kind != kind) break;
                            merged.appendSlice(gpa, e2.payload) catch {
                                merged.deinit(gpa);
                                self.mu.unlock(self.io);
                                return;
                            };
                            high_seq = e2.seq;
                            pos += 1;
                            drained += 1;
                        }
                        const owned = merged.toOwnedSlice(gpa) catch {
                            merged.deinit(gpa);
                            self.mu.unlock(self.io);
                            return;
                        };
                        batch.append(gpa, .{ .seq = high_seq, .kind = kind, .data = owned, .is_raw_text = true }) catch {
                            gpa.free(owned);
                            self.mu.unlock(self.io);
                            return;
                        };
                        cursor = high_seq;
                        continue;
                    }

                    // For `tool_call_request`, replay only while still unanswered (`#47`).
                    if (entry.kind == .tool_call_request and is_replay and entry.call_id.len > 0) {
                        if (pending_calls) |pc| {
                            if (!pc.isPending(self.io, self.session_id, entry.call_id)) {
                                cursor = entry.seq;
                                pos += 1;
                                drained += 1;
                                continue;
                            }
                        }
                    }

                    const dup = gpa.dupe(u8, entry.payload) catch {
                        self.mu.unlock(self.io);
                        return;
                    };
                    batch.append(gpa, .{ .seq = entry.seq, .kind = entry.kind, .data = dup, .is_raw_text = false }) catch {
                        gpa.free(dup);
                        self.mu.unlock(self.io);
                        return;
                    };
                    cursor = entry.seq;
                    pos += 1;
                    drained += 1;
                }
                if (pos >= self.ring_len and cursor < self.last_seq) cursor = self.last_seq;
            } else if (self.status != .running) {
                is_done = true;
            } else {
                // Wait on Condition in 250 ms slices so peer disconnect and 15 s pings are prompt.
                self.cond.waitTimeout(self.io, &self.mu, .{
                    .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake },
                }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => {},
                };
            }
            self.mu.unlock(self.io);

            if (need_resync) {
                _ = writeSseResync(writer, flushFn, flush_ctx);
                finished_cleanly = true;
                return;
            }

            for (batch.items) |it| {
                const ok = if (it.is_raw_text)
                    writeSseTextEvent(gpa, writer, flushFn, flush_ctx, it.seq, it.kind, it.data)
                else
                    writeSseFrame(writer, flushFn, flush_ctx, it.seq, it.data);
                if (!ok) return;
                last_ping_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
            }

            if (is_done) {
                finished_cleanly = true;
                return;
            }

            if (batch.items.len == 0) {
                if (client_fd) |fd| {
                    if (client_tools.isPeerDisconnected(fd)) return;
                }
                const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
                if (now_ns - last_ping_ns >= ping_ns) {
                    if (!writeSsePing(writer, flushFn, flush_ctx)) return;
                    last_ping_ns = now_ns;
                }
            }
        }
    }
};

/// Daemon-wide registry of active and recently-finished `SessionRun`s (`#47`).
pub const RunRegistry = struct {
    gpa: Allocator,
    io: std.Io,
    ring_cap: usize = default_ring_capacity,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    next_run_num: u64 = 1,
    runs: std.ArrayList(*SessionRun) = .empty,

    /// Initializes an empty `RunRegistry`.
    pub fn init(gpa: Allocator, io: std.Io) RunRegistry {
        return .{ .gpa = gpa, .io = io };
    }

    /// Cancels all running runs, joins every worker thread, and frees all rings.
    pub fn deinit(self: *RunRegistry) void {
        self.mu.lockUncancelable(self.io);
        const owned = self.runs.toOwnedSlice(self.gpa) catch &.{};
        for (owned) |r| r.cancel();
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);

        for (owned) |r| {
            r.joinThreadIfNeeded();
            r.release();
        }
        if (owned.len > 0) self.gpa.free(owned);
        self.runs.deinit(self.gpa);
    }

    /// Allocates and registers a new active run for `session_id`, enforcing at most
    /// one active run per session (waits briefly if an already-cancelling run is unwinding).
    /// Returns a retained `*SessionRun` (caller must `release()`).
    pub fn beginRun(
        self: *RunRegistry,
        session_id: []const u8,
        kind: protocol.RunKind,
        prompt: []const u8,
        detach: bool,
        encrypted_or_private: bool,
    ) error{ OutOfMemory, SessionBusy }!*SessionRun {
        self.pruneFinished();

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const start_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        const max_wait_ns: i96 = 5_000 * std.time.ns_per_ms;
        while (self.findActiveLocked(session_id)) |existing| {
            if (!existing.cancel_flag.load(.acquire)) return error.SessionBusy;
            const elapsed = std.Io.Clock.awake.now(self.io).nanoseconds - start_ns;
            if (elapsed >= max_wait_ns) return error.SessionBusy;
            self.cond.waitTimeout(self.io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
        }

        const seq = self.next_run_num;
        self.next_run_num += 1;
        var id_buf: [32]u8 = undefined;
        const rid = std.mem.print(&id_buf, "run-{d}", .{seq}) catch "run";

        const run = try SessionRun.create(
            self.gpa,
            self.io,
            rid,
            session_id,
            kind,
            prompt,
            detach,
            encrypted_or_private,
            self.ring_cap,
        );
        errdefer run.release();
        try self.runs.append(self.gpa, run);
        run.retain(); // caller's ref
        return run;
    }

    /// Marks `run` completed, notifies waiters, and prunes stale finished runs.
    pub fn completeRun(self: *RunRegistry, run: *SessionRun, final_status: protocol.RunStatus) void {
        run.finish(final_status);
        self.mu.lockUncancelable(self.io);
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Returns a retained pointer to the active or most recent finished run for `session_id`.
    pub fn latestForSession(self: *RunRegistry, session_id: []const u8) ?*SessionRun {
        self.pruneFinished();
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var i = self.runs.items.len;
        while (i > 0) {
            i -= 1;
            const r = self.runs.items[i];
            if (std.mem.eql(u8, r.session_id, session_id) and !r.dropped_for_lock) {
                r.retain();
                return r;
            }
        }
        return null;
    }

    /// Cancels the active run for `session_id` (returns `true` if one was running).
    pub fn cancelSession(self: *RunRegistry, session_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findActiveLocked(session_id)) |r| {
            r.cancel();
            self.cond.broadcast(self.io);
            return true;
        }
        return false;
    }

    /// Returns `true` if any run is currently active.
    pub fn hasActiveRuns(self: *RunRegistry) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.runs.items) |r| {
            if (r.status == .running) return true;
        }
        return false;
    }

    /// Cancels all active runs and drops all buffered rings from RAM on vault lock (`#47`).
    pub fn dropAllOnVaultLock(self: *RunRegistry) void {
        self.mu.lockUncancelable(self.io);
        var to_release: std.ArrayList(*SessionRun) = .empty;
        var i: usize = 0;
        while (i < self.runs.items.len) {
            const r = self.runs.items[i];
            r.scrubRingForVaultLock();
            if (r.status != .running) {
                _ = self.runs.orderedRemove(i);
                to_release.append(self.gpa, r) catch r.release();
            } else {
                i += 1;
            }
        }
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);

        for (to_release.items) |r| r.release();
        to_release.deinit(self.gpa);
    }

    /// Reaps finished runs past `finished_ttl_s` or exceeding `max_finished_runs`,
    /// joining their worker threads outside the registry mutex.
    pub fn pruneFinished(self: *RunRegistry) void {
        const now_s = nowUnixSec(self.io);
        var to_release: std.ArrayList(*SessionRun) = .empty;
        defer to_release.deinit(self.gpa);

        self.mu.lockUncancelable(self.io);
        var finished_count: usize = 0;
        var i: usize = self.runs.items.len;
        while (i > 0) {
            i -= 1;
            const r = self.runs.items[i];
            if (r.status == .running) continue;
            finished_count += 1;
            const expired = if (r.finished_ts) |ft| (now_s - ft) > finished_ttl_s else false;
            if (expired or finished_count > max_finished_runs) {
                _ = self.runs.orderedRemove(i);
                to_release.append(self.gpa, r) catch r.release();
            }
        }
        self.mu.unlock(self.io);

        for (to_release.items) |r| r.release();
    }

    fn findActiveLocked(self: *const RunRegistry, session_id: []const u8) ?*SessionRun {
        for (self.runs.items) |r| {
            if (r.status == .running and std.mem.eql(u8, r.session_id, session_id)) return r;
        }
        return null;
    }
};

fn flushWriter(writer: *std.Io.Writer, flushFn: ?*const fn (ctx: *anyopaque) anyerror!void, flush_ctx: ?*anyopaque) bool {
    writer.flush() catch return false;
    if (flushFn) |f| {
        f(flush_ctx orelse return false) catch return false;
    }
    return true;
}

fn writeSseFrame(
    writer: *std.Io.Writer,
    flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
    flush_ctx: ?*anyopaque,
    seq: u64,
    json: []const u8,
) bool {
    var id_buf: [32]u8 = undefined;
    const id_line = std.mem.print(&id_buf, "id: {d}\ndata: ", .{seq}) catch return false;
    writer.writeAll(id_line) catch return false;
    writer.writeAll(json) catch return false;
    writer.writeAll("\n\n") catch return false;
    return flushWriter(writer, flushFn, flush_ctx);
}

fn writeSseTextEvent(
    gpa: Allocator,
    writer: *std.Io.Writer,
    flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
    flush_ctx: ?*anyopaque,
    seq: u64,
    kind: protocol.EventKind,
    text: []const u8,
) bool {
    const json = std.json.Stringify.valueAlloc(gpa, protocol.TurnEvent{
        .type = kind,
        .text = text,
    }, .{ .emit_null_optional_fields = false }) catch return false;
    defer gpa.free(json);
    return writeSseFrame(writer, flushFn, flush_ctx, seq, json);
}

fn writeSseResync(
    writer: *std.Io.Writer,
    flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
    flush_ctx: ?*anyopaque,
) bool {
    writer.writeAll("data: {\"type\":\"resync\",\"message\":\"event ring overwritten; reload session state\"}\n\n") catch return false;
    return flushWriter(writer, flushFn, flush_ctx);
}

fn writeSsePing(
    writer: *std.Io.Writer,
    flushFn: ?*const fn (ctx: *anyopaque) anyerror!void,
    flush_ctx: ?*anyopaque,
) bool {
    writer.writeAll(": ping\n\n") catch return false;
    return flushWriter(writer, flushFn, flush_ctx);
}

fn nowUnixSec(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

test "RunRegistry #47: delta merge on replay, resync on stale cursor, client_tool filter, vault lock scrub & bounded cap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var reg = RunRegistry.init(gpa, io);
    reg.ring_cap = 16;
    defer reg.deinit();

    // 1. Start run, push 3 deltas + 1 tool_call_request + 1 turn_done.
    const run = try reg.beginRun("s-1", .turn, "hello", true, false);
    defer run.release();

    var pc: client_tools.PendingClientCalls = .{};
    defer pc.deinit(gpa);
    try pc.register(gpa, io, "s-1", "tc-done");
    try pc.register(gpa, io, "s-1", "tc-live");
    _ = pc.submit(gpa, io, "s-1", .{ .call_id = "tc-done", .output = "ok", .exit_code = 0 });

    run.pushEvent(.{ .type = .delta, .text = "Hel" });
    run.pushEvent(.{ .type = .delta, .text = "lo " });
    run.pushEvent(.{ .type = .delta, .text = "world" });
    run.pushEvent(.{ .type = .tool_call_request, .call_id = "tc-done", .name = "desktop", .arguments = "{}" });
    run.pushEvent(.{ .type = .tool_call_request, .call_id = "tc-live", .name = "desktop", .arguments = "{}" });
    run.pushEvent(.{ .type = .turn_done, .head = "n2", .steps = 1 });
    reg.completeRun(run, .done);

    // Replay from 0: 3 deltas merge into ONE "Hello world" with id: 3; tc-done skipped; tc-live kept.
    var out1: std.Io.Writer.Allocating = .init(gpa);
    defer out1.deinit();
    run.streamToWriter(gpa, &out1.writer, null, null, null, 0, false, &pc);
    const s1 = out1.written();
    try std.testing.expect(std.mem.find(u8, s1, "id: 3\ndata: {\"type\":\"delta\",\"text\":\"Hello world\"}") != null);
    try std.testing.expect(std.mem.find(u8, s1, "tc-done") == null);
    try std.testing.expect(std.mem.find(u8, s1, "tc-live") != null);
    try std.testing.expect(std.mem.find(u8, s1, "id: 6\n") != null);

    // 2. Overflow ring (cap=16) and verify stale `after` emits `resync`.
    const run2 = try reg.beginRun("s-2", .turn, "big", true, false);
    defer run2.release();
    for (0..25) |_| {
        run2.pushEvent(.{ .type = .delta, .text = "x" });
    }
    reg.completeRun(run2, .done);
    var out2: std.Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    run2.streamToWriter(gpa, &out2.writer, null, null, null, 2, false, null);
    try std.testing.expect(std.mem.find(u8, out2.written(), "\"type\":\"resync\"") != null);

    // 3. Vault lock scrubs buffered rings.
    reg.dropAllOnVaultLock();
    try std.testing.expect(reg.latestForSession("s-1") == null);

    // 4. Bounded finished runs: 105 finished runs prune cleanly down to <= max_finished_runs.
    for (0..105) |k| {
        var sb: [32]u8 = undefined;
        const sid = try std.mem.print(&sb, "s-cap-{d}", .{k});
        const rk = try reg.beginRun(sid, .turn, "p", true, false);
        reg.completeRun(rk, .done);
        rk.release();
    }
    reg.pruneFinished();
    try std.testing.expect(reg.runs.items.len <= max_finished_runs);

    // 5. client_tools timeout_ms=0 with 0 subscribers fails after grace period instead of hanging forever.
    var subs = std.atomic.Value(u32).init(0);
    var cancel_f = std.atomic.Value(bool).init(false);
    try pc.register(gpa, io, "s-grace", "tc-orphan");
    var gout = try pc.awaitResultWithGrace(gpa, io, "s-grace", "tc-orphan", 0, &cancel_f, null, &subs, 50);
    defer gout.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 124), gout.exit_code);
    try std.testing.expect(std.mem.find(u8, gout.output, "no attached subscriber") != null);
}

test "SessionRun image_step compaction retains only latest preview per image across 4x12 steps and two subscribers (#55)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var reg = RunRegistry.init(gpa, io);
    defer reg.deinit();
    reg.ring_cap = 16;

    const run = try reg.beginRun("s-img", .turn, "draw 4", true, false);
    defer run.release();

    // Push 4 images x 12 denoising steps = 48 events into a ring of capacity 16.
    for (0..4) |img_i| {
        for (1..13) |st| {
            var pbuf: [64]u8 = undefined;
            const prev_b64 = try std.mem.print(&pbuf, "IMG{d}_STEP{d}", .{ img_i, st });
            run.pushEvent(.{
                .type = .image_step,
                .call_id = "call-img-1",
                .image = @intCast(img_i),
                .images = 4,
                .step = .{ .num = @intCast(st) },
                .steps = 12,
                .preview = .{ .mime = "image/png", .w = 128, .h = 96, .b64 = prev_b64 },
            });
        }
    }
    reg.completeRun(run, .done);

    // Ring must hold ONLY 4 entries (latest step 12 for each of the 4 images), never overflowing cap 16!
    try std.testing.expectEqual(@as(usize, 4), run.ring_len);

    // Two independent subscribers replaying from 0 both see only step 12 for images 0..3.
    for (0..2) |_| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        run.streamToWriter(gpa, &out.writer, null, null, null, 0, false, null);
        const s = out.written();
        try std.testing.expect(std.mem.find(u8, s, "IMG0_STEP12") != null);
        try std.testing.expect(std.mem.find(u8, s, "IMG1_STEP12") != null);
        try std.testing.expect(std.mem.find(u8, s, "IMG2_STEP12") != null);
        try std.testing.expect(std.mem.find(u8, s, "IMG3_STEP12") != null);
        try std.testing.expect(std.mem.find(u8, s, "IMG0_STEP1\"") == null);
    }
}
