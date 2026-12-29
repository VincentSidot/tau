//! Low-priority ahead-of-time mode prefix warmer (`POST /modes/:id/warm`, `#122`).
//!
//! Reads a mode's exact rules (position-0 system prompt + skills + non-private MCP
//! essential instructions + tool schemas, NO user text) into Neutrino's KV prefix cache
//! (`max_tokens: 1`, `cache_policy: "pin"`) while the loaded model is idle:
//! - Never triggers a model load on its own.
//! - Skips when any real turn or task is active, and is preempted immediately
//!   (`cancel_flag` + `cancelRequest(request_id)`) the instant a real request arrives.
//! - Tracks an exact fingerprint `(model, reasoning_effort, tool_mode, allowed_tools,
//!   system nodes, tool schemas, private)` and evicts the old namespace whenever rules,
//!   MCP/kerr instructions, or the model change.
//! - Never puts personal/kerr memory into a private thread's warmed prefix.

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");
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

/// Outcome of requesting a mode prefix warm (`#122`).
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
    arena: std.heap.ArenaAllocator,
    mode_id: []const u8,
    model: []const u8,
    fingerprint: u64,
    namespace: []const u8,
    evict_old_ns: ?[]const u8 = null,
    req_id: []const u8,
    nodes: []const protocol.SessionNode,
    tool_schemas: []const llm.ToolSchema,
    tool_mode: ?[]const u8,
    allowed_tools: ?[]const []const u8,
    reasoning_effort: ?[]const u8,
    no_disk_cache: bool,
    cancel_flag: std.atomic.Value(bool) = .init(false),

    fn deinit(self: *WarmJob) void {
        const gpa = self.daemon.gpa;
        self.arena.deinit();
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
    last_mode_buf: [64]u8 = @splat(0),
    last_mode_len: usize = 0,
    active_job: ?*WarmJob = null,
    worker_thread: ?std.Thread = null,

    /// Cancels any active warm job and joins its thread before daemon shutdown.
    pub fn deinit(self: *ModeWarmer, d: *daemon_mod.Daemon) void {
        self.preempt(d);
        self.joinWorker(d.io);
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

    /// Releases the pinned prefix for `mode_id` (e.g. after `PUT/DELETE /modes/:id`).
    pub fn invalidateMode(self: *ModeWarmer, d: *daemon_mod.Daemon, mode_id: []const u8) void {
        var old_ns_buf: [96]u8 = undefined;
        var old_ns_len: usize = 0;

        self.mu.lockUncancelable(d.io);
        var i: usize = 0;
        while (i < self.entry_count) {
            if (std.mem.eql(u8, self.entries[i].modeSlice(), mode_id)) {
                old_ns_len = self.entries[i].ns_len;
                @memcpy(old_ns_buf[0..old_ns_len], self.entries[i].ns_buf[0..old_ns_len]);
                self.removeEntryLocked(i);
                break;
            }
            i += 1;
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
    /// (defaulting to `"chat"`), doing nothing if busy or disabled (`#122`).
    pub fn triggerAfterModelLoad(self: *ModeWarmer, d: *daemon_mod.Daemon) void {
        var mode_buf: [64]u8 = undefined;
        var mode_len: usize = 0;
        self.mu.lockUncancelable(d.io);
        if (self.last_mode_len > 0) {
            mode_len = self.last_mode_len;
            @memcpy(mode_buf[0..mode_len], self.last_mode_buf[0..mode_len]);
        }
        self.mu.unlock(d.io);

        const target: []const u8 = if (mode_len > 0) mode_buf[0..mode_len] else "chat";
        _ = self.requestWarm(d, target, .{}) catch |err| {
            log.debug("post-load auto-warm for mode '{s}' skipped: {t}", .{ target, err });
        };
    }

    /// Requests an asynchronous, non-blocking prefix warm for `mode_id` (`#122`).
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

        // 3. Build the exact first-turn system messages + tool schemas into a job arena.
        const job = try d.gpa.create(WarmJob);
        errdefer d.gpa.destroy(job);
        job.* = .{
            .daemon = d,
            .arena = std.heap.ArenaAllocator.init(d.gpa),
            .mode_id = "",
            .model = "",
            .fingerprint = 0,
            .namespace = "",
            .req_id = "",
            .nodes = &.{},
            .tool_schemas = &.{},
            .tool_mode = null,
            .allowed_tools = null,
            .reasoning_effort = null,
            .no_disk_cache = req.private,
        };
        errdefer job.arena.deinit();

        const a = job.arena.allocator();
        try populateWarmJob(d, a, job, mode_id, active_model, req);

        // 4. Fingerprint deduplication & stale namespace eviction.
        var dec: WarmDecision = .{ .status = "queued", .has_fp = true };
        dec.model_len = @min(active_model.len, dec.model_buf.len);
        @memcpy(dec.model_buf[0..dec.model_len], active_model[0..dec.model_len]);
        _ = std.mem.print(&dec.fp_buf, "{x:0>16}", .{job.fingerprint}) catch |err| {
            log.debug("fingerprint hex format skipped: {t}", .{err});
        };

        var prev_thread: ?std.Thread = null;
        var cancel_prev_req_id: [48]u8 = undefined;
        var cancel_prev_len: usize = 0;

        self.mu.lockUncancelable(d.io);
        if (self.findEntryLocked(mode_id)) |idx| {
            const existing = &self.entries[idx];
            if (existing.fingerprint == job.fingerprint and existing.model_len == active_model.len and
                std.mem.eql(u8, existing.model_buf[0..existing.model_len], active_model))
            {
                self.mu.unlock(d.io);
                job.deinit();
                dec.status = "already_warm";
                return dec;
            }
            if (existing.ns_len > 0) {
                job.evict_old_ns = try a.dupe(u8, existing.nsSlice());
            }
            self.removeEntryLocked(idx);
        }

        // Remember last warmed non-custom mode for post-model-load warming.
        if (req.system == null and mode_id.len <= self.last_mode_buf.len) {
            @memcpy(self.last_mode_buf[0..mode_id.len], mode_id);
            self.last_mode_len = mode_id.len;
        }

        // Cancel any previous in-flight warm before reaping its thread.
        if (self.active_job) |prev_job| {
            prev_job.cancel_flag.store(true, .release);
            cancel_prev_len = @min(prev_job.req_id.len, cancel_prev_req_id.len);
            @memcpy(cancel_prev_req_id[0..cancel_prev_len], prev_job.req_id[0..cancel_prev_len]);
        }
        prev_thread = self.worker_thread;
        self.worker_thread = null;

        // Register new entry as `.running`.
        self.upsertEntryLocked(mode_id, active_model, job.namespace, job.fingerprint, .running);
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
                if (self.entries[idx].fingerprint == job.fingerprint) self.removeEntryLocked(idx);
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

fn populateWarmJob(
    d: *daemon_mod.Daemon,
    a: Allocator,
    job: *WarmJob,
    mode_id: []const u8,
    active_model: []const u8,
    req: protocol.modes.ModeWarmRequest,
) (Allocator.Error || error{ModeNotFound})!void {
    job.mode_id = try a.dupe(u8, mode_id);
    job.model = try a.dupe(u8, active_model);

    var owned_mode: ?core.modes_mod.OwnedMode = null;
    defer if (owned_mode) |*om| om.deinit();
    if (req.system == null) {
        owned_mode = core.modes_mod.getMode(d.gpa, d.io, d.config.global_config_dir, mode_id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ModeNotFound,
        };
    }

    const mode_cwd: ?[]const u8 = if (owned_mode) |om| om.mode.cwd else null;
    const resolved_cwd = folder_routes.resolveSessionCreateCwd(d, d.gpa, req.cwd, mode_cwd) catch try d.gpa.dupe(u8, ".");
    defer d.gpa.free(resolved_cwd);
    const cwd_raw: []const u8 = resolved_cwd;
    const base_sys: []const u8 = if (req.system) |s|
        s
    else if (owned_mode) |om|
        (if (om.mode.system_prompt.len > 0) om.mode.system_prompt else protocol.default_system_prompt)
    else
        protocol.default_system_prompt;

    const skills: []const []const u8 = if (owned_mode) |om| om.mode.skills else &.{};
    const composed_sys = try tools.skills.composeSystemWithSkills(
        d.gpa,
        d.io,
        d.config.global_config_dir,
        cwd_raw,
        base_sys,
        skills,
    );
    defer if (composed_sys) |cs| d.gpa.free(cs);
    const sys_text = try a.dupe(u8, composed_sys orelse base_sys);

    // Resolve profile reasoning_effort (explicit req > mode.profile > model default profile).
    var eff_reasoning: ?[]const u8 = if (req.reasoning_effort) |re| try a.dupe(u8, re) else null;
    if (eff_reasoning == null) {
        var def_prof_owned: ?[]u8 = null;
        defer if (def_prof_owned) |dp| d.gpa.free(dp);
        const prof_id: ?[]const u8 = if (owned_mode != null and owned_mode.?.mode.profile != null)
            owned_mode.?.mode.profile
        else blk: {
            def_prof_owned = try core.modes_mod.getDefaultProfile(d.gpa, d.io, d.config.global_config_dir, active_model);
            break :blk def_prof_owned;
        };
        if (prof_id) |pid| {
            if (core.modes_mod.getProfile(d.gpa, d.io, d.config.global_config_dir, active_model, pid)) |op_val| {
                var op = op_val;
                defer op.deinit();
                if (op.profile.reasoning_effort) |re| eff_reasoning = try a.dupe(u8, re);
            } else |err| {
                log.debug("mode warm profile lookup skipped for '{s}': {t}", .{ pid, err });
            }
        }
    }
    job.reasoning_effort = eff_reasoning;

    // Resolve exact tool_mode, allowed_tools, MCP instructions, and tool schemas.
    const mode_tool_mode: ?[]const u8 = if (owned_mode) |om| om.mode.tool_mode else null;
    const mode_allowed: ?[]const []const u8 = if (owned_mode) |om| om.mode.allowed_tools else null;

    var cfg = try d.engine.tools_reg.loadConfig(d.gpa, cwd_raw);
    defer cfg.deinit();

    // Private threads NEVER include personal MCP/kerr instructions in any warmed prefix (`#122`).
    var mcp_bridge: core.mcp_bridge_mod.McpBridge = .{};
    defer mcp_bridge.deinit(d.gpa);
    if (!req.private and req.system == null) {
        const eff_tm_pre = mode_tool_mode orelse "auto";
        if (!std.mem.eql(u8, eff_tm_pre, "none") and cfg.mcp_servers.len > 0) {
            mcp_bridge = core.mcp_bridge_mod.McpBridge.fromPoolWithContext(
                d.gpa,
                &d.engine.mcp_pool,
                cfg.mcp_servers,
                cwd_raw,
                .{
                    .model = active_model,
                    .allow_reload = true,
                },
            ) catch |err| blk: {
                log.debug("mode warm MCP collect skipped: {t}", .{err});
                break :blk .{};
            };
        }
    }

    // Build exact system nodes (n1: system prompt, optional n2: non-private MCP instructions). NO user text!
    var nodes_list: std.ArrayList(protocol.SessionNode) = .empty;
    errdefer nodes_list.deinit(a);
    try nodes_list.append(a, .{ .id = "w-sys-1", .kind = .system, .content = sys_text });
    if (!req.private and mcp_bridge.instructions.items.len > 0) {
        try nodes_list.append(a, .{
            .id = "w-sys-2",
            .kind = .system,
            .content = try a.dupe(u8, mcp_bridge.instructions.items),
        });
    }
    job.nodes = try nodes_list.toOwnedSlice(a);

    // Build exact tool schemas matching a real first turn.
    const eff_tm = mode_tool_mode orelse "auto";
    job.tool_mode = try a.dupe(u8, eff_tm);

    if (!std.mem.eql(u8, eff_tm, "none")) {
        const expanded_allowed = try core.tool_dispatch.expandAllowedToolsForLlm(d.gpa, mode_allowed, &mcp_bridge);
        defer if (expanded_allowed) |ea| d.gpa.free(ea);
        const eff_allowed: ?[]const []const u8 = expanded_allowed orelse mode_allowed;

        var schemas_raw: []llm.ToolSchema = &.{};
        if (req.client_tools.len > 0) {
            // Vertical app custom tools + host tools (exact match to `buildToolSchemasForTurn`).
            const built = try core.tool_dispatch.buildToolSchemasForTurn(
                &d.engine,
                d.gpa,
                &cfg,
                &mcp_bridge,
                req.client_tools,
                eff_allowed,
            );
            schemas_raw = built;
        } else {
            const built = try core.tool_dispatch.buildToolSchemasForTurn(
                &d.engine,
                d.gpa,
                &cfg,
                &mcp_bridge,
                &.{},
                eff_allowed,
            );
            schemas_raw = built;
        }
        defer d.gpa.free(schemas_raw);

        // Filter/copy schemas into `job.arena` so worker owns all strings cleanly.
        var kept_schemas: std.ArrayList(llm.ToolSchema) = .empty;
        errdefer kept_schemas.deinit(a);
        for (schemas_raw) |sc| {
            if (eff_allowed) |allow_list| {
                var ok = false;
                for (allow_list) |al| {
                    if (core.tool_dispatch.matchesAllowedEntry(al, sc.name)) {
                        ok = true;
                        break;
                    }
                }
                if (!ok) continue;
            }
            if (req.private and std.mem.startsWith(u8, sc.name, "mcp_kerr_")) continue;
            try kept_schemas.append(a, .{
                .name = try a.dupe(u8, sc.name),
                .description = try a.dupe(u8, sc.description),
                .parameters_json = try a.dupe(u8, sc.parameters_json),
            });
        }
        job.tool_schemas = try kept_schemas.toOwnedSlice(a);

        if (eff_allowed) |al| {
            var al_dup: std.ArrayList([]const u8) = .empty;
            errdefer al_dup.deinit(a);
            for (al) |item| {
                if (req.private and (std.mem.eql(u8, item, "mcp:kerr") or std.mem.startsWith(u8, item, "mcp_kerr_"))) continue;
                try al_dup.append(a, try a.dupe(u8, item));
            }
            job.allowed_tools = try al_dup.toOwnedSlice(a);
        }
    }

    job.fingerprint = computeWarmFingerprint(job);
    job.namespace = try a.print("warm:{s}:{x:0>16}", .{ mode_id, job.fingerprint });
    const seq_n = d.warmer.seq.fetchAdd(1, .acq_rel) + 1;
    job.req_id = try a.print("warm-{d}", .{seq_n});
}

fn computeWarmFingerprint(job: *const WarmJob) u64 {
    var h = std.hash.Wyhash.init(0x122_0001);
    h.update(job.model);
    h.update("\x00");
    if (job.reasoning_effort) |re| h.update(re);
    h.update("\x00");
    if (job.tool_mode) |tm| h.update(tm);
    h.update("\x00");
    h.update(if (job.no_disk_cache) "\x01" else "\x00");
    if (job.allowed_tools) |al| {
        for (al) |item| {
            h.update(item);
            h.update("\x00");
        }
    }
    h.update("\x01");
    for (job.nodes) |nd| {
        h.update(nd.content orelse "");
        h.update("\x00");
    }
    h.update("\x02");
    for (job.tool_schemas) |sc| {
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
            .nodes = job.nodes,
            .tools = job.tool_schemas,
            .tool_mode = job.tool_mode,
            .allowed_tools = job.allowed_tools,
            .reasoning_effort = job.reasoning_effort,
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
/// for `mode_id` on the currently loaded model and responds immediately (`#122`).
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
