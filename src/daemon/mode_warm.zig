//! Low-priority ahead-of-time mode prefix warmer (`POST /modes/:id/warm`, `#122`, `#125`).
//!
//! Uses `core.tool_dispatch.resolveFirstTurnPrefix` — the exact same builder used by a
//! real first turn — so the system messages, MCP instructions, unfiltered tool schemas,
//! `tool_mode`, `allowed_tools`, and `reasoning_effort` read ahead match the first real
//! message byte for byte (public AND private, daemon modes AND vertical apps like Imagine).
//!
//! Guardrails:
//! - Never triggers a model load on its own.
//! - Skips when any real turn or task is active, and is preempted immediately
//!   (`cancel_flag` + `cancelRequest(request_id)`) the instant a real request arrives.
//! - Returns `already_warm` ONLY when the pinned namespace is still confirmed in Neutrino
//!   (re-reads after a Neutrino restart, eviction, or cache miss).
//! - Remembers the last warmed request — including vertical apps with custom `system` /
//!   `client_tools` like Imagine — for post-model-load warming when enabled.

const std = @import("std");
const protocol = @import("protocol");
const core = @import("core");
const daemon_mod = @import("root.zig");
const folder_routes = @import("folder_routes.zig");
const routes = @import("routes.zig");

const log = std.log.scoped(.daemon);
const Allocator = std.mem.Allocator;

const max_warm_entries: usize = 32;

const WarmState = enum { running, warm };

const WarmEntry = struct {
    mode_buf: [64]u8 = @splat(0),
    mode_len: usize = 0,
    model_buf: [128]u8 = @splat(0),
    model_len: usize = 0,
    ns_buf: [96]u8 = @splat(0),
    ns_len: usize = 0,
    fingerprint: u64 = 0,
    state: WarmState = .running,

    fn modeSlice(self: *const WarmEntry) []const u8 {
        return self.mode_buf[0..self.mode_len];
    }
    fn nsSlice(self: *const WarmEntry) []const u8 {
        return self.ns_buf[0..self.ns_len];
    }
};

/// Saved copy of the last warmed mode & request (including vertical apps like Imagine, `#125`).
const SavedWarmTarget = struct {
    arena: std.heap.ArenaAllocator,
    mode_id: []const u8,
    req: protocol.modes.ModeWarmRequest,

    fn deinit(self: *SavedWarmTarget) void {
        self.arena.deinit();
    }

    fn initClone(
        gpa: Allocator,
        mode_id: []const u8,
        req: protocol.modes.ModeWarmRequest,
    ) Allocator.Error!SavedWarmTarget {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var cts: []protocol.ClientToolDef = &.{};
        if (req.client_tools.len > 0) {
            cts = try a.alloc(protocol.ClientToolDef, req.client_tools.len);
            for (req.client_tools, 0..) |ct, i| {
                cts[i] = .{
                    .name = try a.dupe(u8, ct.name),
                    .description = try a.dupe(u8, ct.description),
                    .parameters_json = try a.dupe(u8, ct.parameters_json),
                    .timeout_ms = ct.timeout_ms,
                    .step = if (ct.step) |st| try a.dupe(u8, st) else null,
                };
            }
        }
        const mode_dup = try a.dupe(u8, mode_id);
        const cwd_dup = if (req.cwd) |c| try a.dupe(u8, c) else null;
        const sys_dup = if (req.system) |s| try a.dupe(u8, s) else null;
        const re_dup = if (req.reasoning_effort) |r| try a.dupe(u8, r) else null;
        return .{
            .arena = arena,
            .mode_id = mode_dup,
            .req = .{
                .cwd = cwd_dup,
                .model = null, // Re-uses whichever model was just loaded on swap.
                .system = sys_dup,
                .client_tools = cts,
                .reasoning_effort = re_dup,
                .private = req.private,
            },
        };
    }
};

