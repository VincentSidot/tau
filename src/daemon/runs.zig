//! Daemon-owned session runs (`RunRegistry`) with bounded replayable event rings,
//! delta/reasoning coalescing on replay, multi-subscriber SSE attach/detach,
//! slow-subscriber resync eviction, and RAM-only vault-lock scrubbing (`#47`).

const std = @import("std");
const protocol = @import("protocol");
const core = @import("core");
const client_tools = @import("client_tools.zig");
const run_sse = @import("run_sse.zig");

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
    /// For `.tool_call_request` / `.tool_start` / `.tool_end` / `.image_stage` / `.image_step` / `.image_done`.
    call_id: []u8 = &.{},
    /// Per-`call_id` invocation generation so repeated `call_1` calls never overwrite prior pictures (`#89`).
    call_gen: u32 = 0,
    /// For `.image_stage` / `.image_step` / `.image_done`: 0-based image index (`#55`, `#89`).
    image_idx: u32 = 0,

    fn deinit(self: *RingEntry, gpa: Allocator) void {
        if (self.payload.len > 0) gpa.free(self.payload);
        if (self.call_id.len > 0) gpa.free(self.call_id);
        self.* = .{};
    }
};

const CallGenState = struct {
    gen: u32 = 0,
    active: bool = false,
};

const CompletedImage = run_sse.CompletedImage;