/// Outcome of requesting a mode prefix warm (`#122`, `#125`).
pub const WarmDecision = struct {
    status: []const u8,
    model_buf: [128]u8 = @splat(0),
    model_len: usize = 0,
    fp_buf: [16]u8 = @splat(0),
    has_fp: bool = false,

    /// Active model slice, or `null` when skipped with no loaded model.
    pub fn modelSlice(self: *const WarmDecision) ?[]const u8 {
        return if (self.model_len > 0) self.model_buf[0..self.model_len] else null;
    }

    /// 16-char hex fingerprint slice, or `null` if not computed.
    pub fn fpSlice(self: *const WarmDecision) ?[]const u8 {
        return if (self.has_fp) self.fp_buf[0..16] else null;
    }
};

const WarmJob = struct {
    daemon: *daemon_mod.Daemon,
    prefix: core.tool_dispatch.FirstTurnPrefix,
    meta_arena: std.heap.ArenaAllocator,
    mode_id: []const u8,
    model: []const u8,
    fingerprint: u64,
    namespace: []const u8,
    evict_old_ns: ?[]const u8 = null,
    req_id: []const u8,
    no_disk_cache: bool,
    cancel_flag: std.atomic.Value(bool) = .init(false),

    fn deinit(self: *WarmJob) void {
        const gpa = self.daemon.gpa;
        self.prefix.deinit();
        self.meta_arena.deinit();
        gpa.destroy(self);
    }
};

/// Daemon-owned low-priority prefix warmer (at most one active background worker, bounded cache).
pub const ModeWarmer = struct {
    mu: std.Io.Mutex = .init,
    running: std.atomic.Value(bool) = .init(false),
    seq: std.atomic.Value(u64) = .init(0),
    entries: [max_warm_entries]WarmEntry = @splat(.{}),
    entry_count: usize = 0,
    last_target: ?SavedWarmTarget = null,
    active_job: ?*WarmJob = null,
    worker_thread: ?std.Thread = null,

    /// Cancels any active warm job, joins its thread, and frees saved target state.
    pub fn deinit(self: *ModeWarmer, d: *daemon_mod.Daemon) void {
        self.preempt(d);
        self.joinWorker(d.io);
        self.mu.lockUncancelable(d.io);
        if (self.last_target) |*lt| {
            lt.deinit();
            self.last_target = null;
        }
        self.mu.unlock(d.io);
    }

    /// Immediately cancels any in-flight warming request (lock-free fast path when idle).
    /// Never blocks the caller so real requests are never delayed (`#122`).
    pub fn preempt(self: *ModeWarmer, d: *daemon_mod.Daemon) void {
        if (!self.running.load(.acquire)) return;
        var req_id_buf: [48]u8 = undefined;
        var req_id_len: usize = 0;

        self.mu.lockUncancelable(d.io);
        if (self.active_job) |job| {
            job.cancel_flag.store(true, .release);
            req_id_len = @min(job.req_id.len, req_id_buf.len);
            @memcpy(req_id_buf[0..req_id_len], job.req_id[0..req_id_len]);
        }
        self.mu.unlock(d.io);

        if (req_id_len > 0) {
            _ = d.activeLlmClient().cancelRequest(req_id_buf[0..req_id_len]);
        }
    }

    /// Waits for any in-flight warm worker thread to finish (used in tests & shutdown).
    pub fn joinWorker(self: *ModeWarmer, io: std.Io) void {
        self.mu.lockUncancelable(io);
        const th = self.worker_thread;
        self.worker_thread = null;
        self.mu.unlock(io);
        if (th) |t| t.join();
    }

    /// Clears local warm tracking without calling upstream `DELETE` (used when Neutrino
    /// restarted / disconnected or evicted prefixes on its own, `#125`).
    pub fn clearAllLocal(self: *ModeWarmer, io: std.Io) void {
        self.mu.lockUncancelable(io);
        self.entry_count = 0;
        self.mu.unlock(io);
    }

    /// Clears one mode's local warm entry when a fresh first turn observed a cache miss (`#125`).
    pub fn noteCacheMiss(self: *ModeWarmer, io: std.Io, mode_id: ?[]const u8) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (mode_id) |mid| {
            if (self.findEntryLocked(mid)) |idx| {
                if (self.entries[idx].state == .warm) self.removeEntryLocked(idx);
            }
        } else {
            // Sessions without a named daemon mode (e.g. Imagine): clear custom-system warm entries.
            if (self.findEntryLocked("imagine")) |idx| {
                if (self.entries[idx].state == .warm) self.removeEntryLocked(idx);
            }
        }
    }

    /// Releases the pinned prefix for `mode_id` (e.g. after `PUT/DELETE /modes/:id`).
    pub fn invalidateMode(self: *ModeWarmer, d: *daemon_mod.Daemon, mode_id: []const u8) void {
        var old_ns_buf: [96]u8 = undefined;
        var old_ns_len: usize = 0;

        self.mu.lockUncancelable(d.io);
        if (self.findEntryLocked(mode_id)) |idx| {
            old_ns_len = self.entries[idx].ns_len;
            @memcpy(old_ns_buf[0..old_ns_len], self.entries[idx].ns_buf[0..old_ns_len]);
            self.removeEntryLocked(idx);
        }
        self.mu.unlock(d.io);

        if (old_ns_len > 0) {
            _ = d.activeLlmClient().evictNamespace(d.gpa, old_ns_buf[0..old_ns_len]);
        }
    }

    /// Releases all pinned mode prefixes (e.g. after MCP/kerr reload or model unload/swap).
    pub fn invalidateAll(self: *ModeWarmer, d: *daemon_mod.Daemon) void {
        self.preempt(d);
        var ns_list: [max_warm_entries][96]u8 = undefined;
        var ns_lens: [max_warm_entries]usize = @splat(0);
        var count: usize = 0;

        self.mu.lockUncancelable(d.io);
        for (0..self.entry_count) |i| {
            if (self.entries[i].ns_len > 0) {
                ns_lens[count] = self.entries[i].ns_len;
                @memcpy(ns_list[count][0..ns_lens[count]], self.entries[i].ns_buf[0..ns_lens[count]]);
                count += 1;
            }
        }
        self.entry_count = 0;
        self.mu.unlock(d.io);

        for (0..count) |i| {
            _ = d.activeLlmClient().evictNamespace(d.gpa, ns_list[i][0..ns_lens[i]]);
        }
    }

    /// Triggers a low-priority warm after `POST /models/load` for the last warmed mode
    /// (covering both daemon modes AND vertical apps like Imagine, defaulting to `"chat"`, `#125`).
    pub fn triggerAfterModelLoad(self: *ModeWarmer, d: *daemon_mod.Daemon) void {
        var cloned_opt: ?SavedWarmTarget = null;
        defer if (cloned_opt) |*c| c.deinit();

        self.mu.lockUncancelable(d.io);
        if (self.last_target) |lt| {
            cloned_opt = SavedWarmTarget.initClone(d.gpa, lt.mode_id, lt.req) catch null;
        }
        self.mu.unlock(d.io);

        if (cloned_opt) |ct| {
            _ = self.requestWarm(d, ct.mode_id, ct.req) catch |err| {
                log.debug("post-load auto-warm for mode '{s}' skipped: {t}", .{ ct.mode_id, err });
            };
        } else {
            _ = self.requestWarm(d, "chat", .{}) catch |err| {
                log.debug("post-load auto-warm for mode 'chat' skipped: {t}", .{err});
            };
        }
    }

    /// Requests an asynchronous, non-blocking prefix warm for `mode_id` (`#122`, `#125`).
    pub fn requestWarm(
        self: *ModeWarmer,
        d: *daemon_mod.Daemon,
        mode_id: []const u8,
        req: protocol.modes.ModeWarmRequest,
    ) (Allocator.Error || error{ModeNotFound})!WarmDecision {
        // 1. Never load a model just to warm: require an already loaded active model.
        var model_buf: [128]u8 = undefined;
        const active_model = d.currentActiveModel(&model_buf) orelse {
            return .{ .status = "skipped_no_model" };
        };
        if (req.model) |rm| {
            if (rm.len > 0 and !std.mem.eql(u8, rm, active_model)) {
                return .{ .status = "skipped_no_model" };
            }
        }

        // 2. Skip immediately if any real turn or background task is currently running.
        if (d.hasAnyActiveTurn() or d.engine.tasks.runningCount() > 0 or d.stop_flag.load(.acquire)) {
            var dec: WarmDecision = .{ .status = "skipped_busy" };
            dec.model_len = @min(active_model.len, dec.model_buf.len);
            @memcpy(dec.model_buf[0..dec.model_len], active_model[0..dec.model_len]);
            return dec;
        }

        // 3. Resolve `cwd` identically to `POST /sessions`, then build the exact first-turn
        //    messages & tools via the SINGLE shared `core.tool_dispatch.resolveFirstTurnPrefix` (`#125`).
        var mode_cwd_owned: ?[]u8 = null;
        defer if (mode_cwd_owned) |mc| d.gpa.free(mc);
        if (req.system == null) {
            if (core.modes_mod.getMode(d.gpa, d.io, d.config.global_config_dir, mode_id)) |om_val| {
                var om = om_val;
                defer om.deinit();
                if (om.mode.cwd) |c| mode_cwd_owned = try d.gpa.dupe(u8, c);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.ModeNotFound,
            }
        }
        const resolved_cwd = folder_routes.resolveSessionCreateCwd(d, d.gpa, req.cwd, mode_cwd_owned) catch try d.gpa.dupe(u8, ".");
        defer d.gpa.free(resolved_cwd);

        var prefix = try core.tool_dispatch.resolveFirstTurnPrefix(&d.engine, d.gpa, .{
            .cwd = resolved_cwd,
            .model = active_model,
            .mode_id = mode_id,
            .explicit_system = req.system,
            .client_tools = req.client_tools,
            .explicit_reasoning_effort = req.reasoning_effort,
            .is_private = req.private,
        });
        errdefer prefix.deinit();

        const fp = computeWarmFingerprint(active_model, &prefix, req.private);

        var dec: WarmDecision = .{ .status = "queued", .has_fp = true };
        dec.model_len = @min(active_model.len, dec.model_buf.len);
        @memcpy(dec.model_buf[0..dec.model_len], active_model[0..dec.model_len]);
        _ = std.mem.print(&dec.fp_buf, "{x:0>16}", .{fp}) catch |err| {
            log.debug("fingerprint hex format skipped: {t}", .{err});
        };

        // 4. Fingerprint deduplication with live Neutrino residency verification (`#125`).
        var existing_match = false;
        var existing_state: WarmState = .running;
        var existing_ns_buf: [96]u8 = undefined;
        var existing_ns_len: usize = 0;

        self.mu.lockUncancelable(d.io);
        if (self.findEntryLocked(mode_id)) |idx| {
            const existing = &self.entries[idx];
            if (existing.fingerprint == fp and existing.model_len == active_model.len and
                std.mem.eql(u8, existing.model_buf[0..existing.model_len], active_model))
            {
                existing_match = true;
                existing_state = existing.state;
                existing_ns_len = existing.ns_len;
                @memcpy(existing_ns_buf[0..existing_ns_len], existing.ns_buf[0..existing_ns_len]);
            }
        }
        self.mu.unlock(d.io);

        if (existing_match) {
            // If still `.running` with the exact same fingerprint, don't start a duplicate.
            // If `.warm`, confirm it is still in Neutrino (re-read after restart or eviction!).
            const still_present = if (existing_state == .running)
                true
            else blk: {
                const probe = d.activeLlmClient().checkCacheNamespace(d.gpa, existing_ns_buf[0..existing_ns_len]);
                break :blk if (probe) |p| p else true;
            };
            if (still_present) {
                prefix.deinit();
                dec.status = "already_warm";
                return dec;
            }
        }

        // Build owned job struct & save `last_target` (including Imagine's custom system/client_tools!).
        var saved_target = try SavedWarmTarget.initClone(d.gpa, mode_id, req);
        errdefer saved_target.deinit();

        const job = try d.gpa.create(WarmJob);
        errdefer d.gpa.destroy(job);
        var meta_arena = std.heap.ArenaAllocator.init(d.gpa);
        errdefer meta_arena.deinit();
        const ma = meta_arena.allocator();

        const seq_n = self.seq.fetchAdd(1, .acq_rel) + 1;
        const job_mode = try ma.dupe(u8, mode_id);
        const job_model = try ma.dupe(u8, active_model);
        const job_ns = try ma.print("warm:{s}:{x:0>16}", .{ mode_id, fp });
        const job_req_id = try ma.print("warm-{d}", .{seq_n});

        var evict_old_ns: ?[]const u8 = null;
        var prev_thread: ?std.Thread = null;
        var cancel_prev_req_id: [48]u8 = undefined;
        var cancel_prev_len: usize = 0;

        self.mu.lockUncancelable(d.io);
        if (self.findEntryLocked(mode_id)) |idx| {
            const existing = &self.entries[idx];
            if (existing.ns_len > 0 and existing.fingerprint != fp) {
                evict_old_ns = ma.dupe(u8, existing.nsSlice()) catch null;
            }
            self.removeEntryLocked(idx);
        }

        if (self.last_target) |*old_lt| old_lt.deinit();
        self.last_target = saved_target;

        if (self.active_job) |prev_job| {
            prev_job.cancel_flag.store(true, .release);
            cancel_prev_len = @min(prev_job.req_id.len, cancel_prev_req_id.len);
            @memcpy(cancel_prev_req_id[0..cancel_prev_len], prev_job.req_id[0..cancel_prev_len]);
        }
        prev_thread = self.worker_thread;
        self.worker_thread = null;

        job.* = .{
            .daemon = d,
            .prefix = prefix,
            .meta_arena = meta_arena,
            .mode_id = job_mode,
            .model = job_model,
            .fingerprint = fp,
            .namespace = job_ns,
            .evict_old_ns = evict_old_ns,
            .req_id = job_req_id,
            .no_disk_cache = req.private,
        };
        self.upsertEntryLocked(mode_id, active_model, job_ns, fp, .running);
        self.active_job = job;
        self.running.store(true, .release);
        self.mu.unlock(d.io);

        if (cancel_prev_len > 0) {
            _ = d.activeLlmClient().cancelRequest(cancel_prev_req_id[0..cancel_prev_len]);
        }
        if (prev_thread) |pt| pt.join();

        const th = std.Thread.spawn(.{}, warmWorker, .{job}) catch {
            self.mu.lockUncancelable(d.io);
            if (self.active_job == job) {
                self.active_job = null;
                self.running.store(false, .release);
            }
            if (self.findEntryLocked(mode_id)) |idx| {
                if (self.entries[idx].fingerprint == fp) self.removeEntryLocked(idx);
            }
            self.mu.unlock(d.io);
            job.deinit();
            dec.status = "skipped_busy";
            return dec;
        };

        self.mu.lockUncancelable(d.io);
        self.worker_thread = th;
        self.mu.unlock(d.io);
        return dec;
    }

    fn findEntryLocked(self: *const ModeWarmer, mode_id: []const u8) ?usize {
        for (0..self.entry_count) |i| {
            if (std.mem.eql(u8, self.entries[i].modeSlice(), mode_id)) return i;
        }
        return null;
    }

    fn removeEntryLocked(self: *ModeWarmer, idx: usize) void {
        if (idx >= self.entry_count) return;
        var j = idx;
        while (j + 1 < self.entry_count) : (j += 1) {
            self.entries[j] = self.entries[j + 1];
        }
        self.entry_count -= 1;
    }

    fn upsertEntryLocked(
        self: *ModeWarmer,
        mode_id: []const u8,
        model: []const u8,
        ns: []const u8,
        fp: u64,
        state: WarmState,
    ) void {
        if (self.findEntryLocked(mode_id)) |idx| {
            self.removeEntryLocked(idx);
        }
        if (self.entry_count >= max_warm_entries) {
            self.removeEntryLocked(0);
        }
        var e: WarmEntry = .{ .fingerprint = fp, .state = state };
        e.mode_len = @min(mode_id.len, e.mode_buf.len);
        @memcpy(e.mode_buf[0..e.mode_len], mode_id[0..e.mode_len]);
        e.model_len = @min(model.len, e.model_buf.len);
        @memcpy(e.model_buf[0..e.model_len], model[0..e.model_len]);
        e.ns_len = @min(ns.len, e.ns_buf.len);
        @memcpy(e.ns_buf[0..e.ns_len], ns[0..e.ns_len]);
        self.entries[self.entry_count] = e;
        self.entry_count += 1;
    }
};