/// One daemon-owned run (turn, loop, or cron) with a refcounted lifecycle so
/// concurrent subscribers never use-after-free even if the finished run is evicted.
pub const SessionRun = struct {
    gpa: Allocator,
    io: std.Io,
    run_id: []u8,
    session_id: []u8,
    kind: protocol.RunKind,
    prompt: []u8,
    source: ?[]u8 = null,
    task_id: ?[]u8 = null,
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
    call_gens: std.StringHashMapUnmanaged(CallGenState) = .empty,
    completed_images: std.ArrayList(CompletedImage) = .empty,
    /// Ephemeral latest `.progress` JSON for this run (NEVER stored in ring or JSONL, `#100`).
    current_progress: ?[]u8 = null,
    progress_gen: u64 = 0,
    /// Ephemeral latest sub-agent `.progress` JSON (`task_id != null`) relayed live (`#100`).
    task_progress: ?[]u8 = null,
    task_progress_gen: u64 = 0,

    thread: ?std.Thread = null,
    thread_joined: bool = false,
    last_phase_buf: [32]u8 = @splat(0),
    last_phase_len: usize = 0,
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
            var git = self.call_gens.keyIterator();
            while (git.next()) |k| self.gpa.free(k.*);
            self.call_gens.deinit(self.gpa);
            for (self.completed_images.items) |*ci| ci.deinit(self.gpa);
            self.completed_images.deinit(self.gpa);
            if (self.current_progress) |cp| self.gpa.free(cp);
            if (self.task_progress) |tp| self.gpa.free(tp);
            self.gpa.free(self.run_id);
            self.gpa.free(self.session_id);
            self.gpa.free(self.prompt);
            if (self.source) |s| self.gpa.free(s);
            if (self.task_id) |t| self.gpa.free(t);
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

    fn updateLastPhaseLocked(self: *SessionRun, ph: []const u8) bool {
        if (ph.len == 0) return false;
        const n = @min(ph.len, self.last_phase_buf.len);
        const clipped = ph[0..n];
        if (self.last_phase_len == n and std.mem.eql(u8, self.last_phase_buf[0..n], clipped)) return false;
        @memcpy(self.last_phase_buf[0..n], clipped);
        self.last_phase_len = n;
        return true;
    }

    /// Appends one `TurnEvent` to the bounded ring and wakes all waiting subscribers.
    /// Ephemeral `.progress` events are stored ONLY as the latest snapshot (never in the
    /// replay ring or JSONL, `#100`) so mid-turn joiners get the current one first.
    pub fn pushEvent(self: *SessionRun, ev: protocol.TurnEvent) void {
        if (ev.type == .progress) {
            const pjson = std.json.Stringify.valueAlloc(self.gpa, ev, .{ .emit_null_optional_fields = false }) catch return;
            var emit_phase: ?[]const u8 = null;
            self.mu.lockUncancelable(self.io);
            if (self.dropped_for_lock or self.status != .running) {
                self.mu.unlock(self.io);
                self.gpa.free(pjson);
                return;
            }
            if (ev.task_id != null) {
                if (self.task_progress) |old| self.gpa.free(old);
                self.task_progress = pjson;
                self.task_progress_gen += 1;
            } else {
                if (self.current_progress) |old| self.gpa.free(old);
                self.current_progress = pjson;
                self.progress_gen += 1;
                if (ev.stage orelse ev.phase) |ph| {
                    if (self.updateLastPhaseLocked(ph)) {
                        emit_phase = ph;
                    }
                }
            }
            self.cond.broadcast(self.io);
            self.mu.unlock(self.io);
            if (emit_phase) |ph| {
                if (self.onPhaseFn) |cb| {
                    if (self.on_event_ctx) |ctx| cb(ctx, self.session_id, self.run_id, ph);
                }
            }
            return;
        }

        // Prepare payload outside the lock so JSON serialization never contends with readers.
        var payload: []u8 = &.{};
        var cid: []u8 = &.{};
        if (ev.type == .delta or ev.type == .reasoning) {
            const t = ev.text orelse "";
            if (t.len == 0) return;
            payload = self.gpa.dupe(u8, t) catch return;
        } else {
            payload = std.json.Stringify.valueAlloc(self.gpa, ev, .{ .emit_null_optional_fields = false }) catch return;
            const track_cid = ev.type == .tool_call_request or ev.type == .tool_start or ev.type == .tool_end or
                ev.type == .image_stage or ev.type == .image_step or ev.type == .image_done;
            if (track_cid) {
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

        // Resolve per-`call_id` invocation generation so repeated `call_1` invocations in one
        // turn never erase or merge each other's buffered image events (`#89`).
        const cur_gen = self.resolveCallGenLocked(ev.type, cid);

        // Compact buffered image events within the same `(call_id, call_gen, image)`:
        // - `image_stage`: replace previous `image_stage` for that picture (`#127`).
        // - `image_step`: replace previous `image_step` for that picture (`#55`).
        // - `image_done`: replace all `image_step`, `image_stage`, and prior `image_done` (`#89`).
        const img_key: u32 = ev.image orelse 0;
        if ((ev.type == .image_stage or ev.type == .image_step or ev.type == .image_done) and self.ring_len > 0) {
            var pos: usize = 0;
            while (pos < self.ring_len) {
                const idx = (self.ring_head + pos) % self.ring_cap;
                const slot = &self.ring[idx];
                const kind_match = if (ev.type == .image_done)
                    (slot.kind == .image_step or slot.kind == .image_stage or slot.kind == .image_done)
                else if (ev.type == .image_step)
                    (slot.kind == .image_step)
                else
                    (slot.kind == .image_stage);
                if (kind_match and slot.call_gen == cur_gen and slot.image_idx == img_key and std.mem.eql(u8, slot.call_id, cid)) {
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
                    continue;
                }
                pos += 1;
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
            .call_gen = cur_gen,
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
            .image_step, .image_done => "image",
            .progress => ev.phase,
            .steer_applied, .usage, .approval_resolved, .tool_end, .turn_done, .task_progress, .task_done, .resync, .notice, .image_plan, .image_version, .image_audit, .image_kept, .@"error" => null,
        };
        var emit_phase: ?[]const u8 = null;
        if (next_phase) |ph| {
            if (self.updateLastPhaseLocked(ph)) {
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

    fn clearProgressLocked(self: *SessionRun) void {
        if (self.current_progress) |cp| {
            self.gpa.free(cp);
            self.current_progress = null;
        }
        if (self.task_progress) |tp| {
            self.gpa.free(tp);
            self.task_progress = null;
        }
    }

    /// Marks the run finished with `final_status` and wakes all waiting subscribers.
    pub fn finish(self: *SessionRun, final_status: protocol.RunStatus) void {
        self.mu.lockUncancelable(self.io);
        self.status = final_status;
        self.finished_ts = nowUnixSec(self.io);
        self.clearProgressLocked();
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Returns a cloned copy of the run's current `.progress` JSON while running (`#100`).
    pub fn snapshotCurrentProgressAlloc(self: *SessionRun, gpa: Allocator) Allocator.Error!?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.status != .running or self.dropped_for_lock) return null;
        const cp = self.current_progress orelse return null;
        return try gpa.dupe(u8, cp);
    }

    /// Requests cancellation and wakes waiting subscribers.
    pub fn cancel(self: *SessionRun) void {
        self.cancel_flag.store(true, .release);
        self.mu.lockUncancelable(self.io);
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Records one completed `media:...` reference for `(call_id, image_idx)` so
    /// cancelling mid-batch preserves already-finished pictures as a partial tool result (`#89`).
    pub fn recordCompletedImage(self: *SessionRun, call_id: []const u8, image_idx: u32, media_ref: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.dropped_for_lock) return;
        const cur_gen: u32 = if (self.call_gens.get(call_id)) |st| st.gen else 0;
        run_sse.recordCompletedImage(self.gpa, &self.completed_images, call_id, cur_gen, image_idx, media_ref);
    }

    /// Extracts and clears all completed `media:...` references for the active invocation of `call_id`,
    /// sorted by `image_idx` ascending (`#89`). Caller owns returned slice and each string.
    pub fn takeCompletedImagesAlloc(self: *SessionRun, gpa: Allocator, call_id: []const u8) Allocator.Error![][]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const cur_gen: u32 = if (self.call_gens.get(call_id)) |st| st.gen else 0;
        return run_sse.takeCompletedImagesAlloc(self.gpa, gpa, &self.completed_images, call_id, cur_gen);
    }

    fn resolveCallGenLocked(self: *SessionRun, kind: protocol.EventKind, cid: []const u8) u32 {
        if (cid.len == 0) return 0;
        if (kind == .tool_call_request or kind == .tool_start) {
            if (self.call_gens.getPtr(cid)) |st| {
                if (st.active) st.gen += 1;
                st.active = true;
                return st.gen;
            }
            const kdup = self.gpa.dupe(u8, cid) catch return 0;
            self.call_gens.put(self.gpa, kdup, .{ .gen = 0, .active = true }) catch {
                self.gpa.free(kdup);
            };
            return 0;
        }
        if (kind == .tool_end) {
            if (self.call_gens.getPtr(cid)) |st| {
                const g = st.gen;
                st.gen += 1;
                st.active = false;
                return g;
            }
            const kdup = self.gpa.dupe(u8, cid) catch return 0;
            self.call_gens.put(self.gpa, kdup, .{ .gen = 1, .active = false }) catch {
                self.gpa.free(kdup);
            };
            return 0;
        }
        return if (self.call_gens.get(cid)) |st| st.gen else 0;
    }

    /// Scrubs all buffered ring events from RAM (called on vault lock, `#47`).
    pub fn scrubRingForVaultLock(self: *SessionRun) void {
        self.cancel_flag.store(true, .release);
        self.mu.lockUncancelable(self.io);
        self.dropped_for_lock = true;
        self.clearProgressLocked();
        for (self.ring) |*e| e.deinit(self.gpa);
        for (self.completed_images.items) |*ci| ci.deinit(self.gpa);
        self.completed_images.clearRetainingCapacity();
        self.ring_head = 0;
        self.ring_len = 0;
        self.oldest_seq = self.last_seq + 1;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Attaches synthetic task-report provenance (`source: "task"` + `task_id`) to this run (`#93`).
    pub fn setSource(self: *SessionRun, source_opt: ?[]const u8, task_id_opt: ?[]const u8) Allocator.Error!void {
        const src_dup: ?[]u8 = if (source_opt) |s| (if (s.len > 0) try self.gpa.dupe(u8, s) else null) else null;
        errdefer if (src_dup) |s| self.gpa.free(s);
        const tid_dup: ?[]u8 = if (task_id_opt) |t| (if (t.len > 0) try self.gpa.dupe(u8, t) else null) else null;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.source) |old| self.gpa.free(old);
        if (self.task_id) |old| self.gpa.free(old);
        self.source = src_dup;
        self.task_id = tid_dup;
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
            .source = if (self.source) |s| try arena.dupe(u8, s) else null,
            .task_id = if (self.task_id) |t| try arena.dupe(u8, t) else null,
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
        var sent_prog_gen: u64 = 0;
        var sent_task_prog_gen: u64 = 0;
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
            var pending_prog: ?[]u8 = null;
            var pending_task_prog: ?[]u8 = null;

            self.mu.lockUncancelable(self.io);
            if (!self.dropped_for_lock and self.status == .running) {
                if (self.progress_gen != sent_prog_gen) {
                    if (self.current_progress) |cp| {
                        pending_prog = gpa.dupe(u8, cp) catch null;
                        sent_prog_gen = self.progress_gen;
                    }
                }
                if (self.task_progress_gen != sent_task_prog_gen) {
                    if (self.task_progress) |tp| {
                        pending_task_prog = gpa.dupe(u8, tp) catch null;
                        sent_task_prog_gen = self.task_progress_gen;
                    }
                }
            }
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
            } else if (pending_prog != null or pending_task_prog != null) {
                // Emit live/joiner progress immediately without waiting.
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

            defer if (pending_prog) |p| gpa.free(p);
            defer if (pending_task_prog) |tp| gpa.free(tp);

            if (need_resync) {
                _ = run_sse.writeSseResync(writer, flushFn, flush_ctx);
                finished_cleanly = true;
                return;
            }

            // Deliver current progress FIRST for mid-turn joiners and immediately on live updates (`#100`).
            if (pending_prog) |pj| {
                if (!run_sse.writeSseDataOnly(writer, flushFn, flush_ctx, pj)) return;
                last_ping_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
            }
            if (pending_task_prog) |tpj| {
                if (!run_sse.writeSseDataOnly(writer, flushFn, flush_ctx, tpj)) return;
                last_ping_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
            }

            for (batch.items) |it| {
                const ok = if (it.is_raw_text)
                    run_sse.writeSseTextEvent(gpa, writer, flushFn, flush_ctx, it.seq, it.kind, it.data)
                else
                    run_sse.writeSseFrame(writer, flushFn, flush_ctx, it.seq, it.data);
                if (!ok) return;
                last_ping_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
            }

            if (is_done) {
                finished_cleanly = true;
                return;
            }

            if (batch.items.len == 0 and pending_prog == null and pending_task_prog == null) {
                if (client_fd) |fd| {
                    if (client_tools.isPeerDisconnected(fd)) return;
                }
                const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
                if (now_ns - last_ping_ns >= ping_ns) {
                    if (!run_sse.writeSsePing(writer, flushFn, flush_ctx)) return;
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

    /// Returns a retained pointer to the currently active `.running` run for `session_id` (`#100`).
    pub fn activeForSession(self: *RunRegistry, session_id: []const u8) ?*SessionRun {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.findActiveLocked(session_id)) |r| {
            r.retain();
            return r;
        }
        return null;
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

    /// Returns `true` if `session_id` currently has an active `.running` run (`#85`, `#87`).
    pub fn hasActiveRunForSession(self: *RunRegistry, session_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.runs.items) |r| {
            if (r.status == .running and std.mem.eql(u8, r.session_id, session_id)) return true;
        }
        return false;
    }

    /// Returns `true` if any run for `session_id` currently has an attached SSE subscriber (`#91`).
    pub fn hasSubscribersForSession(self: *RunRegistry, session_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.runs.items) |r| {
            if (std.mem.eql(u8, r.session_id, session_id) and r.subscribers.load(.acquire) > 0) return true;
        }
        return false;
    }

    /// Scrubs and removes all runs belonging to `session_id` from RAM (on session delete, `#91`).
    pub fn removeSession(self: *RunRegistry, session_id: []const u8) void {
        var to_release: std.ArrayList(*SessionRun) = .empty;
        defer to_release.deinit(self.gpa);

        self.mu.lockUncancelable(self.io);
        var i: usize = 0;
        while (i < self.runs.items.len) {
            const r = self.runs.items[i];
            if (std.mem.eql(u8, r.session_id, session_id)) {
                r.scrubRingForVaultLock();
                _ = self.runs.orderedRemove(i);
                to_release.append(self.gpa, r) catch r.release();
            } else {
                i += 1;
            }
        }
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);

        for (to_release.items) |r| r.release();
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

fn nowUnixSec(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}