fn computeWarmFingerprint(
    model: []const u8,
    prefix: *const core.tool_dispatch.FirstTurnPrefix,
    no_disk_cache: bool,
) u64 {
    var h = std.hash.Wyhash.init(0x125_0001);
    h.update(model);
    h.update("\x00");
    if (prefix.reasoning_effort) |re| h.update(re);
    h.update("\x00");
    if (prefix.tool_mode) |tm| h.update(tm);
    h.update("\x00");
    h.update(if (no_disk_cache) "\x01" else "\x00");
    if (prefix.llm_allowed_tools) |al| {
        for (al) |item| {
            h.update(item);
            h.update("\x00");
        }
    }
    h.update("\x01");
    for (prefix.system_nodes) |nd| {
        h.update(nd.content orelse "");
        h.update("\x00");
    }
    h.update("\x02");
    for (prefix.schemas) |sc| {
        h.update(sc.name);
        h.update("\x00");
        h.update(sc.description);
        h.update("\x00");
        h.update(sc.parameters_json);
        h.update("\x00");
    }
    const out = h.final();
    return if (out == 0) 1 else out;
}

fn warmWorker(job: *WarmJob) void {
    defer job.deinit();
    const d = job.daemon;

    if (job.evict_old_ns) |old_ns| {
        _ = d.activeLlmClient().evictNamespace(d.gpa, old_ns);
    }

    var succeeded = false;
    if (!job.cancel_flag.load(.acquire) and !d.stop_flag.load(.acquire) and !d.hasAnyActiveTurn()) {
        var res = d.activeLlmClient().completeStream(d.gpa, .{
            .model = job.model,
            .nodes = job.prefix.system_nodes,
            .tools = job.prefix.schemas,
            .tool_mode = job.prefix.tool_mode,
            .allowed_tools = job.prefix.llm_allowed_tools,
            .reasoning_effort = job.prefix.reasoning_effort,
            .max_tokens = 1,
            .cache_policy = "pin",
            .cache_namespace = job.namespace,
            .request_id = job.req_id,
            .no_disk_cache = job.no_disk_cache,
            .loop_detection = false,
        }, null, &job.cancel_flag) catch |err| {
            log.debug("mode warm '{s}' stopped ({t})", .{ job.mode_id, err });
            finalizeWarmState(d, job, false);
            return;
        };
        res.deinit(d.gpa);
        succeeded = !job.cancel_flag.load(.acquire);
    }
    finalizeWarmState(d, job, succeeded);
}

fn finalizeWarmState(d: *daemon_mod.Daemon, job: *WarmJob, succeeded: bool) void {
    d.warmer.mu.lockUncancelable(d.io);
    if (d.warmer.active_job == job) {
        d.warmer.active_job = null;
        d.warmer.running.store(false, .release);
    }
    if (d.warmer.findEntryLocked(job.mode_id)) |idx| {
        if (d.warmer.entries[idx].fingerprint == job.fingerprint) {
            if (succeeded) {
                d.warmer.entries[idx].state = .warm;
            } else {
                d.warmer.removeEntryLocked(idx);
            }
        }
    }
    d.warmer.mu.unlock(d.io);
}

/// Handles `POST /modes/:id/warm`: schedules a non-blocking, low-priority prefix warm
/// for `mode_id` on the currently loaded model and responds immediately (`#122`, `#125`).
pub fn handleWarmMode(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    mode_id: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "warm request body too large");
        return;
    };
    defer d.gpa.free(body);

    var warm_req: protocol.modes.ModeWarmRequest = .{};
    var parsed_opt: ?std.json.Parsed(protocol.modes.ModeWarmRequest) = null;
    defer if (parsed_opt) |p| p.deinit();
    if (std.mem.trim(u8, body, " \t\r\n").len > 0) {
        const p = std.json.parseFromSlice(protocol.modes.ModeWarmRequest, d.gpa, body, .{
            .ignore_unknown_fields = true,
        }) catch {
            try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
            return;
        };
        parsed_opt = p;
        warm_req = p.value;
    }

    const dec = d.warmer.requestWarm(d, mode_id, warm_req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ModeNotFound => {
            try routes.respondError(d.gpa, req, .not_found, "mode not found");
            return;
        },
    };
    try routes.respondJson(d.gpa, req, .ok, protocol.modes.ModeWarmResponse{
        .ok = true,
        .status = dec.status,
        .mode = mode_id,
        .model = dec.modelSlice(),
        .fingerprint = dec.fpSlice(),
    });
}
